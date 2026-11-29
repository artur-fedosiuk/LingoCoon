-- ISOLATED DATABASE ONLY, after baseline and ALL forward migrations.
-- psql -X -v ON_ERROR_STOP=1 -f supabase/tests/google_tts_roll.sql
-- Transactional fixtures with fixed dates; no Google/Storage call, no pg_cron.
\set ON_ERROR_STOP on
begin;
do $test$
declare
  response jsonb;
  fn text := 'public.google_tts_roll_period(timestamptz)';
begin
  if exists (select 1 from public.google_tts_budget_periods) then
    raise exception 'Requires empty isolated TTS tables';
  end if;
  if has_function_privilege('anon', fn, 'EXECUTE')
    or has_function_privilege('authenticated', fn, 'EXECUTE')
    or has_function_privilege('service_role', fn, 'EXECUTE') then
    raise exception 'Roll function must not be executable by app roles';
  end if;
  if not (select prosecdef and proconfig @> array['search_path=""'] from pg_proc
    where oid = fn::regprocedure) then
    raise exception 'Expected pinned definer function';
  end if;

  response := public.google_tts_roll_period('2030-05-10 00:00:00+00');
  if response->>'status' <> 'no_baseline' or exists (select 1 from public.google_tts_budget_periods) then
    raise exception 'Without a human-approved baseline nothing may be created';
  end if;

  insert into public.google_tts_budget_periods
    (starts_at, ends_at, character_limit, outside_characters, reserved_characters,
     reconciled_at, enabled, voice_tier)
    values ('2030-05-01 00:00:00+00', '2030-06-01 00:00:00+00', 999000, 50000, 777,
            '2030-05-01 00:00:00+00', true, 'chirp3-hd');

  response := public.google_tts_roll_period('2030-05-10 00:00:00+00');
  if response->>'status' <> 'not_needed' or (select count(*) from public.google_tts_budget_periods) <> 1 then
    raise exception 'Must not renew more than 3 days ahead';
  end if;

  response := public.google_tts_roll_period('2030-05-30 12:00:00+00');
  if response->>'status' <> 'created' or (select count(*) from public.google_tts_budget_periods) <> 2 then
    raise exception 'Expected contiguous renewal';
  end if;
  if not exists (select 1 from public.google_tts_budget_periods
    where starts_at = '2030-06-01 00:00:00+00' and ends_at = '2030-07-01 00:00:00+00'
      and character_limit = 999000 and outside_characters = 50000 and reserved_characters = 0
      and enabled and voice_tier = 'chirp3-hd') then
    raise exception 'Renewal must start where the previous period ends, with a fresh counter';
  end if;
  if (select reserved_characters from public.google_tts_budget_periods
    where starts_at = '2030-05-01 00:00:00+00') <> 777 then
    raise exception 'Renewal must preserve history';
  end if;

  response := public.google_tts_roll_period('2030-05-30 12:00:00+00');
  if response->>'status' <> 'not_needed' or (select count(*) from public.google_tts_budget_periods) <> 2 then
    raise exception 'Renewal must be idempotent';
  end if;

  response := public.google_tts_roll_period('2030-06-29 00:00:00+00');
  if response->>'status' <> 'created' or not exists (select 1 from public.google_tts_budget_periods
    where starts_at = '2030-07-01 00:00:00+00' and ends_at = '2030-08-01 00:00:00+00') then
    raise exception 'Expected July renewal';
  end if;

  response := public.google_tts_roll_period('2030-09-15 10:00:00+00');
  if response->>'status' <> 'created' or not exists (select 1 from public.google_tts_budget_periods
    where starts_at = '2030-09-15 10:00:00+00' and ends_at = '2030-10-01 00:00:00+00') then
    raise exception 'After a gap the new period must start now and end at the month boundary';
  end if;

  update public.google_tts_budget_periods set enabled = false
    where starts_at = (select max(starts_at) from public.google_tts_budget_periods);
  response := public.google_tts_roll_period('2030-09-30 00:00:00+00');
  if response->>'status' <> 'disabled_baseline' or (select count(*) from public.google_tts_budget_periods) <> 4 then
    raise exception 'A disabled latest period must stop automatic renewal';
  end if;
end;
$test$;
rollback;