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
--   * Every athlete has their own day. Day D ends at local midnight (the end of calendar
--     day D) in the zone in effect for D: the latest row of the timezones table on or
--     before D, or config.tz (America/Chicago) when there is none. A day begins when the
--     previous one ends, so an athlete's current day is the first one whose end is still
--     in the future. An athlete who never leaves Central has plain Central calendar days.
--   * A check-in belongs to the athlete's day on which the database receives it.
--   * Nobody is eliminated. Two measures are kept. Days: a day completed before its end
--     counts; a missed day does not and cannot be made up (the JSON key is still
--     "points"). Score: everything logged in the progress table scores, by a
--     decathlon-style table (aor_activity_score), plus a bonus for every 5 days in a row
--     (aor_streak_bonuses), and the ranking is by score. Days,
--     misses and streaks are derived from the check-ins and the score from the progress
--     rows, so they do not depend on the moment a scheduled job runs.
--   * The leaderboard header and the sign-up deadline stay on config.tz.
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

-- Last day on which sign-up is open. An athlete who joins after the start can score
-- every day from the day they join (participants.first_day), not the days before it.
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
  eliminated_on date,                                         -- no longer used, always null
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
  day            date not null,                               -- the athlete's own day
  logged_at      timestamptz not null default now(),
  photo_path     text,                                        -- path inside the photos bucket
  primary key (participant_id, day)
);

-- An optional public note about the day, written after logging it: one line of up to 140
-- characters, shown under the photo on the leaderboard (set_note).
alter table public.checkins add column if not exists note text;
alter table public.checkins drop constraint if exists checkins_note_check;
alter table public.checkins add constraint checkins_note_check
  check (note is null or char_length(note) between 1 and 140);

