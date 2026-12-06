"""Tests for the mailer. No network: the HTTP doorway of the jobs is replaced.

Run from the repository root:

    python3 -m pytest tests/test_jobs.py
"""

from __future__ import annotations

import hashlib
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
ENV_NAMES = ('AOR_MAILER_KEY', 'AOR_REST_URL', 'AOR_PUBLIC_KEY', 'SITE_URL')
HTML_LIMITS = {'welcome': 3500, 'morning': 3000, 'last_call': 3000, 'eliminated': 3000,
               'finisher': 3000}


# =============================================================================
# Helpers
# =============================================================================

def person(number, name='Ada', **fields):
    """One participant record, standing and not logged unless told otherwise."""
    record = {
        'id': f'00000000-0000-4000-8000-{number:012d}',
        'email': f'user{number}@example.com',
        'name': name,
        'token': f'{number:02d}' + 'ab12cd34' * 7 + 'ef5678',     # 64 characters, as stored
        'created_at': '2026-12-06T12:00:00+00:00',
        'eliminated_on': None,
        'eliminated_day': None,
        'miles': 3.0,
        'pushups': None,
        'situps': None,
        'checked_in_today': False,
        'streak': 0,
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
            'Today has less daylight than any other day of the year.\n'
            'The deadline is still midnight. No discount for darkness.\n'
            'The good news: from tomorrow, every day is a little brighter.\n'
            'Earn it. Log before the sun gives up.'
        ),
        'gif_url': GIF_URL,
        'gif_id': 'abc123',
        'gif_query': 'dark winter morning',
        'source': 'prewritten',
    }
    row.update(fields)
    return row


