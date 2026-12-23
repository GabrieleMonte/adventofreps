"""Tests for jobs/radio: the play by play, the script checker and the word count.

Run from the repository root: python3 -m pytest tests/test_radio.py
No network (ElevenLabs is faked), no ffmpeg.
"""

import copy
import json
from pathlib import Path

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
    lines = [{'cue': 'jingle'}, {'cue': 'applause'}] if cues else []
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


def with_cues(after):
    """GOOD with effect cues inserted: after maps a host line index to a list of cue names."""
    lines = script(*GOOD)['lines']
    out = []

    host = -1

    for line in lines:
        out.append(line)
        host += 'speaker' in line
        out += [{'cue': name} for name in after.get(host, [])] if 'speaker' in line else []

    return {'title': 'Ada vs Bea', 'lines': out}


def test_effects_are_allowed_in_measure():
    fine = with_cues({1: ['laugh'], 2: ['crowd'], 3: ['drumroll'], 4: ['ooh']})
    assert radio.check_script(enriched(), fine)['ok']

    too_many = with_cues({0: ['laugh'], 1: ['laugh'], 2: ['laugh'], 3: ['laugh']})
    assert any('4 "laugh" cues: at most 3' in e
               for e in radio.check_script(enriched(), too_many)['errors'])

    twice = with_cues({1: ['laugh', 'laugh']})
    assert any('the same cue twice in a row' in e
               for e in radio.check_script(enriched(), twice)['errors'])

    roll_into_nothing = with_cues({1: ['drumroll', 'crowd']})
    assert any('drumroll leads straight into a host line' in e
               for e in radio.check_script(enriched(), roll_into_nothing)['errors'])

    unknown = with_cues({1: ['kazoo']})
    assert any('a cue is' in e for e in radio.check_script(enriched(), unknown)['errors'])

    silent_opening = script(*GOOD)
    silent_opening['lines'].remove({'cue': 'applause'})
    assert any('applauds the opening' in e
               for e in radio.check_script(enriched(), silent_opening)['errors'])


def test_a_title_steers_clear_of_recent_story_words():
    packet = enriched()
    packet['recent_titles'] = ['Cook Chris vs Lane: the midnight ambush',
                               'Gab vs Gilron: the 10:10 AM ambush']
    stale = {'title': 'Ada vs Bea: the morning ambush', 'lines': script(*GOOD)['lines']}
    errors = radio.check_script(packet, stale)['errors']

    assert errors == ['Title: "ambush" was in a recent title; tell this story in fresh words.']

    # Names and common words are free to repeat; "midnight" is only stale once it was used.
    fresh = {'title': 'Ada vs Bea: Bea with the midnight oil', 'lines': stale['lines']}
    assert radio.stale_title_words(packet, fresh['title']) == {'midnight'}
    fresh['title'] = 'Ada vs Bea: Bea with 9 miles before breakfast'
    assert radio.check_script(packet, fresh)['ok']


def test_only_listed_athletes_get_pronouns(monkeypatch, tmp_path):
    listed = {'athletes': {'id-gab': {'name': 'Gab', 'pronouns': 'he/him'}}}
    path = tmp_path / 'pronouns.json'
    path.write_text(json.dumps(listed))
    monkeypatch.setattr(radio, 'PRONOUNS_FILE', path)
    packet = {'sides': [{'public_id': 'id-gab', 'name': 'Gab'}, {'public_id': 'id-x', 'name': 'X'}],
              'leader': {'name': 'Gab', 'score': 6418}}
    radio.add_pronouns(packet)

    assert packet['sides'][0]['pronouns'] == 'he/him'
    assert 'pronouns' not in packet['sides'][1]
    assert packet['leader'] == {'name': 'Gab', 'score': 6418, 'pronouns': 'he/him'}


def test_the_pronouns_file_is_well_formed():
    listed = json.loads(radio.PRONOUNS_FILE.read_text())['athletes']

    assert listed['4d7d33df-058a-45e7-a701-7344957549c1'] == {'name': 'Gab', 'pronouns': 'he/him'}
    assert all(set(entry) == {'name', 'pronouns'} for entry in listed.values())


def test_the_talk_never_waits_for_an_effect(monkeypatch):
    lengths = {'jingle': 5.0, 'applause': 4.0, 'line1': 3.0, 'laugh': 2.0, 'line2': 2.0,
               'airhorn': 2.5, 'cheer': 3.0, 'line3': 1.0}
    monkeypatch.setattr(radio, 'audio_seconds', lambda path: lengths[path.name])
    items = [(name if name in radio.CUES else 'voice', Path(name)) for name in lengths]
    placed, total = radio.place_clips(items)
    start = {clip['path'].name: clip['start'] for clip in placed}
    gap = radio.GAP_AFTER_LINE

    # The first line comes in over the jingle's tail, the applause under it.
    assert start['line1'] == 5.0 - radio.CUES['jingle'].lead_in
    assert start['applause'] == 5.0 - radio.CUES['applause'].lead_in

    # A laugh rises under the end of its line, and the next line does not wait for it.
    assert start['laugh'] == start['line1'] + 3.0 - radio.CUES['laugh'].lead_in
    assert start['line2'] == start['line1'] + 3.0 + gap
    assert start['line3'] == start['line2'] + 2.0 + gap

    # Cues in a row are staggered; the episode lasts until the last sound has faded.
    assert start['cheer'] == start['airhorn'] + radio.CUE_STAGGER
    assert total == start['cheer'] + 3.0 + radio.END_PAD
    assert [clip['voice'] for clip in placed].count(True) == 3


def test_every_effect_has_its_files_and_episodes_take_the_variants_in_turn():
    for name, cue in radio.CUES.items():
        for variant in range(cue.variants):
            assert radio.sfx_path(name, variant).is_file(), (name, variant)

    laughs = [radio.sfx_file('laugh', use, 'duel-a').name for use in range(3)]
    assert sorted(laughs) == ['laugh-2.mp3', 'laugh-3.mp3', 'laugh.mp3']
    assert radio.sfx_file('jingle', 5, 'duel-a').name == 'jingle.mp3'

    firsts = {radio.sfx_file('laugh', 0, f'duel-{n}').name for n in range(30)}
    assert len(firsts) == 3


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

    assert transcript == [{'cue': 'jingle'}, {'cue': 'applause'},
                          {'speaker': 'Bruno', 'text': 'Mamma mia!'}, {'cue': 'airhorn'}]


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
