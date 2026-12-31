// Only the Cellar egress gateway has the bearer. No cron, store, or feed API.
import prompt from "./prompt.json" with { type: "json" };
const encode = (s) => new TextEncoder().encode(s);
export default {
  async fetch(req, env) {
    const auth = encode(req.headers.get("authorization") || "");
    const expected = encode("Bearer " + env.INFERENCE_TOKEN);
    if (
      !env.INFERENCE_TOKEN ||
      req.method !== "POST" ||
      new URL(req.url).pathname !== "/classify/jev" ||
      auth.length !== expected.length ||
      !crypto.subtle.timingSafeEqual(auth, expected)
    )
      return new Response(null, { status: 404 });
    const text = await req.text();
    if (!text.trim() || encode(text).length > 650)
      return new Response(null, { status: 400 });
    if (!env.TYPESAFE_API_KEY || encode(JSON.stringify(prompt)).length > 1024)
      return new Response(null, { status: 503 });

    // Never forward client headers, identifiers, votes or caller-supplied questions.
    try {
      const res = await fetch("https://api.typesafe.ai/v1/systemone", {
        method: "POST",
        headers: {
          authorization: "Bearer " + env.TYPESAFE_API_KEY,
          "content-type": "application/json",
        },
        body: JSON.stringify({ ...prompt, state: text }),
        // The pinned workerd rejects redirect: "error". Manual keeps the key on this origin.
        redirect: "manual",
        signal: AbortSignal.timeout(6500),
      });
      if (res.ok) {
        const result = await res.json();
        const p = result.answers?.skip?.probabilities?.skip;
        const tokens = result.usage?.input_tokens;
        if (typeof p === "number" && p >= 0 && p <= 1 &&
            Number.isSafeInteger(tokens) && tokens > 0)
          return Response.json({ decision: p >= 0.5 ? "skip" : "keep", tokens, prompt: 2 });
      }
    } catch {
      // Keep the reservation on transport errors. Never relay provider errors.
    }
    return new Response(null, { status: 502 });
  },
};