-- Special days: tough days (a bonus for completing the day) and theme days (one activity
-- scores double, or a bonus for logging all three activities). The schedule is secret: it
-- is filled from a file kept out of the public repository (supabase/private/), and the
-- functions only ever reveal the rule of the day an athlete is on.
create table if not exists public.day_rules (
  day              date primary key,
  label            text not null,          -- one public line, e.g. 'Push-ups score double.'
  completion_bonus integer not null default 0 check (completion_bonus >= 0),
  double_activity  text check (double_activity in ('miles', 'pushups', 'situps')),
  all_three_bonus  integer not null default 0 check (all_three_bonus >= 0)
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

-- First day the athlete can score (the start date, or the day they joined if later).
alter table public.participants add column if not exists first_day date;

-- Until December 9, 2026 a missed day eliminated the athlete. That rule is gone: put
-- back everyone it removed. The column is kept, unused, so that nothing is dropped.
update public.participants set eliminated_on = null where eliminated_on is not null;

-- Optional 6-digit code for logging in with email + code. Only a salted hash is stored.
alter table public.participants add column if not exists pin_hash text;

-- Failed log-in attempts, so a code cannot be guessed by trying all million of them.
create table if not exists public.login_attempts (
  email        text not null,
  attempted_at timestamptz not null default now()
);

create index if not exists login_attempts_email_idx
  on public.login_attempts (email, attempted_at);

-- One row per zone change, like commitments. The zone that applies on a day is the row
-- with the latest effective_date on or before that day; an athlete with no such row is on
-- config.tz (Central). The zone chosen at sign-up is stored with effective_date
-- '-infinity', so that it covers every day. Only the five zones below are offered (the
-- same list is in aor_validate_tz); none of them changes its clocks before January.
create table if not exists public.timezones (
  participant_id uuid not null references public.participants (id) on delete cascade,
  effective_date date not null,                 -- first day that ends at midnight in tz
  tz             text not null
                 check (tz in ('America/New_York', 'America/Chicago', 'America/Denver',
                               'America/Los_Angeles', 'Europe/Rome')),
  created_at     timestamptz not null default now(),
  primary key (participant_id, effective_date)
);

-- What an athlete has done so far on one of their days: one row per athlete per day.
-- Units: miles in steps of 0.1, push-ups and sit-ups as whole numbers. Totals may exceed
-- the targets, and an activity outside that day's commitment can be logged too: all of it
-- counts towards the score (aor_day_score).
create table if not exists public.progress (
  participant_id uuid not null references public.participants (id) on delete cascade,
  day            date not null,                               -- the athlete's own day
  miles          numeric(5, 1) not null default 0 check (miles >= 0),
  pushups        integer not null default 0 check (pushups >= 0),
  situps         integer not null default 0 check (situps >= 0),
  updated_at     timestamptz not null default now(),
  primary key (participant_id, day)
);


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
alter table public.timezones     enable row level security;
alter table public.progress      enable row level security;
alter table public.day_rules     enable row level security;

revoke all on public.config, public.participants, public.commitments, public.checkins,
              public.daily_content, public.email_log, public.login_attempts,
              public.timezones, public.progress, public.day_rules
  from anon, authenticated;

grant all on public.config, public.participants, public.commitments, public.checkins,
             public.daily_content, public.email_log, public.login_attempts,
             public.timezones, public.progress, public.day_rules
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

-- Today on the Central clock (config.tz): the leaderboard header and the sign-up deadline.
create or replace function public.aor_today()
returns date
language sql stable security definer set search_path = public
as $$
  select (aor_now() at time zone tz)::date from config
$$;

-- 'before', 'during' or 'after' the challenge, on the Central clock.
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

-- Raises unless the zone is one of the five on offer (IANA names, as in the timezones
-- table): Eastern, Central, Mountain, Pacific, Italy.
create or replace function public.aor_validate_tz(p_tz text)
returns void
language plpgsql immutable
as $$
begin
  if p_tz is null or p_tz not in ('America/New_York', 'America/Chicago', 'America/Denver',
                                  'America/Los_Angeles', 'Europe/Rome') then
    raise exception 'bad_tz';
  end if;
end
$$;

-- Zone in effect for one athlete on day p_day: the latest timezones row on or before that
-- day, else config.tz.
create or replace function public.aor_zone(p_id uuid, p_day date)
returns text
language sql stable security definer set search_path = public
as $$
  select coalesce(
    (select z.tz from timezones z
     where z.participant_id = p_id and z.effective_date <= p_day
     order by z.effective_date desc limit 1),
    (select tz from config))
$$;

-- The instant at which day p_day ends for one athlete: local midnight at the end of that
-- calendar day, in the zone in effect for it.
create or replace function public.aor_day_end(p_id uuid, p_day date)
returns timestamptz
language sql stable security definer set search_path = public
as $$
  select (p_day + 1)::timestamp at time zone aor_zone(p_id, p_day)
$$;

-- The athlete's current day: the smallest day whose end is still in the future. In
-- December the five zones lie between UTC-8 and UTC+1, so it is always the UTC date or
-- one day either side of it, and the ends of consecutive days are at least 15 hours apart
-- (a switch from Pacific to Italy).
create or replace function public.aor_local_today(p_id uuid)
returns date
language sql stable security definer set search_path = public
as $$
  select min(c.day)
  from (
    select (aor_now() at time zone 'UTC')::date + n as day
    from generate_series(-1, 1) as n
  ) c
  where aor_day_end(p_id, c.day) > aor_now()
$$;

-- Seconds until the athlete's current day ends.
create or replace function public.aor_local_seconds_left(p_id uuid)
returns integer
language sql stable security definer set search_path = public
as $$
  select floor(extract(epoch from
    aor_day_end(p_id, aor_local_today(p_id)) - aor_now()))::integer
$$;

-- 'before', 'during' or 'after' the challenge, by the athlete's own current day.
create or replace function public.aor_local_phase(p_id uuid)
returns text
language sql stable security definer set search_path = public
as $$
  select case
    when aor_local_today(p_id) < start_date then 'before'
    when aor_local_today(p_id) > end_date then 'after'
    else 'during'
  end
  from config
$$;

-- Progress as the pages and the email scripts read it: null for an activity that is not
-- in the day's commitment (null target), 0 for a chosen one with nothing logged.
create or replace function public.aor_progress_json(
  p_target_miles numeric, p_target_pushups integer, p_target_situps integer,
  p_miles numeric, p_pushups integer, p_situps integer
)
returns jsonb
language sql immutable
as $$
  select jsonb_build_object(
    'miles', case when p_target_miles is not null then coalesce(p_miles, 0) end,
    'pushups', case when p_target_pushups is not null then coalesce(p_pushups, 0) end,
    'situps', case when p_target_situps is not null then coalesce(p_situps, 0) end)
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

-- Days: one point for every day the athlete has completed. The site calls this "days".
create or replace function public.aor_points(p_id uuid)
returns integer
language sql stable security definer set search_path = public
as $$
  select count(*)::integer from checkins where participant_id = p_id
$$;

-- Score of one activity for one day's work, built like a decathlon table. Each benchmark
-- is about 15 minutes of work for an average person and is worth 100; the score grows
-- with the work to the power 0.75, so 5 times the benchmark is worth 334:
--   score = round(100 * (amount / benchmark) ^ 0.75)
--   benchmarks: 1 mile (run or walk), 75 push-ups, 200 sit-ups
-- p_activity is 'miles', 'pushups' or 'situps'; anything else, or no work, scores 0.
create or replace function public.aor_activity_score(p_activity text, p_amount numeric)
returns integer
language sql immutable
as $$
  select round(100 * power(greatest(coalesce(p_amount, 0), 0) / case p_activity
    when 'miles' then 1.0
    when 'pushups' then 75.0
    when 'situps' then 200.0
  end, 0.75))::integer
$$;

-- Streak bonus for the n-th day of a run of consecutive completed days: 50, 75, 100, 125
-- and 150 points on days 5, 10, 15, 20 and 25 of the run, 0 on any other day. Every run
-- pays again: a run of 5, a missed day and another run of 5 earn 50 twice.
create or replace function public.aor_milestone_bonus(p_run_day integer)
returns integer
language sql immutable
as $$
  select case p_run_day
    when 5 then 50 when 10 then 75 when 15 then 100 when 20 then 125 when 25 then 150
    else 0
  end
$$;

-- The streak bonuses of one athlete: one row per completed challenge day that is a
-- milestone of its run, with the bonus earned on that day.
create or replace function public.aor_streak_bonuses(p_id uuid)
returns table (day date, bonus integer)
language sql stable security definer set search_path = public
as $$
  with done as (
    select k.day, k.day - (row_number() over (order by k.day))::integer as run
    from checkins k cross join config f
    where k.participant_id = p_id and k.day between f.start_date and f.end_date
  ), runs as (
    select d.day, (row_number() over (partition by d.run order by d.day))::integer as run_day
    from done d
  )
  select r.day, aor_milestone_bonus(r.run_day)
  from runs r
  where aor_milestone_bonus(r.run_day) > 0
  order by r.day
$$;

-- Score of one day's work: the three activity scores added up.
create or replace function public.aor_day_score(
  p_miles numeric, p_pushups integer, p_situps integer
)
returns integer
language sql immutable
as $$
  select aor_activity_score('miles', p_miles)
       + aor_activity_score('pushups', p_pushups)
       + aor_activity_score('situps', p_situps)
$$;

-- The special rule of one day, as JSON for the pages and the emails, or null.
create or replace function public.aor_rule_json(p_day date)
returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'label', r.label, 'completion_bonus', r.completion_bonus,
    'double_activity', r.double_activity, 'all_three_bonus', r.all_three_bonus)
  from day_rules r where r.day = p_day
