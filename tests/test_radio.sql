-- Rules test for supabase/radio.sql. Run against a scratch database only, after schema.sql
-- and radio.sql: it wipes the participants and moves the database clock.
--
--   psql -v ON_ERROR_STOP=1 -d <scratch db> -f tests/test_radio.sql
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
delete from public.day_rules;
update public.config set signup_deadline = date '2026-12-08',
  mailer_key_hash = encode(sha256(convert_to('test-mailer-key-0123456789abcdef0123', 'UTF8')),
                           'hex');

-- Ada (Central: 3 miles, 100 push-ups) and Bea (Pacific: 100 sit-ups) sign up.
select pg_temp.set_clock('2026-12-06 10:00');
select null as signed_up from public.sign_up('ada@example.com', 'Ada', 3, 100, null);
select null as signed_up
from public.sign_up('bea@example.com', 'Bea', null, null, 100, null, 'America/Los_Angeles');

-- An accepted duel on December 18 for 200 points, Ada against Bea.
insert into public.duels (challenger_id, opponent_id, day, stake, status)
select a.id, b.id, date '2026-12-18', 200, 'accepted'
from public.participants a, public.participants b
where a.email = 'ada@example.com' and b.email = 'bea@example.com';

-- -------------------------------------------------------------------------------------
-- The public key cannot reach the table or the job functions without the key
-- -------------------------------------------------------------------------------------
set role anon;
select pg_temp.expect_error('select * from public.radio_episodes',
                            'permission denied for table radio_episodes');
select pg_temp.expect_error($q$select public.radio_pending('wrong-key-0123456789abcdef0123456')$q$,
                            'bad_key');
select pg_temp.expect_error('select public.aor_radio_packet(gen_random_uuid())',
                            'permission denied for function aor_radio_packet');
reset role;

-- -------------------------------------------------------------------------------------
-- December 18: both log through their day; nothing is pending until both days are over
-- -------------------------------------------------------------------------------------
do $$
declare
  ka  constant text := 'test-mailer-key-0123456789abcdef0123';
  ta  text := (select token from participants where email = 'ada@example.com');
  tb  text := (select token from participants where email = 'bea@example.com');
  r   jsonb;
  p   jsonb;
  eid uuid;
