-- =====================================================================================
-- Advent of Reps: tables, challenge rules and API functions (Supabase / Postgres 15+)
--
-- Run the whole file once in the Supabase SQL editor. It is safe to run again.
--
-- Access model
--   * Row level security is on for every table and there are no policies, so the
--     public (anon) key cannot read or write any table directly.
--   * The website talks to the database only through the functions in section 4,
--     which check the rules and never return emails or other people's tokens.
--   * The scheduled jobs use the service key and the functions in section 5.
--
-- Time
--   * Every "day" is a calendar day in config.tz (America/Chicago).
--   * A check-in belongs to the day on which the database receives it.
--   * Elimination is derived from the check-ins (aor_sweep), so it does not depend on
--     the moment a scheduled job happens to run.
-- =====================================================================================


-- =====================================================================================
-- 1. Tables
-- =====================================================================================

create table if not exists public.config (
  id           boolean primary key default true check (id),   -- single row
  start_date   date not null default date '2026-12-07',       -- first challenge day
  end_date     date not null default date '2026-12-31',       -- last challenge day
  tz           text not null default 'America/Chicago',
  clock_offset interval not null default interval '0'         -- tests only, keep at 0
);

insert into public.config default values on conflict (id) do nothing;

-- A cap on sign-ups, so a stranger who finds the page cannot flood the email quota.
alter table public.config add column if not exists max_participants integer not null default 100;

-- Last day on which sign-up is open. An athlete who joins after the start owes every day
-- from the day they join (participants.first_day), not the days before it.
alter table public.config
  add column if not exists signup_deadline date not null default date '2026-12-08';

-- SHA-256 (hex) of the key the scheduled email tasks present. Null means no key works.
alter table public.config add column if not exists mailer_key_hash text;

create table if not exists public.participants (
  id            uuid primary key default gen_random_uuid(),
  email         text not null unique,                         -- stored lower case
  display_name  text not null,
  token         text not null unique
                default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  eliminated_on date,                                         -- first missed day, else null
  created_at    timestamptz not null default now()
);

-- One row per change. The commitment that applies on a day is the row with the latest
-- effective_date on or before that day. A null activity means "not chosen".
create table if not exists public.commitments (
  participant_id uuid not null references public.participants (id) on delete cascade,
  effective_date date not null,
  miles          numeric(3, 1),
  pushups        integer,
  situps         integer,
  created_at     timestamptz not null default now(),
  primary key (participant_id, effective_date)
);

create table if not exists public.checkins (
  participant_id uuid not null references public.participants (id) on delete cascade,
  day            date not null,                               -- Central Time calendar day
  logged_at      timestamptz not null default now(),
  photo_path     text,                                        -- path inside the photos bucket
  primary key (participant_id, day)
);

create table if not exists public.daily_content (
  day        date primary key,
  subject    text not null,
  headline   text not null,
  body       text not null,                                   -- short lines, one per line
  gif_url    text,
  gif_id     text,
  gif_query  text,
  source     text not null default 'claude',                  -- 'prewritten', 'claude' or 'fallback'
  created_at timestamptz not null default now()
);

-- One row per email actually sent, so a job that runs twice never sends twice.
create table if not exists public.email_log (
  participant_id uuid not null references public.participants (id) on delete cascade,
  day            date not null,
  kind           text not null
                 check (kind in ('welcome', 'morning', 'last_call', 'eliminated', 'finisher')),
  sent_at        timestamptz not null default now(),
  provider_id    text,
  primary key (participant_id, day, kind)
);

create index if not exists checkins_day_idx on public.checkins (day);

-- First day the athlete has to log (the start date, or the day they joined if later).
alter table public.participants add column if not exists first_day date;

-- Optional 6-digit code for logging in with email + code. Only a salted hash is stored.
alter table public.participants add column if not exists pin_hash text;

-- Failed log-in attempts, so a code cannot be guessed by trying all million of them.
create table if not exists public.login_attempts (
  email        text not null,
  attempted_at timestamptz not null default now()
);

create index if not exists login_attempts_email_idx
  on public.login_attempts (email, attempted_at);


-- =====================================================================================
-- 2. Row level security: no direct table access for the public key
-- =====================================================================================

alter table public.config        enable row level security;
alter table public.participants  enable row level security;
alter table public.commitments   enable row level security;
alter table public.checkins      enable row level security;
alter table public.daily_content enable row level security;
alter table public.email_log     enable row level security;
alter table public.login_attempts enable row level security;

