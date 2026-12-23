"""Advent of Reps Radio: a short sports-radio episode for every finished duel.

Workflow (one scheduled run, see jobs/radio/README.md):

1. `pending` asks the database (radio_pending, mailer key) which duels are over and have
   no episode, and writes one data packet per duel: DIR/<duel_id>.packet.json.
2. The scheduled task's own Claude session reads a packet and jobs/radio/STYLE.md and
   writes the script: DIR/<duel_id>.script.json.
3. `check` confirms that every number, time and name in the script comes from the packet,
   and that the script has the right shape and length.
4. `produce` voices each line with ElevenLabs, mixes the lines over the jingle and the
   effects with ffmpeg, uploads the MP3 to the radio bucket and publishes the episode
   (radio_publish). `fail` records a failed try (radio_fail): three and it is given up.

Inputs: the mailer key (AOR_MAILER_KEY) for the database, the ElevenLabs key
(ELEVENLABS_API_KEY) for the voices. Both are read from the environment, or from the
project's .env file, and never logged. Packet times are on each athlete's own clock.

The packet is enriched here with the play by play: every logged change (and, for a day that
began before every log was kept, the athletes' own account from jobs/radio/timelines/), in
order, with each side's work points and percent of their duel target after it, and who leads.
"""

from __future__ import annotations

import datetime
import hashlib
import json
import logging
import os
import re
import shutil
import subprocess
import sys
import time
import uuid
from decimal import ROUND_HALF_UP, Decimal
from pathlib import Path
from typing import Any, NamedTuple
from zoneinfo import ZoneInfo

from jobs import common

# =============================================================================
# Constants
# =============================================================================

RADIO_DIR = Path(__file__).resolve().parent
SFX_DIR = RADIO_DIR / 'sfx'
TIMELINES_DIR = RADIO_DIR / 'timelines'
PRONOUNS_FILE = RADIO_DIR / 'pronouns.json'
ENV_FILE = RADIO_DIR.parent.parent / '.env'

# Voices (ElevenLabs). Bruno: play by play, Italian-accented English ("Antonio - Lively,
# Engaging and Energetic", voice library). Kev: color commentator, American ("Roger").
VOICES = {
    'Bruno': 'iLVmqjzCGGvqtMCk6vVQ',
    'Kev': 'CwhRBWXzGAHq8TQ4Fs17',
}
TTS_MODEL = 'eleven_v3'                    # expressive, understands audio tags like [excited]
TTS_STABILITY = 0.5                        # v3: 0.0 creative, 0.5 natural, 1.0 robust
TTS_FORMAT = 'mp3_44100_128'
ELEVENLABS_URL = 'https://api.elevenlabs.io/v1'
TTS_ATTEMPTS = 3
TTS_RETRY_SECONDS = 4.0                    # doubled before each further attempt

# Audio tags the hosts may use. They are voiced, never shown in the transcript.
AUDIO_TAGS = (
    'excited', 'shouting', 'laughs', 'laughing', 'chuckles', 'sighs', 'whispers',
    'sarcastic', 'dramatic', 'gasps', 'breathless', 'deadpan', 'cheering', 'pause',
    'clears throat', 'serious', 'happy', 'curious', 'impressed', 'amazed',
)

# Sound effects, made once with ElevenLabs sound generation (`python3 -m jobs.radio sfx`)
# and kept in sfx/ as <name>.mp3, <name>-2.mp3, ... An episode takes the variants in turn.


class Cue(NamedTuple):
    kind: str          # 'sting': plays on its own, the next line comes in over its tail;
                       # 'under': plays under the talk, which never waits for it
    volume: float      # gain in the mix, before the ducking under the voices
    lead_in: float     # under: starts this many seconds before the line before has ended;
                       # sting: the next line starts this many seconds before it ends
    most: int          # times allowed in one episode
    variants: int
    seconds: float     # length asked of the sound generation
    prompt: str


CUES = {
    'jingle': Cue('sting', 0.9, 1.0, 1, 1, 5.0,
                  'Upbeat sports radio station ident jingle, punchy brass stabs and drum fill, '
                  'energetic, ends with a bright final hit, no vocals'),
    'applause': Cue('under', 0.9, 0.8, 2, 2, 5.0,
                    'Live studio audience applauding warmly as a radio show begins, steady '
                    'clapping with a few whistles and whoops, fades out'),
    'cheer': Cue('under', 0.8, 0.5, 4, 2, 3.5,
                 'Live studio audience whooping, cheering and clapping enthusiastically, '
                 'short burst that fades out'),
    'crowd': Cue('under', 0.8, 0.6, 4, 2, 3.0,
                 'Stadium crowd erupting in a loud cheer and roar after a goal, short burst '
                 'that fades out'),
    'laugh': Cue('under', 1.1, 0.2, 3, 3, 2.5,
                 'Live studio audience laughing out loud at a joke, warm and genuine, '
                 'fades out quickly'),
    'ooh': Cue('under', 0.95, 0.1, 2, 2, 2.0,
               'Live studio audience going ooooh together in playful surprise, reacting to a '
               'friendly burn'),
    'rimshot': Cue('under', 0.85, 0.0, 1, 1, 1.5,
                   'Comedy drum rimshot, ba dum tss, snare hits and a cymbal'),
    'drumroll': Cue('under', 0.35, 1.9, 1, 1, 3.5,
                    'Snare drum roll building in tension, ending with one cymbal crash'),
    'airhorn': Cue('under', 0.25, 0.1, 1, 1, 2.5,
                   'Single loud stadium air horn blast, two long honks'),
}
SFX_LOUDNESS = '-13'                       # new effects are levelled to the crowd roar's (LUFS)
SFX_PROMPT_INFLUENCE = 0.6
SFX_TRIM = ('silenceremove=start_periods=1:start_threshold=-45dB,areverse,'
            'silenceremove=start_periods=1:start_threshold=-45dB,areverse')

