import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { generateKeyPairSync, sign, ECDH } from "node:crypto";

const now = Date.now();
const owner = "did:plc:xbtmt2zjwlrfegqvch7fboei";
const other = "did:plc:" + "b".repeat(24);
const feed = "at://" + owner + "/app.bsky.feed.generator/porch";
const read = "app.bsky.feed.getFeedSkeleton";
const write = "app.bsky.feed.sendInteractions";
function viewer(did) {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "secp256k1" });
  const sec = publicKey.export({ type: "spki", format: "der" }).subarray(-65);
  const key = ECDH.convertKey(sec, "secp256k1", undefined, "hex", "compressed");
  function token(lxm, iss = did) {
    const encode = (x) => Buffer.from(JSON.stringify(x)).toString("base64url");
    const jwt =
      encode({ alg: "ES256K", typ: "JWT" }) +
      "." +
      encode({ iss, aud: "did:web:feed.zzstoatzz.io", exp: Math.floor(now / 1000) + 60, lxm });
    return (
      "Bearer " +
      jwt +
      "." +
      sign("sha256", Buffer.from(jwt), { key: privateKey, dsaEncoding: "ieee-p1363" }).toString(
        "base64url",
      )
    );
  }
  return { member: { did, key }, token };
}

test("separate authenticated pages, activation, feedback, removal and stale membership", async () => {
  const a = viewer(owner),
    b = viewer(other),
    stranger = viewer("did:plc:" + "c".repeat(24));
  const kv = new Map([
    ["roster-time", String(now)],
    ["roster", JSON.stringify([a.member, b.member])],
  ]);
  let activations = 0;
  const bytes = () => Buffer.from(cell.memory.buffer);
  const str = (p, n) => bytes().toString("utf8", p, p + n);
  const { instance } = await WebAssembly.instantiate(readFileSync("../zig-out/cells/rosy.wasm"), {
    zeldi: {
      now: () => BigInt(now),
      log() {},
      kv_commit() {
        return 0;
      },
      kv_del() {
        return 0;
      },
      kv_scan: assert.fail,
      subscribe: assert.fail,
      set_alarm() { activations++; },
      fetch: assert.fail,
      fetch_read: assert.fail,
      kv_get(p, n, o, cap) {
        const v = kv.get(str(p, n));
        if (v === undefined) return -1n;
        bytes().write(v, o, cap);
        return BigInt(Buffer.byteLength(v));
      },
      kv_put(p, n, o, m) {
        kv.set(str(p, n), str(o, m));
        return 0;
      },
    },
  });
  const cell = instance.exports;
  function req(raw) {
    const msg = Buffer.from(raw);
    const ptr = cell.alloc(msg.length);
    bytes().set(msg, ptr);
    const out = cell.on_fetch(ptr, msg.length);
    return str(Number(out >> 32n), Number(out & 0xffffffffn));
  }
  const page = (t) => req("GET /xrpc/" + read + "?limit=10\nauthorization: " + t + "\n\n");
  for (const auth of ["", stranger.token(read), b.token(read, owner), a.token(write)])
    assert.match(page(auth), /^401/);
  assert.equal(kv.size, 2);
  assert.match(page(b.token(read)), /"feed":\[\]/);
  assert.equal(kv.get("active/" + other), "1");
  assert.match(page(b.token(read)), /"feed":\[\]/);
  assert.equal(activations, 1);
  for (const t of [a.token(read), b.token("io.zzstoatzz.porch.review")])
    assert.match(req("GET /porch/review\nauthorization: " + t + "\n\n"), /^401/);
  const post = "at://" + owner + "/app.bsky.feed.post/shared";
  const rows = [{ post, stamp: now * 1000 }];
  kv.set(
    "page/" + owner,
    JSON.stringify([...rows, { post: post + "private", stamp: now * 1000 - 1 }]),
  );
  kv.set("page/" + other, JSON.stringify(rows));
  const today = Math.floor(now / 86400000);
  const budget = (calls, tokens, day = today) =>
    kv.set("jev-budget", JSON.stringify({ day, calls, tokens }));
  const notice = "at://did:plc:3cr6uc547ot7j3nysnxmnrsl/app.bsky.feed.post/3n5u3esixc224";
  const reserve = "io.zzstoatzz.porch.reserveReplay";
  const replay = (token, method = "POST") =>
    req(method + " /porch/reserveReplay\nauthorization: " + token + "\n\n");
  budget(300, 476001);
  assert.match(replay(b.token(reserve)), /^401/);
  assert.match(replay(a.token(read)), /^401/);
  assert.match(replay(a.token("io.zzstoatzz.porch.review")), /^401/);
  assert.match(replay(a.token(reserve), "GET"), /^401/);
  assert.match(replay(a.token(reserve)), /^409/);
  assert.equal(JSON.parse(kv.get("jev-budget")).tokens, 476001);
  budget(300, 100000);
  assert.match(replay(a.token(reserve)), /^200/);
  assert.match(replay(a.token(reserve)), /^409/);
  assert.deepEqual(JSON.parse(kv.get("jev-budget")), { day: today, calls: 300, tokens: 124000 });
  assert.ok(!page(b.token(read)).includes(notice));
  budget(950, 500000);
  assert.match(page(stranger.token(read)), /^401/);
  const first = req("GET /xrpc/" + read + "?limit=1\nauthorization: " + b.token(read) + "\n\n");
  assert.ok(first.includes(notice));
  assert.ok(!first.includes(post));
  const cursor = first.match(/"cursor":"([^"]+)"/)[1];
  const next = req("GET /xrpc/" + read + "?limit=1&cursor=" + cursor + "\nauthorization: " + b.token(read) + "\n\n");
  assert.ok(next.includes(post) && !next.includes(notice));
  budget(1, 495905);
  assert.ok(page(b.token(read)).includes(notice));
  budget(1, 495904);
  assert.ok(!page(b.token(read)).includes(notice));
  budget(950, 500000, today - 1);
  assert.ok(!page(b.token(read)).includes(notice));
  const less = (token) =>
    req(
      "POST /xrpc/" +
        write +
        "\nauthorization: " +
        token +
        "\n\n" +
        JSON.stringify({
          feed,
          interactions: [{ item: post, event: "app.bsky.feed.defs#requestLess" }],
        }),
    );
  assert.match(less(b.token(read)), /^401/);
  assert.doesNotMatch(page(b.token(read)), /private/);
  assert.match(less(b.token(write)), /^200/);
  assert.doesNotMatch(page(b.token(read)), /shared/);
  assert.match(page(a.token(read)), /shared"/);
  kv.set("roster", JSON.stringify([a.member]));
  assert.match(page(b.token(read)), /^401/);
  assert.match(less(b.token(write)), /^401/);
  kv.set("roster-time", String(now - 13 * 60000));
  assert.match(page(a.token(read)), /^503/);
  const body = now + "\n[]";
  const wrong = sign(null, Buffer.from(body), generateKeyPairSync("ed25519").privateKey).toString(
    "hex",
  );
  assert.match(req("POST /porch/provision\nx-porch-signature: " + wrong + "\n\n" + body), /^403/);
});

