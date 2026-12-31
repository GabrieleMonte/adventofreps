"""Prepare the Advent of Reps emails as files, and record the ones that were sent.

A scheduled task runs this script; its agent sends each prepared email with the Gmail
connector and then calls the script again to record it.

    python3 -m jobs.mailer prepare <due|welcome|morning|last_call> --out DIR [--fixture PATH]
    python3 -m jobs.mailer sent DIR/NNN.json --message-id ID [--dry-run]

`prepare` asks the database for the roster, decides who gets which email, and writes one
file per email: DIR/001.json, DIR/002.json, ... with the keys participant_id, kind, to,
subject, text, html and attachments. It prints one JSON object to stdout (job, today,
phase, day_number, count, files, note) and logs to stderr. It exits 0 when there is nothing
to send; a non-zero exit means a real error (wrong key, network, bad roster).

Every athlete has their own day, in the zone they picked, so every decision is taken on
the athlete's own clock as the roster reports it (local day, local hour, seconds left).
`prepare due` is the job to run every hour: it prepares whatever each athlete is due at
that moment (welcome, the 7:00 AM email, the 11:00 PM last call). The other three jobs
prepare one kind for everyone it applies to, whatever the hour.

Nobody is ever out. Every athlete gets the morning email on each of their challenge days
and, on their first morning after the last day, the final-score email (kind 'finisher').

`sent` records one prepared email as sent, so that it is never prepared again.

Needs AOR_MAILER_KEY in the environment, except with --fixture or --dry-run.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
import time
from pathlib import Path

import requests

from jobs import common, emails
from jobs.common import log

# =============================================================================
# Settings
# =============================================================================

JOBS = ('due', 'welcome', 'morning', 'last_call')

# The `due` job sends the morning emails when the athlete's local hour is in this range
# (both ends included). The window is wide for two reasons: a run that failed at 7:00 is
# made up by the next one, and the first day after a move east starts late (it begins at
# 9:00 AM Italy time for someone coming from the Pacific coast).
MORNING_FIRST_HOUR = 7
MORNING_LAST_HOUR = 11

LAST_CALL_WINDOW_SECONDS = 5400     # the last call only goes out in the last 90 minutes

MORNING_KINDS = ('morning', 'finisher')

GIF_FILE_PATTERN = 'gif_{day}.gif'  # one file per local day, for example gif_2026-12-15.gif
OLD_GIF_FILE_NAME = 'gif.gif'       # written by earlier versions; removed with the rest
GIF_ATTACHMENT_NAME = 'today.gif'
GIF_MAX_BYTES = 4 * 1024 * 1024     # a larger GIF is left out of the email
GIF_TIMEOUT_SECONDS = 30.0          # for the connection, and for the download as a whole
GIF_SIGNATURES = (b'GIF87a', b'GIF89a')

# Files attached to the morning email of one local day, after the GIF (so the GIF stays
# cid:att0). Each is copied into DIR, next to the GIFs, as file_<day>_<filename>.
REPO_DIR = Path(__file__).resolve().parent.parent
DAY_FILES = {
    '2026-12-12': (REPO_DIR / 'docs' / 'assets' / 'advent-of-reps-scoring.pdf',
                   'Advent-of-Reps-scoring.pdf', 'application/pdf'),
}
DAY_FILE_PATTERN = 'file_{day}_{name}'

# Used when a challenge day has no row in daily_content (see generic_content).
GENERIC_HEADLINE = 'Today counts too.'
GENERIC_LINES = (
    'Same target as every day.',
    'Do it early, then log it.',
)


class GifError(RuntimeError):
    """The day's GIF could not be fetched; the email goes out without it."""


# =============================================================================
# Who gets which email
# =============================================================================

def split_readable(people: list[dict]) -> tuple[list[dict], list[dict]]:
    """Separate the records whose own clock can be read from those where it cannot.

    Without a zone, a local day and a local hour nobody can say what an athlete is due, so
    such a record is set aside (and reported by `prepare`) instead of being guessed at.
    """
    readable = []
    unreadable = []

    for person in people:
        try:
            common.local_clock(person)
        except ValueError as exc:
            log.error(
                'cannot read the clock of participant %s (%s): %s',
                person.get('id', '?'), common.mask_email(person.get('email')), exc,
            )
            unreadable.append(person)
        else:
            readable.append(person)

    return readable, unreadable


