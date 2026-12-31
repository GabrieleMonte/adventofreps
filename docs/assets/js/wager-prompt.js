// The final wager, where nobody can miss it: from December 30 until it locks, the check-in
// page asks on top of everything, on every visit, until the athlete sets a wager or says no.
// The answer is kept in the database, so it holds on all their devices. Both can still be
// changed under "Big moves" (moves.js) until it locks. The page loads this module on its own
// and works the same without it.

import { api } from './api.js';
import { amounts, share, wagerLock, wagerToAnswer } from './moves.js';
import { chosen, el, formatPoints } from './ui.js';

const LOOK_MS = 300;         // between two looks for a good moment to open
const TAP_GUARD_MS = 450;    // a tap this soon after it appears was meant for the page

const TYPING = 'textarea, select, input:not([type="checkbox"]):not([type="radio"])'
  + ':not([type="range"]):not([type="button"]):not([type="submit"])';

let ctx = null;              // { state(), token(), accept(newState), reload(), busy() }
let ui = null;               // { dialog, sheet }, built when first needed
let times = null;            // the choice picked, not saved yet
let answering = false;       // the answer is on its way
let problem = '';            // why the last try did not go through
let excused = false;         // closed after a failed try: asked again on the next visit
let shownAt = 0;             // performance.now() when it appeared
let lookTimer = 0;
let savedOverflow = '';

function build() {
  const sheet = el('div', { class: 'duel-sheet' });
  const dialog = el('dialog', {
    class: 'duel-prompt wager-prompt', 'aria-labelledby': 'wager-prompt-title',
    'aria-describedby': 'wager-prompt-text',
  }, sheet);
  // Only an answer closes it. A browser may close it anyway on a second Esc or the phone's
  // back gesture: it then opens again.
  dialog.addEventListener('cancel', (event) => event.preventDefault());
  dialog.addEventListener('close', () => {
    document.documentElement.style.overflow = savedOverflow;
    look();
  });
  document.body.append(dialog);
  ui = { dialog, sheet };
}

function button(attrs, text, action) {
  return el('button', {
    type: 'button',
    disabled: answering,
    ...attrs,
    onclick: () => {
      if (performance.now() - shownAt >= TAP_GUARD_MS) {
        action();
      }
    },
  }, text);
}

// What the choice means: the amounts to reach, and what is won or lost.
function stakeOf(o, w) {
  const about = w.settled ? '' : 'about ';
  return [
    el('p', {}, `${o.times} times your usual day: `, el('b', {}, amounts(o.goals)),
      ' on December 31, with a photo.',
      chosen(o.goals).length > 1 && ' You need all of them.'),
    el('dl', { class: 'stake' },
      el('div', {}, el('dt', {}, 'If you reach it'),
        el('dd', {}, `Win ${about}`, el('span', {}, formatPoints(o.amount)))),
      el('div', {}, el('dt', {}, 'If you do not'),
        el('dd', {}, `Lose ${about}`, el('span', {}, formatPoints(o.amount))))),
  ];
}

function draw() {
  const s = ctx.state();
  const w = s.wager;
  const lock = wagerLock(s);
  const picked = w.options.find((o) => o.times === times && o.fits) || null;
  const onDay = s.today > w.deadline;

  ui.sheet.replaceChildren(
    el('div', { class: 'duel-marks' },
      el('p', { class: 'label accent' }, 'Final wager'),
      el('p', { class: 'label' }, `Until ${lock}, your time`)),
    el('div', { class: 'duel-body' },
      el('h2', { id: 'wager-prompt-title', tabindex: '-1' }, 'Do you want to wager?'),
      el('div', { class: 'stack-s', id: 'wager-prompt-text' },
        !picked && el('p', {}, `Pick how many times your usual day you will do ${onDay ? 'today'
          : 'on December 31'}. Do it and win a share of your points. Miss it and lose the same.`),
        el('p', {}, 'Your usual day: ', el('b', {}, amounts(w.usual_day)), '.')),
      el('div', { class: 'chips', role: 'group', 'aria-label': 'How many times your usual day' },
        w.options.filter((o) => o.fits).map((o) => el('button', {
          class: 'chip', type: 'button', 'data-times': o.times,
          'aria-pressed': String(o.times === times),
          'aria-label': `${o.times} times, ${share(o.percent)} of your points`,
          disabled: answering,
          onclick: () => {
            times = o.times;
            problem = '';
            draw();
            ui.sheet.querySelector(`[data-times="${times}"]`).focus({ preventScroll: true });
            ui.dialog.scrollTop = ui.dialog.scrollHeight;    // what it means, above the buttons
          },
        }, el('b', {}, `${o.times}x`), el('span', {}, share(o.percent))))),
      el('div', { class: 'stack-s', 'aria-live': 'polite' }, picked && stakeOf(picked, w))),
    el('div', { class: 'duel-actions' },
      problem && el('p', { class: 'notice', role: 'alert' }, problem),
      el('div', { class: 'duel-choice' },
        button({ class: 'btn', disabled: answering || !picked },
          picked ? `Wager ${picked.times}x` : 'Pick one',
          () => answer(() => api.setWager(ctx.token(), times))),
        button({ class: 'btn ghost' }, 'No wager',
          () => answer(() => api.clearWager(ctx.token())))),
      problem && button({ class: 'linklike small duel-later' }, 'Close for now', () => {
        excused = true;
        ui.dialog.close();
      }),
      el('p', { class: 'small muted duel-final' },
        `You can change this under Big moves until ${lock}.`)));
}

// Saves the answer. The dialog closes once the database has it.
async function answer(call) {
  if (answering) {
    return;
  }
  answering = true;
  problem = '';
  draw();
  try {
    const newState = await call();
    answering = false;
    ctx.accept(newState);
  } catch (error) {
    answering = false;
    problem = error.message;
    if (error.code === 'wager_locked') {
      await ctx.reload();
    }
  }
  update();
}

function isTyping() {
  const node = document.activeElement;
  return Boolean(node && node.matches(TYPING) && node.getClientRects().length > 0);
}

function isTaken() {
  return document.visibilityState !== 'visible' || ctx.busy() || isTyping()
    || document.querySelector('dialog[open], .gab-overlay:not([hidden])') !== null;
}

function isAsking() {
  return !excused && wagerToAnswer(ctx.state());
}

// Opens as soon as nothing else has the screen.
function look() {
  clearTimeout(lookTimer);
  if (ui?.dialog.open || !isAsking()) {
    return;
  }
  if (isTaken()) {
    lookTimer = setTimeout(look, LOOK_MS);
    return;
  }
  if (!ui) {
    build();
  }
  draw();
  shownAt = performance.now();
  savedOverflow = document.documentElement.style.overflow;
  document.documentElement.style.overflow = 'hidden';
  ui.dialog.showModal();
  ui.dialog.scrollTop = 0;
  document.getElementById('wager-prompt-title').focus({ preventScroll: true });
}

// Call after every new state: opens, redraws or closes the question.
function update() {
  if (ui?.dialog.open && !answering) {
    if (isAsking()) {
      draw();
    } else {
      ui.dialog.close();
    }
  }
  look();
}

// `options`: state() and token() read the page's current values, accept(newState) takes a
// state returned by a call, reload() fetches a fresh one, busy() tells whether a call is in
// flight. Returns { update() }.
export function setupWagerPrompt(options) {
  ctx = options;
  if (typeof HTMLDialogElement !== 'function') {
    return { update() {} };    // an old browser: "Big moves" opens the wager by itself
  }
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState !== 'visible') {
      excused = false;
    } else {
      look();
    }
  });
  return { update };
}
