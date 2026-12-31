import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import test from "node:test";
import { timingSafeEqual } from "node:crypto";
import worker from "./worker.mjs";

test("inference requires the gateway token and only accepts a bounded post", async (t) => {
  Object.defineProperty(crypto.subtle, "timingSafeEqual", {
    value: timingSafeEqual,
    configurable: true,
  });
  let calls = 0;
  const env = { INFERENCE_TOKEN: "private", TYPESAFE_API_KEY: "secret" };
  t.mock.method(globalThis, "fetch", async (url, opts) => {
    assert.equal(url, "https://api.typesafe.ai/v1/systemone");
    assert.equal(opts.headers.authorization, "Bearer secret");
    assert.equal(opts.redirect, "manual");
    const body = JSON.parse(opts.body);
    assert.deepEqual(Object.keys(body).sort(), ["model", "questions", "state"]);
    assert.equal(body.model, "jev-1.16.0");
    assert.equal(body.state, "hello");
    calls++;
    if (calls === 4) throw new Error("timeout");
    if (calls === 5) return Response.redirect("https://example.com/");
    const answers = { skip: { probabilities: { skip: calls === 1 ? 0.22 : 0.5 } } };
    return Response.json({ answers, usage: calls === 3 ? {} : { input_tokens: 400 } });
  });
  const post = (token, body, path = "/classify/jev") =>
    worker.fetch(
      new Request("https://worker" + path, {
        method: "POST",
        headers: { Authorization: "Bearer " + token },
        body,
      }),
      env,
    );
  assert.equal((await post("invalid", "hello")).status, 404);
  assert.equal((await post("private", "é".repeat(330))).status, 400);
  assert.equal((await post("private", "hello", "/classify")).status, 404);
  assert.equal(calls, 0);
  assert.deepEqual(await (await post("private", "hello")).json(), { decision: "keep", tokens: 400, prompt: 2 });
  assert.deepEqual(await (await post("private", "hello")).json(), { decision: "skip", tokens: 400, prompt: 2 });
  assert.equal((await post("private", "hello")).status, 502);
  assert.equal((await post("private", "hello")).status, 502);
  assert.equal((await post("private", "hello")).status, 502);
  assert.equal(calls, 5);
});

