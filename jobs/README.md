# Mailer

One Python script prepares the emails as files. A scheduled task's agent sends each file
with the Gmail connector, then tells the script it was sent.

## The two commands

```sh
python3 -m jobs.mailer prepare <welcome|morning|last_call> --out DIR
python3 -m jobs.mailer sent DIR/NNN.json --message-id ID
```

Run them from the repository root. Install once with `pip install -r jobs/requirements.txt`.

### prepare

Asks the database who needs an email and writes one file per email: `DIR/001.json`,
`DIR/002.json`, and so on. Old files in `DIR` are removed first.

Each file has: `participant_id`, `kind`, `to`, `subject`, `text`, `html`, `attachments`.

It prints one JSON object to stdout and nothing else. Logs go to stderr.

```json
{"job": "morning", "today": "2026-12-15", "phase": "during", "day_number": 9,
 "count": 14, "files": ["/abs/DIR/001.json", "..."], "note": "14 morning; GIF attached (0.5 MB)"}
```

Exit code 0 means it worked, even with `count` 0. Anything else is a real error:
2 for a missing or wrong key, 1 for the network, the database or a bad roster.

### sent

Records one file's email as sent. Prints `logged` or `already logged`.
An email that is recorded is never prepared again.

## Who gets what

| Job | When to run (Central) | Emails |
| --- | --- | --- |
| `welcome` | every few minutes while sign-up is open | Welcome to each new athlete. |
| `morning` | 7:00 AM, December 7 to January 1 | Pending welcomes first. Then the morning email to everyone still standing, and "You are out" to whoever fell yesterday. On January 1: the finisher email. |
| `last_call` | 10:50 PM, December 7 to 31 | Last call to everyone still standing who has not logged today. |

- The database decides what day it is and how long is left until midnight.
- The last call is only prepared during the last 90 minutes of the day. Run at any other
  time, it prepares nothing.
- The morning text comes from the `daily_content` table (`supabase/daily_content.sql`).
  If a day has no row, a short generic text is used and the `note` says so.

## The GIF

The Gmail connector removes remote images, so the day's GIF is attached to the email.
`prepare` downloads it once to `DIR/gif.gif`. Each morning file then carries:

```json
"attachments": [{"content": "sha256:<digest>:<absolute path>", "filename": "today.gif",
                 "mimeType": "image/gif", "inline": true}]
```

and its HTML shows it with `<img src='cid:att0'>`. Pass `attachments` to the Gmail tool as is.
If the download fails, takes over 30 seconds or is over 4 MB, the email has no GIF and the
`note` says why.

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
python3 -m jobs.mailer prepare morning --fixture roster.json --out out
python3 -m jobs.mailer sent out/001.json --message-id test --dry-run
```

`roster.json` has the shape returned by the `mailer_roster` database function, including
`content`. `sent --dry-run` checks the file and records nothing.

## The HTML

Written for the Gmail connector and for an agent that types it into a tool call:
one line, ASCII only, no double quotes, under 3 KB (welcome under 3.5 KB).
Colours use `background-color` and `bgcolor`, because the connector strips `background:`.

## Tests

```sh
pip install pytest
python3 -m pytest tests/test_jobs.py
```

The tests use no network and need no key.
