// Leaderboard: the ranked list, the big moves feed, the day-by-day chart (points or days) and
// the photo wall, where each day's note and song sit under its photo, or on a card of its
// own. A tap on the wall opens the stories (stories.js).

import { api, photoUrl, readToken, storedName } from './api.js';
import { artworkAt, cleanSong, songStrip } from './songs.js';
import { openStories } from './stories.js';
import {
  ACTIVITIES, barWidth, chosen, describeProgress, describeShort, el, formatAmount, formatCount,
  formatDate, formatPoints, plural, unitFor, zoneOf, zoneTime,
} from './ui.js';

const REFRESH_MS = 60000;
const FEED_SHORT = 8;        // recent big moves shown before "Show all"
const SVG_NS = 'http://www.w3.org/2000/svg';

// Chart styling, after the paper-figure style: thin spines, inward ticks on all four
// sides, minor ticks, serif labels. Every athlete's line is drawn in the muted colour at
// partial opacity, so lines that overlap read heavier; one line at most wears the accent.
const CHART = {
  accent: '#d4ff3a',
  ink: '#f3f1ea',
  muted: '#a7abb3',
  surface: '#0c0e11',
  spine: 1,                  // px, the 0.55 pt axes
  line: 2,                   // px
  lineOpacity: 0.4,
  pickedLine: 2.6,           // px, the highlighted line
  dot: 4,                    // px, radius of an end marker
  majorTick: 6,
  minorTick: 3.5,
  tickFont: 15,
  labelFont: 17,
  nameFont: 15,
  nameGap: 17,               // px, least distance between two end labels
  nameOffset: 18,            // px, from the last line end (or the frame) to the labels
  leastNameRoom: 76,         // px, narrowest label column worth keeping inside the frame
  namesInReadout: 5,         // names listed per score before "+n"
};

const $ = (id) => document.getElementById(id);
let board = null;

// The athlete whose line is highlighted. `undefined`: nobody chose, so the viewer's own
// line if this device knows their name. `null`: switched off. Otherwise a display name.
// Rows carry no identifier, so two athletes with one name are highlighted together; the
// viewer's own name is used only when nobody shares it.
let picked;
let pinnedDay = null;        // the day a finger left the chart's cursor on
let chartMode = 'points';    // the chart's measure: 'points' (the score) or 'days'
let feedAll = false;         // every recent big move is shown, not only the latest

function pickedName() {
  const name = picked === undefined ? storedName() : picked;
  const matches = name ? board.athletes.filter((person) => person.name === name).length : 0;
  return matches === 1 || (matches > 1 && picked !== undefined) ? name : null;
}

// ---------------------------------------------------------------------------------------
// Header and the ranked list
// ---------------------------------------------------------------------------------------

function joinNames(names) {
  if (names.length <= 1) {
    return names.join('');
  }
  return `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}`;
}

// "Gab wins with 1,083 points.", or the tie for first place.
function finalLine() {
  const first = board.athletes.filter((person) => person.rank === 1);
  if (first.length === 0) {
    return 'Nobody signed up.';
  }

  const score = formatPoints(first[0].score);
  if (!first[0].score) {
    return 'Nobody scored a point.';
  }
  if (first.length === 1) {
    return `${first[0].name} wins with ${score}.`;
  }
  if (first.length <= 3) {
    return `${joinNames(first.map((person) => person.name))} share first place with ${score}.`;
  }
  return `${first.length} athletes share first place with ${score}.`;
}

function renderHead() {
  const b = board;

  if (b.phase === 'before') {
    $('head-label').textContent = `Starts ${formatDate(b.start_date)}`;
    $('head-title').textContent = 'The start list';
    $('head-count').textContent = `${plural(b.total, 'athlete', 'athletes')} signed up.`;
  } else if (b.phase === 'during') {
    // The header runs on one clock for everyone; each row below is on the athlete's own.
    $('head-label').textContent = formatDate(b.today);
    $('head-zone').textContent = zoneTime(b.tz);
    $('head-title').textContent = `Day ${b.day_number} of ${b.total_days}`;
    $('head-count').textContent = `${b.logged_count} of ${b.total} `
      + `${b.total === 1 ? 'has' : 'have'} logged today.`;
  } else {
    $('head-label').textContent = 'Final result';
    $('head-title').textContent = 'Finished.';
    $('head-count').textContent = finalLine();
  }

  $('head-zone').hidden = b.phase !== 'during';

  // Today's special rule (a tough day or a theme day), on the header's day only. A page
  // still cached from before the rule existed has no line for it.
  const rule = b.phase === 'during' && b.today_rule && typeof b.today_rule.label === 'string'
    ? b.today_rule.label : '';
  const ruleLine = $('head-rule');
  if (ruleLine) {
    ruleLine.textContent = rule;
    ruleLine.hidden = !rule;
  }
  $('mine').hidden = !readToken();
  $('head').hidden = false;
}

