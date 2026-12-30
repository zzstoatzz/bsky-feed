//! The native client mixes passive telemetry with explicit preferences.
//! Only retain the last explicit choice for a post in Porch's current snapshot.
const std = @import("std");
const Str = []const u8;
pub const method = "app.bsky.feed.sendInteractions";
pub const path = "/xrpc/" ++ method;
pub const uri = "at://did:plc:xbtmt2zjwlrfegqvch7fboei/app.bsky.feed.generator/porch";
pub const Item = struct { post: Str, stamp: i64 };
pub const max_bytes = 128 * 1024;
pub const Choice = enum { less, more };
pub const Votes = std.StringHashMapUnmanaged(Choice);
pub const context = "porch-v1";
const Interaction = struct { feedContext: ?Str = null, item: ?Str = null, event: ?Str = null };
const Input = struct { feed: ?Str = null, interactions: []const Interaction };

pub fn collect(a: std.mem.Allocator, body: Str, rows: []const Item, cutoff: i64) !Votes {
    if (body.len > max_bytes) return error.TooLarge;
    const input = try std.json.parseFromSliceLeaky(Input, a, body, .{ .ignore_unknown_fields = true });
    if (input.feed) |feed| {
        if (!std.mem.eql(u8, feed, uri)) return error.WrongFeed;
    }
    var votes: Votes = .empty;
    for (input.interactions) |interaction| {
        // Parfait echoes feedContext per item and omits the batch feed URI.
        if (input.feed == null and !std.mem.eql(u8, interaction.feedContext orelse "", context)) continue;
        const event = interaction.event orelse continue;
        const choice: Choice = if (std.mem.eql(u8, event, "app.bsky.feed.defs#requestLess")) .less else if (std.mem.eql(u8, event, "app.bsky.feed.defs#requestMore")) .more else continue;
        const post = interaction.item orelse continue;
        for (rows) |row| {
            if (row.stamp >= cutoff and std.mem.eql(u8, post, row.post)) {
                try votes.put(a, row.post, choice);
                break;
            }
        }
    }
    return votes;
}

test "ignore telemetry and foreign or expired posts, last explicit choice wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_]Item{ .{ .post = "a", .stamp = 5 }, .{ .post = "b", .stamp = 4 }, .{ .post = "c", .stamp = 3 }, .{ .post = "d", .stamp = 2 } };
    const body = try std.json.Stringify.valueAlloc(a, .{ .feed = uri, .interactions = .{
        .{ .item = "a", .event = "app.bsky.feed.defs#requestLess", .reqId = "ignore" },
        .{ .item = "b", .event = "app.bsky.feed.defs#requestLess" },
        .{ .item = "a", .event = "app.bsky.feed.defs#requestMore" },
        .{ .item = "c", .event = "app.bsky.feed.defs#interactionSeen" },
        .{ .item = "c", .event = "app.bsky.feed.defs#interactionLike" },
        .{ .item = "d", .event = "app.bsky.feed.defs#requestLess" },
        .{ .item = "other", .event = "app.bsky.feed.defs#requestMore" },
    } }, .{});
    const votes = try collect(a, body, &rows, 3);
    try std.testing.expectEqual(2, votes.count());
    try std.testing.expectEqual(Choice.more, votes.get("a").?);
    try std.testing.expectEqual(Choice.less, votes.get("b").?);
    try std.testing.expectError(error.WrongFeed, collect(a, "{\"feed\":\"other\",\"interactions\":[]}", &rows, 3));
}

test "a batch without a feed must identify Porch on each item" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_]Item{ .{ .post = "a", .stamp = 5 }, .{ .post = "b", .stamp = 4 } };
    const body = try std.json.Stringify.valueAlloc(a, .{ .interactions = .{
        .{ .event = "app.bsky.feed.defs#requestLess", .item = "a", .feedContext = context },
        .{ .event = "app.bsky.feed.defs#requestMore", .item = "b" },
        .{ .event = "app.bsky.feed.defs#requestMore", .item = "a", .feedContext = "another-feed" },
    } }, .{});
    const votes = try collect(a, body, &rows, 3);
    try std.testing.expectEqual(1, votes.count());
    try std.testing.expectEqual(Choice.less, votes.get("a").?);
}
