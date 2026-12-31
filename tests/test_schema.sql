-- Rules test for supabase/schema.sql. Run against a scratch database only: it wipes the
-- participants and moves the database clock (config.clock_offset).
--
--   psql -v ON_ERROR_STOP=1 -d <scratch db> -f tests/test_schema.sql
--
-- Every check is an assert, so the script stops at the first rule that is broken.

\set QUIET on

create or replace function pg_temp.set_clock(p_local timestamp) returns void
language sql as $$
  update public.config set clock_offset = (p_local at time zone tz) - now()
$$;

-- Runs a statement that must fail with the given message.
create or replace function pg_temp.expect_error(p_sql text, p_message text) returns void
language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    assert sqlerrm = p_message, format('%s: expected "%s", got "%s"', p_sql, p_message, sqlerrm);
    return;
  end;
  raise exception '%: expected error "%", but it succeeded', p_sql, p_message;
end
$$;

-- Token of the athlete with this email.
create or replace function pg_temp.token_of(p_email text) returns text
language sql as $$
  select token from public.participants where email = p_email
$$;

-- One athlete's record in a roster (job_roster or mailer_roster), by email.
create or replace function pg_temp.in_roster(p_roster jsonb, p_email text) returns jsonb
language sql as $$
  select p from jsonb_array_elements(p_roster->'participants') p where p->>'email' = p_email
$$;

-- One athlete's row on a leaderboard, by name.
create or replace function pg_temp.board_row(p_board jsonb, p_name text) returns jsonb
language sql as $$
  select s from jsonb_array_elements(p_board->'athletes') s where s->>'name' = p_name
$$;

truncate public.participants cascade;
truncate public.daily_content;

-- The checks below assume the sign-up deadline the schema ships with, and no special days.
update public.config set signup_deadline = date '2026-12-08';
delete from public.day_rules;

-- -------------------------------------------------------------------------------------
-- The public key cannot touch tables or internal functions
-- -------------------------------------------------------------------------------------
set role anon;
select pg_temp.expect_error('select * from public.participants',
                            'permission denied for table participants');
select pg_temp.expect_error('select * from public.checkins',
                            'permission denied for table checkins');
select pg_temp.expect_error('select public.aor_points(gen_random_uuid())',
                            'permission denied for function aor_points');
select pg_temp.expect_error('select public.aor_missed_days(gen_random_uuid())',
                            'permission denied for function aor_missed_days');
select pg_temp.expect_error('select public.job_roster()',
                            'permission denied for function job_roster');
select pg_temp.expect_error('select public.aor_participant_state(gen_random_uuid())',
                            'permission denied for function aor_participant_state');
select pg_temp.expect_error('select * from public.login_attempts',
                            'permission denied for table login_attempts');
select pg_temp.expect_error($q$select public.aor_pin_hash(gen_random_uuid(), '123456')$q$,
                            'permission denied for function aor_pin_hash');
select pg_temp.expect_error('select * from public.timezones',
                            'permission denied for table timezones');
select pg_temp.expect_error('select * from public.progress',
                            'permission denied for table progress');
select pg_temp.expect_error($q$insert into public.progress (participant_id, day)
                               values (gen_random_uuid(), current_date)$q$,
                            'permission denied for table progress');
select pg_temp.expect_error('select public.aor_zone(gen_random_uuid(), current_date)',
                            'permission denied for function aor_zone');
select pg_temp.expect_error('select public.aor_day_end(gen_random_uuid(), current_date)',
                            'permission denied for function aor_day_end');
select pg_temp.expect_error('select public.aor_local_today(gen_random_uuid())',
                            'permission denied for function aor_local_today');
select pg_temp.expect_error('select public.aor_local_seconds_left(gen_random_uuid())',
                            'permission denied for function aor_local_seconds_left');
select pg_temp.expect_error('select public.aor_local_phase(gen_random_uuid())',
                            'permission denied for function aor_local_phase');
select pg_temp.expect_error($q$select public.aor_validate_tz('Europe/Rome')$q$,
                            'permission denied for function aor_validate_tz');
select pg_temp.expect_error(
  'select public.aor_progress_json(1, 1, 1, 0, 0, 0)',
  'permission denied for function aor_progress_json');
select pg_temp.expect_error('select public.aor_bonus_parts(gen_random_uuid(), current_date)',
                            'permission denied for function aor_bonus_parts');
select pg_temp.expect_error('select * from public.aor_daily_parts(gen_random_uuid())',
                            'permission denied for function aor_daily_parts');
select pg_temp.expect_error('select * from public.day_rules',
                            'permission denied for table day_rules');
select pg_temp.expect_error($q$select public.log_progress('nope', 'miles', 1)$q$,
                            'unknown_token');
select pg_temp.expect_error($q$select public.set_timezone('nope', 'Europe/Rome')$q$,
                            'unknown_token');
select public.leaderboard() is not null as anon_can_read_leaderboard \gset
select pg_temp.expect_error($q$select public.mailer_roster('x')$q$, 'bad_key');
reset role;

-- -------------------------------------------------------------------------------------
-- Sunday December 6, 10:00: sign-up is open, the challenge has not started
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-06 10:00');

do $$
declare
  a jsonb;
  s jsonb;
begin
  a := sign_up(' Ada@Example.com ', '  Ada   L ', 3, 100, null);
  assert a->>'name' = 'Ada L', 'name is trimmed and collapsed';
  assert length(a->>'token') = 64, 'token is 64 hex characters';
  assert a->>'phase' = 'before' and (a->>'day_number')::int = 0, 'phase before, day 0';
  assert (a->'commitment'->>'miles')::numeric = 3, 'miles stored';
  assert a->'commitment'->>'situps' is null, 'unchosen activity is null';
  assert (a->>'total')::int = 1, 'one athlete';

  perform sign_up('bob@example.com', 'Bob', null, null, 100);
  perform sign_up('cy@example.com', 'Cy', null, 50, null);

  perform pg_temp.expect_error(
    $q$select sign_up('ADA@example.com', 'Ada 2', 2, null, null)$q$, 'email_taken');
  perform pg_temp.expect_error(
    $q$select sign_up('x@example.com', 'X', null, null, null)$q$, 'no_activity');
  perform pg_temp.expect_error(
    $q$select sign_up('x@example.com', 'X', 0.5, null, null)$q$, 'bad_miles');
  perform pg_temp.expect_error(
    $q$select sign_up('x@example.com', 'X', 2.3, null, null)$q$, 'bad_miles');
  perform pg_temp.expect_error(
    $q$select sign_up('x@example.com', 'X', 10.5, null, null)$q$, 'bad_miles');
  perform pg_temp.expect_error(
    $q$select sign_up('x@example.com', 'X', null, 55, null)$q$, 'bad_pushups');
  perform pg_temp.expect_error(
    $q$select sign_up('x@example.com', 'X', null, 10, null)$q$, 'bad_pushups');
  perform pg_temp.expect_error(
    $q$select sign_up('x@example.com', 'X', null, null, 40)$q$, 'bad_situps');
  perform pg_temp.expect_error(
    $q$select sign_up('not-an-email', 'X', 2, null, null)$q$, 'bad_email');
  perform pg_temp.expect_error(
    $q$select sign_up('x@example.com', '   ', 2, null, null)$q$, 'bad_name');
  perform pg_temp.expect_error(
    $q$select sign_up('x@example.com', '<b>X</b>', 2, null, null)$q$, 'bad_name');
  perform pg_temp.expect_error($q$select get_me('nope')$q$, 'unknown_token');

  -- The sign-up cap.
  update config set max_participants = 3;
  perform pg_temp.expect_error(
    $q$select sign_up('x@example.com', 'X', 2, null, null)$q$, 'signup_full');
  update config set max_participants = 100;

  -- Log-in code: six digits, set at sign-up or later; five wrong tries lock the email.
  perform pg_temp.expect_error(
    $q$select sign_up('p@example.com', 'P', 2, null, null, '12345')$q$, 'bad_pin');
  perform pg_temp.expect_error(
    $q$select sign_up('p@example.com', 'P', 2, null, null, 'abcdef')$q$, 'bad_pin');
  assert (a->>'has_pin')::boolean = false, 'no code yet';
  assert (log_in('ada@example.com', '123456')->>'error') = 'bad_login', 'no code, no log-in';
  s := set_pin(a->>'token', '424242');
  assert (s->>'has_pin')::boolean, 'code set';
  perform pg_temp.expect_error(format('select set_pin(%L, %L)', a->>'token', '12'), 'bad_pin');
  delete from login_attempts;
  s := log_in(' ADA@example.com ', '424242');
  assert (s->>'ok')::boolean and s->>'token' = a->>'token' and s->>'name' = 'Ada L',
    'log-in with email and code returns the token and the state';
  assert (log_in('ada@example.com', '000000')->>'error') = 'bad_login', 'wrong code 1';
  assert (log_in('ada@example.com', '000001')->>'error') = 'bad_login', 'wrong code 2';
  assert (log_in('ada@example.com', '000002')->>'error') = 'bad_login', 'wrong code 3';
  assert (log_in('ada@example.com', '000003')->>'error') = 'bad_login', 'wrong code 4';
  assert (log_in('ada@example.com', '000004')->>'error') = 'locked', 'fifth wrong code locks';
  assert (log_in('ada@example.com', '424242')->>'error') = 'locked',
    'even the right code is refused while locked';
  assert (log_in('nobody@example.com', '424242')->>'error') = 'bad_login',
    'an unknown email looks the same as a wrong code';
  update login_attempts set attempted_at = attempted_at - interval '16 minutes';
  assert (log_in('ada@example.com', '424242')->>'ok')::boolean, 'the lock ends after 15 minutes';
  assert (sign_up('pin@example.com', 'Pin', null, 50, null, '135790')->>'has_pin')::boolean,
    'code chosen at sign-up';
  delete from participants where email = 'pin@example.com';

  -- No check-in before day 1.
  perform pg_temp.expect_error(
    format('select check_in(%L)', a->>'token'), 'not_started');

  -- A change before the start replaces the day-1 commitment directly.
  s := change_commitment(a->>'token', 4, 100, null);
  assert (s->'commitment'->>'miles')::numeric = 4, 'pre-start change applies to day 1';
  assert s->'next_commitment' = 'null'::jsonb, 'no pending change before the start';
end
$$;

-- -------------------------------------------------------------------------------------
-- Monday December 7 (day 1): late sign-up still allowed; logging earns the first point
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-07 18:30');

do $$
declare
  ta text := (select token from participants where email = 'ada@example.com');
  tb text := (select token from participants where email = 'bob@example.com');
  td text;
  s  jsonb;
  l  jsonb;
begin
  td := sign_up('dee@example.com', 'Dee', 2, 50, 100)->>'token';

  s := get_me(ta);
  assert s->>'phase' = 'during' and (s->>'day_number')::int = 1, 'day 1 of 25';
  assert (s->>'total_days')::int = 25, '25 days';
  assert (s->>'checked_in_today')::boolean = false, 'not logged yet';
  assert (s->>'seconds_left')::int between 19700 and 19800, '5.5 hours left';

  s := check_in(ta);
  assert (s->>'checked_in_today')::boolean and (s->>'streak')::int = 1, 'streak 1';
  assert (s->>'points')::int = 1 and (s->>'rank')::int = 1, 'one day, first place';
  -- 4 miles are worth 283 and 100 push-ups 124: the benchmark (1 mile, 75 push-ups,
  -- 200 sit-ups) is worth 100, and the score grows with the work to the power 0.75.
  assert (s->>'score')::int = 407 and (s->>'score_today')::int = 407
    and s->'score_by_activity' = '{"miles": 283, "pushups": 124, "situps": 0}'::jsonb
    and (s->>'bonus')::int = 0 and (s->>'bonus_today')::int = 0
    and s->'next_bonus' = '{"days": 4, "amount": 50}'::jsonb,
    'the tap scores the whole commitment';
  assert s->'work_today' = '{"miles": 4.0, "pushups": 100, "situps": 0}'::jsonb,
    'work_today lists all three activities';
  assert s->'days_missed' = '[]'::jsonb and (s->>'possible_days')::int = 25,
    'nothing missed, 25 points possible';
  assert not s ? 'eliminated_on' and not s ? 'eliminated_day' and not s ? 'remaining',
    'the state no longer speaks of elimination';
  assert s->'days_done' = '[1]'::jsonb, 'day 1 done';

  -- Logging twice is harmless; a photo can be added afterwards.
  s := check_in(ta, '2026-12-07/123e4567-e89b-12d3-a456-426614174000.jpg');
  assert (s->>'streak')::int = 1, 'still streak 1';
  assert s->>'photo_path' like '2026-12-07/%', 'photo attached';
  s := check_in(ta);
  assert s->>'photo_path' like '2026-12-07/%', 'photo kept when logging again without one';

  perform pg_temp.expect_error(
    format('select check_in(%L, %L)', tb, '2026-12-06/123e4567-e89b-12d3-a456-426614174000.jpg'),
    'bad_photo');
  perform pg_temp.expect_error(
    format('select check_in(%L, %L)', tb, '../secret.jpg'), 'bad_photo');

  perform check_in(tb);
  perform check_in(td);

  -- A note about the day: only once the day is logged, one line of up to 140 characters.
  perform pg_temp.expect_error(format('select set_note(%L, %L)',
    (select token from participants where email = 'cy@example.com'), 'Too early'), 'not_logged');
  s := set_note(ta, E'  Cold   run,\n warm   heart.  ');
  assert s->>'note' = 'Cold run, warm heart.', 'the note is trimmed and collapsed to one line';
  perform pg_temp.expect_error(
    format('select set_note(%L, %L)', ta, repeat('x', 141)), 'bad_note');
  perform pg_temp.expect_error(
    format('select set_note(%L, %L)', ta, E'bell\u0007'), 'bad_note');
  perform pg_temp.expect_error($q$select set_note('nope', 'x')$q$, 'unknown_token');
  s := set_note(ta, repeat('é', 140));
  assert char_length(s->>'note') = 140, '140 characters fit, accents included';
  assert set_note(ta, '   ')->'note' = 'null'::jsonb, 'an empty note clears it';
  assert (get_me(ta)->>'points')::int = 1, 'a note changes nothing else';
  perform set_note(ta, 'Cold run, warm heart.');
  perform set_note(td, 'No photo today.');

  -- A change during the challenge starts tomorrow; today keeps its commitment.
  s := change_commitment(ta, null, 200, 150);
  assert (s->'commitment'->>'miles')::numeric = 4, 'today still on the old commitment';
  assert (s->'next_commitment'->>'pushups')::int = 200, 'pending change recorded';
  assert s->'next_commitment'->>'effective_date' = '2026-12-08', 'effective tomorrow';
  perform pg_temp.expect_error(
    format('select change_commitment(%L, null, null, null)', ta), 'no_activity');
  perform pg_temp.expect_error(
    format('select change_commitment(%L, 0.5, null, null)', ta), 'bad_miles');

  l := leaderboard();
  assert (l->>'total')::int = 4 and (l->>'logged_count')::int = 3,
    'four athletes, three have logged';
  assert not l ? 'remaining' and not l ? 'standing' and not l ? 'out' and not l ? 'curve',
    'the leaderboard no longer speaks of elimination';
  assert (l->>'signup_open')::boolean, 'sign-up open all of day 1';
  assert jsonb_array_length(l->'photos') = 2, 'one photo, and one note without a photo';
  assert (select count(*) from jsonb_array_elements(l->'photos') f
          where f->>'name' = 'Ada L' and f->>'note' = 'Cold run, warm heart.'
            and f->>'photo_path' is not null) = 1, 'the note goes with the photo';
  assert (select count(*) from jsonb_array_elements(l->'photos') f
          where f->>'name' = 'Dee' and f->>'note' = 'No photo today.'
            and f->'photo_path' = 'null'::jsonb) = 1, 'a note alone is listed too';
  assert (select array_agg(a->>'name' order by o) from jsonb_array_elements(l->'athletes')
          with ordinality as t (a, o)) = array['Ada L', 'Dee', 'Bob', 'Cy'],
    'highest score first';
  assert (select array_agg((a->>'score')::int order by o)
          from jsonb_array_elements(l->'athletes') with ordinality as t (a, o))
    = array[407, 301, 59, 0], 'scores of day 1';
  assert (select array_agg((a->>'rank')::int order by o)
          from jsonb_array_elements(l->'athletes') with ordinality as t (a, o))
    = array[1, 2, 3, 4], 'places follow the score';
  assert l->'athletes'->0->'daily_scores'
      = '[{"day_number": 1, "score": 407, "bonus": 0, "moves": 0}]'::jsonb
    and l->'athletes'->3->'daily_scores' = '[]'::jsonb
    and (l->'athletes'->0->>'score_today')::int = 407
    and (l->'athletes'->0->>'bonus')::int = 0
    and l->'athletes'->0->'totals' = '{"miles": 4.0, "pushups": 100, "situps": 0}'::jsonb,
    'rows carry the score of each day and the work so far';
  assert l->'athletes'->0->'days_done' = '[1]'::jsonb
    and l->'athletes'->3->'days_done' = '[]'::jsonb, 'rows list the days completed';
  assert l::text not like '%example.com%', 'leaderboard never shows emails';
  assert l::text not like '%' || ta || '%', 'leaderboard never shows tokens';
end
$$;

-- -------------------------------------------------------------------------------------
-- 23:59:50 on day 1 still counts for day 1
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-07 23:59:50');

do $$
declare
  s jsonb := get_me((select token from participants where email = 'cy@example.com'));
begin
  assert s->>'today' = '2026-12-07' and (s->>'seconds_left')::int between 1 and 10,
    'ten seconds before midnight is still day 1';
  assert s->>'status' = 'active' and s->'days_missed' = '[]'::jsonb,
    'day 1 is not a miss while it is still running';
end
$$;

-- -------------------------------------------------------------------------------------
-- Tuesday December 8, 00:00:05: Cy never logged day 1. No point for it, and Cy carries on
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-08 00:00:05');

do $$
declare
  ta text := (select token from participants where email = 'ada@example.com');
  tc text := (select token from participants where email = 'cy@example.com');
  s  jsonb;
  l  jsonb;
  r  jsonb;
begin
  s := get_me(tc);
  assert s->>'status' = 'active' and s->'days_missed' = '[1]'::jsonb, 'Cy missed day 1';
  assert (s->>'points')::int = 0 and (s->>'streak')::int = 0 and (s->>'rank')::int = 4,
    'no point, no streak, last place';
  assert (s->>'day_number')::int = 2 and (s->>'checked_in_today')::boolean = false,
    'Cy is on day 2 like everyone else';

  s := get_me(ta);
  assert (s->>'day_number')::int = 2, 'day 2';
  assert s->'commitment'->>'miles' is null and (s->'commitment'->>'pushups')::int = 200,
    'the change made yesterday applies today';
  assert s->'next_commitment' = 'null'::jsonb, 'no pending change left';
  assert (s->>'checked_in_today')::boolean = false, 'day 2 not logged yet';
  assert (s->>'points')::int = 1 and (s->>'streak')::int = 1,
    'the streak still stands while today is open';

  l := leaderboard();
  assert (l->>'total')::int = 4 and (l->>'logged_count')::int = 0, 'nobody has logged day 2';
  assert (pg_temp.board_row(l, 'Cy')->>'rank')::int = 4
    and (pg_temp.board_row(l, 'Cy')->>'points')::int = 0, 'Cy is on the board, in last place';
  assert (l->>'signup_open')::boolean, 'sign-up is open until the end of December 8';

  r := job_roster();
  assert jsonb_array_length(r->'participants') = 4, 'roster has everyone';
  assert not r ? 'remaining' and not r ? 'newly_eliminated',
    'the roster no longer speaks of elimination';
  assert (select array_agg(p->>'name' order by p->>'name')
          from jsonb_array_elements(r->'participants') p
          where (p->>'missed_yesterday')::boolean) = array['Cy'],
    'roster flags who missed yesterday';
  assert not pg_temp.in_roster(r, 'cy@example.com') ? 'eliminated_on',
    'no elimination date in the roster';
  assert (pg_temp.in_roster(r, 'cy@example.com')->>'points')::int = 0
    and (pg_temp.in_roster(r, 'cy@example.com')->>'rank')::int = 4
    and (pg_temp.in_roster(r, 'cy@example.com')->>'possible_days')::int = 25,
    'roster: Cy has no point yet; possible_days counts from the first day';
  assert (pg_temp.in_roster(r, 'ada@example.com')->>'points')::int = 1
    and (pg_temp.in_roster(r, 'ada@example.com')->>'streak')::int = 1
    and (pg_temp.in_roster(r, 'ada@example.com')->>'rank')::int = 1
    and (pg_temp.in_roster(r, 'ada@example.com')->>'first_day_number')::int = 1,
    'roster: Ada has a point';

  -- The mailer key: wrong or missing keys are refused, the right one reads the roster.
  perform pg_temp.expect_error($q$select mailer_roster('x')$q$, 'bad_key');
  update config set mailer_key_hash =
    encode(sha256(convert_to('test-mailer-key-0123456789abcdef0123', 'UTF8')), 'hex');
  perform pg_temp.expect_error(
    $q$select mailer_roster('wrong-mailer-key-0123456789abcdef012')$q$, 'bad_key');
  perform pg_temp.expect_error($q$select mailer_roster(null)$q$, 'bad_key');
  r := mailer_roster('test-mailer-key-0123456789abcdef0123');
  assert jsonb_array_length(r->'participants') = 4 and r->'content' = 'null'::jsonb,
    'mailer roster with no content for the day';
  insert into daily_content (day, subject, headline, body, source)
  values (aor_today(), 'S', 'H', E'one\ntwo\nthree', 'prewritten');
  r := mailer_roster('test-mailer-key-0123456789abcdef0123');
  assert r->'content'->>'subject' = 'S', 'mailer roster carries the day''s content';
  assert mailer_log_email('test-mailer-key-0123456789abcdef0123',
    (select id from participants where token = tc), 'last_call'), 'mailer can log an email';
  perform pg_temp.expect_error(format(
    $q$select mailer_log_email('nope', %L, 'morning')$q$,
    (select id from participants where token = ta)), 'bad_key');
  update config set mailer_key_hash = null;

  assert job_log_email((select id from participants where token = ta), 'morning'), 'log once';
  assert not job_log_email((select id from participants where token = ta), 'morning'),
    'second log is refused';
  r := job_roster();
  assert (select p->'emails_sent' from jsonb_array_elements(r->'participants') p
          where p->>'token' = ta) = '["morning"]'::jsonb, 'roster reports emails sent today';

  -- Ada, Bob and Cy log day 2. A miss does not stop Cy from logging or changing things.
  s := check_in(ta);
  assert (s->>'points')::int = 2 and (s->>'streak')::int = 2, 'Ada: two days in a row';
  perform check_in((select token from participants where email = 'bob@example.com'));
  s := check_in(tc);
  assert (s->>'completed_now')::boolean and s->'days_done' = '[2]'::jsonb
    and s->'days_missed' = '[1]'::jsonb, 'Cy logs day 2; day 1 stays missed';
  assert (s->>'points')::int = 1 and (s->>'streak')::int = 1 and (s->>'rank')::int = 4
    and (s->>'score')::int = 74,
    'Cy has a day, a streak of one and 74 points, still behind the others';
  s := change_commitment(tc, 2, null, null);
  assert s->'next_commitment'->>'effective_date' = '2026-12-09', 'Cy can change commitment';
  s := log_progress(tc, 'pushups', 10);
  assert s->>'status' = 'active' and (s->>'score')::int = 85,
    'and add to today''s progress: 60 push-ups are worth 85';
  assert (pg_temp.in_roster(job_roster(), 'cy@example.com')->>'score')::int = 85
    and (pg_temp.in_roster(job_roster(), 'cy@example.com')->>'score_today')::int = 85
    and (pg_temp.in_roster(job_roster(), 'ada@example.com')->>'score')::int = 697
    and (pg_temp.in_roster(job_roster(), 'ada@example.com')->>'score_today')::int = 290,
    'roster carries the score';

  -- Someone who joins on December 8 at the new minimums can score from December 8, and
  -- December 7 is not a miss for them.
  s := sign_up('late@example.com', 'Late', 1, 20, 50);
  assert (s->>'first_day_number')::int = 2 and s->>'status' = 'active', 'late joiner starts day 2';
  assert (s->>'possible_days')::int = 24 and s->'days_missed' = '[]'::jsonb
    and (s->>'points')::int = 0, 'late joiner: 24 possible, nothing missed';
  assert (get_me(ta)->>'first_day_number')::int = 1, 'early joiners start day 1';
  r := job_roster();
  assert (pg_temp.in_roster(r, 'late@example.com')->>'missed_yesterday')::boolean = false
    and (pg_temp.in_roster(r, 'late@example.com')->>'possible_days')::int = 24
    and (pg_temp.in_roster(r, 'late@example.com')->>'first_day_number')::int = 2,
    'roster: the day before joining is not a miss';
end
$$;

-- -------------------------------------------------------------------------------------
-- Several days pass with nobody opening the site: every day missed is a point not earned
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-12 09:00');

do $$
declare
  td text := (select token from participants where email = 'dee@example.com');
  l  jsonb := leaderboard();
  r  jsonb;
  s  jsonb;
begin
  assert (l->>'signup_open')::boolean = false, 'sign-up closed after December 8';
  perform pg_temp.expect_error(
    $q$select sign_up('later@example.com', 'Later', 2, null, null)$q$, 'signup_closed');

  assert (l->>'total')::int = 5 and (l->>'logged_count')::int = 0, 'everyone is still there';
  assert (select array_agg(a->>'name' order by o) from jsonb_array_elements(l->'athletes')
          with ordinality as t (a, o)) = array['Ada L', 'Dee', 'Bob', 'Cy', 'Late'],
    'ordered by score';
  assert (select array_agg((a->>'score')::int order by o)
          from jsonb_array_elements(l->'athletes') with ordinality as t (a, o))
    = array[697, 301, 118, 85, 0], 'scores add up over the days';
  assert (select array_agg((a->>'rank')::int order by o)
          from jsonb_array_elements(l->'athletes') with ordinality as t (a, o))
    = array[1, 2, 3, 4, 5], 'places follow the score';
  assert (select array_agg((a->>'points')::int order by o)
          from jsonb_array_elements(l->'athletes') with ordinality as t (a, o))
    = array[2, 1, 2, 1, 0], 'points are the days completed, whatever the score';
  assert pg_temp.board_row(l, 'Ada L')->'daily_scores'
    = '[{"day_number": 1, "score": 407, "bonus": 0, "moves": 0},
        {"day_number": 2, "score": 290, "bonus": 0, "moves": 0}]'::jsonb
    and (pg_temp.board_row(l, 'Ada L')->>'score_today')::int = 0,
    'the graph gets one score per day worked';
  assert pg_temp.board_row(l, 'Cy')->'days_done' = '[2]'::jsonb
    and (pg_temp.board_row(l, 'Late')->>'first_day_number')::int = 2
    and (pg_temp.board_row(l, 'Ada L')->>'streak')::int = 0, 'rows carry what the graph needs';

  s := get_me((select token from participants where email = 'ada@example.com'));
  assert s->'days_missed' = '[3, 4, 5]'::jsonb and (s->>'streak')::int = 0
    and (s->>'day_number')::int = 6 and s->>'status' = 'active',
    'Ada missed days 3 to 5 and is on day 6';
  s := get_me((select token from participants where email = 'cy@example.com'));
  assert s->'days_missed' = '[1, 3, 4, 5]'::jsonb and (s->>'points')::int = 1, 'Cy: four misses';
  s := get_me((select token from participants where email = 'late@example.com'));
  assert s->'days_missed' = '[2, 3, 4, 5]'::jsonb and (s->>'rank')::int = 5,
    'the late joiner never missed day 1';
  assert (select count(*) from participants where eliminated_on is not null) = 0,
    'nobody is ever marked as eliminated';

  r := job_roster();
  assert (select bool_and((p->>'missed_yesterday')::boolean)
          from jsonb_array_elements(r->'participants') p), 'everyone missed yesterday';

  -- A miss never closes the door: Dee logs day 6 and closes in on Ada.
  s := check_in(td);
  assert (s->>'completed_now')::boolean and (s->>'points')::int = 2
    and (s->>'streak')::int = 1 and (s->>'rank')::int = 2 and (s->>'score')::int = 602,
    'Dee is second on score';
  assert s->'days_done' = '[1, 6]'::jsonb and s->'days_missed' = '[2, 3, 4, 5]'::jsonb,
    'her calendar shows both';
  l := leaderboard();
  assert l->'athletes'->1->>'name' = 'Dee' and (l->>'logged_count')::int = 1,
    'Dee comes second';
  assert (pg_temp.in_roster(job_roster(), 'dee@example.com')->>'missed_yesterday')::boolean,
    'logging today does not erase yesterday''s miss';
end
$$;

-- The day after: yesterday is no longer a miss for Dee, and her streak holds until tonight.
select pg_temp.set_clock('2026-12-13 09:00');

do $$
declare
  td text := (select token from participants where email = 'dee@example.com');
  s  jsonb := get_me(td);
begin
  assert (s->>'streak')::int = 1 and s->'days_missed' = '[2, 3, 4, 5]'::jsonb,
    'the streak ends yesterday while today is open';
  assert (pg_temp.in_roster(job_roster(), 'dee@example.com')->>'missed_yesterday')::boolean
    = false, 'Dee logged yesterday';
  s := check_in(td);
  assert (s->>'streak')::int = 2 and (s->>'points')::int = 3 and (s->>'rank')::int = 1,
    'two in a row, and alone in first place';
end
$$;

select pg_temp.set_clock('2026-12-15 09:00');

do $$
declare
  s jsonb := get_me((select token from participants where email = 'dee@example.com'));
begin
  assert (s->>'streak')::int = 0 and (s->>'points')::int = 3
    and s->'days_missed' = '[2, 3, 4, 5, 8]'::jsonb, 'a miss resets the streak, not the points';
end
$$;

-- -------------------------------------------------------------------------------------
-- A perfect score: Eve logs all 25 days
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-06 12:00');
select sign_up('eve@example.com', 'Eve', 2, null, null) \gset

do $$
declare
  te text := (select token from participants where email = 'eve@example.com');
  d  date;
  s  jsonb;
  l  jsonb;
