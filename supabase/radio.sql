-- =====================================================================================
-- Advent of Reps Radio: one short sports-radio episode for every finished duel
--
-- Run once in the Supabase SQL editor, after schema.sql. It is safe to run again. It only
-- adds things: the radio_episodes table, the radio functions and the radio audio bucket.
-- It needs progress_log and log_progress from schema.sql (the tap-by-tap record).
--
-- Access model, as in schema.sql
--   * radio_episodes has row level security and no policies: no direct access.
--   * The scheduled radio job holds the mailer key and calls radio_pending, radio_packet,
--     radio_publish and radio_fail (each checks the key with aor_check_mailer_key).
--   * The pages call radio_list (ready, public episodes) and radio_episode (one episode by
--     id, also a hidden one, for the preview link). Never an email or a token.
--
-- Episodes
--   * One per duel (kind 'duel'), for accepted duels from December 18, 2026, once the duel
--     day is over for both athletes. One season finale (kind 'finale') on December 31.
--   * status: 'pending' (a try failed and it will be retried), 'ready', or 'failed' after
--     three failed tries. A duel with no row at all is waiting for its first try.
--   * transcript: the script as it was voiced, a JSON array of lines, each either
--     {"speaker": "Bruno" | "Kev", "text": "..."} or {"cue": "<effect>"}, the effect's name
--     as jobs/radio lists them (jingle, crowd, cheer, laugh, ooh, rimshot, drumroll, airhorn).
--   * audio_path: '<day>/<uuid>.mp3' inside the radio bucket; seconds: its length.
-- =====================================================================================


-- =====================================================================================
-- 1. Table
-- =====================================================================================

create table if not exists public.radio_episodes (
  id           uuid primary key default gen_random_uuid(),
  kind         text not null check (kind in ('duel', 'finale')),
  duel_id      uuid unique references public.duels (id) on delete cascade,
  day          date not null,                     -- the duel day, or the last challenge day
  status       text not null default 'pending'
               check (status in ('pending', 'ready', 'failed')),
  hidden       boolean not null default false,    -- left out of radio_list (preview only)
  title        text check (title is null or char_length(title) between 1 and 120),
  transcript   jsonb check (transcript is null or jsonb_typeof(transcript) = 'array'),
  audio_path   text,
  seconds      integer check (seconds is null or seconds between 1 and 600),
  attempts     integer not null default 0,        -- failed tries so far
  error        text,                              -- the last failure, for diagnosis
  created_at   timestamptz not null default now(),
  published_at timestamptz,
  check ((kind = 'duel') = (duel_id is not null))
);

create unique index if not exists radio_episodes_finale_idx
  on public.radio_episodes (kind) where kind = 'finale';

alter table public.radio_episodes enable row level security;
revoke all on public.radio_episodes from anon, authenticated;
grant all on public.radio_episodes to service_role;


-- =====================================================================================
-- 2. The data packet: everything an episode may say about one duel
-- =====================================================================================

-- First duel day with an episode. The tap-by-tap record (progress_log) started during
-- December 18, 2026, so that day's play by play is partial and later days are complete.
create or replace function public.aor_radio_first_day()
returns date
language sql immutable
as $$
  select date '2026-12-18'
$$;

-- A time on one athlete's clock as the hosts say it, e.g. '7:05 AM'.
create or replace function public.aor_radio_clock(p_at timestamptz, p_tz text)
returns text
language sql immutable
as $$
  select to_char(p_at at time zone p_tz, 'FMHH12:MI AM')
$$;

