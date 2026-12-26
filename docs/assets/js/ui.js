// Shared pieces: activity definitions, icons, wording, the commitment picker, small helpers.

// Thin-line pictograms, drawn for this site. They take the current text colour.
const SVG_OPEN = '<svg class="icon" viewBox="0 0 48 48" fill="none" stroke="currentColor" '
  + 'stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">';

export const ICONS = {
  miles: `${SVG_OPEN}<circle cx="31" cy="8.5" r="4"/><path d="M28 15 21.5 27"/>`
    + '<path d="M27 17.5l7.5 3.5 4.5-4.5"/><path d="M27 17.5l-7.5-1.5-4.5 5"/>'
    + '<path d="M21.5 27l8.5 4-2.5 9.5"/><path d="M21.5 27 15 33l-8-1.5"/>'
    + '<path d="M5 43.5h38" stroke-width="0.9"/></svg>',
  // Two small figures: a push-up, and a pull-up hanging from its bar.
  pushups: `${SVG_OPEN}<circle cx="24.5" cy="25.5" r="3"/><path d="M21 29 5 37.5"/>`
    + '<path d="M19 30v8.5"/><path d="M17 38.5h4"/><path d="M5 37.5v1"/>'
    + '<path d="M2 40.5h26" stroke-width="0.9"/>'
    + '<path d="M30 6h17"/><circle cx="38.5" cy="12" r="3"/>'
    + '<path d="M33 6v8l5.5 4.5L44 14V6"/><path d="M38.5 18.5V29"/>'
    + '<path d="M36 40.5 38.5 29 41 40.5"/></svg>',
  situps: `${SVG_OPEN}<circle cx="12" cy="16" r="4"/><path d="M22 36 14.5 20.5"/>`
    + '<path d="M22 36l9.5-11L40 36"/><path d="M16.5 24.5l11.5-1"/>'
    + '<path d="M4 38.5h40" stroke-width="0.9"/></svg>',
  camera: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" '
    + 'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
    + '<path d="M3 8.5a2 2 0 0 1 2-2h2.2l1.4-2h6.8l1.4 2H19a2 2 0 0 1 2 2V18a2 2 0 0 1-2 2H5'
    + 'a2 2 0 0 1-2-2z"/><circle cx="12" cy="13" r="3.6"/></svg>',
};

// Limits match the database rules in supabase/schema.sql. `note` is a hint shown under
// the buttons that log it: pull-ups go into the push-up total, one for one.
export const ACTIVITIES = [
  { key: 'miles', name: 'Run/walk', unit: 'miles', min: 1, max: 10, step: 0.5 },
  { key: 'pushups', name: 'Push-ups', unit: 'push-ups', min: 20, max: 500, step: 10,
    note: 'Pull-ups count too, same value.' },
  { key: 'situps', name: 'Sit-ups', unit: 'sit-ups', min: 50, max: 500, step: 10 },
];

// "1 mile", but "1.5 miles" and "2 miles".
export function unitFor(activity, value) {
  return activity.key === 'miles' && Number(value) === 1 ? 'mile' : activity.unit;
}

// The five time zones an athlete can be on. Names, labels and tags match the database.
export const ZONES = [
  { tz: 'America/New_York', label: 'Eastern', tag: 'ET', city: 'New York' },
  { tz: 'America/Chicago', label: 'Central', tag: 'CT', city: 'Chicago' },
  { tz: 'America/Denver', label: 'Mountain', tag: 'MT', city: 'Denver' },
  { tz: 'America/Los_Angeles', label: 'Pacific', tag: 'PT', city: 'Los Angeles' },
  { tz: 'Europe/Rome', label: 'Italy', tag: 'IT', city: 'Rome' },
];
export const DEFAULT_TZ = 'America/Chicago';

// The zone for an IANA name. Central when the name is missing or not one of the five.
export function zoneOf(tz) {
  return ZONES.find((zone) => zone.tz === tz) || ZONES.find((zone) => zone.tz === DEFAULT_TZ);
}