begin
  for d in select generate_series(date '2026-12-07', date '2026-12-31', interval '1 day')::date
  loop
    perform pg_temp.set_clock(d + time '21:00');
    s := check_in(te);

    -- Streak bonus: 50 on the 5th day in a row, 75 on the 10th, ..., 150 on the 25th.
    if d = date '2026-12-10' then
      assert s->'next_bonus' = '{"days": 1, "amount": 50}'::jsonb and (s->>'bonus')::int = 0,
        'one more day for the first bonus';
    elsif d = date '2026-12-11' then
      assert (s->>'bonus_today')::int = 50 and (s->>'score_today')::int = 218
        and (s->>'bonus')::int = 50 and (s->>'score')::int = 890
        and s->'next_bonus' = '{"days": 5, "amount": 75}'::jsonb,
        'day 5 in a row: 168 for the work and 50 bonus';
      assert s->'bonus_today_parts' = '{"streak": 50, "tough_day": 0, "theme": 0}'::jsonb,
        'the bonus of day 5 is a streak bonus';
      assert (pg_temp.in_roster(job_roster(), 'eve@example.com')->>'score_today')::int = 218,
        'the roster counts the bonus in today''s score';
      l := leaderboard();
      assert (pg_temp.board_row(l, 'Eve')->'daily_scores'->4)
          = '{"day_number": 5, "score": 218, "bonus": 50, "moves": 0}'::jsonb
        and (pg_temp.board_row(l, 'Eve')->>'bonus')::int = 50
        and (pg_temp.board_row(l, 'Eve')->>'score_today')::int = 218,
        'the graph gets the bonus on the day it was earned';
    elsif d = date '2026-12-12' then
      assert (s->>'bonus_today')::int = 0 and (s->>'score_today')::int = 168
        and s->'bonus_today_parts' = '{"streak": 0, "tough_day": 0, "theme": 0}'::jsonb,
        'no bonus on day 6';
    end if;
  end loop;

  assert (s->>'bonus')::int = 500 and (s->>'score')::int = 4700
    and s->'next_bonus' = 'null'::jsonb, '25 days in a row: 4200 for the work and 500 bonus';

  assert (s->>'streak')::int = 25 and (s->>'points')::int = 25 and s->>'status' = 'active',
    '25 days logged';
  perform pg_temp.expect_error(
    format('select change_commitment(%L, 3, null, null)', te), 'challenge_over');

  perform pg_temp.set_clock('2027-01-01 08:00');
  s := get_me(te);
  assert s->>'phase' = 'after' and s->>'status' = 'finished', 'Eve finished';
  assert (s->>'points')::int = 25 and (s->>'streak')::int = 25 and (s->>'rank')::int = 1
    and s->'days_missed' = '[]'::jsonb and (s->>'possible_days')::int = 25,
    'a perfect score, and the streak is kept after the end';
  perform pg_temp.expect_error(format('select check_in(%L)', te), 'challenge_over');

  -- Everyone else finished too, with fewer points. Misses stop at the last day.
  s := get_me((select token from participants where email = 'late@example.com'));
  assert s->>'status' = 'finished' and (s->>'points')::int = 0
    and jsonb_array_length(s->'days_missed') = 24 and s->'days_missed'->>23 = '25',
    'the late joiner missed days 2 to 25, and nothing after';
  l := leaderboard();
  assert l->>'phase' = 'after' and (l->>'total')::int = 6 and (l->>'logged_count')::int = 0,
    'the final board has everyone';
  assert l->'athletes'->0->>'name' = 'Eve' and l->'athletes'->1->>'name' = 'Dee'
    and (l->'athletes'->1->>'rank')::int = 2 and (l->'athletes'->1->>'points')::int = 3,
    'Eve first with 25, Dee second with 3';
  assert jsonb_array_length(l->'athletes'->0->'days_done') = 25
    and (l->'athletes'->0->>'day_number')::int = 26, 'Eve''s row lists all 25 days';
  s := pg_temp.in_roster(job_roster(), 'eve@example.com');
  assert (s->>'points')::int = 25 and (s->>'rank')::int = 1
    and (s->>'missed_yesterday')::boolean = false and s->>'local_phase' = 'after',
    'roster: Eve on the morning after';
  s := pg_temp.in_roster(job_roster(), 'late@example.com');
  assert (s->>'missed_yesterday')::boolean and (s->>'rank')::int = 6,
    'roster: the last day can be missed too';
end
$$;

-- Every run of 5 days in a row pays again. Ray logs days 1 to 5, misses day 6, then
-- logs days 7 to 11: 50 twice. A miss just before a milestone resets the count.
select pg_temp.set_clock('2026-12-06 12:00');
select sign_up('ray@example.com', 'Ray', null, 20, null) \gset

do $$
declare
  tr text := (select token from participants where email = 'ray@example.com');
  d  date;
  s  jsonb;
begin
  for d in select generate_series(date '2026-12-07', date '2026-12-20', interval '1 day')::date
  loop
    perform pg_temp.set_clock(d + time '21:00');
    if d not in (date '2026-12-12', date '2026-12-16') then
      s := check_in(tr);
    end if;
  end loop;

  -- Runs: days 1-5 (50), days 7-9 (none), days 11-14 (none so far, 4 in a row).
  assert (s->>'bonus')::int = 50, 'the first run paid 50, the second broke at 3';
  assert s->'next_bonus' = '{"days": 1, "amount": 50}'::jsonb, 'one more day for 50 again';
  perform pg_temp.set_clock('2026-12-21 21:00');
  s := check_in(tr);
  assert (s->>'bonus')::int = 100 and (s->>'bonus_today')::int = 50,
    'a new run of 5 pays 50 again';
  assert (s->>'score')::int = 13 * 37 + 100, '13 days of 20 push-ups and two bonuses';

  -- The next milestone is out of reach when it would fall after the last day.
  perform pg_temp.set_clock('2026-12-28 09:00');
  assert get_me(tr)->'next_bonus' = 'null'::jsonb, 'a new run of 5 cannot end by December 31';
end
$$;

delete from participants where email = 'ray@example.com';

-- Special days: a tough day pays for completing it, a theme doubles one activity or pays
-- for logging all three. Only the rule of the athlete's current day is ever shown.
insert into day_rules (day, label, completion_bonus, double_activity, all_three_bonus)
values ('2026-12-12', 'Saturday: 50 points for completing your day.', 50, null, 0),
       ('2026-12-15', 'Push-ups score double.', 0, 'pushups', 0),
       ('2026-12-16', '75 points for logging all three activities.', 0, null, 75);

select pg_temp.set_clock('2026-12-06 12:00');
select sign_up('tia@example.com', 'Tia', 1, 30, 50) \gset

do $$
declare
  tt text := (select token from participants where email = 'tia@example.com');
  s  jsonb;
  l  jsonb;
begin
  perform pg_temp.set_clock('2026-12-11 10:00');
  assert get_me(tt)->'today_rule' = 'null'::jsonb, 'an ordinary day has no rule';

  perform pg_temp.set_clock('2026-12-12 10:00');
  s := get_me(tt);
  assert s->'today_rule'->>'label' = 'Saturday: 50 points for completing your day.'
    and (s->'today_rule'->>'completion_bonus')::int = 50, 'today''s rule is shown';
  l := leaderboard();
  assert l->'today_rule'->>'label' like 'Saturday%', 'the leaderboard shows today''s rule';
  assert l::text not like '%score double%' and l::text not like '%all three%'
    and s::text not like '%score double%' and s::text not like '%all three%'
    and l->'today_rule'->'double_activity' = 'null'::jsonb, 'future rules stay secret';
  assert (pg_temp.in_roster(job_roster(), 'tia@example.com')->'today_rule'->>'label')
    like 'Saturday%', 'the roster carries the rule for the morning email';
  s := log_progress(tt, 'pushups', 25);
  assert (s->>'bonus_today')::int = 0, 'no completion bonus before the day is complete';
  assert s->'bonus_today_parts' = '{"streak": 0, "tough_day": 0, "theme": 0}'::jsonb,
    'no bonus parts before the day is complete';
  s := check_in(tt);
  assert (s->>'bonus_today')::int = 50 and (s->>'score_today')::int = 100 + 50 + 35 + 50,
    'completing a tough day pays 50';
  assert s->'bonus_today_parts' = '{"streak": 0, "tough_day": 50, "theme": 0}'::jsonb,
    'the bonus of a tough day is a tough-day bonus';

  perform pg_temp.set_clock('2026-12-15 10:00');
  s := log_progress(tt, 'pushups', 25);
  assert (s->'score_by_activity'->>'pushups')::int = 88 and (s->>'score_today')::int = 88
    and s->'today_rule'->>'double_activity' = 'pushups', 'push-ups score double today';
  perform log_progress(tt, 'pushups', -25);

  perform pg_temp.set_clock('2026-12-16 10:00');
  s := log_progress(tt, 'miles', 1);
  s := log_progress(tt, 'pushups', 24);
  s := log_progress(tt, 'situps', 50);
  assert (s->>'bonus_today')::int = 0, '24 push-ups is not quite all three';
  s := log_progress(tt, 'pushups', 1);
  assert (s->>'bonus_today')::int = 75 and not (s->>'checked_in_today')::boolean,
    'all three activities logged: 75 bonus points, even before the day is complete';
  assert s->'bonus_today_parts' = '{"streak": 0, "tough_day": 0, "theme": 75}'::jsonb,
    'the all-three bonus is a theme bonus';
  assert (s->>'score')::int = 235 + 254, 'Tia: day 6 and day 10, each with its bonus';
  assert (pg_temp.board_row(leaderboard(), 'Tia')->'daily_scores')
    = '[{"day_number": 6, "score": 235, "bonus": 50, "moves": 0},
        {"day_number": 10, "score": 254, "bonus": 75, "moves": 0}]'::jsonb,
    'the graph gets each day with its bonus';
end
$$;

delete from participants where email = 'tia@example.com';

-- Several bonuses on one day: Uma's 5th day in a row is the Saturday, so she earns the
-- streak bonus and the tough-day bonus, and the parts add up to today's bonus.
select pg_temp.set_clock('2026-12-06 12:00');
select sign_up('uma@example.com', 'Uma', null, 20, null) \gset

do $$
declare
  tu text := (select token from participants where email = 'uma@example.com');
  d  date;
  s  jsonb;
begin
  for d in select generate_series(date '2026-12-08', date '2026-12-12', interval '1 day')::date
  loop
    perform pg_temp.set_clock(d + time '21:00');
    s := check_in(tu);
  end loop;

  assert (s->>'bonus_today')::int = 100
    and s->'bonus_today_parts' = '{"streak": 50, "tough_day": 50, "theme": 0}'::jsonb,
    'day 5 in a row on a Saturday: 50 for the streak and 50 for the tough day';
  assert (s->>'score_today')::int = 37 + 100 and (s->>'bonus')::int = 100,
    'the work and both bonuses count today';

  perform pg_temp.set_clock('2026-12-13 10:00');
  s := get_me(tu);
  assert s->'bonus_today_parts' = '{"streak": 0, "tough_day": 0, "theme": 0}'::jsonb
    and (s->>'bonus_today')::int = 0, 'a new day starts with no bonus';
end
$$;

delete from participants where email = 'uma@example.com';
delete from day_rules;

-- =====================================================================================
-- Time zones and partial progress. Clock times below are Central, as everywhere in this
-- file: Italy (Europe/Rome) is 7 hours ahead, Eastern 1 hour ahead, Pacific 2 hours behind.
-- =====================================================================================
truncate public.participants cascade;
truncate public.daily_content;

-- -------------------------------------------------------------------------------------
-- Sunday December 6, 10:00: sign-up with and without a zone
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-06 10:00');

do $$
declare
  s jsonb;
begin
  -- Italy: 17:00 on December 6, seven hours before the athlete's midnight.
  s := sign_up(p_email => 'rita@example.com', p_name => 'Rita', p_miles => 2,
               p_pushups => 50, p_tz => 'Europe/Rome');
  assert s->>'tz' = 'Europe/Rome' and s->'next_tz' = 'null'::jsonb, 'Rita is on Italy time';
  assert s->>'today' = '2026-12-06' and s->>'phase' = 'before', 'Rita: the day before day 1';
  assert (s->>'seconds_left')::int between 25190 and 25200, 'seven hours to midnight in Italy';
  assert s->'progress' = '{"miles": 0, "pushups": 0, "situps": null}'::jsonb,
    'progress starts at 0 for chosen activities and is null for the others';
  assert not (s ? 'completed_now'), 'completed_now only comes from check_in and log_progress';

  -- The call the old page makes: six named parameters, no p_tz.
  s := sign_up(p_email => 'carl@example.com', p_name => 'Carl', p_miles => null,
               p_pushups => 50, p_situps => null, p_pin => '123456');
  assert s->>'tz' = 'America/Chicago' and s->'next_tz' = 'null'::jsonb,
    'without p_tz the athlete is on Central';
  assert (s->>'has_pin')::boolean, 'the old call shape still sets the code';
  assert (s->>'seconds_left')::int between 50390 and 50400, 'fourteen hours to Central midnight';

  s := sign_up(p_email => 'sam@example.com', p_name => 'Sam', p_miles => 1,
               p_tz => 'America/Chicago');
  assert s->>'tz' = 'America/Chicago', 'Central can be chosen explicitly';
  assert (select count(*) from timezones) = 1, 'only a zone other than Central needs a row';

  perform sign_up(p_email => 'remo@example.com', p_name => 'Remo', p_pushups => 50,
                  p_tz => 'Europe/Rome');
  perform sign_up(p_email => 'paco@example.com', p_name => 'Paco', p_pushups => 20,
                  p_tz => 'America/Los_Angeles');
  perform sign_up(p_email => 'pia@example.com', p_name => 'Pia', p_pushups => 20,
                  p_tz => 'America/Los_Angeles');
  perform sign_up('pat@example.com', 'Pat', 2, 50, null);
  perform sign_up('ida@example.com', 'Ida', 3, null, 100);
  perform sign_up('pre@example.com', 'Pre', 1, null, null);

  perform pg_temp.expect_error(
    $q$select sign_up(p_email => 'x@example.com', p_name => 'X', p_miles => 2,
                      p_tz => 'Europe/Paris')$q$, 'bad_tz');
  perform pg_temp.expect_error(
    $q$select sign_up(p_email => 'x@example.com', p_name => 'X', p_miles => 2,
                      p_tz => '')$q$, 'bad_tz');
  perform pg_temp.expect_error(
    $q$select sign_up(p_email => 'x@example.com', p_name => 'X', p_miles => 2,
                      p_tz => 'Central')$q$, 'bad_tz');
  assert (select count(*) from participants where email = 'x@example.com') = 0,
    'a refused zone signs nobody up';

  -- A switch before the start applies from day 1; until then the old zone holds.
  s := set_timezone(pg_temp.token_of('pre@example.com'), 'Europe/Rome');
  assert s->>'tz' = 'America/Chicago', 'before the start the zone of today does not change';
  assert s->'next_tz' = '{"tz": "Europe/Rome", "effective_date": "2026-12-07"}'::jsonb,
    'a switch before the start waits for day 1';

  -- Nothing can be logged before the athlete's own day 1.
  perform pg_temp.expect_error(format(
    $q$select log_progress(%L, 'pushups', 10)$q$, pg_temp.token_of('pat@example.com')),
    'not_started');
end
$$;

-- -------------------------------------------------------------------------------------
-- December 6, 16:59 and 17:01: day 1 starts in Italy at 17:00 Central
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-06 16:59');

do $$
declare
  tr text := pg_temp.token_of('rita@example.com');
begin
  assert get_me(tr)->>'phase' = 'before', 'one minute before midnight in Italy: not started';
  perform pg_temp.expect_error(format('select check_in(%L)', tr), 'not_started');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'miles', 1)$q$, tr), 'not_started');
end
$$;

select pg_temp.set_clock('2026-12-06 17:01');

do $$
declare
  s jsonb := get_me(pg_temp.token_of('rita@example.com'));
  c jsonb := get_me(pg_temp.token_of('carl@example.com'));
begin
  assert s->>'phase' = 'during' and s->>'today' = '2026-12-07' and (s->>'day_number')::int = 1,
    'day 1 has started in Italy';
  assert (s->>'seconds_left')::int between 86330 and 86340, 'a whole day minus a minute left';
  assert c->>'phase' = 'before' and c->>'today' = '2026-12-06' and (c->>'day_number')::int = 0,
    'Central is still on the day before';
  assert leaderboard()->>'phase' = 'before' and leaderboard()->>'tz' = 'America/Chicago',
    'the leaderboard header stays on Central';
end
$$;

-- -------------------------------------------------------------------------------------
-- Monday December 7, 00:00:30: a switch made before the start applies on day 1
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-07 00:00:30');

do $$
declare
  s jsonb := get_me(pg_temp.token_of('pre@example.com'));
begin
  assert s->>'today' = '2026-12-07' and s->>'tz' = 'Europe/Rome' and s->'next_tz' = 'null'::jsonb,
    'day 1 runs on the zone chosen before the start';
  assert (s->>'seconds_left')::int between 61160 and 61170,
    'that day 1 began at Central midnight and ends at midnight in Italy, 17 hours later';
end
$$;

-- -------------------------------------------------------------------------------------
-- December 7, 10:00: partial progress
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-07 10:00');

do $$
declare
  tp text := pg_temp.token_of('pat@example.com');     -- 2 miles and 50 push-ups
  ti text := pg_temp.token_of('ida@example.com');     -- 3 miles and 100 sit-ups
  s  jsonb;
  l  jsonb;
  r  jsonb;
begin
  s := get_me(tp);
  assert s->'progress' = '{"miles": 0, "pushups": 0, "situps": null}'::jsonb, 'nothing done yet';

  -- Add, add again, correct, and never go below zero.
  s := log_progress(tp, 'pushups', 25);
  assert (s->'progress'->>'pushups')::int = 25 and (s->>'completed_now')::boolean = false,
    'first 25 push-ups';
  assert (s->>'checked_in_today')::boolean = false, 'a partial day is not logged';
  s := log_progress(tp, 'pushups', 10);
  assert (s->'progress'->>'pushups')::int = 35, 'amounts add up';
  s := log_progress(tp, 'pushups', -5);
  assert (s->'progress'->>'pushups')::int = 30, 'a negative amount is a correction';
  s := log_progress(tp, 'pushups', -1000);
  assert (s->'progress'->>'pushups')::int = 0, 'the total never goes below zero';

  -- Miles move in steps of 0.1.
  s := log_progress(tp, 'miles', 0.1);
  assert (s->'progress'->>'miles')::numeric = 0.1, 'a tenth of a mile';
  s := log_progress(tp, 'miles', 1.4);
  assert (s->'progress'->>'miles')::numeric = 1.5, 'tenths add up exactly';

  -- An activity outside the commitment can be logged: it earns score and nothing else.
  s := log_progress(tp, 'situps', 100);
  assert s->'progress' = '{"miles": 1.5, "pushups": 0, "situps": null}'::jsonb
    and (s->>'completed_now')::boolean = false,
    'sit-ups are not a target for Pat, so progress does not list them';
  assert s->'work_today' = '{"miles": 1.5, "pushups": 0, "situps": 100}'::jsonb
    and s->'score_by_activity' = '{"miles": 136, "pushups": 0, "situps": 59}'::jsonb
    and (s->>'score_today')::int = 195 and (s->>'score')::int = 195,
    'but they are logged and they score';
  s := log_progress(tp, 'situps', -100);
  assert (s->>'score')::int = 136 and (s->'work_today'->>'situps')::int = 0,
    'a correction takes the score back';

  -- Unknown activities, and amounts that make no sense.
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'squats', 10)$q$, tp), 'bad_activity');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, null, 10)$q$, tp), 'bad_activity');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'pushups', 0)$q$, tp), 'bad_amount');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'pushups', null)$q$, tp), 'bad_amount');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'pushups', 'NaN')$q$, tp), 'bad_amount');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'pushups', 2.5)$q$, tp), 'bad_amount');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'miles', 0.25)$q$, tp), 'bad_amount');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'pushups', 2001)$q$, tp), 'bad_amount');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'pushups', -2001)$q$, tp), 'bad_amount');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'miles', 30.1)$q$, tp), 'bad_amount');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'miles', 'Infinity')$q$, tp), 'bad_amount');
  perform pg_temp.expect_error($q$select log_progress('nope', 'miles', 1)$q$, 'unknown_token');
  s := get_me(tp);
  assert s->'progress' = '{"miles": 1.5, "pushups": 0, "situps": null}'::jsonb,
    'refused amounts change nothing';

  -- The day logs itself when the last target is reached, and says so exactly once.
  s := log_progress(tp, 'pushups', 50);
  assert (s->>'completed_now')::boolean = false and (s->>'checked_in_today')::boolean = false,
    'one target reached is not the whole day';
  s := log_progress(tp, 'miles', 0.5);
  assert (s->>'completed_now')::boolean and (s->>'checked_in_today')::boolean,
    'every target reached: the day is logged by that call';
  assert (s->>'streak')::int = 1 and s->'days_done' = '[1]'::jsonb, 'day 1 counts';
  s := log_progress(tp, 'miles', 0.1);
  assert (s->>'completed_now')::boolean = false and (s->'progress'->>'miles')::numeric = 2.1,
    'more than the target is kept, and the day is not announced twice';

  -- A correction after the day is logged does not unlog it.
  s := log_progress(tp, 'miles', -1);
  assert (s->'progress'->>'miles')::numeric = 1.1 and (s->>'checked_in_today')::boolean,
    'a logged day stays logged';
  s := log_progress(tp, 'miles', 0.9);
  assert (s->>'completed_now')::boolean = false and (s->>'streak')::int = 1,
    'reaching the target a second time logs nothing new';

  -- Totals above the target are shown; a day's total stops at 2000 reps or 30 miles.
  s := log_progress(tp, 'pushups', 100);
  assert (s->'progress'->>'pushups')::int = 150, '150 push-ups on a target of 50';
  s := log_progress(tp, 'pushups', 1850);
  assert (s->'progress'->>'pushups')::int = 2000, 'exactly 2000 reps is the ceiling';
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'pushups', 1)$q$, tp), 'bad_amount');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'miles', 28.1)$q$, tp), 'bad_amount');
  s := log_progress(tp, 'miles', 28);
  assert (s->'progress'->>'miles')::numeric = 30, 'exactly 30 miles is the ceiling';
  perform log_progress(tp, 'pushups', -1850);
  s := log_progress(tp, 'miles', -28);
  assert s->'progress' = '{"miles": 2.0, "pushups": 150, "situps": null}'::jsonb,
    'back to sensible numbers';
  assert (s->>'score')::int = 336, '2 miles are worth 168 and 150 push-ups 168';

  -- "I did it" fills every chosen activity up to its target, and never lowers a total.
  s := log_progress(ti, 'situps', 130);
  assert (s->>'completed_now')::boolean = false, 'Ida has not run yet';
  s := check_in(ti);
  assert (s->>'completed_now')::boolean and (s->>'checked_in_today')::boolean,
    'one tap logs the day';
  assert s->'progress' = '{"miles": 3.0, "pushups": null, "situps": 130}'::jsonb,
    'the tap raises miles to the target and keeps the 130 sit-ups';
  s := check_in(ti);
  assert (s->>'completed_now')::boolean = false and (s->>'streak')::int = 1,
    'a second tap logs nothing new';
  s := log_progress(ti, 'miles', -3);
  assert (s->'progress'->>'miles')::numeric = 0 and (s->>'checked_in_today')::boolean,
    'Ida stays logged after a correction too';

  -- Progress is public on the leaderboard and goes to the email scripts.
  l := leaderboard();
  assert pg_temp.board_row(l, 'Pat')->'progress'
    = '{"miles": 2.0, "pushups": 150, "situps": null}'::jsonb, 'leaderboard row carries progress';
  assert pg_temp.board_row(l, 'Pat')->'work_today'
    = '{"miles": 2.0, "pushups": 150, "situps": 0}'::jsonb
    and (pg_temp.board_row(l, 'Pat')->>'score')::int = 336
    and (pg_temp.board_row(l, 'Pat')->>'rank')::int = 1,
    'and the work and the score, which put Pat in front';
  assert (pg_temp.board_row(l, 'Ida')->>'score')::int = 72
    and (pg_temp.board_row(l, 'Ida')->>'points')::int = 1,
    'Ida keeps her day, and scores only what is still logged after her correction';
  assert (pg_temp.board_row(l, 'Pat')->>'logged_today')::boolean, 'Pat is logged';
  assert pg_temp.board_row(l, 'Carl')->'progress'
    = '{"miles": null, "pushups": 0, "situps": null}'::jsonb, 'Carl has done nothing yet';
  r := job_roster();
  assert pg_temp.in_roster(r, 'pat@example.com')->'progress'
    = '{"miles": 2.0, "pushups": 150, "situps": null}'::jsonb, 'roster carries progress';
  assert (pg_temp.in_roster(r, 'ida@example.com')->>'checked_in_today')::boolean,
    'roster knows Ida is logged';
end
$$;

-- -------------------------------------------------------------------------------------
-- December 7, 16:59: the last minute of day 1 in Italy
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-07 16:59');

do $$
declare
  s jsonb;
begin
  s := check_in(pg_temp.token_of('rita@example.com'));
  assert s->>'today' = '2026-12-07' and s->'days_done' = '[1]'::jsonb,
    'a check-in at 16:59 Central counts for December 7 in Italy';
  assert (s->>'seconds_left')::int between 50 and 60, 'under a minute left on her clock';
  assert (s->>'completed_now')::boolean, 'that tap logged the day';
  assert get_me(pg_temp.token_of('remo@example.com'))->>'status' = 'active',
    'Remo has not logged, but his day is not over';
end
$$;

-- -------------------------------------------------------------------------------------
-- December 7, 17:01: midnight has passed in Italy, not in Central
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-07 17:01');

insert into public.daily_content (day, subject, headline, body, source)
values ('2026-12-07', 'Day 1', 'One', 'Text for day one.', 'prewritten'),
       ('2026-12-08', 'Day 2', 'Two', 'Text for day two.', 'prewritten'),
       ('2026-12-09', 'Day 3', 'Three', 'Text for day three.', 'prewritten');

do $$
declare
  tr text := pg_temp.token_of('rita@example.com');
  tm text := pg_temp.token_of('remo@example.com');
  tc text := pg_temp.token_of('carl@example.com');
  s  jsonb;
  l  jsonb;
  r  jsonb;
  p  jsonb;
begin
  -- Rita is on her day 2; a check-in now counts for December 8.
  s := get_me(tr);
  assert s->>'today' = '2026-12-08' and (s->>'day_number')::int = 2, 'Rita is on day 2';
  assert (s->>'checked_in_today')::boolean = false, 'her day 2 is not logged yet';
  assert s->'progress' = '{"miles": 0, "pushups": 0, "situps": null}'::jsonb,
    'progress starts again at 0 on a new day';
  assert (s->>'seconds_left')::int between 86330 and 86340, 'a whole day minus a minute';
  perform pg_temp.expect_error(
    format('select check_in(%L, %L)', tr, '2026-12-07/123e4567-e89b-12d3-a456-426614174000.jpg'),
    'bad_photo');
  s := check_in(tr, '2026-12-08/123e4567-e89b-12d3-a456-426614174000.jpg');
  assert s->'days_done' = '[1, 2]'::jsonb, 'a check-in at 17:01 Central counts for December 8';
  assert s->>'photo_path' like '2026-12-08/%', 'photos are filed under her own day';

  -- Her changes apply from her own next day.
  s := change_commitment(tr, 3, null, null);
  assert s->'next_commitment'->>'effective_date' = '2026-12-09',
    'a new commitment starts on her December 9';

  -- Remo missed day 1: the miss counts from midnight in Italy, and he is on his day 2.
  s := get_me(tm);
  assert s->>'status' = 'active' and s->'days_missed' = '[1]'::jsonb
    and s->>'today' = '2026-12-08' and (s->>'points')::int = 0,
    'Remo''s day 1 is a miss as soon as it is over in Italy';
  assert (pg_temp.in_roster(job_roster(), 'remo@example.com')->>'missed_yesterday')::boolean,
    'roster: Remo missed his yesterday';

  -- Carl, on Central, has not logged either, and still has seven hours.
  s := get_me(tc);
  assert s->>'status' = 'active' and s->>'today' = '2026-12-07'
    and s->'days_missed' = '[]'::jsonb, 'Central is still on day 1, so no miss for Carl yet';
  assert (s->>'seconds_left')::int between 25130 and 25140, 'Carl has until Central midnight';

  -- The leaderboard: header on Central, each row on the athlete's own day.
  l := leaderboard();
  assert (l->>'day_number')::int = 1 and l->>'today' = '2026-12-07' and l->>'phase' = 'during',
    'header: day 1';
  assert l->>'tz' = 'America/Chicago', 'header names its zone';
  assert (l->>'seconds_left')::int between 25130 and 25140, 'header counts to Central midnight';
  p := pg_temp.board_row(l, 'Rita');
  assert p->>'tz' = 'Europe/Rome' and (p->>'day_number')::int = 2, 'Rita''s row: Italy, day 2';
  assert (p->>'logged_today')::boolean and p->>'photo_path' like '2026-12-08/%',
    'Rita''s row shows her own day';
  assert p->'progress' = '{"miles": 2.0, "pushups": 50, "situps": null}'::jsonb
    and (p->>'miles')::numeric = 2 and (p->>'pushups')::int = 50,
    'the tap filled her progress; targets are those of her day';
  p := pg_temp.board_row(l, 'Carl');
  assert p->>'tz' = 'America/Chicago' and (p->>'day_number')::int = 1,
    'Carl''s row: Central, day 1';
  assert (p->>'logged_today')::boolean = false, 'Carl has not logged';
  p := pg_temp.board_row(l, 'Remo');
  assert (p->>'day_number')::int = 2 and (p->>'points')::int = 0
    and (p->>'logged_today')::boolean = false and p->'days_done' = '[]'::jsonb,
    'Remo''s row: on his day 2 with no point';
  assert (pg_temp.board_row(l, 'Rita')->>'points')::int = 2
    and (pg_temp.board_row(l, 'Rita')->>'rank')::int = 1
    and pg_temp.board_row(l, 'Rita')->'days_done' = '[1, 2]'::jsonb,
    'Rita leads: her day 2 already counts';
  assert l::text not like '%example.com%' and l::text not like '%' || tr || '%',
    'still no emails or tokens';

  -- The roster describes each athlete on their own clock.
  r := job_roster();
  p := pg_temp.in_roster(r, 'rita@example.com');
  assert p->>'tz' = 'Europe/Rome' and p->>'local_today' = '2026-12-08'
    and (p->>'local_day_number')::int = 2 and p->>'local_phase' = 'during',
    'roster: Rita is on her day 2';
  assert (p->>'local_hour')::int = 0, 'just past midnight in Italy';
  assert (p->>'seconds_left')::int between 86330 and 86340, 'roster: seconds on her clock';
  assert (p->>'checked_in_today')::boolean and (p->>'streak')::int = 2, 'roster: Rita is logged';
  assert (p->>'miles')::numeric = 2 and p->'progress'->>'pushups' = '50', 'roster: day 2 target';
  p := pg_temp.in_roster(r, 'carl@example.com');
  assert p->>'tz' = 'America/Chicago' and p->>'local_today' = '2026-12-07'
    and (p->>'local_day_number')::int = 1 and (p->>'local_hour')::int = 17,
    'roster: Carl is on day 1 at 5 PM';
  assert (p->>'checked_in_today')::boolean = false, 'roster: Carl has not logged';
  p := pg_temp.in_roster(r, 'paco@example.com');
  assert p->>'tz' = 'America/Los_Angeles' and (p->>'local_hour')::int = 15,
    'roster: 3 PM on the Pacific coast';
  assert (r->>'day_number')::int = 1 and r->>'today' = '2026-12-07', 'roster header on Central';
  assert (select array_agg(k order by k) from jsonb_object_keys(r->'contents') k)
    = array['2026-12-07', '2026-12-08'], 'contents has one entry per day in use';
  assert r->'contents'->'2026-12-08'->>'subject' = 'Day 2', 'contents carries the row';

  -- Emails are recorded and reported under the athlete's own day.
  assert job_log_email((select id from participants where token = tr), 'morning'), 'Rita morning';
  assert job_log_email((select id from participants where token = tc), 'morning'), 'Carl morning';
  assert not job_log_email((select id from participants where token = tr), 'morning'),
    'not twice on the same day of hers';
  assert (select day from email_log e join participants q on q.id = e.participant_id
          where q.token = tr) = date '2026-12-08', 'Rita''s email is filed under December 8';
  assert (select day from email_log e join participants q on q.id = e.participant_id
          where q.token = tc) = date '2026-12-07', 'Carl''s email is filed under December 7';

  update config set mailer_key_hash =
    encode(sha256(convert_to('test-mailer-key-0123456789abcdef0123', 'UTF8')), 'hex');
  r := mailer_roster('test-mailer-key-0123456789abcdef0123');
  assert r->'content'->>'subject' = 'Day 1', 'content is still the Central day';
  assert r->'contents'->'2026-12-08'->>'headline' = 'Two', 'the mailer gets contents too';
  assert pg_temp.in_roster(r, 'rita@example.com')->'emails_sent' = '["morning"]'::jsonb
    and pg_temp.in_roster(r, 'carl@example.com')->'emails_sent' = '["morning"]'::jsonb,
    'both mornings are reported';
  update config set mailer_key_hash = null;

  -- A pending switch: replaced by another choice, cancelled by choosing the current zone.
  perform check_in(tc);
  s := set_timezone(tc, 'Europe/Rome');
  assert s->>'tz' = 'America/Chicago'
    and s->'next_tz' = '{"tz": "Europe/Rome", "effective_date": "2026-12-08"}'::jsonb,
    'the switch waits for his next day';
  s := set_timezone(tc, 'America/New_York');
  assert s->'next_tz' = '{"tz": "America/New_York", "effective_date": "2026-12-08"}'::jsonb,
    'a second choice replaces the first';
  assert (select count(*) from timezones z join participants q on q.id = z.participant_id
          where q.token = tc) = 1, 'one pending switch at most';
  s := set_timezone(tc, 'America/Chicago');
  assert s->>'tz' = 'America/Chicago' and s->'next_tz' = 'null'::jsonb,
    'choosing the current zone cancels the switch';
  assert (select count(*) from timezones z join participants q on q.id = z.participant_id
          where q.token = tc) = 0, 'nothing is left pending';
  s := set_timezone(tc, 'America/Chicago');
  assert s->'next_tz' = 'null'::jsonb, 'choosing the current zone again is harmless';

  perform pg_temp.expect_error(
    format($q$select set_timezone(%L, 'Asia/Tokyo')$q$, tc), 'bad_tz');
  perform pg_temp.expect_error(format($q$select set_timezone(%L, null)$q$, tc), 'bad_tz');
  perform pg_temp.expect_error(
    $q$select set_timezone('nope', 'Europe/Rome')$q$, 'unknown_token');

  perform check_in(pg_temp.token_of('sam@example.com'));
