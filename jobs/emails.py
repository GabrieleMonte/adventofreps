"""HTML and plain-text renderers for the four Advent of Reps emails.

Each renderer takes one participant record and the roster (as returned by the mailer_roster
database function) and returns an Email with a subject, an HTML body and a plain-text body.
An email is described once as a list of blocks, and both bodies are rendered from that
list, so they never drift apart.

Every athlete has their own day: the day number, the time left and the deadline ("midnight,
Italy time") come from the participant record (see common.local_clock), not from the
roster's top-level day, which is the Central one. Their days, points and place come from
the participant record too (see common.score_of): nobody is ever out, a completed day
counts, a missed day does not, and everything logged scores points. The place is by points.

The HTML is written for the Gmail connector, which an AI agent calls with the HTML typed
out as one argument. So it is one compact ASCII line with no double quotes (attributes use
single quotes), no comments, no <style> block and no <head>. The connector strips the
`background:` shorthand and every remote image: backgrounds are set with `background-color`
and `bgcolor`, and the only image is the day's GIF, attached inline as `cid:att0`.
Spacing uses padding only. Every value that comes from a user or from the daily content is
HTML-escaped.

The big moves (heists, duels, the final wager) add short lines after the morning paragraph,
only when they concern the athlete (see move_lines), and one line to the final email when
the athlete had a wager (see wager_line). The paragraph itself never changes.
"""

from __future__ import annotations

import datetime
import html
import math
import re
from dataclasses import dataclass
from typing import Any
from urllib.parse import quote
from zoneinfo import ZoneInfo

from jobs.common import Email, local_clock, moves_of, score_of, today_rule_label

# =============================================================================
# Design constants (colours as on the site, sizes in px)
# =============================================================================

COLOR_PAGE = '#0c0e11'
COLOR_CARD = '#14171c'
COLOR_BORDER = '#2a2f37'
COLOR_TEXT = '#f3f1ea'
COLOR_MUTED = '#a7abb3'
COLOR_ACCENT = '#d4ff3a'

FONT = 'Georgia,serif'

SIZE_HEADLINE = 34
SIZE_BODY = 21
SIZE_SECONDARY = 17
SIZE_CAPTION = 15

MAX_WIDTH = 560
CARD_PADDING = 24
IMAGE_WIDTH = MAX_WIDTH - 2 * CARD_PADDING - 2     # card width minus padding and borders

GIF_CONTENT_ID = 'att0'         # the Gmail connector names the first attachment att0

ONE_HOUR_FLOOR_MINUTES = 50     # from 50 minutes up, the last call says "One hour left"

ACTIVITIES = ('miles', 'pushups', 'situps')
MILES_DECIMALS = 1              # progress in miles moves in steps of 0.1

ORDINAL_SUFFIXES = {1: 'st', 2: 'nd', 3: 'rd'}     # by last digit; every other digit is 'th'
ORDINAL_TEENS = (11, 12, 13)                       # last two digits that take 'th' anyway

BRAND = 'Advent of Reps'
SEPARATOR = ' · '          # middle dot between short items on one line
FOOTER_NOTE = f'You get this email because you joined {BRAND}.'

# Added to the morning paragraph of an athlete who did not log their previous day.
MISSED_YESTERDAY_SENTENCE = (
    'You missed yesterday, so that day does not count, but today is still yours to take.'
)

# The morning line of a special day is RULE_PREFIX + the rule's label, with the label's
# own 'today' dropped so the line does not say it twice. A label that opens with the
# name of the day ('Saturday: ...') is used as it is.
RULE_PREFIX = 'Today only: '
RULE_TODAY_WORD = re.compile(r'\s+today\b', re.IGNORECASE)
RULE_DAY_NAME = re.compile(r'^[A-Z][A-Za-z ]{0,24}: ')

# Days before the last day on which an athlete who has neither set a final wager nor said no
# is reminded of it (December 29, 30 and 31). It locks on the last day at this hour, on their
# own clock (aor_wager_locks_at in the database).
WAGER_REMINDER_DAYS_BEFORE_END = (2, 1, 0)
WAGER_LOCK_HOUR = 10


# =============================================================================
# Daily content
# =============================================================================

