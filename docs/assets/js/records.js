// Records page: the biggest daily performances so far, from records() (supabase/schema.sql).
// One card per record: what it is, the number, who holds it and on which day, and the next two
// in small type. Then the whole group's biggest day and the date most people completed their
// day. Fetched again every minute while the page is open.

import { api } from './api.js';
import { ACTIVITIES, el, formatAmount, formatCount, plural, unitFor, zoneOf } from './ui.js';

const REFRESH_MS = 60000;

const $ = (id) => document.getElementById(id);

// "Sat, Dec 19".
function shortDate(iso) {
  const [y, m, d] = iso.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, d)).toLocaleDateString('en-US', {
    timeZone: 'UTC', weekday: 'short', month: 'short', day: 'numeric',
  });
}

// "Day 2 · Tue, Dec 8".
function dayOf(entry) {
  return `Day ${entry.day_number} · ${shortDate(entry.day)}`;
}

function times(value) {
  return `${Number(value).toFixed(2)}×`;
}

// The big number of a record and its unit, as two strings.
function headline(key, entry) {
  const value = Number(entry.value);
  const activity = ACTIVITIES.find((one) => one.key === key);
  switch (key) {
    case 'biggest_day':
      return [formatCount(value), value === 1 ? 'point' : 'points'];
    case 'miles':
      return [formatAmount(value), unitFor(activity, value)];
    case 'pushups':
    case 'situps':
      return [formatCount(value), activity.unit];
    case 'best_factor':
      return [times(value), 'their target'];
    case 'earliest_finish':
      return [entry.detail.time, zoneOf(entry.detail.tz).tag];
    case 'longest_streak':
      return [formatCount(value), value === 1 ? 'day' : 'days'];
    case 'duel_win':
      return [`${times(entry.detail.winner_factor)} to ${times(entry.detail.loser_factor)}`, ''];
    default:
      return [String(value), ''];
  }
}

// The short value of a runner-up: "458", "5 mi", "2.10×", "6:05 AM PT".
function brief(key, entry) {
  const value = Number(entry.value);
  switch (key) {
    case 'miles':
      return `${formatAmount(value)} mi`;
    case 'best_factor':
      return times(value);
    case 'earliest_finish':
      return `${entry.detail.time} ${zoneOf(entry.detail.tz).tag}`;
    case 'longest_streak':
      return plural(value, 'day', 'days');
    case 'duel_win':
      return `+${value.toFixed(2)}`;
    default:
      return formatCount(value);
  }
}

// Who holds it, and when: "Ann · Day 2 · Tue, Dec 8", "Cy beat Ann · Day 3 · ...".
function holder(key, entry) {
  if (key === 'longest_streak') {
    const { from, to } = entry.detail;
    return [el('b', {}, entry.name), ` · ${shortDate(from)} to ${shortDate(to)}`];
  }
  if (key === 'duel_win') {
    return [el('b', {}, entry.name), ` beat ${entry.detail.other} · ${dayOf(entry)}`];
  }
  return [el('b', {}, entry.name), ` · ${dayOf(entry)}`];
}

function card(record) {
  const [first, ...rest] = record.top;
  const parts = [el('p', { class: 'label' }, record.label)];
  if (!first) {
    parts.push(el('p', { class: 'small muted' }, 'Not set yet.'));
    return el('li', { class: 'record', 'data-key': record.key }, ...parts);
  }
  const [number, unit] = headline(record.key, first);
  parts.push(
    el('p', { class: 'record-value' }, el('b', { class: 'num' }, number),
      unit ? el('span', { class: 'record-unit' }, ` ${unit}`) : null),
    el('p', { class: 'record-who small' }, ...holder(record.key, first)));
  if (rest.length) {
    parts.push(el('p', { class: 'caption muted' }, 'Next: ',
      rest.map((entry) => `${entry.name} ${brief(record.key, entry)}`).join(' · ')));
  }
  return el('li', { class: 'record', 'data-key': record.key }, ...parts);
}

function render(data) {
  $('loading').hidden = true;
  $('records-section').hidden = false;
  $('records-list').replaceChildren(...data.records.map(card));

  const team = data.team || {};
  const lines = [];
  if (team.biggest_day) {
    lines.push(el('li', {}, el('span', { class: 'muted' }, 'Biggest day together'),
      el('span', {}, el('b', { class: 'num' }, formatCount(team.biggest_day.points)),
        ` points · ${dayOf(team.biggest_day)}`)));
  }
  if (team.most_finishers) {
    lines.push(el('li', {}, el('span', { class: 'muted' }, 'Most days completed on one date'),
      el('span', {}, el('b', { class: 'num' }, formatCount(team.most_finishers.count)),
        ` · ${dayOf(team.most_finishers)}`)));
  }
  $('records-team').hidden = lines.length === 0;
  $('records-team-list').replaceChildren(...lines);
}

let shown = false;

async function load() {
  try {
    const data = await api.records();
    shown = true;
    render(data);
  } catch (error) {
    if (!shown) {
      $('loading').replaceChildren(`${error.message} `,
        el('button', { class: 'linklike', type: 'button', onclick: load }, 'Try again'));
    }
  }
}

setInterval(() => {
  if (document.visibilityState === 'visible') {
    load();
  }
}, REFRESH_MS);

document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && shown) {
    load();
  }
});

load();
