"""Wrapped radio clips: up to two short moments per athlete from Advent of Reps Radio.

Run from the repository root (local only, never in the cloud jobs):

    python3 -m jobs.wrapped.clips --out docs/assets/wrapped [--cache DIR] [--model small.en]

Workflow:

1. The published episodes come from the public RPC radio_list; each MP3 is downloaded once
   into the cache (CACHE/audio/<episode_id>.mp3).
2. Each episode is transcribed once on this machine with faster-whisper (word timestamps,
   CPU, int8, voice detection; heard again without it when words are missing) and the words
   are cached (CACHE/words/<episode_id>.json). Re-runs only fetch and transcribe the
   episodes that are new.
3. Every host line of the published transcript that names an athlete is found in the audio
   by aligning the transcript's words to the recognized words (difflib over normalized word
   sequences), so a name the recognizer spells wrong (Gilron, Smellis, Manu) still lands.
4. Each line gives one candidate: the whole line, or the run of its sentences around the
   name, 2.5 to 7 seconds long (a short call may run on into the sting after it). A name
   counts only when capitalized ("pick a lane" is not Lane); a sentence with a pronoun that
   is not the athlete's, and any score bookkeeping (points changing hands, ranks, streaks,
   the verdict's arithmetic), are never used. Best first: a Kev joke about the athlete (the
   laugh track answers it), Bruno calling a big moment, a line quoting the athlete's note or
   song. A dull line is not used at all, so an athlete may get one clip or none.
5. Each clip's edges are found in the audio as well as from the recognized word times (rough
   where words run together). ffmpeg cuts it (fades, mono 44.1 kHz, two-pass loudnorm to
   -16 LUFS, MP3 64 kbps) into CACHE/trials/, and the cut is transcribed back: it is kept
   only when the words heard are the clip's own, first to last, with nothing before or after
   and no long silence at either end. Otherwise a slightly different cut is tried, then the
   next candidate. Two per athlete, from different episodes when possible, are copied to
   OUT/clips/<public_id>-<n>.mp3 and listed in OUT/clips.json; clip files no longer listed
   are removed. Cuts and checks are cached, so a re-run only works on what changed.

Needs ffmpeg and `pip install faster-whisper` (which brings numpy; neither is in
jobs/requirements.txt: only this local script uses them). The episodes and their audio are
public, so no key is read.
"""

from __future__ import annotations

import argparse
import datetime
import difflib
import hashlib
import json
import logging
import re
import shutil
import subprocess
import sys
import unicodedata
from pathlib import Path
from typing import NamedTuple

from jobs import common
from jobs.radio import radio

# =============================================================================
# Constants
# =============================================================================

ROOT = Path(__file__).resolve().parent.parent.parent
DEFAULT_CACHE = ROOT / 'out' / 'wrapped-cache'

# Speech to text (faster-whisper), run locally.
WHISPER_MODEL = 'small.en'
WHISPER_DEVICE = 'cpu'
WHISPER_COMPUTE = 'int8'
WHISPER_PROMPT = 'Advent of Reps Radio with Bruno and Kev. Athletes: '
TRANSCRIBE_VERSION = 2     # bump when the settings change, so every episode is heard again
# The recognizer sometimes skips a stretch of speech. It listens with voice detection first;
# when more than this share of the transcript's words is still missing, it listens again
# without, and the hearing that misses fewer words is kept.
MAX_MISSING_SHARE = 0.02

# How the hosts say a name, when it is not the display name's first word (plus words in
# parentheses, which are added on their own: "Mama (Ali)" is also "Ali").
SPOKEN_NAMES = {
    'Cook Chris': ('Cook Chris', 'Chris'),
}

# Clip length, in seconds, padding included. A short line followed by a sting (an airhorn,
# the crowd) may run on into the sting to reach the minimum, never into the next words.
MIN_SECONDS = 2.5
MAX_SECONDS = 7.0
CLIPS_PER_ATHLETE = 2

# A span is trusted only when enough of its words were recognized as written and its pace
# is that of speech (words as spoken: '257.4' is 5 words).
MIN_EXACT_SHARE = 0.5
MIN_WORDS_PER_SECOND = 1.2
MAX_WORDS_PER_SECOND = 6.5

# Edges. Recognized word times are rough where words run together, so each edge is also
# looked for in the audio (a 10 ms level envelope of the episode): around the quietest moment
# near it, the voice is where the level is VOICE_RISE_DB above that quiet. The quiet moment
# is looked for up to EDGE_BEFORE seconds before the first word and EDGE_AFTER after the
# last (see cut_window).
FRAME = 0.01
EDGE_BEFORE = 0.6
EDGE_AFTER = 0.5
VOICE_RISE_DB = 12.0
STING_GUARD = 0.15         # a run-on into a sting stops this long before the next word
# Lines are mixed with radio.GAP_AFTER_LINE of no voice between them, but a crowd effect can
# fill that gap, and the recognizer then starts the next line's first word early. The end of
# a line may run this far past that recognized start.
LINE_END_SLACK = 0.15