revoke all on public.config, public.participants, public.commitments, public.checkins,
              public.daily_content, public.email_log, public.login_attempts
  from anon, authenticated;

grant all on public.config, public.participants, public.commitments, public.checkins,
             public.daily_content, public.email_log, public.login_attempts
  to service_role;

-- Explicit, so the file does not depend on a project's default grants.
grant usage on schema public to anon, authenticated, service_role;


-- =====================================================================================
-- 3. Internal helpers (not callable with the public key)
-- =====================================================================================

create or replace function public.aor_now()
returns timestamptz
language sql stable security definer set search_path = public
as $$
  select now() + clock_offset from config
$$;

create or replace function public.aor_today()
returns date
language sql stable security definer set search_path = public
as $$
  select (aor_now() at time zone tz)::date from config
$$;

-- 'before', 'during' or 'after' the challenge.
create or replace function public.aor_phase()
returns text
language sql stable security definer set search_path = public
as $$
  select case
    when aor_today() < start_date then 'before'
    when aor_today() > end_date then 'after'
    else 'during'
  end
  from config
$$;

-- Seconds until midnight Central Time.
create or replace function public.aor_seconds_left()
returns integer
language sql stable security definer set search_path = public
as $$
  select floor(extract(epoch from
    ((aor_today() + 1)::timestamp at time zone tz) - aor_now()))::integer
  from config
$$;

-- Raises unless the three targets form a valid commitment.
--   miles:   1 to 10 in steps of 0.5      pushups: 20 to 500 in steps of 10
--   situps:  50 to 500 in steps of 10     at least one must be chosen
create or replace function public.aor_validate_commitment(
  p_miles numeric, p_pushups integer, p_situps integer
)
returns void
language plpgsql immutable
as $$
begin
  if p_miles is null and p_pushups is null and p_situps is null then
    raise exception 'no_activity';
  end if;

  if p_miles is not null
     and (p_miles < 1 or p_miles > 10 or p_miles * 2 <> floor(p_miles * 2)) then
    raise exception 'bad_miles';
  end if;

  if p_pushups is not null and (p_pushups < 20 or p_pushups > 500 or p_pushups % 10 <> 0) then
    raise exception 'bad_pushups';
  end if;

  if p_situps is not null and (p_situps < 50 or p_situps > 500 or p_situps % 10 <> 0) then
    raise exception 'bad_situps';
  end if;
end
$$;

-- Raises unless the code is exactly six digits.
create or replace function public.aor_validate_pin(p_pin text)
returns void
language plpgsql immutable
as $$
begin
  if p_pin is null or p_pin !~ '^[0-9]{6}$' then
    raise exception 'bad_pin';
  end if;
end
$$;

