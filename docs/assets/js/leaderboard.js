// Leaderboard: the ranked list, the big moves feed, the day-by-day chart (points or days) and
// the stories: a round picture for each athlete who posted on the header's day, then a tile
// for each other day. A tap plays them full screen (stories.js). Which stories this device
// has already shown is kept in its localStorage only.

import { api, keptAnswer, photoUrl, readToken, storedName } from './api.js';
import { artworkAt, cleanSong } from './songs.js';
import { openStories } from './stories.js';
import { findEpisode, loadEpisodes, playButton } from './radio-player.js';
import {
  ACTIVITIES, barWidth, chosen, describeProgress, describeShort, el, formatAmount, formatCount,
  formatDate, formatPoints, noteFresh, noteKept, noteNotUpdated, plural, unitFor, zoneOf,
  zoneTime,
} from './ui.js';

const REFRESH_MS = 60000;
const FEED_SHORT = 4;        // recent big moves shown before "Show all"
const SVG_NS = 'http://www.w3.org/2000/svg';

const SEEN_KEY = 'aor_seen_stories';   // localStorage: ["<public_id>:<YYYY-MM-DD>", ...]
const SEEN_DAYS = 10;        // days before the header's day that a seen story is remembered
const SEEN_MAX = 400;        // most entries kept, whatever their days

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
  // On a phone the plot stands upright and its margins and labels are a little smaller.
  phone: 480,                // px, chart width below which that applies
  phoneRatio: 0.86,          // width over height there (site.css has the same); else 1.618
  phoneFont: 13,
};

const $ = (id) => document.getElementById(id);
let board = null;

// The athlete whose line is highlighted. `undefined`: nobody chose, so the viewer's own
// line if this device knows their name. `null`: switched off. Otherwise a display name.
// Rows carry no identifier, so two athletes with one name are highlighted together; the
// viewer's own name is used only when nobody shares it.
let picked;
let openRow = null;          // public_id of the athlete whose row is open
let pinnedDay = null;        // the day a finger left the chart's cursor on
let touchedAt = -Infinity;   // when a finger last went down on the chart (performance.now)
let chartMode = 'points';    // the chart's measure: 'points' (the score) or 'days'
let feedAll = false;         // every recent big move is shown, not only the latest
let radioEpisodes = [];      // the radio episodes (radio_list()), for the finished duels

// The stories by day, newest day first: [{ day, day_number, title, items: [story] }], and
// the index of the header's day among them (-1 when it has none). See buildStories().
let stories = { days: [], today: -1 };
let seen = new Set();        // keys of the stories this device has shown
let openedFrom = null;       // data-opener of the control that opened the stories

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

  // On a duel day, a way to the duels page. A page cached from before it has no line.
  const duelsToday = b.phase === 'during' && Array.isArray(b.moves) ? b.moves
    .filter((move) => move.kind === 'duel' && move.day === b.today).length : 0;
  const duelsLine = $('duels-today');
  if (duelsLine) {
    duelsLine.firstElementChild.textContent = `${duelsToday === 1 ? 'One duel'
      : `${duelsToday} duels`} today. Follow ${duelsToday === 1 ? 'it' : 'them'} live`;
    duelsLine.hidden = duelsToday === 0;
  }
  $('head').hidden = false;
}

// The athlete's photo of their own day, or their initial. With a story on the header's day
// (else on their own day, which can differ by a few hours), it wears a ring and plays it.
function avatar(person) {
  const at = athleteStory(person);
  const face = person.photo_path
    ? el('img', {
      class: 'avatar', src: photoUrl(person.photo_path), loading: 'lazy', decoding: 'async',
      alt: at ? '' : `${person.name} today`,
    })
    : el('span', { class: 'avatar', 'aria-hidden': 'true' }, initial(person.name));
  if (!at) {
    return face;
  }

  const story = stories.days[at.day].items[at.item];
  const watched = seen.has(story.key);
  const key = `athlete:${person.public_id}`;
  return el('button', {
    class: `avatar-btn${watched ? ' seen' : ''}`, type: 'button', 'data-opener': key,
    'aria-label': `Watch ${person.name}'s story${watched ? ', seen' : ''}`,
    onclick: (event) => playStories(at.day, at.item, event.currentTarget, key),
  }, face);
}

// An athlete's own day number when it differs from the header's: a zone ahead of Central is
// already on the next day. Null for everyone else.
function ownDay(person) {
  const b = board;
  return Number.isInteger(person.day_number) && person.day_number >= 1
    && person.day_number <= b.total_days && person.day_number !== b.day_number
    ? person.day_number : null;
}

