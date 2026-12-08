// Today's progress on the check-in page: per activity, the count, a hairline bar, the
// quick-add buttons, an "Other amount" field and "Undo".

import {
  ACTIVITIES, ICONS, barWidth, chosen, el, formatAmount, formatValue, unitFor,
} from './ui.js';

// One-tap amounts. Miles move in tenths; push-ups and sit-ups are whole numbers.
const QUICK = { miles: [0.5, 1], pushups: [10, 25, 50], situps: [10, 25, 50] };

// The most the database takes in a single addition.
const MAX_AMOUNT = { miles: 100, pushups: 5000, situps: 5000 };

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
    return `Enter ${MAX_AMOUNT[activity.key]} ${activity.unit} or fewer at a time.`;
  }
  return '';
}

// Builds one row per chosen activity inside `list` (a <ul>).
//   compact: the calm version for a day that is already logged (name, bar and count on one
//            line; the buttons stay closed until update() is called with open: true).
//   onAdd(key, amount): called for every addition; resolves true when it was saved.
//   onUndo(): called by the "Undo" button.
// Returns { update(progress, { busy, open, undo }), fail(key, message), clearErrors() }.
export function buildProgress(list, commitment, { compact = false, onAdd, onUndo }) {
  const rows = new Map();
  list.replaceChildren();

  for (const part of chosen(commitment)) {
    const activity = ACTIVITIES.find((a) => a.key === part.key);
    const fieldId = `${list.id}-other-${part.key}`;

    const count = el('span', { class: 'progress-count num' });
    const fill = el('span', {});
    const meter = el('div', { class: 'progress-meter' },
      compact && el('span', { class: 'progress-name' }, activity.name),
      el('div', { class: 'bar', 'aria-hidden': 'true' }, fill),
      count);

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
      el('div', { class: 'progress-quick' }, quick, otherOpen), other, error, undo);

    list.append(el('li', {},
      !compact && el('div', { class: 'progress-head' },
        el('span', { html: ICONS[part.key] }).firstChild,
        el('span', { class: 'value' }, formatValue(part.value)),
        el('span', { class: 'unit' }, part.unit)),
      meter, controls));

    rows.set(part.key, {
      activity, target: part.value, count, fill, controls, error, undo, undoText,
      buttons: [...quick, otherOpen, addOther, undoButton],
    });
  }

  function update(progress, { busy = false, open = true, undo = null } = {}) {
    for (const [key, row] of rows) {
      const done = Number(progress[key] ?? 0);

      // Rewritten only when it changes, so a screen reader is not told the same count twice.
      const total = formatAmount(done);
      if (row.count.dataset.total !== total) {
        row.count.dataset.total = total;
        row.count.replaceChildren(el('b', {}, total), ` of ${formatValue(row.target)}`);
      }
      row.count.classList.toggle('reached', done >= row.target);
      row.fill.style.width = barWidth(done, row.target);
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

  return { update, fail, clearErrors };
}