test("native replay, private graphs, durable reservation, caps and deletion", async () => {
  const owner = "did:plc:xbtmt2zjwlrfegqvch7fboei",
    b = "did:plc:" + "b".repeat(24),
    did = "did:plc:" + "c".repeat(24);
  const day = 20817;
  let now = day * 86400000 + 80000000;
  const kv = new Map();
  const put = (k, v) => kv.set(k, Buffer.from(JSON.stringify(v)));
  const get = (k) => JSON.parse(kv.get(k));
  put("grant", {});
  put("roster-time", now);
  put("roster", [
    { did: owner, key: "" },
    { did: b, key: "" },
  ]);
  put("active/" + b, 1);
  put("union", [did]);
  put("graph/" + owner, [did]);
  put("graph/" + b, [owner]);
  put("budget", { day, calls: 505, milli: 1498379 });
  put("refresh/" + owner, now + 3600000);
  put("refresh/" + b, now + 3600000);
  kv.set("inference", Buffer.from("test"));
  const bytes = () => Buffer.from(cell.memory.buffer),
    str = (p, n) => bytes().toString("utf8", p, p + n);
  let reconnects = 0,
    calls = 0,
    committed = 0,
    fail = false;
  const reply = Buffer.from('200\n\n{"decision":"keep","tokens":650,"prompt":2}');
  const { instance } = await WebAssembly.instantiate(readFileSync("../zig-out/cells/rosy.wasm"), {
    zeldi: {
      now: () => BigInt(now),
      log() {},
      set_alarm() {},
      subscribe(_, length) {
        assert.equal(length, 0);
        reconnects++;
        return 0;
      },
      kv_get(p, n, o, c) {
        const v = kv.get(str(p, n));
        if (!v) return -1n;
        v.copy(bytes(), o, 0, c);
        return BigInt(v.length);
      },
      kv_put(p, n, o, c) {
        kv.set(str(p, n), Buffer.from(bytes().subarray(o, o + c)));
        return 0;
      },
      kv_del(p, n) {
        kv.delete(str(p, n));
        return 0;
      },
      kv_commit() {
        committed = get("jev-budget").calls;
        return 0;
      },
      kv_scan(p, n, q, m, limit, flags, o, c) {
        const items = [Buffer.from([0])];
        // Force partial host pages even when the guest requests a higher limit.
        let count = 0;
        for (const [k, v] of [...kv].sort(([x], [y]) => (x < y ? -1 : 1)))
          if (k >= str(p, n) && k < str(q, m)) {
            if (++count > 2) {
              items[0][0] = 1;
              break;
            }
            const l = Buffer.alloc(8);
            l.writeUInt32LE(k.length);
            l.writeUInt32LE(v.length, 4);
            items.push(l.subarray(0, 4), Buffer.from(k), l.subarray(4), v);
          }
        const out = Buffer.concat(items);
        out.copy(bytes(), o, 0, c);
        return BigInt(out.length);
      },
      fetch(p, n) {
        assert.match(str(p, n), /^POST https:\/\/porch-granite.*\/classify/);
        assert.equal(committed, ++calls);
        return fail ? -2n : BigInt(reply.length);
      },
      fetch_read(p, n) {
        reply.copy(bytes(), p);
        return BigInt(n);
      },
    },
  });
  const cell = instance.exports;
  const event = (
    rkey,
    operation = "create",
    record = { text: "a quiet morning" },
    author = did,
    ageMs = 0,
  ) => {
    const buf = Buffer.from(
      JSON.stringify({
        did: author,
        time_us: (now - ageMs) * 1000,
        kind: "commit",
        commit: { collection: "app.bsky.feed.post", rkey, operation, record },
      }) + "\n",
    );
    const p = cell.alloc(buf.length);
    bytes().set(buf, p);
    assert.equal(cell.on_events(p, buf.length, 3), 0);
  };
  const tick = () => {
    assert.equal(cell.on_alarm(), 0);
  };
  put("cursor", now * 1000);
  tick();
  const rewind = (now - 15 * 60000) * 1000;
  assert.equal(get("rewind"), rewind);
  // A final old-socket batch can advance the normal checkpoint before on_connect.
  put("cursor", (now + 1000) * 1000);
  assert.equal(reconnects, 1); // two initial graphs, one subscription
  const out = cell.on_connect();
  assert.ok(str(Number(out >> 32n), Number(out & 0xffffffffn)).endsWith("&cursor=" + (rewind - 10000000)));
  assert.equal(get("cursor"), rewind);
  assert.equal(kv.has("rewind"), false);
  event("foreign", "create", { text: "no" }, b);
  for (const [i, r] of [
    { reply: {} },
    { labels: { values: [{}] } },
    { embed: { $type: "app.bsky.embed.recordWithMedia" } },
    { text: "a".repeat(651) },
  ].entries())
    event("excluded" + i, "create", { text: "no", ...r });
  tick();
  assert.equal(calls, 0);
  event("one");
  tick();
  event("one");
  tick();
  assert.equal(calls, 1);
  assert.equal(get("post/" + get("page/" + owner)[0].post).model, "jev-1.16.0");
  assert.equal(get("post/" + get("page/" + owner)[0].post).prompt, 2);
  assert.equal(get("budget").milli, 1498379);
  assert.equal(get("jev-budget").tokens, 650);
  assert.equal(get("page/" + owner).length, 1);
  assert.deepEqual(get("page/" + b), []);
  now++;
  event("one", "delete", null);
  tick();
  assert.deepEqual(get("page/" + owner), []);
  now--;
  event("one");
  tick();
  assert.equal(calls, 1);
  fail = true;
  event("two");
  tick();
  assert.equal(calls, 2);
  assert.equal(get("jev-budget").tokens, 4746);
  assert.equal(get("inference-retry"), now + 60000);
  tick();
  assert.equal(calls, 2);
  // Isolate the pacing checks from the failure cooldown.
  kv.delete("inference-retry");
  for (const [count, tokens] of [
    [300, 500000],
    [50, 495905],
    [200, 50000],
  ]) {
    if (count === 200) {
      now = day * 86400000 + 50000;
      put("roster-time", now);
    }
    put("jev-budget", { day, calls: count, tokens });
    tick();
    assert.equal(calls, 2);
  }

  // Equal counts can mask a shared-page bug. Check exact membership and order.
  const shared = "did:plc:" + "d".repeat(24);
  put("graph/" + owner, [did, shared]);
  put("graph/" + b, [owner, shared]);
  const kept = (author, age) => {
    const uri = "at://" + author + "/app.bsky.feed.post/kept";
    put("post/" + uri, { uri, did: author, stamp: now * 1000 - age, decision: "keep" });
    return uri;
  };
  const common = kept(shared, 1);
  const onlyA = kept(did, 2);
  const onlyB = kept(owner, 3);
  put("dirty", 1);
  tick();
  const posts = (viewer) => get("page/" + viewer).map((row) => row.post);
  assert.deepEqual(posts(owner), [common, onlyA]);
  assert.deepEqual(posts(b), [common, onlyB]);
  assert.equal(calls, 2);

  // A newly activated graph gets two slots under the existing budget.
  // Restarting from an older checkpoint must never move the cursor forward.
  now = day * 86400000 + 80000000;
  put("roster-time", now);
  put("cursor", (now - 20 * 60000) * 1000);
  put("jev-budget", { day, calls, tokens: 4746 });
  kv.delete("backfilled/" + b);
  kv.delete("rewound/" + b);
  put("starter/" + owner, 0);
  kv.delete("post/at://" + did + "/app.bsky.feed.post/two");
  fail = false;
  tick();
  assert.equal(reconnects, 2);
  cell.on_connect();
  assert.equal(get("cursor"), (now - 20 * 60000) * 1000);
  for (const age of [3, 2, 1]) {
    event("prior" + age, "create", { text: "before activation" }, owner, (age + 1) * 60000);
  }
  tick();
  assert.equal(calls, 2); // still catching up
  event("fresh");
  put("jev-budget", { day, calls: 300, tokens: 500000 });
  tick();
  assert.equal(get("starter/" + b), 2);
  put("jev-budget", { day, calls, tokens: 4746 });
  const decision = (author, key) => get("post/at://" + author + "/app.bsky.feed.post/" + key).decision;
  tick();
  assert.equal(decision(owner, "prior1"), "keep");
  assert.ok(!kv.has("inference-delay") && !kv.has("inference-retry"));
  tick();
  assert.equal(decision(owner, "prior2"), "keep");
  assert.equal(get("starter/" + b), 0);
  tick();
  assert.equal(decision(did, "fresh"), "keep");
  assert.equal(decision(owner, "prior3"), "pending");
  assert.equal(reconnects, 2);
  assert.equal(calls, 5);

  // At the last dispatch instant, a full reservation fits even past 300 calls.
  now = (day + 1) * 86400000 - 60000;
  put("roster-time", now);
  for (const viewer of [owner, b]) put("refresh/" + viewer, now + 3600000);
  calls = 300;
  put("jev-budget", { day, calls, tokens: 495905 });
  tick();
  assert.equal(calls, 300);
  put("jev-budget", { day, calls, tokens: 495904 });
  tick();
  assert.equal(calls, 301);
  assert.equal(get("jev-budget").tokens, 496554);
  event("next");
  tick();
  assert.equal(calls, 301);
  now += 60000;
  calls = 0;
  tick();
  assert.deepEqual(get("jev-budget"), { day: day + 1, calls: 1, tokens: 650 });
  fail = true;
  event("timeout");
  tick();
  now += 60000;
  tick();
  assert.equal(calls, 3);
  assert.equal(get("inference-retry"), now + 120000);
  tick();
  assert.equal(calls, 3);
});
