// Leaderboard: who is standing, who is out, the survival curve and the photo wall.

import { api, photoUrl, readToken } from './api.js';
import {
  barWidth, chosen, describeProgress, describeShort, el, formatDate, plural, zoneOf, zoneTime,
} from './ui.js';

const REFRESH_MS = 60000;
const SVG_NS = 'http://www.w3.org/2000/svg';

// Chart styling, after the paper-figure style: thin spines, inward ticks on all four
// sides, minor ticks, serif labels, a tab: colour for the curve.
const CHART = {
  curve: '#1f77b4',          // tab:blue
  ink: '#f3f1ea',
  muted: '#a7abb3',
  spine: 1,                  // px, the 0.55 pt axes
  line: 2.4,                 // px, the 1.3 pt line
  majorTick: 6,
  minorTick: 3.5,
  tickFont: 15,
  labelFont: 17,
};

const $ = (id) => document.getElementById(id);
let board = null;

// ---------------------------------------------------------------------------------------
// Header and lists
// ---------------------------------------------------------------------------------------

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
    $('head-count').textContent = `${b.remaining} of ${b.total} still standing.`;
  } else {
    $('head-label').textContent = 'Final result';
    $('head-title').textContent = `${plural(b.remaining, 'finisher', 'finishers')}`;
    $('head-count').textContent = `${b.remaining} of ${b.total} did all ${b.total_days} days.`;
  }

  $('head-zone').hidden = b.phase !== 'during';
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

function renderStanding() {
  const b = board;
  const during = b.phase === 'during';

  $('standing-title').textContent = b.phase === 'before' ? 'Signed up'
    : b.phase === 'after' ? 'Finishers' : 'Still standing';

  $('standing').replaceChildren(...b.standing.map((person) => {
    const state = el('div', { class: 'state' });
    if (b.phase !== 'before') {
      state.append(el('span', { class: 'streak' }, plural(person.streak, 'day', 'days')));
    }
    if (during) {
      state.append(el('span', { class: `today${person.logged_today ? ' yes' : ''}` },
        person.logged_today ? 'Logged today' : 'Not yet today'));
    }

    return el('li', {},
      avatar(person),
      el('div', { class: 'who' },
        el('div', { class: 'name' }, person.name, during && zoneMark(person)),
        el('div', { class: 'what' }, describeShort(person))),
      state,
      during && dayProgress(person));
  }));

  const empty = b.standing.length === 0;
  $('standing-empty').hidden = !empty;
  $('standing-empty').textContent = b.phase === 'before'
    ? 'Nobody yet. Be the first.' : 'Nobody is left standing.';
  $('standing-section').hidden = false;
}

function renderOut() {
  $('out').replaceChildren(...board.out.map((person) => el('li', {},
    el('div', { class: 'who' }, el('div', { class: 'name' }, person.name)),
    el('div', { class: 'state small' },
      `Day ${person.day_number} · ${formatDate(person.eliminated_on, false)}`))));
  $('out-section').hidden = board.out.length === 0;
}

// ---------------------------------------------------------------------------------------
// Photo wall and lightbox
// ---------------------------------------------------------------------------------------

function openPhoto(path, caption) {
  $('lightbox-img').src = photoUrl(path);
  $('lightbox-img').alt = caption;
  $('lightbox-caption').textContent = caption;
  $('lightbox').showModal();
}

$('lightbox').addEventListener('click', () => $('lightbox').close());

function renderWall() {
  const byDay = new Map();
  for (const photo of board.photos) {
    if (!byDay.has(photo.day)) {
      byDay.set(photo.day, []);
    }
    byDay.get(photo.day).push(photo);
  }

  $('wall').replaceChildren(...[...byDay.entries()].map(([day, photos]) => el('div',
    { class: 'wall-day' },
    el('p', { class: 'label' }, `Day ${photos[0].day_number} · ${formatDate(day, false)}`),
    el('div', { class: 'wall' }, photos.map((photo) => {
      const caption = `${photo.name} · day ${photo.day_number}`;
      return el('figure', {},
        el('button', { type: 'button', 'aria-label': `Open photo: ${caption}`,
          onclick: () => openPhoto(photo.photo_path, caption) },
        el('img', { src: photoUrl(photo.photo_path), loading: 'lazy', alt: caption })),
        el('figcaption', {}, caption));
    })))));

  $('wall-section').hidden = board.photos.length === 0;
}

// ---------------------------------------------------------------------------------------
// Survival curve: athletes standing after each finished day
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

// A "nice" major tick step that gives at most about six labelled ticks.
function tickStep(max) {
  for (const step of [1, 2, 5, 10, 20, 25, 50, 100]) {
    if (max / step <= 6) {
      return step;
    }
  }
  return 200;
}

