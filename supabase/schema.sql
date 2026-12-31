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

-- An optional public song with the day, also written after logging it (set_song): a track
-- from Apple's public iTunes catalogue and the start of the 15 seconds of its 30-second
-- preview that go with the day. Null means no song; aor_clean_song checks every field.
alter table public.checkins add column if not exists song jsonb;
alter table public.checkins drop constraint if exists checkins_song_check;
alter table public.checkins add constraint checkins_song_check
  check (song is null or jsonb_typeof(song) = 'object');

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

-- Every change logged to progress, in order: what it changed and when, so that a duel can be
-- followed tap by tap. amount is the change made (the total never drops below 0), total the
-- activity's total for the day after it. Kept from December 18, 2026; earlier days only have
-- their totals.
create table if not exists public.progress_log (
  id             bigint generated always as identity primary key,
  participant_id uuid not null references public.participants (id) on delete cascade,
  day            date not null,                               -- the athlete's own day
  at             timestamptz not null,                        -- aor_now() at the change
  activity       text not null check (activity in ('miles', 'pushups', 'situps')),
  amount         numeric(6, 1) not null,
  total          numeric(6, 1) not null
);

create index if not exists progress_log_day_idx on public.progress_log (participant_id, day, at);

-- A public, non-secret id for each athlete, so that the pages can name a heist target or a
-- duel opponent (display names can repeat). Never a token or an email. Existing rows get
-- one when the column is added.
alter table public.participants
  add column if not exists public_id uuid not null default gen_random_uuid() unique;

-- Big moves (scoring.html, "Big moves"). They move points only, never days, streaks or
-- bonuses. Times are stored on the database clock (aor_now()).

-- Heists: once per athlete for the whole challenge (thief_id is the key). day is the thief's
-- own day on which it was claimed; nobody can be hit by more than one heist on one date.
-- amount is 10% of the victim's score at that moment, rounded to the nearest point.
create table if not exists public.heists (
  thief_id   uuid primary key references public.participants (id) on delete cascade,
  victim_id  uuid not null references public.participants (id) on delete cascade,
  day        date not null,
  amount     integer not null check (amount >= 0),
  created_at timestamptz not null default now(),
  check (victim_id <> thief_id),
  unique (victim_id, day)
);

