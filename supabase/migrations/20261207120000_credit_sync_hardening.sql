-- Close credit, sync and payment integrity gaps found during project review.
CREATE TABLE IF NOT EXISTS public.vendor_action_requests (
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  request_id uuid NOT NULL,
  action text NOT NULL,
  result_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY(user_id, request_id)
);
CREATE TABLE IF NOT EXISTS public.credit_payment_requests (
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  request_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY(user_id,request_id)
);
ALTER TABLE public.credit_payment_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.credit_payment_requests FROM PUBLIC,anon,authenticated;
GRANT ALL ON public.credit_payment_requests TO service_role;
ALTER TABLE public.vendor_action_requests ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS own_vendor_action_requests ON public.vendor_action_requests;
CREATE POLICY own_vendor_action_requests ON public.vendor_action_requests FOR SELECT TO authenticated USING (user_id=auth.uid());
REVOKE ALL ON public.vendor_action_requests FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.vendor_action_requests TO authenticated;
GRANT ALL ON public.vendor_action_requests TO service_role;

-- Validate new/updated data without making legacy rows block migration.
ALTER TABLE public.customers DROP CONSTRAINT IF EXISTS customers_kenyan_phone_format;
ALTER TABLE public.customers ADD CONSTRAINT customers_kenyan_phone_format
 CHECK(phone IS NULL OR phone ~ '^254[17][0-9]{8}$') NOT VALID;
ALTER TABLE public.sales DROP CONSTRAINT IF EXISTS sales_credit_due_date_not_past;
ALTER TABLE public.sales ADD CONSTRAINT sales_credit_due_date_not_past
 CHECK(NOT is_credit OR (due_date IS NOT NULL AND due_date >= (date AT TIME ZONE 'Africa/Nairobi')::date)) NOT VALID;

