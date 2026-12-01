import { createFileRoute } from "@tanstack/react-router";
import { useQuery } from "@tanstack/react-query";
import { useState } from "react";
import { supabase } from "@/integrations/supabase/client";
import { useI18n } from "@/lib/i18n";
import { QuickFilterBar, getPeriodRange, type PeriodKey } from "@/components/QuickFilterBar";
import { formatKsh } from "@/lib/format";
import { offlineList } from "@/lib/offline/actions";
import { Download, FileText } from "lucide-react";
import jsPDF from "jspdf";

export const Route = createFileRoute("/app/reports")({ component: Reports });

function Reports() {
  const { t, lang } = useI18n();
  const [period, setPeriod] = useState<PeriodKey>("thisMonth");
  const { from, to } = getPeriodRange(period);
  const periodLabel = t(period);
  const wasteTitle = lang === "sw" ? "Ripoti ya hasara ya mboga" : "Spoilage & waste report";

  const { data, isLoading } = useQuery({
    queryKey: ["reports", period],
    networkMode: "always",
    queryFn: async () => {
      const [sales, expenses, products, losses] = await Promise.all([
        offlineList<any>("sales", async () => {
          const { data, error } = await (supabase.from("sales") as any).select("id, user_id, date, product_name_snapshot, quantity, unit_price, total, is_credit, sale_items(product_name_snapshot,quantity,unit_price,total)").gte("date", from.toISOString()).lte("date", to.toISOString()).order("date");
          if (error) throw error;
          return data ?? [];
        }, (row) => new Date(row.date).getTime() >= from.getTime() && new Date(row.date).getTime() <= to.getTime()),
        offlineList<any>("expenses", async () => {
          const { data, error } = await supabase.from("expenses").select("id, user_id, date, category, amount, description").gte("date", from.toISOString()).lte("date", to.toISOString()).order("date");
          if (error) throw error;
          return data ?? [];
        }, (row) => new Date(row.date).getTime() >= from.getTime() && new Date(row.date).getTime() <= to.getTime()),
        offlineList<any>("products", async () => {
          const { data, error } = await supabase.from("products").select("*").eq("is_active", true);
          if (error) throw error;
          return data ?? [];
        }, (row) => row.is_active !== false),
        offlineList<any>("stock_history", async () => {
          const { data, error } = await supabase.from("stock_history").select("user_id, id, date, quantity, value, reason, note, change_type, products(name, unit)").eq("change_type", "loss").gte("date", from.toISOString()).lte("date", to.toISOString()).order("date");
          if (error) throw error;
          return data ?? [];
        }, (row) => row.change_type === "loss" && new Date(row.date).getTime() >= from.getTime() && new Date(row.date).getTime() <= to.getTime()),
      ]);
      const saleCount = sales.length;
      const itemizedSales = sales.flatMap((sale: any) => sale.sale_items?.length
        ? sale.sale_items.map((line: any, index: number) => ({ ...sale, id: `${sale.id}-${index}`, ...line }))
        : [sale]);
      const lossRows = losses as any[];
      const salesTotal = itemizedSales.reduce((s: number, r: any) => s + Number(r.total), 0);
      const expenseTotal = expenses.reduce((s, r) => s + Number(r.amount), 0);
      const stockValue = products.reduce((s, p) => s + Number(p.current_stock) * Number(p.cost_price), 0);
      const lowCount = products.filter((p) => Number(p.current_stock) <= Number(p.low_stock_threshold)).length;
      const wasteTotal = lossRows.reduce((s, r) => s + Math.abs(Number(r.value ?? 0)), 0);
      const wastePct = salesTotal > 0 ? (wasteTotal / salesTotal) * 100 : 0;
      return { sales: itemizedSales, saleCount, expenses, products, losses: lossRows, salesTotal, expenseTotal, stockValue, lowCount, wasteTotal, wastePct, profit: salesTotal - expenseTotal - wasteTotal };
    },
  });

  return (
    <div className="flex flex-col gap-4">
      <h1 className="text-2xl font-extrabold">{t("reports")}</h1>
      <QuickFilterBar value={period} onChange={setPeriod} />

      {isLoading ? <div className="space-y-3" aria-label={lang === "sw" ? "Inapakia" : "Loading"}>{Array.from({ length: 5 }, (_, i) => <div key={i} className="h-32 animate-pulse rounded-2xl bg-primary/10" />)}</div> : <>

      <Section
        title={t("salesSummary")}
        onCSV={() => downloadCSV("sales-summary", ["Date", "Product", "Quantity", "Unit price", "Total", "Credit"], (data?.sales ?? []).map((s: any) => [new Date(s.date).toLocaleDateString(), s.product_name_snapshot, s.quantity, s.unit_price, s.total, s.is_credit ? "yes" : "no"]))}
        onPDF={() => downloadPDF(`${t("salesSummary")} — ${periodLabel}`, [["Date", "Product", "Qty", "Unit", "Total"]], (data?.sales ?? []).map((s: any) => [new Date(s.date).toLocaleDateString(), s.product_name_snapshot, String(s.quantity), formatKsh(Number(s.unit_price)), formatKsh(Number(s.total))]), `${t("totalSales")}: ${formatKsh(data?.salesTotal ?? 0)}`)}
      >
        <BigLine label={t("totalSales")} value={formatKsh(data?.salesTotal ?? 0)} />
        <SmallLine label={`${t("sales")} count`} value={String(data?.saleCount ?? 0)} />
      </Section>

      <Section
        title={t("expensesReport")}
        onCSV={() => downloadCSV("expenses", ["Date", "Category", "Description", "Amount"], (data?.expenses ?? []).map((r: any) => [new Date(r.date).toLocaleDateString(), r.category, r.description ?? "", r.amount]))}
        onPDF={() => downloadPDF(`${t("expensesReport")} — ${periodLabel}`, [["Date", "Category", "Description", "Amount"]], (data?.expenses ?? []).map((r: any) => [new Date(r.date).toLocaleDateString(), r.category, r.description ?? "", formatKsh(Number(r.amount))]), `${t("totalExpenses")}: ${formatKsh(data?.expenseTotal ?? 0)}`)}
      >
        <BigLine label={t("totalExpenses")} value={formatKsh(data?.expenseTotal ?? 0)} />
      </Section>

      <Section
        title={t("profitEstimate")}
        onCSV={() => downloadCSV("profit", ["Period", "Sales", "Expenses", "Waste", "Profit"], [[periodLabel, data?.salesTotal ?? 0, data?.expenseTotal ?? 0, data?.wasteTotal ?? 0, data?.profit ?? 0]])}
        onPDF={() => downloadPDF(`${t("profitEstimate")} — ${periodLabel}`, [["Metric", "Value"]], [[t("totalSales"), formatKsh(data?.salesTotal ?? 0)], [t("totalExpenses"), formatKsh(data?.expenseTotal ?? 0)], [wasteTitle, formatKsh(data?.wasteTotal ?? 0)], [t("profit"), formatKsh(data?.profit ?? 0)]])}
      >
        <div className="rounded-2xl bg-primary p-5 text-primary-foreground">
          <div className="text-sm font-semibold opacity-90">{t("profitCaption")} {periodLabel}</div>
          <div className="mt-1 break-words text-3xl font-extrabold sm:text-4xl">{formatKsh(data?.profit ?? 0)}</div>
          <div className="mt-1 text-xs font-semibold opacity-90">
            {lang === "sw" ? "Mauzo − matumizi − hasara ya mboga" : "Sales − expenses − stock losses"}
          </div>
        </div>
        <SmallLine label={wasteTitle} value={formatKsh(data?.wasteTotal ?? 0)} />
      </Section>

      <Section
        title={wasteTitle}
        onCSV={() => downloadCSV("waste", ["Date", "Product", "Quantity", "Reason", "Value", "Note"], (data?.losses ?? []).map((r: any) => [new Date(r.date).toLocaleDateString(), r.products?.name ?? "", Math.abs(Number(r.quantity)), r.reason ?? "", Math.abs(Number(r.value ?? 0)), r.note ?? ""]))}
        onPDF={() => downloadPDF(`${wasteTitle} — ${periodLabel}`, [["Date", "Product", "Qty", "Reason", "Value"]], (data?.losses ?? []).map((r: any) => [new Date(r.date).toLocaleDateString(), r.products?.name ?? "", String(Math.abs(Number(r.quantity))), r.reason ?? "", formatKsh(Math.abs(Number(r.value ?? 0)))]), `${wasteTitle}: ${formatKsh(data?.wasteTotal ?? 0)}`)}
      >
        <BigLine label={lang === "sw" ? "Thamani ya hasara" : "Value lost"} value={formatKsh(data?.wasteTotal ?? 0)} />
        <SmallLine label={lang === "sw" ? "Rekodi za hasara" : "Loss records"} value={String((data?.losses ?? []).length)} />
        <SmallLine label={lang === "sw" ? "Hasara kama % ya mauzo" : "Waste as % of sales"} value={`${(data?.wastePct ?? 0).toFixed(1)}%`} />
        {(data?.losses ?? []).length === 0 && (
          <p className="text-sm text-muted-foreground">
            {lang === "sw" ? "Hakuna hasara iliyorekodiwa kwa kipindi hiki." : "No stock losses recorded for this period."}
          </p>
        )}
      </Section>


      <Section
        title={t("inventoryStatus")}
        onCSV={() => downloadCSV("inventory", ["Product", "Unit", "Stock", "Low threshold", "Cost price", "Stock value"], (data?.products ?? []).map((p: any) => [p.name, p.unit, p.current_stock, p.low_stock_threshold, p.cost_price, Number(p.current_stock) * Number(p.cost_price)]))}
        onPDF={() => downloadPDF(`${t("inventoryStatus")}`, [["Product", "Stock", "Low", "Value"]], (data?.products ?? []).map((p: any) => [p.name, `${p.current_stock} ${p.unit}`, String(p.low_stock_threshold), formatKsh(Number(p.current_stock) * Number(p.cost_price))]), `${t("stockValue")}: ${formatKsh(data?.stockValue ?? 0)}`)}
      >
        <BigLine label={t("totalProducts")} value={String((data?.products ?? []).length)} />
        <SmallLine label={t("lowStock")} value={String(data?.lowCount ?? 0)} />
        <SmallLine label={t("stockValue")} value={formatKsh(data?.stockValue ?? 0)} />
      </Section>
      </>}
    </div>
  );
}

