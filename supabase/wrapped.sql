-- Advent of Reps Wrapped: the whole month of every athlete, for the story page
-- (docs/wrapped.html). Run after schema.sql. Safe to run again.
--
-- wrapped() is public, like the leaderboard: it gives what the leaderboard does not, every
-- day of every athlete (amounts, points, bonuses, when it was logged), the targets, the final
-- wager and the special days. The page takes the duels, heists, photos, notes and songs from
-- leaderboard() and the episodes from radio_list().
--
-- The special days were secret until their morning (supabase/private/): only days that have
-- begun in Central time are listed, and the rule of the day that is today somewhere is
-- already public through leaderboard().today_rule.

create or replace function public.wrapped()
returns jsonb
language sql stable security definer set search_path = public
as $$
  with cfg as (select * from config)
  select jsonb_build_object(
    'phase', aor_phase(),
    'today', aor_today(),
    'start_date', cfg.start_date,
    'end_date', cfg.end_date,
    'total_days', cfg.end_date - cfg.start_date + 1,
    'special_days', coalesce((
      select jsonb_agg(jsonb_build_object(
               'day', r.day, 'day_number', r.day - cfg.start_date + 1, 'label', r.label,
               'completion_bonus', r.completion_bonus, 'double_activity', r.double_activity,
               'all_three_bonus', r.all_three_bonus) order by r.day)
      from day_rules r
      where r.day between cfg.start_date and least(cfg.end_date, aor_today())
    ), '[]'::jsonb),
    'athletes', coalesce((
      select jsonb_agg(a.item order by a.name) from (
        select p.display_name as name, jsonb_build_object(
          'public_id', p.public_id,
          'name', p.display_name,
          'first_day_number',
            greatest(coalesce(p.first_day, cfg.start_date), cfg.start_date)
              - cfg.start_date + 1,
          'targets', coalesce((
            select jsonb_agg(jsonb_build_object(
                     'from_day_number', greatest(m.effective_date, cfg.start_date)
                                          - cfg.start_date + 1,
                     'miles', m.miles, 'pushups', m.pushups, 'situps', m.situps)
                   order by m.effective_date)
            from commitments m
            where m.participant_id = p.id and m.effective_date <= cfg.end_date
          ), '[]'::jsonb),
          'wager', (
            select jsonb_build_object(
                     'times', o.times, 'goal', o.goal, 'amount', o.amount,
                     'is_over', o.is_over, 'goals', o.goals, 'done', o.done,
                     'reached', o.reached, 'won', o.won)
            from aor_wager_outcome(p.id) o
            where o.times is not null
          ),
          'days', coalesce((
            select jsonb_agg(jsonb_build_object(
                     'day_number', g.day - cfg.start_date + 1,
                     'tz', aor_zone(p.id, g.day),
                     'miles', coalesce(h.miles, 0), 'pushups', coalesce(h.pushups, 0),
                     'situps', coalesce(h.situps, 0),
                     'plain', aor_work_on(p.id, g.day),
                     'work', coalesce(d.work, 0), 'streak_bonus', coalesce(d.streak, 0),
                     'tough_bonus', coalesce(d.tough_day, 0),
                     'theme_bonus', coalesce(d.theme, 0),
                     'completed', k.participant_id is not null,
                     'completed_at', k.logged_at,
                     'first_log_at', (
                       select min(l.at) from progress_log l
                       where l.participant_id = p.id and l.day = g.day),
                     'last_log_at', h.updated_at,
                     'taps', (
                       select count(*) from progress_log l
                       where l.participant_id = p.id and l.day = g.day))
                   order by g.day)
            from generate_series(cfg.start_date::timestamp, cfg.end_date::timestamp,
                                 interval '1 day') as s (day)
            cross join lateral (select s.day::date as day) g
            left join progress h on h.participant_id = p.id and h.day = g.day
            left join checkins k on k.participant_id = p.id and k.day = g.day
            left join aor_daily_parts(p.id) d on d.day = g.day
            where h.participant_id is not null or k.participant_id is not null
          ), '[]'::jsonb)
        ) as item
        from participants p
      ) a
    ), '[]'::jsonb)
  )
  from cfg
$$;

revoke all on function public.wrapped() from public, anon, authenticated;
grant execute on function public.wrapped() to anon, authenticated;