function avatar(person) {
  if (person.photo_path) {
    const image = el('img', {
      class: 'avatar', src: photoUrl(person.photo_path), loading: 'lazy',
      alt: `${person.name} today`,
    });
    return el('button', {
      class: 'avatar-btn', type: 'button', 'aria-label': `Open ${person.name}'s photo`,
      onclick: () => openPhoto(person.photo_path, `${person.name} · today`),
    }, image);
  }
  return el('span', { class: 'avatar', 'aria-hidden': 'true' }, [...person.name][0] || '?');
}

// "IT" for an athlete who is not on the header's clock, with their own day number when it
// differs from the header's ("IT · day 3"). Plain small text. Null for everyone else.
function zoneMark(person) {
  const b = board;
  const zone = zoneOf(person.tz);
  if (zone.tz === zoneOf(b.tz).tz) {
    return null;
  }

  const ownDay = Number.isInteger(person.day_number) && person.day_number >= 1
    && person.day_number <= b.total_days && person.day_number !== b.day_number
    ? ` · day ${person.day_number}` : '';
  return el('span', { class: 'zone', title: zoneTime(zone.tz) }, `${zone.tag}${ownDay}`);
}

// Today's progress under the targets: "60 of 100 push-ups" over a hairline bar, one per
// activity. Null when the database sends no progress.
function dayProgress(person) {
  if (!person.progress || typeof person.progress !== 'object') {
    return null;
  }
  return el('div', { class: 'day-progress' }, chosen(person).map((part) => {
    const done = person.progress[part.key];
    return el('div', {},
      el('span', { class: 'num' }, describeProgress(part, done)),
      el('div', { class: 'bar', 'aria-hidden': 'true' },
        el('span', { style: `width: ${barWidth(done, part.value)}` })));
  }));
}

// Highlights `name` in the chart, or clears the highlight when it is already on.
function togglePick(name) {
  picked = pickedName() === name ? null : name;
  markPicked();
  renderChart();
}

function markPicked() {
  const name = pickedName();
  for (const row of $('athletes').children) {
    const on = name !== null && row.dataset.name === name;
    row.classList.toggle('picked', on);
    row.querySelector('.pick')?.setAttribute('aria-pressed', String(on));
  }
}

function renderAthletes() {
  const b = board;
  const ranked = b.phase !== 'before';

  $('athletes-title').textContent = b.phase === 'before' ? 'Signed up'
    : b.phase === 'after' ? 'Final standings' : 'Standings';

  $('athletes').className = ranked ? 'board ranked' : 'board';
  $('athletes').replaceChildren(...b.athletes.map((person) => {
    // "Today" is the athlete's own day, which may already be over when the header's is not.
    const onADay = b.phase === 'during' && person.day_number >= 1
      && person.day_number <= b.total_days;

    // Points first and large; then, quietly, the days done out of the days so far.
    const state = el('div', { class: 'state' });
    if (ranked) {
      state.append(
        el('span', { class: 'points' },
          el('b', { class: 'num' }, formatCount(person.score)),
          person.score === 1 ? ' point' : ' points'),
        el('span', { class: 'days num' },
          `${person.points} of ${plural(possibleDays(person, b.total_days), 'day', 'days')}`),
        el('span', { class: 'streak num' }, `Streak ${person.streak}`));
      // Net points from big moves, quietly, once there are any.
      const moves = Number(person.moves) || 0;
      if (moves !== 0) {
        state.append(el('span', { class: 'moves num' },
          `Big moves ${moves > 0 ? '+' : '\u2212'}${formatCount(Math.abs(moves))}`));
      }
    }
    if (onADay) {
      state.append(el('span', { class: `today${person.logged_today ? ' yes' : ''}` },
        person.logged_today ? 'Logged today' : 'Not yet today'));
      if (person.score_today > 0) {
        state.append(el('span', { class: 'today num' },
          `+${formatCount(person.score_today)} today`));
      }
    }

    // The name is the keyboard control; a tap anywhere else on the row does the same.
    const name = ranked
      ? el('button', {
        class: 'pick', type: 'button', 'aria-pressed': 'false',
        title: 'Highlight this line in the chart',
        onclick: () => togglePick(person.name),
      }, person.name)
      : person.name;

    return el('li', {
      'data-name': person.name,
      onclick: ranked && ((event) => {
        if (!event.target.closest('button')) {
          togglePick(person.name);
        }
      }),
    },
    ranked && el('span', { class: 'rank num', 'aria-label': `Place ${person.rank}` },
      `${person.rank}`),
    avatar(person),
    el('div', { class: 'who' },
      el('div', { class: 'name' }, name, onADay && zoneMark(person)),
      el('div', { class: 'what' }, describeShort(person))),
    state,
    onADay && dayProgress(person));
  }));
  markPicked();

  const empty = b.athletes.length === 0;
  $('athletes-empty').hidden = !empty;
  $('athletes-empty').textContent = b.phase === 'before'
    ? 'Nobody yet. Be the first.' : 'Nobody signed up.';
  $('athletes-section').hidden = false;
}