// How a deadline names its clock: "Central Time", "Italy time".
export function zoneTime(tz) {
  const zone = zoneOf(tz);
  return zone.tz === 'Europe/Rome' ? 'Italy time' : `${zone.label} Time`;
}

// A moment on one zone's clock: "6:00 AM", "9:30 PM", and "midnight" for 12:00 AM.
export function clockIn(iso, tz) {
  const text = new Date(iso).toLocaleTimeString('en-US', {
    timeZone: tz, hour: 'numeric', minute: '2-digit',
  });
  return text === '12:00 AM' ? 'midnight' : text;
}

// The browser's own zone if it is one of the five, otherwise Central.
export function browserZone() {
  try {
    const tz = Intl.DateTimeFormat().resolvedOptions().timeZone;
    return ZONES.some((zone) => zone.tz === tz) ? tz : DEFAULT_TZ;
  } catch (error) {
    return DEFAULT_TZ;
  }
}

// Small DOM builder. Text is always set as text, never as HTML.
export function el(tag, attrs = {}, ...children) {
  const node = document.createElement(tag);
  for (const [name, value] of Object.entries(attrs)) {
    if (value === false || value === null || value === undefined) {
      continue;
    }
    if (name === 'class') {
      node.className = value;
    } else if (name === 'html') {
      node.innerHTML = value;          // only ever used with the fixed ICONS above
    } else if (name.startsWith('on')) {
      node.addEventListener(name.slice(2), value);
    } else {
      node.setAttribute(name, value === true ? '' : value);
    }
  }
  for (const child of children.flat()) {
    if (child !== null && child !== undefined && child !== false) {
      node.append(child);
    }
  }
  return node;
}

export function formatValue(value) {
  return String(Number(value));
}

// A running total, to one decimal at most: 1.5, 60, 0.
export function formatAmount(value) {
  return String(Math.round(Number(value) * 10) / 10);
}

// "60 of 100 push-ups", "1.5 of 3 miles", for a { key, value, unit } from chosen().
export function describeProgress(part, done) {
  return `${formatAmount(done || 0)} of ${formatValue(part.value)} ${part.unit}`;
}

// Share of a target that is done, as a CSS width. Never more than the full bar.
export function barWidth(done, target) {
  const fraction = target > 0 ? Number(done || 0) / target : 0;
  return `${Math.max(0, Math.min(1, fraction)) * 100}%`;
}

// [{ key, value, unit }] for the activities that are switched on.
export function chosen(commitment) {
  return ACTIVITIES
    .filter((a) => commitment[a.key] !== null && commitment[a.key] !== undefined)
    .map((a) => ({
      key: a.key, value: Number(commitment[a.key]), unit: unitFor(a, commitment[a.key]),
    }));
}

function joinWords(parts) {
  if (parts.length <= 1) {
    return parts.join('');
  }
  return `${parts.slice(0, -1).join(', ')} and ${parts[parts.length - 1]}`;
}

// "3 miles, 100 push-ups and 200 sit-ups"
export function describe(commitment) {
  return joinWords(chosen(commitment).map((c) => `${formatValue(c.value)} ${c.unit}`));
}

// "3 mi · 100 push-ups" for the tight leaderboard rows
export function describeShort(commitment) {
  return chosen(commitment).map((c) => `${formatValue(c.value)} ${c.unit}`).join(' · ');
}

// 'YYYY-MM-DD' -> "Monday, December 7" (the date is a calendar day, so no time zone maths)
export function formatDate(iso, withWeekday = true) {
  const [y, m, d] = iso.split('-').map(Number);
  const options = { timeZone: 'UTC', month: 'long', day: 'numeric' };
  if (withWeekday) {
    options.weekday = 'long';
  }
  return new Date(Date.UTC(y, m - 1, d)).toLocaleDateString('en-US', options);
}

export function plural(count, one, many) {
  return `${count} ${count === 1 ? one : many}`;
}

