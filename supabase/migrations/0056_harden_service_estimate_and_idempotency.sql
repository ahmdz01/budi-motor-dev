BEGIN;

-- 1) Handle estimate decisions correctly.
--    Approval keeps reserved/consumed parts deducted and moves to in_progress.
--    Rejection restores each consumed service-part quantity using its original
--    HPP, then moves the service to cancelled. The whole function is atomic.
CREATE OR REPLACE FUNCTION public.sp_approve_service_estimate(
  p_service_id uuid,
  p_approved boolean,
  p_reason character varying DEFAULT NULL::character varying
)
RETURNS TABLE(status character varying)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_role text;
  v_user_id uuid;
  v_current_status varchar;
  v_new_status varchar;
  v_note text;
BEGIN
  v_role := auth.jwt() -> 'app_metadata' ->> 'role_code';
  v_user_id := auth.uid();

  IF v_role IS NULL OR v_role NOT IN ('owner', 'admin', 'kasir', 'super_admin') THEN
    RAISE EXCEPTION 'Akses ditolak: hanya Owner/Admin/Kasir/Super Admin yang boleh mencatat keputusan pelanggan.'
      USING errcode = '42501';
  END IF;

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Identitas pengguna tidak tersedia.' USING errcode = '42501';
  END IF;

  IF p_approved IS NULL THEN
    RAISE EXCEPTION 'Keputusan pelanggan tidak valid.' USING errcode = '22023';
  END IF;

  SELECT s.status
  INTO v_current_status
  FROM public.services AS s
  WHERE s.id = p_service_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Servis tidak ditemukan.' USING errcode = '22023';
  END IF;

  IF v_current_status <> 'pending_approval' THEN
    RAISE EXCEPTION 'Servis ini tidak sedang menunggu persetujuan.' USING errcode = '22023';
  END IF;

  IF p_approved THEN
    v_new_status := 'in_progress';
    v_note := 'Pelanggan menyetujui estimasi.';
  ELSE
    -- Fail closed: do not cancel and restore stock if product consumption
    -- records are missing, incomplete, non-positive, or have invalid HPP.
    IF EXISTS (
      SELECT 1
      FROM public.service_items AS si
      LEFT JOIN LATERAL (
        SELECT
          COALESCE(SUM(sc.qty), 0) AS consumed_qty,
          COUNT(*) FILTER (
            WHERE sc.qty <= 0
               OR sc.hpp_at_time IS NULL
               OR sc.hpp_at_time <= 0
          ) AS invalid_rows
        FROM public.stock_consumptions AS sc
        WHERE sc.service_item_id = si.id
      ) AS consumption ON TRUE
      WHERE si.service_id = p_service_id
        AND si.item_type = 'product'
        AND (
          si.product_id IS NULL
          OR consumption.invalid_rows > 0
          OR consumption.consumed_qty <> si.qty
        )
    ) THEN
      RAISE EXCEPTION
        'Stok tidak dapat dikembalikan karena catatan konsumsi/HPP salah satu suku cadang tidak lengkap atau tidak valid. Status servis tidak diubah.'
        USING errcode = '22023';
    END IF;

    -- Restore separately per original consumption batch so the historical
    -- weighted/lot-specific HPP is retained accurately.
    INSERT INTO public.inventory_batches (
      product_id,
      source_type,
      qty_awal,
      qty_sisa,
      harga_beli,
      status
    )
    SELECT
      si.product_id,
      'adjustment',
      sc.qty,
      sc.qty,
      sc.hpp_at_time,
      'active'
    FROM public.service_items AS si
    JOIN public.stock_consumptions AS sc
      ON sc.service_item_id = si.id
    WHERE si.service_id = p_service_id
      AND si.item_type = 'product';

    v_new_status := 'cancelled';
    v_note := 'Pelanggan menolak estimasi. Stok suku cadang dikembalikan.';
  END IF;

  IF p_reason IS NOT NULL AND length(trim(p_reason)) > 0 THEN
    v_note := v_note || ' ' || trim(p_reason);
  END IF;

  UPDATE public.services AS s
  SET status = v_new_status
  WHERE s.id = p_service_id;

  INSERT INTO public.service_status_history (
    service_id,
    status_from,
    status_to,
    changed_by,
    reason
  )
  VALUES (
    p_service_id,
    v_current_status,
    v_new_status,
    v_user_id,
    v_note
  );

  RETURN QUERY SELECT v_new_status;
END;
$function$;


