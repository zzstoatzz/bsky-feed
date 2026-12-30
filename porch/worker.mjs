import prompt from "./prompt.json" with { type: "json" };

import { roster } from "./group.mjs";
const collection = "app.bsky.feed.post";
const hour = 3600000;
export const dailyCalls = 300;
export const dailyMilli = 500_000;
// At 1542 neurons/M input and 10158/M output, reserve 4 neurons for
// 2048 input tokens + 3 generated. Bound UTF-8 bytes plus template room.
const hold = 4000;

// Reserve before dispatch, including failed calls. D1 serializes competing writes.
// Refuse requests near UTC midnight so a dispatch cannot drift into the next day.
export const reserve = `INSERT INTO budget(day,calls,milli) VALUES(date('now'),1,${hold})
 ON CONFLICT(day) DO UPDATE SET calls=calls+1,milli=milli+${hold} WHERE calls < ? AND milli+${hold} <= ? RETURNING calls,day`;
export const upsert = `INSERT INTO posts(uri,did,stamp,body,decision) VALUES(?,?,?,?,?)
 ON CONFLICT(uri) DO UPDATE SET stamp=excluded.stamp,body=excluded.body,
 decision=excluded.decision,attempts=0 WHERE excluded.stamp>posts.stamp`;

async function follows(actor) {
  const dids = new Set();
  let cursor;
  do {
    const q = new URLSearchParams({ actor, limit: "100" });
    if (cursor) q.set("cursor", cursor);
    const res = await fetch("https://public.api.bsky.app/xrpc/app.bsky.graph.getFollows?" + q);
    if (!res.ok) throw Error("follows " + res.status);
    const page = await res.json();
    for (const a of page.follows) if (!a.labels?.length) dids.add(a.did);
    cursor = page.cursor;
  } while (cursor);

  return [...dids];
}

export function event(e, allowed) {
  const c = e.commit,
    r = c?.record;
  if (
    e.kind !== "commit" ||
    !allowed.has(e.did) ||
    c?.collection !== collection ||
    !Number.isSafeInteger(e.time_us) ||
    !/^[-.a-zA-Z0-9_:~]+$/.test(c.rkey)
  )
    return;
  const uri = "at://" + e.did + "/" + collection + "/" + c.rkey;
  const text = typeof r?.text === "string" ? r.text.trim() : "";
  const eligible =
    c.operation !== "delete" &&
    text &&
    !r.reply &&
    !r.embed?.$type?.startsWith("app.bsky.embed.record") &&
    !r.labels?.values?.length &&
    new TextEncoder().encode(text).length <= 650;
  return [uri, e.did, e.time_us, eligible ? text : null, eligible ? "pending" : "removed"];
}

// Bounded replay with overlap. requireHello ensures no unfiltered firehose
// arrives while installing the DID set, which is too large for a URL.
async function replay(cursor, dids) {
  const res = await fetch("https://stream.waow.tech/subscribe?requireHello=true&cursor=" + cursor, {
    headers: { Upgrade: "websocket" },
  });
  const ws = res.webSocket;
  if (!ws) throw Error("stream " + res.status);
  const allowed = new Set(dids),
    rows = [];
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => finish(), 20000);
    let done = false;
    function finish(err) {
      if (done) return;
      done = true;
      clearTimeout(timer);
      try {
        ws.close(1000, "done");
      } catch {}
      if (err) reject(err);
      else resolve(rows);
    }
    ws.addEventListener("message", (m) => {
      try {
        const row = event(JSON.parse(m.data), allowed);
        if (row) rows.push(row);
        if (rows.length >= 300) finish();
      } catch (err) {
        finish(err);
      }
    });
    ws.addEventListener("error", () => finish(Error("stream error")));
    ws.addEventListener("close", () => finish(Error("stream closed")));
    ws.accept();
    ws.send(
      JSON.stringify({
        type: "options_update",
        payload: { wantedCollections: [collection], wantedDids: dids },
      }),
    );
  });
}

// A busy morning should not exhaust the evening's picks. Allow one
// immediate batch and release the rest over the UTC day. Unused room carries
// forward to later batches within the same day, still subject to both caps.
export function allowance(now) {
  const slot = Math.floor((now % (24 * hour)) / 300000);
  const release = (initial, maximum) => initial + Math.floor(((maximum - initial) * slot) / 287);
  return [release(12, dailyCalls), release(12 * hold, dailyMilli)];
}

export async function classify(env, row, taste = prompt) {
  const db = env.DB;
  if (Date.now() % 86400000 > 86340000) return false;
  const messages = [...taste.messages.slice(0, -1), { role: "user", content: row.body }];
  const bytes = messages.reduce((n, m) => n + new TextEncoder().encode(m.content).length, 0);
  if (taste.model !== "@cf/ibm-granite/granite-4.0-h-micro" || messages.length > 18 || bytes > 1500)
    throw Error("review Granite budget before changing prompt");
  const ticket = await db
    .prepare(reserve)
    .bind(...allowance(Date.now()))
    .first();
  if (!ticket) return false;
  let result;
  try {
    const response = await env.AI.run(taste.model, {
      messages,
      temperature: 0,
      max_tokens: 3,
    });
    // Release unused reservation only on a metered response. A crash,
    // timeout or missing meter consumes the full reservation.
    const used = Math.ceil(response.usage?.neurons * 1000);
    if (Number.isSafeInteger(used) && used > 0) {
      await db
        .prepare("UPDATE budget SET milli=milli-? WHERE day=?")
        .bind(hold - used, ticket.day)
        .run();
    }
    result = (response.choices?.[0]?.message?.content ?? response.response ?? "")
      .trim()
      .toLowerCase();
  } catch (err) {
    console.error("Granite unavailable", err.name);
    await db
      .prepare("UPDATE posts SET attempts=attempts+1 WHERE uri=? AND stamp=?")
      .bind(row.uri, row.stamp)
      .run();
    return false;
  }
  const decision = ["keep", "skip"].includes(result) ? result : "unsure";
  await db
    .prepare("UPDATE posts SET decision=?,body=NULL WHERE uri=? AND stamp=? AND decision='pending'")
    .bind(decision, row.uri, row.stamp)
    .run();
  return true;
}

