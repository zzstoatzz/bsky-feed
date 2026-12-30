//! A last-good local snapshot. Reading a page never makes a network request.
const std = @import("std");
const z = @import("zeldi");
const feed = @import("feed.zig");
const authn = @import("owner.zig");
const Str = []const u8;
const Update = struct { members: ?[]authn.Member = null, viewer: ?Str = null, posts: ?[]Item = null };

fn namespaced(prefix: Str, did: Str) !Str {
    return std.mem.concat(z.arena, u8, &.{ prefix, did });
}
fn roster() ![]authn.Member {
    const stamp = try z.get("roster-time") orelse return error.Unavailable;
    if (z.now() - try std.fmt.parseInt(i64, stamp, 10) > 12 * 60_000) return error.Unavailable;
    return std.json.parseFromSliceLeaky([]authn.Member, z.arena, try z.get("roster") orelse return error.Unavailable, .{});
}

const feedback = @import("feedback.zig");
const Item = feedback.Item;
const Post = struct { post: []const u8, feedContext: Str = feedback.context };

export fn on_start(_: u32, _: u32) i32 {
    return 0;
}

fn parse(raw: []const u8) ![]Item {
    const rows = try std.json.parseFromSliceLeaky([]Item, z.arena, raw, .{});
    var last: i64 = std.math.maxInt(i64);
    for (rows) |row| {
        if (row.stamp > last or row.stamp <= 0 or !std.mem.startsWith(u8, row.post, "at://did:") or std.mem.indexOf(u8, row.post, "/app.bsky.feed.post/") == null) return error.InvalidSnapshot;
        last = row.stamp;
    }
    return rows;
}

const Ed = std.crypto.sign.Ed25519;
fn ingest(req: z.Request) !u64 {
    if (!std.mem.eql(u8, req.method, "POST") or req.body.len > 128 * 1024) return error.Invalid;
    const raw = req.header("x-porch-signature") orelse return error.Invalid;
    if (raw.len != 128) return error.Invalid;
    var sig: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&sig, raw);
    const nl = std.mem.indexOfScalar(u8, req.body, '\n') orelse return error.Invalid;
    const stamp = try std.fmt.parseInt(i64, req.body[0..nl], 10);
    const now = z.now();
    if (stamp < now - 120_000 or stamp > now + 30_000) return error.Stale;
    var pk: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&pk, "358bf6f818a5665e12745dfc7581289a712181701da30af1e95f9d0044fb62b5");
    try Ed.Signature.fromBytes(sig).verify(req.body, try Ed.PublicKey.fromBytes(pk));
    if (try z.get("last")) |last| if (stamp <= try std.fmt.parseInt(i64, last, 10)) return error.Stale;
    const body = req.body[nl + 1 ..];
    const update = try std.json.parseFromSliceLeaky(Update, z.arena, body, .{});
    try z.put("last", req.body[0..nl]);
    if (update.members) |members| {
        var active: std.ArrayList(Str) = .empty;
        for (members) |m| {
            if (!std.mem.startsWith(u8, m.did, "did:plc:") or m.did.len != 32 or m.key.len != 66) return error.Invalid;
            if (std.mem.eql(u8, m.did, authn.owner) or (try z.get(try namespaced("active/", m.did))) != null)
                try active.append(z.arena, m.did);
        }
        try z.put("roster", try std.json.Stringify.valueAlloc(z.arena, members, .{}));
        try z.put("roster-time", req.body[0..nl]);
        return z.respondJson(200, .{ .active = active.items });
    }
    const did = update.viewer orelse return error.Invalid;
    const page_data = try std.json.Stringify.valueAlloc(z.arena, update.posts orelse return error.Invalid, .{});
    _ = try parse(page_data);
    try z.put(try namespaced("page/", did), page_data);
    return z.respond(200, "text/plain", "ok");
}

export fn on_fetch(ptr: u32, len: u32) u64 {
    const req = z.Request.parse(z.input(ptr, len));
    if (std.mem.eql(u8, req.path, "/porch/ingest")) return ingest(req) catch z.respond(403, "text/plain", "denied");
    const auth = req.header("authorization") orelse "";
    if (auth.len == 0) return denied();
    const writing = std.mem.eql(u8, req.path, feedback.path);
    const members = roster() catch return z.respondJson(503, .{ .@"error" = "Unavailable", .message = "Porch couldn’t check group membership. Please try again in a few minutes." });
    const did = authn.check(z.arena, auth, @divTrunc(z.now(), 1000), if (writing) .feedback else .read, members) catch return denied();
    if (writing) return interact(req, did) catch z.respondJson(500, .{ .@"error" = "InternalServerError" });
    return page(req, did) catch z.respond(500, "text/plain", "feed unavailable");
}
fn denied() u64 {
    return z.respondJson(401, .{ .@"error" = "AuthenticationRequired", .message = "Porch is invite-only. Switch to an account that belongs to trusted.groups.waow.tech." });
}

fn choiceKey(did: Str, post: Str) !Str {
    // Keep existing owner votes and their private review tooling intact.
    if (!std.mem.eql(u8, did, authn.owner)) return std.mem.concat(z.arena, u8, &.{ "feedback/v2/", did, "/", post });
    return std.mem.concat(z.arena, u8, &.{ "feedback/v1/", post });
}

fn cutoff() i64 {
    return (z.now() - 72 * 3600000) * 1000;
}

fn interact(req: z.Request, did: Str) !u64 {
    if (!std.mem.eql(u8, req.method, "POST")) return denied();
    const rows = try parse(try z.get(try namespaced("page/", did)) orelse "[]");
    const votes = feedback.collect(z.arena, req.body, rows, cutoff()) catch return z.respondJson(400, .{ .@"error" = "InvalidRequest" });
    var it = votes.iterator();
    while (it.next()) |vote| {
        try z.put(try choiceKey(did, vote.key_ptr.*), @tagName(vote.value_ptr.*));
    }
    return z.respond(200, "application/json", "{}");
}

fn page(req: z.Request, did: Str) !u64 {
    const rows = try parse(try z.get(try namespaced("page/", did)) orelse "[]");
    const active = try namespaced("active/", did);
    if (try z.get(active) == null) try z.put(active, "1");
    const limit = feed.parseLimit(req.param("limit"));
    const cursor = feed.parseCursor(req.param("cursor")) catch return z.respond(400, "text/plain", "invalid cursor");
    var posts: [feed.max_limit]Post = undefined;
    var n: usize = 0;
    var last: i64 = 0;
    const earliest = cutoff();
    for (rows) |row| {
        if (row.stamp < earliest) break;
        switch (cursor) {
            .eof => break,
            .start => {},
            .at => |c| if (row.stamp > c.indexed_at_ms or (row.stamp == c.indexed_at_ms and std.mem.order(u8, row.post, c.cid) != .lt)) continue,
        }
        if (try z.get(try choiceKey(did, row.post))) |choice| if (std.mem.eql(u8, choice, "less")) continue;
        if (n == limit) {
            const next = try std.fmt.allocPrint(z.arena, "{d}::{s}", .{ last, posts[n - 1].post });
            return z.respondJson(200, .{ .feed = posts[0..n], .cursor = next });
        }
        posts[n] = .{ .post = row.post };
        last = row.stamp;
        n += 1;
    }
    return z.respondJson(200, .{ .feed = posts[0..n] });
}