-- 2) Make POS transaction idempotency safe for cashiers and concurrent calls.
--    A cashier can only retrieve their own existing POS transaction.
--    A client UUID used by a service payment cannot be replayed as a POS sale.
--    ON CONFLICT handles the race where two retries arrive simultaneously.
CREATE OR REPLACE FUNCTION public.sp_create_pos_transaction(
  p_client_uuid uuid,
  p_customer_id uuid,
  p_customer_type_used character varying,
  p_items jsonb,
  p_payment_method character varying,
  p_amount_received numeric DEFAULT NULL::numeric
)
RETURNS TABLE(transaction_id uuid, total_amount numeric, change_amount numeric)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_role text;
  v_user_id uuid;
  v_transaction_id uuid;
  v_total numeric := 0;
  v_total_cogs numeric := 0;
  v_item jsonb;
  v_product_id uuid;
  v_qty integer;
  v_price numeric;
  v_product_name varchar(150);
  v_tx_item_id uuid;
  v_remaining integer;
  v_batch record;
  v_take integer;
  v_change numeric;
  v_existing record;
BEGIN
  v_role := auth.jwt() -> 'app_metadata' ->> 'role_code';
  v_user_id := auth.uid();

  IF v_role IS NULL OR v_role NOT IN ('owner', 'admin', 'kasir', 'super_admin') THEN
    RAISE EXCEPTION 'Akses ditolak: hanya Owner/Admin/Kasir/Super Admin.'
      USING errcode = '42501';
  END IF;

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Identitas pengguna tidak tersedia.' USING errcode = '42501';
  END IF;

  IF p_client_uuid IS NULL THEN
    RAISE EXCEPTION 'ID permintaan transaksi tidak valid.' USING errcode = '22023';
  END IF;

  -- Fast idempotency path for an already-committed transaction.
  SELECT
    t.id,
    t.total_amount,
    t.amount_received,
    t.payment_method,
    t.cashier_id,
    t.source
  INTO v_existing
  FROM public.transactions AS t
  WHERE t.client_uuid = p_client_uuid
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.source IS DISTINCT FROM 'pos' THEN
      RAISE EXCEPTION 'ID permintaan ini sudah digunakan oleh transaksi dengan jenis lain.'
        USING errcode = '22023';
    END IF;

    IF v_role = 'kasir' AND v_existing.cashier_id IS DISTINCT FROM v_user_id THEN
      RAISE EXCEPTION 'Akses ditolak: transaksi ini dibuat oleh kasir lain.'
        USING errcode = '42501';
    END IF;

    RETURN QUERY SELECT
      v_existing.id,
      v_existing.total_amount,
      CASE
        WHEN v_existing.payment_method = 'cash'
          THEN GREATEST(COALESCE(v_existing.amount_received, 0) - v_existing.total_amount, 0)
        ELSE 0::numeric
      END;
    RETURN;
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Keranjang tidak boleh kosong.' USING errcode = '22023';
  END IF;

  IF p_payment_method NOT IN ('cash', 'qris', 'transfer') THEN
    RAISE EXCEPTION 'Metode pembayaran tidak valid.' USING errcode = '22023';
  END IF;

  IF p_customer_type_used NOT IN ('general', 'service', 'workshop') THEN
    RAISE EXCEPTION 'Tipe pelanggan tidak valid.' USING errcode = '22023';
  END IF;

  SELECT COALESCE(SUM(
    (item ->> 'qty')::integer * (
      SELECT pp.price_value
      FROM public.product_prices AS pp
      WHERE pp.product_id = (item ->> 'product_id')::uuid
        AND pp.price_type = p_customer_type_used
    )
  ), 0)
  INTO v_total
  FROM jsonb_array_elements(p_items) AS item;

  IF v_total <= 0 THEN
    RAISE EXCEPTION 'Salah satu barang tidak memiliki harga untuk tipe pelanggan ini.'
      USING errcode = '22023';
  END IF;

  IF p_payment_method = 'cash' THEN
    IF p_amount_received IS NULL OR p_amount_received < v_total THEN
      RAISE EXCEPTION 'Jumlah uang diterima kurang dari total belanja.'
        USING errcode = '22023';
    END IF;
    v_change := p_amount_received - v_total;
  ELSE
    v_change := 0;
  END IF;

  -- Insert the transaction header first. If a concurrent retry won the
  -- unique client_uuid race, return that row without consuming stock again.
  INSERT INTO public.transactions (
    client_uuid,
    customer_id,
    customer_type_used,
    cashier_id,
    source,
    total_amount,
    payment_method,
    amount_received
  )
  VALUES (
    p_client_uuid,
    p_customer_id,
    p_customer_type_used,
    v_user_id,
    'pos',
    v_total,
    p_payment_method,
    p_amount_received
  )
  ON CONFLICT (client_uuid) DO NOTHING
  RETURNING id INTO v_transaction_id;

  IF v_transaction_id IS NULL THEN
    SELECT
      t.id,
      t.total_amount,
      t.amount_received,
      t.payment_method,
      t.cashier_id,
      t.source
    INTO v_existing
    FROM public.transactions AS t
    WHERE t.client_uuid = p_client_uuid
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Transaksi dengan ID permintaan tersebut tidak dapat ditemukan.'
        USING errcode = '40001';
    END IF;

    IF v_existing.source IS DISTINCT FROM 'pos' THEN
      RAISE EXCEPTION 'ID permintaan ini sudah digunakan oleh transaksi dengan jenis lain.'
        USING errcode = '22023';
    END IF;

    IF v_role = 'kasir' AND v_existing.cashier_id IS DISTINCT FROM v_user_id THEN
      RAISE EXCEPTION 'Akses ditolak: transaksi ini dibuat oleh kasir lain.'
        USING errcode = '42501';
    END IF;

    RETURN QUERY SELECT
      v_existing.id,
      v_existing.total_amount,
      CASE
        WHEN v_existing.payment_method = 'cash'
          THEN GREATEST(COALESCE(v_existing.amount_received, 0) - v_existing.total_amount, 0)
        ELSE 0::numeric
      END;
    RETURN;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    v_product_id := (v_item ->> 'product_id')::uuid;
    v_qty := (v_item ->> 'qty')::integer;

    IF v_qty IS NULL OR v_qty <= 0 THEN
      RAISE EXCEPTION 'Qty barang harus lebih dari 0.' USING errcode = '22023';
    END IF;

    SELECT pp.price_value
    INTO v_price
    FROM public.product_prices AS pp
    WHERE pp.product_id = v_product_id
      AND pp.price_type = p_customer_type_used;

    IF v_price IS NULL THEN
      RAISE EXCEPTION 'Harga tidak ditemukan untuk salah satu barang.' USING errcode = '22023';
    END IF;

    SELECT p.name
    INTO v_product_name
    FROM public.products AS p
    WHERE p.id = v_product_id;

    IF v_product_name IS NULL THEN
      RAISE EXCEPTION 'Produk tidak ditemukan.' USING errcode = '22023';
    END IF;

    INSERT INTO public.transaction_items (
      transaction_id,
      item_type,
      product_id,
      name_snapshot,
      price_snapshot,
      qty
    )
    VALUES (
      v_transaction_id,
      'product',
      v_product_id,
      v_product_name,
      v_price,
      v_qty
    )
    RETURNING id INTO v_tx_item_id;

    v_remaining := v_qty;

    FOR v_batch IN
      SELECT ib.id, ib.qty_sisa, ib.harga_beli
      FROM public.inventory_batches AS ib
      WHERE ib.product_id = v_product_id
        AND ib.status = 'active'
        AND ib.qty_sisa > 0
      ORDER BY ib.received_at ASC
      FOR UPDATE
    LOOP
      EXIT WHEN v_remaining <= 0;

      v_take := LEAST(v_remaining, v_batch.qty_sisa);

      UPDATE public.inventory_batches AS ib
      SET
        qty_sisa = ib.qty_sisa - v_take,
        status = CASE
          WHEN ib.qty_sisa - v_take = 0 THEN 'depleted'
          ELSE ib.status
        END
      WHERE ib.id = v_batch.id;

      INSERT INTO public.stock_consumptions (
        batch_id,
        transaction_item_id,
        qty,
        hpp_at_time
      )
      VALUES (
        v_batch.id,
        v_tx_item_id,
        v_take,
        v_batch.harga_beli
      );

      v_total_cogs := v_total_cogs + (v_take * v_batch.harga_beli);
      v_remaining := v_remaining - v_take;
    END LOOP;

    IF v_remaining > 0 THEN
      RAISE EXCEPTION 'Stok tidak cukup untuk salah satu barang saat transaksi diproses.'
        USING errcode = '22023';
    END IF;
  END LOOP;

  INSERT INTO public.financial_ledger (
    category,
    amount,
    reference_type,
    reference_id,
    description
  )
  VALUES
    ('cash', v_total, 'transaction', v_transaction_id, 'Penjualan POS'),
    ('profit', v_total - v_total_cogs, 'transaction', v_transaction_id, 'Laba Penjualan POS');

  RETURN QUERY SELECT v_transaction_id, v_total, v_change;