@dataclass(frozen=True)
class DailyContent:
    """The shared part of one morning email (one row of the daily_content table).

    `lines` is the day's one paragraph; `news`, usually empty, is what follows it, each line a
    paragraph of its own.
    """

    subject: str
    headline: str
    lines: tuple[str, ...]
    gif_url: str | None = None
    gif_query: str | None = None
    news: tuple[str, ...] = ()

    @classmethod
    def from_row(cls, row: Any) -> 'DailyContent':
        """Build from a database row. The first line of `body` is the paragraph, the others news.

        Raises ValueError when the subject, the headline or the body is missing.
        """
        if not isinstance(row, dict):
            raise ValueError('the content row is not an object')

        fields = {}

        for name in ('subject', 'headline', 'body'):
            value = row.get(name)

            if not isinstance(value, str) or not value.strip():
                raise ValueError(f"content field '{name}' is missing or empty")

            fields[name] = value

        paragraph, *news = [
            line.strip() for line in fields['body'].splitlines() if line.strip()
        ]

        return cls(
            subject=' '.join(fields['subject'].split()),
            headline=' '.join(fields['headline'].split()),
            lines=(paragraph,),
            gif_url=_text_or_none(row.get('gif_url')),
            gif_query=_text_or_none(row.get('gif_query')),
            news=tuple(news),
        )


def _text_or_none(value: Any) -> str | None:
    """A stripped non-empty string, or None for anything else."""
    return value.strip() if isinstance(value, str) and value.strip() else None


# =============================================================================
# Small formatting helpers
# =============================================================================

def format_target(miles: Any, pushups: Any, situps: Any) -> str:
    """Amounts in words, for example '3 miles, 100 push-ups and 200 sit-ups'.

    Used for the daily target and for what is left of it. None means the activity was not
    chosen. Miles lose a trailing '.0' ('2.5 miles', '3 miles'); an amount of exactly one
    is singular ('1 mile', '1 push-up'). Raises ValueError when nothing is chosen or a
    value is not a positive finite number.
    """
    parts = []

    if miles is not None:
        miles_value = _positive_number(miles, 'miles')
        unit = 'mile' if miles_value == 1 else 'miles'
        parts.append(f'{miles_value:g} {unit}')

    if pushups is not None:
        pushups_value = _positive_count(pushups, 'pushups')
        unit = 'push-up' if pushups_value == 1 else 'push-ups'
        parts.append(f'{pushups_value} {unit}')

    if situps is not None:
        situps_value = _positive_count(situps, 'situps')
        unit = 'sit-up' if situps_value == 1 else 'sit-ups'
        parts.append(f'{situps_value} {unit}')

    if not parts:
        raise ValueError('no activity chosen')

    if len(parts) == 1:
        return parts[0]

    return ', '.join(parts[:-1]) + ' and ' + parts[-1]


def _number(value: Any, name: str) -> float:
    if isinstance(value, bool):
        raise ValueError(f'{name} must be a number, got {value!r}')

    try:
        return float(value)
    except (TypeError, ValueError):
        raise ValueError(f'{name} must be a number, got {value!r}') from None


def _positive_number(value: Any, name: str) -> float:
    number = _number(value, name)

    if not math.isfinite(number) or number <= 0:
        raise ValueError(f'{name} must be positive and finite, got {value!r}')

    return number


def _positive_count(value: Any, name: str) -> int:
    number = _positive_number(value, name)

    if number != int(number):
        raise ValueError(f'{name} must be a whole number, got {value!r}')

    return int(number)


def _non_negative_number(value: Any, name: str) -> float:
    """A finite number that is zero or more; None counts as zero (nothing logged)."""
    if value is None:
        return 0.0

    number = _number(value, name)

    if not math.isfinite(number) or number < 0:
        raise ValueError(f'{name} must be zero or more and finite, got {value!r}')

    return number


def target_of(person: dict) -> str:
    return format_target(person.get('miles'), person.get('pushups'), person.get('situps'))


def remaining_work(person: dict) -> str:
    """What is still missing from today's target, for example '1 mile and 40 push-ups'.

    The target is the record's miles, pushups and situps (None: not chosen); `progress`
    holds what the athlete has logged so far today for each activity. Returns '' when
    every chosen activity has reached its target. Raises ValueError when `progress` is not
    an object or holds a value that is not a number.
    """
    progress = person.get('progress')

    if not isinstance(progress, dict):
        raise ValueError("participant field 'progress' must be an object")

    missing = {}

    for name in ACTIVITIES:
        target = person.get(name)

        if target is None:
            missing[name] = None
            continue

        done = _non_negative_number(progress.get(name), f'progress.{name}')
        left = round(_positive_number(target, name) - done, MILES_DECIMALS)
        missing[name] = left if left > 0 else None

    if all(amount is None for amount in missing.values()):
        return ''

    return format_target(missing['miles'], missing['pushups'], missing['situps'])


