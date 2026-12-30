// One-time local setup. Only a group admin can authorize the members space.
import { createServer } from "node:http";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { client, group, scope } from "./group.mjs";
import { databaseId } from "./settings.mjs";
const sessions = new Map();
const oauth = client(sessions);
const account = process.env.CLOUDFLARE_ACCOUNT_ID;
if (!account?.match(/^[0-9a-f]{32}$/)) throw Error("Set CLOUDFLARE_ACCOUNT_ID");
const token =
  process.env.CLOUDFLARE_API_TOKEN ||
  JSON.parse(readFileSync(homedir() + "/Library/Preferences/cloudflare/config/default.json"))
    .oauth_token;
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
    const result = await fetch(
      "https://api.cloudflare.com/client/v4/accounts/" +
        account +
        "/d1/database/" +
        databaseId +
        "/query",
      {
        method: "POST",
        headers: { authorization: "Bearer " + token, "content-type": "application/json" },
        body: JSON.stringify({
          sql: "INSERT OR REPLACE INTO group_grant VALUES(?,?)",
          params: [group, JSON.stringify(sessions.get(group))],
        }),
      },
    );
    if (!result.ok || !(await result.json()).success) throw Error("D1 failed");
    res.end("Porch connected. You can close this tab.");
    console.log("Connected");
    server.close(() => process.exit(0));
  } catch (e) {
    console.error("Connection failed", e.name);
    res.writeHead(502).end("Connection failed. Return to the local start page to retry.");
  }
});
server.listen(47861, "127.0.0.1", () => console.log(origin));
