import { supabase } from "@/integrations/supabase/client";
import { getDB, type QueueItem } from "./db";

export type SyncResult = { synced: number; needsReview: number };

function isStockConflict(message: string) {
  const m = message.toLowerCase();
  return m.includes("insufficient stock") || m.includes("product not found") || m.includes("exceeds current stock");
}

/** Replay one queued action against the backend. Throws for retryable errors. */
async function replay(item: QueueItem) {
  const db = getDB()!;
  const p = item.payload;

  if (item.kind === "sale_bundle") {
    let customerId: string | null = p.customer_id ?? null;
    if (p.is_credit && !customerId && p.new_customer_name) {
      let customerQuery = supabase.from("customers").select("id").eq("user_id", p.user_id).eq("name", p.new_customer_name);
      customerQuery = p.customer_phone ? customerQuery.eq("phone", p.customer_phone) : customerQuery.is("phone", null);
      const { data: existing } = await customerQuery.maybeSingle();
      if (existing) customerId = existing.id;
      else {
        const { data, error } = await supabase.from("customers")
          .insert({ name: p.new_customer_name, phone: p.customer_phone ?? null, user_id: p.user_id })
          .select("id").single();
        if (error) throw error;
        customerId = data.id;
      }
    }
    if (p.is_credit && customerId && p.customer_phone) {
      const { error } = await supabase.from("customers").update({ phone: p.customer_phone }).eq("id", customerId);
      if (error) throw error;
    }
    const { error } = await supabase.rpc("record_sale_bundle" as any, {
      _items: p.items.map((line: any) => ({ product_id: line.product_id, quantity: line.quantity })),
      _customer_id: customerId, _is_credit: p.is_credit,
      _due_date: p.due_date ?? null, _override_reason: p.override_reason ?? null,
      _request_id: p.request_id,
    } as any);
    if (error) throw error;
    if (p.local_row_id) await db.sales.delete(p.local_row_id);
    return;
  }

  if (item.kind === "sale") {
    let customerId: string | null = p.customer_id ?? null;
    if (!customerId && p.new_customer_name) {
      const { data, error } = await supabase
        .from("customers")
        .insert({ name: p.new_customer_name, phone: p.customer_phone ?? null, user_id: p.user_id })
        .select("id")
        .single();
      if (error) throw error;
      customerId = data.id;
    }
    if (p.is_credit && customerId && p.customer_phone) {
      const { error } = await supabase
        .from("customers")
        .update({ phone: p.customer_phone })
        .eq("id", customerId);
      if (error) throw error;
    }
    const { data: saleId, error } = await supabase.rpc("record_sale" as any, {
      _product_id: p.product_id,
      _quantity: p.quantity,
      _unit_price: p.unit_price,
      _customer_id: customerId,
      _is_credit: p.is_credit,
      _due_date: p.due_date ?? null,
      _override_reason: p.override_reason ?? null,
    } as any);
    if (error) throw error;
    await db.sales.delete(p.local_row_id);
    return;
  }

  if (item.kind === "expense") {
    const { error } = await supabase.from("expenses").insert({
      user_id: p.user_id,
      category: p.category,
      amount: p.amount,
      description: p.description,
    } as any);
    if (error) throw error;
    await db.expenses.delete(p.local_row_id);
    return;
  }

  if (item.kind === "restock") {
    const { error } = await supabase.rpc("record_restock" as any, {
      _product_id: p.product_id,
      _quantity: p.quantity,
      _note: p.note ?? null,
    } as any);
    if (error) throw error;
    return;
  }

  if (item.kind === "loss") {
    const { error } = await supabase.rpc("record_stock_loss" as any, {
      _product_id: p.product_id,
      _quantity: p.quantity,
      _reason: p.reason,
      _note: p.note ?? null,
    } as any);
    if (error) throw error;
    return;
  }

  if (item.kind === "credit_payment") {
    const { error } = await supabase.from("credit_payments").insert({
      user_id: p.user_id,
      sale_id: p.sale_id,
      amount: p.amount,
      note: p.note ?? null,
    } as any);
    if (error) throw error;
    if (p.mark_paid) {
      const { error: paidError } = await supabase.from("sales").update({ credit_paid: true } as any).eq("id", p.sale_id);
      // The payment insert already committed. Retrying this queue item could
      // create a duplicate payment, so report the follow-up failure separately.
      if (paidError) console.error("Offline credit payment synced, but marking the sale paid failed:", paidError);
    }
    await db.credit_payments.delete(p.local_row_id);
    return;
  }

  if (item.kind === "product") {
    const { _pending: _pendingLocalFlag, ...productRow } = p.row;
    const { data, error } = await supabase.from("products").insert(productRow as any).select("*").single();
    if (error) throw error;
    await db.products.put(data as any);
    return;
  }
}

