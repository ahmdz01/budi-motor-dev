BEGIN;

-- Migration 0059:
-- Restore returned product quantities to the original FIFO consumption layers.
-- Each new product return is allocated to one or more stock_consumptions rows.
-- The generated adjustment batch keeps the source batch's expiry date and the
-- consumption's historical HPP. Historical returns are intentionally not
-- backfilled: their quantities remain counted in returns and are skipped when
-- allocating subsequent returns, avoiding a second restock of those units.

CREATE TABLE public.return_stock_allocations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  return_id uuid NOT NULL
    REFERENCES public.returns(id) ON DELETE CASCADE,
  stock_consumption_id uuid NOT NULL
    REFERENCES public.stock_consumptions(id),
  qty integer NOT NULL CHECK (qty > 0),
  restock_batch_id uuid NULL
    REFERENCES public.inventory_batches(id),
  restocked boolean NOT NULL,
  created_at timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT chk_return_stock_allocations_restock_batch
    CHECK (
      (restocked AND restock_batch_id IS NOT NULL)
      OR (NOT restocked AND restock_batch_id IS NULL)
    ),
  CONSTRAINT uq_return_stock_allocations_return_consumption
    UNIQUE (return_id, stock_consumption_id),
  CONSTRAINT uq_return_stock_allocations_restock_batch
    UNIQUE (restock_batch_id)
);

COMMENT ON TABLE public.return_stock_allocations IS
  'Maps each product return quantity to its original stock-consumption layer and, when restocked, the adjustment batch created from that layer.';
COMMENT ON COLUMN public.return_stock_allocations.restock_batch_id IS
  'Adjustment batch created for this allocation; NULL when the return was recorded with p_restock=false.';

CREATE INDEX idx_return_stock_allocations_consumption
  ON public.return_stock_allocations (stock_consumption_id);

ALTER TABLE public.return_stock_allocations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.return_stock_allocations FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.return_stock_allocations TO service_role;

