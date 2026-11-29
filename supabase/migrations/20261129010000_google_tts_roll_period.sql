-- Automatic monthly renewal of the Google TTS budget period. Apply AFTER 20261123010000.
-- Purpose: no manual renewal and no availability gap. Opens the NEXT monthly period
-- contiguously when fewer than 3 days remain, with a fresh reserved counter.
-- Called daily by a pg_cron job scheduled by hand in production (not here: the
-- isolated CI database has no pg_cron). The job runs as the database owner.
-- Deliberate relaxation of the 20260914 rule "no scheduler": a database-internal
-- job may now open periods. The invariant that remains: NO app role (anon,
-- authenticated, service_role) can execute this function, so a leaked app key
-- cannot create allowance.
-- Safety rules inside the function: it never creates the FIRST period (a
-- human-approved baseline is required), it does nothing when the latest period is
-- disabled (kill switch), it copies character_limit, outside_characters and
-- voice_tier from the latest period, and the table CHECK/EXCLUDE constraints
-- (max 32 days, no overlap, max character_limit) still apply. Old periods are
-- kept as history.
-- p_now exists only so tests can use fixed dates; app roles cannot call it.
-- Rollback: select cron.unschedule('google-tts-roll-period'); then
-- drop function public.google_tts_roll_period(timestamptz);
begin;

create or replace function public.google_tts_roll_period(p_now timestamptz default clock_timestamp())
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_last public.google_tts_budget_periods%rowtype;
  v_start timestamptz;
  v_end timestamptz;
begin
  if p_now is null or not isfinite(p_now) then
    raise exception using errcode = '22023', message = 'Invalid roll time';
  end if;

  perform 1 from public.reading_tts_budget where singleton for update;
  if not found then
    raise exception using errcode = '55000', message = 'Reading TTS budget unavailable';
  end if;

  select * into v_last from public.google_tts_budget_periods
    order by ends_at desc limit 1;
  if not found then
    return jsonb_build_object('status', 'no_baseline');
  end if;
  if not v_last.enabled then
    return jsonb_build_object('status', 'disabled_baseline');
  end if;
  if v_last.ends_at > p_now + interval '3 days' then
    return jsonb_build_object('status', 'not_needed');
  end if;

  v_start := greatest(v_last.ends_at, p_now);
  v_end := (date_trunc('month', v_start at time zone 'UTC') + interval '1 month') at time zone 'UTC';

  insert into public.google_tts_budget_periods
    (starts_at, ends_at, character_limit, outside_characters, reserved_characters,
     reconciled_at, enabled, voice_tier)
  values
    (v_start, v_end, v_last.character_limit, v_last.outside_characters, 0,
     p_now, true, v_last.voice_tier);

  return jsonb_build_object('status', 'created', 'starts_at', v_start, 'ends_at', v_end);
end;
$function$;

revoke all on function public.google_tts_roll_period(timestamptz)
  from public, anon, authenticated, service_role;

commit;