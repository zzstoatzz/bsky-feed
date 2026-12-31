//! A last-good local snapshot. Reading a page never makes a network request.
const std = @import("std");
const z = @import("zeldi");
const feed = @import("feed.zig");
const authn = @import("owner.zig");
const Str = []const u8;
const collector = @import("collector.zig");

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

export fn on_alarm() i32 {
    z.resetArena();
    const delay = collector.alarm() catch |err| {
        z.logf("rosy alarm: {t}", .{err});
        z.put("fault", @errorName(err)) catch {};
        @import("trusted.zig").number("fault-time", z.now()) catch {};
        z.setAlarm(z.now() + 15000);
        return 0;
    };
    z.setAlarm(z.now() + delay);
    return 0;
}
export fn on_events(ptr: u32, len: u32, flags: u32) i32 {
    collector.events(z.input(ptr, len), flags & z.events_last != 0) catch |err| {
        z.logf("rosy stream: {t}", .{err});
        return -1;
    };
    return 0;
}
export fn on_connect() u64 {
    z.resetArena();
    return collector.connect() catch 0;
}
export fn on_start(_: u32, _: u32) i32 {
    collector.start() catch return -1;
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

// Provisioning and grant renewals, bound to the exact bytes by the owner's PDS signature.
fn provision(req: z.Request) !u64 {
    if (!std.mem.eql(u8, req.method, "POST") or req.body.len > 1024 * 1024) return error.Invalid;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(req.body, &digest, .{});
    const lxm = try std.fmt.allocPrint(z.arena, "io.zzstoatzz.porch.provision.h{x}.h{x}", .{ digest[0..16], digest[16..] });
    const pinned = [_]authn.Member{.{ .did = authn.owner, .key = "02d21b4f63ba4fe42a32fed2f86f16068b4179a598fbc63cbdd5e337c232b38459" }};
    _ = try authn.check(z.arena, req.header("authorization") orelse return error.Invalid, @divTrunc(z.now(), 1000), .{ .provision = lxm }, &pinned);
    try collector.bootstrap(req.body);
    return z.respond(200, "text/plain", "ok");
}
export fn on_fetch(ptr: u32, len: u32) u64 {
    const req = z.Request.parse(z.input(ptr, len));
    if (std.mem.eql(u8, req.path, "/porch/provision")) return provision(req) catch z.respond(403, "text/plain", "denied");
    const auth = req.header("authorization") orelse "";
    if (auth.len == 0) return denied();
    const writing = std.mem.eql(u8, req.path, feedback.path);
    const members = roster() catch return z.respondJson(503, .{ .@"error" = "Unavailable", .message = "rosy couldn’t check group membership. Please try again in a few minutes." });
    if (std.mem.eql(u8, req.path, "/porch/reserveReplay")) {
        if (!std.mem.eql(u8, req.method, "POST")) return denied();
        const who = authn.check(z.arena, auth, @divTrunc(z.now(), 1000), .reserve_replay, members) catch return denied();
        if (!std.mem.eql(u8, who, authn.owner)) return denied();
        return collector.reserveReplay() catch z.respond(500, "text/plain", "unavailable");
    }
    if (std.mem.eql(u8, req.path, "/porch/review")) {
        const who = authn.check(z.arena, auth, @divTrunc(z.now(), 1000), .review, members) catch return denied();
        if (!std.mem.eql(u8, who, authn.owner)) return denied();
        return collector.review() catch z.respond(503, "text/plain", "unavailable");
    }
    const did = authn.check(z.arena, auth, @divTrunc(z.now(), 1000), if (writing) .feedback else .read, members) catch return denied();
    if (writing) return interact(req, did) catch z.respondJson(500, .{ .@"error" = "InternalServerError" });
    return page(req, did) catch z.respond(500, "text/plain", "feed unavailable");
}
fn denied() u64 {
    return z.respondJson(401, .{ .@"error" = "AuthenticationRequired", .message = "rosy is invite-only. Switch to an account that belongs to trusted.groups.waow.tech." });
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
    if (try z.get(active) == null) {
        try z.put(active, "1");
        // Start building this member's first page immediately after returning.
        z.setAlarm(z.now() + 1);
    }
    const limit = feed.parseLimit(req.param("limit"));
    const cursor = feed.parseCursor(req.param("cursor")) catch return z.respond(400, "text/plain", "invalid cursor");
    var posts: [feed.max_limit]Post = undefined;
    var n: usize = 0;
    var last: i64 = 0;
    // A maximal timestamp also lets limit=1 continue with the first real post.
    if (cursor == .start and try collector.exhausted()) {
        posts[0] = .{ .post = collector.notice };
        last = std.math.maxInt(i64);
        n = 1;
    }
    const earliest = cutoff();
    for (rows) |row| {
        if (row.stamp < earliest) break;
        if (std.mem.eql(u8, row.post, collector.notice)) continue;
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
