import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

test("serve cached pages across inserts and failed refreshes", async () => {
  const stamp = Date.now() * 1000;
  const item = (id, stamp) => ({
    post: "at://did:plc:example/app.bsky.feed.post/" + id,
    stamp,
  });
  let cache,
    reply,
    fetches = 0;
  const memory = () => Buffer.from(cell.memory.buffer);
  const { instance } = await WebAssembly.instantiate(
    readFileSync("../zig-out/cells/porch.wasm"),
    {
      zeldi: {
        now: () => BigInt(stamp / 1000),
        log() {},
        set_alarm() {},
        kv_get(a, b, out, cap) {
          if (!cache) return -1n;
          if (cache.length <= cap) cache.copy(memory(), out);
          return BigInt(cache.length);
        },
        kv_put(a, b, ptr, len) {
          cache = Buffer.from(memory().subarray(ptr, ptr + len));
          return 0;
        },
        fetch() {
          fetches++;
          return BigInt(reply.length);
        },
        fetch_read(ptr) {
          reply.copy(memory(), ptr);
          return BigInt(reply.length);
        },
      },
    },
  );
  const cell = instance.exports;
  function refresh(rows) {
    reply = Buffer.from(
      "200\ncontent-type: application/json\n\n" + JSON.stringify(rows),
    );
    cell.on_alarm();
  }
  function page(query) {
    const req = Buffer.from(
      "GET /xrpc/app.bsky.feed.getFeedSkeleton?" + query + "\n\n",
    );
    const ptr = cell.alloc(req.length);
    req.copy(memory(), ptr);
    const out = cell.on_fetch(ptr, req.length),
      start = Number(out >> 32n);
    return JSON.parse(
      memory()
        .subarray(start, start + Number(out & 0xffffffffn))
        .toString()
        .split("\n\n")[1],
    );
  }
  const rows = [
    item("b", stamp),
    item("a", stamp),
    item("old", stamp - 73 * 3600000000),
  ];
  refresh(rows);
  const first = page("limit=1");
  assert.equal(first.feed[0].post, rows[0].post);
  refresh([item("c", stamp + 1), ...rows]);
  refresh({ error: "unavailable" });
  assert.deepEqual(page("cursor=" + encodeURIComponent(first.cursor)), {
    feed: [{ post: rows[1].post }],
  });
  assert.equal(fetches, 3);
});
