BEGIN;

-- Preserve source batch expiry dates when restoring stock after an estimate
-- rejection. Retain the product/batch ownership and HPP validation from 0057.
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
    -- Fail closed if consumption quantity, HPP, or batch/product relationship
    -- is missing or inconsistent. The status and stock remain unchanged.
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
          OR EXISTS (
            SELECT 1
            FROM public.stock_consumptions AS sc
            JOIN public.inventory_batches AS ib
              ON ib.id = sc.batch_id
            WHERE sc.service_item_id = si.id
              AND ib.product_id IS DISTINCT FROM si.product_id
          )
        )
    ) THEN
      RAISE EXCEPTION
        'Stok tidak dapat dikembalikan karena catatan konsumsi, HPP, atau relasi batch-produk salah satu suku cadang tidak lengkap/tidak valid. Status servis tidak diubah.'
        USING errcode = '22023';
    END IF;

    -- Restore separately per original consumption batch so each lot's
    -- historical HPP is retained accurately.
    INSERT INTO public.inventory_batches (
      product_id,
      source_type,
      qty_awal,
      qty_sisa,
      harga_beli,
      expiry_date,
      status
    )
    SELECT
      si.product_id,
      'adjustment',
      sc.qty,
      sc.qty,
      sc.hpp_at_time,
      original_batch.expiry_date,
      'active'
    FROM public.service_items AS si
    JOIN public.stock_consumptions AS sc
      ON sc.service_item_id = si.id
    JOIN public.inventory_batches AS original_batch
      ON original_batch.id = sc.batch_id
     AND original_batch.product_id = si.product_id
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

COMMIT;
