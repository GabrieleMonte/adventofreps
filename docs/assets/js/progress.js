// Today's progress on the check-in page: per activity, the count of the target, a bar, the
// points it has earned today, the quick-add buttons, an "Other amount" field and "Undo".
// An activity outside the commitment is a row without a target: extra work, which scores.

import {
  ACTIVITIES, ICONS, barWidth, el, formatAmount, formatCount, formatPoints, formatValue, unitFor,
} from './ui.js';

// One-tap amounts. Miles move in tenths; push-ups and sit-ups are whole numbers.
const QUICK = { miles: [0.5, 1], pushups: [10, 25, 50], situps: [10, 25, 50] };

// The most the database takes in a single addition (also the most in one day).
const MAX_AMOUNT = { miles: 30, pushups: 2000, situps: 2000 };

// [{ key, value: null, unit }] for the activities that are NOT in the commitment.
export function extraParts(commitment) {
  return ACTIVITIES
    .filter((a) => commitment[a.key] === null || commitment[a.key] === undefined)
    .map((a) => ({ key: a.key, value: null, unit: a.unit }));
}

// Returns what is wrong with a typed amount, or '' when it can be sent.
function amountError(activity, text) {
  const amount = Number(text);

  if (text.trim() === '' || !Number.isFinite(amount) || amount === 0) {
    return 'Enter a number other than zero.';
  }
  if (activity.key === 'miles' && Math.abs(amount * 10 - Math.round(amount * 10)) > 1e-9) {
    return 'Miles go to one decimal, such as 1.5.';
  }
  if (activity.key !== 'miles' && !Number.isInteger(amount)) {
    return `Enter a whole number of ${activity.unit}.`;
  }
  if (Math.abs(amount) > MAX_AMOUNT[activity.key]) {
    return `Enter ${formatCount(MAX_AMOUNT[activity.key])} ${activity.unit} or fewer at a time.`;
  }
  return '';
}