// A whole number with a thousands separator: 1083 -> "1,083". Missing counts as 0.
export function formatCount(value) {
  return (Number(value) || 0).toLocaleString('en-US');
}

// Two duel factors as the pages write them: to two decimals, or to as many more (up to four)
// as it takes to tell them apart, so a lead never looks like a tie: 1.3145 and 1.3061 ->
// "1.314" and "1.306". An exact tie stays at two decimals.
export function factorPair(a, b) {
  const x = Number(a) || 0;
  const y = Number(b) || 0;
  let digits = 2;
  while (digits < 4 && x !== y && x.toFixed(digits) === y.toFixed(digits)) {
    digits += 1;
  }
  return [x.toFixed(digits), y.toFixed(digits)];
}

// "1 point", "1,083 points": the score, never a count of days.
export function formatPoints(value) {
  return `${formatCount(value)} ${Number(value) === 1 ? 'point' : 'points'}`;
}

// 1 -> "1st", 2 -> "2nd", 3 -> "3rd", 11 -> "11th", 22 -> "22nd"
export function ordinal(n) {
  const tens = n % 100;
  if (tens >= 11 && tens <= 13) {
    return `${n}th`;
  }
  return `${n}${['th', 'st', 'nd', 'rd'][n % 10] || 'th'}`;
}

// 18720 -> "5 h 12 min"
export function formatTimeLeft(seconds) {
  const s = Math.max(0, Math.floor(seconds));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  if (h > 0) {
    return `${h} h ${m} min`;
  }
  if (m > 0) {
    return `${m} min`;
  }
  return 'under a minute';
}

// Counts a number on screen from its current value to the target.
const tweens = new WeakMap();

export function animateNumber(node, target, step = 1, duration = 240) {
  const from = Number(node.dataset.value ?? target);
  cancelAnimationFrame(tweens.get(node));
  node.dataset.value = target;

  const reduced = matchMedia('(prefers-reduced-motion: reduce)').matches;
  if (reduced || from === target) {
    node.textContent = formatValue(target);
    return;
  }

  const start = performance.now();
  const frame = (now) => {
    const t = Math.min(1, (now - start) / duration);
    const eased = 1 - (1 - t) ** 3;
    const value = from + (target - from) * eased;
    node.textContent = formatValue(Math.round(value / step) * step);
    if (t < 1) {
      tweens.set(node, requestAnimationFrame(frame));
    }
  };
  tweens.set(node, requestAnimationFrame(frame));
}

// Builds the three activity cards (toggle + slider) inside `container`.
// `initial` is { miles, pushups, situps } with null for "off". Returns { get() }.
export function buildPicker(container, initial, onChange) {
  const state = {};
  container.replaceChildren();

  for (const activity of ACTIVITIES) {
    const start = initial[activity.key];
    const isOn = start !== null && start !== undefined;
    state[activity.key] = { on: isOn, value: isOn ? Number(start) : activity.min };

    const toggle = el('input', {
      type: 'checkbox', 'aria-label': `${activity.name}: on or off`, checked: isOn,
    });
    const value = el('span', { class: 'value' }, formatValue(state[activity.key].value));
    value.dataset.value = state[activity.key].value;

    const unit = el('span', { class: 'unit' },
      `${unitFor(activity, state[activity.key].value)} a day`);

    const slider = el('input', {
      type: 'range', min: activity.min, max: activity.max, step: activity.step,
      'aria-label': `${activity.name}: ${activity.unit} a day`, disabled: !isOn,
    });
    slider.value = state[activity.key].value;

    const card = el('article', { class: `activity${isOn ? ' on' : ''}` },
      el('div', { class: 'activity-head' },
        el('span', { html: ICONS[activity.key] }).firstChild,
        el('h3', {}, activity.name),
        el('label', { class: 'switch' }, toggle, el('span', { class: 'track' }))),
      el('div', { class: 'activity-value' }, value, unit),
      el('div', { class: 'activity-slider' }, slider,
        el('div', { class: 'ends' },
          el('span', {}, `${activity.min}`), el('span', {}, `${activity.max}`))));

    const paint = () => {
      const fraction = (slider.value - activity.min) / (activity.max - activity.min);
      slider.style.setProperty('--p', `${fraction * 100}%`);
    };

    const setOn = (on) => {
      state[activity.key].on = on;
      toggle.checked = on;
      slider.disabled = !on;
      card.classList.toggle('on', on);
      onChange(get());
    };

    toggle.addEventListener('change', () => setOn(toggle.checked));

    slider.addEventListener('input', () => {
      state[activity.key].value = Number(slider.value);
      paint();
      animateNumber(value, Number(slider.value), activity.step, 160);
      unit.textContent = `${unitFor(activity, slider.value)} a day`;
      onChange(get());
    });

    // Tapping anywhere on a card that is off switches it on.
    card.addEventListener('click', (event) => {
      if (!state[activity.key].on && !event.target.closest('.switch')) {
        setOn(true);
      }
    });

    paint();
    container.append(card);
  }

  function get() {
    const result = {};
    for (const activity of ACTIVITIES) {
      result[activity.key] = state[activity.key].on ? state[activity.key].value : null;
    }
    return result;
  }

  return { get };
}

