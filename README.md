# Advent of Reps

A daily athletic challenge among friends, December 7 to 31, 2026. Each athlete follows
their own time zone (Eastern, Central, Mountain, Pacific or Italy).
Pick running, push-ups or sit-ups and log every day. Each day completed before midnight
earns one point; a missed day earns none and cannot be made up. Most points wins.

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
`check_in`, `log_progress`, `change_commitment`, `set_timezone`, `set_pin`, `log_in`,
`leaderboard`) with Supabase's publishable key. Row level
security blocks every direct table read, so emails and personal links never leave the
database. A day belongs to an athlete only if the database receives the check-in, or the
last piece of progress that completes the target, before midnight in the athlete's own
zone; points, misses and streaks are derived from the check-ins, not from when a job runs.

## Set-up

1. **Supabase.** Create a project, open the SQL editor, run `supabase/schema.sql` and then
   `supabase/daily_content.sql`. Copy the project URL and the publishable key into
   `docs/assets/js/config.js`.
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
