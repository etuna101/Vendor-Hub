import { defineTool } from "@lovable.dev/mcp-js";
import { z } from "zod";
import { supabaseForUser } from "../supabase";

export default defineTool({
  name: "record_sale",
  title: "Record a sale",
  description:
    "Record a sale for the signed-in vendor. Checks stock, decrements inventory and logs the sale atomically.",
  inputSchema: {
    product_id: z.string().uuid().describe("Product id from list_products."),
    quantity: z.number().positive().describe("Quantity sold in the product's unit."),
    is_credit: z.boolean().optional().describe("True when the customer is buying on credit (deni)."),
    customer_id: z.string().uuid().optional().describe("Customer id, required for credit sales."),
    due_date: z.string().date().optional().describe("Due date in YYYY-MM-DD format, required for credit sales; must be today or later."),
    idempotency_key: z.string().uuid().describe("Stable UUID for this intended sale. Reuse it if retrying the same request."),
  },
  annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  handler: async ({ product_id, quantity, is_credit, customer_id, due_date, idempotency_key }, ctx) => {
    if (!ctx.isAuthenticated()) return { content: [{ type: "text", text: "Not authenticated" }], isError: true };
    const supabase = supabaseForUser(ctx);

    const { data: product, error: productError } = await supabase
      .from("products")
      .select("id, name, unit, current_stock, selling_price")
      .eq("id", product_id)
      .maybeSingle();
    if (productError) return { content: [{ type: "text", text: productError.message }], isError: true };
    if (!product) return { content: [{ type: "text", text: "Product not found" }], isError: true };

    const price = Number(product.selling_price);
    if (is_credit && !customer_id) {
      return { content: [{ type: "text", text: "customer_id is required for credit sales" }], isError: true };
    }
    const todayNairobi = new Date(Date.now() + 3 * 60 * 60 * 1000).toISOString().slice(0, 10);
    if (is_credit && (!due_date || due_date < todayNairobi)) {
      return { content: [{ type: "text", text: "A due_date today or later is required for credit sales" }], isError: true };
    }

    const { data, error } = await supabase.rpc("record_sale_bundle" as any, {
      _items: [{ product_id, quantity }],
      _is_credit: Boolean(is_credit),
      _customer_id: customer_id ?? (null as unknown as string),
      _due_date: due_date ?? null,
      _request_id: idempotency_key,
    } as any);
    if (error) return { content: [{ type: "text", text: error.message }], isError: true };
    const sale = data as { sale_id: string; total: number };

    const result = {
      sale_id: sale.sale_id,
      product: product.name,
      quantity,
      unit: product.unit,
      unit_price: price,
      total: Number(sale.total),
      is_credit: Boolean(is_credit),
    };
    return {
      content: [{ type: "text", text: `Recorded sale: ${quantity} ${product.unit} of ${product.name} for KES ${result.total}.` }],
      structuredContent: result,
    };
  },
});
