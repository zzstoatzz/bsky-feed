//! Porch owns its read-only Spaces grant. Only verified records reach the roster.
const std = @import("std");
const z = @import("zeldi");
const zat = @import("zat");
const auth = @import("owner.zig");
const a = z.arena;
const Str = []const u8;
const H = z.Header;
const group = "did:plc:jrfbwvyrvlhw7opu34ilbvrd";
const host = "https://groups.waow.tech";
const space = "at:space/" ++ group ++ "/org.atgrp.members/self";
const collection = "org.atgrp.membership";
const client_id = "http://localhost?scope=atproto%20space%3Aorg.atgrp.members%3Faction%3Dread&redirect_uri=http%3A%2F%2F127.0.0.1%3A47861%2Fcallback";
// Pin the group's #atproto_kem key. Rotation fails closed until re-pinned.
const kem = "did:key:zDnaetGyNrMszuzxZmd9LQYN7G21bo93a9Yki3my5beyZbCd2";
pub const Session = struct { d: Str, access_token: Str, refresh_token: Str, expires_at: i64 };
pub fn json(value: anytype) !Str {
    return std.json.Stringify.valueAlloc(a, value, .{});
}
pub fn decode(comptime T: type, raw: Str) !T {
    return std.json.parseFromSliceLeaky(T, a, raw, .{ .ignore_unknown_fields = true });
}
pub fn fmt(comptime format: Str, args: anytype) !Str {
    return std.fmt.allocPrint(a, format, args);
}
pub fn num(key: Str) !i64 {
    return std.fmt.parseInt(i64, try z.get(key) orelse "0", 10);
}
pub fn number(key: Str, n: i64) !void {
    try z.put(key, try fmt("{d}", .{n}));
}
fn header(name: Str, value: Str) H {
    return .{ .name = name, .value = value };
}
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
const Rng = std.Random.DefaultCsprng;
fn random(ctx: ?*anyopaque, out: []u8) void {
    const rng: *Rng = @ptrCast(@alignCast(ctx.?));
    rng.fill(out);
}
fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
    return .{ .nanoseconds = @as(i96, z.now()) * 1000000 };
}
const vtable = blk: {
    var v = std.Io.failing.vtable.*;
    v.random = random;
    v.now = now;
    break :blk v;
};
// Advance the provisioned CSPRNG seed durably before using this invocation's entropy.
fn initRng() !Rng {
    const raw = try z.get("entropy") orelse return error.NotConnected;
    if (raw.len != 32) return error.BadSeed;
    var rng = Rng.init(raw[0..32].*);
    var next: [32]u8 = undefined;
    rng.fill(&next);
    try z.put("entropy", &next);
    try z.commit();
    return rng;
}
fn dpop(io: std.Io, s: Session, refresh: bool) !Str {
    const sk = try zat.jwt.base64UrlDecode(a, s.d);
    if (sk.len != 32) return error.BadKey;
    const key = try zat.Keypair.fromSecretKey(.p256, sk[0..32].*);
    const uri = if (refresh) host ++ "/oauth/token" else host ++ "/xrpc/com.atproto.space.getDelegationToken";
    const url = if (refresh) uri else try fmt("{s}?space={s}", .{ uri, try zat.oauth.percentEncodeAlloc(a, space) });
    const form = if (refresh) try zat.oauth.formEncode(a, &.{ .{ "grant_type", "refresh_token" }, .{ "client_id", client_id }, .{ "refresh_token", s.refresh_token } }) else "";
    const nk = if (refresh) "as-nonce" else "rs-nonce";
    for (0..2) |_| {
        const proof = try zat.oauth.createDpopProof(a, io, &key, if (refresh) "POST" else "GET", uri, try z.get(nk), if (refresh) null else try zat.oauth.accessTokenHash(a, s.access_token));
        const res = try z.fetch(.{ .url = url, .method = if (refresh) "POST" else "GET", .headers = &.{ header("dpop", proof), if (refresh) header("content-type", "application/x-www-form-urlencoded") else header("authorization", try fmt("DPoP {s}", .{s.access_token})) }, .body = form });
        if (res.header("dpop-nonce")) |nonce| try z.put(nk, nonce);
        if (res.status == 200) return res.body;
        if (res.header("dpop-nonce") == null or std.mem.indexOf(u8, res.body, "use_dpop_nonce") == null) break;
    }
    return if (refresh) error.RefreshDenied else error.DelegationDenied;
}
const Credential = struct { token: Str, key: [32]u8, until: i64 };
fn authorize(io: std.Io) !Credential {
    if (try z.get("credential")) |raw| {
        const cached = try decode(Credential, raw);
        if (cached.until > z.now() + 60000) return cached;
    }
    var s = try decode(Session, try z.get("grant") orelse return error.NotConnected);
    if (s.expires_at < z.now() + 180000) {
        const fresh = try decode(struct { sub: Str, access_token: Str, refresh_token: Str, expires_in: i64 }, try dpop(io, s, true));
        if (!eq(fresh.sub, group)) return error.WrongAccount;
        s.access_token = fresh.access_token;
        s.refresh_token = fresh.refresh_token;
        s.expires_at = z.now() + fresh.expires_in * 1000;
        try z.put("grant", try json(s));
        try z.commit();
    }
    const delegation = try decode(struct { token: Str }, try dpop(io, s, false));
    var key: [32]u8 = undefined;
    io.random(&key);
    const pair = try zat.Keypair.fromSecretKey(.p256, key);
    const res = try z.fetch(.{ .method = "POST", .url = host ++ "/xrpc/com.atproto.space.authorizeSpaceSync", .headers = &.{header("content-type", "application/json")}, .body = try json(.{ .space = space, .credentialKey = try pair.did(a), .delegationToken = delegation.token }) });
    if (res.status != 200) return error.CredentialDenied;
    const token = (try decode(struct { credential: Str }, res.body)).credential;
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next();
    const claims = try decode(struct { exp: i64 }, try zat.jwt.base64UrlDecode(a, parts.next() orelse return error.InvalidCredential));
    const cred: Credential = .{ .token = token, .key = key, .until = claims.exp * 1000 };
    try z.put("credential", try json(cred));
    return cred;
}
fn request(cred: Credential, did: ?Str, mac: ?Str) !z.Response {
    const pair = try zat.Keypair.fromSecretKey(.p256, cred.key);
    const authorization = try fmt("Atproto-Space-Credential {s}", .{cred.token});
    const signed = try zat.space.signCredentialUse(a, &pair, authorization, group);
    const headers = [_]H{ header("authorization", authorization), header("signature-input", signed.signature_input), header("signature", signed.signature), header("atproto-space-audience", group), header("accept-signature", mac orelse "") };
    const url = try fmt(host ++ "/xrpc/com.atproto.space.{s}?space={s}&repo=" ++ group ++ "&collection=" ++ collection ++ "{s}", .{ if (did == null) "listRecords" else "getRecord", try zat.oauth.percentEncodeAlloc(a, space), if (did) |d| try fmt("&rkey={s}", .{d}) else "&limit=50&excludeValues=true" });
    const res = try z.fetch(.{ .url = url, .headers = headers[0..if (mac == null) @as(usize, 4) else 5] });
    if (res.status == 401) try z.del("credential");
    if (res.status != 200) return error.SpaceRead;
    return res;
}
fn valid(did: Str) bool {
    return did.len == 32 and std.mem.startsWith(u8, did, "did:plc:") and std.mem.indexOfNone(u8, did[8..], "abcdefghijklmnopqrstuvwxyz234567") == null;
}
const Queue = struct { ids: []const Str, verified: []const auth.Member, started: i64 };
fn check(io: std.Io, cred: Credential, did: Str) !void {
    const enc = try zat.space.encapsulate(io, a, kem);
    const res = try request(cred, did, try zat.space.mac.formatMacRequest(a, .record, enc.key_share));
    const record = try decode(struct { cid: Str }, res.body);
    const uri = try fmt(space ++ "/" ++ group ++ "/" ++ collection ++ "/{s}", .{did});
    try zat.space.mac.verifyRecordMac(a, uri, record.cid, .{ .key_share = enc.key_share, .shared_secret = &enc.shared_secret }, .{ .covered = res.header("atproto-space-record"), .signature_input = res.header("signature-input"), .signature = res.header("signature") });
}
fn resolve(did: Str) !Str {
    const key = try fmt("key/{s}", .{did});
    if (try z.get(key)) |raw| {
        const cached = try decode(struct { until: i64, key: Str }, raw);
        if (cached.until > z.now()) return cached.key;
    }
    const res = try z.fetch(.{ .url = try fmt("https://slingshot.microcosm.blue/xrpc/blue.microcosm.identity.resolveMiniDoc?identifier={s}", .{did}) });
    if (res.status != 200) return error.IdentityUnavailable;
    const doc = try decode(struct { did: Str, signing_key: Str }, res.body);
    if (!eq(doc.did, did)) return error.WrongAccount;
    const pk = try zat.multicodec.parseDidKey(a, try fmt("did:key:{s}", .{doc.signing_key}));
    if (pk.key_type != .secp256k1 or pk.raw.len != 33) return error.UnsupportedKey;
    const hex = try fmt("{x}", .{pk.raw});
    try z.put(key, try json(.{ .key = hex, .until = z.now() + 3600000 }));
    return hex;
}
// Spread MAC checks across alarms to keep the cell responsive.
pub fn step() !bool {
    var rng = try initRng();
    const io: std.Io = .{ .userdata = &rng, .vtable = &vtable };
    const cred = try authorize(io);
    var q: Queue = if (try z.get("verify")) |raw| try decode(Queue, raw) else .{ .started = 0, .verified = &.{}, .ids = &.{} };
    if (q.started < z.now() - 120000) {
        const res = try request(cred, null, null);
        const page = try decode(struct { records: []const struct { rkey: Str }, cursor: ?Str = null }, res.body);
        if (page.cursor != null) return error.GroupTooLarge;
        var ids: std.ArrayList(Str) = .empty;
        for (page.records) |row| if (valid(row.rkey)) {
            try ids.append(a, row.rkey);
        };
        q = .{ .ids = ids.items, .verified = &.{}, .started = z.now() };
    } else if (q.ids.len > 0) {
        const did = q.ids[0];
        try check(io, cred, did);
        const key = try resolve(did);
        q.verified = try std.mem.concat(a, auth.Member, &.{ q.verified, &.{.{ .did = did, .key = key }} });
        q.ids = q.ids[1..];
    }
    if (q.ids.len != 0) {
        try z.put("verify", try json(q));
        return false;
    }
    // Remove graphs on revocation. A rejoining member must open Porch again.
    for (try decode([]auth.Member, try z.get("roster") orelse "[]")) |previous| {
        for (q.verified) |current| {
            if (eq(previous.did, current.did)) break;
        } else {
            for ([_]Str{ "graph", "refresh", "building", "active", "page", "key", "backfilled", "starter", "rewound" }) |prefix| try z.del(try fmt("{s}/{s}", .{ prefix, previous.did }));
        }
    }
    try z.put("roster", try json(q.verified));
    try number("roster-time", q.started);
    try z.del("verify");
    return true;
}
