//! One shared queue of public posts. Graphs and pages stay per DID.
const std = @import("std");
const z = @import("zeldi");
const auth = @import("owner.zig");
const t = @import("trusted.zig");
const Item = @import("feedback.zig").Item;
const a = z.arena;
const Str = []const u8;
const Set = std.StringHashMapUnmanaged(void);
const fmt = t.fmt;
const json = t.json;
const decode = t.decode;
const hour = 3600000;
const day = 24 * hour;
// Cellar supports the empty subscription reconnect request ahead of our pinned guest SDK.
extern "zeldi" fn subscribe(ptr: [*]const u8, len: u32) i32;
const stream = "wss://stream.waow.tech/subscribe?wantedCollections=app.bsky.feed.post";
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
pub fn start() !void {
    try z.subscribe(.{ .url = stream, .batch_ms = 3000 });
    z.setAlarm(z.now() + 1000);
}
pub fn connect() !u64 {
    // Old batches may still arrive between requesting a reconnect and this callback.
    // Apply the rewind here, when the old socket has actually closed.
    var cursor = try t.num("cursor");
    const rewind = try t.num("rewind");
    if (rewind > 0) {
        if (cursor == 0 or cursor > rewind) cursor = rewind;
        try t.number("cursor", cursor);
        try z.del("rewind");
    }
    if (cursor == 0) return z.output(stream);
    return z.output(try fmt(stream ++ "&cursor={d}", .{@max(cursor - 10000000, (z.now() - hour) * 1000)}));
}
const Event = struct {
    did: Str,
    time_us: i64,
    kind: Str,
    commit: ?struct {
        operation: Str,
        collection: Str,
        rkey: Str,
        record: ?struct {
            text: Str = "",
            reply: ?struct {} = null,
            embed: ?struct { @"$type": Str = "" } = null,
            labels: ?struct { values: []const struct {} = &.{} } = null,
        } = null,
    } = null,
};
const Decision = enum { pending, removed, keep, skip, unsure };
const Row = struct { uri: Str, did: Str, stamp: i64, body: ?Str = null, decision: Decision, attempts: u8 = 0, model: ?Str = null, prompt: ?u8 = null };
fn event(line: Str, allowed: Set) !void {
    // The usual Jetstream encoding starts with the author. Verify it again after parsing.
    const prefix = "{\"did\":\"";
    if (std.mem.startsWith(u8, line, prefix)) {
        const rest = line[prefix.len..];
        if (std.mem.indexOfScalar(u8, rest, '"')) |end| if (!allowed.contains(rest[0..end])) return;
    }
    const e = decode(Event, line) catch return;
    if (!allowed.contains(e.did) or !eq(e.kind, "commit") or e.time_us < (z.now() - day) * 1000 or e.time_us > (z.now() + 60000) * 1000) return;
    const c = e.commit orelse return;
    if (!eq(c.collection, "app.bsky.feed.post") or c.rkey.len == 0 or c.rkey.len > 512 or std.mem.indexOfNone(u8, c.rkey, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._:~") != null) return;
    const uri = try fmt("at://{s}/app.bsky.feed.post/{s}", .{ e.did, c.rkey });
    if (eq(uri, notice)) return;
    const k = try fmt("post/{s}", .{uri});
    if (try z.get(k)) |old| if ((try decode(Row, old)).stamp >= e.time_us) return;
    var row = Row{ .uri = uri, .did = e.did, .stamp = e.time_us, .decision = .removed };
    if (c.record) |r| {
        const text = std.mem.trim(u8, r.text, " \r\n\t");
        if ((eq(c.operation, "create") or eq(c.operation, "update")) and text.len > 0 and text.len <= 650 and r.reply == null and (r.labels == null or r.labels.?.values.len == 0) and (r.embed == null or !std.mem.startsWith(u8, r.embed.?.@"$type", "app.bsky.embed.record"))) {
            row.body = text;
            row.decision = .pending;
        }
    }
    try z.put(k, try json(row));
    try z.put("dirty", "1");
}
fn set(raw: Str) !Set {
    var result: Set = .empty;
    for (try decode([]const Str, raw)) |did| try result.put(a, did, {});
    return result;
}
var union_cache: @import("authors.zig") = .{ .allocator = std.heap.wasm_allocator };
pub fn events(chunk: Str, last: bool) !void {
    if (z.now() - try t.num("roster-time") > 720000) return;
    const allowed = try union_cache.get(a, try z.get("union") orelse return);
    var lines = std.mem.splitScalar(u8, chunk, '\n');
    var tail: Str = "";
    while (lines.next()) |line| if (line.len != 0) {
        try event(line, allowed);
        tail = line;
    };
    if (last and tail.len != 0) {
        const end = decode(struct { time_us: i64 }, tail) catch return;
        if (end.time_us <= z.now() * 1000 + 60000000 and end.time_us > try t.num("cursor") + 30000000) try t.number("cursor", end.time_us);
    }
}
const Viewer = struct { did: Str, graph: Set };
fn viewers() ![]Viewer {
    var out: std.ArrayList(Viewer) = .empty;
    for (try decode([]auth.Member, try z.get("roster") orelse "[]")) |m| {
        if (!eq(m.did, auth.owner) and try z.get(try fmt("active/{s}", .{m.did})) == null) continue;
        const raw = try z.get(try fmt("graph/{s}", .{m.did})) orelse "[]";
        try out.append(a, .{ .did = m.did, .graph = try set(raw) });
    }
    return out.items;
}
// Fetch one page per alarm. Publish a graph only once its last page arrives.
fn graph(did: Str) !void {
    const key = try fmt("building/{s}", .{did});
    const Partial = struct { cursor: Str, dids: []const Str, started: i64 };
    var p = try decode(Partial, try z.get(key) orelse "{\"cursor\":\"\",\"dids\":[],\"started\":0}");
    if (p.started < z.now() - hour) p = .{ .cursor = "", .dids = &.{}, .started = z.now() };
    const suffix = if (p.cursor.len == 0) "" else try fmt("&cursor={s}", .{try @import("zat").oauth.percentEncodeAlloc(a, p.cursor)});
    const url = try fmt("https://public.api.bsky.app/xrpc/app.bsky.graph.getFollows?actor={s}&limit=100{s}", .{ did, suffix });
    const res = try z.fetch(.{ .url = url });
    if (res.status != 200) return error.GraphUnavailable;
    const page = try decode(struct { cursor: ?Str = null, follows: []const struct { did: Str, labels: []const struct {} = &.{} } }, res.body);
    var list: std.ArrayList(Str) = .empty;
    try list.appendSlice(a, p.dids);
    for (page.follows) |f| if (f.labels.len == 0) try list.append(a, f.did);
    if (page.cursor) |c| {
        if (eq(p.cursor, c) or list.items.len > 25000) return error.InvalidPage;
        try z.put(key, try json(Partial{ .started = p.started, .cursor = c, .dids = list.items }));
    } else {
        try z.put(try fmt("graph/{s}", .{did}), try json(list.items));
        try t.number(try fmt("refresh/{s}", .{did}), z.now() + hour);
        try z.del(key);
        try z.put("dirty", "1");
    }
}
const Budget = struct { day: i64, calls: i64, tokens: i64 };
// The old "budget" counts milli-neurons. Never spend or reset it on a switch.
fn currentBudget() !Budget {
    if (try z.get("jev-budget")) |raw| return decode(Budget, raw);
    if (try z.get("budget") == null) return error.NoBudget;
    return .{ .day = @divFloor(z.now(), day), .calls = 0, .tokens = 0 };
}
// Fixed question plus <=650 bytes of state, with headroom for provider framing.
const reservation = 4_096;
// Shared across all members. Calls remain a usage metric only.
const daily_tokens = 500_000;
const opening_tokens = 12_000;
const last_dispatch = day - 60_000;
fn allowance(elapsed: i64) i64 {
    // Release continuously, carrying unused capacity forward within the UTC day.
    return opening_tokens + @divFloor((daily_tokens - opening_tokens) * @min(elapsed, last_dispatch), last_dispatch);
}
pub const notice = "at://did:plc:3cr6uc547ot7j3nysnxmnrsl/app.bsky.feed.post/3n5u3esixc224";
pub fn exhausted() !bool {
    const b = try decode(Budget, try z.get("jev-budget") orelse return false);
    return b.day == @divFloor(z.now(), day) and b.tokens + reservation > daily_tokens;
}
// Charge an offline replay once. It can only consume capacity, never refund it.
// Require an active ledger so a replay cannot initialize or roll over the day.
pub fn reserveReplay() !u64 {
    const today = @divFloor(z.now(), day);
    var b = try currentBudget();
    const amount = 24_000;
    if (b.day != today or try t.num("replay-budget-day") >= today or b.tokens > daily_tokens - amount)
        return z.respond(409, "text/plain", "unavailable");
    b.tokens += amount;
    try z.put("jev-budget", try json(b));
    try t.number("replay-budget-day", today);
    try z.commit();
    return z.respondJson(200, .{ .day = today, .reserved = amount });
}
fn classify(row: *Row, starter: ?*const Starter) !void {
    // Commit the maximum cost before dispatch. A timeout keeps the full reservation.
    const now = z.now();
    const elapsed = @mod(now, day);
    if (elapsed > last_dispatch or now < try t.num("inference-retry")) return;
    var b = try currentBudget();
    const today = @divFloor(now, day);
    if (b.day > today) return;
    if (b.day < today) b = .{ .day = today, .calls = 0, .tokens = 0 };
    if (b.tokens + reservation > allowance(elapsed)) return;
    b.calls += 1;
    b.tokens += reservation;
    row.attempts += 1;
    if (starter) |first| try t.number(first.key, first.left - 1);
    const key = try fmt("post/{s}", .{row.uri});
    try z.put("jev-budget", try json(b));
    try z.put(key, try json(row.*));
    // Persist the retry delay with the charge, including if the host aborts a fetch.
    const delay = @min(900_000, @max(60_000, 2 * try t.num("inference-delay")));
    try t.number("inference-delay", delay);
    try t.number("inference-retry", now + delay);
    try z.commit();
    const token = try z.get("inference") orelse return error.NotConnected;
    const res = try z.fetch(.{ .method = "POST", .url = "https://porch-granite.n8-3e9.workers.dev/classify/jev", .headers = &.{ .{ .name = "authorization", .value = try fmt("Bearer {s}", .{token}) }, .{ .name = "content-type", .value = "text/plain; charset=utf-8" } }, .body = row.body.? });
    if (res.status != 200) return error.InferenceUnavailable;
    const result = try decode(struct { decision: Decision, tokens: i64, prompt: ?u8 = null }, res.body);
    if (result.tokens > reservation) {
        // A change in provider accounting must stop further dispatches today.
        b.tokens = daily_tokens;
        try z.put("jev-budget", try json(b));
        try z.commit();
        return error.ReservationExceeded;
    }
    if (result.tokens <= 0 or (result.decision != .keep and result.decision != .skip)) return error.InvalidResult;
    try z.del("inference-retry");
    try z.del("inference-delay");
    b.tokens += result.tokens - reservation;
    try z.put("jev-budget", try json(b));
    row.decision = result.decision;
    row.model = "jev-1.16.0";
    row.prompt = result.prompt;
    row.body = null;
    try z.put(key, try json(row.*));
    try z.put("dirty", "1");
}
fn newer(_: void, x: Item, y: Item) bool {
    if (x.stamp != y.stamp) return x.stamp > y.stamp;
    return std.mem.order(u8, x.post, y.post) == .gt;
}
// The host can return a partial page even below the requested row limit.
fn entries(prefix: Str, end: Str) ![]const z.Entry {
    var list: std.ArrayList(z.Entry) = .empty;
    var from = prefix;
    while (true) {
        const page = try z.scan(.{ .start = from, .end = end, .limit = 512 });
        try list.appendSlice(a, page.entries);
        if (!page.more) return list.items;
        if (page.entries.len == 0) return error.EmptyScanPage;
        // kv_scan starts inclusively. Advance past this exact key, retaining extensions.
        from = try std.mem.concat(a, u8, &.{ page.entries[page.entries.len - 1].key, "\x00" });
    }
}
const lookback = 15 * 60000;
const Starter = struct { graph: Set, end: i64, key: Str, left: i64, best: ?Row = null };

// Reuse the existing subscription. Simultaneous activations need only one rewind.
// Store the rewind with the markers so a restart resumes unfinished replay.
fn backfill(users: []Viewer) ![]Starter {
    const now = z.now();
    var starters: std.ArrayList(Starter) = .empty;
    var rewind: i64 = 0;
    for (users) |user| {
        if (user.graph.count() == 0) continue;
        const key = try fmt("backfilled/{s}", .{user.did});
        const slots = try fmt("starter/{s}", .{user.did});
        var end = try t.num(key);
        if (end == 0) {
            end = now;
            try t.number(key, now);
            try t.number(slots, 2);
        }
        if (end + 2 * lookback <= now) continue;
        const marker = try fmt("rewound/{s}", .{user.did});
        if (try z.get(marker) == null) {
            const earliest = (end - lookback) * 1000;
            rewind = if (rewind == 0) earliest else @min(rewind, earliest);
            try z.put(marker, "1");
        }
        const left = try t.num(slots);
        if (left > 0) try starters.append(a, .{ .graph = user.graph, .end = end * 1000, .key = slots, .left = left });
    }
    if (rewind > 0 or try z.get("replay") != null) {
        if (rewind > 0) {
            const pending = try t.num("rewind");
            try t.number("rewind", if (pending == 0) rewind else @min(pending, rewind));
        }
        if (subscribe("".ptr, 0) != 0) {
            try z.put("replay", "1");
            return error.ReconnectFailed;
        }
        try z.del("replay");
    }
    return starters.items;
}
fn build(users: []Viewer) !void {
    var all: Set = .empty;
    var ids: std.ArrayList(Str) = .empty;
    for (users) |user| {
        var it = user.graph.keyIterator();
        while (it.next()) |did| if (!(try all.getOrPut(a, did.*)).found_existing) try ids.append(a, did.*);
    }
    const combined = try json(ids.items);
    if (!eq(combined, try z.get("union") orelse "")) try z.put("union", combined);
    const starters = try backfill(users);
    var kept: std.ArrayList(Row) = .empty;
    var candidate: ?Row = null;
    for (try entries("post/", "post0")) |entry| {
        const r = try decode(Row, entry.value);
        if (eq(r.uri, notice) or !all.contains(r.did) or r.stamp < (z.now() - if (r.decision == .pending or r.decision == .removed) @as(i64, day) else 3 * day) * 1000) {
            try z.del(entry.key);
            continue;
        }
        if (r.decision == .keep) try kept.append(a, r);
        if (r.decision != .pending or r.attempts >= 3) continue;
        if (candidate == null or r.stamp > candidate.?.stamp) candidate = r;
        for (starters) |*first| {
            if (r.stamp >= first.end or r.stamp < first.end - lookback * 1000 or !first.graph.contains(r.did)) continue;
            if (first.best == null or r.stamp > first.best.?.stamp) first.best = r;
        }
    }
    if (try z.get("dirty") != null) {
        for (users) |user| {
            var items: std.ArrayList(Item) = .empty;
            for (kept.items) |r| if (user.graph.contains(r.did)) try items.append(a, .{ .post = r.uri, .stamp = r.stamp });
            std.mem.sort(Item, items.items, {}, newer);
            try z.put(try fmt("page/{s}", .{user.did}), try json(items.items[0..@min(400, items.items.len)]));
        }
        try z.del("dirty");
    }
    // Let the replay catch up with edits and deletes before spending a slot.
    if (starters.len > 0 and (try z.get("rewind") != null or try t.num("cursor") < (z.now() - 60000) * 1000)) return;
    var priority: ?*Starter = null;
    for (starters) |*first| {
        if (first.best != null and (priority == null or first.left > priority.?.left)) priority = first;
    }
    if (priority) |first| return classify(&first.best.?, first);
    if (candidate) |*r| try classify(r, null);
}
pub fn alarm() !i64 {
    const now = z.now();
    if (try z.get("grant") == null) return 30000;
    const age = now - try t.num("roster-time");
    if (now >= try t.num("check") and (age >= 300000 or try z.get("verify") != null)) {
        const done = t.step() catch |err| {
            const delay = @min(300000, @max(30000, 2 * try t.num("backoff")));
            try t.number("backoff", delay);
            try t.number("check", now + delay);
            return err;
        };
        if (done) {
            try z.put("dirty", "1");
            try t.number("backoff", 0);
        }
        return 1500;
    }
    if (age > 720000) return 15000;
    const users = try viewers();
    for (users) |v| {
        const next = try fmt("refresh/{s}", .{v.did});
        if (try t.num(next) <= now) {
            graph(v.did) catch |err| {
                try t.number(next, now + 300000);
                return err;
            };
            return 1500;
        }
    }
    try build(users);
    try t.number("tick", now);
    return if (try z.get("dirty") != null) 3000 else 30000;
}
pub const Seed = struct {
    grant: t.Session,
    entropy: Str,
    inference: Str,
    budget: Budget,
    cursor: i64,
    viewers: []const struct { did: Str, follows: Str, refreshed: i64 },
    posts: []const Row,
};
pub fn bootstrap(data: Str) !void {
    if (try z.get("grant") != null) {
        // Reconnecting replaces only the grant. It cannot reset the budget.
        const update = try decode(struct { grant: t.Session, renewed: i64 }, data);
        if (update.renewed < z.now() - 120000 or update.renewed > z.now() + 30000 or update.renewed <= try t.num("renewed")) return error.Stale;
        try t.number("renewed", update.renewed);
        try z.put("grant", try json(update.grant));
        for ([_]Str{ "credential", "as-nonce", "rs-nonce", "check", "backoff", "verify" }) |k| try z.del(k);
        z.setAlarm(z.now() + 1000);
        return;
    }
    const seed = try decode(Seed, data);
    const entropy = try @import("zat").jwt.base64UrlDecode(a, seed.entropy);
    if (entropy.len != 32 or seed.budget.day != @divFloor(z.now(), day) or seed.inference.len != 64) return error.BadSeed;
    try z.put("entropy", entropy);
    try z.put("replay", "1");
    try z.put("inference", seed.inference);
    try z.put("jev-budget", try json(seed.budget));
    try t.number("cursor", seed.cursor);
    for (seed.viewers) |v| {
        try z.put(try fmt("graph/{s}", .{v.did}), v.follows);
        try t.number(try fmt("refresh/{s}", .{v.did}), v.refreshed + hour);
    }
    for (seed.posts) |r| try z.put(try fmt("post/{s}", .{r.uri}), try json(r));
    try z.put("dirty", "1");
    try z.put("grant", try json(seed.grant));
    try z.put("verify", "{\"ids\":[],\"verified\":[],\"started\":0}");
    z.setAlarm(z.now() + 1000);
}
pub fn review() !u64 {
    const graph_set = try set(try z.get("graph/" ++ auth.owner) orelse "[]");
    const Summary = struct { uri: Str, stamp: i64, decision: Decision, model: ?Str, prompt: ?u8 };
    var rows: std.ArrayList(Summary) = .empty;
    for (try entries("post/", "post0")) |entry| {
        const r = try decode(Row, entry.value);
        if (graph_set.contains(r.did) and r.decision != .pending and r.decision != .removed) try rows.append(a, .{ .uri = r.uri, .stamp = r.stamp, .decision = r.decision, .model = r.model, .prompt = r.prompt });
    }
    // Review the publisher's own choices without reading the shared journal.
    const prefix = "feedback/v1/";
    const choices = try entries(prefix, "feedback/v10");
    const Vote = struct { hash: Str, choice: Str };
    var votes: std.ArrayList(Vote) = .empty;
    for (choices) |entry| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(entry.key[prefix.len..], &digest, .{});
        try votes.append(a, .{ .hash = try fmt("{x}", .{digest}), .choice = entry.value });
    }
    const body = try json(.{ .votes = votes.items, .rows = rows.items, .tick = try t.num("tick"), .cursor = try t.num("cursor"), .roster = try t.num("roster-time"), .refresh = try t.num("refresh/" ++ auth.owner), .budget = try currentBudget(), .last_fault = try z.get("fault"), .fault_time = try t.num("fault-time") });
    return z.respondHeaders(200, &.{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "cache-control", .value = "private, no-store" } }, body);
}