// "IT" next to the name of an athlete who is not on the header's clock, where there is room
// for it (an open row names every zone). Null for everyone else.
function zoneMark(person) {
  const zone = zoneOf(person.tz);
  return zone.tz === zoneOf(board.tz).tz ? null
    : el('span', { class: 'zone wide-only', title: zoneTime(zone.tz) }, zone.tag);
}

// The athlete's day in a few words, under the name: "Logged · +633", "Started · +61", "Not
// yet today", or with their own day when it is not the header's, "Not yet on day 11".
function todayLine(person) {
  const day = ownDay(person);
  const earned = person.score_today > 0 ? ` · +${formatCount(person.score_today)}` : '';
  const text = person.logged_today ? `Logged${day ? ` day ${day}` : ''}${earned}`
    : earned ? `Started${day ? ` day ${day}` : ''}${earned}`
      : day ? `Not yet on day ${day}` : 'Not yet today';
  return el('span', { class: `today num${person.logged_today ? ' yes' : ''}` }, text);
}

// "+1,348", or with a true minus sign when points were lost.
function signed(points) {
  return `${points > 0 ? '+' : '\u2212'}${formatCount(Math.abs(points))}`;
}

// The points of the athlete's final wager, + won or - lost, once the leaderboard has its
// result; otherwise 0. They are part of person.moves.
function wagerPoints(person) {
  const wager = Array.isArray(board.moves) ? board.moves
    .find((move) => move.kind === 'wager' && move.public_id === person.public_id) : null;
  return wager ? (wager.won ? 1 : -1) * wager.amount : 0;
}

// The final wager on its own line under the name, "Wager · +1,348": short, to fit a phone.
// Null without a result.
function wagerLine(person) {
  const points = wagerPoints(person);
  return points === 0 ? null
    : el('span', { class: `today num${points > 0 ? ' yes' : ''}` },
      `Wager · ${signed(points)}`);
}

// Today's work in an open row: "60 of 100 push-ups" and a hairline bar for each activity of
// the target, then "6 miles, extra" for work outside the target, which scores as well. Null
// when the database sends no progress.
function dayProgress(person) {
  if (!person.progress || typeof person.progress !== 'object') {
    return null;
  }
  const work = person.work_today && typeof person.work_today === 'object'
    ? person.work_today : person.progress;
  const targets = chosen(person).map((part) => {
    const done = work[part.key] ?? person.progress[part.key];
    return el('div', {},
      el('span', { class: 'num' }, describeProgress(part, done)),
      el('div', { class: 'bar', 'aria-hidden': 'true' },
        el('span', { style: `width: ${barWidth(done, part.value)}` })));
  });
  const extras = ACTIVITIES
    .filter((a) => (person[a.key] === null || person[a.key] === undefined)
      && Number(work[a.key]) > 0)
    .map((a) => el('div', {},
      el('span', { class: 'num' },
        `${formatAmount(work[a.key])} ${unitFor(a, work[a.key])}, extra`)));
  return el('div', { class: 'day-progress' }, ...targets, ...extras);
}

// What an open row adds: today against the target (else the target alone), the streak, the
// net points from big moves once there are any (the final wager apart), the zone, and the way
// to the athlete's line.
function rowDetail(person, onADay) {
  const today = onADay ? dayProgress(person) : null;
  const wager = wagerPoints(person);
  const moves = (Number(person.moves) || 0) - wager;
  const figures = [
    !today && ['Target', describeShort(person)],
    ['Streak', plural(person.streak, 'day', 'days')],
    moves !== 0 && [wager ? 'Heists and duels' : 'Big moves', `${signed(moves)} points`],
    wager !== 0 && ['Final wager', `${signed(wager)} points`],
    onADay && ['Time zone', zoneOf(person.tz).label],
  ].filter(Boolean);

  return el('div', { class: 'detail', id: `detail-${person.public_id}`, hidden: true },
    today,
    el('dl', { class: 'figures num' },
      figures.flatMap(([term, value]) => [el('dt', {}, term), el('dd', {}, value)])),
    el('a', { class: 'to-chart', href: '#chart-section' }, 'See the line in the chart'));
}

// Opens an athlete's row and follows their line in the chart, or closes it again. Closing
// someone else's row gives the accent back to the viewer's own line; closing one's own
// switches it off.
function toggleRow(person) {
  const closing = openRow === person.public_id;
  openRow = closing ? null : person.public_id;
  picked = !closing ? person.name : person.name === storedName() ? null : undefined;
  markRows();
  renderChart();
}