# Mix timing, in seconds.
GAP_AFTER_LINE = 0.25
CUE_STAGGER = 0.5                          # a cue right after another starts this much later
END_PAD = 0.6

# The effects duck under the voices: compressed by the voice track (sidechain), so they swell
# in the gaps and sit well below the talk.
DUCKING = 'sidechaincompress=threshold=0.05:ratio=3:attack=20:release=300:makeup=1'

LOUDNESS_TARGET = '-16'                    # integrated loudness, LUFS (speech podcasts)
MP3_BITRATE = '96k'                        # mono: about 0.7 MB a minute
MAX_AUDIO_BYTES = 4 * 1024 * 1024          # the radio bucket's limit

# Speech: long pauses inside a line are shortened, and the whole show runs a little faster
# (same pitch), as on real sports radio.
PAUSE_TRIM_DB = '-40dB'
PAUSE_KEEP_SECONDS = 0.35
SPEECH_TEMPO = 1.08

# Script rules (STYLE.md). Words are counted as spoken: '3,330' is 5 words, '123.9' is 6.
MAX_WORDS = 400
MIN_LINES = 6
MAX_LINES = 80
MAX_LINE_CHARS = 600
RECENT_TITLES = 12                         # a new title shares no story word with these
TITLE_WORD_RE = re.compile(r"[a-z][a-z'-]{3,}")    # story words: 4 letters or more
TITLE_COMMON_WORDS = {'with', 'from', 'that', 'this', 'into', 'over', 'than', 'their',
                      'when', 'what', 'just', 'still', 'after', 'before', 'versus'}
OPENING_LINES = 4                          # the applause comes within these
FREE_NUMBERS = {0, 1, 2, 3}                # small counts need no source in the packet
SIGN_OFF = 'amici e amiche'
BANNED_WORDS = ('humanity',)
SPELLED_NUMBERS = (
    'four', 'five', 'six', 'seven', 'eight', 'nine', 'ten', 'eleven', 'twelve', 'thirteen',
    'fourteen', 'fifteen', 'sixteen', 'seventeen', 'eighteen', 'nineteen', 'twenty',
    'thirty', 'forty', 'fifty', 'sixty', 'seventy', 'eighty', 'ninety', 'hundred',
    'thousand',
)

# Scoring, as in the database (aor_activity_score): round(100 * (amount / benchmark)^0.75),
# the amount eased up for big days (aor_eased_amount): (from, full, weight) per activity.
BENCHMARKS = {'miles': 1.0, 'pushups': 75.0, 'situps': 200.0}
EASING = {'pushups': (200.0, 300.0, 1.5), 'situps': (1200.0, 1600.0, 1.25)}
ACTIVITIES = ('miles', 'pushups', 'situps')

EXIT_SCRIPT_REJECTED = 3

log = logging.getLogger('aor.radio')


class RadioError(RuntimeError):
    """A step of the radio pipeline failed (voices, mix, upload or publish)."""


# =============================================================================
# Settings
# =============================================================================

def load_env_file(path: Path = ENV_FILE) -> None:
    """Fill missing environment variables from a KEY=value file, if there is one."""
    if not path.is_file():
        return

    for line in path.read_text(encoding='utf-8').splitlines():
        name, sep, value = line.partition('=')

        if sep and name.strip() and not os.environ.get(name.strip()):
            os.environ[name.strip()] = value.strip()


def database() -> common.Database:
    return common.Database.from_env()


def mailer_key() -> str:
    return common.require_env('AOR_MAILER_KEY')


# =============================================================================
# Packets
# =============================================================================

def eased_amount(amount: float, start: float, full: float, weight: float) -> float:
    """The amount a score is worked out from: above `start` each extra unit weighs more, its
    weight easing (smoothstep) from 1 at `start` to `weight` at `full`."""
    if amount <= start:
        return amount

    span = full - start
    if amount < full:
        t = (amount - start) / span
        return amount + (weight - 1) * span * (t ** 3 - t ** 4 / 2)

    return amount + (weight - 1) * (span / 2 + amount - full)


def activity_score(activity: str, amount: float) -> int:
    """Score of one activity's total for a day, rounded half away from zero."""
    amount = max(float(amount), 0.0)
    if activity in EASING:
        amount = eased_amount(amount, *EASING[activity])

    value = 100 * (amount / BENCHMARKS[activity]) ** 0.75
    return int(Decimal(repr(value)).quantize(Decimal('1'), rounding=ROUND_HALF_UP))