-- Duels: a challenge for day `day`, for a stake of 100, 200 or 300 points. A pending
-- challenge the opponent has not answered by the end of day - 1 (opponent's clock) is
-- shown as 'expired'; the result is derived from the progress rows (aor_duel_outcome).
create table if not exists public.duels (
  id            uuid primary key default gen_random_uuid(),
  challenger_id uuid not null references public.participants (id) on delete cascade,
  opponent_id   uuid not null references public.participants (id) on delete cascade,
  day           date not null,
  stake         integer not null check (stake in (100, 200, 300)),
  status        text not null default 'pending'
                check (status in ('pending', 'accepted', 'declined', 'cancelled')),
  created_at    timestamptz not null default now(),
  responded_at  timestamptz,
  check (opponent_id <> challenger_id)
);

create index if not exists duels_challenger_idx on public.duels (challenger_id, day);
create index if not exists duels_opponent_idx on public.duels (opponent_id, day);

-- Proposals of the Matchmaker (source 'matchmaker') are duels that nobody asked for: the
-- columns challenger and opponent are only the two sides. Both must say yes (the two
-- yes_at), and only then is the status 'accepted'. declined_by is the side that said no.
-- 'closed': another duel of one of the two was agreed first for that day. side_chance is
-- the estimated chance of the challenger side, kept to share out the easy duels; internal.
alter table public.duels add column if not exists source text not null default 'athlete';
alter table public.duels add column if not exists challenger_yes_at timestamptz;
alter table public.duels add column if not exists opponent_yes_at timestamptz;
alter table public.duels add column if not exists declined_by uuid;
alter table public.duels add column if not exists side_chance numeric(4, 3);
alter table public.duels drop constraint if exists duels_source_check;
alter table public.duels add constraint duels_source_check
  check (source in ('athlete', 'matchmaker'));
alter table public.duels drop constraint if exists duels_status_check;
alter table public.duels add constraint duels_status_check
  check (status in ('pending', 'accepted', 'declined', 'cancelled', 'closed'));
alter table public.duels drop constraint if exists duels_both_yes_check;
alter table public.duels add constraint duels_both_yes_check
  check (source <> 'matchmaker' or status <> 'accepted'
         or (challenger_yes_at is not null and opponent_yes_at is not null));

-- The rounds of the Matchmaker: one row per duel day. This is the only place where the days
-- and the stake are set. A round opens at the start of day - 2 (Central) and is made once,
-- by the first visit or email job after that (aor_open_round), which fills in the rest.
create table if not exists public.matchmaker_rounds (
  day      date primary key,                    -- the duel day
  stake    integer not null default 300 check (stake in (100, 200, 300)),
  made_at  timestamptz,                         -- null until the round is made
  athletes integer,                             -- how many could be paired
  pairs    integer,                             -- how many proposals were made
  sat_out  uuid,                                -- who was left over, with an odd number
  tried_at timestamptz,                         -- last failed try, and why it failed
  problem  text
);

insert into public.matchmaker_rounds (day)
values ('2026-12-19'), ('2026-12-21'), ('2026-12-23'), ('2026-12-26'), ('2026-12-28'),
       ('2026-12-30')
on conflict (day) do nothing;

-- The final wager: one row per athlete, set or changed until 10 AM on December 31 on the
-- athlete's own clock (aor_wager_locks_at). times is the only choice: how many times their
-- usual day they will do on December 31. goal_miles, goal_pushups and goal_situps are what
-- that meant when it was set (aor_wager_goals), null for an activity that is not part of their usual day; all of
-- them must be reached. The points won or lost follow from times and are derived
-- (aor_wager_outcome).
create table if not exists public.wagers (
  participant_id uuid primary key references public.participants (id) on delete cascade,
  updated_at     timestamptz not null default now()
);

-- Before December 17, 2026 the athlete typed a goal in work points and an amount. This stops
-- on a table that still holds such a wager: it has no times and no amounts to reach.
alter table public.wagers
  add column if not exists times integer not null check (times in (2, 3, 4, 5, 7, 10, 15));
alter table public.wagers
  add column if not exists goal_miles numeric(5, 1) check (goal_miles between 0.1 and 30);
alter table public.wagers
  add column if not exists goal_pushups integer check (goal_pushups between 1 and 2000);
alter table public.wagers
  add column if not exists goal_situps integer check (goal_situps between 1 and 2000);
alter table public.wagers drop constraint if exists wagers_goals_check;
alter table public.wagers add constraint wagers_goals_check
  check (num_nonnulls(goal_miles, goal_pushups, goal_situps) > 0);
alter table public.wagers drop column if exists amount;
alter table public.wagers drop column if exists goal;

-- Who said no to the final wager, or took theirs back: the check-in page stops asking them.
-- Only the athlete is ever told. Setting a wager removes the row.
create table if not exists public.wager_declines (
  participant_id uuid primary key references public.participants (id) on delete cascade,
  declined_at    timestamptz not null default now()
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
alter table public.heists        enable row level security;
alter table public.duels         enable row level security;
alter table public.wagers        enable row level security;
alter table public.wager_declines enable row level security;
alter table public.matchmaker_rounds enable row level security;
alter table public.progress_log  enable row level security;

revoke all on public.config, public.participants, public.commitments, public.checkins,
              public.daily_content, public.email_log, public.login_attempts,
              public.timezones, public.progress, public.day_rules, public.heists,
              public.duels, public.wagers, public.matchmaker_rounds, public.progress_log,
              public.wager_declines
  from anon, authenticated;

grant all on public.config, public.participants, public.commitments, public.checkins,
             public.daily_content, public.email_log, public.login_attempts,
             public.timezones, public.progress, public.day_rules, public.heists,
             public.duels, public.wagers, public.matchmaker_rounds, public.progress_log,
             public.wager_declines
  to service_role;

-- Explicit, so the file does not depend on a project's default grants.
grant usage on schema public to anon, authenticated, service_role;

-- The leaderboard's last answer, kept for up to 30 seconds (see leaderboard()). The sequence
-- aor_data_version moves on with every change to a table the leaderboard reads (the
-- aor_bump_version triggers, as each change commits), so any change makes the next answer a
-- fresh one. A sequence takes no row lock: two athletes logging at once never wait on it.
create sequence if not exists public.aor_data_version;
-- Moved on once here: a new sequence reads the same before and after its first nextval.
do $$ begin perform nextval('public.aor_data_version'); end $$;

create table if not exists public.board_cache (
  id          integer primary key default 1 check (id = 1),
  version     bigint not null,
  computed_at timestamptz not null,
  body        jsonb not null
);

alter table public.board_cache enable row level security;
revoke all on public.board_cache from anon, authenticated;
revoke all on sequence public.aor_data_version from anon, authenticated;
grant all on public.board_cache to service_role;

create or replace function public.aor_bump_version()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  perform nextval('public.aor_data_version');
  return null;
end
$$;

-- Twice for each change: at once after the statement, so a read later in the same
-- transaction is fresh, and again as it commits (deferred), so a leaderboard computed by
-- someone else while it was not yet visible is never kept.
do $$
declare
  v_table text;
begin
  foreach v_table in array array['config', 'participants', 'commitments', 'checkins',
                                 'daily_content', 'timezones', 'progress', 'day_rules',
                                 'heists', 'duels', 'wagers', 'matchmaker_rounds'] loop
    execute format('drop trigger if exists aor_bump_version on public.%I', v_table);
    execute format('drop trigger if exists aor_bump_version_now on public.%I', v_table);
    execute format('create trigger aor_bump_version_now after insert or update or delete '
                   'or truncate on public.%I for each statement '
                   'execute function public.aor_bump_version()', v_table);
    execute format('create constraint trigger aor_bump_version after insert or update or delete '
                   'on public.%I deferrable initially deferred for each row '
                   'execute function public.aor_bump_version()', v_table);
  end loop;
end
$$;

-- The memo: what can no longer change, kept so that scores are not worked out again from
-- every row on every visit. Results are the same with or without it (aor_score_fresh and the
-- other _fresh functions work them out without it, for checks).
--   aor_memo_days   one row per athlete and challenge day that is over on their clock: the
--                   row of aor_daily_parts for that day (present false when it has none).
--   aor_memo_duels  one row per accepted duel that is over: what aor_duel_outcome returned.
-- ends is when the day or the duel ends (aor_day_end, aor_duel_span): a row is only read once
-- aor_now() has passed it, so moving the clock back never reads a row from later. Rows are
-- added by aor_freeze and removed by the aor_memo_forget triggers whenever something they were
-- worked out from changes (a make-up entry on a past day, a duel, a commitment, a zone, the
-- special days, the config). There are no foreign keys, so that adding a row never waits on a
-- lock: a row of a removed athlete or duel is removed by the same triggers.
create table if not exists public.aor_memo_days (
  participant_id uuid not null,
  day            date not null,
  ends           timestamptz not null,
  present        boolean not null,
  work           integer not null,
  streak         integer not null,
  tough_day      integer not null,
  theme          integer not null,
  primary key (participant_id, day)
);

create table if not exists public.aor_memo_duels (
  duel_id           uuid primary key,
  challenger_id     uuid not null,
  opponent_id       uuid not null,
  day               date not null,
  ends              timestamptz not null,
  challenger_work   integer,
  challenger_target integer,
  opponent_work     integer,
  opponent_target   integer,
  winner_id         uuid,
  loser_id          uuid
);

alter table public.aor_memo_days enable row level security;
alter table public.aor_memo_duels enable row level security;
revoke all on public.aor_memo_days, public.aor_memo_duels from anon, authenticated;
grant all on public.aor_memo_days, public.aor_memo_duels to service_role;

-- The advisory lock that keeps the memo from being filled from data that is being changed:
-- every change that removes memo rows holds it shared until it commits, and aor_freeze only
-- adds rows while it holds it alone (it never waits for it), so a row is never added from a
-- snapshot that misses a change whose removal has already run.
create or replace function public.aor_memo_key()
returns bigint
language sql immutable
as $$
  select 2026120731::bigint
$$;

-- Removes the memo rows that one changed row of p_table (as JSON, before or after the change)
-- may have been worked out from. Generous: whole days from the changed one on, and every
-- duel of the athlete from that day on (a duel target averages the days before it and leaves
-- out earlier duel days).
create or replace function public.aor_memo_forget_row(p_table text, p_row jsonb)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  v_id  uuid := coalesce(p_row->>'participant_id', p_row->>'id')::uuid;
  v_day date := (p_row->>'day')::date;
begin
  if p_table in ('progress', 'checkins') then
    -- The day's work, theme and tough-day bonus, the streak bonuses from then on, and
    -- (progress) duel work before December 20 and the duel targets of later days.
    delete from aor_memo_days m where m.participant_id = v_id and m.day >= v_day;
    delete from aor_memo_duels m
    where v_id in (m.challenger_id, m.opponent_id) and m.day >= v_day;
  elsif p_table = 'progress_log' then
    delete from aor_memo_duels m
    where v_id in (m.challenger_id, m.opponent_id) and m.day >= v_day;
  elsif p_table in ('commitments', 'timezones', 'participants') then
    -- Targets (commitments), when days and duels end (timezones): all of the athlete's.
    delete from aor_memo_days m where m.participant_id = v_id;
    delete from aor_memo_duels m where v_id in (m.challenger_id, m.opponent_id);
  elsif p_table = 'duels' then
    delete from aor_memo_duels m
    where m.duel_id = v_id
       or (m.day >= v_day
           and (m.challenger_id in ((p_row->>'challenger_id')::uuid,
                                    (p_row->>'opponent_id')::uuid)
                or m.opponent_id in ((p_row->>'challenger_id')::uuid,
                                     (p_row->>'opponent_id')::uuid)));
  else
    delete from aor_memo_days;
    delete from aor_memo_duels;
  end if;
end
$$;

-- The trigger behind every removal: for one row, its rows before and after the change
-- (aor_memo_forget_row); for a whole statement (the config, the special days, a truncate),
-- the whole memo.
create or replace function public.aor_memo_forget()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  perform pg_advisory_xact_lock_shared(aor_memo_key());

  if TG_LEVEL = 'STATEMENT' then
    delete from aor_memo_days;
    delete from aor_memo_duels;
    return null;
  end if;

  if TG_OP in ('UPDATE', 'DELETE') then
    perform aor_memo_forget_row(TG_TABLE_NAME, to_jsonb(OLD));
  end if;

  if TG_OP in ('INSERT', 'UPDATE') then
    perform aor_memo_forget_row(TG_TABLE_NAME, to_jsonb(NEW));
  end if;

  return null;
end
$$;

do $$
declare
  v_table text;
begin
  foreach v_table in array array['progress', 'progress_log', 'checkins', 'commitments',
                                 'timezones', 'duels', 'participants', 'config',
                                 'day_rules'] loop
    execute format('drop trigger if exists aor_memo_forget on public.%I', v_table);
    execute format('drop trigger if exists aor_memo_forget_all on public.%I', v_table);
    if v_table in ('config', 'day_rules') then
      execute format('create trigger aor_memo_forget_all after insert or update or delete '
                     'or truncate on public.%I for each statement '
                     'execute function public.aor_memo_forget()', v_table);
    else
      execute format('create trigger aor_memo_forget after %s on public.%I for each row '
                     'execute function public.aor_memo_forget()',
                     case when v_table = 'participants' then 'delete'
                          else 'insert or update or delete' end, v_table);
      execute format('create trigger aor_memo_forget_all after truncate on public.%I '
                     'for each statement execute function public.aor_memo_forget()', v_table);
    end if;
  end loop;
end
$$;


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

-- The amount a score is worked out from: the amount itself up to p_from; above it each extra
-- unit weighs more, its weight easing from 1 at p_from to p_weight at p_full (smoothstep,
-- 3t^2 - 2t^3, so the points per unit rise without a jump) and staying p_weight beyond.
-- The extra is the integral of that weight less 1, with t = (amount - from) / (full - from):
--   (weight - 1) * (full - from) * (t^3 - t^4 / 2)           up to p_full,
--   (weight - 1) * ((full - from) / 2 + amount - full)        beyond.
create or replace function public.aor_eased_amount(
  p_amount numeric, p_from numeric, p_full numeric, p_weight numeric
)
returns numeric
language sql immutable
as $$
  select case
    when p_amount <= p_from then p_amount
    when p_amount < p_full then p_amount + (p_weight - 1) * (p_full - p_from)
      * (power((p_amount - p_from) / (p_full - p_from), 3)
         - power((p_amount - p_from) / (p_full - p_from), 4) / 2)
    else p_amount + (p_weight - 1) * ((p_full - p_from) / 2 + p_amount - p_full)
  end
$$;

-- Score of one activity for one day's work, built like a decathlon table. Each benchmark
-- is about 15 minutes of work for an average person and is worth 100; the score grows
-- with the work to the power 0.75, so 5 times the benchmark is worth 334:
--   score = round(100 * (amount / benchmark) ^ 0.75)
--   benchmarks: 1 mile (run or walk), 75 push-ups, 200 sit-ups
-- Big days of push-ups and sit-ups weigh more, as the same muscles tire far sooner than a
-- run does (aor_eased_amount): push-ups past 200 in a day ease up to 1.5 times each from
-- 300 on (300 score 300, about 4.3 miles), sit-ups past 1,200 up to 1.25 times each from
-- 1,600 on. Below those, scores are as they always were.
-- p_activity is 'miles', 'pushups' or 'situps'; anything else, or no work, scores 0.
create or replace function public.aor_activity_score(p_activity text, p_amount numeric)
returns integer
language sql immutable
as $$
  select round(100 * power(case p_activity
      when 'pushups' then aor_eased_amount(greatest(coalesce(p_amount, 0), 0), 200, 300, 1.5)
      when 'situps' then aor_eased_amount(greatest(coalesce(p_amount, 0), 0), 1200, 1600, 1.25)
      else greatest(coalesce(p_amount, 0), 0)
    end / case p_activity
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

-- Every challenge day of one athlete with work or a bonus, from day p_from on: the work
-- points (theme applied) and the bonus points in three parts: the streak bonus, the
-- completion bonus of a tough day (completed days only) and the all-three bonus of a theme
-- day (at least 1 mile, 25 push-ups and 50 sit-ups logged that day). Always worked out
-- afresh; aor_daily_parts reads the days that are over from the memo.
create or replace function public.aor_daily_parts_from(p_id uuid, p_from date)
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
  where d.day between f.start_date and f.end_date and d.day >= p_from
  order by d.day
$$;

-- Every day of aor_daily_parts_from, from the first day on, worked out afresh.
create or replace function public.aor_daily_parts_fresh(p_id uuid)
returns table (day date, work integer, streak integer, tough_day integer, theme integer)
language sql stable security definer set search_path = public
as $$
  select * from aor_daily_parts_from(p_id, '-infinity')
$$;

-- Whether the memo may be read: always, except where aor.memo is 'off' (the _fresh
-- functions, and checks).
create or replace function public.aor_memo_on()
returns boolean
language sql stable
as $$
  select current_setting('aor.memo', true) is distinct from 'off'
$$;

-- Every challenge day of one athlete with work or a bonus, as aor_daily_parts_from from the
-- first day: the days at the start that are in the memo and over on the athlete's clock
-- (aor_memo_days) are read from it, the rest are worked out afresh.
create or replace function public.aor_daily_parts(p_id uuid)
returns table (day date, work integer, streak integer, tough_day integer, theme integer)
language plpgsql stable security definer set search_path = public
as $$
declare
  v_now  timestamptz := aor_now();
  v_from date := '-infinity';      -- the first day worked out afresh
begin
  if aor_memo_on() then
    -- The first challenge day (or the day after the last) with no memo row to read.
    select min(g.day)::date into v_from
    from config f
    cross join lateral generate_series(f.start_date::timestamp, (f.end_date + 1)::timestamp,
                                       interval '1 day') as g (day)
    where not exists (select 1 from aor_memo_days m
                      where m.participant_id = p_id and m.day = g.day::date
                        and m.ends <= v_now);

    return query
      select m.day, m.work, m.streak, m.tough_day, m.theme
      from aor_memo_days m
      where m.participant_id = p_id and m.day < v_from and m.ends <= v_now and m.present
      order by m.day;
  end if;

  return query select * from aor_daily_parts_from(p_id, v_from);
end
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

-- -------------------------------------------------------------------------------------
-- Big moves: heists, duels and the final wager. Heists are measured against the athlete's
-- own target day, duels against the more of that and their usual day (aor_duel_target), both
-- with plain work points (no theme doubling, no bonus); the wager is in plain miles and
-- reps, against what the athlete logs on average.
-- -------------------------------------------------------------------------------------

-- Target day: what the athlete's daily target in effect on p_day is worth in points, by the
-- plain table (aor_day_score). Days outside the challenge use its first or last day. 0 for
-- an athlete with no commitment.
create or replace function public.aor_target_day(p_id uuid, p_day date)
returns integer
language sql stable security definer set search_path = public
as $$
  select coalesce((
    select aor_day_score(m.miles, m.pushups, m.situps)
    from commitments m cross join config f
    where m.participant_id = p_id
      and m.effective_date <= least(greatest(p_day, f.start_date), f.end_date)
    order by m.effective_date desc limit 1), 0)
$$;

-- Work points of one athlete on one of their days: the plain score of that day's progress
-- (aor_day_score, no theme doubling, no bonus), 0 when nothing is logged.
create or replace function public.aor_work_on(p_id uuid, p_day date)
returns integer
language sql stable security definer set search_path = public
as $$
  select coalesce((
    select aor_day_score(g.miles, g.pushups, g.situps)
    from progress g where g.participant_id = p_id and g.day = p_day), 0)
$$;

-- Duel target: what a duel on p_day measures the athlete against, in points: the more of
-- their target day (aor_target_day) and their usual day before p_day, by the plain table.
-- The usual day is worked out like the final wager's (aor_wager_goals with p_times 1): for
-- each activity the average per day over the challenge days before p_day with any work
-- logged, rounded (miles to 0.1, reps to 1). Days with nothing logged are left out, so
-- missing days does not lower it. From December 21, 2026 the athlete's own duel days (an
-- accepted duel) are left out too: they are days of pushing past the usual, not usual days.
-- Duels before December 19 kept the target day alone; those of December 19 and 20 kept the
-- average over every day with work.
create or replace function public.aor_duel_target(p_id uuid, p_day date)
returns integer
language sql stable security definer set search_path = public
as $$
  select case when p_day < date '2026-12-19' then aor_target_day(p_id, p_day)
    else greatest(aor_target_day(p_id, p_day), coalesce((
      select aor_day_score(coalesce(round(sum(g.miles) / count(*), 1), 0),
                           coalesce(round(sum(g.pushups)::numeric / count(*)), 0)::integer,
                           coalesce(round(sum(g.situps)::numeric / count(*)), 0)::integer)
      from progress g cross join config f
      where g.participant_id = p_id and g.day >= f.start_date and g.day < p_day
        and g.day <= f.end_date and (g.miles > 0 or g.pushups > 0 or g.situps > 0)
        and (p_day < date '2026-12-21' or not exists (
          select 1 from duels d
          where d.day = g.day and d.status = 'accepted'
            and p_id in (d.challenger_id, d.opponent_id)))
      having count(*) > 0), 0)) end
$$;

-- What a heist takes from a victim with this score: 10%, rounded to the nearest point
-- (halves away from zero), never below 0.
create or replace function public.aor_heist_take(p_score integer)
returns integer
language sql immutable
as $$
  select greatest(round(coalesce(p_score, 0) / 10.0), 0)::integer
$$;

-- A duel's status as the pages show it: a pending one becomes 'expired' once the answer
-- window of a side that has not answered is over (the end of D - 1 on their own clock). Only
-- the opponent answers a challenge; both sides answer a proposal of the Matchmaker.
drop function if exists public.aor_duel_status(text, uuid, date);

create or replace function public.aor_duel_status(p_duel duels)
returns text
language sql stable security definer set search_path = public
as $$
  select case
    when p_duel.status = 'pending' and aor_now() >= least(
      case when p_duel.opponent_yes_at is null
        then aor_day_end(p_duel.opponent_id, p_duel.day - 1) end,
      case when p_duel.source = 'matchmaker' and p_duel.challenger_yes_at is null
        then aor_day_end(p_duel.challenger_id, p_duel.day - 1) end) then 'expired'
    else p_duel.status
  end
$$;

-- True when the athlete already has a pending (unexpired) challenge or an accepted duel on
-- p_day: one duel per person per day. An open proposal of the Matchmaker blocks nothing.
create or replace function public.aor_duel_busy(p_id uuid, p_day date)
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from duels d
    where d.day = p_day and p_id in (d.challenger_id, d.opponent_id)
      and (d.status = 'accepted'
           or d.source = 'athlete' and aor_duel_status(d) = 'pending'))
$$;

-- The shared window of a duel between two athletes on p_day, from December 20, 2026: the
-- hours when both are between 6:00 AM and midnight on their own clocks, from 6:00 AM for
-- the one furthest west to midnight for the one furthest east. Both race in the same hours
-- and finish at the same moment, so neither knows the other's final number before the end.
-- No row for a duel day before December 20 (each side then had their own whole day).
-- One exception, asked for by Gab: Gab against Manu on December 30 starts at 7:00 AM in Italy
-- (midnight Central), so that Manu has the morning too. The end is the usual one.
create or replace function public.aor_duel_window(p_a uuid, p_b uuid, p_day date)
returns table (starts timestamptz, ends timestamptz)
language sql stable security definer set search_path = public
as $$
  select case when p_day = date '2026-12-30' and (
             select count(*) from participants p
             where p.id in (p_a, p_b)
               and p.public_id in ('4d7d33df-058a-45e7-a701-7344957549c1',
                                   '9ce45910-58e1-45e8-a766-90721cb48d14')) = 2
           then timestamptz '2026-12-30 07:00 Europe/Rome'
           else greatest(aor_day_end(p_a, p_day - 1), aor_day_end(p_b, p_day - 1))
             + interval '6 hours' end,
         least(aor_day_end(p_a, p_day), aor_day_end(p_b, p_day))
  where p_day >= date '2026-12-20'
$$;

-- One activity's total for an athlete's day p_day just before p_at, from progress_log (0
-- before the first change).
create or replace function public.aor_total_before(
  p_id uuid, p_day date, p_activity text, p_at timestamptz
)
returns numeric
language sql stable security definer set search_path = public
as $$
  select coalesce((
    select k.total from progress_log k
    where k.participant_id = p_id and k.day = p_day and k.activity = p_activity
      and k.at < p_at
    order by k.at desc, k.id desc limit 1), 0)
$$;

-- What one athlete logged on their day p_day from p_starts (included) to p_ends (not
-- included): each activity's total at the end less its total at the start, never below 0.
create or replace function public.aor_window_amounts(
  p_id uuid, p_day date, p_starts timestamptz, p_ends timestamptz
)
returns table (miles numeric, pushups integer, situps integer)
language sql stable security definer set search_path = public
as $$
  select greatest(aor_total_before(p_id, p_day, 'miles', p_ends)
                  - aor_total_before(p_id, p_day, 'miles', p_starts), 0),
         greatest(aor_total_before(p_id, p_day, 'pushups', p_ends)
                  - aor_total_before(p_id, p_day, 'pushups', p_starts), 0)::integer,
         greatest(aor_total_before(p_id, p_day, 'situps', p_ends)
                  - aor_total_before(p_id, p_day, 'situps', p_starts), 0)::integer
$$;

-- When an accepted duel starts and ends: its shared window from December 20 (aor_duel_window),
-- before that from the start of the earlier day to the end of the later one.
create or replace function public.aor_duel_span(p_duel duels)
returns table (starts timestamptz, ends timestamptz)
language sql stable security definer set search_path = public
as $$
  select coalesce(w.starts, least(aor_day_end(p_duel.challenger_id, p_duel.day - 1),
                                  aor_day_end(p_duel.opponent_id, p_duel.day - 1))),
         coalesce(w.ends, greatest(aor_day_end(p_duel.challenger_id, p_duel.day),
                                   aor_day_end(p_duel.opponent_id, p_duel.day)))
  from (select 1) one
  left join aor_duel_window(p_duel.challenger_id, p_duel.opponent_id, p_duel.day) w on true
$$;

-- An athlete's work points in a duel: from December 20 the plain score (aor_day_score) of
-- what they logged inside the shared window; before, of their whole duel day (aor_work_on).
create or replace function public.aor_duel_work(p_duel duels, p_id uuid)
returns integer
language sql stable security definer set search_path = public
as $$
  select coalesce((
    select aor_day_score(a.miles, a.pushups, a.situps)
    from aor_duel_window(p_duel.challenger_id, p_duel.opponent_id, p_duel.day) w
    cross join lateral aor_window_amounts(p_id, p_duel.day, w.starts, w.ends) a),
    aor_work_on(p_id, p_duel.day))
$$;

-- The result of an accepted duel. is_over: the duel is over (aor_duel_span: from December
-- 20 its shared window, before the duel day of both). Each athlete's factor is duel work
-- (aor_duel_work) / duel target (aor_duel_target); the higher
-- factor wins (compared exactly, by cross-multiplying), an exact tie has no winner.
-- winner_id and loser_id are null until the duel is over and on a tie. No row for a duel
-- that is not accepted. Always worked out afresh; aor_duel_outcome reads a duel that is over
-- from the memo.
create or replace function public.aor_duel_outcome_fresh(p_duel uuid)
returns table (
  is_over boolean, challenger_work integer, challenger_target integer,
  opponent_work integer, opponent_target integer, winner_id uuid, loser_id uuid
)
language sql stable security definer set search_path = public
as $$
  select o.is_over, o.cw, o.ct, o.ow, o.ot,
         case when o.is_over and o.cw::bigint * o.ot > o.ow::bigint * o.ct then d.challenger_id
              when o.is_over and o.cw::bigint * o.ot < o.ow::bigint * o.ct then d.opponent_id
         end,
         case when o.is_over and o.cw::bigint * o.ot > o.ow::bigint * o.ct then d.opponent_id
              when o.is_over and o.cw::bigint * o.ot < o.ow::bigint * o.ct then d.challenger_id
         end
  from duels d
  cross join lateral aor_duel_span(d) w
  cross join lateral (
    select aor_now() >= w.ends as is_over,
           aor_duel_work(d, d.challenger_id) as cw,
           aor_duel_target(d.challenger_id, d.day) as ct,
           aor_duel_work(d, d.opponent_id) as ow,
           aor_duel_target(d.opponent_id, d.day) as ot
  ) o
  where d.id = p_duel and d.status = 'accepted'
$$;

-- The result of an accepted duel, as aor_duel_outcome_fresh: read from the memo
-- (aor_memo_duels) once the duel is over, else worked out afresh.
create or replace function public.aor_duel_outcome(p_duel uuid)
returns table (
  is_over boolean, challenger_work integer, challenger_target integer,
  opponent_work integer, opponent_target integer, winner_id uuid, loser_id uuid
)
language plpgsql stable security definer set search_path = public
as $$
begin
  if aor_memo_on() then
    return query
      select true, m.challenger_work, m.challenger_target, m.opponent_work,
             m.opponent_target, m.winner_id, m.loser_id
      from aor_memo_duels m
      join duels d on d.id = m.duel_id and d.status = 'accepted'
      where m.duel_id = p_duel and m.ends <= aor_now();

    if found then
      return;
    end if;
  end if;

  return query select * from aor_duel_outcome_fresh(p_duel);
end
$$;

-- A duel factor for display: work / target to two decimals, null without a target.
create or replace function public.aor_factor(p_work integer, p_target integer)
returns numeric
language sql immutable
as $$
  select round(p_work::numeric / nullif(p_target, 0), 2)
$$;

-- What wins a duel that is on, as things stand: the plan behind "What wins it" on the
-- check-in page. Built only from plain points (aor_day_score), as duels are scored.
-- aor_least_extra: the least amount of one activity to add to p_have (what counts already) so
-- that its score reaches p_points, in steps of 0.1 mile or 1 rep, from one step up to p_max.
-- Found by halving, as aor_activity_score never drops when the amount grows. 0 when p_have
-- already scores p_points, null when even p_max is not enough.
create or replace function public.aor_least_extra(
  p_activity text, p_have numeric, p_points integer, p_max numeric
)
returns numeric
language plpgsql immutable
as $$
declare
  v_scale integer := case when p_activity = 'miles' then 10 else 1 end;
  v_low   integer := 0;                              -- steps known not to be enough
  v_high  integer := floor(greatest(p_max, 0) * v_scale);  -- steps known to be enough
  v_mid   integer;
begin
  if aor_activity_score(p_activity, p_have) >= p_points then
    return 0;
  end if;

  if v_high < 1 or aor_activity_score(p_activity, p_have + v_high::numeric / v_scale) < p_points
  then
    return null;
  end if;

  while v_high - v_low > 1 loop
    v_mid := (v_low + v_high) / 2;
    if aor_activity_score(p_activity, p_have + v_mid::numeric / v_scale) >= p_points then
      v_high := v_mid;
    else
      v_low := v_mid;
    end if;
  end loop;

  return round(v_high::numeric / v_scale, 1);
end
$$;

-- The plan for one side of a duel that is on, from the numbers alone. p_miles, p_pushups,
-- p_situps: what counts for the athlete so far (logged in the window); p_day_*: their totals
-- of the day, so that no option goes past what a day can hold (30 miles, 2,000 reps; and at
-- most 15 more miles, 1,000 more push-ups, 2,000 more sit-ups). Each factor is work / target
-- and the higher wins, compared by cross-multiplying, as aor_duel_outcome does.
--   Always:   my_work, my_target, my_factor, their_work, their_target, their_factor, ahead
--   Ahead:    their_need (the points the other side needs to pass), per_extra: the points
--             that 1 more mile, 50 more push-ups and 50 more sit-ups would add now (null when
--             the day cannot hold them)
--   Not:      level (an exact tie so far), goal (the least duel work that wins), need (goal
--             less my_work), quickest: one activity alone, mixed: up to 4 mixes with a fixed
--             part; each option {miles, pushups, situps (only those added), free (the
--             activity whose amount is the least that wins), work (the duel work after it)}.
--             An option out of reach, or a mix whose fixed part alone wins, is left out.
-- Null when either side has no target.
create or replace function public.aor_duel_plan_from(
  p_miles numeric, p_pushups integer, p_situps integer,
  p_day_miles numeric, p_day_pushups integer, p_day_situps integer,
  p_my_target integer, p_their_work integer, p_their_target integer
)
returns jsonb
language plpgsql immutable
as $$
declare
  v_work      integer := aor_day_score(p_miles, p_pushups, p_situps);
  v_room_mi   numeric := least(15, 30 - p_day_miles);
  v_room_pu   integer := least(1000, 2000 - p_day_pushups);
  v_room_su   integer := least(2000, 2000 - p_day_situps);
  v_base      jsonb;
  v_goal      integer;       -- the least duel work that beats the other side
  v_have      numeric;       -- what counts of the free activity
  v_room      numeric;       -- what can still be added of it
  v_points    integer;       -- the score the free activity must reach
  v_free      numeric;
  v_mi        numeric;
  v_pu        integer;
  v_su        integer;
  v_option    jsonb;
  v_quickest  jsonb := '[]';
  v_mixed     jsonb := '[]';
  c           record;
begin
  if coalesce(p_my_target, 0) <= 0 or coalesce(p_their_target, 0) <= 0 then
    return null;
  end if;

  v_base := jsonb_build_object(
    'my_work', v_work, 'my_target', p_my_target, 'my_factor', aor_factor(v_work, p_my_target),
    'their_work', p_their_work, 'their_target', p_their_target,
    'their_factor', aor_factor(p_their_work, p_their_target));

  -- ---- Ahead: how far ahead, and what more of each would add ----
  if v_work::bigint * p_their_target > p_their_work::bigint * p_my_target then
    return v_base || jsonb_build_object(
      'ahead', true,
      'their_need', (v_work::bigint * p_their_target) / p_my_target + 1 - p_their_work,
      'per_extra', jsonb_build_object(
        'miles', case when v_room_mi >= 1 then aor_activity_score('miles', p_miles + 1)
                                              - aor_activity_score('miles', p_miles) end,
        'pushups', case when v_room_pu >= 50 then aor_activity_score('pushups', p_pushups + 50)
                                                 - aor_activity_score('pushups', p_pushups) end,
        'situps', case when v_room_su >= 50 then aor_activity_score('situps', p_situps + 50)
                                                - aor_activity_score('situps', p_situps) end));
  end if;

  -- ---- Behind or level: the least of each option that wins ----
  v_goal := (p_their_work::bigint * p_my_target) / p_their_target + 1;

  for c in
    select * from (values
      (1, 'quickest', 0.0, 0, 'miles'), (2, 'quickest', 0.0, 0, 'pushups'),
      (3, 'quickest', 0.0, 0, 'situps'),
      (4, 'mixed', 0.5, 0, 'pushups'), (5, 'mixed', 1.0, 0, 'situps'),
      (6, 'mixed', 0.0, 100, 'pushups'), (7, 'mixed', 1.0, 50, 'pushups'),
      (8, 'mixed', 1.0, 0, 'pushups'), (9, 'mixed', 0.0, 50, 'pushups'),
      (10, 'mixed', 0.5, 0, 'situps'), (11, 'mixed', 0.5, 50, 'pushups')
    ) as t (ord, kind, miles, situps, free)
    order by t.ord
  loop
    continue when c.kind = 'mixed' and jsonb_array_length(v_mixed) >= 4;
    continue when c.miles > v_room_mi or c.situps > v_room_su;

    v_have := case c.free when 'miles' then p_miles when 'pushups' then p_pushups
                          else p_situps end;
    v_room := case c.free when 'miles' then v_room_mi when 'pushups' then v_room_pu
                          else v_room_su end;

    -- The goal less what the other two activities score with the fixed part.
    v_points := v_goal - aor_day_score(p_miles + c.miles, p_pushups, p_situps + c.situps)
                + aor_activity_score(c.free, v_have);

    v_free := aor_least_extra(c.free, v_have, v_points, v_room);
    continue when v_free is null or v_free = 0;

    v_mi := c.miles + case when c.free = 'miles' then v_free else 0 end;
    v_pu := case when c.free = 'pushups' then v_free else 0 end;
    v_su := c.situps + case when c.free = 'situps' then v_free else 0 end;
    v_option := jsonb_strip_nulls(jsonb_build_object(
      'miles', nullif(v_mi, 0), 'pushups', nullif(v_pu, 0), 'situps', nullif(v_su, 0),
      'free', c.free, 'work', aor_day_score(p_miles + v_mi, p_pushups + v_pu, p_situps + v_su)));

    if c.kind = 'quickest' then
      v_quickest := v_quickest || jsonb_build_array(v_option);
    else
      v_mixed := v_mixed || jsonb_build_array(v_option);
    end if;
  end loop;

  return v_base || jsonb_build_object(
    'ahead', false,
    'level', v_work::bigint * p_their_target = p_their_work::bigint * p_my_target,
    'goal', v_goal, 'need', v_goal - v_work,
    'quickest', v_quickest, 'mixed', v_mixed);
end
$$;

-- The plan of one athlete in one of their duels (aor_duel_plan_from), only while it is on:
-- accepted, with a shared window (from December 20), and now inside that window. Null
-- otherwise, and for anyone who is not one of the two. Read through aor_moves_state, so
-- only the athlete with the token sees it.
create or replace function public.aor_duel_plan(p_duel duels, p_id uuid)
returns jsonb
language sql stable security definer set search_path = public
as $$
  select aor_duel_plan_from(
           a.miles, a.pushups, a.situps,
           coalesce(g.miles, 0), coalesce(g.pushups, 0), coalesce(g.situps, 0),
           aor_duel_target(p_id, p_duel.day), aor_duel_work(p_duel, o.other_id),
           aor_duel_target(o.other_id, p_duel.day))
  from aor_duel_window(p_duel.challenger_id, p_duel.opponent_id, p_duel.day) w
  cross join (select case when p_duel.challenger_id = p_id then p_duel.opponent_id
                          else p_duel.challenger_id end as other_id) o
  cross join lateral aor_window_amounts(p_id, p_duel.day, w.starts, w.ends) a
  left join progress g on g.participant_id = p_id and g.day = p_duel.day
  where p_duel.status = 'accepted' and p_id in (p_duel.challenger_id, p_duel.opponent_id)
    and aor_now() >= w.starts and aor_now() < w.ends
$$;

-- Every transfer of points from a heist or a duel that concerns the athlete, on the day it
-- happened (the same day for both athletes): a heist on the thief's day (+ for the thief,
-- - for the victim), a duel on its day once it is over (+ the stake for the winner; the
-- loser keeps their points, and a tie moves nothing).
create or replace function public.aor_transfers(p_id uuid)
returns table (day date, kind text, points integer)
language sql stable security definer set search_path = public
as $$
  select h.day, 'heist', h.amount from heists h where h.thief_id = p_id
  union all
  select h.day, 'heist', -h.amount from heists h where h.victim_id = p_id
  union all
  select d.day, 'duel', d.stake
  from duels d cross join lateral aor_duel_outcome(d.id) o
  where p_id in (d.challenger_id, d.opponent_id) and o.winner_id = p_id
$$;

-- p_times usual days, in amounts. A usual day is what the athlete really logs: for each
-- activity the average per day over the days before p_day with any work logged, rounded
-- first (miles to 0.1, reps to 1) and then multiplied, so the numbers shown add up. Days with
-- nothing logged are left out, so that missing days does not make it easier. An activity
-- that rounds to 0 is null: not part of the usual day. All null without a day of work. fits:
-- whether it can be logged in one day (30 miles, 2,000 reps). p_times 1 is the usual day.
-- From December 30, 2026 the athlete's own duel days (an accepted duel) are left out too, as
-- in aor_duel_target: they are days of pushing past the usual, not usual days.
create or replace function public.aor_wager_goals(p_id uuid, p_day date, p_times integer)
returns table (miles numeric, pushups integer, situps integer, fits boolean)
language sql stable security definer set search_path = public
as $$
  select p_times * u.miles, p_times * u.pushups, p_times * u.situps,
         p_times * coalesce(u.miles, 0) <= 30
           and p_times * greatest(u.pushups, u.situps, 0) <= 2000
  from (
    select nullif(round(sum(g.miles) / count(*), 1), 0) as miles,
           nullif(round(sum(g.pushups)::numeric / count(*)), 0)::integer as pushups,
           nullif(round(sum(g.situps)::numeric / count(*)), 0)::integer as situps
    from progress g cross join config f
    where g.participant_id = p_id and g.day >= f.start_date and g.day < p_day
      and g.day <= f.end_date and (g.miles > 0 or g.pushups > 0 or g.situps > 0)
      and (p_day < date '2026-12-30' or not exists (
        select 1 from duels d
        where d.day = g.day and d.status = 'accepted'
          and p_id in (d.challenger_id, d.opponent_id)))
  ) u
$$;

-- When the final wager locks: 10 AM on the last day, on the athlete's own clock.
create or replace function public.aor_wager_locks_at(p_id uuid)
returns timestamptz
language sql stable security definer set search_path = public
as $$
  select (f.end_date + time '10:00') at time zone aor_zone(p_id, f.end_date) from config f
$$;

-- Amounts as the pages read them: {miles, pushups, situps}, each null when it is not part of
-- the wager, or null when all are.
create or replace function public.aor_amounts_json(
  p_miles numeric, p_pushups integer, p_situps integer
)
returns jsonb
language sql immutable
as $$
  select case when num_nonnulls(p_miles, p_pushups, p_situps) > 0 then jsonb_build_object(
    'miles', p_miles, 'pushups', p_pushups, 'situps', p_situps) end
$$;

-- The share of the points at stake, in percent: 30 - 45 / times. 7.5 at 2 times, 15 at 3,
-- 21 at 5, 25.5 at 10, and never 30.
create or replace function public.aor_wager_percent(p_times integer)
returns numeric
language sql immutable
as $$
  select round(30 - 45.0 / p_times, 2)
$$;

-- The points at stake for someone with p_points: that share, exact, rounded down, never
-- below 0.
create or replace function public.aor_wager_stake(p_points integer, p_times integer)
returns integer
language sql immutable
as $$
  select greatest(p_points * (6 * p_times - 9) / (20 * p_times), 0)
$$;

-- The points a wager is a share of: work, bonuses, heists and duels of every day before the
-- last. The wager itself is on the last day, so it is never part of its own base. A duel or
-- a heist of December 30 further west can still change it during the first hours of
-- December 31, always before anyone's December 31 is over.
create or replace function public.aor_wager_base(p_id uuid)
returns integer
language sql stable security definer set search_path = public
as $$
  select (coalesce((select sum(a.work + a.bonus) from aor_daily(p_id) a
                    where a.day < f.end_date), 0)
        + coalesce((select sum(t.points) from aor_transfers(p_id) t
                    where t.day < f.end_date), 0))::integer
  from config f
$$;

-- The final wager of one athlete and its result. amount: the points won or lost, from what
-- they have now until December 30 is over for everyone. is_over: the result counts, a loss
-- once their December 31 is over, a win from the moment it is won, though never before the
-- wager locks (by then December 30 is over for everyone). Until their December 31 is over a win
-- stops counting if they lower their amounts or the photo goes.
-- goals: the amounts to reach on December 31. done: what they logged that day. reached: every
-- one of the goals; extra in one does not make up for another. won: reached, and their
-- December 31 check-in has a photo. No row without a wager. This is the one place where the
-- amount is worked out. goal is what the goals are worth in work points: only scripts still
-- cached from before December 17, 2026 show it.
drop function if exists public.aor_wager_outcome(uuid);

create or replace function public.aor_wager_outcome(p_id uuid)
returns table (times integer, amount integer, is_over boolean, goals jsonb, done jsonb,
               reached boolean, photo boolean, won boolean, goal integer)
language sql stable security definer set search_path = public
as $$
  select w.times, aor_wager_stake(aor_wager_base(p_id), w.times),
         aor_now() >= aor_day_end(p_id, f.end_date)
           or (d.reached and d.photo and aor_now() >= aor_wager_locks_at(p_id)),
         aor_amounts_json(w.goal_miles, w.goal_pushups, w.goal_situps),
         aor_amounts_json(d.miles, d.pushups, d.situps), d.reached, d.photo,
         d.reached and d.photo, aor_day_score(w.goal_miles, w.goal_pushups, w.goal_situps)
  from wagers w
  cross join config f
  left join progress g on g.participant_id = p_id and g.day = f.end_date
  cross join lateral (
    select coalesce(g.miles, 0) as miles, coalesce(g.pushups, 0) as pushups,
           coalesce(g.situps, 0) as situps,
           coalesce(g.miles, 0) >= coalesce(w.goal_miles, 0)
             and coalesce(g.pushups, 0) >= coalesce(w.goal_pushups, 0)
             and coalesce(g.situps, 0) >= coalesce(w.goal_situps, 0) as reached,
           exists (select 1 from checkins k
                   where k.participant_id = p_id and k.day = f.end_date
                     and k.photo_path is not null) as photo
  ) d
  where w.participant_id = p_id
$$;

-- Every transfer of points from a big move that concerns the athlete: the heists and duels
-- (aor_transfers), and the wager on the last day once its result counts (its is_over; + or -
-- the amount). The wager is only looked at once it is locked, so that its amount is not worked
-- out for nothing before then.
create or replace function public.aor_move_points(p_id uuid)
returns table (day date, kind text, points integer)
language sql stable security definer set search_path = public
as $$
  select t.day, t.kind, t.points from aor_transfers(p_id) t
  union all
  select f.end_date, 'wager', case when o.won then o.amount else -o.amount end
  from config f cross join lateral aor_wager_outcome(p_id) o
  where aor_now() >= aor_wager_locks_at(p_id) and o.is_over
$$;

-- Score of the athlete: work and bonuses of every challenge day added up, plus the points
-- won and lost in big moves. Work on a day that was not completed counts too.
create or replace function public.aor_score(p_id uuid)
returns integer
language sql stable security definer set search_path = public
as $$
  select (coalesce((select sum(a.work + a.bonus) from aor_daily(p_id) a), 0)
        + coalesce((select sum(m.points) from aor_move_points(p_id) m), 0))::integer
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

-- Place of the athlete by score. 1 is the highest score; athletes level on score share a
-- place, and the next place is skipped (1, 1, 3). The athlete's own score is worked out once,
-- not once per row. For everyone's place at once, rank the scores instead (see job_roster).
create or replace function public.aor_rank(p_id uuid)
returns integer
language sql stable security definer set search_path = public
as $$
  select 1 + count(*)::integer
  from participants q
  where aor_score(q.id) > (select aor_score(p_id))
$$;

-- Score and place worked out afresh, without the memo, for checks: always equal to aor_score
-- and aor_rank. aor.memo is 'off' while they work, then back to what it was.
create or replace function public.aor_score_fresh(p_id uuid)
returns integer
language plpgsql security definer set search_path = public
as $$
declare
  v_memo  text := current_setting('aor.memo', true);
  v_score integer;
begin
  perform set_config('aor.memo', 'off', true);
  v_score := aor_score(p_id);
  perform set_config('aor.memo', coalesce(v_memo, ''), true);
  return v_score;
end
$$;

create or replace function public.aor_rank_fresh(p_id uuid)
returns integer
language plpgsql security definer set search_path = public
as $$
declare
  v_memo text := current_setting('aor.memo', true);
  v_rank integer;
begin
  perform set_config('aor.memo', 'off', true);
  v_rank := aor_rank(p_id);
  perform set_config('aor.memo', coalesce(v_memo, ''), true);
  return v_rank;
end
$$;

-- Fills the memo (aor_memo_days, aor_memo_duels) with what is over and not in it yet, and
-- returns how many rows it added. Called at the start of the calls that read scores (get_me,
-- log_in, leaderboard, job_roster); STABLE functions cannot write, so the reads themselves
-- only use what is there. Cheap when there is nothing to add: then it takes no lock. A day or
-- a duel is only added 5 minutes after it ends (on top of the lock), and nothing is added
-- unless this call holds the memo lock alone (aor_memo_key): it never waits for it, so a
-- change being made elsewhere just leaves the work to a later call. Only under read committed,
-- where each statement sees every change committed before it. It never raises: the memo only
-- saves time, and a failure leaves the scores to be worked out afresh.
create or replace function public.aor_freeze()
returns integer
language plpgsql security definer set search_path = public
as $$
declare
  c_margin constant interval := interval '5 minutes';
  v_cfg    config;
  v_now    timestamptz;
  v_ids    uuid[];           -- athletes with a day over that is not in the memo
  v_duels  boolean;          -- an accepted duel over that is not in the memo
  v_days   integer := 0;
  v_count  integer := 0;
begin
  if current_setting('transaction_isolation') <> 'read committed' or not aor_memo_on() then
    return 0;
  end if;

  select * into v_cfg from config;
  v_now := aor_now();

  -- ---- Anything to add? (no lock yet) ----
  -- The last day of each athlete that ended at least c_margin ago, and whether every day from
  -- the first one to it is in the memo.
  with yesterday as materialized (
    select q.id, aor_local_today(q.id) - 1 as day from participants q
  ), last as materialized (
    select y.id, least(v_cfg.end_date, case when aor_day_end(y.id, y.day) <= v_now - c_margin
                                            then y.day else y.day - 1 end) as day
    from yesterday y
  )
  select array_agg(l.id) into v_ids
  from last l
  where l.day >= v_cfg.start_date
    and (select count(*) from aor_memo_days m
         where m.participant_id = l.id and m.day between v_cfg.start_date and l.day)
        < l.day - v_cfg.start_date + 1;

  -- A duel on day D is over at the end of D on someone's clock, never before 23:00 UTC of D.
  with open as materialized (
    select d.* from duels d
    where d.status = 'accepted' and d.day <= (v_now at time zone 'UTC')::date + 1
      and not exists (select 1 from aor_memo_duels m where m.duel_id = d.id)
  )
  select exists (
    select 1 from open d cross join lateral aor_duel_span(d::duels) w
    where w.ends <= v_now - c_margin)
  into v_duels;

  if v_ids is null and not v_duels then
    return 0;
  end if;

  if not pg_try_advisory_xact_lock(aor_memo_key()) then
    return 0;
  end if;

  -- ---- Days (each statement below sees every change committed before the lock) ----
  if v_ids is not null then
    with parts as materialized (
      select q.id, a.*
      from unnest(v_ids) as q (id)
      cross join lateral aor_daily_parts_from(q.id, '-infinity') a
    )
    insert into aor_memo_days (participant_id, day, ends, present, work, streak, tough_day,
                               theme)
    select q.id, g.day::date, e.ends, a.day is not null, coalesce(a.work, 0),
           coalesce(a.streak, 0), coalesce(a.tough_day, 0), coalesce(a.theme, 0)
    from unnest(v_ids) as q (id)
    cross join lateral generate_series(v_cfg.start_date::timestamp, v_cfg.end_date::timestamp,
                                       interval '1 day') as g (day)
    cross join lateral (select aor_day_end(q.id, g.day::date) as ends) e
    left join parts a on a.id = q.id and a.day = g.day::date
    where e.ends <= v_now - c_margin
      and not exists (select 1 from aor_memo_days m
                      where m.participant_id = q.id and m.day = g.day::date)
    on conflict do nothing;

    get diagnostics v_days = row_count;
  end if;

  -- ---- Duels ----
  if v_duels then
    with open as materialized (
      select d.* from duels d
      where d.status = 'accepted' and d.day <= (v_now at time zone 'UTC')::date + 1
        and not exists (select 1 from aor_memo_duels m where m.duel_id = d.id)
    ), over as materialized (
      select d.id, d.challenger_id, d.opponent_id, d.day, w.ends
      from open d cross join lateral aor_duel_span(d::duels) w
      where w.ends <= v_now - c_margin
    )
    insert into aor_memo_duels (duel_id, challenger_id, opponent_id, day, ends,
                                challenger_work, challenger_target, opponent_work,
                                opponent_target, winner_id, loser_id)
    select v.id, v.challenger_id, v.opponent_id, v.day, v.ends, o.challenger_work,
           o.challenger_target, o.opponent_work, o.opponent_target, o.winner_id, o.loser_id
    from over v
    cross join lateral aor_duel_outcome_fresh(v.id) o
    where o.is_over
    on conflict do nothing;

    get diagnostics v_count = row_count;
  end if;

  return v_days + v_count;
exception when others then
  raise log 'aor_freeze: %', sqlerrm;
  return 0;
end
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

-- -------------------------------------------------------------------------------------
-- "To pass": how the athlete moves up the leaderboard as things stand, on the check-in
-- page. Built from today's points exactly as the leaderboard counts them (aor_daily_parts):
-- today's theme doubling and all-three bonus, and the streak and tough-day bonuses that
-- completing today would add. Only today's rule is used (aor_rule_json of today, which the
-- pages already show). Scoring is unchanged: these only read.
-- -------------------------------------------------------------------------------------

