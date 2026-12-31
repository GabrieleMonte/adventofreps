"""Tests for jobs/wrapped/clips.py: text matching, alignment to recognized words and the choice
of clips, with fake word timings.

Run from the repository root: python3 -m pytest tests/test_wrapped_clips.py
No network, no ffmpeg, no faster-whisper.
"""

from __future__ import annotations

from jobs.wrapped import clips
from jobs.wrapped.clips import Word

# =============================================================================
# Helpers
# =============================================================================

def timed(text: str, start: float = 0.0, step: float = 0.35) -> list[Word]:
    """Recognized words, one every `step` seconds, each lasting 0.3 s."""
    return [Word(w, round(start + i * step, 3), round(start + i * step + 0.3, 3))
            for i, w in enumerate(text.split())]


def episode(lines: list[dict], winner: str | None = None, eid: str = 'e1') -> dict:
    return {'id': eid, 'title': f'Episode {eid}', 'winner_id': winner, 'transcript': lines}


ATHLETES = {
    'p-gil': {'name': 'Gilron', 'variants': clips.spoken_names('Gilron')},
    'p-chris': {'name': 'Cook Chris', 'variants': clips.spoken_names('Cook Chris')},
    'p-ali': {'name': 'Mama (Ali)', 'variants': clips.spoken_names('Mama (Ali)')},
}

# =============================================================================
# Text
# =============================================================================

def test_tokens_normalize_numbers_possessives_and_hyphens():
    assert clips.tokens("9:53 AM! Chris's 50 push-ups, 206.2%") == [
        '953', 'am', 'chris', '50', 'push', 'ups', '2062', 'percent']
    assert clips.tokens('9.53 a.m.') == ['953', 'am']


def test_spoken_names():
    assert clips.spoken_names('Cook Chris') == [('cook', 'chris'), ('chris',)]
    assert clips.spoken_names('Mama (Ali)') == [('mama',), ('ali',)]
    assert clips.spoken_names('Andrea🇮🇹') == [('andrea',)]
    assert clips.spoken_names('Giacomo Montefalcone') == [('giacomo', 'montefalcone'),
                                                          ('giacomo',)]


def test_names_in_needs_whole_capitalized_words():
    variants = clips.spoken_names('Mama (Ali)')
    assert clips.names_in(clips.name_tokens('Mama takes the lead'), variants)
    assert clips.names_in(clips.name_tokens("and Ali's answer"), variants)
    assert not clips.names_in(clips.name_tokens('Mamma mia, what a finish'), variants)

    lane = clips.spoken_names('Lane')
    assert clips.names_in(clips.name_tokens('Lane wins!'), lane)
    assert not clips.names_in(clips.name_tokens('No fear. Pick a lane.'), lane)


def test_misgenders_only_a_lone_named_athlete():
    athletes = {
        'p-gab': {'name': 'Gab', 'pronouns': 'he/him', 'variants': [('gab',)]},
        'p-manu': {'name': 'Manu', 'pronouns': 'she/her', 'variants': [('manu',)]},
        'p-x': {'name': 'Xan', 'pronouns': None, 'variants': [('xan',)]},
    }
    assert clips.misgenders('Gab keeps her points and her streak.', athletes)
    assert not clips.misgenders('Gab gains 300 points. Manu keeps all of hers.', athletes)
    assert not clips.misgenders('Gab and Manu: she answers, he waits.', athletes)
    assert not clips.misgenders('Xan keeps her points.', athletes)


def test_sentences_keep_quotes_and_decimals():
    assert clips.sentences('She hits 206.2 percent! Her note: "Daje!" Short and loud.') == [
        'She hits 206.2 percent!', 'Her note: "Daje!"', 'Short and loud.']


# =============================================================================
# Alignment
# =============================================================================