END;
$function$;


-- 3) Make service creation idempotency safe for cashiers and concurrent calls.
--    A cashier can only retrieve a service they originally created.
CREATE OR REPLACE FUNCTION public.sp_create_service(
  p_client_uuid uuid,
  p_customer_id uuid,
  p_vehicle_id uuid,
  p_complaint character varying,
  p_customer_type_used character varying DEFAULT 'service'::character varying,
  p_is_warranty_claim boolean DEFAULT false
)
RETURNS TABLE(service_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_role text;
  v_user_id uuid;
  v_service_id uuid;
  v_vehicle_owner uuid;
  v_existing record;
BEGIN
  v_role := auth.jwt() -> 'app_metadata' ->> 'role_code';
  v_user_id := auth.uid();

  IF v_role IS NULL OR v_role NOT IN ('owner', 'admin', 'kasir', 'super_admin') THEN
    RAISE EXCEPTION 'Akses ditolak: hanya Owner/Admin/Kasir/Super Admin yang boleh menerima kendaraan servis.'
      USING errcode = '42501';
  END IF;

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Identitas pengguna tidak tersedia.' USING errcode = '42501';
  END IF;

  IF p_client_uuid IS NULL THEN
    RAISE EXCEPTION 'ID permintaan servis tidak valid.' USING errcode = '22023';
  END IF;

  -- Fast idempotency path for an already-created service.
  SELECT s.id, s.created_by
  INTO v_existing
  FROM public.services AS s
  WHERE s.client_uuid = p_client_uuid
  FOR UPDATE;

  IF FOUND THEN
    IF v_role = 'kasir' AND v_existing.created_by IS DISTINCT FROM v_user_id THEN
      RAISE EXCEPTION 'Akses ditolak: servis ini dibuat oleh pengguna lain.'
        USING errcode = '42501';
    END IF;

    RETURN QUERY SELECT v_existing.id;
    RETURN;
  END IF;

  IF p_customer_id IS NULL THEN
    RAISE EXCEPTION 'Pelanggan wajib dipilih.' USING errcode = '22023';
  END IF;

  IF p_complaint IS NULL OR length(trim(p_complaint)) < 3 THEN
    RAISE EXCEPTION 'Keluhan wajib diisi (minimal 3 karakter).' USING errcode = '22023';
  END IF;

  IF p_customer_type_used NOT IN ('general', 'service', 'workshop') THEN
    RAISE EXCEPTION 'Tipe pelanggan tidak valid.' USING errcode = '22023';
  END IF;

  IF p_vehicle_id IS NOT NULL THEN
    SELECT v.customer_id
    INTO v_vehicle_owner
    FROM public.vehicles AS v
    WHERE v.id = p_vehicle_id;

    IF v_vehicle_owner IS NULL THEN
      RAISE EXCEPTION 'Kendaraan tidak ditemukan.' USING errcode = '22023';
    END IF;

    IF v_vehicle_owner <> p_customer_id THEN
      RAISE EXCEPTION 'Kendaraan tidak terdaftar atas nama pelanggan ini.'
        USING errcode = '22023';
    END IF;
  END IF;

  -- ON CONFLICT closes the race between simultaneous retries sharing the UUID.
  INSERT INTO public.services (
    client_uuid,
    customer_id,
    vehicle_id,
    complaint,
    customer_type_used,
    status,
    is_warranty_claim,
    created_by
  )
  VALUES (
    p_client_uuid,
    p_customer_id,
    p_vehicle_id,
    trim(p_complaint),
    p_customer_type_used,
    'waiting',
    p_is_warranty_claim,
    v_user_id
  )
  ON CONFLICT (client_uuid) DO NOTHING
  RETURNING id INTO v_service_id;

  IF v_service_id IS NULL THEN
    SELECT s.id, s.created_by
    INTO v_existing
    FROM public.services AS s
    WHERE s.client_uuid = p_client_uuid
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Servis dengan ID permintaan tersebut tidak dapat ditemukan.'
        USING errcode = '40001';
    END IF;

    IF v_role = 'kasir' AND v_existing.created_by IS DISTINCT FROM v_user_id THEN
      RAISE EXCEPTION 'Akses ditolak: servis ini dibuat oleh pengguna lain.'
        USING errcode = '42501';
    END IF;

    RETURN QUERY SELECT v_existing.id;
    RETURN;
  END IF;

  INSERT INTO public.service_status_history (
    service_id,
    status_from,
    status_to,
    changed_by,
    reason
  )
  VALUES (
    v_service_id,
    NULL,
    'waiting',
    v_user_id,
    'Kendaraan diterima'
  );

  RETURN QUERY SELECT v_service_id;
END;
$function$;


-- 4) Prevent the generic status RPC from bypassing the estimate-rejection
--    path. A pending_approval service must be rejected through
--    sp_approve_service_estimate so its stock restoration is atomic.
CREATE OR REPLACE FUNCTION public.sp_change_service_status(
  p_service_id uuid,
  p_new_status character varying,
  p_mechanic_id uuid DEFAULT NULL::uuid,
  p_reason character varying DEFAULT NULL::character varying
)
RETURNS TABLE(status character varying)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_role text;
  v_user_id uuid;
  v_current_status varchar;
  v_current_mechanic uuid;