-- Today's points (work and bonus) if today's totals were p_miles, p_pushups, p_situps, as
-- aor_daily_parts counts them. p_rule: today's rule (aor_rule_json) or null; p_t_*: today's
-- targets (null for an activity that is not chosen); p_completion: the streak and tough-day
-- bonus of a completed today, counted when p_done (today is logged) or when the totals
-- reach every target, as log_progress then logs the day.
create or replace function public.aor_pass_points(
  p_rule jsonb, p_completion integer, p_done boolean,
  p_t_miles numeric, p_t_pushups integer, p_t_situps integer,
  p_miles numeric, p_pushups integer, p_situps integer
)
returns integer
language sql immutable
as $$
  select aor_activity_score('miles', p_miles)
           * case when p_rule->>'double_activity' = 'miles' then 2 else 1 end
       + aor_activity_score('pushups', p_pushups)
           * case when p_rule->>'double_activity' = 'pushups' then 2 else 1 end
       + aor_activity_score('situps', p_situps)
           * case when p_rule->>'double_activity' = 'situps' then 2 else 1 end
       + case when coalesce((p_rule->>'all_three_bonus')::integer, 0) > 0 and p_miles >= 1
                   and p_pushups >= 25 and p_situps >= 50
              then (p_rule->>'all_three_bonus')::integer else 0 end
       + case when p_done or ((p_t_miles is null or p_miles >= p_t_miles)
                              and (p_t_pushups is null or p_pushups >= p_t_pushups)
                              and (p_t_situps is null or p_situps >= p_t_situps))
              then coalesce(p_completion, 0) else 0 end
