"""Shared plumbing for the Advent of Reps mailer.

Settings: the database address and the publishable key are read from the site's own
config file (docs/assets/js/config.js), so there is one source of truth. The environment
variables AOR_REST_URL and AOR_PUBLIC_KEY replace them for local tests. The only secret is
AOR_MAILER_KEY, which the database checks; it is never logged.

Every athlete has their own day, in the time zone they picked. An athlete's current day,
local hour and time left until their midnight always come from the roster returned by the
database (database clock), never from the clock of this machine. The roster's top-level
day is the Central one, which is only the header of the challenge.

Nobody is ever out. Two measures are kept: days (a day counts when the full target is
reached before the athlete's own midnight; the roster key is still `points`) and points
(`score`, the work itself, scored like a decathlon table). The place is by points. The
roster carries both for each athlete (see score_of).

Some days have a special rule (a tough day or a theme day). The roster carries the rule of
each athlete's own day as `today_rule`, null on an ordinary day (see today_rule_label).
"""

from __future__ import annotations

import datetime
import json
import logging
import os
import re
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import requests

# =============================================================================
# Constants
# =============================================================================

DEFAULT_SITE_URL = 'https://gabrielemontefalcone.com/adventofreps'
CONFIG_JS_PATH = Path(__file__).resolve().parent.parent / 'docs' / 'assets' / 'js' / 'config.js'

HTTP_TIMEOUT_SECONDS = 30.0

LEGACY_JWT_PREFIX = 'eyJ'         # an old-style Supabase anon key is a JWT
DB_ATTEMPTS = 3
DB_RETRY_SECONDS = 2.0            # wait before the 2nd attempt, doubled before the 3rd
BAD_KEY_MESSAGE = 'bad_key'       # what the database raises for a wrong mailer key

# The kinds recorded from now on. 'finisher' is the final-score email, which everyone gets.
# An athlete's emails_sent may still hold the kind 'eliminated' from before the points rule;
# it is ignored.
EMAIL_KINDS = ('welcome', 'morning', 'last_call', 'finisher')
PHASES = ('before', 'during', 'after')

# Smallest valid value of each integer field of an athlete's score (see score_of).
# There is no largest: a record is never refused because its score looks large.
SCORE_MINIMUMS = {
    'points': 0,
    'score': 0,
    'score_today': 0,
    'streak': 0,
    'rank': 1,
    'first_day_number': 1,
    'possible_days': 1,
}

# The five zones an athlete can pick (IANA name: label), as in the database and on the site.
# Emails say "midnight, <label> time".
ZONE_LABELS = {
    'America/New_York': 'Eastern',
    'America/Chicago': 'Central',
    'America/Denver': 'Mountain',
    'America/Los_Angeles': 'Pacific',
    'Europe/Rome': 'Italy',
}

EXIT_OK = 0
EXIT_FAILED = 1
EXIT_CONFIG = 2

log = logging.getLogger('aor')


# =============================================================================
# Errors
# =============================================================================

class ConfigError(RuntimeError):
    """A setting is missing or wrong, or a command line argument is unusable."""


class DatabaseError(RuntimeError):
    """A database call failed after its retries."""


class RosterError(ValueError):
    """The roster does not have the shape the mailer relies on."""


# =============================================================================
# Settings
# =============================================================================

def optional_env(name: str) -> str:
    """Value of an environment variable, or '' when it is unset or blank."""
    return os.environ.get(name, '').strip()


def require_env(name: str) -> str:
    """Value of an environment variable; raises ConfigError naming it when missing."""
    value = optional_env(name)

    if not value:
        raise ConfigError(f'Missing environment variable {name}. See jobs/README.md.')

    return value


def site_url() -> str:
    """Public address of the site, without a trailing slash."""
    return (optional_env('SITE_URL') or DEFAULT_SITE_URL).rstrip('/')