def day_score(totals: dict) -> int:
    return sum(activity_score(a, totals.get(a, 0)) for a in ACTIVITIES)


def clock_text(moment: datetime.datetime, tz: str) -> str:
    """'7:05 AM' on the given zone's clock."""
    local = moment.astimezone(ZoneInfo(tz))
    return local.strftime('%I:%M %p').lstrip('0')


def parse_instant(text: str) -> datetime.datetime:
    """An ISO time from the database (any number of decimals, as Python 3.9 needs six)."""
    text = text.replace('Z', '+00:00')
    match = re.match(r'(.*T\d{2}:\d{2}:\d{2})(?:\.(\d+))?(.*)$', text)

    if match:
        head, fraction, zone = match.groups()
        text = head + ('.' + (fraction + '000000')[:6] if fraction else '') + zone

    return datetime.datetime.fromisoformat(text)


def reported_events(packet: dict, timeline: dict) -> list[dict]:
    """The athletes' own account of the start of a day, as events on the absolute clock."""
    day = datetime.date.fromisoformat(packet['day'])
    events = []

    for side_key, entries in timeline.get('sides', {}).items():
        side = int(side_key)
        tz = packet['sides'][side]['tz']
        totals = {a: 0.0 for a in ACTIVITIES}

        for entry in entries:
            hour, minute = (int(x) for x in entry['time'].split(':'))
            moment = datetime.datetime(day.year, day.month, day.day, hour, minute,
                                       tzinfo=ZoneInfo(tz))

            for activity in ACTIVITIES:
                amount = float(entry.get(activity, 0) or 0)

                if amount:
                    totals[activity] += amount
                    events.append({
                        'side': side, 'at': moment.isoformat(),
                        'clock': clock_text(moment, tz), 'activity': activity,
                        'amount': amount, 'total': totals[activity], 'source': 'reported',
                    })

    return events


def merge_timeline(packet: dict, timeline: dict | None) -> list[dict]:
    """Logged events, with the athletes' account in place of the logs it already covers."""
    logged = [dict(e, source='logged') for e in packet.get('events') or []]

    if not timeline:
        return logged

    reported = reported_events(packet, timeline)
    covered: dict[tuple[int, str], float] = {}

    for event in reported:
        key = (event['side'], event['activity'])
        covered[key] = max(covered.get(key, 0.0), event['total'])

    kept = [e for e in logged
            if float(e['total']) > covered.get((e['side'], e['activity']), -1.0) + 1e-9]

    first_kept: dict[tuple[int, str], dict] = {}

    for event in sorted(kept, key=lambda e: parse_instant(e['at'])):
        first_kept.setdefault((event['side'], event['activity']), event)

    for key, event in first_kept.items():
        before = float(event['total']) - float(event['amount'])
        reported_total = covered.get(key)

        if reported_total is not None and abs(before - reported_total) > 1e-9:
            log.warning('timeline: side %s %s continues from %s, the account ends at %s',
                        event['side'], event['activity'], before, reported_total)

    return reported + kept


def play_by_play(packet: dict, events: list[dict]) -> list[dict]:
    """Events in order, each with both sides' work points and percent after it, the leader
    after it, and whether the lead changed hands."""
    totals = [{a: 0.0 for a in ACTIVITIES}, {a: 0.0 for a in ACTIVITIES}]
    targets = [packet['sides'][0]['target_points'], packet['sides'][1]['target_points']]
    leader = None
    out = []

    for event in sorted(events, key=lambda e: parse_instant(e['at'])):
        side = event['side']
        totals[side][event['activity']] = float(event['total'])
        work = [day_score(totals[0]), day_score(totals[1])]
        percent = [round(100.0 * work[i] / targets[i], 1) if targets[i] else None
                   for i in (0, 1)]

        if percent[0] is None or percent[1] is None or percent[0] == percent[1]:
            now_leading = None
        else:
            now_leading = 0 if percent[0] > percent[1] else 1

        out.append(dict(
            event, work_points_after=work[side], percent_after=percent[side],
            other_percent=percent[1 - side], leader_after=now_leading,
            lead_change=now_leading is not None and now_leading != leader,
        ))

        if now_leading is not None:
            leader = now_leading

    return out


def enrich(packet: dict) -> dict:
    """The packet as the script writer reads it: the play by play added, and the sides'
    totals checked against it."""
    path = TIMELINES_DIR / f"{packet['duel_id']}.json"
    timeline = common.load_json(str(path), 'timeline') if path.is_file() else None
    timeline_events = play_by_play(packet, merge_timeline(packet, timeline))

    for side in (0, 1):
        final = {a: 0.0 for a in ACTIVITIES}

        for event in timeline_events:
            if event['side'] == side:
                final[event['activity']] = float(event['total'])

        expected = {a: float(packet['sides'][side]['totals'][a]) for a in ACTIVITIES}

        if final != expected and (timeline or packet.get('timeline_complete')):
            log.warning('side %s: the play by play ends at %s, the totals are %s',
                        side, final, expected)

    packet = dict(packet)
    packet['play_by_play'] = timeline_events
    add_pronouns(packet)
    packet['play_by_play_note'] = (
        timeline['about'] if timeline else
        'Every logged change of the day, as it was logged.' if packet.get('timeline_complete')
        else 'Only the changes logged after the tap-by-tap record started; earlier work '
             'shows up in the totals only.')
    return packet