end
$$;

-- -------------------------------------------------------------------------------------
-- Tuesday December 8, 00:00:30: Central moves to day 2, Italy is still on its December 8
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-08 00:00:30');

do $$
declare
  s jsonb;
  r jsonb;
begin
  s := get_me(pg_temp.token_of('pat@example.com'));
  assert s->>'today' = '2026-12-08' and (s->>'streak')::int = 1, 'Pat is on day 2';
  assert s->'progress' = '{"miles": 0, "pushups": 0, "situps": null}'::jsonb
    and (s->>'checked_in_today')::boolean = false, 'yesterday''s progress does not carry over';

  r := job_roster();
  assert pg_temp.in_roster(r, 'carl@example.com')->'emails_sent' = '[]'::jsonb,
    'Carl''s new day has no morning email yet';
  assert pg_temp.in_roster(r, 'rita@example.com')->'emails_sent' = '["morning"]'::jsonb,
    'Rita''s day has not changed, so her morning email still shows';
  assert (pg_temp.in_roster(r, 'rita@example.com')->>'local_hour')::int = 7, '7 AM in Italy';
end
$$;

-- -------------------------------------------------------------------------------------
-- December 8, 01:30: the Pacific coast is still on December 7
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-08 01:30');

do $$
declare
  tp text := pg_temp.token_of('paco@example.com');
  s  jsonb;
  l  jsonb;
  p  jsonb;
begin
  s := get_me(tp);
  assert s->>'today' = '2026-12-07' and (s->>'day_number')::int = 1 and s->>'status' = 'active',
    'Paco is still on day 1 at 01:30 Central';
  assert (s->>'seconds_left')::int between 1790 and 1800, 'half an hour left on his clock';
  assert get_me(pg_temp.token_of('pia@example.com'))->>'status' = 'active',
    'Pia has not logged, but her day 1 is not over';

  s := check_in(tp);
  assert s->'days_done' = '[1]'::jsonb, 'his check-in counts for December 7';

  l := leaderboard();
  assert (l->>'day_number')::int = 2, 'the header is on day 2';
  p := pg_temp.board_row(l, 'Paco');
  assert p->>'tz' = 'America/Los_Angeles' and (p->>'day_number')::int = 1
    and (p->>'logged_today')::boolean, 'Paco''s row is his day 1, logged';
  p := pg_temp.in_roster(job_roster(), 'paco@example.com');
  assert p->>'local_today' = '2026-12-07' and (p->>'local_hour')::int = 23,
    'roster: 11 PM on December 7 for Paco';

  -- A Pacific athlete who joins now owes their own December 7, which is still running.
  s := sign_up(p_email => 'lpac@example.com', p_name => 'Lpac', p_miles => 1,
               p_tz => 'America/Los_Angeles');
  assert s->>'today' = '2026-12-07' and (s->>'first_day_number')::int = 1,
    'first day is the local date in the chosen zone';
end
$$;

select pg_temp.set_clock('2026-12-08 02:01');

do $$
declare
  s jsonb;
begin
  s := get_me(pg_temp.token_of('paco@example.com'));
  assert s->>'today' = '2026-12-08' and s->>'status' = 'active' and (s->>'streak')::int = 1,
    'Paco moves to day 2 at Pacific midnight';
  s := get_me(pg_temp.token_of('pia@example.com'));
  assert s->>'status' = 'active' and s->'days_missed' = '[1]'::jsonb
    and s->>'today' = '2026-12-08',
    'Pia''s day 1 is a miss at Pacific midnight, two hours after Central';
end
$$;

-- -------------------------------------------------------------------------------------
-- December 8, 16:00 (11 PM in Italy): Rita moves to the Pacific coast
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-08 16:00');

do $$
declare
  tr text := pg_temp.token_of('rita@example.com');
  s  jsonb;
begin
  s := set_timezone(tr, 'America/Los_Angeles');
  assert s->>'today' = '2026-12-08' and s->>'tz' = 'Europe/Rome', 'today stays on Italy time';
  assert (s->>'seconds_left')::int between 3590 and 3600,
    'today is not extended: one hour left, as before the switch';
  assert s->'next_tz' = '{"tz": "America/Los_Angeles", "effective_date": "2026-12-09"}'::jsonb,
    'the Pacific coast starts tomorrow';

  perform check_in(pg_temp.token_of('sam@example.com'));
end
$$;

select pg_temp.set_clock('2026-12-08 17:01');

do $$
declare
  s jsonb := get_me(pg_temp.token_of('rita@example.com'));
begin
  assert s->>'today' = '2026-12-09' and s->>'tz' = 'America/Los_Angeles'
    and s->'next_tz' = 'null'::jsonb, 'her December 9 is on Pacific time';
  assert (s->>'seconds_left')::int between 118730 and 118740,
    'the first day after a move west is long: 33 hours, to Pacific midnight';
  assert s->>'status' = 'active' and (s->>'streak')::int = 2, 'nothing was lost in the move';
  assert (s->'commitment'->>'miles')::numeric = 3 and s->'commitment'->>'pushups' is null,
    'the commitment changed yesterday applies on her December 9';
end
$$;

-- -------------------------------------------------------------------------------------
-- December 8, 18:00: sign-up is still open (Central); in Italy it is already December 9
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-08 18:00');

do $$
declare
  s jsonb;
  r jsonb;
begin
  s := sign_up(p_email => 'lrom@example.com', p_name => 'Lrom', p_situps => 50,
               p_tz => 'Europe/Rome');
  assert s->>'today' = '2026-12-09' and (s->>'first_day_number')::int = 3
    and (s->>'day_number')::int = 3, 'joining from Italy now starts on December 9';

  r := job_roster();
  assert (select array_agg(k order by k) from jsonb_object_keys(r->'contents') k)
    = array['2026-12-08', '2026-12-09'], 'contents follows the days in use';
end
$$;

select pg_temp.set_clock('2026-12-09 00:30');

select pg_temp.expect_error(
  $q$select sign_up(p_email => 'toolate@example.com', p_name => 'Too Late', p_miles => 1,
                    p_tz => 'America/Los_Angeles')$q$, 'signup_closed');

-- -------------------------------------------------------------------------------------
-- Wednesday December 9, 10:00: Sam moves from Central to Italy
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-09 10:00');

do $$
declare
  ts text := pg_temp.token_of('sam@example.com');
  s  jsonb;
begin
  s := set_timezone(ts, 'Europe/Rome');
  assert s->>'today' = '2026-12-09' and s->>'tz' = 'America/Chicago', 'today stays on Central';
  assert (s->>'seconds_left')::int between 50390 and 50400, 'today still ends at Central midnight';
  assert s->'next_tz' = '{"tz": "Europe/Rome", "effective_date": "2026-12-10"}'::jsonb,
    'Italy starts tomorrow';

  -- 17:01 Central is past midnight in Italy, but his December 9 is a Central day.
  perform pg_temp.set_clock('2026-12-09 17:01');
  s := get_me(ts);
  assert s->>'today' = '2026-12-09' and s->>'tz' = 'America/Chicago'
    and s->'next_tz'->>'tz' = 'Europe/Rome', 'the switch stays pending until it applies';
  assert (s->>'seconds_left')::int between 25130 and 25140, 'seven hours left, on Central';
  perform check_in(ts);

  perform pg_temp.set_clock('2026-12-10 00:00:30');
  s := get_me(ts);
  assert s->>'today' = '2026-12-10' and s->>'tz' = 'Europe/Rome' and s->'next_tz' = 'null'::jsonb,
    'the next day is on Italy time and nothing is pending';
  assert (s->>'seconds_left')::int between 61160 and 61170,
    'that day ends at midnight in Italy, 17 hours after it began';
  assert s->>'status' = 'active' and (s->>'checked_in_today')::boolean = false, 'a fresh day';
end
$$;

-- Walk the clock in half-hour steps across the switch: Sam's day only ever moves forward
-- by one, at Central midnight for the last Central day and at 17:00 Central from then on.
do $$
declare
  ts      text := pg_temp.token_of('sam@example.com');
  v_clock timestamp := '2026-12-09 23:00';
  v_seen  date := date '2026-12-09';
  v_today date;
  v_turns text := '';
  s       jsonb;
begin
  while v_clock <= timestamp '2026-12-12 00:00' loop
    perform pg_temp.set_clock(v_clock);
    s := get_me(ts);
    v_today := (s->>'today')::date;

    assert v_today in (v_seen, v_seen + 1), format('at %s the day jumped to %s', v_clock, v_today);

    if v_today <> v_seen then
      v_turns := v_turns || to_char(v_clock, 'MM-DD HH24:MI') || ' ';
      v_seen := v_today;
    end if;

    if not (s->>'checked_in_today')::boolean then
      s := check_in(ts);
    end if;

    v_clock := v_clock + interval '30 minutes';
  end loop;

  assert v_turns = '12-10 00:00 12-10 17:00 12-11 17:00 ',
    format('days turned at %s', v_turns);
  assert s->'days_done' = '[1, 2, 3, 4, 5, 6]'::jsonb and s->>'status' = 'active',
    'no day was skipped or doubled across the switch';
end
$$;

-- -------------------------------------------------------------------------------------
-- The last day and after, on an athlete's own clock: Lena, in Italy, logs all 25 days
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-06 12:00');

do $$
declare
  tl text;
  d  date;
  s  jsonb;
  l  jsonb;
begin
  tl := sign_up(p_email => 'lena@example.com', p_name => 'Lena', p_pushups => 20,
                p_tz => 'Europe/Rome')->>'token';

  for d in select generate_series(date '2026-12-07', date '2026-12-31', interval '1 day')::date
  loop
    perform pg_temp.set_clock(d + time '12:00');
    s := log_progress(tl, 'pushups', 20);
    assert (s->>'completed_now')::boolean, format('Lena logged %s by reaching her target', d);
  end loop;

  assert (s->>'streak')::int = 25 and s->>'status' = 'active', '25 days logged';

  -- No next day is left for a switch; choosing the current zone is still harmless.
  perform pg_temp.expect_error(
    format($q$select set_timezone(%L, 'America/Chicago')$q$, tl), 'challenge_over');
  assert set_timezone(tl, 'Europe/Rome')->'next_tz' = 'null'::jsonb, 'nothing to cancel';
  perform pg_temp.expect_error(
    format('select change_commitment(%L, null, 30, null)', tl), 'challenge_over');

  -- 17:01 Central on December 31: the challenge is over in Italy, not yet in Central.
  perform pg_temp.set_clock('2026-12-31 17:01');
  s := get_me(tl);
  assert s->>'phase' = 'after' and s->>'status' = 'finished' and s->>'today' = '2027-01-01',
    'Lena finished at midnight in Italy';
  perform pg_temp.expect_error(format('select check_in(%L)', tl), 'challenge_over');
  perform pg_temp.expect_error(
    format($q$select log_progress(%L, 'pushups', 20)$q$, tl), 'challenge_over');
  perform pg_temp.expect_error(
    format($q$select set_timezone(%L, 'America/Chicago')$q$, tl), 'challenge_over');

  l := leaderboard();
  assert l->>'phase' = 'during' and (l->>'day_number')::int = 25, 'the header is on day 25';
  assert (pg_temp.board_row(l, 'Lena')->>'day_number')::int = 26, 'Lena''s row is past the end';
  s := pg_temp.in_roster(job_roster(), 'lena@example.com');
  assert s->>'local_phase' = 'after' and (s->>'local_day_number')::int = 26
    and (s->>'points')::int = 25 and (s->>'streak')::int = 25
    and (s->>'missed_yesterday')::boolean = false, 'roster: Lena has finished on her clock';
end
$$;

-- =====================================================================================
-- Big moves: heists, duels and the final wager. Clock times are Central, as everywhere
-- in this file. Work points are plain (no theme doubling, no bonus); a target day is what
-- the day's commitment is worth on the plain table.
--   Hal  Central  1 mile, 30 push-ups, 60 sit-ups   target day 191 (the flyer's example)
--   Ivy  Italy    100 push-ups                      target day 124
--   Jon  Pacific  2 miles                           target day 168
--   Kit  Central  100 sit-ups                       target day  59
--   Max  Central  1 mile                            target day 100
--   Lou  Central  1 mile                            target day 100
-- =====================================================================================

truncate public.participants cascade;
delete from public.day_rules;

-- The public id of the athlete with this email.
create or replace function pg_temp.pid_of(p_email text) returns uuid
language sql as $$
  select public_id from public.participants where email = p_email
$$;

-- A photo for one athlete's check-in of one day, set directly (uploads are not tested here).
create or replace function pg_temp.add_photo(p_email text, p_day date) returns void
language sql as $$
  update public.checkins set photo_path = p_day::text || '/' || gen_random_uuid() || '.jpg'
  where participant_id = (select id from public.participants where email = p_email)
    and day = p_day
$$;

-- One duel of an athlete's state, by the other athlete's name and the day.
create or replace function pg_temp.duel_in(p_state jsonb, p_other text, p_day date)
returns jsonb
language sql as $$
  select d from jsonb_array_elements(p_state->'duels') d
  where d->'opponent'->>'name' = p_other and (d->>'day')::date = p_day
  order by d->>'status' in ('pending', 'accepted') desc limit 1
$$;

-- The state as the pages see it once the hints have come (my_hints): each duel with its plan
-- (null when there is none) and pass.
create or replace function pg_temp.me_h(p_token text)
returns jsonb
language sql as $$
  select x.s || jsonb_build_object('pass', x.h->'pass', 'duels', coalesce((
    select jsonb_agg(d.v || jsonb_build_object('plan',
             coalesce(x.h->'plans'->(d.v->>'id'), 'null'::jsonb)) order by d.n)
    from jsonb_array_elements(x.s->'duels') with ordinality d(v, n)), '[]'::jsonb))
  from (select get_me(p_token) as s, my_hints(p_token) as h) x
$$;

-- The id of the live duel (pending or accepted) between two athletes on one day, or else
-- of their latest one.
create or replace function pg_temp.duel_id(p_challenger text, p_opponent text, p_day date)
returns uuid
language sql as $$
  select d.id from public.duels d
  join public.participants c on c.id = d.challenger_id
  join public.participants o on o.id = d.opponent_id
  where c.email = p_challenger and o.email = p_opponent and d.day = p_day
  order by d.status in ('pending', 'accepted') desc, d.created_at desc limit 1
$$;

-- -------------------------------------------------------------------------------------
-- The public key cannot touch the new tables or the internal functions
-- -------------------------------------------------------------------------------------
set role anon;
select pg_temp.expect_error('select * from public.heists', 'permission denied for table heists');
select pg_temp.expect_error('select * from public.duels', 'permission denied for table duels');
select pg_temp.expect_error('select * from public.wagers', 'permission denied for table wagers');
select pg_temp.expect_error('select public.aor_moves_state(gen_random_uuid())',
                            'permission denied for function aor_moves_state');
select pg_temp.expect_error('select * from public.aor_move_points(gen_random_uuid())',
                            'permission denied for function aor_move_points');
select pg_temp.expect_error('select public.aor_target_day(gen_random_uuid(), current_date)',
                            'permission denied for function aor_target_day');
select pg_temp.expect_error('select * from public.aor_duel_outcome(gen_random_uuid())',
                            'permission denied for function aor_duel_outcome');
select pg_temp.expect_error('select * from public.aor_transfers(gen_random_uuid())',
                            'permission denied for function aor_transfers');
select pg_temp.expect_error(
  'select * from public.aor_wager_goals(gen_random_uuid(), current_date, 2)',
  'permission denied for function aor_wager_goals');
select pg_temp.expect_error('select public.aor_wager_percent(2)',
                            'permission denied for function aor_wager_percent');
select pg_temp.expect_error('select public.aor_wager_stake(100, 2)',
                            'permission denied for function aor_wager_stake');
select pg_temp.expect_error('select public.aor_wager_base(gen_random_uuid())',
                            'permission denied for function aor_wager_base');
select pg_temp.expect_error('select public.aor_amounts_json(1, 20, 50)',
                            'permission denied for function aor_amounts_json');
select pg_temp.expect_error('select * from public.aor_wager_outcome(gen_random_uuid())',
                            'permission denied for function aor_wager_outcome');
select pg_temp.expect_error('select public.aor_lock_athletes(array[gen_random_uuid()])',
                            'permission denied for function aor_lock_athletes');
select pg_temp.expect_error($q$select public.claim_heist('nope', gen_random_uuid())$q$,
                            'unknown_token');
select pg_temp.expect_error(
  $q$select public.challenge_duel('nope', gen_random_uuid(), date '2026-12-20', 100)$q$,
  'unknown_token');
select pg_temp.expect_error($q$select public.respond_duel('nope', gen_random_uuid(), true)$q$,
                            'unknown_token');
select pg_temp.expect_error($q$select public.cancel_duel('nope', gen_random_uuid())$q$,
                            'unknown_token');
select pg_temp.expect_error($q$select public.set_wager('nope', 2)$q$, 'unknown_token');
select pg_temp.expect_error($q$select public.clear_wager('nope')$q$, 'unknown_token');
reset role;

-- -------------------------------------------------------------------------------------
-- December 6: sign-up; no heist before the start
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-06 12:00');

do $$
declare
  s jsonb;
begin
  perform sign_up(p_email => 'hal@example.com', p_name => 'Hal', p_miles => 1,
                  p_pushups => 30, p_situps => 60);
  perform sign_up(p_email => 'ivy@example.com', p_name => 'Ivy', p_pushups => 100,
                  p_tz => 'Europe/Rome');
  perform sign_up(p_email => 'jon@example.com', p_name => 'Jon', p_miles => 2,
                  p_tz => 'America/Los_Angeles');
  perform sign_up(p_email => 'kit@example.com', p_name => 'Kit', p_situps => 100);
  perform sign_up(p_email => 'max@example.com', p_name => 'Max', p_miles => 1);
  perform sign_up(p_email => 'lou@example.com', p_name => 'Lou', p_miles => 1);

  assert (select count(distinct public_id) from participants) = 6, 'every athlete has a public id';
  assert (select bool_and(public_id::text <> token) from participants), 'it is not the token';

  s := get_me(pg_temp.token_of('hal@example.com'));
  assert (s->>'public_id')::uuid = pg_temp.pid_of('hal@example.com'), 'the state has the id';
  assert (s->>'target_day')::int = 191 and (s->'heist'->>'threshold')::int = 573,
    'the flyer: a target day of 191 needs 573';
  assert s->'heist'->'missing' = '["closed"]'::jsonb and not (s->'heist'->>'ready')::boolean,
    'no heist before the start';
  assert s->'wager'->'usual_day' = 'null'::jsonb and (s->'wager'->>'open')::boolean
    and s->'wager'->'goals' = 'null'::jsonb and s->'wager'->'options' = '[]'::jsonb,
    'no day of work, nothing to wager yet';
  perform pg_temp.expect_error(
    format('select set_wager(%L, 2)', pg_temp.token_of('hal@example.com')), 'no_usual_day');

  perform pg_temp.expect_error(
    format('select claim_heist(%L, %L)', pg_temp.token_of('hal@example.com'),
           pg_temp.pid_of('ivy@example.com')), 'not_started');
end
$$;

-- December 7: everyone but Hal scores something.
select pg_temp.set_clock('2026-12-07 10:00');

do $$
begin
  perform log_progress(pg_temp.token_of('ivy@example.com'), 'pushups', 750);    -- 698
  perform log_progress(pg_temp.token_of('kit@example.com'), 'situps', 1880);    -- 562
  perform log_progress(pg_temp.token_of('kit@example.com'), 'miles', 10);       -- + 562
  perform log_progress(pg_temp.token_of('jon@example.com'), 'miles', 10);       -- 562
  perform log_progress(pg_temp.token_of('max@example.com'), 'miles', 1);        -- 100
  perform log_progress(pg_temp.token_of('lou@example.com'), 'miles', 1);        -- 100

  assert aor_score((select id from participants where email = 'kit@example.com')) = 1124,
    'Kit: 1,124';
end
$$;

-- -------------------------------------------------------------------------------------
-- December 9, 10:00: heists
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-09 10:00');

do $$
declare
  th  text := pg_temp.token_of('hal@example.com');
  tk  text := pg_temp.token_of('kit@example.com');
  tm  text := pg_temp.token_of('max@example.com');
  hal uuid := (select id from participants where email = 'hal@example.com');
  ivy uuid := (select id from participants where email = 'ivy@example.com');
  s   jsonb;
  l   jsonb;
begin
  -- Not logged, no photo, no work.
  s := get_me(th);
  assert (s->>'work_points_today')::int = 0
    and s->'heist'->'missing' = '["log", "photo", "work"]'::jsonb
    and not (s->'heist'->>'ready')::boolean and not (s->'heist'->>'used')::boolean
    and s->'heist'->'targets' = 'null'::jsonb, 'Hal is far from a heist';
  perform pg_temp.expect_error(
    format('select claim_heist(%L, %L)', th, pg_temp.pid_of('ivy@example.com')),
    'heist_not_ready');

  -- The day's target logs the day; 571 work points are 2 short of 573.
  perform log_progress(th, 'miles', 1);
  perform log_progress(th, 'pushups', 30);
  s := log_progress(th, 'situps', 60);
  assert (s->>'checked_in_today')::boolean and (s->>'work_points_today')::int = 191
    and s->'heist'->'missing' = '["photo", "work"]'::jsonb, 'logged: a photo and work to go';
  s := log_progress(th, 'miles', 7.1);
  assert (s->>'work_points_today')::int = 571 and s->'heist'->'missing' = '["photo", "work"]',
    '571 is not 573';

  -- 576 work points, still no photo.
  s := log_progress(th, 'miles', 0.1);
  assert (s->>'work_points_today')::int = 576 and s->'heist'->'missing' = '["photo"]'::jsonb,
    'the work is there, the photo is not';
  perform pg_temp.expect_error(
    format('select claim_heist(%L, %L)', th, pg_temp.pid_of('ivy@example.com')),
    'heist_not_ready');

  -- Kit has the work (283 for a threshold of 177) but has not logged the day.
  s := log_progress(tk, 'pushups', 283);
  assert (s->'heist'->>'threshold')::int = 177 and (s->>'work_points_today')::int = 283
    and not (s->>'checked_in_today')::boolean
    and s->'heist'->'missing' = '["log", "photo"]'::jsonb, 'Kit has not logged today';
  perform pg_temp.expect_error(
    format('select claim_heist(%L, %L)', tk, pg_temp.pid_of('ivy@example.com')),
    'heist_not_ready');

  -- With the photo, Hal is ready. Above him (576): Kit (1,407) and Ivy (698).
  perform pg_temp.add_photo('hal@example.com', '2026-12-09');
  s := get_me(th);
  assert (s->'heist'->>'ready')::boolean and s->'heist'->'missing' = '[]'::jsonb, 'ready';
  assert (s->'heist'->>'open')::boolean, 'heists are open before the last day';

  -- On the last day heists are closed, ready or not (today made the last day, then undone).
  begin
    update config set end_date = '2026-12-09';
    s := get_me(th);
    assert s->'heist'->'missing' = '["closed"]'::jsonb and not (s->'heist'->>'ready')::boolean
      and not (s->'heist'->>'open')::boolean and s->'heist'->'targets' = 'null'::jsonb,
      'no heist on the last day';
    perform pg_temp.expect_error(
      format('select claim_heist(%L, %L)', th, pg_temp.pid_of('ivy@example.com')),
      'heist_closed');
    raise exception 'undo';
  exception when raise_exception then
    assert sqlerrm = 'undo', sqlerrm;
  end;
  s := get_me(th);
  assert (s->'heist'->>'ready')::boolean and (select end_date from config) = '2026-12-31',
    'undone';
  assert (s->>'score')::int = 576, 'Hal has 576 points';
  assert (select jsonb_agg(t->>'name') from jsonb_array_elements(s->'heist'->'targets') t)
           = '["Kit", "Ivy"]'::jsonb, 'only the athletes ranked above, highest first';
  assert (s->'heist'->'targets'->0->>'take')::int = 141
    and (s->'heist'->'targets'->1->>'take')::int = 70
    and not (s->'heist'->'targets'->1->>'hit_today')::boolean, '10% of 1,407 and of 698';
  assert aor_heist_take(805) = 81 and aor_heist_take(804) = 80 and aor_heist_take(5) = 1
    and aor_heist_take(4) = 0 and aor_heist_take(-10) = 0, '10%, rounded to the nearest point';

  perform pg_temp.expect_error(
    format('select claim_heist(%L, %L)', th, pg_temp.pid_of('jon@example.com')), 'not_above');
  perform pg_temp.expect_error(
    format('select claim_heist(%L, %L)', th, pg_temp.pid_of('hal@example.com')), 'not_above');
  perform pg_temp.expect_error(
    format('select claim_heist(%L, %L)', th, gen_random_uuid()), 'unknown_athlete');
  perform pg_temp.expect_error(format('select claim_heist(%L, null)', th), 'unknown_athlete');

  -- The heist: 70 points from Ivy.
  s := claim_heist(th, pg_temp.pid_of('ivy@example.com'));
  assert (s->'heist'->>'used')::boolean and not (s->'heist'->>'ready')::boolean
    and s->'heist'->'claimed'->>'name' = 'Ivy' and (s->'heist'->'claimed'->>'amount')::int = 70
    and s->'heist'->'claimed'->>'day' = '2026-12-09'
    and (s->'heist'->'claimed'->>'day_number')::int = 3, 'the heist is recorded';
  assert (s->>'score')::int = 646 and (s->>'moves_points')::int = 70, 'Hal: 576 + 70';
  assert (s->>'points')::int = 1 and (s->>'streak')::int = 1 and (s->>'bonus')::int = 0,
    'a heist changes points only, not days, streaks or bonuses';
  s := get_me(pg_temp.token_of('ivy@example.com'));
  assert (s->>'score')::int = 628 and (s->>'moves_points')::int = -70
    and s->'heist'->'suffered'->0->>'name' = 'Hal'
    and (s->'heist'->'suffered'->0->>'amount')::int = 70, 'Ivy: 698 - 70';
  assert aor_rank(hal) = 2 and aor_rank(ivy) = 3, 'the ranking follows the heist';

  perform pg_temp.expect_error(
    format('select claim_heist(%L, %L)', th, pg_temp.pid_of('kit@example.com')), 'heist_used');
end
$$;

select pg_temp.set_clock('2026-12-09 10:05');

do $$
declare
  tm  text := pg_temp.token_of('max@example.com');
  ivy uuid := (select id from participants where email = 'ivy@example.com');
  s   jsonb;
  l   jsonb;
begin
  -- Max gets ready too (334 for 300). Ivy was hit today: Kit is not.
  perform log_progress(tm, 'miles', 5);
  perform pg_temp.add_photo('max@example.com', '2026-12-09');
  s := get_me(tm);
  assert (select bool_or((t->>'hit_today')::boolean and t->>'name' = 'Ivy')
          from jsonb_array_elements(s->'heist'->'targets') t), 'Ivy is marked as hit today';
  perform pg_temp.expect_error(
    format('select claim_heist(%L, %L)', tm, pg_temp.pid_of('ivy@example.com')),
    'victim_hit_today');
  s := claim_heist(tm, pg_temp.pid_of('kit@example.com'));
  assert (s->'heist'->'claimed'->>'amount')::int = 141 and (s->>'score')::int = 434 + 141,
    'Max takes 141 from Kit';

  -- The table itself refuses a second heist on one victim on one date.
  perform pg_temp.expect_error(
    format($q$insert into heists (thief_id, victim_id, day, amount)
              values (%L, %L, '2026-12-09', 1)$q$,
           (select id from participants where email = 'lou@example.com'), ivy),
    'duplicate key value violates unique constraint "heists_victim_id_day_key"');

  -- The leaderboard: scores, places, net moves and the day the points moved.
  l := leaderboard();
  assert (select jsonb_agg(a->>'name') from jsonb_array_elements(l->'athletes') a)
           = '["Kit", "Hal", "Ivy", "Max", "Jon", "Lou"]'::jsonb, 'ordered by score';
  assert (pg_temp.board_row(l, 'Hal')->>'moves')::int = 70
    and (pg_temp.board_row(l, 'Ivy')->>'moves')::int = -70
    and (pg_temp.board_row(l, 'Kit')->>'moves')::int = -141
    and (pg_temp.board_row(l, 'Jon')->>'moves')::int = 0, 'net points from big moves';
  assert (pg_temp.board_row(l, 'Kit')->>'score')::int = 1124 + 283 - 141, 'Kit: 1,266';
  assert (pg_temp.board_row(l, 'Hal')->>'public_id')::uuid = pg_temp.pid_of('hal@example.com'),
    'rows carry the public id';
  assert pg_temp.board_row(l, 'Hal')->'daily_scores'
      = '[{"day_number": 3, "score": 646, "bonus": 0, "moves": 70}]'::jsonb
    and pg_temp.board_row(l, 'Ivy')->'daily_scores'
      = '[{"day_number": 1, "score": 698, "bonus": 0, "moves": 0},
          {"day_number": 3, "score": -70, "bonus": 0, "moves": -70}]'::jsonb,
    'the transfer sits on the thief''s day for both';
  assert jsonb_array_length(l->'moves') = 2
    and l->'moves'->0->>'thief' = 'Max' and l->'moves'->0->>'victim' = 'Kit'
    and l->'moves'->1->>'kind' = 'heist' and l->'moves'->1->>'thief' = 'Hal'
    and (l->'moves'->1->>'victim_id')::uuid = pg_temp.pid_of('ivy@example.com')
    and (l->'moves'->1->>'amount')::int = 70 and (l->'moves'->1->>'day_number')::int = 3,
    'the feed lists the heists, newest first';
end
$$;

-- December 10, 00:30: the heists of the athletes' previous day, for the morning emails.
-- In Italy it is already 7:30 AM on December 10; Ivy's December 9 held the heist.
select pg_temp.set_clock('2026-12-10 00:30');

do $$
declare
  r jsonb := job_roster();
begin
  assert pg_temp.in_roster(r, 'hal@example.com')->'yesterday_moves'
    = '[{"kind": "heist_made", "other": "Ivy", "amount": 70, "day": "2026-12-09"}]'::jsonb,
    'Hal made a heist yesterday';
  assert pg_temp.in_roster(r, 'ivy@example.com')->'yesterday_moves'
    = '[{"kind": "heist_suffered", "other": "Hal", "amount": 70, "day": "2026-12-09"}]'::jsonb,
    'Ivy suffered one';
  assert pg_temp.in_roster(r, 'jon@example.com')->'yesterday_moves' = '[]'::jsonb
    and pg_temp.in_roster(r, 'jon@example.com')->'today_duel' = 'null'::jsonb
    and pg_temp.in_roster(r, 'jon@example.com')->'incoming_duels' = '[]'::jsonb
    and not (pg_temp.in_roster(r, 'jon@example.com')->>'has_wager')::boolean
    and pg_temp.in_roster(r, 'jon@example.com')->'wager_result' = 'null'::jsonb,
    'nothing for Jon';
end
$$;

-- -------------------------------------------------------------------------------------
-- December 10, 10:00: a victim can be hit again on another day; duel challenges
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-10 10:00');

do $$
declare
  th text := pg_temp.token_of('hal@example.com');
  tk text := pg_temp.token_of('kit@example.com');
  tm text := pg_temp.token_of('max@example.com');
  tj text := pg_temp.token_of('jon@example.com');
  s  jsonb;
  dc uuid;
