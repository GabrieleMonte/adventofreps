"""HTML and plain-text renderers for the five Advent of Reps emails.

Each renderer takes one participant record and the roster (as returned by the mailer_roster
database function) and returns an Email with a subject, an HTML body and a plain-text body.
An email is described once as a list of blocks, and both bodies are rendered from that
list, so they never drift apart.

Every athlete has their own day: the day number, the time left and the deadline ("midnight,
Italy time") come from the participant record (see common.local_clock), not from the
roster's top-level day, which is the Central one.

The HTML is written for the Gmail connector, which an AI agent calls with the HTML typed
out as one argument. So it is one compact ASCII line with no double quotes (attributes use
single quotes), no comments, no <style> block and no <head>. The connector strips the
`background:` shorthand and every remote image: backgrounds are set with `background-color`
and `bgcolor`, and the only image is the day's GIF, attached inline as `cid:att0`.
Spacing uses padding only. Every value that comes from a user or from the daily content is
HTML-escaped.
"""

from __future__ import annotations

import datetime
import html
import math
from dataclasses import dataclass
from typing import Any
from urllib.parse import quote

from jobs.common import Email, local_clock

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

BRAND = 'Advent of Reps'
SEPARATOR = ' · '          # middle dot between short items on one line
FOOTER_NOTE = f'You get this email because you joined {BRAND}.'


# =============================================================================
# Daily content
# =============================================================================

@dataclass(frozen=True)
class DailyContent:
    """The shared part of one morning email (one row of the daily_content table)."""

    subject: str
    headline: str
    lines: tuple[str, ...]
    gif_url: str | None = None
    gif_query: str | None = None

    @classmethod
    def from_row(cls, row: Any) -> 'DailyContent':
        """Build from a database row; `body` holds one line per line.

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

        return cls(
            subject=' '.join(fields['subject'].split()),
            headline=' '.join(fields['headline'].split()),
            lines=tuple(line.strip() for line in fields['body'].splitlines() if line.strip()),
            gif_url=_text_or_none(row.get('gif_url')),
            gif_query=_text_or_none(row.get('gif_query')),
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
    """'December 7 to 31' within one month, 'December 7 to January 2' otherwise."""
    start = datetime.date.fromisoformat(start_iso)
    end = datetime.date.fromisoformat(end_iso)

    if (start.year, start.month) == (end.year, end.month):
        return f'{_month_day(start_iso)} to {end.day}'

    return f'{_month_day(start_iso)} to {_month_day(end_iso)}'


def _days(count: int) -> str:
    return f'{count} day' if count == 1 else f'{count} days'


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

    kind: 'kicker' (small line on top), 'gif', 'headline', 'line' (body text), 'note'
    (secondary text), 'caption', 'list', 'target' (label + value between hairlines) or
    'button'. `text` is the main text (the alt text for a gif, the value for a target).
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
# The five emails
# =============================================================================

def render_welcome(person: dict, roster: dict, site_url: str) -> Email:
    """Sent once after sign-up: the personal check-in link, the target, the rules in short.

    Whether the challenge is under way, and on which day, is read on the athlete's own
    clock; the rules name the athlete's zone.
    """
    clock = local_clock(person)
    total_days = roster['total_days']
    dates = _date_range(roster['start_date'], roster['end_date'])
    deadline = deadline_phrase(clock.label)

    if clock.phase == 'during':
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
        Block('kicker', f'{BRAND}{SEPARATOR}{_days(total_days)}'),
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
            f'{_days(total_days)}, {dates}.',
            'Do your target every day.',
            'Log progress during the day, or tap once when it is all done.',
            f'Your day ends at {deadline}.',
            'Miss one day and you are out for good.',
            'Honor system. A photo is optional and public.',
            'Change your target or your time zone on the check-in page. Changes apply '
            'from the next day.',
            'Emails: one at 7:00 AM, and a last call at 11:00 PM if you have not logged.',
        )),
    ]
    return _build(f'You are in: {BRAND}', blocks, site_url)


def render_morning(person: dict, roster: dict, content: DailyContent, site_url: str,
                   gif_attached: bool = False) -> Email:
    """The 7:00 AM email around the shared content of the athlete's own day.

    `content` is the content of the athlete's local day. The GIF block is only rendered
    when `gif_attached` is true, that is when the caller attaches the GIF inline to the
    email as its first attachment.
    """
    clock = local_clock(person)
    kicker = (
        f"Day {clock.day_number} of {roster['total_days']}"
        f"{SEPARATOR}{roster['remaining']} still standing"
    )
    blocks = [Block('kicker', kicker)]
    footer_note = FOOTER_NOTE

    if gif_attached:
        alt = f'GIF: {content.gif_query}' if content.gif_query else 'GIF of the day'
        blocks.append(Block('gif', alt))
        footer_note += ' GIF via GIPHY.'

    blocks.append(Block('headline', content.headline))
    blocks.extend(Block('line', line) for line in content.lines)
    blocks.append(Block('target', target_of(person), label=f"{person['name']}, your target today"))
    blocks.append(Block('button', 'Log today', url=checkin_url(site_url, person['token'])))

    return _build(content.subject, blocks, site_url, footer_note)


def render_last_call(person: dict, roster: dict, site_url: str) -> Email:
    """The 11:00 PM email for athletes who have not logged: log now or you are out.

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
            f'{deadline_phrase(clock.label)}.{missing_line} If the work is '
            'already done, tap the button and you are safe. If it is not, there is still time '
            'for a quick one. It would be a shame to lose you over a forgotten tap.'
        )),
        Block('target', target_of(person), label=f"{person['name']}, your target today"),
        Block('button', 'Log today', url=checkin_url(site_url, person['token'])),
    ]
    return _build(f'Last call: {time_left.lower()} left to log today', blocks, site_url)


