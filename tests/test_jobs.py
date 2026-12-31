"""Tests for the mailer. No network: the HTTP doorway of the jobs is replaced.

Run from the repository root:

    python3 -m pytest tests/test_jobs.py
"""

from __future__ import annotations

import hashlib
import html
import json
import re
from pathlib import Path

import pytest
import requests

from jobs import common, emails, mailer

SITE = common.DEFAULT_SITE_URL
MAILER_KEY = 'mailer-key-0123456789abcdef0123456789abcdef'
PUBLIC_KEY = 'sb_publishable_test'
DB_URL = 'https://db.example.test'
GIF_URL = 'https://media.giphy.com/media/abc123/giphy.gif'
GIF_BYTES = b'GIF89a' + bytes(range(256)) * 8
NEXT_GIF_URL = 'https://media.giphy.com/media/def456/giphy.gif'     # the following day's GIF
NEXT_GIF_BYTES = b'GIF89a' + bytes(range(255, -1, -1)) * 4
TODAY = '2026-12-15'            # day 9 of the challenge
TOMORROW = '2026-12-16'
CLOCK_FIELDS = ('tz', 'local_today', 'local_day_number', 'local_phase', 'local_hour',
                'seconds_left')
ENV_NAMES = ('AOR_MAILER_KEY', 'AOR_REST_URL', 'AOR_PUBLIC_KEY', 'SITE_URL')
HTML_LIMITS = {'welcome': 3600, 'morning': 3000, 'last_call': 3000, 'finisher': 3000}
MOVES_HTML_LIMIT = 3700         # a morning with several big-move lines, about a welcome's length
WORD_LIMIT = 100                # the one paragraph of an email: about 50 words, 100 at most
NEWS_HTML_LIMIT = 4000          # the same morning on a day with a line of news
NEWS_WORD_LIMIT = 65            # a line of news after it, on a day that has one
DAILY_CONTENT_SQL = Path(__file__).resolve().parent.parent / 'supabase' / 'daily_content.sql'


# =============================================================================
# Helpers
# =============================================================================

def person(number, name='Ada', **fields):
    """One participant record: in from day 1, no days or points yet, not logged, unless told
    otherwise. `points` is the number of days done; `score` is the points.

    The record has no clock of its own (tz, local_today, ...) unless `fields` gives one:
    make_roster puts every such athlete on Central, on the roster's day.
    """
    record = {
        'id': f'00000000-0000-4000-8000-{number:012d}',
        'email': f'user{number}@example.com',
        'name': name,
        'token': f'{number:02d}' + 'ab12cd34' * 7 + 'ef5678',     # 64 characters, as stored
        'created_at': '2026-12-06T12:00:00+00:00',
        'miles': 3.0,
        'pushups': None,
        'situps': None,
        'checked_in_today': False,
        'points': 0,
        'score': 0,
        'score_today': 0,
        'streak': 0,
        'rank': 1,
        'first_day_number': 1,
        'possible_days': 25,
        'missed_yesterday': False,
        'emails_sent': ['welcome'],
    }
    record.update(fields)
    return record


def content_row(**fields):
    """The longest of the 25 pre-written days (December 21)."""
    row = {
        'day': '2026-12-15',
        'subject': 'Day 15: The shortest day of the year',
        'headline': 'Least daylight. Same reps.',
        'body': (
            'Today has less daylight than any other day of the year. '
            'The deadline is still midnight. No discount for darkness. '
            'The good news: from tomorrow, every day is a little brighter. '
            'Earn it. Log before the sun gives up.'
        ),
        'gif_url': GIF_URL,
        'gif_id': 'abc123',
        'gif_query': 'dark winter morning',
        'source': 'prewritten',
    }
    row.update(fields)
    return row


def on_own_clock(record, phase, day_number, seconds_left, hour):
    """A copy of the record with the Central clock of the roster where it has none."""
    central = {
        'tz': 'America/Chicago',
        'local_today': TODAY,
        'local_day_number': day_number,
        'local_phase': phase,
        'local_hour': hour,
        'seconds_left': seconds_left,
        'progress': {
            name: None if record[name] is None else 0 for name in ('miles', 'pushups', 'situps')
        },
    }
    return {**central, **record}


def make_roster(people, phase='during', day_number=9, seconds_left=4200, content='default',
                hour=7, contents=None):
    """A roster on the Central day 2026-12-15. `contents` defaults to that day's `content`."""
    row = content_row() if content == 'default' else content

    if contents is None:
        contents = {} if row is None else {TODAY: row}

    return {
        'phase': phase,
        'today': TODAY,
        'day_number': day_number,
        'total_days': 25,
        'start_date': '2026-12-07',
        'end_date': '2026-12-31',
        'seconds_left': seconds_left,
        'total': len(people),
        'participants': [
            on_own_clock(p, phase, day_number, seconds_left, hour) for p in people
        ],
        'content': row,
        'contents': contents,
    }


def in_zone(tz, hour, seconds_left=None, today=TODAY, day_number=9, phase='during'):
    """Clock fields of an athlete in another zone, to pass to person().

    Unless given, seconds_left is the time from `hour` o'clock to midnight.
    """
    if seconds_left is None:
        seconds_left = (24 - hour) * 3600

    return {
        'tz': tz, 'local_today': today, 'local_day_number': day_number, 'local_phase': phase,
        'local_hour': hour, 'seconds_left': seconds_left,
    }


def numbers(people):
    """Short ids ('1', '2', ...) of participant records, for readable assertions."""
    return [str(int(p['id'][-12:])) for p in people]


def kinds_and_numbers(pairs):
    return [(kind, str(int(p['id'][-12:]))) for kind, p in pairs]


class FakeResponse:
    def __init__(self, status=200, body=None, raw=b''):
        self.status_code = status
        self.headers = {}
        self._body = body
        self._raw = raw
        self.text = '' if body is None else json.dumps(body)
        self.closed = False

    def json(self):
        if self._body is None:
            raise ValueError('no body')
        return self._body

    def iter_content(self, chunk_size=65536):
        for start in range(0, len(self._raw), chunk_size):
            yield self._raw[start:start + chunk_size]

    def close(self):
        self.closed = True


class FakeHttp:
    """Stands in for common.http_request: plays the database and the GIF host."""

    def __init__(self, roster=None):
        self.roster = roster
        self.calls = []                                 # (method, url, kwargs)
        self.gif_reply = FakeResponse(200, raw=GIF_BYTES)
        self.log_reply = FakeResponse(200, True)

    def __call__(self, method, url, **kwargs):
        self.calls.append((method, url, kwargs))

        if url == GIF_URL:
            if isinstance(self.gif_reply, Exception):
                raise self.gif_reply
            return self.gif_reply

        if url == NEXT_GIF_URL:
            return FakeResponse(200, raw=NEXT_GIF_BYTES)

        if kwargs['json'].get('p_key') != MAILER_KEY:
            return FakeResponse(400, {'code': 'P0001', 'message': 'bad_key', 'details': None})

        if url.endswith('/rpc/mailer_roster'):
            return FakeResponse(200, self.roster)

        if url.endswith('/rpc/mailer_log_email'):
            return self.log_reply

        raise AssertionError(f'unexpected request: {method} {url}')

    def urls(self):
        return [url for _, url, _ in self.calls]


@pytest.fixture(autouse=True)
def isolated(monkeypatch, tmp_path):
    """No real network, no waiting, no settings from the shell, and a known config.js."""
    def blocked(*args, **kwargs):
        raise AssertionError('a test tried to use the network')

    config_js = tmp_path / 'config.js'
    config_js.write_text(
        "export const CONFIG = {\n"
        f"  supabaseUrl: '{DB_URL}',\n"
        f"  supabaseKey: '{PUBLIC_KEY}',   // publishable key\n"
        "};\n"
    )

    monkeypatch.setattr(requests, 'request', blocked)
    monkeypatch.setattr(common.time, 'sleep', lambda seconds: None)
    monkeypatch.setattr(common, 'CONFIG_JS_PATH', config_js)

    for name in ENV_NAMES:
        monkeypatch.delenv(name, raising=False)


def install(monkeypatch, roster=None):
    http = FakeHttp(roster)
    monkeypatch.setattr(common, 'http_request', http)
    return http


def prepare(job, roster, out_dir):
    """Run `prepare` in-process and return (summary, records read back from the files)."""
    summary = mailer.prepare(job, common.validate_roster(roster), out_dir, SITE)
    records = [json.loads(Path(path).read_text(encoding='utf-8')) for path in summary['files']]
    return summary, records


def late_joiner(number, first_day_number, **fields):
    """A participant record whose first day is after day 1 (25 days in the challenge)."""
    return person(number, first_day_number=first_day_number,
                  possible_days=25 - first_day_number + 1, **fields)


def paragraphs(email):
    """The paragraphs of the plain-text body: kicker, headline, the prose, and the rest."""
    return email.text.split('\n\n')


def prose(email):
    """The one paragraph of prose of an email (after the kicker and the headline)."""
    return paragraphs(email)[2]


def word_count(text):
    return len(text.split())


def html_text(text):
    """Plain text as the emails write it in HTML."""
    return emails._esc(text)


def render_all(name='Ada', gif=True, tz='America/Chicago'):
    """One email of each kind, keyed by kind."""
    roster = make_roster([
        person(1, name=name, miles=10.0, pushups=500, situps=500, points=7, score=1083,
               score_today=241, streak=3, rank=2, missed_yesterday=True, tz=tz),
        person(2, points=8, score=1200, streak=8),
    ])
    somebody = roster['participants'][0]
    content = emails.DailyContent.from_row(roster['content'])

    return {
        'welcome': emails.render_welcome(somebody, roster, SITE),
        'morning': emails.render_morning(somebody, roster, content, SITE, gif_attached=gif),
        'last_call': emails.render_last_call(somebody, roster, SITE),
        'finisher': emails.render_finisher(somebody, roster, SITE),
    }


# =============================================================================
# Target formatting
# =============================================================================

@pytest.mark.parametrize('miles, pushups, situps, expected', [
    (3.0, 100, 200, '3 miles, 100 push-ups and 200 sit-ups'),
    (2.5, None, None, '2.5 miles'),
    (10, None, 100, '10 miles and 100 sit-ups'),
    (None, 50, 100, '50 push-ups and 100 sit-ups'),
    (None, None, 150, '150 sit-ups'),
    ('2.0', 50, None, '2 miles and 50 push-ups'),
])
def test_format_target(miles, pushups, situps, expected):
    assert emails.format_target(miles, pushups, situps) == expected


@pytest.mark.parametrize('miles, pushups, situps', [
    (None, None, None),
    (float('nan'), None, None),
    (-2, None, None),
    (None, 50.5, None),
    (None, True, None),
    ('many', None, None),
])
def test_format_target_rejects_bad_values(miles, pushups, situps):
    with pytest.raises(ValueError):
        emails.format_target(miles, pushups, situps)


# =============================================================================
# Who gets which email
# =============================================================================

def test_welcome_goes_to_everyone_not_yet_welcomed():
    people = [
        person(1),
        person(2, emails_sent=[]),
        person(3, emails_sent=['morning']),
        person(4, emails_sent=[], missed_yesterday=True),           # a miss changes nothing
        late_joiner(5, 9, emails_sent=[]),
    ]

    assert numbers(mailer.select_welcome(make_roster(people, phase='before'))) == [
        '2', '3', '4', '5',
    ]
    assert numbers(mailer.select_welcome(make_roster(people))) == ['2', '3', '4', '5']
    assert mailer.select_welcome(make_roster(people, phase='after', day_number=26)) == []


def test_morning_goes_to_everyone_during_the_challenge():
    people = [
        person(1, points=8, streak=8),
        person(2, points=9, streak=9, checked_in_today=True),
        person(3, points=7, missed_yesterday=True),                 # missed yesterday
        person(4, points=0, missed_yesterday=True),                 # has missed every day
        person(5, points=2, emails_sent=['welcome', 'eliminated']),     # was told "out" once
        late_joiner(6, 9),
    ]
    plan = mailer.plan_morning(make_roster(people, day_number=9))

    assert numbers(plan['morning']) == ['1', '2', '3', '4', '5', '6']
    assert plan['finisher'] == []


def test_final_score_goes_to_everyone_on_the_day_after_the_end():
    people = [
        person(1, points=25, streak=25),
        person(2, points=24, streak=0, rank=2, missed_yesterday=True),     # missed the last day
        person(3, points=0, rank=4, missed_yesterday=True),
        late_joiner(4, 3, points=20, rank=3),
    ]
    plan = mailer.plan_morning(make_roster(people, phase='after', day_number=26))

    assert plan['morning'] == []
    assert numbers(plan['finisher']) == ['1', '2', '3', '4']


def test_final_score_waits_until_nobody_is_still_on_the_last_day():
    rome_done = person(1, points=25, **in_zone('Europe/Rome', 8, today='2027-01-01',
                                                  day_number=26, phase='after'))
    la_still_on = person(2, points=24, **in_zone('America/Los_Angeles', 23,
                                                    today='2026-12-31', day_number=25))
    roster = make_roster([rome_done, la_still_on], phase='after', day_number=26)
    assert mailer.plan_morning(roster)['finisher'] == []

    la_done = person(2, points=24, **in_zone('America/Los_Angeles', 0, today='2027-01-01',
                                                day_number=26, phase='after'))
    roster = make_roster([rome_done, la_done], phase='after', day_number=26)
    assert numbers(mailer.plan_morning(roster)['finisher']) == ['1', '2']


@pytest.mark.parametrize('phase, day_number', [('before', 0), ('before', -3), ('after', 27)])
def test_morning_plan_is_empty_outside_the_challenge(phase, day_number):
    people = [person(1), person(2, points=24, missed_yesterday=True)]
    plan = mailer.plan_morning(make_roster(people, phase=phase, day_number=day_number))

    assert plan == {'morning': [], 'finisher': []}


