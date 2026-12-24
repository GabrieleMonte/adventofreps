// Duels page: every duel, followed tap by tap. One card per accepted duel of the chosen duel
// day: both sides' factor so far (their points of the day over their duel target, the more
// of their target day and their usual day; the higher wins the stake, the loser keeps their
// points), their miles, push-ups and sit-ups so far, and a race chart through the day.
// Pointing at a step of the chart (or tapping it) writes that one move beside it.
// The data comes from duel_tracker() (supabase/schema.sql) and is fetched again every minute.
// Times are on the viewer's clock when it is one of the five zones, else Central.
// On a device that knows its athlete, their own live duel also shows what wins it for them
// (duel-plan.js), from their state as duel-prompt.js fetches it; nobody else sees it.

import { api, keptAnswer, storedName, storedToken, withHints } from './api.js';
import { renderPlan } from './duel-plan.js';
import { findEpisode, loadEpisodes, playButton } from './radio-player.js';
import {
  ACTIVITIES, browserZone, clockIn, el, factorPair, formatAmount, formatDate, formatPoints,
  noteFresh,
  noteKept, noteNotUpdated, plural, unitFor, zoneOf, zoneTime,
} from './ui.js';

const SVG_NS = 'http://www.w3.org/2000/svg';
const ACCENT = '#d4ff3a';     // the challenger's colour: bar, line and marker
const INK = '#f3f1ea';        // the opponent's: the same, the line dashed
const MUTED = '#a7abb3';
const SURFACE = '#0c0e11';
const SAME_TAP_MS = 2000;     // changes of one side this close together read as one move
const REFRESH_MS = 60000;

const $ = (id) => document.getElementById(id);

let data = null;              // the last duel_tracker() answer
let fetchedAt = 0;            // Date.now() when it came, to move its clock on
let chosenDay = null;         // the duel day the viewer picked, or null for the default
let episodes = [];            // the radio episodes (radio_list()), for the finished duels
let me = null;                // the athlete's own state on a device that knows them, or null
let lastHints = null;         // the last answer of api.hints, kept in until fresh ones come
let duelPrompt = null;        // duel-prompt.js once loaded: { reload() }
const shownMoves = new Map(); // duel id -> the key of the move its chart is showing

// The database clock now, in ms.
function now() {
  return new Date(data.now).getTime() + (Date.now() - fetchedAt);
}

const zone = browserZone();

function clock(ms) {
  return new Date(ms).toLocaleTimeString('en-US', {
    timeZone: zone, hour: 'numeric', minute: '2-digit',
  });
}

// "6:05 PM", or "Fri 6:05 PM" on another date than the duel day.
function when(ms, day) {
  const date = new Date(ms).toLocaleDateString('en-CA', { timeZone: zone });
  if (date === day) {
    return clock(ms);
  }
  const weekday = new Date(ms).toLocaleDateString('en-US', { timeZone: zone, weekday: 'short' });
  return `${weekday} ${clock(ms)}`;
}

// "3h 12m", "45m": time left until `ms`.
function left(ms) {
  const minutes = Math.max(0, Math.ceil((ms - now()) / 60000));
  const hours = Math.floor(minutes / 60);
  return hours ? `${hours}h ${String(minutes % 60).padStart(2, '0')}m` : `${minutes}m`;
}

function factorOf(work, target) {
  return target > 0 ? work / target : 0;
}

function times(value) {
  return `${value.toFixed(2)}×`;
}

// -1: side 0 ahead, 1: side 1 ahead, 0: level. Exact, by cross-multiplying, as the database.
function leader(work, sides) {
  const a = work[0] * sides[1].target;
  const b = work[1] * sides[0].target;
  return a > b ? -1 : a < b ? 1 : 0;
}