$$;

-- The least amount of one activity to add to today's totals so that today's points
-- (aor_pass_points, same arguments) reach p_points: at least one step (0.1 mile or 1 rep),
-- at most p_max. Found by halving, as the points never drop when an amount grows. Null when
-- even p_max is not enough.
create or replace function public.aor_pass_least(
  p_activity text, p_rule jsonb, p_completion integer, p_done boolean,
  p_t_miles numeric, p_t_pushups integer, p_t_situps integer,
  p_miles numeric, p_pushups integer, p_situps integer, p_points integer, p_max numeric
)
returns numeric
language plpgsql immutable
as $$
declare
  v_scale integer := case when p_activity = 'miles' then 10 else 1 end;
  v_low   integer := 0;                                     -- steps known not to be enough
  v_high  integer := floor(greatest(p_max, 0) * v_scale);   -- steps known to be enough
  v_mid   integer;
  v_add   numeric;
begin
  if v_high < 1 then
    return null;
  end if;

  v_add := v_high::numeric / v_scale;
  if aor_pass_points(p_rule, p_completion, p_done, p_t_miles, p_t_pushups, p_t_situps,
       p_miles + case when p_activity = 'miles' then v_add else 0 end,
       p_pushups + case when p_activity = 'pushups' then v_add::integer else 0 end,
       p_situps + case when p_activity = 'situps' then v_add::integer else 0 end) < p_points
  then
    return null;
  end if;

  while v_high - v_low > 1 loop
    v_mid := (v_low + v_high) / 2;
    v_add := v_mid::numeric / v_scale;
    if aor_pass_points(p_rule, p_completion, p_done, p_t_miles, p_t_pushups, p_t_situps,
         p_miles + case when p_activity = 'miles' then v_add else 0 end,
         p_pushups + case when p_activity = 'pushups' then v_add::integer else 0 end,
         p_situps + case when p_activity = 'situps' then v_add::integer else 0 end) >= p_points
    then
      v_high := v_mid;
    else
      v_low := v_mid;
    end if;
  end loop;

  return case when v_scale = 10 then round(v_high::numeric / v_scale, 1) else v_high end;
end
$$;