begin
  perform log_progress(tk, 'situps', 1878);             -- 562, as 2,000 scored before
  perform log_progress(tk, 'miles', 10);
  perform log_progress(tj, 'miles', 9);                 -- 520 for 504
  perform pg_temp.add_photo('jon@example.com', '2026-12-10');
  s := claim_heist(tj, pg_temp.pid_of('kit@example.com'));
  assert (s->'heist'->'claimed'->>'amount')::int = 239, 'Kit hit again, a day later: 10% of 2,390';

  -- The duel day, the stake and the opponent.
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-11', 200)$q$, th,
           pg_temp.pid_of('kit@example.com')), 'bad_day');
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2027-01-01', 200)$q$, th,
           pg_temp.pid_of('kit@example.com')), 'bad_day');
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, null, 200)$q$, th,
           pg_temp.pid_of('kit@example.com')), 'bad_day');
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-12', 150)$q$, th,
           pg_temp.pid_of('kit@example.com')), 'bad_stake');
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-12', null)$q$, th,
           pg_temp.pid_of('kit@example.com')), 'bad_stake');
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-12', 100)$q$, th,
           pg_temp.pid_of('hal@example.com')), 'unknown_athlete');
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-12', 100)$q$, th, gen_random_uuid()),
    'unknown_athlete');

  s := get_me(th);
  assert s->'duel_days'->0 = '{"day": "2026-12-12", "day_number": 6}'::jsonb
    and jsonb_array_length(s->'duel_days') = 19, 'from today + 2 to December 30';
  assert not s->'duel_days' @> '[{"day": "2026-12-31"}]'::jsonb, 'no duel on the last day';
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-31', 100)$q$, th,
           pg_temp.pid_of('kit@example.com')), 'bad_day');

  -- Duel A: Hal challenges Kit for December 12, then takes it back.
  s := challenge_duel(th, pg_temp.pid_of('kit@example.com'), '2026-12-12', 200);
  assert pg_temp.duel_in(s, 'Kit', '2026-12-12')->>'status' = 'pending'
    and pg_temp.duel_in(s, 'Kit', '2026-12-12')->>'role' = 'challenger'
    and pg_temp.duel_in(s, 'Kit', '2026-12-12')->>'answer_by' = '2026-12-11'
    and (pg_temp.duel_in(s, 'Kit', '2026-12-12')->>'stake')::int = 200, 'pending';
  assert s->'duel_days'->0->>'day' = '2026-12-13', 'December 12 is taken';
  s := get_me(tk);
  assert s->'incoming_duels'->0->'challenger'->>'name' = 'Hal'
    and (s->'incoming_duels'->0->>'stake')::int = 200 and s->'duels' = '[]'::jsonb,
    'Kit has a challenge to answer';

  -- One duel per person per day, pending ones included.
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-12', 100)$q$, tm,
           pg_temp.pid_of('hal@example.com')), 'busy_day');
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-12', 100)$q$, tm,
           pg_temp.pid_of('kit@example.com')), 'busy_day');

  dc := pg_temp.duel_id('hal@example.com', 'kit@example.com', '2026-12-12');
  perform pg_temp.expect_error(format('select cancel_duel(%L, %L)', tk, dc), 'unknown_duel');
  perform pg_temp.expect_error(format('select cancel_duel(%L, %L)', th, gen_random_uuid()),
                               'unknown_duel');
  s := cancel_duel(th, dc);
  assert pg_temp.duel_in(s, 'Kit', '2026-12-12')->>'status' = 'cancelled', 'cancelled';
  perform pg_temp.expect_error(format('select cancel_duel(%L, %L)', th, dc), 'not_pending');
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, true)', tk, dc),
                               'not_pending');
  assert get_me(tk)->'incoming_duels' = '[]'::jsonb, 'nothing left to answer';

  -- Duel B: Max challenges Hal for December 12 (free again); Hal declines.
  perform challenge_duel(tm, pg_temp.pid_of('hal@example.com'), '2026-12-12', 100);
  dc := pg_temp.duel_id('max@example.com', 'hal@example.com', '2026-12-12');
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, true)', tm, dc),
                               'unknown_duel');
  s := respond_duel(th, dc, false);
  assert pg_temp.duel_in(s, 'Max', '2026-12-12')->>'status' = 'declined'
    and pg_temp.duel_in(s, 'Max', '2026-12-12')->>'role' = 'opponent', 'declined';
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, true)', th, dc),
                               'not_pending');

  -- Duel C: Hal challenges Kit for December 12, for 300. Duel D: Hal challenges Ivy (Italy)
  -- for December 13.
  perform challenge_duel(th, pg_temp.pid_of('kit@example.com'), '2026-12-12', 300);
  perform challenge_duel(th, pg_temp.pid_of('ivy@example.com'), '2026-12-13', 100);
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-12', 100)$q$, tj,
           pg_temp.pid_of('kit@example.com')), 'busy_day');
end
$$;

-- December 11, 07:00: the challenges to answer, for the morning emails.
select pg_temp.set_clock('2026-12-11 07:00');

do $$
declare
  r jsonb := job_roster();
begin
  assert pg_temp.in_roster(r, 'kit@example.com')->'incoming_duels'
    = '[{"other": "Hal", "day": "2026-12-12", "stake": 300, "answer_by": "2026-12-11"}]'::jsonb,
    'Kit has one challenge to answer';
  assert pg_temp.in_roster(r, 'ivy@example.com')->'incoming_duels'
    = '[{"other": "Hal", "day": "2026-12-13", "stake": 100, "answer_by": "2026-12-12"}]'::jsonb,
    'so has Ivy';
  assert pg_temp.in_roster(r, 'hal@example.com')->'incoming_duels' = '[]'::jsonb,
    'a challenge sent is not one to answer';
end
$$;

select pg_temp.set_clock('2026-12-11 10:00');

do $$
declare
  th text := pg_temp.token_of('hal@example.com');
  tk text := pg_temp.token_of('kit@example.com');
  dc uuid := pg_temp.duel_id('hal@example.com', 'kit@example.com', '2026-12-12');
  s  jsonb;
  l  jsonb;
begin
  s := respond_duel(tk, dc, true);
  assert pg_temp.duel_in(s, 'Hal', '2026-12-12')->>'status' = 'accepted'
    and pg_temp.duel_in(s, 'Hal', '2026-12-12')->'result' = 'null'::jsonb, 'accepted';
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, false)', tk, dc),
                               'not_pending');
  perform pg_temp.expect_error(format('select cancel_duel(%L, %L)', th, dc), 'not_pending');

  -- Accepted duels are public, with no result yet; declined and pending ones are not.
  l := leaderboard();
  assert (select count(*) from jsonb_array_elements(l->'moves') m where m->>'kind' = 'duel') = 1
    and (select m->>'opponent' = 'Kit' and m->>'challenger' = 'Hal'
                and not (m->>'over')::boolean and m->'winner' = 'null'::jsonb
                and m->'challenger_factor' = 'null'::jsonb
         from jsonb_array_elements(l->'moves') m where m->>'kind' = 'duel'),
    'the feed lists the accepted duel only';
end
$$;

-- December 12: the duel day of Hal and Kit; Ivy's answer window closes at 17:00 Central.
select pg_temp.set_clock('2026-12-12 07:00');

do $$
begin
  assert ((pg_temp.in_roster(job_roster(), 'hal@example.com')->'today_duel') - 'starts') - 'ends'
    = '{"other": "Kit", "stake": 300, "day": "2026-12-12"}'::jsonb
    and pg_temp.in_roster(job_roster(), 'hal@example.com')->'today_duel' ? 'ends',
    'Hal duels Kit today';
  assert pg_temp.in_roster(job_roster(), 'kit@example.com')->'today_duel'->>'other' = 'Hal',
    'and Kit duels Hal';
end
$$;

select pg_temp.set_clock('2026-12-12 16:59');

do $$
declare
  th text := pg_temp.token_of('hal@example.com');
  tk text := pg_temp.token_of('kit@example.com');
begin
  perform log_progress(th, 'miles', 1);
  perform log_progress(th, 'pushups', 30);
  perform log_progress(th, 'situps', 60);                -- 191 of 191: factor 1.00
  perform log_progress(tk, 'situps', 200);               -- 100 of 59: factor 1.69
  assert pg_temp.duel_in(get_me(th), 'Ivy', '2026-12-13')->>'status' = 'pending'
    and jsonb_array_length(get_me(pg_temp.token_of('ivy@example.com'))->'incoming_duels') = 1,
    'one minute left for Ivy to answer, on her clock';
end
$$;

select pg_temp.set_clock('2026-12-12 17:01');

do $$
declare
  th text := pg_temp.token_of('hal@example.com');
  ti text := pg_temp.token_of('ivy@example.com');
  dd uuid := pg_temp.duel_id('hal@example.com', 'ivy@example.com', '2026-12-13');
begin
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, true)', ti, dd), 'too_late');
  assert pg_temp.duel_in(get_me(th), 'Ivy', '2026-12-13')->>'status' = 'expired'
    and get_me(ti)->'incoming_duels' = '[]'::jsonb, 'the challenge expired at Ivy''s midnight';
  perform pg_temp.expect_error(format('select cancel_duel(%L, %L)', th, dd), 'not_pending');
  assert pg_temp.in_roster(job_roster(), 'ivy@example.com')->'incoming_duels' = '[]'::jsonb,
    'and it is gone from the roster';
end
$$;

-- Not over yet at 23:59: no result, no points.
select pg_temp.set_clock('2026-12-12 23:59');

do $$
declare
  s jsonb := get_me(pg_temp.token_of('hal@example.com'));
begin
  assert pg_temp.duel_in(s, 'Kit', '2026-12-12')->'result' = 'null'::jsonb
    and (s->>'moves_points')::int = 70, 'no result before the day is over for both';
end
$$;

select pg_temp.set_clock('2026-12-13 00:01');

do $$
declare
  hal_id uuid := (select id from participants where email = 'hal@example.com');
  s      jsonb := get_me(pg_temp.token_of('hal@example.com'));
  d      jsonb;
  l      jsonb := leaderboard();
  m      jsonb;
begin
  d := pg_temp.duel_in(s, 'Kit', '2026-12-12');
  assert d->'result' = '{"outcome": "lost", "my_factor": 1.00, "their_factor": 1.69,
                         "my_work": 191, "my_target": 191, "their_work": 100,
                         "their_target": 59}'::jsonb, 'Kit beat her target day by more';
  assert (s->>'moves_points')::int = 70
    and (s->>'score')::int = (select sum(work + bonus) from aor_daily(hal_id)) + 70,
    'score = work and bonuses + heist: the loser of a duel keeps their points';
  assert pg_temp.duel_in(get_me(pg_temp.token_of('kit@example.com')), 'Hal',
                         '2026-12-12')->'result'->>'outcome' = 'won', 'Kit won';
  assert (select x from jsonb_array_elements(pg_temp.board_row(l, 'Hal')->'daily_scores') x
          where (x->>'day_number')::int = 6)
    = '{"day_number": 6, "score": 191, "bonus": 0, "moves": 0}'::jsonb,
    'a lost duel leaves the line where it was';
  select x into m from jsonb_array_elements(l->'moves') x where x->>'kind' = 'duel';
  assert (m->>'over')::boolean and m->>'winner' = 'Kit'
    and (m->>'winner_id')::uuid = pg_temp.pid_of('kit@example.com')
    and (m->>'challenger_factor')::numeric = 1.00 and (m->>'opponent_factor')::numeric = 1.69,
    'the feed has the result';
end
$$;

select pg_temp.set_clock('2026-12-13 07:00');

do $$
begin
  assert pg_temp.in_roster(job_roster(), 'hal@example.com')->'yesterday_moves'
    = '[{"kind": "duel", "other": "Kit", "stake": 300, "outcome": "lost",
         "day": "2026-12-12"}]'::jsonb, 'Hal lost yesterday''s duel';
  assert pg_temp.in_roster(job_roster(), 'kit@example.com')->'yesterday_moves'->0->>'outcome'
    = 'won', 'Kit won it';
end
$$;

-- -------------------------------------------------------------------------------------
-- December 13 to 18: duels across time zones, a tie, and no theme doubling
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-13 10:00');

do $$
begin
  perform challenge_duel(pg_temp.token_of('hal@example.com'), pg_temp.pid_of('jon@example.com'),
                         '2026-12-15', 100);
  perform challenge_duel(pg_temp.token_of('ivy@example.com'), pg_temp.pid_of('jon@example.com'),
                         '2026-12-16', 100);
  perform challenge_duel(pg_temp.token_of('max@example.com'), pg_temp.pid_of('lou@example.com'),
                         '2026-12-15', 200);
  perform respond_duel(pg_temp.token_of('lou@example.com'),
                       pg_temp.duel_id('max@example.com', 'lou@example.com', '2026-12-15'), true);
  perform respond_duel(pg_temp.token_of('jon@example.com'),
                       pg_temp.duel_id('ivy@example.com', 'jon@example.com', '2026-12-16'), true);
end
$$;

-- December 15, 01:30 Central: Central's December 14 is over, Jon's (Pacific) is not, so he
-- can still accept Hal's challenge for December 15.
select pg_temp.set_clock('2026-12-15 01:30');

do $$
declare
  s jsonb;
begin
  assert get_me(pg_temp.token_of('hal@example.com'))->>'today' = '2026-12-15', 'Hal is on the 15th';
  s := respond_duel(pg_temp.token_of('jon@example.com'),
                    pg_temp.duel_id('hal@example.com', 'jon@example.com', '2026-12-15'), true);
  assert pg_temp.duel_in(s, 'Hal', '2026-12-15')->>'status' = 'accepted',
    'the answer window follows the opponent''s own clock';
end
$$;

-- December 15: push-ups score double today, but not in the big moves.
insert into day_rules (day, label, completion_bonus, double_activity, all_three_bonus)
values ('2026-12-15', 'Push-ups score double.', 0, 'pushups', 0);

select pg_temp.set_clock('2026-12-15 10:00');

do $$
declare
  s jsonb;
begin
  s := log_progress(pg_temp.token_of('hal@example.com'), 'miles', 1);
  perform log_progress(pg_temp.token_of('hal@example.com'), 'pushups', 30);
  s := log_progress(pg_temp.token_of('hal@example.com'), 'situps', 60);
  assert (s->>'work_points_today')::int = 191 and (s->>'score_today')::int = 100 + 100 + 41,
    'work points are plain: the doubled push-ups count once';
  perform log_progress(pg_temp.token_of('jon@example.com'), 'miles', 4);    -- 283 of 168
  perform log_progress(pg_temp.token_of('max@example.com'), 'miles', 2);    -- 168 of 100
  perform log_progress(pg_temp.token_of('lou@example.com'), 'miles', 2);    -- 168 of 100

  -- Ivy, in Italy, logs 300 push-ups: 600 with the theme, 300 plain, short of 3 x 124.
  s := log_progress(pg_temp.token_of('ivy@example.com'), 'pushups', 300);
  assert (s->>'score_today')::int = 600 and (s->>'work_points_today')::int = 300
    and (s->'heist'->>'threshold')::int = 372 and s->'heist'->'missing' ? 'work',
    'the heist counts plain work points';
end
$$;

delete from day_rules;

-- December 16, 00:30: the tie is over (both Central); Jon's December 15 is not.
select pg_temp.set_clock('2026-12-16 00:30');

do $$
declare
  s jsonb := get_me(pg_temp.token_of('max@example.com'));
begin
  assert pg_temp.duel_in(s, 'Lou', '2026-12-15')->'result'->>'outcome' = 'tie'
    and (pg_temp.duel_in(s, 'Lou', '2026-12-15')->'result'->>'my_factor')::numeric = 1.68
    and (pg_temp.duel_in(s, 'Lou', '2026-12-15')->'result'->>'their_factor')::numeric = 1.68,
    'an exact tie';
  assert (s->>'moves_points')::int = 141, 'a tie moves nothing';
  assert pg_temp.duel_in(get_me(pg_temp.token_of('hal@example.com')), 'Jon',
                         '2026-12-15')->'result' = 'null'::jsonb, 'Jon''s day is not over';
  assert (select m->'winner' = 'null'::jsonb and (m->>'over')::boolean
          from jsonb_array_elements(leaderboard()->'moves') m
          where m->>'kind' = 'duel' and m->>'challenger' = 'Max'), 'the feed shows the tie';
end
$$;

select pg_temp.set_clock('2026-12-16 02:01');

do $$
declare
  s jsonb := get_me(pg_temp.token_of('hal@example.com'));
begin
  assert pg_temp.duel_in(s, 'Jon', '2026-12-15')->'result'->>'outcome' = 'lost'
    and (pg_temp.duel_in(s, 'Jon', '2026-12-15')->'result'->>'my_work')::int = 191
    and (s->>'moves_points')::int = 70, 'Jon (1.68) beat Hal (1.00) for 100; Hal keeps his';
end
$$;

-- December 16: Ivy (Italy) and Jon (Pacific) duel. Ivy's December 16 ends at 17:00
-- Central, Jon's at 02:00 Central on the 17th, after Ivy's 7:00 AM.
select pg_temp.set_clock('2026-12-16 10:00');

do $$
begin
  perform log_progress(pg_temp.token_of('ivy@example.com'), 'pushups', 200);    -- 209 of 124
  perform log_progress(pg_temp.token_of('jon@example.com'), 'miles', 2);        -- 168 of 168
end
$$;

select pg_temp.set_clock('2026-12-17 00:00');                  -- 7:00 AM in Italy

do $$
begin
  assert pg_temp.in_roster(job_roster(), 'ivy@example.com')->'yesterday_moves' = '[]'::jsonb,
    'the duel is not decided at Ivy''s 7:00 AM';
end
$$;

select pg_temp.set_clock('2026-12-17 09:00');                  -- 7:00 AM on the Pacific

do $$
begin
  assert pg_temp.in_roster(job_roster(), 'jon@example.com')->'yesterday_moves'
    = '[{"kind": "duel", "other": "Ivy", "stake": 100, "outcome": "lost",
         "day": "2026-12-16"}]'::jsonb, 'Jon hears about it the next morning';
end
$$;

select pg_temp.set_clock('2026-12-18 00:00');                  -- 7:00 AM in Italy

do $$
declare
  r jsonb := job_roster();
begin
  assert pg_temp.in_roster(r, 'ivy@example.com')->'yesterday_moves'
    = '[{"kind": "duel", "other": "Jon", "stake": 100, "outcome": "won",
         "day": "2026-12-16"}]'::jsonb, 'Ivy hears about it one morning later, once';
end
$$;

select pg_temp.set_clock('2026-12-18 09:00');

do $$
begin
  assert pg_temp.in_roster(job_roster(), 'jon@example.com')->'yesterday_moves' = '[]'::jsonb,
    'Jon is not told twice';
end
$$;

-- -------------------------------------------------------------------------------------
-- December 29 to January 1: the final wager
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-29 10:00');

do $$
declare
  th  text := pg_temp.token_of('hal@example.com');
  hal uuid := (select id from participants where email = 'hal@example.com');
  v_n integer := aor_score((select id from participants where email = 'hal@example.com'));
  s   jsonb;
  l   text;
begin
  assert to_regprocedure('public.set_wager(text, integer, integer)') is null,
    'the old way to wager, with a typed goal and amount, is gone';
  perform pg_temp.expect_error(format('select set_wager(%L, p_goal => 382, p_amount => 10)', th),
    'function set_wager(unknown, p_goal => integer, p_amount => integer) does not exist');

  -- Only the seven choices.
  perform pg_temp.expect_error(format('select set_wager(%L, %s)', th, n), 'bad_times')
  from unnest(array['null', '-2', '0', '1', '6', '8', '20']) as n;

  s := get_me(th)->'wager';
  assert s->'times' = 'null'::jsonb and s->'goals' = 'null'::jsonb
    and s->'amount' = 'null'::jsonb and s->'goal' = 'null'::jsonb
    and (s->>'open')::boolean and not (s->>'locked')::boolean
    and s->>'deadline' = '2026-12-30' and s->'result' = 'null'::jsonb
    and s->'usual_day' = '{"miles": 3.4, "pushups": 30, "situps": 60}'::jsonb,
    'nothing set: a wager is optional. The average of the 3 days Hal logged: 10.2 miles / 3';
  assert (select array_agg((o->>'times')::int order by n)
          from jsonb_array_elements(s->'options') with ordinality as x (o, n))
         = array[2, 3, 4, 5, 7, 10, 15]
    and (select bool_and((o->'goals'->>'miles')::numeric = 3.4 * (o->>'times')::int
           and (o->'goals'->>'pushups')::int = 30 * (o->>'times')::int
           and (o->'goals'->>'situps')::int = 60 * (o->>'times')::int
           and (o->>'fits')::boolean = ((o->>'times')::int <= 7)
           and (o->>'amount')::int
               = floor(v_n * (0.30 - 0.45 / (o->>'times')::numeric) + 1e-9)::int)
         from jsonb_array_elements(s->'options') o), 'what each choice means';
  assert (s->>'min_goal')::int = 382 and (s->>'max_amount')::int = floor(0.15 * v_n),
    'the keys that scripts from before December 17 read are still there';

  perform pg_temp.expect_error(format('select set_wager(%L, 10)', th), 'goal_too_high');
  s := set_wager(th, 5);
  assert (s->'wager'->>'times')::int = 5
    and s->'wager'->'goals' = '{"miles": 17.0, "pushups": 150, "situps": 300}'::jsonb
    and (s->'wager'->>'goal')::int = aor_day_score(17, 150, 300)
    and (s->'wager'->>'percent')::numeric = 21
    and (s->'wager'->>'amount')::int = floor(0.21 * v_n)
    and not (s->'wager'->>'settled')::boolean, '5 usual days for 21% of the points';
  assert (s->>'score')::int = v_n, 'setting a wager moves no points';

  s := clear_wager(th);
  assert s->'wager'->'times' = 'null'::jsonb and s->'wager'->'amount' = 'null'::jsonb, 'removed';
  assert (s->'wager'->>'said_no')::boolean, 'taking it back is a no: the page stops asking';
  assert clear_wager(th)->'wager'->'goals' = 'null'::jsonb, 'removing twice is harmless';

  -- The target does not matter, only what was logged.
  s := change_commitment(th, 2, 30, 60);
  assert s->'wager'->'usual_day' = '{"miles": 3.4, "pushups": 30, "situps": 60}'::jsonb
    and (s->'wager'->>'min_goal')::int = 2 * 259, 'a new target leaves the usual day alone';
  s := set_wager(th, 2);
  assert not (s->'wager'->>'said_no')::boolean, 'a wager after a no';

  -- Lou never had one and says no. Nobody else is told.
  s := get_me(pg_temp.token_of('lou@example.com'));
  assert not (s->'wager'->>'said_no')::boolean, 'not asked yet';
  s := clear_wager(pg_temp.token_of('lou@example.com'));
  assert (s->'wager'->>'said_no')::boolean and (s->'wager'->>'open')::boolean
    and s->'wager'->'times' = 'null'::jsonb, 'no, and free to change that';
  assert position('said_no' in leaderboard()::text) = 0
    and position('declined' in leaderboard()::text) = 0, 'private';
  assert (pg_temp.in_roster(job_roster(), 'lou@example.com')->>'wager_declined')::boolean
    and not (pg_temp.in_roster(job_roster(), 'hal@example.com')->>'wager_declined')::boolean,
    'the emails know who said no, and stop reminding them';
  assert not has_table_privilege('anon', 'wager_declines', 'select')
    and not has_function_privilege('anon', 'aor_wager_locks_at(uuid)', 'execute'),
    'the public key cannot look';

  -- Kit logs 990 sit-ups a day: 3 times that does not fit in one day.
  perform pg_temp.expect_error(
    format('select set_wager(%L, 3)', pg_temp.token_of('kit@example.com')), 'goal_too_high');
  perform set_wager(pg_temp.token_of('jon@example.com'), 2);      -- 2 x 6.3 = 12.6 miles
  perform set_wager(pg_temp.token_of('max@example.com'), 3);      -- 3 x 2.7 = 8.1 miles
  perform set_wager(pg_temp.token_of('ivy@example.com'), 2);      -- 2 x 417 = 834 push-ups

  assert (pg_temp.in_roster(job_roster(), 'hal@example.com')->>'has_wager')::boolean
    and not (pg_temp.in_roster(job_roster(), 'lou@example.com')->>'has_wager')::boolean,
    'the roster knows who has a wager';

  -- A pending wager stays private.
  l := leaderboard()::text;
  assert position('goal' in l) = 0 and position('wager' in l) = 0,
    'no goal and no wager on the leaderboard before the result';
end
$$;

-- December 30, 17:01: Ivy's December 31 has started in Italy; Hal is still on the 30th.
select pg_temp.set_clock('2026-12-30 17:01');

do $$
declare
  ti text := pg_temp.token_of('ivy@example.com');
  s  jsonb;
begin
  begin
    s := set_wager(ti, 3);
    assert (s->'wager'->'goals'->>'pushups')::int = 3 * 525 and s->>'today' = '2026-12-31',
      'still open on her December 31: 525 a day without the duel of December 16';
    raise exception 'undo';
  exception when raise_exception then
    assert sqlerrm = 'undo', sqlerrm;
  end;
  s := get_me(ti);
  assert not (s->'wager'->>'locked')::boolean and (s->'wager'->>'open')::boolean
    and (s->'wager'->>'locks_at')::timestamptz = '2026-12-31 10:00+01'
    and s->'wager'->>'deadline' = '2026-12-30'
    and (s->'wager'->'goals'->>'pushups')::int = 834
    and (s->'wager'->'done'->>'pushups')::int = 0 and not (s->'wager'->>'reached')::boolean,
    'until 10 AM in Italy, and what she does already shows';
  s := set_wager(pg_temp.token_of('hal@example.com'), 3);
  assert s->'wager'->'goals' = '{"miles": 24.6, "pushups": 90, "situps": 180}'::jsonb
    and s->'wager'->'done' = 'null'::jsonb,
    'Hal can still change it: 3 times December 9, his only day without a duel';
end
$$;

-- 10 AM in Italy is 3 AM Central.
select pg_temp.set_clock('2026-12-31 03:00');

do $$
declare
  ti text := pg_temp.token_of('ivy@example.com');
  s  jsonb;
begin
  perform pg_temp.expect_error(format('select set_wager(%L, 4)', ti), 'wager_locked');
  perform pg_temp.expect_error(format('select clear_wager(%L)', ti), 'wager_locked');
  s := get_me(ti);
  assert (s->'wager'->>'locked')::boolean and not (s->'wager'->>'open')::boolean
    and (s->'wager'->'goals'->>'pushups')::int = 834 and s->'wager'->'options' = '[]'::jsonb,
    'locked at 10 AM on her clock';
end
$$;

select pg_temp.set_clock('2026-12-31 09:59');

do $$
declare
  s jsonb;
begin
  s := set_wager(pg_temp.token_of('hal@example.com'), 3);
  assert s->'wager'->'goals' = '{"miles": 24.6, "pushups": 90, "situps": 180}'::jsonb
    and s->'wager'->'usual_day' = '{"miles": 8.2, "pushups": 30, "situps": 60}'::jsonb,
    'the last minute, for the same usual day as on December 30';
end
$$;

select pg_temp.set_clock('2026-12-31 10:00');

do $$
begin
  perform pg_temp.expect_error(
    format('select set_wager(%L, 3)', pg_temp.token_of('hal@example.com')),
    'wager_locked');
end
$$;

select pg_temp.set_clock('2026-12-31 10:00');

do $$
declare
  th text := pg_temp.token_of('hal@example.com');
  s  jsonb;
  n  integer;
begin
  -- Hal: exactly the three amounts, in steps of 0.1 among others, with a photo.
  perform log_progress(th, 'miles', 24.5);
  perform log_progress(th, 'pushups', 90);
  s := log_progress(th, 'situps', 180);
  assert not (s->'wager'->>'reached')::boolean, '0.1 miles are missing';
  perform log_progress(th, 'miles', 0.1);
  s := get_me(th);
  assert (s->'wager'->>'reached')::boolean and s->'wager'->'result' = 'null'::jsonb,
    'all reached, but no photo yet: no result';
  n := (s->>'score')::int;
  perform pg_temp.add_photo('hal@example.com', '2026-12-31');
  s := get_me(th);
  assert (s->'wager'->>'reached')::boolean and (s->'wager'->>'photo')::boolean
    and s->'wager'->'done' = s->'wager'->'goals'
    and (s->'wager'->'result'->>'won')::boolean and (s->'wager'->>'amount')::int > 0
    and (s->>'score')::int = n + (s->'wager'->>'amount')::int,
    'all reached, with a photo: the points count at once';
  n := (s->>'score')::int;
  s := log_progress(th, 'miles', -0.1);
  assert s->'wager'->'result' = 'null'::jsonb
    and (s->>'score')::int < n - (s->'wager'->>'amount')::int,
    'a correction below the goals takes them off again';
  s := log_progress(th, 'miles', 0.1);
  assert (s->'wager'->'result'->>'won')::boolean and (s->>'score')::int = n, 'and back';

  -- Jon: all of it, but no photo. Max: a photo, but 8 of 8.1 miles, and 417 push-ups that
  -- nobody asked for.
  perform log_progress(pg_temp.token_of('jon@example.com'), 'miles', 13);
  perform log_progress(pg_temp.token_of('max@example.com'), 'miles', 8);
  perform log_progress(pg_temp.token_of('max@example.com'), 'pushups', 417);
  perform pg_temp.add_photo('max@example.com', '2026-12-31');

  -- Ivy, in Italy: all of it, with a photo, before her midnight (17:00 Central).
  perform log_progress(pg_temp.token_of('ivy@example.com'), 'pushups', 1000);
  perform pg_temp.add_photo('ivy@example.com', '2026-12-31');
end
$$;

select pg_temp.set_clock('2026-12-31 17:01');

do $$
declare
  l      jsonb := leaderboard();
  ivy    uuid := (select id from participants where email = 'ivy@example.com');
  v_bet  integer;
begin
  v_bet := floor(0.075 * (
    (select sum(work + bonus) from aor_daily(ivy) where day < '2026-12-31')
    + (select sum(points) from aor_move_points(ivy) where day < '2026-12-31')));
  assert v_bet > 0 and (select array_agg(m->>'name' order by m->>'name')
                        from jsonb_array_elements(l->'moves') m
                        where m->>'kind' = 'wager') = array['Hal', 'Ivy']
    and (select m->>'name' = 'Ivy' and (m->>'won')::boolean and (m->>'amount')::int = v_bet
                and (m->>'times')::int = 2 and (m->>'goal')::int = aor_day_score(null, 834, null)
                and (m->>'day_number')::int = 25
         from jsonb_array_elements(l->'moves') m
         where m->>'kind' = 'wager' and m->>'name' = 'Ivy'),
    'the wagers won are there; the others are still private';
  assert pg_temp.in_roster(job_roster(), 'ivy@example.com')->'wager_result'
    = jsonb_build_object('won', true, 'amount', v_bet)
    and (pg_temp.in_roster(job_roster(), 'hal@example.com')->'wager_result'->>'won')::boolean
    and pg_temp.in_roster(job_roster(), 'jon@example.com')->'wager_result' = 'null'::jsonb
    and pg_temp.in_roster(job_roster(), 'max@example.com')->'wager_result' = 'null'::jsonb,
    'the roster has the two won, and nothing of the two not won yet';
end
$$;

select pg_temp.set_clock('2027-01-01 08:00');

do $$
declare
  hal uuid := (select id from participants where email = 'hal@example.com');
  s   jsonb;
  l   jsonb := leaderboard();
  p   record;
  v_before integer := (select sum(work + bonus) from aor_daily(hal) where day < '2026-12-31')
                      + 70;          -- Hal's points at the end of December 30
  v_won    integer := floor(0.15 * v_before);