// ---------------------------------------------------------------------------------------
// Big moves: heists, accepted duels (coming up and results), resolved final wagers
// ---------------------------------------------------------------------------------------

// "Day 9 · December 15", or "Today" for the header's day.
function moveWhen(move) {
  if (board.phase === 'during' && move.day === board.today) {
    return 'Today';
  }
  return `Day ${move.day_number} · ${formatDate(move.day, false)}`;
}

function factor(value) {
  return Number(value).toFixed(2);
}

// One move in one sentence.
function moveText(move) {
  if (move.kind === 'heist') {
    return `${move.thief} pulled a heist on ${move.victim}: ${formatPoints(move.amount)}.`;
  }

  if (move.kind === 'wager') {
    return move.won
      ? `${move.name} won the final wager: ${formatPoints(move.amount)} on a goal of `
        + `${formatCount(move.goal)}.`
      : `${move.name} lost the final wager: ${formatPoints(move.amount)} on a goal of `
        + `${formatCount(move.goal)}.`;
  }

  const pair = `${move.challenger} and ${move.opponent}`;
  if (!move.over) {
    return `${pair} duel for ${formatPoints(move.stake)}.`;
  }
  if (!move.winner_id) {
    return `${pair} tied a duel at ${factor(move.challenger_factor)} each. No points moved.`;
  }
  const challengerWon = move.winner_id === move.challenger_id;
  const loser = challengerWon ? move.opponent : move.challenger;
  const [won, lost] = challengerWon
    ? [move.challenger_factor, move.opponent_factor]
    : [move.opponent_factor, move.challenger_factor];
  return `${move.winner} beat ${loser} in a duel: ${formatPoints(move.stake)}, `
    + `${factor(won)} to ${factor(lost)}.`;
}

function moveItem(move) {
  return el('li', {}, el('span', { class: 'move-when' }, moveWhen(move)), moveText(move));
}

function renderFeed() {
  // A page still cached from before the big moves has no feed.
  if (!$('feed-section')) {
    return;
  }
  const moves = Array.isArray(board.moves) ? board.moves : [];

  // Duels still to be fought, soonest first; everything else, newest first.
  const coming = moves
    .filter((move) => move.kind === 'duel' && !move.over && move.day >= board.today)
    .sort((a, b) => a.day.localeCompare(b.day));
  const recent = moves.filter((move) => !coming.includes(move));
  const shown = feedAll ? recent : recent.slice(0, FEED_SHORT);

  $('feed-next').replaceChildren(...coming.map(moveItem));
  $('feed-recent').replaceChildren(...shown.map(moveItem));
  $('feed-next-block').hidden = coming.length === 0;
  $('feed-recent-block').hidden = recent.length === 0;
  $('feed-more').hidden = recent.length <= FEED_SHORT;
  $('feed-more').textContent = feedAll ? 'Show fewer' : `Show all ${recent.length}`;
  $('feed-section').hidden = moves.length === 0;
}

$('feed-more')?.addEventListener('click', () => {
  feedAll = !feedAll;
  renderFeed();
});

// ---------------------------------------------------------------------------------------
// Photo wall and lightbox
// ---------------------------------------------------------------------------------------

function openPhoto(path, caption, note = null) {
  $('lightbox-img').src = photoUrl(path);
  $('lightbox-img').alt = caption;
  $('lightbox-caption').replaceChildren(caption,
    note ? el('span', { class: 'wall-note' }, note) : '');
  $('lightbox').showModal();
}

$('lightbox').addEventListener('click', () => $('lightbox').close());

// One athlete's day as a story: what the wall shows of it, plus the day's numbers.
function storyOf(photo) {
  const song = cleanSong(photo.song);
  return {
    key: `${photo.public_id || photo.name}|${photo.day}`,
    name: photo.name,
    image: photo.photo_path ? photoUrl(photo.photo_path) : null,
    note: photo.note || null,
    song,
    stats: dayStats(photo),
  };
}

// "3 miles · 75 push-ups · +228 points": the day's work (an older database sends none) and
// its points with any bonus, from the athlete's row. Big moves are left out.
function dayStats(photo) {
  const parts = [];
  const work = photo.work && typeof photo.work === 'object' ? photo.work : {};
  for (const activity of ACTIVITIES) {
    const amount = Number(work[activity.key]) || 0;
    if (amount > 0) {
      parts.push(`${formatAmount(amount)} ${unitFor(activity, amount)}`);
    }
  }

  const person = photo.public_id
    ? board.athletes.find((athlete) => athlete.public_id === photo.public_id) : null;
  const day = (person?.daily_scores || []).find((d) => d.day_number === photo.day_number);
  const points = day ? Number(day.score) - (Number(day.moves) || 0) : 0;
  if (points > 0) {
    parts.push(`+${formatPoints(points)}`);
  }
  return parts.join(' · ');
}