def test_morning_job_starts_with_the_pending_welcomes():
    people = [
        person(1),
        person(2, emails_sent=[]),                                  # signed up overnight
        person(3, missed_yesterday=True),
    ]
    pairs = mailer.plan('morning', make_roster(people))

    assert kinds_and_numbers(pairs) == [
        ('welcome', '2'), ('morning', '1'), ('morning', '2'), ('morning', '3'),
    ]


def test_morning_job_sends_no_welcome_once_the_challenge_is_over():
    people = [person(1, emails_sent=[]), person(2, points=24, missed_yesterday=True)]
    pairs = mailer.plan('morning', make_roster(people, phase='after', day_number=26))

    assert kinds_and_numbers(pairs) == [('finisher', '1'), ('finisher', '2')]


def test_last_call_goes_to_everyone_who_has_not_logged():
    people = [
        person(1, points=8, streak=8),
        person(2, checked_in_today=True),
        person(3, points=0, missed_yesterday=True),                 # no longer filtered out
        person(4, points=3, emails_sent=['welcome', 'eliminated']),
    ]

    assert numbers(mailer.select_last_call(make_roster(people, seconds_left=4200))) == [
        '1', '3', '4',
    ]


@pytest.mark.parametrize('phase, seconds_left, expected', [
    ('during', 5400, True),     # 22:30, the edge of the window
    ('during', 4200, True),     # 22:50
    ('during', 1, True),
    ('during', 5401, False),    # too early
    ('during', 0, False),
    ('during', 86000, False),   # the task ran so late that the day rolled over
    ('before', 4200, False),
    ('after', 4200, False),
])
def test_last_call_window(phase, seconds_left, expected):
    roster = make_roster([person(1)], phase=phase, seconds_left=seconds_left)
    clock = common.local_clock(roster['participants'][0])

    assert mailer.in_last_call_window(clock) is expected
    assert bool(mailer.select_last_call(roster)) is expected


def test_every_kind_is_skipped_when_already_in_emails_sent():
    people = [
        person(1, emails_sent=['welcome', 'morning']),
        person(2, emails_sent=['welcome', 'last_call']),
        person(3, emails_sent=['welcome', 'morning', 'last_call']),
        person(4),
    ]
    roster = make_roster(people)

    morning = mailer.pending(mailer.plan('morning', roster))
    last_call = mailer.pending(mailer.plan('last_call', roster))

    assert kinds_and_numbers(morning) == [('morning', '2'), ('morning', '4')]
    assert kinds_and_numbers(last_call) == [('last_call', '1'), ('last_call', '4')]


def test_the_old_eliminated_kind_in_emails_sent_is_ignored(monkeypatch, tmp_path):
    install(monkeypatch)
    # Two athletes were told "You are out" before the points rule. They are back in.
    people = [
        person(1, name='Remo', points=1, missed_yesterday=True,
               emails_sent=['welcome', 'eliminated']),
        person(2, name='Rita', points=0, missed_yesterday=True, emails_sent=['eliminated']),
    ]
    roster = make_roster(people, day_number=3)

    assert kinds_and_numbers(mailer.pending(mailer.plan('due', roster))) == [
        ('welcome', '2'), ('morning', '1'), ('morning', '2'), ('last_call', '1'),
        ('last_call', '2'),
    ]

    summary, records = prepare('morning', roster, tmp_path / 'out')

    assert summary['note'].startswith('1 welcome, 2 morning;')
    assert [r['kind'] for r in records] == ['welcome', 'morning', 'morning']


# =============================================================================
# prepare: files, summary, GIF
# =============================================================================

def test_prepare_morning_writes_numbered_files_and_a_summary(monkeypatch, tmp_path):
    http = install(monkeypatch)
    people = [
        person(1),
        person(2, emails_sent=[]),
        person(3, emails_sent=['welcome', 'morning']),
        person(4, points=7, missed_yesterday=True),
    ]
    out_dir = tmp_path / 'out'
    out_dir.mkdir()
    (out_dir / '007.json').write_text('{}')          # left over from an earlier run
    (out_dir / 'gif.gif').write_bytes(b'old')        # written by the version before zones
    (out_dir / 'gif_2026-12-14.gif').write_bytes(b'old')
    (out_dir / 'notes.txt').write_text('keep me')

    summary, records = prepare('morning', make_roster(people), out_dir)

    assert summary['job'] == 'morning'
    assert (summary['today'], summary['phase']) == ('2026-12-15', 'during')
    assert summary['day_number'] == 9
    assert summary['count'] == 4
    assert [Path(path).name for path in summary['files']] == ['001.json', '002.json', '003.json',
                                                             '004.json']
    assert all(Path(path).is_absolute() for path in summary['files'])
    assert summary['note'] == (
        '1 welcome, 3 morning; GIF for 2026-12-15 attached (0.0 MB); '
        '1 skipped (already sent)'
    )
    assert not (out_dir / '007.json').exists() and (out_dir / 'notes.txt').exists()
    assert sorted(path.name for path in out_dir.glob('*.gif')) == ['gif_2026-12-15.gif']

    assert [(r['kind'], r['to']) for r in records] == [
        ('welcome', 'user2@example.com'), ('morning', 'user1@example.com'),
        ('morning', 'user2@example.com'), ('morning', 'user4@example.com'),
    ]

    for record in records:
        assert set(record) == {'participant_id', 'kind', 'to', 'subject', 'text', 'html',
                               'attachments'}

    assert records[1]['participant_id'] == people[0]['id']
    assert records[1]['subject'] == 'Day 15: The shortest day of the year'
    assert f"checkin.html?t={people[0]['token']}" in records[1]['html']
    assert f"checkin.html?t={people[0]['token']}" in records[1]['text']
    assert http.urls() == [GIF_URL]                  # downloaded once, not once per email


def test_gif_is_attached_inline_by_file_reference(monkeypatch, tmp_path):
    http = install(monkeypatch)
    summary, records = prepare('morning', make_roster([person(1), person(2)]), tmp_path / 'out')

    gif_path = (tmp_path / 'out' / 'gif_2026-12-15.gif').resolve()
    digest = hashlib.sha256(GIF_BYTES).hexdigest()

    assert gif_path.read_bytes() == GIF_BYTES
    assert gif_path.is_absolute()
    assert http.gif_reply.closed

    for record in records:
        assert record['attachments'] == [{
            'content': f'sha256:{digest}:{gif_path}',
            'filename': 'today.gif',
            'mimeType': 'image/gif',
            'inline': True,
        }]
        assert "<img src='cid:att0' alt='GIF: dark winter morning'" in record['html']
        assert 'GIF via GIPHY.' in record['html'] and 'GIF via GIPHY.' in record['text']

    method, url, kwargs = http.calls[0]
    assert (method, url) == ('GET', GIF_URL)
    assert kwargs['timeout'] == 30 and kwargs['stream'] is True


@pytest.mark.parametrize('reply, reason', [
    (requests.ConnectionError('boom'), 'network error (ConnectionError)'),
    (requests.Timeout('slow'), 'network error (Timeout)'),
    (FakeResponse(404, raw=GIF_BYTES), 'HTTP 404'),              # Giphy's 404 body is a GIF too
    (FakeResponse(200, raw=b'GIF89a' + b'x' * (4 * 1024 * 1024)), 'the file is over 4 MB'),
    (FakeResponse(200, raw=b'<html>not a gif</html>'), 'the file is not a GIF'),
])
def test_morning_goes_out_without_the_gif_when_the_download_fails(
        monkeypatch, tmp_path, reply, reason):
    http = install(monkeypatch)
    http.gif_reply = reply
    summary, records = prepare('morning', make_roster([person(1)]), tmp_path / 'out')

    assert summary['count'] == 1
    assert summary['note'] == f'1 morning; no GIF for 2026-12-15: {reason}'
    assert list((tmp_path / 'out').glob('*.gif')) == []
    assert records[0]['attachments'] == []
    assert '<img' not in records[0]['html'] and 'GIPHY' not in records[0]['html']
    assert 'Least daylight. Same reps.' in records[0]['html']


def test_content_without_a_gif_address_needs_no_download(monkeypatch, tmp_path):
    http = install(monkeypatch)
    roster = make_roster([person(1)], content=content_row(gif_url=None))
    summary, records = prepare('morning', roster, tmp_path / 'out')

    assert summary['note'] == '1 morning; no GIF for 2026-12-15'
    assert records[0]['attachments'] == [] and http.calls == []


@pytest.mark.parametrize('content', [None, {'subject': 'Day 9', 'headline': '', 'body': 'x'}])
def test_missing_content_falls_back_to_the_generic_text(monkeypatch, tmp_path, content):
    http = install(monkeypatch)
    summary, records = prepare('morning', make_roster([person(1)], content=content),
                               tmp_path / 'out')

    assert summary['count'] == 1
    assert 'generic text used' in summary['note'] and '2026-12-15' in summary['note']
    assert records[0]['subject'] == 'Day 9: your target is waiting'
    assert mailer.GENERIC_HEADLINE in records[0]['html']
    assert 'The deadline is midnight, Central time.' in records[0]['html']
    assert records[0]['attachments'] == [] and http.calls == []


def day_file(monkeypatch, tmp_path, exists=True):
    """Point DAY_FILES at a small PDF for the roster's day; returns the source path."""
    source = tmp_path / 'rules.pdf'
    if exists:
        source.write_bytes(b'%PDF-1.7 rules')
    monkeypatch.setattr(mailer, 'DAY_FILES', {
        TODAY: (source, 'Advent-of-Reps-scoring.pdf', 'application/pdf'),
    })
    return source


def test_a_day_file_follows_the_gif_as_a_regular_attachment(monkeypatch, tmp_path):
    install(monkeypatch)
    day_file(monkeypatch, tmp_path)
    after = in_zone('Europe/Rome', hour=8, today='2027-01-01', day_number=26, phase='after')
    people = [person(1), person(2, emails_sent=[]), person(3, points=25, **after)]
    summary, records = prepare('morning', make_roster(people), tmp_path / 'out')

    copy = (tmp_path / 'out' / f'file_{TODAY}_Advent-of-Reps-scoring.pdf').resolve()
    digest = hashlib.sha256(b'%PDF-1.7 rules').hexdigest()
    morning = [r for r in records if r['kind'] == 'morning']

    assert copy.read_bytes() == b'%PDF-1.7 rules'
    assert f'Advent-of-Reps-scoring.pdf attached for {TODAY}' in summary['note']
    assert len(morning) == 2
    for record in morning:
        gif, pdf = record['attachments']
        assert gif['inline'] is True and gif['filename'] == 'today.gif'
        assert pdf == {'content': f'sha256:{digest}:{copy}',
                       'filename': 'Advent-of-Reps-scoring.pdf',
                       'mimeType': 'application/pdf', 'inline': False}
        assert "<img src='cid:att0'" in record['html']          # the GIF is still att0
    assert [len(r['attachments']) for r in records if r['kind'] != 'morning'] == [0, 0]


def test_a_day_file_goes_alone_when_there_is_no_gif(monkeypatch, tmp_path):
    http = install(monkeypatch)
    day_file(monkeypatch, tmp_path)
    roster = make_roster([person(1)], content=content_row(gif_url=None))
    summary, records = prepare('morning', roster, tmp_path / 'out')

    assert [a['filename'] for a in records[0]['attachments']] == ['Advent-of-Reps-scoring.pdf']
    assert '<img' not in records[0]['html'] and http.calls == []


def test_a_missing_day_file_is_left_out_and_noted(monkeypatch, tmp_path):
    install(monkeypatch)
    day_file(monkeypatch, tmp_path, exists=False)
    summary, records = prepare('morning', make_roster([person(1)]), tmp_path / 'out')

    assert f'Advent-of-Reps-scoring.pdf for {TODAY} not found' in summary['note']
    assert [a['filename'] for a in records[0]['attachments']] == ['today.gif']


def test_the_december_12_rules_pdf_is_in_the_repository():
    source, filename, mime_type = mailer.DAY_FILES['2026-12-12']
    assert source.is_file() and source.read_bytes().startswith(b'%PDF')
    assert filename.endswith('.pdf') and mime_type == 'application/pdf'


def test_only_the_morning_emails_carry_the_gif(monkeypatch, tmp_path):
    install(monkeypatch)
    after = in_zone('Europe/Rome', hour=8, today='2027-01-01', day_number=26, phase='after')
    people = [person(1, emails_sent=[]), person(2, points=25, streak=25, **after)]
    summary, records = prepare('morning', make_roster(people), tmp_path / 'out')

    assert [(r['kind'], len(r['attachments'])) for r in records] == [
        ('welcome', 0), ('morning', 1), ('finisher', 0),
    ]


def test_prepare_last_call_and_its_window(monkeypatch, tmp_path):
    http = install(monkeypatch)
    people = [
        person(1),
        person(2, emails_sent=['welcome', 'morning', 'last_call']),
        person(3, checked_in_today=True),
    ]
    summary, records = prepare('last_call', make_roster(people), tmp_path / 'out')

    assert summary['note'] == '1 last_call; 1 skipped (already sent)'
    assert [(r['kind'], r['to'], r['attachments']) for r in records] == [
        ('last_call', 'user1@example.com', []),
    ]
    assert records[0]['subject'] == 'Last call: one hour left to log today'

    early, records = prepare('last_call', make_roster(people, seconds_left=61200), tmp_path / 'out')

    assert early['count'] == 0 and early['files'] == [] and records == []
    assert early['note'] == 'nobody is in the last 90 minutes of their day'
    assert list((tmp_path / 'out').iterdir()) == []      # the earlier 001.json was cleared
    assert http.calls == []

    logged = [person(1, checked_in_today=True), person(2, checked_in_today=True)]
    done, records = prepare('last_call', make_roster(logged), tmp_path / 'out')

    assert done['count'] == 0 and records == []
    assert done['note'] == 'everyone in the last 90 minutes of their day has logged today'