// A line or a name chosen on the chart: that athlete's line is highlighted, and a row left
// open for somebody else closes.
function pickOnChart(name) {
  picked = name;
  const open = board.athletes.find((person) => person.public_id === openRow);
  if (open && open.name !== name) {
    openRow = null;
  }
  markRows();
  renderChart();
}

function markRows() {
  const name = pickedName();
  for (const row of $('athletes').children) {
    const open = openRow !== null && row.dataset.id === openRow;
    row.classList.toggle('open', open);
    row.classList.toggle('picked', name !== null && row.dataset.name === name);
    row.querySelector('.pick')?.setAttribute('aria-expanded', String(open));
    const detail = row.querySelector('.detail');
    if (detail) {
      detail.hidden = !open;
    }
  }
}

function renderAthletes() {
  const b = board;
  const ranked = b.phase !== 'before';

  $('athletes-title').textContent = b.phase === 'before' ? 'Signed up'
    : b.phase === 'after' ? 'Final standings' : 'Standings';

  if ($('athletes-unit')) {
    $('athletes-unit').hidden = !ranked;
  }

  // The refresh every minute builds the rows again: the keyboard stays where it was.
  const focused = document.activeElement?.closest?.('#athletes .pick')?.closest('li').dataset.id;

  $('athletes').className = ranked ? 'board ranked' : 'board';
  $('athletes').replaceChildren(...b.athletes.map((person) => {
    if (!ranked) {
      return el('li', {}, avatar(person), el('div', { class: 'who' },
        el('div', { class: 'name' }, person.name),
        el('div', { class: 'what' }, describeShort(person))));
    }

    // "Today" is the athlete's own day, which may already be over when the header's is not.
    const onADay = b.phase === 'during' && person.day_number >= 1
      && person.day_number <= b.total_days;

    // The name is the keyboard control; a tap anywhere else on the row does the same.
    return el('li', {
      'data-id': person.public_id,
      'data-name': person.name,
      onclick: (event) => {
        if (!event.target.closest('button, .detail')) {
          toggleRow(person);
        }
      },
    },
    el('span', { class: 'rank num', 'aria-label': `Place ${person.rank}` }, `${person.rank}`),
    avatar(person),
    el('div', { class: 'who' },
      el('div', { class: 'name' },
        el('button', {
          class: 'pick', type: 'button', 'aria-expanded': 'false',
          'aria-controls': `detail-${person.public_id}`, onclick: () => toggleRow(person),
        }, person.name),
        onADay && zoneMark(person)),
      onADay && todayLine(person),
      wagerLine(person)),
    // Points first and large; then, quietly, the days done out of the days so far.
    el('div', { class: 'state num' },
      el('span', { class: 'points' }, formatCount(person.score),
        el('span', { class: 'visually-hidden' }, person.score === 1 ? ' point' : ' points')),
      el('span', { class: 'days' },
        `${person.points} of ${plural(possibleDays(person, b.total_days), 'day', 'days')}`)),
    el('span', { class: 'chevron', 'aria-hidden': 'true' }),
    rowDetail(person, onADay));
  }));
  markRows();
  if (focused) {
    $('athletes').querySelector(`[data-id="${CSS.escape(focused)}"] .pick`)
      ?.focus({ preventScroll: true });
  }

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
    return `${move.name} ${move.won ? 'won' : 'lost'} the final wager: `
      + `${formatPoints(move.amount)} on a goal of ${move.times} times their usual day.`;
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
  // The feed has the factors to two decimals only: a win by less than that says so.
  const close = factor(won) === factor(lost) ? ', by less than 0.01' : '';
  return `${move.winner} beat ${loser} in a duel: ${formatPoints(move.stake)}, `
    + `${factor(won)} to ${factor(lost)}${close}.`;
}

