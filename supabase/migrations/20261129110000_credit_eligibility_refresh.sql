-- Keep parallel credit sales for one customer from racing on a stale balance.
-- Also refresh profiles on read so a due date crossing the grace window is visible
-- even when no new sale or payment has been recorded.

CREATE OR REPLACE FUNCTION public.enforce_credit_sale()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE prof public.customer_credit_profiles%ROWTYPE; owner_id uuid;
BEGIN
  IF NOT NEW.is_credit THEN RETURN NEW; END IF;
  IF NEW.customer_id IS NULL THEN RAISE EXCEPTION 'Credit sale requires a customer'; END IF;
  SELECT user_id INTO owner_id FROM public.customers WHERE id=NEW.customer_id FOR UPDATE;
  IF owner_id IS DISTINCT FROM NEW.user_id THEN RAISE EXCEPTION 'Customer does not belong to this vendor'; END IF;
  SELECT * INTO prof FROM public.compute_customer_credit(NEW.customer_id);
  IF prof.category='Red' AND COALESCE(trim(NEW.credit_override_reason),'')='' THEN RAISE EXCEPTION 'Red customer: cash only unless an override reason is supplied'; END IF;
  IF prof.overdue_amount>0 AND COALESCE(trim(NEW.credit_override_reason),'')='' THEN RAISE EXCEPTION 'Customer has overdue credit; an override reason is required'; END IF;
  IF prof.outstanding+NEW.total>prof.credit_limit AND COALESCE(trim(NEW.credit_override_reason),'')='' THEN RAISE EXCEPTION 'Sale exceeds remaining credit limit'; END IF;
  IF COALESCE(trim(NEW.credit_override_reason),'')<>'' THEN NEW.credit_override_score:=prof.score; END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.refresh_my_credit_profiles()
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE r record; refreshed integer:=0; vendor uuid:=auth.uid();
BEGIN
  IF vendor IS NULL THEN RAISE EXCEPTION 'not authenticated'; END IF;
  FOR r IN SELECT id FROM public.customers WHERE user_id=vendor LOOP
    PERFORM public.compute_customer_credit(r.id);
    refreshed:=refreshed+1;
  END LOOP;
  RETURN refreshed;
END $$;
REVOKE ALL ON FUNCTION public.refresh_my_credit_profiles() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.refresh_my_credit_profiles() TO authenticated;

-- Rollback:
-- DROP FUNCTION IF EXISTS public.refresh_my_credit_profiles();
-- Restore the previous public.enforce_credit_sale() body from
-- 20261129090000_customer_credit_scoring.sql if rolling this migration back.