begin
  perform pg_temp.set_clock('2026-12-18 07:05');
  perform log_progress(ta, 'miles', 3);
  perform pg_temp.set_clock('2026-12-18 09:30');               -- 7:30 AM Pacific
  perform log_progress(tb, 'situps', 60);
  perform pg_temp.set_clock('2026-12-18 18:15');
  perform log_progress(ta, 'pushups', 100);
  perform log_progress(ta, 'pushups', 25);

  perform pg_temp.set_clock('2026-12-18 23:59');
  r := radio_pending(ka);
  assert jsonb_array_length(r->'episodes') = 0, 'nothing pending while the duel runs';

  -- 12:50 AM Central on December 19 is 10:50 PM on Bea's December 18.
  perform pg_temp.set_clock('2026-12-19 00:50');
  perform log_progress(tb, 'situps', 60);
  r := radio_pending(ka);
  assert jsonb_array_length(r->'episodes') = 0, 'not over while Bea''s day runs';

  -- 2:01 AM Central: over for both. Ada 3 + 125 vs a target of 3 + 100; Bea 120 of 100.
  perform pg_temp.set_clock('2026-12-19 02:01');
  r := radio_pending(ka);
  assert jsonb_array_length(r->'episodes') = 1, 'one episode pending';
  p := r->'episodes'->0;
  assert p->>'kind' = 'duel' and (p->>'stake')::int = 200 and (p->>'is_over')::boolean,
    'packet: duel, stake, over';
  assert (p->>'attempts')::int = 0 and not (p->>'timeline_complete')::boolean,
    'packet: no tries yet; December 18 is a partial play by play';
  assert p->'sides'->0->>'name' = 'Ada' and p->'sides'->1->>'name' = 'Bea',
    'packet: challenger first';
  assert p->'sides'->1->>'zone' = 'Pacific' and p->'sides'->0->>'zone' = 'Central',
    'packet: zones';
  assert (p->'sides'->0->'totals'->>'pushups')::int = 125
    and (p->'sides'->1->'totals'->>'situps')::int = 120, 'packet: totals';
  assert (p->'sides'->0->>'work_points')::int
         = aor_day_score(3, 125, 0), 'packet: work points';
  assert (p->'sides'->0->>'completed')::boolean and (p->'sides'->1->>'completed')::boolean,
    'packet: both completed their day';
  assert p->'sides'->0->'target_amounts'->>'situps' is null
    and (p->'sides'->1->'target_amounts'->>'situps')::int = 100, 'packet: targets';
  assert jsonb_array_length(p->'events') = 5, 'packet: five logged changes';
  assert p->'events'->0->>'clock' = '7:05 AM' and (p->'events'->0->>'side')::int = 0
    and p->'events'->0->>'activity' = 'miles', 'packet: first change, on Ada''s clock';
  assert p->'events'->1->>'clock' = '7:30 AM' and (p->'events'->1->>'side')::int = 1,
    'packet: Bea''s change on Pacific time';
  assert p->'events'->4->>'clock' = '10:50 PM', 'packet: last change on Bea''s clock';
  assert ((p->'sides'->0->>'percent')::numeric > (p->'sides'->1->>'percent')::numeric)
         = ((p->>'winner_side')::int = 0), 'packet: the higher percent wins';
  assert (p->'sides'->((p->>'winner_side')::int)->>'points_swing')::int = 200,
    'packet: the winner gains the stake';
  assert (p->'sides'->(1 - (p->>'winner_side')::int)->>'points_swing')::int = 0,
    'packet: the loser keeps their points';
  assert p->'sides'->0->>'target_kind' = 'daily_target', 'packet: a target day before Dec 19';
  assert jsonb_array_length(p->'sides'->0->'recent') = 3, 'packet: three recent days';
  assert (p->>'athletes')::int = 2 and p->'leader'->>'name' is not null, 'packet: leader';

  -- A failed try keeps it pending; the third marks it failed.
  assert radio_fail(ka, (p->>'duel_id')::uuid, 'voice error') = 'pending', 'first failure';
  r := radio_pending(ka);
  assert (r->'episodes'->0->>'attempts')::int = 1, 'one failed try';
  assert radio_fail(ka, (p->>'duel_id')::uuid, 'voice error') = 'pending', 'second failure';
  assert radio_fail(ka, (p->>'duel_id')::uuid, 'voice error') = 'failed', 'third failure';
  r := radio_pending(ka);
  assert jsonb_array_length(r->'episodes') = 0, 'a failed episode is not retried';

  -- Publishing checks every field, then marks it ready (also after a failure).
  perform pg_temp.expect_error(format(
    $q$select radio_publish(%L, 'duel', %L, 'T', '[{"speaker": "Gab", "text": "x"},
       {"cue": "crowd"}, {"cue": "airhorn"}]', '2026-12-18/%s.mp3', 150)$q$,
    ka, p->>'duel_id', gen_random_uuid()), 'bad_transcript');
  perform pg_temp.expect_error(format(
    $q$select radio_publish(%L, 'duel', %L, 'T', '[{"cue": "jingle"},
       {"speaker": "Bruno", "text": "Hi"}, {"cue": "Laugh!"}]', '2026-12-18/%s.mp3', 150)$q$,
    ka, p->>'duel_id', gen_random_uuid()), 'bad_transcript');
  perform aor_radio_check_transcript('[{"cue": "jingle"}, {"speaker": "Kev", "text": "Ha."},
    {"cue": "laugh"}, {"cue": "drumroll"}, {"cue": "airhorn"}]');
  perform pg_temp.expect_error(format(
    $q$select radio_publish(%L, 'duel', %L, 'T', '[{"cue": "jingle"},
       {"speaker": "Bruno", "text": "Hi"}, {"cue": "airhorn"}]', '../x.mp3', 150)$q$,
    ka, p->>'duel_id'), 'bad_audio');
  perform pg_temp.expect_error(format(
    $q$select radio_publish(%L, 'duel', %L, 'T', '[{"cue": "jingle"},
       {"speaker": "Bruno", "text": "Hi"}, {"cue": "airhorn"}]', '2026-12-18/%s.mp3', 0)$q$,
    ka, p->>'duel_id', gen_random_uuid()), 'bad_seconds');
  perform pg_temp.expect_error(format(
    $q$select radio_publish(%L, 'duel', null, 'T', '[]', 'x', 1)$q$, ka), 'no_duel');

  eid := radio_publish(ka, 'duel', (p->>'duel_id')::uuid, 'Ada vs Bea',
    '[{"cue": "jingle"}, {"speaker": "Bruno", "text": "Amici e amiche!"},
      {"speaker": "Kev", "text": "Hi."}, {"cue": "airhorn"}]',
    '2026-12-18/' || gen_random_uuid() || '.mp3', 150, true);

  -- Hidden: only the preview link finds it.
  assert jsonb_array_length(radio_list()->'episodes') = 0, 'a hidden episode is not listed';
  assert radio_episode(eid)->>'title' = 'Ada vs Bea', 'the preview finds a hidden episode';

  -- Publishing again replaces it and shows it.
  assert radio_publish(ka, 'duel', (p->>'duel_id')::uuid, 'Ada vs Bea, day 12',
    '[{"cue": "jingle"}, {"speaker": "Bruno", "text": "Amici e amiche!"}, {"cue": "airhorn"}]',
    '2026-12-18/' || gen_random_uuid() || '.mp3', 149) = eid, 'same episode';
  r := radio_list();
  assert jsonb_array_length(r->'episodes') = 1
    and r->'episodes'->0->>'title' = 'Ada vs Bea, day 12'
    and (r->'episodes'->0->>'seconds')::int = 149
    and (r->'episodes'->0->>'day_number')::int = 12
    and (r->'episodes'->0->>'stake')::int = 200
    and r->'episodes'->0->'sides'->1->>'name' = 'Bea', 'the episode is listed';
  assert r::text not like '%@%' and r::text not like '%' || ta || '%', 'no emails or tokens';
  assert (r->'episodes'->0->>'winner_id')::uuid = (select public_id from participants
    where id = (select winner_id from aor_duel_outcome((p->>'duel_id')::uuid))),
    'the winner is named by public id';
  assert radio_fail(ka, (p->>'duel_id')::uuid, 'late error') = 'ready',
    'a failure never undoes a ready episode';
  assert jsonb_array_length(radio_pending(ka)->'episodes') = 0, 'nothing pending';

  -- The finale.
  perform radio_publish(ka, 'finale', null, 'Season finale',
    '[{"cue": "jingle"}, {"speaker": "Kev", "text": "Done."}, {"cue": "airhorn"}]',
    '2026-12-31/' || gen_random_uuid() || '.mp3', 200);
  r := radio_list();
  assert jsonb_array_length(r->'episodes') = 2 and r->'episodes'->0->>'kind' = 'finale'
    and r->'episodes'->0->'sides' = 'null'::jsonb, 'the finale is listed first';

  -- radio_packet: any accepted duel, by hand.
  assert radio_packet(ka, (p->>'duel_id')::uuid)->>'duel_id' = p->>'duel_id', 'packet by hand';
  perform pg_temp.expect_error(format($q$select radio_packet(%L, gen_random_uuid())$q$, ka),
                               'no_duel');
end
$$;

-- The public key reads the list and an episode.
set role anon;
select public.radio_list();
reset role;

update public.config set clock_offset = interval '0', mailer_key_hash = null;
\echo 'radio: all checks passed'