function moveItem(move) {
  const episode = move.kind === 'duel' && move.over && findEpisode(radioEpisodes, {
    day: move.day, ids: [move.challenger_id, move.opponent_id],
  });
  return el('li', {}, el('span', { class: 'move-when' }, moveWhen(move)), moveText(move),
    episode ? el('div', { class: 'move-radio' }, playButton(episode, { label: 'Radio' }))
      : null);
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

// The radio episodes, once: a play button joins each finished duel that has one.
loadEpisodes().then((list) => {
  radioEpisodes = list;
  if (list.length && board) {
    renderFeed();
  }
});

$('feed-more')?.addEventListener('click', () => {
  feedAll = !feedAll;
  renderFeed();
});

// ---------------------------------------------------------------------------------------
// Stories: today's circles, a tile for each other day, and what this device has seen
// ---------------------------------------------------------------------------------------

function initial(name) {
  return [...(name || '')][0] || '?';
}

// "Dec 10"
function shortDate(iso) {
  const [y, m, d] = iso.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, d))
    .toLocaleDateString('en-US', { timeZone: 'UTC', month: 'short', day: 'numeric' });
}

// The ISO day `count` days before `iso`.
function daysBefore(iso, count) {
  const [y, m, d] = iso.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, d - count)).toISOString().slice(0, 10);
}

// The oldest day whose seen stories are remembered, or null without a header's day.
function seenCutoff() {
  return typeof board?.today === 'string' ? daysBefore(board.today, SEEN_DAYS) : null;
}

// The stories this device has shown. A browser that refuses storage sees every story as new.
function readSeen() {
  try {
    const list = JSON.parse(localStorage.getItem(SEEN_KEY) || '[]');
    return new Set(Array.isArray(list)
      ? list.filter((key) => typeof key === 'string' && /:\d{4}-\d\d-\d\d$/.test(key)) : []);
  } catch (error) {
    return new Set();
  }
}

// Remembers a story as shown, and forgets those older than SEEN_DAYS (the key ends with its
// day), keeping at most SEEN_MAX.
function markSeen(key) {
  if (seen.has(key)) {
    return;
  }
  seen = readSeen();
  seen.add(key);
  const cutoff = seenCutoff();
  const kept = [...seen].filter((one) => !cutoff || one.slice(-10) >= cutoff).slice(-SEEN_MAX);
  seen = new Set(kept);
  try {
    localStorage.setItem(SEEN_KEY, JSON.stringify(kept));
  } catch (error) {
    // Storage full or refused: the rings forget on the next visit, nothing else changes.
  }
}