async function tick(env, active) {
  const db = env.DB,
    now = Date.now();
  const s = await db.prepare("SELECT * FROM state WHERE id=1").first();
  await db
    .prepare("DELETE FROM viewers WHERE did NOT IN (SELECT value FROM json_each(?))")
    .bind(JSON.stringify(active))
    .run();
  const graphs = new Map();
  for (const did of active) {
    const row = await db.prepare("SELECT * FROM viewers WHERE did=?").bind(did).first();
    if (row && now - row.refreshed < hour) {
      graphs.set(did, JSON.parse(row.follows));
      continue;
    }
    const graph = await follows(did);
    await db
      .prepare("INSERT OR REPLACE INTO viewers VALUES(?,?,?)")
      .bind(did, JSON.stringify(graph), now)
      .run();
    graphs.set(did, graph);
  }
  const dids = [...new Set([...graphs.values()].flat())];
  const refresh = !s || now - s.refreshed >= hour || s.follows !== JSON.stringify(dids);
  const cursor = Math.max(
    (s?.cursor ?? (now - 2 * hour) * 1000) - 60000000,
    (now - 24 * hour) * 1000,
  );
  const rows = dids.length ? await replay(cursor, dids) : [];
  for (let i = 0; i < rows.length; i += 50)
    await db.batch(rows.slice(i, i + 50).map((r) => db.prepare(upsert).bind(...r)));
  // Advance only from observed events. Overlap replays are idempotent.
  const next = Math.max(s?.cursor ?? cursor, ...rows.map((r) => r[2]));
  const list = JSON.stringify(dids);
  if (refresh) {
    await db
      .prepare("DELETE FROM posts WHERE did NOT IN (SELECT value FROM json_each(?))")
      .bind(list)
      .run();
    await db
      .prepare("DELETE FROM posts WHERE stamp<?")
      .bind((now - 72 * hour) * 1000)
      .run();
  }
  await db
    .prepare("INSERT OR REPLACE INTO state VALUES(1,?,?,?)")
    .bind(next, list, refresh ? now : s.refreshed)
    .run();
  const pending = await db
    .prepare(
      "SELECT * FROM posts WHERE decision='pending' AND attempts<3 AND stamp>? ORDER BY stamp DESC LIMIT 12",
    )
    .bind((now - 24 * hour) * 1000)
    .all();
  for (const row of pending.results) if (!(await classify(env, row))) break;
  return graphs;
}

async function deliver(env, viewer, graph) {
  const { results } = await env.DB.prepare(
    "SELECT uri AS post,stamp FROM posts WHERE decision='keep' AND did IN (SELECT value FROM json_each(?)) AND stamp>? ORDER BY stamp DESC,uri DESC LIMIT 400",
  )
    .bind(JSON.stringify(graph), (Date.now() - 72 * hour) * 1000)
    .all();
  const res = await push(env, { viewer, posts: results });
  if ((await res.text()) !== "ok") throw Error("snapshot rejected");
}

async function push(env, update) {
  const body = String(Date.now()) + "\n" + JSON.stringify(update);
  const key = await crypto.subtle.importKey(
    "pkcs8",
    Uint8Array.from(atob(env.PUSH_KEY), (c) => c.charCodeAt(0)),
    { name: "Ed25519" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("Ed25519", key, new TextEncoder().encode(body));
  const hex = Array.from(new Uint8Array(signature), (n) => n.toString(16).padStart(2, "0")).join(
    "",
  );
  const res = await fetch("https://feed.zzstoatzz.io/porch/ingest", {
    method: "POST",
    headers: { "x-porch-signature": hex },
    body,
    redirect: "manual",
  });
  if (!res.ok) throw Error("delivery " + res.status);
  return res;
}

export async function run(env, readRoster = roster) {
  let stage = "membership";
  try {
    const members = await readRoster(env.DB);
    const { active } = await (await push(env, { members })).json();
    if (!Array.isArray(active) || active.some((did) => !members.some((m) => m.did === did)))
      throw Error("invalid active set");
    stage = "ingest";
    const graphs = await tick(env, active);
    stage = "delivery";
    for (const [did, graph] of graphs) await deliver(env, did, graph);
    stage = "ok";
  } catch (e) {
    stage += " failed";
    throw Error(stage);
  } finally {
    await env.DB.prepare("INSERT OR REPLACE INTO health VALUES(1,?,?)")
      .bind(Date.now(), stage)
      .run();
  }
}
export default {
  async scheduled(controller, env) {
    await run(env);
  },
  fetch() {
    return new Response(null, { status: 404 });
  },
};