def test_align_survives_a_misspelled_name():
    script = clips.tokens('Gilron takes the lead at 10:10 AM')
    heard = clips.tokens('Gil Ron takes the lead at 10:10 a.m.')
    placed = clips.align(script, heard)

    assert placed[0] == (0, 1, False)               # 'gilron' spans 'gil' and 'ron'
    assert placed[1] == (2, 2, True)
    assert all(p is not None for p in placed)


def test_line_span_times_come_from_the_recognized_words():
    words = timed('Gil Ron takes the lead at 10:10 a.m. with 50 push-ups', start=10.0)
    heard, owner = clips.word_tokens(words)
    text = 'Gilron takes the lead at 10:10 AM with 50 push-ups.'
    placed = clips.align(clips.tokens(text), heard)
    spans = clips.line_spans(text, placed, owner, words, clips.spoken_names('Gilron'))

    assert len(spans) == 1
    assert spans[0].start == 10.0                   # 'Gil'
    assert spans[0].end == words[-1].end            # 'push-ups'


def test_line_spans_offer_each_sentence_run_with_the_name():
    text = 'What a morning. Cook Chris takes the lead! The crowd goes wild.'
    words = timed(text)
    heard, owner = clips.word_tokens(words)
    placed = clips.align(clips.tokens(text), heard)
    spans = clips.line_spans(text, placed, owner, words, clips.spoken_names('Cook Chris'))
    found = {s.text for s in spans}

    assert 'Cook Chris takes the lead!' in found
    assert 'What a morning. Cook Chris takes the lead! The crowd goes wild.' in found
    assert 'What a morning.' not in found
    assert 'The crowd goes wild.' not in found


def test_a_poorly_matched_span_is_dropped():
    text = 'Cook Chris takes the lead with a huge set'
    words = timed('some completely different words were heard here instead')
    heard, owner = clips.word_tokens(words)
    placed = clips.align(clips.tokens(text), heard)

    assert clips.line_spans(text, placed, owner, words, clips.spoken_names('Cook Chris')) == []


def test_cut_window_stays_off_the_neighbouring_words():
    words = [Word('a', 0.0, 0.50), Word('b', 0.52, 1.0), Word('c', 1.0, 3.0),
             Word('d', 3.1, 3.5)]
    span = clips.Span('b c', 0.52, 3.0, 1, 2)

    assert clips.cut_window(span, words) == (0.5, 3.1)

    alone = clips.Span('a', 0.0, 0.5, 0, 0)
    assert clips.cut_window(alone, [Word('a', 0.0, 0.5)]) == (0.0, 0.75)


def test_a_short_call_runs_on_into_the_sting_but_not_into_words():
    words = [Word('Gab', 10.0, 10.4), Word('wins!', 10.4, 11.0), Word('next', 14.0, 14.3)]
    span = clips.Span('Gab wins!', 10.0, 11.0, 0, 1)
    assert clips.cut_window(span, words) == (9.92, 12.42)

    close = words[:2] + [Word('next', 11.6, 12.0)]
    assert clips.cut_window(span, close) == (9.92, 11.55)     # still too short: dropped


def test_edges_snap_to_the_quiet_moments_around_the_words():
    # 10 ms frames: voice -10 dB from 1.00 s to 2.00 s, a gap at -60 dB around it, and the
    # neighbouring words' voice before 0.80 s and from 2.20 s.
    envelope = [-10.0] * 80 + [-60.0] * 20 + [-10.0] * 100 + [-60.0] * 20 + [-10.0] * 80
    words = [Word('before', 0.3, 0.9), Word('call', 1.05, 1.9), Word('after', 2.1, 2.6)]
    span = clips.Span('call', 1.05, 1.9, 1, 1)

    assert clips.snap_start(envelope, 1.05, 0.3) == (0.8, 1.0)     # the fall, the onset
    assert clips.snap_end(envelope, 1.9, 2.6) == (2.0, 2.2)        # the offset, the rise

    assert clips.cut_window(span, words, envelope=envelope) == (0.92, 2.19)

    # A tight gap: the padding stops a frame short of the neighbouring voice.
    tight = [-10.0] * 97 + [-60.0] * 3 + [-10.0] * 100 + [-60.0] * 5 + [-10.0] * 95
    assert clips.cut_window(span, words, envelope=tight) == (0.98, 2.04)

    # Talk over a crowd, no quiet moment: the recognized times, off the neighbouring words.
    crowd = [-10.0] * 300
    assert clips.snap_start(crowd, 1.05, 0.3) == (None, None)
    assert clips.cut_window(span, words, envelope=crowd) == (0.97, 2.1)

    # At the end of a line the next line's first word is often heard early: run past it a bit.
    last = span._replace(ends_line=True)
    assert clips.cut_window(last, words, envelope=crowd) == (0.97, 2.15)