// "+50 push-ups", "-0.5 miles".
function change(event) {
  const activity = ACTIVITIES.find((one) => one.key === event.activity);
  const amount = Number(event.amount);
  const sign = amount < 0 ? '−' : '+';
  return `${sign}${formatAmount(Math.abs(amount))} ${unitFor(activity, Math.abs(amount))}`;
}

// The play by play, oldest first: changes of one side a moment apart (an "I did it" raises
// every activity at once) are one move. Each move knows the score after it and whether the
// lead changed.
function moves(duel) {
  const list = [];
  for (const event of duel.events || []) {
    const at = new Date(event.at).getTime();
    const last = list[list.length - 1];
    if (last && last.side === event.side && at - last.at <= SAME_TAP_MS) {
      last.changes.push(change(event));
      last.work = event.work;
      continue;
    }
    list.push({ at, side: event.side, changes: [change(event)], work: event.work,
      key: `${event.side}:${at}` });
  }

  const work = [0, 0];
  let lead = 0;
  for (const move of list) {
    work[move.side] = move.work;
    move.factor = factorOf(move.work, duel.sides[move.side].target);
    const state = leader(work, duel.sides);
    move.note = state === lead ? null
      : state === 0 ? 'draws level'
        : (state === -1) === (move.side === 0) ? 'takes the lead' : 'loses the lead';
    lead = state;
  }
  return list;
}

// ---------------------------------------------------------------------------------------
// One duel
// ---------------------------------------------------------------------------------------

function sideState(duel, side) {
  const starts = new Date(side.starts).getTime();
  const ends = new Date(side.ends).getTime();
  const t = now();
  if (t < starts) {
    const weekday = new Date(starts).toLocaleDateString('en-US', { timeZone: zone,
      weekday: 'short' });
    return `starts ${weekday} ${clock(starts)}`;
  }
  if (t < ends) {
    return `${left(ends)} left`;
  }
  return 'day over';
}

function sideRow(duel, index, scale, ahead) {
  const side = duel.sides[index];
  const factor = factorOf(side.work, side.target);
  const shown = factorPair(...duel.sides.map((s) => factorOf(s.work, s.target)))[index];
  const fill = Math.min(1, factor / scale) * 100;
  return el('div', { class: `duel-side${ahead ? ' ahead' : ''}`, 'data-side': index },
    el('div', { class: 'duel-name' },
      el('span', { class: 'who' }, side.name),
      el('span', { class: 'caption muted' }, sideState(duel, side))),
    el('b', { class: 'num duel-score' }, duel.started ? `${shown}×` : ''),
    !duel.started ? null : el('div', { class: 'duel-bar', 'aria-hidden': 'true' },
      el('span', { class: 'fill', style: `width: ${fill}%` }),
      el('span', { class: 'goal', style: `left: ${(1 / scale) * 100}%` })),
    duel.started && side.done ? el('p', { class: 'caption duel-done' }, totals(side.done))
      : null);
}

// "2.5 miles · 120 push-ups · 0 sit-ups": a side's totals of the duel day so far.
function totals(done) {
  return ACTIVITIES.map((activity) => {
    const value = Number(done[activity.key] || 0);
    return `${formatAmount(value)} ${unitFor(activity, value)}`;
  }).join(' · ');
}

// One sentence on where the duel stands.
function verdict(duel) {
  const [a, b] = duel.sides;
  const fa = factorOf(a.work, a.target);
  const fb = factorOf(b.work, b.target);
  if (!duel.started) {
    return `${a.name} and ${b.name} duel for ${formatPoints(duel.stake)}.`;
  }
  if (duel.over) {
    if (!duel.winner_id) {
      return `A tie at ${times(fa)}. No points moved.`;
    }
    const won = duel.winner_id === a.public_id;
    const [winner, loser, high, low] = won ? [a, b, fa, fb] : [b, a, fb, fa];
    const [sh, sl] = factorPair(high, low);
    return `${winner.name} beat ${loser.name}, ${sh}× to ${sl}×: `
      + `${formatPoints(duel.stake)}.`;
  }
  const lead = leader([a.work, b.work], duel.sides);
  if (lead === 0) {
    return fa === 0 ? `Nothing logged yet. ${formatPoints(duel.stake)} at stake.`
      : `Level at ${times(fa)}. ${formatPoints(duel.stake)} at stake.`;
  }
  const [first, second, high, low] = lead < 0 ? [a, b, fa, fb] : [b, a, fb, fa];
  const [sh, sl] = factorPair(high, low);
  return `${first.name} leads ${second.name}, ${sh}× to ${sl}×. `
    + `${formatPoints(duel.stake)} at stake.`;
}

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

