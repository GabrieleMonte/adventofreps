# Advent of Reps

A daily athletic challenge among friends, December 7 to 31, 2026. Each athlete follows
their own time zone (Eastern, Central, Mountain, Pacific or Italy).
Pick run/walk, push-ups or sit-ups and log every day. Two things are counted. Days: a day
counts when the full target is reached before the athlete's midnight; a missed day cannot be
made up. Points: everything logged scores, `round(100 * (amount / benchmark) ^ 0.75)` per
activity per day with benchmarks of 1 mile (run or walk), 75 push-ups and 200 sit-ups (about
15 minutes each), so each benchmark is worth 100 and more work keeps paying. Bonuses come on
top: a streak bonus of 50, 75, 100, 125 and 150 points on days 5, 10, 15, 20 and 25 of every
run of consecutive completed days; tough days (completing your day on a Saturday pays 50,
on Christmas Eve or Christmas Day 100); and theme days (one activity scores double, or a
bonus for logging all three), revealed only on the day. The schedule of special days lives
in the git-ignored `supabase/private/` folder, never in this public repository: run
`supabase/private/day_rules.sql` after the schema. Most points wins. After
logging a day, an athlete can add a public note of up to 140 characters and a song (15
seconds of a track's Apple Music preview, found with Apple's public iTunes Search API), shown
with their photo in the leaderboard's stories: a ring for each athlete who posted today and a
tile for each earlier day, full screen on a tap, each song playing its 15 seconds.
Big moves (from December 13) move points between athletes, each measured against the
athlete's own target day (what their daily target is worth in points): one heist each (10%
of the score of someone above), duels for 100, 200 or 300 points, and a final wager on
December 31. They never change days, streaks or bonuses; see `docs/scoring.html`.

Live site: https://gabrielemontefalcone.com/adventofreps/

## How it fits together

| Part | Where | What it does |
| --- | --- | --- |
| Website | `docs/` | Static pages served by GitHub Pages: sign-up, check-in, leaderboard, rules. |
| Database | `supabase/schema.sql` | Tables, the challenge rules, and the functions the pages call. |
| Email scripts | `jobs/` | Prepare the welcome, morning, last-call and final-score emails. |
| Schedules | Claude scheduled tasks | Run the scripts and send each email through Gmail. |
| Tests | `tests/` | Rule checks for the database and the jobs. |

The pages have no build step. They call the public database functions (`sign_up`, `get_me`,
`check_in`, `log_progress`, `set_note`, `change_commitment`, `set_timezone`, `set_pin`,
`log_in`, `leaderboard`, `set_song`, and for the big moves `claim_heist`, `challenge_duel`,
`respond_duel`, `cancel_duel`, `set_wager`, `clear_wager`) with Supabase's publishable key.
Athletes are named by a public, non-secret `public_id`. Row level
security blocks every direct table read, so emails and personal links never leave the
database. A day belongs to an athlete only if the database receives the check-in, or the
last piece of progress that completes the target, before midnight in the athlete's own
zone; days, misses and streaks are derived from the check-ins and points from the logged
work, not from when a job runs.

## Set-up

1. **Supabase.** Create a project, open the SQL editor, run `supabase/schema.sql`, then
   `supabase/daily_content.sql` and the private `supabase/private/day_rules.sql`. Copy the
   project URL and the publishable key into `docs/assets/js/config.js`.
2. **GitHub Pages.** Settings, Pages: deploy from branch `main`, folder `/docs`.
3. **Mailer key.** Generate a random key, store its SHA-256 (hex) in `config.mailer_key_hash`,
   and give the key itself to the scheduled tasks. See `jobs/README.md`.
4. **Scheduled tasks.** A Claude cloud scheduled task with the Gmail connector runs
   `python3 -m jobs.mailer prepare due` at each hour when some zone has an email due.
   Their cloud environment must allow the Supabase project host and `media.giphy.com`.

## Testing locally

```sh
# Database rules, against a scratch Postgres database (the script wipes its tables)
psql -v ON_ERROR_STOP=1 -d scratch -f supabase/schema.sql -f tests/test_schema.sql

# Email jobs
python -m pytest tests/test_jobs.py

# Pages
python3 -m http.server 8765 --directory docs
```

To point the local pages at a bare PostgREST server instead of Supabase, run this in the
browser console on `localhost`: `localStorage.setItem('aor_rest_base', 'http://127.0.0.1:3000')`.

## Fonts

Latin Modern Roman (the OpenType Computer Modern), converted to WOFF2, under the GUST Font
License in `docs/assets/fonts/`.
