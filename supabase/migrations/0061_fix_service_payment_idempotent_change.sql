BEGIN;

-- Keep the idempotent response consistent with the original payment result.
-- Non-cash payments store amount_received as NULL; their change is always zero.
CREATE OR REPLACE FUNCTION public.sp_confirm_service_payment(
  p_service_id uuid,
  p_client_uuid uuid,
  p_payment_method character varying,
  p_amount_received numeric DEFAULT NULL::numeric
)
RETURNS TABLE(transaction_id uuid, total_amount numeric, change_amount numeric)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_role text;
  v_user_id uuid;
  v_service record;
  v_total numeric;
  v_total_cogs numeric := 0;
  v_item_cogs numeric;
  v_transaction_id uuid;
  v_change numeric;
  v_item record;
  v_existing record;
BEGIN
  v_role := auth.jwt() -> 'app_metadata' ->> 'role_code';

  IF v_role IS NULL OR v_role NOT IN ('owner', 'admin', 'kasir', 'super_admin') THEN
    RAISE EXCEPTION 'Akses ditolak: hanya Owner/Admin/Kasir/Super Admin.'
      USING errcode = '42501';
  END IF;

  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Identitas pengguna tidak tersedia.' USING errcode = '42501';
  END IF;

  -- Lock the service before checking idempotency so concurrent attempts for
  -- the same service serialize and the retry reads the committed payment.
  SELECT s.id, s.status, s.customer_id, s.customer_type_used
  INTO v_service
  FROM public.services AS s
  WHERE s.id = p_service_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Servis tidak ditemukan.' USING errcode = '22023';
  END IF;

  -- A cashier may only retrieve the result of a payment they processed.
  SELECT
    t.id,
    t.total_amount,
    t.amount_received,
    t.payment_method,
    t.cashier_id
  INTO v_existing
  FROM public.transactions AS t
  WHERE t.service_id = p_service_id
    AND t.source = 'service';

  IF FOUND THEN
    IF v_role = 'kasir'
       AND v_existing.cashier_id IS DISTINCT FROM v_user_id THEN
      RAISE EXCEPTION 'Akses ditolak: pembayaran servis diproses oleh kasir lain.'
        USING errcode = '42501';
    END IF;

    RETURN QUERY SELECT
      v_existing.id,
      v_existing.total_amount,
      CASE
        WHEN v_existing.payment_method = 'cash'
          THEN GREATEST(
            COALESCE(v_existing.amount_received, 0) - v_existing.total_amount,
            0
          )
        ELSE 0::numeric
      END;
    RETURN;
  END IF;

  IF v_service.status <> 'completed' THEN
    RAISE EXCEPTION 'Pembayaran hanya bisa dikonfirmasi saat servis berstatus Selesai.'
      USING errcode = '22023';
  END IF;

  IF p_payment_method IS NULL
     OR p_payment_method NOT IN ('cash', 'qris', 'transfer') THEN
    RAISE EXCEPTION 'Metode pembayaran tidak valid.' USING errcode = '22023';
  END IF;

  SELECT COALESCE(SUM(si.subtotal), 0)
  INTO v_total
  FROM public.service_items AS si
  WHERE si.service_id = p_service_id;

  IF v_total <= 0 THEN
    RAISE EXCEPTION 'Servis ini belum memiliki item untuk ditagih.' USING errcode = '22023';
  END IF;

  IF p_payment_method = 'cash' THEN
    IF p_amount_received IS NULL OR p_amount_received < v_total THEN
      RAISE EXCEPTION 'Jumlah uang diterima kurang dari total tagihan.'
        USING errcode = '22023';
    END IF;
    v_change := p_amount_received - v_total;
  ELSE
    v_change := 0;
  END IF;

  INSERT INTO public.transactions (
    client_uuid,
    customer_id,
    customer_type_used,
    cashier_id,
    source,
    service_id,
    total_amount,
    payment_method,
    amount_received
  )
  VALUES (
    p_client_uuid,
    v_service.customer_id,
    v_service.customer_type_used,
    v_user_id,
    'service',
    p_service_id,
    v_total,
    p_payment_method,
    p_amount_received
  )
  RETURNING id INTO v_transaction_id;

  FOR v_item IN
    SELECT si.id, si.item_type, si.product_id, si.name_snapshot,
           si.price_snapshot, si.qty
    FROM public.service_items AS si
    WHERE si.service_id = p_service_id
  LOOP
    INSERT INTO public.transaction_items (
      transaction_id,
      item_type,
      product_id,
      service_item_id,
      name_snapshot,
      price_snapshot,
      qty
    )
    VALUES (
      v_transaction_id,
      v_item.item_type,
      v_item.product_id,
      v_item.id,
      v_item.name_snapshot,
      v_item.price_snapshot,
      v_item.qty
    );

    -- Labor has zero COGS; product COGS comes from the consumption rows
    -- created when the service item was added.
    SELECT COALESCE(SUM(sc.qty * sc.hpp_at_time), 0)
    INTO v_item_cogs
    FROM public.stock_consumptions AS sc
    WHERE sc.service_item_id = v_item.id;

    v_total_cogs := v_total_cogs + v_item_cogs;
  END LOOP;

  UPDATE public.services AS s
  SET status = 'paid'
  WHERE s.id = p_service_id;

  INSERT INTO public.service_status_history (
    service_id, status_from, status_to, changed_by, reason
  )
  VALUES (
    p_service_id, 'completed', 'paid', v_user_id, 'Pembayaran dikonfirmasi.'
  );

  INSERT INTO public.financial_ledger (
    category, amount, reference_type, reference_id, description
  )
  VALUES
    ('cash', v_total, 'transaction', v_transaction_id, 'Pembayaran Servis'),
    ('profit', v_total - v_total_cogs, 'transaction', v_transaction_id, 'Laba Servis');

  RETURN QUERY SELECT v_transaction_id, v_total, v_change;
END;
$function$;

-- The service detail/history SECURITY DEFINER functions in migration 0051
-- already schema-qualify their table and auth references; remove public from
-- their search path as an additional defense-in-depth measure.
ALTER FUNCTION public.get_service_detail(uuid) SET search_path = '';
ALTER FUNCTION public.get_service_status_history(uuid) SET search_path = '';

REVOKE ALL ON FUNCTION public.sp_confirm_service_payment(
  uuid, uuid, character varying, numeric
) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.sp_confirm_service_payment(
  uuid, uuid, character varying, numeric
) TO authenticated, service_role;

COMMIT;