def read_site_config(path: Path | None = None) -> dict:
    """{'supabaseUrl', 'supabaseKey'} as written in the site's config.js."""
    path = path or CONFIG_JS_PATH

    try:
        source = path.read_text(encoding='utf-8')
    except OSError as exc:
        raise ConfigError(f'Cannot read {path}: {exc.strerror}.') from exc

    values = {}

    for name in ('supabaseUrl', 'supabaseKey'):
        match = re.search(name + r'''\s*:\s*['"]([^'"]*)['"]''', source)

        if not match or not match.group(1).strip():
            raise ConfigError(f'{path} has no value for {name}.')

        values[name] = match.group(1).strip()

    return values


def setup_logging() -> None:
    """Log to stderr: stdout is reserved for the mailer's own output."""
    logging.basicConfig(
        level=logging.INFO,
        format='%(asctime)s %(levelname)s %(message)s',
        stream=sys.stderr,
    )


def mask_email(address: Any) -> str:
    """'ada@example.com' -> 'a***@example.com'. Logs never carry a full address."""
    if not isinstance(address, str) or '@' not in address:
        return '***'

    local, _, domain = address.partition('@')
    return f'{local[:1]}***@{domain}'


# =============================================================================
# HTTP
# =============================================================================

def http_request(method: str, url: str, **kwargs: Any) -> requests.Response:
    """The single doorway for every HTTP call (tests replace it)."""
    kwargs.setdefault('timeout', HTTP_TIMEOUT_SECONDS)
    return requests.request(method, url, **kwargs)


def _json_body(response: requests.Response) -> Any:
    """Decoded JSON body, or None when the body is empty or not JSON."""
    try:
        return response.json()
    except ValueError:
        return None


# =============================================================================
# Database: Supabase REST API with the publishable key
# =============================================================================

class Database:
    """Minimal client for the two mailer functions of the database.

    The publishable key travels in the `apikey` header. Supabase wants new-style keys
    (`sb_publishable_...`) there and nowhere else; only an old JWT key is also sent as
    `Authorization: Bearer`. Without a key (bare local PostgREST) neither header is sent.

    Both functions are idempotent, so a failed attempt (network error or 5xx) is repeated.
    """

    def __init__(self, base_url: str, public_key: str = '') -> None:
        if not base_url.startswith(('http://', 'https://')):
            raise ConfigError(f'The database address must start with http(s)://, got {base_url!r}.')

        self.base_url = base_url.rstrip('/')
        self._headers = {'Content-Type': 'application/json'}

        if public_key:
            self._headers['apikey'] = public_key

        if public_key.startswith(LEGACY_JWT_PREFIX):
            self._headers['Authorization'] = f'Bearer {public_key}'

    @classmethod
    def from_env(cls) -> 'Database':
        """Address and key from config.js, or from AOR_REST_URL and AOR_PUBLIC_KEY.

        AOR_REST_URL is the full REST base (for example http://127.0.0.1:3000). When it is
        set, config.js is not read and the key is AOR_PUBLIC_KEY alone (possibly empty).
        """
        rest_url = optional_env('AOR_REST_URL')

        if rest_url:
            return cls(rest_url, optional_env('AOR_PUBLIC_KEY'))

        config = read_site_config()
        base_url = config['supabaseUrl'].rstrip('/') + '/rest/v1'
        return cls(base_url, optional_env('AOR_PUBLIC_KEY') or config['supabaseKey'])

    def rpc(self, name: str, body: dict) -> Any:
        """Call a database function and return its decoded result.

        Raises ConfigError when the database rejects the mailer key and DatabaseError for
        every other failure. The request body (which holds the key) is never logged.
        """
        url = f'{self.base_url}/rpc/{name}'
        error = ''

        for attempt in range(1, DB_ATTEMPTS + 1):
            try:
                response = http_request('POST', url, headers=self._headers, json=body)
            except requests.RequestException as exc:
                error = f'network error ({type(exc).__name__})'
            else:
                if response.status_code < 300:
                    return _json_body(response)

                reply = _json_body(response)
                message = reply.get('message') if isinstance(reply, dict) else None

                if message == BAD_KEY_MESSAGE:
                    raise ConfigError(
                        'The database rejected the mailer key (bad_key). '
                        'Check the AOR_MAILER_KEY secret.'
                    )

                error = f'HTTP {response.status_code}: {message or response.text[:300]}'

                if response.status_code < 500:
                    break

            if attempt < DB_ATTEMPTS:
                time.sleep(DB_RETRY_SECONDS * 2 ** (attempt - 1))

        raise DatabaseError(f'{name} failed: {error}')


