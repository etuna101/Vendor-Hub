import { createFileRoute } from "@tanstack/react-router";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useMemo, useRef, useState } from "react";
import { supabase } from "@/integrations/supabase/client";
import { offlineList, recordSaleBundleOfflineFirst } from "@/lib/offline/actions";
import { useOffline } from "@/lib/offline/OfflineProvider";
import { useI18n } from "@/lib/i18n";
import { QuickFilterBar, getPeriodRange, type PeriodKey } from "@/components/QuickFilterBar";
import { formatKsh, formatQty } from "@/lib/format";
import { toast } from "sonner";
import { Plus, ShoppingCart, CloudOff, ShieldCheck, AlertTriangle } from "lucide-react";
import { Modal } from "./app.inventory";
import { AskPaymentDialog } from "@/components/AskPaymentDialog";


export const Route = createFileRoute("/app/sales")({ component: SalesScreen });

type CartLine = { product_id: string; product_name: string; quantity: number; unit_price: number; unit: string };

function SalesScreen() {
  const { t, lang } = useI18n();
  const [period, setPeriod] = useState<PeriodKey>("today");
  const [open, setOpen] = useState(false);
  const [visibleCount, setVisibleCount] = useState(50);
  const [askPay, setAskPay] = useState<{ saleId: string; amount: number; phone?: string | null } | null>(null);
  const { from, to } = getPeriodRange(period);
  const qc = useQueryClient();

  const { data: sales = [], isLoading } = useQuery({
    queryKey: ["sales", period],
    networkMode: "always",
    queryFn: () =>
      offlineList<any>("sales", async () => {
        const { data, error } = await (supabase.from("sales") as any).select("*, customers(name), sale_items(product_name_snapshot,quantity,unit_price,total)").gte("date", from.toISOString()).lte("date", to.toISOString()).order("date", { ascending: false });
        if (error) throw error;
        return data ?? [];
      }, (r) => {
        const d = new Date(r.date).getTime();
        return d >= from.getTime() && d <= to.getTime();
      }).then((rows) => rows.sort((a, b) => +new Date(b.date) - +new Date(a.date))),
  });

  const total = sales.reduce((s: number, r: any) => s + Number(r.total), 0);
  const visibleSales = sales.slice(0, visibleCount);


  return (
    <div className="flex flex-col gap-4">
      <div className="flex items-center justify-between">
        <h1 className="text-2xl font-extrabold">{t("sales")}</h1>
        <button onClick={() => setOpen(true)} className="tap-target inline-flex items-center gap-2 rounded-2xl bg-primary px-4 font-bold text-primary-foreground">
          <Plus size={18} /> {t("newSale")}
        </button>
      </div>
      <QuickFilterBar value={period} onChange={setPeriod} />
      <div className="card-soft flex items-center justify-between p-4">
        <span className="text-sm text-muted-foreground">{t("totalSales")} — {t(period)}</span>
        <span className="text-xl font-extrabold text-primary">{formatKsh(total)}</span>
      </div>
      {isLoading ? <div className="grid gap-2" aria-label={lang === "sw" ? "Inapakia" : "Loading"}>{Array.from({ length: 4 }, (_, i) => <div key={i} className="h-20 animate-pulse rounded-2xl bg-primary/10" />)}</div> : sales.length === 0 ? (
        <div className="card-soft flex flex-col items-center gap-3 p-8 text-center">
          <div className="grid h-16 w-16 place-items-center rounded-full bg-secondary"><ShoppingCart className="text-primary" /></div>
          <p className="text-muted-foreground">{t("empty_sales")}</p>
          <button onClick={() => setOpen(true)} className="tap-target rounded-2xl bg-primary px-6 font-bold text-primary-foreground">{t("newSale")}</button>
        </div>
      ) : (
        <div className="grid gap-2 md:grid-cols-2 xl:grid-cols-3">
          {visibleSales.map((s: any) => (
            <div key={s.id} className="card-soft flex items-start justify-between gap-3 p-4">
              <div className="min-w-0">
                <div className="flex items-center gap-2">
                  <span className="truncate font-bold">{s.sale_items?.length ? (lang === "en" ? `${s.sale_items.length} items` : `Bidhaa ${s.sale_items.length}`) : s.product_name_snapshot}</span>
                  {s.is_credit && !s.credit_paid && <span className="rounded-full bg-danger px-2 py-0.5 text-xs font-bold text-danger-foreground">{lang === "en" ? "Credit" : "Deni"}</span>}
                </div>
                {s.sale_items?.length > 0 && <div className="mt-1 grid gap-0.5 text-sm text-muted-foreground">{s.sale_items.map((line: any, i: number) => <div key={`${s.id}-${i}`}>{line.product_name_snapshot}: {formatQty(Number(line.quantity))} × {formatKsh(Number(line.unit_price))}</div>)}</div>}
                {s.sale_items?.length > 0 && s.customers?.name && <div className="text-sm text-muted-foreground">{s.customers.name}</div>}
                {!s.sale_items?.length && <div className="text-sm text-muted-foreground">
                  {formatQty(Number(s.quantity))} × {formatKsh(Number(s.unit_price))}
                  {s.customers?.name ? ` · ${s.customers.name}` : ""}
                </div>}
                <div className="text-xs text-muted-foreground">{new Date(s.date).toLocaleString(lang === "sw" ? "sw-KE" : "en-KE")}</div>
              </div>
              <div className="text-right text-lg font-extrabold">{formatKsh(Number(s.total))}</div>
            </div>
          ))}
        </div>
      )}
      {!isLoading && visibleCount < sales.length && <button onClick={() => setVisibleCount((count) => count + 50)} className="tap-target rounded-xl border px-4 font-semibold">{lang === "sw" ? "Onyesha mauzo zaidi" : "Show more sales"}</button>}
      {open && (
        <NewSaleDialog
          onClose={() => setOpen(false)}
          onSaved={(payment) => {
            void qc.invalidateQueries({ queryKey: ["sales"] });
            void qc.invalidateQueries({ queryKey: ["sales-14d"] });
            void qc.invalidateQueries({ queryKey: ["products"] });
            void qc.invalidateQueries({ queryKey: ["products-active"] });
            void qc.invalidateQueries({ queryKey: ["dashboard"] });
            void qc.invalidateQueries({ queryKey: ["credit-sales-all"] });
            void qc.invalidateQueries({ queryKey: ["credit-profiles"] });
            void qc.invalidateQueries({ queryKey: ["reports"] });
            setOpen(false);
            if (payment) setAskPay(payment);
          }}
        />
      )}
      {askPay && (
        <AskPaymentDialog
          saleId={askPay.saleId}
          defaultAmount={askPay.amount}
          defaultPhone={askPay.phone ?? ""}
          onClose={() => setAskPay(null)}
          onPaid={() => {
            void qc.invalidateQueries({ queryKey: ["sales"] });
            void qc.invalidateQueries({ queryKey: ["dashboard"] });
            void qc.invalidateQueries({ queryKey: ["credit-sales-all"] });
            void qc.invalidateQueries({ queryKey: ["credit-profiles"] });
          }}
        />
      )}
    </div>
  );
}