-- Recreate bundle RPC to create/find a customer and commit the sale atomically.
DROP FUNCTION IF EXISTS public.record_sale_bundle(jsonb,uuid,boolean,date,text,uuid);
CREATE FUNCTION public.record_sale_bundle(
  _items jsonb, _customer_id uuid DEFAULT NULL, _is_credit boolean DEFAULT false,
  _due_date date DEFAULT NULL, _override_reason text DEFAULT NULL,
  _request_id uuid DEFAULT gen_random_uuid(), _new_customer_name text DEFAULT NULL,
  _customer_phone text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE item jsonb; product public.products%ROWTYPE; sale_id uuid; basket_total numeric:=0; qty numeric;
  lines integer; unique_products integer; names text[]:='{}'; vendor uuid:=auth.uid(); prior public.sale_bundle_requests%ROWTYPE; cid uuid:=_customer_id;
BEGIN
  IF vendor IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
  _request_id:=COALESCE(_request_id,gen_random_uuid());
  PERFORM pg_advisory_xact_lock(hashtextextended(vendor::text||_request_id::text,0));
  SELECT * INTO prior FROM public.sale_bundle_requests WHERE user_id=vendor AND request_id=_request_id;
  IF FOUND THEN RETURN jsonb_build_object('sale_id',prior.sale_id,'total',prior.total); END IF;
  IF _is_credit AND (_due_date IS NULL OR _due_date < (now() AT TIME ZONE 'Africa/Nairobi')::date) THEN RAISE EXCEPTION 'Due date must be today or later'; END IF;
  IF _is_credit AND cid IS NULL THEN
    IF NULLIF(trim(_new_customer_name),'') IS NULL THEN RAISE EXCEPTION 'Credit sale requires a customer'; END IF;
    IF public.normalize_kenyan_phone(_customer_phone) IS NULL OR public.normalize_kenyan_phone(_customer_phone) !~ '^254[17][0-9]{8}$' THEN RAISE EXCEPTION 'Enter a valid Kenyan phone number'; END IF;
    SELECT id INTO cid FROM public.customers WHERE user_id=vendor AND lower(trim(name))=lower(trim(_new_customer_name))
      AND phone=public.normalize_kenyan_phone(_customer_phone) LIMIT 1;
    IF cid IS NULL THEN
      INSERT INTO public.customers(user_id,name,phone) VALUES(vendor,trim(_new_customer_name),public.normalize_kenyan_phone(_customer_phone)) RETURNING id INTO cid;
    END IF;
  ELSIF _is_credit THEN
    IF NOT EXISTS (SELECT 1 FROM public.customers WHERE id=cid AND user_id=vendor) THEN RAISE EXCEPTION 'Customer does not belong to this vendor'; END IF;
    IF _customer_phone IS NOT NULL AND (public.normalize_kenyan_phone(_customer_phone) !~ '^254[17][0-9]{8}$') THEN RAISE EXCEPTION 'Enter a valid Kenyan phone number'; END IF;
    IF _customer_phone IS NOT NULL THEN UPDATE public.customers SET phone=public.normalize_kenyan_phone(_customer_phone) WHERE id=cid; END IF;
  END IF;
  IF _items IS NULL OR jsonb_typeof(_items) IS DISTINCT FROM 'array' OR jsonb_array_length(_items)=0 OR jsonb_array_length(_items)>100 THEN RAISE EXCEPTION 'Products must be supplied as a non-empty list'; END IF;
  SELECT count(*),count(DISTINCT value->>'product_id') INTO lines,unique_products FROM jsonb_array_elements(_items);
  IF lines<>unique_products THEN RAISE EXCEPTION 'Add each product once and change its quantity'; END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(_items) LOOP
    qty:=NULLIF(item->>'quantity','')::numeric;
    IF qty IS NULL OR qty<=0 THEN RAISE EXCEPTION 'Every product quantity must be positive'; END IF;
    SELECT * INTO product FROM public.products WHERE id=(item->>'product_id')::uuid AND user_id=vendor AND is_active FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Product not found or inactive'; END IF;
    IF product.current_stock<qty THEN RAISE EXCEPTION 'insufficient stock for %',product.name; END IF;
    basket_total:=basket_total+(qty*product.selling_price); names:=array_append(names,product.name);
  END LOOP;
  INSERT INTO public.sales(user_id,product_name_snapshot,quantity,unit_price,total,customer_id,is_credit,due_date,credit_override_reason)
    VALUES(vendor,'Basket ('||lines||' items): '||array_to_string(names,', '),1,basket_total,basket_total,cid,_is_credit,_due_date,NULLIF(trim(_override_reason),'')) RETURNING id INTO sale_id;
  FOR item IN SELECT value FROM jsonb_array_elements(_items) LOOP
    qty:=(item->>'quantity')::numeric;
    SELECT * INTO product FROM public.products WHERE id=(item->>'product_id')::uuid AND user_id=vendor FOR UPDATE;
    UPDATE public.products SET current_stock=current_stock-qty,updated_at=now() WHERE id=product.id;
    INSERT INTO public.stock_history(user_id,product_id,change_type,quantity,note) VALUES(vendor,product.id,'sale',-qty,'Sale '||sale_id::text);
    INSERT INTO public.sale_items(sale_id,user_id,product_id,product_name_snapshot,quantity,unit_price,total)
      VALUES(sale_id,vendor,product.id,product.name,qty,product.selling_price,qty*product.selling_price);
  END LOOP;
  INSERT INTO public.sale_bundle_requests(user_id,request_id,sale_id,total) VALUES(vendor,_request_id,sale_id,basket_total);
  RETURN jsonb_build_object('sale_id',sale_id,'total',basket_total);
END $$;
REVOKE ALL ON FUNCTION public.record_sale_bundle(jsonb,uuid,boolean,date,text,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_sale_bundle(jsonb,uuid,boolean,date,text,uuid,text,text) TO authenticated;

-- Repair the unowned legacy loss function and keep its event audit value.
CREATE OR REPLACE FUNCTION public.record_stock_loss(_product_id uuid,_quantity numeric,_reason text,_note text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE uid uuid:=auth.uid(); p public.products%ROWTYPE;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
  IF _quantity<=0 THEN RAISE EXCEPTION 'quantity must be positive'; END IF;
  IF _reason NOT IN ('spoilage','damage','theft','personal_use','correction') THEN RAISE EXCEPTION 'invalid reason'; END IF;
  SELECT * INTO p FROM public.products WHERE id=_product_id AND user_id=uid FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'product not found'; END IF;
  IF p.current_stock<_quantity THEN RAISE EXCEPTION 'quantity exceeds current stock'; END IF;
  UPDATE public.products SET current_stock=current_stock-_quantity,updated_at=now() WHERE id=p.id;
  INSERT INTO public.stock_history(user_id,product_id,change_type,quantity,note,reason,value)
    VALUES(uid,p.id,'loss',-_quantity,_note,_reason,_quantity*p.cost_price);
END $$;
REVOKE ALL ON FUNCTION public.record_stock_loss(uuid,numeric,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_stock_loss(uuid,numeric,text,text) TO authenticated;

-- Idempotent restock records its landed unit cost and supplier in the event note.
DROP FUNCTION IF EXISTS public.record_restock(uuid,numeric,text);
CREATE FUNCTION public.record_restock(_product_id uuid,_quantity numeric,_note text DEFAULT NULL,
 _cost_price numeric DEFAULT NULL,_vendor_name text DEFAULT NULL,_request_id uuid DEFAULT gen_random_uuid())
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE uid uuid:=auth.uid(); p public.products%ROWTYPE; inserted integer;
BEGIN
 IF uid IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
 IF _quantity<=0 THEN RAISE EXCEPTION 'quantity must be positive'; END IF;
 IF _cost_price IS NOT NULL AND _cost_price<0 THEN RAISE EXCEPTION 'cost price cannot be negative'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(uid::text||_request_id::text,0));
 INSERT INTO public.vendor_action_requests(user_id,request_id,action) VALUES(uid,_request_id,'restock') ON CONFLICT DO NOTHING;
 GET DIAGNOSTICS inserted=ROW_COUNT; IF inserted=0 THEN RETURN; END IF;
 SELECT * INTO p FROM public.products WHERE id=_product_id AND user_id=uid FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'product not found'; END IF;
 UPDATE public.products SET current_stock=current_stock+_quantity,
   cost_price=COALESCE(_cost_price,cost_price),updated_at=now() WHERE id=p.id;
 INSERT INTO public.stock_history(user_id,product_id,change_type,quantity,note,value)
 VALUES(uid,p.id,'restock',_quantity,concat_ws(' · ',NULLIF(_note,''),CASE WHEN NULLIF(trim(_vendor_name),'') IS NOT NULL THEN 'Vendor: '||trim(_vendor_name) END),_quantity*COALESCE(_cost_price,p.cost_price));
END $$;
REVOKE ALL ON FUNCTION public.record_restock(uuid,numeric,text,numeric,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_restock(uuid,numeric,text,numeric,text,uuid) TO authenticated;

-- Keep invalid reasons and missing/foreign products in the review panel, with
-- retries unable to apply the same loss twice.
DROP FUNCTION IF EXISTS public.record_stock_loss(uuid,numeric,text,text);
CREATE FUNCTION public.record_stock_loss(_product_id uuid,_quantity numeric,_reason text,_note text,_request_id uuid DEFAULT gen_random_uuid())
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE uid uuid:=auth.uid(); p public.products%ROWTYPE; inserted integer;
BEGIN
 IF uid IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
 IF _quantity<=0 THEN RAISE EXCEPTION 'quantity must be positive'; END IF;
 IF _reason NOT IN('spoilage','damage','theft','personal_use','correction') THEN RAISE EXCEPTION 'invalid reason'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(uid::text||_request_id::text,0));
 INSERT INTO public.vendor_action_requests(user_id,request_id,action) VALUES(uid,_request_id,'loss') ON CONFLICT DO NOTHING;
 GET DIAGNOSTICS inserted=ROW_COUNT; IF inserted=0 THEN RETURN; END IF;
 SELECT * INTO p FROM public.products WHERE id=_product_id AND user_id=uid FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'product not found'; END IF;
 IF p.current_stock<_quantity THEN RAISE EXCEPTION 'quantity exceeds current stock'; END IF;
 UPDATE public.products SET current_stock=current_stock-_quantity,updated_at=now() WHERE id=p.id;
 INSERT INTO public.stock_history(user_id,product_id,change_type,quantity,note,reason,value) VALUES(uid,p.id,'loss',-_quantity,_note,_reason,_quantity*p.cost_price);
END $$;
REVOKE ALL ON FUNCTION public.record_stock_loss(uuid,numeric,text,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_stock_loss(uuid,numeric,text,text,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.record_expense_idempotent(_request_id uuid,_category public.expense_category,_amount numeric,_description text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE uid uuid:=auth.uid(); expense_id uuid; inserted integer;
BEGIN
 IF uid IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
 IF _amount<=0 THEN RAISE EXCEPTION 'amount must be positive'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(uid::text||_request_id::text,0));
 INSERT INTO public.vendor_action_requests(user_id,request_id,action) VALUES(uid,_request_id,'expense') ON CONFLICT DO NOTHING;
 GET DIAGNOSTICS inserted=ROW_COUNT;
 IF inserted=0 THEN RETURN NULL; END IF;
 INSERT INTO public.expenses(user_id,category,amount,description) VALUES(uid,_category,_amount,_description) RETURNING id INTO expense_id;
 UPDATE public.vendor_action_requests SET result_id=expense_id WHERE user_id=uid AND request_id=_request_id;
 RETURN expense_id;
END $$;
REVOKE ALL ON FUNCTION public.record_expense_idempotent(uuid,public.expense_category,numeric,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_expense_idempotent(uuid,public.expense_category,numeric,text) TO authenticated;

-- Oldest-first, overpayment-safe manual payments, deduped across lost replies.
DROP FUNCTION IF EXISTS public.record_customer_credit_payment(uuid,numeric,text);
CREATE FUNCTION public.record_customer_credit_payment(_sale_id uuid,_amount numeric,_note text DEFAULT NULL,_request_id uuid DEFAULT gen_random_uuid())
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE uid uuid:=auth.uid(); cid uuid; remaining numeric:=_amount; balance numeric; n integer:=0; r record; inserted integer;
BEGIN
 IF uid IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
 IF _amount<=0 THEN RAISE EXCEPTION 'amount must be positive'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(uid::text||_request_id::text,0));
 INSERT INTO public.credit_payment_requests(user_id,request_id) VALUES(uid,_request_id) ON CONFLICT DO NOTHING;
 GET DIAGNOSTICS inserted=ROW_COUNT; IF inserted=0 THEN RETURN 0; END IF;
 SELECT customer_id INTO cid FROM public.sales WHERE id=_sale_id AND user_id=uid AND is_credit;
 IF cid IS NULL THEN RAISE EXCEPTION 'credit customer not found'; END IF;
 FOR r IN SELECT s.id,s.total,COALESCE(pay.paid,0) paid FROM public.sales s
  LEFT JOIN LATERAL(SELECT sum(cp.amount) paid FROM public.credit_payments cp WHERE cp.sale_id=s.id AND COALESCE(cp.status,'SUCCESS')='SUCCESS') pay ON true
  WHERE s.user_id=uid AND s.customer_id=cid AND s.is_credit ORDER BY s.date,s.id FOR UPDATE OF s
 LOOP
  EXIT WHEN remaining<=0; balance:=GREATEST(r.total-r.paid,0);
  IF balance>0 THEN INSERT INTO public.credit_payments(user_id,sale_id,amount,note,status) VALUES(uid,r.id,LEAST(remaining,balance),_note,'SUCCESS'); remaining:=remaining-LEAST(remaining,balance); n:=n+1; END IF;
 END LOOP;
 IF remaining>0 THEN RAISE EXCEPTION 'payment exceeds customer balance'; END IF;
 UPDATE public.sales s SET credit_paid=(COALESCE((SELECT sum(cp.amount) FROM public.credit_payments cp WHERE cp.sale_id=s.id AND COALESCE(cp.status,'SUCCESS')='SUCCESS'),0)>=s.total)
  WHERE s.user_id=uid AND s.customer_id=cid AND s.is_credit;
 RETURN n;
END $$;
REVOKE ALL ON FUNCTION public.record_customer_credit_payment(uuid,numeric,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_customer_credit_payment(uuid,numeric,text,uuid) TO authenticated;

-- Never give free timeliness points without settled history; overdue debt reduces
-- timeliness directly. A new customer with overdue debt is treated as established.
CREATE OR REPLACE FUNCTION public.compute_customer_credit(_customer_id uuid)
RETURNS public.customer_credit_profiles LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE c public.customers%ROWTYPE; cfg public.credit_settings%ROWTYPE; p public.customer_credit_profiles%ROWTYPE;
 n_credit integer; n_purchases integer; months_known numeric; credit_given numeric; repaid numeric; avg_late numeric; owed numeric; overdue numeric; avg_purchase numeric;
 rp numeric; tp numeric; lp numeric; fp numeric; ep numeric; score_value numeric; cat text; lim numeric; mult numeric;
BEGIN
 SELECT * INTO c FROM public.customers WHERE id=_customer_id; IF NOT FOUND THEN RETURN NULL; END IF;
 INSERT INTO public.credit_settings(vendor_id) VALUES(c.user_id) ON CONFLICT DO NOTHING;
 SELECT * INTO cfg FROM public.credit_settings WHERE vendor_id=c.user_id;
 SELECT count(*) FILTER(WHERE is_credit),count(*) FILTER(WHERE date>=CURRENT_DATE-90),
  COALESCE(sum(total) FILTER(WHERE is_credit AND (credit_paid OR due_date<CURRENT_DATE)),0),
  COALESCE(sum(LEAST(total,paid)) FILTER(WHERE is_credit AND (credit_paid OR due_date<CURRENT_DATE)),0),
  COALESCE(avg(GREATEST((paid_on::date-COALESCE(due_date,date::date))::numeric,0)) FILTER(WHERE is_credit AND credit_paid AND paid_on IS NOT NULL),0),
  COALESCE(sum(balance),0),COALESCE(sum(balance) FILTER(WHERE due_date<CURRENT_DATE-cfg.grace_days),0),
  COALESCE(avg(total) FILTER(WHERE rn<=5),0),COALESCE(extract(epoch FROM(now()-min(date)))/2629800,0)
 INTO n_credit,n_purchases,credit_given,repaid,avg_late,owed,overdue,avg_purchase,months_known FROM (
  SELECT s.*,COALESCE(pay.paid,0) paid,GREATEST(s.total-COALESCE(pay.paid,0),0) balance,pay.paid_on,row_number() OVER(ORDER BY s.date DESC,s.id DESC) rn
  FROM public.sales s LEFT JOIN LATERAL(SELECT sum(cp.amount) paid,max(cp.date) FILTER(WHERE cp.status='SUCCESS') paid_on FROM public.credit_payments cp WHERE cp.sale_id=s.id AND COALESCE(cp.status,'SUCCESS')='SUCCESS') pay ON true WHERE s.customer_id=_customer_id
 ) ledger;
 rp:=CASE WHEN credit_given<=0 THEN 0 ELSE LEAST(repaid/credit_given,1)*cfg.repayment_weight END;
 tp:=CASE WHEN n_credit=0 THEN 0 WHEN repaid=0 AND overdue>0 THEN 0 WHEN repaid=0 THEN 0 ELSE GREATEST(cfg.timeliness_weight-avg_late*2.5,0) END;
 lp:=LEAST(months_known/12,1)*cfg.relationship_weight; fp:=LEAST(n_purchases::numeric/12,1)*cfg.frequency_weight;
 IF n_credit<3 AND overdue=0 THEN
   score_value:=50; ep:=GREATEST(50-rp-tp-lp-fp,0); cat:='Yellow'; lim:=cfg.starter_limit;
 ELSE
   score_value:=LEAST(GREATEST(rp+tp+lp+fp+cfg.exposure_weight,0),100);
   cat:=CASE WHEN score_value>=cfg.green_threshold THEN 'Green' WHEN score_value>=cfg.yellow_threshold THEN 'Yellow' ELSE 'Red' END;
   mult:=CASE cat WHEN 'Green' THEN cfg.green_multiplier WHEN 'Yellow' THEN cfg.yellow_multiplier ELSE cfg.red_multiplier END;
   lim:=GREATEST(cfg.starter_limit,LEAST(cfg.max_limit,round((avg_purchase*mult)/50)*50));
   IF cat='Yellow' THEN lim:=GREATEST(lim,cfg.starter_limit); END IF;
   ep:=(1-LEAST(owed/GREATEST(lim,1),1))*cfg.exposure_weight;
   score_value:=round(LEAST(GREATEST(rp+tp+lp+fp+ep,0),100),2);
   cat:=CASE WHEN score_value>=cfg.green_threshold THEN 'Green' WHEN score_value>=cfg.yellow_threshold THEN 'Yellow' ELSE 'Red' END;
   mult:=CASE cat WHEN 'Green' THEN cfg.green_multiplier WHEN 'Yellow' THEN cfg.yellow_multiplier ELSE cfg.red_multiplier END;
   lim:=GREATEST(cfg.starter_limit,LEAST(cfg.max_limit,round((avg_purchase*mult)/50)*50));
   IF cat='Yellow' THEN lim:=GREATEST(lim,cfg.starter_limit); END IF;
 END IF;
 INSERT INTO public.customer_credit_profiles(customer_id,vendor_id,score,category,credit_limit,outstanding,overdue_amount,is_new,score_breakdown,computed_at)
 VALUES(_customer_id,c.user_id,score_value,cat,lim,owed,overdue,n_credit<3 AND overdue=0,jsonb_build_object('repayment',round(rp,2),'timeliness',round(tp,2),'relationship',round(lp,2),'frequency',round(fp,2),'exposure',round(ep,2)),now())
 ON CONFLICT(customer_id) DO UPDATE SET vendor_id=excluded.vendor_id,score=excluded.score,category=excluded.category,credit_limit=excluded.credit_limit,outstanding=excluded.outstanding,overdue_amount=excluded.overdue_amount,is_new=excluded.is_new,score_breakdown=excluded.score_breakdown,computed_at=excluded.computed_at RETURNING * INTO p;
 INSERT INTO public.credit_score_history(customer_id,vendor_id,score,category,credit_limit) SELECT _customer_id,c.user_id,score_value,cat,lim WHERE NOT EXISTS(SELECT 1 FROM public.credit_score_history h WHERE h.customer_id=_customer_id AND h.recorded_at>now()-interval '1 hour');
 RETURN p;
END $$;

-- Derived/audit tables are readable by their owner but only trusted functions
-- and service role may change them.
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['credit_overrides','customer_credit_profiles','credit_score_history','credit_settings'] LOOP
  EXECUTE format('DROP POLICY IF EXISTS vendor_owns_rows ON public.%I',t);
  EXECUTE format('CREATE POLICY vendor_reads_rows ON public.%I FOR SELECT TO authenticated USING (vendor_id=auth.uid())',t);
  EXECUTE format('REVOKE INSERT,UPDATE,DELETE ON public.%I FROM authenticated',t);
  EXECUTE format('GRANT SELECT ON public.%I TO authenticated',t);
 END LOOP;
END $$;
REVOKE INSERT,UPDATE,DELETE ON public.credit_payments FROM authenticated;
GRANT SELECT ON public.credit_payments TO authenticated;

-- Clear abandoned STK requests so one silent Daraja callback cannot lock a debt.
UPDATE public.credit_payments SET status='FAILED',result_description='Payment request expired.'
 WHERE status='PENDING' AND created_at < now()-interval '15 minutes';
CREATE OR REPLACE FUNCTION public.expire_pending_mpesa_payments()
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE n integer; BEGIN
 UPDATE public.credit_payments SET status='FAILED',result_description='Payment request expired.'
 WHERE status='PENDING' AND created_at < now()-interval '15 minutes'; GET DIAGNOSTICS n=ROW_COUNT; RETURN n;
END $$;
REVOKE ALL ON FUNCTION public.expire_pending_mpesa_payments() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.expire_pending_mpesa_payments() TO service_role;
CREATE OR REPLACE FUNCTION public.create_pending_mpesa_payment(_sale_id uuid,_amount numeric,_phone_number text)
RETURNS public.credit_payments LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE s public.sales%ROWTYPE; paid numeric; p public.credit_payments%ROWTYPE;
BEGIN
 UPDATE public.credit_payments SET status='FAILED',result_description='Payment request expired.'
  WHERE status='PENDING' AND created_at<now()-interval '15 minutes';
 SELECT * INTO s FROM public.sales WHERE id=_sale_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'sale not found'; END IF;
 IF NOT s.is_credit OR s.credit_paid THEN RAISE EXCEPTION 'debt is already paid'; END IF;
 SELECT COALESCE(sum(amount),0) INTO paid FROM public.credit_payments WHERE sale_id=s.id AND status='SUCCESS';
 IF _amount<=0 OR _amount>GREATEST(s.total-paid,0) THEN RAISE EXCEPTION 'amount exceeds outstanding balance'; END IF;
 IF EXISTS(SELECT 1 FROM public.credit_payments WHERE sale_id=s.id AND status='PENDING') THEN RAISE EXCEPTION 'a payment request is already pending'; END IF;
 INSERT INTO public.credit_payments(user_id,sale_id,amount,phone_number,status)
 VALUES(s.user_id,s.id,_amount,public.normalize_kenyan_phone(_phone_number),'PENDING') RETURNING * INTO p;
 RETURN p;
END $$;
REVOKE ALL ON FUNCTION public.create_pending_mpesa_payment(uuid,numeric,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.create_pending_mpesa_payment(uuid,numeric,text) TO service_role;

-- Point the hosted reminder job at this project and read its credential from
-- Vault instead of embedding it in cron.job.command.
CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pg_net WITH SCHEMA extensions;
SELECT cron.unschedule('vendorhub-daily-debt-reminders')
 WHERE EXISTS(SELECT 1 FROM cron.job WHERE jobname='vendorhub-daily-debt-reminders');
SELECT cron.schedule('vendorhub-daily-debt-reminders','0 4 * * *',$job$
 SELECT net.http_post(
   url := 'https://ibivokyralgxxqkfdcpm.supabase.co/functions/v1/debt-reminders',
   headers := jsonb_build_object('Content-Type','application/json',
     'x-cron-secret',(SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET' LIMIT 1)),
   body := '{}'::jsonb
 );
$job$);