# =============================================================================
# Roster
# =============================================================================

@dataclass(frozen=True)
class Email:
    """One rendered email."""

    subject: str
    html: str
    text: str


def validate_roster(roster: Any) -> dict:
    """Check the fields the mailer relies on; raises RosterError naming the bad field."""
    if not isinstance(roster, dict):
        raise RosterError('The roster must be a JSON object.')

    if roster.get('phase') not in PHASES:
        raise RosterError(f"Roster field 'phase' must be one of {PHASES}.")

    for name in ('today', 'start_date', 'end_date'):
        try:
            datetime.date.fromisoformat(roster.get(name))
        except (TypeError, ValueError):
            raise RosterError(f"Roster field '{name}' must be a YYYY-MM-DD date.") from None

    for name in ('day_number', 'total_days', 'seconds_left', 'total'):
        if not _is_integer(roster.get(name)):
            raise RosterError(f"Roster field '{name}' must be an integer.")

    people = roster.get('participants')

    if not isinstance(people, list) or not all(isinstance(p, dict) for p in people):
        raise RosterError("Roster field 'participants' must be a list of objects.")

    content = roster.get('content')

    if content is not None and not isinstance(content, dict):
        raise RosterError("Roster field 'content' must be an object or null.")

    if not isinstance(roster.get('contents'), dict):
        raise RosterError(
            "Roster field 'contents' must be an object keyed by date. Is the database "
            'on the schema with time zones (supabase/schema.sql)?'
        )

    for person in people:
        try:
            score = score_of(person)
            _check_days_fit(score, roster['total_days'])
            today_rule_label(person)
        except ValueError as exc:
            raise RosterError(
                f"Participant {person.get('id', '?')}: {exc}. Is the database on the "
                'schema with points (supabase/schema.sql)?'
            ) from None

    return roster


def _is_integer(value: Any) -> bool:
    """True for an int that is not a bool (JSON true and false are not counts)."""
    return isinstance(value, int) and not isinstance(value, bool)


def _check_days_fit(score: Score, total_days: int) -> None:
    """Raise ValueError when an athlete's days do not fit in the challenge."""
    for name in ('first_day_number', 'possible_days'):
        if getattr(score, name) > total_days:
            raise ValueError(
                f"participant field '{name}' must be at most total_days ({total_days})"
            )


@dataclass(frozen=True)
class LocalClock:
    """Where one athlete is in their own day, as the database sees it."""

    tz: str                 # IANA name of the zone in effect today
    label: str              # zone label for prose, for example 'Italy'
    today: str              # the athlete's current day, 'YYYY-MM-DD'
    day_number: int         # 1 on the first challenge day, 0 or less before it
    phase: str              # 'before', 'during' or 'after', by the athlete's own day
    hour: int               # wall-clock hour in tz, 0 to 23
    seconds_left: int       # seconds until the athlete's own midnight