def make_roster(people, phase='during', day_number=9, seconds_left=4200, content='default'):
    return {
        'phase': phase,
        'today': '2026-12-15',
        'day_number': day_number,
        'total_days': 25,
        'start_date': '2026-12-07',
        'end_date': '2026-12-31',
        'seconds_left': seconds_left,
        'newly_eliminated': 0,
        'remaining': sum(p['eliminated_on'] is None for p in people),
        'total': len(people),
        'participants': people,
        'content': content_row() if content == 'default' else content,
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


def render_all(name='Ada', gif=True):
    """One email of each kind, keyed by kind."""
    somebody = person(1, name=name, miles=10.0, pushups=500, situps=500,
                      eliminated_day=8, streak=7)
    roster = make_roster([somebody, person(2)])
    content = emails.DailyContent.from_row(roster['content'])

    return {
        'welcome': emails.render_welcome(somebody, roster, SITE),
        'morning': emails.render_morning(somebody, roster, content, SITE, gif_attached=gif),
        'last_call': emails.render_last_call(somebody, roster, SITE),
        'eliminated': emails.render_eliminated(somebody, roster, SITE),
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

def test_welcome_goes_to_everyone_standing_and_not_yet_welcomed():
    people = [
        person(1),
        person(2, emails_sent=[]),
        person(3, emails_sent=['morning']),
        person(4, emails_sent=[], eliminated_on='2026-12-07', eliminated_day=1),
    ]

    assert numbers(mailer.select_welcome(make_roster(people, phase='before'))) == ['2', '3']
    assert numbers(mailer.select_welcome(make_roster(people))) == ['2', '3']
    assert mailer.select_welcome(make_roster(people, phase='after', day_number=26)) == []


def test_morning_plan_during_the_challenge():
    people = [
        person(1),
        person(2, checked_in_today=True),
        person(3, eliminated_on='2026-12-14', eliminated_day=8),    # fell yesterday
        person(4, eliminated_on='2026-12-09', eliminated_day=3),    # fell earlier
    ]
    plan = mailer.plan_morning(make_roster(people, day_number=9))

    assert numbers(plan['morning']) == ['1', '2']
    assert numbers(plan['eliminated']) == ['3']
    assert plan['finisher'] == []


def test_morning_plan_on_the_day_after_the_end():
    people = [
        person(1),
        person(2, eliminated_on='2026-12-31', eliminated_day=25),   # fell on the last day
        person(3, eliminated_on='2026-12-20', eliminated_day=14),
    ]
    plan = mailer.plan_morning(make_roster(people, phase='after', day_number=26))

    assert plan['morning'] == []
    assert numbers(plan['eliminated']) == ['2']
    assert numbers(plan['finisher']) == ['1']


@pytest.mark.parametrize('phase, day_number', [('before', 0), ('before', -3), ('after', 27)])
def test_morning_plan_is_empty_outside_the_challenge(phase, day_number):
    people = [person(1), person(2, eliminated_on='2026-12-31', eliminated_day=25)]
    plan = mailer.plan_morning(make_roster(people, phase=phase, day_number=day_number))

    assert plan == {'morning': [], 'eliminated': [], 'finisher': []}


def test_morning_job_starts_with_the_pending_welcomes():
    people = [
        person(1),
        person(2, emails_sent=[]),                                  # signed up overnight
        person(3, eliminated_on='2026-12-14', eliminated_day=8),
    ]
    pairs = mailer.plan('morning', make_roster(people))

    assert kinds_and_numbers(pairs) == [
        ('welcome', '2'), ('morning', '1'), ('morning', '2'), ('eliminated', '3'),
    ]


def test_morning_job_sends_no_welcome_once_the_challenge_is_over():
    people = [person(1, emails_sent=[]), person(2, eliminated_on='2026-12-31', eliminated_day=25)]
    pairs = mailer.plan('morning', make_roster(people, phase='after', day_number=26))

    assert kinds_and_numbers(pairs) == [('eliminated', '2'), ('finisher', '1')]


def test_last_call_goes_to_standing_athletes_who_have_not_logged():
    people = [
        person(1),
        person(2, checked_in_today=True),
        person(3, eliminated_on='2026-12-14', eliminated_day=8),
    ]

    assert numbers(mailer.select_last_call(make_roster(people, seconds_left=4200))) == ['1']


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

    assert mailer.in_last_call_window(roster) is expected
    assert bool(mailer.select_last_call(roster)) is expected


def test_every_kind_is_skipped_when_already_in_emails_sent():
    people = [
        person(1, emails_sent=['welcome', 'morning']),
        person(2, emails_sent=['welcome', 'last_call']),
        person(3, eliminated_on='2026-12-14', eliminated_day=8,
               emails_sent=['welcome', 'eliminated']),
        person(4),
    ]
    roster = make_roster(people)

    morning = mailer.pending(mailer.plan('morning', roster))
    last_call = mailer.pending(mailer.plan('last_call', roster))

    assert kinds_and_numbers(morning) == [('morning', '2'), ('morning', '4')]
    assert kinds_and_numbers(last_call) == [('last_call', '1'), ('last_call', '4')]


# =============================================================================
# prepare: files, summary, GIF
# =============================================================================

def test_prepare_morning_writes_numbered_files_and_a_summary(monkeypatch, tmp_path):
    http = install(monkeypatch)
    people = [
        person(1),
        person(2, emails_sent=[]),
        person(3, emails_sent=['welcome', 'morning']),
        person(4, eliminated_on='2026-12-14', eliminated_day=8, streak=7),
    ]
    out_dir = tmp_path / 'out'
    out_dir.mkdir()
    (out_dir / '007.json').write_text('{}')          # left over from an earlier run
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
        '1 welcome, 2 morning, 1 eliminated; GIF attached (0.0 MB); 1 skipped (already sent)'
    )
    assert not (out_dir / '007.json').exists() and (out_dir / 'notes.txt').exists()

    assert [(r['kind'], r['to']) for r in records] == [
        ('welcome', 'user2@example.com'), ('morning', 'user1@example.com'),
        ('morning', 'user2@example.com'), ('eliminated', 'user4@example.com'),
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

    gif_path = (tmp_path / 'out' / 'gif.gif').resolve()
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
    assert summary['note'] == f'1 morning; no GIF: {reason}'
    assert not (tmp_path / 'out' / 'gif.gif').exists()
    assert records[0]['attachments'] == []
    assert '<img' not in records[0]['html'] and 'GIPHY' not in records[0]['html']
    assert 'Least daylight. Same reps.' in records[0]['html']


def test_content_without_a_gif_address_needs_no_download(monkeypatch, tmp_path):
    http = install(monkeypatch)
    roster = make_roster([person(1)], content=content_row(gif_url=None))
    summary, records = prepare('morning', roster, tmp_path / 'out')

    assert summary['note'] == '1 morning; no GIF today'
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
    assert records[0]['attachments'] == [] and http.calls == []


def test_only_the_morning_emails_carry_the_gif(monkeypatch, tmp_path):
    install(monkeypatch)
    people = [person(1, emails_sent=[]), person(2, eliminated_on='2026-12-14', eliminated_day=8)]
    summary, records = prepare('morning', make_roster(people), tmp_path / 'out')

    assert [(r['kind'], len(r['attachments'])) for r in records] == [
        ('welcome', 0), ('morning', 1), ('eliminated', 0),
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
    assert early['note'] == 'outside the last-call window (phase during, 61200 s left in the day)'
    assert list((tmp_path / 'out').iterdir()) == []      # the earlier 001.json was cleared
    assert http.calls == []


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
    assert summary['note'] == 'no morning email today (phase before, day 0)'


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

    email_file.write_text(json.dumps({'participant_id': 'p', 'kind': 'newsletter'}))
    http.calls.clear()

    assert mailer.main(['sent', str(email_file), '--message-id', 'x']) == common.EXIT_CONFIG
    assert mailer.main(['sent', str(email_file.with_name('999.json'))]) == common.EXIT_CONFIG
    assert http.calls == [] and capsys.readouterr().out == ''


# =============================================================================
# Rendering: escaping, order, and what the Gmail connector needs
# =============================================================================

def test_names_are_html_escaped_in_every_email():
    evil = '<b>Bo</b> & "Al" \'Zë\''

    for kind, email in render_all(name=evil).items():
        if kind == 'eliminated':
            continue                                 # the only email without the name

        assert '<b>Bo' not in email.html, kind
        assert '&lt;b&gt;Bo&lt;/b&gt; &amp; &quot;Al&quot; &#x27;Z&#235;&#x27;' in email.html, kind
        assert evil in email.text, kind


def test_daily_content_is_html_escaped_and_in_order():
    somebody = person(1, pushups=100, situps=200)
    roster = make_roster([somebody, person(2)], content=content_row(
        headline='Reps <now> & later', gif_query="tired 'dog'", body='One.\nTwo.\n\n Three. \n'
    ))
    content = emails.DailyContent.from_row(roster['content'])
    email = emails.render_morning(somebody, roster, content, SITE, gif_attached=True)
    page = email.html

    assert content.lines == ('One.', 'Two.', 'Three.')
    assert "alt='GIF: tired &#x27;dog&#x27;'" in page
    assert email.subject == 'Day 15: The shortest day of the year'

    order = [
        'Day 9 of 25 &#183; 2 still standing', "<img src='cid:att0'",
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
    for kind, email in render_all(gif=gif).items():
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
        for kind, email in render_all(name=longest_name, gif=gif).items():
            size = len(email.html.encode('utf-8'))
            assert size < HTML_LIMITS[kind], f'{kind}: {size} bytes'


def test_buttons_and_links_by_kind():
    rendered = render_all()
    token_link = emails.checkin_url(SITE, person(1)['token'])

    assert f"href='{token_link}'" in rendered['welcome'].html
    assert f"href='{token_link}'" in rendered['morning'].html
    assert f"href='{token_link}'" in rendered['last_call'].html
    assert 'checkin.html' not in rendered['eliminated'].html
    assert 'checkin.html' not in rendered['finisher'].html

    for kind, label in [('welcome', 'Open check-in'), ('morning', 'Log today'),
                        ('last_call', 'Log today'), ('eliminated', 'See leaderboard'),
                        ('finisher', 'See final standings')]:
        assert f'>{label}</a>' in rendered[kind].html


@pytest.mark.parametrize('seconds_left, phrase', [
    (4200, 'One hour'), (5400, 'One hour'), (3000, 'One hour'), (2400, '40 minutes'),
    (60, '1 minute'), (5, '1 minute'),
])
def test_last_call_states_the_time_left(seconds_left, phrase):
    assert emails.time_left_phrase(seconds_left) == phrase
