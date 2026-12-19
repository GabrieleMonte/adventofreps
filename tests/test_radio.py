"""Tests for jobs/radio: the play by play, the script checker and the word count.

Run from the repository root: python3 -m pytest tests/test_radio.py
No network (ElevenLabs is faked), no ffmpeg.
"""

import copy

import pytest

from jobs import common
from jobs.radio import radio

# =============================================================================
# A small packet: Ada (Central, challenger) against Bea (Pacific), December 20
# =============================================================================

PACKET = {
    'kind': 'duel', 'duel_id': '00000000-0000-0000-0000-000000000001', 'day': '2026-12-20',
    'day_number': 14, 'total_days': 25, 'stake': 300, 'source': 'matchmaker',
    'is_over': True, 'tie': False, 'winner_side': 1, 'athletes': 15,
    'leader': {'name': 'Gab', 'score': 6418}, 'timeline_complete': True,
    'sides': [
        {'side': 0, 'name': 'Ada', 'tz': 'America/Chicago', 'zone': 'Central',
         'target_amounts': {'miles': 1, 'pushups': 50, 'situps': None},
         'totals': {'miles': 1.0, 'pushups': 50, 'situps': 0},
         'target_points': 174, 'work_points': 174, 'percent': 100.0, 'completed': True,
         'completed_at': '7:05 AM', 'note': 'Easy.', 'song': None, 'score_now': 2700,
         'rank_now': 5, 'streak_now': 9, 'points_swing': 0, 'recent': []},
        {'side': 1, 'name': 'Bea Lynn', 'tz': 'America/Los_Angeles', 'zone': 'Pacific',
         'target_amounts': {'miles': None, 'pushups': None, 'situps': 100},
         'totals': {'miles': 0.0, 'pushups': 0, 'situps': 200},
         'target_points': 59, 'work_points': 100, 'percent': 169.5, 'completed': True,
         'completed_at': '9:30 PM', 'note': None, 'song': None, 'score_now': 3100,
         'rank_now': 3, 'streak_now': 12, 'points_swing': 300, 'recent': []},
    ],
    'events': [
        {'side': 0, 'at': '2026-12-20T13:05:00+00:00', 'clock': '7:05 AM',
         'activity': 'miles', 'amount': 1.0, 'total': 1.0},
        {'side': 0, 'at': '2026-12-20T13:05:02.12345+00:00', 'clock': '7:05 AM',
         'activity': 'pushups', 'amount': 50.0, 'total': 50.0},
        {'side': 1, 'at': '2026-12-21T05:00:00+00:00', 'clock': '9:00 PM',
         'activity': 'situps', 'amount': 100.0, 'total': 100.0},
        {'side': 1, 'at': '2026-12-21T05:30:00+00:00', 'clock': '9:30 PM',
         'activity': 'situps', 'amount': 100.0, 'total': 200.0},
    ],
}


def enriched(timeline=None):
    packet = copy.deepcopy(PACKET)
    packet['play_by_play'] = radio.play_by_play(packet, radio.merge_timeline(packet, timeline))
    return packet


def script(*host_lines, cues=True):
    lines = [{'cue': 'jingle'}] if cues else []
    lines += [{'speaker': s, 'text': t} for s, t in host_lines]
    lines += [{'cue': 'airhorn'}] if cues else []
    return {'title': 'Ada vs Bea', 'lines': lines}


GOOD = [
    ('Bruno', '[excited] Good evening, amici e amiche! Day 14 of 25.'),
    ('Kev', '[deadpan] Ada against Bea, 300 points.'),
    ('Bruno', '7:05 AM, Central time, Ada logs 1 mile and 50 push-ups! 100 percent!'),
    ('Kev', 'Bea waits. 9:30 PM, Pacific: 200 sit-ups, 170 percent.'),
    ('Bruno', 'Bea wins! Bea climbs to 3,100. Keep moving, amici e amiche!'),
]


# =============================================================================
# Play by play
# =============================================================================

def test_play_by_play_tracks_percent_and_lead_changes():
    plays = enriched()['play_by_play']

    assert [p['percent_after'] for p in plays] == [57.5, 100.0, 100.0, 169.5]
    assert [p['leader_after'] for p in plays] == [0, 0, None, 1]     # level at 9:00 PM
    assert [p['lead_change'] for p in plays] == [True, False, False, True]


def test_an_account_of_the_athletes_replaces_the_logs_it_covers():
    timeline = {'about': 'x', 'sides': {'1': [{'time': '18:00', 'situps': 150}]}}
    plays = enriched(timeline)['play_by_play']
    bea = [p for p in plays if p['side'] == 1]

    # The 9:00 PM log (100) is covered; the 9:30 PM one continues to 200.
    assert [(p['source'], p['clock'], p['total']) for p in bea] == [
        ('reported', '6:00 PM', 150.0), ('logged', '9:30 PM', 200.0)]


# =============================================================================
# Script checks
# =============================================================================