begin
  s := get_me(pg_temp.token_of('hal@example.com'));
  assert s->'wager'->'result' = jsonb_build_object('won', true, 'reached', true, 'photo', true,
    'work', aor_day_score(24.6, 90, 180)), 'Hal won';
  assert v_won > 0 and (s->'wager'->>'amount')::int = v_won
    and (s->>'moves_points')::int = 70 + v_won
    and (s->>'score')::int = v_before + aor_day_score(24.6, 90, 180) + v_won,
    'score = December 30 + the work of December 31 + 15% of December 30';
  assert (pg_temp.board_row(l, 'Hal')->>'moves')::int = 70 + v_won
    and (pg_temp.board_row(l, 'Hal')->>'score')::int = (s->>'score')::int
    and aor_rank(hal) = (pg_temp.board_row(l, 'Hal')->>'rank')::int, 'the same everywhere';
  assert (select (x->>'moves')::int from jsonb_array_elements(
            pg_temp.board_row(l, 'Hal')->'daily_scores') x where (x->>'day_number')::int = 25)
    = v_won, 'the wager sits on December 31';

  s := get_me(pg_temp.token_of('jon@example.com'));
  assert not (s->'wager'->'result'->>'won')::boolean
    and (s->'wager'->'result'->>'reached')::boolean
    and not (s->'wager'->'result'->>'photo')::boolean, 'no photo, no win';
  s := get_me(pg_temp.token_of('max@example.com'));
  assert not (s->'wager'->'result'->>'won')::boolean
    and not (s->'wager'->'result'->>'reached')::boolean
    and (s->'wager'->'result'->>'photo')::boolean
    and s->'wager'->'done' = '{"miles": 8.0, "pushups": 417, "situps": 0}'::jsonb,
    'short by 0.1 miles';
  assert (s->>'moves_points')::int = 141 - (s->'wager'->>'amount')::int
    and (s->'wager'->>'amount')::int
        = floor(0.15 * ((s->>'score')::int - aor_day_score(8, 417, 0)
                        + (s->'wager'->>'amount')::int)),
    'Max loses what he would have won';
  assert pg_temp.in_roster(job_roster(), 'max@example.com')->'wager_result'
    = jsonb_build_object('won', false, 'amount', s->'wager'->'amount'),
    'the final email can tell';
  assert (select count(*) from jsonb_array_elements(l->'moves') m where m->>'kind' = 'wager') = 4,
    'four wagers resolved';

  -- After the challenge.
  perform pg_temp.expect_error(
    format('select claim_heist(%L, %L)', pg_temp.token_of('lou@example.com'),
           pg_temp.pid_of('hal@example.com')), 'challenge_over');
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-31', 100)$q$,
           pg_temp.token_of('lou@example.com'), pg_temp.pid_of('hal@example.com')),
    'challenge_over');
  perform pg_temp.expect_error(
    format('select clear_wager(%L)', pg_temp.token_of('lou@example.com')), 'wager_locked');

  -- The leaderboard never carries a token or an email.
  for p in select token, email from participants loop
    assert position(p.token in l::text) = 0 and position(p.email in l::text) = 0,
      'no token, no email on the leaderboard';
  end loop;
end
$$;

-- -------------------------------------------------------------------------------------
-- The final wager in detail. Four athletes log the same every day, Eve on some days only,
-- and Zed nothing.
--   Ada  Central  1 mile        100 a day, 2,900 points at the end of December 30
--   Bea  Pacific  75 push-ups   100 a day, the same, on a target of 80
--   Cam  Italy    200 sit-ups   100 a day, the same
--   Dot  Central  10 miles      562 a day
--   Eve  Central  1 mile, 30 push-ups and 60 sit-ups on average, on the first 10 days
-- 24 days x 100 + streak bonuses 50 + 75 + 100 + 125 = 2,750; a tough day makes it 2,900.
-- -------------------------------------------------------------------------------------
truncate public.participants cascade;
delete from public.day_rules;
select pg_temp.set_clock('2026-12-07 08:00');

do $$
declare
  p record;
begin
  perform sign_up('ada@example.com', 'Ada', 1, null, null);
  perform sign_up('bea@example.com', 'Bea', null, 80, null, null, 'America/Los_Angeles');
  perform sign_up('cam@example.com', 'Cam', null, null, 200, null, 'Europe/Rome');
  perform sign_up('dot@example.com', 'Dot', 10, null, null);
  perform sign_up('eve@example.com', 'Eve', 1, 30, 60);
  perform sign_up('zed@example.com', 'Zed', 1, null, null);

  insert into checkins (participant_id, day)
  select q.id, d::date from participants q
  cross join generate_series(timestamp '2026-12-07', '2026-12-30', interval '1 day') d
  where q.display_name not in ('Zed', 'Eve');
  insert into progress (participant_id, day, miles, pushups, situps)
  select k.participant_id, k.day, coalesce(m.miles, 0),
         case when m.pushups is not null then 75 else 0 end, coalesce(m.situps, 0)
  from checkins k join commitments m on m.participant_id = k.participant_id;
  -- Eve: 10 days that average 1 mile, 30 push-ups and 60 sit-ups after rounding.
  insert into progress (participant_id, day, miles, pushups, situps)
  select q.id, date '2026-12-07' + n, case when n % 2 = 0 then 0 else 2.1 end,
         30 + (n % 2), case when n < 5 then 120 else 0 end
  from participants q cross join generate_series(0, 9) n
  where q.display_name = 'Eve';
  insert into day_rules (day, label, completion_bonus)
  values ('2026-12-26', 'Saturday', 150), ('2026-12-31', 'New Year''s Eve', 700);
end
$$;

-- The stake: 30% - 45% / times, exact, rounded down, never below 0.
do $$
begin
  assert (select array_agg(aor_wager_percent(t) order by t)
          from unnest(array[2, 3, 4, 5, 7, 10, 15]) t)
         = array[7.5, 15, 18.75, 21, 23.57, 25.5, 27], 'the shares';
  assert (select array_agg(aor_wager_stake(8000, t) order by t)
          from unnest(array[2, 3, 4, 5, 7, 10, 15]) t)
         = array[600, 1200, 1500, 1680, 1885, 2040, 2160], 'someone with 8,000 points';
  assert aor_wager_stake(0, 10) = 0 and aor_wager_stake(-500, 10) = 0
    and aor_wager_stake(13, 2) = 0 and aor_wager_stake(14, 2) = 1, 'never below 0';
end
$$;

-- The usual day: the average per day of what was really logged, over the days with any work.
select pg_temp.set_clock('2026-12-18 10:00');

do $$
declare
  te  text := pg_temp.token_of('eve@example.com');
  tz  text := pg_temp.token_of('zed@example.com');
  eve uuid := (select id from participants where email = 'eve@example.com');
  zed uuid := (select id from participants where email = 'zed@example.com');
  s   jsonb;
begin
  -- 10.5 miles, 305 push-ups and 600 sit-ups in 10 days: 1.05, 30.5 and 60, rounded.
  s := get_me(te)->'wager';
  assert s->'usual_day' = '{"miles": 1.1, "pushups": 31, "situps": 60}'::jsonb,
    'halves round up, before the multiplication';
  update progress set miles = 1.6 where participant_id = eve and day = '2026-12-08';
  update progress set pushups = 26 where participant_id = eve and day = '2026-12-08';
  s := get_me(te)->'wager';
  assert s->'usual_day' = '{"miles": 1.0, "pushups": 30, "situps": 60}'::jsonb,
    'the example of the scoring page. Eve logged nothing on December 17: that day is left out';
  assert (select o->'goals' from jsonb_array_elements(s->'options') o
          where (o->>'times')::int = 3) = '{"miles": 3.0, "pushups": 90, "situps": 180}'::jsonb,
    '3 times, literally';

  -- The current day does not count until it is finished, whatever is logged.
  perform log_progress(te, 'miles', 30);
  assert get_me(te)->'wager'->'usual_day' = s->'usual_day', 'nothing of today';
  perform log_progress(te, 'miles', -30);
  perform pg_temp.expect_error(format('select set_wager(%L, 2)', tz), 'no_usual_day');
  perform log_progress(tz, 'pushups', 200);
  s := get_me(tz)->'wager';
  assert s->'usual_day' = 'null'::jsonb and s->'options' = '[]'::jsonb,
    'Zed has points from today, but no finished day of work';
  perform pg_temp.expect_error(format('select set_wager(%L, 2)', tz), 'no_usual_day');

  -- An activity that rounds to 0 is not part of the usual day.
  insert into progress (participant_id, day, miles, pushups)
  values (zed, '2026-12-15', 0.1, 100), (zed, '2026-12-16', 0, 100), (zed, '2026-12-17', 0, 1);
  assert get_me(tz)->'wager'->'usual_day'
         = '{"miles": null, "pushups": 67, "situps": null}'::jsonb, '0.03 miles are no miles';
  -- And a row with nothing in it is not a day of work.
  update progress set miles = 0, pushups = 0 where participant_id = zed;
  assert get_me(tz)->'wager'->'usual_day' = 'null'::jsonb, 'empty rows';
  perform pg_temp.expect_error(format('select set_wager(%L, 2)', tz), 'no_usual_day');
  -- A usual day, but hardly any points.
  update progress set pushups = 1 where participant_id = zed and day = '2026-12-16';
  perform pg_temp.expect_error(format('select set_wager(%L, 2)', tz), 'no_points');
  assert get_me(tz)->'wager'->'options' = '[]'::jsonb, 'nothing to wager';
  delete from progress where participant_id = zed;
end
$$;

-- December 20: set, change, and what later logging does.
select pg_temp.set_clock('2026-12-20 10:00');

do $$
declare
  ta text := pg_temp.token_of('ada@example.com');
  td text := pg_temp.token_of('dot@example.com');
  te text := pg_temp.token_of('eve@example.com');
  s  jsonb;
begin
  s := set_wager(ta, 5)->'wager';
  assert s->'goals' = '{"miles": 5.0, "pushups": null, "situps": null}'::jsonb
    and s->>'percent' = '21.00', 'Ada picks 5 times';
  s := set_wager(ta, 2)->'wager';
  assert (s->>'times')::int = 2 and (s->'goals'->>'miles')::numeric = 2, 'and changes to 2 times';
  assert (select count(*) from wagers) = 1, 'one wager each';

  -- Dot runs 10 miles a day: 4 times that cannot even be logged.
  perform pg_temp.expect_error(format('select set_wager(%L, 4)', td), 'goal_too_high');
  assert (select array_agg((o->>'times')::int order by n) filter (where (o->>'fits')::boolean)
          from jsonb_array_elements(get_me(td)->'wager'->'options')
               with ordinality as x (o, n)) = array[2, 3], 'the page can tell';
  s := set_wager(td, 3)->'wager';
  assert (s->'goals'->>'miles')::numeric = 30, 'Dot picks 3 times';
  perform clear_wager(td);
  assert get_me(td)->'wager'->'times' = 'null'::jsonb, 'and takes it back';

  perform set_wager(te, 3);
end
$$;

-- December 21 to 30: Eve logs much more. The goals stay as they were set; the usual day, and
-- so what a change would mean, moves.
insert into public.progress (participant_id, day, miles, pushups, situps)
select id, date '2026-12-21' + n, 5, 130, 260
from public.participants cross join generate_series(0, 8) n where email = 'eve@example.com';
select pg_temp.set_clock('2026-12-29 10:00');

do $$
begin
  -- Dot drops to the smallest target just before wagering.
  perform change_commitment(pg_temp.token_of('dot@example.com'), null, 20, null);
end
$$;

select pg_temp.set_clock('2026-12-30 10:00');

do $$
declare
  ta text := pg_temp.token_of('ada@example.com');
  td text := pg_temp.token_of('dot@example.com');
  s  jsonb;
begin
  s := get_me(pg_temp.token_of('eve@example.com'))->'wager';
  assert s->'goals' = '{"miles": 3.0, "pushups": 90, "situps": 180}'::jsonb
    and s->'usual_day' = '{"miles": 2.9, "pushups": 77, "situps": 155}'::jsonb,
    'frozen when the wager was set';

  -- From December 30 the usual day leaves out the athlete's own duel days (accepted only).
  declare
    eve  uuid := (select id from participants where email = 'eve@example.com');
    cam  uuid := (select id from participants where email = 'cam@example.com');
    n    integer;
    want jsonb;
  begin
    insert into duels (challenger_id, opponent_id, day, stake, status)
    values (eve, cam, '2026-12-21', 100, 'accepted'), (cam, eve, '2026-12-22', 100, 'accepted'),
           (eve, cam, '2026-12-23', 100, 'declined');
    select count(*), jsonb_build_object('miles', round(sum(miles) / count(*), 1),
             'pushups', round(sum(pushups)::numeric / count(*)),
             'situps', round(sum(situps)::numeric / count(*)))
    into n, want from progress
    where participant_id = eve and day < '2026-12-30' and day not in ('2026-12-21', '2026-12-22')
      and (miles > 0 or pushups > 0 or situps > 0);
    s := get_me(pg_temp.token_of('eve@example.com'))->'wager';
    assert s->'usual_day' = want and (s->'usual_day'->>'miles')::numeric < 2.9,
      'two duel days of 5 miles are left out, the day of a declined duel is not';
    assert s->'goals' = '{"miles": 3.0, "pushups": 90, "situps": 180}'::jsonb,
      'a wager already set stays';
    assert (select miles from aor_wager_goals(eve, '2026-12-29', 1))
           = (select round(sum(miles) / count(*), 1) from progress
              where participant_id = eve and day < '2026-12-29'
                and (miles > 0 or pushups > 0 or situps > 0)), 'before December 30: every day';
    raise exception 'undo';
  exception when raise_exception then
    assert sqlerrm = 'undo', sqlerrm;
  end;

  s := set_wager(td, 2);
  assert (s->>'target_day')::int = 37 and (s->'wager'->'goals'->>'miles')::numeric = 20
    and s->'wager'->'goals'->'pushups' = 'null'::jsonb, 'a lowered target changes nothing';
  s := set_wager(ta, 10);
  assert (s->'wager'->'goals'->>'miles')::numeric = 10, 'Ada picks 10 times';
  assert not (s->'wager'->>'settled')::boolean
    and (s->'wager'->>'amount')::int = aor_wager_stake((s->>'score')::int, 10),
    'the amount of now';
  perform set_wager(pg_temp.token_of('cam@example.com'), 3);
  perform set_wager(pg_temp.token_of('bea@example.com'), 15);
end
$$;

-- Duels of December 30: Ada (Central) and Cam (Italy) against Bea (Pacific). From December
-- 20 a duel runs in the shared window, so both are decided by midnight Central; the wager
-- base still waits for December 30 to end for everyone (02:00 Central on the 31st).
insert into public.duels (challenger_id, opponent_id, day, stake, status)
select c.id, o.id, date '2026-12-30', x.stake, 'accepted'
from (values ('ada@example.com', 'bea@example.com', 200),
             ('cam@example.com', 'bea@example.com', 100)) as x (c, o, stake)
join public.participants c on c.email = x.c join public.participants o on o.email = x.o;

-- Bea logs in both shared windows (from 6:00 AM Pacific; to midnight in Italy, 17:00
-- Central, and to midnight Central). Ada and Cam log nothing in them.
select pg_temp.set_clock('2026-12-30 13:00');
select log_progress(pg_temp.token_of('bea@example.com'), 'pushups', 125) is not null; -- 209

do $$
declare
  ada uuid := (select id from participants where email = 'ada@example.com');
  bea uuid := (select id from participants where email = 'bea@example.com');
  cam uuid := (select id from participants where email = 'cam@example.com');
  s   jsonb;
begin
  perform pg_temp.set_clock('2026-12-30 17:01');               -- December 31 in Italy
  perform set_wager(pg_temp.token_of('cam@example.com'), 2);
  perform set_wager(pg_temp.token_of('cam@example.com'), 3);   -- until 10 AM there
  assert aor_wager_base(cam) = 2900 and aor_score(cam) = 2900,
    'Cam: the duel ended at her midnight, and she keeps her points';
  assert (get_me(pg_temp.token_of('cam@example.com'))->'wager'->>'amount')::int = 435
    and not (get_me(pg_temp.token_of('cam@example.com'))->'wager'->>'settled')::boolean,
    'about 435';

  perform pg_temp.set_clock('2026-12-31 00:01');
  perform clear_wager(pg_temp.token_of('ada@example.com'));
  perform set_wager(pg_temp.token_of('ada@example.com'), 10);  -- on December 31, the same goals
  assert (get_me(pg_temp.token_of('ada@example.com'))->'wager'->'goals'->>'miles')::numeric = 10,
    'ten times one mile, as the day before';
  -- Ada works before the duel is decided: today's work is not part of the base.
  perform log_progress(pg_temp.token_of('ada@example.com'), 'miles', 10);
  perform check_in(pg_temp.token_of('ada@example.com'));
  assert aor_wager_base(ada) = 2900 and aor_score(ada) = 2900 + 562 + 700 + 150,
    'the work and bonuses of December 31 stay out of the base';

  perform pg_temp.set_clock('2026-12-31 01:59');
  perform set_wager(pg_temp.token_of('bea@example.com'), 5);
  assert aor_wager_base(ada) = 2900 and (select amount from aor_wager_outcome(ada)) = 739,
    'until the last minute of December 30';

  perform pg_temp.set_clock('2026-12-31 02:00');
  s := set_wager(pg_temp.token_of('bea@example.com'), 4);
  assert (s->'wager'->>'locks_at')::timestamptz = '2026-12-31 10:00-08'
    and (s->'wager'->'goals'->>'pushups')::int = 300,
    'Bea sets it on December 31: the push-ups of December 30 do not raise her usual day';
  assert aor_wager_base(ada) = 2900 and aor_wager_base(cam) = 2900
    and aor_wager_base(bea) = 2900 + 109 + 300,
    'the late duels count, for all three: Bea wins both, Ada and Cam keep their points';
  assert (select amount from aor_wager_outcome(ada)) = floor(0.255 * 2900)
    and (select amount from aor_wager_outcome(cam)) = 435
    and (select amount from aor_wager_outcome(bea)) = floor(0.1875 * 3309), 'and so the amounts';
  assert (get_me(pg_temp.token_of('ada@example.com'))->'wager'->>'settled')::boolean,
    'from here on nothing dated December 30 can change';
  assert not exists (select 1 from jsonb_array_elements(leaderboard()->'moves') m
                     where m->>'kind' = 'wager'), 'still private';
end
$$;

-- December 31: a duel and a heist of that day do not touch the base. Ada did it, with a
-- photo. Dot did too, without one. Cam (600 sit-ups) does 2,000 push-ups and 30 miles but
-- only 599 sit-ups. Bea has the photo and is one push-up short. Eve does two of the three.
do $$
declare
  ada uuid := (select id from participants where email = 'ada@example.com');
  bea uuid := (select id from participants where email = 'bea@example.com');
  cam uuid := (select id from participants where email = 'cam@example.com');
  dot uuid := (select id from participants where email = 'dot@example.com');
  v_pending integer;
  r record;
  l jsonb;
  m jsonb;
  s jsonb;
begin
  perform pg_temp.set_clock('2026-12-31 09:00');
  insert into heists values (bea, ada, '2026-12-31', 333, aor_now());
  insert into duels (challenger_id, opponent_id, day, stake, status)
  values (ada, dot, '2026-12-31', 300, 'accepted');
  perform log_progress(pg_temp.token_of('cam@example.com'), 'situps', 599);
  perform log_progress(pg_temp.token_of('cam@example.com'), 'pushups', 2000);
  perform log_progress(pg_temp.token_of('cam@example.com'), 'miles', 30);
  perform log_progress(pg_temp.token_of('dot@example.com'), 'miles', 20);
  perform log_progress(pg_temp.token_of('bea@example.com'), 'pushups', 299);
  perform log_progress(pg_temp.token_of('eve@example.com'), 'miles', 3);
  perform log_progress(pg_temp.token_of('eve@example.com'), 'pushups', 60);
  perform log_progress(pg_temp.token_of('eve@example.com'), 'situps', 900);
  insert into checkins (participant_id, day, photo_path)
  values (bea, '2026-12-31', 'x.jpg'), (dot, '2026-12-31', null), (cam, '2026-12-31', 'y.jpg'),
         ((select id from participants where email = 'eve@example.com'), '2026-12-31', 'z.jpg')
  on conflict (participant_id, day) do update set photo_path = excluded.photo_path;
  perform pg_temp.add_photo('ada@example.com', '2026-12-31');
  assert aor_wager_base(ada) = 2900, 'the heist of December 31 leaves the base alone';

  -- A win counts from the moment the wager is locked, not before. Nobody else has one.
  perform pg_temp.set_clock('2026-12-31 09:59');
  v_pending := aor_score(ada);
  assert (select reached and photo and not is_over from aor_wager_outcome(ada))
    and not exists (select 1 from aor_move_points(ada) where kind = 'wager'),
    'done, but Ada can still change the wager';
  perform pg_temp.set_clock('2026-12-31 10:00');
  assert (select is_over and won from aor_wager_outcome(ada))
    and aor_score(ada) = v_pending + 739, 'locked and done: Ada has the points';
  assert (select count(*) from participants p cross join lateral aor_move_points(p.id) t
          where t.kind = 'wager') = 1, 'no loss before midnight';
  v_pending := aor_score(cam);

  perform pg_temp.set_clock('2026-12-31 17:00');               -- midnight in Italy
  assert (select is_over and photo and not reached and not won from aor_wager_outcome(cam))
    and aor_score(cam) = v_pending - 435, 'Cam loses the same share Cam could have won';

  perform pg_temp.set_clock('2027-01-01 02:00');
  l := leaderboard();
  assert (select won and amount = 739 from aor_wager_outcome(ada)), 'Ada wins';
  assert (select goals->>'pushups' = '300' and photo and not reached and not won
          from aor_wager_outcome(bea)), 'Bea is one push-up short';
  assert (select not photo and not won and reached from aor_wager_outcome(dot)),
    'Dot did it without a photo';
  s := get_me(pg_temp.token_of('eve@example.com'))->'wager';
  assert s->'done' = '{"miles": 3.0, "pushups": 60, "situps": 900}'::jsonb
    and not (s->'result'->>'reached')::boolean and not (s->'result'->>'won')::boolean,
    'all three are needed: more sit-ups do not make up for the push-ups';

  -- The page, the score, the leaderboard and its feed, and the emails agree for everyone.
  for r in select p.id, p.display_name as name, p.email, p.token, o.* from participants p
           cross join lateral aor_wager_outcome(p.id) o loop
    m := (select x from jsonb_array_elements(l->'moves') x
          where x->>'kind' = 'wager' and x->>'name' = r.name);
    assert (m->>'amount')::int = r.amount and (m->>'won')::boolean = r.won
      and (m->>'times')::int = r.times, 'the feed';
    assert (get_me(r.token)->'wager'->>'amount')::int = r.amount
      and (get_me(r.token)->'wager'->'result'->>'won')::boolean = r.won, 'the page';
    assert pg_temp.in_roster(job_roster(), r.email)->'wager_result'
      = jsonb_build_object('won', r.won, 'amount', r.amount), 'the email';
    assert (select points = case when r.won then r.amount else -r.amount end
            from aor_move_points(r.id) where kind = 'wager'), 'the score';
    assert (pg_temp.board_row(l, r.name)->>'score')::int = aor_score(r.id)
      and (get_me(r.token)->>'score')::int = aor_score(r.id), 'the standings';
  end loop;

  assert (select count(*) from jsonb_array_elements(l->'moves') x where x->>'kind' = 'wager') = 5
    and pg_temp.in_roster(job_roster(), 'zed@example.com')->'wager_result' = 'null'::jsonb
    and aor_score((select id from participants where email = 'zed@example.com')) = 0,
    'without a wager nothing happens';

  -- With nothing left at the end of December 30 the wager is worth 0, and is not mentioned.
  insert into heists values (cam, dot, '2026-12-30', 99999, aor_now());
  assert (select amount from aor_wager_outcome(dot)) = 0
    and not exists (select 1 from jsonb_array_elements(leaderboard()->'moves') x
                    where x->>'kind' = 'wager' and x->>'name' = 'Dot')
    and pg_temp.in_roster(job_roster(), 'dot@example.com')->'wager_result' = 'null'::jsonb,
    'nothing to win or lose';
end
$$;

-- -------------------------------------------------------------------------------------
-- A song with the day: a track from Apple's iTunes catalogue and the start of its 15
-- seconds, set like the note (own current day, once logged). Fixed fixture data, no network.
-- -------------------------------------------------------------------------------------
truncate public.participants cascade;
delete from public.login_attempts;

-- A well-formed song, as the page sends it, with `changes` merged in.
create or replace function pg_temp.song(p_changes jsonb default '{}') returns jsonb
language sql as $$
  select jsonb_build_object(
    'provider', 'itunes',
    'track_id', 1440818839,
    'title', 'Eye of the Tiger',
    'artist', 'Survivor',
    'artwork_url', 'https://is1-ssl.mzstatic.com/image/thumb/Music/v4/aa/bb/cc/source/'
                   || '600x600bb.jpg',
    'preview_url', 'https://audio-ssl.itunes.apple.com/itunes-assets/AudioPreview/v4/aa/bb/'
                   || 'mzaf_123.plus.aac.p.m4a',
    'apple_music_url', 'https://music.apple.com/us/album/eye-of-the-tiger/1440818588'
                       || '?i=1440818839&uo=4',
    'start_sec', 7.5) || p_changes
$$;

-- The same, without one key.
create or replace function pg_temp.song_without(p_key text) returns jsonb
language sql as $$
  select pg_temp.song() - p_key
$$;

select pg_temp.set_clock('2026-12-06 12:00');

do $$
declare
  ts text;
begin
  perform sign_up('sia@example.com', 'Sia', 2, null, null);
  perform sign_up('tom@example.com', 'Tom', null, 50, null);
  perform sign_up('una@example.com', 'Una', null, null, 100);
  perform sign_up('vic@example.com', 'Vic', 1, null, null, null, 'America/Los_Angeles');

  ts := pg_temp.token_of('sia@example.com');
  perform pg_temp.expect_error(format('select set_song(%L, %L)', ts, pg_temp.song()),
                               'not_started');
end
$$;

-- The public key can choose a song, but cannot call the checker on its own.
set role anon;
select pg_temp.expect_error($q$select public.aor_clean_song('{}')$q$,
                            'permission denied for function aor_clean_song');
select pg_temp.expect_error($q$select public.set_song('nope', null)$q$, 'unknown_token');
reset role;

select pg_temp.set_clock('2026-12-07 18:00');

do $$
declare
  ts text := pg_temp.token_of('sia@example.com');
  tt text := pg_temp.token_of('tom@example.com');
  tu text := pg_temp.token_of('una@example.com');
  tv text := pg_temp.token_of('vic@example.com');
  s  jsonb;
  l  jsonb;
  f  jsonb;
  v_bad jsonb;
begin
  -- Not logged yet: no song.
  perform pg_temp.expect_error(format('select set_song(%L, %L)', ts, pg_temp.song()),
                               'not_logged');

  perform check_in(ts, '2026-12-07/123e4567-e89b-12d3-a456-426614174001.jpg');
  perform check_in(tt);
  perform check_in(tu);

  s := get_me(ts);
  assert s ? 'song' and s->'song' = 'null'::jsonb, 'no song until one is chosen';

  -- A valid song, stored in its clean form.
  s := set_song(ts, pg_temp.song('{"title": "  Eye   of the\n Tiger "}'));
  assert s->'song'->>'title' = 'Eye of the Tiger', 'the title is trimmed to one line';
  assert s->'song'->'track_id' = '1440818839'::jsonb
    and (s->'song'->>'start_sec')::numeric = 7.5
    and s->'song'->>'provider' = 'itunes'
    and s->'song'->>'artist' = 'Survivor'
    and s->'song'->>'preview_url' like 'https://audio-ssl.itunes.apple.com/%'
    and s->'song'->>'apple_music_url' like 'https://music.apple.com/%'
    and s->'song'->>'artwork_url' like 'https://is1-ssl.mzstatic.com/%',
    'the song is stored with every field';
  assert (select count(*) from jsonb_object_keys(s->'song')) = 8, 'exactly eight keys';
  assert get_me(ts)->'song' = s->'song', 'the state carries the song';
  assert (s->>'points')::int = 1 and s->>'photo_path' like '2026-12-07/%',
    'a song changes nothing else';

  -- The snippet's start: 0 to 15 seconds, to a tenth.
  assert (set_song(ts, pg_temp.song('{"start_sec": 0}'))->'song'->>'start_sec')::numeric = 0,
    'start at 0';
  assert (set_song(ts, pg_temp.song('{"start_sec": 15}'))->'song'->>'start_sec')::numeric = 15,
    'start at 15';
  assert (set_song(ts, pg_temp.song('{"start_sec": 3.14159}'))->'song'->>'start_sec')::numeric
    = 3.1, 'start kept to a tenth of a second';
  foreach v_bad in array array['{"start_sec": -1}', '{"start_sec": 15.5}', '{"start_sec": 30}',
                               '{"start_sec": "7"}', '{"start_sec": null}']::jsonb[] loop
    perform pg_temp.expect_error(
      format('select set_song(%L, %L)', ts, pg_temp.song() || v_bad), 'bad_song');
  end loop;
  perform pg_temp.expect_error(
    format('select set_song(%L, %L)', ts, pg_temp.song_without('start_sec')), 'bad_song');

  -- Hosts: artwork on mzstatic.com, preview on apple.com, the link on Apple Music or iTunes,
  -- https only.
  assert set_song(ts, pg_temp.song(
           '{"apple_music_url": "https://itunes.apple.com/us/album/x/1?i=2&uo=4"}'))
         ->'song'->>'apple_music_url' like 'https://itunes.apple.com/%', 'an iTunes link';
  assert set_song(ts, pg_temp.song(
           '{"preview_url": "https://audio.itunes.apple.com/a/b.m4a"}'))
         ->'song'->>'preview_url' = 'https://audio.itunes.apple.com/a/b.m4a',
    'a preview on another itunes.apple.com host';
  foreach v_bad in array array[
      '{"artwork_url": "https://evil.example.com/600x600bb.jpg"}',
      '{"artwork_url": "http://is1-ssl.mzstatic.com/a.jpg"}',
      '{"artwork_url": "https://mzstatic.com.evil.com/a.jpg"}',
      '{"artwork_url": "https://is1-ssl.mzstatic.com@evil.com/a.jpg"}',
      '{"artwork_url": "javascript:alert(1)"}',
      '{"preview_url": "http://audio-ssl.itunes.apple.com/a.m4a"}',
      '{"preview_url": "https://audio-ssl.itunes.apple.com.evil.com/a.m4a"}',
      '{"preview_url": "https://evilapple.com/a.m4a"}',
      '{"preview_url": "https://audio-ssl.itunes.apple.com:8443/a.m4a"}',
      '{"preview_url": "https://audio-ssl.itunes.apple.com/a b.m4a"}',
      '{"preview_url": "https://audio-ssl.itunes.apple.com/a\".m4a"}',
      '{"apple_music_url": "https://example.com/x"}',
      '{"apple_music_url": "https://music.apple.com.evil.com/x"}',
      '{"apple_music_url": "https://books.apple.com/x"}',
      '{"apple_music_url": "https://music.apple.com@evil.com/x"}'
    ]::jsonb[] loop
    perform pg_temp.expect_error(
      format('select set_song(%L, %L)', ts, pg_temp.song() || v_bad), 'bad_song');
  end loop;
  perform pg_temp.expect_error(format('select set_song(%L, %L)', ts,
    pg_temp.song(jsonb_build_object('preview_url',
      'https://audio-ssl.itunes.apple.com/' || repeat('a', 480)))), 'bad_song');

  -- Every other field.
  foreach v_bad in array array[
      '{"provider": "spotify"}', '{"track_id": 0}', '{"track_id": -5}', '{"track_id": 1.5}',
      '{"track_id": "1440818839"}', '{"title": ""}', '{"title": "   "}', '{"title": 7}',
      '{"artist": null}', '{"title": "bell\u0007"}', '{"extra": "x"}'
    ]::jsonb[] loop
    perform pg_temp.expect_error(
      format('select set_song(%L, %L)', ts, pg_temp.song() || v_bad), 'bad_song');
  end loop;
  perform pg_temp.expect_error(format('select set_song(%L, %L)', ts,
    pg_temp.song(jsonb_build_object('title', repeat('x', 201)))), 'bad_song');
  assert char_length(set_song(ts, pg_temp.song(jsonb_build_object('artist', repeat('é', 200))))
           ->'song'->>'artist') = 200, '200 characters fit, accents included';
  perform pg_temp.expect_error(
    format('select set_song(%L, %L)', ts, pg_temp.song_without('preview_url')), 'bad_song');
  perform pg_temp.expect_error(format('select set_song(%L, %L)', ts, '[1, 2]'), 'bad_song');
  perform pg_temp.expect_error(format('select set_song(%L, %L)', ts, '"song"'), 'bad_song');

  -- Clearing: SQL null or JSON null.
  assert set_song(ts, null)->'song' = 'null'::jsonb, 'null clears the song';
  perform set_song(ts, pg_temp.song());
  assert set_song(ts, 'null'::jsonb)->'song' = 'null'::jsonb, 'JSON null clears it too';

  -- Only the athlete's own day: one athlete's song never touches another's.
  perform set_song(ts, pg_temp.song());
  perform set_song(tt, pg_temp.song(
    '{"track_id": 1234, "title": "Push It", "artist": "Salt-N-Pepa", "start_sec": 2}'));
  assert get_me(ts)->'song'->>'title' = 'Eye of the Tiger'
    and get_me(tt)->'song'->>'title' = 'Push It', 'each athlete has their own song';
  perform pg_temp.expect_error(format('select set_song(%L, %L)', 'nope', pg_temp.song()),
                               'unknown_token');

  -- The song survives logging again and more progress.
  perform check_in(ts);
  perform log_progress(ts, 'pushups', 20);
  assert get_me(ts)->'song'->>'title' = 'Eye of the Tiger', 'kept by check_in and progress';

  -- A day with only a song (Tom: no photo, no note) is on the wall; Una, with nothing, is
  -- not. A song goes with a photo and a note too.
  perform set_note(ts, 'Hills.');
  l := leaderboard();
  assert jsonb_array_length(l->'photos') = 2, 'Sia (photo, note, song) and Tom (song only)';
  f := (select x from jsonb_array_elements(l->'photos') x where x->>'name' = 'Tom');
  assert f->'photo_path' = 'null'::jsonb and f->'note' = 'null'::jsonb
    and f->'song'->>'title' = 'Push It' and (f->'song'->>'start_sec')::numeric = 2,
    'a song alone is listed';
  assert f->>'public_id' = pg_temp.board_row(l, 'Tom')->>'public_id'
    and f->'work' = '{"miles": 0, "pushups": 50, "situps": 0}'::jsonb
    and (f->>'day_number')::int = 1, 'with the public id and the day''s work';
  f := (select x from jsonb_array_elements(l->'photos') x where x->>'name' = 'Sia');
  assert f->>'photo_path' like '2026-12-07/%' and f->>'note' = 'Hills.'
    and f->'song'->>'title' = 'Eye of the Tiger'
    and f->'work' = '{"miles": 2.0, "pushups": 20, "situps": 0}'::jsonb,
    'the song goes with the photo and the note';
  assert l::text not like '%example.com%' and position(ts in l::text) = 0,
    'still no emails and no tokens';

  -- Vic, on the Pacific coast, logs and picks a song.
  perform check_in(tv);
  perform set_song(tv, pg_temp.song('{"title": "Run"}'));
