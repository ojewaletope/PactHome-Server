-- Functions, dumped from the live database on 30 December 2026.
--
-- Until now these existed only inside the database and in no file. The server
-- calls signals.after_upload on every upload, and signals.rebuild_day holds
-- Kleckner's four rules, the warm-up exclusion and the valid-day test -- the
-- whole data-quality layer. Losing the database would have lost all of it, and
-- nobody could review rules that were not written down anywhere.
--
-- Load after schema.sql. Every definition is CREATE OR REPLACE, so re-running
-- this file is safe.

CREATE OR REPLACE FUNCTION core.block_changes()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  IF current_setting('app.withdrawal', true) = 'on' AND TG_OP = 'DELETE' THEN
    RETURN OLD;   -- only the documented withdrawal procedure may delete
  END IF;
  RAISE EXCEPTION '% on %.% is not allowed: research records are append-only',
    TG_OP, TG_TABLE_SCHEMA, TG_TABLE_NAME;
END $function$
;
CREATE OR REPLACE FUNCTION episodes.nightly_close(p_day date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'episodes', 'core', 'pg_temp'
AS $function$
BEGIN
  -- close presence periods left open, flagged as automatic
  INSERT INTO episodes.presence_events (family_id, kind, at, automatic)
  SELECT b.family_id, 'check_out', ((p_day::timestamp + TIME '23:59') AT TIME ZONE f.time_zone), TRUE
  FROM episodes.presence_blocks b JOIN core.families f USING (family_id)
  WHERE b.block_end IS NULL
    AND (b.block_start AT TIME ZONE f.time_zone)::date <= p_day;
  -- submit the evening review automatically if the caregiver did not
  INSERT INTO episodes.evening_reviews (family_id, review_day, submitted_at, auto_submitted)
  SELECT f.family_id, p_day, now(), TRUE FROM core.families f
  WHERE f.started_on <= p_day          -- only families already recording
  ON CONFLICT DO NOTHING;
END $function$
;
CREATE OR REPLACE FUNCTION signals.after_upload(p_upload uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'signals', 'core', 'pg_temp'
AS $function$
DECLARE r RECORD;
BEGIN
  FOR r IN
    SELECT DISTINCT u.family_id, (d AT TIME ZONE f.time_zone)::date AS day
    FROM signals.uploads u
    JOIN core.families f USING (family_id),
         LATERAL (VALUES (u.batch_start), (u.batch_end)) v(d)
    WHERE u.upload_id = p_upload
  LOOP
    PERFORM signals.rebuild_day(r.family_id, r.day);
  END LOOP;
END $function$
;
CREATE OR REPLACE FUNCTION signals.cfg(k text)
 RETURNS numeric
 LANGUAGE sql
 STABLE
AS $function$ SELECT value FROM core.study_config WHERE key = k $function$
;
CREATE OR REPLACE FUNCTION signals.rebuild_day(p_family text, p_day date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'signals', 'core', 'pg_temp'
AS $function$
DECLARE
  tz TEXT := (SELECT time_zone FROM core.families WHERE family_id = p_family);
  d_start TIMESTAMPTZ := (p_day::timestamp AT TIME ZONE tz);
  d_end   TIMESTAMPTZ := ((p_day + 1)::timestamp AT TIME ZONE tz);
BEGIN
  DELETE FROM signals.minute_summary WHERE family_id = p_family AND local_day = p_day;

  INSERT INTO signals.minute_summary
  WITH base AS (   -- include 20 min before midnight so warm-up and transitions carry over
    SELECT x.recorded_at, x.eda_us, x.eda_status, x.hr_status, x.movement_g,
           CASE WHEN x.skin_temp_status = -1 THEN NULL ELSE x.skin_temp_c END AS skin_temp_c,
           (SELECT w.on_body FROM signals.wear_events w          -- off-body sensor state at this second
             WHERE w.family_id = p_family AND w.at <= x.recorded_at
             ORDER BY w.at DESC LIMIT 1) AS on_body
    FROM signals.samples x
    WHERE x.family_id = p_family
      AND x.recorded_at >= d_start - INTERVAL '20 min' AND x.recorded_at < d_end
  ),
  s AS (
    SELECT *,
           LAG(eda_us)      OVER w AS prev_eda,
           LAG(recorded_at) OVER w AS prev_at,
           COUNT(skin_temp_c) OVER w AS temp_grp,      -- for carrying the last temperature forward
           -- off wrist if any source says so: HR -3, EDA -5, or the off-body sensor
           (hr_status IS DISTINCT FROM -3 AND eda_status IS DISTINCT FROM -5
              AND on_body IS DISTINCT FROM FALSE) AS worn
    FROM base
    WINDOW w AS (ORDER BY recorded_at)
  ),
  t AS (
    SELECT *, FIRST_VALUE(skin_temp_c) OVER (PARTITION BY temp_grp ORDER BY recorded_at) AS temp_ff,
           LAG(worn) OVER (ORDER BY recorded_at) AS prev_worn
    FROM s
  ),
  rules AS (
    SELECT *,
      -- rule 1: out of range, or the SDK flags low EDA quality (-10)
      (eda_us IS NULL OR eda_us < cfg('eda_min_us') OR eda_us > cfg('eda_max_us')
         OR eda_status = -10) AS r_range,
      (prev_at = recorded_at - INTERVAL '1 s'
         AND ABS(eda_us - prev_eda) > cfg('eda_max_slope_us_s')) AS r_fast,
      (temp_ff IS NOT NULL AND (temp_ff < cfg('temp_min_c') OR temp_ff > cfg('temp_max_c'))) AS r_temp,
      -- a new wear period starts after off-wrist, at the first sample, or after a gap longer than 60 s
      (worn AND (prev_at IS NULL OR prev_worn IS NOT TRUE OR recorded_at - prev_at > INTERVAL '60 s')) AS new_period
    FROM t
  ),
  rules2 AS (
    SELECT *,
      (r_range OR COALESCE(r_fast,FALSE) OR r_temp) AS r_core,
      SUM(new_period::int) OVER (ORDER BY recorded_at) AS period
    FROM rules
  ),
  rules3 AS (
    SELECT *,
      MAX(r_core::int) OVER (ORDER BY recorded_at
        RANGE BETWEEN INTERVAL '5 s' PRECEDING AND INTERVAL '5 s' FOLLOWING) = 1 AND NOT r_core AS r_trans,
      recorded_at < MIN(recorded_at) OVER (PARTITION BY period)
                    + make_interval(mins => cfg('warmup_min')::int) AS warmup
    FROM rules2
  ),
  bucketed AS (   -- each worn second counted once, in the first rule it fails
    SELECT recorded_at, worn, movement_g, (hr_status = 1) AS hr_ok,
      CASE WHEN NOT worn  THEN 'off'
           WHEN warmup    THEN 'warmup'
           WHEN r_range   THEN 'range'
           WHEN r_fast    THEN 'fast'
           WHEN r_temp    THEN 'temp'
           WHEN r_trans   THEN 'transition'
           ELSE 'valid' END AS bucket
    FROM rules3
    WHERE recorded_at >= d_start AND recorded_at < d_end
  )
  SELECT p_family, date_trunc('minute', recorded_at), p_day,
         COUNT(*), COUNT(*) FILTER (WHERE worn),
         COUNT(*) FILTER (WHERE bucket = 'valid'),
         COUNT(*) FILTER (WHERE bucket = 'range'),
         COUNT(*) FILTER (WHERE bucket = 'fast'),
         COUNT(*) FILTER (WHERE bucket = 'temp'),
         COUNT(*) FILTER (WHERE bucket = 'transition'),
         COUNT(*) FILTER (WHERE bucket = 'warmup'),
         COUNT(*) FILTER (WHERE hr_ok),
         COUNT(*) FILTER (WHERE worn) > 30,
         COUNT(*) FILTER (WHERE bucket = 'valid') > 30,      -- R21: most samples in the minute valid
         AVG(movement_g)
  FROM bucketed
  GROUP BY date_trunc('minute', recorded_at);

  INSERT INTO signals.daily_rollup AS d
  SELECT p_family, p_day,
         COUNT(*) FILTER (WHERE worn),
         COUNT(*) FILTER (WHERE eda_valid),
         COUNT(*) FILTER (WHERE worn AND n_warmup > 30),
         SUM(n_out_of_range), SUM(n_too_fast), SUM(n_temp), SUM(n_transition),
         COUNT(*) FILTER (WHERE n_hr_valid > 30),
         COUNT(*) FILTER (WHERE worn) >= cfg('valid_day_hours') * 60,
         (SELECT MAX(received_at) FROM signals.uploads WHERE family_id = p_family),
         now()
  FROM signals.minute_summary
  WHERE family_id = p_family AND local_day = p_day
  ON CONFLICT (family_id, local_day) DO UPDATE SET
    worn_minutes = EXCLUDED.worn_minutes, eda_valid_minutes = EXCLUDED.eda_valid_minutes,
    warmup_minutes = EXCLUDED.warmup_minutes, lost_out_of_range_s = EXCLUDED.lost_out_of_range_s,
    lost_too_fast_s = EXCLUDED.lost_too_fast_s, lost_temp_s = EXCLUDED.lost_temp_s,
    lost_transition_s = EXCLUDED.lost_transition_s, hr_valid_minutes = EXCLUDED.hr_valid_minutes,
    tolerated_day = EXCLUDED.tolerated_day, last_upload_at = EXCLUDED.last_upload_at,
    computed_at = now();
END $function$
;