// Fills `node` with "You are committing to 3 miles and 100 push-ups every day until
// December 31." (or a prompt when nothing is switched on). Returns true if valid.
export function writeSummary(node, commitment, lead = 'You are committing to') {
  const parts = chosen(commitment);
  node.replaceChildren();

  if (parts.length === 0) {
    node.append('Switch on at least one activity.');
    node.classList.add('muted');
    return false;
  }

  node.classList.remove('muted');
  node.append(`${lead} `);
  parts.forEach((part, index) => {
    if (index > 0) {
      node.append(index === parts.length - 1 ? ' and ' : ', ');
    }
    node.append(el('b', {}, `${formatValue(part.value)} ${part.unit}`));
  });
  node.append(' every day until December 31.');
  return true;
}

// The 5 x 5 advent calendar. `done` and `missed` are lists of day numbers (logged, and over
// without a log); days before `firstDay` (for someone who joined after the start) are not
// owed.
export function buildCalendar(container, {
  totalDays, done, today, missed = [], firstDay = 1,
}) {
  const doneSet = new Set(done);
  const missedSet = new Set(missed);
  container.replaceChildren();

  for (let day = 1; day <= totalDays; day += 1) {
    let cls = 'day';
    let label = `Day ${day}`;
    if (doneSet.has(day)) {
      cls += ' done';
      label += ': done';
    } else if (day < firstDay) {
      cls += ' skip';
      label += ': before you joined';
    } else if (missedSet.has(day)) {
      cls += ' missed';
      label += ': missed';
    } else if (day === today) {
      cls += ' today';
      label += ': today';
    }
    container.append(el('div', { class: cls, 'aria-label': label, role: 'listitem' }, `${day}`));
  }
}

// A small note while a page shows the answer kept from an earlier visit: "Updating…" once the
// fresh one is slow to come, or, if it does not come, the time the kept one is from:
// "Not updated · as of 9:03 PM".
let keptNote = null;
let keptTimer = null;

function showKeptNote(text) {
  if (!keptNote) {
    keptNote = el('p', { class: 'kept-note', role: 'status' });
    document.body.append(keptNote);
  }
  keptNote.textContent = text;
}

export function noteKept() {
  clearTimeout(keptTimer);
  keptTimer = setTimeout(() => showKeptNote('Updating…'), 700);
}

export function noteFresh() {
  clearTimeout(keptTimer);
  keptNote?.remove();
  keptNote = null;
}

export function noteNotUpdated(at) {
  clearTimeout(keptTimer);
  const time = new Date(at).toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' });
  showKeptNote(`Not updated · as of ${time}`);
}