def local_clock(person: dict) -> LocalClock:
    """The athlete's own clock from a participant record.

    Raises ValueError naming the field when the zone is not one of the five, the day is
    not a date, the phase is unknown, the hour is outside 0 to 23, or a count is not an
    integer.
    """
    tz = person.get('tz')

    if tz not in ZONE_LABELS:
        raise ValueError(f"participant field 'tz' must be one of {tuple(ZONE_LABELS)}")

    today = person.get('local_today')

    try:
        datetime.date.fromisoformat(today)
    except (TypeError, ValueError):
        raise ValueError("participant field 'local_today' must be a YYYY-MM-DD date") from None

    phase = person.get('local_phase')

    if phase not in PHASES:
        raise ValueError(f"participant field 'local_phase' must be one of {PHASES}")

    for name in ('local_day_number', 'local_hour', 'seconds_left'):
        value = person.get(name)

        if not isinstance(value, int) or isinstance(value, bool):
            raise ValueError(f"participant field '{name}' must be an integer")

    if not 0 <= person['local_hour'] <= 23:
        raise ValueError("participant field 'local_hour' must be between 0 and 23")

    return LocalClock(
        tz=tz,
        label=ZONE_LABELS[tz],
        today=today,
        day_number=person['local_day_number'],
        phase=phase,
        hour=person['local_hour'],
        seconds_left=person['seconds_left'],
    )


@dataclass(frozen=True)
class Score:
    """Where one athlete stands on days and points, as the database counts them."""

    points: int             # completed days (the roster key keeps its old name)
    score: int              # points: the work itself, summed over the challenge so far
    score_today: int        # points from the work of the athlete's current day so far
    streak: int             # current run of consecutive completed days
    rank: int               # 1 = most points (score); athletes with equal scores share a place
    first_day_number: int   # first day the athlete could score: 1 unless they joined late
    possible_days: int      # the most they can score: total_days - first_day_number + 1
    missed_yesterday: bool  # their previous day was one they could score and did not log


def score_of(person: dict) -> Score:
    """The athlete's score from a participant record.

    Raises ValueError naming the field when a count is not an integer or is below its
    minimum (0 for points, score, score_today and streak, 1 for rank, first_day_number and
    possible_days), or when missed_yesterday is not true or false. Days (points) above
    possible_days and a score of any size are accepted: a record corrected by hand must not
    stop everyone's emails.
    """
    for name, minimum in SCORE_MINIMUMS.items():
        value = person.get(name)

        if not _is_integer(value):
            raise ValueError(f"participant field '{name}' must be an integer")

        if value < minimum:
            raise ValueError(f"participant field '{name}' must be at least {minimum}")

    missed_yesterday = person.get('missed_yesterday')

    if not isinstance(missed_yesterday, bool):
        raise ValueError("participant field 'missed_yesterday' must be true or false")

    return Score(
        points=person['points'],
        score=person['score'],
        score_today=person['score_today'],
        streak=person['streak'],
        rank=person['rank'],
        first_day_number=person['first_day_number'],
        possible_days=person['possible_days'],
        missed_yesterday=missed_yesterday,
    )


def today_rule_label(person: dict) -> str | None:
    """The one public line of the special rule of the athlete's day, or None.

    `today_rule` is optional: absent or null on an ordinary day, otherwise an object with a
    non-empty `label` string. Raises ValueError naming the field for anything else.
    """
    rule = person.get('today_rule')

    if rule is None:
        return None

    if not isinstance(rule, dict):
        raise ValueError("participant field 'today_rule' must be an object or null")

    label = rule.get('label')

    if not isinstance(label, str) or not label.strip():
        raise ValueError("participant field 'today_rule.label' must be a non-empty string")

    return ' '.join(label.split())


def check_participant(person: dict) -> None:
    """Raise ValueError unless the record has what an email needs."""
    for name in ('id', 'email', 'name', 'token'):
        value = person.get(name)

        if not isinstance(value, str) or not value.strip():
            raise ValueError(f"participant field '{name}' is missing or empty")

    if '@' not in person['email']:
        raise ValueError("participant field 'email' is not an address")


def load_json(path: str, what: str) -> Any:
    """Read a JSON file; raises ConfigError saying what the file was meant to be."""
    try:
        return json.loads(Path(path).read_text(encoding='utf-8'))
    except OSError as exc:
        raise ConfigError(f'Cannot read the {what} {path}: {exc.strerror}.') from exc
    except ValueError as exc:
        raise ConfigError(f'The {what} {path} is not valid JSON: {exc}.') from exc