def test_a_broken_record_is_left_out_and_named(monkeypatch, tmp_path, caplog):
    install(monkeypatch)
    people = [person(1), person(2, miles=None), person(3)]      # 2 has no activity
    summary, records = prepare('last_call', make_roster(people), tmp_path / 'out')

    assert [r['to'] for r in records] == ['user1@example.com', 'user3@example.com']
    assert [Path(path).name for path in summary['files']] == ['001.json', '002.json']
    assert f"1 could not be rendered (participant {people[1]['id']})" in summary['note']
    assert 'u***@example.com' in caplog.text
    assert 'user2@example.com' not in caplog.text and people[1]['token'] not in caplog.text


# =============================================================================
# Command line: prepare
# =============================================================================

def test_cli_prepare_prints_one_json_object_and_logs_elsewhere(monkeypatch, tmp_path, capsys):
    monkeypatch.setenv('AOR_MAILER_KEY', MAILER_KEY)
    http = install(monkeypatch, make_roster([person(1), person(2, emails_sent=[])]))
    out_dir = tmp_path / 'out'

    assert mailer.main(['prepare', 'welcome', '--out', str(out_dir)]) == common.EXIT_OK

    captured = capsys.readouterr()
    summary = json.loads(captured.out)

    assert captured.out.count('\n') == 1
    assert set(summary) == {'job', 'today', 'phase', 'day_number', 'count', 'files', 'note'}
    assert summary['count'] == 1 and summary['note'] == '1 welcome'
    assert json.loads(Path(summary['files'][0]).read_text())['kind'] == 'welcome'
    assert MAILER_KEY not in captured.out + captured.err

    method, url, kwargs = http.calls[0]
    assert (method, url) == ('POST', f'{DB_URL}/rest/v1/rpc/mailer_roster')
    assert kwargs['json'] == {'p_key': MAILER_KEY}
    assert kwargs['headers'] == {'Content-Type': 'application/json', 'apikey': PUBLIC_KEY}


def test_cli_prepare_exits_zero_when_there_is_nothing_to_send(monkeypatch, tmp_path, capsys):
    monkeypatch.setenv('AOR_MAILER_KEY', MAILER_KEY)
    install(monkeypatch, make_roster([person(1)], phase='before', day_number=0, content=None))

    assert mailer.main(['prepare', 'morning', '--out', str(tmp_path / 'out')]) == common.EXIT_OK

    summary = json.loads(capsys.readouterr().out)
    assert summary['count'] == 0 and summary['files'] == []
    assert summary['note'] == 'no morning email today (Central: phase before, day 0)'


def test_cli_prepare_from_a_fixture_needs_no_key_and_no_database(monkeypatch, tmp_path, capsys):
    http = install(monkeypatch)
    fixture = tmp_path / 'roster.json'
    fixture.write_text(json.dumps(make_roster([person(1)], content=content_row(gif_url=None))))

    code = mailer.main(['prepare', 'morning', '--fixture', str(fixture), '--out',
                        str(tmp_path / 'out')])

    assert code == common.EXIT_OK
    assert json.loads(capsys.readouterr().out)['count'] == 1
    assert http.calls == []


def test_a_wrong_key_is_reported_clearly(monkeypatch, tmp_path, capsys, caplog):
    monkeypatch.setenv('AOR_MAILER_KEY', 'wrong-key-0123456789abcdef0123456789abcdef')
    http = install(monkeypatch, make_roster([person(1)]))

    assert mailer.main(['prepare', 'welcome', '--out', str(tmp_path / 'out')]) == common.EXIT_CONFIG

    captured = capsys.readouterr()
    assert captured.out == ''
    assert 'bad_key' in caplog.text and 'AOR_MAILER_KEY' in caplog.text
    assert 'wrong-key' not in caplog.text + captured.err
    assert len(http.calls) == 1                      # a wrong key is not retried


def test_a_missing_key_is_named_before_any_request(monkeypatch, tmp_path, capsys, caplog):
    http = install(monkeypatch, make_roster([person(1)]))

    assert mailer.main(['prepare', 'welcome', '--out', str(tmp_path / 'out')]) == common.EXIT_CONFIG
    assert capsys.readouterr().out == ''
    assert 'AOR_MAILER_KEY' in caplog.text
    assert http.calls == []


def test_a_database_outage_is_retried_then_reported(monkeypatch, tmp_path, capsys):
    monkeypatch.setenv('AOR_MAILER_KEY', MAILER_KEY)
    calls = []

    def down(method, url, **kwargs):
        calls.append(url)
        raise requests.ConnectionError('no route')

    monkeypatch.setattr(common, 'http_request', down)

    assert mailer.main(['prepare', 'morning', '--out', str(tmp_path / 'out')]) == common.EXIT_FAILED
    assert capsys.readouterr().out == ''
    assert len(calls) == common.DB_ATTEMPTS


def test_a_bad_roster_is_an_error(monkeypatch, tmp_path, capsys):
    monkeypatch.setenv('AOR_MAILER_KEY', MAILER_KEY)
    install(monkeypatch, dict(make_roster([person(1)]), phase='soon'))

    assert mailer.main(['prepare', 'morning', '--out', str(tmp_path / 'out')]) == common.EXIT_FAILED
    assert capsys.readouterr().out == ''


# =============================================================================
# Database settings and headers
# =============================================================================

@pytest.mark.parametrize('key, bearer', [
    ('sb_publishable_abc123', None),                                # new-style key
    ('eyJhbGciOiJIUzI1NiJ9.e30.sig', 'Bearer eyJhbGciOiJIUzI1NiJ9.e30.sig'),    # old JWT key
])
def test_public_key_headers(monkeypatch, key, bearer):
    monkeypatch.setenv('AOR_PUBLIC_KEY', key)
    http = install(monkeypatch, make_roster([]))
    common.Database.from_env().rpc('mailer_roster', {'p_key': MAILER_KEY})

    headers = http.calls[0][2]['headers']
    assert headers['apikey'] == key
    assert headers.get('Authorization') == bearer
    assert http.urls() == [f'{DB_URL}/rest/v1/rpc/mailer_roster']


def test_local_rest_override_replaces_config_js(monkeypatch):
    monkeypatch.setenv('AOR_REST_URL', 'http://127.0.0.1:3000/')
    monkeypatch.setattr(common, 'CONFIG_JS_PATH', Path('/nonexistent/config.js'))
    http = install(monkeypatch, make_roster([]))
    common.Database.from_env().rpc('mailer_roster', {'p_key': MAILER_KEY})

    assert http.urls() == ['http://127.0.0.1:3000/rpc/mailer_roster']
    assert http.calls[0][2]['headers'] == {'Content-Type': 'application/json'}


def test_config_js_problems_are_named(monkeypatch, tmp_path):
    empty = tmp_path / 'empty.js'
    empty.write_text("export const CONFIG = { supabaseUrl: '', supabaseKey: 'x' };")

    with pytest.raises(common.ConfigError, match='supabaseUrl'):
        common.read_site_config(empty)

    with pytest.raises(common.ConfigError, match='Cannot read'):
        common.read_site_config(tmp_path / 'missing.js')


def test_the_real_config_js_can_be_read():
    real = Path(__file__).resolve().parent.parent / 'docs' / 'assets' / 'js' / 'config.js'
    config = common.read_site_config(real)

    assert config['supabaseUrl'].startswith('https://')
    assert config['supabaseKey']


# =============================================================================
# Command line: sent
# =============================================================================

@pytest.fixture
def email_file(tmp_path):
    path = tmp_path / '001.json'
    path.write_text(json.dumps({
        'participant_id': person(1)['id'], 'kind': 'morning', 'to': 'user1@example.com',
        'subject': 's', 'text': 't', 'html': 'h', 'attachments': [],
    }))
    return path


@pytest.mark.parametrize('reply, line', [(True, 'logged'), (False, 'already logged')])
def test_sent_records_the_email(monkeypatch, capsys, email_file, reply, line):
    monkeypatch.setenv('AOR_MAILER_KEY', MAILER_KEY)
    http = install(monkeypatch)
    http.log_reply = FakeResponse(200, reply)

    assert mailer.main(['sent', str(email_file), '--message-id', 'gmail-123']) == common.EXIT_OK
    assert capsys.readouterr().out == line + '\n'

    method, url, kwargs = http.calls[0]
    assert (method, url) == ('POST', f'{DB_URL}/rest/v1/rpc/mailer_log_email')
    assert kwargs['json'] == {
        'p_key': MAILER_KEY,
        'p_participant_id': person(1)['id'],
        'p_kind': 'morning',
        'p_provider_id': 'gmail-123',
    }
    assert kwargs['headers'] == {'Content-Type': 'application/json', 'apikey': PUBLIC_KEY}


def test_sent_dry_run_does_nothing(monkeypatch, capsys, email_file):
    http = install(monkeypatch)

    assert mailer.main(['sent', str(email_file), '--message-id', 'x', '--dry-run']) == 0
    assert capsys.readouterr().out == 'dry run: nothing logged\n'
    assert http.calls == []


def test_sent_with_a_wrong_key_or_a_bad_file_fails(monkeypatch, capsys, caplog, email_file):
    http = install(monkeypatch)
    monkeypatch.setenv('AOR_MAILER_KEY', 'wrong-key-0123456789abcdef0123456789abcdef')

    assert mailer.main(['sent', str(email_file), '--message-id', 'x']) == common.EXIT_CONFIG
    assert 'bad_key' in caplog.text

    http.calls.clear()

    for kind in ('newsletter', 'eliminated'):        # 'eliminated' is no longer recorded
        email_file.write_text(json.dumps({'participant_id': 'p', 'kind': kind}))

        assert mailer.main(['sent', str(email_file), '--message-id', 'x']) == common.EXIT_CONFIG

    assert mailer.main(['sent', str(email_file.with_name('999.json'))]) == common.EXIT_CONFIG
    assert http.calls == [] and capsys.readouterr().out == ''


# =============================================================================
# Rendering: escaping, order, and what the Gmail connector needs
# =============================================================================

def test_names_are_html_escaped_in_every_email():
    evil = '<b>Bo</b> & "Al" \'Zë\''

    for kind, email in render_all(name=evil).items():
        assert '<b>Bo' not in email.html, kind
        assert '&lt;b&gt;Bo&lt;/b&gt; &amp; &quot;Al&quot; &#x27;Z&#235;&#x27;' in email.html, kind
        assert evil in email.text, kind


def test_daily_content_is_html_escaped_and_in_order():
    people = [person(1, pushups=100, situps=200, points=8, score=1083, streak=8), person(2)]
    roster = make_roster(people, content=content_row(
        headline='Reps <now> & later', gif_query="tired 'dog'", body='One.\nTwo.\n\n Three. \n'
    ))
    somebody = roster['participants'][0]
    content = emails.DailyContent.from_row(roster['content'])
    email = emails.render_morning(somebody, roster, content, SITE, gif_attached=True)
    page = email.html

    assert content.lines == ('One.',)
    assert content.news == ('Two.', 'Three.')
    assert "alt='GIF: tired &#x27;dog&#x27;'" in page
    assert email.subject == 'Day 15: The shortest day of the year'

    order = [
        'Day 9 of 25 &#183; 1,083 points &#183; 8 days', "<img src='cid:att0'",
        'Reps &lt;now&gt; &amp; later', 'One.', 'Three.', 'Ada, your target today',
        '3 miles, 100 push-ups and 200 sit-ups', 'Log today', 'Leaderboard</a>', 'Rules</a>',
        'GIF via GIPHY.',
    ]
    positions = [page.index(piece) for piece in order]
    assert positions == sorted(positions)

    assert email.text.index('One.') < email.text.index('Ada, your target today')
    assert 'Log today: ' + emails.checkin_url(SITE, somebody['token']) in email.text


@pytest.mark.parametrize('gif', [True, False])
def test_html_survives_the_gmail_connector(gif):
    for kind, email in render_all(gif=gif, tz='Europe/Rome').items():
        page = email.html

        assert not re.search(r'background\s*:', page), kind         # the shorthand is stripped
        assert 'background-color:#0c0e11' in page and "bgcolor='#0c0e11'" in page, kind
        assert 'background-color:#14171c' in page and "bgcolor='#14171c'" in page, kind
        assert 'background-color:#d4ff3a' in page and "bgcolor='#d4ff3a'" in page, kind
        assert 'color:#0c0e11' in page and 'Georgia' in page, kind

        images = re.findall(r'<img[^>]*>', page)
        assert all("src='cid:att0'" in image for image in images), kind
        assert len(images) == (1 if kind == 'morning' and gif else 0), kind
        assert 'http://' not in page and 'url(' not in page, kind

        assert '\n' not in page and '\r' not in page and '\t' not in page, kind
        assert '"' not in page and '\\' not in page, kind             # nothing to escape in JSON
        assert page.isascii(), kind
        assert '<!--' not in page and '<style' not in page and '<head' not in page, kind
        assert '  ' not in page, kind
        assert 'margin' not in page, kind

        assert f"href='{SITE}/leaderboard.html'" in page, kind
        assert f"href='{SITE}/rules.html'" in page, kind


def test_html_stays_within_the_size_limits():
    longest_name = 'Maximilian-Alexander Wolfeschl'      # 30 characters, the sign-up limit
    assert len(longest_name) == 30

    for gif in (True, False):
        for tz in common.ZONE_LABELS:
            for kind, email in render_all(name=longest_name, gif=gif, tz=tz).items():
                size = len(email.html.encode('utf-8'))
                assert size < HTML_LIMITS[kind], f'{kind} in {tz}: {size} bytes'


def test_buttons_and_links_by_kind():
    rendered = render_all()
    token_link = emails.checkin_url(SITE, person(1)['token'])

    assert f"href='{token_link}'" in rendered['welcome'].html
    assert f"href='{token_link}'" in rendered['morning'].html
    assert f"href='{token_link}'" in rendered['last_call'].html
    assert 'checkin.html' not in rendered['finisher'].html

    for kind, label in [('welcome', 'Open check-in'), ('morning', 'Log today'),
                        ('last_call', 'Log today'), ('finisher', 'See your Wrapped')]:
        assert f'>{label}</a>' in rendered[kind].html


