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

truncate public.participants cascade;
truncate public.daily_content;

-- -------------------------------------------------------------------------------------
-- The public key cannot touch tables or internal functions
-- -------------------------------------------------------------------------------------
set role anon;
select pg_temp.expect_error('select * from public.participants',
                            'permission denied for table participants');
select pg_temp.expect_error('select * from public.checkins',
                            'permission denied for table checkins');
select pg_temp.expect_error('select public.aor_sweep()',
                            'permission denied for function aor_sweep');
select pg_temp.expect_error('select public.job_roster()',
                            'permission denied for function job_roster');
select pg_temp.expect_error('select public.aor_participant_state(gen_random_uuid())',
                            'permission denied for function aor_participant_state');
select pg_temp.expect_error('select * from public.login_attempts',
                            'permission denied for table login_attempts');
select pg_temp.expect_error($q$select public.aor_pin_hash(gen_random_uuid(), '123456')$q$,
                            'permission denied for function aor_pin_hash');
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
-- Monday December 7 (day 1): late sign-up still allowed, everyone must log today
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
  assert (l->>'remaining')::int = 4 and (l->>'total')::int = 4, 'four standing on day 1';
  assert (l->>'signup_open')::boolean, 'sign-up open all of day 1';
  assert l->'curve' = '[{"day_number": 0, "remaining": 4}]'::jsonb, 'curve starts at 4';
  assert jsonb_array_length(l->'photos') = 1, 'one photo';
  assert (l->'standing'->0->>'logged_today')::boolean, 'logged athletes listed first';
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
  assert s->>'status' = 'active', 'Cy is still in until midnight';
end
$$;

-- -------------------------------------------------------------------------------------
-- Tuesday December 8, 00:00:05: Cy never logged day 1 and is out; sign-up is still open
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
  assert s->>'status' = 'eliminated' and s->>'eliminated_on' = '2026-12-07', 'Cy out on day 1';
  assert (s->>'eliminated_day')::int = 1, 'fell on day 1';
  perform pg_temp.expect_error(format('select check_in(%L)', tc), 'eliminated');
  perform pg_temp.expect_error(
    format('select change_commitment(%L, 2, null, null)', tc), 'eliminated');

  s := get_me(ta);
  assert (s->>'day_number')::int = 2, 'day 2';
  assert s->'commitment'->>'miles' is null and (s->'commitment'->>'pushups')::int = 200,
    'the change made yesterday applies today';
  assert s->'next_commitment' = 'null'::jsonb, 'no pending change left';
  assert (s->>'checked_in_today')::boolean = false, 'day 2 not logged yet';

  l := leaderboard();
  assert (l->>'remaining')::int = 3 and jsonb_array_length(l->'out') = 1, 'three left, one out';
  assert (l->'out'->0->>'day_number')::int = 1, 'out list shows the day';
  assert l->'curve' = '[{"day_number": 0, "remaining": 4}, {"day_number": 1, "remaining": 3}]',
    'curve after day 1';
  assert (l->>'signup_open')::boolean, 'sign-up is open until the end of December 8';

  r := job_roster();
  assert jsonb_array_length(r->'participants') = 4, 'roster has everyone';
  assert (r->>'remaining')::int = 3, 'roster remaining';
  assert (select count(*) from jsonb_array_elements(r->'participants') p
          where (p->>'eliminated_day')::int = 1) = 1, 'roster flags who fell yesterday';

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
    (select id from participants where token = tc), 'eliminated'), 'mailer can log an email';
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

  -- Only Ada and Bob log day 2.
  perform check_in(ta);
  perform check_in((select token from participants where email = 'bob@example.com'));

  -- Someone who joins on December 8 at the new minimums owes December 8 onwards, not
  -- December 7.
  s := sign_up('late@example.com', 'Late', 1, 20, 50);
  assert (s->>'first_day_number')::int = 2 and s->>'status' = 'active', 'late joiner starts day 2';
  assert (get_me(ta)->>'first_day_number')::int = 1, 'early joiners start day 1';
end
$$;

-- -------------------------------------------------------------------------------------
-- Several days pass with nobody opening the site: the first missed day is the one kept
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-12 09:00');

do $$
declare
  l jsonb := leaderboard();
begin
  assert (l->>'remaining')::int = 0, 'everyone missed a day';
  assert (l->>'signup_open')::boolean = false, 'sign-up closed after December 8';
  perform pg_temp.expect_error(
    $q$select sign_up('later@example.com', 'Later', 2, null, null)$q$, 'signup_closed');
  assert (select eliminated_on from participants where email = 'late@example.com')
    = date '2026-12-08', 'the late joiner fell on the first day owed, not on December 7';
  assert (select eliminated_on from participants where email = 'dee@example.com')
    = date '2026-12-08', 'Dee fell on day 2, the first day missed';
  assert (select eliminated_on from participants where email = 'ada@example.com')
    = date '2026-12-09', 'Ada fell on day 3';
  assert (select eliminated_on from participants where email = 'cy@example.com')
    = date '2026-12-07', 'Cy keeps the original day';
  assert (l->'curve'->5->>'remaining')::int = 0 and (l->'curve'->2->>'remaining')::int = 2,
    'curve follows the eliminations';
end
$$;

-- -------------------------------------------------------------------------------------
-- A finisher: Eve logs all 25 days
-- -------------------------------------------------------------------------------------
select pg_temp.set_clock('2026-12-06 12:00');
select sign_up('eve@example.com', 'Eve', 2, null, null) \gset

do $$
declare
  te text := (select token from participants where email = 'eve@example.com');
  d  date;
  s  jsonb;
begin
  for d in select generate_series(date '2026-12-07', date '2026-12-31', interval '1 day')::date
  loop
    perform pg_temp.set_clock(d + time '21:00');
    s := check_in(te);
  end loop;

  assert (s->>'streak')::int = 25 and s->>'status' = 'active', '25 days logged';
  perform pg_temp.expect_error(
    format('select change_commitment(%L, 3, null, null)', te), 'challenge_over');

  perform pg_temp.set_clock('2027-01-01 08:00');
  s := get_me(te);
  assert s->>'phase' = 'after' and s->>'status' = 'finisher', 'Eve finished';
  perform pg_temp.expect_error(format('select check_in(%L)', te), 'challenge_over');
  assert (leaderboard()->>'remaining')::int = 1, 'one finisher';
  assert jsonb_array_length(leaderboard()->'curve') = 26, 'curve has day 0 to day 25';
end
$$;

update public.config set clock_offset = interval '0';
truncate public.participants cascade;

\echo 'All schema rule checks passed.'
