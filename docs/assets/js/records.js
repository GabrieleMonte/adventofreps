// Records page: the biggest daily performances so far, from records() (supabase/schema.sql).
// One card per record: what it is, the number, who holds it (both sides of a duel; the date for
// the records of the whole group) and on which day, and the next two in small type. Fetched
// again every minute while the page is open.

import { api, keptAnswer } from './api.js';
import {
  ACTIVITIES, el, formatAmount, formatCount, noteFresh, noteKept, noteNotUpdated, plural, unitFor,
  zoneOf,
} from './ui.js';

const REFRESH_MS = 60000;

const $ = (id) => document.getElementById(id);

// "Sat, Dec 19".
function shortDate(iso) {
  const [y, m, d] = iso.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, d)).toLocaleDateString('en-US', {
    timeZone: 'UTC', weekday: 'short', month: 'short', day: 'numeric',
  });
}

// "Dec 8".
function monthDay(iso) {
  const [y, m, d] = iso.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, d)).toLocaleDateString('en-US', {
    timeZone: 'UTC', month: 'short', day: 'numeric',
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
    case 'team_day':
      return [formatCount(value), value === 1 ? 'point' : 'points'];
    case 'team_finishers':
      return [formatCount(value), value === 1 ? 'person' : 'people'];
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
    case 'best_duel':
      return [times(value), 'on average'];
    default:
      return [String(value), ''];
  }
}

// A runner-up, in short: "Ann 458", "Ann 5 mi", "Cy beat Ann 1.49×", "Dec 8 with 4,100".
function runnerUp(key, entry) {
  const value = Number(entry.value);
  switch (key) {
    case 'miles':
      return `${entry.name} ${formatAmount(value)} mi`;
    case 'best_factor':
      return `${entry.name} ${times(value)}`;
    case 'earliest_finish':
      return `${entry.name} ${entry.detail.time} ${zoneOf(entry.detail.tz).tag}`;
    case 'longest_streak':
      return `${entry.name} ${plural(value, 'day', 'days')}`;
    case 'best_duel':
      return `${entry.name} beat ${entry.detail.other} ${times(value)}`;
    case 'team_day':
    case 'team_finishers':
      return `${monthDay(entry.day)} with ${formatCount(value)}`;
    default:
      return `${entry.name} ${formatCount(value)}`;
  }
}

// Who holds it, and when: "Ann · Day 2 · Tue, Dec 8", "Cy beat Ann, 1.99× to 1.00× · Day 3 ·
// ...", "Day 2 · Tue, Dec 8" for the whole group.
function holder(key, entry) {
  if (key === 'longest_streak') {
    const { from, to } = entry.detail;
    return [el('b', {}, entry.name), ` · ${shortDate(from)} to ${shortDate(to)}`];
  }
  if (key === 'best_duel') {
    const { other, winner_factor: won, loser_factor: lost } = entry.detail;
    return [el('b', {}, entry.name), ` beat ${other}, ${times(won)} to ${times(lost)}`,
      ` · ${dayOf(entry)}`];
  }
  if (key === 'team_day' || key === 'team_finishers') {
    return [el('b', {}, `Day ${entry.day_number}`), ` · ${shortDate(entry.day)}`];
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
      rest.map((entry) => runnerUp(record.key, entry)).join(' · ')));
  }
  return el('li', { class: 'record', 'data-key': record.key }, ...parts);
}

function render(data) {
  $('loading').hidden = true;
  $('records-section').hidden = false;
  $('records-list').replaceChildren(...data.records.map(card));
}

let shown = false;
let keptAt = null;           // while the records shown are kept from an earlier visit: when

async function load() {
  try {
    const data = await api.records();
    shown = true;
    keptAt = null;
    noteFresh();
    render(data);
  } catch (error) {
    if (keptAt !== null) {
      noteNotUpdated(keptAt);
    } else if (!shown) {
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

// The records from the last visit at once, while the fresh ones come.
const kept = keptAnswer('records');
if (kept) {
  try {
    render(kept.data);
    keptAt = kept.at;
    noteKept();
  } catch (error) {
    keptAt = null;
  }
}

load();