// Both factors through the duel day: a step at every move, flat in between, up to now (or
// to the end of that side's day). A dashed hairline marks 1.00×, the duel target.
function raceChart(duel, list, width) {
  const height = Math.round(Math.min(190, Math.max(130, width * 0.42)));
  const font = 13;
  const margin = { top: 10, right: 10, bottom: 24, left: 40 };
  const plotW = width - margin.left - margin.right;
  const plotH = height - margin.top - margin.bottom;

  const starts = duel.sides.map((side) => new Date(side.starts).getTime());
  const ends = duel.sides.map((side) => new Date(side.ends).getTime());
  const t0 = Math.min(...starts);
  const t1 = Math.max(...ends);
  const tNow = Math.min(now(), t1);

  const best = Math.max(1, ...duel.sides.map((side) => factorOf(side.work, side.target)),
    ...list.map((move) => move.factor));
  const top = Math.ceil(best * 1.1 * 2) / 2;
  const x = (t) => margin.left + ((t - t0) / (t1 - t0)) * plotW;
  const y = (f) => margin.top + plotH - (f / top) * plotH;

  const root = svg('svg', {
    viewBox: `0 0 ${width} ${height}`, class: 'duel-race', role: 'img',
    'aria-label': `Factors through the day. ${verdict(duel)}`,
  });
  const text = { fill: MUTED, 'font-family': 'inherit', 'font-size': font };

  // Value ticks every 0.5, times every 6 hours on the viewer's clock.
  for (let f = 0; f <= top + 1e-9; f += top > 2 ? 1 : 0.5) {
    const target = Math.abs(f - 1) < 1e-9;
    root.append(svg('line', {
      x1: margin.left, x2: margin.left + plotW, y1: y(f), y2: y(f), 'stroke-width': 1,
      ...(target ? { stroke: '#4a515c', 'stroke-dasharray': '4 3' } : { stroke: '#2a2f37' }),
    }));
    root.append(svg('text', { ...text, x: margin.left - 6, y: y(f) + 4, 'text-anchor': 'end' },
      `${f.toFixed(1)}×`));
  }

  // Times on whole hours of the viewer's clock, every 6 hours (4 on a short day). The five
  // zones are whole hours from UTC, so every whole UTC hour is a whole hour there too.
  const hour = 3600000;
  const every = t1 - t0 > 20 * hour ? 6 : 4;
  const hourOf = new Intl.DateTimeFormat('en-US', { timeZone: zone, hour: 'numeric',
    hourCycle: 'h23' });
  for (let tick = Math.ceil(t0 / hour) * hour; tick < t1; tick += hour) {
    if (Number(hourOf.format(tick)) % every !== 0 || tick - t0 < hour * 0.75) {
      continue;
    }
    root.append(svg('line', {
      x1: x(tick), x2: x(tick), y1: y(0), y2: y(0) - 4, stroke: MUTED, 'stroke-width': 1,
    }));
    root.append(svg('text', { ...text, x: x(tick), y: height - 6, 'text-anchor': 'middle' },
      clock(tick).replace(':00', '')));
  }
  root.append(svg('line', {
    x1: margin.left, x2: margin.left + plotW, y1: y(0), y2: y(0), stroke: MUTED,
    'stroke-width': 1,
  }));

  // Now, while the duel is on.
  if (!duel.over && now() < t1 && now() > t0) {
    root.append(svg('line', {
      x1: x(tNow), x2: x(tNow), y1: y(top), y2: y(0), stroke: MUTED, 'stroke-width': 1,
      'stroke-opacity': 0.6,
    }));
  }

  // Each side: from 0 at the start of their day, a step at each of their moves.
  duel.sides.forEach((side, index) => {
    const start = starts[index];
    const end = Math.min(tNow, ends[index]);
    if (end <= start) {
      return;
    }
    let f = 0;
    let d = `M${x(start)} ${y(0)}`;
    for (const move of list.filter((one) => one.side === index)) {
      d += ` L${x(move.at)} ${y(f)} L${x(move.at)} ${y(move.factor)}`;
      move.from = f;
      f = move.factor;
    }
    // The total as it stands, should a change have escaped the play by play.
    const final = factorOf(side.work, side.target);
    if (Math.abs(final - f) > 1e-9) {
      d += ` L${x(end)} ${y(f)} L${x(end)} ${y(final)}`;
      f = final;
    }
    d += ` L${x(end)} ${y(f)}`;
    const colour = index === 0 ? ACCENT : INK;
    root.append(svg('path', {
      d, fill: 'none', stroke: colour, 'stroke-width': 2, 'stroke-linejoin': 'round',
      'stroke-dasharray': index === 1 ? '5 3' : 'none',
    }));
    root.append(svg('circle', {
      cx: x(end), cy: y(f), r: 4, fill: colour, stroke: SURFACE, 'stroke-width': 2,
    }));
  });

  const steps = list.filter((move) => move.from !== undefined && move.at <= tNow);
  return withMoves(duel, root, steps, { width, height, margin, x, y });
}

