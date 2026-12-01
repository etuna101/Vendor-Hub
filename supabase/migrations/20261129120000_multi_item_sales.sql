-- Record a basket as one atomic request while retaining the existing sales
-- ledger convention. The sale is one debt/invoice row; item detail is separate.
CREATE TABLE IF NOT EXISTS public.sale_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sale_id uuid NOT NULL REFERENCES public.sales(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,
  product_name_snapshot text NOT NULL,
  quantity numeric NOT NULL CHECK (quantity > 0),
  unit_price numeric NOT NULL CHECK (unit_price >= 0),
  total numeric NOT NULL CHECK (total >= 0),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS sale_items_sale_idx ON public.sale_items(sale_id);
CREATE INDEX IF NOT EXISTS sale_items_vendor_idx ON public.sale_items(user_id,created_at);
ALTER TABLE public.sale_items ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS own_sale_items ON public.sale_items;
CREATE POLICY own_sale_items ON public.sale_items FOR ALL TO authenticated
  USING (user_id=auth.uid() AND EXISTS (SELECT 1 FROM public.sales s WHERE s.id=sale_id AND s.user_id=auth.uid()))
  WITH CHECK (user_id=auth.uid()
    AND EXISTS (SELECT 1 FROM public.sales s WHERE s.id=sale_id AND s.user_id=auth.uid())
    AND (product_id IS NULL OR EXISTS (SELECT 1 FROM public.products p WHERE p.id=product_id AND p.user_id=auth.uid())));
GRANT SELECT,INSERT,UPDATE,DELETE ON public.sale_items TO authenticated;
GRANT ALL ON public.sale_items TO service_role;
CREATE TABLE IF NOT EXISTS public.sale_bundle_requests (
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  request_id uuid NOT NULL,
  sale_id uuid NOT NULL REFERENCES public.sales(id) ON DELETE CASCADE,
  total numeric NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY(user_id,request_id)
);
ALTER TABLE public.sale_bundle_requests ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS own_sale_bundle_requests ON public.sale_bundle_requests;
CREATE POLICY own_sale_bundle_requests ON public.sale_bundle_requests FOR SELECT TO authenticated USING (user_id=auth.uid());
GRANT SELECT ON public.sale_bundle_requests TO authenticated;
GRANT ALL ON public.sale_bundle_requests TO service_role;

DROP FUNCTION IF EXISTS public.record_sale_bundle(jsonb,uuid,boolean,date,text);
CREATE OR REPLACE FUNCTION public.record_sale_bundle(
  _items jsonb,
  _customer_id uuid DEFAULT NULL,
  _is_credit boolean DEFAULT false,
  _due_date date DEFAULT NULL,
  _override_reason text DEFAULT NULL,
  _request_id uuid DEFAULT gen_random_uuid()
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE item jsonb; product public.products%ROWTYPE; sale_id uuid; basket_total numeric:=0; qty numeric;
  lines integer; unique_products integer; names text[]:='{}'; vendor uuid:=auth.uid(); prior public.sale_bundle_requests%ROWTYPE;
BEGIN
  IF vendor IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
  _request_id:=COALESCE(_request_id,gen_random_uuid());
  SELECT * INTO prior FROM public.sale_bundle_requests WHERE user_id=vendor AND request_id=_request_id;
  IF FOUND THEN RETURN jsonb_build_object('sale_id',prior.sale_id,'total',prior.total); END IF;
  IF _items IS NULL OR jsonb_typeof(_items) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Products must be supplied as a list'; END IF;
  IF jsonb_array_length(_items)=0 THEN RAISE EXCEPTION 'Add at least one product'; END IF;
  IF jsonb_array_length(_items)>100 THEN RAISE EXCEPTION 'A basket can contain at most 100 product lines'; END IF;
  IF _is_credit AND (_customer_id IS NULL OR _due_date IS NULL) THEN RAISE EXCEPTION 'Credit sale requires a customer and due date'; END IF;
  SELECT count(*),count(DISTINCT value->>'product_id') INTO lines,unique_products FROM jsonb_array_elements(_items);
  IF lines<>unique_products THEN RAISE EXCEPTION 'Add each product once and change its quantity'; END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(_items) LOOP
    qty:=NULLIF(item->>'quantity','')::numeric;
    IF qty IS NULL OR qty<=0 THEN RAISE EXCEPTION 'Every product quantity must be positive'; END IF;
    SELECT * INTO product FROM public.products
      WHERE id=(item->>'product_id')::uuid AND user_id=auth.uid() AND is_active FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Product not found or inactive'; END IF;
    IF product.current_stock<qty THEN RAISE EXCEPTION 'insufficient stock for %',product.name; END IF;
    basket_total:=basket_total+(qty*product.selling_price);
    names:=array_append(names,product.name);
  END LOOP;
  INSERT INTO public.sales(user_id,product_name_snapshot,quantity,unit_price,total,customer_id,is_credit,due_date,credit_override_reason)
    VALUES(vendor,'Basket ('||lines||' items): '||array_to_string(names,', '),1,basket_total,basket_total,
      _customer_id,_is_credit,_due_date,NULLIF(trim(_override_reason),'')) RETURNING id INTO sale_id;
  FOR item IN SELECT value FROM jsonb_array_elements(_items) LOOP
    qty:=(item->>'quantity')::numeric;
    SELECT * INTO product FROM public.products WHERE id=(item->>'product_id')::uuid AND user_id=vendor FOR UPDATE;
    UPDATE public.products SET current_stock=current_stock-qty,updated_at=now() WHERE id=product.id;
    INSERT INTO public.stock_history(user_id,product_id,change_type,quantity,note)
      VALUES(vendor,product.id,'sale',-qty,'Sale '||sale_id::text);
    INSERT INTO public.sale_items(sale_id,user_id,product_id,product_name_snapshot,quantity,unit_price,total)
      VALUES(sale_id,vendor,product.id,product.name,qty,product.selling_price,qty*product.selling_price);
  END LOOP;
  INSERT INTO public.sale_bundle_requests(user_id,request_id,sale_id,total) VALUES(vendor,_request_id,sale_id,basket_total);
  RETURN jsonb_build_object('sale_id',sale_id,'total',basket_total);
END $$;
REVOKE ALL ON FUNCTION public.record_sale_bundle(jsonb,uuid,boolean,date,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_sale_bundle(jsonb,uuid,boolean,date,text,uuid) TO authenticated;

-- Rollback:
-- DROP FUNCTION IF EXISTS public.record_sale_bundle(jsonb,uuid,boolean,date,text,uuid);
-- DROP TABLE IF EXISTS public.sale_items CASCADE;
-- DROP TABLE IF EXISTS public.sale_bundle_requests CASCADE;