def add_pronouns(packet: dict) -> None:
    """Give each side, and the leader, their 'pronouns' from pronouns.json when it lists
    them. Nobody else gets any: the hosts call them by name."""
    listed = common.load_json(str(PRONOUNS_FILE), 'pronouns')['athletes']
    by_name = {entry['name']: entry['pronouns'] for entry in listed.values()}
    sides = [dict(side) for side in packet.get('sides', [])]

    for side in sides:
        if side.get('public_id') in listed:
            side['pronouns'] = listed[side['public_id']]['pronouns']

    packet['sides'] = sides

    if isinstance(packet.get('leader'), dict) and packet['leader'].get('name') in by_name:
        packet['leader'] = {**packet['leader'], 'pronouns': by_name[packet['leader']['name']]}


def recent_titles(duel_id: str | None) -> list[str]:
    """The titles of the latest published episodes but this duel's own, newest first, so a
    new title can steer clear of their words. Empty if the list cannot be read."""
    try:
        episodes = database().rpc('radio_list', {}).get('episodes') or []
    except (common.DatabaseError, common.ConfigError) as error:
        log.warning('recent titles unavailable: %s', error)
        return []

    episodes = sorted((e for e in episodes if e.get('duel_id') != duel_id),
                      key=lambda e: e.get('published_at') or '', reverse=True)
    return [e['title'] for e in episodes[:RECENT_TITLES]]


def write_packet(packet: dict, out_dir: Path) -> Path:
    out_dir.mkdir(parents=True, exist_ok=True)
    path = out_dir / f"{packet['duel_id']}.packet.json"
    packet = enrich(packet)
    packet['recent_titles'] = recent_titles(packet.get('duel_id'))
    path.write_text(json.dumps(packet, indent=1, ensure_ascii=False), encoding='utf-8')
    return path


# =============================================================================
# Script checks
# =============================================================================

TAG_RE = re.compile(r'\[([a-z ]+)\]')
TIME_RE = re.compile(r'\b(\d{1,2}):(\d{2})\s*([AaPp])\.?\s*[Mm]\.?')
NUMBER_RE = re.compile(r'(?<![\w.])(\d[\d,]*(?:\.\d+)?)')


def spoken_text(text: str) -> str:
    """A line without its audio tags, as it appears in the transcript."""
    return re.sub(r'\s{2,}', ' ', TAG_RE.sub('', text)).strip()