function renderChart() {
  const curve = board.curve;
  const section = $('chart-section');
  section.hidden = curve.length < 2;
  if (curve.length < 2) {
    return;
  }

  const box = $('chart');
  const width = box.clientWidth;
  const height = Math.round(width / 1.618);
  const margin = { top: 10, right: 12, bottom: 50, left: 58 };
  const plotW = width - margin.left - margin.right;
  const plotH = height - margin.top - margin.bottom;

  const days = board.total_days;
  const yStep = tickStep(board.total);
  const yMax = Math.max(yStep, Math.ceil((board.total * 1.08) / yStep) * yStep);
  const yMinor = yStep === 1 ? 1 : yStep / (yStep % 5 === 0 ? 5 : 2);

  const x = (day) => margin.left + (day / days) * plotW;
  const y = (count) => margin.top + plotH - (count / yMax) * plotH;

  const root = svg('svg', {
    viewBox: `0 0 ${width} ${height}`, role: 'img',
    'aria-label': `Athletes standing after each day: ${curve
      .map((p) => `day ${p.day_number}, ${p.remaining}`).join('; ')}.`,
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
  for (let count = 0; count <= yMax + 1e-9; count += yMinor) {
    const major = Math.abs(count / yStep - Math.round(count / yStep)) < 1e-9;
    const size = major ? CHART.majorTick : CHART.minorTick;
    ticks.append(
      svg('line', { x1: x(0), x2: x(0) + size, y1: y(count), y2: y(count) }),
      svg('line', { x1: x(days), x2: x(days) - size, y1: y(count), y2: y(count) }));
    if (major) {
      root.append(svg('text', {
        ...text, x: x(0) - 9, y: y(count) + 5, 'text-anchor': 'end',
        'font-size': CHART.tickFont,
      }, `${Math.round(count)}`));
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
  }, 'Athletes standing'));

  // The curve: flat through each day, dropping at the day athletes fell.
  let path = `M${x(curve[0].day_number)} ${y(curve[0].remaining)}`;
  for (const point of curve.slice(1)) {
    path += ` H${x(point.day_number)} V${y(point.remaining)}`;
  }
  root.append(svg('path', {
    d: path, fill: 'none', stroke: CHART.curve, 'stroke-width': CHART.line,
    'stroke-linejoin': 'round', 'stroke-linecap': 'round',
  }));

  const last = curve[curve.length - 1];
  root.append(svg('circle', {
    cx: x(last.day_number), cy: y(last.remaining), r: 4.5, fill: CHART.curve,
    stroke: '#0c0e11', 'stroke-width': 2,
  }));
  root.append(svg('text', {
    ...text, x: x(last.day_number) + 9, y: y(last.remaining) - 9,
    'font-size': CHART.tickFont, 'font-weight': 700,
  }, `${last.remaining}`));

  // Frame drawn last so the curve never covers it.
  root.append(svg('rect', {
    x: x(0), y: y(yMax), width: plotW, height: plotH, fill: 'none', stroke: CHART.ink,
    'stroke-width': CHART.spine,
  }));

  // Hover or touch: a hairline on the nearest finished day and a one-line readout.
  const cursor = svg('line', {
    y1: y(yMax), y2: y(0), stroke: CHART.muted, 'stroke-width': 1, 'stroke-dasharray': '3 3',
    visibility: 'hidden',
  });
  const dot = svg('circle', {
    r: 4.5, fill: CHART.ink, stroke: '#0c0e11', 'stroke-width': 2, visibility: 'hidden',
  });
  const readout = $('chart-readout');
  const rest = `After day ${last.day_number}: ${last.remaining} standing.`;
  readout.textContent = rest;

  const hit = svg('rect', {
    x: x(0), y: y(yMax), width: plotW, height: plotH, fill: 'transparent',
  });
  const point = (event) => {
    const bounds = root.getBoundingClientRect();
    const px = ((event.clientX - bounds.left) / bounds.width) * width;
    const day = Math.round(((px - margin.left) / plotW) * days);
    const nearest = curve[Math.max(0, Math.min(curve.length - 1, day))];

    cursor.setAttribute('x1', x(nearest.day_number));
    cursor.setAttribute('x2', x(nearest.day_number));
    dot.setAttribute('cx', x(nearest.day_number));
    dot.setAttribute('cy', y(nearest.remaining));
    cursor.setAttribute('visibility', 'visible');
    dot.setAttribute('visibility', 'visible');
    readout.textContent = nearest.day_number === 0
      ? `At the start: ${nearest.remaining} athletes.`
      : `After day ${nearest.day_number}: ${nearest.remaining} standing.`;
  };
  hit.addEventListener('pointermove', point);
  hit.addEventListener('pointerdown', point);
  hit.addEventListener('pointerleave', () => {
    cursor.setAttribute('visibility', 'hidden');
    dot.setAttribute('visibility', 'hidden');
    readout.textContent = rest;
  });
  root.append(cursor, dot, hit);

  box.replaceChildren(root);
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
  renderStanding();
  renderOut();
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

load();