-- The data packet of one accepted duel, as JSON (null for any other duel):
--   {kind 'duel', duel_id, day, day_number, total_days, stake, source, is_over, tie,
--    winner_side (0 challenger, 1 opponent, null until over and on a tie), now,
--    athletes (how many are ranked), leader {name, score} (first place now),
--    timeline_complete (false when the duel day began before progress_log was kept),
--    sides: [challenger, opponent], each
--      {side, name, public_id, tz, zone (Eastern, Central, ...), day_ends (their midnight),
--       target_kind ('daily_target', or 'usual_day' when their usual day before the duel
--       is worth more and so is their duel target: aor_duel_target),
--       target_amounts {miles, pushups, situps} of that target (null when not in it),
--       totals {miles, pushups, situps} (what counts: logged in the shared window from
--       December 20, aor_duel_window, before that on the whole duel day),
--       window {starts, ends} on their clock ('6:00 AM', '9:00 PM'), or null before Dec 20,
--       target_points, work_points, percent (100 * work / target, one decimal),
--       completed (the day was logged complete), completed_at (their clock) , note, song
--       {title, artist} or null, score_now, rank_now, streak_now, points_swing (the stake for
--       the winner; 0 for the loser, who keeps their points, on a tie and before the end),
--       recent: their 3 days before the duel day, [{day, work_points, completed}]},
--    events: every logged change that counts (in the window from December 20), in order,
--      [{side, at, clock (on that athlete's clock), activity, amount, total}]}.
-- Scores are worked out once for everyone, so the call stays fast.
create or replace function public.aor_radio_packet(p_duel uuid)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  v_cfg     config;
  v_duel    duels;
  v_out     record;
  v_scores  jsonb;
  v_leader  jsonb;
  v_sides   jsonb;
  v_events  jsonb;
  v_winner  integer;
begin
  select * into v_cfg from config;
  select * into v_duel from duels where id = p_duel and status = 'accepted';

  if v_duel.id is null then
    return null;
  end if;

  select * into v_out from aor_duel_outcome(p_duel);

  v_winner := case when v_out.winner_id = v_duel.challenger_id then 0
                   when v_out.winner_id = v_duel.opponent_id then 1 end;

  -- Everyone's score and place, once.
  with s as (
    select p.id, p.display_name as name, aor_score(p.id) as score from participants p
  ), r as (
    select s.*, rank() over (order by s.score desc)::integer as rank from s
  )
  select jsonb_object_agg(r.id::text, jsonb_build_object(
           'name', r.name, 'score', r.score, 'rank', r.rank)),
         (select jsonb_build_object('name', x.name, 'score', x.score)
          from r x order by x.score desc, lower(x.name) limit 1)
  into v_scores, v_leader
  from r;

  select jsonb_agg(jsonb_build_object(
           'side', v.side, 'name', p.display_name, 'public_id', p.public_id,
           'tz', z.tz,
           'zone', case z.tz when 'America/New_York' then 'Eastern'
                             when 'America/Chicago' then 'Central'
                             when 'America/Denver' then 'Mountain'
                             when 'America/Los_Angeles' then 'Pacific'
                             when 'Europe/Rome' then 'Italy' else z.tz end,
           'day_ends', aor_day_end(p.id, v_duel.day),
           'target_kind', case when v.target > aor_target_day(p.id, v_duel.day)
                               then 'usual_day' else 'daily_target' end,
           'target_amounts', case when v.target > aor_target_day(p.id, v_duel.day) then (
               select jsonb_build_object('miles', u.miles, 'pushups', u.pushups,
                                         'situps', u.situps)
               from aor_wager_goals(p.id, v_duel.day, 1) u)
             else jsonb_build_object('miles', m.miles, 'pushups', m.pushups,
                                     'situps', m.situps) end,
           'totals', case when win.starts is not null then (
               select jsonb_build_object('miles', a.miles, 'pushups', a.pushups,
                                         'situps', a.situps)
               from aor_window_amounts(p.id, v_duel.day, win.starts, win.ends) a)
             else jsonb_build_object(
               'miles', coalesce(g.miles, 0), 'pushups', coalesce(g.pushups, 0),
               'situps', coalesce(g.situps, 0)) end,
           'window', case when win.starts is not null then jsonb_build_object(
               'starts', aor_radio_clock(win.starts, z.tz),
               'ends', aor_radio_clock(win.ends, z.tz)) end,
           'target_points', v.target, 'work_points', v.work,
           'percent', round(100.0 * v.work / nullif(v.target, 0), 1),
           'completed', k.participant_id is not null,
           'completed_at', aor_radio_clock(k.logged_at, z.tz),
           'note', k.note,
           'song', case when k.song is not null then jsonb_build_object(
                     'title', k.song->>'title', 'artist', k.song->>'artist') end,
           'score_now', (v_scores->(p.id::text)->>'score')::integer,
           'rank_now', (v_scores->(p.id::text)->>'rank')::integer,
           'streak_now', aor_streak(p.id),
           'points_swing', case when v_out.winner_id = p.id then v_duel.stake else 0 end,
           'recent', coalesce((
             select jsonb_agg(jsonb_build_object(
                      'day', d.day::date, 'work_points', aor_work_on(p.id, d.day::date),
                      'completed', exists (select 1 from checkins c
                                           where c.participant_id = p.id
                                             and c.day = d.day::date))
                      order by d.day)
             from generate_series(greatest(v_duel.day - 3, v_cfg.start_date)::timestamp,
                                  (v_duel.day - 1)::timestamp, interval '1 day') as d (day)
           ), '[]'::jsonb))
         order by v.side)
  into v_sides
  from (values (0, v_duel.challenger_id, v_out.challenger_work, v_out.challenger_target),
               (1, v_duel.opponent_id, v_out.opponent_work, v_out.opponent_target))
       as v (side, id, work, target)
  join participants p on p.id = v.id
  left join lateral aor_duel_window(v_duel.challenger_id, v_duel.opponent_id, v_duel.day) win
    on true
  cross join lateral (select aor_zone(p.id, v_duel.day) as tz) z
  left join progress g on g.participant_id = p.id and g.day = v_duel.day
  left join checkins k on k.participant_id = p.id and k.day = v_duel.day
  left join lateral (
    select c.miles, c.pushups, c.situps from commitments c
    where c.participant_id = p.id
      and c.effective_date <= least(greatest(v_duel.day, v_cfg.start_date), v_cfg.end_date)
    order by c.effective_date desc limit 1
  ) m on true;

  select coalesce(jsonb_agg(jsonb_build_object(
           'side', v.side, 'at', l.at, 'clock', aor_radio_clock(l.at, aor_zone(v.id, l.day)),
           'activity', l.activity, 'amount', l.amount, 'total', l.total)
         order by l.at, l.id), '[]'::jsonb)
  into v_events
  from (values (0, v_duel.challenger_id), (1, v_duel.opponent_id)) as v (side, id)
  join progress_log l on l.participant_id = v.id and l.day = v_duel.day
  left join lateral aor_duel_window(v_duel.challenger_id, v_duel.opponent_id, v_duel.day) win
    on true
  where win.starts is null or (l.at >= win.starts and l.at < win.ends);

  return jsonb_build_object(
    'kind', 'duel', 'duel_id', v_duel.id, 'day', v_duel.day,
    'day_number', v_duel.day - v_cfg.start_date + 1,
    'total_days', v_cfg.end_date - v_cfg.start_date + 1,
    'stake', v_duel.stake, 'source', v_duel.source,
    'is_over', v_out.is_over,
    'tie', v_out.is_over and v_out.winner_id is null,
    'winner_side', v_winner,
    'now', aor_now(),
    'athletes', jsonb_array_length(jsonb_path_query_array(v_scores, '$.*')),
    'leader', v_leader,
    'timeline_complete', v_duel.day > aor_radio_first_day(),
    'sides', v_sides,
    'events', v_events);
end
$$;


-- =====================================================================================
-- 3. Radio job API: mailer key only
-- =====================================================================================

-- The duels that need an episode now: accepted, from the first radio day, over for both
-- athletes, and with no ready episode and fewer than 3 failed tries. Oldest first:
--   {now, episodes: [packet, with 'attempts' (failed tries so far)]}.
create or replace function public.radio_pending(p_key text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_items jsonb;
begin
  perform aor_check_mailer_key(p_key);

  select coalesce(jsonb_agg(aor_radio_packet(d.id)
                            || jsonb_build_object('attempts', coalesce(e.attempts, 0))
                            order by d.day, d.created_at), '[]'::jsonb)
  into v_items
  from duels d
  cross join lateral aor_duel_outcome(d.id) o
  left join radio_episodes e on e.duel_id = d.id
  where d.status = 'accepted'
    and d.day >= aor_radio_first_day()
    and o.is_over
    and (e.id is null or e.status = 'pending');

  return jsonb_build_object('now', aor_now(), 'episodes', v_items);
end
$$;

-- The data packet of one duel (see aor_radio_packet), whatever its episode's state, for a
-- re-run by hand. Raises no_duel for a duel that is not accepted.
create or replace function public.radio_packet(p_key text, p_duel uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_packet jsonb;
begin
  perform aor_check_mailer_key(p_key);

  v_packet := aor_radio_packet(p_duel);

  if v_packet is null then
    raise exception 'no_duel';
  end if;

  return v_packet;
end
$$;

-- Checks a transcript: 3 to 80 lines, each a host line {speaker, text} with Bruno or Kev
-- and 1 to 600 characters, or an effect cue {cue}: a lowercase name, which jobs/radio checks
-- against its list of effects (a new effect needs no change here). Raises bad_transcript.
create or replace function public.aor_radio_check_transcript(p_lines jsonb)
returns void
language plpgsql immutable
as $$
declare
  v_line jsonb;
begin
  if p_lines is null or jsonb_typeof(p_lines) <> 'array'
     or jsonb_array_length(p_lines) not between 3 and 80 then
    raise exception 'bad_transcript';
  end if;

  for v_line in select x from jsonb_array_elements(p_lines) x loop
    if jsonb_typeof(v_line) <> 'object' then
      raise exception 'bad_transcript';
    end if;

    if v_line ? 'cue' then
      if coalesce(v_line->>'cue', '') !~ '^[a-z]{2,16}$'
         or (select count(*) from jsonb_object_keys(v_line)) <> 1 then
        raise exception 'bad_transcript';
      end if;
    elsif v_line->>'speaker' not in ('Bruno', 'Kev')
          or jsonb_typeof(v_line->'text') <> 'string'
          or char_length(v_line->>'text') not between 1 and 600
          or (select count(*) from jsonb_object_keys(v_line)) <> 2 then
      raise exception 'bad_transcript';
    end if;
  end loop;
end
$$;

-- Saves a finished episode and marks it ready: a duel's (p_kind 'duel', p_duel its id) or
-- the finale (p_kind 'finale', p_duel null). p_audio_path is '<day>/<uuid>.mp3' in the
-- radio bucket, p_seconds its length. p_hidden keeps it out of radio_list. Publishing again
-- replaces the episode. Returns the episode id.
-- Errors: bad_key, no_duel, bad_kind, bad_title, bad_transcript, bad_audio, bad_seconds.
create or replace function public.radio_publish(
  p_key text, p_kind text, p_duel uuid, p_title text, p_transcript jsonb,
  p_audio_path text, p_seconds integer, p_hidden boolean default false
)
returns uuid
language plpgsql security definer set search_path = public
as $$
declare
  v_day date;
  v_id  uuid;
begin
  perform aor_check_mailer_key(p_key);

  if p_kind = 'duel' then
    select d.day into v_day from duels d where d.id = p_duel and d.status = 'accepted';

    if v_day is null then
      raise exception 'no_duel';
    end if;
  elsif p_kind = 'finale' and p_duel is null then
    select end_date into v_day from config;
  else
    raise exception 'bad_kind';
  end if;

  if p_title is null or char_length(btrim(p_title)) not between 1 and 120 then
    raise exception 'bad_title';
  end if;

  perform aor_radio_check_transcript(p_transcript);

  if p_audio_path is null
     or p_audio_path !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}/[0-9a-f-]{36}\.mp3$' then
    raise exception 'bad_audio';
  end if;

  if p_seconds is null or p_seconds not between 1 and 600 then
    raise exception 'bad_seconds';
  end if;

  if p_kind = 'duel' then
    insert into radio_episodes (kind, duel_id, day, status, hidden, title, transcript,
                                audio_path, seconds, error, published_at)
    values ('duel', p_duel, v_day, 'ready', coalesce(p_hidden, false), btrim(p_title),
            p_transcript, p_audio_path, p_seconds, null, now())
    on conflict (duel_id) do update
      set status = 'ready', hidden = excluded.hidden, title = excluded.title,
          transcript = excluded.transcript, audio_path = excluded.audio_path,
          seconds = excluded.seconds, error = null, published_at = now()
    returning id into v_id;
  else
    insert into radio_episodes (kind, day, status, hidden, title, transcript, audio_path,
                                seconds, error, published_at)
    values ('finale', v_day, 'ready', coalesce(p_hidden, false), btrim(p_title),
            p_transcript, p_audio_path, p_seconds, null, now())
    on conflict (kind) where kind = 'finale' do update
      set status = 'ready', hidden = excluded.hidden, title = excluded.title,
          transcript = excluded.transcript, audio_path = excluded.audio_path,
          seconds = excluded.seconds, error = null, published_at = now()
    returning id into v_id;
  end if;

  return v_id;
end
$$;

-- Records a failed try at a duel's episode: it stays pending and is retried, until the
-- third failure marks it failed. A ready episode is left as it is. Returns the status.
-- Errors: bad_key, no_duel.
create or replace function public.radio_fail(p_key text, p_duel uuid, p_error text)
returns text
language plpgsql security definer set search_path = public
as $$
declare
  v_day    date;
  v_status text;
begin
  perform aor_check_mailer_key(p_key);

  select d.day into v_day from duels d where d.id = p_duel and d.status = 'accepted';

  if v_day is null then
    raise exception 'no_duel';
  end if;

  insert into radio_episodes (kind, duel_id, day, status, attempts, error)
  values ('duel', p_duel, v_day, 'pending', 1, left(p_error, 500))
  on conflict (duel_id) do update
    set attempts = radio_episodes.attempts + 1,
        error = left(p_error, 500),
        status = case when radio_episodes.status = 'ready' then 'ready'
                      when radio_episodes.attempts + 1 >= 3 then 'failed'
                      else 'pending' end
  returning status into v_status;

  return v_status;
end
$$;


-- =====================================================================================
-- 4. Public API: what the pages read
-- =====================================================================================

-- One episode as the pages show it.
create or replace function public.aor_radio_json(p_episode radio_episodes)
returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'id', p_episode.id, 'kind', p_episode.kind, 'duel_id', p_episode.duel_id,
    'day', p_episode.day, 'day_number', p_episode.day - f.start_date + 1,
    'title', p_episode.title, 'seconds', p_episode.seconds,
    'audio_path', p_episode.audio_path, 'transcript', p_episode.transcript,
    'published_at', p_episode.published_at, 'stake', d.stake,
    'winner_id', w.public_id,
    'sides', case when d.id is not null then jsonb_build_array(
      jsonb_build_object('name', c.display_name, 'public_id', c.public_id),
      jsonb_build_object('name', o.display_name, 'public_id', o.public_id)) end)
  from config f
  left join duels d on d.id = p_episode.duel_id
  left join participants c on c.id = d.challenger_id
  left join participants o on o.id = d.opponent_id
  left join lateral aor_duel_outcome(d.id) x on true
  left join participants w on w.id = x.winner_id
$$;

-- Every ready, public episode, newest first: {episodes: [...]} (see aor_radio_json).
create or replace function public.radio_list()
returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object('episodes', coalesce((
    select jsonb_agg(aor_radio_json(e) order by e.day desc, e.published_at desc)
    from radio_episodes e
    where e.status = 'ready' and not e.hidden), '[]'::jsonb))
$$;

-- One ready episode by id, hidden or not (the preview link), or null.
create or replace function public.radio_episode(p_id uuid)
returns jsonb
language sql stable security definer set search_path = public
as $$
  select aor_radio_json(e) from radio_episodes e where e.id = p_id and e.status = 'ready'
$$;


-- =====================================================================================
-- 5. Function permissions
-- =====================================================================================

revoke all on function
  public.aor_radio_first_day(), public.aor_radio_clock(timestamptz, text),
  public.aor_radio_packet(uuid), public.aor_radio_check_transcript(jsonb),
  public.aor_radio_json(radio_episodes),
  public.radio_pending(text), public.radio_packet(text, uuid),
  public.radio_publish(text, text, uuid, text, jsonb, text, integer, boolean),
  public.radio_fail(text, uuid, text),
  public.radio_list(), public.radio_episode(uuid)
from public, anon, authenticated;

grant execute on function
  public.radio_pending(text), public.radio_packet(text, uuid),
  public.radio_publish(text, text, uuid, text, jsonb, text, integer, boolean),
  public.radio_fail(text, uuid, text),
  public.radio_list(), public.radio_episode(uuid)
to anon, authenticated;


-- =====================================================================================
-- 6. Audio storage (Supabase only): public bucket, uploads allowed, MP3 up to 4 MB
--    As for photos, anyone may upload, but only a file that radio_publish records (with
--    the mailer key) is ever listed or played.
-- =====================================================================================

do $$
begin
  if exists (select 1 from pg_namespace where nspname = 'storage') then
    execute $sql$
      insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
      values ('radio', 'radio', true, 4194304, array['audio/mpeg'])
      on conflict (id) do update
        set public = excluded.public,
            file_size_limit = excluded.file_size_limit,
            allowed_mime_types = excluded.allowed_mime_types
    $sql$;

    execute 'drop policy if exists "aor radio upload" on storage.objects';
    execute $sql$
      create policy "aor radio upload" on storage.objects
        for insert to anon, authenticated
        with check (bucket_id = 'radio')
    $sql$;
  end if;
end
$$;

-- Ask the API layer to pick up the new functions straight away.
notify pgrst, 'reload schema';
