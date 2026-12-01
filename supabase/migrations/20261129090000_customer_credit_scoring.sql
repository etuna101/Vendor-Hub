-- VendorHub rule-based customer credit profiles.
-- Rollback (run manually only if you intend to discard scoring history):
-- DROP TRIGGER IF EXISTS trg_credit_payment_profile ON public.credit_payments;
-- DROP TRIGGER IF EXISTS trg_credit_sale_profile ON public.sales;
-- DROP TRIGGER IF EXISTS trg_credit_sale_enforcement ON public.sales;
-- DROP TRIGGER IF EXISTS trg_credit_settings_profiles ON public.credit_settings;
-- DROP FUNCTION IF EXISTS public.compute_customer_credit(uuid);
-- DROP FUNCTION IF EXISTS public.refresh_credit_profile_from_ledger();
-- DROP FUNCTION IF EXISTS public.enforce_credit_sale();
-- DROP FUNCTION IF EXISTS public.refresh_vendor_credit_profiles();
-- DROP FUNCTION IF EXISTS public.record_customer_credit_payment(uuid,numeric,text);
-- DROP FUNCTION IF EXISTS public.record_sale(uuid,numeric,numeric,uuid,boolean,date,text);
-- DROP TABLE IF EXISTS public.credit_overrides, public.credit_score_history,
--   public.customer_credit_profiles, public.credit_settings CASCADE;
-- ALTER TABLE public.sales DROP COLUMN IF EXISTS credit_override_reason;
-- ALTER TABLE public.sales DROP COLUMN IF EXISTS credit_override_score;

CREATE TABLE IF NOT EXISTS public.credit_settings (
  vendor_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  repayment_weight numeric NOT NULL DEFAULT 40,
  timeliness_weight numeric NOT NULL DEFAULT 25,
  relationship_weight numeric NOT NULL DEFAULT 15,
  frequency_weight numeric NOT NULL DEFAULT 10,
  exposure_weight numeric NOT NULL DEFAULT 10,
  green_threshold numeric NOT NULL DEFAULT 70,
  yellow_threshold numeric NOT NULL DEFAULT 40,
  green_multiplier numeric NOT NULL DEFAULT 3,
  yellow_multiplier numeric NOT NULL DEFAULT 1.5,
  red_multiplier numeric NOT NULL DEFAULT 0,
  grace_days integer NOT NULL DEFAULT 7,
  starter_limit numeric NOT NULL DEFAULT 300,
  max_limit numeric NOT NULL DEFAULT 5000,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT credit_settings_weights_sum CHECK (repayment_weight + timeliness_weight + relationship_weight + frequency_weight + exposure_weight = 100),
  CONSTRAINT credit_settings_nonnegative CHECK (repayment_weight >= 0 AND timeliness_weight >= 0 AND relationship_weight >= 0 AND frequency_weight >= 0 AND exposure_weight >= 0 AND green_multiplier >= 0 AND yellow_multiplier >= 0 AND red_multiplier >= 0),
  CONSTRAINT credit_settings_thresholds CHECK (green_threshold > yellow_threshold AND green_threshold <= 100 AND yellow_threshold >= 0),
  CONSTRAINT credit_settings_limits CHECK (grace_days >= 0 AND starter_limit >= 0 AND max_limit >= starter_limit)
);
ALTER TABLE public.sales ADD COLUMN IF NOT EXISTS credit_override_reason text;
ALTER TABLE public.sales ADD COLUMN IF NOT EXISTS credit_override_score numeric;