# Cut, in seconds. The padding never reaches into a neighbouring word.
PAD_BEFORE = 0.08
PAD_AFTER = 0.25
FADE_IN = 0.05
FADE_OUT = 0.2
LOUDNESS = 'I=-16:TP=-1.5:LRA=11'
SAMPLE_RATE = 44100
BITRATE = '64k'
CUT_VERSION = 2            # bump when the cut changes, so every clip is cut again

# Selection. Score bookkeeping is never used: a span with a HARD_BORING phrase in any
# sentence is dropped, and one with a SOFT_BORING phrase too, unless it is a joke (a Kev line
# the laugh track answers). Then, best first: a Kev joke about the athlete, Bruno calling a
# big moment, a line quoting the athlete's note or song. A span below MIN_SCORE is not used:
# an athlete with only dull mentions gets fewer clips, or none.
HARD_BORING = ('gains', 'keeps', 'kept', '300 points', 'takes the 300', 'climbs to',
               'drops to', 'percent to', 'percent against', 'streak', 'streaks', 'rank',
               'leaderboard', 'standings', 'on the line', 'on the table', 'stake')
SOFT_BORING = ('points', 'overall', 'usual day', 'target', 'corner', 'measured',
               'raw numbers', 'raw work', 'in the world', 'on the board')
# Lines the organizer turned down (someone else's note read aloud): never used.
TURNED_DOWN = ("Jim's note: JC", 'Now 6hr of driving')
JOKE_CUES = ('laugh', 'ooh', 'rimshot')
BIG_CUES = ('crowd', 'airhorn', 'cheer', 'applause', 'drumroll')
LEAD_PHRASES = ('takes the lead', 'in front', 'takes it back', 'answers', 'fires back',
                'strikes', 'explodes', 'wakes up', 'grabs', 'edges', 'in one tap', 'lead change',
                'comes back', 'does not stop', 'runs it up')
SHOUTED_PHRASES = ('logs', 'drops', 'opens with')     # a big moment only when shouted (!)
BIG_PHRASES = ('mamma mia', 'che bello', 'bravissimo', 'incredible', 'what a', 'unstoppable',
               'beautiful', 'miles')
QUOTE_WORDS = ('note', 'song')
JOKE_SCORE = 10.0
QUOTE_SCORE = 4.0
LEAD_SCORE = 4.0
BIG_SCORE = 2.0
WIN_SCORE = 2.0
KEV_SCORE = 1.0
MIN_SCORE = 4.0

# Every cut is transcribed back and kept only when the words heard are the clip's own: the
# same first and last words (a misheard name passes when it is spelled alike) and nothing
# before or after them, and no long silence at either end.
MIN_HEARD_SHARE = 0.7      # character similarity of the clip's text and the words heard
EDGE_SLACK_CHARS = 2       # characters the first and last matches may sit from either end
MAX_LEAD_SILENCE = 0.35    # seconds below the clip's peak by SILENCE_DB, at the start
MAX_TAIL_SILENCE = 0.5     # and at the end
SILENCE_DB = 35.0
NUMBER_WORDS = {'zero': '0', 'one': '1', 'two': '2', 'three': '3', 'four': '4', 'five': '5',
                'six': '6', 'seven': '7', 'eight': '8', 'nine': '9', 'ten': '10'}

# A sentence that names one athlete only and holds a pronoun of the other set (the hosts
# once said "Gab keeps her points") is never used.
PRONOUN_SETS = {
    'he/him': ('he', 'him', 'his', 'himself'),
    'she/her': ('she', 'her', 'hers', 'herself'),
}

log = logging.getLogger('aor.wrapped')


class ClipError(RuntimeError):
    """A failure that stops the run, with a message for the log."""


class Word(NamedTuple):
    text: str          # as recognized
    start: float       # seconds into the episode
    end: float


class Span(NamedTuple):
    """A run of whole sentences of one host line, placed in the audio."""
    text: str          # the words as in the transcript
    start: float       # first word's start, seconds
    end: float         # last word's end, seconds
    first_word: int    # index of the first and last recognized word
    last_word: int
    ends_line: bool = False   # the span runs to the end of its line


# =============================================================================
# Text
# =============================================================================

_SPLIT = re.compile(r"[\s\u2014\u2013/-]+")
_SENTENCE_END = re.compile(r'(?:(?<=[.!?])|(?<=[.!?]["\u201d\']))\s+')


def normalize(chunk: str) -> str:
    """One word for matching: lower case, no accents, no possessive, only letters and digits
    ('9:53' and '9.53' both give '953', "Chris's" gives 'chris', '%' gives 'percent')."""
    text = unicodedata.normalize('NFKD', chunk).encode('ascii', 'ignore').decode().lower()
    text = text.replace('%', ' percent')
    text = re.sub(r"['\u2019]s\b", '', text)
    return re.sub(r'[^a-z0-9 ]', '', text).strip()


def tokens(text: str) -> list[str]:
    """The normalized words of a text (a hyphenated word gives each part)."""
    out = []

    for chunk in _SPLIT.split(text):
        out.extend(normalize(chunk).split())

    return out