end
$$;

-- The next day: yesterday's song stays, and today needs its own check-in first.
select pg_temp.set_clock('2026-12-08 01:00');

do $$
declare
  ts text := pg_temp.token_of('sia@example.com');
  tv text := pg_temp.token_of('vic@example.com');
  l  jsonb;
begin
  perform pg_temp.expect_error(format('select set_song(%L, null)', ts), 'not_logged');
  assert (select k.song->>'title' from checkins k join participants p on p.id = k.participant_id
          where p.email = 'sia@example.com' and k.day = '2026-12-07') = 'Eye of the Tiger',
    'yesterday''s song cannot be changed or cleared';
  assert get_me(ts)->'song' = 'null'::jsonb, 'a new day starts without a song';

  -- 11 PM on the Pacific coast: Vic is still on December 7 and can change his song.
  assert set_song(tv, pg_temp.song('{"title": "Run Run"}'))->'song'->>'title' = 'Run Run',
    'still December 7 on the Pacific coast';

  l := leaderboard();
  assert (select count(*) from jsonb_array_elements(l->'photos') x
          where x->'song' is not null and x->'song' <> 'null'::jsonb) = 3,
    'three songs on the wall';
end
$$;

-- After the challenge, no more songs.
select pg_temp.set_clock('2027-01-01 12:00');

do $$
begin
  perform pg_temp.expect_error(
    format('select set_song(%L, null)', pg_temp.token_of('sia@example.com')), 'challenge_over');
end
$$;

-- =====================================================================================
-- The Matchmaker: rounds made once by the first visit, both sides must accept, one agreed
-- duel per person per day, and nothing public before that
-- =====================================================================================
truncate public.participants cascade;
update public.matchmaker_rounds
set made_at = null, athletes = null, pairs = null, sat_out = null, tried_at = null, problem = null;

set role anon;
select pg_temp.expect_error('select * from public.matchmaker_rounds',
                            'permission denied for table matchmaker_rounds');
select pg_temp.expect_error($q$select * from public.aor_match_pairs('2026-12-19', 300)$q$,
                            'permission denied for function aor_match_pairs');
select pg_temp.expect_error('select public.aor_open_round()',
                            'permission denied for function aor_open_round');
reset role;

do $$
begin
  assert (select array_agg(day order by day) from matchmaker_rounds)
    = array['2026-12-19', '2026-12-21', '2026-12-23', '2026-12-26', '2026-12-28',
            '2026-12-30']::date[], 'the six days, none of them December 24, 25 or 31';
  assert (select bool_and(stake = 300) from matchmaker_rounds), 'always 300 points';
end
$$;

-- Seven athletes with work (Ren in Italy, Pia on the Pacific coast), one who never logged
-- and one who only took back what was logged.
select pg_temp.set_clock('2026-12-07 12:00');
select sign_up('amy@example.com', 'Amy', 1, null, null, null, 'America/Chicago') is null;
select sign_up('ben@example.com', 'Ben', 1, null, null, null, 'America/Chicago') is null;
select sign_up('cal@example.com', 'Cal', 1, null, null, null, 'America/Chicago') is null;
select sign_up('dot@example.com', 'Dot', 1, null, null, null, 'America/Chicago') is null;
select sign_up('eli@example.com', 'Eli', 1, null, null, null, 'America/Chicago') is null;
select sign_up('ren@example.com', 'Ren', 1, null, null, null, 'Europe/Rome') is null;
select sign_up('pia@example.com', 'Pia', 1, null, null, null, 'America/Los_Angeles') is null;
select sign_up('nil@example.com', 'Nil', 1, null, null, null, 'America/Chicago') is null;
select sign_up('zed@example.com', 'Zed', 1, null, null, null, 'America/Chicago') is null;

insert into public.progress (participant_id, day, miles)
select p.id, d.day::date, w.miles
from (values ('amy', 1.0), ('ben', 1.1), ('cal', 1.2), ('dot', 2.0), ('eli', 2.1), ('ren', 1.0),
             ('pia', 4.0), ('zed', 0.0)) as w (name, miles)
join public.participants p on p.email = w.name || '@example.com'
cross join generate_series(timestamp '2026-12-10', timestamp '2026-12-16', '1 day') as d (day);

-- The open proposal of an athlete for a day: {id, opponent, accepted, ...}, or null.
create or replace function pg_temp.proposal_of(p_email text, p_day date) returns jsonb
language sql as $$
  select x from jsonb_array_elements(
    public.aor_participant_state((select id from public.participants where email = p_email))
      ->'duel_proposals') x
  where (x->>'day')::date = p_day
$$;

-- A proposal made by hand, to test the answers on a known pair.
create or replace function pg_temp.propose(p_side text, p_opponent text, p_day date) returns uuid
language sql as $$
  insert into public.duels (challenger_id, opponent_id, day, stake, source, side_chance,
                            created_at)
  select a.id, b.id, p_day, 300, 'matchmaker', 0.5, public.aor_now()
  from public.participants a, public.participants b
  where a.email = p_side and b.email = p_opponent
  returning id
$$;

-- One minute before the round of December 19 opens, and one second after.
select pg_temp.set_clock('2026-12-16 23:59');

do $$
declare
  r jsonb;
  m matchmaker_rounds;
begin
  perform get_me(pg_temp.token_of('amy@example.com'));
  perform job_roster();
  assert not exists (select 1 from duels), 'nothing before the round opens';

  -- The same pairs whoever asks, and how often: no chance is involved.
  assert (select jsonb_agg(to_jsonb(x)) from aor_match_pairs('2026-12-19', 300) x)
       = (select jsonb_agg(to_jsonb(x)) from aor_match_pairs('2026-12-19', 300) x), 'the same';
  assert (select count(side) + count(opponent) from aor_match_pairs('2026-12-19', 300)) = 7,
    'everyone with work is there once, and nobody else';

  perform pg_temp.set_clock('2026-12-17 00:00:01');
  perform get_me(pg_temp.token_of('amy@example.com'));
  select * into m from matchmaker_rounds where day = '2026-12-19';
  assert m.made_at is not null and m.athletes = 7 and m.pairs = 3 and m.sat_out is not null
    and m.problem is null, 'the first visit makes the round';
  assert (select count(*) from duels) = 3
    and (select bool_and(source = 'matchmaker' and status = 'pending' and stake = 300
                         and day = '2026-12-19') from duels), 'three proposals';
  assert (select count(distinct w.id) from duels d
          cross join unnest(array[d.challenger_id, d.opponent_id]) as w (id)) = 6,
    'six different people';
  assert not exists (
    select 1 from duels d join participants q on q.id in (d.challenger_id, d.opponent_id)
    where q.email in ('nil@example.com', 'zed@example.com')), 'only people who logged work';

  perform get_me(pg_temp.token_of('ben@example.com'));
  r := job_roster();
  assert (select count(*) from duels) = 3, 'made once';
  assert (select count(*) from matchmaker_rounds where made_at is not null) = 1,
    'the later rounds are not open yet';

  -- The emails: a proposal to answer, not a challenge.
  assert (select count(*) from jsonb_array_elements(r->'participants') p
          where jsonb_array_length(p->'duel_proposals') = 1
            and p->'incoming_duels' = '[]'::jsonb) = 6, 'six athletes have one to answer';
  assert (select p->'duel_proposals'->0 from jsonb_array_elements(r->'participants') p
          where jsonb_array_length(p->'duel_proposals') = 1 limit 1)
    @> '{"day": "2026-12-19", "stake": 300, "answer_by": "2026-12-18",
         "other_accepted": false}'::jsonb, 'what the email says';

  -- The public never sees it.
  assert leaderboard()->'moves' = '[]'::jsonb and leaderboard()::text not like '%atchmaker%',
    'not on the leaderboard';
end
$$;

-- The rest rule: a duel the day before or after keeps an athlete out of a round; one two days
-- away does not.
do $$
begin
  insert into duels (challenger_id, opponent_id, day, stake, status, created_at)
  select a.id, b.id, x.day, 100, x.status, aor_now()
  from (values ('amy', 'ben', date '2026-12-18', 'accepted'),
               ('cal', 'dot', date '2026-12-20', 'pending'),
               ('eli', 'ren', date '2026-12-21', 'accepted')) as x (a, b, day, status)
  join participants a on a.email = x.a || '@example.com'
  join participants b on b.email = x.b || '@example.com';

  assert not exists (
    select 1 from aor_match_pairs('2026-12-19', 300) m
    join participants q on q.id in (m.side, m.opponent)
    where q.email in ('amy@example.com', 'ben@example.com', 'cal@example.com',
                      'dot@example.com')), 'a duel or open challenge next to the day: resting';
  assert (select count(side) + count(opponent) from aor_match_pairs('2026-12-19', 300)) = 3,
    'Eli, Ren and Pia are still paired';

  delete from duels where day <> '2026-12-19';
end
$$;

-- A read-only call, a failure and a round that is past its time never get in the way.
update public.matchmaker_rounds set made_at = null where day = '2026-12-19';
delete from public.duels;
begin read only;
select get_me(pg_temp.token_of('amy@example.com')) is null;
commit;

begin;
create or replace function public.aor_match_pairs(p_day date, p_stake integer)
returns table (side uuid, opponent uuid, side_chance numeric, value integer)
language plpgsql stable as $$ begin raise exception 'broken'; end $$;

do $$
begin
  assert get_me(pg_temp.token_of('amy@example.com'))->>'name' = 'Amy', 'the page still works';
  assert jsonb_array_length(job_roster()->'participants') = 9, 'and so do the emails';
  assert (select made_at is null and problem = 'broken' and tried_at is not null
          from matchmaker_rounds where day = '2026-12-19'), 'the reason is kept';
  assert log_progress(pg_temp.token_of('amy@example.com'), 'miles', 1)->>'name' = 'Amy',
    'and logging';
end
$$;
rollback;

do $$
begin
  -- A failed round is tried again after 10 minutes, not before.
  update matchmaker_rounds set tried_at = aor_now() where day = '2026-12-19';
  perform get_me(pg_temp.token_of('amy@example.com'));
  assert not exists (select 1 from duels), 'not straight away';
  perform pg_temp.set_clock('2026-12-17 00:11');
  perform get_me(pg_temp.token_of('amy@example.com'));
  assert (select count(*) from duels) = 3, 'ten minutes later';

  -- Never on the duel day or after it.
  delete from duels;
  update matchmaker_rounds set made_at = null where day = '2026-12-19';
  perform pg_temp.set_clock('2026-12-19 00:00:01');
  perform get_me(pg_temp.token_of('amy@example.com'));
  assert (select made_at is null from matchmaker_rounds where day = '2026-12-19')
    and not exists (select 1 from duels where day = '2026-12-19'), 'too late for December 19';
  assert (select made_at is not null from matchmaker_rounds where day = '2026-12-21'),
    'the round of December 21 is open by then';

  -- A round with nobody to pair is recorded all the same.
  delete from duels;
  update matchmaker_rounds set made_at = null, pairs = null where day = '2026-12-21';
  insert into duels (challenger_id, opponent_id, day, stake, status)
  select a.id, b.id, '2026-12-21', 100, s.status
  from (values ('amy', 'ben', 'accepted'), ('cal', 'dot', 'pending'), ('eli', 'ren', 'pending'))
         as s (one, two, status)
  join participants a on a.email = s.one || '@example.com'
  join participants b on b.email = s.two || '@example.com';
  perform get_me(pg_temp.token_of('amy@example.com'));
  assert (select made_at is not null and pairs = 0 and athletes = 0 from matchmaker_rounds
          where day = '2026-12-21'), 'Pia alone has nobody to meet';
  assert (select count(*) from duels where source = 'matchmaker') = 0, 'and no proposal';
end
$$;

-- ---- Answers ----
select pg_temp.set_clock('2026-12-17 12:00');
delete from public.duels;
update public.matchmaker_rounds set made_at = public.aor_now();

do $$
declare
  ta text := pg_temp.token_of('amy@example.com');
  tb text := pg_temp.token_of('ben@example.com');
  tc text := pg_temp.token_of('cal@example.com');
  td text := pg_temp.token_of('dot@example.com');
  m  uuid;
  n  uuid;
  c  uuid;
  s  jsonb;
begin
  -- Amy says yes: not agreed yet, and nobody else can see or touch it.
  m := pg_temp.propose('amy@example.com', 'ben@example.com', '2026-12-19');
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, true)', tc, m),
                               'unknown_duel');
  perform pg_temp.expect_error(format('select cancel_duel(%L, %L)', ta, m), 'unknown_duel');
  s := respond_duel(ta, m, true);
  assert (select status from duels where id = m) = 'pending', 'one yes is not enough';
  assert s->'duel_proposals'->0 @> '{"accepted": true, "other_accepted": false,
    "opponent": {"name": "Ben"}}'::jsonb and s->'duels' = '[]'::jsonb, 'Amy waits for Ben';
  assert pg_temp.proposal_of('ben@example.com', '2026-12-19') @> '{"accepted": false,
    "other_accepted": true, "opponent": {"name": "Amy"}}'::jsonb, 'Ben reads that Amy said yes';
  assert pg_temp.in_roster(job_roster(), 'amy@example.com')->'duel_proposals' = '[]'::jsonb
    and (pg_temp.in_roster(job_roster(), 'ben@example.com')
         ->'duel_proposals'->0->>'other_accepted')::boolean, 'and so does the email';
  assert leaderboard()->'moves' = '[]'::jsonb, 'still not public';
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, false)', ta, m),
                               'not_pending');

  -- An open proposal, even one already accepted, does not stop a challenge for that day.
  assert s->'duel_days' @> '[{"day": "2026-12-19"}]'::jsonb, 'the day is still free';
  s := challenge_duel(ta, pg_temp.pid_of('cal@example.com'), '2026-12-19', 100);
  c := pg_temp.duel_id('amy@example.com', 'cal@example.com', '2026-12-19');

  -- Ben says yes: agreed, public, and what was open for the two on that day is closed.
  n := pg_temp.propose('dot@example.com', 'ben@example.com', '2026-12-19');
  s := respond_duel(tb, m, true);
  assert pg_temp.duel_in(s, 'Amy', '2026-12-19') @> '{"status": "accepted", "role": "opponent",
    "source": "matchmaker", "said_yes": true, "closed": false}'::jsonb, 'agreed';
  assert (select array_agg(status order by status) from duels where id in (c, n))
    = array['closed', 'closed'], 'the challenge to Cal and the other proposal are closed';
  assert pg_temp.duel_in(get_me(ta), 'Cal', '2026-12-19') @> '{"status": "cancelled",
    "closed": true, "role": "challenger", "source": "athlete", "said_yes": null}'::jsonb,
    'as the pages read it';
  assert get_me(tc)->'incoming_duels' = '[]'::jsonb and get_me(td)->'duel_proposals' = '[]'::jsonb,
    'nothing left to answer';
  assert jsonb_array_length(leaderboard()->'moves') = 1
    and leaderboard()->'moves'->0->>'kind' = 'duel', 'the agreed duel is public';
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, true)', tc, c), 'not_pending');
  perform pg_temp.expect_error(
    format($q$select challenge_duel(%L, %L, '2026-12-19', 100)$q$, tc,
           pg_temp.pid_of('ben@example.com')), 'busy_day');

  -- A proposal left open by accident cannot give anyone a second duel that day.
  n := pg_temp.propose('cal@example.com', 'ben@example.com', '2026-12-19');
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, true)', tc, n), 'busy_day');
  delete from duels where id = n;

  -- A no from either side ends it. Only the one who said it reads "declined".
  m := pg_temp.propose('cal@example.com', 'dot@example.com', '2026-12-21');
  perform respond_duel(td, m, true);
  s := respond_duel(tc, m, false);
  assert pg_temp.duel_in(s, 'Dot', '2026-12-21') @> '{"status": "declined",
    "role": "opponent", "said_yes": false}'::jsonb, 'Cal declined';
  assert pg_temp.duel_in(get_me(td), 'Cal', '2026-12-21') @> '{"status": "cancelled",
    "said_yes": true, "closed": false}'::jsonb and get_me(td)::text not like '%declined%',
    'Dot only learns that it is off';
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, true)', td, m), 'not_pending');
  assert jsonb_array_length(leaderboard()->'moves') = 1, 'a no is never public';

  -- A challenge that is accepted closes the proposal for the same day, without a word of it
  -- in the challenge itself.
  m := pg_temp.propose('cal@example.com', 'dot@example.com', '2026-12-23');
  perform respond_duel(td, m, true);
  perform challenge_duel(ta, pg_temp.pid_of('cal@example.com'), '2026-12-23', 200);
  s := respond_duel(tc, pg_temp.duel_id('amy@example.com', 'cal@example.com', '2026-12-23'),
                    true);
  assert s->'duel_proposals' = '[]'::jsonb
    and pg_temp.duel_in(s, 'Amy', '2026-12-23')->>'status' = 'accepted'
    and pg_temp.duel_in(get_me(td), 'Cal', '2026-12-23') @> '{"status": "cancelled",
      "closed": true, "said_yes": true}'::jsonb, 'the first duel agreed counts';
end
$$;

-- Each side has until the end of December 18 on their own clock: 17:00 Central for Ren, 2:00
-- on December 19 for Pia.
do $$
declare
  tr text := pg_temp.token_of('ren@example.com');
  tp text := pg_temp.token_of('pia@example.com');
  te text := pg_temp.token_of('eli@example.com');
  a  uuid := pg_temp.propose('ren@example.com', 'pia@example.com', '2026-12-19');
  b  uuid;
begin
  perform respond_duel(tr, a, true);
  perform pg_temp.set_clock('2026-12-19 01:59');
  assert pg_temp.proposal_of('ren@example.com', '2026-12-19')->>'accepted' = 'true',
    'Ren answered in time, and Pia still can';
  perform pg_temp.set_clock('2026-12-19 02:00:01');
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, true)', tp, a), 'too_late');
  assert pg_temp.duel_in(get_me(tr), 'Pia', '2026-12-19') @> '{"status": "expired",
    "said_yes": true}'::jsonb and pg_temp.duel_in(get_me(tp), 'Ren', '2026-12-19')
      @> '{"status": "expired", "said_yes": false}'::jsonb, 'it ran out';

  -- Once the first side has missed it, the other cannot say yes to nothing.
  b := pg_temp.propose('ren@example.com', 'eli@example.com', '2026-12-21');
  perform pg_temp.set_clock('2026-12-20 17:00:01');
  perform pg_temp.expect_error(format('select respond_duel(%L, %L, true)', te, b), 'too_late');
end
$$;

-- The duel of Amy and Ben moves 300 points like any other.
do $$
declare
  v_amy integer := aor_score((select id from participants where email = 'amy@example.com'));
begin
  perform pg_temp.set_clock('2026-12-20 12:00');
  insert into progress (participant_id, day, miles)
  select id, '2026-12-19', 2 from participants where email = 'amy@example.com';
  assert pg_temp.duel_in(get_me(pg_temp.token_of('amy@example.com')), 'Ben', '2026-12-19')
    ->'result'->>'outcome' = 'won', 'Amy won';
  assert aor_score((select id from participants where email = 'amy@example.com'))
    = aor_day_score(1, 0, 0) * 7 + aor_day_score(2, 0, 0) + 300, 'work plus the stake';
end
$$;

-- ---- The pairs over several rounds: no repeats, and nobody sits out twice before the others ----
delete from public.duels;
delete from public.progress where day > '2026-12-16';
update public.matchmaker_rounds set made_at = null, sat_out = null, pairs = null;

do $$
declare
  v_day date;
begin
  for v_day in select day from matchmaker_rounds order by day loop
    perform pg_temp.set_clock((v_day - 2)::timestamp + interval '9 hours');
    perform get_me(pg_temp.token_of('amy@example.com'));
    update duels set status = 'accepted', challenger_yes_at = aor_now(),
                     opponent_yes_at = aor_now(), responded_at = aor_now()
    where day = v_day;
  end loop;

  assert (select count(*) from duels) = 18, 'three duels in each of the six rounds';
  assert (select count(distinct (least(challenger_id, opponent_id),
                                 greatest(challenger_id, opponent_id))) from duels) = 18,
    'no two people meet twice';
  assert (select count(distinct sat_out) from matchmaker_rounds) = 6,
    'a different person sits out each time';
end
$$;

-- The search finds the best total: with four athletes and two ways to even things out, the
-- even pairs win over the lopsided ones.
delete from public.duels;
delete from public.progress
where participant_id in (select id from public.participants
                         where email not in ('amy@example.com', 'cal@example.com',
                                             'pia@example.com', 'dot@example.com'));
update public.progress set miles = 1 where participant_id in (
  select id from public.participants where email in ('amy@example.com', 'cal@example.com'));
update public.progress set miles = 4 where participant_id in (
  select id from public.participants where email in ('pia@example.com', 'dot@example.com'));
update public.matchmaker_rounds set made_at = null, sat_out = null;
select pg_temp.set_clock('2026-12-17 09:00');

do $$
begin
  assert (select array_agg(a.display_name || ' ' || b.display_name order by a.display_name)
          from aor_match_pairs('2026-12-19', 300) m
          join participants a on a.id = m.side join participants b on b.id = m.opponent)
    = array['Amy Cal', 'Dot Pia'], 'like with like';
  assert (select bool_and(side_chance = 0.5) from aor_match_pairs('2026-12-19', 300)),
    'even odds';
end
$$;

update public.matchmaker_rounds
set made_at = null, athletes = null, pairs = null, sat_out = null, tried_at = null, problem = null;

-- Big days weigh more: push-ups past 200 ease up to 1.5 times each at 300, sit-ups past
-- 1,200 up to 1.25 times at 1,600. Below that, and miles, are scored as before.
do $$
begin
  assert aor_activity_score('pushups', 75) = 100 and aor_activity_score('pushups', 200) = 209
    and aor_activity_score('pushups', 150) = 168, 'up to 200 push-ups as before';
  assert aor_activity_score('pushups', 250) = 250 and aor_activity_score('pushups', 300) = 300
    and aor_activity_score('pushups', 400) = 399 and aor_activity_score('pushups', 500) = 490,
    'past 200 they weigh more';
  assert aor_eased_amount(300, 200, 300, 1.5) = 325 and aor_eased_amount(400, 200, 300, 1.5) = 475,
    'half the extra weight over the easing, all of it beyond';
  assert aor_activity_score('situps', 1200) = 383 and aor_activity_score('situps', 1600) = 487
    and aor_activity_score('situps', 2000) = 594, 'sit-ups past 1,200';
  assert aor_activity_score('miles', 5) = 334 and aor_activity_score('miles', 10) = 562
    and aor_activity_score('pushups', 0) = 0 and aor_activity_score('pushups', null) = 0,
    'miles unchanged';
  -- No jump where the easing starts: 10 more push-ups (from 150) or 50 more sit-ups (from
  -- 1,000) are worth about what the 10 or 50 before them were.
  assert (select max(abs(g.later - g.before)) from (
            select aor_activity_score('pushups', n + 20) - aor_activity_score('pushups', n + 10)
                     as later,
                   aor_activity_score('pushups', n + 10) - aor_activity_score('pushups', n)
                     as before
            from generate_series(150, 1000) n) g) <= 2, 'push-ups rise smoothly';
  assert (select max(abs(g.later - g.before)) from (
            select aor_activity_score('situps', n + 100) - aor_activity_score('situps', n + 50)
                     as later,
                   aor_activity_score('situps', n + 50) - aor_activity_score('situps', n)
                     as before
            from generate_series(1000, 2500) n) g) <= 2, 'sit-ups rise smoothly';
end
$$;

-- =====================================================================================
-- The play by play of a duel: progress_log and duel_tracker()
-- =====================================================================================

truncate public.participants cascade;
select pg_temp.set_clock('2026-12-07 08:00');
select sign_up('ada@example.com', 'Ada', 1, 50, null, '123456', 'America/Chicago') is null;
select sign_up('maya@example.com', 'Maya', null, 100, 200, '123456', 'Europe/Rome') is null;
insert into public.duels (challenger_id, opponent_id, day, stake, status)
select a.id, b.id, '2026-12-19', 300, 'accepted' from public.participants a, public.participants b
where a.email = 'ada@example.com' and b.email = 'maya@example.com';
insert into public.duels (challenger_id, opponent_id, day, stake, status)
select b.id, a.id, '2026-12-17', 200, 'accepted' from public.participants a, public.participants b
where a.email = 'ada@example.com' and b.email = 'maya@example.com';
insert into public.duels (challenger_id, opponent_id, day, stake, status)
select a.id, b.id, '2026-12-21', 100, 'pending' from public.participants a, public.participants b
where a.email = 'ada@example.com' and b.email = 'maya@example.com';

-- Maya's December 19 starts at 17:00 Central on the 18th.
select pg_temp.set_clock('2026-12-18 18:00');
select log_progress(pg_temp.token_of('maya@example.com'), 'pushups', 60) is not null;
select pg_temp.set_clock('2026-12-19 08:00');
select log_progress(pg_temp.token_of('ada@example.com'), 'miles', 0.5) is not null;
select log_progress(pg_temp.token_of('ada@example.com'), 'pushups', 50) is not null;
select log_progress(pg_temp.token_of('ada@example.com'), 'pushups', -80) is not null;
select log_progress(pg_temp.token_of('ada@example.com'), 'pushups', -5) is not null;
select log_progress(pg_temp.token_of('ada@example.com'), 'pushups', 30) is not null;
select pg_temp.set_clock('2026-12-19 09:00');
select check_in(pg_temp.token_of('maya@example.com'), null) is not null;
select check_in(pg_temp.token_of('maya@example.com'), null) is not null;

do $$
declare
  v jsonb := duel_tracker();
  d jsonb;
begin
  assert jsonb_array_length(v->'duels') = 2, 'accepted duels only';
  d := v->'duels'->0;
  assert d->>'day' = '2026-12-19' and (d->>'stake')::int = 300, 'newest day first';
  assert (d->>'started')::boolean and not (d->>'over')::boolean, 'live';
  assert d->'sides'->0->>'name' = 'Ada' and d->'sides'->1->>'name' = 'Maya', 'challenger first';
  assert (d->'sides'->1->>'starts')::timestamptz = '2026-12-18 17:00 America/Chicago',
    'Maya starts on Italy time';
  assert (d->'sides'->1->>'work')::int = (d->'sides'->1->>'target')::int, 'I did it: target';
  assert (d->'sides'->0->>'work')::int = aor_day_score(0.5, 30, 0), 'Ada so far';
  assert d->'sides'->0->'done' = '{"miles": 0.5, "pushups": 30, "situps": 0}'::jsonb,
    'Ada''s totals of the day';
  assert d->'sides'->1->'done' = '{"miles": 0, "pushups": 100, "situps": 200}'::jsonb,
    'Maya''s totals of the day';

  -- Maya 60; Ada 0.5 mi, +50, -50 (only what there was), +30; Maya I did it: +40, +200.
  -- The -5 on nothing changed nothing, and the second I did it neither.
  assert (select array_agg(e->>'side' || ' ' || (e->>'activity') || ' '
                           || (e->>'amount')::numeric::text order by o)
          from jsonb_array_elements(d->'events') with ordinality as t (e, o))
    = array['1 pushups 60.0', '0 miles 0.5', '0 pushups 50.0', '0 pushups -50.0',
            '0 pushups 30.0', '1 pushups 40.0', '1 situps 200.0'], 'every change, in order';
  assert (select array_agg((e->>'work')::int order by o)
          from jsonb_array_elements(d->'events') with ordinality as t (e, o))
    = array[aor_day_score(0, 60, 0), aor_day_score(0.5, 0, 0), aor_day_score(0.5, 50, 0),
            aor_day_score(0.5, 0, 0), aor_day_score(0.5, 30, 0), aor_day_score(0, 100, 0),
            aor_day_score(0, 100, 200)], 'the points after each change';

  d := v->'duels'->1;
  assert d->'events' = 'null'::jsonb, 'no play by play before December 19';
  assert (d->>'over')::boolean and d->>'winner_id' is null, 'over, a tie at 0';
end
$$;

-- The duel target: from December 19 the more of the target day and the usual day before the
-- duel (the days with work logged; a day of zeros and the duel day itself do not count).
insert into public.progress (participant_id, day, miles, pushups, situps)
select p.id, x.day, x.miles, x.pushups, x.situps
from public.participants p,
     (values (date '2026-12-14', 4.0, 100, 0), (date '2026-12-15', 0, 0, 0),
             (date '2026-12-16', 2.0, 0, 60)) as x (day, miles, pushups, situps)
where p.email = 'ada@example.com';

do $$
declare
  ada  uuid := (select id from participants where email = 'ada@example.com');
  maya uuid := (select id from participants where email = 'maya@example.com');
  d    jsonb := (select x from jsonb_array_elements(duel_tracker()->'duels') x
                 where x->>'day' = '2026-12-19');
begin
  assert aor_day_score(3.0, 50, 30) > aor_target_day(ada, '2026-12-19'),
    'Ada usually does more than her target';
  assert aor_duel_target(ada, '2026-12-19') = aor_day_score(3.0, 50, 30),
    'her usual day: 3 miles, 50 push-ups and 30 sit-ups over two days of work';
  assert aor_duel_target(ada, '2026-12-17') = aor_target_day(ada, '2026-12-17'),
    'duels before December 19 keep the target day';
  assert aor_duel_target(maya, '2026-12-19') = aor_target_day(maya, '2026-12-19'),
    'no days of work before: the target day';
  assert (d->'sides'->0->>'target')::int = aor_duel_target(ada, '2026-12-19')
    and (select challenger_target from aor_duel_outcome((d->>'id')::uuid))
        = aor_duel_target(ada, '2026-12-19'), 'the tracker and the result use it';
  assert (get_me(pg_temp.token_of('ada@example.com'))->>'duel_target')::int
         = aor_duel_target(ada, '2026-12-19')
    and (get_me(pg_temp.token_of('ada@example.com'))->>'target_day')::int
         = aor_target_day(ada, '2026-12-19'), 'the check-in page has both';
end
$$;

