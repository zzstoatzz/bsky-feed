//! One derived membership set per Rosy instance. Always read the current
//! union from KV, including on replay. Only identical bytes can hit.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Set = std.StringHashMapUnmanaged(void);

const Cache = @This();
allocator: Allocator,
buffer: ?[]u8 = null,
authors: Set = .empty,

pub fn clear(self: *Cache) void {
    if (self.buffer) |buf| {
        self.allocator.free(buf);
        self.authors.deinit(self.allocator);
        self.* = .{ .allocator = self.allocator };
    }
}

pub fn get(self: *Cache, scratch: Allocator, raw: Str) !Set {
    if (self.buffer) |buf| if (std.mem.eql(u8, buf[0 .. buf.len / 2], raw)) return self.authors;
    self.clear();
    const ids = try std.json.parseFromSliceLeaky([]const Str, scratch, raw, .{});
    if (ids.len == 0) return .empty;
    if (ids.len <= 8192 and raw.len <= 256 * 1024) {
        if (self.remember(raw, ids)) return self.authors else |_| {}
    }
    // Oversized unions and cache allocation failures still use the full graph.
    var result: Set = .empty;
    for (ids) |id| try result.put(scratch, id, {});
    return result;
}

fn remember(self: *Cache, raw: Str, ids: []const Str) !void {
    // Decoded strings (including escapes) occupy at most the encoded length.
    // Both the bytes and every map key must survive a call arena reset.
    const buf = try self.allocator.alloc(u8, 2 * raw.len);
    errdefer self.allocator.free(buf);
    try self.authors.ensureTotalCapacity(self.allocator, @intCast(ids.len));
    @memcpy(buf[0..raw.len], raw);
    var at = raw.len;
    for (ids) |id| {
        const key = buf[at..][0..id.len];
        @memcpy(key, id);
        self.authors.putAssumeCapacity(key, {});
        at += id.len;
    }
    self.buffer = buf;
}

test "membership follows committed bytes through changes, replays and restarts" {
    var cache: Cache = .{ .allocator = std.testing.allocator };
    defer cache.clear();
    var rng = std.Random.DefaultPrng.init(0xceda);
    const random = rng.random();
    const names = [_]Str{ "did:plc:aa", "did:plc:ab", "did:web:a", "a\"b", "a\\b", "é", "" };
    var committed: u8 = 0;
    for (0..5000) |_| {
        const trial = random.int(u8);
        switch (random.uintLessThan(u8, 6)) {
            0 => cache.clear(),
            1, 2 => committed = trial,
            3 => {
                var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer scratch.deinit();
                _ = try cache.get(scratch.allocator(), "[\"uncommitted\"]");
            },
            else => {},
        }
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        var list: std.ArrayList(Str) = .empty;
        for (names, 0..) |name, i| {
            if (committed & (@as(u8, 1) << @intCast(i)) == 0) continue;
            try list.append(scratch.allocator(), name);
            if (committed & 128 != 0) try list.append(scratch.allocator(), name);
        }
        const raw = try std.json.Stringify.valueAlloc(scratch.allocator(), list.items, .{});
        const set = try cache.get(scratch.allocator(), raw);
        for (names, 0..) |name, i| try std.testing.expectEqual(committed & (@as(u8, 1) << @intCast(i)) != 0, set.contains(name));
        try std.testing.expect(!set.contains("uncommitted"));
    }
}

test "invalid union fails closed and capacity or allocation failure only disables caching" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var cache: Cache = .{ .allocator = std.testing.allocator };
    defer cache.clear();
    const raw = "[\"a\",\"\\u0062\"]";
    try std.testing.expect((try cache.get(a, raw)).contains("b"));
    try std.testing.expect((try cache.get(std.testing.failing_allocator, raw)).contains("a"));
    try std.testing.expectError(error.SyntaxError, cache.get(a, "[x]"));
    try std.testing.expect(cache.buffer == null);
    const many = try a.alloc(Str, 8193);
    @memset(many, "a");
    many[8192] = "z";
    try std.testing.expect((try cache.get(a, try std.json.Stringify.valueAlloc(a, many, .{}))).contains("z"));
    try std.testing.expect(cache.buffer == null);
    for (0..2) |i| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = i });
        var small: Cache = .{ .allocator = failing.allocator() };
        defer small.clear();
        try std.testing.expect((try small.get(a, raw)).contains("b"));
        try std.testing.expect(small.buffer == null);
    }
}