-- How the athlete moves up, as things stand: only while the challenge is on by their own
-- clock (aor_local_phase 'during'), else null; null too when nobody else is on the board.
-- Scores are the leaderboard totals worked out afresh (aor_score, as rank and score in the
-- athlete's state), so the numbers match the place shown above them.
--   rank, score: the athlete's place and total
--   ahead: up to two athletes with as many points or more, nearest first, each {name,
--          public_id, score, need (the points that put the athlete strictly above them),
--          miles, pushups, situps (the least of each, alone and added today, that brings
--          need; null when a day cannot hold it: 30 miles, 2,000 reps)}; [] when first
--   lead:  when first, {name, public_id, score, by} of the runner-up, else null
--   per_extra: the points that 1 more mile, 50 more push-ups and 50 more sit-ups would add
--          today (null when the day cannot hold them)
-- Read through aor_participant_state, so only the athlete with the token sees it.
create or replace function public.aor_pass(p_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  v_today      date := aor_local_today(p_id);
  v_rule       jsonb;
  v_cur        commitments;
  v_done       progress;
  v_logged     boolean;
  v_completion integer;      -- streak and tough-day bonus of a completed today
  v_miles      numeric;
  v_pushups    integer;
  v_situps     integer;
  v_before     integer;      -- today's points as the leaderboard counts them now
  v_score      integer;
  v_board      jsonb;        -- everyone else, [{name, public_id, score}]
  v_ahead      jsonb := '[]';
  v_lead       jsonb;
  v_need       integer;
  r            jsonb;
begin
  if aor_local_phase(p_id) <> 'during' then
    return null;
  end if;

  v_rule := aor_rule_json(v_today);

  select * into v_cur from commitments
  where participant_id = p_id and effective_date <= v_today
  order by effective_date desc limit 1;

  select * into v_done from progress where participant_id = p_id and day = v_today;

  v_logged := exists (select 1 from checkins where participant_id = p_id and day = v_today);
  v_miles := coalesce(v_done.miles, 0);
  v_pushups := coalesce(v_done.pushups, 0);
  v_situps := coalesce(v_done.situps, 0);

  -- Logged: the streak and tough-day bonus already earned today. Not yet: what completing
  -- today would add, the run so far plus today, and today's tough-day bonus.
  if v_logged then
    select (b->>'streak')::integer + (b->>'tough_day')::integer into v_completion
    from aor_bonus_parts(p_id, v_today) b;
  else
    v_completion := aor_milestone_bonus(aor_streak(p_id) + 1)
                    + coalesce((v_rule->>'completion_bonus')::integer, 0);
  end if;

  v_before := aor_rule_work(v_today, v_miles, v_pushups, v_situps) + aor_bonus_on(p_id, v_today);

  -- ---- The board, afresh ----
  v_score := aor_score(p_id);

  select coalesce(jsonb_agg(jsonb_build_object(
           'name', q.display_name, 'public_id', q.public_id, 'score', s.score)
           order by s.score, lower(q.display_name)), '[]')
  into v_board
  from participants q
  cross join lateral (select aor_score(q.id) as score) s
  where q.id <> p_id;

  if jsonb_array_length(v_board) = 0 then
    return null;
  end if;

  -- ---- Ahead: the nearest two with as many points or more ----
  for r in
    select x from jsonb_array_elements(v_board) with ordinality as e (x, n)
    where (x->>'score')::integer >= v_score
    order by e.n limit 2
  loop
    v_need := (r->>'score')::integer - v_score + 1;
    v_ahead := v_ahead || jsonb_build_array(r || jsonb_build_object(
      'need', v_need,
      'miles', aor_pass_least('miles', v_rule, v_completion, v_logged, v_cur.miles,
                 v_cur.pushups, v_cur.situps, v_miles, v_pushups, v_situps,
                 v_before + v_need, 30 - v_miles),
      'pushups', aor_pass_least('pushups', v_rule, v_completion, v_logged, v_cur.miles,
                   v_cur.pushups, v_cur.situps, v_miles, v_pushups, v_situps,
                   v_before + v_need, 2000 - v_pushups),
      'situps', aor_pass_least('situps', v_rule, v_completion, v_logged, v_cur.miles,
                  v_cur.pushups, v_cur.situps, v_miles, v_pushups, v_situps,
                  v_before + v_need, 2000 - v_situps)));
  end loop;

  -- ---- First: the runner-up, the last of the board ----
  if jsonb_array_length(v_ahead) = 0 then
    r := v_board->-1;
    v_lead := r || jsonb_build_object('by', v_score - (r->>'score')::integer);
  end if;

  return jsonb_build_object(
    'rank', 1 + (select count(*)::integer from jsonb_array_elements(v_board) x
                 where (x->>'score')::integer > v_score),
    'score', v_score,
    'ahead', v_ahead,
    'lead', v_lead,
    'per_extra', jsonb_build_object(
      'miles', case when v_miles + 1 <= 30 then aor_pass_points(v_rule, v_completion, v_logged,
        v_cur.miles, v_cur.pushups, v_cur.situps, v_miles + 1, v_pushups, v_situps) - v_before end,
      'pushups', case when v_pushups + 50 <= 2000 then aor_pass_points(v_rule, v_completion,
        v_logged, v_cur.miles, v_cur.pushups, v_cur.situps, v_miles, v_pushups + 50, v_situps)
        - v_before end,
      'situps', case when v_situps + 50 <= 2000 then aor_pass_points(v_rule, v_completion,
        v_logged, v_cur.miles, v_cur.pushups, v_cur.situps, v_miles, v_pushups, v_situps + 50)
        - v_before end));
end
$$;

-- -------------------------------------------------------------------------------------
-- The Matchmaker: duels proposed to pairs of athletes on the days of matchmaker_rounds. A
-- fixed formula, the same for everyone: nobody picks the pairs.
-- -------------------------------------------------------------------------------------

-- The pairs for a duel on p_day, at p_stake points. Everyone who has ever logged work can be
-- paired, unless they already have a duel that day, the day before or the day after (the rest
-- rule, from December 21, 2026: a duel agreed or a challenge still open, as aor_duel_busy), or
-- their answer window is over. Reads only; the same data always gives the same pairs.
--
-- The chance of each side, from their last 7 finished days: the factor (work / duel target) of
-- every day of one is compared with that of every day of the other, close factors counting
-- as close to even, recent days counting more (0.85 per day back), and the result pulled
-- towards even as if there were 2 more days at 50%.
--
-- The value of a pair = the chance that both say yes x (the overtakes to expect on today's
-- standings, counting everyone the two would pass or let by, + 3 x how even it is, from 0
-- to 1), less 3 x (the edge of one side x how much luckier that side was in earlier duels),
-- less 100 for each earlier meeting. "Says yes" is the share of earlier proposals the
-- athlete accepted, starting from 1.
--
-- Of all the ways to pair everyone, the one with the highest total wins. With an odd number
-- one athlete sits out (opponent null), never one who sat out more often than another. The
-- search is exact, so a round has room for 20 athletes (0.06 s on a laptop for 20).
create or replace function public.aor_match_pairs(p_day date, p_stake integer)
returns table (side uuid, opponent uuid, side_chance numeric, value integer)
language plpgsql stable security definer set search_path = public
as $$
declare
  c_room   constant integer := 20;
  c_start  constant timestamptz := clock_timestamp();
  v_ids    uuid[];          -- the athletes, numbered from 0 in this order
  v_count  integer;         -- their number, plus the empty seat when it is odd
  v_lows   integer[];       -- every possible pair, as two bits,
  v_highs  integer[];
  v_values integer[];       -- its value x 1000
  v_chance numeric[];       -- and the chance of its first side
  v_masks  integer[];       -- sets of athletes still to pair,
  v_totals integer[];       -- the best total of the pairs made so far for each,
  v_paths  bigint[];        -- and those pairs: 5 bits for the second side of each
  v_mask   integer;
  v_at     integer;
  i        integer;
  j        integer;
begin
  select array_agg(x.id order by x.created_at, x.id) into v_ids
  from (
    select q.id, q.created_at
    from participants q
    where exists (select 1 from progress g where g.participant_id = q.id
                    and (g.miles > 0 or g.pushups > 0 or g.situps > 0))
      and not aor_duel_busy(q.id, p_day)
      and not aor_duel_busy(q.id, p_day - 1)
      and not aor_duel_busy(q.id, p_day + 1)
      and aor_now() < aor_day_end(q.id, p_day - 1)
    order by (select count(*) from matchmaker_rounds r where r.sat_out = q.id) desc,
             q.created_at, q.id
    limit c_room
  ) x;

  if coalesce(cardinality(v_ids), 0) < 2 then
    return;
  end if;

  v_count := cardinality(v_ids) + cardinality(v_ids) % 2;

  with scores as materialized (
    select q.id, aor_score(q.id) as score from participants q
  ), past as materialized (
    select d.*, aor_duel_status(d) as now_status from duels d
    where d.source = 'matchmaker'
  ), people as materialized (
    select (u.n - 1)::integer as n, u.id, s.score,
           (h.yes + 1.0) / (h.asked + 1.0) as says_yes,
           h.luck,
           (select count(*) from matchmaker_rounds r where r.sat_out = u.id) as sat_out
    from unnest(v_ids) with ordinality as u (id, n)
    join scores s on s.id = u.id
    cross join lateral (
      select count(*) filter (where m.yes) as yes,
             count(*) filter (where m.yes or m.declined_by = u.id
                              or m.now_status = 'expired') as asked,
             coalesce(sum(2 * m.chance - 1) filter (where m.status = 'accepted'), 0) as luck
      from (
        select d.status, d.now_status, d.declined_by,
               case when d.challenger_id = u.id then d.challenger_yes_at
                    else d.opponent_yes_at end is not null as yes,
               case when d.challenger_id = u.id then d.side_chance
                    else 1 - d.side_chance end as chance
        from past d where u.id in (d.challenger_id, d.opponent_id)
      ) m
    ) h
  ), factors as materialized (
    -- 0.25 is added so that a day off has a logarithm: it counts as far below any day done.
    select p.n, power(0.85, t.today - 1 - g.day::date)::float8 as weight,
           ln(0.25 + aor_work_on(p.id, g.day::date)::float8
              / greatest(aor_duel_target(p.id, g.day::date), 1)) as level
    from people p
    join participants q on q.id = p.id
    cross join config f
    cross join lateral (select aor_local_today(p.id) as today) t
    cross join lateral generate_series(
      greatest(coalesce(q.first_day, f.start_date), f.start_date, t.today - 7)::timestamp,
      (t.today - 1)::timestamp, interval '1 day') as g (day)
  ), days as (
    select n, count(*) as days from factors group by n
  ), chances as materialized (
    select a.n as i, b.n as j,
           (sum(a.weight * b.weight / (1 + exp((b.level - a.level) / 0.15)))
             / sum(a.weight * b.weight) * least(min(da.days), min(db.days)) + 2 * 0.5)
             / (least(min(da.days), min(db.days)) + 2) as chance
    from factors a
    join factors b on a.n < b.n
    join days da on da.n = a.n
    join days db on db.n = b.n
    group by a.n, b.n
  ), overtakes as (
    -- For each pair, whom the winner passes if the first side wins, and if it loses: only
    -- the winner moves, up by the stake (the other side included).
    select x.n as i, y.n as j,
           count(*) filter (where s.id <> x.id
                              and s.score > x.score and s.score < x.score + p_stake) as if_won,
           count(*) filter (where s.id <> y.id
                              and s.score > y.score and s.score < y.score + p_stake) as if_lost
    from people x
    join people y on x.n < y.n
    cross join scores s
    group by x.n, y.n
  ), options as (
    select x.n as i, y.n as j, round(coalesce(c.chance, 0.5)::numeric, 3) as chance,
           x.says_yes * y.says_yes * (
             coalesce(c.chance, 0.5) * o.if_won + (1 - coalesce(c.chance, 0.5)) * o.if_lost
             + 3 * (1 - abs(2 * coalesce(c.chance, 0.5) - 1)))
           - 3 * (2 * coalesce(c.chance, 0.5) - 1) * (x.luck - y.luck)
           - 100 * (
             select count(*) from duels d
             where d.status not in ('cancelled', 'closed')
               and ((d.challenger_id = x.id and d.opponent_id = y.id)
                    or (d.challenger_id = y.id and d.opponent_id = x.id))) as value
    from people x
    join people y on x.n < y.n
    join overtakes o on o.i = x.n and o.j = y.n
    left join chances c on c.i = x.n and c.j = y.n
    union all
    -- The empty seat, which has the last number.
    select x.n, v_count - 1, null, -100 * x.sat_out
    from people x where cardinality(v_ids) % 2 = 1
  )
  select array_agg(1 << o.i order by o.i, o.j), array_agg(1 << o.j order by o.i, o.j),
         array_agg(round(1000 * o.value)::integer order by o.i, o.j),
         array_agg(o.chance order by o.i, o.j)
  into v_lows, v_highs, v_values, v_chance
  from options o;

  -- The lowest athlete still to pair gets each possible partner in turn. Of all the ways to
  -- reach the same set of athletes left, only the best is kept.
  v_masks := array[(1 << v_count) - 1];
  v_totals := array[0];
  v_paths := array[0];

  for step in 1 .. v_count / 2 loop
    if clock_timestamp() > c_start + interval '1 second' then
      raise exception 'matchmaker_too_slow';
    end if;

    select array_agg(b.mask), array_agg(b.total), array_agg(b.path)
    into v_masks, v_totals, v_paths
    from (
      select distinct on (a.mask) a.mask, a.total, a.path
      from (
        select m.mask - w.low - w.high as mask, m.total + w.value as total,
               m.path * 32 + w.high_at as path
        from unnest(v_masks, v_totals, v_paths) as m (mask, total, path)
        join (
          select o.low, o.high, o.value, 32 - position(b'1' in o.high::bit(32)) as high_at
          from unnest(v_lows, v_highs, v_values) as o (low, high, value)
        ) w on w.low = (m.mask & -m.mask) and (m.mask & w.high) <> 0
      ) a
      order by a.mask, a.total desc, a.path
    ) b;
  end loop;

  -- Read the winning pairs back.
  v_mask := (1 << v_count) - 1;

  for step in 1 .. v_count / 2 loop
    i := 0;

    while v_mask & (1 << i) = 0 loop
      i := i + 1;
    end loop;

    j := (v_paths[1] >> (5 * (v_count / 2 - step))) & 31;
    v_mask := v_mask - (1 << i) - (1 << j);

    select o.n into v_at
    from unnest(v_lows, v_highs) with ordinality as o (low, high, n)
    where o.low = 1 << i and o.high = 1 << j;

    side := v_ids[i + 1];
    opponent := v_ids[j + 1];          -- null for the empty seat
    side_chance := v_chance[v_at];
    value := v_values[v_at];
    return next;
  end loop;
end
$$;

-- Makes the round that is open now, if it has not been made yet: there is no scheduler, so
-- the pages and the email jobs call this (get_me, job_roster). A round opens at the start of
-- day - 2 and can be made until the end of day - 1, Central; after that it never is. The
-- lock on its row lets one call make it while the others wait. It never raises: a failure is
-- written to the round and tried again after 10 minutes.
create or replace function public.aor_open_round()
returns void
language plpgsql security definer set search_path = public set lock_timeout = '500ms'
as $$
declare
  v_today date := aor_today();
  v_day   date;
  v_round matchmaker_rounds;
begin
  select r.day into v_day
  from matchmaker_rounds r
  where r.made_at is null and v_today between r.day - 2 and r.day - 1
    and (r.tried_at is null or r.tried_at < aor_now() - interval '10 minutes')
  order by r.day limit 1;

  if v_day is null then
    return;
  end if;

  begin
    select * into v_round from matchmaker_rounds r
    where r.day = v_day and r.made_at is null for update;

    if v_round.day is null then
      return;                                   -- made by another call in the meantime
    end if;

    -- Everyone, so that no duel of that day is agreed while the pairs are being made.
    perform aor_lock_athletes((select array_agg(q.id) from participants q));

    with made as materialized (
      select * from aor_match_pairs(v_day, v_round.stake)
    ), added as (
      insert into duels (challenger_id, opponent_id, day, stake, source, side_chance,
                         created_at)
      select m.side, m.opponent, v_day, v_round.stake, 'matchmaker', m.side_chance, aor_now()
      from made m where m.opponent is not null
    )
    update matchmaker_rounds r
    set made_at = aor_now(), tried_at = null, problem = null,
        athletes = (select count(m.side) + count(m.opponent) from made m),
        pairs = (select count(m.opponent) from made m),
        sat_out = (select m.side from made m where m.opponent is null)
    where r.day = v_day;
  exception
    when lock_not_available then
      null;                                     -- busy: the next call makes it
    when others then
      update matchmaker_rounds set tried_at = aor_now(), problem = sqlerrm where day = v_day;
  end;
exception when others then
  null;                                         -- for example a read-only transaction
end
$$;

-- The big moves of one athlete, as the check-in page reads them (merged into
-- aor_participant_state). On the athlete's own clock:
--   public_id          the athlete's own public id
--   target_day         today's target day (the commitment in effect today, plain table)
--   duel_target        what a duel today measures the athlete against (aor_duel_target)
--   work_points_today  today's work points (plain table, no theme, no bonus)
--   moves_points       net points from big moves so far
--   heist              {used, claimed: {name, public_id, day, day_number, amount} or null,
--                       suffered: [{name, public_id, day, day_number, amount}],
--                       threshold (3 x target_day), work, ready, missing: what is not done
--                       yet among 'log', 'photo', 'work' (or ['closed'] outside the
--                       challenge), targets: [{public_id, name, score, take, hit_today}]
--                       (the athletes ranked above, only when ready)}
--   duels              every duel of the athlete except the challenges still to answer and
--                       the open proposals:
--                       {id, role, opponent: {name, public_id}, day, day_number, stake,
--                       status (pending, accepted, declined, cancelled, expired), answer_by,
--                       source (athlete, matchmaker), said_yes (proposals only: the athlete
--                       had accepted), closed (another duel was agreed for that day),
--                       starts, ends (aor_duel_span), standing: while an accepted duel is
--                       not over {my_work, my_target} (the work in its window so far),
--                       result: null, or once over {outcome: won|lost|tie, my_factor,
--                       their_factor, my_work, my_target, their_work, their_target}}.
--                       Nobody challenged anyone in a proposal: role is 'opponent' for both.
--                       One that the other side declined, or that was closed, is 'cancelled'.
--   incoming_duels     pending challenges to answer: {id, challenger: {name, public_id},
--                       day, day_number, stake, answer_by}
--   duel_proposals     open proposals of the Matchmaker: {id, opponent: {name, public_id},
--                       day, day_number, stake, answer_by, accepted (the athlete said yes
--                       and the other has not answered), other_accepted}
--   duel_days          the days the athlete can challenge someone for: [{day, day_number}],
--                       up to the day before the last
--   wager              {times, percent, amount, goals: {miles, pushups, situps} to reach on
--                       December 31, an activity outside the usual day being null (all null
--                       without a wager), settled (the amount can no longer change),
--                       deadline (December 30, whose points count), locks_at (when it
--                       locks, aor_wager_locks_at), open (can still be set), locked,
--                       said_no (or took it back), usual_day: the same three for
--                       the average so far, never counting December 30 itself, so that it is
--                       the same on December 30 and 31, or null without a day of work,
--                       options: what can be picked, [{times, percent, amount, goals, fits
--                       (can be logged in one day)}], empty once locked, without a usual
--                       day or with too few points to wager, done: the amounts logged on
--                       December 31, from that day on with a wager, reached, photo,
--                       result: null or {won, reached, photo, work}}
--                       goal, work, min_goal and max_amount are from the rules before
--                       December 17, 2026, in work points: only scripts still cached from
--                       then read them.
-- A pending wager is private: only the athlete sees its goals and amount.
create or replace function public.aor_moves_state(p_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg      config;
  v_p        participants;
  v_today    date := aor_local_today(p_id);
  v_phase    text := aor_local_phase(p_id);
  v_target   integer;
  v_work     integer;
  v_score    integer := aor_score(p_id);
  v_checkin  checkins;
  v_heist    heists;
  v_missing  text[] := '{}';
  v_ready    boolean;
  v_wager    record;
  v_locked   boolean;
  v_last_day boolean;         -- their December 31 has started
  v_base     integer;         -- the points a wager is a share of, as they stand
begin
  select * into v_cfg from config;
  select * into v_p from participants where id = p_id;

  v_target := aor_target_day(p_id, v_today);
  v_work := aor_work_on(p_id, v_today);

  select * into v_checkin from checkins where participant_id = p_id and day = v_today;
  select * into v_heist from heists where thief_id = p_id;

  -- ---- Heist: what is still missing today ----
  -- Heists close after the day before the last: the last day has the final wager.
  if v_phase <> 'during' or v_today >= v_cfg.end_date then
    v_missing := array['closed'];
  else
    if v_checkin.participant_id is null then
      v_missing := v_missing || 'log'::text;
    end if;

    if v_checkin.photo_path is null then
      v_missing := v_missing || 'photo'::text;
    end if;

    if v_work < 3 * v_target then
      v_missing := v_missing || 'work'::text;
    end if;
  end if;

  v_ready := v_heist.thief_id is null and cardinality(v_missing) = 0;

  -- ---- Final wager ----
  select * into v_wager from aor_wager_outcome(p_id);
  v_last_day := v_today >= v_cfg.end_date;
  v_locked := aor_now() >= aor_wager_locks_at(p_id);
  v_base := aor_wager_base(p_id);

  return jsonb_build_object(
    'public_id', v_p.public_id,
    'target_day', v_target,
    'duel_target', aor_duel_target(p_id, v_today),
    'work_points_today', v_work,
    'moves_points', (select coalesce(sum(m.points), 0) from aor_move_points(p_id) m)::integer,
    'heist', jsonb_build_object(
      'used', v_heist.thief_id is not null,
      'open', v_phase = 'during' and v_today < v_cfg.end_date,
      'claimed', (
        select jsonb_build_object(
          'name', q.display_name, 'public_id', q.public_id, 'day', v_heist.day,
          'day_number', v_heist.day - v_cfg.start_date + 1, 'amount', v_heist.amount)
        from participants q where q.id = v_heist.victim_id),
      'suffered', coalesce((
        select jsonb_agg(jsonb_build_object(
          'name', q.display_name, 'public_id', q.public_id, 'day', h.day,
          'day_number', h.day - v_cfg.start_date + 1, 'amount', h.amount)
          order by h.created_at)
        from heists h join participants q on q.id = h.thief_id
        where h.victim_id = p_id), '[]'::jsonb),
      'threshold', 3 * v_target,
      'work', v_work,
      'ready', v_ready,
      'missing', to_jsonb(v_missing),
      'targets', case when v_ready then coalesce((
        select jsonb_agg(jsonb_build_object(
          'public_id', t.public_id, 'name', t.display_name, 'score', t.score,
          'take', aor_heist_take(t.score),
          'hit_today', exists (select 1 from heists h
                               where h.victim_id = t.id and h.day = v_today))
          order by t.score desc, lower(t.display_name))
        from (
          select q.id, q.public_id, q.display_name, aor_score(q.id) as score
          from participants q where q.id <> p_id
        ) t
        where t.score > v_score), '[]'::jsonb) end),
    'duels', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', d.id,
        'role', case when d.challenger_id = p_id and d.source = 'athlete'
                     then 'challenger' else 'opponent' end,
        'opponent', jsonb_build_object('name', q.display_name, 'public_id', q.public_id),
        'day', d.day, 'day_number', d.day - v_cfg.start_date + 1, 'stake', d.stake,
        'status', case
          when d.status = 'closed'
            or d.source = 'matchmaker' and d.status = 'declined' and d.declined_by <> p_id
            then 'cancelled'
          else aor_duel_status(d) end,
        'answer_by', d.day - 1,
        'source', d.source,
        'said_yes', case when d.source = 'matchmaker' then
          case when d.challenger_id = p_id then d.challenger_yes_at else d.opponent_yes_at end
            is not null end,
        'closed', d.status = 'closed',
        'starts', (select w.starts from aor_duel_span(d) w),
        'ends', (select w.ends from aor_duel_span(d) w),
        'standing', case when o.is_over is not null and not o.is_over then jsonb_build_object(
          'my_work', case when d.challenger_id = p_id
            then o.challenger_work else o.opponent_work end,
          'my_target', case when d.challenger_id = p_id
            then o.challenger_target else o.opponent_target end) end,
        'result', case when o.is_over then jsonb_build_object(
          'outcome', case when o.winner_id = p_id then 'won'
                          when o.winner_id is null then 'tie' else 'lost' end,
          'my_factor', case when d.challenger_id = p_id
            then aor_factor(o.challenger_work, o.challenger_target)
            else aor_factor(o.opponent_work, o.opponent_target) end,
          'their_factor', case when d.challenger_id = p_id
            then aor_factor(o.opponent_work, o.opponent_target)
            else aor_factor(o.challenger_work, o.challenger_target) end,
          'my_work', case when d.challenger_id = p_id
            then o.challenger_work else o.opponent_work end,
          'my_target', case when d.challenger_id = p_id
            then o.challenger_target else o.opponent_target end,
          'their_work', case when d.challenger_id = p_id
            then o.opponent_work else o.challenger_work end,
          'their_target', case when d.challenger_id = p_id
            then o.opponent_target else o.challenger_target end) end)
        order by d.day, d.created_at)
      from duels d
      join participants q
        on q.id = case when d.challenger_id = p_id then d.opponent_id else d.challenger_id end
      left join lateral aor_duel_outcome(d.id) o on true
      where p_id in (d.challenger_id, d.opponent_id)
        and not ((d.opponent_id = p_id or d.source = 'matchmaker')
                 and aor_duel_status(d) = 'pending')
    ), '[]'::jsonb),
    'incoming_duels', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', d.id,
        'challenger', jsonb_build_object('name', q.display_name, 'public_id', q.public_id),
        'day', d.day, 'day_number', d.day - v_cfg.start_date + 1, 'stake', d.stake,
        'answer_by', d.day - 1)
        order by d.day, d.created_at)
      from duels d join participants q on q.id = d.challenger_id
      where d.opponent_id = p_id and d.source = 'athlete' and aor_duel_status(d) = 'pending'
    ), '[]'::jsonb),
    'duel_proposals', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', d.id,
        'opponent', jsonb_build_object('name', q.display_name, 'public_id', q.public_id),
        'day', d.day, 'day_number', d.day - v_cfg.start_date + 1, 'stake', d.stake,
        'answer_by', d.day - 1,
        'accepted', case when d.challenger_id = p_id then d.challenger_yes_at
                         else d.opponent_yes_at end is not null,
        'other_accepted', case when d.challenger_id = p_id then d.opponent_yes_at
                               else d.challenger_yes_at end is not null)
        order by d.day, d.created_at)
      from duels d
      join participants q
        on q.id = case when d.challenger_id = p_id then d.opponent_id else d.challenger_id end
      where p_id in (d.challenger_id, d.opponent_id) and d.source = 'matchmaker'
        and aor_duel_status(d) = 'pending'
    ), '[]'::jsonb),
    'duel_days', coalesce((
      select jsonb_agg(jsonb_build_object(
        'day', g.day::date, 'day_number', g.day::date - v_cfg.start_date + 1) order by g.day)
      from generate_series(greatest(v_today + 2, v_cfg.start_date)::timestamp,
                           (v_cfg.end_date - 1)::timestamp, interval '1 day') as g (day)
      where not aor_duel_busy(p_id, g.day::date)
    ), '[]'::jsonb),
    'wager', jsonb_build_object(
      'times', v_wager.times,
      'percent', aor_wager_percent(v_wager.times),
      'amount', v_wager.amount,
      'goals', v_wager.goals,
      'goal', v_wager.goal,
      'settled', aor_now() >= (select max(aor_day_end(q.id, v_cfg.end_date - 1))
                               from participants q),
      'usual_day', (select aor_amounts_json(u.miles, u.pushups, u.situps)
                    from aor_wager_goals(p_id, least(v_today, v_cfg.end_date - 1), 1) u),
      'options', case when v_locked or aor_wager_stake(v_base, 2) < 1 then '[]'::jsonb else
        coalesce((
          select jsonb_agg(jsonb_build_object(
            'times', t.times, 'percent', aor_wager_percent(t.times),
            'amount', aor_wager_stake(v_base, t.times),
            'goals', aor_amounts_json(o.miles, o.pushups, o.situps), 'fits', o.fits)
            order by t.times)
          from unnest(array[2, 3, 4, 5, 7, 10, 15]) as t (times)
          cross join lateral
            aor_wager_goals(p_id, least(v_today, v_cfg.end_date - 1), t.times) o
          where num_nonnulls(o.miles, o.pushups, o.situps) > 0), '[]'::jsonb) end,
      'done', case when v_last_day then v_wager.done end,
      'reached', case when v_last_day then v_wager.reached end,
      'min_goal', 2 * aor_target_day(p_id, v_cfg.end_date),
      'max_amount', greatest(floor(0.15 * v_score), 0)::integer,
      'deadline', v_cfg.end_date - 1,
      'locks_at', aor_wager_locks_at(p_id),
      'open', not v_locked,
      'locked', v_locked,
      'said_no', exists (select 1 from wager_declines n where n.participant_id = p_id),
      'work', case when v_last_day then aor_work_on(p_id, v_cfg.end_date) end,
      'photo', case when v_last_day then exists (
        select 1 from checkins k where k.participant_id = p_id and k.day = v_cfg.end_date
          and k.photo_path is not null) end,
      'result', case when v_wager.is_over then jsonb_build_object(
        'won', v_wager.won, 'reached', v_wager.reached, 'photo', v_wager.photo,
        'work', aor_work_on(p_id, v_cfg.end_date)) end)
  );