-- From December 21 the usual day leaves out the athlete's own duel days (accepted duels only):
-- Ada's big day on her December 19 duel counts for a duel on the 20th, not on the 21st. A
-- cancelled duel on December 16 leaves that day in. Undone at the end, for the tests below.
do $$
declare
  ada  uuid := (select id from participants where email = 'ada@example.com');
  maya uuid := (select id from participants where email = 'maya@example.com');
  ali  uuid := (select id from participants where email = 'ali@example.com');
  usual integer := aor_day_score(3.0, 50, 30);
begin
  begin
    assert exists (select 1 from duels where day = '2026-12-19' and status = 'accepted'
                   and ada in (challenger_id, opponent_id)), 'Ada duels on December 19';
    delete from progress where participant_id = ada and day between '2026-12-17' and '2026-12-20';
    insert into progress (participant_id, day, miles, pushups, situps)
    values (ada, '2026-12-19', 10.0, 300, 300);
    insert into duels (challenger_id, opponent_id, day, stake, status)
    values (ada, coalesce(ali, maya), '2026-12-16', 100, 'cancelled');

    assert aor_duel_target(ada, '2026-12-20')
           = greatest(aor_target_day(ada, '2026-12-20'), aor_day_score(5.3, 133, 120)),
      'a duel on December 20 still counts the duel day: 16 mi, 400 and 360 over three days';
    assert aor_duel_target(ada, '2026-12-21')
           = greatest(aor_target_day(ada, '2026-12-21'), usual)
      and aor_duel_target(ada, '2026-12-21') < aor_duel_target(ada, '2026-12-20'),
      'from December 21 the duel day is left out, the day of a cancelled duel is not';
    assert aor_duel_target(maya, '2026-12-21') = aor_target_day(maya, '2026-12-21'),
      'Maya: no days of work outside a duel, the target day';
    raise exception 'undo';
  exception when raise_exception then
    assert sqlerrm = 'undo', sqlerrm;
  end;
  assert aor_duel_target(ada, '2026-12-19') = usual, 'undone';
end
$$;

-- From December 20 a duel runs in a shared window: from 6:00 AM for the one furthest west
-- to midnight for the one furthest east. Ada (Central) and Maya (Italy): 6:00 AM to 17:00
-- Central. Only what is logged in the window counts.
insert into public.duels (challenger_id, opponent_id, day, stake, status)
select a.id, b.id, '2026-12-20', 200, 'accepted' from public.participants a, public.participants b
where a.email = 'ada@example.com' and b.email = 'maya@example.com';

select pg_temp.set_clock('2026-12-20 05:30');
select log_progress(pg_temp.token_of('ada@example.com'), 'miles', 1) is not null;     -- early
select log_progress(pg_temp.token_of('maya@example.com'), 'pushups', 50) is not null; -- early
select pg_temp.set_clock('2026-12-20 07:00');
select log_progress(pg_temp.token_of('ada@example.com'), 'pushups', 20) is not null;
select log_progress(pg_temp.token_of('maya@example.com'), 'situps', 100) is not null;
select pg_temp.set_clock('2026-12-20 16:59');
select log_progress(pg_temp.token_of('ada@example.com'), 'miles', 1) is not null;

do $$
declare
  ada  uuid := (select id from participants where email = 'ada@example.com');
  maya uuid := (select id from participants where email = 'maya@example.com');
  dd   duels := (select d from duels d where d.day = '2026-12-20');
  o    record;
  t    jsonb;
  s    jsonb;
  w    record;
begin
  select * into w from aor_duel_window(ada, maya, '2026-12-20');
  assert w.starts = '2026-12-20 06:00 America/Chicago'::timestamptz
    and w.ends = '2026-12-20 17:00 America/Chicago'::timestamptz,
    '6:00 AM Central (Ada, further west) to midnight in Italy (Maya, further east)';
  assert not exists (select 1 from aor_duel_window(ada, maya, '2026-12-19')),
    'no window before December 20';
  assert (select ends from aor_duel_span(dd)) = w.ends, 'the duel ends with its window';

  select * into o from aor_duel_outcome(dd.id);
  assert not o.is_over and o.challenger_work = aor_day_score(1, 20, 0)
    and o.opponent_work = aor_day_score(0, 0, 100),
    'only the window counts: not Ada''s first mile, not Maya''s early push-ups';
  assert aor_work_on(ada, '2026-12-20') = aor_day_score(2, 20, 0),
    'the day''s score still has everything';

  t := (select x from jsonb_array_elements(duel_tracker()->'duels') x
        where x->>'day' = '2026-12-20');
  assert (t->'window'->>'starts')::timestamptz = w.starts
    and (t->'sides'->0->>'starts')::timestamptz = w.starts
    and (t->'sides'->1->>'ends')::timestamptz = w.ends, 'the tracker has the window';
  assert t->'sides'->0->'done' = '{"miles": 1.0, "pushups": 20, "situps": 0}'::jsonb
    and (t->'sides'->0->>'work')::int = aor_day_score(1, 20, 0), 'what counts so far';
  assert jsonb_array_length(t->'events') = 3
    and (t->'events'->2->>'work')::int = aor_day_score(1, 20, 0),
    'three changes in the window, with the duel work after each';

  s := pg_temp.duel_in(get_me(pg_temp.token_of('ada@example.com')), 'Maya', '2026-12-20');
  assert (s->>'ends')::timestamptz = w.ends
    and (s->'standing'->>'my_work')::int = aor_day_score(1, 20, 0)
    and (s->'standing'->>'my_target')::int = aor_duel_target(ada, '2026-12-20'),
    'the check-in page knows the window and where Ada stands';
  assert (pg_temp.in_roster(job_roster(), 'ada@example.com')->'today_duel'->>'starts')
         ::timestamptz = w.starts, 'and so does the morning email';
end
$$;

-- "What wins it": the plan of a duel that is on (aor_duel_plan_from, aor_duel_plan). The least
-- of each option that wins as things stand, with plain points. First from the numbers alone:
-- 3.0 mi, 200 push-ups and 200 sit-ups (537) over a target of 305, against 653 over 319.
do $$
declare
  p   jsonb := aor_duel_plan_from(3.0, 200, 200, 3.0, 200, 200, 305, 653, 319);
  o   jsonb;
  less numeric;
  a   jsonb;
begin
  assert (p->>'my_work')::int = 537 and not (p->>'ahead')::boolean
    and not (p->>'level')::boolean and (p->>'goal')::int = 625 and (p->>'need')::int = 88,
    '625 wins, 88 more points';
  assert 625::bigint * 319 > 653::bigint * 305 and not 624::bigint * 319 > 653::bigint * 305,
    '625 beats 653 / 319 over 305, 624 does not';
  assert (p->>'my_factor')::numeric = 1.76 and (p->>'their_factor')::numeric = 2.05, 'factors';
  assert p->'quickest' = '[{"miles": 1.7, "free": "miles", "work": 628},
                           {"pushups": 97, "free": "pushups", "work": 625},
                           {"situps": 263, "free": "situps", "work": 625}]'::jsonb,
    'one activity alone: 1.7 mi, 97 push-ups or 263 sit-ups';
  assert p->'mixed' = '[{"miles": 0.5, "pushups": 70, "free": "pushups", "work": 625},
                        {"miles": 1.0, "situps": 92, "free": "situps", "work": 625},
                        {"pushups": 61, "situps": 100, "free": "pushups", "work": 625},
                        {"miles": 1.0, "pushups": 19, "situps": 50, "free": "pushups",
                         "work": 625}]'::jsonb, 'four mixes';

  -- Each option wins, and one step less of its free activity does not.
  for o in select x from jsonb_array_elements(p->'quickest' || p->'mixed') x loop
    assert aor_day_score(3.0 + coalesce((o->>'miles')::numeric, 0),
                         200 + coalesce((o->>'pushups')::int, 0),
                         200 + coalesce((o->>'situps')::int, 0)) >= 625, o::text;
    less := case when o->>'free' = 'miles' then 0.1 else 1 end;
    assert aor_day_score(3.0 + coalesce((o->>'miles')::numeric, 0)
                           - case when o->>'free' = 'miles' then less else 0 end,
                         200 + coalesce((o->>'pushups')::int, 0)
                           - case when o->>'free' = 'pushups' then less else 0 end::int,
                         200 + coalesce((o->>'situps')::int, 0)
                           - case when o->>'free' = 'situps' then less else 0 end::int) < 625,
      'one less loses: ' || o::text;
  end loop;

  -- The other mixes, by the same search: 1.0 mi + 41, 79 + 50 sit-ups, 0.5 mi + 173 sit-ups,
  -- 0.5 mi + 51 push-ups + 50 sit-ups.
  assert aor_least_extra('pushups', 200, 625 - aor_day_score(4.0, 0, 200), 1000) = 41, '1 mi';
  assert aor_least_extra('pushups', 200, 625 - aor_day_score(3.0, 0, 250), 1000) = 79, '50 su';
  assert aor_least_extra('situps', 200, 625 - aor_day_score(3.5, 200, 0), 2000) = 173, '0.5';
  assert aor_least_extra('pushups', 200, 625 - aor_day_score(3.5, 0, 250), 1000) = 51, 'both';
  assert aor_least_extra('pushups', 200, 1, 1000) = 0, 'already there';
  assert aor_least_extra('pushups', 200, 5000, 1000) is null, 'out of reach';

  -- Ahead: what the other side needs to pass, and what more of each would add.
  a := aor_duel_plan_from(3.0, 200, 200, 3.0, 200, 200, 305, 300, 319);
  assert (a->>'ahead')::boolean and (a->>'their_need')::int = 262
    and (300 + 262)::bigint * 305 > 537::bigint * 319
    and not (300 + 261)::bigint * 305 > 537::bigint * 319, 'ahead: 262 more passes';
  assert (a->'per_extra'->>'miles')::int
           = aor_activity_score('miles', 4.0) - aor_activity_score('miles', 3.0)
    and (a->'per_extra'->>'pushups')::int
           = aor_activity_score('pushups', 250) - aor_activity_score('pushups', 200)
    and (a->'per_extra'->>'situps')::int
           = aor_activity_score('situps', 250) - aor_activity_score('situps', 200),
    'the points of one more mile, 50 push-ups, 50 sit-ups';
  assert a->'quickest' is null and a->'goal' is null, 'no options when ahead';

  -- Level: one more point wins.
  a := aor_duel_plan_from(3.0, 200, 200, 3.0, 200, 200, 300, 537, 300);
  assert (a->>'level')::boolean and not (a->>'ahead')::boolean and (a->>'need')::int = 1,
    'a tie so far: 1 more point';

  -- What a day cannot hold is left out: 29.5 miles logged leaves 0.5 more.
  a := aor_duel_plan_from(3.0, 200, 200, 29.5, 200, 200, 305, 653, 319);
  assert not exists (select 1 from jsonb_array_elements(a->'quickest' || a->'mixed') x
                     where (x->>'miles')::numeric > 0.5), 'no option past 30 miles';
  assert jsonb_array_length(a->'quickest') = 2, 'push-ups or sit-ups alone';
  assert aor_duel_plan_from(3.0, 200, 200, 3.0, 200, 200, 0, 653, 319) is null,
    'no plan without a target';
end
$$;

-- Then in the duel of December 20, at 16:59 Central: both see their plan, nobody else.
do $$
declare
  ada  uuid := (select id from participants where email = 'ada@example.com');
  maya uuid := (select id from participants where email = 'maya@example.com');
  dd   duels := (select d from duels d where d.day = '2026-12-20');
  o    record := (select x from aor_duel_outcome(dd.id) x);
  ada_ahead boolean := o.challenger_work::bigint * o.opponent_target
                       > o.opponent_work::bigint * o.challenger_target;
  lead_email text := case when ada_ahead then 'ada@example.com' else 'maya@example.com' end;
  back_email text := case when ada_ahead then 'maya@example.com' else 'ada@example.com' end;
  back uuid := case when ada_ahead then maya else ada end;
  pa   jsonb;
  pm   jsonb;
  lead jsonb;
  pb   jsonb;
  opt  jsonb;
  amount numeric;
begin
  pa := pg_temp.duel_in(pg_temp.me_h(pg_temp.token_of('ada@example.com')), 'Maya', '2026-12-20')
        ->'plan';
  pm := pg_temp.duel_in(pg_temp.me_h(pg_temp.token_of('maya@example.com')), 'Ada', '2026-12-20')
        ->'plan';
  assert (pa->>'my_work')::int = o.challenger_work and (pa->>'their_work')::int = o.opponent_work
    and (pa->>'my_target')::int = o.challenger_target
    and (pa->>'their_target')::int = o.opponent_target, 'Ada''s plan has the duel''s numbers';
  assert (pm->>'my_work')::int = o.opponent_work and (pm->>'their_work')::int = o.challenger_work,
    'and Maya''s, from her side';
  assert (pa->>'ahead')::boolean = ada_ahead and (pm->>'ahead')::boolean = not ada_ahead,
    'one leads, the other is behind';

  lead := case when ada_ahead then pa else pm end;
  pb := case when ada_ahead then pm else pa end;
  assert ((lead->>'their_work')::int + (lead->>'their_need')::int)::bigint
           * (lead->>'my_target')::int
         > (lead->>'my_work')::int::bigint * (lead->>'their_target')::int,
    'the leader knows what passes them';
  assert jsonb_array_length(pb->'quickest') > 0, 'the one behind has options';

  -- Logging the quickest push-ups puts the one behind ahead; one less does not.
  select x into opt from jsonb_array_elements(pb->'quickest') x where x->>'free' = 'pushups';
  amount := (opt->>'pushups')::numeric;
  begin
    perform log_progress(pg_temp.token_of(back_email), 'pushups', amount);
    o := (select x from aor_duel_outcome(dd.id) x);
    assert case when back = ada
             then o.challenger_work::bigint * o.opponent_target
                  > o.opponent_work::bigint * o.challenger_target
             else o.opponent_work::bigint * o.challenger_target
                  > o.challenger_work::bigint * o.opponent_target end,
      'the option wins as things stand';
    assert (pg_temp.duel_in(pg_temp.me_h(pg_temp.token_of(back_email)),
                            case when back = ada then 'Maya' else 'Ada' end,
                            '2026-12-20')->'plan'->>'ahead')::boolean,
      'and the plan turns round';
    raise exception 'undo';
  exception when raise_exception then
    assert sqlerrm = 'undo', sqlerrm;
  end;
  begin
    perform log_progress(pg_temp.token_of(back_email), 'pushups', amount - 1);
    o := (select x from aor_duel_outcome(dd.id) x);
    assert not case when back = ada
                 then o.challenger_work::bigint * o.opponent_target
                      > o.opponent_work::bigint * o.challenger_target
                 else o.opponent_work::bigint * o.challenger_target
                      > o.challenger_work::bigint * o.opponent_target end,
      'one push-up less does not';
    raise exception 'undo';
  exception when raise_exception then
    assert sqlerrm = 'undo', sqlerrm;
  end;

  assert aor_duel_plan(dd, gen_random_uuid()) is null, 'nobody else gets a plan';
  assert not has_function_privilege('anon', 'public.aor_duel_plan(duels, uuid)', 'execute')
    and not has_function_privilege('anon', 'public.aor_duel_plan_from(numeric, integer, '
      || 'integer, numeric, integer, integer, integer, integer, integer)', 'execute')
    and not has_function_privilege('anon',
      'public.aor_least_extra(text, numeric, integer, numeric)', 'execute'),
    'the plan is internal: only the state of the athlete with the token has it';
  perform pg_temp.expect_error('select get_me(''nope'')', 'unknown_token');

  -- Before the window opens there is no plan yet.
  begin
    perform pg_temp.set_clock('2026-12-20 05:59');
    assert aor_duel_plan(dd, ada) is null and aor_duel_plan(dd, maya) is null
      and pg_temp.duel_in(pg_temp.me_h(pg_temp.token_of('ada@example.com')), 'Maya', '2026-12-20')
            ->'plan' = 'null'::jsonb, 'not before 6:00 AM';
    raise exception 'undo';
  exception when raise_exception then
    assert sqlerrm = 'undo', sqlerrm;
  end;
  assert aor_duel_plan(dd, ada) is not null, 'undone';

  -- A duel that is not accepted has none.
  begin
    update duels set status = 'cancelled' where id = dd.id;
    dd := (select d from duels d where d.id = dd.id);
    assert aor_duel_plan(dd, ada) is null, 'only an accepted duel';
    raise exception 'undo';
  exception when raise_exception then
    assert sqlerrm = 'undo', sqlerrm;
  end;
end
$$;

-- At 17:00 Central the window closes for both: what Ada logs afterwards counts for her day,
-- not for the duel.
select pg_temp.set_clock('2026-12-20 17:30');
select log_progress(pg_temp.token_of('ada@example.com'), 'pushups', 30) is not null;

do $$
declare
  o record := (select x from aor_duel_outcome((select id from duels where day = '2026-12-20')) x);
begin
  assert o.is_over and o.challenger_work = aor_day_score(1, 20, 0), 'over at the window''s end';
  assert aor_duel_plan((select d from duels d where d.day = '2026-12-20'),
                       (select id from participants where email = 'ada@example.com')) is null
    and pg_temp.duel_in(pg_temp.me_h(pg_temp.token_of('maya@example.com')), 'Ada', '2026-12-20')
          ->'plan' = 'null'::jsonb, 'no plan once the duel is over';
  assert o.winner_id is not null and o.winner_id = case
    when aor_day_score(1, 20, 0)::bigint * o.opponent_target
         > aor_day_score(0, 0, 100)::bigint * o.challenger_target
    then (select id from participants where email = 'ada@example.com')
    else (select id from participants where email = 'maya@example.com') end,
    'the higher factor in the window wins';
end
$$;

-- Nobody outside reads the log directly.
do $$
begin
  assert not has_table_privilege('anon', 'public.progress_log', 'select'), 'log closed';
  assert has_function_privilege('anon', 'public.duel_tracker()', 'execute'), 'tracker open';
end
$$;

-- =====================================================================================
-- Records: the biggest daily performances, records()
-- =====================================================================================

truncate public.participants cascade;
select pg_temp.set_clock('2026-12-07 08:00');
select sign_up('ann@example.com', 'Ann', 1, 50, null, '123456', 'America/Chicago') is null;
select sign_up('ben@example.com', 'Ben', null, 100, 200, '123456', 'America/Los_Angeles') is null;
select sign_up('cy@example.com', 'Cy', 2, null, null, '123456', 'Europe/Rome') is null;

-- Ann: 5 miles and 100 push-ups on the 8th (458 of 174), her target on the 9th, and 20 miles
-- on December 6, before the challenge. Ben: 300 push-ups and 400 sit-ups on the 8th (468 of
-- 224), 600 sit-ups on the 10th. Cy: 5 miles on the 9th and on the 10th (334 of 168).
insert into public.progress (participant_id, day, miles, pushups, situps)
select p.id, x.day, x.miles, x.pushups, x.situps
from public.participants p
join (values ('ann@example.com', date '2026-12-06', 20.0, 0, 0),
             ('ann@example.com', date '2026-12-08', 5.0, 100, 0),
             ('ann@example.com', date '2026-12-09', 1.0, 50, 0),
             ('ben@example.com', date '2026-12-08', 0, 300, 400),
             ('ben@example.com', date '2026-12-10', 0, 0, 600),
             ('cy@example.com', date '2026-12-09', 5.0, 0, 0),
             ('cy@example.com', date '2026-12-10', 5.0, 0, 0))
  as x (email, day, miles, pushups, situps) on x.email = p.email;

-- Completed days, with the time each was logged. Ann's 3:30 AM does not count as a finish,
-- but it does count for her streak.
insert into public.checkins (participant_id, day, logged_at)
select p.id, x.day, x.at
from public.participants p
join (values ('ann@example.com', date '2026-12-08', timestamptz '2026-12-08 03:30 America/Chicago'),
             ('ann@example.com', date '2026-12-09', timestamptz '2026-12-09 07:15 America/Chicago'),
             ('ben@example.com', date '2026-12-08',
              timestamptz '2026-12-08 06:05 America/Los_Angeles'),
             ('ben@example.com', date '2026-12-10',
              timestamptz '2026-12-10 21:00 America/Los_Angeles'),
             ('cy@example.com', date '2026-12-09', timestamptz '2026-12-09 05:50 Europe/Rome'),
             ('cy@example.com', date '2026-12-10', timestamptz '2026-12-10 18:00 Europe/Rome'),
             ('cy@example.com', date '2026-12-11', timestamptz '2026-12-11 19:00 Europe/Rome'))
  as x (email, day, at) on x.email = p.email;

-- Two duels Cy wins: against Ann (1.99 to 1.00) and against Ben (1.99 to 1.02).
insert into public.duels (challenger_id, opponent_id, day, stake, status)
select a.id, b.id, x.day, 100, 'accepted'
from (values ('ann@example.com', 'cy@example.com', date '2026-12-09'),
             ('ben@example.com', 'cy@example.com', date '2026-12-10')) as x (c, o, day)
join public.participants a on a.email = x.c
join public.participants b on b.email = x.o;

select pg_temp.set_clock('2026-12-12 12:00');

do $$
declare
  v jsonb := records();
  r jsonb;
begin
  assert (select jsonb_agg(x->>'key') from jsonb_array_elements(v->'records') x)
    = '["biggest_day", "miles", "pushups", "situps", "best_factor", "earliest_finish",
        "longest_streak", "best_duel", "team_day", "team_finishers"]'::jsonb,
    'ten records, in order';
  assert not v ? 'team', 'the group records are records like the others';

  r := (select x from jsonb_array_elements(v->'records') x where x->>'key' = 'biggest_day');
  assert (select jsonb_agg(jsonb_build_array(t->>'name', (t->>'value')::int))
          from jsonb_array_elements(r->'top') t)
    = jsonb_build_array(jsonb_build_array('Ben', aor_day_score(0, 300, 400)),
                        jsonb_build_array('Ann', aor_day_score(5, 100, 0)),
                        jsonb_build_array('Cy', aor_day_score(5, 0, 0))),
    'biggest day: plain work points, best three, one entry each';
  assert r->'top'->0->>'day' = '2026-12-08' and (r->'top'->0->>'day_number')::int = 2
    and r->'top'->0->>'public_id' = pg_temp.pid_of('ben@example.com')::text, 'with its day';

  r := (select x from jsonb_array_elements(v->'records') x where x->>'key' = 'miles');
  assert r->'top'->0->>'name' = 'Ann' and (r->'top'->0->>'value')::numeric = 5
    and r->'top'->1->>'name' = 'Cy' and jsonb_array_length(r->'top') = 2,
    'a tie goes to whoever set it first; December 6 is not part of the challenge';

  r := (select x from jsonb_array_elements(v->'records') x where x->>'key' = 'pushups');
  assert r->'top'->0->>'name' = 'Ben' and (r->'top'->0->>'value')::int = 300
    and r->'top'->1->>'name' = 'Ann', 'most push-ups';
  r := (select x from jsonb_array_elements(v->'records') x where x->>'key' = 'situps');
  assert r->'top'->0->>'name' = 'Ben' and (r->'top'->0->>'value')::int = 600
    and r->'top'->0->>'day' = '2026-12-10' and jsonb_array_length(r->'top') = 1,
    'most sit-ups: Ben''s best day only';

  r := (select x from jsonb_array_elements(v->'records') x where x->>'key' = 'best_factor');
  assert r->'top'->0->>'name' = 'Ann'
    and (r->'top'->0->>'value')::numeric = round(aor_day_score(5, 100, 0) / 174.0, 2)
    and (r->'top'->0->'detail'->>'target')::int = 174, 'best day against her target';

  r := (select x from jsonb_array_elements(v->'records') x where x->>'key' = 'earliest_finish');
  assert (select jsonb_agg(t->>'name') from jsonb_array_elements(r->'top') t)
           = '["Cy", "Ben", "Ann"]'::jsonb
    and r->'top'->0->'detail'->>'time' = '5:50 AM'
    and r->'top'->0->'detail'->>'tz' = 'Europe/Rome'
    and r->'top'->2->'detail'->>'time' = '7:15 AM',
    'earliest finish on each one''s own clock, from 4:00 AM';

  r := (select x from jsonb_array_elements(v->'records') x where x->>'key' = 'longest_streak');
  assert (select jsonb_agg(jsonb_build_array(t->>'name', (t->>'value')::int))
          from jsonb_array_elements(r->'top') t) = '[["Cy", 3], ["Ann", 2], ["Ben", 1]]'::jsonb
    and r->'top'->0->'detail' = '{"from": "2026-12-09", "to": "2026-12-11"}'::jsonb,
    'longest streak';

  r := (select x from jsonb_array_elements(v->'records') x where x->>'key' = 'best_duel');
  assert jsonb_array_length(r->'top') = 2
    and (select jsonb_agg(jsonb_build_array(t->>'name', t->'detail'->>'other', t->>'day'))
         from jsonb_array_elements(r->'top') t)
        = '[["Cy", "Ben", "2026-12-10"], ["Cy", "Ann", "2026-12-09"]]'::jsonb,
    'the biggest duel: both sides together; every duel counts, the winner named first';
  assert (r->'top'->1->>'value')::numeric = 1.49
    and (r->'top'->1->'detail'->>'winner_factor')::numeric = 1.99
    and (r->'top'->1->'detail'->>'loser_factor')::numeric = 1.00,
    'the mean of the two factors';
  assert (r->'top'->0->>'value')::numeric = 1.50
    and (r->'top'->0->'detail'->>'loser_factor')::numeric = 1.02,
    'Cy against Ben came out higher: Ben did more than Ann';

  r := (select x from jsonb_array_elements(v->'records') x where x->>'key' = 'team_day');
  assert r->'top'->0->>'day' = '2026-12-08' and (r->'top'->0->>'day_number')::int = 2
    and (r->'top'->0->>'value')::int = aor_day_score(5, 100, 0) + aor_day_score(0, 300, 400)
    and r->'top'->0->'name' = 'null'::jsonb and jsonb_array_length(r->'top') = 3,
    'the biggest day together, by date';
  r := (select x from jsonb_array_elements(v->'records') x where x->>'key' = 'team_finishers');
  assert (select jsonb_agg(jsonb_build_array(t->>'day', (t->>'value')::int))
          from jsonb_array_elements(r->'top') t)
         = '[["2026-12-08", 2], ["2026-12-09", 2], ["2026-12-10", 2]]'::jsonb,
    'the most days completed on one date, the first on a tie';
  assert has_function_privilege('anon', 'public.records()', 'execute'), 'records are public';
end
$$;

update public.config set clock_offset = interval '0';
truncate public.participants cascade;
truncate public.daily_content;

-- =====================================================================================
-- The leaderboard's answer, kept for up to 30 seconds
-- =====================================================================================

select pg_temp.set_clock('2026-12-07 08:00');
select sign_up('kim@example.com', 'Kim', 2, null, null, '123456', 'America/Chicago') is null;
select pg_temp.set_clock('2026-12-10 12:00');

do $$
declare
  v_first jsonb;
  v jsonb;
begin
  v_first := leaderboard();
  assert (select version from board_cache) = (select last_value from aor_data_version),
    'the answer is kept with the version it was computed at';

  -- A marker in the kept answer shows when it is served again.
  update board_cache set body = body || '{"kept": true}';
  v := leaderboard();
  assert v->>'kept' = 'true', 'nothing changed: the kept answer is served';
  assert v - 'kept' = v_first, 'and it is the same answer';

  -- The fields that follow the clock alone are always fresh.
  update board_cache set body = body || '{"seconds_left": -1, "phase": "x", "day_number": 0}';
  v := leaderboard();
  assert v->>'kept' = 'true' and (v->>'seconds_left')::int = aor_seconds_left()
    and v->>'phase' = 'during' and (v->>'day_number')::int = 4,
    'phase, day and countdown are never kept';

  -- Any change to what it reads makes a fresh one, even later in the same transaction.
  perform log_progress(pg_temp.token_of('kim@example.com'), 'miles', 1.5);
  v := leaderboard();
  assert v->>'kept' is null, 'a log makes a fresh answer';
  assert (pg_temp.board_row(v, 'Kim')->'work_today'->>'miles')::numeric = 1.5,
    'with the log in it';

  -- An answer over 30 seconds old is not served.
  update board_cache set body = body || '{"kept": true}',
                         computed_at = aor_now() - interval '31 seconds';
  assert leaderboard()->>'kept' is null, 'too old: computed afresh';
  update board_cache set body = body || '{"kept": true}',
                         computed_at = aor_now() - interval '29 seconds';
  assert leaderboard()->>'kept' = 'true', 'under 30 seconds: served';

  -- A change to any table it reads moves the version on.
  update board_cache set body = body || '{"kept": true}';
  update participants set display_name = display_name
  where email = 'kim@example.com';
  assert leaderboard()->>'kept' is null, 'a changed athlete makes a fresh answer';

  assert not has_table_privilege('anon', 'public.board_cache', 'select'), 'cache closed';
  assert not has_function_privilege('anon', 'public.aor_leaderboard_build()', 'execute'),
    'the builder is internal';
  assert has_function_privilege('anon', 'public.leaderboard()', 'execute'), 'board open';
end
$$;

-- =====================================================================================
-- "To pass": how to move up the leaderboard as things stand (aor_pass, in the state)
-- =====================================================================================

truncate public.participants cascade;
delete from public.day_rules;
select pg_temp.set_clock('2026-12-07 08:00');
select sign_up('ann@example.com', 'Ann', null, 50, null, null, 'America/Chicago') is null;
select sign_up('ben@example.com', 'Ben', 2, null, null, null, 'America/Chicago') is null;
select sign_up('cal@example.com', 'Cal', null, null, 100, null, 'America/Chicago') is null;
select sign_up('dot@example.com', 'Dot', 1, null, null, null, 'America/Chicago') is null;
select sign_up('eve@example.com', 'Eve', 3, null, null, null, 'America/Chicago') is null;

-- December 8 to 11: Ann and Dot log every day (4 in a row), Ben twice, Cal three times.
-- Ann 4 x 74 = 296, Ben 2 x 228 = 456, Cal 3 x 136 = 408, Dot 4 x 100 = 400.
do $$
declare
  d integer;
begin
  for d in 8..11 loop
    perform pg_temp.set_clock(make_timestamp(2026, 12, d, 12, 0, 0));
    perform log_progress(pg_temp.token_of('ann@example.com'), 'pushups', 50);
    perform log_progress(pg_temp.token_of('dot@example.com'), 'miles', 1);
    if d <= 9 then
      perform log_progress(pg_temp.token_of('ben@example.com'), 'miles', 3);
    end if;
    if d <= 10 then
      perform log_progress(pg_temp.token_of('cal@example.com'), 'situps', 300);
    end if;
  end loop;
end
$$;

-- December 12, noon: Eve has 1 mile and 25 push-ups so far today (100 + 44 = 144).
select pg_temp.set_clock('2026-12-12 12:00');
select log_progress(pg_temp.token_of('eve@example.com'), 'miles', 1) is not null;
select log_progress(pg_temp.token_of('eve@example.com'), 'pushups', 25) is not null;

-- Every option in an athlete's pass, logged today, puts them strictly above the athlete it
-- names, and one step less does not. Returns how many options were checked.
create or replace function pg_temp.check_pass(p_email text) returns integer
language plpgsql as $$
declare
  v_token text := pg_temp.token_of(p_email);
  v_me    uuid := (select id from participants where email = p_email);
  v_pass  jsonb := pg_temp.me_h(pg_temp.token_of(p_email))->'pass';
  v_them  uuid;
  v_step  numeric;
  v_n     integer := 0;
  a       jsonb;
  k       text;
begin
  for a in select x from jsonb_array_elements(v_pass->'ahead') x loop
    v_them := (select id from participants where public_id::text = a->>'public_id');
    assert (a->>'score')::int = aor_score(v_them)
      and (a->>'need')::int = aor_score(v_them) - aor_score(v_me) + 1, a::text;
    foreach k in array array['miles', 'pushups', 'situps'] loop
      continue when a->>k is null;
      v_step := case when k = 'miles' then 0.1 else 1 end;
      begin
        perform log_progress(v_token, k, (a->>k)::numeric);
        assert aor_score(v_me) > aor_score(v_them), format('%s: %s %s passes', p_email, k, a);
        raise exception 'undo';
      exception when raise_exception then
        assert sqlerrm = 'undo', sqlerrm;
      end;
      if (a->>k)::numeric > v_step then
        begin
          perform log_progress(v_token, k, (a->>k)::numeric - v_step);
          assert aor_score(v_me) <= aor_score(v_them),
            format('%s: one step less of %s does not pass %s', p_email, k, a);
          raise exception 'undo';
        exception when raise_exception then
          assert sqlerrm = 'undo', sqlerrm;
        end;
      end if;
      v_n := v_n + 1;
    end loop;
  end loop;
  return v_n;