def test_the_final_email_links_the_athletes_own_wrapped():
    roster = make_roster([person(1)], phase='after')
    roster['public_ids'] = {person(1)['name']: 'pub-1'}
    rendered = emails.render_finisher(person(1), roster, SITE)
    assert f"href='{SITE}/wrapped.html?a=pub-1'" in rendered.html

    roster['public_ids'] = {}
    rendered = emails.render_finisher(person(1), roster, SITE)
    assert f"href='{SITE}/wrapped.html'" in rendered.html


@pytest.mark.parametrize('seconds_left, phrase', [
    (4200, 'One hour'), (5400, 'One hour'), (3000, 'One hour'), (2400, '40 minutes'),
    (60, '1 minute'), (5, '1 minute'),
])
def test_last_call_states_the_time_left(seconds_left, phrase):
    assert emails.time_left_phrase(seconds_left) == phrase


# =============================================================================
# Time zones: every athlete on their own clock
# =============================================================================

ROME = 'Europe/Rome'
PACIFIC = 'America/Los_Angeles'
EASTERN = 'America/New_York'


def test_local_clock_reads_the_athlete_fields():
    record = person(1, **in_zone(ROME, hour=23, seconds_left=3600, today=TOMORROW,
                                 day_number=10))
    clock = common.local_clock(record)

    assert clock == common.LocalClock(
        tz=ROME, label='Italy', today=TOMORROW, day_number=10, phase='during', hour=23,
        seconds_left=3600,
    )


@pytest.mark.parametrize('field, value', [
    ('tz', 'Europe/Paris'), ('tz', None), ('local_today', 'tomorrow'), ('local_today', None),
    ('local_phase', 'soon'), ('local_day_number', '9'), ('local_hour', 24), ('local_hour', -1),
    ('local_hour', True), ('seconds_left', 12.5), ('seconds_left', None),
])
def test_local_clock_names_the_bad_field(field, value):
    record = person(1, **dict(in_zone(ROME, hour=7), **{field: value}))

    with pytest.raises(ValueError, match=field):
        common.local_clock(record)


def test_a_roster_without_contents_is_refused():
    roster = make_roster([person(1)])
    del roster['contents']

    with pytest.raises(common.RosterError, match='contents'):
        common.validate_roster(roster)


@pytest.mark.parametrize('hour, expected', [
    (6, False), (7, True), (9, True), (11, True), (12, False), (0, False), (23, False),
])
def test_due_sends_the_morning_emails_from_7_to_11_local(hour, expected):
    after = {'today': '2027-01-01', 'day_number': 26, 'phase': 'after'}
    people = [
        person(1, checked_in_today=True, **in_zone(ROME, hour=hour)),
        person(2, points=7, missed_yesterday=True, checked_in_today=True,
               **in_zone(ROME, hour=hour)),
        person(3, points=25, streak=25, **in_zone(ROME, hour=hour, **after)),
    ]
    roster = make_roster(people, hour=0, seconds_left=86400)
    everyone = [('morning', '1'), ('morning', '2'), ('finisher', '3')]

    assert kinds_and_numbers(mailer.plan('due', roster)) == (everyone if expected else [])
    assert kinds_and_numbers(mailer.plan('morning', roster)) == everyone    # whatever the hour


def test_due_at_7_in_italy_reaches_only_the_athletes_in_italy():
    # Midnight Central: 07:00 in Italy, 01:00 Eastern, 22:00 the evening before on the Pacific.
    people = [
        person(1),
        person(2, **in_zone(ROME, hour=7)),
        person(3, **in_zone(EASTERN, hour=1)),
        person(4, **in_zone(PACIFIC, hour=22, today='2026-12-14', day_number=8)),
    ]
    roster = make_roster(people, hour=0, seconds_left=86400)

    assert kinds_and_numbers(mailer.plan('due', roster)) == [('morning', '2')]


def test_due_last_call_follows_each_athlete_own_midnight():
    # 22:00 Central: 23:00 Eastern. The Central athlete has two hours left, no last call yet.
    # Athletes 7 and 8 sit on the edge of the window (90 minutes, in seconds). Athlete 4
    # missed yesterday and is still asked for today.
    people = [
        person(1, seconds_left=7200),
        person(2, **in_zone(EASTERN, hour=23)),
        person(3, checked_in_today=True, **in_zone(EASTERN, hour=23)),
        person(4, points=7, missed_yesterday=True, **in_zone(EASTERN, hour=23)),
        person(5, **in_zone(EASTERN, hour=23, phase='after', day_number=26)),
        person(6, **in_zone(PACIFIC, hour=20)),
        person(7, **in_zone(EASTERN, hour=22, seconds_left=5400)),
        person(8, **in_zone(EASTERN, hour=22, seconds_left=5401)),
    ]
    roster = make_roster(people, hour=22)

    assert kinds_and_numbers(mailer.plan('due', roster)) == [
        ('last_call', '2'), ('last_call', '4'), ('last_call', '7'),
    ]
    assert kinds_and_numbers(mailer.plan('last_call', roster)) == [
        ('last_call', '2'), ('last_call', '4'), ('last_call', '7'),
    ]


def test_due_after_a_missed_day_is_the_morning_email_on_the_athlete_own_clock():
    # 01:00 Central on day 9: 08:00 in Italy (day 9), 23:00 on the Pacific coast (day 8).
    people = [
        person(1, points=7, missed_yesterday=True, **in_zone(ROME, hour=8)),
        person(2, points=3, **in_zone(ROME, hour=8)),
        person(3, points=6, missed_yesterday=True, checked_in_today=True,
               **in_zone(PACIFIC, hour=23, today='2026-12-14', day_number=8)),
        person(4, points=7, missed_yesterday=True),
    ]
    roster = make_roster(people, hour=1, seconds_left=82800)

    # Athlete 3 missed their yesterday too, but it is not morning for them; athlete 4
    # (Central) reads about it at 07:00 Central.
    assert kinds_and_numbers(mailer.plan('due', roster)) == [('morning', '1'), ('morning', '2')]
    assert kinds_and_numbers(mailer.plan('morning', roster)) == [
        ('morning', '1'), ('morning', '2'), ('morning', '3'), ('morning', '4'),
    ]


def test_due_on_the_day_after_the_end_follows_each_athlete():
    # 01:00 Central on January 1: 08:00 in Italy, and 23:00 on December 31 on the Pacific.
    after = {'today': '2027-01-01', 'day_number': 26, 'phase': 'after'}
    last_day = {'today': '2026-12-31', 'day_number': 25}
    people = [
        person(1, points=25, streak=25, **in_zone(ROME, hour=8, **after)),
        person(2, points=24, rank=4, missed_yesterday=True, **in_zone(ROME, hour=8, **after)),
        person(3, points=13, rank=7, **in_zone(ROME, hour=8, **after)),
        person(4, points=25, streak=25, emails_sent=[], **in_zone(ROME, hour=8, **after)),
        person(5, points=24, streak=24, **in_zone(PACIFIC, hour=23, **last_day)),
        person(6, points=25, streak=25, checked_in_today=True,
               **in_zone(PACIFIC, hour=23, **last_day)),
        person(7, points=25, streak=25),                        # Central: final score at 07:00
    ]
    roster = make_roster(people, phase='after', day_number=26, hour=1, seconds_left=82800)

    # The Pacific is still on the last day: the final scores (and their Wrapped) wait.
    assert kinds_and_numbers(mailer.plan('due', roster)) == [('last_call', '5')]

    # 02:00 Central: 09:00 in Italy, midnight on the Pacific. Now Italy gets them; no welcome
    # for athlete 4, whose challenge is over.
    people = [p for p in people[:4]] + [
        person(5, points=24, streak=24, **in_zone(PACIFIC, hour=0, **after)),
        person(6, points=25, streak=25, **in_zone(PACIFIC, hour=0, **after)),
        person(7, points=25, streak=25)]
    for p in people[:4]:
        p['local_hour'] = 9
    roster = make_roster(people, phase='after', day_number=26, hour=2, seconds_left=79200)
    assert kinds_and_numbers(mailer.plan('due', roster)) == [
        ('finisher', '1'), ('finisher', '2'), ('finisher', '3'), ('finisher', '4'),
    ]

    # Two days later nobody gets anything.
    later = {'today': '2027-01-02', 'day_number': 27, 'phase': 'after'}
    people = [person(1, points=25, streak=25, **in_zone(ROME, hour=8, **later)),
              person(2, points=24, rank=2, **in_zone(ROME, hour=8, **later))]

    assert mailer.plan('due', make_roster(people, phase='after', day_number=27)) == []


def test_due_sends_a_pending_welcome_at_any_hour_and_first():
    # 01:00 Central on day 9: 08:00 in Italy, 02:00 Eastern, 23:00 on day 8 on the Pacific.
    evening = in_zone(PACIFIC, hour=23, today='2026-12-14', day_number=8)
    people = [
        person(1, **in_zone(ROME, hour=8)),
        person(2, emails_sent=[], **in_zone(EASTERN, hour=2)),
        person(3, emails_sent=[], **in_zone(ROME, hour=8)),
        person(4, emails_sent=[], **evening),
        late_joiner(5, 9, emails_sent=[], **in_zone(ROME, hour=8)),
    ]
    roster = make_roster(people, hour=1, seconds_left=82800)

    assert kinds_and_numbers(mailer.plan('due', roster)) == [
        ('welcome', '2'), ('welcome', '3'), ('welcome', '4'), ('welcome', '5'),
        ('morning', '1'), ('morning', '3'), ('morning', '5'), ('last_call', '4'),
    ]


def test_due_skips_what_was_already_sent_on_the_athlete_day():
    evening = in_zone(PACIFIC, hour=23, today='2026-12-14', day_number=8)
    people = [
        person(1, emails_sent=['welcome', 'morning'], **in_zone(ROME, hour=8)),
        person(2, emails_sent=['welcome', 'last_call'], **evening),
        person(3, **in_zone(ROME, hour=8)),
    ]
    roster = make_roster(people, hour=1, seconds_left=82800)

    assert kinds_and_numbers(mailer.pending(mailer.plan('due', roster))) == [('morning', '3')]


def test_one_run_over_two_local_days_attaches_each_day_its_own_gif(monkeypatch, tmp_path):
    http = install(monkeypatch)
    # 23:30 Central on day 9 is 06:30 on day 10 in Italy. The explicit morning job has no
    # hour window, so it writes the morning emails of both days.
    people = [
        person(1, name='Rita', **in_zone(ROME, hour=6, today=TOMORROW, day_number=10)),
        person(2, name='Cleo', checked_in_today=True),
        person(3, name='Remo', **in_zone(ROME, hour=6, today=TOMORROW, day_number=10)),
    ]
    contents = {
        TODAY: content_row(),
        TOMORROW: content_row(day=TOMORROW, subject='Day 10: Double digits',
                              headline='Ten.', gif_url=NEXT_GIF_URL, gif_query='perfect ten'),
    }
    out_dir = tmp_path / 'out'
    roster = make_roster(people, hour=23, seconds_left=1800, contents=contents)
    summary, records = prepare('morning', roster, out_dir)

    assert summary['note'] == (
        '3 morning; GIF for 2026-12-15 attached (0.0 MB); GIF for 2026-12-16 attached (0.0 MB)'
    )
    assert sorted(http.urls()) == sorted([GIF_URL, NEXT_GIF_URL])      # once per day
    assert (out_dir / 'gif_2026-12-15.gif').read_bytes() == GIF_BYTES
    assert (out_dir / 'gif_2026-12-16.gif').read_bytes() == NEXT_GIF_BYTES

    rita, cleo, remo = records
    next_digest = hashlib.sha256(NEXT_GIF_BYTES).hexdigest()
    today_digest = hashlib.sha256(GIF_BYTES).hexdigest()

    for record in (rita, remo):
        assert record['subject'] == 'Day 10: Double digits'
        assert 'Day 10 of 25' in record['html'] and 'GIF: perfect ten' in record['html']
        assert record['attachments'] == [{
            'content': f"sha256:{next_digest}:{(out_dir / 'gif_2026-12-16.gif').resolve()}",
            'filename': 'today.gif',
            'mimeType': 'image/gif',
            'inline': True,
        }]

    assert cleo['subject'] == 'Day 15: The shortest day of the year'
    assert 'Day 9 of 25' in cleo['html'] and 'GIF: dark winter morning' in cleo['html']
    assert cleo['attachments'][0]['content'] == (
        f"sha256:{today_digest}:{(out_dir / 'gif_2026-12-15.gif').resolve()}"
    )


def test_due_prepares_a_morning_and_a_last_call_in_one_run(monkeypatch, tmp_path):
    http = install(monkeypatch)
    # 01:00 Central on day 9: 08:00 in Italy (day 9), 23:00 on the Pacific coast (day 8).
    people = [
        person(1, name='Rita', **in_zone(ROME, hour=8)),
        person(2, name='Cleo'),
        person(3, name='Paco', pushups=100, progress={'miles': 2, 'pushups': 60, 'situps': None},
               **in_zone(PACIFIC, hour=23, today='2026-12-14', day_number=8)),
    ]
    roster = make_roster(people, hour=1, seconds_left=82800)
    summary, records = prepare('due', roster, tmp_path / 'out')

    assert summary['job'] == 'due'
    assert summary['note'] == '1 morning, 1 last_call; GIF for 2026-12-15 attached (0.0 MB)'
    assert [(r['kind'], r['to']) for r in records] == [
        ('morning', 'user1@example.com'), ('last_call', 'user3@example.com'),
    ]
    assert http.urls() == [GIF_URL]

    rita, paco = records
    assert 'Day 9 of 25' in rita['html'] and len(rita['attachments']) == 1

    assert paco['attachments'] == [] and 'Day 8 of 25' in paco['html']
    assert paco['subject'] == 'Last call: one hour left to log today'
    assert 'your day closes at midnight, Pacific time.' in paco['html']
    assert 'Still to do: 1 mile and 40 push-ups.' in paco['html']
    assert 'Still to do: 1 mile and 40 push-ups.' in paco['text']