$$;

-- Score of one activity on a given day: doubled when the day's theme doubles it.
create or replace function public.aor_rule_activity_score(
  p_day date, p_activity text, p_amount numeric
)
returns integer
language sql stable security definer set search_path = public
as $$
  select aor_activity_score(p_activity, p_amount) * case when exists (
    select 1 from day_rules r where r.day = p_day and r.double_activity = p_activity
  ) then 2 else 1 end
$$;

-- Score of one day's work on a given day, with the day's theme applied.
create or replace function public.aor_rule_work(
  p_day date, p_miles numeric, p_pushups integer, p_situps integer
)
returns integer
language sql stable security definer set search_path = public
as $$
  select aor_rule_activity_score(p_day, 'miles', p_miles)
       + aor_rule_activity_score(p_day, 'pushups', p_pushups)
       + aor_rule_activity_score(p_day, 'situps', p_situps)
$$;

-- Every challenge day of one athlete with work or a bonus: the work points (theme
-- applied) and the bonus points in three parts: the streak bonus, the completion bonus of
-- a tough day (completed days only) and the all-three bonus of a theme day (at least 1
-- mile, 25 push-ups and 50 sit-ups logged that day).
create or replace function public.aor_daily_parts(p_id uuid)
returns table (day date, work integer, streak integer, tough_day integer, theme integer)
language sql stable security definer set search_path = public
as $$
  select d.day,
         coalesce(aor_rule_work(d.day, g.miles, g.pushups, g.situps), 0),
         coalesce(s.bonus, 0)::integer,
         (case when k.day is not null then coalesce(r.completion_bonus, 0) else 0 end)::integer,
         (case when coalesce(r.all_three_bonus, 0) > 0 and g.miles >= 1
                    and g.pushups >= 25 and g.situps >= 50
               then r.all_three_bonus else 0 end)::integer
  from (
    select x.day from progress x where x.participant_id = p_id
    union
    select y.day from checkins y where y.participant_id = p_id
  ) d
  cross join config f
  left join progress g on g.participant_id = p_id and g.day = d.day
  left join checkins k on k.participant_id = p_id and k.day = d.day
  left join aor_streak_bonuses(p_id) s on s.day = d.day
  left join day_rules r on r.day = d.day
  where d.day between f.start_date and f.end_date
  order by d.day
$$;

-- Every challenge day of one athlete with work or a bonus: the work points (theme
-- applied) and the bonus points, the three parts of aor_daily_parts added up.
create or replace function public.aor_daily(p_id uuid)
returns table (day date, work integer, bonus integer)
language sql stable security definer set search_path = public
as $$
  select a.day, a.work, a.streak + a.tough_day + a.theme
  from aor_daily_parts(p_id) a
  order by a.day
$$;

-- Score of the athlete: work and bonuses of every challenge day added up. Work on a day
-- that was not completed counts too.
create or replace function public.aor_score(p_id uuid)
returns integer
language sql stable security definer set search_path = public
as $$
  select coalesce(sum(a.work + a.bonus), 0)::integer from aor_daily(p_id) a
$$;

-- Bonus points earned by the athlete on one day (streak, tough day, theme), or 0.
create or replace function public.aor_bonus_on(p_id uuid, p_day date)
returns integer
language sql stable security definer set search_path = public
as $$
  select coalesce((select a.bonus from aor_daily(p_id) a where a.day = p_day), 0)
$$;

-- What the bonus of one day is made of: {"streak": s, "tough_day": t, "theme": h}, all
-- integers (0 when not earned), adding up to aor_bonus_on.
create or replace function public.aor_bonus_parts(p_id uuid, p_day date)
returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'streak', coalesce(max(a.streak), 0), 'tough_day', coalesce(max(a.tough_day), 0),
    'theme', coalesce(max(a.theme), 0))
  from aor_daily_parts(p_id) a where a.day = p_day
$$;

-- The next streak bonus the athlete can earn: {"days": n, "amount": a}, where n is the
-- number of days still to complete, today included when it is not logged yet. Null when
-- the next milestone falls after the last day.
create or replace function public.aor_next_bonus(p_id uuid)
returns jsonb
language sql stable security definer set search_path = public
as $$
  select case when t.today + m.days - case when t.logged then 0 else 1 end <= f.end_date
    then jsonb_build_object('days', m.days, 'amount', aor_milestone_bonus(m.run_day)) end
  from config f
  cross join lateral (
    select aor_local_today(p_id) as today,
           exists (select 1 from checkins k
                   where k.participant_id = p_id and k.day = aor_local_today(p_id)) as logged,
           aor_streak(p_id) as streak
  ) t
  cross join lateral (
    select ms.run_day, ms.run_day - t.streak as days
    from (values (5), (10), (15), (20), (25)) as ms (run_day)
    where ms.run_day > t.streak
    order by ms.run_day limit 1
  ) m
  where t.today >= f.start_date
$$;

-- Place of the athlete by score. 1 is the highest score; athletes level on score share a
-- place, and the next place is skipped (1, 1, 3).
create or replace function public.aor_rank(p_id uuid)
returns integer
language sql stable security definer set search_path = public
as $$
  select 1 + count(*)::integer
  from participants q
  where aor_score(q.id) > aor_score(p_id)
$$;