BEGIN
  v_role := auth.jwt() -> 'app_metadata' ->> 'role_code';
  v_user_id := auth.uid();

  IF v_role IS NULL THEN
    RAISE EXCEPTION 'Akses ditolak.' USING errcode = '42501';
  END IF;

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Identitas pengguna tidak tersedia.' USING errcode = '42501';
  END IF;

  SELECT s.status, s.mechanic_id
  INTO v_current_status, v_current_mechanic
  FROM public.services AS s
  WHERE s.id = p_service_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Servis tidak ditemukan.' USING errcode = '22023';
  END IF;

  IF v_current_status = 'pending_approval' AND p_new_status = 'cancelled' THEN
    RAISE EXCEPTION
      'Estimasi yang ditolak harus diproses melalui keputusan pelanggan agar stok suku cadang dikembalikan dengan benar.'
      USING errcode = '22023';
  END IF;

  IF v_current_status = 'waiting' AND p_new_status = 'in_progress' THEN
    IF v_role NOT IN ('owner', 'admin', 'kasir', 'super_admin') THEN
      RAISE EXCEPTION 'Akses ditolak: hanya Owner/Admin/Kasir/Super Admin yang boleh menugaskan mekanik.'
        USING errcode = '42501';
    END IF;

    IF p_mechanic_id IS NULL THEN
      RAISE EXCEPTION 'Mekanik wajib dipilih.' USING errcode = '22023';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.users AS u
      WHERE u.id = p_mechanic_id
        AND u.role_code = 'mekanik'
        AND u.status = 'active'
    ) THEN
      RAISE EXCEPTION 'Mekanik tidak valid.' USING errcode = '22023';
    END IF;

    UPDATE public.services AS s
    SET status = 'in_progress', mechanic_id = p_mechanic_id
    WHERE s.id = p_service_id;

  ELSIF v_current_status = 'in_progress' AND p_new_status = 'completed' THEN
    IF NOT (
      v_role IN ('owner', 'admin', 'super_admin')
      OR (v_role = 'mekanik' AND v_current_mechanic = v_user_id)
    ) THEN
      RAISE EXCEPTION 'Akses ditolak: hanya mekanik yang ditugaskan atau Owner/Admin/Super Admin yang boleh menyelesaikan servis ini.'
        USING errcode = '42501';
    END IF;

    UPDATE public.services AS s
    SET status = 'completed'
    WHERE s.id = p_service_id;

  ELSIF p_new_status = 'cancelled' AND v_current_status IN ('waiting', 'in_progress') THEN
    IF v_role NOT IN ('owner', 'admin', 'super_admin') THEN
      RAISE EXCEPTION 'Akses ditolak: hanya Owner/Admin/Super Admin yang boleh membatalkan servis.'
        USING errcode = '42501';
    END IF;

    IF p_reason IS NULL OR length(trim(p_reason)) < 3 THEN
      RAISE EXCEPTION 'Alasan pembatalan wajib diisi (minimal 3 karakter).' USING errcode = '22023';
    END IF;

    UPDATE public.services AS s
    SET status = 'cancelled'
    WHERE s.id = p_service_id;

  ELSE
    RAISE EXCEPTION 'Transisi status dari % ke % tidak diizinkan.', v_current_status, p_new_status
      USING errcode = '22023';
  END IF;

  INSERT INTO public.service_status_history (
    service_id,
    status_from,
    status_to,
    changed_by,
    reason
  )
  VALUES (
    p_service_id,
    v_current_status,
    p_new_status,
    v_user_id,
    p_reason
  );

  RETURN QUERY SELECT p_new_status;
END;
$function$;

COMMIT;
