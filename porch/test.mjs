import { generateKeyPairSync, verify } from "node:crypto";
import test from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { readFileSync } from "node:fs";
import worker, {
  run,
  event,
  upsert,
  reserve,
  dailyCalls,
  dailyMilli,
  allowance,
  classify,
} from "./worker.mjs";
function database() {
  const db = new DatabaseSync(":memory:");
  db.exec(readFileSync("schema.sql", "utf8"));
  return db;
}
const did = "did:plc:example";
const allowed = new Set([did]);
const post = (record, stamp = 1, operation = "create") =>
  event(
    {
      kind: "commit",
      did,
      time_us: stamp,
      commit: {
        operation,
        record,
        collection: "app.bsky.feed.post",
        rkey: "abc",
      },
    },
    allowed,
  );

test("filter replies, quotes, labels, oversized input, other authors", () => {
  assert.equal(post({ text: "hello" })[4], "pending");
  for (const record of [
    { reply: {} },
    { embed: { $type: "app.bsky.embed.recordWithMedia" } },
    { labels: { values: [{}] } },
    { text: "🍎".repeat(200) },
  ])
    assert.equal(post({ text: "hello", ...record })[4], "removed");
  assert.equal(event({ kind: "commit", did }, new Set()), undefined);
});
test("replay cannot resurrect a delete or reclassify a decision", () => {
  const db = database(),
    insert = db.prepare(upsert);
  const original = post({ text: "hello" });
  insert.run(...original);
  db.exec("UPDATE posts SET decision='keep',body=NULL");
  insert.run(...original);
  const read = () => db.prepare("SELECT decision FROM posts").get().decision;
  assert.equal(read(), "keep");
  insert.run(...post(undefined, 3, "delete"));
  insert.run(...post({ text: "edited" }, 2, "update"));
  assert.equal(read(), "removed");
});
test("hard stop survives failure and concurrent reservations", async () => {
  const db = database();
  const spend = db.prepare(reserve);
  db.exec("INSERT INTO budget VALUES('2020-01-01',300,500000)");
  for (let i = 1; i < dailyCalls; i++) assert.equal(spend.get(dailyCalls, 2000000).calls, i);
  db.exec("UPDATE budget SET milli=0");
  let calls = 0;
  const env = {
    DB: {
      prepare(sql) {
        const q = db.prepare(sql);
        return {
          bind(...args) {
            return {
              first: async () => q.get(...args),
              run: async () => q.run(...args),
            };
          },
        };
      },
    },
    AI: {
      async run() {
        calls++;
        throw Error("offline");
      },
    },
  };
  const now = Date.now;
  try {
    Date.now = () => 86300000;
    await Promise.all([1, 2, 3].map(() => classify(env, { body: "test", uri: "x", stamp: 1 })));
    assert.equal(calls, 1);
    assert.equal(spend.get(dailyCalls, dailyMilli), undefined);
    const response = await worker.fetch(new Request("https://example.org/classify"), env);
    assert.equal(response.status, 404);
    assert.equal(calls, 1);
  } finally {
    Date.now = now;
  }
});

test("scheduled replay to signed delivery, including duplicate deliveries", async () => {
  const db = database();
  const prepare = (sql) => ({
    bind(...args) {
      const q = db.prepare(sql);
      return {
        run: async () => q.run(...args),
        first: async () => q.get(...args),
        all: async () => ({ results: q.all(...args) }),
      };
    },
    first: async () => db.prepare(sql).get(),
  });
  let calls = 0;
  const env = {
    DB: {
      prepare,
      batch: async (stmts) => Promise.all(stmts.map((x) => x.run())),
    },
    AI: {
      async run(model, input) {
        assert.match(model, /granite/);
        assert.equal(input.messages.at(-1).content, "test");
        calls++;
        return { choices: [{ message: { content: "keep" } }] };
      },
    },
  };
  const old = globalThis.fetch,
    now = Date.now,
    timeout = globalThis.setTimeout;
  const stamp = 1800000000000000;
  let deleted = false,
    delivered;
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  env.PUSH_KEY = privateKey.export({ type: "pkcs8", format: "der" }).toString("base64");
  try {
    Date.now = () => stamp / 1000;
    globalThis.setTimeout = (fn) => timeout(fn, 1);
    globalThis.fetch = async (url, opts) => {
      if (url === "https://feed.zzstoatzz.io/porch/ingest") {
        assert.equal(opts.method, "POST");
        assert.equal(opts.redirect, "manual");
        assert.ok(
          verify(
            null,
            Buffer.from(opts.body),
            publicKey,
            Buffer.from(opts.headers["x-porch-signature"], "hex"),
          ),
        );
        const update = JSON.parse(opts.body.split("\n")[1]);
        if (update.members) return Response.json({ active: [did, "second"] });
        if (update.viewer === "second") {
          assert.deepEqual(update.posts, []);
          return new Response("ok");
        }
        assert.equal(update.viewer, did);
        delivered = update.posts;
        return new Response("ok");
      }
      if (url.includes("getFollows"))
        return Response.json({
          follows: new URL(url).searchParams.get("actor") === "second" ? [] : [{ did }],
        });
      assert.match(url, /^https:\/\/stream\.waow\.tech\/subscribe\?requireHello=true/);
      const socket = new EventTarget();
      socket.accept = socket.close = () => {};
      socket.send = (msg) => {
        assert.deepEqual(JSON.parse(msg).payload.wantedDids, [did]);
        const emit = (time_us, operation) =>
          socket.dispatchEvent(
            new MessageEvent("message", {
              data: JSON.stringify({
                did,
                time_us,
                kind: "commit",
                commit: {
                  collection: "app.bsky.feed.post",
                  rkey: "abc",
                  operation,
                  record: { text: "test" },
                },
              }),
            }),
          );
        emit(stamp, "create");
        if (deleted) emit(stamp + 1, "delete");
      };
      return { webSocket: socket };
    };
    assert.equal(
      (await worker.fetch(new Request("https://example.org/snapshot"), env)).status,
      404,
    );
    await run(env, async () => [{ did }, { did: "second" }]);
    await run(env, async () => [{ did }, { did: "second" }]);
    assert.equal(calls, 1);
    assert.deepEqual(delivered, [{ post: "at://" + did + "/app.bsky.feed.post/abc", stamp }]);
    deleted = true;
    await run(env, async () => [{ did }, { did: "second" }]);
    assert.deepEqual(delivered, []);
  } finally {
    globalThis.fetch = old;
    Date.now = now;
    globalThis.setTimeout = timeout;
  }
});

test("missing usage or failed requests exhaust neuron budget first", () => {
  const db = database(),
    charge = db.prepare(reserve);
  for (let i = 0; i < 125; i++) assert.ok(charge.get(dailyCalls, dailyMilli));
  assert.equal(charge.get(dailyCalls, dailyMilli), undefined);
  assert.equal(db.prepare("SELECT milli FROM budget").get().milli, 500000);
});

test("release budget over the whole UTC day and reset at midnight", () => {
  assert.deepEqual(allowance(0), [12, 48000]);
  assert.deepEqual(allowance(86400000), allowance(0));
  assert.ok(allowance(43200000)[0] < 160);
  assert.deepEqual(allowance(86300000), [dailyCalls, dailyMilli]);
  for (let t = 0; t < 86400000; t += 300000) {
    const [calls, milli] = allowance(t);
    assert.ok(calls <= dailyCalls && milli <= dailyMilli);
  }
});
