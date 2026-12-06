# Advent of Reps

A daily athletic challenge among friends, December 7 to 31, 2026 (Central Time).
Pick running, push-ups or sit-ups, log every day, and miss one day and you are out.

Live site: https://gabrielemontefalcone.com/adventofreps/

## How it fits together

| Part | Where | What it does |
| --- | --- | --- |
| Website | `docs/` | Static pages served by GitHub Pages: sign-up, check-in, leaderboard, rules. |
| Database | `supabase/schema.sql` | Tables, the challenge rules, and the functions the pages call. |
| Email jobs | `jobs/` | Welcome, morning, last-call, elimination and finisher emails. |
| Schedules | `.github/workflows/` | GitHub Actions that run the jobs on Central Time. |
| Tests | `tests/` | Rule checks for the database and the jobs. |

The pages have no build step. They call five database functions (`sign_up`, `get_me`,
`check_in`, `change_commitment`, `leaderboard`) with Supabase's publishable key. Row level
security blocks every direct table read, so emails and personal links never leave the
database. A day belongs to an athlete only if the database receives the check-in before
midnight Central; elimination is derived from the check-ins, not from when a job runs.

## Set-up

1. **Supabase.** Create a project, open the SQL editor, paste `supabase/schema.sql`, run it.
   Copy the project URL and the publishable key into `docs/assets/js/config.js`.
2. **GitHub Pages.** Settings, Pages: deploy from branch `main`, folder `/docs`.
3. **Resend.** Add and verify a sending domain; create an API key.
4. **Secrets and variables** (Settings, Secrets and variables, Actions): see `jobs/README.md`.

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
