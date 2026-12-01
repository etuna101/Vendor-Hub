import { createFileRoute, Link } from "@tanstack/react-router";
import { useQuery } from "@tanstack/react-query";
import { useState } from "react";
import { supabase } from "@/integrations/supabase/client";
import { useI18n } from "@/lib/i18n";
import { formatKsh } from "@/lib/format";
import { ArrowLeft, ShieldCheck, AlertTriangle } from "lucide-react";
import { Line, LineChart, ResponsiveContainer, Tooltip, XAxis, YAxis } from "recharts";

export const Route = createFileRoute("/app/credit/$customerId")({ component: CustomerCreditDetail });

function CustomerCreditDetail() {
  const { customerId } = Route.useParams();
  const { lang } = useI18n();
  const [advice, setAdvice] = useState("");
  const [asking, setAsking] = useState(false);
  const { data } = useQuery({
    queryKey: ["customer-credit-detail", customerId],
    queryFn: async () => {
      const { error: refreshError } = await supabase.rpc("refresh_my_credit_profiles" as any);
      if (refreshError) throw refreshError;
      const [profile, history, customer] = await Promise.all([
        supabase.from("customer_credit_profiles" as any).select("*").eq("customer_id", customerId).single(),
        supabase.from("credit_score_history" as any).select("score,category,credit_limit,recorded_at").eq("customer_id", customerId).order("recorded_at"),
        supabase.from("customers").select("name").eq("id", customerId).single(),
      ]);
      if (profile.error) throw profile.error;
      return { profile: profile.data as any, history: (history.data ?? []) as any[], name: customer.data?.name ?? (lang === "en" ? "Customer" : "Mteja") };
    },
  });
  if (!data) return <div className="card-soft p-5">{lang === "en" ? "Loading credit profile…" : "Inapakia taarifa ya deni…"}</div>;
  const { profile } = data;
  const labels: Record<string,string> = lang === "en" ? { repayment: "Repayment history", timeliness: "On-time payments", relationship: "Relationship length", frequency: "Purchase frequency", exposure: "Unused credit" } : { repayment: "Historia ya malipo", timeliness: "Malipo kwa wakati", relationship: "Muda wa uhusiano", frequency: "Idadi ya manunuzi", exposure: "Deni lisilotumika" };
  return <main className="flex flex-col gap-4">
    <Link to="/app/credit" className="tap-target inline-flex w-fit items-center gap-2 rounded-xl border px-3 font-semibold"><ArrowLeft size={18}/>{lang === "en" ? "Back to credit" : "Rudi kwenye deni"}</Link>
    <h1 className="text-2xl font-extrabold">{data.name}</h1>
    <section className={`card-soft p-5 ${profile.category === "Green" ? "border-green-600" : profile.category === "Red" ? "border-red-600" : "border-yellow-600"}`}>
      <div className="flex items-center gap-2 text-lg font-bold">{profile.category === "Green" ? <ShieldCheck/> : <AlertTriangle/>}{profile.is_new ? (lang === "en" ? "New customer" : "Mteja mpya") : profile.category}</div>
      <div className="mt-2 text-4xl font-extrabold">{Math.round(profile.score)}<span className="text-lg"> / 100</span></div>
      <div className="mt-3 grid grid-cols-2 gap-3 text-sm sm:grid-cols-4">
        <div>{lang === "en" ? "Credit limit" : "Kikomo"}<strong className="block text-base">{formatKsh(Number(profile.credit_limit))}</strong></div>
        <div>{lang === "en" ? "Owed" : "Deni"}<strong className="block text-base">{formatKsh(Number(profile.outstanding))}</strong></div>
        <div>{lang === "en" ? "Remaining" : "Salio"}<strong className="block text-base">{formatKsh(Math.max(Number(profile.credit_limit)-Number(profile.outstanding),0))}</strong></div>
        <div>{lang === "en" ? "Overdue" : "Yaliyochelewa"}<strong className="block text-base">{formatKsh(Number(profile.overdue_amount))}</strong></div>
      </div>
    </section>
    <section className="card-soft p-4"><h2 className="mb-3 font-bold">{lang === "en" ? "Score breakdown" : "Mgawanyo wa alama"}</h2><div className="grid gap-3 sm:grid-cols-2">{Object.entries(labels).map(([key,label]) => <div key={key}><div className="mb-1 flex justify-between text-sm"><span>{label}</span><strong>{Number(profile.score_breakdown?.[key] ?? 0).toFixed(1)}</strong></div><div className="h-3 rounded-full bg-muted"><div className="h-3 rounded-full bg-primary" style={{width:`${Math.max(0,Math.min(100,Number(profile.score_breakdown?.[key] ?? 0)*2.5))}%`}}/></div></div>)}</div></section>
    <section className="card-soft p-4"><h2 className="mb-3 font-bold">{lang === "en" ? "Score trend" : "Mabadiliko ya alama"}</h2><div className="h-56"><ResponsiveContainer width="100%" height="100%"><LineChart data={data.history}><XAxis dataKey="recorded_at" tickFormatter={(d)=>new Date(d).toLocaleDateString()}/><YAxis domain={[0,100]}/><Tooltip labelFormatter={(d)=>new Date(String(d)).toLocaleString()}/><Line dataKey="score" stroke="hsl(var(--primary))" strokeWidth={3} dot/></LineChart></ResponsiveContainer></div></section>
    <section className="card-soft p-4"><h2 className="font-bold">{lang === "en" ? "Why this limit?" : "Kwa nini kikomo hiki?"}</h2><p className="mt-2 text-sm">{profile.is_new
      ? (lang === "en" ? `This is a starter limit of ${formatKsh(Number(profile.credit_limit))} because fewer than three credit purchases are recorded. The score begins at 50.` : `Hiki ni kikomo cha kuanzia cha ${formatKsh(Number(profile.credit_limit))} kwa sababu manunuzi ya deni ni chini ya matatu. Alama inaanza 50.`)
      : (lang === "en" ? `The ${profile.category} limit uses the average of the five latest purchases, the ${profile.category.toLowerCase()} customer multiplier, the maximum limit and current repayment, timing, relationship, frequency and exposure score.` : `Kikomo cha ${profile.category} kinatumia wastani wa manunuzi matano ya mwisho, kizidishi cha mteja, kikomo cha juu na alama za malipo, muda, uhusiano, idadi ya manunuzi na deni lililopo.`)}</p>
      <button disabled={asking} onClick={async () => { setAsking(true); try { const { data: result, error } = await supabase.functions.invoke("credit-advisor", { body: { customer_id: customerId, language: lang } }); if (error) throw error; setAdvice(result.explanation); } catch { setAdvice(lang === "en" ? `Score ${profile.score}/100. Outstanding is ${formatKsh(Number(profile.outstanding))}; consider asking for part payment or sending a reminder.` : `Alama ni ${profile.score}/100. Deni ni ${formatKsh(Number(profile.outstanding))}; omba malipo ya sehemu au tuma kikumbusho.`); } finally { setAsking(false); } }} className="tap-target mt-3 rounded-xl border px-4 font-semibold">{asking ? (lang === "en" ? "Preparing…" : "Inaandaa…") : (lang === "en" ? "Explain this profile" : "Eleza taarifa hizi")}</button>
      {advice && <p className="mt-2 rounded-xl bg-primary/10 p-3 text-sm" aria-live="polite">{advice}</p>}
    </section>
  </main>;
}