// Builds one row per part inside `list` (a <ul>). `parts` come from chosen(commitment)
// (with a target) or extraParts(commitment) (value null: extra work, no target, no bar).
//   compact: the calm version for a day that is already logged (name, bar and count on one
//            line; the buttons stay closed until update() is called with open: true; an
//            extra row with nothing logged stays hidden until then).
//   onAdd(key, amount): called for every addition; resolves true when it was saved.
//   onUndo(): called by the "Undo" button.
// Returns { has(key), update(work, { busy, open, undo, points, doubled }), fail(key, message),
// clearErrors() }. `work` and `points` are { miles, pushups, situps }: today's totals and
// the points each activity has earned today. `doubled` is the key of the activity that
// scores double today (a theme day), or null; its row is marked "x2 today".
export function buildProgress(list, parts, { compact = false, onAdd, onUndo }) {
  const rows = new Map();
  list.replaceChildren();

  for (const part of parts) {
    const activity = ACTIVITIES.find((a) => a.key === part.key);
    const fieldId = `${list.id}-other-${part.key}`;
    const extra = part.value === null;

    const count = el('span', { class: 'progress-count num' });
    const fill = el('span', {});
    const points = el('span', { class: 'progress-points num' });
    const double = el('span', { class: 'progress-double', hidden: true }, 'x2 today');
    const bar = el('div', { class: `bar${extra ? ' none' : ''}`, 'aria-hidden': 'true' }, fill);
    const meter = compact
      ? el('div', { class: 'progress-meter' },
        el('span', { class: 'progress-name' }, activity.name, points, double), bar, count)
      : el('div', { class: 'progress-meter', hidden: extra }, bar);

    // "Other amount": a small number field. A negative number corrects a mistake.
    const input = el('input', {
      id: fieldId, type: 'number', step: part.key === 'miles' ? '0.1' : '1',
      autocomplete: 'off', placeholder: '0',
    });
    const addOther = el('button', { class: 'btn', type: 'submit' }, 'Add');
    const other = el('form', { class: 'progress-other', novalidate: true, hidden: true },
      el('div', { class: 'field' },
        el('label', { class: 'label', for: fieldId }, `Other amount, ${activity.unit}`),
        el('div', { class: 'progress-other-row' }, input, addOther),
        el('p', { class: 'hint' }, 'To fix a mistake, enter a negative number.')));

    const otherOpen = el('button', {
      class: 'btn ghost', type: 'button', 'aria-expanded': 'false',
      'aria-label': `Other amount of ${activity.unit}`,
    }, el('span', {}, 'Other', el('span', { class: 'wide-only' }, ' amount')));

    const setOtherOpen = (open) => {
      other.hidden = !open;
      otherOpen.setAttribute('aria-expanded', String(open));
      if (open) {
        input.focus();
      }
    };
    otherOpen.addEventListener('click', () => setOtherOpen(other.hidden));

    const quick = QUICK[part.key].map((amount) => el('button', {
      class: 'btn ghost num', type: 'button',
      'aria-label': `Add ${formatValue(amount)} ${unitFor(activity, amount)}`,
      onclick: () => onAdd(part.key, amount),
    }, `+${formatValue(amount)}`));

    const error = el('p', { class: 'notice', role: 'alert', hidden: true });
    const undoText = el('span', {});
    const undoButton = el('button', { class: 'linklike', type: 'button', onclick: onUndo },
      'Undo');
    const undo = el('p', { class: 'small muted progress-undo', hidden: true },
      undoText, ' ', undoButton);

    other.addEventListener('submit', async (event) => {
      event.preventDefault();
      const problem = amountError(activity, input.value);
      if (problem) {
        error.textContent = problem;
        error.hidden = false;
        input.focus();
        return;
      }
      if (await onAdd(part.key, Number(input.value))) {
        input.value = '';
        setOtherOpen(false);
      }
    });

    const controls = el('div', { class: 'progress-controls' },
      el('div', { class: 'progress-quick' }, quick, otherOpen),
      activity.note ? el('p', { class: 'small muted' }, activity.note) : null,
      other, error, undo);

    // "20 of 30 push-ups": the count carries the target and, in a row with a head, the unit.
    const head = compact ? null : el('div', { class: 'progress-head' },
      el('span', { html: ICONS[part.key] }).firstChild, count,
      el('span', { class: 'progress-earned' }, points, double));
    const item = el('li', {}, head, meter, controls);
    list.append(item);

    rows.set(part.key, {
      activity, target: part.value, unit: compact ? '' : ` ${part.unit}`, item, count, fill,
      points, double, controls, error, undo, undoText,
      buttons: [...quick, otherOpen, addOther, undoButton],
    });
  }

  function update(work, {
    busy = false, open = true, undo = null, points = null, doubled = null,
  } = {}) {
    for (const [key, row] of rows) {
      const done = Number(work[key] ?? 0);

      // Rewritten only when it changes, so a screen reader is not told the same count twice.
      const total = formatAmount(done);
      if (row.count.dataset.total !== total) {
        row.count.dataset.total = total;
        row.count.replaceChildren(el('b', {}, total), row.target === null
          ? ` ${unitFor(row.activity, done)}` : ` of ${formatValue(row.target)}${row.unit}`);
      }
      if (row.target !== null) {
        row.count.classList.toggle('reached', done >= row.target);
        row.fill.style.width = barWidth(done, row.target);
      }

      const earned = points ? formatPoints(points[key]) : '';
      if (row.points.textContent !== earned) {
        row.points.textContent = earned;
      }
      row.double.hidden = key !== doubled;

      // A calm, logged day lists extra work only once there is some.
      row.item.hidden = row.target === null && !open && done === 0;
      row.controls.hidden = !open;

      for (const button of row.buttons) {
        button.disabled = busy;
      }

      // "Undo" sits under the activity that the last change on this page was made to.
      const mine = undo && undo.key === key;
      row.undo.hidden = !mine;
      if (mine) {
        const amount = `${formatAmount(Math.abs(undo.amount))} ${
          unitFor(row.activity, Math.abs(undo.amount))}`;
        row.undoText.textContent = undo.amount > 0 ? `Added ${amount}.` : `Took off ${amount}.`;
      }
    }
  }

  function clearErrors() {
    for (const row of rows.values()) {
      row.error.hidden = true;
    }
  }

  function fail(key, message) {
    const row = rows.get(key) || rows.values().next().value;
    if (row) {
      row.error.textContent = message;
      row.error.hidden = false;
    }
  }

  return { has: (key) => rows.has(key), update, fail, clearErrors };
}