def deadline_phrase(label: str) -> str:
    """The athlete's deadline in words: 'midnight, Italy time'."""
    return f'midnight, {label} time'


def checkin_url(site_url: str, token: str) -> str:
    return f"{site_url}/checkin.html?t={quote(token, safe='')}"


def leaderboard_url(site_url: str) -> str:
    return f'{site_url}/leaderboard.html'


def wrapped_url(site_url: str, public_id: str | None) -> str:
    """The athlete's own Wrapped story, or the page that lists everyone's."""
    if not public_id:
        return f'{site_url}/wrapped.html'
    return f"{site_url}/wrapped.html?a={quote(public_id, safe='')}"


def rules_url(site_url: str) -> str:
    return f'{site_url}/rules.html'


def _month_day(iso_date: str) -> str:
    """'2026-12-07' -> 'December 7'."""
    day = datetime.date.fromisoformat(iso_date)
    return f'{day:%B} {day.day}'


def _weekday_month_day(iso_date: str) -> str:
    """'2026-12-07' -> 'Monday, December 7'."""
    day = datetime.date.fromisoformat(iso_date)
    return f'{day:%A}, {day:%B} {day.day}'


def _date_range(start_iso: str, end_iso: str) -> str:
    """'December 7 to 31' within one month, 'December 7 to January 2' otherwise.

    A single day is just that day: 'December 31'.
    """
    start = datetime.date.fromisoformat(start_iso)
    end = datetime.date.fromisoformat(end_iso)

    if start == end:
        return _month_day(start_iso)

    if (start.year, start.month) == (end.year, end.month):
        return f'{_month_day(start_iso)} to {end.day}'

    return f'{_month_day(start_iso)} to {_month_day(end_iso)}'


def _days(count: int) -> str:
    return f'{count} day' if count == 1 else f'{count} days'


def _points(count: int) -> str:
    """'0 points', '1 point', '241 points', '1,083 points' (thousands separated)."""
    return f'{count:,} point' if count == 1 else f'{count:,} points'


def ordinal(number: int) -> str:
    """A place in digits: '1st', '2nd', '3rd', '4th', '11th', '21st', '112th'.

    Raises ValueError when the number is not a whole number of zero or more.
    """
    if not isinstance(number, int) or isinstance(number, bool) or number < 0:
        raise ValueError(f'an ordinal needs a whole number of zero or more, got {number!r}')

    if number % 100 in ORDINAL_TEENS:
        return f'{number}th'

    return f"{number}{ORDINAL_SUFFIXES.get(number % 10, 'th')}"


def place_phrase(person: dict, roster: dict) -> str:
    """The athlete's place by points among everyone: '3rd of 10', or 'tied for 3rd of 10'.

    The rank is by points (score), and athletes with equal scores share it, so an athlete
    is tied when another participant in the roster has the same rank. The count is the
    roster's `total`.
    """
    rank = score_of(person).rank
    tied = any(
        other.get('rank') == rank and other.get('id') != person.get('id')
        for other in roster['participants']
    )
    place = f"{ordinal(rank)} of {roster['total']}"

    return f'tied for {place}' if tied else place


