// "What wins it": during a duel, what the athlete needs, as things stand, to pass the other
// side, from the plan in their own state (aor_duel_plan in supabase/schema.sql). One card,
// drawn the same in three places: under the duel's line in Big moves (moves.js), in the Duel
// day card at the top of the check-in page and on the athlete's own duel on the Duels page
// (duel-prompt.js). No plan (an older database, or outside the duel's window): no card.

import {
  ACTIVITIES, clockIn, el, factorPair, formatAmount, formatCount, unitFor,
} from './ui.js';

// The duels whose "More options" are open, so a card drawn again keeps them open.
const moreOpen = new Set();

// The other side's factor, with a third decimal when two would make it look level with the
// athlete's own. From the work and targets, exact; the rounded factors when they are missing.
function theirFactor(p) {
  const ratio = (work, target, rounded) => (target > 0 ? work / target : Number(rounded) || 0);
  return factorPair(ratio(p.their_work, p.their_target, p.their_factor),
    ratio(p.my_work, p.my_target, p.my_factor))[0];
}

function points(count) {
  return `${formatCount(count)} more ${count === 1 ? 'point' : 'points'}`;
}

// "1.7 miles", "97 push-ups": an amount of one activity, the free one in bold.
function planAmount(key, value, bold) {
  const activity = ACTIVITIES.find((a) => a.key === key);
  const text = `${key === 'miles' ? formatAmount(value) : formatCount(value)} `
    + unitFor(activity, value);
  return bold ? el('b', { class: 'num' }, text) : el('span', { class: 'num' }, text);
}

// One option of a plan, "0.5 miles + 70 push-ups", as a small chip.
function planOption(option) {
  const parts = [];
  for (const key of ['miles', 'pushups', 'situps']) {
    if (option[key]) {
      parts.push(parts.length ? ' + ' : '', planAmount(key, option[key], option.free === key));
    }
  }
  return el('li', { class: 'plan-chip' }, ...parts);
}

function chips(label, options) {
  return [el('p', { class: 'plan-label' }, label),
    el('ul', { class: 'plan-chips' }, ...options.map(planOption))];
}

// The headline alone: "Lane is at 3.59×. You need 89 more points (626 in total) by 11:00 PM."
// or "You lead: Ada needs 89 more points to pass you."
export function planHeadline(d, s) {
  const p = d.plan;
  const other = d.opponent.name;
  if (p.ahead) {
    return el('p', { class: 'plan-head' }, `You lead: ${other} needs `,
      el('b', {}, points(p.their_need)), ' to pass you.');
  }
  const where = p.level ? `${other} is level with you at ${theirFactor(p)}×. `
    : `${other} is at ${theirFactor(p)}×. `;
  return el('p', { class: 'plan-head' }, where, 'You need ', el('b', {}, points(p.need)),
    ` (${formatCount(p.goal)} in total) by ${clockIn(d.ends, s.tz)}.`);
}

// The card. `d` is a duel of the athlete's state with a plan, `s` their state. Options:
// id, the card's element id; title, a small label on top; compact, the mixes folded under
// "More options" (for the cards that are open by default).
export function renderPlan(d, s, { id = null, title = '', compact = false } = {}) {
  const p = d.plan;
  const other = d.opponent.name;
  const end = clockIn(d.ends, s.tz);
  const rows = [title && el('p', { class: 'label accent plan-title' }, title),
    planHeadline(d, s)];

  if (p.ahead) {
    const extras = [['pushups', 50], ['miles', 1], ['situps', 50]]
      .filter(([key]) => p.per_extra?.[key] != null);
    if (extras.length) {
      rows.push(el('p', { class: 'plan-label' }, 'To build your lead, per extra:'),
        el('ul', { class: 'plan-chips' }, ...extras.map(([key, amount]) =>
          el('li', { class: 'plan-chip' }, planAmount(key, amount, false),
            el('b', { class: 'num' }, ` +${formatCount(p.per_extra[key])}`)))));
    }
  } else {
    const quickest = p.quickest || [];
    const mixed = p.mixed || [];
    if (quickest.length) {
      rows.push(...chips('Quickest:', quickest));
    }
    if (mixed.length && compact) {
      const more = el('details', { class: 'plan-more', open: moreOpen.has(d.id) },
        el('summary', {}, 'More options'), ...chips('Or a mix:', mixed));
      more.addEventListener('toggle', () => {
        if (more.open) {
          moreOpen.add(d.id);
        } else {
          moreOpen.delete(d.id);
        }
      });
      rows.push(more);
    } else if (mixed.length) {
      rows.push(...chips('Or a mix:', mixed));
    }
    if (!quickest.length && !mixed.length) {
      rows.push(el('p', {}, 'Nothing that fits in what is left of your day gets there.'));
    }
  }

  rows.push(el('p', { class: 'plan-note' }, `As things stand: ${other} can keep logging `
    + `until ${end}. Duels count plain points.`));
  return el('div', { class: `plan-card${compact ? ' plan-open' : ''}`, id }, ...rows);
}