// One athlete's day as a story. `key` names it for the seen marks and the song player.
function storyOf(photo) {
  return {
    key: `${photo.public_id || photo.name}:${photo.day}`,
    who: photo.public_id || null,
    name: photo.name,
    image: photo.photo_path ? photoUrl(photo.photo_path) : null,
    note: photo.note || null,
    song: cleanSong(photo.song),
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

// Groups the days with a photo, a note or a song, newest day first, each newest post first.
// On the header's day the stories not yet seen here come first, as on Instagram, so its
// circles and the stories they play run in the same order.
function buildStories() {
  seen = readSeen();
  const byDay = new Map();
  for (const photo of Array.isArray(board.photos) ? board.photos : []) {
    if (!photo.photo_path && !photo.note && !cleanSong(photo.song)) {
      continue;
    }
    if (!byDay.has(photo.day)) {
      byDay.set(photo.day, {
        day: photo.day,
        day_number: photo.day_number,
        title: `Day ${photo.day_number} · ${formatDate(photo.day, false)}`,
        items: [],
      });
    }
    byDay.get(photo.day).items.push(storyOf(photo));
  }

  const days = [...byDay.values()];
  const today = board.phase === 'during' ? days.findIndex((g) => g.day === board.today) : -1;
  if (today >= 0) {
    const items = days[today].items;
    days[today].items = [
      ...items.filter((story) => !seen.has(story.key)),
      ...items.filter((story) => seen.has(story.key)),
    ];
  }
  stories = { days, today };
}

// Where an athlete's current story is, { day, item }, or null: on the header's day, else on
// their own day.
function athleteStory(person) {
  if (!person.public_id || board.phase !== 'during') {
    return null;
  }
  const find = (day) => {
    const item = day >= 0
      ? stories.days[day].items.findIndex((story) => story.who === person.public_id) : -1;
    return item >= 0 ? { day, item } : null;
  };
  return find(stories.today)
    || find(stories.days.findIndex((group) => group.day_number === person.day_number));
}

// Plays the stories from item `item` of day `day`, on through the days before it. `key` is
// the data-opener of the control, to give it the focus back once it has been redrawn.
function playStories(day, item, from, key) {
  openedFrom = key;
  openStories(stories.days, {
    day, item, from,
    onShow: (story) => markSeen(story.key),
    onClose: storiesClosed,
  });
}

// The rings follow what was just watched, without asking the database again.
function storiesClosed() {
  if (!board) {
    return;
  }
  buildStories();
  renderAthletes();
  renderStories();

  const back = openedFrom
    && document.querySelector(`[data-opener="${CSS.escape(openedFrom)}"]`);
  if (back && (!document.activeElement || document.activeElement === document.body)) {
    back.focus();
  }
  openedFrom = null;
}

// Left and right arrows (Home, End) move along a row of buttons; focus scrolls it.
function arrowKeys(row) {
  row.addEventListener('keydown', (event) => {
    const step = { ArrowRight: 1, ArrowLeft: -1, Home: -Infinity, End: Infinity }[event.key];
    const buttons = [...row.querySelectorAll('button')];
    const index = buttons.indexOf(document.activeElement);
    if (!step || index < 0) {
      return;
    }
    event.preventDefault();
    buttons[Math.max(0, Math.min(buttons.length - 1, index + step))].focus();
  });
}

// The section's parts, built here so that a page cached from before the stories (with its
// photo wall, or no section at all) gets them too. Null when the page has no <main>.
let storyUi = null;

function storyParts() {
  if (storyUi?.section.isConnected) {
    return storyUi;
  }
  let section = $('stories-section');
  if (!section) {
    section = el('section', { id: 'stories-section', class: 'stack-s', hidden: true });
    const wall = $('wall-section');
    const main = document.querySelector('main');
    if (wall) {
      wall.replaceWith(section);
    } else if (main) {
      main.append(section);
    } else {
      return null;
    }
  }

  // Today's circles have their own place, above the standings.
  const todaySection = el('section', {
    id: 'stories-today', class: 'stack-s', 'aria-labelledby': 'stories-today-title',
    hidden: true,
  });
  const standings = $('athletes-section');
  if (standings) {
    standings.before(todaySection);
  } else {
    section.before(todaySection);
  }

  const parts = {
    section,
    todaySection,
    tray: el('ul', { class: 'story-tray', 'aria-labelledby': 'stories-today-title' }),
    none: el('p', { class: 'small muted' }, 'No stories yet today.'),
    daysLabel: el('p', { class: 'label', id: 'story-days-label' }),
    days: el('ul', { class: 'story-days', 'aria-labelledby': 'story-days-label' }),
  };
  parts.daysBlock = el('div', { class: 'stack-s' }, parts.daysLabel, parts.days);
  section.setAttribute('aria-labelledby', 'stories-title');
  section.replaceChildren(el('h2', { id: 'stories-title' }, 'Stories'),
    parts.none, parts.daysBlock);
  todaySection.replaceChildren(
    el('p', { class: 'label', id: 'stories-today-title' }, 'Today’s stories'), parts.tray);
  arrowKeys(parts.tray);
  arrowKeys(parts.days);
  storyUi = parts;
  return parts;
}

// A circle on today's row: the photo, else the song's cover, else the initial on a card.
function storyCircle(story, index) {
  const letter = () => el('span', { class: 'story-thumb', 'aria-hidden': 'true' },
    initial(story.name));
  const source = story.image || (story.song ? artworkAt(story.song, 160) : null);
  const thumb = source
    ? el('img', {
      class: 'story-thumb', src: source, alt: '', loading: 'lazy', decoding: 'async',
      onerror: (event) => event.currentTarget.replaceWith(letter()),
    })
    : letter();

  const watched = seen.has(story.key);
  const key = `circle:${story.key}`;
  return el('li', {}, el('button', {
    class: `story-circle${watched ? ' seen' : ''}`, type: 'button', 'data-opener': key,
    'aria-label': `Watch ${story.name}'s story${watched ? ', seen' : ''}`,
    onclick: (event) => playStories(stories.today, index, event.currentTarget, key),
  },
  el('span', { class: 'story-ring', 'aria-hidden': 'true' }, thumb),
  el('span', { class: 'story-label', 'aria-hidden': 'true' }, story.name)));
}

// A tile for another day: its latest photo, else its latest note on a card, with the date
// and the number of stories. A dot while some of it is new here.
function dayTile(group, index) {
  const cover = group.items.find((story) => story.image);
  const note = group.items.find((story) => story.note)?.note;
  const plainFace = () => el('span', { class: 'story-day-note', 'aria-hidden': 'true' },
    note ? `“${note}”` : `Day ${group.day_number}`);
  const face = cover
    ? el('img', {
      class: 'story-day-cover', src: cover.image, alt: '', loading: 'lazy', decoding: 'async',
      onerror: (event) => event.currentTarget.replaceWith(plainFace()),
    })
    : plainFace();

  const count = group.items.length;
  const cutoff = seenCutoff();
  const fresh = (!cutoff || group.day >= cutoff)
    && group.items.some((story) => !seen.has(story.key));
  const date = formatDate(group.day, false);
  const label = count === 1 ? `Watch the story from ${date}`
    : `Watch the ${count} stories from ${date}`;
  const key = `day:${group.day}`;

  return el('li', {}, el('button', {
    class: 'story-day', type: 'button', 'data-opener': key,
    'aria-label': `${label}${fresh ? ', some new' : ''}`,
    onclick: (event) => playStories(index, 0, event.currentTarget, key),
  },
  face,
  fresh && el('span', { class: 'story-day-new', 'aria-hidden': 'true' }),
  el('span', { class: 'story-day-text', 'aria-hidden': 'true' },
    el('b', {}, shortDate(group.day)), plural(count, 'story', 'stories'))));
}

function renderStories() {
  const ui = storyParts();
  if (!ui) {
    return;
  }
  const { days, today } = stories;

  ui.tray.replaceChildren(...(today >= 0 ? days[today].items.map(storyCircle) : []));
  ui.todaySection.hidden = today < 0;
  ui.none.hidden = today >= 0 || board.phase !== 'during';

  // Every other day, newest first. During the challenge a zone ahead of Central can already
  // have stories on the next day.
  const others = days.map((group, index) => ({ group, index }))
    .filter(({ index }) => index !== today);
  const ahead = others.some(({ group }) => group.day > board.today);
  ui.daysLabel.textContent = board.phase !== 'during' ? 'Every day'
    : ahead ? 'Other days' : 'Earlier days';
  ui.days.replaceChildren(...others.map(({ group, index }) => dayTile(group, index)));
  ui.daysBlock.hidden = others.length === 0;

  ui.section.hidden = others.length === 0;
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

// The distance in px from (px, py) to the nearest stretch of a drawn line, `points` being
// its corners [[x, y], ...].
function distanceTo(points, px, py) {
  let least = Infinity;
  for (let index = 1; index < points.length; index += 1) {
    const [ax, ay] = points[index - 1];
    const [bx, by] = points[index];
    const dx = bx - ax;
    const dy = by - ay;
    const along = dx || dy ? ((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy) : 0;
    const t = Math.max(0, Math.min(1, along));
    least = Math.min(least, Math.hypot(px - ax - t * dx, py - ay - t * dy));
  }
  return least;
}

// "1,083 points", "3 days": a total in the chart's measure.
function totalText(value) {
  return chartMode === 'points' ? formatPoints(value) : plural(value, 'day', 'days');
}

// The value axis: its top and the step between labelled ticks. Days grow five at a time
// up to a perfect 25. Points grow in round steps (..., 250, 500, 1000, ...) with at most
// seven of them up to the first tick above the leader, never under 100, so the axis always
// clears the leader without leaving much of the panel empty.
function valueAxis(best, days) {
  if (chartMode === 'days') {
    const top = Math.min(days, Math.max(5, (Math.floor(best / 5) + 1) * 5));
    return { top, step: top <= 5 ? 1 : top <= 10 ? 2 : 5 };
  }

  const wanted = Math.max(best, 99) / 6.99;
  let step = 1;
  for (let power = 1; step < wanted; power *= 10) {
    step = [1, 2, 2.5, 5, 10].map((f) => f * power).find((s) => s >= wanted) || 10 * power;
  }
  return { top: (Math.floor(Math.max(best, 99) / step) + 1) * step, step };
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
  const phone = width < CHART.phone;
  const height = Math.round(width / (phone ? CHART.phoneRatio : 1.618));
  const tickFont = phone ? CHART.phoneFont : CHART.tickFont;
  const nameFont = phone ? CHART.phoneFont : CHART.nameFont;
  const labelFont = phone ? CHART.tickFont : CHART.labelFont;

  // Labels, measured in the page's own face (tick and name labels share one size). The
  // left margin widens for long tick labels such as "1,250", clear of the axis title.
  const pen = document.createElement('canvas').getContext('2d');
  pen.font = `${nameFont}px ${getComputedStyle(box).fontFamily}`;
  const measure = (text) => pen.measureText(text).width;

  const tickRoom = Math.ceil(measure(formatCount(yMax))) + 9 + (phone ? 22 : 30);
  const margin = phone ? { top: 8, right: 2, bottom: 42, left: tickRoom }
    : { top: 14, right: 12, bottom: 50, left: Math.max(58, tickRoom) };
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
  // Italy is on the next day before the header is: that day is named as theirs.
  const ahead = (day) => b.phase === 'during' && day > b.day_number;
  const lead = (day) => (day === 0 ? 'At the start'
    : ahead(day) ? `Day ${day} so far, for those already on it`
      : inProgress(day) ? `Day ${day} so far` : `After day ${day}`);

  const axisTitle = chartMode === 'points' ? 'Points' : 'Days';
  const described = chartMode === 'points' ? 'Points' : 'Days done';
  const root = svg('svg', {
    viewBox: `0 0 ${width} ${height}`, role: 'img', tabindex: 0,
    'aria-label': `${described} by day, one line per athlete. ${
      b.phase === 'during' ? 'Now' : 'At the end'}: ${lines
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
        'font-size': tickFont,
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
        'font-size': tickFont,
      }, formatCount(value)));
    }
  }
  root.append(ticks);

  root.append(svg('text', {
    ...text, x: margin.left + plotW / 2, y: height - 6, 'text-anchor': 'middle',
    'font-size': labelFont,
  }, 'Day'));
  root.append(svg('text', {
    ...text, x: labelFont - 2, y: margin.top + plotH / 2, 'text-anchor': 'middle',
    'font-size': labelFont,
    transform: `rotate(-90 ${labelFont - 2} ${margin.top + plotH / 2})`,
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
  const labels = svg('g', { 'font-size': nameFont, 'font-family': 'inherit' });
  const leaders = svg('g', {
    fill: 'none', stroke: CHART.muted, 'stroke-width': 1, 'stroke-opacity': 0.5,
  });
  // Labels stay clear of the frame: half a line of text inside its top, and above the
  // ticks at its bottom.
  const clear = nameFont / 2 + 2;
  const placed = placeLabels(ends, y(yMax) + clear, y(0) - clear - 5, CHART.nameGap);
  for (const group of placed) {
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

  // Everyone's total after a day, highest first: [{ name, value }].
  const totals = (day) => lines
    .map((line) => ({ name: line.name, value: valueAt(line.path, day) }))
    .filter((one) => one.value !== null)
    .sort((one, two) => two.value - one.value);

  // The readout under the title, two short lines at most: the day, who leads, and the
  // highlighted athlete. `day` null: where things stand now.
  const said = (day) => {
    const when = day === null ? (b.phase === 'during' ? 'Now' : 'At the end') : lead(day);
    if (day === 0) {
      return [`${when}: everyone on ${totalText(0)}.`];
    }
    const all = totals(day ?? lastDay);
    const first = all.filter((one) => one.value === all[0].value);
    const nodes = [`${when}: `, first.length > 2 ? `${first.length} athletes`
      : first.map((one) => one.name).join(' and '), ' ',
    el('b', { class: 'num' }, totalText(all[0].value))];
    const own = all.find((one) => one.name === mine);
    if (own && !first.includes(own)) {
      nodes.push(` · ${own.name} `, el('b', { class: 'num' }, totalText(own.value)));
    }
    return nodes;
  };

  // Every total on the same day, in the list that opens under the chart.
  const everyone = $('chart-all');
  const list = (day) => {
    if (!everyone) {
      return;
    }
    $('chart-all-title').textContent = day === null ? 'Every total now'
      : day === 0 ? 'Every total at the start' : `Every total, day ${day}`;
    everyone.replaceChildren(...totals(day ?? lastDay).map((one) => el('li', {
      class: one.name === mine ? 'picked' : null,
    }, el('button', {
      type: 'button', 'aria-pressed': String(one.name === mine),
      onclick: () => {
        pickOnChart(one.name);
        [...everyone.querySelectorAll('button')]
          .find((button) => button.firstChild.textContent === one.name)?.focus();
      },
    }, el('span', { class: 'who' }, one.name),
    el('b', { class: 'num' }, formatCount(one.value))))));
  };

  // A tap on a line or on a name at the line ends highlights that athlete. Where several
  // lines (or names in one label) meet, each tap moves on to the next of them.
  const corners = lines.filter((line) => line.path.length > 1).map((line) => ({
    name: line.name, points: line.path.map((p) => [x(p.day), y(p.value)]),
  }));
  const at = (event) => {
    const bounds = root.getBoundingClientRect();
    return [((event.clientX - bounds.left) / bounds.width) * width,
      ((event.clientY - bounds.top) / bounds.height) * height];
  };
  // The names under (px, py): a finger may land a little beside the text, up to halfway to
  // the next name above or below.
  const nameAt = (px, py, finger) => {
    const side = finger ? 14 : 6;
    const reach = finger ? Math.max(9, CHART.nameGap / 2 + 1) : 9;
    const near = placed
      .filter((group) => px >= labelX - side && px <= labelX + measure(group.label) + side)
      .map((group) => ({ group, gap: Math.abs(py - group.labelY) }))
      .filter((one) => one.gap <= reach)
      .sort((one, two) => one.gap - two.gap);
    return near.length ? near[0].group.names : null;
  };
  const pickable = (event, finger) => {
    const [px, py] = at(event);
    const named = nameAt(px, py, finger);
    if (named) {
      return named;
    }
    const slack = finger ? 18 : 10;
    const near = corners
      .map((line) => ({ name: line.name, gap: distanceTo(line.points, px, py) }))
      .filter((one) => one.gap <= slack);
    const least = Math.min(...near.map((one) => one.gap));
    return near.filter((one) => one.gap <= least + 1.5).map((one) => one.name);
  };
  const choose = (names, day) => {
    if (!names.length || (names.length === 1 && names[0] === mine)) {
      return;
    }
    pinnedDay = day;
    pickOnChart(names[(names.indexOf(mine) + 1) % names.length]);
  };

  // A finger picks when it lifts, from where it went down, unless it moved to scroll: the
  // browser's own click after a tap is not waited for (a phone may leave it out, or send it
  // to the chart drawn after the pick). A tap on a name leaves the day cursor where it was.
  let down = null;
  root.addEventListener('pointerdown', (event) => {
    if (event.pointerType === 'mouse') {
      return;
    }
    touchedAt = performance.now();
    const [px, py] = at(event);
    const named = nameAt(px, py, true);
    down = { x: event.clientX, y: event.clientY, names: pickable(event, true),
      day: named ? pinnedDay : dayAt(event), onName: Boolean(named) };
  });
  root.addEventListener('pointerup', (event) => {
    const tap = down;
    down = null;
    if (tap && Math.hypot(event.clientX - tap.x, event.clientY - tap.y) <= 10) {
      touchedAt = performance.now();
      choose(tap.names, tap.day);
    }
  });
  root.addEventListener('pointercancel', () => {
    down = null;
  });
  root.addEventListener('click', (event) => {
    if (performance.now() - touchedAt > 800) {
      choose(pickable(event, false), null);
    }
  });
  root.addEventListener('pointermove', (event) => {
    if (event.pointerType === 'mouse') {
      const names = pickable(event, false);
      root.style.cursor = names.length && !(names.length === 1 && names[0] === mine)
        ? 'pointer' : '';
    }
  });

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
    list(day);
  };
  const rest = () => {
    shownDay = null;
    cursor.setAttribute('visibility', 'hidden');
    dots.replaceChildren();
    readout.replaceChildren(...said(null));
    list(null);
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
    if (event.pointerType !== 'mouse' && nameAt(...at(event), true)) {
      return;
    }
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
    if (down?.onName) {
      return;
    }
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
  for (const day of [null, ...Array(lastDay + 1).keys()]) {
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

let keptAt = null;           // while the board shown is one kept from an earlier visit: when

async function load() {
  try {
    board = await api.leaderboard();
  } catch (error) {
    if (keptAt !== null) {
      noteNotUpdated(keptAt);
    } else if (!board) {
      $('loading').replaceChildren(`${error.message} `,
        el('button', { class: 'linklike', type: 'button', onclick: load }, 'Try again'));
    }
    return;
  }
  keptAt = null;
  noteFresh();
  draw();
}

function draw() {
  $('loading').hidden = true;
  buildStories();
  renderHead();
  renderAthletes();
  renderFeed();
  renderChart();
  renderStories();
}

// The board from the last visit at once, while the fresh one comes.
function drawKept() {
  const kept = keptAnswer('leaderboard');
  if (!kept) {
    return;
  }
  try {
    board = kept.data;
    keptAt = kept.at;
    draw();
    noteKept();
  } catch (error) {
    board = null;
    keptAt = null;
  }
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

drawKept();
load();

// Duel challenges to answer, when this device knows its athlete. Loaded on its own, so the
// leaderboard works the same if it is missing or fails.
import('./duel-prompt.js').then((module) => module.promptOnLeaderboard({ refresh: load }))
  .catch(() => {});