def test_a_day_without_content_gets_the_generic_text_with_the_athlete_deadline(
        monkeypatch, tmp_path):
    http = install(monkeypatch)
    people = [
        person(1, **in_zone(ROME, hour=6, today=TOMORROW, day_number=10)),
        person(2, checked_in_today=True),
    ]
    roster = make_roster(people, content=content_row(gif_url=None), hour=23, seconds_left=1800)
    summary, records = prepare('morning', roster, tmp_path / 'out')

    assert summary['note'] == (
        '2 morning; no GIF for 2026-12-15; no content row for 2026-12-16: generic text used'
    )
    assert records[0]['subject'] == 'Day 10: your target is waiting'
    assert 'The deadline is midnight, Italy time.' in records[0]['html']
    assert records[1]['subject'] == 'Day 15: The shortest day of the year'
    assert http.calls == []


def test_due_with_nothing_to_send(monkeypatch, tmp_path):
    http = install(monkeypatch)
    people = [person(1), person(2, **in_zone(ROME, hour=22, seconds_left=7200))]
    summary, records = prepare('due', make_roster(people, hour=15, seconds_left=32400),
                               tmp_path / 'out')

    assert (summary['count'], summary['files'], records) == (0, [], [])
    assert summary['note'] == 'nothing is due right now'
    assert http.calls == []


def test_a_record_without_a_readable_clock_is_left_out_and_named(monkeypatch, tmp_path, caplog):
    install(monkeypatch)
    people = [person(1), person(2, tz='Europe/Paris'), person(3)]
    summary, records = prepare('due', make_roster(people, seconds_left=61200), tmp_path / 'out')

    assert [r['to'] for r in records] == ['user1@example.com', 'user3@example.com']
    assert summary['count'] == 2 and summary['note'].endswith(
        f"1 left out, clock unreadable (participant {people[1]['id']})"
    )
    assert "participant field 'tz'" in caplog.text and 'u***@example.com' in caplog.text
    assert 'user2@example.com' not in caplog.text and people[1]['token'] not in caplog.text


def test_cli_prepare_due(monkeypatch, tmp_path, capsys):
    monkeypatch.setenv('AOR_MAILER_KEY', MAILER_KEY)
    install(monkeypatch, make_roster([person(1), person(2, **in_zone(ROME, hour=14))],
                                     seconds_left=61200))

    assert mailer.main(['prepare', 'due', '--out', str(tmp_path / 'out')]) == common.EXIT_OK

    summary = json.loads(capsys.readouterr().out)
    assert set(summary) == {'job', 'today', 'phase', 'day_number', 'count', 'files', 'note'}
    assert (summary['job'], summary['count']) == ('due', 1)
    assert (summary['today'], summary['day_number']) == (TODAY, 9)      # the Central header


# =============================================================================
# Wording: the athlete's own zone, and what is still missing
# =============================================================================

@pytest.mark.parametrize('tz, label', sorted(common.ZONE_LABELS.items()))
def test_every_deadline_is_in_the_athlete_zone(tz, label):
    roster = make_roster([person(1, emails_sent=[], tz=tz)])
    somebody = roster['participants'][0]
    welcome = emails.render_welcome(somebody, roster, SITE)
    last_call = emails.render_last_call(somebody, roster, SITE)

    for email in (welcome, last_call):
        for body in (email.html, email.text):
            assert f'midnight, {label} time' in body
            assert 'midnight Central' not in body and 'Central Time' not in body

            if label != 'Central':
                assert 'Central' not in body

    assert f'log it before midnight, {label} time.' in welcome.text
    assert f'- Your day ends at midnight, {label} time.' in welcome.text
    assert f'your day closes at midnight, {label} time.' in last_call.text


def test_welcome_explains_progress_and_where_to_change_the_zone():
    roster = make_roster([person(1, tz=ROME)])
    text = emails.render_welcome(roster['participants'][0], roster, SITE).text

    assert '- 25 days, December 7 to 31.' in text
    assert '- Log progress during the day, or tap once when it is all done.' in text
    assert ('- Change your target or your time zone on the check-in page. Changes apply from '
            'the next day.') in text


def test_welcome_follows_the_athlete_own_phase_and_day():
    # Italy is already on day 1 while the Central header still says "before".
    roster = make_roster(
        [person(1, **in_zone(ROME, hour=0, today='2026-12-07', day_number=1))],
        phase='before', day_number=0, hour=17,
    )
    text = emails.render_welcome(roster['participants'][0], roster, SITE).text

    assert 'Day 1 is already under way' in text

    roster = make_roster([person(1)], phase='before', day_number=0)
    text = emails.render_welcome(roster['participants'][0], roster, SITE).text

    assert 'We start on Monday, December 7' in text


def test_last_call_states_the_athlete_own_time_left():
    roster = make_roster(
        [person(1, **in_zone(EASTERN, hour=23, seconds_left=2400, day_number=9))],
        seconds_left=6000,
    )
    email = emails.render_last_call(roster['participants'][0], roster, SITE)

    assert email.subject == 'Last call: 40 minutes left to log today'
    assert '40 minutes left.' in email.text


@pytest.mark.parametrize('target, progress, expected', [
    ({'miles': 3.0, 'pushups': 100}, {'miles': 2, 'pushups': 60}, '1 mile and 40 push-ups'),
    ({'miles': 3.0, 'pushups': 100}, {'miles': 0, 'pushups': 0}, '3 miles and 100 push-ups'),
    ({'miles': 3.0, 'pushups': 100}, {'miles': 3.5, 'pushups': 60}, '40 push-ups'),
    ({'miles': 3.0}, {'miles': 2.9}, '0.1 miles'),
    ({'situps': 100, 'miles': None}, {'situps': 99}, '1 sit-up'),
    ({'miles': 2.5, 'situps': 150}, {'miles': 1.2, 'situps': 150}, '1.3 miles'),
    ({'miles': None, 'pushups': 50, 'situps': 100}, {'pushups': 49, 'situps': 0},
     '1 push-up and 100 sit-ups'),
    ({'miles': 3.0}, {'miles': None}, '3 miles'),
    ({'miles': 3.0}, {}, '3 miles'),
    ({'miles': 3.0, 'pushups': 100}, {'miles': 3, 'pushups': 250}, ''),
])
def test_remaining_work(target, progress, expected):
    record = person(1, **target, progress=progress)

    assert emails.remaining_work(record) == expected


@pytest.mark.parametrize('progress', [None, 'half', {'miles': 'some'}, {'miles': -1},
                                      {'miles': float('nan')}, {'miles': True}])
def test_remaining_work_rejects_bad_progress(progress):
    with pytest.raises(ValueError, match='progress'):
        emails.remaining_work(person(1, progress=progress))


def test_last_call_leaves_the_sentence_out_when_nothing_is_missing():
    roster = make_roster([person(1, progress={'miles': 3, 'pushups': None, 'situps': None})])
    text = emails.render_last_call(roster['participants'][0], roster, SITE).text

    assert 'Still to do' not in text
    assert 'midnight, Central time. If the work is already done' in text


# =============================================================================
# Points instead of elimination: the score in the roster
# =============================================================================

@pytest.mark.parametrize('number, expected', [
    (1, '1st'), (2, '2nd'), (3, '3rd'), (4, '4th'), (10, '10th'), (11, '11th'), (12, '12th'),
    (13, '13th'), (21, '21st'), (22, '22nd'), (23, '23rd'), (101, '101st'), (111, '111th'),
    (112, '112th'),
])
def test_ordinal(number, expected):
    assert emails.ordinal(number) == expected


@pytest.mark.parametrize('number', [-1, 2.0, '3', None, True])
def test_ordinal_rejects_what_is_not_a_place(number):
    with pytest.raises(ValueError, match='ordinal'):
        emails.ordinal(number)


def test_points_in_words():
    assert [emails._points(count) for count in (0, 1, 2, 999, 1000, 1083, 12345)] == [
        '0 points', '1 point', '2 points', '999 points', '1,000 points', '1,083 points',
        '12,345 points',
    ]


def test_score_of_reads_the_athlete_fields():
    record = late_joiner(1, 3, points=5, score=1083, score_today=241, streak=2, rank=4,
                         missed_yesterday=True)

    assert common.score_of(record) == common.Score(
        points=5, score=1083, score_today=241, streak=2, rank=4, first_day_number=3,
        possible_days=23, missed_yesterday=True,
    )


def test_a_large_score_is_accepted():
    # No upper bound: a score that looks large must not stop everyone's emails.
    roster = make_roster([person(1, points=3, score=10 ** 7, score_today=10 ** 6), person(2)])

    assert common.validate_roster(roster) is roster
    assert common.score_of(roster['participants'][0]).score == 10 ** 7


def test_a_negative_score_is_accepted():
    # Big moves take points away: a heist or a lost wager can leave an athlete below zero.
    roster = make_roster([person(1, points=1, score=-150, rank=2), person(2, score=40)])

    assert common.validate_roster(roster) is roster
    assert common.score_of(roster['participants'][0]).score == -150


BAD_SCORES = [
    ('points', -1), ('points', '3'), ('points', 2.0), ('points', None), ('points', True),
    ('score', '1083'), ('score', 1083.0), ('score', 12.5), ('score', None), ('score', True),
    ('score_today', -1), ('score_today', '241'), ('score_today', 2.5), ('score_today', None),
    ('score_today', False),
    ('streak', -1), ('streak', None),
    ('rank', 0), ('rank', 1.5), ('rank', None), ('rank', False),
    ('first_day_number', 0), ('first_day_number', None),
    ('possible_days', 0), ('possible_days', '25'),
    ('missed_yesterday', None), ('missed_yesterday', 'no'), ('missed_yesterday', 0),
    ('missed_yesterday', 1),
]


@pytest.mark.parametrize('field, value', BAD_SCORES)
def test_score_of_names_the_bad_field(field, value):
    with pytest.raises(ValueError, match=field):
        common.score_of(person(1, **{field: value}))


@pytest.mark.parametrize('field, value', BAD_SCORES + [
    ('first_day_number', 26), ('possible_days', 26),            # beyond the 25 days
])
def test_a_roster_with_a_bad_score_is_refused(field, value):
    people = [person(1), person(2, **{field: value}), person(3)]

    with pytest.raises(common.RosterError, match=field) as raised:
        common.validate_roster(make_roster(people))

    assert people[1]['id'] in str(raised.value)
    assert 'user2@example.com' not in str(raised.value)


@pytest.mark.parametrize('field', ['points', 'score', 'score_today', 'streak', 'rank',
                                   'first_day_number', 'possible_days', 'missed_yesterday'])
def test_a_roster_from_before_the_points_rule_is_refused(monkeypatch, tmp_path, capsys, caplog,
                                                        field):
    monkeypatch.setenv('AOR_MAILER_KEY', MAILER_KEY)
    roster = make_roster([person(1)])
    del roster['participants'][0][field]
    install(monkeypatch, roster)

    assert mailer.main(['prepare', 'due', '--out', str(tmp_path / 'out')]) == common.EXIT_FAILED
    assert capsys.readouterr().out == ''
    assert field in caplog.text and 'schema with points' in caplog.text


def test_keys_of_the_elimination_days_are_no_longer_needed_and_do_no_harm():
    roster = make_roster([person(1), person(2, eliminated_on='2026-12-08', eliminated_day=2)])

    assert 'remaining' not in roster and 'newly_eliminated' not in roster
    assert common.validate_roster(roster) is roster

    old_keys = dict(roster, remaining=1, newly_eliminated=1)

    assert common.validate_roster(old_keys) is old_keys
    assert numbers(mailer.plan_morning(old_keys)['morning']) == ['1', '2']


def test_no_planned_kind_is_the_eliminated_email():
    assert 'eliminated' not in common.EMAIL_KINDS
    assert 'eliminated' not in mailer.MORNING_KINDS
    assert not hasattr(emails, 'render_eliminated')


# =============================================================================
# Points instead of elimination: wording
# =============================================================================

MISSED = 'You missed yesterday, so that day does not count, but today is still yours to take.'
# A completed day called a point, as the emails and the daily texts said before the score.
DAY_AS_POINT = re.compile(
    r"\b(a|one|today'?s?|no) point\b|point for every day|is 1 point|the points you have are",
    re.IGNORECASE,
)
OUT_WORDS = re.compile(
    r'standing|eliminat|knock|surviv|undefeated|you are out|out for good|you are safe|lose you',
    re.IGNORECASE,
)


def prewritten_rows():
    """The 25 rows of supabase/daily_content.sql as dicts (day, subject, headline, body)."""
    quoted = r"'((?:[^']|'')*)'"
    pattern = re.compile(rf"\({quoted}, {quoted}, {quoted},\s*{quoted},")
    source = DAILY_CONTENT_SQL.read_text(encoding='utf-8')

    return [
        dict(zip(('day', 'subject', 'headline', 'body'),
                 (value.replace("''", "'") for value in match)))
        for match in pattern.findall(source)
    ]


@pytest.mark.parametrize('points, score, status', [
    (0, 0, 'Day 9 of 25 · 0 points · 0 days'),
    (0, 1, 'Day 9 of 25 · 1 point · 0 days'),
    (1, 100, 'Day 9 of 25 · 100 points · 1 day'),
    (8, 999, 'Day 9 of 25 · 999 points · 8 days'),
    (8, 1083, 'Day 9 of 25 · 1,083 points · 8 days'),
    (9, 12345, 'Day 9 of 25 · 12,345 points · 9 days'),
])
def test_morning_status_line_carries_the_score(points, score, status):
    roster = make_roster([person(1, points=points, score=score), person(2), person(3)])
    content = emails.DailyContent.from_row(roster['content'])
    email = emails.render_morning(roster['participants'][0], roster, content, SITE)

    assert paragraphs(email)[0] == status
    assert status.replace('·', '&#183;') in email.html
    assert MISSED not in email.text