// The wall's days, newest first, each with its posts newest first: [{ day, title, photos }].
function wallDays() {
  const byDay = new Map();
  const photos = board.photos.filter((photo) => photo.photo_path || photo.note
    || cleanSong(photo.song));
  for (const photo of photos) {
    if (!byDay.has(photo.day)) {
      byDay.set(photo.day, []);
    }
    byDay.get(photo.day).push(photo);
  }
  return [...byDay.entries()].map(([day, list]) => ({
    day,
    title: `Day ${list[0].day_number} · ${formatDate(day, false)}`,
    photos: list,
  }));
}

// "Watch today's stories", over the wall, while the header's day has any. Built here, so a
// page cached from before the stories does without it.
function storiesButton() {
  let button = $('stories-open');
  if (!button && $('wall')) {
    button = el('button', { class: 'btn ghost stories-open', id: 'stories-open', type: 'button' },
      el('span', { class: 'stories-ring', 'aria-hidden': 'true' }), 'Watch today’s stories');
    $('wall').before(button);
  }
  return button;
}

function renderWall() {
  if (!$('wall') || !$('wall-section')) {
    return;
  }
  const days = wallDays();
  const stories = days.map((group) => ({
    title: group.title, items: group.photos.map(storyOf),
  }));
  const open = (day, item, from) => openStories(stories, { day, item, from });

  $('wall').replaceChildren(...days.map((group, dayIndex) => el('div',
    { class: 'wall-day' },
    el('p', { class: 'label' }, group.title),
    el('div', { class: 'wall' }, group.photos.map((photo, itemIndex) => {
      const story = stories[dayIndex].items[itemIndex];
      const caption = `${photo.name} · day ${photo.day_number}`;
      const note = photo.note ? `“${photo.note}”` : null;
      const opener = (child, label) => el('button', {
        class: 'wall-open', type: 'button', 'aria-label': label,
        onclick: (event) => open(dayIndex, itemIndex, event.currentTarget),
      }, child);

      // The photo; else the note alone in the photo's place; else the song's cover.
      let media;
      if (photo.photo_path) {
        media = opener(
          el('img', { src: photoUrl(photo.photo_path), loading: 'lazy', alt: caption }),
          `Open the stories at ${caption}`);
      } else if (note) {
        media = opener(el('span', { class: 'wall-text' }, note),
          `Open the stories at ${caption}: ${note}`);
      } else {
        media = opener(el('img', {
          class: 'wall-art', src: artworkAt(story.song, 600), loading: 'lazy',
          alt: `${story.song.title} by ${story.song.artist}`,
        }), `Open the stories at ${caption}`);
      }

      return el('figure', {},
        media,
        story.song && songStrip(story.song, { key: story.key }),
        el('figcaption', {}, caption,
          note && photo.photo_path && el('span', { class: 'wall-note' }, note)));
    })))));

  // Today's stories: the header's day, when it has any.
  const today = board.phase === 'during'
    ? days.findIndex((group) => group.day === board.today) : -1;
  const button = storiesButton();
  if (button) {
    button.hidden = today < 0;
    button.onclick = () => open(today, 0, button);
  }

  $('wall-section').hidden = days.length === 0;
}

// ---------------------------------------------------------------------------------------
// Day by day: one line per athlete, in points or in days
// ---------------------------------------------------------------------------------------

function svg(tag, attrs = {}, text = null) {
  const node = document.createElementNS(SVG_NS, tag);
  for (const [name, value] of Object.entries(attrs)) {
    node.setAttribute(name, value);
  }
  if (text !== null) {
    node.textContent = text;
  }
  return node;
}

// The last day that counts for an athlete's days: today only once it is logged.
function lastCountedDay(person, totalDays) {
  return Math.min(totalDays, person.logged_today ? person.day_number : person.day_number - 1);
}

// The days an athlete could have completed so far: from their first day to the last that
// counts. "3 of 4 days".
function possibleDays(person, totalDays) {
  return Math.max(0, lastCountedDay(person, totalDays) - (person.first_day_number || 1) + 1);
}