-- Extend the existing atomic inventory sale RPC so credit checks and overrides
-- happen in the same transaction as the sale.
DROP FUNCTION IF EXISTS public.record_sale(uuid,numeric,numeric,uuid,boolean);
CREATE FUNCTION public.record_sale(_product_id uuid,_quantity numeric,_unit_price numeric,_customer_id uuid,
  _is_credit boolean,_due_date date DEFAULT NULL,_override_reason text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE _uid uuid:=auth.uid(); _product public.products%ROWTYPE; _sale_id uuid;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
  IF _quantity<=0 THEN RAISE EXCEPTION 'quantity must be positive'; END IF;
  IF _is_credit AND (_customer_id IS NULL OR _due_date IS NULL) THEN RAISE EXCEPTION 'Credit sale requires a customer and due date'; END IF;
  SELECT * INTO _product FROM public.products WHERE id=_product_id AND user_id=_uid FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'product not found'; END IF;
  IF _product.current_stock<_quantity THEN RAISE EXCEPTION 'insufficient stock'; END IF;
  UPDATE public.products SET current_stock=current_stock-_quantity,updated_at=now() WHERE id=_product_id;
  INSERT INTO public.stock_history(user_id,product_id,change_type,quantity,note)
    VALUES(_uid,_product_id,'sale',-_quantity,NULL);
  INSERT INTO public.sales(user_id,product_id,product_name_snapshot,quantity,unit_price,total,customer_id,is_credit,due_date,credit_override_reason)
    VALUES(_uid,_product_id,_product.name,_quantity,_unit_price,_quantity*_unit_price,_customer_id,_is_credit,_due_date,NULLIF(trim(_override_reason),''))
    RETURNING id INTO _sale_id;
  RETURN _sale_id;
END $$;
GRANT EXECUTE ON FUNCTION public.record_sale(uuid,numeric,numeric,uuid,boolean,date,text) TO authenticated;

-- A repayment entered against any customer's credit record is always spread
-- over that customer's oldest unpaid sales first; the final invoice may be partial.
CREATE OR REPLACE FUNCTION public.record_customer_credit_payment(_sale_id uuid,_amount numeric,_note text DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE _uid uuid:=auth.uid(); _cid uuid; _remaining numeric:=_amount; _balance numeric; _n integer:=0; r record;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
  IF _amount<=0 THEN RAISE EXCEPTION 'amount must be positive'; END IF;
  SELECT customer_id INTO _cid FROM public.sales WHERE id=_sale_id AND user_id=_uid AND is_credit;
  IF _cid IS NULL THEN RAISE EXCEPTION 'credit customer not found'; END IF;
  FOR r IN SELECT s.id,s.total,COALESCE(pay.paid,0) paid
    FROM public.sales s LEFT JOIN LATERAL (SELECT sum(cp.amount) paid FROM public.credit_payments cp
      WHERE cp.sale_id=s.id AND COALESCE(cp.status,'SUCCESS')='SUCCESS') pay ON true
    WHERE s.user_id=_uid AND s.customer_id=_cid AND s.is_credit
    ORDER BY s.date,s.id FOR UPDATE OF s
  LOOP
    EXIT WHEN _remaining<=0;
    _balance:=GREATEST(r.total-r.paid,0);
    IF _balance>0 THEN
      INSERT INTO public.credit_payments(user_id,sale_id,amount,note,status)
      VALUES(_uid,r.id,LEAST(_remaining,_balance),_note,'SUCCESS');
      _remaining:=_remaining-LEAST(_remaining,_balance); _n:=_n+1;
    END IF;
  END LOOP;
  IF _remaining>0 THEN RAISE EXCEPTION 'payment exceeds customer balance'; END IF;
  UPDATE public.sales s SET credit_paid=(COALESCE((SELECT sum(cp.amount) FROM public.credit_payments cp
    WHERE cp.sale_id=s.id AND COALESCE(cp.status,'SUCCESS')='SUCCESS'),0)>=s.total)
    WHERE s.user_id=_uid AND s.customer_id=_cid AND s.is_credit;
  RETURN _n;
END $$;
GRANT EXECUTE ON FUNCTION public.record_customer_credit_payment(uuid,numeric,text) TO authenticated;

CREATE TABLE IF NOT EXISTS public.customer_credit_profiles (
  customer_id uuid PRIMARY KEY REFERENCES public.customers(id) ON DELETE CASCADE,
  vendor_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  score numeric NOT NULL DEFAULT 50,
  category text NOT NULL DEFAULT 'Yellow' CHECK (category IN ('Green','Yellow','Red')),
  credit_limit numeric NOT NULL DEFAULT 300,
  outstanding numeric NOT NULL DEFAULT 0,
  overdue_amount numeric NOT NULL DEFAULT 0,
  is_new boolean NOT NULL DEFAULT true,
  score_breakdown jsonb NOT NULL DEFAULT '{}'::jsonb,
  computed_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.credit_score_history (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  vendor_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  score numeric NOT NULL,
  category text NOT NULL,
  credit_limit numeric NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.credit_overrides (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  vendor_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  sale_id uuid REFERENCES public.sales(id) ON DELETE SET NULL,
  amount numeric NOT NULL,
  reason text NOT NULL,
  score numeric NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS customer_credit_profiles_vendor_idx ON public.customer_credit_profiles(vendor_id);
CREATE INDEX IF NOT EXISTS credit_history_customer_idx ON public.credit_score_history(customer_id, recorded_at);
CREATE INDEX IF NOT EXISTS credit_history_vendor_idx ON public.credit_score_history(vendor_id);
CREATE INDEX IF NOT EXISTS credit_overrides_customer_idx ON public.credit_overrides(customer_id, created_at);
CREATE INDEX IF NOT EXISTS sales_credit_due_customer_idx ON public.sales(customer_id, user_id, due_date) WHERE is_credit;
CREATE INDEX IF NOT EXISTS credit_payments_sale_fifo_idx ON public.credit_payments(sale_id, date, id) WHERE status = 'SUCCESS';

ALTER TABLE public.credit_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_credit_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.credit_score_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.credit_overrides ENABLE ROW LEVEL SECURITY;
DO $$ DECLARE t text; BEGIN
  FOREACH t IN ARRAY ARRAY['credit_settings','customer_credit_profiles','credit_score_history','credit_overrides'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS vendor_owns_rows ON public.%I', t);
    EXECUTE format('CREATE POLICY vendor_owns_rows ON public.%I FOR ALL TO authenticated USING (vendor_id = auth.uid()) WITH CHECK (vendor_id = auth.uid())', t);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON public.%I TO authenticated', t);
    EXECUTE format('GRANT ALL ON public.%I TO service_role', t);
  END LOOP;
END $$;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO authenticated;

CREATE OR REPLACE FUNCTION public.compute_customer_credit(_customer_id uuid)
RETURNS public.customer_credit_profiles
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE c public.customers%ROWTYPE; cfg public.credit_settings%ROWTYPE; p public.customer_credit_profiles%ROWTYPE;
  n_credit integer; n_purchases integer; months_known numeric; credit_given numeric; repaid numeric;
  avg_late numeric; owed numeric; overdue numeric; avg_purchase numeric;
  rp numeric; tp numeric; lp numeric; fp numeric; ep numeric; score_value numeric;
  cat text; lim numeric; mult numeric;
BEGIN
  SELECT * INTO c FROM public.customers WHERE id = _customer_id;
  IF NOT FOUND THEN RETURN NULL; END IF;
  INSERT INTO public.credit_settings(vendor_id) VALUES(c.user_id) ON CONFLICT DO NOTHING;
  SELECT * INTO cfg FROM public.credit_settings WHERE vendor_id = c.user_id;
  SELECT count(*) FILTER (WHERE is_credit), count(*) FILTER (WHERE date >= CURRENT_DATE - 90),
    COALESCE(sum(total) FILTER (WHERE is_credit AND (credit_paid OR due_date < CURRENT_DATE)),0),
    COALESCE(sum(LEAST(total, paid)) FILTER (WHERE is_credit AND (credit_paid OR due_date < CURRENT_DATE)),0),
    COALESCE(avg(GREATEST((paid_on::date - COALESCE(due_date,date::date))::numeric,0)) FILTER (WHERE is_credit AND credit_paid AND paid_on IS NOT NULL),0),
    COALESCE(sum(balance),0), COALESCE(sum(balance) FILTER (WHERE due_date < CURRENT_DATE - cfg.grace_days),0),
    COALESCE(avg(total) FILTER (WHERE rn <= 5),0),
    COALESCE(extract(epoch FROM (now() - min(date))) / 2629800,0)
  INTO n_credit,n_purchases,credit_given,repaid,avg_late,owed,overdue,avg_purchase,months_known
  FROM (
    SELECT s.*, COALESCE(pay.paid,0) paid, GREATEST(s.total - COALESCE(pay.paid,0),0) balance, pay.paid_on,
      row_number() OVER (ORDER BY s.date DESC,s.id DESC) rn
    FROM public.sales s
    LEFT JOIN LATERAL (SELECT sum(cp.amount) paid, max(cp.date) FILTER (WHERE cp.status='SUCCESS') paid_on
      FROM public.credit_payments cp WHERE cp.sale_id=s.id AND COALESCE(cp.status,'SUCCESS')='SUCCESS') pay ON true
    WHERE s.customer_id=_customer_id
  ) ledger;
  rp := CASE WHEN credit_given <= 0 THEN 0 ELSE LEAST(repaid/credit_given,1)*cfg.repayment_weight END;
  tp := GREATEST(cfg.timeliness_weight - avg_late*2.5,0);
  lp := LEAST(months_known/12,1)*cfg.relationship_weight;
  fp := LEAST(n_purchases::numeric/12,1)*cfg.frequency_weight;
  IF n_credit < 3 THEN
    score_value := 50; cat := 'Yellow'; lim := cfg.starter_limit;
    ep := (1-LEAST(owed/GREATEST(lim,1),1))*cfg.exposure_weight;
  ELSE
    -- Resolve the category-dependent exposure factor in two deterministic passes.
    score_value := LEAST(GREATEST(rp+tp+lp+fp+cfg.exposure_weight,0),100);
    cat := CASE WHEN score_value >= cfg.green_threshold THEN 'Green' WHEN score_value >= cfg.yellow_threshold THEN 'Yellow' ELSE 'Red' END;
    mult := CASE cat WHEN 'Green' THEN cfg.green_multiplier WHEN 'Yellow' THEN cfg.yellow_multiplier ELSE cfg.red_multiplier END;
    lim := LEAST(cfg.max_limit, round((avg_purchase*mult)/50)*50);
    IF cat='Yellow' THEN lim:=GREATEST(lim,cfg.starter_limit); END IF;
    ep := (1-LEAST(owed/GREATEST(lim,1),1))*cfg.exposure_weight;
    score_value := round(LEAST(GREATEST(rp+tp+lp+fp+ep,0),100),2);
    cat := CASE WHEN score_value >= cfg.green_threshold THEN 'Green' WHEN score_value >= cfg.yellow_threshold THEN 'Yellow' ELSE 'Red' END;
    mult := CASE cat WHEN 'Green' THEN cfg.green_multiplier WHEN 'Yellow' THEN cfg.yellow_multiplier ELSE cfg.red_multiplier END;
    lim := LEAST(cfg.max_limit, round((avg_purchase*mult)/50)*50);
    IF cat='Yellow' THEN lim:=GREATEST(lim,cfg.starter_limit); END IF;
  END IF;
  INSERT INTO public.customer_credit_profiles(customer_id,vendor_id,score,category,credit_limit,outstanding,overdue_amount,is_new,score_breakdown,computed_at)
  VALUES(_customer_id,c.user_id,score_value,cat,lim,owed,overdue,n_credit<3,
    jsonb_build_object('repayment',round(rp,2),'timeliness',round(tp,2),'relationship',round(lp,2),'frequency',round(fp,2),'exposure',round(ep,2)),now())
  ON CONFLICT(customer_id) DO UPDATE SET vendor_id=excluded.vendor_id,score=excluded.score,category=excluded.category,
    credit_limit=excluded.credit_limit,outstanding=excluded.outstanding,overdue_amount=excluded.overdue_amount,
    is_new=excluded.is_new,score_breakdown=excluded.score_breakdown,computed_at=excluded.computed_at RETURNING * INTO p;
  INSERT INTO public.credit_score_history(customer_id,vendor_id,score,category,credit_limit)
  SELECT _customer_id,c.user_id,score_value,cat,lim WHERE NOT EXISTS (
    SELECT 1 FROM public.credit_score_history h WHERE h.customer_id=_customer_id AND h.recorded_at > now()-interval '1 hour'
  );
  RETURN p;
END $$;
REVOKE ALL ON FUNCTION public.compute_customer_credit(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.refresh_credit_profile_from_ledger()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE cid uuid; cid_old uuid; sale_key uuid;
BEGIN
  IF TG_TABLE_NAME='sales' THEN
    IF TG_OP='DELETE' THEN cid:=OLD.customer_id;
    ELSE cid:=NEW.customer_id; END IF;
    IF TG_OP='UPDATE' THEN cid_old:=OLD.customer_id; END IF;
    IF TG_OP='INSERT' AND NEW.is_credit AND COALESCE(trim(NEW.credit_override_reason),'')<>'' THEN
      INSERT INTO public.credit_overrides(vendor_id,customer_id,sale_id,amount,reason,score)
      VALUES(NEW.user_id,NEW.customer_id,NEW.id,NEW.total,NEW.credit_override_reason,NEW.credit_override_score);
    END IF;
  ELSE
    IF TG_OP='DELETE' THEN sale_key:=OLD.sale_id; ELSE sale_key:=NEW.sale_id; END IF;
    SELECT customer_id INTO cid FROM public.sales WHERE id=sale_key;
    IF TG_OP='UPDATE' THEN SELECT customer_id INTO cid_old FROM public.sales WHERE id=OLD.sale_id; END IF;
  END IF;
  IF cid IS NOT NULL THEN PERFORM public.compute_customer_credit(cid); END IF;
  IF cid_old IS NOT NULL AND cid_old IS DISTINCT FROM cid THEN PERFORM public.compute_customer_credit(cid_old); END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END $$;
CREATE OR REPLACE FUNCTION public.enforce_credit_sale()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE prof public.customer_credit_profiles%ROWTYPE; owner_id uuid;
BEGIN
  IF NOT NEW.is_credit THEN RETURN NEW; END IF;
  IF NEW.customer_id IS NULL THEN RAISE EXCEPTION 'Credit sale requires a customer'; END IF;
  SELECT user_id INTO owner_id FROM public.customers WHERE id=NEW.customer_id;
  IF owner_id IS DISTINCT FROM NEW.user_id THEN RAISE EXCEPTION 'Customer does not belong to this vendor'; END IF;
  SELECT * INTO prof FROM public.compute_customer_credit(NEW.customer_id);
  IF prof.category='Red' AND COALESCE(trim(NEW.credit_override_reason),'')='' THEN RAISE EXCEPTION 'Red customer: cash only unless an override reason is supplied'; END IF;
  IF prof.overdue_amount>0 AND COALESCE(trim(NEW.credit_override_reason),'')='' THEN RAISE EXCEPTION 'Customer has overdue credit; an override reason is required'; END IF;
  IF prof.outstanding+NEW.total>prof.credit_limit AND COALESCE(trim(NEW.credit_override_reason),'')='' THEN RAISE EXCEPTION 'Sale exceeds remaining credit limit'; END IF;
  IF COALESCE(trim(NEW.credit_override_reason),'')<>'' THEN NEW.credit_override_score:=prof.score; END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.enforce_credit_sale() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS trg_credit_sale_enforcement ON public.sales;
CREATE TRIGGER trg_credit_sale_enforcement BEFORE INSERT ON public.sales
FOR EACH ROW EXECUTE FUNCTION public.enforce_credit_sale();
DROP TRIGGER IF EXISTS trg_credit_sale_profile ON public.sales;
CREATE TRIGGER trg_credit_sale_profile AFTER INSERT OR UPDATE OF total,customer_id,due_date,is_credit OR DELETE ON public.sales
FOR EACH ROW EXECUTE FUNCTION public.refresh_credit_profile_from_ledger();
DROP TRIGGER IF EXISTS trg_credit_payment_profile ON public.credit_payments;
CREATE TRIGGER trg_credit_payment_profile AFTER INSERT OR UPDATE OR DELETE ON public.credit_payments
FOR EACH ROW EXECUTE FUNCTION public.refresh_credit_profile_from_ledger();

CREATE OR REPLACE FUNCTION public.refresh_vendor_credit_profiles()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE r record;
BEGIN
  FOR r IN SELECT id FROM public.customers WHERE user_id=NEW.vendor_id LOOP
    PERFORM public.compute_customer_credit(r.id);
  END LOOP;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_credit_settings_profiles ON public.credit_settings;
CREATE TRIGGER trg_credit_settings_profiles AFTER UPDATE ON public.credit_settings
FOR EACH ROW EXECUTE FUNCTION public.refresh_vendor_credit_profiles();

-- Existing historical rows are scored as soon as the migration is applied.
DO $$ DECLARE r record; BEGIN FOR r IN SELECT id FROM public.customers LOOP PERFORM public.compute_customer_credit(r.id); END LOOP; END $$;