def name_tokens(text: str) -> list[str]:
    """`tokens`, with the words written in lower case marked ('~lane'), so that a name only
    matches a capitalized word: "Pick a lane." does not name Lane."""
    out = []

    for chunk in _SPLIT.split(text):
        letter = re.search(r'[^\W\d_]', chunk)
        mark = '' if letter is None or letter.group().isupper() else '~'
        out.extend(mark + token for token in normalize(chunk).split())

    return out


def word_tokens(words: list[Word]) -> tuple[list[str], list[int]]:
    """The normalized words of recognized words, and for each the index of its word."""
    found, owner = [], []

    for index, word in enumerate(words):
        for token in tokens(word.text):
            found.append(token)
            owner.append(index)

    return found, owner


def sentences(text: str) -> list[str]:
    return [part for part in _SENTENCE_END.split(text.strip()) if part]


def has_phrase(token_list: list[str], phrases: tuple[str, ...]) -> bool:
    joined = ' ' + ' '.join(token_list) + ' '
    return any(' ' + phrase + ' ' in joined for phrase in phrases)


def spoken_names(name: str) -> list[tuple[str, ...]]:
    """The ways the hosts say an athlete's name, as normalized word sequences."""
    plain = re.sub(r'\(.*?\)', ' ', name)
    plain = ''.join(ch for ch in plain if unicodedata.category(ch)[0] in 'LNZP').strip()
    variants = list(SPOKEN_NAMES.get(name, ()))

    if not variants:
        variants = [plain] + plain.split()[:1] + re.findall(r'\((.*?)\)', name)

    found = []
    for variant in variants:
        words = tuple(tokens(variant))

        if words and words not in found:
            found.append(words)

    return found


def names_in(token_list: list[str], variants: list[tuple[str, ...]]) -> bool:
    """Whether a name appears in `token_list` (from `name_tokens`)."""
    for variant in variants:
        size = len(variant)

        if any(tuple(token_list[i:i + size]) == variant for i in range(len(token_list))):
            return True

    return False


def misgenders(text: str, athletes: dict) -> bool:
    """Whether a sentence names one athlete only and holds a pronoun that is not theirs."""
    for part in sentences(text):
        found = name_tokens(part)
        named = [a for a in athletes.values() if names_in(found, a['variants'])]

        if len(named) != 1 or named[0].get('pronouns') not in PRONOUN_SETS:
            continue

        wrong = {w for key, words in PRONOUN_SETS.items() if key != named[0]['pronouns']
                 for w in words}
        if wrong & set(tokens(part)):
            return True

    return False


# =============================================================================
# Alignment
# =============================================================================