// One athlete's running total: [{ day, value }, ...]. It starts at 0 on the eve of their
// first day. In days, it has one vertex per day up to the last day that counts for them;
// in points, one per day up to today, so the line moves as they log. Someone who has not
// had a day yet has the starting point alone.
function lineOf(person, totalDays, mode) {
  const first = person.first_day_number || 1;
  const path = [{ day: first - 1, value: 0 }];

  if (mode === 'points') {
    // Up to today, or to a later day that already holds a big move (a heist dated on the
    // thief's day, ahead of this athlete's own clock).
    const scores = person.daily_scores || [];
    const last = Math.min(totalDays,
      Math.max(person.day_number, ...scores.map((s) => s.day_number)));
    for (let day = first; day <= last; day += 1) {
      const total = scores.filter((s) => s.day_number <= day)
        .reduce((sum, s) => sum + Number(s.score), 0);
      path.push({ day, value: total });
    }
    return path;
  }

  const last = lastCountedDay(person, totalDays);
  const done = person.days_done || [];
  for (let day = first; day <= last; day += 1) {
    path.push({ day, value: done.filter((d) => d <= day).length });
  }
  return path;
}

// The athlete's total after `day`: null before their line starts, and their latest total
// for a day they have not reached or logged yet.
function valueAt(path, day) {
  if (day < path[0].day) {
    return null;
  }
  return path[Math.min(day - path[0].day, path.length - 1)].value;
}

// "1,083 points", "3 days": a total in the chart's measure.
function totalText(value) {
  return chartMode === 'points' ? formatPoints(value) : plural(value, 'day', 'days');
}

// The value axis: its top and the step between labelled ticks. Days grow five at a time
// up to a perfect 25. Points grow in round steps (..., 250, 500, 1000, ...) with about five
// labelled ticks, never under 100, so the axis always clears the leader.
function valueAxis(best, days) {
  if (chartMode === 'days') {
    const top = Math.min(days, Math.max(5, (Math.floor(best / 5) + 1) * 5));
    return { top, step: top <= 5 ? 1 : top <= 10 ? 2 : 5 };
  }

  const wanted = Math.max(best, 100) / 5;
  let step = 1;
  for (let power = 1; step < wanted; power *= 10) {
    step = [1, 2, 2.5, 5, 10].map((f) => f * power).find((s) => s >= wanted) || 10 * power;
  }
  return { top: Math.max(step * 5, (Math.floor(best / step) + 1) * step), step };
}

// Athletes with equal totals, highest first: [{ value, day, names }]. `day` is where the
// longest of their lines ends. The highlighted athlete leads their group.
function groupByValue(lines, valueOf, first) {
  const groups = new Map();
  for (const line of lines) {
    const value = valueOf(line);
    if (value === null) {
      continue;
    }
    if (!groups.has(value.value)) {
      groups.set(value.value, { value: value.value, day: value.day, names: [] });
    }
    const group = groups.get(value.value);
    group.day = Math.max(group.day, value.day);
    if (line.name === first) {
      group.names.unshift(line.name);
      group.picked = true;
    } else {
      group.names.push(line.name);
    }
  }
  return [...groups.values()].sort((a, b) => b.value - a.value);
}

// "Gab, Lane +3": as many names as fit in `maxWidth`, then the number left out. A single
// name that is too long is cut with an ellipsis.
function fitNames(names, maxWidth, measure) {
  for (let shown = names.length; shown >= 1; shown -= 1) {
    const rest = names.length - shown;
    const text = names.slice(0, shown).join(', ') + (rest ? ` +${rest}` : '');
    if (measure(text) <= maxWidth) {
      return text;
    }
  }

  const tail = names.length > 1 ? ` +${names.length - 1}` : '';
  const letters = [...names[0]];
  while (letters.length > 1 && measure(`${letters.join('')}…${tail}`) > maxWidth) {
    letters.pop();
  }
  return `${letters.join('')}…${tail}`;
}

// Gives every end label a height (`labelY`) at least `gap` from its neighbours and as close
// to its line's end (`y`) as the room between `top` and `bottom` allows: labels that would
// collide form a block, centred on the ends it names. When there are more labels than
// room, the highlighted group and the leaders keep theirs.
function placeLabels(groups, top, bottom, gap) {
  const room = Math.max(1, Math.floor((bottom - top) / gap) + 1);
  const kept = [...groups]
    .sort((a, b) => Number(Boolean(b.picked)) - Number(Boolean(a.picked)) || a.y - b.y)
    .slice(0, room)
    .sort((a, b) => a.y - b.y);

  const settle = (block) => {
    const count = block.members.length;
    const centred = block.members
      .reduce((sum, group, index) => sum + group.y - index * gap, 0) / count;
    block.start = Math.max(top, Math.min(bottom - (count - 1) * gap, centred));
  };

  const blocks = kept.map((group) => ({ members: [group] }));
  blocks.forEach(settle);
  for (let index = 0; index < blocks.length - 1;) {
    const block = blocks[index];
    const next = blocks[index + 1];
    if (block.start + block.members.length * gap > next.start) {
      block.members.push(...next.members);
      blocks.splice(index + 1, 1);
      settle(block);
      index = Math.max(0, index - 1);
    } else {
      index += 1;
    }
  }

  for (const block of blocks) {
    block.members.forEach((group, index) => {
      group.labelY = block.start + index * gap;
    });
  }
  return kept;
}