end
$$;

do $$
declare
  s    jsonb := pg_temp.me_h(pg_temp.token_of('ann@example.com'));
  p    jsonb := s->'pass';
  ben  jsonb := pg_temp.me_h(pg_temp.token_of('ben@example.com'))->'pass';
  eve  jsonb := pg_temp.me_h(pg_temp.token_of('eve@example.com'))->'pass';
  ben_id uuid := (select id from participants where email = 'ben@example.com');
  before integer;
begin
  assert (p->>'score')::int = 296 and (p->>'score')::int = (s->>'score')::int
    and (p->>'rank')::int = 4 and (p->>'rank')::int = (s->>'rank')::int,
    'Ann: 296 points, 4th, as her state says';
  assert p->'ahead'->0->>'name' = 'Dot' and (p->'ahead'->0->>'need')::int = 105
    and p->'ahead'->1->>'name' = 'Cal' and (p->'ahead'->1->>'need')::int = 113
    and jsonb_array_length(p->'ahead') = 2 and p->'lead' = 'null'::jsonb,
    'Ann: 105 to pass Dot, then 113 to pass Cal';
  -- 50 push-ups complete her day: 74 points and the 50-point bonus of 5 in a row.
  assert (p->'ahead'->0->>'pushups')::int = 50 and (p->'ahead'->0->>'miles')::numeric = 1.1,
    'Ann: 50 push-ups (her day and its streak bonus) or 1.1 miles pass Dot';

  -- Ben leads: by 48 over Cal, and what 50 push-ups would add is what they add.
  assert jsonb_array_length(ben->'ahead') = 0 and (ben->>'rank')::int = 1
    and ben->'lead'->>'name' = 'Cal' and (ben->'lead'->>'by')::int = 48,
    'Ben leads Cal by 48';
  assert (ben->'per_extra'->>'miles')::int = 100, '1 more mile adds 100';
  before := aor_score(ben_id);
  begin
    perform log_progress(pg_temp.token_of('ben@example.com'), 'pushups', 50);
    assert aor_score(ben_id) - before = (ben->'per_extra'->>'pushups')::int,
      '50 push-ups add what the pass says';
    raise exception 'undo';
  exception when raise_exception then
    assert sqlerrm = 'undo', sqlerrm;
  end;

  -- Eve, last: 153 to pass Ann.
  assert eve->'ahead'->0->>'name' = 'Ann' and (eve->'ahead'->0->>'need')::int = 153, 'Eve';

  assert pg_temp.check_pass('ann@example.com') = 6 and pg_temp.check_pass('dot@example.com') > 0
    and pg_temp.check_pass('cal@example.com') > 0 and pg_temp.check_pass('eve@example.com') > 0,
    'every option passes, one step less does not';
end
$$;

-- A theme day for December 12: push-ups score double, and 40 points for all three. The pass
-- counts both, as the leaderboard does.
insert into day_rules (day, label, completion_bonus, double_activity, all_three_bonus)
values ('2026-12-12', 'Push-ups score double. 40 points for all three.', 0, 'pushups', 40);

do $$
declare
  p   jsonb := pg_temp.me_h(pg_temp.token_of('ann@example.com'))->'pass';
  eve jsonb := pg_temp.me_h(pg_temp.token_of('eve@example.com'))->'pass';
begin
  assert (p->'ahead'->0->>'need')::int = 105 and (p->'ahead'->0->>'pushups')::int < 50
    and 2 * aor_activity_score('pushups', (p->'ahead'->0->>'pushups')::int) >= 105
    and 2 * aor_activity_score('pushups', (p->'ahead'->0->>'pushups')::int - 1) < 105,
    'push-ups count double: fewer pass Dot';
  -- Eve has 1 mile and 25 push-ups (now 100 + 88): 50 sit-ups bring 40 more.
  assert (eve->'ahead'->0->>'need')::int = 296 - 188 + 1
    and (eve->'ahead'->0->>'situps')::int
          < aor_least_extra('situps', 0, (eve->'ahead'->0->>'need')::int, 2000),
    'the all-three bonus counts: fewer sit-ups than without it';
  assert (pg_temp.me_h(pg_temp.token_of('ann@example.com'))->'pass'->'per_extra'->>'pushups')::int
           = 2 * aor_activity_score('pushups', 50) + 50, '50 push-ups: double, and her day';
  assert pg_temp.check_pass('ann@example.com') = 6 and pg_temp.check_pass('eve@example.com') > 0
    and pg_temp.check_pass('dot@example.com') > 0 and pg_temp.check_pass('cal@example.com') > 0,
    'every option passes on the theme day, one step less does not';
end
$$;

-- No pass before or after the challenge, nobody else sees one, and no way in without the
-- token.
do $$
begin
  begin
    perform pg_temp.set_clock('2026-12-06 12:00');
    assert pg_temp.me_h(pg_temp.token_of('ann@example.com'))->'pass' = 'null'::jsonb, 'not before';
    perform pg_temp.set_clock('2027-01-01 12:00');
    assert pg_temp.me_h(pg_temp.token_of('ann@example.com'))->'pass' = 'null'::jsonb, 'not after';
    raise exception 'undo';
  exception when raise_exception then
    assert sqlerrm = 'undo', sqlerrm;
  end;
  assert pg_temp.me_h(pg_temp.token_of('ann@example.com'))->'pass' <> 'null'::jsonb, 'undone';

  assert not exists (select 1 from jsonb_array_elements(leaderboard()->'athletes') a
                     where a ? 'pass'), 'the leaderboard has no pass';
  perform pg_temp.expect_error('select get_me(''nope'')', 'unknown_token');
  perform pg_temp.expect_error('select my_hints(''nope'')', 'unknown_token');
  assert get_me(pg_temp.token_of('ann@example.com'))->'pass' is null
    and has_function_privilege('anon', 'public.my_hints(text)', 'execute'),
    'the state itself has no pass: it comes from my_hints, open to anon with a token';
  assert not has_function_privilege('anon', 'public.aor_pass(uuid)', 'execute')
    and not has_function_privilege('anon', 'public.aor_pass_points(jsonb, integer, boolean, '
      || 'numeric, integer, integer, numeric, integer, integer)', 'execute')
    and not has_function_privilege('anon', 'public.aor_pass_least(text, jsonb, integer, '
      || 'boolean, numeric, integer, integer, numeric, integer, integer, integer, numeric)',
      'execute'), 'the pass is internal: only the state of the athlete with the token has it';
end
$$;

-- -------------------------------------------------------------------------------------
-- The memo (aor_memo_days, aor_memo_duels, filled by aor_freeze) never changes a result
-- -------------------------------------------------------------------------------------
-- Eight athletes in four zones, December 7 to 23, with duels on most days (those of the 23rd
-- still on at the start), heists, wagers and special days. At every step below, everything the
-- pages and the jobs read is compared with the same read without the memo (aor.memo 'off').

-- The reads without the memo.
create or replace function pg_temp.fresh_state(p_id uuid) returns jsonb
language sql set aor.memo = 'off' as $$ select public.aor_participant_state(p_id) $$;

create or replace function pg_temp.fresh_hints(p_token text) returns jsonb
language sql set aor.memo = 'off' as $$ select public.my_hints(p_token) $$;

create or replace function pg_temp.fresh_roster() returns jsonb
language sql set aor.memo = 'off' as $$ select public.job_roster() $$;

create or replace function pg_temp.fresh_tracker() returns jsonb
language sql set aor.memo = 'off' as $$ select public.duel_tracker() $$;

create or replace function pg_temp.fresh_records() returns jsonb
language sql set aor.memo = 'off' as $$ select public.records() $$;

-- One athlete's days and bonuses as aor_daily_parts, aor_daily, aor_bonus_on and
-- aor_bonus_parts give them, and their big moves and wager.
create or replace function pg_temp.memo_days(p_id uuid) returns jsonb
language sql as $$
  select jsonb_build_object(
    'parts', (select jsonb_agg(to_jsonb(a) order by a.day) from public.aor_daily_parts(p_id) a),
    'daily', (select jsonb_agg(to_jsonb(a) order by a.day) from public.aor_daily(p_id) a),
    'bonus', (select jsonb_agg(jsonb_build_array(g.day::date,
                                                 public.aor_bonus_on(p_id, g.day::date),
                                                 public.aor_bonus_parts(p_id, g.day::date))
                               order by g.day)
              from generate_series(timestamp '2026-12-06', timestamp '2027-01-01',
                                   interval '1 day') g (day)),
    'moves', (select jsonb_agg(to_jsonb(m) order by m.day, m.kind, m.points)
              from public.aor_move_points(p_id) m),
    'wager', (select jsonb_agg(to_jsonb(w)) from public.aor_wager_outcome(p_id) w),
    'base', public.aor_wager_base(p_id))
$$;

create or replace function pg_temp.fresh_days(p_id uuid) returns jsonb
language sql set aor.memo = 'off' as $$ select pg_temp.memo_days(p_id) $$;

-- Every duel's outcome.
create or replace function pg_temp.memo_outcomes() returns jsonb
language sql as $$
  select jsonb_object_agg(d.id::text, to_jsonb(o))
  from public.duels d left join lateral public.aor_duel_outcome(d.id) o on true
$$;

create or replace function pg_temp.fresh_outcomes() returns jsonb
language sql set aor.memo = 'off' as $$ select pg_temp.memo_outcomes() $$;

-- Compares the reads with and without the memo, after filling it (p_freeze), and returns how
-- many memo rows the reads could use (over on the current clock): every score, place, day,
-- bonus, big move, duel outcome, the leaderboard, the duel tracker and the records; with
-- p_full also every athlete's state and hints, and the roster (slower: those add nothing the
-- rest does not read, but they are what the pages get).
create or replace function pg_temp.memo_check(p_label text, p_freeze boolean default true,
                                              p_full boolean default false)
returns integer
language plpgsql as $$
declare
  r      record;
  v_used integer;
begin
  if p_freeze then
    perform public.aor_freeze();
  end if;

  create temp table if not exists memo_fresh_scores (id uuid, score integer);
  truncate memo_fresh_scores;
  insert into memo_fresh_scores select q.id, public.aor_score_fresh(q.id) from participants q;

  for r in select q.id, q.token, q.display_name, q.created_at = (select min(x.created_at)
                                                                 from participants x) as first
           from participants q order by q.created_at loop
    assert public.aor_score(r.id) = (select s.score from memo_fresh_scores s where s.id = r.id),
      format('%s: score of %s', p_label, r.display_name);
    assert not r.first or public.aor_rank(r.id) = public.aor_rank_fresh(r.id),
      format('%s: rank of %s, afresh', p_label, r.display_name);
    assert public.aor_rank(r.id) = 1 + (
         select count(*) from memo_fresh_scores s
         where s.score > (select x.score from memo_fresh_scores x where x.id = r.id)),
      format('%s: rank of %s', p_label, r.display_name);
    assert pg_temp.memo_days(r.id) = pg_temp.fresh_days(r.id),
      format('%s: days, bonuses and moves of %s', p_label, r.display_name);
    assert not p_full or public.aor_participant_state(r.id) = pg_temp.fresh_state(r.id),
      format('%s: state of %s', p_label, r.display_name);
    assert not p_full or public.my_hints(r.token) = pg_temp.fresh_hints(r.token),
      format('%s: hints of %s', p_label, r.display_name);
  end loop;

  assert public.aor_leaderboard_build() = public.aor_leaderboard_build_fresh(),
    format('%s: leaderboard', p_label);
  assert not p_full or public.job_roster() = pg_temp.fresh_roster(),
    format('%s: roster', p_label);
  assert public.duel_tracker() = pg_temp.fresh_tracker(), format('%s: duel tracker', p_label);
  assert public.records() = pg_temp.fresh_records(), format('%s: records', p_label);
  assert pg_temp.memo_outcomes() is not distinct from pg_temp.fresh_outcomes(),
    format('%s: duel outcomes', p_label);

  select (select count(*) from aor_memo_days m where m.ends <= aor_now())
       + (select count(*) from aor_memo_duels m where m.ends <= aor_now())
  into v_used;

  return v_used;
end
$$;

-- Athlete n of the scenario.
create or replace function pg_temp.memo_ath(p_n integer) returns uuid
language sql as $$
  select id from public.participants where email = 'memo' || p_n || '@example.com'
$$;

truncate public.participants cascade;
delete from public.day_rules;
update public.matchmaker_rounds set made_at = coalesce(made_at, now());
select pg_temp.set_clock('2026-12-23 19:00');

insert into public.day_rules (day, label, completion_bonus, double_activity, all_three_bonus)
values ('2026-12-10', 'Tough day.', 50, null, 0),
       ('2026-12-14', 'Push-ups score double.', 0, 'pushups', 0),
       ('2026-12-18', 'All three.', 0, null, 100),
       ('2026-12-22', 'Tough day.', 75, null, 0),
       ('2026-12-23', 'Miles score double.', 0, 'miles', 40);

insert into public.participants (email, display_name, created_at, first_day)
select 'memo' || n || '@example.com', 'Memo ' || n,
       timestamptz '2026-12-05 12:00-06' + n * interval '1 minute',
       case when n = 8 then date '2026-12-08' else date '2026-12-07' end
from generate_series(1, 8) n;

-- Zones: 2 Eastern, 3 Pacific, 4 Italy, 5 Central until Eastern from December 15.
insert into public.timezones (participant_id, effective_date, tz)
values (pg_temp.memo_ath(2), '-infinity', 'America/New_York'),
       (pg_temp.memo_ath(3), '-infinity', 'America/Los_Angeles'),
       (pg_temp.memo_ath(4), '-infinity', 'Europe/Rome'),
       (pg_temp.memo_ath(5), '2026-12-15', 'America/New_York');

insert into public.commitments (participant_id, effective_date, miles, pushups, situps)
select pg_temp.memo_ath(n), '2026-12-07',
       case when n % 3 <> 0 then (1 + n % 3)::numeric end,
       case when n % 2 = 0 then 40 + 10 * (n % 3) end,
       case when n % 3 <> 1 or n = 1 then 60 + 20 * (n % 4) end
from generate_series(1, 8) n;

insert into public.commitments (participant_id, effective_date, miles, pushups, situps)
values (pg_temp.memo_ath(6), '2026-12-16', 3, 60, 100);

-- Work on every day but a few (n + day divisible by 7), less of it today; check-ins on the
-- days that reach every target, in the evening.
insert into public.progress (participant_id, day, miles, pushups, situps)
select pg_temp.memo_ath(n), d::date,
       round(((n * 7 + extract(day from d)::integer * 3) % 25) / 5.0 + 0.5, 1)
         / case when d::date = '2026-12-23' then 2 else 1 end,
       ((n * 31 + extract(day from d)::integer * 17) % 150 + 20)
         / case when d::date = '2026-12-23' then 2 else 1 end,
       ((n * 43 + extract(day from d)::integer * 29) % 250 + 40)
         / case when d::date = '2026-12-23' then 2 else 1 end
from generate_series(1, 8) n
cross join generate_series(timestamp '2026-12-07', timestamp '2026-12-23', interval '1 day') d
where (n + extract(day from d)::integer) % 7 <> 0 and not (n = 8 and d::date = '2026-12-07');

insert into public.checkins (participant_id, day, logged_at, photo_path)
select g.participant_id, g.day,
       (g.day + time '20:00')::timestamp at time zone public.aor_zone(g.participant_id, g.day),
       case when extract(day from g.day)::integer % 2 = 0
            then g.day::text || '/' || gen_random_uuid() || '.jpg' end
from public.progress g
cross join lateral (
  select m.miles, m.pushups, m.situps from public.commitments m
  where m.participant_id = g.participant_id and m.effective_date <= g.day
  order by m.effective_date desc limit 1) c
where g.day < '2026-12-23'
  and (c.miles is null or g.miles >= c.miles) and (c.pushups is null or g.pushups >= c.pushups)
  and (c.situps is null or g.situps >= c.situps);

-- The log of each day from December 18: each total in three steps, 7:00, 11:00 and 15:00 on
-- the athlete's clock (only those before now).
insert into public.progress_log (participant_id, day, at, activity, amount, total)
select g.participant_id, g.day, x.at, v.activity, v.total * s.share, v.total * s.upto
from public.progress g
cross join lateral (values ('miles', g.miles), ('pushups', g.pushups::numeric),
                           ('situps', g.situps::numeric)) v (activity, total)
cross join (values (1, 0.25, 0.25), (2, 0.25, 0.5), (3, 0.5, 1.0)) s (k, share, upto)
cross join lateral (
  select (g.day + time '03:00' + s.k * interval '4 hours')::timestamp
           at time zone public.aor_zone(g.participant_id, g.day) as at) x
where g.day >= '2026-12-18' and x.at < public.aor_now();

-- Duels: athlete challenges on the 15th, 17th, 20th and 22nd; the Matchmaker's four pairs
-- on the 19th, 21st and 23rd (still on); and some that were never accepted.
insert into public.duels (challenger_id, opponent_id, day, stake, status, source,
                          challenger_yes_at, opponent_yes_at, created_at, responded_at)
select pg_temp.memo_ath(x.c), pg_temp.memo_ath(x.o), x.day, x.stake, x.status, x.source,
       case when x.source = 'matchmaker' then timestamptz '2026-12-01' end,
       case when x.source = 'matchmaker' then timestamptz '2026-12-01' end,
       (x.day - 3)::timestamp at time zone 'America/Chicago',
       (x.day - 2)::timestamp at time zone 'America/Chicago'
from (values
  (date '2026-12-15', 1, 2, 100, 'accepted', 'athlete'),
  (date '2026-12-17', 3, 4, 200, 'accepted', 'athlete'),
  (date '2026-12-19', 1, 2, 300, 'accepted', 'matchmaker'),
  (date '2026-12-19', 3, 4, 300, 'accepted', 'matchmaker'),
  (date '2026-12-19', 5, 6, 300, 'accepted', 'matchmaker'),
  (date '2026-12-19', 7, 8, 300, 'accepted', 'matchmaker'),
  (date '2026-12-20', 1, 5, 200, 'accepted', 'athlete'),
  (date '2026-12-21', 1, 3, 300, 'accepted', 'matchmaker'),
  (date '2026-12-21', 2, 4, 300, 'accepted', 'matchmaker'),
  (date '2026-12-21', 5, 7, 300, 'accepted', 'matchmaker'),
  (date '2026-12-21', 6, 8, 300, 'accepted', 'matchmaker'),
  (date '2026-12-22', 2, 6, 100, 'accepted', 'athlete'),
  (date '2026-12-23', 1, 4, 300, 'accepted', 'matchmaker'),
  (date '2026-12-23', 2, 3, 300, 'accepted', 'matchmaker'),
  (date '2026-12-23', 5, 8, 300, 'accepted', 'matchmaker'),
  (date '2026-12-23', 6, 7, 300, 'accepted', 'matchmaker'),
  (date '2026-12-16', 5, 6, 100, 'declined', 'athlete'),
  (date '2026-12-26', 7, 1, 100, 'pending', 'athlete')) x (day, c, o, stake, status, source);

insert into public.heists (thief_id, victim_id, day, amount, created_at)
select pg_temp.memo_ath(x.t), pg_temp.memo_ath(x.v), x.day, x.amount,
       (x.day + time '21:00')::timestamp at time zone 'America/Chicago'
from (values (1, 2, date '2026-12-10', 150), (3, 4, date '2026-12-14', 220),
             (5, 6, date '2026-12-18', 260), (7, 1, date '2026-12-21', 300))
     x (t, v, day, amount);

insert into public.wagers (participant_id, times, goal_miles, goal_pushups, goal_situps)
select c.participant_id, 2, 2 * c.miles, 2 * c.pushups, 2 * c.situps
from public.commitments c
where c.effective_date = '2026-12-07'
  and c.participant_id in (pg_temp.memo_ath(1), pg_temp.memo_ath(2), pg_temp.memo_ath(4),
                           pg_temp.memo_ath(6));

-- Every table the memo is worked out from has the triggers that empty it, the memo is out of
-- reach of the public key, and so are the functions that fill it.
do $$
begin
  assert (select count(*) from pg_trigger t join pg_class c on c.oid = t.tgrelid
          where t.tgname = 'aor_memo_forget'
            and c.relname in ('progress', 'progress_log', 'checkins', 'commitments',
                              'timezones', 'duels', 'participants')) = 7, 'row triggers';
  assert (select count(*) from pg_trigger t join pg_class c on c.oid = t.tgrelid
          where t.tgname = 'aor_memo_forget_all') = 9, 'statement triggers';
  assert not has_table_privilege('anon', 'public.aor_memo_days', 'select')
     and not has_table_privilege('anon', 'public.aor_memo_duels', 'insert')
     and not has_function_privilege('anon', 'public.aor_freeze()', 'execute')
     and not has_function_privilege('anon', 'public.aor_score_fresh(uuid)', 'execute'),
    'the memo is internal';
end
$$;

-- December 23, 7:00 PM Central: days and duels that are over go into the memo. Athlete 4
-- (Italy) is already past midnight, and so is their duel of the 23rd (it ended at midnight in
-- Italy, 5:00 PM Central); the other three duels of the day are still on.
do $$
declare
  v_added integer;
begin
  assert (select count(*) from aor_memo_days) = 0, 'nothing yet';
  v_added := public.aor_freeze();
  assert (select count(*) from aor_memo_duels) = 13, '12 duels before the 23rd, 1 on it';
  assert (select count(*) from aor_memo_days) = 8 * 16 + 1, 'December 7 to 22, and 23 in Italy';
  assert v_added = 8 * 16 + 1 + 13, 'what was added';
  assert not (select present from aor_memo_days
              where participant_id = pg_temp.memo_ath(8) and day = '2026-12-07'),
    'athlete 8 started on the 8th: nothing on the 7th';
  assert public.aor_freeze() = 0, 'nothing more to add';
  assert pg_temp.memo_check('December 23, evening', true, true) = 8 * 16 + 1 + 13,
    'all of it is read';
end
$$;

-- The clock goes back to December 20, noon, with the memo of the 23rd kept (its trigger on the
-- config set aside): the rows of days and duels that are not over on that clock are not read.
alter table public.config disable trigger aor_memo_forget_all;
select pg_temp.set_clock('2026-12-20 12:00');
do $$
begin
  assert (select count(*) from aor_memo_days where ends > aor_now()) > 0
     and (select count(*) from aor_memo_duels where ends > aor_now()) > 0, 'rows from later';
  assert pg_temp.memo_check('December 20 with the memo of the 23rd', false, true) > 0, 'read';
  assert pg_temp.memo_check('December 20, filled again') > 0, 'read';
  assert exists (select 1 from aor_duel_outcome(
                   (select id from duels where day = '2026-12-21' limit 1)) o
                 where not o.is_over), 'a duel of the 21st is not over on the 20th';
end
$$;
alter table public.config enable trigger aor_memo_forget_all;

-- Any change to the config empties the memo.
select pg_temp.set_clock('2026-12-23 19:00');
do $$
begin
  assert (select count(*) from aor_memo_days) + (select count(*) from aor_memo_duels) = 0,
    'emptied by the clock';
  assert pg_temp.memo_check('December 23, again') = 8 * 16 + 1 + 13, 'filled again';
end
$$;

-- A make-up entry on a past day (December 12 of athlete 3, a day they missed, and a check-in
-- for it): their rows from that day on go, and nobody else's.
do $$
declare
  v_3     uuid := pg_temp.memo_ath(3);
  v_other integer := (select count(*) from aor_memo_days where participant_id <> v_3);
begin
  assert not exists (select 1 from checkins where participant_id = v_3 and day = '2026-12-11');
  insert into progress (participant_id, day, miles, pushups, situps)
  values (v_3, '2026-12-11', 5, 0, 300)
  on conflict (participant_id, day) do update set miles = 5, situps = 300;
  insert into checkins (participant_id, day, logged_at)
  values (v_3, '2026-12-11', aor_now());

  assert not exists (select 1 from aor_memo_days where participant_id = v_3
                     and day >= '2026-12-11'), 'from the 11th on';
  assert (select count(*) from aor_memo_days where participant_id = v_3) = 4, '7 to 10 stay';
  assert (select count(*) from aor_memo_days where participant_id <> v_3) = v_other, 'others';
  assert not exists (select 1 from aor_memo_duels where v_3 in (challenger_id, opponent_id)),
    'their duels (all after the 11th)';
  perform pg_temp.memo_check('after a make-up entry, before filling', false, true);
  perform pg_temp.memo_check('after a make-up entry');
  assert (select count(*) from aor_memo_days where participant_id = v_3) = 16, 'filled again';
end
$$;

-- A duel of the 23rd ends: not in the memo before its end, nor in the 5 minutes after it;
-- then it is.
do $$
declare
  v_duel duels := (select d from duels d where d.day = '2026-12-23' and d.status = 'accepted'
                   order by (select w.ends from aor_duel_span(d) w) limit 1);
  v_ends timestamptz := (select w.ends from aor_duel_span(v_duel) w);
begin
  perform pg_temp.set_clock((v_ends - interval '1 minute') at time zone 'America/Chicago');
  perform pg_temp.memo_check('a minute before a duel ends');
  assert not exists (select 1 from aor_memo_duels where duel_id = v_duel.id), 'not yet';
  perform pg_temp.set_clock((v_ends + interval '2 minutes') at time zone 'America/Chicago');
  perform pg_temp.memo_check('two minutes after');
  assert not exists (select 1 from aor_memo_duels where duel_id = v_duel.id), 'not yet either';
  perform pg_temp.set_clock((v_ends + interval '10 minutes') at time zone 'America/Chicago');
  perform pg_temp.memo_check('ten minutes after');
  assert exists (select 1 from aor_memo_duels where duel_id = v_duel.id), 'now it is';
end
$$;

-- December 24, 9:00 AM: every duel of the 23rd is over and in the memo.
select pg_temp.set_clock('2026-12-24 09:00');
do $$
begin
  perform pg_temp.memo_check('December 24, morning');
  assert (select count(*) from aor_memo_duels) = 16, 'all 16 duels';
  assert (select count(*) from aor_memo_days) = 8 * 17, 'December 7 to 23';
end
$$;

-- A heist moves points; the memo does not hold them.
insert into public.heists (thief_id, victim_id, day, amount, created_at)
values (pg_temp.memo_ath(2), pg_temp.memo_ath(5), '2026-12-24', 333, now());
do $$ begin perform pg_temp.memo_check('after a heist', false); end $$;

-- Every other change that the memo depends on empties what it touches.
do $$
declare
  v_1 uuid := pg_temp.memo_ath(1);
  v_2 uuid := pg_temp.memo_ath(2);
  v_5 uuid := pg_temp.memo_ath(5);
  v_6 uuid := pg_temp.memo_ath(6);
  v_8 uuid := pg_temp.memo_ath(8);
begin
  -- A commitment changes the targets of the athlete's duels.
  insert into commitments (participant_id, effective_date, miles, pushups, situps)
  values (v_2, '2026-12-18', 4, 80, null);
  assert not exists (select 1 from aor_memo_duels where v_2 in (challenger_id, opponent_id));
  assert (select count(*) from aor_memo_duels) = 16 - 5, 'only theirs';
  perform pg_temp.memo_check('after a new commitment');

  -- A zone changes when the athlete's days and duels end.
  insert into timezones (participant_id, effective_date, tz)
  values (v_6, '2026-12-21', 'America/Denver');
  assert not exists (select 1 from aor_memo_days where participant_id = v_6);
  assert not exists (select 1 from aor_memo_duels where v_6 in (challenger_id, opponent_id));
  perform pg_temp.memo_check('after a zone change');

  -- A special day changes everyone's days.
  update day_rules set completion_bonus = 90 where day = '2026-12-10';
  assert not exists (select 1 from aor_memo_days), 'all days';
  perform pg_temp.memo_check('after a special day changed');

  -- A past duel undone: it, and the later duels of both sides (their targets), go.
  update duels set status = 'cancelled'
  where day = '2026-12-19' and challenger_id = v_1 and opponent_id = v_2;
  assert not exists (select 1 from aor_memo_duels
                     where (v_1 in (challenger_id, opponent_id)
                            or v_2 in (challenger_id, opponent_id))
                       and day >= '2026-12-19');
  assert exists (select 1 from aor_memo_duels where day = '2026-12-15'), 'the 15th stays';
  perform pg_temp.memo_check('after a past duel was cancelled');

  -- A step of the log of a duel day.
  delete from progress_log where participant_id = v_5 and day = '2026-12-21'
    and activity = 'situps' and at = (select max(at) from progress_log
                                      where participant_id = v_5 and day = '2026-12-21');
  assert not exists (select 1 from aor_memo_duels where v_5 in (challenger_id, opponent_id)
                     and day >= '2026-12-21');
  assert exists (select 1 from aor_memo_duels where v_5 in (challenger_id, opponent_id)
                 and day < '2026-12-21'), 'earlier duels stay';
  perform pg_temp.memo_check('after a change to a duel day''s log');

  -- An athlete leaves.
  delete from participants where id = v_8;
  assert not exists (select 1 from aor_memo_days where participant_id = v_8);
  assert not exists (select 1 from aor_memo_duels where v_8 in (challenger_id, opponent_id));
  perform pg_temp.memo_check('after an athlete left');
end
$$;

-- January 1: the wagers are settled. Athlete 1 reached the goals on December 31, with a
-- photo; the other wagers were lost.
insert into public.progress (participant_id, day, miles, pushups, situps)
select w.participant_id, '2026-12-31', coalesce(w.goal_miles, 0), coalesce(w.goal_pushups, 0),
       coalesce(w.goal_situps, 0)
from public.wagers w where w.participant_id = pg_temp.memo_ath(1);
insert into public.checkins (participant_id, day, logged_at, photo_path)
values (pg_temp.memo_ath(1), '2026-12-31', now(),
        '2026-12-31/' || gen_random_uuid() || '.jpg');
select pg_temp.set_clock('2027-01-01 12:00');
do $$
begin
  assert pg_temp.memo_check('January 1', true, true) > 0;
  assert exists (select 1 from aor_move_points(pg_temp.memo_ath(1)) where kind = 'wager'
                 and points > 0), 'a wager won';
  assert exists (select 1 from aor_move_points(pg_temp.memo_ath(2)) where kind = 'wager'
                 and points < 0), 'a wager lost';
  assert (select count(*) from aor_memo_days) = 7 * 25, 'every day of everyone left';
end
$$;

-- Nothing is added outside read committed, or with the memo off; adding twice adds nothing.
truncate public.aor_memo_days, public.aor_memo_duels;
begin isolation level repeatable read;
do $$ begin assert public.aor_freeze() = 0, 'not under repeatable read'; end $$;
commit;
do $$
begin
  perform set_config('aor.memo', 'off', true);
  assert public.aor_freeze() = 0, 'not with the memo off';
  perform set_config('aor.memo', 'on', true);
  assert public.aor_freeze() > 0 and public.aor_freeze() = 0, 'once';
end
$$;

-- The leaderboard, the state and the roster fill it as they are read.
truncate public.aor_memo_days, public.aor_memo_duels;
delete from public.board_cache;
do $$
begin
  perform leaderboard();
  assert (select count(*) from aor_memo_days) = 7 * 25, 'by the leaderboard';
end
$$;
truncate public.aor_memo_days, public.aor_memo_duels;
do $$
begin
  perform get_me(pg_temp.token_of('memo1@example.com'));
  assert (select count(*) from aor_memo_duels) > 0, 'by get_me';
end
$$;
truncate public.aor_memo_days, public.aor_memo_duels;
do $$
begin
  perform job_roster();
  assert (select count(*) from aor_memo_duels) > 0, 'by job_roster';
end
$$;

truncate public.participants cascade;
do $$
begin
  assert (select count(*) from aor_memo_days) + (select count(*) from aor_memo_duels) = 0,
    'emptied with the athletes';
end
$$;

delete from public.day_rules;

update public.config set clock_offset = interval '0';
truncate public.participants cascade;

\echo 'All schema rule checks passed.'
