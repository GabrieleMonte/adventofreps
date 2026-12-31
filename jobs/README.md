# Mailer

One Python script prepares the emails as files. A scheduled task's agent sends each file
with the Gmail connector, then tells the script it was sent.

## The two commands

```sh
python3 -m jobs.mailer prepare <due|welcome|morning|last_call> --out DIR
python3 -m jobs.mailer sent DIR/NNN.json --message-id ID
```

Run them from the repository root. Install once with `pip install -r jobs/requirements.txt`.

`prepare due` is the one to schedule: run it at the top of every hour. Each athlete has
their own day, in the time zone they picked, and `due` prepares whatever each one is due
at that moment on their own clock.

Nobody is ever out. Two measures are kept. Days: a day counts when the athlete hits their
full target before their own midnight; a missed day does not, and they carry on the next
day. Points: everything logged scores (1 mile of running or walking, 75 push-ups or 200
sit-ups are worth 100 each, with bonuses on top), and the place is by points. So every
athlete gets the emails below, whatever their score.

### prepare

Asks the database who needs an email and writes one file per email: `DIR/001.json`,
`DIR/002.json`, and so on. Old files in `DIR` are removed first.

Each file has: `participant_id`, `kind`, `to`, `subject`, `text`, `html`, `attachments`.

It prints one JSON object to stdout and nothing else. Logs go to stderr.

```json
{"job": "due", "today": "2026-12-15", "phase": "during", "day_number": 9,
 "count": 3, "files": ["/abs/DIR/001.json", "..."],
 "note": "3 morning; GIF for 2026-12-15 attached (0.5 MB)"}
```

`today`, `phase` and `day_number` are the Central ones (the header of the challenge).
The emails themselves use each athlete's own day.

Exit code 0 means it worked, even with `count` 0. Anything else is a real error:
2 for a missing or wrong key, 1 for the network, the database or a bad roster.

### sent

Records one file's email as sent. Prints `logged` or `already logged`.
An email that is recorded is never prepared again.

## Who gets what

| Job | When to run | Emails |
| --- | --- | --- |
| `due` | every hour, on the hour, December 7 to January 1 | Everything below, for each athlete at the right time on their own clock. |
| `welcome` | every few minutes while sign-up is open | Welcome to each new athlete. |
| `morning` | by hand only | The morning emails for everyone, whatever the hour. |
| `last_call` | by hand only | Last call to everyone in the last 90 minutes of their day who has not logged. |

What `due` prepares for one athlete, in their own time zone:

| Email | When |
| --- | --- |
| Welcome | At any hour, if it was never sent and their challenge is not over. |
| Morning | From 7:00 to 11:59 AM on each of their challenge days. |
| Final score (kind `finisher`) | From 7:00 to 11:59 AM on the day after the last day. |
| Last call | In the last 90 minutes of their day, if they have not logged. |

- With a run on the hour, the morning email goes out at 7:00 AM and the last call at
  11:00 PM, in each athlete's zone. The five zones are Eastern, Central, Mountain, Pacific
  and Italy, so there is something to do at up to ten different hours of the day.
- The morning window is five hours wide so that a run that failed is made up by the next
  one. An email that is recorded as sent is never prepared again that day.
- The database decides what day it is for each athlete, what hour it is for them, and how
  long is left until their midnight. The roster carries this per athlete: `tz`,
  `local_today`, `local_day_number`, `local_phase`, `local_hour`, `seconds_left`.
- The emails name the athlete's own deadline ("midnight, Italy time"). The last call says
  what is still missing from the day's progress ("Still to do: 1 mile and 40 push-ups.").
- The roster also carries each athlete's standing: `points` (the number of days done, under
  its old name), `score` and `score_today` (points), `streak`, `rank` (place by points),
  `first_day_number`, `possible_days` and `missed_yesterday`. A roster where one of them is
  missing, not an integer or below its minimum is refused (exit code 1), and the log names
  the athlete and the field. A score is never refused for being large.
- Numbers of 1,000 or more are written with a thousands separator ("1,083 points").
- The morning email's status line carries points and days ("Day 9 of 25 · 1,083 points ·
  8 days"). An athlete who did not log the day before reads one more sentence at the end of
  the paragraph. There is no separate email for a missed day.
- On a special day the roster carries the rule of the athlete's own day as `today_rule`
  (null on an ordinary day, otherwise an object with a non-empty `label`; anything else is
  refused like a bad score). The morning email adds one line after the paragraph, built from
  the label without saying "today" twice ("Today only: Sit-ups score double."). A label that
  opens with the day's name is used as it is ("Saturday: 50 bonus points for completing
  your day.").