function renderChart() {
  const b = board;
  const section = $('chart-section');
  const days = b.total_days;

  const lines = b.athletes.map((person) => ({
    name: person.name, path: lineOf(person, days, chartMode),
  }));
  for (const line of lines) {
    line.end = line.path[line.path.length - 1];
  }

  // Nothing to draw until somebody's first day counts.
  const drawn = b.phase !== 'before' && lines.some((line) => line.path.length > 1);
  section.hidden = !drawn;
  if (!drawn) {
    return;
  }

  const mine = pickedName();
  const lastDay = Math.max(...lines.map((line) => line.end.day));
  const best = Math.max(...lines.map((line) => line.end.value));
  const ends = groupByValue(lines, (line) => line.end, mine);
  const { top: yMax, step: yStep } = valueAxis(best, days);
  const yMinor = yStep % 5 === 0 ? yStep / 5 : yStep / 2 >= 1 ? yStep / 2 : 1;

  const box = $('chart');
  const hadFocus = box.contains(document.activeElement);
  const width = box.clientWidth;
  const height = Math.round(width / 1.618);

  // Labels, measured in the page's own face (tick and name labels share one size). The
  // left margin widens for long tick labels such as "1,250", clear of the axis title.
  const pen = document.createElement('canvas').getContext('2d');
  pen.font = `${CHART.nameFont}px ${getComputedStyle(box).fontFamily}`;
  const measure = (text) => pen.measureText(text).width;

  const tickRoom = Math.ceil(measure(formatCount(yMax))) + 9 + 30;
  const margin = { top: 14, right: 12, bottom: 50, left: Math.max(58, tickRoom) };
  const plotH = height - margin.top - margin.bottom;

  // End labels. While the days still to come leave room, the names are written inside the
  // frame, right after the last line end. Late in the challenge they move to a margin of
  // their own and the plot gives up that width.

  const fullW = width - margin.left - margin.right;
  const roomInside = fullW * (1 - lastDay / days) - CHART.nameOffset - 6;
  const inside = roomInside >= CHART.leastNameRoom;
  const nameRoom = inside ? Math.min(220, roomInside) : Math.max(84, Math.min(150, width * 0.26));
  for (const group of ends) {
    group.label = fitNames(group.names, nameRoom, measure);
  }
  const labelWidth = Math.max(...ends.map((group) => measure(group.label)));
  const plotW = inside ? fullW
    : width - margin.left - CHART.nameOffset - Math.ceil(labelWidth) - 2;

  const x = (day) => margin.left + (day / days) * plotW;
  const y = (value) => margin.top + plotH - (value / yMax) * plotH;

  const inProgress = (day) => b.phase === 'during' && day >= b.day_number;
  const lead = (day) => (day === 0 ? 'At the start'
    : inProgress(day) ? `Day ${day} so far` : `After day ${day}`);

  const axisTitle = chartMode === 'points' ? 'Points' : 'Days';
  const described = chartMode === 'points' ? 'Points' : 'Days done';
  const root = svg('svg', {
    viewBox: `0 0 ${width} ${height}`, role: 'img', tabindex: 0,
    'aria-label': `${described} by day, one line per athlete. ${lead(lastDay)}: ${lines
      .map((line) => `${line.name} ${totalText(line.end.value)}`).join(', ')}.`,
  });
  const text = { fill: CHART.ink, 'font-family': 'inherit' };

  // Ticks on all four sides, pointing inwards; labels on the bottom and left only.
  const ticks = svg('g', { stroke: CHART.ink, 'stroke-width': CHART.spine });
  for (let day = 0; day <= days; day += 1) {
    const major = day % 5 === 0;
    const size = major ? CHART.majorTick : CHART.minorTick;
    ticks.append(
      svg('line', { x1: x(day), x2: x(day), y1: y(0), y2: y(0) - size }),
      svg('line', { x1: x(day), x2: x(day), y1: y(yMax), y2: y(yMax) + size }));
    if (major) {
      root.append(svg('text', {
        ...text, x: x(day), y: y(0) + 20, 'text-anchor': 'middle',
        'font-size': CHART.tickFont,
      }, `${day}`));
    }
  }
  for (let value = 0; value <= yMax; value += yMinor) {
    const major = value % yStep === 0;
    const size = major ? CHART.majorTick : CHART.minorTick;
    ticks.append(
      svg('line', { x1: x(0), x2: x(0) + size, y1: y(value), y2: y(value) }),
      svg('line', { x1: x(days), x2: x(days) - size, y1: y(value), y2: y(value) }));
    if (major) {
      root.append(svg('text', {
        ...text, x: x(0) - 9, y: y(value) + 5, 'text-anchor': 'end',
        'font-size': CHART.tickFont,
      }, formatCount(value)));
    }
  }
  root.append(ticks);

  root.append(svg('text', {
    ...text, x: margin.left + plotW / 2, y: height - 6, 'text-anchor': 'middle',
    'font-size': CHART.labelFont,
  }, 'Day'));
  root.append(svg('text', {
    ...text, x: 16, y: margin.top + plotH / 2, 'text-anchor': 'middle',
    'font-size': CHART.labelFont,
    transform: `rotate(-90 16 ${margin.top + plotH / 2})`,
  }, axisTitle));

  // The lines: straight from day to day, flat across a day that adds nothing.
  const trace = (path) => path
    .map((p, index) => `${index === 0 ? 'M' : 'L'}${x(p.day)} ${y(p.value)}`).join(' ');
  const quiet = svg('g', {
    fill: 'none', stroke: CHART.muted, 'stroke-width': CHART.line,
    'stroke-opacity': CHART.lineOpacity, 'stroke-linejoin': 'round', 'stroke-linecap': 'round',
  });
  for (const line of lines) {
    if (line.name !== mine && line.path.length > 1) {
      quiet.append(svg('path', { d: trace(line.path) }));
    }
  }
  root.append(quiet);

  // Names at the line ends, one label per score, joined to their end where they had to move.
  const labelX = x(inside ? lastDay : days) + CHART.nameOffset;
  for (const group of ends) {
    group.y = y(group.value);
  }
  const labels = svg('g', { 'font-size': CHART.nameFont, 'font-family': 'inherit' });
  const leaders = svg('g', {
    fill: 'none', stroke: CHART.muted, 'stroke-width': 1, 'stroke-opacity': 0.5,
  });
  // Labels stay clear of the frame: half a line of text inside its top and bottom.
  const clear = CHART.nameFont / 2 + 2;
  for (const group of placeLabels(ends, y(yMax) + clear, y(0) - clear, CHART.nameGap)) {
    const fromX = x(group.day) + CHART.dot + 3;
    const toX = labelX - 4;
    if (toX - fromX > 10 || Math.abs(group.labelY - group.y) > 3) {
      leaders.append(svg('path', {
        d: `M${Math.min(fromX, toX)} ${group.y} L${toX} ${group.labelY}`,
      }));
    }
    labels.append(svg('text', {
      x: labelX, y: group.labelY + 5, fill: group.picked ? CHART.ink : CHART.muted,
    }, group.label));
  }
  root.append(leaders);

  // One marker per distinct line end, ringed in the surface colour.
  const marker = (day, value, fill, r = CHART.dot) => svg('circle', {
    cx: x(day), cy: y(value), r, fill, stroke: CHART.surface, 'stroke-width': 2,
  });
  const seen = new Set();
  for (const line of lines) {
    const key = `${line.end.day}:${line.end.value}`;
    if (!seen.has(key)) {
      seen.add(key);
      root.append(marker(line.end.day, line.end.value, CHART.muted));
    }
  }

  // The highlighted line last, so that it lies over every line it shares a stretch with.
  const own = lines.filter((line) => line.name === mine);
  for (const line of own) {
    if (line.path.length > 1) {
      root.append(svg('path', {
        d: trace(line.path), fill: 'none', stroke: CHART.accent,
        'stroke-width': CHART.pickedLine, 'stroke-linejoin': 'round', 'stroke-linecap': 'round',
      }));
    }
    root.append(marker(line.end.day, line.end.value, CHART.accent, CHART.dot + 0.5));
  }

  // Frame drawn after the lines so they never cover it.
  root.append(svg('rect', {
    x: x(0), y: y(yMax), width: plotW, height: plotH, fill: 'none', stroke: CHART.ink,
    'stroke-width': CHART.spine,
  }));
  root.append(labels);

  // The readout under the title: who has how much after the day under the pointer.
  const said = (day) => {
    const nodes = [`${lead(day)}: `];
    if (day === 0) {
      nodes.push(`everyone on ${totalText(0)}.`);
      return nodes;
    }
    const groups = groupByValue(lines, (line) => {
      const value = valueAt(line.path, day);
      return value === null ? null : { value, day };
    }, mine);
    groups.forEach((group, index) => {
      const shown = group.names.slice(0, CHART.namesInReadout);
      const rest = group.names.length - shown.length;
      nodes.push(
        index > 0 ? ' · ' : '',
        el('b', { class: 'num' }, totalText(group.value)),
        ` ${shown.join(', ')}${rest ? ` +${rest}` : ''}`);
    });
    return nodes;
  };

  // Hover, touch or arrow keys: a hairline on the nearest day, a marker on every score
  // reached that day, and the readout.
  const cursor = svg('line', {
    y1: y(yMax), y2: y(0), stroke: CHART.muted, 'stroke-width': 1, 'stroke-opacity': 0.7,
    visibility: 'hidden',
  });
  const dots = svg('g');
  const readout = $('chart-readout');
  let shownDay = null;

  const show = (day) => {
    shownDay = day;
    cursor.setAttribute('x1', x(day));
    cursor.setAttribute('x2', x(day));
    cursor.setAttribute('visibility', 'visible');

    // A line that ends before this day keeps its marker on its own end.
    const spots = new Map();
    for (const line of lines) {
      const value = valueAt(line.path, day);
      if (value !== null) {
        const at = Math.min(day, line.end.day);
        spots.set(`${at}:${value}`, marker(at, value, CHART.ink, 3.5));
      }
    }
    dots.replaceChildren(...spots.values());
    for (const line of own) {
      const value = valueAt(line.path, day);
      if (value !== null) {
        dots.append(marker(Math.min(day, line.end.day), value, CHART.accent));
      }
    }
    readout.replaceChildren(...said(day));
  };
  const rest = () => {
    shownDay = null;
    cursor.setAttribute('visibility', 'hidden');
    dots.replaceChildren();
    readout.replaceChildren(...said(lastDay));
  };

  const hit = svg('rect', {
    x: x(0), y: y(yMax), width: plotW, height: plotH, fill: 'transparent',
    style: 'touch-action: pan-y',
  });
  const dayAt = (event) => {
    const bounds = root.getBoundingClientRect();
    const px = ((event.clientX - bounds.left) / bounds.width) * width;
    const day = Math.round(((px - margin.left) / plotW) * days);
    return Math.max(0, Math.min(lastDay, day));
  };

  // A mouse reads while it is over the chart. A finger leaves the cursor where it lifted;
  // a tap on the same day again puts it away.
  let closedDay = null;
  hit.addEventListener('pointerdown', (event) => {
    const day = dayAt(event);
    if (event.pointerType !== 'mouse' && pinnedDay === day) {
      pinnedDay = null;
      closedDay = day;
      rest();
      return;
    }
    closedDay = null;
    pinnedDay = event.pointerType === 'mouse' ? null : day;
    show(day);
  });
  hit.addEventListener('pointermove', (event) => {
    const day = dayAt(event);
    if (day === closedDay) {
      return;
    }
    closedDay = null;
    if (event.pointerType !== 'mouse') {
      pinnedDay = day;
    }
    show(day);
  });
  hit.addEventListener('pointerleave', (event) => {
    if (event.pointerType === 'mouse') {
      rest();
    }
  });

  root.addEventListener('keydown', (event) => {
    const step = { ArrowLeft: -1, ArrowRight: 1 }[event.key];
    if (step) {
      event.preventDefault();
      show(Math.max(0, Math.min(lastDay, (shownDay ?? lastDay + (step > 0 ? -1 : 0)) + step)));
    } else if (event.key === 'Escape') {
      pinnedDay = null;
      rest();
    }
  });
  root.addEventListener('blur', () => {
    if (pinnedDay === null) {
      rest();
    }
  });
  root.append(cursor, dots, hit);

  box.replaceChildren(root);
  if (hadFocus) {
    root.focus({ preventScroll: true });
  }

  // The readout keeps the height of its longest text, so the chart never moves under a
  // finger.
  readout.style.minHeight = '';
  let tallest = 0;
  for (let day = 0; day <= lastDay; day += 1) {
    readout.replaceChildren(...said(day));
    tallest = Math.max(tallest, readout.offsetHeight);
  }
  readout.style.minHeight = `${tallest}px`;

  if (pinnedDay !== null && pinnedDay <= lastDay) {
    show(pinnedDay);
  } else {
    pinnedDay = null;
    rest();
  }
}

