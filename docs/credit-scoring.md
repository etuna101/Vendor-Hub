# Customer credit scoring

VendorHub calculates credit scores from saved sales and successful repayments. The database function `compute_customer_credit(customer_id)` is the source of the score; AI only explains the result. The same saved ledger and settings always produce the same score.

New sales are entered as a basket: each product and quantity appears on the bill, while the combined basket is saved as one sale and one credit balance. Stock is reduced for every product in the same database transaction, and M-Pesa/payment requests use the full bill total.

## The score (0–100)

- **Repayment (up to 40):** repayments divided by eligible credit given, multiplied by 40. Only settled or past-due credit is included. If no eligible credit exists, this factor is zero.
- **Timeliness (up to 25):** start at 25 and subtract 2.5 for each average day late on settled credit. The result cannot be below zero.
- **Relationship (up to 15):** months since the first purchase divided by 12, capped at 1, multiplied by 15.
- **Frequency (up to 10):** purchases in the last 90 days divided by 12, capped at 1, multiplied by 10.
- **Exposure (up to 10):** the unused part of the limit as a share of that limit, multiplied by 10.

The settings panel lets a vendor adjust the factor weights, category multipliers, thresholds, grace days, starter limit and maximum limit. Weights must total 100. Defaults are Green 70 / multiplier 3, Yellow 40 / multiplier 1.5, and Red below 40 / multiplier 0.

Customers with fewer than three credit sales are marked **New** and receive score 50 (Yellow) with the configured starter limit (KES 300 by default).

## Credit limit and sale rules

For customers with enough credit history, the limit is the average of the five latest purchase totals multiplied by the category factor (Green 3, Yellow 1.5, Red 0). It is rounded to the nearest KES 50 and capped at the configured maximum (KES 5,000 by default). Yellow customers keep at least the starter limit. Red customers are cash-only unless the vendor records an override reason.

A credit sale is rejected by the database if the customer has a balance overdue past the grace period, the new sale exceeds the limit, or the customer is Red. A reason entered in the sale form overrides these rules and is saved with the vendor, customer, sale amount, score and time in `credit_overrides`. The sale RPC and database trigger perform the check in the same transaction as the inventory update.

Repayment is allocated to the oldest unpaid credit sales first. If the payment does not cover the next sale, the remainder stays as its partial balance. Pending M-Pesa requests do not count as repayments; successful M-Pesa payments do.

## Local setup

1. From the app directory, run `npx supabase start` if using the local Supabase stack.
2. Apply migrations with `npx supabase db reset` for a fresh local database. For an existing linked project, run `npx supabase link --project-ref <project-ref>` once, then `npx supabase db push`.
3. Start the app with `npm run dev` and sign in as a vendor.
4. For three defence examples, replace `YOUR_VENDOR_EMAIL` in `supabase/seed-credit-demo.sql` with that vendor's email and run the SQL file in the local Supabase SQL editor. It creates Green, Yellow and Red sample customers and prints their profile values.
5. Record customer purchases and credit sales, then record full and partial repayments. Check the Credit screen for category counts and overdue balances; edit scoring values under **Credit scoring settings**. The customer name opens its score details and trend chart.
6. To deploy the explanation endpoint, set `GROQ_API_KEY` as a Supabase secret and run `npx supabase functions deploy credit-advisor`. The customer detail page calls it with the computed profile. If Groq is unavailable, the endpoint and page show a rule-based explanation and credit decisions still work.

## Manual acceptance checks

- A customer with fewer than 3 credit sales shows New, 50, Yellow, and the starter limit.
- A fully repaid customer whose eligible amounts are all paid receives the full repayment points; a late settled sale loses 2.5 points per average day late.
- A partial payment reduces outstanding without clearing the sale; a customer payment spanning multiple sales is allocated oldest first.
- A sale past the grace period, above the remaining limit, or for a Red customer is blocked unless the vendor provides a reason. Confirm the override row includes the score and vendor.
- Sign in as a second vendor and confirm the first vendor's profiles, settings, history and overrides are not visible (RLS).
- Change a factor without keeping the total at 100; the settings form must prevent saving.