def select_welcome(roster: dict) -> list[dict]:
    """Athletes who have never received the welcome email.

    Nobody whose own challenge is over.
    """
    return [
        person for person in roster['participants']
        if common.local_clock(person).phase != 'after'
        and 'welcome' not in (person.get('emails_sent') or [])
    ]


def in_morning_window(clock: common.LocalClock) -> bool:
    """True when the athlete's local hour is 7, 8, 9, 10 or 11."""
    return MORNING_FIRST_HOUR <= clock.hour <= MORNING_LAST_HOUR


def morning_kind(person: dict, total_days: int) -> str | None:
    """The morning-time email this athlete gets on their current day, if any.

    During their challenge: 'morning', whatever their score. On their day after the last
    day: 'finisher', the final-score email. Otherwise None.
    """
    clock = common.local_clock(person)

    if clock.phase == 'during':
        return 'morning'

    if clock.phase == 'after' and clock.day_number == total_days + 1:
        return 'finisher'

    return None


def plan_morning(roster: dict, window_only: bool = False) -> dict[str, list[dict]]:
    """Morning plan: {'morning': [...], 'finisher': [...]}.

    Each athlete is placed by `morning_kind` on their own clock. With `window_only`, only
    athletes whose local hour is in the morning window (7 to 11) are considered. Nobody gets
    the final-score email while any athlete is still on the last day.
    """
    morning = {kind: [] for kind in MORNING_KINDS}

    # The final email links each athlete's Wrapped, which shows everyone's month: it waits
    # until nobody is still on the last day (Rome is done hours before Los Angeles).
    someone_still_on = any(
        common.local_clock(person).phase == 'during'
        and common.local_clock(person).day_number == roster['total_days']
        for person in roster['participants'])

    for person in roster['participants']:
        if window_only and not in_morning_window(common.local_clock(person)):
            continue

        kind = morning_kind(person, roster['total_days'])

        if kind == 'finisher' and someone_still_on:
            continue

        if kind:
            morning[kind].append(person)

    return morning


def in_last_call_window(clock: common.LocalClock) -> bool:
    """True during the athlete's challenge when 0 < seconds_left <= 5400 (database clock)."""
    return clock.phase == 'during' and 0 < clock.seconds_left <= LAST_CALL_WINDOW_SECONDS


def select_last_call(roster: dict) -> list[dict]:
    """Athletes in the last 90 minutes of their own day who have not logged."""
    return [
        person for person in roster['participants']
        if in_last_call_window(common.local_clock(person))
        and person.get('checked_in_today') is False
    ]


def plan(job: str, roster: dict) -> list[tuple[str, dict]]:
    """Every (kind, participant) pair the job covers now, in sending order.

    'due' is everything each athlete is due at this moment on their own clock: a welcome
    that was never sent, the morning-time emails inside the morning window, and the last
    call inside its window. 'morning' is the same morning-time emails for everyone,
    whatever the hour. Both start with the pending welcomes, so that a new athlete reads
    the welcome before the first morning email.
    """
    if job not in JOBS:
        raise ValueError(f'unknown job {job!r}')

    if job == 'last_call':
        return [('last_call', person) for person in select_last_call(roster)]

    pairs = [('welcome', person) for person in select_welcome(roster)]

    if job == 'welcome':
        return pairs

    morning = plan_morning(roster, window_only=(job == 'due'))

    for kind in MORNING_KINDS:
        pairs.extend((kind, person) for person in morning[kind])

    if job == 'due':
        pairs.extend(('last_call', person) for person in select_last_call(roster))

    return pairs


def pending(pairs: list[tuple[str, dict]]) -> list[tuple[str, dict]]:
    """Drop every pair whose kind is already in the participant's emails_sent.

    Kinds in emails_sent that are no longer planned ('eliminated', from before the points
    rule) match nothing and so change nothing.
    """
    return [
        (kind, person) for kind, person in pairs
        if kind not in (person.get('emails_sent') or [])
    ]


# =============================================================================
# Daily content and its GIF
# =============================================================================

def daily_content(roster: dict, day: str) -> tuple[emails.DailyContent | None, str]:
    """The content of one local day from the roster's `contents`. Returns (content, note).

    The content is None, and the note says why, when the day has no row or the row is
    unusable; the morning email then falls back to `generic_content`.
    """
    row = roster['contents'].get(day)

    if row is None:
        return None, f'no content row for {day}: generic text used'

    try:
        return emails.DailyContent.from_row(row), ''
    except ValueError as exc:
        return None, f'unusable content row for {day} ({exc}): generic text used'