-- Missed days of the athlete: every day from their first day up to their own last finished
-- day (never past the last challenge day) that has no check-in. Today is never among them,
-- and neither are the days before the athlete's first day.
create or replace function public.aor_missed_days(p_id uuid)
returns setof date
language sql stable security definer set search_path = public
as $$
  select d.day::date
  from participants q
  cross join config f
  cross join lateral generate_series(
    greatest(coalesce(q.first_day, f.start_date), f.start_date)::timestamp,
    least(aor_local_today(q.id) - 1, f.end_date)::timestamp,
    interval '1 day') as d (day)
  where q.id = p_id
    and not exists (
      select 1 from checkins c where c.participant_id = q.id and c.day = d.day::date)
  order by 1
$$;

-- Current streak of the athlete: the run of consecutive completed days that ends today if
-- today is logged, otherwise yesterday (and never past the last challenge day).
create or replace function public.aor_streak(p_id uuid)
returns integer
language sql stable security definer set search_path = public
as $$
  select greatest(l.last_day - coalesce((
           -- latest day up to last_day without a check-in
           select max(d.day::date)
           from generate_series(
             f.start_date::timestamp, l.last_day::timestamp, interval '1 day') as d (day)
           where not exists (
             select 1 from checkins c where c.participant_id = p_id and c.day = d.day::date)
         ), f.start_date - 1), 0)
  from config f
  cross join lateral (select aor_local_today(p_id) as today) t
  cross join lateral (
    select least(f.end_date, case
      when exists (select 1 from checkins c where c.participant_id = p_id and c.day = t.today)
      then t.today else t.today - 1
    end) as last_day
  ) l
$$;