test("stream chunks read current membership even after a same-size graph change", async () => {
  const kv = new Map([["roster-time", String(now)]]);
  const reads = [];
  const bytes = () => Buffer.from(cell.memory.buffer);
  const str = (p, n) => bytes().toString("utf8", p, p + n);
  const { instance } = await WebAssembly.instantiate(readFileSync("../zig-out/cells/rosy.wasm"), {
    zeldi: {
      now: () => BigInt(now),
      log: assert.fail,
      kv_commit: assert.fail,
      kv_del: assert.fail,
      kv_scan: assert.fail,
      subscribe: assert.fail,
      set_alarm: assert.fail,
      fetch: assert.fail,
      fetch_read: assert.fail,
      kv_get(p, n, o, cap) {
        const key = str(p, n);
        reads.push(key);
        const value = kv.get(key);
        if (value === undefined) return -1n;
        bytes().write(value, o, cap);
        return BigInt(Buffer.byteLength(value));
      },
      kv_put(p, n, o, m) {
        kv.set(str(p, n), str(o, m));
        return 0;
      },
    },
  });
  const cell = instance.exports;
  for (const [i, member] of [owner, owner, other, other, owner].entries()) {
    kv.set("union", JSON.stringify([member]));
    const lines = [other, owner].map((did) => JSON.stringify({
      did, time_us: now * 1000 + i, kind: "commit",
      commit: { operation: "create", collection: "app.bsky.feed.post", rkey: String(i), record: { text: "test" } },
    }));
    const input = Buffer.from(lines.join("\n"));
    const ptr = cell.alloc(input.length);
    bytes().set(input, ptr);
    reads.length = 0;
    assert.equal(cell.on_events(ptr, input.length, 3), 0);
    const post = (did) => `post/at://${did}/app.bsky.feed.post/${i}`;
    assert.deepEqual(reads, ["roster-time", "union", post(member), "cursor"]);
    for (const did of [owner, other]) assert.equal(kv.has(post(did)), did === member);
  }
});