function Section({ title, children, onCSV, onPDF }: { title: string; children: React.ReactNode; onCSV: () => void; onPDF: () => void }) {
  const { t } = useI18n();
  return (
    <div className="card-soft p-4">
      <div className="flex items-center justify-between gap-2">
        <h2 className="text-lg font-extrabold">{title}</h2>
        <div className="flex gap-2">
          <button onClick={onPDF} className="inline-flex items-center gap-1 rounded-full border border-border px-3 py-1.5 text-xs font-semibold"><FileText size={14} /> {t("exportPDF")}</button>
          <button onClick={onCSV} className="inline-flex items-center gap-1 rounded-full border border-border px-3 py-1.5 text-xs font-semibold"><Download size={14} /> {t("exportCSV")}</button>
        </div>
      </div>
      <div className="mt-3 grid gap-2">{children}</div>
    </div>
  );
}
function BigLine({ label, value }: { label: string; value: string }) {
  return <div className="flex items-baseline justify-between"><span className="text-sm text-muted-foreground">{label}</span><span className="text-2xl font-extrabold">{value}</span></div>;
}
function SmallLine({ label, value }: { label: string; value: string }) {
  return <div className="flex items-baseline justify-between"><span className="text-sm text-muted-foreground">{label}</span><span className="font-semibold">{value}</span></div>;
}