-- Everything the check-in page needs to know about one athlete. The day, the phase, the
-- time left, the check-in and the progress are on the athlete's own clock.
create or replace function public.aor_participant_state(p_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg     config;
  v_p       participants;
  v_today   date := aor_local_today(p_id);
  v_phase   text := aor_local_phase(p_id);
  v_ref     date;            -- challenge day whose commitment is shown
  v_cur     commitments;
  v_next    commitments;
  v_next_tz timezones;       -- pending zone switch, if any
  v_checkin checkins;
  v_done    progress;
  v_days    jsonb;
  v_missed  jsonb;
  v_first   date;            -- first day the athlete can score
begin
  select * into v_cfg from config;
  select * into v_p from participants where id = p_id;

  v_first := greatest(coalesce(v_p.first_day, v_cfg.start_date), v_cfg.start_date);

  v_ref := least(greatest(v_today, v_cfg.start_date), v_cfg.end_date);

  select * into v_cur from commitments
  where participant_id = p_id and effective_date <= v_ref
  order by effective_date desc limit 1;

  select * into v_next from commitments
  where participant_id = p_id and effective_date > v_ref
  order by effective_date limit 1;

  select * into v_next_tz from timezones
  where participant_id = p_id and effective_date > v_today
  order by effective_date limit 1;

  select * into v_checkin from checkins where participant_id = p_id and day = v_today;
  select * into v_done from progress where participant_id = p_id and day = v_today;

  select coalesce(jsonb_agg(day - v_cfg.start_date + 1 order by day), '[]'::jsonb)
  into v_days from checkins where participant_id = p_id;

  select coalesce(jsonb_agg(m - v_cfg.start_date + 1 order by m), '[]'::jsonb)
  into v_missed from aor_missed_days(p_id) as m;

  return jsonb_build_object(
    'name', v_p.display_name,
    'status', case when v_phase = 'after' then 'finished' else 'active' end,
    'phase', v_phase,
    'today', v_today,
    'day_number', v_today - v_cfg.start_date + 1,
    'total_days', v_cfg.end_date - v_cfg.start_date + 1,
    'start_date', v_cfg.start_date,
    'end_date', v_cfg.end_date,
    'seconds_left', aor_local_seconds_left(p_id),
    'tz', aor_zone(p_id, v_today),
    'next_tz', case when v_next_tz.participant_id is null then null else
      jsonb_build_object('tz', v_next_tz.tz, 'effective_date', v_next_tz.effective_date)
    end,
    'commitment', jsonb_build_object(
      'miles', v_cur.miles, 'pushups', v_cur.pushups, 'situps', v_cur.situps),
    'next_commitment', case when v_next.participant_id is null then null else
      jsonb_build_object(
        'miles', v_next.miles, 'pushups', v_next.pushups, 'situps', v_next.situps,
        'effective_date', v_next.effective_date)
    end,
    'progress', aor_progress_json(
      v_cur.miles, v_cur.pushups, v_cur.situps, v_done.miles, v_done.pushups, v_done.situps),
    'work_today', jsonb_build_object(
      'miles', coalesce(v_done.miles, 0), 'pushups', coalesce(v_done.pushups, 0),
      'situps', coalesce(v_done.situps, 0)),
    'score', aor_score(p_id),
    'score_today', aor_rule_work(v_today, v_done.miles, v_done.pushups, v_done.situps)
      + aor_bonus_on(p_id, v_today),
    'bonus_today', aor_bonus_on(p_id, v_today),
    'bonus_today_parts', aor_bonus_parts(p_id, v_today),
    'bonus', (select coalesce(sum(a.bonus), 0) from aor_daily(p_id) a)::integer,
    'next_bonus', aor_next_bonus(p_id),
    'today_rule', case when v_phase = 'during' then aor_rule_json(v_today) end,
    'score_by_activity', jsonb_build_object(
      'miles', aor_rule_activity_score(v_today, 'miles', v_done.miles),
      'pushups', aor_rule_activity_score(v_today, 'pushups', v_done.pushups),
      'situps', aor_rule_activity_score(v_today, 'situps', v_done.situps)),
    'checked_in_today', v_checkin.participant_id is not null,
    'photo_path', v_checkin.photo_path,
    'note', v_checkin.note,
    'points', jsonb_array_length(v_days),
    'streak', aor_streak(p_id),
    'rank', aor_rank(p_id),
    'days_done', v_days,
    'days_missed', v_missed,
    'has_pin', v_p.pin_hash is not null,
    'first_day_number', v_first - v_cfg.start_date + 1,
    'possible_days', v_cfg.end_date - v_first + 1,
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
-- 6-digit code for logging in later with email + code. p_tz is the athlete's zone (one of
-- the five in aor_validate_tz); null means Central. The athlete can score from their
-- own calendar day of joining; the sign-up deadline itself is a Central day.
drop function if exists public.sign_up(text, text, numeric, integer, integer);
drop function if exists public.sign_up(text, text, numeric, integer, integer, text);

create or replace function public.sign_up(
  p_email   text,
  p_name    text,
  p_miles   numeric default null,
  p_pushups integer default null,
  p_situps  integer default null,
  p_pin     text default null,
  p_tz      text default null
)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg   config;
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_name  text := btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  v_tz    text;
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

  v_tz := coalesce(p_tz, v_cfg.tz);
  perform aor_validate_tz(v_tz);

  begin
    insert into participants (email, display_name, first_day)
    values (v_email, v_name,
            greatest((aor_now() at time zone v_tz)::date, v_cfg.start_date))
    returning * into v_p;
  exception when unique_violation then
    raise exception 'email_taken';
  end;

  if p_pin is not null then
    update participants set pin_hash = aor_pin_hash(v_p.id, p_pin) where id = v_p.id;
  end if;

  -- An athlete with no timezones row is on config.tz, so Central needs none.
  if v_tz <> v_cfg.tz then
    insert into timezones (participant_id, effective_date, tz)
    values (v_p.id, '-infinity', v_tz);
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

  return aor_participant_state(v_id);
end
$$;

-- Log today (the athlete's own current day) in one tap: "I did it". Calling it again is
-- harmless; a photo can be added or replaced later the same day. p_photo_path is
-- '<today>/<uuid>.jpg' inside the photos bucket, or null. Today's progress of every chosen
-- activity is raised to at least its target. Returns the state plus completed_now, which
-- is true when this very call logged the day.
create or replace function public.check_in(p_token text, p_photo_path text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_p        participants;
  v_today    date;
  v_phase    text;
  v_cur      commitments;
  v_inserted integer;
begin
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  v_today := aor_local_today(v_p.id);
  v_phase := aor_local_phase(v_p.id);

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
  on conflict (participant_id, day) do nothing;

  get diagnostics v_inserted = row_count;

  if v_inserted = 0 and p_photo_path is not null then
    update checkins set photo_path = p_photo_path
    where participant_id = v_p.id and day = v_today;
  end if;

  select * into v_cur from commitments
  where participant_id = v_p.id and effective_date <= v_today
  order by effective_date desc limit 1;

  insert into progress (participant_id, day, miles, pushups, situps)
  values (v_p.id, v_today,
          coalesce(v_cur.miles, 0), coalesce(v_cur.pushups, 0), coalesce(v_cur.situps, 0))
  on conflict (participant_id, day) do update
    set miles = greatest(progress.miles, excluded.miles),
        pushups = greatest(progress.pushups, excluded.pushups),
        situps = greatest(progress.situps, excluded.situps),
        updated_at = now();

  return aor_participant_state(v_p.id) || jsonb_build_object('completed_now', v_inserted = 1);
end
$$;

-- Add to today's progress of one activity (the athlete's own current day). p_activity is
-- 'miles', 'pushups' or 'situps'; it does not have to be in today's commitment, and work
-- beyond a target is welcome: all of it counts towards the score. p_amount is added to
-- the day's total; a negative amount is a correction, and the total never goes below 0.
--   miles:   steps of 0.1, a day's total up to 30
--   reps:    whole numbers, a day's total up to 2000
-- As soon as every chosen activity has reached its target the day is logged, and it stays
-- logged if a later correction lowers a total. Returns the state plus completed_now, which
-- is true when this very call logged the day.
create or replace function public.log_progress(p_token text, p_activity text, p_amount numeric)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_p         participants;
  v_today     date;
  v_phase     text;
  v_cur       commitments;
  v_done      progress;
  v_scale     integer;       -- smallest step is 1 / v_scale
  v_max_step  integer;       -- largest single amount, in miles or reps
  v_max_total integer;       -- largest total for one day
  v_total     numeric;
  v_inserted  integer := 0;
begin
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  v_today := aor_local_today(v_p.id);
  v_phase := aor_local_phase(v_p.id);

  if v_phase = 'before' then
    raise exception 'not_started';
  end if;

  if v_phase = 'after' then
    raise exception 'challenge_over';
  end if;

  select * into v_cur from commitments
  where participant_id = v_p.id and effective_date <= v_today
  order by effective_date desc limit 1;

  if p_activity is null or p_activity not in ('miles', 'pushups', 'situps') then
    raise exception 'bad_activity';
  end if;

  if p_activity = 'miles' then
    v_scale := 10;
    v_max_step := 30;
    v_max_total := 30;
  else
    v_scale := 1;
    v_max_step := 2000;
    v_max_total := 2000;
  end if;

  if p_amount is null or p_amount = 'NaN'::numeric or p_amount = 0
     or abs(p_amount) > v_max_step
     or p_amount * v_scale <> trunc(p_amount * v_scale) then
    raise exception 'bad_amount';
  end if;

  -- Lock the day's row, so that two taps at the same moment are both counted.
  insert into progress (participant_id, day) values (v_p.id, v_today)
  on conflict (participant_id, day) do nothing;

  select * into v_done from progress
  where participant_id = v_p.id and day = v_today
  for update;

  v_total := greatest(p_amount + case p_activity
    when 'miles' then v_done.miles
    when 'pushups' then v_done.pushups
    else v_done.situps
  end, 0);

  if v_total > v_max_total then
    raise exception 'bad_amount';
  end if;

  update progress
  set miles = case when p_activity = 'miles' then v_total else miles end,
      pushups = case when p_activity = 'pushups' then v_total::integer else pushups end,
      situps = case when p_activity = 'situps' then v_total::integer else situps end,
      updated_at = now()
  where participant_id = v_p.id and day = v_today
  returning * into v_done;

  if (v_cur.miles is null or v_done.miles >= v_cur.miles)
     and (v_cur.pushups is null or v_done.pushups >= v_cur.pushups)
     and (v_cur.situps is null or v_done.situps >= v_cur.situps) then
    insert into checkins (participant_id, day, logged_at)
    values (v_p.id, v_today, aor_now())
    on conflict (participant_id, day) do nothing;

    get diagnostics v_inserted = row_count;
  end if;

  return aor_participant_state(v_p.id) || jsonb_build_object('completed_now', v_inserted = 1);
end
$$;

-- Change the commitment. It applies from the athlete's next day (or from day 1 if their
-- challenge has not started), so today is always judged on the commitment it started with.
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
  v_effective date;
begin
  select * into v_cfg from config;
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  v_effective := greatest(aor_local_today(v_p.id) + 1, v_cfg.start_date);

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

-- Change the athlete's time zone. The switch applies from the athlete's next day (or from
-- day 1 if their challenge has not started): today still ends at midnight in the zone it
-- started in. Choosing the zone already in effect today cancels a pending switch.
create or replace function public.set_timezone(p_token text, p_tz text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg       config;
  v_p         participants;
  v_today     date;
  v_effective date;
begin
  select * into v_cfg from config;
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  perform aor_validate_tz(p_tz);

  v_today := aor_local_today(v_p.id);

  -- Whatever was pending is replaced by this choice.
  delete from timezones where participant_id = v_p.id and effective_date > v_today;

  if p_tz = aor_zone(v_p.id, v_today) then
    return aor_participant_state(v_p.id);
  end if;

  v_effective := greatest(v_today + 1, v_cfg.start_date);

  if v_effective > v_cfg.end_date then
    raise exception 'challenge_over';
  end if;

  insert into timezones (participant_id, effective_date, tz)
  values (v_p.id, v_effective, p_tz);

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

-- Write, change or clear the note of the athlete's own current day, once that day is
-- logged. The note is trimmed and its whitespace collapsed to single spaces; an empty note
-- clears it. Errors: not_started, challenge_over, not_logged (today is not logged yet),
-- bad_note (more than 140 characters, or a control character).
create or replace function public.set_note(p_token text, p_note text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_p     participants;
  v_phase text;
  v_note  text;
begin
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  v_phase := aor_local_phase(v_p.id);

  if v_phase = 'before' then
    raise exception 'not_started';
  end if;

  if v_phase = 'after' then
    raise exception 'challenge_over';
  end if;

  v_note := nullif(btrim(regexp_replace(coalesce(p_note, ''), '\s+', ' ', 'g')), '');

  if v_note is not null and (char_length(v_note) > 140 or v_note ~ '[[:cntrl:]]') then
    raise exception 'bad_note';
  end if;

  update checkins set note = v_note
  where participant_id = v_p.id and day = aor_local_today(v_p.id);

  if not found then
    raise exception 'not_logged';
  end if;

  return aor_participant_state(v_p.id);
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

  return jsonb_build_object('ok', true, 'token', v_p.token) || aor_participant_state(v_p.id);
end
$$;

-- Public standings: names, targets, progress, points, streaks, photos. No emails, no
-- tokens. The header (phase, today, day_number, seconds_left, sign-up) is on the Central
-- clock. Each row of athletes is on that athlete's own current day: targets, progress,
-- logged_today, photo_path, plus their zone (tz) and their own day_number. The rows come
-- in display order: highest score first, then more days, then the longer streak, then the
-- name. Athletes level on score share a rank. points is the number of completed days and
-- days_done lists their day numbers. work_today is everything logged today, score_today
-- its score (with any streak bonus earned today), daily_scores the score of every day
-- with work or a bonus ({day_number, score, bonus}, score includes the bonus), bonus the
-- streak bonuses so far, and totals the work so far.
-- photos lists the logged days with a photo or a note (photo_path may then be null),
-- newest first.
create or replace function public.leaderboard()
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg      config;
  v_today    date;         -- Central
  v_athletes jsonb;
  v_photos   jsonb;
begin
  select * into v_cfg from config;

  v_today := aor_today();

  select coalesce(jsonb_agg(to_jsonb(s)
           order by s.rank, s.points desc, s.streak desc, lower(s.name)), '[]')
  into v_athletes
  from (
    select p.display_name as name, c.miles, c.pushups, c.situps,
           n.points,
           w.score,
           rank() over (order by w.score desc)::integer as rank,
           aor_streak(p.id) as streak,
           t.participant_id is not null as logged_today,
           t.photo_path,
           aor_zone(p.id, l.today) as tz,
           l.today - v_cfg.start_date + 1 as day_number,
           greatest(coalesce(p.first_day, v_cfg.start_date), v_cfg.start_date)
             - v_cfg.start_date + 1 as first_day_number,
           aor_progress_json(c.miles, c.pushups, c.situps, g.miles, g.pushups, g.situps)
             as progress,
           jsonb_build_object(
             'miles', coalesce(g.miles, 0), 'pushups', coalesce(g.pushups, 0),
             'situps', coalesce(g.situps, 0)) as work_today,
           aor_rule_work(l.today, g.miles, g.pushups, g.situps) + aor_bonus_on(p.id, l.today)
             as score_today,
           w.bonus,
           w.daily_scores,
           wt.totals,
           coalesce((
             select jsonb_agg(k.day - v_cfg.start_date + 1 order by k.day)
             from checkins k where k.participant_id = p.id
           ), '[]'::jsonb) as days_done
    from participants p
    cross join lateral (select aor_local_today(p.id) as today) l
    cross join lateral (select aor_points(p.id) as points) n
    cross join lateral (
      select coalesce(sum(x.work + x.bonus), 0)::integer as score,
             coalesce(sum(x.bonus), 0)::integer as bonus,
             coalesce(jsonb_agg(jsonb_build_object(
               'day_number', x.day - v_cfg.start_date + 1,
               'score', x.work + x.bonus, 'bonus', x.bonus) order by x.day)
               filter (where x.work + x.bonus > 0), '[]'::jsonb) as daily_scores
      from aor_daily(p.id) x
    ) w
    cross join lateral (
      select jsonb_build_object(
               'miles', coalesce(sum(h.miles), 0), 'pushups', coalesce(sum(h.pushups), 0),
               'situps', coalesce(sum(h.situps), 0)) as totals
      from progress h
      where h.participant_id = p.id and h.day between v_cfg.start_date and v_cfg.end_date
    ) wt
    left join lateral (
      select m.miles, m.pushups, m.situps from commitments m
      where m.participant_id = p.id
        and m.effective_date <= least(greatest(l.today, v_cfg.start_date), v_cfg.end_date)
      order by m.effective_date desc limit 1
    ) c on true
    left join checkins t on t.participant_id = p.id and t.day = l.today
    left join progress g on g.participant_id = p.id and g.day = l.today
  ) s;

  select coalesce(jsonb_agg(to_jsonb(f) order by f.day desc, f.logged_at desc), '[]')
  into v_photos
  from (
    select p.display_name as name, k.day, k.day - v_cfg.start_date + 1 as day_number,
           k.photo_path, k.note, k.logged_at
    from checkins k
    join participants p on p.id = k.participant_id
    where k.photo_path is not null or k.note is not null
    order by k.day desc, k.logged_at desc
    limit 400
  ) f;

  return jsonb_build_object(
    'phase', aor_phase(),
    'today', v_today,
    'day_number', v_today - v_cfg.start_date + 1,
    'total_days', v_cfg.end_date - v_cfg.start_date + 1,
    'start_date', v_cfg.start_date,
    'end_date', v_cfg.end_date,
    'seconds_left', aor_seconds_left(),
    'tz', v_cfg.tz,
    'today_rule', case when aor_phase() = 'during' then aor_rule_json(v_today) end,
    'signup_open', v_today <= v_cfg.signup_deadline,
    'signup_deadline', v_cfg.signup_deadline,
    'total', jsonb_array_length(v_athletes),
    'logged_count', (
      select count(*) from jsonb_array_elements(v_athletes) a
      where (a->>'logged_today')::boolean),
    'athletes', v_athletes,
    'photos', v_photos
  );
end
$$;

-- =====================================================================================
-- 5. Job API: service key only (scheduled email jobs)
-- =====================================================================================

-- Returns every athlete with what the jobs need. The top-level keys are on the Central
-- clock. Each athlete is described on their own clock:
--   tz, local_today, local_day_number, local_phase, local_hour (0 to 23, wall clock in tz),
--   seconds_left (until the end of their current day),
--   miles, pushups, situps (commitment), progress and checked_in_today for that day,
--   points (completed days), streak, score, score_today, rank (place by score),
--   first_day_number, possible_days (the most days they can complete),
--   missed_yesterday: their previous day was one they could score and they did not log,
--   emails_sent: kinds sent on that day, plus 'welcome' if it was ever sent.
-- contents maps each date in use (the athletes' local days and the Central day) to its
-- daily_content row; a date with no row is absent.
create or replace function public.job_roster()
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg      config;
  v_today    date;         -- Central
  v_people   jsonb;
  v_contents jsonb;
begin
  select * into v_cfg from config;

  v_today := aor_today();

  select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at), '[]')
  into v_people
  from (
    select p.id, p.email, p.display_name as name, p.token, p.created_at,
           z.tz,
           l.today as local_today,
           l.today - v_cfg.start_date + 1 as local_day_number,
           case
             when l.today < v_cfg.start_date then 'before'
             when l.today > v_cfg.end_date then 'after'
             else 'during'
           end as local_phase,
           extract(hour from aor_now() at time zone z.tz)::integer as local_hour,
           floor(extract(epoch from aor_day_end(p.id, l.today) - aor_now()))::integer
             as seconds_left,
           c.miles, c.pushups, c.situps,
           aor_progress_json(c.miles, c.pushups, c.situps, g.miles, g.pushups, g.situps)
             as progress,
           exists (select 1 from checkins k where k.participant_id = p.id and k.day = l.today)
             as checked_in_today,
           aor_points(p.id) as points,
           aor_streak(p.id) as streak,
           aor_score(p.id) as score,
           aor_rule_work(l.today, g.miles, g.pushups, g.situps) + aor_bonus_on(p.id, l.today)
             as score_today,
           aor_rule_json(l.today) as today_rule,
           aor_rank(p.id) as rank,
           s.first_day - v_cfg.start_date + 1 as first_day_number,
           v_cfg.end_date - s.first_day + 1 as possible_days,
           (l.today - 1 between s.first_day and v_cfg.end_date
            and not exists (select 1 from checkins k
                            where k.participant_id = p.id and k.day = l.today - 1))
             as missed_yesterday,
           coalesce((
             select jsonb_agg(distinct e.kind) from email_log e
             where e.participant_id = p.id and (e.day = l.today or e.kind = 'welcome')
           ), '[]'::jsonb) as emails_sent
    from participants p
    cross join lateral (select aor_local_today(p.id) as today) l
    cross join lateral (select aor_zone(p.id, l.today) as tz) z
    cross join lateral (
      select greatest(coalesce(p.first_day, v_cfg.start_date), v_cfg.start_date)
               as first_day
    ) s
    left join lateral (
      select m.miles, m.pushups, m.situps from commitments m
      where m.participant_id = p.id
        and m.effective_date <= least(greatest(l.today, v_cfg.start_date), v_cfg.end_date)
      order by m.effective_date desc limit 1
    ) c on true
    left join progress g on g.participant_id = p.id and g.day = l.today
  ) r;

  select coalesce(jsonb_object_agg(d.day::text, to_jsonb(d)), '{}'::jsonb)
  into v_contents
  from daily_content d
  where d.day = v_today
     or d.day in (select (e->>'local_today')::date from jsonb_array_elements(v_people) e);

  return jsonb_build_object(
    'phase', aor_phase(),
    'today', v_today,
    'day_number', v_today - v_cfg.start_date + 1,
    'total_days', v_cfg.end_date - v_cfg.start_date + 1,
    'start_date', v_cfg.start_date,
    'end_date', v_cfg.end_date,
    'seconds_left', aor_seconds_left(),
    'total', (select count(*) from participants),
    'participants', v_people,
    'contents', v_contents
  );
end
$$;

-- Records that an email was sent, under the athlete's own current day. Returns false if
-- it was already recorded.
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
  values (p_participant_id, aor_local_today(p_participant_id), p_kind, p_provider_id)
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

-- The roster (see job_roster) plus content: the pre-written morning content of the
-- Central day, or null. The athletes' own days are in contents.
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

-- The elimination sweep is gone with the rule it enforced.
drop function if exists public.aor_sweep();

revoke all on function
  public.aor_now(), public.aor_today(), public.aor_phase(), public.aor_seconds_left(),
  public.aor_validate_tz(text), public.aor_zone(uuid, date), public.aor_day_end(uuid, date),
  public.aor_local_today(uuid), public.aor_local_seconds_left(uuid),
  public.aor_local_phase(uuid),
  public.aor_progress_json(numeric, integer, integer, numeric, integer, integer),
  public.aor_validate_commitment(numeric, integer, integer), public.aor_points(uuid),
  public.aor_rank(uuid), public.aor_missed_days(uuid), public.aor_streak(uuid),
  public.aor_activity_score(text, numeric), public.aor_day_score(numeric, integer, integer),
  public.aor_score(uuid), public.aor_milestone_bonus(integer),
  public.aor_streak_bonuses(uuid), public.aor_bonus_on(uuid, date),
  public.aor_next_bonus(uuid), public.aor_rule_json(date),
  public.aor_rule_activity_score(date, text, numeric),
  public.aor_rule_work(date, numeric, integer, integer), public.aor_daily(uuid),
  public.aor_daily_parts(uuid), public.aor_bonus_parts(uuid, date),
  public.aor_participant_state(uuid), public.aor_validate_pin(text),
  public.aor_pin_hash(uuid, text), public.set_pin(text, text), public.log_in(text, text),
  public.set_note(text, text),
  public.sign_up(text, text, numeric, integer, integer, text, text), public.get_me(text),
  public.check_in(text, text), public.log_progress(text, text, numeric),
  public.change_commitment(text, numeric, integer, integer),
  public.set_timezone(text, text),
  public.leaderboard(), public.job_roster(), public.job_log_email(uuid, text, text),
  public.aor_check_mailer_key(text), public.mailer_roster(text),
  public.mailer_log_email(text, uuid, text, text)
from public, anon, authenticated;

grant execute on function
  public.sign_up(text, text, numeric, integer, integer, text, text), public.get_me(text),
  public.set_pin(text, text), public.log_in(text, text), public.set_note(text, text),
  public.check_in(text, text), public.log_progress(text, text, numeric),
  public.change_commitment(text, numeric, integer, integer),
  public.set_timezone(text, text),
  public.leaderboard(), public.mailer_roster(text),
  public.mailer_log_email(text, uuid, text, text)
to anon, authenticated;

grant execute on function
  public.job_roster(), public.job_log_email(uuid, text, text)
to service_role;


-- =====================================================================================
-- 7. Progress for the check-ins made before progress existed
--    Placed after the functions, so that it also covers a check-in made while this file
--    was being applied.
-- =====================================================================================

-- Every check-in made before progress existed was an "I did it": give each of them a
-- progress row at that day's targets, which is what check_in writes now. This only adds
-- rows for check-ins that have none; it never changes a row that exists.
insert into public.progress (participant_id, day, miles, pushups, situps)
select k.participant_id, k.day,
       coalesce(c.miles, 0), coalesce(c.pushups, 0), coalesce(c.situps, 0)
from public.checkins k
join lateral (
  select m.miles, m.pushups, m.situps from public.commitments m
  where m.participant_id = k.participant_id and m.effective_date <= k.day
  order by m.effective_date desc limit 1
) c on true
on conflict (participant_id, day) do nothing;


-- =====================================================================================
-- 8. Photo storage (Supabase only): public bucket, uploads allowed, JPEG up to 3 MB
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
