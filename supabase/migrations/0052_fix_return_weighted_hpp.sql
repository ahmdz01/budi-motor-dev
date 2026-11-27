-- Migration 0052: Correct weighted HPP calculation in return processing.
-- Keeps the existing authorization, return limits, restock, and ledger behavior.
-- Product returns require complete, positive stock-consumption HPP data.
-- Labor items intentionally use HPP = 0 because they do not consume inventory.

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
SET search_path TO 'public'
AS $function$
declare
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
  v_avg_hpp numeric;
  v_profit_reversal numeric;
  v_max_refund numeric;
  v_large_transaction_threshold numeric := 500000;
  v_return_id uuid;
  v_cashier_id uuid;
  v_service_id uuid;
  v_hpp_row_count bigint := 0;
  v_hpp_invalid_count bigint := 0;
  v_hpp_total_qty numeric := 0;
begin
  v_role := auth.jwt() -> 'app_metadata' ->> 'role_code';

  if v_role is null
     or v_role not in ('owner', 'admin', 'kasir', 'super_admin') then
    raise exception 'Akses ditolak: hanya Owner/Admin/Kasir/Super Admin.'
      using errcode = '42501';
  end if;

  v_user_id := auth.uid();
  if v_user_id is null then
    raise exception 'Identitas pengguna tidak tersedia.' using errcode = '42501';
  end if;

  if (p_transaction_item_id is null) = (p_service_item_id is null) then
    raise exception
      'Retur harus merujuk tepat satu item transaksi atau item servis.'
      using errcode = '22023';
  end if;

  if p_qty_returned is null or p_qty_returned <= 0 then
    raise exception 'Qty retur harus lebih dari 0.'
      using errcode = '22023';
  end if;

  if p_refund_amount is null or p_refund_amount < 0 then
    raise exception 'Jumlah refund tidak boleh kosong atau negatif.'
      using errcode = '22023';
  end if;

  if p_reason is null or length(trim(p_reason)) < 3 then
    raise exception 'Alasan retur wajib diisi (minimal 3 karakter).'
      using errcode = '22023';
  end if;

  if p_transaction_item_id is not null then
    select
      ti.item_type,
      ti.product_id,
      ti.qty,
      ti.price_snapshot,
      t.status,
      t.cashier_id
    into
      v_item_type,
      v_product_id,
      v_original_qty,
      v_price_snapshot,
      v_parent_status,
      v_cashier_id
    from public.transaction_items ti
    join public.transactions t on t.id = ti.transaction_id
    where ti.id = p_transaction_item_id
    for update of ti, t;

    if not found then
      raise exception 'Item transaksi tidak ditemukan.'
        using errcode = '22023';
    end if;

    -- Cashiers may return only items from transactions they processed.
    if v_role = 'kasir'
       and v_cashier_id is distinct from v_user_id then
      raise exception 'Akses ditolak: transaksi ditangani oleh kasir lain.'
        using errcode = '42501';
    end if;

    if v_parent_status <> 'paid' then
      raise exception 'Transaksi ini tidak berstatus Lunas.'
        using errcode = '22023';
    end if;

    select
      coalesce(sum(r.qty_returned), 0),
      coalesce(sum(r.refund_amount), 0)
    into v_already_returned, v_already_refunded
    from public.returns r
    where r.transaction_item_id = p_transaction_item_id;

  else
    select
      si.service_id,
      si.item_type,
      si.product_id,
      si.qty,
      si.price_snapshot,
      s.status
    into
      v_service_id,
      v_item_type,
      v_product_id,
      v_original_qty,
      v_price_snapshot,
      v_parent_status
    from public.service_items si
    join public.services s on s.id = si.service_id
    where si.id = p_service_item_id
    for update of si;

    if not found then
      raise exception 'Item servis tidak ditemukan.'
        using errcode = '22023';
    end if;

    if v_parent_status <> 'paid' then
      raise exception 'Servis ini belum Lunas.'
        using errcode = '22023';
    end if;

    -- A service return must be tied to the service-payment transaction.
    -- A cashier may process it only when that payment was handled by them.
    if v_role = 'kasir' then
      select t.cashier_id
      into v_cashier_id
      from public.transactions t
      where t.service_id = v_service_id
        and t.source = 'service'
      for update;

      if not found then
        raise exception 'Transaksi pembayaran servis tidak ditemukan.'
          using errcode = '42501';
      end if;

      if v_cashier_id is distinct from v_user_id then
        raise exception 'Akses ditolak: pembayaran servis ditangani oleh kasir lain.'
          using errcode = '42501';
      end if;
    end if;

    select
      coalesce(sum(r.qty_returned), 0),
      coalesce(sum(r.refund_amount), 0)
    into v_already_returned, v_already_refunded
    from public.returns r
    where r.service_item_id = p_service_item_id;
  end if;

  if v_price_snapshot is null or v_price_snapshot < 0 then
    raise exception 'Harga asli item tidak valid untuk diproses retur.'
      using errcode = '22023';
  end if;

  v_remaining := v_original_qty - v_already_returned;

  if p_qty_returned > v_remaining then
    raise exception 'Qty retur melebihi sisa yang bisa diretur (%).',
      v_remaining
      using errcode = '22023';
  end if;

  /*
   * Determine unit HPP for the returned item.
   * Product items must have complete, positive stock-consumption records.
   * The weighted average uses consumed quantity as the weight.
   * Labor items do not consume inventory and therefore use HPP = 0.
   */
  if v_item_type = 'product' then
    if v_product_id is null then
      raise exception 'Produk pada item retur tidak valid.'
        using errcode = '22023';
    end if;

    if p_transaction_item_id is not null then
      select
        count(*),
        coalesce(sum(sc.qty), 0)::numeric,
        count(*) filter (
          where sc.qty <= 0
             or sc.hpp_at_time is null
             or sc.hpp_at_time <= 0
        ),
        case
          when coalesce(sum(sc.qty), 0) > 0 then
            sum(sc.qty::numeric * sc.hpp_at_time)
              / sum(sc.qty)::numeric
          else null
        end
      into
        v_hpp_row_count,
        v_hpp_total_qty,
        v_hpp_invalid_count,
        v_avg_hpp
      from public.stock_consumptions sc
      where sc.transaction_item_id = p_transaction_item_id;
    else
      select
        count(*),
        coalesce(sum(sc.qty), 0)::numeric,
        count(*) filter (
          where sc.qty <= 0
             or sc.hpp_at_time is null
             or sc.hpp_at_time <= 0
        ),
        case
          when coalesce(sum(sc.qty), 0) > 0 then
            sum(sc.qty::numeric * sc.hpp_at_time)
              / sum(sc.qty)::numeric
          else null
        end
      into
        v_hpp_row_count,
        v_hpp_total_qty,
        v_hpp_invalid_count,
        v_avg_hpp
      from public.stock_consumptions sc
      where sc.service_item_id = p_service_item_id;
    end if;

    if v_hpp_row_count = 0
       or v_hpp_invalid_count > 0
       or v_hpp_total_qty <> v_original_qty::numeric
       or v_avg_hpp is null
       or v_avg_hpp <= 0 then
      raise exception
        'Data HPP produk tidak ditemukan atau tidak lengkap/valid. Retur dibatalkan.'
        using errcode = '22023';
    end if;

  elsif v_item_type = 'labor' then
    -- Labor has no inventory consumption; retain the existing HPP = 0 behavior.
    v_avg_hpp := 0;
  else
    raise exception 'Tipe item tidak valid untuk diproses retur.'
      using errcode = '22023';
  end if;

  /*
   * Refund ceiling:
   * 1. No more than the original price for the quantity being returned.
   * 2. Cumulative refunds cannot exceed the value of all returned units.
   */
  v_max_refund := greatest(
    0,
    least(
      p_qty_returned::numeric * v_price_snapshot,
      (v_already_returned + p_qty_returned)::numeric
        * v_price_snapshot - v_already_refunded
    )
  );

  if p_refund_amount > v_max_refund then
    raise exception
      'Jumlah refund melebihi batas maksimal retur ini. Maksimal yang diizinkan: Rp %.',
      to_char(v_max_refund, 'FM999999999999990.00')
      using errcode = '22023';
  end if;

  select ss.large_transaction_threshold
  into v_large_transaction_threshold
  from public.store_settings ss
  order by ss.updated_at desc
  limit 1;

  v_large_transaction_threshold :=
    coalesce(v_large_transaction_threshold, 500000);

  if p_refund_amount > v_large_transaction_threshold
     and v_role not in ('owner', 'admin', 'super_admin') then
    raise exception
      'Refund melebihi batas transaksi besar. Minta Owner, Admin, atau Super Admin memprosesnya.'
      using errcode = '42501';
  end if;

  insert into public.returns (
    transaction_item_id,
    service_item_id,
    qty_returned,
    reason,
    refund_amount,
    processed_by
  )
  values (
    p_transaction_item_id,
    p_service_item_id,
    p_qty_returned,
    p_reason,
    p_refund_amount,
    v_user_id
  )
  returning id into v_return_id;

  if p_restock and v_item_type = 'product'
     and v_product_id is not null then
    insert into public.inventory_batches (
      product_id,
      source_type,
      qty_awal,
      qty_sisa,
      harga_beli
    )
    values (
      v_product_id,
      'adjustment',
      p_qty_returned,
      p_qty_returned,
      v_avg_hpp
    );
  end if;

  if p_refund_amount > 0 then
    insert into public.financial_ledger (
      category,
      amount,
      reference_type,
      reference_id,
      description
    )
    values (
      'cash',
      -p_refund_amount,
      'return',
      v_return_id,
      'Retur Barang/Jasa'
    );
  end if;

  -- Reverse gross profit using the weighted unit HPP for product items.
  -- Labor items retain HPP = 0 because they have no stock consumption.
  v_profit_reversal :=
    p_qty_returned * (v_price_snapshot - v_avg_hpp);

  if v_profit_reversal <> 0 then
    insert into public.financial_ledger (
      category,
      amount,
      reference_type,
      reference_id,
      description
    )
    values (
      'profit',
      -v_profit_reversal,
      'return',
      v_return_id,
      'Pembalikan Laba - Retur'
    );
  end if;

  return query select v_return_id;
end;
$function$;