// ---------------------------------------------------------------------------------------
// The move under the pointer: one at a time, written beside its step in the plot
// ---------------------------------------------------------------------------------------

const REACH = { mouse: 24, touch: 34 };   // how far from a step it still counts, in CSS px

function withMoves(duel, root, steps, frame) {
  const { width, height, margin, x, y } = frame;
  const mark = svg('g', { class: 'duel-mark', 'pointer-events': 'none' });
  root.append(mark);
  const note = el('div', { class: 'duel-tip', 'aria-live': 'polite', hidden: true });
  const box = el('div', { class: 'duel-chart' }, root, note);
  if (!steps.length) {
    return box;
  }
  box.tabIndex = 0;
  box.setAttribute('aria-label', 'Race chart. Use the arrow keys to read the moves.');

  function show(move) {
    if (!move) {
      shownMoves.delete(duel.id);
      mark.replaceChildren();
      note.hidden = true;
      return;
    }
    shownMoves.set(duel.id, move.key);
    const side = duel.sides[move.side];
    const colour = move.side === 0 ? ACCENT : INK;
    const px = x(move.at);
    const py = y(move.factor);
    mark.replaceChildren(
      svg('line', { x1: px, x2: px, y1: y(move.from), y2: py, stroke: colour,
        'stroke-width': 4, 'stroke-linecap': 'round' }),
      svg('circle', { cx: px, cy: py, r: 5, fill: SURFACE, stroke: colour,
        'stroke-width': 2 }));

    note.dataset.side = move.side;
    note.replaceChildren(
      el('span', {}, el('b', {}, side.name), ' ',
        el('span', { class: 'caption muted num' }, when(move.at, duel.day))),
      el('span', {}, `${move.changes.join(', ')} `,
        el('span', { class: 'caption muted' }, `→ ${times(move.factor)}`
          + (move.note ? `, ${move.note}` : ''))));
    note.hidden = false;

    // Beside the step, on the side with more room, and above it in the lower half of the
    // plot, below it in the upper half; never out of the plot.
    const scale = box.clientWidth / width || 1;
    const gap = 10;
    const plot = {
      left: margin.left * scale, right: (width - margin.right) * scale,
      top: margin.top * scale, bottom: (height - margin.bottom) * scale,
    };
    const at = { x: px * scale, y: py * scale };
    note.style.maxWidth = `${Math.min(250, (plot.right - plot.left) * 0.62)}px`;
    const w = note.offsetWidth;
    const h = note.offsetHeight;
    const right = at.x < (plot.left + plot.right) / 2;
    const below = at.y < (plot.top + plot.bottom) / 2;
    const left = right ? at.x + gap : at.x - gap - w;
    const top = below ? at.y + gap : at.y - gap - h;
    note.style.left = `${Math.max(plot.left, Math.min(plot.right - w, left))}px`;
    note.style.top = `${Math.max(plot.top, Math.min(plot.bottom - h, top))}px`;
  }

  // The step nearest the pointer, if it is within reach.
  function nearest(event, reach) {
    const rect = root.getBoundingClientRect();
    const scale = rect.width / width || 1;
    const vx = (event.clientX - rect.left) / scale;
    const vy = (event.clientY - rect.top) / scale;
    let best = null;
    let bestDistance = Infinity;
    for (const move of steps) {
      const top = Math.min(y(move.from), y(move.factor));
      const bottom = Math.max(y(move.from), y(move.factor));
      const dx = vx - x(move.at);
      const dy = vy < top ? top - vy : vy > bottom ? vy - bottom : 0;
      const distance = Math.hypot(dx, dy);
      if (distance < bestDistance) {
        best = move;
        bestDistance = distance;
      }
    }
    return bestDistance * scale <= reach ? best : null;
  }

  let pointer = 'mouse';
  root.addEventListener('pointerdown', (event) => {
    pointer = event.pointerType;
  });
  root.addEventListener('pointermove', (event) => {
    if (event.pointerType === 'mouse') {
      const move = nearest(event, REACH.mouse);
      root.style.cursor = move ? 'pointer' : '';
      show(move);
    }
  });
  root.addEventListener('pointerleave', (event) => {
    if (event.pointerType === 'mouse') {
      show(null);
    }
  });
  // A tap shows the move under it; tapping it again, or away from every step, hides it.
  root.addEventListener('click', (event) => {
    if (pointer === 'mouse') {
      return;
    }
    const move = nearest(event, REACH.touch);
    show(move && move.key !== shownMoves.get(duel.id) ? move : null);
  });
  box.addEventListener('keydown', (event) => {
    const order = [...steps].sort((a, b) => a.at - b.at);
    const index = order.findIndex((move) => move.key === shownMoves.get(duel.id));
    if (event.key === 'ArrowRight' || event.key === 'ArrowLeft') {
      const step = event.key === 'ArrowRight' ? 1 : -1;
      const next = index < 0 ? (step > 0 ? 0 : order.length - 1)
        : Math.max(0, Math.min(order.length - 1, index + step));
      show(order[next]);
      event.preventDefault();
    } else if (event.key === 'Escape') {
      show(null);
    }
  });
  box.addEventListener('focusout', () => {
    if (pointer === 'mouse' && !box.matches(':hover')) {
      show(null);
    }
  });

  // Shown before the page was drawn again (every minute): show it again once in the page.
  const kept = steps.find((move) => move.key === shownMoves.get(duel.id));
  if (kept) {
    requestAnimationFrame(() => show(kept));
  }
  return box;
}

