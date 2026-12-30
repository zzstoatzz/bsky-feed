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
      new URL(req.url).pathname !== "/classify" ||
      auth.length !== expected.length ||
      !crypto.subtle.timingSafeEqual(auth, expected)
    )
      return new Response(null, { status: 404 });
    const text = await req.text();
    const messages = [...prompt.messages.slice(0, -1), { role: "user", content: text }];
    if (
      !text.trim() ||
      encode(text).length > 650 ||
      messages.length > 18 ||
      messages.reduce((n, m) => n + encode(m.content).length, 0) > 1500 ||
      prompt.model !== "@cf/google/gemma-4-26b-a4b-it"
    )
      return new Response(null, { status: 400 });
    const result = await env.AI.run(prompt.model, {
      messages,
      temperature: 0,
      max_tokens: 3,
      chat_template_kwargs: { enable_thinking: false },
    });
    const word = (result.choices?.[0]?.message?.content ?? result.response ?? "")
      .trim()
      .toLowerCase();
    const milli = Math.ceil(result.usage?.neurons * 1000);
    return Response.json({
      decision: ["keep", "skip"].includes(word) ? word : "unsure",
      milli: Number.isSafeInteger(milli) && milli > 0 ? milli : 20000,
    });
  },
};
