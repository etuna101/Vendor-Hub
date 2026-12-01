import { adminClient, authenticatedUser, corsHeaders, HttpError, json, safeError } from "../_shared/core.ts";

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  try {
    const user = await authenticatedUser(request);
    const body = await request.json();
    const customerId = String(body.customer_id ?? "");
    const language = body.language === "sw" ? "sw" : "en";
    if (!customerId) throw new HttpError(422, "Customer is required.");
    const { data: profile } = await adminClient().from("customer_credit_profiles")
      .select("score,category,credit_limit,outstanding,overdue_amount,is_new,score_breakdown")
      .eq("customer_id", customerId).eq("vendor_id", user.id).maybeSingle();
    if (!profile) throw new HttpError(404, "Credit profile not found.");
    const fallback = language === "sw"
      ? `Alama ni ${profile.score}/100 (${profile.category}); deni lililobaki ni KES ${Math.round(profile.outstanding)} na kikomo ni KES ${Math.round(profile.credit_limit)}. Omba malipo ya sehemu au tuma kikumbusho ikiwa deni limechelewa.`
      : `The score is ${profile.score}/100 (${profile.category}); KES ${Math.round(profile.outstanding)} is owed against a KES ${Math.round(profile.credit_limit)} limit. Ask for part payment or send a reminder if overdue.`;
    const key = Deno.env.get("GROQ_API_KEY");
    if (!key) return json({ explanation: fallback, source: "rules" });
    try {
      const response = await fetch("https://api.groq.com/openai/v1/chat/completions", {
        method: "POST", headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
        body: JSON.stringify({ model: "llama-3.3-70b-versatile", temperature: 0, max_tokens: 150,
          messages: [
            { role: "system", content: `Explain this already-calculated credit profile in one or two short plain-language sentences in ${language === "sw" ? "Kiswahili" : "English"}. Never change or invent numbers. Never approve or deny credit. Only explain these values and suggest actions such as a reminder or part payment.` },
            { role: "user", content: JSON.stringify(profile) },
          ] }),
      });
      if (!response.ok) return json({ explanation: fallback, source: "rules" });
      const data = await response.json();
      const explanation = String(data.choices?.[0]?.message?.content ?? "").trim();
      return json({ explanation: explanation || fallback, source: explanation ? "ai" : "rules" });
    } catch { return json({ explanation: fallback, source: "rules" }); }
  } catch (error) { return safeError(error); }
});