// The hints (what wins their duel) for the athlete's state, asked for on their own so that a
// slow answer never holds the page up. Drawn in only if the state has not changed meanwhile.
async function addHints(state) {
  const token = storedToken();
  if (!state || !token) {
    return;
  }
  try {
    const hints = await api.hints(token);
    if (me === state) {
      lastHints = hints;
      me = withHints(state, hints);
      render();
    }
  } catch {
    // An older database, or too slow: no plan this time.
    lastHints = null;
  }
}

// The athlete's own side of a live duel, with its plan, when this device knows them.
function myDuel(duel) {
  const mine = (me?.duels || []).find((d) => d.id === duel.id);
  return mine && mine.plan && mine.status === 'accepted' && !mine.result ? mine : null;
}

function card(duel, width) {
  const live = duel.started && !duel.over;
  const list = moves(duel);
  const factors = duel.sides.map((side) => factorOf(side.work, side.target));
  const scale = Math.max(1, ...factors) * 1.08;
  const lead = duel.started ? leader(duel.sides.map((side) => side.work), duel.sides) : 0;
  const winner = duel.over && duel.winner_id;

  const status = !duel.started ? 'Coming up' : live ? 'Live' : 'Over';
  const head = el('div', { class: 'duel-head' },
    el('span', { class: `label${live ? ' accent' : ''}` }, status),
    el('span', { class: 'caption muted' },
      (duel.source === 'matchmaker' ? 'Matchmaker duel' : 'Duel')
      + (duel.window ? ` · ${clockIn(duel.window.starts, zone)} to `
        + `${clockIn(duel.window.ends, zone)}` : '')));

  const rows = el('div', { class: 'duel-sides' }, ...duel.sides.map((side, index) => sideRow(
    duel, index, scale,
    winner ? duel.winner_id === side.public_id : !duel.over && lead === (index === 0 ? -1 : 1))));

  const mine = live && myDuel(duel);
  const parts = [head,
    mine && renderPlan(mine, me, { id: `duel-plan-${duel.id}`, title: 'Your duel: what wins it',
      compact: true }),
    rows, el('p', { class: 'small duel-verdict' }, verdict(duel))].filter(Boolean);
  const episode = duel.over && findEpisode(episodes, { duelId: duel.id });
  if (episode) {
    parts.push(el('div', { class: 'duel-radio' }, playButton(episode, { label: 'Radio' })));
  }

  if (duel.started && duel.events === null) {
    parts.push(el('p', { class: 'caption muted' },
      'The race chart is kept for duels from December 19.'));
  } else if (duel.started) {
    parts.push(raceChart(duel, list, width));
  }
  return el('li', { class: `duel-match${live ? ' live' : ''}`, 'data-id': duel.id }, ...parts);
}

