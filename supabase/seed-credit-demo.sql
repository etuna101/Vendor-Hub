-- Demo data for a local/defence vendor account. Replace the email below.
-- Run only after applying migrations; rows are labelled and safe to rerun.
DO $$
DECLARE
  v uuid;
  green_id uuid; yellow_id uuid; red_id uuid;
  green_sales uuid[] := '{}'; yellow_sales uuid[] := '{}'; red_sales uuid[] := '{}';
  sale_id uuid;
  i integer;
BEGIN
  SELECT id INTO v FROM auth.users WHERE email='maniacmorgan822@gmail.com' LIMIT 1;
  IF v IS NULL THEN RAISE EXCEPTION 'Replace YOUR_VENDOR_EMAIL with an existing vendor email'; END IF;
  DELETE FROM public.customers WHERE user_id=v AND name IN ('VendorHub Demo Green','VendorHub Demo Yellow','VendorHub Demo Red');
  INSERT INTO public.customers(user_id,name) VALUES(v,'VendorHub Demo Green') RETURNING id INTO green_id;
  INSERT INTO public.customers(user_id,name) VALUES(v,'VendorHub Demo Yellow') RETURNING id INTO yellow_id;
  INSERT INTO public.customers(user_id,name) VALUES(v,'VendorHub Demo Red') RETURNING id INTO red_id;

  -- Three purchases for each customer. Dates are historical but within 90 days.
  FOR i IN 1..3 LOOP
    INSERT INTO public.sales(user_id,product_name_snapshot,quantity,unit_price,total,customer_id,is_credit,due_date,date)
      VALUES(v,'Demo Produce',1,50,50,green_id,true,CURRENT_DATE+30,now()-interval '30 days') RETURNING id INTO sale_id;
    green_sales:=array_append(green_sales,sale_id);
    INSERT INTO public.sales(user_id,product_name_snapshot,quantity,unit_price,total,customer_id,is_credit,due_date,date)
      VALUES(v,'Demo Produce',1,50,50,yellow_id,true,CURRENT_DATE+30,now()-interval '30 days') RETURNING id INTO sale_id;
    yellow_sales:=array_append(yellow_sales,sale_id);
    INSERT INTO public.sales(user_id,product_name_snapshot,quantity,unit_price,total,customer_id,is_credit,due_date,date)
      VALUES(v,'Demo Produce',1,50,50,red_id,true,CURRENT_DATE+30,now()-interval '30 days') RETURNING id INTO sale_id;
    red_sales:=array_append(red_sales,sale_id);
  END LOOP;
  UPDATE public.sales SET due_date=CURRENT_DATE WHERE id=ANY(green_sales);
  UPDATE public.sales SET due_date=CURRENT_DATE-30 WHERE id=ANY(yellow_sales);
  UPDATE public.sales SET due_date=CURRENT_DATE-30 WHERE id=ANY(red_sales);
  FOREACH sale_id IN ARRAY green_sales LOOP
    INSERT INTO public.credit_payments(user_id,sale_id,amount,note,status,date)
      VALUES(v,sale_id,50,'Demo full repayment','SUCCESS',now());
    UPDATE public.sales SET credit_paid=true WHERE id=sale_id;
  END LOOP;
  FOREACH sale_id IN ARRAY yellow_sales LOOP
    INSERT INTO public.credit_payments(user_id,sale_id,amount,note,status,date)
      VALUES(v,sale_id,50,'Demo late repayment','SUCCESS',now());
    UPDATE public.sales SET credit_paid=true WHERE id=sale_id;
  END LOOP;
  PERFORM public.compute_customer_credit(green_id);
  PERFORM public.compute_customer_credit(yellow_id);
  PERFORM public.compute_customer_credit(red_id);
END $$;

SELECT c.name,p.score,p.category,p.credit_limit,p.outstanding,p.overdue_amount
FROM public.customers c JOIN public.customer_credit_profiles p ON p.customer_id=c.id
WHERE c.name LIKE 'VendorHub Demo %' ORDER BY c.name;
