//! Authenticate each request against the current signed group roster.
const std = @import("std");
const Ecdsa = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
pub const owner = "did:plc:xbtmt2zjwlrfegqvch7fboei";
pub const Member = struct { did: []const u8, key: []const u8 };
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Header = struct { alg: []const u8, typ: []const u8 = "JWT", kid: []const u8 = "#atproto" };
const Claims = struct { iss: []const u8, aud: []const u8, exp: i64, lxm: []const u8, nbf: i64 = 0, iat: i64 = 0 };
fn decode(buf: []u8, raw: []const u8) ![]const u8 {
    const d = std.base64.url_safe_no_pad.Decoder;
    const n = try d.calcSizeForSlice(raw);
    if (n > buf.len) return error.TooLong;
    try d.decode(buf[0..n], raw);
    return buf[0..n];
}

pub const Access = union(enum) { read, feedback, review, reserve_replay, provision: []const u8 };
pub fn check(a: std.mem.Allocator, auth: []const u8, now: i64, access: Access, members: []const Member) ![]const u8 {
    if (auth.len > 4096 or !std.mem.startsWith(u8, auth, "Bearer ")) return error.Malformed;
    const token = auth[7..];
    var parts = std.mem.splitScalar(u8, token, '.');
    var h: [512]u8 = undefined;
    var p: [2048]u8 = undefined;
    var sig: [64]u8 = undefined;
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const head = try std.json.parseFromSliceLeaky(Header, a, try decode(&h, parts.next() orelse return error.Malformed), opts);
    const claims = try std.json.parseFromSliceLeaky(Claims, a, try decode(&p, parts.next() orelse return error.Malformed), opts);
    const raw = parts.next() orelse return error.Malformed;
    if (parts.next() != null or (try decode(&sig, raw)).len != 64) return error.Malformed;
    if (!eq(head.alg, "ES256K") or !eq(head.typ, "JWT") or !eq(head.kid, "#atproto") or claims.exp <= now or claims.nbf > now or claims.iat > now + 30) return error.Denied;
    const method = switch (access) {
        .read => "app.bsky.feed.getFeedSkeleton",
        .reserve_replay => "io.zzstoatzz.porch.reserveReplay",
        .review => "io.zzstoatzz.porch.review",
        .provision => |lxm| lxm,
        .feedback => @import("feedback.zig").method,
    };
    if (!eq(claims.lxm, method)) return error.Denied;
    if (!eq(claims.aud, "did:web:feed.zzstoatzz.io") and !eq(claims.aud, "did:web:feed.zzstoatzz.io#bsky_fg")) return error.Denied;
    for (members) |member| {
        if (!eq(member.did, claims.iss)) continue;
        var bytes: [33]u8 = undefined;
        if (member.key.len != 66) return error.Denied;
        _ = try std.fmt.hexToBytes(&bytes, member.key);
        const pk = try Ecdsa.PublicKey.fromSec1(&bytes);
        try Ecdsa.Signature.fromBytes(sig).verify(token[0 .. token.len - raw.len - 1], pk);
        return member.did;
    }
    return error.Denied;
}

fn testToken(a: std.mem.Allocator, pair: Ecdsa.KeyPair, claims: Claims) ![]const u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const json = try std.json.Stringify.valueAlloc(a, claims, .{});
    const payload = encoder.encode(try a.alloc(u8, encoder.calcSize(json.len)), json);
    const msg = try std.mem.concat(a, u8, &.{ "eyJhbGciOiJFUzI1NksifQ.", payload });
    const sig = (try pair.sign(msg, null)).toBytes();
    var buf: [128]u8 = undefined;
    return std.mem.concat(a, u8, &.{ "Bearer ", msg, ".", encoder.encode(&buf, &sig) });
}

test "signed requests require the feed generator audience and exact method" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pair = try Ecdsa.KeyPair.generateDeterministic(@splat(7));
    const hex = std.fmt.bytesToHex(pair.public_key.toCompressedSec1(), .lower);
    const pk = &[_]Member{.{ .did = owner, .key = &hex }};
    var c: Claims = .{ .iss = owner, .aud = "did:web:feed.zzstoatzz.io", .lxm = @import("feedback.zig").method, .exp = 150 };
    const write = try testToken(a, pair, c);
    _ = try check(a, write, 100, .feedback, pk);
    try std.testing.expectError(error.Denied, check(a, write, 100, .read, pk));
    try std.testing.expectError(error.Denied, check(a, write, 150, .feedback, pk));
    c.iss = "did:plc:other";
    try std.testing.expectError(error.Denied, check(a, try testToken(a, pair, c), 100, .feedback, pk));
    c.iss = owner;
    c.lxm = "app.bsky.feed.getFeedSkeleton";
    for ([_][]const u8{ "did:web:feed.zzstoatzz.io", "did:web:feed.zzstoatzz.io#bsky_fg" }) |aud| {
        c.aud = aud;
        const read = try testToken(a, pair, c);
        _ = try check(a, read, 100, .read, pk);
        try std.testing.expectError(error.Denied, check(a, read, 100, .feedback, pk));
    }
    for ([_][]const u8{ "did:web:api.bsky.app", "did:web:api.bsky.app#bsky_appview", "did:web:other.example" }) |aud| {
        c.aud = aud;
        for ([_][]const u8{ "app.bsky.feed.getFeed", "app.bsky.feed.getFeedSkeleton" }) |method| {
            c.lxm = method;
            try std.testing.expectError(error.Denied, check(a, try testToken(a, pair, c), 100, .read, pk));
        }
    }
    c.aud = "did:web:feed.zzstoatzz.io";
    c.lxm = "app.bsky.feed.getFeed";
    try std.testing.expectError(error.Denied, check(a, try testToken(a, pair, c), 100, .read, pk));
}