// ---------------------------------------------------------------------------------------
// The section
// ---------------------------------------------------------------------------------------

// The duel days, newest first: [{ day, day_number, duels, live, started, over }].
function duelDays() {
  const days = new Map();
  for (const duel of data.duels) {
    if (!days.has(duel.day)) {
      days.set(duel.day, { day: duel.day, day_number: duel.day_number, duels: [] });
    }
    days.get(duel.day).duels.push(duel);
  }
  for (const group of days.values()) {
    group.started = group.duels.some((duel) => duel.started);
    group.over = group.duels.every((duel) => duel.over);
    group.live = group.started && !group.over;
  }
  return [...days.values()].sort((a, b) => b.day.localeCompare(a.day));
}

// A live day first; else the next one if it starts within 12 hours; else the last one played;
// else the next one.
function defaultDay(days) {
  const live = days.find((group) => group.live);
  if (live) {
    return live.day;
  }
  const coming = days.filter((group) => !group.started);
  const next = coming[coming.length - 1];
  const soon = next && Math.min(...next.duels.flatMap((duel) => duel.sides
    .map((side) => new Date(side.starts).getTime()))) - now() < 12 * 3600000;
  const played = days.find((group) => group.started);
  return (soon || !played ? next : played).day;
}

// On a phone the days are one row that scrolls sideways: bring the chosen one into view,
// once each time the choice changes, so a refresh does not undo the athlete's own scrolling.
let centeredDay = null;