function downloadCSV(name: string, headers: string[], rows: (string | number)[][]) {
  const escape = (v: any) => `"${String(v ?? "").replace(/"/g, '""')}"`;
  const csv = [headers.map(escape).join(","), ...rows.map((r) => r.map(escape).join(","))].join("\n");
  const blob = new Blob([csv], { type: "text/csv;charset=utf-8" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url; a.download = `vendorhub-${name}-${Date.now()}.csv`; a.click();
  URL.revokeObjectURL(url);
}

function downloadPDF(title: string, header: string[][], rows: string[][], footer?: string) {
  const doc = new jsPDF({ unit: "pt", format: "a4" });
  doc.setFont("helvetica", "bold"); doc.setFontSize(16); doc.text("VendorHub", 40, 40);
  doc.setFontSize(13); doc.text(title, 40, 62);
  doc.setFont("helvetica", "normal"); doc.setFontSize(10);
  let y = 90;
  const cols = header[0];
  const colW = (595 - 80) / cols.length;
  doc.setFont("helvetica", "bold");
  cols.forEach((h, i) => doc.text(h, 40 + i * colW, y));
  doc.setFont("helvetica", "normal");
  y += 16;
  for (const r of rows) {
    if (y > 780) { doc.addPage(); y = 40; }
    r.forEach((c, i) => doc.text(String(c ?? "").substring(0, 30), 40 + i * colW, y));
    y += 14;
  }
  if (footer) { y += 10; doc.setFont("helvetica", "bold"); doc.text(footer, 40, y); }
  doc.save(`vendorhub-${title.toLowerCase().replace(/\s+/g, "-")}.pdf`);
}