def test_a_late_recognized_start_is_moved_to_the_voice():
    # The voice rises at 1.00 s, the recognizer says 1.40 s.
    envelope = [-10.0] * 80 + [-60.0] * 20 + [-10.0] * 100 + [-60.0] * 100
    words = [Word('before', 0.3, 0.9), Word('call', 1.4, 1.9)]
    span = clips.Span('call', 1.4, 1.9, 1, 1)

    assert clips.cut_window(span, words, envelope=envelope) == (0.92, 2.25)


# =============================================================================
# Selection
# =============================================================================

def test_episode_candidates_find_each_named_athlete():
    lines = [
        {'cue': 'jingle'},
        {'speaker': 'Bruno', 'text': 'Good evening, amici! Tonight Gilron faces Cook Chris.'},
        {'speaker': 'Kev', 'text': 'Nobody else is here.'},
        {'speaker': 'Bruno', 'text': 'Gilron takes the lead with 50 push-ups! Mamma mia!'},
        {'cue': 'crowd'},
        {'speaker': 'Kev', 'text': 'Chris logged a mile while making pizza dough, I hear.'},
        {'cue': 'laugh'},
    ]
    spoken = ' '.join(line['text'] for line in lines if 'speaker' in line)
    words = timed(spoken.replace('Gilron', 'Gil Ron'))
    found = clips.episode_candidates(episode(lines, winner='p-gil'), words, ATHLETES)

    assert set(found) == {'p-gil', 'p-chris'}
    assert [c['text'] for c in found['p-chris']][-1].startswith('Chris logged a mile')
    best_gil = max(found['p-gil'], key=lambda c: c['score'])
    assert best_gil['text'].startswith('Gilron takes the lead')


def test_bookkeeping_is_boring_unless_a_joke_softens_it():
    def span(text: str) -> clips.Span:
        return clips.Span(text, 0.0, 4.0, 0, 1, True)

    assert clips.is_boring(span('Gab gains 300 points.'), joke=False)
    assert clips.is_boring(span('Gab gains 300 points.'), joke=True)
    assert clips.is_boring(span('Lane wins, 315 percent to 297!'), joke=False)
    assert clips.is_boring(span('From Eastern time, rank 11, Smellis!'), joke=False)
    assert clips.is_boring(span("Andrea's target: 1 mile and 50 sit-ups."), joke=False)
    assert clips.is_boring(span('JC, number 2 overall, out-scored by math.'), joke=False)
    assert not clips.is_boring(span('JC, number 2 overall, out-scored by math.'), joke=True)
    assert not clips.is_boring(span('Smellis did 537 work points and then retired.'), False)
    assert not clips.is_boring(span('Chris takes the lead! Che bello!'), joke=False)