function centerChosen(picker, day) {
  const chosen = picker.querySelector('[aria-pressed="true"]');
  if (!chosen || day === centeredDay || picker.scrollWidth <= picker.clientWidth) {
    return;
  }
  centeredDay = day;
  picker.scrollLeft = chosen.offsetLeft - (picker.clientWidth - chosen.offsetWidth) / 2;
}

function render() {
  const section = $('duels-section');
  if (!data) {
    return;
  }
  $('loading').hidden = true;
  const days = duelDays();
  section.hidden = days.length === 0;
  $('duels-empty').hidden = days.length > 0;
  if (!days.length) {
    return;
  }
  if (!days.some((group) => group.day === chosenDay)) {
    chosenDay = null;
  }
  const day = chosenDay ?? defaultDay(days);
  const group = days.find((one) => one.day === day);

  $('duels-label').textContent = `Day ${group.day_number} · ${formatDate(group.day)}`;
  const count = plural(group.duels.length, 'duel', 'duels');
  $('duels-summary').textContent = group.live ? `${count}, live now.`
    : group.started ? `${count}, all over.` : `${count}, coming up.`;

  const picker = $('duel-days');
  picker.hidden = days.length < 2;
  picker.replaceChildren(...[...days].reverse().map((one) => el('button', {
    type: 'button', 'aria-pressed': String(one.day === day),
    onclick: () => {
      chosenDay = one.day;
      render();
    },
  }, `Day ${one.day_number}`)));
  centerChosen(picker, day);

  // The viewer's own duel first.
  const mine = storedName();
  const duels = [...group.duels].sort((a, b) => Number(b.sides.some((s) => s.name === mine))
    - Number(a.sides.some((s) => s.name === mine)));
  const width = Math.max(260, $('duel-list').clientWidth || section.clientWidth || 340);
  $('duel-list').replaceChildren(...duels.map((duel) => card(duel, width)));
  $('duels-zone').textContent = `Times in ${zoneTime(zoneOf(zone).tz)}`;
}

let keptAt = null;           // while the duels shown are kept from an earlier visit: when

async function load() {
  try {
    data = await api.duelTracker();
    fetchedAt = Date.now();
  } catch (error) {
    if (keptAt !== null) {
      noteNotUpdated(keptAt);
    } else if (!data) {
      $('loading').replaceChildren(`${error.message} `,
        el('button', { class: 'linklike', type: 'button', onclick: load }, 'Try again'));
    }
    return;
  }
  keptAt = null;
  noteFresh();
  render();
}

// The duels from the last visit at once, while the fresh ones come. Their clock moves on from
// when they came, as for a fresh answer.
function renderKept() {
  const kept = keptAnswer('duel_tracker');
  if (!kept) {
    return;
  }
  try {
    data = kept.data;
    fetchedAt = kept.at;
    keptAt = kept.at;
    render();
    noteKept();
  } catch (error) {
    data = null;
    keptAt = null;
  }
}

setInterval(() => {
  if (document.visibilityState === 'visible') {
    load();
    // The athlete's own state, for what wins it (on a visit, duel-prompt.js looks itself).
    duelPrompt?.reload();
  }
}, REFRESH_MS);

document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && data) {
    load();
  }
});

let resizeTimer = null;
addEventListener('resize', () => {
  clearTimeout(resizeTimer);
  resizeTimer = setTimeout(render, 150);
});

// The race charts measure the page's face: draw again once it has loaded.
document.fonts?.ready.then(render);

renderKept();
load();

// The radio episodes of the finished duels, once: a play button joins each one's card.
loadEpisodes().then((list) => {
  episodes = list;
  if (list.length) {
    render();
  }
});

// Duel challenges to answer, when this device knows its athlete, as on the leaderboard, and
// their state for what wins it.
import('./duel-prompt.js').then((module) => {
  duelPrompt = module.promptOnLeaderboard({
    refresh: load,
    onState: (state) => {
      me = state && withHints(state, lastHints);
      render();
      addHints(me);
    },
  });
}).catch(() => {});
