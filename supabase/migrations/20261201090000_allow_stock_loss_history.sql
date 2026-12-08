-- Stock loss is recorded as a stock_history event by record_stock_loss().
-- Keep this constraint in sync with all supported stock change types.
ALTER TABLE public.stock_history
  DROP CONSTRAINT IF EXISTS stock_history_change_type_check;

ALTER TABLE public.stock_history
  ADD CONSTRAINT stock_history_change_type_check
  CHECK (change_type IN ('restock', 'sale', 'adjustment', 'loss'));