def generic_content(clock: common.LocalClock) -> emails.DailyContent:
    """Short morning text for a day without content, with the athlete's own deadline."""
    return emails.DailyContent(
        subject=f'Day {clock.day_number}: your target is waiting',
        headline=GENERIC_HEADLINE,
        lines=GENERIC_LINES + (f'The deadline is {emails.deadline_phrase(clock.label)}.',),
    )


def prepare_day(roster: dict, day: str, out_dir: Path) -> tuple[
        emails.DailyContent | None, list[dict], list[str]]:
    """Content and attachments of one local day. Returns (content, attachments, notes).

    The GIF is downloaded once to DIR/gif_<day>.gif and comes first; it is missing when
    the day has no GIF or the download fails, and the notes say which. A file listed in
    DAY_FILES for the day follows it (see day_file_attachments).
    """
    content, content_note = daily_content(roster, day)

    if content is None:
        return None, [], [content_note]

    files, file_notes = day_file_attachments(day, out_dir)

    if not content.gif_url:
        return content, files, [f'no GIF for {day}'] + file_notes

    gif_path = out_dir / GIF_FILE_PATTERN.format(day=day)

    try:
        size = download_gif(content.gif_url, gif_path)
    except GifError as exc:
        return content, files, [f'no GIF for {day}: {exc}'] + file_notes

    gif_note = f'GIF for {day} attached ({size / 1e6:.1f} MB)'
    return content, [gif_attachment(gif_path)] + files, [gif_note] + file_notes


def day_file_attachments(day: str, out_dir: Path) -> tuple[list[dict], list[str]]:
    """Regular attachments for the morning email of `day` (DAY_FILES), and notes.

    The file is copied into DIR so that the sending agent finds it next to the GIF. A
    missing file is left out, and the note says so; the email still goes out.
    """
    if day not in DAY_FILES:
        return [], []

    source, filename, mime_type = DAY_FILES[day]

    if not source.is_file():
        return [], [f'{filename} for {day} not found, not attached']

    copy = (out_dir / DAY_FILE_PATTERN.format(day=day, name=filename)).resolve()
    data = source.read_bytes()
    copy.write_bytes(data)
    digest = hashlib.sha256(data).hexdigest()
    attachment = {
        'content': f'sha256:{digest}:{copy}',
        'filename': filename,
        'mimeType': mime_type,
        'inline': False,
    }
    return [attachment], [f'{filename} attached for {day}']


def download_gif(url: str, path: Path) -> int:
    """Download a GIF to `path` and return its size in bytes.

    Raises GifError when the address is not https, the server does not answer 200, the
    download takes over 30 s, the file is over 4 MB, or it is not a GIF. Nothing is
    written in those cases.
    """
    if not url.startswith('https://'):
        raise GifError('the address is not https')

    deadline = time.monotonic() + GIF_TIMEOUT_SECONDS
    data = bytearray()

    try:
        response = common.http_request('GET', url, timeout=GIF_TIMEOUT_SECONDS, stream=True)
    except requests.RequestException as exc:
        raise GifError(f'network error ({type(exc).__name__})') from exc

    try:
        if response.status_code != 200:
            raise GifError(f'HTTP {response.status_code}')

        for chunk in response.iter_content(chunk_size=65536):
            data.extend(chunk)

            if len(data) > GIF_MAX_BYTES:
                raise GifError(f'the file is over {GIF_MAX_BYTES // (1024 * 1024)} MB')

            if time.monotonic() > deadline:
                raise GifError(f'the download took over {GIF_TIMEOUT_SECONDS:.0f} s')
    except requests.RequestException as exc:
        raise GifError(f'network error ({type(exc).__name__})') from exc
    finally:
        response.close()

    if bytes(data[:6]) not in GIF_SIGNATURES:
        raise GifError('the file is not a GIF')

    path.write_bytes(data)
    return len(data)


def gif_attachment(path: Path) -> dict:
    """Inline attachment entry for the Gmail connector.

    `content` is a file reference: 'sha256:<hex digest of the file>:<absolute path>'.
    The first attachment of an email is addressed in its HTML as cid:att0.
    """
    path = path.resolve()
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    return {
        'content': f'sha256:{digest}:{path}',
        'filename': GIF_ATTACHMENT_NAME,
        'mimeType': 'image/gif',
        'inline': True,
    }


# =============================================================================
# prepare
# =============================================================================

