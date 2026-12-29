//! Only the owner's PDS signing key can grant read access. Pin the public
//! #atproto key so verification is offline. Refresh on DID key rotation.
const std = @import("std");
const Ecdsa = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
const owner = "did:plc:xbtmt2zjwlrfegqvch7fboei";
const key = std.fmt.hexToBytes;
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

pub fn check(a: std.mem.Allocator, auth: []const u8, now: i64) !void {
    var pk: [33]u8 = undefined;
    _ = try key(&pk, "02d21b4f63ba4fe42a32fed2f86f16068b4179a598fbc63cbdd5e337c232b38459");
    try verify(a, auth, now, try Ecdsa.PublicKey.fromSec1(&pk));
}
fn verify(a: std.mem.Allocator, auth: []const u8, now: i64, pk: Ecdsa.PublicKey) !void {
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
    if (!eq(head.alg, "ES256K") or !eq(head.typ, "JWT") or !eq(head.kid, "#atproto") or !eq(claims.iss, owner) or claims.exp <= now or claims.nbf > now or claims.iat > now + 30) return error.Denied;
    const direct = eq(claims.lxm, "app.bsky.feed.getFeedSkeleton") and (eq(claims.aud, "did:web:feed.zzstoatzz.io") or eq(claims.aud, "did:web:feed.zzstoatzz.io#bsky_fg"));
    // zds proxies getFeed to AppView, which forwards the PDS-signed JWT.
    const proxy = eq(claims.lxm, "app.bsky.feed.getFeed") and (eq(claims.aud, "did:web:api.bsky.app") or eq(claims.aud, "did:web:api.bsky.app#bsky_appview"));
    if (!direct and !proxy) return error.Denied;
    try Ecdsa.Signature.fromBytes(sig).verify(token[0 .. token.len - raw.len - 1], pk);
}
