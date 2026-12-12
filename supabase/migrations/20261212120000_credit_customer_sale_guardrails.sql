-- Make phone validation and customer reuse authoritative in the database.
-- Customer creation and the sale remain in one transaction, so failed credit
-- rules roll back the customer insert as well as every sale/stock change.
DROP FUNCTION IF EXISTS public.record_sale_bundle(jsonb,uuid,boolean,date,text,uuid,text,text);
CREATE FUNCTION public.record_sale_bundle(
  _items jsonb, _customer_id uuid DEFAULT NULL, _is_credit boolean DEFAULT false,
  _due_date date DEFAULT NULL, _override_reason text DEFAULT NULL,
  _request_id uuid DEFAULT gen_random_uuid(), _new_customer_name text DEFAULT NULL,
  _customer_phone text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  item jsonb;
  product public.products%ROWTYPE;
  sale_id uuid;
  basket_total numeric:=0;
  qty numeric;
  lines integer;
  unique_products integer;
  names text[]:='{}';
  vendor uuid:=auth.uid();
  prior public.sale_bundle_requests%ROWTYPE;
  cid uuid:=_customer_id;
  normalized_phone text;
BEGIN
  IF vendor IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
  _request_id:=COALESCE(_request_id,gen_random_uuid());
  PERFORM pg_advisory_xact_lock(hashtextextended(vendor::text||_request_id::text,0));
  SELECT * INTO prior FROM public.sale_bundle_requests WHERE user_id=vendor AND request_id=_request_id;
  IF FOUND THEN RETURN jsonb_build_object('sale_id',prior.sale_id,'total',prior.total); END IF;

  IF _is_credit THEN
    IF _due_date IS NULL OR _due_date < (now() AT TIME ZONE 'Africa/Nairobi')::date THEN
      RAISE EXCEPTION 'Due date must be today or later';
    END IF;
    normalized_phone:=public.normalize_kenyan_phone(_customer_phone);
    IF normalized_phone IS NULL OR normalized_phone !~ '^254[17][0-9]{8}$' THEN
      RAISE EXCEPTION 'A valid Kenyan phone number is required for credit sales';
    END IF;
    IF cid IS NULL THEN
      IF NULLIF(trim(_new_customer_name),'') IS NULL THEN RAISE EXCEPTION 'Credit sale requires a customer'; END IF;
      -- Serialize same-phone customer creation so simultaneous requests cannot
      -- both miss the existing row and create duplicate customer records.
      PERFORM pg_advisory_xact_lock(hashtextextended(vendor::text||normalized_phone,1));
      SELECT id INTO cid FROM public.customers
        WHERE user_id=vendor AND lower(trim(name))=lower(trim(_new_customer_name))
          AND phone=normalized_phone LIMIT 1;
      IF cid IS NULL THEN
        INSERT INTO public.customers(user_id,name,phone)
          VALUES(vendor,trim(_new_customer_name),normalized_phone) RETURNING id INTO cid;
      END IF;
    ELSE
      IF NOT EXISTS (SELECT 1 FROM public.customers WHERE id=cid AND user_id=vendor) THEN
        RAISE EXCEPTION 'Customer does not belong to this vendor';
      END IF;
      UPDATE public.customers SET phone=normalized_phone WHERE id=cid;
    END IF;
  END IF;

  IF _items IS NULL OR jsonb_typeof(_items) IS DISTINCT FROM 'array'
     OR jsonb_array_length(_items)=0 OR jsonb_array_length(_items)>100 THEN
    RAISE EXCEPTION 'Products must be supplied as a non-empty list';
  END IF;
  SELECT count(*),count(DISTINCT value->>'product_id') INTO lines,unique_products
    FROM jsonb_array_elements(_items);
  IF lines<>unique_products THEN RAISE EXCEPTION 'Add each product once and change its quantity'; END IF;

  -- Lock and validate every line before inserting a sale or changing stock.
  FOR item IN SELECT value FROM jsonb_array_elements(_items) LOOP
    qty:=NULLIF(item->>'quantity','')::numeric;
    IF qty IS NULL OR qty<=0 THEN RAISE EXCEPTION 'Every product quantity must be positive'; END IF;
    SELECT * INTO product FROM public.products
      WHERE id=(item->>'product_id')::uuid AND user_id=vendor AND is_active FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Product not found or inactive'; END IF;
    IF product.current_stock<qty THEN RAISE EXCEPTION 'insufficient stock for %',product.name; END IF;
    basket_total:=basket_total+(qty*product.selling_price);
    names:=array_append(names,product.name);
  END LOOP;

  INSERT INTO public.sales(user_id,product_name_snapshot,quantity,unit_price,total,customer_id,is_credit,due_date,credit_override_reason)
    VALUES(vendor,'Basket ('||lines||' items): '||array_to_string(names,', '),1,basket_total,basket_total,
      cid,_is_credit,_due_date,NULLIF(trim(_override_reason),'')) RETURNING id INTO sale_id;
  FOR item IN SELECT value FROM jsonb_array_elements(_items) LOOP
    qty:=(item->>'quantity')::numeric;
    SELECT * INTO product FROM public.products WHERE id=(item->>'product_id')::uuid AND user_id=vendor FOR UPDATE;
    UPDATE public.products SET current_stock=current_stock-qty,updated_at=now() WHERE id=product.id;
    INSERT INTO public.stock_history(user_id,product_id,change_type,quantity,note)
      VALUES(vendor,product.id,'sale',-qty,'Sale '||sale_id::text);
    INSERT INTO public.sale_items(sale_id,user_id,product_id,product_name_snapshot,quantity,unit_price,total)
      VALUES(sale_id,vendor,product.id,product.name,qty,product.selling_price,qty*product.selling_price);
  END LOOP;
  INSERT INTO public.sale_bundle_requests(user_id,request_id,sale_id,total)
    VALUES(vendor,_request_id,sale_id,basket_total);
  RETURN jsonb_build_object('sale_id',sale_id,'total',basket_total);
END $$;
REVOKE ALL ON FUNCTION public.record_sale_bundle(jsonb,uuid,boolean,date,text,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_sale_bundle(jsonb,uuid,boolean,date,text,uuid,text,text) TO authenticated;

-- Retain a single callable stock-loss function signature (the request ID has a
-- default, so callers may still pass the historical four required arguments).
DROP FUNCTION IF EXISTS public.record_stock_loss(uuid,numeric,text,text);