def clear_out_dir(out_dir: Path) -> None:
    """Create the folder and remove the files of an earlier run (NNN.json, GIFs, files)."""
    out_dir.mkdir(parents=True, exist_ok=True)

    for old in out_dir.glob('[0-9][0-9][0-9].json'):
        old.unlink()

    for old in out_dir.glob(GIF_FILE_PATTERN.format(day='*')):
        old.unlink()

    for old in out_dir.glob(DAY_FILE_PATTERN.format(day='*', name='*')):
        old.unlink()

    (out_dir / OLD_GIF_FILE_NAME).unlink(missing_ok=True)


def _nothing_to_send_note(job: str, roster: dict) -> str:
    """Why a job with nothing planned has nothing to send."""
    clocks = [common.local_clock(person) for person in roster['participants']]

    if job == 'due':
        return 'nothing is due right now'

    if job == 'last_call' and not any(in_last_call_window(clock) for clock in clocks):
        return 'nobody is in the last 90 minutes of their day'

    if job == 'last_call':
        return 'everyone in the last 90 minutes of their day has logged today'

    if job == 'morning':
        return (
            f"no morning email today (Central: phase {roster['phase']}, "
            f"day {roster['day_number']})"
        )

    return 'nobody new to welcome'


def prepare(job: str, roster: dict, out_dir: Path, site_url: str) -> dict:
    """Write one file per email to send and return the summary printed to stdout.

    A participant whose clock cannot be read, or whose email cannot be rendered (a broken
    record), is left out and named in the note; the others are still prepared. The
    summary's today, phase and day_number are the roster's (Central) ones.
    """
    readable, unreadable = split_readable(roster['participants'])
    readable_roster = dict(roster, participants=readable)

    planned = plan(job, readable_roster)
    todo = pending(planned)
    notes = []

    clear_out_dir(out_dir)

    # ---- Morning content and GIF, once per local day that gets a morning email ----
    morning_days = sorted({
        common.local_clock(person).today for kind, person in todo if kind == 'morning'
    })
    contents = {}
    attachments = {}

    for day in morning_days:
        contents[day], attachments[day], day_notes = prepare_day(roster, day, out_dir)
        notes.extend(day_notes)

    def render_morning(person: dict) -> emails.Email:
        clock = common.local_clock(person)
        content = contents[clock.today] or generic_content(clock)
        gif_attached = any(item['inline'] for item in attachments[clock.today])
        return emails.render_morning(person, roster, content, site_url, gif_attached=gif_attached)

    renderers = {
        'welcome': lambda person: emails.render_welcome(person, roster, site_url),
        'morning': render_morning,
        'last_call': lambda person: emails.render_last_call(person, roster, site_url),
        'finisher': lambda person: emails.render_finisher(person, roster, site_url),
    }

    # ---- One file per email ----
    files = []
    counts = {}
    broken = []

    for kind, person in todo:
        try:
            common.check_participant(person)
            email = renderers[kind](person)
        except Exception as exc:    # one bad record must not stop the others
            person_id = str(person.get('id', '?'))
            broken.append(person_id)
            log.error(
                'cannot render the %s email for participant %s (%s): %s: %s',
                kind, person_id, common.mask_email(person.get('email')),
                type(exc).__name__, exc,
            )
            continue

        if kind == 'morning':
            email_attachments = attachments[common.local_clock(person).today]
        else:
            email_attachments = []

        record = {
            'participant_id': person['id'],
            'kind': kind,
            'to': person['email'],
            'subject': email.subject,
            'text': email.text,
            'html': email.html,
            'attachments': email_attachments,
        }
        path = out_dir.resolve() / f'{len(files) + 1:03d}.json'
        path.write_text(json.dumps(record, ensure_ascii=False, indent=1), encoding='utf-8')

        files.append(str(path))
        counts[kind] = counts.get(kind, 0) + 1

    # ---- Summary ----
    skipped = len(planned) - len(todo)

    if counts:
        notes.insert(0, ', '.join(f'{count} {kind}' for kind, count in counts.items()))
    elif not planned:
        notes.insert(0, _nothing_to_send_note(job, readable_roster))

    if skipped:
        notes.append(f'{skipped} skipped (already sent)')

    if broken:
        notes.append(f"{len(broken)} could not be rendered (participant {', '.join(broken)})")

    if unreadable:
        ids = ', '.join(str(person.get('id', '?')) for person in unreadable)
        notes.append(f'{len(unreadable)} left out, clock unreadable (participant {ids})')

    return {
        'job': job,
        'today': roster['today'],
        'phase': roster['phase'],
        'day_number': roster['day_number'],
        'count': len(files),
        'files': files,
        'note': '; '.join(notes),
    }


