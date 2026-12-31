# Advent of Reps

A daily athletic challenge among friends, December 7 to 31, 2026. Each athlete follows
their own time zone (Eastern, Central, Mountain, Pacific or Italy).
Pick run/walk, push-ups or sit-ups and log every day (pull-ups are logged as push-ups, one
for one, in the same total). Two things are counted. Days: a day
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
with their photo in the leaderboard's stories: today's circles above the standings and a
tile for each earlier day, full screen on a tap, each song playing its 15 seconds.
Big moves (from December 13) move points between athletes. Heists and duels are measured
against the athlete's own target day (what their daily target is worth in points), the wager
against what they log on average: one heist each (10% of the score of someone above), duels
for 100, 200 or 300 points, and an optional final wager on December 31. They never change
days, streaks or bonuses; see `docs/scoring.html`.
A duel challenge opens full screen on the check-in page and the leaderboard until it is
answered, and the check-in page shows a card on the day of a duel (`duel-prompt.js`).

The Matchmaker proposes 300-point duels for December 19, 21, 23, 26, 28 and 30 to everyone who
has ever logged work; a proposal is on only if both accept by the end of the day before. The
days and the stake are the rows of `matchmaker_rounds` and the pairs come from a fixed formula
(`aor_match_pairs`, explained above the function): even odds from the last 7 days, the most
places changed at that stake, everyone paired, no repeats. Nothing is scheduled: the first
visit (`get_me`) or email job after the start of the day two days before makes the round, once
(`aor_open_round`). `select * from matchmaker_rounds` shows what was made and any problem;
`select * from aor_match_pairs('2026-12-21', 300)` previews pairs without making them. An
unanswered or declined proposal is visible only to its two people.

The final wager is one choice, made by 10 AM on December 31 on the athlete's own clock
(`aor_wager_locks_at`): 2, 3, 4, 5, 7, 10 or 15 times the usual day. From December 30 the
check-in page asks on top of everything (`wager-prompt.js`) until the athlete sets one or says
no (`wager_declines`). The usual day is, for each activity, the average per day over the
finished days with any work logged, without the athlete's duel days (since December 30), rounded first and
then multiplied (`aor_wager_goals`). The amounts are frozen when the wager is set, and all of
them must be reached on December 31, with a photo. The usual day never counts December 30
itself, so it is the same on both days. The stake, won or lost, is the share 30% - 45% / times
of the points at the end of December 30
(`aor_wager_percent`, `aor_wager_base`). It is never stored: `aor_wager_outcome` works it out
for the page, the score, the leaderboard and the emails alike. A late duel of December 30 can
still move it until that day is over for everyone, 2:00 AM Central on December 31. A win
counts as soon as the goals and the photo are in, once the wager is locked; a loss counts when
the athlete's December 31 is over, and until then an unfinished wager stays private.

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

The points of days and duels that are over are kept in a memo (`aor_memo_days`,
`aor_memo_duels`), filled by `aor_freeze()` when a page loads, so that scores are not worked
out again from every row on every visit. Results are the same with or without it. Editing past
data by hand (a make-up entry, a duel, a commitment) is fine: triggers drop what the change
touches, and it is worked out again. `aor_score_fresh`, `aor_rank_fresh` and
`aor_leaderboard_build_fresh` give the same results without the memo, for checks.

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

## The rules as a PDF

`docs/assets/advent-of-reps-scoring.pdf` (3 pages, linked from the scoring page) is printed from
`flyer/flyer.html`. After changing the flyer, print it again and look at every page: each one
cuts off what does not fit.

```sh
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new \
  --no-pdf-header-footer --print-to-pdf=docs/assets/advent-of-reps-scoring.pdf \
  "file://$PWD/flyer/flyer.html"
```

## Gab's congratulations

When a day becomes complete on the check-in page, a pixel Gab (curly hair, moustache, black
hoodie) runs in along the bottom of the screen, bounces three times, gives a thumbs up and
says one of his recorded lines in a speech bubble, then runs off; the note and song steps
follow. A tap anywhere or Esc sends him away early, the speaker button mutes him on that
device (`aor_gab_muted` in localStorage), and with reduced motion he only appears and fades.
Everything lives in `docs/assets/js/gab.js`; the page works the same without it.

To see him without completing a day, open `checkin.html?gab=1` and press "Preview Gab"
(`?gab=still` for the reduced-motion version, `?gab=sheet` for every frame enlarged). These
switches also work on the live site; they only play the animation and change no data.

**Recordings.** The lines are listed in `LINES` at the top of `gab.js`, each with its text and
its file in `docs/assets/audio/`. One is picked at random each time, never the last one heard.
To add or replace one:

1. Record it (4 seconds at most), trim the silence, normalise it, mono.
2. Convert it to AAC in an `.m4a` at about 96 kbps (MP3 works too), for example on a Mac:
   `afconvert -f m4af -d aac -b 96000 -c 1 in.m4a docs/assets/audio/gab-4.m4a`
3. Add `{ text: '…', src: 'assets/audio/gab-4.m4a' }` to `LINES`. The text is the bubble and
   what screen readers announce, so it must say what the recording says (site style: no
   exclamation marks).

A missing or unplayable file is not an error: the bubble shows on its own for 2.5 seconds.

## Fonts

Latin Modern Roman (the OpenType Computer Modern), converted to WOFF2, under the GUST Font
License in `docs/assets/fonts/`.