-- Salted hash of a log-in code (the salt is the athlete's id).
create or replace function public.aor_pin_hash(p_id uuid, p_pin text)
returns text
language sql immutable
as $$
  select encode(sha256(convert_to(p_id::text || ':' || p_pin, 'UTF8')), 'hex')
$$;

-- Marks every athlete who missed a finished day as eliminated on the first day missed.
-- Days before an athlete's first day do not count. Idempotent. Returns the number of
-- athletes newly eliminated.
create or replace function public.aor_sweep()
returns integer
language plpgsql security definer set search_path = public
as $$
declare
  v_start     date;
  v_last_done date;      -- last challenge day that is completely over
  v_count     integer;
begin
  select start_date, least(aor_today() - 1, end_date) into v_start, v_last_done from config;

  if v_last_done < v_start then
    return 0;
  end if;

  update participants p
  set eliminated_on = m.first_missed
  from (
    select q.id, min(d.day::date) as first_missed
    from participants q
    cross join generate_series(v_start::timestamp, v_last_done::timestamp, interval '1 day')
      as d (day)
    left join checkins c on c.participant_id = q.id and c.day = d.day::date
    where q.eliminated_on is null and c.participant_id is null
      and d.day::date >= coalesce(q.first_day, v_start)
    group by q.id
  ) m
  where p.id = m.id;

  get diagnostics v_count = row_count;
  return v_count;
end
$$;

-- Everything the check-in page needs to know about one athlete.
create or replace function public.aor_participant_state(p_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg     config;
  v_p       participants;
  v_today   date := aor_today();
  v_phase   text := aor_phase();
  v_ref     date;            -- challenge day whose commitment is shown
  v_cur     commitments;
  v_next    commitments;
  v_checkin checkins;
  v_days    jsonb;
begin
  select * into v_cfg from config;
  select * into v_p from participants where id = p_id;

  v_ref := least(greatest(v_today, v_cfg.start_date), v_cfg.end_date);

  select * into v_cur from commitments
  where participant_id = p_id and effective_date <= v_ref
  order by effective_date desc limit 1;

  select * into v_next from commitments
  where participant_id = p_id and effective_date > v_ref
  order by effective_date limit 1;

  select * into v_checkin from checkins where participant_id = p_id and day = v_today;

  select coalesce(jsonb_agg(day - v_cfg.start_date + 1 order by day), '[]'::jsonb)
  into v_days from checkins where participant_id = p_id;

  return jsonb_build_object(
    'name', v_p.display_name,
    'status', case
      when v_p.eliminated_on is not null then 'eliminated'
      when v_phase = 'after' then 'finisher'
      else 'active'
    end,
    'eliminated_on', v_p.eliminated_on,
    'eliminated_day', v_p.eliminated_on - v_cfg.start_date + 1,
    'phase', v_phase,
    'today', v_today,
    'day_number', v_today - v_cfg.start_date + 1,
    'total_days', v_cfg.end_date - v_cfg.start_date + 1,
    'start_date', v_cfg.start_date,
    'end_date', v_cfg.end_date,
    'seconds_left', aor_seconds_left(),
    'commitment', jsonb_build_object(
      'miles', v_cur.miles, 'pushups', v_cur.pushups, 'situps', v_cur.situps),
    'next_commitment', case when v_next.participant_id is null then null else
      jsonb_build_object(
        'miles', v_next.miles, 'pushups', v_next.pushups, 'situps', v_next.situps,
        'effective_date', v_next.effective_date)
    end,
    'checked_in_today', v_checkin.participant_id is not null,
    'photo_path', v_checkin.photo_path,
    'streak', jsonb_array_length(v_days),
    'days_done', v_days,
    'has_pin', v_p.pin_hash is not null,
    'first_day_number', coalesce(v_p.first_day, v_cfg.start_date) - v_cfg.start_date + 1,
    'remaining', (select count(*) from participants where eliminated_on is null),
    'total', (select count(*) from participants)
  );
end
$$;


-- =====================================================================================
-- 4. Public API: the only database calls the website makes
--    Errors are raised with a short code as the message (for example 'email_taken'),
--    which the pages translate into a sentence.
-- =====================================================================================

-- Sign up. Returns the personal token and the athlete's state. p_pin is the optional
-- 6-digit code for logging in later with email + code.
drop function if exists public.sign_up(text, text, numeric, integer, integer);

create or replace function public.sign_up(
  p_email   text,
  p_name    text,
  p_miles   numeric default null,
  p_pushups integer default null,
  p_situps  integer default null,
  p_pin     text default null
)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg   config;
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_name  text := btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  v_p     participants;
begin
  select * into v_cfg from config;

  if aor_today() > v_cfg.signup_deadline then
    raise exception 'signup_closed';
  end if;

  if (select count(*) from participants) >= v_cfg.max_participants then
    raise exception 'signup_full';
  end if;

  if length(v_email) > 254 or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'bad_email';
  end if;

  if length(v_name) < 1 or length(v_name) > 30 or v_name ~ '[[:cntrl:]<>]' then
    raise exception 'bad_name';
  end if;

  perform aor_validate_commitment(p_miles, p_pushups, p_situps);

  if p_pin is not null then
    perform aor_validate_pin(p_pin);
  end if;

  begin
    insert into participants (email, display_name, first_day)
    values (v_email, v_name, greatest(aor_today(), v_cfg.start_date))
    returning * into v_p;
  exception when unique_violation then
    raise exception 'email_taken';
  end;

  if p_pin is not null then
    update participants set pin_hash = aor_pin_hash(v_p.id, p_pin) where id = v_p.id;
  end if;

  insert into commitments (participant_id, effective_date, miles, pushups, situps)
  values (v_p.id, v_cfg.start_date, p_miles, p_pushups, p_situps);

  return jsonb_build_object('token', v_p.token) || aor_participant_state(v_p.id);
end
$$;

-- State of the athlete who owns this token.
create or replace function public.get_me(p_token text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_id uuid;
begin
  select id into v_id from participants where token = p_token;

  if v_id is null then
    raise exception 'unknown_token';
  end if;

  perform aor_sweep();
  return aor_participant_state(v_id);
end
$$;

-- Log today. Calling it again is harmless; a photo can be added or replaced later the
-- same day. p_photo_path is '<today>/<uuid>.jpg' inside the photos bucket, or null.
create or replace function public.check_in(p_token text, p_photo_path text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_p     participants;
  v_today date := aor_today();
  v_phase text := aor_phase();
begin
  perform aor_sweep();
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  if v_p.eliminated_on is not null then
    raise exception 'eliminated';
  end if;

  if v_phase = 'before' then
    raise exception 'not_started';
  end if;

  if v_phase = 'after' then
    raise exception 'challenge_over';
  end if;

  if p_photo_path is not null and p_photo_path !~
     ('^' || v_today::text || '/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.jpg$')
  then
    raise exception 'bad_photo';
  end if;

  insert into checkins (participant_id, day, logged_at, photo_path)
  values (v_p.id, v_today, aor_now(), p_photo_path)
  on conflict (participant_id, day) do update
    set photo_path = coalesce(excluded.photo_path, checkins.photo_path);

  return aor_participant_state(v_p.id);
end
$$;

-- Change the commitment. It applies from tomorrow (or from day 1 if the challenge has
-- not started), so today is always judged on the commitment it started with.
create or replace function public.change_commitment(
  p_token   text,
  p_miles   numeric default null,
  p_pushups integer default null,
  p_situps  integer default null
)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg       config;
  v_p         participants;
  v_today     date := aor_today();
  v_effective date;
begin
  perform aor_sweep();
  select * into v_cfg from config;
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  if v_p.eliminated_on is not null then
    raise exception 'eliminated';
  end if;

  v_effective := greatest(v_today + 1, v_cfg.start_date);

  if v_effective > v_cfg.end_date then
    raise exception 'challenge_over';
  end if;

  perform aor_validate_commitment(p_miles, p_pushups, p_situps);

  insert into commitments (participant_id, effective_date, miles, pushups, situps)
  values (v_p.id, v_effective, p_miles, p_pushups, p_situps)
  on conflict (participant_id, effective_date) do update
    set miles = excluded.miles, pushups = excluded.pushups, situps = excluded.situps,
        created_at = now();

  return aor_participant_state(v_p.id);
end
$$;

-- Set or change the 6-digit log-in code of the athlete who owns this token.
create or replace function public.set_pin(p_token text, p_pin text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_id uuid;
begin
  select id into v_id from participants where token = p_token;

  if v_id is null then
    raise exception 'unknown_token';
  end if;

  perform aor_validate_pin(p_pin);
  update participants set pin_hash = aor_pin_hash(v_id, p_pin) where id = v_id;

  return aor_participant_state(v_id);
end
$$;

-- Log in with email + 6-digit code. Returns {"ok": true, "token": ..., <state>} or
-- {"ok": false, "error": 'bad_login' | 'locked'}. Five wrong codes for one email lock it
-- for 15 minutes. Failures are returned, not raised, so that the attempt stays recorded.
create or replace function public.log_in(p_email text, p_pin text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_email    text := lower(btrim(coalesce(p_email, '')));
  v_p        participants;
  v_failures integer;
begin
  delete from login_attempts where attempted_at < now() - interval '1 day';

  select count(*) into v_failures from login_attempts
  where email = v_email and attempted_at > now() - interval '15 minutes';

  if v_failures >= 5 then
    return jsonb_build_object('ok', false, 'error', 'locked');
  end if;

  select * into v_p from participants where email = v_email;

  if v_p.id is null or v_p.pin_hash is null or p_pin is null
     or v_p.pin_hash <> aor_pin_hash(v_p.id, p_pin) then
    insert into login_attempts (email) values (left(v_email, 254));
    return jsonb_build_object('ok', false, 'error',
      case when v_failures >= 4 then 'locked' else 'bad_login' end);
  end if;

  delete from login_attempts where email = v_email;
  perform aor_sweep();

  return jsonb_build_object('ok', true, 'token', v_p.token) || aor_participant_state(v_p.id);
end
$$;

-- Public standings: names, targets, streaks, photos. No emails, no tokens.
create or replace function public.leaderboard()
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg      config;
  v_today    date;
  v_phase    text;
  v_ref      date;
  v_done     integer;      -- number of challenge days completely over
  v_standing jsonb;
  v_out      jsonb;
  v_photos   jsonb;
  v_curve    jsonb;
begin
  perform aor_sweep();
  select * into v_cfg from config;

  v_today := aor_today();
  v_phase := aor_phase();
  v_ref := least(greatest(v_today, v_cfg.start_date), v_cfg.end_date);
  v_done := greatest(least(v_today - 1, v_cfg.end_date) - v_cfg.start_date + 1, 0);

  select coalesce(jsonb_agg(to_jsonb(s) order by s.logged_today desc, lower(s.name)), '[]')
  into v_standing
  from (
    select p.display_name as name, c.miles, c.pushups, c.situps,
           (select count(*) from checkins k where k.participant_id = p.id) as streak,
           t.participant_id is not null as logged_today,
           t.photo_path
    from participants p
    left join lateral (
      select m.miles, m.pushups, m.situps from commitments m
      where m.participant_id = p.id and m.effective_date <= v_ref
      order by m.effective_date desc limit 1
    ) c on true
    left join checkins t on t.participant_id = p.id and t.day = v_today
    where p.eliminated_on is null
  ) s;

  select coalesce(jsonb_agg(to_jsonb(o) order by o.eliminated_on desc, lower(o.name)), '[]')
  into v_out
  from (
    select p.display_name as name, p.eliminated_on,
           p.eliminated_on - v_cfg.start_date + 1 as day_number,
           (select count(*) from checkins k where k.participant_id = p.id) as streak
    from participants p
    where p.eliminated_on is not null
  ) o;

  select coalesce(jsonb_agg(to_jsonb(f) order by f.day desc, f.logged_at desc), '[]')
  into v_photos
  from (
    select p.display_name as name, k.day, k.day - v_cfg.start_date + 1 as day_number,
           k.photo_path, k.logged_at
    from checkins k
    join participants p on p.id = k.participant_id
    where k.photo_path is not null
    order by k.day desc, k.logged_at desc
    limit 400
  ) f;

  -- Athletes still standing after each finished day (day 0 = everyone who signed up).
  select jsonb_agg(jsonb_build_object(
    'day_number', n,
    'remaining', (
      select count(*) from participants p
      where p.eliminated_on is null or p.eliminated_on > v_cfg.start_date + n - 1)
  ) order by n)
  into v_curve
  from generate_series(0, v_done) as n;

  return jsonb_build_object(
    'phase', v_phase,
    'today', v_today,
    'day_number', v_today - v_cfg.start_date + 1,
    'total_days', v_cfg.end_date - v_cfg.start_date + 1,
    'start_date', v_cfg.start_date,
    'end_date', v_cfg.end_date,
    'seconds_left', aor_seconds_left(),
    'signup_open', v_today <= v_cfg.signup_deadline,
    'signup_deadline', v_cfg.signup_deadline,
    'remaining', jsonb_array_length(v_standing),
    'total', jsonb_array_length(v_standing) + jsonb_array_length(v_out),
    'standing', v_standing,
    'out', v_out,
    'photos', v_photos,
    'curve', v_curve
  );
end
$$;


-- =====================================================================================
-- 5. Job API: service key only (scheduled email jobs)
-- =====================================================================================

-- Runs the elimination sweep, then returns every athlete with what the jobs need:
-- email, token, today's commitment, whether today is logged, and which emails were sent.
create or replace function public.job_roster()
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg         config;
  v_today       date;
  v_ref         date;
  v_swept       integer;
  v_people      jsonb;
begin
  v_swept := aor_sweep();
  select * into v_cfg from config;

  v_today := aor_today();
  v_ref := least(greatest(v_today, v_cfg.start_date), v_cfg.end_date);

  select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at), '[]')
  into v_people
  from (
    select p.id, p.email, p.display_name as name, p.token, p.created_at,
           p.eliminated_on,
           p.eliminated_on - v_cfg.start_date + 1 as eliminated_day,
           c.miles, c.pushups, c.situps,
           exists (select 1 from checkins k where k.participant_id = p.id and k.day = v_today)
             as checked_in_today,
           (select count(*) from checkins k where k.participant_id = p.id) as streak,
           coalesce((
             select jsonb_agg(distinct e.kind) from email_log e
             where e.participant_id = p.id and (e.day = v_today or e.kind = 'welcome')
           ), '[]'::jsonb) as emails_sent
    from participants p
    left join lateral (
      select m.miles, m.pushups, m.situps from commitments m
      where m.participant_id = p.id and m.effective_date <= v_ref
      order by m.effective_date desc limit 1
    ) c on true
  ) r;

  return jsonb_build_object(
    'phase', aor_phase(),
    'today', v_today,
    'day_number', v_today - v_cfg.start_date + 1,
    'total_days', v_cfg.end_date - v_cfg.start_date + 1,
    'start_date', v_cfg.start_date,
    'end_date', v_cfg.end_date,
    'seconds_left', aor_seconds_left(),
    'newly_eliminated', v_swept,
    'remaining', (select count(*) from participants where eliminated_on is null),
    'total', (select count(*) from participants),
    'participants', v_people
  );
end
$$;

-- Records that an email was sent. Returns false if it was already recorded.
create or replace function public.job_log_email(
  p_participant_id uuid, p_kind text, p_provider_id text default null
)
returns boolean
language plpgsql security definer set search_path = public
as $$
declare
  v_count integer;
begin
  insert into email_log (participant_id, day, kind, provider_id)
  values (p_participant_id, aor_today(), p_kind, p_provider_id)
  on conflict do nothing;

  get diagnostics v_count = row_count;
  return v_count = 1;
end
$$;


-- -------------------------------------------------------------------------------------
-- Mailer API: for the scheduled email tasks, which hold a single-purpose key instead of
-- the service key. The key can read the roster and record sent emails, nothing else.
-- -------------------------------------------------------------------------------------

create or replace function public.aor_check_mailer_key(p_key text)
returns void
language plpgsql stable security definer set search_path = public
as $$
declare
  v_hash text;
begin
  select mailer_key_hash into v_hash from config;

  if v_hash is null or p_key is null or length(p_key) < 32
     or encode(sha256(convert_to(p_key, 'UTF8')), 'hex') <> v_hash then
    raise exception 'bad_key';
  end if;
end
$$;

-- The roster (see job_roster) plus today's pre-written morning content, or null.
create or replace function public.mailer_roster(p_key text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  perform aor_check_mailer_key(p_key);

  return job_roster() || jsonb_build_object(
    'content', (select to_jsonb(d) from daily_content d where d.day = aor_today()));
end
$$;

create or replace function public.mailer_log_email(
  p_key text, p_participant_id uuid, p_kind text, p_provider_id text default null
)
returns boolean
language plpgsql security definer set search_path = public
as $$
begin
  perform aor_check_mailer_key(p_key);
  return job_log_email(p_participant_id, p_kind, p_provider_id);
end
$$;


-- =====================================================================================
-- 6. Function permissions
-- =====================================================================================

revoke all on function
  public.aor_now(), public.aor_today(), public.aor_phase(), public.aor_seconds_left(),
  public.aor_validate_commitment(numeric, integer, integer), public.aor_sweep(),
  public.aor_participant_state(uuid), public.aor_validate_pin(text),
  public.aor_pin_hash(uuid, text), public.set_pin(text, text), public.log_in(text, text),
  public.sign_up(text, text, numeric, integer, integer, text), public.get_me(text),
  public.check_in(text, text), public.change_commitment(text, numeric, integer, integer),
  public.leaderboard(), public.job_roster(), public.job_log_email(uuid, text, text),
  public.aor_check_mailer_key(text), public.mailer_roster(text),
  public.mailer_log_email(text, uuid, text, text)
from public, anon, authenticated;

grant execute on function
  public.sign_up(text, text, numeric, integer, integer, text), public.get_me(text),
  public.set_pin(text, text), public.log_in(text, text),
  public.check_in(text, text), public.change_commitment(text, numeric, integer, integer),
  public.leaderboard(), public.mailer_roster(text),
  public.mailer_log_email(text, uuid, text, text)
to anon, authenticated;

grant execute on function
  public.aor_sweep(), public.job_roster(), public.job_log_email(uuid, text, text)
to service_role;


-- =====================================================================================
-- 7. Photo storage (Supabase only): public bucket, uploads allowed, JPEG up to 3 MB
-- =====================================================================================

do $$
begin
  if exists (select 1 from pg_namespace where nspname = 'storage') then
    execute $sql$
      insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
      values ('photos', 'photos', true, 3145728, array['image/jpeg'])
      on conflict (id) do update
        set public = excluded.public,
            file_size_limit = excluded.file_size_limit,
            allowed_mime_types = excluded.allowed_mime_types
    $sql$;

    execute 'drop policy if exists "aor photos upload" on storage.objects';
    execute $sql$
      create policy "aor photos upload" on storage.objects
        for insert to anon, authenticated
        with check (bucket_id = 'photos')
    $sql$;
  end if;
end
$$;

-- Ask the API layer to pick up the new functions straight away.
notify pgrst, 'reload schema';