def _integer_words(value: int) -> int:
    """How many words an integer takes when spoken ('3330': three thousand three hundred
    thirty = 5)."""
    if value < 21:
        return 1

    if value < 100:
        return 1 if value % 10 == 0 else 2

    if value < 1000:
        rest = value % 100
        return 2 + (_integer_words(rest) if rest else 0)

    rest = value % 1000
    return _integer_words(value // 1000) + 1 + (_integer_words(rest) if rest else 0)


def spoken_words(text: str) -> int:
    """Words of a line as spoken, numbers and clock times written out."""
    count = 0

    for token in TIME_RE.sub(' clock clock clock ', spoken_text(text)).split():
        match = re.fullmatch(r'\W*(\d[\d,]*)(?:\.(\d+))?\W*', token)

        if not re.search(r'\w', token):
            continue

        if not match:
            count += 1
            continue

        whole, decimals = match.groups()
        count += _integer_words(int(whole.replace(',', '')))
        count += 1 + len(decimals) if decimals else 0

    return count


def _numbers_in(value: Any, found: set) -> None:
    if isinstance(value, bool):
        return

    if isinstance(value, (int, float)):
        found.add(round(float(value), 1))
        found.add(float(round(float(value))))
        found.add(abs(round(float(value), 1)))
    elif isinstance(value, dict):
        for item in value.values():
            _numbers_in(item, found)
    elif isinstance(value, list):
        for item in value:
            _numbers_in(item, found)
    elif isinstance(value, str):
        for match in re.findall(r'\d+(?:\.\d+)?', value):
            found.add(round(float(match), 1))


def allowed_facts(packet: dict) -> tuple[set, set]:
    """(numbers, clock times) the script may state."""
    numbers: set = set()
    _numbers_in(packet, numbers)

    for side in packet.get('sides', []):
        score = side.get('score_now')
        swing = side.get('points_swing') or 0

        if isinstance(score, int):
            numbers.add(float(score - swing))               # the score before the duel

        if isinstance(side.get('streak_now'), int):
            numbers.add(float(side['streak_now'] + 1))      # "tomorrow makes 13"

    # What one athlete logged at one time, added up ("2 miles at 6:11 PM").
    grouped: dict = {}

    for event in packet.get('play_by_play', []):
        key = (event['side'], event['clock'], event['activity'])
        grouped[key] = grouped.get(key, 0.0) + float(event['amount'])

    for amount in grouped.values():
        numbers.add(round(amount, 1))

    clocks = set()

    for event in packet.get('play_by_play', []) + packet.get('events', []):
        clocks.add(event['clock'].upper())

    for side in packet.get('sides', []):
        if side.get('completed_at'):
            clocks.add(side['completed_at'].upper())

    for clock in list(clocks):
        hour, rest = clock.split(':')
        numbers.add(float(hour))
        clocks.add(f'{hour}:{rest}')

    return numbers, clocks


def title_words(title: str, names: set[str]) -> set[str]:
    """The story words of a title: after the colon if it has one, 4 letters or more, not
    an athlete's name and not a common word."""
    story = title.split(':', 1)[-1].lower()
    return {w for w in TITLE_WORD_RE.findall(story)
            if w not in names and w not in TITLE_COMMON_WORDS}


def stale_title_words(packet: dict, title: str) -> set[str]:
    """Story words of the title that a recent episode's title already used."""
    names = {w.lower() for side in packet.get('sides', [])
             for w in re.findall(r'\w+', side['name'])}
    used = set()

    for recent in packet.get('recent_titles') or []:
        used |= title_words(recent, names)

    return title_words(title, names) & used


def check_script(packet: dict, script: dict) -> dict:
    """{'ok', 'words', 'errors': [...]}: the rules of STYLE.md that a program can check."""
    errors = []
    lines = script.get('lines') if isinstance(script, dict) else None

    if not isinstance(script, dict) or not isinstance(script.get('title'), str) \
            or not 1 <= len(script['title'].strip()) <= 120:
        errors.append('The script needs a "title" of 1 to 120 characters.')

    if not isinstance(lines, list) or not MIN_LINES <= len(lines) <= MAX_LINES:
        errors.append(f'The script needs "lines": a list of {MIN_LINES} to {MAX_LINES} items.')
        return {'ok': False, 'words': 0, 'errors': errors}

    spoken = []

    for number, line in enumerate(lines, start=1):
        if not isinstance(line, dict):
            errors.append(f'Line {number} is not an object.')
        elif 'cue' in line:
            if line['cue'] not in CUES or len(line) != 1:
                errors.append(f'Line {number}: a cue is {{"cue": one of {", ".join(CUES)}}}.')
            elif number > 1 and lines[number - 2] == line:
                errors.append(f'Line {number}: the same cue twice in a row.')
        elif line.get('speaker') not in VOICES or not isinstance(line.get('text'), str) \
                or len(line) != 2:
            errors.append(f'Line {number}: a host line is {{"speaker": "Bruno" or "Kev", '
                          f'"text": "..."}}.')
        else:
            text = line['text']
            unknown = [t for t in TAG_RE.findall(text) if t not in AUDIO_TAGS]

            if unknown:
                errors.append(f'Line {number}: unknown audio tags {unknown}.')

            if not spoken_text(text) or len(spoken_text(text)) > MAX_LINE_CHARS:
                errors.append(f'Line {number}: 1 to {MAX_LINE_CHARS} spoken characters.')

            spoken.append((number, line['speaker'], spoken_text(text)))

    if errors:
        return {'ok': False, 'words': 0, 'errors': errors}

    if lines[0] != {'cue': 'jingle'}:
        errors.append('The first line must be {"cue": "jingle"}.')

    if {'cue': 'applause'} not in lines[:OPENING_LINES]:
        errors.append(f'The audience applauds the opening: {{"cue": "applause"}} within the '
                      f'first {OPENING_LINES} lines.')

    if {'cue': 'airhorn'} not in lines:
        errors.append('The finish needs an {"cue": "airhorn"}.')

    for name, cue in CUES.items():
        uses = lines.count({'cue': name})

        if uses > cue.most:
            errors.append(f'{uses} "{name}" cues: at most {cue.most}.')

    for number, line in enumerate(lines[:-1], start=1):
        if line == {'cue': 'drumroll'} and 'speaker' not in lines[number]:
            errors.append(f'Line {number}: a drumroll leads straight into a host line.')

    bruno = [text for _, speaker, text in spoken if speaker == 'Bruno']

    if not bruno or SIGN_OFF not in bruno[0].lower() or SIGN_OFF not in bruno[-1].lower():
        errors.append(f'Bruno opens and closes with "{SIGN_OFF}".')

    if not any(speaker == 'Kev' for _, speaker, _ in spoken):
        errors.append('Kev has no lines.')

    words = sum(spoken_words(text) for _, _, text in spoken)

    if words > MAX_WORDS:
        errors.append(f'{words} spoken words (numbers written out): keep it to {MAX_WORDS} '
                      f'or fewer. Use fewer numbers, and whole percents.')

    numbers, clocks = allowed_facts(packet)
    full_text = '\n'.join(text for _, _, text in spoken)

    for number, _, text in spoken:
        lowered = text.lower()

        for word in BANNED_WORDS:
            if re.search(rf'\b{word}\b', lowered):
                errors.append(f'Line {number}: "{word}" is not used (say "amici e amiche").')

        for word in SPELLED_NUMBERS:
            if re.search(rf'\b{word}\b', lowered):
                errors.append(f'Line {number}: write "{word}" in digits so it can be checked.')

        for hour, minute, half in TIME_RE.findall(text):
            clock = f'{int(hour)}:{minute} {half.upper()}M'

            if clock not in clocks:
                errors.append(f'Line {number}: {clock} is not a time in the packet.')

        for raw in NUMBER_RE.findall(TIME_RE.sub(' ', text)):
            value = float(raw.replace(',', ''))

            if value in FREE_NUMBERS or round(value, 1) in numbers:
                continue

            errors.append(f'Line {number}: {raw} is not a number in the packet.')

    for word in sorted(stale_title_words(packet, script.get('title', ''))):
        errors.append(f'Title: "{word}" was in a recent title; tell this story in fresh '
                      f'words.')

    for side in packet.get('sides', []):
        name_words = [w for w in re.split(r'\s+', side['name']) if len(w) > 1]

        if not any(re.search(rf'\b{re.escape(w)}\b', full_text) for w in name_words):
            errors.append(f'{side["name"]} is never named.')

    return {'ok': not errors, 'words': words, 'errors': errors}


# =============================================================================
# Voices
# =============================================================================

# Out of credits, the key's credit limit reached, a bad key or a missing permission: a
# problem with the account, not with the episode, so it costs the duel none of its tries.
ACCOUNT_STATUSES = (401, 402, 403)


def elevenlabs_key() -> str:
    return common.require_env('ELEVENLABS_API_KEY')


def voice_line(speaker: str, text: str, cache_dir: Path) -> Path:
    """One host line as an MP3 (ElevenLabs), cached by voice, model and text."""
    digest = hashlib.sha256(f'{VOICES[speaker]}|{TTS_MODEL}|{TTS_STABILITY}|{text}'.encode())
    path = cache_dir / f'{digest.hexdigest()[:24]}.mp3'

    if path.is_file() and path.stat().st_size > 0:
        return path

    url = f'{ELEVENLABS_URL}/text-to-speech/{VOICES[speaker]}?output_format={TTS_FORMAT}'
    body = {'text': text, 'model_id': TTS_MODEL,
            'voice_settings': {'stability': TTS_STABILITY}}
    headers = {'xi-api-key': elevenlabs_key(), 'Content-Type': 'application/json'}
    error = ''

    for attempt in range(1, TTS_ATTEMPTS + 1):
        try:
            response = common.http_request('POST', url, headers=headers, json=body,
                                           timeout=120)
        except Exception as exc:                          # network: retried
            error = f'network error ({type(exc).__name__})'
        else:
            if response.status_code == 200 and response.content:
                cache_dir.mkdir(parents=True, exist_ok=True)
                path.write_bytes(response.content)
                return path

            error = f'HTTP {response.status_code}: {response.text[:300]}'

            if response.status_code in ACCOUNT_STATUSES or 'quota_exceeded' in response.text:
                raise common.ConfigError(f'ElevenLabs refused the account ({error}): add '
                                         'credits, raise the key\'s limit or fix the key')

            if response.status_code < 500 and response.status_code != 429:
                break

        if attempt < TTS_ATTEMPTS:
            time.sleep(TTS_RETRY_SECONDS * 2 ** (attempt - 1))

    raise RadioError(f'ElevenLabs failed for a {speaker} line: {error}')


# =============================================================================
# Mix
# =============================================================================

def ffmpeg_exe() -> str:
    """ffmpeg on the PATH, or the one bundled with the imageio-ffmpeg package."""
    found = shutil.which('ffmpeg')

    if found:
        return found

    try:
        import imageio_ffmpeg
    except ImportError as exc:
        raise RadioError('ffmpeg is missing: install it, or pip install imageio-ffmpeg') from exc

    return imageio_ffmpeg.get_ffmpeg_exe()


def audio_seconds(path: Path) -> float:
    """Length of an audio file, read from ffmpeg's report."""
    result = subprocess.run([ffmpeg_exe(), '-hide_banner', '-i', str(path)],
                            capture_output=True, text=True)
    match = re.search(r'Duration: (\d+):(\d+):(\d+(?:\.\d+)?)', result.stderr)

    if not match:
        raise RadioError(f'Cannot read the length of {path.name}.')

    hours, minutes, seconds = match.groups()
    return int(hours) * 3600 + int(minutes) * 60 + float(seconds)


def tighten(path: Path) -> Path:
    """A voice clip with its leading silence removed, pauses longer than PAUSE_KEEP_SECONDS
    cut down to that, and sped up by SPEECH_TEMPO (same pitch). Cached next to the clip."""
    out = path.with_name(f'{path.stem}.tight.wav')

    if out.is_file() and out.stat().st_size > 0:
        return out

    pauses = (f'silenceremove=start_periods=1:start_threshold={PAUSE_TRIM_DB}:'
              f'stop_periods=-1:stop_duration={PAUSE_KEEP_SECONDS}:'
              f'stop_threshold={PAUSE_TRIM_DB}:stop_silence={PAUSE_KEEP_SECONDS}')
    command = [ffmpeg_exe(), '-hide_banner', '-loglevel', 'error', '-y', '-i', str(path),
               '-af', f'{pauses},atempo={SPEECH_TEMPO}', '-ac', '1', '-ar', '44100', str(out)]
    result = subprocess.run(command, capture_output=True, text=True)

    if result.returncode != 0:
        raise RadioError(f'ffmpeg failed on {path.name}: {result.stderr.strip()[-300:]}')

    return out


def sfx_path(name: str, variant: int) -> Path:
    """sfx/<name>.mp3 for the first variant (0), sfx/<name>-2.mp3 for the second, ..."""
    return SFX_DIR / (f'{name}.mp3' if variant == 0 else f'{name}-{variant + 1}.mp3')


def sfx_file(name: str, use: int, seed: str) -> Path:
    """The effect for the use-th cue of this name in an episode: the variants in turn,
    starting from one picked by the seed (the duel id), so episodes do not all sound alike."""
    count = CUES[name].variants
    first = int(hashlib.sha256(f'{seed}|{name}'.encode()).hexdigest(), 16) % count
    return sfx_path(name, (first + use) % count)


def make_sfx(force: bool = False) -> list[dict]:
    """Generate every missing effect file with ElevenLabs sound generation, trimmed
    of leading and trailing silence and levelled to SFX_LOUDNESS. Returns what was made."""
    made = []

    for name, cue in CUES.items():
        for variant in range(cue.variants):
            path = sfx_path(name, variant)

            if path.is_file() and not force:
                continue

            url = f'{ELEVENLABS_URL}/sound-generation?output_format={TTS_FORMAT}'
            body = {'text': cue.prompt, 'duration_seconds': cue.seconds,
                    'prompt_influence': SFX_PROMPT_INFLUENCE}
            headers = {'xi-api-key': elevenlabs_key(), 'Content-Type': 'application/json'}
            response = common.http_request('POST', url, headers=headers, json=body,
                                           timeout=120)

            if response.status_code in ACCOUNT_STATUSES:
                raise common.ConfigError(f'ElevenLabs refused the account '
                                         f'(HTTP {response.status_code}): {response.text[:200]}')

            if response.status_code != 200 or not response.content:
                raise RadioError(f'Sound generation failed for {path.name}: '
                                 f'HTTP {response.status_code}: {response.text[:300]}')

            raw = path.with_suffix('.raw.mp3')
            raw.write_bytes(response.content)
            levels = f'{SFX_TRIM},loudnorm=I={SFX_LOUDNESS}:TP=-1.5:LRA=11'
            command = [ffmpeg_exe(), '-hide_banner', '-loglevel', 'error', '-y', '-i', str(raw),
                       '-af', levels, '-ac', '1', '-ar', '44100', '-c:a', 'libmp3lame',
                       '-b:a', '128k', str(path)]
            result = subprocess.run(command, capture_output=True, text=True)
            raw.unlink()

            if result.returncode != 0:
                raise RadioError(f'ffmpeg failed on {path.name}: {result.stderr.strip()[-300:]}')

            made.append({'file': path.name, 'seconds': round(audio_seconds(path), 2)})

    return made


def place_clips(items: list[tuple[str, Path]]) -> tuple[list[dict], float]:
    """Where every clip goes: ([{'path', 'start', 'volume', 'voice'}], total seconds).
    items are ('voice' or a cue name, path), in script order. The talk runs on without
    waiting for effects; only the jingle plays on its own."""
    placed = []
    cursor = 0.0             # where the next line starts
    line_end = 0.0           # where the last line (or the jingle) ended
    last_cue = None          # start of the cue just before, if the item before was a cue
    end = 0.0

    for kind, path in items:
        length = audio_seconds(path)

        if kind == 'voice':
            start = cursor
            line_end = start + length
            cursor = line_end + GAP_AFTER_LINE
            last_cue = None
            placed.append({'path': path, 'start': start, 'volume': 1.0, 'voice': True})
        else:
            cue = CUES[kind]

            if cue.kind == 'sting':
                start = cursor
                line_end = start + length
                cursor = max(line_end - cue.lead_in, start + 0.5)
                last_cue = None
            else:
                start = max(line_end - cue.lead_in, 0.0)

                if last_cue is not None:
                    start = max(start, last_cue + CUE_STAGGER)

                last_cue = start

            placed.append({'path': path, 'start': start, 'volume': cue.volume, 'voice': False})

        end = max(end, start + length, cursor)

    return placed, end + END_PAD


def mix(items: list[tuple[str, Path]], out_path: Path) -> float:
    """Mix the clips into one mono MP3 at podcast loudness, the effects ducked under the
    voices. Returns its length in seconds."""
    placed, total = place_clips(items)
    inputs = []
    chains = []

    if not placed:
        raise RadioError('Nothing to mix.')

    for index, clip in enumerate(placed):
        inputs += ['-i', str(clip['path'])]
        delay = int(round(clip['start'] * 1000))
        chains.append(f'[{index}:a]aformat=sample_rates=44100:channel_layouts=mono,'
                      f'adelay={delay}:all=1,volume={clip["volume"]}[a{index}]')

    voices = ''.join(f'[a{i}]' for i, clip in enumerate(placed) if clip['voice'])
    effects = ''.join(f'[a{i}]' for i, clip in enumerate(placed) if not clip['voice'])
    count_voices = voices.count('[')
    count_effects = effects.count('[')
    finish = (f'atrim=0:{total:.2f},loudnorm=I={LOUDNESS_TARGET}:TP=-1.5:LRA=11,'
              f'aformat=sample_rates=44100:channel_layouts=mono[out]')

    if count_voices and count_effects:
        # Both padded to the full length: the ducked effects end with the shorter of the two.
        chains.append(f'{voices}amix=inputs={count_voices}:normalize=0:duration=longest,'
                      f'apad=whole_dur={total:.2f},asplit=2[talk][key]')
        chains.append(f'{effects}amix=inputs={count_effects}:normalize=0:duration=longest,'
                      f'apad=whole_dur={total:.2f}[bed]')
        chains.append(f'[bed][key]{DUCKING}[ducked]')
        chains.append(f'[talk][ducked]amix=inputs=2:normalize=0:duration=longest,{finish}')
    else:
        chains.append(f'{voices}{effects}amix=inputs={len(placed)}:normalize=0:'
                      f'duration=longest,{finish}')

    command = [ffmpeg_exe(), '-hide_banner', '-loglevel', 'error', '-y', *inputs,
               '-filter_complex', ';'.join(chains), '-map', '[out]',
               '-c:a', 'libmp3lame', '-b:a', MP3_BITRATE, str(out_path)]
    result = subprocess.run(command, capture_output=True, text=True)

    if result.returncode != 0:
        raise RadioError(f'ffmpeg failed: {result.stderr.strip()[-500:]}')

    return audio_seconds(out_path)


# =============================================================================
# Upload and publish
# =============================================================================

def upload(audio: Path, day: str) -> str:
    """Upload an MP3 to the radio bucket under a random name. Returns its path there."""
    config = common.read_site_config()
    path = f'{day}/{uuid.uuid4()}.mp3'
    url = f"{config['supabaseUrl'].rstrip('/')}/storage/v1/object/radio/{path}"
    key = config['supabaseKey']
    headers = {'apikey': key, 'Content-Type': 'audio/mpeg'}

    if key.startswith(common.LEGACY_JWT_PREFIX):
        headers['Authorization'] = f'Bearer {key}'

    response = common.http_request('POST', url, headers=headers, data=audio.read_bytes(),
                                   timeout=120)

    if response.status_code >= 300:
        raise RadioError(f'Upload failed: HTTP {response.status_code}: {response.text[:300]}')

    return path


def audio_url(path: str) -> str:
    config = common.read_site_config()
    return f"{config['supabaseUrl'].rstrip('/')}/storage/v1/object/public/radio/{path}"


def transcript_of(script: dict) -> list[dict]:
    """The lines as published: cues as they are, host lines without audio tags."""
    out = []

    for line in script['lines']:
        if 'cue' in line:
            out.append({'cue': line['cue']})
        else:
            out.append({'speaker': line['speaker'], 'text': spoken_text(line['text'])})

    return out


def produce(packet: dict, script: dict, work_dir: Path, hidden: bool, dry_run: bool) -> dict:
    """Voice, mix, upload and publish one episode. Returns a summary."""
    verdict = check_script(packet, script)

    if not verdict['ok']:
        raise RadioError('The script fails the checks: ' + ' | '.join(verdict['errors']))

    cache_dir = work_dir / 'clips'
    items = []
    characters = 0

    used = {}

    for line in script['lines']:
        if 'cue' in line:
            name = line['cue']
            items.append((name, sfx_file(name, used.get(name, 0), packet.get('duel_id') or '')))
            used[name] = used.get(name, 0) + 1
        else:
            clip = voice_line(line['speaker'], line['text'], cache_dir)
            items.append(('voice', tighten(clip)))
            characters += len(line['text'])

    out_path = work_dir / f"{packet.get('duel_id') or 'finale'}.mp3"
    seconds = mix(items, out_path)
    size = out_path.stat().st_size

    if size > MAX_AUDIO_BYTES:
        raise RadioError(f'The episode is {size} bytes, over the {MAX_AUDIO_BYTES} limit.')

    summary = {'audio_file': str(out_path), 'seconds': round(seconds, 1), 'bytes': size,
               'characters': characters, 'words': verdict['words']}

    if dry_run:
        return summary

    path = upload(out_path, packet['day'])
    episode_id = database().rpc('radio_publish', {
        'p_key': mailer_key(), 'p_kind': packet['kind'], 'p_duel': packet.get('duel_id'),
        'p_title': script['title'].strip(), 'p_transcript': transcript_of(script),
        'p_audio_path': path, 'p_seconds': max(int(round(seconds)), 1), 'p_hidden': hidden,
    })
    summary.update({'episode_id': episode_id, 'audio_path': path, 'audio_url': audio_url(path),
                    'hidden': hidden,
                    'listen': f'{common.site_url()}/radio.html'
                              + (f'?preview={episode_id}' if hidden else '')})
    return summary