- Big moves. The roster carries, per athlete and all optional: `yesterday_moves` (heists
  made or suffered during their previous day, and the result of their duel of that day, or
  of the day before when an opponent far to the west decided it after their 7:00 AM),
  `today_duel`, `incoming_duels` (challenges to answer), `duel_proposals` (duels proposed
  by the Matchmaker and not answered yet; `other_accepted` says whether the other athlete
  has said yes), `has_wager`, `wager_declined` (said no to one) and `wager_result`
  (a win as soon as it is won, a loss once their December 31 is over; also null when no points
  were left to win or lose). A
  wrong type, empty name, bad date or count is refused like a bad score, naming the field
  (`incoming_duels[0].stake`). A score can be negative (a lost duel), and that is accepted.
- The morning email adds one short line per big move after the paragraph (and after the
  rule line), only when it applies: "Yesterday Lane pulled a heist on you: 800 points.",
  "Your heist on JC took 800 points.", "You won yesterday's duel with Gab: 200 points."
  (lost, or a tie), "Today you duel Gab for 200 points: beat your own target day by more
  than they beat theirs.", "Gab challenged you to a duel on December 15 for 200 points.
  Accept or decline on the check-in page by the end of December 14.", "The Matchmaker
  proposes a duel between you and Gab on December 19 for 300 points. Gab said yes. Accept or
  decline on the check-in page by the end of December 18.", and on December 29
  and 30, to those without one who have points to wager, "If you would like a final wager,
  pick it on the check-in page by 10 AM on December 31. It is optional." On December 31,
  before 10 AM on their clock: "You can still set a final wager: pick it on the check-in page
  by 10 AM today, your time. It is optional." Nobody who said no (`wager_declined`) is reminded.
- The final-score email gives the points and the place ("1,083 points, 3rd of 10", or "tied
  for 3rd of 10" when another athlete has the same rank), then the days ("21 of 25 days"),
  with a different closing when every day was done from day 1. An athlete with 0 points is
  not told their place. An athlete who had a final wager reads its result on one line
  after the paragraph ("You won your final wager: 1,200 points."). It keeps the kind
  `finisher` in the database.
- An athlete who joined after day 1 is told in the welcome how many days they can complete
  (`possible_days`), and their final days are counted out of those days.
- `emails_sent` can still hold the kind `eliminated`, from before the points rule. It is
  ignored, and `sent` no longer accepts it.
- The morning text comes from the `daily_content` table (`supabase/daily_content.sql`),
  through the roster's `contents`, which has one entry per local day in use. The first line of
  `body` is the day's paragraph; a second line, when there is one, is news and becomes a
  paragraph of its own (65 words at most). If a day has
  no row, a short generic text is used and the `note` says so.
- A record whose clock cannot be read is left out, and the `note` names it.

## The GIF

The Gmail connector removes remote images, so the day's GIF is attached to the email.
`prepare` downloads it once per local day to `DIR/gif_<date>.gif` (one run can cover two
dates, for example `gif_2026-12-15.gif` and `gif_2026-12-16.gif`). Each morning file then
carries the GIF of that athlete's own day:

```json
"attachments": [{"content": "sha256:<digest>:<absolute path>", "filename": "today.gif",
                 "mimeType": "image/gif", "inline": true}]
```

and its HTML shows it with `<img src='cid:att0'>`. Pass `attachments` to the Gmail tool as is.
If the download fails, takes over 30 seconds or is over 4 MB, the email has no GIF and the
`note` says why.

A day can also carry a file, listed in `DAY_FILES` in `mailer.py` (December 12: the rules
PDF, `docs/assets/advent-of-reps-scoring.pdf`). It is copied into `DIR` as
`file_<date>_<name>` and follows the GIF as a regular attachment (`"inline": false`), so the
GIF stays `cid:att0`. A missing file is left out and the `note` says so.

## Settings

| Name | Needed | What it is |
| --- | --- | --- |
| `AOR_MAILER_KEY` | yes | The mailer secret. The database checks it. Never printed or logged. |
| `SITE_URL` | no | Site address for the links. Default `https://gabrielemontefalcone.com/adventofreps`. |
| `AOR_REST_URL` | no | Local tests: full address of a PostgREST server, for example `http://127.0.0.1:3000`. |
| `AOR_PUBLIC_KEY` | no | Local tests: replaces the publishable key. |

The database address and the publishable key are read from `docs/assets/js/config.js`.

## Trying it without sending

From a roster file, with no key and no database:

```sh
python3 -m jobs.mailer prepare due --fixture roster.json --out out
python3 -m jobs.mailer sent out/001.json --message-id test --dry-run
```

`roster.json` has the shape returned by the `mailer_roster` database function, including
`contents` and the clock and score fields of every participant. `sent --dry-run` checks the
file and records nothing.

Against a local PostgREST, set `AOR_REST_URL` (and `AOR_PUBLIC_KEY=` if it needs no key),
otherwise the address in `docs/assets/js/config.js` is used.

## The HTML

Written for the Gmail connector and for an agent that types it into a tool call:
one line, ASCII only, no double quotes, under 3 KB (welcome, and a morning with several
big-move lines, under 3.6 KB).
Colours use `background-color` and `bgcolor`, because the connector strips `background:`.

## Tests

```sh
pip install pytest
python3 -m pytest tests/test_jobs.py
```

The tests use no network and need no key.