def align(script: list[str], heard: list[str]) -> list[tuple[int, int, bool] | None]:
    """For each script word, the recognized words it matches: (first, last, exact).

    Equal runs match one to one (exact). In a replaced run (a name spelled another way, a
    number written out) each script word takes its share of the recognized words. A script
    word the recognizer skipped has None.
    """
    matcher = difflib.SequenceMatcher(None, script, heard, autojunk=False)
    placed: list[tuple[int, int, bool] | None] = [None] * len(script)

    for op, i1, i2, j1, j2 in matcher.get_opcodes():
        if op == 'equal':
            for k in range(i2 - i1):
                placed[i1 + k] = (j1 + k, j1 + k, True)

        elif op == 'replace':
            n, m = i2 - i1, j2 - j1

            for k in range(n):
                lo = j1 + (k * m) // n
                hi = max(lo, j1 + ((k + 1) * m) // n - 1)
                placed[i1 + k] = (lo, hi, False)

    return placed


def line_spans(text: str, placed: list, owner: list[int], words: list[Word],
               variants: list[tuple[str, ...]]) -> list[Span]:
    """Every run of whole sentences of one line that names the athlete and can be trusted.

    `placed` is the alignment of this line's words (from `align`), `owner` maps recognized
    tokens to `words`.
    """
    parts = sentences(text)
    part_tokens = [tokens(part) for part in parts]
    part_names = [names_in(name_tokens(part), variants) for part in parts]
    offsets = [0]

    for part in part_tokens:
        offsets.append(offsets[-1] + len(part))

    spans = []

    for a in range(len(parts)):
        for b in range(a, len(parts)):
            if not any(part_names[a:b + 1]):
                continue

            lo, hi = offsets[a], offsets[b + 1]
            span = place(' '.join(parts[a:b + 1]), placed[lo:hi], owner, words,
                         b == len(parts) - 1)

            if span:
                spans.append(span)

    return spans


def place(text: str, placed: list, owner: list[int], words: list[Word],
          ends_line: bool = False) -> Span | None:
    """A span's times, or None when its ends are not found or the match is poor."""
    if not placed or placed[0] is None or placed[-1] is None:
        return None

    exact = sum(1 for p in placed if p and p[2])
    if exact < MIN_EXACT_SHARE * len(placed):
        return None

    first_word = owner[placed[0][0]]
    last_word = owner[placed[-1][1]]

    if last_word < first_word:
        return None

    start, end = words[first_word].start, words[last_word].end
    pace = radio.spoken_words(text) / max(end - start, 1e-6)

    if not MIN_WORDS_PER_SECOND <= pace <= MAX_WORDS_PER_SECOND:
        return None

    return Span(text, start, end, first_word, last_word, ends_line)


# =============================================================================
# Selection
# =============================================================================

def is_joke(span: Span, speaker: str, next_cue: str | None) -> bool:
    """A Kev line the laugh track answers, with its punchline (the line's end)."""
    return speaker == 'Kev' and next_cue in JOKE_CUES and span.ends_line


def is_boring(span: Span, joke: bool) -> bool:
    """Whether the span talks score bookkeeping (points changing hands, ranks, streaks, the
    verdict's arithmetic), or is one the organizer turned down."""
    if any(text in span.text for text in TURNED_DOWN):
        return True

    for part in sentences(span.text):
        words = tokens(part)
        soft = [w for i, w in enumerate(words) if not (w == 'points' and i and
                                                        words[i - 1] == 'work')]

        if has_phrase(words, HARD_BORING):
            return True
        if not joke and has_phrase(soft, SOFT_BORING):
            return True

    return False


def score(span: Span, speaker: str, variants: list[tuple[str, ...]], winner: bool,
          next_cue: str | None) -> float:
    """How good a moment this is for the athlete's story: higher is better, below MIN_SCORE
    not worth a clip."""
    value = 0.0

    if is_joke(span, speaker, next_cue):
        value += JOKE_SCORE
    elif speaker == 'Kev':
        value += KEV_SCORE

    if speaker == 'Bruno':
        value += 0.5 * min(3, span.text.count('!'))

        if next_cue in BIG_CUES and span.ends_line:
            value += 1.0

    for part in sentences(span.text):
        words, named = tokens(part), name_tokens(part)
        quoted = has_phrase(words, QUOTE_WORDS) or '"' in part or '\u201c' in part

        if quoted:
            value += QUOTE_SCORE
        if not names_in(named, variants):
            continue
        shouted = '!' in part and has_phrase(words, SHOUTED_PHRASES)

        if speaker == 'Bruno' and (has_phrase(words, LEAD_PHRASES) or shouted):
            value += LEAD_SCORE
        if speaker == 'Bruno' and winner and has_phrase(words, ('wins',)):
            value += WIN_SCORE
        if names_in(named[:3], variants):
            value += 0.5

    if speaker == 'Bruno' and has_phrase(tokens(span.text), BIG_PHRASES):
        value += BIG_SCORE

    seconds = span.end - span.start + PAD_BEFORE + PAD_AFTER
    if seconds < 3.0 or seconds > 6.5:
        value -= 0.5

    return value


def pick(candidates: list[dict], accept=lambda candidate: True,
         limit: int = CLIPS_PER_ATHLETE) -> list[dict]:
    """The best `limit` candidates that `accept` takes (it cuts and checks one), from
    different episodes first, without repeated text.

    A candidate is a dict with at least 'score', 'episode_id' and 'text'.
    """
    ranked = sorted(candidates, key=lambda c: (-c['score'], c['episode_id'], c['text']))
    chosen, episodes, texts, refused = [], set(), set(), set()

    for fresh_only in (True, False):
        for index, candidate in enumerate(ranked):
            if len(chosen) >= limit:
                break

            key = ' '.join(tokens(candidate['text']))
            if index in refused or key in texts:
                continue
            if fresh_only and candidate['episode_id'] in episodes:
                continue

            if not accept(candidate):
                refused.add(index)
                continue

            chosen.append(candidate)
            episodes.add(candidate['episode_id'])
            texts.add(key)

    return chosen


def snap_start(envelope: list[float], t: float, floor: float,
               ) -> tuple[float | None, float | None]:
    """Around a first word recognized at `t`: where the voice before it falls silent and where
    this word's voice rises, in seconds, or (None, None) when there is no clear quiet moment
    (talk over a crowd). The quiet is looked for from EDGE_BEFORE before `t`, not before
    `floor` (the previous word's start)."""
    lo = max(int((t - EDGE_BEFORE) / FRAME), int(floor / FRAME) + 1, 0)
    hi = min(int((t + 0.05) / FRAME) + 1, len(envelope))

    if hi <= lo:
        return None, None

    quiet = min(range(lo, hi), key=envelope.__getitem__)
    loud = envelope[quiet] + VOICE_RISE_DB
    onset = next((i for i in range(quiet, min(int((t + 0.3) / FRAME), len(envelope)))
                  if envelope[i] > loud), None)

    if onset is None:
        return None, None

    fall = next((i for i in range(quiet, lo - 1, -1) if envelope[i] > loud), lo - 1)
    return (fall + 1) * FRAME, onset * FRAME


def snap_end(envelope: list[float], t: float, ceiling: float,
             ) -> tuple[float | None, float | None]:
    """Around a last word recognized to end at `t`: where this word's voice falls silent and
    where the next voice rises (None when nothing rises), in seconds, or (None, None) when
    there is no clear quiet moment. The quiet is looked for up to EDGE_AFTER after `t`, not
    past `ceiling` (the next word's end)."""
    lo = max(int((t - 0.1) / FRAME), 0)
    hi = min(int((t + EDGE_AFTER) / FRAME), int(ceiling / FRAME) - 1, len(envelope))

    if hi <= lo:
        return None, None

    quiet = min(range(lo, hi), key=envelope.__getitem__)
    loud = envelope[quiet] + VOICE_RISE_DB
    offset = next((i for i in range(quiet, max(int((t - 0.3) / FRAME), 0) - 1, -1)
                   if envelope[i] > loud), None)

    if offset is None:
        return None, None

    rise = next((i for i in range(quiet, hi) if envelope[i] > loud), None)
    return (offset + 1) * FRAME, (rise * FRAME if rise is not None else None)


def cut_window(span: Span, words: list[Word], audio_end: float | None = None,
               envelope: list[float] | None = None) -> tuple[float, float]:
    """Start and end of the cut: the span with its padding, kept off the neighbouring words.

    The clip's voice runs from the earlier of the recognized start and the rise found in the
    level envelope (see snap_start) to the later of the recognized end and the fall found
    (snap_end): the recognizer is sometimes half a second late. The padding stops a frame
    short of the neighbouring voice; where the envelope shows no clear quiet moment, short of
    the neighbouring recognized word. A span too short for MIN_SECONDS runs on into what
    follows it (a sting) when there is room before the next word.
    """
    previous = words[span.first_word - 1] if span.first_word > 0 else None
    following = words[span.last_word + 1] if span.last_word + 1 < len(words) else None
    fall = onset = offset = rise = None

    if envelope:
        fall, onset = snap_start(envelope, span.start, previous.start if previous else 0.0)
        ceiling = following.end if following else len(envelope) * FRAME
        offset, rise = snap_end(envelope, span.end, ceiling)

    if onset is not None:
        start = max(min(onset, span.start) - PAD_BEFORE, fall + FRAME)
    else:
        start = max(span.start - PAD_BEFORE, min(previous.end if previous else 0.0, span.start))

    end = max(offset, span.end) + PAD_AFTER if offset is not None else span.end + PAD_AFTER

    if rise is not None:
        end = min(end, max(rise - FRAME, span.end))
    elif following is not None and offset is None:
        slack = LINE_END_SLACK if span.ends_line else 0.0
        end = min(end, max(following.start + slack, span.end))

    if end - start < MIN_SECONDS:
        guard = STING_GUARD if envelope else 0.05
        room = following.start - guard if following is not None else audio_end
        if room is not None and room > end:
            end = min(start + MIN_SECONDS, room)

    return round(max(start, 0.0), 3), round(end, 3)


def episode_candidates(episode: dict, words: list[Word], athletes: dict,
                       envelope: list[float] | None = None) -> dict:
    """For each athlete named in an episode, one candidate per line (its best span).
    `envelope` is the episode's level envelope (see `level_envelope`), if there is one."""
    heard, owner = word_tokens(words)
    lines = episode['transcript']
    host = [i for i, line in enumerate(lines) if 'speaker' in line]
    line_tokens = [tokens(lines[i]['text']) for i in host]
    placed = align([t for part in line_tokens for t in part], heard)
    audio_end = words[-1].end + 1.0 if words else None
    found: dict[str, list[dict]] = {}
    offset = 0

    for index, part in zip(host, line_tokens):
        line = lines[index]
        line_placed = placed[offset:offset + len(part)]
        offset += len(part)
        following = lines[index + 1] if index + 1 < len(lines) else {}
        next_cue = following.get('cue')
        named = name_tokens(line['text'])

        for public_id, athlete in athletes.items():
            variants = athlete['variants']

            if not names_in(named, variants):
                continue

            winner = episode.get('winner_id') == public_id
            usable = []

            for span in line_spans(line['text'], line_placed, owner, words, variants):
                joke = is_joke(span, line['speaker'], next_cue)

                if is_boring(span, joke) or misgenders(span.text, athletes):
                    continue

                value = score(span, line['speaker'], variants, winner, next_cue)
                windows = [cut_window(span, words, audio_end, envelope),
                           cut_window(span, words, audio_end)]
                first = windows[0]
                windows += [(round(max(first[0] - 0.1, 0.0), 3), round(first[1] + 0.12, 3)),
                            (round(first[0] + 0.06, 3), round(first[1] - 0.06, 3))]
                windows = [w for i, w in enumerate(windows) if w not in windows[:i]
                           and MIN_SECONDS <= w[1] - w[0] <= MAX_SECONDS]

                if value >= MIN_SCORE and windows:
                    usable.append((value, span, windows))

            if not usable:
                continue

            value, span, windows = max(usable, key=lambda u: u[0])
            found.setdefault(public_id, []).append({
                'score': value, 'episode_id': episode['id'], 'title': episode['title'],
                'speaker': line['speaker'], 'text': span.text, 'windows': windows,
            })

    return found


# =============================================================================
# Fetch and transcribe
# =============================================================================

def load_athletes(episodes: list[dict]) -> dict:
    """Every athlete by public_id, from pronouns.json and the episodes' sides."""
    known = json.loads(radio.PRONOUNS_FILE.read_text(encoding='utf-8'))['athletes']
    athletes = {pid: {'name': a['name'], 'pronouns': a.get('pronouns')}
                for pid, a in known.items()}

    for episode in episodes:
        for side in episode.get('sides') or []:
            athletes.setdefault(side['public_id'], {'name': side['name'], 'pronouns': None})

    for athlete in athletes.values():
        athlete['variants'] = spoken_names(athlete['name'])

    return athletes


def download(episode: dict, cache: Path) -> Path:
    path = cache / 'audio' / f"{episode['id']}.mp3"

    if path.is_file() and path.stat().st_size > 0:
        return path

    path.parent.mkdir(parents=True, exist_ok=True)
    response = common.http_request('GET', radio.audio_url(episode['audio_path']))

    if response.status_code >= 300:
        raise ClipError(f"Download of {episode['audio_path']} failed: {response.status_code}")

    partial = path.with_suffix('.part')
    partial.write_bytes(response.content)
    partial.replace(path)
    log.info('downloaded %s (%d kB)', episode['title'], len(response.content) // 1024)
    return path


class Transcriber:
    """faster-whisper, loaded on first use (it is imported only here)."""

    def __init__(self, model_name: str, prompt: str) -> None:
        self.model_name = model_name
        self.prompt = prompt
        self._model = None

    def words(self, audio: Path, vad: bool) -> list[Word]:
        if self._model is None:
            try:
                from faster_whisper import WhisperModel
            except ImportError as exc:
                raise ClipError('faster-whisper is missing: pip install faster-whisper') from exc

            log.info('loading %s', self.model_name)
            self._model = WhisperModel(self.model_name, device=WHISPER_DEVICE,
                                       compute_type=WHISPER_COMPUTE)

        segments, _ = self._model.transcribe(str(audio), language='en', word_timestamps=True,
                                             initial_prompt=self.prompt, vad_filter=vad,
                                             condition_on_previous_text=False)
        return [Word(w.word.strip(), round(w.start, 3), round(w.end, 3))
                for segment in segments for w in (segment.words or [])]


def missing_share(episode: dict, words: list[Word]) -> float:
    """The share of the transcript's host words the recognizer did not hear."""
    script = [t for line in episode['transcript'] if 'speaker' in line
              for t in tokens(line['text'])]
    placed = align(script, word_tokens(words)[0])
    return sum(1 for p in placed if p is None) / max(len(script), 1)


def cached_words(episode: dict, audio: Path, cache: Path, transcriber: Transcriber,
                 ) -> tuple[list[Word], bool]:
    """The episode's recognized words, from the cache or transcribed now (then True)."""
    path = cache / 'words' / f"{episode['id']}.json"

    if path.is_file():
        stored = json.loads(path.read_text(encoding='utf-8'))

        if (stored.get('model'), stored.get('version')) == (transcriber.model_name,
                                                            TRANSCRIBE_VERSION):
            return [Word(*w) for w in stored['words']], False

    log.info('transcribing %s', episode['title'])
    words = transcriber.words(audio, vad=True)
    missing = missing_share(episode, words)

    if missing > MAX_MISSING_SHARE:
        log.info('%.0f%% of the words missing, listening again without voice detection',
                 100 * missing)
        again = transcriber.words(audio, vad=False)
        missing_again = missing_share(episode, again)

        if missing_again < missing:
            words, missing = again, missing_again

    if not words:
        raise ClipError(f"No words recognized in {episode['title']!r}.")

    path.parent.mkdir(parents=True, exist_ok=True)
    stored = {'model': transcriber.model_name, 'version': TRANSCRIBE_VERSION,
              'episode_id': episode['id'], 'missing': round(missing, 4),
              'words': [list(w) for w in words]}
    path.write_text(json.dumps(stored, ensure_ascii=False), encoding='utf-8')
    return words, True


# =============================================================================
# Cut
# =============================================================================

def level_envelope(source: Path) -> list[float]:
    """The episode's level in dB (full scale), one value per FRAME seconds. numpy comes with
    faster-whisper, so it is imported here."""
    try:
        import numpy
    except ImportError as exc:
        raise ClipError('numpy is missing: pip install faster-whisper (it brings numpy)') from exc

    command = [radio.ffmpeg_exe(), '-hide_banner', '-loglevel', 'error', '-i', str(source),
               '-ac', '1', '-ar', '16000', '-f', 's16le', '-']
    result = subprocess.run(command, capture_output=True)

    if result.returncode != 0 or not result.stdout:
        raise ClipError(f'Cannot decode {source.name}.')

    samples = numpy.frombuffer(result.stdout, dtype='<i2').astype(numpy.float64) / 32768.0
    size = int(16000 * FRAME)
    frames = samples[:len(samples) // size * size].reshape(-1, size)
    rms = numpy.sqrt((frames ** 2).mean(axis=1))
    return (20 * numpy.log10(rms + 1e-6)).round(2).tolist()


def _squash(text: str) -> tuple[str, list[str]]:
    """A text for comparing with what was heard: its words with small numbers as digits and
    no ordinal endings, run together, and the words themselves."""
    words = [NUMBER_WORDS.get(w, w) for w in tokens(text)]
    words = [re.sub(r'^(\d+)(st|nd|rd|th)$', r'\1', w) for w in words]
    return ''.join(words), words


def _alike(a: str, b: str) -> bool:
    return difflib.SequenceMatcher(None, a, b, autojunk=False).ratio() >= 0.5


def heard_matches(text: str, heard: str) -> str | None:
    """Why the words heard in a clip are not the clip's text, or None when they are: the same
    first and last words, nothing before or after them, and close enough in between."""
    a, a_words = _squash(text)
    b, b_words = _squash(heard)

    if not b:
        return 'nothing heard'

    matcher = difflib.SequenceMatcher(None, a, b, autojunk=False)
    if matcher.ratio() < MIN_HEARD_SHARE:
        return 'other words heard'

    blocks = [m for m in matcher.get_matching_blocks() if m.size >= 3]
    if not blocks:
        return 'other words heard'

    first, last = blocks[0], blocks[-1]
    head = max(first.a, first.b) <= EDGE_SLACK_CHARS
    tail = max(len(a) - last.a - last.size, len(b) - last.b - last.size) <= EDGE_SLACK_CHARS

    if not head and not _alike(a_words[0], b_words[0]):
        return f'starts with {b_words[0]!r}, not {a_words[0]!r}'
    if not tail and not _alike(a_words[-1], b_words[-1]):
        return f'ends with {b_words[-1]!r}, not {a_words[-1]!r}'

    return None


def edge_silence(envelope: list[float]) -> tuple[float, float]:
    """Seconds of near silence (SILENCE_DB below the peak) at the start and end of a clip."""
    if not envelope:
        return 0.0, 0.0

    floor = max(envelope) - SILENCE_DB
    lead = next((i for i, v in enumerate(envelope) if v > floor), len(envelope))
    tail = next((i for i, v in enumerate(reversed(envelope)) if v > floor), len(envelope))
    return lead * FRAME, tail * FRAME


def check_clip(path: Path, text: str, transcriber: 'Transcriber') -> dict:
    """Transcribe a cut back and check it: {'ok', 'heard', 'reason'}."""
    heard = ' '.join(w.text for w in transcriber.words(path, vad=False))
    reason = heard_matches(text, heard)

    if reason is None:
        lead, tail = edge_silence(level_envelope(path))

        if lead > MAX_LEAD_SILENCE:
            reason = f'{lead:.2f} s of silence at the start'
        elif tail > MAX_TAIL_SILENCE:
            reason = f'{tail:.2f} s of silence at the end'

    return {'ok': reason is None, 'heard': heard, 'reason': reason}


def loudness(source: Path, start: float, seconds: float, fades: str) -> dict:
    """First loudnorm pass: the clip's measured loudness."""
    command = [radio.ffmpeg_exe(), '-hide_banner', '-nostats', '-ss', f'{start:.3f}',
               '-t', f'{seconds:.3f}', '-i', str(source),
               '-af', f'{fades},loudnorm={LOUDNESS}:print_format=json', '-f', 'null', '-']
    result = subprocess.run(command, capture_output=True, text=True)
    match = re.search(r'\{[^{}]*"input_i"[^{}]*\}', result.stderr)

    if result.returncode != 0 or not match:
        raise ClipError(f'Loudness measure failed for {source.name} at {start:.2f} s.')

    return json.loads(match.group(0))


def cut(source: Path, start: float, end: float, out_path: Path) -> None:
    seconds = end - start
    fades = (f'afade=t=in:st=0:d={FADE_IN},'
             f'afade=t=out:st={max(seconds - FADE_OUT, 0):.3f}:d={FADE_OUT}')
    m = loudness(source, start, seconds, fades)
    norm = (f"loudnorm={LOUDNESS}:measured_I={m['input_i']}:measured_TP={m['input_tp']}:"
            f"measured_LRA={m['input_lra']}:measured_thresh={m['input_thresh']}:"
            f"offset={m['target_offset']}:linear=true")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    partial = out_path.with_name(out_path.stem + '.part.mp3')
    command = [radio.ffmpeg_exe(), '-hide_banner', '-loglevel', 'error', '-y',
               '-ss', f'{start:.3f}', '-t', f'{seconds:.3f}', '-i', str(source),
               '-af', f'{fades},{norm}', '-ac', '1', '-ar', str(SAMPLE_RATE),
               '-b:a', BITRATE, '-map_metadata', '-1', str(partial)]
    result = subprocess.run(command, capture_output=True, text=True)

    if result.returncode != 0:
        raise ClipError(f'ffmpeg failed for {out_path.name}: {result.stderr.strip()[-300:]}')

    partial.replace(out_path)


# =============================================================================
# Run
# =============================================================================

def make_clips(out_dir: Path, cache: Path, model_name: str) -> dict:
    """Fetch, transcribe, pick and cut. Returns the run's summary."""
    episodes = radio.database().rpc('radio_list', {}).get('episodes') or []
    episodes = [e for e in episodes if e.get('audio_path') and e.get('transcript')]
    athletes = load_athletes(episodes)
    prompt = WHISPER_PROMPT + ', '.join(sorted({a['name'] for a in athletes.values()})) + '.'
    transcriber = Transcriber(model_name, normalize_prompt(prompt))

    candidates: dict[str, list[dict]] = {}
    sources, transcribed, failed, gaps = {}, 0, [], {}

    for episode in sorted(episodes, key=lambda e: (e['day'], e['id'])):
        try:
            audio = download(episode, cache)
            words, fresh = cached_words(episode, audio, cache, transcriber)
        except (ClipError, OSError, common.requests.RequestException) as exc:
            log.error('%s: %s', episode.get('title'), exc)
            failed.append({'episode_id': episode['id'], 'error': str(exc)})
            continue

        transcribed += fresh
        sources[episode['id']] = audio
        missing = missing_share(episode, words)

        if missing > MAX_MISSING_SHARE:
            gaps[episode['title']] = round(missing, 3)

        envelope = level_envelope(audio)

        for public_id, found in episode_candidates(episode, words, athletes, envelope).items():
            candidates.setdefault(public_id, []).extend(found)

    # ---- cut, check and keep the best clips ----
    checks_file = cache / 'checks.json'
    checks = json.loads(checks_file.read_text(encoding='utf-8')) if checks_file.is_file() else {}
    trials = cache / 'trials'
    listing, cut_count, refused = {}, 0, []

    def accept(candidate: dict) -> bool:
        """Cut the candidate's windows in turn; keep the first whose check passes."""
        nonlocal cut_count

        for start, end in candidate['windows']:
            key = f"{candidate['episode_id']}:{start:.3f}:{end:.3f}:v{CUT_VERSION}"
            trial = trials / (hashlib.sha1(key.encode()).hexdigest()[:16] + '.mp3')

            if not trial.is_file():
                cut(sources[candidate['episode_id']], start, end, trial)
                cut_count += 1
                checks.pop(key, None)

            if key not in checks or checks[key].get('text') != candidate['text']:
                checks[key] = {'text': candidate['text'],
                               **check_clip(trial, candidate['text'], transcriber)}

            if checks[key]['ok']:
                candidate['trial'], candidate['heard'] = trial, checks[key]['heard']
                return True

            log.info('cut refused (%s): %r heard as %r', checks[key]['reason'],
                     candidate['text'][:50], checks[key]['heard'][:50])

        refused.append({'text': candidate['text'], 'episode_id': candidate['episode_id']})
        return False

    for public_id in sorted(candidates):
        for n, clip in enumerate(pick(candidates[public_id], accept), start=1):
            name = f'clips/{public_id}-{n}.mp3'
            out_path = out_dir / name
            out_path.parent.mkdir(parents=True, exist_ok=True)

            if not out_path.is_file() or out_path.read_bytes() != clip['trial'].read_bytes():
                shutil.copyfile(clip['trial'], out_path)

            listing.setdefault(public_id, []).append({
                'file': name, 'episode_id': clip['episode_id'], 'title': clip['title'],
                'speaker': clip['speaker'], 'text': clip['text'],
                'seconds': round(radio.audio_seconds(out_path), 2),
            })

    checks_file.parent.mkdir(parents=True, exist_ok=True)
    checks_file.write_text(json.dumps(checks, ensure_ascii=False, indent=1), encoding='utf-8')
    new_cuts = {item['file'] for items in listing.values() for item in items}

    # ---- remove clips no longer listed, then write the list ----
    removed = 0
    for path in sorted((out_dir / 'clips').glob('*.mp3')):
        if f'clips/{path.name}' not in new_cuts:
            path.unlink()
            removed += 1

    made = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat()
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / 'clips.json').write_text(
        json.dumps({'made': made, 'athletes': listing}, ensure_ascii=False, indent=1) + '\n',
        encoding='utf-8')

    return {
        'episodes': len(episodes), 'transcribed': transcribed, 'failed': failed,
        'words_missing': gaps,
        'athletes': len(listing), 'clips': sum(len(v) for v in listing.values()),
        'cut': cut_count, 'refused': len(refused), 'removed': removed,
        'out': str(out_dir / 'clips.json'),
    }


def normalize_prompt(prompt: str) -> str:
    """The recognizer's prompt without emoji."""
    return ''.join(ch for ch in prompt if unicodedata.category(ch)[0] in 'LNZP').strip()


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog='python3 -m jobs.wrapped.clips')
    parser.add_argument('--out', required=True, help='Wrapped assets folder, for example '
                        'docs/assets/wrapped')
    parser.add_argument('--cache', default=str(DEFAULT_CACHE), help='downloads and '
                        'transcriptions, kept between runs (default: out/wrapped-cache)')
    parser.add_argument('--model', default=WHISPER_MODEL, help='faster-whisper model name')
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    common.setup_logging()

    try:
        result = make_clips(Path(args.out), Path(args.cache), args.model)
    except common.ConfigError as exc:
        log.error('clips: %s', exc)
        return common.EXIT_CONFIG
    except (common.DatabaseError, ClipError, OSError, KeyError, ValueError) as exc:
        log.error('clips: %s', exc)
        return common.EXIT_FAILED

    print(json.dumps(result, ensure_ascii=False))
    return common.EXIT_OK if not result['failed'] else common.EXIT_FAILED


if __name__ == '__main__':
    sys.exit(main())