let running = false;

/** Replays the pending queue in the order the vendor made the actions. */
export async function processQueue(): Promise<SyncResult> {
  const db = getDB();
  if (!db || running || typeof navigator === "undefined" || !navigator.onLine) {
    return { synced: 0, needsReview: 0 };
  }
  running = true;
  let synced = 0;
  let needsReview = 0;
  try {
    const { data: sessionData } = await supabase.auth.getSession();
    const userId = sessionData.session?.user.id;
    if (!userId) return { synced, needsReview };
    const legacyRows = await db.queue.toArray();
    for (const item of legacyRows) {
      if (item.payload?.user_id || !["restock", "loss"].includes(item.kind)) continue;
      const product = await db.products.get(item.payload?.product_id);
      if (product?.user_id === userId) {
        item.payload.user_id = userId;
        await db.queue.update(item.id!, { payload: item.payload });
      }
    }
    const staleSyncing = await db.queue.where("status").equals("syncing")
      .filter((item) => item.payload?.user_id === userId).toArray();
    for (const item of staleSyncing) await db.queue.update(item.id!, { status: "pending" });
    const items = (await db.queue.where("status").equals("pending").sortBy("createdAt"))
      .filter((item) => item.payload?.user_id === userId);
    for (const item of items) {
      await db.queue.update(item.id!, { status: "syncing" });
      try {
        await replay(item);
        await db.queue.delete(item.id!);
        synced++;
      } catch (err: any) {
        const message = String(err?.message ?? err ?? "Sync failed");
        if (isStockConflict(message)) {
          // Stock would go negative (sold elsewhere first) — never apply silently.
          await db.queue.update(item.id!, { status: "needs_review", reviewReason: message });
          needsReview++;
        } else {
          const attempts = (item.attempts ?? 0) + 1;
          await db.queue.update(item.id!, attempts >= 5
            ? { status: "needs_review", reviewReason: "Retry limit reached. Check your connection and retry this item from the review panel." }
            : { status: "pending", attempts });
          if (attempts >= 5) needsReview++;
          break; // keep order: stop on the first retryable failure
        }
      }
    }
  } finally {
    running = false;
  }
  return { synced, needsReview };
}

/** Drop a reviewed item the vendor chose to discard. */
export async function discardReviewItem(queueId: number) {
  const db = getDB();
  if (!db) return;
  const item = await db.queue.get(queueId);
  if (item?.payload?.local_row_id) {
    const table = item.kind === "sale" ? db.sales
      : item.kind === "expense" ? db.expenses
        : item.kind === "credit_payment" ? db.credit_payments
          : undefined;
    await table?.delete(item.payload.local_row_id).catch(() => {});
  }
  if (item?.kind === "sale_bundle") {
    if (item.payload.local_row_id) await db.sales.delete(item.payload.local_row_id).catch(() => {});
    for (const line of item.payload.items ?? []) {
      const product = await db.products.get(line.product_id);
      if (product) await db.products.put({ ...product, current_stock: Number(product.current_stock) + Number(line.quantity) });
    }
  }
  if (item?.kind === "product" && item.payload?.row?.id) {
    await db.products.delete(item.payload.row.id).catch(() => {});
  }
  await db.queue.delete(queueId);
}

/** Try the queued action again (e.g. after restocking). */
export async function retryReviewItem(queueId: number) {
  const db = getDB();
  if (!db) return;
  await db.queue.update(queueId, { status: "pending", attempts: 0, reviewReason: undefined });
  return processQueue();
}