def test_score_puts_jokes_first_then_big_calls_then_quotes():
    variants = clips.spoken_names('Cook Chris')
    joke = clips.Span('Chris is applying for a statue.', 0.0, 3.5, 0, 1, True)
    call = clips.Span('Che bello! Cook Chris takes the lead!', 0.0, 3.5, 0, 1, True)
    quote = clips.Span('And the note from Chris, one single word: "Outside."', 0.0, 3.5, 0, 1)
    dull = clips.Span('Meanwhile Chris logs 50 push-ups.', 0.0, 3.5, 0, 1, True)

    joke_score = clips.score(joke, 'Kev', variants, False, 'laugh')
    call_score = clips.score(call, 'Bruno', variants, False, 'crowd')
    quote_score = clips.score(quote, 'Bruno', variants, False, None)

    assert joke_score > call_score > quote_score >= clips.MIN_SCORE
    assert clips.score(dull, 'Bruno', variants, False, None) < clips.MIN_SCORE


def test_a_joke_needs_its_punchline():
    middle = clips.Span('Chris is applying for a statue.', 0.0, 3.5, 0, 1, False)
    end = middle._replace(ends_line=True)

    assert not clips.is_joke(middle, 'Kev', 'laugh')
    assert clips.is_joke(end, 'Kev', 'laugh')
    assert not clips.is_joke(end, 'Bruno', 'laugh')


def test_pick_takes_different_episodes_first_and_no_repeats():
    def candidate(eid: str, value: float, text: str) -> dict:
        return {'episode_id': eid, 'score': value, 'text': text}

    pool = [candidate('e1', 9, 'A wins!'), candidate('e1', 8, 'A leads!'),
            candidate('e2', 5, 'A answers.'), candidate('e3', 4, 'A wins!'),
            candidate('e1', 7, 'A strikes.')]

    assert [c['text'] for c in clips.pick(pool)] == ['A wins!', 'A answers.']
    assert [c['text'] for c in clips.pick(pool, limit=3)] == ['A wins!', 'A answers.',
                                                              'A leads!']
    assert clips.pick(pool[:1]) == pool[:1]
    assert clips.pick([]) == []


def test_pick_skips_what_accept_refuses():
    pool = [{'episode_id': 'e1', 'score': 9, 'text': 'A wins!'},
            {'episode_id': 'e1', 'score': 8, 'text': 'A leads!'},
            {'episode_id': 'e2', 'score': 5, 'text': 'A answers.'}]
    tried = []

    def accept(candidate: dict) -> bool:
        tried.append(candidate['text'])
        return candidate['text'] != 'A answers.'

    assert [c['text'] for c in clips.pick(pool, accept)] == ['A wins!', 'A leads!']
    assert tried == ['A wins!', 'A answers.', 'A leads!']      # each tried once


# =============================================================================
# Checks of a cut
# =============================================================================

def test_heard_matches_accepts_the_same_words_spelled_otherwise():
    check = clips.heard_matches
    assert check('Mamma mia! Gilron wins and takes it!', 'Mamma Mia! Gilron wins and takes it!') \
        is None
    assert check('JC throws in 1 mile! 117.2 percent! Bravissimo!',
                 'Jaycee throws in 1 mile, 117 .2 % Bravissimo!') is None
    assert check('Gilron logged 324 on December 18, then 0, then 0.',
                 'Gilron logged 324 on December 18th, then zero, then zero.') is None
    assert check('From Eastern time, Smellis!', 'From Eastern Time, Smellist!') is None


def test_heard_matches_refuses_clipped_or_extra_words():
    check = clips.heard_matches
    assert check('Number 3 overall, streak of 18, Jim!', 'Number 3 overall, streak of 18, gy -')
    assert check('Then Lane edges back. JC grabs it again!',
                 'and lane edges back. JC grabs it again.')
    assert check('7:30 PM, Central time! Gab drops 6.5 miles!',
                 'Friday 7 30 p .m. Central time gab drops 6.5 miles')
    assert check('Lane wins, 315 percent to 297!', 'Lane wins, 315 percent to 297! His note')
    assert check('Lane wins!', '') == 'nothing heard'


def test_edge_silence():
    envelope = [-80.0] * 50 + [-10.0] * 100 + [-80.0] * 20
    assert clips.edge_silence(envelope) == (0.5, 0.2)