def test_a_good_script_passes():
    verdict = radio.check_script(enriched(), script(*GOOD))

    assert verdict == {'ok': True, 'words': verdict['words'], 'errors': []}


@pytest.mark.parametrize('line, error', [
    ('Bea logs 250 sit-ups!', '250 is not a number in the packet'),
    ('At 8:15 PM Bea moves.', '8:15 PM is not a time in the packet'),
    ('Bea does twelve more.', 'write "twelve" in digits'),
    ('For all of humanity!', '"humanity" is not used'),
    ('[yelling] Go!', 'unknown audio tags'),
])
def test_wrong_facts_and_words_are_caught(line, error):
    verdict = radio.check_script(enriched(), script(*GOOD[:2], ('Kev', line), *GOOD[2:]))

    assert not verdict['ok']
    assert any(error in message for message in verdict['errors']), verdict['errors']


def test_the_shape_is_checked():
    no_cues = radio.check_script(enriched(), script(*GOOD, GOOD[1], cues=False))
    assert any('jingle' in e for e in no_cues['errors'])
    assert any('airhorn' in e for e in no_cues['errors'])

    no_sign_off = GOOD[:-1] + [('Bruno', 'Bea wins! Bea climbs to 3,100.')]
    assert any('amici e amiche' in e
               for e in radio.check_script(enriched(), script(*no_sign_off))['errors'])

    nameless = [(s, t.replace('Bea', 'Someone')) for s, t in GOOD]
    assert any('Bea Lynn is never named' in e
               for e in radio.check_script(enriched(), script(*nameless))['errors'])


def test_numbers_derived_from_the_packet_are_allowed():
    # The score before the duel (3,100 - 300), tomorrow's streak (12 + 1), a whole percent.
    lines = GOOD[:2] + [('Kev', 'Bea started at 2,800, 170 percent, and 13 days tomorrow.')]
    assert radio.check_script(enriched(), script(*lines, *GOOD[2:]))['ok']


@pytest.mark.parametrize('text, words', [
    ('3,330 points', 6),
    ('123.9 percent', 7),
    ('9:00 AM, Central', 4),
    ('Che bello!', 2),
    ('[excited] 20 sit-ups', 2),
])
def test_spoken_words_count_numbers_as_they_sound(text, words):
    assert radio.spoken_words(text) == words


def test_transcript_drops_the_audio_tags():
    transcript = radio.transcript_of(script(('Bruno', '[shouting] Mamma mia!')))

    assert transcript == [{'cue': 'jingle'}, {'speaker': 'Bruno', 'text': 'Mamma mia!'},
                          {'cue': 'airhorn'}]


class FakeResponse:
    def __init__(self, status_code, text='', content=b''):
        self.status_code, self.text, self.content = status_code, text, content


@pytest.fixture
def elevenlabs(monkeypatch):
    """Replies ElevenLabs with the queued responses, and counts the calls."""
    replies, calls = [], []

    def fake_request(method, url, **kwargs):
        calls.append(url)
        return replies.pop(0)

    monkeypatch.setenv('ELEVENLABS_API_KEY', 'test-key')
    monkeypatch.setattr(common, 'http_request', fake_request)
    monkeypatch.setattr(radio, 'TTS_RETRY_SECONDS', 0)
    return replies, calls


@pytest.mark.parametrize('reply', [
    FakeResponse(401, '{"detail": {"status": "quota_exceeded"}}'),
    FakeResponse(401, '{"detail": {"status": "invalid_api_key"}}'),
    FakeResponse(402, 'payment required'),
    FakeResponse(400, '{"detail": {"status": "quota_exceeded"}}'),
])
def test_an_account_problem_is_a_settings_error_and_costs_no_try(elevenlabs, tmp_path, reply):
    replies, calls = elevenlabs
    replies.append(reply)

    with pytest.raises(common.ConfigError, match='ElevenLabs refused the account'):
        radio.voice_line('Bruno', 'Mamma mia!', tmp_path)

    assert len(calls) == 1
    assert not list(tmp_path.iterdir())


def test_a_bad_line_is_a_failure_and_a_busy_server_is_retried(elevenlabs, tmp_path):
    replies, calls = elevenlabs
    replies.extend([FakeResponse(429, 'busy'), FakeResponse(422, 'bad text')])

    with pytest.raises(radio.RadioError, match='HTTP 422'):
        radio.voice_line('Kev', 'Yeah.', tmp_path)

    assert len(calls) == 2

    replies.append(FakeResponse(200, content=b'mp3'))
    assert radio.voice_line('Kev', 'Yeah.', tmp_path).read_bytes() == b'mp3'


@pytest.mark.parametrize('activity, amount, points', [
    ('miles', 5, 334), ('pushups', 200, 209), ('pushups', 250, 250), ('pushups', 300, 300),
    ('pushups', 500, 490), ('situps', 1200, 383), ('situps', 1600, 487), ('situps', 2000, 594),
])
def test_scores_match_the_database(activity, amount, points):
    # Big days of push-ups and sit-ups weigh more, as in aor_activity_score.
    assert radio.activity_score(activity, amount) == points
