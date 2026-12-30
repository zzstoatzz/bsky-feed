// One-time local setup. Only a group admin can authorize the members space.
import { createServer } from "node:http";
import { createHash, randomBytes } from "node:crypto";
import { client, group, scope } from "./group.mjs";

const sessions = new Map();
const oauth = client(sessions);
// Reconnect the local group grant without sending it to Cloudflare.
async function renew(session) {
  const { access_token, refresh_token, expires_at } = session.tokenSet;
  const grant = { access_token, refresh_token, expires_at, d: session.dpopKey.d };
  const now = Date.now();
  const input = { grant, renewed: now };
  if (process.env.INFERENCE_TOKEN) {
    if (!/^[a-f0-9]{64}$/.test(process.env.INFERENCE_TOKEN)) throw Error("Invalid inference token");
    // A fresh installation cannot spend anything before the next UTC day.
    Object.assign(input, {
      entropy: randomBytes(32).toString("base64url"),
      inference: process.env.INFERENCE_TOKEN,
      budget: { day: Math.floor(now / 86400000), calls: 300, milli: 1000000 },
      viewers: [],
      posts: [],
      cursor: now * 1000,
    });
  }
  const body = JSON.stringify(input);
  const hash = createHash("sha256").update(body).digest("hex");
  const lxm = "io.zzstoatzz.porch.provision.h" + hash.slice(0, 32) + ".h" + hash.slice(32);
  const pds = "https://zds.zzstoatzz.io/xrpc/";
  const login = await fetch(pds + "com.atproto.server.createSession", {
    method: "POST",
    redirect: "error",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ identifier: "zzstoatzz.io", password: process.env.PASSWORD }),
  });
  const { accessJwt, did } = await login.json();
  if (!accessJwt || did !== "did:plc:xbtmt2zjwlrfegqvch7fboei") throw Error("Owner login failed");
  const auth = await fetch(
    pds + "com.atproto.server.getServiceAuth?aud=did:web:feed.zzstoatzz.io&lxm=" + lxm,
    { redirect: "error", headers: { authorization: "Bearer " + accessJwt } },
  );
  const { token } = await auth.json();
  if (!token) throw Error("No service auth");
  const res = await fetch("https://feed.zzstoatzz.io/porch/provision", {
    method: "POST",
    redirect: "error",
    headers: { authorization: "Bearer " + token, "content-type": "application/json" },
    body,
  });
  if (!res.ok || (await res.text()) !== "ok") throw Error("Cellar refused grant");
}
if (!process.env.PASSWORD) throw Error("Set PASSWORD to the publisher app password");
const origin = "http://127.0.0.1:47861";
const server = createServer(async (req, res) => {
  res.setHeader("Cache-Control", "no-store");
  if (req.headers.host !== new URL(origin).host || req.method !== "GET")
    return res.writeHead(400).end();
  const url = new URL(req.url, origin);
  try {
    if (url.pathname === "/") {
      const auth = await oauth.authorize({ target: { type: "account", identifier: group }, scope });
      return res.writeHead(303, { Location: auth.url.href }).end();
    }
    if (url.pathname !== "/callback") return res.writeHead(404).end();
    const { session } = await oauth.callback(url.searchParams);
    if (session.did !== group || !sessions.has(group)) throw Error("wrong group");
    await renew(sessions.get(group));
    res.end("Porch connected. You can close this tab.");
    console.log("Connected");
    server.close(() => process.exit(0));
  } catch (e) {
    console.error("Connection failed", e.name);
    res.writeHead(502).end("Connection failed. Return to the local start page to retry.");
  }
});
server.listen(47861, "127.0.0.1", () => console.log(origin));