def test_morning_after_a_missed_day_adds_one_sentence_to_the_paragraph():
    roster = make_roster([person(1, points=7, missed_yesterday=True), person(2, points=8)],
                         content=content_row(body='One. Two.'))
    content = emails.DailyContent.from_row(roster['content'])
    missed, logged = [
        emails.render_morning(somebody, roster, content, SITE, gif_attached=True)
        for somebody in roster['participants']
    ]

    assert prose(missed) == f'One. Two. {MISSED}'
    assert prose(logged) == 'One. Two.'
    assert MISSED.count('.') == 1                                   # exactly one sentence
    assert missed.html.count(html_text(MISSED)) == 1
    assert f">One. Two. {html_text(MISSED)}</div>" in missed.html   # same block, no new one
    assert logged.html.count('<div') == missed.html.count('<div')
    assert 'yesterday' not in logged.text


def test_missed_day_sentence_follows_the_last_line_of_a_body_with_several_lines():
    roster = make_roster([person(1, missed_yesterday=True)], content=None)
    clock = common.local_clock(roster['participants'][0])
    email = emails.render_morning(roster['participants'][0], roster,
                                  mailer.generic_content(clock), SITE)

    assert prose(email).splitlines() == [
        'Same target as every day.', 'Do it early, then log it.',
        f'The deadline is midnight, Central time. {MISSED}',
    ]


def test_the_25_prewritten_mornings_suit_everyone():
    rows = prewritten_rows()

    assert [row['day'] for row in rows] == [f'2026-12-{day:02d}' for day in range(7, 32)]

    for number, row in enumerate(rows, start=1):
        assert row['subject'].startswith(f'Day {number}: '), row['day']
        paragraph, *news = row['body'].split('\n')
        assert bool(news) is (row['day'] in ('2026-12-18', '2026-12-26')), row['day']
        assert len(news) <= 1, row['day']

        for field in ('subject', 'headline', 'body'):
            assert not OUT_WORDS.search(row[field]), (row['day'], field)
            assert '!' not in row[field] and '—' not in row[field], (row['day'], field)

        somebody = person(1, points=max(number - 2, 0), missed_yesterday=True,
                          **in_zone('Europe/Rome', hour=7, today=row['day'], day_number=number))
        roster = make_roster([somebody], content=dict(row, gif_url=None))
        content = emails.DailyContent.from_row(roster['content'])
        email = emails.render_morning(roster['participants'][0], roster, content, SITE)

        assert prose(email) == f'{paragraph} {MISSED}', row['day']
        assert 40 <= word_count(paragraph) <= 65, row['day']         # about 50 words
        assert word_count(prose(email)) < WORD_LIMIT, row['day']
        assert paragraphs(email)[3:3 + len(news)] == news, row['day']
        assert all(word_count(line) <= NEWS_WORD_LIMIT for line in news), row['day']
        assert len(email.html) < HTML_LIMITS['morning'], row['day']


def test_news_of_the_day_is_a_paragraph_between_the_days_text_and_the_rule():
    row = {r['day']: r for r in prewritten_rows()}['2026-12-18']
    paragraph, news = row['body'].split('\n')
    somebody = person(1, missed_yesterday=True, today_rule=SITUPS_DOUBLE, today_duel=dict(
        TODAY_DUEL, day='2026-12-18'), **in_zone('Europe/Rome', hour=7, today='2026-12-18',
                                               day_number=12))
    email = morning_of(somebody, content=dict(content_row(), body=row['body']))

    assert news.startswith('One change to the final wager: it is now a single choice.')
    assert paragraphs(email)[2:5] == [
        f'{paragraph} {MISSED}', news, 'Today only: Sit-ups score double.',
    ]
    assert paragraphs(email)[5].startswith('Today you duel ')
    assert email.html.count(f"<div style='padding:6px 0 8px'>{html_text(news)}</div>") == 1


def test_an_athlete_who_was_out_under_the_old_rule_gets_the_morning_email(monkeypatch, tmp_path):
    install(monkeypatch)
    # Day 3, 07:00 Central. Remo missed day 2 and was sent "You are out" under the old rule.
    people = [
        person(1, name='Ada', points=2, score=400, streak=2),
        person(2, name='Remo', points=1, score=150, rank=2, missed_yesterday=True,
               emails_sent=['welcome', 'eliminated']),
    ]
    summary, records = prepare('due', make_roster(people, day_number=3, seconds_left=61200),
                               tmp_path / 'out')

    assert summary['note'] == '2 morning; GIF for 2026-12-15 attached (0.0 MB)'
    assert [(r['kind'], r['to']) for r in records] == [
        ('morning', 'user1@example.com'), ('morning', 'user2@example.com'),
    ]

    ada, remo = records
    assert 'Day 3 of 25 · 400 points · 2 days\n' in ada['text'] and MISSED not in ada['text']
    assert 'Day 3 of 25 · 150 points · 1 day\n' in remo['text'] and MISSED in remo['text']
    assert 'Remo, your target today' in remo['text']
    assert len(remo['attachments']) == 1


def test_no_prewritten_morning_still_to_be_sent_calls_a_day_a_point():
    # December 10 and earlier were sent before the score; only later days must change.
    later = [row for row in prewritten_rows() if row['day'] >= '2026-12-11']

    assert len(later) == 21

    for row in later:
        for field in ('subject', 'headline', 'body'):
            assert not DAY_AS_POINT.search(row[field]), (row['day'], field)

    bodies = {row['day']: row['body'] for row in later}

    assert 'the only item on the list that earns you points.' in bodies['2026-12-23']
    assert 'a sad way to lose a day this close to the end.' in bodies['2026-12-29']
    assert 'The days and points you have are yours' in bodies['2026-12-31']
    assert 'the whole point' in bodies['2026-12-20']               # the idiom stays


def test_last_call_is_about_the_day_not_a_point():
    roster = make_roster([person(1, points=0, missed_yesterday=True)])
    email = emails.render_last_call(roster['participants'][0], roster, SITE)

    assert prose(email) == (
        'Today is not logged yet, and your day closes at midnight, Central time. Still to '
        'do: 3 miles. If the work is already done, tap the button. If it is not, there is '
        'still time for a quick one: today still counts if you finish before midnight. It '
        'would be a shame to lose a day over a forgotten tap.'
    )
    assert 'point' not in email.text and 'point' not in email.html
    assert word_count(prose(email)) < WORD_LIMIT


def final_score(somebody, others=(), total=10):
    """The final-score email of `somebody` in a roster of `total` athletes."""
    after = {'phase': 'after', 'day_number': 26}
    roster = dict(make_roster([somebody, *others], **after), total=total)
    return emails.render_finisher(roster['participants'][0], roster, SITE)


def test_final_score_when_every_day_was_done():
    email = final_score(person(1, points=25, score=4210, streak=25, rank=1),
                        [person(2, points=24, score=3900, rank=2)])

    assert email.subject == 'Your final score: Advent of Reps'
    assert paragraphs(email)[:2] == ['Advent of Reps · final result', 'Happy New Year, Ada.']
    assert prose(email) == (
        'The 25 days are over, and you finish with 4,210 points, 1st of 10, and 25 of 25 days '
        'done. Not one day missed, from the first to the last. Thank you for showing up each '
        'time. Take a rest day now, because you have more than earned it.'
    )
    assert paragraphs(email)[3] == 'Your final score: 4,210 points · 1st of 10 · 25 of 25 days'
    assert 'perfect' not in email.text
    assert word_count(prose(email)) < WORD_LIMIT


def test_final_score_for_a_partial_score():
    email = final_score(person(1, points=21, score=1083, streak=4, rank=3),
                        [person(2, points=25, score=4000, rank=1),
                         person(3, points=23, score=2000, rank=2)])

    assert prose(email) == (
        'The 25 days are over, and you finish with 1,083 points, 3rd of 10, and 21 of 25 days '
        'done. Thank you for being part of it: December was better with you in it. Take a '
        'rest day now, and I hope you will be back for the next one.'
    )
    assert paragraphs(email)[3] == 'Your final score: 1,083 points · 3rd of 10 · 21 of 25 days'
    assert 'Not one day missed' not in email.text
    assert word_count(prose(email)) < WORD_LIMIT


def test_final_score_for_a_tie():
    others = [person(2, points=25, score=4000, rank=1), person(3, points=20, score=4000, rank=1),
              person(4, points=24, score=1083, rank=3), person(5, points=25, score=900, rank=5)]
    tied = final_score(person(1, points=21, score=1083, rank=3), others)
    tied_all_days = final_score(others[0], [others[1], person(1, points=21, rank=3)])
    alone = final_score(others[3], others[:3])

    assert 'with 1,083 points, tied for 3rd of 10, and 21 of 25 days done.' in prose(tied)
    assert paragraphs(tied)[3] == (
        'Your final score: 1,083 points · tied for 3rd of 10 · 21 of 25 days'
    )

    assert 'with 4,000 points, tied for 1st of 10, and 25 of 25 days' in prose(tied_all_days)
    assert 'Not one day missed' in prose(tied_all_days)

    # Every day done, but the fewest points: the place is by points.
    assert 'with 900 points, 5th of 10, and 25 of 25 days done.' in prose(alone)
    assert 'tied' not in alone.text and 'Not one day missed' in prose(alone)


def test_place_phrase_is_by_points_and_ties_share_a_place():
    roster = make_roster([
        person(1, points=9, score=900, rank=2),
        person(2, points=5, score=1200, rank=1),        # fewer days, more points: first
        person(3, points=4, score=900, rank=2),
    ])
    first, second, third = roster['participants']

    assert emails.place_phrase(second, roster) == '1st of 3'
    assert emails.place_phrase(first, roster) == 'tied for 2nd of 3'
    assert emails.place_phrase(third, roster) == 'tied for 2nd of 3'


def test_final_score_for_a_late_joiner():
    email = final_score(late_joiner(1, 3, points=20, score=1500, rank=5),
                        [person(2, points=25, score=4000, rank=1)])

    assert prose(email) == (
        'The 25 days are over. You joined on day 3 and finish with 1,500 points, 5th of 10, '
        'and 20 of your 23 days done. Thank you for being part of it: December was better '
        'with you in it. Take a rest day now, and I hope you will be back for the next one.'
    )
    assert paragraphs(email)[3] == 'Your final score: 1,500 points · 5th of 10 · 20 of 23 days'

    # Every day they could do is not every day of the challenge: that needs all 25.
    full = final_score(late_joiner(1, 3, points=23, score=2300, rank=3),
                       [person(2, points=25, score=4000, rank=1)])

    assert 'finish with 2,300 points, 3rd of 10, and 23 of your 23 days done.' in prose(full)
    assert 'Not one day missed' not in full.text
    assert word_count(prose(email)) < WORD_LIMIT


def test_final_score_with_no_points_is_still_kind():
    email = final_score(person(1, points=0, score=0, rank=10, missed_yesterday=True),
                        [person(2, points=25, score=4000, rank=1)])

    assert 'you finish with 0 points and 0 of 25 days done. Thank you' in prose(email)
    assert '10th' not in email.text and '10th' not in email.html
    assert 'Thank you for being part of it' in prose(email)
    assert paragraphs(email)[3] == 'Your final score: 0 points · 0 of 25 days'


def test_final_score_with_points_but_no_day_done_gives_the_place():
    # Work that never completed a day still scores, so the place is told.
    email = final_score(person(1, points=0, score=310, rank=9),
                        [person(2, points=25, score=4000, rank=1)])

    assert 'you finish with 310 points, 9th of 10, and 0 of 25 days done.' in prose(email)


def test_final_score_needs_no_target(monkeypatch, tmp_path):
    install(monkeypatch)
    after = in_zone('Europe/Rome', hour=8, today='2027-01-01', day_number=26, phase='after')
    people = [person(1, points=25, score=4000, streak=25, miles=None, **after)]     # no row
    summary, records = prepare('due', make_roster(people, phase='after', day_number=26),
                               tmp_path / 'out')

    assert summary['note'] == '1 finisher'
    assert records[0]['kind'] == 'finisher' and records[0]['attachments'] == []
    assert records[0]['subject'] == 'Your final score: Advent of Reps'


def test_welcome_states_the_rules_for_days_and_points():
    roster = make_roster([person(1, emails_sent=[])], phase='before', day_number=0)
    email = emails.render_welcome(roster['participants'][0], roster, SITE)

    assert paragraphs(email)[0] == 'Advent of Reps · 25 days'
    assert '- 25 days, December 7 to 31.' in email.text
    assert ('- A day counts when you hit your full target before your midnight. Miss one and '
            'you are back in the next morning.') in email.text
    assert ('- Everything you log scores points: 1 mile of running or walking, 75 push-ups '
            'or 200 sit-ups are worth 100 each.') in email.text
    assert '- Every 5 days in a row earns a bonus, and some days have their own.\n' in email.text
    assert '50 push-ups' not in email.text and '100 sit-ups' not in email.text
    assert '- Most points on December 31 wins.\n' in email.text
    assert 'perfect' not in email.text
    assert not OUT_WORDS.search(email.text) and not DAY_AS_POINT.search(email.text)
    assert word_count(prose(email)) < WORD_LIMIT


def test_welcome_for_a_late_joiner_counts_the_days_they_can_complete():
    roster = make_roster([late_joiner(1, 3, emails_sent=[], tz='Europe/Rome')], day_number=3)
    email = emails.render_welcome(roster['participants'][0], roster, SITE)

    assert paragraphs(email)[:2] == ['Advent of Reps · day 3 of 25', 'You are in, Ada.']
    assert prose(email) == (
        'Thank you for joining. You come in on day 3 of 25, which leaves 23 days you can '
        'complete, and today counts: do your target and log it before midnight, Italy time. '
        'From here on everything you log scores points, and I am glad you are in.'
    )
    assert '- Your 23 days: December 9 to 31.' in email.text
    assert '- Most points on December 31 wins.\n' in email.text
    assert '25 days' not in email.text and 'perfect' not in email.text
    assert not DAY_AS_POINT.search(email.text)
    assert word_count(prose(email)) < WORD_LIMIT


