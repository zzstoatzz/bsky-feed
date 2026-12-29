//! A last-good local snapshot. Reading a page never makes a network request.
const std = @import("std");
const z = @import("zeldi");
const feed = @import("feed.zig");
const snapshot = "porch/v1";
const Item = struct { post: []const u8, stamp: i64 };
const Post = struct { post: []const u8 };

export fn on_start(_: u32, _: u32) i32 {
    z.setAlarm(z.now() + 100);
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

fn refresh() !void {
    const res = try z.fetch(.{ .url = "https://porch-feed.n8-3e9.workers.dev/snapshot" });
    if (res.status != 200) return error.Unavailable;
    _ = try parse(res.body);
    if (try z.get(snapshot)) |old| if (std.mem.eql(u8, old, res.body)) return;
    try z.put(snapshot, res.body);
}

export fn on_alarm() i32 {
    z.resetArena();
    z.setAlarm(z.now() + 120_000);
    refresh() catch |err| z.logf("porch refresh: {t}", .{err});
    return 0;
}

export fn on_fetch(ptr: u32, len: u32) u64 {
    return page(z.Request.parse(z.input(ptr, len))) catch z.respond(500, "text/plain", "feed unavailable");
}

fn page(req: z.Request) !u64 {
    const rows = try parse(try z.get(snapshot) orelse "[]");
    const limit = feed.parseLimit(req.param("limit"));
    const cursor = feed.parseCursor(req.param("cursor")) catch return z.respond(400, "text/plain", "invalid cursor");
    var posts: [feed.max_limit]Post = undefined;
    var n: usize = 0;
    var last: i64 = 0;
    for (rows) |row| {
        if (row.stamp < (z.now() - 72 * 3600000) * 1000) break;
        switch (cursor) {
            .eof => break,
            .start => {},
            .at => |c| if (row.stamp > c.indexed_at_ms or (row.stamp == c.indexed_at_ms and std.mem.order(u8, row.post, c.cid) != .lt)) continue,
        }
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