// The two-way switch over the chart: Points (the default) or Days.
for (const button of document.querySelectorAll('[data-chart-mode]')) {
  button.addEventListener('click', () => {
    chartMode = button.dataset.chartMode;
    for (const other of document.querySelectorAll('[data-chart-mode]')) {
      other.setAttribute('aria-pressed', String(other === button));
    }
    if (board) {
      renderChart();
    }
  });
}

// ---------------------------------------------------------------------------------------
// Load and refresh
// ---------------------------------------------------------------------------------------

async function load() {
  try {
    board = await api.leaderboard();
  } catch (error) {
    if (!board) {
      $('loading').replaceChildren(`${error.message} `,
        el('button', { class: 'linklike', type: 'button', onclick: load }, 'Try again'));
    }
    return;
  }

  $('loading').hidden = true;
  renderHead();
  renderAthletes();
  renderFeed();
  renderChart();
  renderWall();
}

setInterval(() => {
  if (document.visibilityState === 'visible') {
    load();
  }
}, REFRESH_MS);

document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && board) {
    load();
  }
});

let resizeTimer = null;
addEventListener('resize', () => {
  clearTimeout(resizeTimer);
  resizeTimer = setTimeout(() => board && renderChart(), 150);
});

// The end labels are measured in the page's face: draw again once it has loaded.
document.fonts?.ready.then(() => board && renderChart());

load();