def test_welcome_for_someone_who_joins_on_the_last_day():
    roster = make_roster([late_joiner(1, 25, emails_sent=[])], day_number=25)
    text = emails.render_welcome(roster['participants'][0], roster, SITE).text

    assert 'You come in on day 25 of 25, which leaves 1 day you can complete' in text
    assert '- Your 1 day: December 31.' in text


def test_no_email_speaks_of_being_out_and_every_paragraph_is_short():
    late = make_roster([late_joiner(1, 9, emails_sent=[], points=0)])
    rendered = dict(render_all(), late_welcome=emails.render_welcome(
        late['participants'][0], late, SITE))

    for kind, email in rendered.items():
        for body in (email.subject, email.text, email.html):
            assert not OUT_WORDS.search(body), kind
            assert not DAY_AS_POINT.search(html.unescape(body)), kind
            assert '!' not in body and '—' not in body and '&#8212;' not in body, kind

        assert '\n' not in prose(email) or kind == 'morning', kind    # one paragraph
        assert word_count(prose(email)) < WORD_LIMIT, kind

    assert MISSED in rendered['morning'].text
    assert paragraphs(rendered['morning'])[0] == 'Day 9 of 25 · 1,083 points · 7 days'
    assert 'Your final score: 1,083 points · 2nd of 2 · 7 of 25 days' in rendered['finisher'].text


# =============================================================================
# Special days: the rule of the athlete's day in the morning email
# =============================================================================

SITUPS_DOUBLE = {'label': 'Sit-ups score double today.', 'completion_bonus': 0,
                 'double_activity': 'situps', 'all_three_bonus': 0}
ALL_THREE = {'label': '75 bonus points for logging all three activities today: at least 1 '
                      'mile, 25 push-ups and 50 sit-ups.',
             'completion_bonus': 0, 'double_activity': None, 'all_three_bonus': 75}
SATURDAY = {'label': 'Saturday: 50 bonus points for completing your day.',
            'completion_bonus': 50, 'double_activity': None, 'all_three_bonus': 0}


@pytest.mark.parametrize('label, line', [
    ('Sit-ups score double today.', 'Today only: Sit-ups score double.'),
    ('Push-ups score double.', 'Today only: Push-ups score double.'),
    ('75 bonus points for logging all three activities today: at least 1 mile, 25 push-ups '
     'and 50 sit-ups.',
     'Today only: 75 bonus points for logging all three activities: at least 1 mile, 25 '
     'push-ups and 50 sit-ups.'),
    ('Saturday: 50 bonus points for completing your day.',
     'Saturday: 50 bonus points for completing your day.'),
    ('Christmas Eve: 100 bonus points for completing your day.',
     'Christmas Eve: 100 bonus points for completing your day.'),
])
def test_rule_line_never_says_today_twice(label, line):
    assert emails.rule_line(label) == line
    assert line.lower().count('today') <= 1


@pytest.mark.parametrize('rule, line', [
    (SITUPS_DOUBLE, 'Today only: Sit-ups score double.'),
    (ALL_THREE, 'Today only: 75 bonus points for logging all three activities: at least 1 '
                'mile, 25 push-ups and 50 sit-ups.'),
    (SATURDAY, 'Saturday: 50 bonus points for completing your day.'),
])
def test_morning_states_the_rule_of_the_day_after_the_paragraph(rule, line):
    roster = make_roster([person(1, missed_yesterday=True, today_rule=rule), person(2)],
                         content=content_row(body='One. Two.'))
    content = emails.DailyContent.from_row(roster['content'])
    special, plain = [
        emails.render_morning(somebody, roster, content, SITE, gif_attached=True)
        for somebody in roster['participants']
    ]

    assert prose(special) == f'One. Two. {MISSED}'                  # the paragraph is untouched
    assert paragraphs(special)[3] == line
    assert paragraphs(special)[4].startswith('Ada, your target today: ')
    assert f"padding:6px 0 8px'>{html_text(line)}</div>" in special.html
    assert special.html.count(html_text(line)) == 1
    assert 'Today only' not in plain.text and paragraphs(plain)[3].startswith('Ada, your target')
    assert word_count(prose(special)) + word_count(line) < WORD_LIMIT
    assert len(special.html) < HTML_LIMITS['morning']
    assert '!' not in line and '—' not in line


def test_every_prewritten_morning_with_the_longest_rule_stays_short():
    # Days up to December 11 were sent before the special days existed.
    for number, row in enumerate(prewritten_rows(), start=1):
        if row['day'] < '2026-12-12':
            continue

        somebody = person(1, missed_yesterday=True, today_rule=ALL_THREE,
                          **in_zone('Europe/Rome', hour=7, today=row['day'], day_number=number))
        roster = make_roster([somebody], content=dict(row, gif_url=None))
        content = emails.DailyContent.from_row(roster['content'])
        email = emails.render_morning(roster['participants'][0], roster, content, SITE)

        rule = paragraphs(email)[3 + len(content.news)]
        assert rule.startswith('Today only: '), row['day']
        assert word_count(prose(email)) + word_count(rule) < WORD_LIMIT, row['day']


def test_a_rule_label_is_html_escaped():
    rule = dict(SITUPS_DOUBLE, label='<b>Sit-ups</b> & more score double.')
    roster = make_roster([person(1, today_rule=rule)])
    content = emails.DailyContent.from_row(roster['content'])
    email = emails.render_morning(roster['participants'][0], roster, content, SITE)

    assert '<b>Sit-ups</b>' not in email.html
    assert 'Today only: &lt;b&gt;Sit-ups&lt;/b&gt; &amp; more score double.' in email.html


def test_today_rule_label_reads_the_optional_rule():
    assert common.today_rule_label(person(1)) is None
    assert common.today_rule_label(person(1, today_rule=None)) is None
    assert common.today_rule_label(person(1, today_rule=SITUPS_DOUBLE)) == (
        'Sit-ups score double today.')
    assert common.today_rule_label(
        person(1, today_rule={'label': '  Push-ups\n score   double. '})) == (
        'Push-ups score double.')


BAD_RULES = [
    ('today_rule', 'Sit-ups score double.'), ('today_rule', []), ('today_rule', True),
    ('today_rule.label', {}), ('today_rule.label', {'label': ''}),
    ('today_rule.label', {'label': '   '}), ('today_rule.label', {'label': None}),
    ('today_rule.label', {'label': 7}),
]


@pytest.mark.parametrize('field, rule', BAD_RULES)
def test_a_bad_rule_is_named(field, rule):
    with pytest.raises(ValueError, match=re.escape(f"'{field}'")):
        common.today_rule_label(person(1, today_rule=rule))


@pytest.mark.parametrize('field, rule', BAD_RULES)
def test_a_roster_with_a_bad_rule_is_refused(field, rule):
    people = [person(1), person(2, today_rule=rule)]

    with pytest.raises(common.RosterError, match=re.escape(f"'{field}'")) as raised:
        common.validate_roster(make_roster(people))

    assert people[1]['id'] in str(raised.value)


def test_a_roster_with_rules_or_without_the_key_is_accepted():
    roster = make_roster([person(1, today_rule=SATURDAY), person(2, today_rule=None), person(3)])

    assert common.validate_roster(roster) is roster


def test_prepare_due_puts_the_rule_in_the_morning_email_only(monkeypatch, tmp_path):
    install(monkeypatch)
    people = [person(1, today_rule=SITUPS_DOUBLE), person(2, emails_sent=[])]
    summary, records = prepare('due', make_roster(people), tmp_path / 'out')

    by_kind = {(r['kind'], r['to']): r for r in records}
    assert 'Today only: Sit-ups score double.' in by_kind[('morning', 'user1@example.com')]['text']
    assert 'Today only' not in by_kind[('morning', 'user2@example.com')]['text']
    assert 'Today only' not in by_kind[('welcome', 'user2@example.com')]['text']


def test_the_december_12_morning_announces_the_new_scoring():
    row = {r['day']: r for r in prewritten_rows()}['2026-12-12']

    assert row['subject'].startswith('Day 6: ')
    assert 40 <= word_count(row['body']) <= 65
    assert not row['body'].startswith('After many requests')

    for words in ('walk', '75 push-ups', '200 sit-ups', '100 points', '5 days in a row',
                  'Saturday', 'Christmas', 'theme'):
        assert words in row['body'], words


def test_no_email_names_running_alone():
    for kind, email in render_all().items():
        assert 'running' not in email.text.replace('running or walking', ''), kind


# =============================================================================
# Big moves: heists, duels and the final wager in the emails
# =============================================================================

HEIST_SUFFERED = {'kind': 'heist_suffered', 'other': 'Lane', 'amount': 800, 'day': '2026-12-14'}
HEIST_MADE = {'kind': 'heist_made', 'other': 'JC', 'amount': 800, 'day': '2026-12-14'}
DUEL_WON = {'kind': 'duel', 'other': 'Gab', 'stake': 200, 'outcome': 'won', 'day': '2026-12-14'}
TODAY_DUEL = {'other': 'Gab', 'stake': 200, 'day': TODAY}
CHALLENGE = {'other': 'Gab', 'day': '2026-12-17', 'stake': 200, 'answer_by': '2026-12-16'}
PROPOSAL = {'other': 'Gab', 'day': '2026-12-19', 'stake': 300, 'answer_by': '2026-12-18',
            'other_accepted': False}

LINE_SUFFERED = 'Yesterday Lane pulled a heist on you: 800 points.'
LINE_MADE = 'Your heist on JC took 800 points.'
LINE_WON = "You won yesterday's duel with Gab: 200 points."
LINE_TODAY = ('Today you duel Gab for 200 points: beat your usual day or daily target, '
              'whichever is more, by a bigger factor than they do.')
LINE_CHALLENGE = ('Gab challenged you to a duel on December 17 for 200 points. Accept or '
                  'decline on the check-in page by the end of December 16.')
LINE_PROPOSAL = ('The Matchmaker proposes a duel between you and Gab on December 19 for 300 '
                 'points. Accept or decline on the check-in page by the end of December 18.')
LINE_PROPOSAL_YES = LINE_PROPOSAL.replace('points. ', 'points. Gab said yes. ')
LINE_WAGER = ('If you would like a final wager, pick it on the check-in page by 10 AM on '
              'December 31. It is optional.')
LINE_WAGER_TODAY = ('You can still set a final wager: pick it on the check-in page by 10 AM '
                    'today, your time. It is optional.')


def morning_of(somebody, radio_episodes=None, **roster_fields):
    """The morning email of one athlete, alone in a roster on the Central day 2026-12-15.
    radio_episodes: radio_list()'s episodes, as the mailer adds them to the roster."""
    roster = make_roster([somebody], **roster_fields)

    if radio_episodes is not None:
        roster['radio_episodes'] = radio_episodes

    content = emails.DailyContent.from_row(roster['content'])
    return emails.render_morning(roster['participants'][0], roster, content, SITE,
                                 gif_attached=True)


def test_moves_of_reads_the_optional_fields():
    assert common.moves_of(person(1)) == common.Moves(
        yesterday=(), today_duel=None, incoming=(), has_wager=None, wager_result=None)

    moves = common.moves_of(person(
        1, yesterday_moves=[HEIST_SUFFERED, DUEL_WON], today_duel=TODAY_DUEL,
        incoming_duels=[CHALLENGE], has_wager=False,
        wager_result={'won': True, 'amount': 1200},
    ))

    assert moves.yesterday == (
        common.MoveEvent('heist_suffered', 'Lane', 800, '2026-12-14', None),
        common.MoveEvent('duel', 'Gab', 200, '2026-12-14', 'won'),
    )
    assert moves.today_duel == common.Duel('Gab', TODAY, 200, None)
    assert moves.incoming == (common.Duel('Gab', '2026-12-17', 200, '2026-12-16'),)
    assert moves.has_wager is False
    assert moves.wager_result == common.WagerResult(won=True, amount=1200)


BAD_MOVES = [
    ('yesterday_moves', {'yesterday_moves': {}}),
    ('yesterday_moves', {'yesterday_moves': ['heist']}),
    ('yesterday_moves[0].kind', {'yesterday_moves': [dict(HEIST_MADE, kind='robbery')]}),
    ('yesterday_moves[0].amount', {'yesterday_moves': [dict(HEIST_MADE, amount=-1)]}),
    ('yesterday_moves[0].amount', {'yesterday_moves': [dict(HEIST_MADE, amount='800')]}),
    ('yesterday_moves[0].other', {'yesterday_moves': [dict(HEIST_MADE, other=' ')]}),
    ('yesterday_moves[0].day', {'yesterday_moves': [dict(HEIST_MADE, day='14 Dec')]}),
    ('yesterday_moves[1].outcome', {'yesterday_moves': [HEIST_MADE, dict(DUEL_WON, outcome=None)]}),
    ('yesterday_moves[0].stake', {'yesterday_moves': [dict(DUEL_WON, stake=0)]}),
    ('today_duel', {'today_duel': 'Gab'}),
    ('today_duel.stake', {'today_duel': dict(TODAY_DUEL, stake=True)}),
    ('today_duel.other', {'today_duel': dict(TODAY_DUEL, other=None)}),
    ('incoming_duels', {'incoming_duels': 'Gab'}),
    ('incoming_duels[0].answer_by', {'incoming_duels': [dict(CHALLENGE, answer_by=None)]}),
    ('incoming_duels[0].day', {'incoming_duels': [dict(CHALLENGE, day=20261217)]}),
    ('duel_proposals', {'duel_proposals': 'Gab'}),
    ('duel_proposals[0].other_accepted', {'duel_proposals': [dict(PROPOSAL, other_accepted=1)]}),
    ('duel_proposals[0].stake', {'duel_proposals': [dict(PROPOSAL, stake='300')]}),
    ('duel_proposals[1].other', {'duel_proposals': [PROPOSAL, dict(PROPOSAL, other='')]}),
    ('has_wager', {'has_wager': 'yes'}),
    ('wager_declined', {'wager_declined': 1}),
    ('wager_result', {'wager_result': 1200}),
    ('wager_result.won', {'wager_result': {'won': 1, 'amount': 1200}}),
    ('wager_result.amount', {'wager_result': {'won': True, 'amount': 0}}),
]