def fetch_roster(fixture: str | None) -> dict:
    """The roster from a fixture file, or from the database with the mailer key."""
    if fixture:
        return common.validate_roster(common.load_json(fixture, 'fixture'))

    key = common.require_env('AOR_MAILER_KEY')
    database = common.Database.from_env()
    roster = common.validate_roster(database.rpc('mailer_roster', {'p_key': key}))

    # The radio episodes, for the morning line about a duel that has one. Optional: without
    # them the emails simply have no such line.
    try:
        reply = database.rpc('radio_list', {})
        roster['radio_episodes'] = reply.get('episodes', []) if isinstance(reply, dict) else []
    except (common.DatabaseError, common.ConfigError) as exc:
        log.warning('radio episodes not read: %s', exc)
        roster['radio_episodes'] = []

    # Public ids by name, for the link to each athlete's Wrapped in the final email. Names
    # that two athletes share are left out (their link opens the list of everyone).
    try:
        athletes = database.rpc('leaderboard', {}).get('athletes') or []
        names = [a.get('name') for a in athletes]
        roster['public_ids'] = {a['name']: a['public_id'] for a in athletes
                                if a.get('public_id') and names.count(a.get('name')) == 1}
    except (common.DatabaseError, common.ConfigError, AttributeError) as exc:
        log.warning('public ids not read: %s', exc)
        roster['public_ids'] = {}

    return roster


# =============================================================================
# sent
# =============================================================================

def record_sent(path: str, message_id: str | None, dry_run: bool) -> str:
    """Record one prepared email as sent. Returns the line to print."""
    record = common.load_json(path, 'email file')

    if not isinstance(record, dict):
        raise common.ConfigError(f'The email file {path} is not a JSON object.')

    participant_id = record.get('participant_id')
    kind = record.get('kind')

    if not isinstance(participant_id, str) or not participant_id:
        raise common.ConfigError(f'The email file {path} has no participant_id.')

    if kind not in common.EMAIL_KINDS:
        raise common.ConfigError(f'The email file {path} has an unknown kind {kind!r}.')

    if dry_run:
        return 'dry run: nothing logged'

    key = common.require_env('AOR_MAILER_KEY')
    database = common.Database.from_env()
    logged = database.rpc('mailer_log_email', {
        'p_key': key,
        'p_participant_id': participant_id,
        'p_kind': kind,
        'p_provider_id': message_id,
    })

    if logged is True:
        return 'logged'

    if logged is False:
        return 'already logged'

    raise common.DatabaseError(f'mailer_log_email returned {logged!r}, expected true or false')


# =============================================================================
# Command line
# =============================================================================

def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog='python3 -m jobs.mailer')
    commands = parser.add_subparsers(dest='command', required=True)

    prepare_parser = commands.add_parser('prepare', help='write the emails to send as files')
    prepare_parser.add_argument('job', choices=JOBS)
    prepare_parser.add_argument('--out', metavar='DIR', required=True, help='folder to write')
    prepare_parser.add_argument(
        '--fixture', metavar='PATH',
        help='read the roster from this JSON file instead of the database (no key needed)',
    )

    sent_parser = commands.add_parser('sent', help='record one prepared email as sent')
    sent_parser.add_argument('file', metavar='DIR/NNN.json')
    sent_parser.add_argument('--message-id', metavar='ID', help='id returned by the Gmail tool')
    sent_parser.add_argument('--dry-run', action='store_true', help='check the file, log nothing')

    return parser


def main(argv: list[str] | None = None) -> int:
    """Run one command. Returns 0, 1 (database, network or roster) or 2 (settings)."""
    args = build_parser().parse_args(argv)
    common.setup_logging()

    try:
        if args.command == 'prepare':
            roster = fetch_roster(args.fixture)
            summary = prepare(args.job, roster, Path(args.out), common.site_url())
            print(json.dumps(summary))
        else:
            print(record_sent(args.file, args.message_id, args.dry_run))
    except common.ConfigError as exc:
        log.error('%s: %s', args.command, exc)
        return common.EXIT_CONFIG
    except (common.DatabaseError, common.RosterError, OSError) as exc:
        log.error('%s: %s', args.command, exc)
        return common.EXIT_FAILED

    return common.EXIT_OK


if __name__ == '__main__':
    sys.exit(main())