CREATE OR REPLACE FUNCTION public.sp_process_return(
  p_qty_returned integer,
  p_reason character varying,
  p_refund_amount numeric,
  p_transaction_item_id uuid DEFAULT NULL::uuid,
  p_service_item_id uuid DEFAULT NULL::uuid,
  p_restock boolean DEFAULT true
)
RETURNS TABLE(return_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_role text;
  v_user_id uuid;
  v_item_type varchar;
  v_product_id uuid;
  v_original_qty integer;
  v_price_snapshot numeric;
  v_parent_status varchar;
  v_already_returned integer;
  v_already_refunded numeric := 0;
  v_remaining integer;
  v_max_refund numeric;
  v_large_transaction_threshold numeric := 500000;
  v_return_id uuid;
  v_cashier_id uuid;
  v_service_id uuid;
  v_consumption_row_count bigint := 0;
  v_consumption_total_qty numeric := 0;
  v_invalid_consumption_count bigint := 0;
  v_invalid_batch_count bigint := 0;
  v_skip_qty integer := 0;
  v_available integer := 0;
  v_take integer := 0;
  v_remaining_to_allocate integer := 0;
  v_restock_batch_id uuid;
  v_profit_reversal numeric := 0;
  v_consumption record;
BEGIN
  v_role := auth.jwt() -> 'app_metadata' ->> 'role_code';

  IF v_role IS NULL
     OR v_role NOT IN ('owner', 'admin', 'kasir', 'super_admin') THEN
    RAISE EXCEPTION 'Akses ditolak: hanya Owner/Admin/Kasir/Super Admin.'
      USING errcode = '42501';
  END IF;

  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Identitas pengguna tidak tersedia.' USING errcode = '42501';
  END IF;

  IF (p_transaction_item_id IS NULL) = (p_service_item_id IS NULL) THEN
    RAISE EXCEPTION
      'Retur harus merujuk tepat satu item transaksi atau item servis.'
      USING errcode = '22023';
  END IF;

  IF p_qty_returned IS NULL OR p_qty_returned <= 0 THEN
    RAISE EXCEPTION 'Qty retur harus lebih dari 0.'
      USING errcode = '22023';
  END IF;

  IF p_refund_amount IS NULL OR p_refund_amount < 0 THEN
    RAISE EXCEPTION 'Jumlah refund tidak boleh kosong atau negatif.'
      USING errcode = '22023';
  END IF;

  IF p_reason IS NULL OR length(trim(p_reason)) < 3 THEN
    RAISE EXCEPTION 'Alasan retur wajib diisi (minimal 3 karakter).'
      USING errcode = '22023';
  END IF;

  IF p_transaction_item_id IS NOT NULL THEN
    SELECT
      ti.item_type,
      ti.product_id,
      ti.qty,
      ti.price_snapshot,
      t.status,
      t.cashier_id
    INTO
      v_item_type,
      v_product_id,
      v_original_qty,
      v_price_snapshot,
      v_parent_status,
      v_cashier_id
    FROM public.transaction_items AS ti
    JOIN public.transactions AS t ON t.id = ti.transaction_id
    WHERE ti.id = p_transaction_item_id
    FOR UPDATE OF ti, t;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Item transaksi tidak ditemukan.'
        USING errcode = '22023';
    END IF;

    -- Cashiers may return only items from transactions they processed.
    IF v_role = 'kasir'
       AND v_cashier_id IS DISTINCT FROM v_user_id THEN
      RAISE EXCEPTION 'Akses ditolak: transaksi ditangani oleh kasir lain.'
        USING errcode = '42501';
    END IF;

    IF v_parent_status <> 'paid' THEN
      RAISE EXCEPTION 'Transaksi ini tidak berstatus Lunas.'
        USING errcode = '22023';
    END IF;

    SELECT
      COALESCE(SUM(r.qty_returned), 0)::integer,
      COALESCE(SUM(r.refund_amount), 0)
    INTO v_already_returned, v_already_refunded
    FROM public.returns AS r
    WHERE r.transaction_item_id = p_transaction_item_id;

  ELSE
    SELECT
      si.service_id,
      si.item_type,
      si.product_id,
      si.qty,
      si.price_snapshot,
      s.status
    INTO
      v_service_id,
      v_item_type,
      v_product_id,
      v_original_qty,
      v_price_snapshot,
      v_parent_status
    FROM public.service_items AS si
    JOIN public.services AS s ON s.id = si.service_id
    WHERE si.id = p_service_item_id
    FOR UPDATE OF si;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Item servis tidak ditemukan.'
        USING errcode = '22023';
    END IF;

    IF v_parent_status <> 'paid' THEN
      RAISE EXCEPTION 'Servis ini belum Lunas.'
        USING errcode = '22023';
    END IF;

    -- A service return must be tied to the service-payment transaction.
    -- A cashier may process it only when that payment was handled by them.
    IF v_role = 'kasir' THEN
      SELECT t.cashier_id
      INTO v_cashier_id
      FROM public.transactions AS t
      WHERE t.service_id = v_service_id
        AND t.source = 'service'
      FOR UPDATE;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'Transaksi pembayaran servis tidak ditemukan.'
          USING errcode = '42501';
      END IF;

      IF v_cashier_id IS DISTINCT FROM v_user_id THEN
        RAISE EXCEPTION 'Akses ditolak: pembayaran servis ditangani oleh kasir lain.'
          USING errcode = '42501';
      END IF;
    END IF;

    SELECT
      COALESCE(SUM(r.qty_returned), 0)::integer,
      COALESCE(SUM(r.refund_amount), 0)
    INTO v_already_returned, v_already_refunded
    FROM public.returns AS r
    WHERE r.service_item_id = p_service_item_id;
  END IF;

  IF v_price_snapshot IS NULL OR v_price_snapshot < 0 THEN
    RAISE EXCEPTION 'Harga asli item tidak valid untuk diproses retur.'
      USING errcode = '22023';
  END IF;

  v_remaining := v_original_qty - v_already_returned;

  IF p_qty_returned > v_remaining THEN
    RAISE EXCEPTION 'Qty retur melebihi sisa yang bisa diretur (%).',
      v_remaining
      USING errcode = '22023';
  END IF;

  -- Product returns must have complete, positive consumption records whose
  -- source batches belong to the same product. Legacy returns are deliberately
  -- included in v_already_returned above; their quantities are skipped below.
  IF v_item_type = 'product' THEN
    IF v_product_id IS NULL THEN
      RAISE EXCEPTION 'Produk pada item retur tidak valid.'
        USING errcode = '22023';
    END IF;

    SELECT
      COUNT(*),
      COALESCE(SUM(sc.qty), 0)::numeric,
      COUNT(*) FILTER (
        WHERE sc.qty <= 0
           OR sc.hpp_at_time IS NULL
           OR sc.hpp_at_time <= 0
      ),
      COUNT(*) FILTER (
        WHERE ib.id IS NULL
           OR ib.product_id IS DISTINCT FROM v_product_id
      )
    INTO
      v_consumption_row_count,
      v_consumption_total_qty,
      v_invalid_consumption_count,
      v_invalid_batch_count
    FROM public.stock_consumptions AS sc
    LEFT JOIN public.inventory_batches AS ib ON ib.id = sc.batch_id
    WHERE (
      p_transaction_item_id IS NOT NULL
      AND sc.transaction_item_id = p_transaction_item_id
    ) OR (
      p_service_item_id IS NOT NULL
      AND sc.service_item_id = p_service_item_id
    );

    IF v_consumption_row_count = 0
       OR v_invalid_consumption_count > 0
       OR v_invalid_batch_count > 0
       OR v_consumption_total_qty <> v_original_qty::numeric THEN
      RAISE EXCEPTION
        'Data konsumsi stok, HPP, atau relasi batch-produk tidak lengkap/tidak valid. Retur dibatalkan.'
        USING errcode = '22023';
    END IF;

  ELSIF v_item_type = 'labor' THEN
    -- Labor has no inventory consumption and retains HPP = 0.
    v_profit_reversal := p_qty_returned::numeric * v_price_snapshot;
  ELSE
    RAISE EXCEPTION 'Tipe item tidak valid untuk diproses retur.'
      USING errcode = '22023';
  END IF;

  /*
   * Refund ceiling:
   * 1. No more than the original price for the quantity being returned.
   * 2. Cumulative refunds cannot exceed the value of all returned units.
   */
  v_max_refund := GREATEST(
    0,
    LEAST(
      p_qty_returned::numeric * v_price_snapshot,
      (v_already_returned + p_qty_returned)::numeric
        * v_price_snapshot - v_already_refunded
    )
  );

  IF p_refund_amount > v_max_refund THEN
    RAISE EXCEPTION
      'Jumlah refund melebihi batas maksimal retur ini. Maksimal yang diizinkan: Rp %.',
      to_char(v_max_refund, 'FM999999999999990.00')
      USING errcode = '22023';
  END IF;

  SELECT ss.large_transaction_threshold
  INTO v_large_transaction_threshold
  FROM public.store_settings AS ss
  ORDER BY ss.updated_at DESC
  LIMIT 1;

  v_large_transaction_threshold :=
    COALESCE(v_large_transaction_threshold, 500000);

  IF p_refund_amount > v_large_transaction_threshold
     AND v_role NOT IN ('owner', 'admin', 'super_admin') THEN
    RAISE EXCEPTION
      'Refund melebihi batas transaksi besar. Minta Owner, Admin, atau Super Admin memprosesnya.'
      USING errcode = '42501';
  END IF;

  INSERT INTO public.returns (
    transaction_item_id,
    service_item_id,
    qty_returned,
    reason,
    refund_amount,
    processed_by
  )
  VALUES (
    p_transaction_item_id,
    p_service_item_id,
    p_qty_returned,
    p_reason,
    p_refund_amount,
    v_user_id
  )
  RETURNING id INTO v_return_id;

  IF v_item_type = 'product' THEN
    -- Deterministic FIFO allocation: older source batches are allocated first.
    -- Prior return quantities (including pre-migration returns and p_restock=false
    -- returns) are skipped so they cannot be restocked a second time.
    v_skip_qty := v_already_returned;
    v_remaining_to_allocate := p_qty_returned;
    v_profit_reversal := 0;

    FOR v_consumption IN
      SELECT
        sc.id AS stock_consumption_id,
        sc.batch_id,
        sc.qty,
        sc.hpp_at_time,
        ib.expiry_date
      FROM public.stock_consumptions AS sc
      JOIN public.inventory_batches AS ib ON ib.id = sc.batch_id
      WHERE (
        p_transaction_item_id IS NOT NULL
        AND sc.transaction_item_id = p_transaction_item_id
      ) OR (
        p_service_item_id IS NOT NULL
        AND sc.service_item_id = p_service_item_id
      )
      ORDER BY ib.received_at ASC, sc.created_at ASC, sc.id ASC
      FOR UPDATE OF sc, ib
    LOOP
      IF v_skip_qty >= v_consumption.qty THEN
        v_skip_qty := v_skip_qty - v_consumption.qty;
        CONTINUE;
      END IF;

      v_available := v_consumption.qty - v_skip_qty;
      v_skip_qty := 0;
      v_take := LEAST(v_remaining_to_allocate, v_available);

      IF v_take > 0 THEN
        v_profit_reversal := v_profit_reversal
          + v_take::numeric * (v_price_snapshot - v_consumption.hpp_at_time);

        v_restock_batch_id := NULL;

        IF COALESCE(p_restock, false) THEN
          INSERT INTO public.inventory_batches (
            product_id,
            source_type,
            qty_awal,
            qty_sisa,
            harga_beli,
            expiry_date,
            status
          )
          VALUES (
            v_product_id,
            'adjustment',
            v_take,
            v_take,
            v_consumption.hpp_at_time,
            v_consumption.expiry_date,
            'active'
          )
          RETURNING id INTO v_restock_batch_id;
        END IF;

        INSERT INTO public.return_stock_allocations (
          return_id,
          stock_consumption_id,
          qty,
          restock_batch_id,
          restocked
        )
        VALUES (
          v_return_id,
          v_consumption.stock_consumption_id,
          v_take,
          v_restock_batch_id,
          COALESCE(p_restock, false)
        );

        v_remaining_to_allocate := v_remaining_to_allocate - v_take;
      END IF;

      EXIT WHEN v_remaining_to_allocate = 0;
    END LOOP;

    IF v_remaining_to_allocate > 0 THEN
      RAISE EXCEPTION
        'Alokasi retur ke batch asal tidak lengkap. Retur dibatalkan.'
        USING errcode = '22023';
    END IF;
  END IF;

  IF p_refund_amount > 0 THEN
    INSERT INTO public.financial_ledger (
      category,
      amount,
      reference_type,
      reference_id,
      description
    )
    VALUES (
      'cash',
      -p_refund_amount,
      'return',
      v_return_id,
      'Retur Barang/Jasa'
    );
  END IF;

  -- Reverse gross profit using the HPP of the exact FIFO consumption layers
  -- allocated to this return. Labor items retain HPP = 0.
  IF v_profit_reversal <> 0 THEN
    INSERT INTO public.financial_ledger (
      category,
      amount,
      reference_type,
      reference_id,
      description
    )
    VALUES (
      'profit',
      -v_profit_reversal,
      'return',
      v_return_id,
      'Pembalikan Laba - Retur'
    );
  END IF;

  RETURN QUERY SELECT v_return_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.sp_process_return(
  integer, character varying, numeric, uuid, uuid, boolean
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sp_process_return(
  integer, character varying, numeric, uuid, uuid, boolean
) TO authenticated;

COMMIT;
