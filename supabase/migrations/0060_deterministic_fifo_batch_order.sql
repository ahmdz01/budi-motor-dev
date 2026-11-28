BEGIN;

-- Migration 0060:
-- Make FIFO ordering deterministic across POS, service consumption, and returns.
-- Batch receipt timestamps can be identical when multiple batches are created in
-- one transaction. Use the batch UUID as a stable secondary sort key everywhere.
-- The function definitions are retrieved from the currently installed schema,
-- then only the expected ORDER BY clause is rewritten. Each rewrite is guarded:
-- if the expected clause is missing or appears more than once, the migration
-- aborts instead of silently changing an unexpected function definition.

DO $migration$
DECLARE
  v_definition text;
  v_function regprocedure;
BEGIN
  -- POS stock consumption: received_at, then inventory batch id.
  v_function := to_regprocedure(
    'public.sp_create_pos_transaction(uuid,uuid,character varying,jsonb,character varying,numeric)'
  );
  IF v_function IS NULL THEN
    RAISE EXCEPTION 'Function sp_create_pos_transaction was not found.';
  END IF;

  SELECT pg_get_functiondef(v_function::oid) INTO v_definition;

  IF regexp_count(
       lower(v_definition),
       'order by[[:space:]]+ib[.]received_at[[:space:]]+asc'
     ) <> 1 THEN
    RAISE EXCEPTION
      'Expected exactly one POS FIFO ORDER BY clause; migration 0060 cannot safely rewrite the function.';
  END IF;

  v_definition := regexp_replace(
    v_definition,
    'order by[[:space:]]+ib[.]received_at[[:space:]]+asc',
    'ORDER BY ib.received_at ASC, ib.id ASC',
    'i'
  );
  EXECUTE v_definition;

  -- Service stock consumption: same FIFO tie-breaker as POS.
  v_function := to_regprocedure(
    'public.sp_add_service_item(uuid,character varying,uuid,character varying,numeric,integer)'
  );
  IF v_function IS NULL THEN
    RAISE EXCEPTION 'Function sp_add_service_item was not found.';
  END IF;

  SELECT pg_get_functiondef(v_function::oid) INTO v_definition;

  IF regexp_count(
       lower(v_definition),
       'order by[[:space:]]+received_at[[:space:]]+asc'
     ) <> 1 THEN
    RAISE EXCEPTION
      'Expected exactly one service FIFO ORDER BY clause; migration 0060 cannot safely rewrite the function.';
  END IF;

  v_definition := regexp_replace(
    v_definition,
    'order by[[:space:]]+received_at[[:space:]]+asc',
    'ORDER BY received_at ASC, id ASC',
    'i'
  );
  EXECUTE v_definition;

  -- Return allocation: use the identical batch-level sort, then stable
  -- consumption-row tie-breakers for multiple records within the same batch.
  v_function := to_regprocedure(
    'public.sp_process_return(integer,character varying,numeric,uuid,uuid,boolean)'
  );
  IF v_function IS NULL THEN
    RAISE EXCEPTION 'Function sp_process_return was not found.';
  END IF;

  SELECT pg_get_functiondef(v_function::oid) INTO v_definition;

  IF regexp_count(
       lower(v_definition),
       'order by[[:space:]]+ib[.]received_at[[:space:]]+asc[[:space:]]*,[[:space:]]*sc[.]created_at[[:space:]]+asc[[:space:]]*,[[:space:]]*sc[.]id[[:space:]]+asc'
     ) <> 1 THEN
    RAISE EXCEPTION
      'Expected exactly one return-allocation ORDER BY clause; migration 0060 cannot safely rewrite the function.';
  END IF;

  v_definition := regexp_replace(
    v_definition,
    'order by[[:space:]]+ib[.]received_at[[:space:]]+asc[[:space:]]*,[[:space:]]*sc[.]created_at[[:space:]]+asc[[:space:]]*,[[:space:]]*sc[.]id[[:space:]]+asc',
    'ORDER BY ib.received_at ASC, ib.id ASC, sc.created_at ASC, sc.id ASC',
    'i'
  );
  EXECUTE v_definition;
END;
$migration$;

COMMIT;
