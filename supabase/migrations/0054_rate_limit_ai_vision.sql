BEGIN;

-- Penghitung request AI Vision per pengguna.
CREATE TABLE public.ai_vision_rate_limits (
  user_id uuid PRIMARY KEY
    REFERENCES auth.users(id) ON DELETE CASCADE,
  window_started_at timestamptz NOT NULL,
  attempt_count integer NOT NULL
    CHECK (attempt_count BETWEEN 1 AND 11),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX ai_vision_rate_limits_window_idx
  ON public.ai_vision_rate_limits (window_started_at);

ALTER TABLE public.ai_vision_rate_limits
  ENABLE ROW LEVEL SECURITY;

-- Akses tabel hanya melalui RPC SECURITY DEFINER.
REVOKE ALL PRIVILEGES
  ON TABLE public.ai_vision_rate_limits
  FROM PUBLIC, anon, authenticated, service_role;

-- Maksimal 10 request per pengguna dalam 1 menit.
CREATE FUNCTION public.consume_ai_vision_rate_limit(
  p_user_id uuid
)
RETURNS TABLE (
  allowed boolean,
  retry_after_seconds integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_now timestamptz := clock_timestamp();
  v_attempt_count integer;
  v_window_started_at timestamptz;
BEGIN
  IF p_user_id IS NULL THEN
    RETURN QUERY SELECT false, 60;
    RETURN;
  END IF;

  -- Bersihkan penghitung yang tidak aktif selama 24 jam.
  DELETE FROM public.ai_vision_rate_limits
  WHERE window_started_at < v_now - interval '24 hours';

  -- UPSERT atomik agar request paralel tetap terhitung dengan benar.
  INSERT INTO public.ai_vision_rate_limits AS current_limit (
    user_id,
    window_started_at,
    attempt_count,
    updated_at
  )
  VALUES (
    p_user_id,
    v_now,
    1,
    v_now
  )
  ON CONFLICT (user_id) DO UPDATE
  SET
    window_started_at = CASE
      WHEN current_limit.window_started_at
           <= v_now - interval '1 minute'
      THEN v_now
      ELSE current_limit.window_started_at
    END,
    attempt_count = CASE
      WHEN current_limit.window_started_at
           <= v_now - interval '1 minute'
      THEN 1
      ELSE LEAST(current_limit.attempt_count + 1, 11)
    END,
    updated_at = v_now
  RETURNING
    current_limit.attempt_count,
    current_limit.window_started_at
  INTO
    v_attempt_count,
    v_window_started_at;

  RETURN QUERY
  SELECT
    v_attempt_count <= 10,
    GREATEST(
      1,
      CEIL(
        EXTRACT(
          EPOCH FROM (
            v_window_started_at + interval '1 minute' - v_now
          )
        )
      )::integer
    );
END;
$function$;

-- RPC hanya boleh dipanggil melalui Service Role.
REVOKE ALL PRIVILEGES
  ON FUNCTION public.consume_ai_vision_rate_limit(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE
  ON FUNCTION public.consume_ai_vision_rate_limit(uuid)
  TO service_role;

COMMIT;