def render_eliminated(person: dict, roster: dict, site_url: str) -> Email:
    """Sent the morning after a missed day."""
    missed_day = person.get('eliminated_day')

    if not isinstance(missed_day, int) or isinstance(missed_day, bool):
        raise ValueError("participant field 'eliminated_day' must be an integer")

    streak = person.get('streak') or 0

    if streak > 0:
        streak_line = f'You logged {_days(streak)} before that, and every one of them still counts.'
    else:
        streak_line = 'There is always next year, and I hope you will be back.'

    blocks = [
        Block('kicker', f"{BRAND}{SEPARATOR}day {missed_day} of {roster['total_days']}"),
        Block('headline', f"You are out, {person['name']}."),
        Block('line', (
            f'Day {missed_day} went by without a check-in, and one missed day ends the '
            f'challenge. It is a hard rule, and I am sorry to see you go. {streak_line} Keep '
            'training anyway, and come cheer for the others on the leaderboard.'
        )),
        Block('button', 'See leaderboard', url=leaderboard_url(site_url)),
    ]
    return _build(f'You are out of {BRAND}', blocks, site_url)


def render_finisher(person: dict, roster: dict, site_url: str) -> Email:
    """Sent on the day after the last challenge day to everyone who never missed."""
    total_days = roster['total_days']

    blocks = [
        Block('kicker', f'{BRAND}{SEPARATOR}final result'),
        Block('headline', f"You made it, {person['name']}."),
        Block('line', (
            f'{_days(person.get("streak") or total_days).capitalize()} in a row, without a '
            'single miss. '
            f"{roster['remaining']} of the {roster['total']} athletes who started made it to "
            'the end, and you are one of them. Thank you for showing up every day. Take a '
            'rest day now: you have more than earned it. Happy New Year.'
        )),
        Block('target', target_of(person), label='What you did every day'),
        Block('button', 'See final standings', url=leaderboard_url(site_url)),
    ]
    return _build(f'You finished {BRAND}', blocks, site_url)