@pytest.mark.parametrize('field, fields', BAD_MOVES)
def test_a_bad_move_is_named(field, fields):
    with pytest.raises(ValueError, match=re.escape(f"'{field}'")):
        common.moves_of(person(1, **fields))


@pytest.mark.parametrize('field, fields', BAD_MOVES)
def test_a_roster_with_a_bad_move_is_refused(field, fields):
    people = [person(1), person(2, **fields)]

    with pytest.raises(common.RosterError, match=re.escape(f"'{field}'")) as raised:
        common.validate_roster(make_roster(people))

    assert people[1]['id'] in str(raised.value)


def test_a_roster_without_the_moves_or_with_none_is_accepted():
    roster = make_roster([
        person(1),
        person(2, yesterday_moves=[], today_duel=None, incoming_duels=[], has_wager=False,
               wager_result=None),
    ])

    assert common.validate_roster(roster) is roster


def test_morning_lines_for_every_move_follow_the_paragraph_in_order():
    somebody = person(1, missed_yesterday=True, today_rule=SITUPS_DOUBLE,
                      yesterday_moves=[HEIST_SUFFERED, HEIST_MADE, DUEL_WON],
                      today_duel=TODAY_DUEL, incoming_duels=[CHALLENGE])
    email = morning_of(somebody, content=content_row(body='One. Two.'))

    assert prose(email) == f'One. Two. {MISSED}'                    # the paragraph is untouched
    assert paragraphs(email)[3:9] == [
        'Today only: Sit-ups score double.', LINE_SUFFERED, LINE_MADE, LINE_WON, LINE_TODAY,
        LINE_CHALLENGE,
    ]
    assert paragraphs(email)[9].startswith('Ada, your target today: ')

    for line in (LINE_SUFFERED, LINE_MADE, LINE_WON, LINE_TODAY, LINE_CHALLENGE):
        assert f"<div style='padding:6px 0 8px'>{html_text(line)}</div>" in email.html
        assert '!' not in line and '—' not in line

    assert len(email.html) < HTML_LIMITS['morning']


@pytest.mark.parametrize('accepted, line', [(False, LINE_PROPOSAL), (True, LINE_PROPOSAL_YES)])
def test_morning_line_for_a_proposal_of_the_matchmaker(accepted, line):
    somebody = person(1, incoming_duels=[CHALLENGE],
                      duel_proposals=[dict(PROPOSAL, other_accepted=accepted)])

    assert common.moves_of(somebody).proposals == (
        common.Proposal(common.Duel('Gab', '2026-12-19', 300, '2026-12-18'), accepted),)

    email = morning_of(somebody)

    # After the challenges, and never worded as one.
    assert paragraphs(email)[3:5] == [LINE_CHALLENGE, line]
    assert email.text.count('challenged you') == 1
    assert '!' not in line and '—' not in line


def test_morning_line_with_the_radio_episode_of_a_duel():
    episode = {'id': 'e1', 'day': '2026-12-14', 'sides': [{'name': 'Gab'}, {'name': 'Ada'}]}
    other_day = dict(episode, id='e2', day='2026-12-13')
    other_pair = dict(episode, id='e3', sides=[{'name': 'Gab'}, {'name': 'Lane'}])
    somebody = person(1, yesterday_moves=[DUEL_WON])

    email = morning_of(somebody, radio_episodes=[other_day, other_pair, episode])
    line = 'Bruno and Kev called your duel with Gab on Advent of Reps Radio.'
    url = f'{SITE}/radio.html#episode-e1'

    assert paragraphs(email)[3:5] == [LINE_WON, f'{line} Listen: {url}']
    assert f"{html_text(line)} <a href='{url}'" in email.html
    assert '!' not in line

    # No episode (yet), or no roster list at all: no line.
    assert 'Radio' not in morning_of(somebody, radio_episodes=[other_pair]).text
    assert 'Radio' not in morning_of(somebody).text


def test_morning_without_moves_has_no_move_line():
    email = morning_of(person(1, yesterday_moves=[], today_duel=None, incoming_duels=[],
                              has_wager=True))

    assert paragraphs(email)[3].startswith('Ada, your target today: ')
    assert 'duel' not in email.text and 'heist' not in email.text and 'wager' not in email.text


@pytest.mark.parametrize('event, line', [
    (dict(DUEL_WON, outcome='lost'), "You lost yesterday's duel with Gab. Your points stay as "
     'they were.'),
    (dict(DUEL_WON, outcome='tie'), "Yesterday's duel with Gab was a tie: no points moved."),
    (dict(DUEL_WON, day='2026-12-13'), 'You won your duel with Gab on December 13: 200 points.'),
    (dict(DUEL_WON, day='2026-12-13', outcome='tie'),
     'Your duel with Gab on December 13 was a tie: no points moved.'),
    (dict(HEIST_SUFFERED, amount=1083), 'Yesterday Lane pulled a heist on you: 1,083 points.'),
    (dict(HEIST_MADE, amount=1), 'Your heist on JC took 1 point.'),
])
def test_morning_line_for_each_result(event, line):
    email = morning_of(person(1, yesterday_moves=[event]))

    assert paragraphs(email)[3] == line


def test_a_duel_line_follows_the_athlete_own_day():
    # In Italy it is already December 16: a duel of December 15 was yesterday.
    italy = in_zone('Europe/Rome', hour=7, today=TOMORROW, day_number=10)
    duel = dict(DUEL_WON, day=TODAY)
    email = morning_of(person(1, yesterday_moves=[duel], today_duel=dict(TODAY_DUEL, day=TODAY),
                              **italy))

    assert paragraphs(email)[3] == LINE_WON
    assert 'Today you duel' not in email.text                       # that duel was yesterday


def test_names_in_move_lines_are_html_escaped():
    email = morning_of(person(1, yesterday_moves=[dict(HEIST_SUFFERED, other='<b>Lane</b> & co')]))

    assert '<b>Lane</b>' not in email.html
    assert 'Yesterday &lt;b&gt;Lane&lt;/b&gt; &amp; co pulled a heist on you' in email.html


@pytest.mark.parametrize('today, day_number, has_wager, reminded', [
    ('2026-12-28', 22, False, False),
    ('2026-12-29', 23, False, True),
    ('2026-12-30', 24, False, True),
    ('2026-12-29', 23, True, False),
    ('2026-12-30', 24, None, False),                # the roster does not say
])
def test_wager_reminder_on_december_29_and_30_for_those_without_one(today, day_number,
                                                                    has_wager, reminded):
    clock = in_zone('America/Denver', hour=7, today=today, day_number=day_number)
    email = morning_of(person(1, has_wager=has_wager, score=1083, **clock))

    assert (LINE_WAGER in paragraphs(email)) is reminded
    assert email.text.count('final wager') == int(reminded)


@pytest.mark.parametrize('hour, fields, reminded', [
    (7, {'has_wager': False, 'wager_declined': False}, True),
    (9, {'has_wager': False}, True),                       # an older roster does not say
    (10, {'has_wager': False, 'wager_declined': False}, False),            # locked
    (7, {'has_wager': False, 'wager_declined': True}, False),
    (7, {'has_wager': True, 'wager_declined': False}, False),
])
def test_wager_reminder_on_the_last_morning(hour, fields, reminded):
    clock = in_zone('Europe/Rome', hour=hour, today='2026-12-31', day_number=25)
    email = morning_of(person(1, score=1083, **fields, **clock))

    assert (LINE_WAGER_TODAY in paragraphs(email)) is reminded
    assert email.text.count('final wager') == int(reminded)
    assert LINE_WAGER not in paragraphs(email)


def test_no_wager_reminder_after_a_no():
    clock = in_zone('America/Denver', hour=7, today='2026-12-30', day_number=24)
    email = morning_of(person(1, has_wager=False, wager_declined=True, score=1083, **clock))

    assert 'final wager' not in email.text


@pytest.mark.parametrize('score', [0, -300])
def test_no_wager_reminder_without_points_to_wager(score):
    clock = in_zone('America/Denver', hour=7, today='2026-12-29', day_number=23)
    email = morning_of(person(1, has_wager=False, score=score, **clock))

    assert 'wager' not in email.text


def test_the_longest_morning_with_every_move_line_stays_within_the_limits():
    rows = prewritten_rows()
    longest = max((row for row in rows if '\n' not in row['body']),
                  key=lambda row: len(row['body']))
    with_news = next(row for row in rows if '\n' in row['body'])
    somebody = person(1, name='A' * 30, missed_yesterday=True, today_rule=ALL_THREE,
                      yesterday_moves=[dict(HEIST_SUFFERED, other='B' * 30),
                                       dict(HEIST_MADE, other='C' * 30),
                                       dict(DUEL_WON, other='D' * 30)],
                      today_duel=dict(TODAY_DUEL, other='E' * 30),
                      incoming_duels=[dict(CHALLENGE, other='F' * 30),
                                      dict(CHALLENGE, other='G' * 30, day='2026-12-18')],
                      duel_proposals=[dict(PROPOSAL, other='H' * 30, other_accepted=True)],
                      has_wager=False, score=1083,
                      **in_zone('Europe/Rome', hour=7, today='2026-12-29', day_number=23))
    email = morning_of(somebody, content=dict(longest, gif_url=GIF_URL))

    assert word_count(prose(email)) < WORD_LIMIT
    assert len(email.html) < MOVES_HTML_LIMIT
    assert LINE_WAGER in paragraphs(email)

    # December 18 comes before the reminder of the final wager.
    somebody = dict(somebody, has_wager=True, local_today=with_news['day'],
                    today_duel=dict(TODAY_DUEL, other='E' * 30, day=with_news['day']))
    email = morning_of(somebody, content=dict(with_news, gif_url=GIF_URL))

    assert any(line.startswith('Today you duel') for line in paragraphs(email))
    assert len(email.html) < NEWS_HTML_LIMIT


@pytest.mark.parametrize('result, line', [
    ({'won': True, 'amount': 1200}, 'You won your final wager: 1,200 points.'),
    ({'won': False, 'amount': 75}, 'You lost your final wager: 75 points.'),
])
def test_final_score_tells_the_wager_result(result, line):
    email = final_score(person(1, points=21, score=1083, rank=3, wager_result=result),
                        [person(2, points=25, score=4000, rank=1)])

    assert prose(email).startswith('The 25 days are over, and you finish with 1,083 points')
    assert paragraphs(email)[3] == line
    assert paragraphs(email)[4] == 'Your final score: 1,083 points · 3rd of 10 · 21 of 25 days'
    assert len(email.html) < HTML_LIMITS['finisher']


def test_final_score_without_a_wager_has_no_wager_line():
    email = final_score(person(1, points=21, score=1083, rank=3, has_wager=False),
                        [person(2, points=25, score=4000, rank=1)])

    assert 'wager' not in email.text
    assert paragraphs(email)[3].startswith('Your final score: ')


def test_final_score_with_a_negative_score():
    email = final_score(person(1, points=2, score=-150, rank=10),
                        [person(2, points=25, score=4000, rank=1)])

    assert 'you finish with -150 points and 2 of 25 days done.' in prose(email)
    assert '10th' not in email.text


def test_prepare_due_puts_the_move_lines_in_the_morning_email_only(monkeypatch, tmp_path):
    install(monkeypatch)
    people = [
        person(1, yesterday_moves=[HEIST_SUFFERED], today_duel=TODAY_DUEL),
        person(2, name='Gab', emails_sent=[], incoming_duels=[CHALLENGE]),
        person(3, name='Lane'),
    ]
    summary, records = prepare('due', make_roster(people), tmp_path / 'out')

    by_kind = {(r['kind'], r['to']): r for r in records}
    ada = by_kind[('morning', 'user1@example.com')]['text']
    assert f'\n\n{LINE_SUFFERED}\n\n{LINE_TODAY}\n\n' in ada
    assert LINE_CHALLENGE in by_kind[('morning', 'user2@example.com')]['text']
    assert 'heist' not in by_kind[('welcome', 'user2@example.com')]['text']
    assert 'duel' not in by_kind[('morning', 'user3@example.com')]['text']


def test_the_december_13_morning_announces_the_big_moves():
    row = {r['day']: r for r in prewritten_rows()}['2026-12-13']

    assert row['subject'].startswith('Day 7: ')
    assert 40 <= word_count(row['body']) <= 65
    assert '\n' not in row['body']

    for words in ('heist', 'duel', 'final wager', 'PDF', 'scoring page'):
        assert words in row['body'], words

    assert '!' not in row['body'] and '—' not in row['body']


def test_a_duel_from_december_20_tells_its_hours_on_the_athletes_clock():
    # Gab on Eastern and the athlete on Pacific: 6 AM Pacific to midnight Eastern.
    duel = dict(TODAY_DUEL, day='2026-12-21', starts='2026-12-21T14:00:00+00:00',
                ends='2026-12-22T05:00:00+00:00')
    email = morning_of(person(1, today_duel=duel, **in_zone('America/Los_Angeles', hour=7,
                                                           today='2026-12-21', day_number=15)))

    assert ('Today you duel Gab for 200 points, 6 AM to 9 PM your time: only what you log '
            'then counts.') in paragraphs(email)


@pytest.mark.parametrize('moment', ['tomorrow', '2026-12-21T14:00:00', 12])
def test_duel_hours_must_be_timestamps_with_an_offset(moment):
    with pytest.raises(ValueError, match='today_duel.starts'):
        common.moves_of({'today_duel': dict(TODAY_DUEL, starts=moment)})
