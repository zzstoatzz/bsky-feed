import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { generateKeyPairSync, sign } from "node:crypto";

test("untrusted reads and writes never touch cached pages", async () => {
  const now = Date.now();
  const { instance } = await WebAssembly.instantiate(
    readFileSync("../zig-out/cells/porch.wasm"),
    {
      zeldi: {
        now: () => BigInt(now),
        log() {},
        kv_get: assert.fail,
        kv_put: assert.fail,
      },
    },
  );
  const cell = instance.exports;
  function request(raw) {
    const req = Buffer.from(raw);
    const ptr = cell.alloc(req.length);
    Buffer.from(cell.memory.buffer).set(req, ptr);
    const out = cell.on_fetch(ptr, req.length);
    return Buffer.from(cell.memory.buffer).toString(
      "utf8",
      Number(out >> 32n),
      Number(out >> 32n) + 3,
    );
  }
  const path = "GET /xrpc/app.bsky.feed.getFeedSkeleton?limit=1\n";
  assert.equal(request(path + "\n"), "401");
  const encode = (x) => Buffer.from(JSON.stringify(x)).toString("base64url");
  const { privateKey } = generateKeyPairSync("ec", { namedCurve: "secp256k1" });
  const jwt =
    encode({ alg: "ES256K", typ: "JWT" }) +
    "." +
    encode({
      iss: "did:plc:xbtmt2zjwlrfegqvch7fboei",
      aud: "did:web:feed.zzstoatzz.io",
      exp: Math.floor(now / 1000) + 60,
      lxm: "app.bsky.feed.getFeedSkeleton",
    });
  const sig = sign("sha256", Buffer.from(jwt), {
    key: privateKey,
    dsaEncoding: "ieee-p1363",
  }).toString("base64url");
  assert.equal(
    request(path + "authorization: Bearer " + jwt + "." + sig + "\n\n"),
    "401",
  );
  const body = now + "\n[]";
  const wrong = sign(
    null,
    Buffer.from(body),
    generateKeyPairSync("ed25519").privateKey,
  ).toString("hex");
  assert.equal(
    request("POST /porch/ingest\nx-porch-signature: " + wrong + "\n\n" + body),
    "403",
  );
});