end
$$;

-- Everything the check-in page needs to know about one athlete. The day, the phase, the
-- time left, the check-in and the progress are on the athlete's own clock. The big moves
-- are in aor_moves_state. What wins a duel and how to pass people come apart, from
-- my_hints, so that they never slow this down.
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
    'song', v_checkin.song,
    'points', jsonb_array_length(v_days),
    'streak', aor_streak(p_id),
    'rank', aor_rank(p_id),
    'days_done', v_days,
    'days_missed', v_missed,
    'has_pin', v_p.pin_hash is not null,
    'first_day_number', v_first - v_cfg.start_date + 1,
    'possible_days', v_cfg.end_date - v_first + 1,
    'total', (select count(*) from participants)
  ) || aor_moves_state(p_id);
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

  perform aor_open_round();
  perform aor_freeze();

  return aor_participant_state(v_id);
end
$$;

-- The hints of the check-in and Duels pages, asked for on their own after the state, so that
-- logging in and logging never wait on them: {plans: {<duel id>: plan} for the athlete's
-- duels that are on now (aor_duel_plan), pass: how to move up the leaderboard (aor_pass)}.
-- Raises unknown_token.
create or replace function public.my_hints(p_token text)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  v_id uuid;
begin
  select id into v_id from participants where token = p_token;

  if v_id is null then
    raise exception 'unknown_token';
  end if;

  return jsonb_build_object(
    'plans', coalesce((
      select jsonb_object_agg(d.id::text, x.plan)
      from duels d
      cross join lateral (select aor_duel_plan(d, v_id) as plan) x
      where v_id in (d.challenger_id, d.opponent_id) and d.status = 'accepted'
        and d.day between aor_today() - 1 and aor_today() + 1
        and x.plan is not null), '{}'::jsonb),
    'pass', aor_pass(v_id));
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
  v_before   progress;
  v_after    progress;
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

  -- Lock the day's row first, so that what was raised can be written to progress_log.
  insert into progress (participant_id, day) values (v_p.id, v_today)
  on conflict (participant_id, day) do nothing;

  select * into v_before from progress
  where participant_id = v_p.id and day = v_today
  for update;

  update progress
  set miles = greatest(miles, coalesce(v_cur.miles, 0)),
      pushups = greatest(pushups, coalesce(v_cur.pushups, 0)),
      situps = greatest(situps, coalesce(v_cur.situps, 0)),
      updated_at = now()
  where participant_id = v_p.id and day = v_today
  returning * into v_after;

  insert into progress_log (participant_id, day, at, activity, amount, total)
  select v_p.id, v_today, aor_now(), c.activity, c.total - c.before, c.total
  from (values ('miles', v_before.miles, v_after.miles),
               ('pushups', v_before.pushups::numeric, v_after.pushups::numeric),
               ('situps', v_before.situps::numeric, v_after.situps::numeric))
       as c (activity, before, total)
  where c.total <> c.before;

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
  v_before    numeric;       -- the activity's total before this change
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

  v_before := case p_activity
    when 'miles' then v_done.miles
    when 'pushups' then v_done.pushups
    else v_done.situps
  end;
  v_total := greatest(p_amount + v_before, 0);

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

  if v_total <> v_before then
    insert into progress_log (participant_id, day, at, activity, amount, total)
    values (v_p.id, v_today, aor_now(), p_activity, v_total - v_before, v_total);
  end if;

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

