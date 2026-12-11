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
      = '[{"day_number": 1, "score": 407, "bonus": 0}]'::jsonb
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
    = '[{"day_number": 1, "score": 407, "bonus": 0},
        {"day_number": 2, "score": 290, "bonus": 0}]'::jsonb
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
          = '{"day_number": 5, "score": 218, "bonus": 50}'::jsonb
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
    = '[{"day_number": 6, "score": 235, "bonus": 50},
        {"day_number": 10, "score": 254, "bonus": 75}]'::jsonb,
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

update public.config set clock_offset = interval '0';
truncate public.participants cascade;
truncate public.daily_content;

\echo 'All schema rule checks passed.'