function NewSaleDialog({
  onClose,
  onSaved,
}: {
  onClose: () => void;
  onSaved: (payment?: { saleId: string; amount: number; phone?: string | null }) => void;
}) {
  const { t, lang } = useI18n();
  const [productId, setProductId] = useState("");
  const [qty, setQty] = useState<number>(1);
  const [cart, setCart] = useState<CartLine[]>([]);
  const [customerId, setCustomerId] = useState<string>("");
  const [customerPhone, setCustomerPhone] = useState("");
  const [isCredit, setIsCredit] = useState(false);
  const [dueDate, setDueDate] = useState<string>("");
  const [saving, setSaving] = useState(false);
  const savingRef = useRef(false);
  const [newCustomer, setNewCustomer] = useState("");
  const [overrideReason, setOverrideReason] = useState("");

  const { online, refresh } = useOffline();

  const { data: products = [] } = useQuery({
    queryKey: ["products-active"],
    networkMode: "always",
    queryFn: () =>
      offlineList<any>("products", async () => {
        const { data } = await supabase.from("products").select("*").eq("is_active", true).order("name");
        return data ?? [];
      }, (p) => p.is_active !== false).then((rows) => rows.sort((a, b) => String(a.name).localeCompare(String(b.name)))),
  });
  const { data: customers = [] } = useQuery({
    queryKey: ["customers"],
    enabled: online,
    queryFn: async () => {
      const { data } = await supabase.from("customers").select("id, name, phone").order("name");
      return data ?? [];
    },
  });
  const { data: creditProfiles = [] } = useQuery({
    queryKey: ["credit-profiles"], enabled: online && isCredit,
    queryFn: async () => {
      const { error: refreshError } = await supabase.rpc("refresh_my_credit_profiles" as any);
      if (refreshError) throw refreshError;
      const { data, error } = await supabase.from("customer_credit_profiles" as any)
        .select("customer_id,score,category,credit_limit,outstanding,overdue_amount,is_new,score_breakdown");
      if (error) throw error;
      return data ?? [];
    },
  });

  const product = useMemo(() => products.find((p: any) => p.id === productId), [products, productId]);
  const unitPrice = product ? Number(product.selling_price) : 0;
  const cartTotal = cart.reduce((sum, line) => sum + line.quantity * line.unit_price, 0);
  const draftTotal = product ? qty * unitPrice : 0;
  const total = cartTotal + draftTotal;
  const selectedProfile: any = creditProfiles.find((p: any) => p.customer_id === customerId);
  const profile = selectedProfile ?? (customerId || newCustomer.trim()
    ? { score: 50, category: "Yellow", credit_limit: 300, outstanding: 0, overdue_amount: 0, is_new: true }
    : null);
  const blockedReason = profile && isCredit ? profile.category === "Red"
    ? (lang === "en" ? "Red risk: cash only." : "Hatari kubwa: lipa taslimu.")
    : Number(profile.overdue_amount) > 0
      ? (lang === "en" ? "This customer has overdue credit." : "Mteja huyu ana deni lililochelewa.")
      : Number(profile.outstanding) + total > Number(profile.credit_limit)
        ? (lang === "en" ? "This sale is above the remaining credit limit." : "Muuzo huu unazidi salio la kikomo cha deni.") : "" : "";
  const needsOverride = Boolean(blockedReason);

  const addProduct = () => {
    if (!product || qty <= 0) return;
    const existingQty = cart.find((line) => line.product_id === product.id)?.quantity ?? 0;
    if (existingQty + qty > Number(product.current_stock)) {
      toast.error(lang === "en" ? `Only ${formatQty(Number(product.current_stock) - existingQty)} ${product.unit} available` : `Zimebaki ${formatQty(Number(product.current_stock) - existingQty)} ${product.unit}`);
      return;
    }
    setCart((lines) => {
      const found = lines.find((line) => line.product_id === product.id);
      if (found) return lines.map((line) => line.product_id === product.id ? { ...line, quantity: line.quantity + qty } : line);
      return [...lines, { product_id: product.id, product_name: product.name, quantity: qty, unit_price: unitPrice, unit: product.unit }];
    });
    setProductId("");
    setQty(1);
  };

  const submit = async (e: React.FormEvent) => {
    e.preventDefault();
    // State updates render asynchronously; the ref closes the rapid double-tap
    // window before a second submit can allocate a different request ID.
    if (savingRef.current) return;
    if (cart.length === 0) return toast.error(lang === "en" ? "Add at least one product" : "Ongeza bidhaa angalau moja");
    if (product) return toast.error(lang === "en" ? "Add the selected product to the sale first" : "Ongeza bidhaa uliyochagua kwanza");
    const todayNairobi = new Date(Date.now() + 3 * 60 * 60 * 1000).toISOString().slice(0, 10);
    if (isCredit && (!dueDate || dueDate < todayNairobi)) return toast.error(lang === "en" ? "Pick a due date today or later" : "Chagua tarehe ya leo au baadaye");
    if (isCredit && !customerId && !newCustomer.trim()) return toast.error(lang === "en" ? "Enter the debtor's name" : "Weka jina la mdaiwa");
    if (isCredit && !/^((?:\+?254|0)?[17]\d{8})$/.test(customerPhone.replace(/[\s()-]/g, ""))) return toast.error(lang === "en" ? "Enter a valid Kenyan phone number" : "Weka nambari sahihi ya simu ya Kenya");
    if (needsOverride && !overrideReason.trim()) return toast.error(lang === "en" ? "Enter a reason to override this credit rule" : "Eleza sababu ya kuvunja kanuni hii ya deni");
    if (!online && isCredit) return toast.error(lang === "en" ? "Connect to the internet to check this customer's credit limit" : "Unganisha intaneti kuangalia kikomo cha deni cha mteja");
    savingRef.current = true;
    setSaving(true);
    try {
      const res = await recordSaleBundleOfflineFirst({
        items: cart.map(({ product_id, product_name, quantity, unit_price }) => ({ product_id, product_name, quantity, unit_price })),
        customer_id: customerId || null,
        new_customer_name: newCustomer.trim() || undefined,
        customer_phone: customerPhone.trim() || undefined,
        is_credit: isCredit,
        due_date: dueDate || null,
        override_reason: overrideReason.trim() || null,
      });
      await refresh();
      toast.success(
        res.queued
          ? lang === "en" ? "Saved offline — will sync" : "Imehifadhiwa — itasawazishwa"
          : lang === "en" ? "Sale recorded" : "Muuzo umehifadhiwa",
      );
      onSaved(
        !res.queued && res.sale_id
          ? { saleId: res.sale_id, amount: res.total, phone: customerPhone.trim() || null }
          : undefined,
      );
    } catch (err: any) {
      toast.error(err?.message ?? "Failed");
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  };


  return (
    <Modal onClose={onClose} title={t("newSale")}>
      {products.length === 0 ? (
        <p className="text-muted-foreground">{t("empty_products")}</p>
      ) : (
        <form onSubmit={submit} className="flex flex-col gap-3">
          {!online && (
            <p className="flex items-center gap-2 rounded-xl bg-accent/20 p-3 text-sm font-semibold">
              <CloudOff size={16} />
              {lang === "en" ? "No internet — this sale will be saved and synced later." : "Hakuna mtandao — muuzo huu utahifadhiwa na kusawazishwa baadaye."}
            </p>
          )}

          <label className="flex flex-col gap-1">
            <span className="text-sm font-semibold">{t("product")}</span>
            <select value={productId} onChange={(e) => setProductId(e.target.value)} className="tap-target rounded-xl border border-input bg-card px-3">
              <option value="">—</option>
              {products.map((p) => (
                <option key={p.id} value={p.id}>{p.name} ({formatQty(Number(p.current_stock))} {p.unit} · {formatKsh(Number(p.selling_price))})</option>
              ))}
            </select>
          </label>
          <label className="flex flex-col gap-1">
            <span className="text-sm font-semibold">{t("quantity")} {product ? `(${product.unit})` : ""}</span>
            <input type="number" min="0.01" step="0.01" required value={qty} onChange={(e) => setQty(Number(e.target.value))} className="tap-target rounded-xl border border-input bg-card px-4 text-xl font-bold" />
          </label>
          <button type="button" onClick={addProduct} disabled={!product || qty <= 0} className="tap-target rounded-xl border border-primary font-bold text-primary disabled:opacity-50">{lang === "en" ? "+ Add product to sale" : "+ Ongeza bidhaa kwenye mauzo"}</button>
          {cart.length > 0 && <section className="card-soft flex flex-col gap-2 p-3" aria-label={lang === "en" ? "Sale basket" : "Kikapu cha mauzo"}>
            <h2 className="font-bold">{lang === "en" ? "Items in this sale" : "Bidhaa katika muuzo huu"}</h2>
            {cart.map((line) => <div key={line.product_id} className="flex items-center justify-between gap-2 rounded-lg bg-background p-2">
              <div className="min-w-0"><div className="truncate font-semibold">{line.product_name}</div><div className="text-xs text-muted-foreground">{formatQty(line.quantity)} {line.unit} × {formatKsh(line.unit_price)}</div></div>
              <div className="flex items-center gap-2"><strong>{formatKsh(line.quantity * line.unit_price)}</strong><button type="button" aria-label={lang === "en" ? `Remove ${line.product_name}` : `Ondoa ${line.product_name}`} onClick={() => setCart((lines) => lines.filter((item) => item.product_id !== line.product_id))} className="tap-target rounded-lg border px-2 text-sm font-bold">×</button></div>
            </div>)}
          </section>}
          <div className="card-soft flex items-center justify-between bg-secondary p-4">
            <span className="font-semibold">{t("total")}{draftTotal > 0 ? (lang === "en" ? " (including item being added)" : " (pamoja na bidhaa inayoongezwa)") : ""}</span>
            <span className="text-2xl font-extrabold text-primary">{formatKsh(total)}</span>
          </div>
          <label className="flex items-center gap-3 rounded-xl border border-border p-3">
            <input type="checkbox" checked={isCredit} onChange={(e) => setIsCredit(e.target.checked)} className="h-5 w-5 accent-primary" />
            <span className="font-semibold">{t("onCredit")}</span>
          </label>
          {isCredit && (
            <div className="flex flex-col gap-2">
              <label className="flex flex-col gap-1">
                <span className="text-sm font-semibold">{t("customer")}</span>
                <select value={customerId} onChange={(e) => {
                  const id = e.target.value;
                  const selected = customers.find((customer: any) => customer.id === id);
                  setCustomerId(id);
                  setCustomerPhone(selected?.phone ?? "");
                }} className="tap-target rounded-xl border border-input bg-card px-3">
                  <option value="">{lang === "en" ? "— pick or add new below —" : "— chagua au ongeza mpya —"}</option>
                  {customers.map((c) => <option key={c.id} value={c.id}>{c.name}{c.phone ? ` · ${c.phone}` : ""}</option>)}
                </select>
              </label>
              {profile && <div className={`rounded-xl border p-3 ${profile.category === "Green" ? "border-green-600 bg-green-50 text-green-950" : profile.category === "Red" ? "border-red-600 bg-red-50 text-red-950" : "border-yellow-600 bg-yellow-50 text-yellow-950"}`}>
                <div className="flex items-center gap-2 font-bold">{profile.category === "Green" ? <ShieldCheck size={18} /> : <AlertTriangle size={18} />} {profile.is_new ? (lang === "en" ? "New customer" : "Mteja mpya") : profile.category} · {Math.round(Number(profile.score))}/100</div>
                <div className="mt-1 text-sm">{lang === "en" ? "Limit" : "Kikomo"}: {formatKsh(Number(profile.credit_limit))} · {lang === "en" ? "Owed" : "Deni"}: {formatKsh(Number(profile.outstanding))} · {lang === "en" ? "Left" : "Salio"}: {formatKsh(Math.max(Number(profile.credit_limit) - Number(profile.outstanding), 0))}</div>
                {blockedReason && <p className="mt-2 font-semibold" role="alert">{blockedReason} {lang === "en" ? "You can continue by giving an override reason." : "Unaweza kuendelea ukieleza sababu."}</p>}
              </div>}
              {needsOverride && <label className="flex flex-col gap-1"><span className="text-sm font-semibold">{lang === "en" ? "Override reason (required)" : "Sababu ya kuendelea (lazima)"}</span><textarea required value={overrideReason} onChange={(e) => setOverrideReason(e.target.value)} className="min-h-20 rounded-xl border border-input bg-card p-3" /></label>}
              {!customerId && (
                <input placeholder={lang === "en" ? "New customer name" : "Jina la mteja mpya"} value={newCustomer} onChange={(e) => setNewCustomer(e.target.value)} className="tap-target rounded-xl border border-input bg-card px-4" />
              )}
              <label className="flex flex-col gap-1">
                <span className="text-sm font-semibold">{lang === "en" ? "Debtor phone number" : "Nambari ya simu ya mdaiwa"}</span>
                <input type="tel" inputMode="tel" required pattern="(?:\+?254[\s()-]*|0[\s()-]*|)[17](?:[\s()-]*[0-9]){8}" value={customerPhone} onChange={(e) => setCustomerPhone(e.target.value)} placeholder="07XX XXX XXX" className="tap-target rounded-xl border border-input bg-card px-4" />
              </label>
              <label className="flex flex-col gap-1">
                <span className="text-sm font-semibold">{lang === "en" ? "Due date" : "Tarehe ya kulipa"}</span>
                <input type="date" required min={new Date(Date.now() + 3 * 60 * 60 * 1000).toISOString().slice(0, 10)} value={dueDate} onChange={(e) => setDueDate(e.target.value)} className="tap-target rounded-xl border border-input bg-card px-3" />
              </label>
            </div>
          )}
          <div className="mt-2 flex gap-2">
            <button type="button" onClick={onClose} className="tap-target flex-1 rounded-2xl border border-border font-semibold">{t("cancel")}</button>
            <button disabled={saving || cart.length === 0 || Boolean(product) || (needsOverride && !overrideReason.trim())} className="tap-target flex-1 rounded-2xl bg-primary font-bold text-primary-foreground">{lang === "en" ? "Save whole sale" : "Hifadhi mauzo yote"}</button>
          </div>
        </form>
      )}
    </Modal>
  );
}