-- A day's song in the form it is stored, or null (SQL or JSON null) to clear it. The page
-- sends a track found with Apple's public iTunes Search API. Exactly these keys, else
-- bad_song:
--   provider         'itunes'
--   track_id         the track's id, a positive whole number
--   title, artist    one line each, 1 to 200 characters (whitespace collapsed)
--   artwork_url      https on a host under mzstatic.com
--   preview_url      https on a host under apple.com (audio-ssl.itunes.apple.com), the
--                    30-second preview
--   apple_music_url  https on music.apple.com or itunes.apple.com (the track's page)
--   start_sec        where the 15 seconds start within the preview: 0 to 15 seconds,
--                    kept to a tenth of a second
-- Each URL is at most 500 characters, with no spaces, quotes or angle brackets.
create or replace function public.aor_clean_song(p_song jsonb)
returns jsonb
language plpgsql immutable set search_path = public
as $$
declare
  v_keys   constant text[] := array['provider', 'track_id', 'title', 'artist', 'artwork_url',
                                    'preview_url', 'apple_music_url', 'start_sec'];
  v_texts  constant text[] := array['provider', 'title', 'artist', 'artwork_url',
                                    'preview_url', 'apple_music_url'];
  v_path   constant text := '/[^[:space:][:cntrl:]"''<>\\`]*$';
  v_title  text;
  v_artist text;
  v_start  numeric;
begin
  if p_song is null or jsonb_typeof(p_song) = 'null' then
    return null;
  end if;

  if jsonb_typeof(p_song) <> 'object' or not p_song ?& v_keys
     or exists (select 1 from jsonb_object_keys(p_song) k where k <> all (v_keys)) then
    raise exception 'bad_song';
  end if;

  if exists (select 1 from unnest(v_texts) k where jsonb_typeof(p_song->k) <> 'string')
     or jsonb_typeof(p_song->'track_id') <> 'number'
     or jsonb_typeof(p_song->'start_sec') <> 'number' then
    raise exception 'bad_song';
  end if;

  if p_song->>'provider' <> 'itunes' or p_song->>'track_id' !~ '^[1-9][0-9]{0,17}$' then
    raise exception 'bad_song';
  end if;

  v_title := btrim(regexp_replace(p_song->>'title', '\s+', ' ', 'g'));
  v_artist := btrim(regexp_replace(p_song->>'artist', '\s+', ' ', 'g'));
  if char_length(v_title) not between 1 and 200 or v_title ~ '[[:cntrl:]]'
     or char_length(v_artist) not between 1 and 200 or v_artist ~ '[[:cntrl:]]' then
    raise exception 'bad_song';
  end if;

  if char_length(p_song->>'artwork_url') > 500
     or char_length(p_song->>'preview_url') > 500
     or char_length(p_song->>'apple_music_url') > 500
     or p_song->>'artwork_url' !~ ('^https://([a-z0-9-]+\.)+mzstatic\.com' || v_path)
     or p_song->>'preview_url' !~ ('^https://([a-z0-9-]+\.)+apple\.com' || v_path)
     or p_song->>'apple_music_url' !~ ('^https://(music|itunes)\.apple\.com' || v_path) then
    raise exception 'bad_song';
  end if;

  v_start := (p_song->>'start_sec')::numeric;
  if v_start < 0 or v_start > 15 then
    raise exception 'bad_song';
  end if;

  return jsonb_build_object(
    'provider', 'itunes',
    'track_id', (p_song->>'track_id')::bigint,
    'title', v_title,
    'artist', v_artist,
    'artwork_url', p_song->>'artwork_url',
    'preview_url', p_song->>'preview_url',
    'apple_music_url', p_song->>'apple_music_url',
    'start_sec', round(v_start, 1));
end
$$;

-- Choose, change or clear (null) the song of the athlete's own current day, once that day
-- is logged, with or without a photo. Same rules as set_note. Errors: unknown_token,
-- not_started, challenge_over, bad_song (see aor_clean_song), not_logged.
create or replace function public.set_song(p_token text, p_song jsonb)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_p     participants;
  v_phase text;
  v_song  jsonb;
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

  v_song := aor_clean_song(p_song);

  update checkins set song = v_song
  where participant_id = v_p.id and day = aor_local_today(v_p.id);

  if not found then
    raise exception 'not_logged';
  end if;

  return aor_participant_state(v_p.id);
end
$$;

-- -------------------------------------------------------------------------------------
-- Big moves (see aor_moves_state for what the page reads back). Every call returns the
-- athlete's state. Athletes are named by their public_id, never by name.
-- -------------------------------------------------------------------------------------

-- Locks the participant rows of the athletes given (ordered by id, so that two calls that
-- lock the same two athletes never wait on each other in a circle). Used where two people
-- could race: two heists on one victim, two challenges for one day.
create or replace function public.aor_lock_athletes(p_ids uuid[])
returns void
language sql security definer set search_path = public
as $$
  select null from (
    select q.id from participants q where q.id = any (p_ids) order by q.id for update
  ) locked
$$;

-- Pull the heist: once per athlete, on their own current day, up to the day before the last
-- (the last day has the final wager). Allowed when today is logged, today's check-in has a
-- photo and today's work points are at least 3 times today's target day. Takes 10% of the
-- victim's current score (rounded) from an athlete ranked strictly above. Nobody is hit by
-- more than one heist on one date (the thief's day).
-- Errors: not_started, challenge_over, heist_closed, heist_used, heist_not_ready,
-- unknown_athlete, not_above, victim_hit_today.
create or replace function public.claim_heist(p_token text, p_victim uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_p       participants;
  v_victim  participants;
  v_today   date;
  v_phase   text;
  v_checkin checkins;
  v_amount  integer;
  v_detail  text;
begin
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  select * into v_victim from participants where public_id = p_victim;

  -- The thief and the victim, so that the scores and the heists stay put until the end.
  perform aor_lock_athletes(array[v_p.id, v_victim.id]);

  v_today := aor_local_today(v_p.id);
  v_phase := aor_local_phase(v_p.id);

  if v_phase = 'before' then
    raise exception 'not_started';
  end if;

  if v_phase = 'after' then
    raise exception 'challenge_over';
  end if;

  if v_today >= (select end_date from config) then
    raise exception 'heist_closed';
  end if;

  if exists (select 1 from heists where thief_id = v_p.id) then
    raise exception 'heist_used';
  end if;

  select * into v_checkin from checkins where participant_id = v_p.id and day = v_today;

  if v_checkin.participant_id is null or v_checkin.photo_path is null
     or aor_work_on(v_p.id, v_today) < 3 * aor_target_day(v_p.id, v_today) then
    raise exception 'heist_not_ready';
  end if;

  if v_victim.id is null then
    raise exception 'unknown_athlete';
  end if;

  if v_victim.id = v_p.id or aor_score(v_victim.id) <= aor_score(v_p.id) then
    raise exception 'not_above';
  end if;

  if exists (select 1 from heists where victim_id = v_victim.id and day = v_today) then
    raise exception 'victim_hit_today';
  end if;

  v_amount := aor_heist_take(aor_score(v_victim.id));

  begin
    insert into heists (thief_id, victim_id, day, amount, created_at)
    values (v_p.id, v_victim.id, v_today, v_amount, aor_now());
  exception when unique_violation then
    get stacked diagnostics v_detail = constraint_name;
    raise exception '%', case when v_detail = 'heists_pkey' then 'heist_used'
                              else 'victim_hit_today' end;
  end;

  return aor_participant_state(v_p.id);
end
$$;

-- Challenge an athlete to a duel on day p_day for a stake of 100, 200 or 300 points. The day
-- is at least two days after the challenger's own current day and before the last day (the
-- last day has the final wager, from December 2026). Neither athlete may already have a pending challenge or an accepted duel on that day;
-- an open proposal of the Matchmaker does not count.
-- Errors: challenge_over, unknown_athlete (no such athlete, or oneself), bad_stake, bad_day,
-- busy_day.
create or replace function public.challenge_duel(
  p_token text, p_opponent uuid, p_day date, p_stake integer
)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg      config;
  v_p        participants;
  v_opponent participants;
  v_today    date;
begin
  select * into v_cfg from config;
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  v_today := aor_local_today(v_p.id);

  if v_today > v_cfg.end_date then
    raise exception 'challenge_over';
  end if;

  select * into v_opponent from participants where public_id = p_opponent;

  if v_opponent.id is null or v_opponent.id = v_p.id then
    raise exception 'unknown_athlete';
  end if;

  if p_stake is null or p_stake not in (100, 200, 300) then
    raise exception 'bad_stake';
  end if;

  if p_day is null or p_day < v_today + 2 or p_day < v_cfg.start_date
     or p_day >= v_cfg.end_date
     or aor_now() >= aor_day_end(v_opponent.id, p_day - 1) then
    raise exception 'bad_day';
  end if;

  -- Both athletes, so that two challenges for the same day cannot both get through.
  perform aor_lock_athletes(array[v_p.id, v_opponent.id]);

  if aor_duel_busy(v_p.id, p_day) or aor_duel_busy(v_opponent.id, p_day) then
    raise exception 'busy_day';
  end if;

  insert into duels (challenger_id, opponent_id, day, stake, created_at)
  values (v_p.id, v_opponent.id, p_day, p_stake, aor_now());

  return aor_participant_state(v_p.id);
end
$$;

-- Accept (p_accept true) or decline a challenge, or a proposal of the Matchmaker. Only the
-- opponent can answer a challenge. Either side answers a proposal, once; it is accepted when
-- both have said yes, and a no from either ends it. The window closes at the end of the day
-- before the duel day on their own clock.
-- When a duel is agreed, whatever else was still open for one of the two on that day is
-- closed: one duel per person per day.
-- Errors: unknown_duel (no such duel, or not theirs to answer), not_pending, too_late,
-- busy_day.
create or replace function public.respond_duel(p_token text, p_duel uuid, p_accept boolean)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_p      participants;
  v_duel   duels;
  v_pair   uuid[];
  v_agreed boolean;
begin
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  select * into v_duel from duels where id = p_duel;

  if v_duel.id is null
     or not (v_duel.opponent_id = v_p.id
             or v_duel.source = 'matchmaker' and v_duel.challenger_id = v_p.id) then
    raise exception 'unknown_duel';
  end if;

  -- Both athletes first and the duel next, so that two answers for one day take turns.
  v_pair := array[v_duel.challenger_id, v_duel.opponent_id];
  perform aor_lock_athletes(v_pair);
  select * into v_duel from duels where id = p_duel for update;

  if v_duel.id is null then
    raise exception 'unknown_duel';
  end if;

  if v_duel.status <> 'pending'
     or (v_duel.challenger_id = v_p.id and v_duel.challenger_yes_at is not null)
     or (v_duel.opponent_id = v_p.id and v_duel.opponent_yes_at is not null) then
    raise exception 'not_pending';
  end if;

  if aor_duel_status(v_duel) = 'expired' then
    raise exception 'too_late';
  end if;

  if not coalesce(p_accept, false) then
    update duels
    set status = 'declined', declined_by = v_p.id, responded_at = aor_now()
    where id = v_duel.id;

    return aor_participant_state(v_p.id);
  end if;

  if exists (select 1 from duels d
             where d.day = v_duel.day and d.status = 'accepted'
               and (d.challenger_id = any (v_pair) or d.opponent_id = any (v_pair))) then
    raise exception 'busy_day';
  end if;

  v_agreed := v_duel.source = 'athlete' or v_duel.challenger_yes_at is not null
              or v_duel.opponent_yes_at is not null;

  update duels
  set challenger_yes_at = case when source = 'matchmaker' and challenger_id = v_p.id
                               then aor_now() else challenger_yes_at end,
      opponent_yes_at = case when source = 'matchmaker' and opponent_id = v_p.id
                             then aor_now() else opponent_yes_at end,
      status = case when v_agreed then 'accepted' else status end,
      responded_at = case when v_agreed then aor_now() end
  where id = v_duel.id;

  -- In the order of their ids, so that two answers closing the same duels do not block
  -- each other.
  if v_agreed then
    update duels set status = 'closed', responded_at = aor_now()
    where id in (
      select d.id from duels d
      where d.day = v_duel.day and d.id <> v_duel.id and aor_duel_status(d) = 'pending'
        and (d.challenger_id = any (v_pair) or d.opponent_id = any (v_pair))
      order by d.id for update);
  end if;

  return aor_participant_state(v_p.id);
end
$$;

-- Take back a challenge that has not been answered yet. Only the challenger can; nobody can
-- take back a proposal of the Matchmaker.
-- Errors: unknown_duel, not_pending (answered, cancelled, closed or expired).
create or replace function public.cancel_duel(p_token text, p_duel uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_p    participants;
  v_duel duels;
begin
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  select * into v_duel from duels where id = p_duel for update;

  if v_duel.id is null or v_duel.challenger_id <> v_p.id or v_duel.source <> 'athlete' then
    raise exception 'unknown_duel';
  end if;

  if aor_duel_status(v_duel) <> 'pending' then
    raise exception 'not_pending';
  end if;

  update duels set status = 'cancelled', responded_at = aor_now() where id = v_duel.id;

  return aor_participant_state(v_p.id);
end
$$;

-- Set or change the final wager, until 10 AM on December 31 on the athlete's own clock.
-- p_times: 2, 3, 4, 5, 7, 10 or 15 times their usual day. The amounts to reach are worked
-- out now and stay; the points at stake follow from p_times (aor_wager_outcome).
-- Errors: wager_locked, bad_times, no_usual_day (no finished day with work logged),
-- no_points (too few to wager any), goal_too_high (more than can be logged in one day).
drop function if exists public.set_wager(text, integer, integer);

create or replace function public.set_wager(p_token text, p_times integer)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg   config;
  v_p     participants;
  v_today date;
  v_goals record;
begin
  select * into v_cfg from config;
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  if aor_now() >= aor_wager_locks_at(v_p.id) then
    raise exception 'wager_locked';
  end if;

  -- The same usual day on December 31 as on December 30.
  v_today := least(aor_local_today(v_p.id), v_cfg.end_date - 1);

  if p_times is null or p_times not in (2, 3, 4, 5, 7, 10, 15) then
    raise exception 'bad_times';
  end if;

  select * into v_goals from aor_wager_goals(v_p.id, v_today, p_times);

  if num_nonnulls(v_goals.miles, v_goals.pushups, v_goals.situps) = 0 then
    raise exception 'no_usual_day';
  end if;

  if aor_wager_stake(aor_wager_base(v_p.id), 2) < 1 then
    raise exception 'no_points';
  end if;

  if not v_goals.fits then
    raise exception 'goal_too_high';
  end if;

  insert into wagers (participant_id, times, goal_miles, goal_pushups, goal_situps, updated_at)
  values (v_p.id, p_times, v_goals.miles, v_goals.pushups, v_goals.situps, aor_now())
  on conflict (participant_id) do update
    set times = excluded.times, goal_miles = excluded.goal_miles,
        goal_pushups = excluded.goal_pushups, goal_situps = excluded.goal_situps,
        updated_at = excluded.updated_at;

  delete from wager_declines where participant_id = v_p.id;

  return aor_participant_state(v_p.id);
end
$$;

-- Remove the final wager, or say no to one, until 10 AM on December 31 on the athlete's own
-- clock. The check-in page then stops asking. Errors: wager_locked.
create or replace function public.clear_wager(p_token text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_p participants;
begin
  select * into v_p from participants where token = p_token;

  if v_p.id is null then
    raise exception 'unknown_token';
  end if;

  if aor_now() >= aor_wager_locks_at(v_p.id) then
    raise exception 'wager_locked';
  end if;

  delete from wagers where participant_id = v_p.id;

  insert into wager_declines (participant_id, declined_at) values (v_p.id, aor_now())
  on conflict (participant_id) do nothing;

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

  perform aor_freeze();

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
-- photos lists the logged days with a photo, a note or a song (photo_path, note and song may
-- each be null), newest first, each with the athlete's public_id and the day's work
-- ({miles, pushups, situps}).
-- Big moves: score includes them; each row has public_id (to name a heist target or a duel
-- opponent) and moves (net points from big moves); each day of daily_scores has moves, and
-- its score includes them, on the day they happened for both athletes. The top-level moves
-- feed, newest day first, lists every heist {kind: 'heist', day, day_number, thief,
-- thief_id, victim, victim_id, amount}, every accepted duel {kind: 'duel', day, day_number,
-- challenger, challenger_id, opponent, opponent_id, stake, over, and once over: winner,
-- winner_id (null on a tie), challenger_factor, opponent_factor} and every final wager
-- once it is resolved {kind: 'wager', day, day_number, name, public_id, times, amount, won,
-- goal (only for scripts from before December 17, 2026)}, unless there was nothing left to win
-- or lose.
-- Challenges that were not accepted and wagers still pending never appear.
-- The whole leaderboard, computed afresh: leaderboard() serves it, kept for up to 30 seconds.
create or replace function public.aor_leaderboard_build()
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg      config;
  v_today    date;         -- Central
  v_athletes jsonb;
  v_photos   jsonb;
  v_moves    jsonb;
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
           w.moves,
           p.public_id,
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
      select coalesce(sum(x.work + x.bonus + x.moves), 0)::integer as score,
             coalesce(sum(x.bonus), 0)::integer as bonus,
             coalesce(sum(x.moves), 0)::integer as moves,
             coalesce(jsonb_agg(jsonb_build_object(
               'day_number', x.day - v_cfg.start_date + 1,
               'score', x.work + x.bonus + x.moves, 'bonus', x.bonus, 'moves', x.moves)
               order by x.day)
               filter (where x.work + x.bonus > 0 or x.moves <> 0), '[]'::jsonb) as daily_scores
      from (
        -- Work and bonuses, and the big moves on the day they happened.
        select y.day, sum(y.work)::integer as work, sum(y.bonus)::integer as bonus,
               sum(y.moves)::integer as moves
        from (
          select a.day, a.work, a.bonus, 0 as moves from aor_daily(p.id) a
          union all
          select m.day, 0, 0, m.points from aor_move_points(p.id) m
        ) y
        group by y.day
      ) x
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
    select p.display_name as name, p.public_id, k.day,
           k.day - v_cfg.start_date + 1 as day_number,
           k.photo_path, k.note, k.song, k.logged_at,
           jsonb_build_object(
             'miles', coalesce(g.miles, 0), 'pushups', coalesce(g.pushups, 0),
             'situps', coalesce(g.situps, 0)) as work
    from checkins k
    join participants p on p.id = k.participant_id
    left join progress g on g.participant_id = k.participant_id and g.day = k.day
    where k.photo_path is not null or k.note is not null or k.song is not null
    order by k.day desc, k.logged_at desc
    limit 400
  ) f;

  select coalesce(jsonb_agg(e.item order by e.day desc, e.at desc), '[]')
  into v_moves
  from (
    select h.day, h.created_at as at, jsonb_build_object(
             'kind', 'heist', 'day', h.day, 'day_number', h.day - v_cfg.start_date + 1,
             'thief', t.display_name, 'thief_id', t.public_id,
             'victim', v.display_name, 'victim_id', v.public_id, 'amount', h.amount) as item
    from heists h
    join participants t on t.id = h.thief_id
    join participants v on v.id = h.victim_id
    union all
    select d.day, coalesce(d.responded_at, d.created_at), jsonb_build_object(
             'kind', 'duel', 'day', d.day, 'day_number', d.day - v_cfg.start_date + 1,
             'challenger', c.display_name, 'challenger_id', c.public_id,
             'opponent', q.display_name, 'opponent_id', q.public_id, 'stake', d.stake,
             'over', o.is_over,
             'winner', w.display_name, 'winner_id', w.public_id,
             'challenger_factor', case when o.is_over
               then aor_factor(o.challenger_work, o.challenger_target) end,
             'opponent_factor', case when o.is_over
               then aor_factor(o.opponent_work, o.opponent_target) end)
    from duels d
    join participants c on c.id = d.challenger_id
    join participants q on q.id = d.opponent_id
    cross join lateral aor_duel_outcome(d.id) o
    left join participants w on w.id = o.winner_id
    union all
    select v_cfg.end_date, aor_day_end(p.id, v_cfg.end_date), jsonb_build_object(
             'kind', 'wager', 'day', v_cfg.end_date,
             'day_number', v_cfg.end_date - v_cfg.start_date + 1,
             'name', p.display_name, 'public_id', p.public_id,
             'times', o.times, 'goal', o.goal, 'amount', o.amount, 'won', o.won)
    from participants p
    cross join lateral aor_wager_outcome(p.id) o
    where o.is_over and o.amount > 0
  ) e;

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
    'photos', v_photos,
    'moves', v_moves
  );
end
$$;

-- The whole leaderboard worked out afresh, without the memo, for checks: always equal to
-- aor_leaderboard_build(). aor.memo is 'off' while it works, then back to what it was.
create or replace function public.aor_leaderboard_build_fresh()
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_memo  text := current_setting('aor.memo', true);
  v_board jsonb;
begin
  perform set_config('aor.memo', 'off', true);
  v_board := aor_leaderboard_build();
  perform set_config('aor.memo', coalesce(v_memo, ''), true);
  return v_board;
end
$$;

-- The leaderboard (public). The last answer is served again while nothing it reads has
-- changed (aor_data_version) and it is under 30 seconds old on the database clock; the
-- fields that follow the clock alone (phase, today, the countdown, today's rule, whether
-- sign-up is open) are always fresh. A change that comes from the clock alone, such as a
-- duel window closing, shows within 30 seconds.
create or replace function public.leaderboard()
returns jsonb
language plpgsql volatile security definer set search_path = public
as $$
declare
  v_cfg     config;
  v_now     timestamptz := aor_now();
  v_today   date := aor_today();
  v_version bigint;
  v_body    jsonb;
begin
  select * into v_cfg from config;
  select last_value into v_version from aor_data_version;

  select c.body into v_body
  from board_cache c
  where c.id = 1 and c.version = v_version
    and c.computed_at <= v_now and c.computed_at > v_now - interval '30 seconds';

  if v_body is null then
    perform aor_freeze();
    v_body := aor_leaderboard_build();
    insert into board_cache (id, version, computed_at, body)
    values (1, v_version, v_now, v_body)
    on conflict (id) do update
      set version = excluded.version, computed_at = excluded.computed_at, body = excluded.body;
  end if;

  return v_body || jsonb_build_object(
    'phase', aor_phase(),
    'today', v_today,
    'day_number', v_today - v_cfg.start_date + 1,
    'seconds_left', aor_seconds_left(),
    'today_rule', case when aor_phase() = 'during' then aor_rule_json(v_today) end,
    'signup_open', v_today <= v_cfg.signup_deadline,
    'signup_deadline', v_cfg.signup_deadline);
end
$$;

-- The duels, followed tap by tap, for the Duels page (public, like the leaderboard). Every
-- accepted duel, newest day first:
--   {id, day, day_number, stake, source, started, over, winner_id (the winner's public_id,
--    null until the duel is over and on a tie), window: {starts, ends} (the shared window,
--    aor_duel_window, from December 20) or null,
--    sides: [challenger, opponent], each {name, public_id, tz, starts, ends (the window, or
--      before December 20 their own duel day), target (their duel target, aor_duel_target),
--      work (their duel work so far, aor_duel_work), done {miles, pushups, situps} (what
--      counts so far: logged in the window, or their totals of the day before December 20)},
--    events: every change to either side's progress that counts (in the window, or on the
--      duel day before December 20), in order, [{at, side (0 challenger, 1 opponent),
--      activity, amount, work (that side's duel work after it)}], or null for a duel day
--      from before progress_log was kept}.
-- A side's factor is work / target, as in aor_duel_outcome. now is the database clock.
create or replace function public.duel_tracker()
returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'now', aor_now(),
    'duels', coalesce((
      select jsonb_agg(x.item order by x.day desc, x.at)
      from (
        select d.day, coalesce(d.responded_at, d.created_at) as at, jsonb_build_object(
                 'id', d.id, 'day', d.day, 'day_number', d.day - f.start_date + 1,
                 'stake', d.stake, 'source', d.source, 'started', s.started,
                 'over', o.is_over, 'winner_id', w.public_id,
                 'window', case when win.starts is not null then jsonb_build_object(
                   'starts', win.starts, 'ends', win.ends) end,
                 'sides', s.sides, 'events', e.events) as item
        from duels d
        cross join config f
        cross join lateral aor_duel_outcome(d.id) o
        left join participants w on w.id = o.winner_id
        left join lateral aor_duel_window(d.challenger_id, d.opponent_id, d.day) win on true
        cross join lateral (
          select jsonb_agg(jsonb_build_object(
                   'name', p.display_name, 'public_id', p.public_id,
                   'tz', aor_zone(p.id, d.day),
                   'starts', coalesce(win.starts, aor_day_end(p.id, d.day - 1)),
                   'ends', coalesce(win.ends, aor_day_end(p.id, d.day)),
                   'target', aor_duel_target(p.id, d.day), 'work', aor_duel_work(d, p.id),
                   'done', case when win.starts is not null then (
                       select jsonb_build_object('miles', a.miles, 'pushups', a.pushups,
                                                 'situps', a.situps)
                       from aor_window_amounts(p.id, d.day, win.starts, win.ends) a)
                     else jsonb_build_object('miles', coalesce(g.miles, 0),
                       'pushups', coalesce(g.pushups, 0), 'situps', coalesce(g.situps, 0)) end)
                   order by v.side) as sides,
                 bool_or(aor_now() >= coalesce(win.starts, aor_day_end(p.id, d.day - 1)))
                   as started
          from (values (0, d.challenger_id), (1, d.opponent_id)) as v (side, id)
          join participants p on p.id = v.id
          left join progress g on g.participant_id = p.id and g.day = d.day
        ) s
        cross join lateral (
          -- The play by play is kept from December 19, 2026, the first duel day after
          -- progress_log was added.
          select case when d.day >= date '2026-12-19' then coalesce(jsonb_agg(
                   jsonb_build_object(
                     'at', l.at, 'side', v.side, 'activity', l.activity, 'amount', l.amount,
                     'work', aor_day_score(r.miles, r.pushups::integer, r.situps::integer))
                   order by l.at, l.id), '[]'::jsonb) end as events
          from (values (0, d.challenger_id), (1, d.opponent_id)) as v (side, id)
          join progress_log l on l.participant_id = v.id and l.day = d.day
            and (win.starts is null or (l.at >= win.starts and l.at < win.ends))
          cross join lateral (
            -- What counts of each activity right after this change: its total, less its
            -- total when the window opened.
            select greatest(coalesce(max(m.total) filter (where m.activity = 'miles'), 0)
                            - coalesce(max(m.base) filter (where m.activity = 'miles'), 0), 0)
                     as miles,
                   greatest(coalesce(max(m.total) filter (where m.activity = 'pushups'), 0)
                            - coalesce(max(m.base) filter (where m.activity = 'pushups'), 0), 0)
                     as pushups,
                   greatest(coalesce(max(m.total) filter (where m.activity = 'situps'), 0)
                            - coalesce(max(m.base) filter (where m.activity = 'situps'), 0), 0)
                     as situps
            from (
              select distinct on (k.activity) k.activity, k.total,
                     case when win.starts is null then 0
                          else aor_total_before(l.participant_id, l.day, k.activity,
                                                win.starts) end as base
              from progress_log k
              where k.participant_id = l.participant_id and k.day = l.day and k.id <= l.id
              order by k.activity, k.id desc
            ) m
          ) r
        ) e
        where d.status = 'accepted'
      ) x), '[]'::jsonb)
  )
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
-- Big moves, for the emails:
--   yesterday_moves: [{kind: 'heist_made' | 'heist_suffered', other, amount, day}] for the
--     heists made during the athlete's previous day (their clock), and [{kind: 'duel',
--     other, stake, outcome: won | lost | tie, day}] for the duel of their previous day once
--     it is over; a duel of the day before that is added when it was only decided after
--     7:00 AM of the previous day (an opponent far to the west), so that it is told once.
--   today_duel: {other, stake, day, starts, ends (aor_duel_span: from December 20 the
--     shared window)} for an accepted duel on their current day, or null.
--   incoming_duels: [{other, day, stake, answer_by}], the challenges still to answer.
--   duel_proposals: [{other, day, stake, answer_by, other_accepted}], the proposals of the
--     Matchmaker still to answer.
--   has_wager: whether a final wager is set.
--   wager_declined: whether they said no to one (wager_declines).
--   wager_result: {won, amount} once it counts (aor_wager_outcome: a win at once, a loss when
--     their December 31 is over), otherwise null (also when there was nothing left to win or
--     lose).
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

  perform aor_open_round();
  perform aor_freeze();

  -- Every score is worked out once and ranked here: calling aor_rank for each athlete would
  -- work out everyone's score again every time, and run into the 3 s limit of the API.
  with scores as materialized (
    select q.id, aor_score(q.id) as score from participants q
  ), places as materialized (
    select c.id, c.score, rank() over (order by c.score desc)::integer as rank from scores c
  )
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
           w.score,
           aor_rule_work(l.today, g.miles, g.pushups, g.situps) + aor_bonus_on(p.id, l.today)
             as score_today,
           aor_rule_json(l.today) as today_rule,
           w.rank,
           s.first_day - v_cfg.start_date + 1 as first_day_number,
           v_cfg.end_date - s.first_day + 1 as possible_days,
           (l.today - 1 between s.first_day and v_cfg.end_date
            and not exists (select 1 from checkins k
                            where k.participant_id = p.id and k.day = l.today - 1))
             as missed_yesterday,
           coalesce((
             select jsonb_agg(distinct e.kind) from email_log e
             where e.participant_id = p.id and (e.day = l.today or e.kind = 'welcome')
           ), '[]'::jsonb) as emails_sent,
           coalesce((
             select jsonb_agg(m.item order by m.at) from (
               select h.created_at as at, jsonb_build_object(
                        'kind', case when h.thief_id = p.id then 'heist_made'
                                     else 'heist_suffered' end,
                        'other', q.display_name, 'amount', h.amount, 'day', h.day) as item
               from heists h
               join participants q
                 on q.id = case when h.thief_id = p.id then h.victim_id else h.thief_id end
               where p.id in (h.thief_id, h.victim_id)
                 and h.created_at > aor_day_end(p.id, l.today - 2)
                 and h.created_at <= aor_day_end(p.id, l.today - 1)
               union all
               select (select w.ends from aor_duel_span(d) w), jsonb_build_object(
                        'kind', 'duel', 'other', q.display_name, 'stake', d.stake,
                        'outcome', case when o.winner_id = p.id then 'won'
                                        when o.winner_id is null then 'tie' else 'lost' end,
                        'day', d.day)
               from duels d
               join participants q
                 on q.id = case when d.challenger_id = p.id then d.opponent_id
                                else d.challenger_id end
               cross join lateral aor_duel_outcome(d.id) o
               where p.id in (d.challenger_id, d.opponent_id) and o.is_over
                 and (d.day = l.today - 1
                      or (d.day = l.today - 2
                          and (select w.ends from aor_duel_span(d) w)
                              > aor_day_end(p.id, l.today - 2) + interval '7 hours'))
             ) m
           ), '[]'::jsonb) as yesterday_moves,
           (
             select jsonb_build_object('other', q.display_name, 'stake', d.stake, 'day', d.day,
                      'starts', w.starts, 'ends', w.ends)
             from duels d
             cross join lateral aor_duel_span(d) w
             join participants q
               on q.id = case when d.challenger_id = p.id then d.opponent_id
                              else d.challenger_id end
             where p.id in (d.challenger_id, d.opponent_id) and d.status = 'accepted'
               and d.day = l.today
             limit 1
           ) as today_duel,
           coalesce((
             select jsonb_agg(jsonb_build_object(
                      'other', q.display_name, 'day', d.day, 'stake', d.stake,
                      'answer_by', d.day - 1) order by d.day, d.created_at)
             from duels d join participants q on q.id = d.challenger_id
             where d.opponent_id = p.id and d.source = 'athlete'
               and aor_duel_status(d) = 'pending'
           ), '[]'::jsonb) as incoming_duels,
           coalesce((
             select jsonb_agg(jsonb_build_object(
                      'other', q.display_name, 'day', d.day, 'stake', d.stake,
                      'answer_by', d.day - 1,
                      'other_accepted', case when d.challenger_id = p.id
                        then d.opponent_yes_at else d.challenger_yes_at end is not null)
                      order by d.day, d.created_at)
             from duels d
             join participants q
               on q.id = case when d.challenger_id = p.id then d.opponent_id
                              else d.challenger_id end
             where p.id in (d.challenger_id, d.opponent_id) and d.source = 'matchmaker'
               and case when d.challenger_id = p.id then d.challenger_yes_at
                        else d.opponent_yes_at end is null
               and aor_duel_status(d) = 'pending'
           ), '[]'::jsonb) as duel_proposals,
           exists (select 1 from wagers w where w.participant_id = p.id) as has_wager,
           exists (select 1 from wager_declines n where n.participant_id = p.id)
             as wager_declined,
           (
             select jsonb_build_object('won', o.won, 'amount', o.amount)
             from aor_wager_outcome(p.id) o where o.is_over and o.amount > 0
           ) as wager_result
    from participants p
    join places w on w.id = p.id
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
-- 5b. Records: the biggest daily performances, for the Records page (public)
-- =====================================================================================

-- The records of the challenge so far, on challenge days only:
--   {now, records: [{key, label, unit, top: [{name, public_id, value, day, day_number,
--    detail}]}]}.
-- Records, in this order (key: what value is):
--   biggest_day     plain work points of one day (aor_day_score: no theme, no bonus)
--   miles, pushups, situps   the most of one activity in one day
--   best_factor     work / target day (aor_target_day) of one day, to two decimals;
--                   detail {work, target}
--   earliest_finish the earliest local time of day a day was completed (checkins.logged_at
--                   on the athlete's clock that day), from 4:00 AM on, so a log just after
--                   midnight of last night's work does not count; value is seconds after
--                   midnight; detail {time ('6:42 AM'), tz}
--   longest_streak  the longest run of consecutive completed days; day is its last day;
--                   detail {from, to}
--   best_duel       the finished duel where both sides did the most: the mean of the two
--                   factors (work / duel target), to two decimals; name is the winner;
--                   detail {other, other_public_id, winner_factor, loser_factor}
--   team_day        the date with the most plain work points of everyone together; name null
--   team_finishers  the date with the most days completed; name null
-- top: the best three, highest first (earliest first for earliest_finish). The athlete
-- records keep each athlete's best only; best_duel lists duels, the team records dates. A tie
-- goes to whoever set it first, then by name.
create or replace function public.records()
returns jsonb
language sql stable security definer set search_path = public
as $$
  with cfg as (
    select c.start_date, c.end_date from config c
  ), days as (
    select g.participant_id as id, g.day, g.miles, g.pushups, g.situps,
           aor_day_score(g.miles, g.pushups, g.situps) as work
    from progress g cross join cfg
    where g.day between cfg.start_date and cfg.end_date
      and (g.miles > 0 or g.pushups > 0 or g.situps > 0)
  ), entries as (
    -- One row per candidate: rank_by orders it (higher is better).
    select 'biggest_day' as key, d.id, d.day, d.work::numeric as value,
           d.work::numeric as rank_by, null::jsonb as detail
    from days d where d.work > 0
    union all
    select 'miles', d.id, d.day, d.miles, d.miles, null from days d where d.miles > 0
    union all
    select 'pushups', d.id, d.day, d.pushups, d.pushups, null from days d where d.pushups > 0
    union all
    select 'situps', d.id, d.day, d.situps, d.situps, null from days d where d.situps > 0
    union all
    select 'best_factor', d.id, d.day, round(d.work::numeric / t.target, 2),
           d.work::numeric / t.target, jsonb_build_object('work', d.work, 'target', t.target)
    from days d
    cross join lateral (select aor_target_day(d.id, d.day) as target) t
    where t.target > 0 and d.work > 0
    union all
    select 'earliest_finish', k.participant_id, k.day,
           extract(epoch from l.t)::numeric, -extract(epoch from l.t)::numeric,
           jsonb_build_object('time', to_char(l.at, 'FMHH12:MI AM'), 'tz', z.tz)
    from checkins k
    cross join cfg
    cross join lateral (select aor_zone(k.participant_id, k.day) as tz) z
    cross join lateral (select k.logged_at at time zone z.tz as at) a
    cross join lateral (select a.at as at, a.at::time as t) l
    where k.day between cfg.start_date and cfg.end_date
      and a.at::date = k.day and l.t >= time '04:00'
    union all
    select 'longest_streak', s.id, max(s.day), count(*)::numeric, count(*)::numeric,
           jsonb_build_object('from', min(s.day), 'to', max(s.day))
    from (
      select k.participant_id as id, k.day,
             k.day - (row_number() over (partition by k.participant_id
                                         order by k.day))::integer as run
      from checkins k cross join cfg
      where k.day between cfg.start_date and cfg.end_date
    ) s
    group by s.id, s.run
  ), best as (
    -- Each athlete's best entry of each record, the first one on a tie.
    select distinct on (e.key, e.id) e.*
    from entries e
    order by e.key, e.id, e.rank_by desc, e.day
  ), duel_entries as (
    -- Every finished duel with a winner, and each side's factor.
    select d.day, o.winner_id, o.loser_id,
           coalesce(case when o.winner_id = d.challenger_id
                         then o.challenger_work::numeric / nullif(o.challenger_target, 0)
                         else o.opponent_work::numeric / nullif(o.opponent_target, 0) end, 0)
             as won,
           coalesce(case when o.winner_id = d.challenger_id
                         then o.opponent_work::numeric / nullif(o.opponent_target, 0)
                         else o.challenger_work::numeric / nullif(o.challenger_target, 0) end, 0)
             as lost
    from duels d
    cross join cfg
    cross join lateral aor_duel_outcome(d.id) o
    where d.status = 'accepted' and o.is_over and o.winner_id is not null
      and d.day between cfg.start_date and cfg.end_date
  ), team as (
    select 'team_day' as key, d.day, sum(d.work)::numeric as value
    from days d group by d.day
    union all
    select 'team_finishers', k.day, count(*)::numeric
    from checkins k cross join cfg
    where k.day between cfg.start_date and cfg.end_date
    group by k.day
  ), ranked as (
    select b.key, b.value, b.day, b.detail, p.display_name as name, p.public_id,
           row_number() over (partition by b.key
                              order by b.rank_by desc, b.day, lower(p.display_name)) as n
    from best b join participants p on p.id = b.id
    union all
    select 'best_duel', round((e.won + e.lost) / 2, 2), e.day,
           jsonb_build_object('other', q.display_name, 'other_public_id', q.public_id,
                              'winner_factor', round(e.won, 2), 'loser_factor', round(e.lost, 2)),
           w.display_name, w.public_id,
           row_number() over (order by e.won + e.lost desc, e.day, lower(w.display_name))
    from duel_entries e
    join participants w on w.id = e.winner_id
    join participants q on q.id = e.loser_id
    union all
    select t.key, t.value, t.day, null, null, null,
           row_number() over (partition by t.key order by t.value desc, t.day)
    from team t where t.value > 0
  )
  select jsonb_build_object(
    'now', aor_now(),
    'records', (
      select jsonb_agg(jsonb_build_object(
               'key', r.key, 'label', r.label, 'unit', r.unit,
               'top', coalesce((
                 select jsonb_agg(jsonb_build_object(
                          'name', x.name, 'public_id', x.public_id, 'value', x.value,
                          'day', x.day, 'day_number', x.day - cfg.start_date + 1,
                          'detail', x.detail) order by x.n)
                 from ranked x where x.key = r.key and x.n <= 3), '[]'::jsonb))
             order by r.o)
      from (values (1, 'biggest_day', 'Biggest day', 'points'),
                   (2, 'miles', 'Most miles', 'miles'),
                   (3, 'pushups', 'Most push-ups', 'push-ups'),
                   (4, 'situps', 'Most sit-ups', 'sit-ups'),
                   (5, 'best_factor', 'Best day against their target', 'times'),
                   (6, 'earliest_finish', 'Earliest finish', 'time'),
                   (7, 'longest_streak', 'Longest streak', 'days'),
                   (8, 'best_duel', 'Biggest duel', 'times'),
                   (9, 'team_day', 'Biggest day together', 'points'),
                   (10, 'team_finishers', 'Most completions in a day', 'people'))
             as r (o, key, label, unit)))
  from cfg
$$;


-- =====================================================================================
-- 6. Function permissions
-- =====================================================================================

-- The elimination sweep is gone with the rule it enforced.
drop function if exists public.aor_sweep();

-- For a few hours of December 16, 2026 the final wager was measured in work points.
drop function if exists public.aor_wager_goal(uuid, date, integer);
drop function if exists public.aor_wager_example(numeric, integer, integer, integer);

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
  public.set_note(text, text), public.aor_clean_song(jsonb), public.set_song(text, jsonb),
  public.sign_up(text, text, numeric, integer, integer, text, text), public.get_me(text),
  public.my_hints(text),
  public.check_in(text, text), public.log_progress(text, text, numeric),
  public.change_commitment(text, numeric, integer, integer),
  public.set_timezone(text, text),
  public.leaderboard(), public.duel_tracker(), public.records(), public.job_roster(),
  public.aor_leaderboard_build(), public.aor_bump_version(),
  public.job_log_email(uuid, text, text),
  public.aor_check_mailer_key(text), public.mailer_roster(text),
  public.mailer_log_email(text, uuid, text, text),
  public.aor_target_day(uuid, date), public.aor_work_on(uuid, date),
  public.aor_duel_target(uuid, date), public.aor_heist_take(integer),
  public.aor_duel_status(duels), public.aor_duel_window(uuid, uuid, date),
  public.aor_total_before(uuid, date, text, timestamptz),
  public.aor_window_amounts(uuid, date, timestamptz, timestamptz),
  public.aor_duel_span(duels), public.aor_duel_work(duels, uuid),
  public.aor_duel_busy(uuid, date), public.aor_duel_outcome(uuid),
  public.aor_factor(integer, integer), public.aor_transfers(uuid),
  public.aor_least_extra(text, numeric, integer, numeric),
  public.aor_duel_plan_from(numeric, integer, integer, numeric, integer, integer, integer,
                            integer, integer),
  public.aor_duel_plan(duels, uuid),
  public.aor_pass_points(jsonb, integer, boolean, numeric, integer, integer, numeric, integer,
                         integer),
  public.aor_pass_least(text, jsonb, integer, boolean, numeric, integer, integer, numeric,
                        integer, integer, integer, numeric),
  public.aor_pass(uuid),
  public.aor_wager_goals(uuid, date, integer), public.aor_wager_percent(integer),
  public.aor_wager_locks_at(uuid),
  public.aor_wager_stake(integer, integer), public.aor_wager_base(uuid),
  public.aor_amounts_json(numeric, integer, integer), public.aor_wager_outcome(uuid),
  public.aor_move_points(uuid), public.aor_moves_state(uuid),
  public.aor_lock_athletes(uuid[]), public.aor_match_pairs(date, integer),
  public.aor_open_round(),
  public.aor_memo_key(), public.aor_memo_forget_row(text, jsonb), public.aor_memo_forget(),
  public.aor_memo_on(), public.aor_daily_parts_from(uuid, date),
  public.aor_daily_parts_fresh(uuid), public.aor_duel_outcome_fresh(uuid),
  public.aor_score_fresh(uuid), public.aor_rank_fresh(uuid),
  public.aor_leaderboard_build_fresh(), public.aor_freeze(),
  public.claim_heist(text, uuid), public.challenge_duel(text, uuid, date, integer),
  public.respond_duel(text, uuid, boolean), public.cancel_duel(text, uuid),
  public.set_wager(text, integer), public.clear_wager(text)
from public, anon, authenticated;

grant execute on function
  public.sign_up(text, text, numeric, integer, integer, text, text), public.get_me(text),
  public.my_hints(text),
  public.set_pin(text, text), public.log_in(text, text), public.set_note(text, text),
  public.set_song(text, jsonb),
  public.check_in(text, text), public.log_progress(text, text, numeric),
  public.change_commitment(text, numeric, integer, integer),
  public.set_timezone(text, text),
  public.claim_heist(text, uuid), public.challenge_duel(text, uuid, date, integer),
  public.respond_duel(text, uuid, boolean), public.cancel_duel(text, uuid),
  public.set_wager(text, integer), public.clear_wager(text),
  public.leaderboard(), public.duel_tracker(), public.records(), public.mailer_roster(text),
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