def time_left_phrase(seconds_left: int) -> str:
    """'One hour' from 50 minutes up, otherwise the whole minutes left ('40 minutes')."""
    minutes = max(int(seconds_left) // 60, 1)

    if minutes >= ONE_HOUR_FLOOR_MINUTES:
        return 'One hour'

    return f'{minutes} minute' if minutes == 1 else f'{minutes} minutes'


# =============================================================================
# Blocks: one description of an email, rendered to HTML and to plain text
# =============================================================================

@dataclass(frozen=True)
class Block:
    """One piece of an email.

    kind: 'kicker' (small line on top), 'gif', 'headline', 'line' (body text), 'rule'
    (one line of body text in the accent colour, its own paragraph), 'aside' (one line of
    body text, its own paragraph: news or a big move), 'note' (secondary text), 'caption', 'list',
    'target' (label + value between hairlines) or 'button'.
    `text` is the main text (the alt text for a gif, the value for a target).
    """

    kind: str
    text: str = ''
    label: str = ''
    url: str = ''
    items: tuple[str, ...] = ()


def _esc(value: Any) -> str:
    """HTML-escape, quotes included, and turn every non-ASCII character into an entity."""
    escaped = html.escape(str(value), quote=True)
    return escaped.encode('ascii', 'xmlcharrefreplace').decode('ascii')


def _div(style: str, content: str) -> str:
    return f"<div style='{style}'>{content}</div>"


def _small(extra: str = '') -> str:
    """Style of caption-sized muted text, optionally followed by more declarations."""
    style = f'font-size:{SIZE_CAPTION}px;color:{COLOR_MUTED}'
    return f'{style};{extra}' if extra else style


def _html_block(block: Block) -> str:
    """One block as HTML. Font and text colour are inherited from the card."""
    text = _esc(block.text)

    if block.kind == 'kicker':
        return _div(_small('padding-bottom:18px'), text)

    if block.kind == 'gif':
        style = 'display:block;width:100%;height:auto;border-radius:6px'
        source = f'cid:{GIF_CONTENT_ID}'
        image = f"<img src='{source}' alt='{text}' width='{IMAGE_WIDTH}' style='{style}'>"
        return _div('padding-bottom:22px', image)

    if block.kind == 'headline':
        style = f'font-size:{SIZE_HEADLINE}px;line-height:1.15;font-weight:bold;padding-bottom:14px'
        return _div(style, text)

    if block.kind == 'line':
        return _div('padding-bottom:8px', text)

    if block.kind == 'rule':
        return _div(f'color:{COLOR_ACCENT};padding:6px 0 8px', text)

    if block.kind == 'aside' and block.url:
        link_style = f'color:{COLOR_ACCENT};text-decoration:underline'
        link = f"<a href='{_esc(block.url)}' style='{link_style}'>{_esc(block.label)}</a>"
        return _div('padding:6px 0 8px', f'{text} {link}')

    if block.kind == 'aside':
        return _div('padding:6px 0 8px', text)

    if block.kind == 'note':
        return _div(f'font-size:{SIZE_SECONDARY}px;color:{COLOR_MUTED};padding-top:14px', text)

    if block.kind == 'caption':
        return _div(_small('padding:24px 0 8px'), text)

    if block.kind == 'list':
        items = ''.join(_div('padding-bottom:6px', f'&ndash; {_esc(item)}') for item in block.items)
        return _div(f'font-size:{SIZE_SECONDARY}px', items)

    if block.kind == 'target':
        hairline = f'1px solid {COLOR_BORDER}'
        inner = _div(_small(), _esc(block.label)) + f'<b>{text}</b>'
        box = _div(f'border-top:{hairline};border-bottom:{hairline};padding:14px 0', inner)
        return _div('padding:8px 0 24px', box)

    if block.kind == 'button':
        return _html_button(block)

    raise ValueError(f'unknown block kind {block.kind!r}')


def _html_button(block: Block) -> str:
    """Full-width button: a coloured table cell with a block link inside."""
    link_style = (
        f'display:block;padding:17px;font-size:{SIZE_BODY}px;font-weight:bold;'
        f'color:{COLOR_PAGE};text-decoration:none'
    )
    cell_style = f'background-color:{COLOR_ACCENT};border-radius:6px'
    return (
        "<table width='100%' cellpadding='0' cellspacing='0'><tr>"
        f"<td align='center' bgcolor='{COLOR_ACCENT}' style='{cell_style}'>"
        f"<a href='{_esc(block.url)}' style='{link_style}'>{_esc(block.text)}</a>"
        '</td></tr></table>'
    )


def _html_document(blocks: list[Block], site_url: str, footer_note: str) -> str:
    """The whole email as one line of ASCII HTML."""
    pieces = []
    previous_kind = ''

    for block in blocks:
        piece = _html_block(block)

        # A button right after body text (no target block in between) needs some air.
        if block.kind == 'button' and previous_kind == 'line':
            piece = _div('padding-top:14px', piece)

        pieces.append(piece)
        previous_kind = block.kind

    body = ''.join(pieces)
    table = "width='100%' cellpadding='0' cellspacing='0'"
    card_style = (
        f'background-color:{COLOR_CARD};border:1px solid {COLOR_BORDER};border-radius:6px;'
        f'padding:{CARD_PADDING}px;font-family:{FONT};font-size:{SIZE_BODY}px;'
        f'line-height:1.45;color:{COLOR_TEXT}'
    )
    footer_style = (
        f'padding:20px 8px 0;font-family:{FONT};font-size:{SIZE_CAPTION}px;'
        f'line-height:1.6;color:{COLOR_MUTED}'
    )
    link_style = f'color:{COLOR_MUTED}'
    footer = (
        f"<a href='{_esc(leaderboard_url(site_url))}' style='{link_style}'>Leaderboard</a>"
        f'{_esc(SEPARATOR)}'
        f"<a href='{_esc(rules_url(site_url))}' style='{link_style}'>Rules</a>"
        f'<br>{_esc(footer_note)}'
    )

    return (
        f"<table {table} bgcolor='{COLOR_PAGE}' style='background-color:{COLOR_PAGE}'><tr>"
        "<td align='center' style='padding:20px 10px 28px'>"
        f"<table {table} style='max-width:{MAX_WIDTH}px'><tr>"
        f"<td bgcolor='{COLOR_CARD}' style='{card_style}'>{body}</td></tr><tr>"
        f"<td align='center' style='{footer_style}'>{footer}</td></tr></table>"
        '</td></tr></table>'
    )


def _text_document(blocks: list[Block], site_url: str, footer_note: str) -> str:
    """Plain-text body: one block per paragraph, body lines and list items kept together."""
    paragraphs = []
    previous_kind = ''

    for block in blocks:
        if block.kind == 'gif':
            continue

        if block.kind == 'list':
            piece = '\n'.join(f'- {item}' for item in block.items)
        elif block.kind == 'target':
            piece = f'{block.label}: {block.text}'
        elif block.kind == 'button':
            piece = f'{block.text}: {block.url}'
        elif block.kind == 'aside' and block.url:
            piece = f'{block.text} {block.label}: {block.url}'
        else:
            piece = block.text

        if block.kind == 'line' and previous_kind == 'line':
            paragraphs[-1] += '\n' + piece
        else:
            paragraphs.append(piece)

        previous_kind = block.kind

    paragraphs.append(
        f'Leaderboard: {leaderboard_url(site_url)}\nRules: {rules_url(site_url)}'
    )
    paragraphs.append(footer_note)
    return '\n\n'.join(paragraphs) + '\n'


def _build(subject: str, blocks: list[Block], site_url: str,
           footer_note: str = FOOTER_NOTE) -> Email:
    return Email(
        subject=' '.join(subject.split()),      # a subject is a single line
        html=_html_document(blocks, site_url, footer_note),
        text=_text_document(blocks, site_url, footer_note),
    )


# =============================================================================
# The four emails
# =============================================================================

def render_welcome(person: dict, roster: dict, site_url: str) -> Email:
    """Sent once after sign-up: the personal check-in link, the target, the rules in short.

    Whether the challenge is under way, and on which day, is read on the athlete's own
    clock; the rules name the athlete's zone. An athlete who joined late (their first day
    is after day 1) is told how many days they can score, not the length of the challenge.
    """
    clock = local_clock(person)
    score = score_of(person)
    total_days = roster['total_days']
    deadline = deadline_phrase(clock.label)
    last_day = _month_day(roster['end_date'])
    joined_late = score.first_day_number > 1

    # ---- What the athlete can score: the whole challenge, or what is left of it ----
    if joined_late:
        first_day = (
            datetime.date.fromisoformat(roster['start_date'])
            + datetime.timedelta(days=score.first_day_number - 1)
        )
        dates = _date_range(first_day.isoformat(), roster['end_date'])
        kicker = f'{BRAND}{SEPARATOR}day {score.first_day_number} of {total_days}'
        days_rule = f'Your {_days(score.possible_days)}: {dates}.'
    else:
        dates = _date_range(roster['start_date'], roster['end_date'])
        kicker = f'{BRAND}{SEPARATOR}{_days(total_days)}'
        days_rule = f'{_days(total_days)}, {dates}.'

    # ---- Opening paragraph ----
    if clock.phase == 'during' and joined_late:
        start_line = (
            f'Thank you for joining. You come in on day {score.first_day_number} of '
            f'{total_days}, which leaves {_days(score.possible_days)} you can complete, and '
            f'today counts: do your target and log it before {deadline}. From here on '
            'everything you log scores points, and I am glad you are in.'
        )
    elif clock.phase == 'during':
        start_line = (
            f'Thank you for joining. Day {clock.day_number} is already under way, so '
            f'today counts: do your target and log it before {deadline}. From here on it '
            'is one small promise a day until December 31, and I am glad you are in.'
        )
    else:
        start_line = (
            f"Thank you for joining. We start on {_weekday_month_day(roster['start_date'])}, "
            'and from then on it is one small promise a day until December 31: do your '
            'target, tap the button, and that day is yours. I am glad you are in.'
        )

    blocks = [
        Block('kicker', kicker),
        Block('headline', f"You are in, {person['name']}."),
        Block('line', start_line),
        Block('target', target_of(person), label='Your daily target'),
        Block('button', 'Open check-in', url=checkin_url(site_url, person['token'])),
        Block('note', (
            'This link is yours alone, so keep this email somewhere easy to find. You can '
            'also log in on the site with your email and your 6-digit code.'
        )),
        Block('caption', 'The rules in short'),
        Block('list', items=(
            days_rule,
            'Do your target every day.',
            'Log progress during the day, or tap once when it is all done.',
            f'Your day ends at {deadline}.',
            'A day counts when you hit your full target before your midnight. Miss one and '
            'you are back in the next morning.',
            'Everything you log scores points: 1 mile of running or walking, 75 push-ups or '
            '200 sit-ups are worth 100 each.',
            'Every 5 days in a row earns a bonus, and some days have their own.',
            f'Most points on {last_day} wins.',
            'Honor system. A photo is optional and public.',
            'Change your target or your time zone on the check-in page. Changes apply '
            'from the next day.',
            'Emails: one at 7:00 AM, and a last call at 11:00 PM if you have not logged.',
        )),
    ]
    return _build(f'You are in: {BRAND}', blocks, site_url)


def rule_line(label: str) -> str:
    """The morning line for a special day, from the rule's label.

    'Sit-ups score double today.' -> 'Today only: Sit-ups score double.'
    'Saturday: 50 bonus points for completing your day.' -> the same line.
    """
    if RULE_DAY_NAME.match(label):
        return label

    return RULE_PREFIX + RULE_TODAY_WORD.sub('', label)


def _shift(iso_date: str, days: int) -> str:
    """'2026-12-15', -1 -> '2026-12-14'."""
    return (datetime.date.fromisoformat(iso_date) + datetime.timedelta(days=days)).isoformat()


def _clock(moment: datetime.datetime, tz: str) -> str:
    """A moment on the athlete's clock: '6 AM', '9:30 PM', 'midnight'."""
    local = moment.astimezone(ZoneInfo(tz))
    if local.hour == 0 and local.minute == 0:
        return 'midnight'

    hour = local.hour % 12 or 12
    minutes = f':{local.minute:02d}' if local.minute else ''
    return f"{hour}{minutes} {'AM' if local.hour < 12 else 'PM'}"


def _move_event_line(event: Any, yesterday: str) -> str:
    """One line for a heist made or suffered, or a duel result (common.MoveEvent)."""
    if event.kind == 'heist_suffered':
        return f'Yesterday {event.other} pulled a heist on you: {_points(event.points)}.'

    if event.kind == 'heist_made':
        return f'Your heist on {event.other} took {_points(event.points)}.'

    # A duel decided late (an opponent far to the west) is told the morning after: by date.
    if event.day == yesterday:
        duel = f"yesterday's duel with {event.other}"
    else:
        duel = f'your duel with {event.other} on {_month_day(event.day)}'

    if event.outcome == 'tie':
        return f'{duel[0].upper()}{duel[1:]} was a tie: no points moved.'

    # Only the winner gains: the loser keeps their points.
    if event.outcome == 'lost':
        return f'You lost {duel}. Your points stay as they were.'

    return f'You won {duel}: {_points(event.points)}.'


def radio_blocks(person: dict, roster: dict, site_url: str) -> list[Block]:
    """One line with a link for each duel result of the athlete's previous day that has a
    radio episode. The roster's optional `radio_episodes` is radio_list()'s list (the mailer
    adds it); an episode is matched by its day and the two athletes' names.

    'Bruno and Kev called your duel with Lane on Advent of Reps Radio. Listen'
    """
    episodes = roster.get('radio_episodes') or []
    blocks = []

    for event in moves_of(person).yesterday:
        if event.kind != 'duel':
            continue

        names = {person['name'], event.other}
        match = next((e for e in episodes if isinstance(e, dict) and e.get('day') == event.day
                      and isinstance(e.get('sides'), list)
                      and {side.get('name') for side in e['sides']} == names), None)

        if match:
            blocks.append(Block(
                'aside', f'Bruno and Kev called your duel with {event.other} on Advent of Reps '
                         'Radio.',
                label='Listen', url=f"{site_url}/radio.html#episode-{match['id']}"))

    return blocks


def move_lines(person: dict, roster: dict) -> list[str]:
    """The morning lines about the big moves of the athlete, in this order, each only when
    it applies: the moves of their previous day, today's duel, the challenges to answer, the
    Matchmaker's proposals to answer, and from December 29 until it locks a reminder of the
    optional final wager to those who have none, have not said no and have points to wager.

    'Yesterday Lane pulled a heist on you: 800 points.'
    'Today you duel Gab for 200 points: beat your usual day or daily target, whichever is
    more, by a bigger factor than they do.'
    'Gab challenged you to a duel on December 15 for 200 points. Accept or decline on the
    check-in page by the end of December 14.'
    'The Matchmaker proposes a duel between you and Gab on December 19 for 300 points. Gab
    said yes. Accept or decline on the check-in page by the end of December 18.'
    'If you would like a final wager, pick it on the check-in page by 10 AM on December 31.
    It is optional.'
    'You can still set a final wager: pick it on the check-in page by 10 AM today, your time.
    It is optional.'
    """
    clock = local_clock(person)
    moves = moves_of(person)
    lines = [_move_event_line(event, _shift(clock.today, -1)) for event in moves.yesterday]

    duel = moves.today_duel
    if duel and duel.day == clock.today and duel.starts and duel.day >= '2026-12-20':
        hours = f'{_clock(duel.starts, person["tz"])} to {_clock(duel.ends, person["tz"])}'
        lines.append(
            f'Today you duel {duel.other} for {_points(duel.stake)}, {hours} your time: '
            'only what you log then counts.'
        )
    elif duel and duel.day == clock.today:
        lines.append(
            f'Today you duel {duel.other} for {_points(duel.stake)}: '
            'beat your usual day or daily target, whichever is more, by a bigger factor than '
            'they do.'
        )

    for challenge in moves.incoming:
        lines.append(
            f'{challenge.other} challenged you to a duel on {_month_day(challenge.day)} for '
            f'{_points(challenge.stake)}. Accept or decline on the check-in page by the end '
            f'of {_month_day(challenge.answer_by)}.'
        )

    for proposal in moves.proposals:
        duel = proposal.duel
        said_yes = f'{duel.other} said yes. ' if proposal.other_accepted else ''
        lines.append(
            f'The Matchmaker proposes a duel between you and {duel.other} on '
            f'{_month_day(duel.day)} for {_points(duel.stake)}. {said_yes}Accept or decline on '
            f'the check-in page by the end of {_month_day(duel.answer_by)}.'
        )

    reminder_days = {_shift(roster['end_date'], -n) for n in WAGER_REMINDER_DAYS_BEFORE_END}

    if (moves.has_wager is False and not moves.wager_declined and clock.phase == 'during'
            and clock.today in reminder_days and score_of(person).score > 0):
        if clock.today < roster['end_date']:
            lines.append(
                'If you would like a final wager, pick it on the check-in page by '
                f"{WAGER_LOCK_HOUR} AM on {_month_day(roster['end_date'])}. It is optional."
            )
        elif clock.hour < WAGER_LOCK_HOUR:
            lines.append(
                'You can still set a final wager: pick it on the check-in page by '
                f'{WAGER_LOCK_HOUR} AM today, your time. It is optional.'
            )

    return lines


def wager_line(person: dict) -> str | None:
    """The final email's line about the final wager, or None without a result.

    'You won your final wager: 1,200 points.' / 'You lost your final wager: 1,200 points.'
    """
    result = moves_of(person).wager_result

    if result is None:
        return None

    return f"You {'won' if result.won else 'lost'} your final wager: {_points(result.amount)}."


def render_morning(person: dict, roster: dict, content: DailyContent, site_url: str,
                   gif_attached: bool = False) -> Email:
    """The 7:00 AM email around the shared content of the athlete's own day.

    `content` is the content of the athlete's local day. The GIF block is only rendered
    when `gif_attached` is true, that is when the caller attaches the GIF inline to the
    email as its first attachment.

    The status line carries the athlete's points and days ('Day 9 of 25 · 1,083 points ·
    8 days'). An athlete who missed their previous day reads one more sentence, at the end
    of the day's paragraph. News of the day, when there is any, is the next paragraph. On a
    special day (the record's `today_rule`), one line after the
    paragraph states the rule (see rule_line). The big moves that concern the athlete follow
    it, one line each (see move_lines).
    """
    clock = local_clock(person)
    score = score_of(person)
    rule_label = today_rule_label(person)
    kicker = (
        f"Day {clock.day_number} of {roster['total_days']}"
        f'{SEPARATOR}{_points(score.score)}{SEPARATOR}{_days(score.points)}'
    )
    lines = list(content.lines)

    if score.missed_yesterday:
        # Joined to the last line, so that it stays inside the day's one paragraph.
        lines[-1:] = [' '.join(lines[-1:] + [MISSED_YESTERDAY_SENTENCE])]

    blocks = [Block('kicker', kicker)]
    footer_note = FOOTER_NOTE

    if gif_attached:
        alt = f'GIF: {content.gif_query}' if content.gif_query else 'GIF of the day'
        blocks.append(Block('gif', alt))
        footer_note += ' GIF via GIPHY.'

    blocks.append(Block('headline', content.headline))
    blocks.extend(Block('line', line) for line in lines)
    blocks.extend(Block('aside', line) for line in content.news)

    if rule_label:
        blocks.append(Block('rule', rule_line(rule_label)))

    blocks.extend(Block('aside', line) for line in move_lines(person, roster))
    blocks.extend(radio_blocks(person, roster, site_url))
    blocks.append(Block('target', target_of(person), label=f"{person['name']}, your target today"))
    blocks.append(Block('button', 'Log today', url=checkin_url(site_url, person['token'])))

    return _build(content.subject, blocks, site_url, footer_note)


def render_last_call(person: dict, roster: dict, site_url: str) -> Email:
    """The 11:00 PM email for athletes who have not logged: today's day is at stake.

    The time left and the deadline are the athlete's own; the text says what is still
    missing from today's progress.
    """
    clock = local_clock(person)
    time_left = time_left_phrase(clock.seconds_left)
    kicker = f"Day {clock.day_number} of {roster['total_days']}{SEPARATOR}last call"

    still_to_do = remaining_work(person)
    missing_line = f' Still to do: {still_to_do}.' if still_to_do else ''

    blocks = [
        Block('kicker', kicker),
        Block('headline', f'{time_left} left.'),
        Block('line', (
            'Today is not logged yet, and your day closes at '
            f'{deadline_phrase(clock.label)}.{missing_line} If the work is already done, '
            'tap the button. If it is not, there is still time for a quick one: today still '
            'counts if you finish before midnight. It would be a shame to lose a day over a '
            'forgotten tap.'
        )),
        Block('target', target_of(person), label=f"{person['name']}, your target today"),
        Block('button', 'Log today', url=checkin_url(site_url, person['token'])),
    ]
    return _build(f'Last call: {time_left.lower()} left to log today', blocks, site_url)


def render_finisher(person: dict, roster: dict, site_url: str) -> Email:
    """Sent to everyone on their first morning after the last day: the final result.

    Gives the final points with the place among everyone ('1,083 points, 3rd of 10'), then
    the days done out of the days the athlete could complete ('21 of 25 days'). The closing
    is different when every day was done, from day 1. An athlete with no points is not told
    their place. An athlete who had a final wager reads its result on one line after the
    paragraph (see wager_line).
    """
    score = score_of(person)
    total_days = roster['total_days']
    place = place_phrase(person, roster)
    joined_late = score.first_day_number > 1
    all_days_done = score.points == score.possible_days and not joined_late

    # With no points the place is left out: last of N adds nothing kind.
    if score.score > 0:
        points_and_place = f'{_points(score.score)}, {place}, and'
    else:
        points_and_place = f'{_points(score.score)} and'

    if joined_late:
        score_line = (
            f'The {_days(total_days)} are over. You joined on day {score.first_day_number} '
            f'and finish with {points_and_place} {score.points} of your '
            f'{_days(score.possible_days)} done.'
        )
    else:
        score_line = (
            f'The {_days(total_days)} are over, and you finish with {points_and_place} '
            f'{score.points} of {_days(score.possible_days)} done.'
        )

    if all_days_done:
        closing_line = (
            'Not one day missed, from the first to the last. Thank you for showing up each '
            'time. Take a rest day now, because you have more than earned it.'
        )
    else:
        closing_line = (
            'Thank you for being part of it: December was better with you in it. Take a '
            'rest day now, and I hope you will be back for the next one.'
        )

    final_score = [_points(score.score), f'{score.points} of {_days(score.possible_days)}']

    if score.score > 0:
        final_score.insert(1, place)

    blocks = [
        Block('kicker', f'{BRAND}{SEPARATOR}final result'),
        Block('headline', f"Happy New Year, {person['name']}."),
        Block('line', f'{score_line} {closing_line}'),
    ]

    wager = wager_line(person)

    if wager:
        blocks.append(Block('aside', wager))

    # The athlete's Wrapped: their month, then the group's, as a story (docs/wrapped.html).
    public_id = (roster.get('public_ids') or {}).get(person['name'])
    blocks.extend([
        Block('target', SEPARATOR.join(final_score), label='Your final score'),
        Block('aside', 'Your month is wrapped: your days, miles, reps, duels and heists, then '
                       'the whole group, as a story you can save and share.'),
        Block('button', 'See your Wrapped', url=wrapped_url(site_url, public_id)),
    ])
    return _build(f'Your final score: {BRAND}', blocks, site_url)
