// Duels, where nobody can miss them. On top of the page: each challenge and each proposal of
// the Matchmaker to answer, what became of the athlete's own challenges and of the proposals
// they accepted (told once) and the first look at a duel day. At the top of the check-in
// page: a banner while an answer is due, a card on the day of a duel (with what wins it,
// duel-plan.js, while the duel is on) and a quiet line the day before. The list under "Big
// moves" (moves.js) stays as it is. The pages load this module on their own and work the
// same without it.

import { api, storedToken } from './api.js';
import { renderPlan } from './duel-plan.js';
import { duelFactor, duelHours } from './moves.js';
import { el, formatDate, formatPoints, plural, zoneTime } from './ui.js';

const LOOK_MS = 300;         // between two looks for a good moment to open
const QUIET_MS = 800;        // nothing else open and no touch for this long before opening
const TAP_GUARD_MS = 450;    // a tap this soon after a step appears was meant for the last one
const AWAY_MS = 30 * 60000;  // away for this long: the next look at the page is a new visit

const TOLD_KEY = 'aor_duel_told';     // localStorage: ["answer:<duel id>", "today:<duel id>"]
const TOLD_MAX = 200;        // most entries kept
const LATER_KEY = 'aor_duel_later';   // sessionStorage: when "Decide later" was last tapped

// The codes that mean a challenge can no longer be answered.
const CLOSED_CODES = ['not_pending', 'too_late', 'unknown_duel', 'busy_day'];

const TYPING = 'textarea, select, input:not([type="checkbox"]):not([type="radio"])'
  + ':not([type="range"]):not([type="button"]):not([type="submit"])';

const CAN_PROMPT = typeof HTMLDialogElement === 'function';

let ctx = null;              // { state(), token(), accept(newState), reload(), busy(), top }
let ui = null;               // { dialog, sheet }, built when first needed
let top = null;              // the banner and the cards at the top of the check-in page
let view = null;             // what the prompt shows: { kind: ask | news | today | said, duel }
let shownAt = 0;             // performance.now() when that step appeared
let answering = false;       // an answer is on its way
let hushed = false;          // "Decide later": only a new challenge opens the prompt again
let awaySince = 0;           // Date.now() when the page was last hidden
let lookTimer = 0;
let lastTouch = -Infinity;   // performance.now() of the last tap or key
let lastTaken = -Infinity;   // performance.now() when something else last had the screen
let savedOverflow = '';

const later = new Set();     // challenges put off during this visit
const answered = new Set();  // challenges settled here: a slower reply never brings them back
const told = new Set(readTold());

// ---------------------------------------------------------------------------------------
// What this device remembers
// ---------------------------------------------------------------------------------------

function readTold() {
  try {
    const list = JSON.parse(localStorage.getItem(TOLD_KEY));
    return Array.isArray(list) ? list : [];
  } catch (error) {
    return [];
  }
}

function rememberTold(keys) {
  for (const key of keys) {
    told.add(key);
  }
  try {
    localStorage.setItem(TOLD_KEY, JSON.stringify([...told].slice(-TOLD_MAX)));
  } catch (error) {
    // Private browsing: told again on the next visit.
  }
}

function rememberLater() {
  try {
    sessionStorage.setItem(LATER_KEY, String(Date.now()));
  } catch (error) {
    // The other page asks once more.
  }
}

function saidLaterRecently() {
  try {
    return Date.now() - Number(sessionStorage.getItem(LATER_KEY)) < AWAY_MS;
  } catch (error) {
    return false;
  }
}

// ---------------------------------------------------------------------------------------
// The duels that matter now, from the athlete's state
// ---------------------------------------------------------------------------------------

// 'YYYY-MM-DD' of the day after.
function dayAfter(iso) {
  const date = new Date(`${iso}T12:00:00Z`);
  date.setUTCDate(date.getUTCDate() + 1);
  return date.toISOString().slice(0, 10);
}

// What is still to answer: the challenges, then the proposals of the Matchmaker, each
// soonest first. A challenge names its challenger, a proposal its opponent.
function toAnswer(s) {
  return [...(s.incoming_duels || []), ...(s.duel_proposals || []).filter((d) => !d.accepted)]
    .filter((d) => !answered.has(d.id) && d.answer_by >= s.today);
}

function isProposal(duel) {
  return !duel.challenger;
}

function otherName(duel) {
  return (duel.challenger || duel.opponent).name;
}

// The accepted duel on this day, if any: there is one a day at most.
function duelOn(s, day) {
  return (s.duels || []).find((d) => d.status === 'accepted' && !d.result && d.day === day)
    || null;
}

// An accepted proposal that came to nothing: the other side said no or did not answer, or
// another duel was agreed for that day. A challenge can only end in the last way.
function isOff(d) {
  return d.source === 'matchmaker'
    ? d.said_yes && ['cancelled', 'expired'].includes(d.status) : Boolean(d.closed);
}

// Answers to the athlete's own challenges, and the end of the proposals they accepted, that
// this device has not told yet. A duel that is on today has its own step.
function news(s) {
  return (s.duels || []).filter((d) => !told.has(`answer:${d.id}`)
    && (d.role === 'challenger' || d.source === 'matchmaker')
    && ((d.status === 'accepted' && d.day > s.today)
      || (d.status === 'declined' && d.role === 'challenger' && d.day >= s.today)
      || (isOff(d) && d.day >= s.today)));
}

// The next step to show, or null.
function nextStep() {
  const s = ctx.state();
  if (!s) {
    return null;
  }
  const duel = toAnswer(s).find((d) => !later.has(d.id));
  if (duel) {
    return { kind: 'ask', duel };
  }
  if (hushed) {
    return null;
  }
  const answers = news(s);
  if (answers.length > 0) {
    return { kind: 'news', duels: answers };
  }
  const today = top ? duelOn(s, s.today) : null;
  return today && !told.has(`today:${today.id}`) ? { kind: 'today', duel: today } : null;
}

// ---------------------------------------------------------------------------------------
// The prompt: one dialog, filled again for each step
// ---------------------------------------------------------------------------------------

function build() {
  const sheet = el('div', { class: 'duel-sheet' });
  const dialog = el('dialog', {
    class: 'duel-prompt', 'aria-labelledby': 'duel-prompt-title',
    'aria-describedby': 'duel-prompt-text',
  }, sheet);
  dialog.addEventListener('close', () => {
    if (!dialog.open) {
      leave();
    }
  });
  document.body.append(dialog);
  ui = { dialog, sheet };
}

// A button of the prompt. A tap left over from the step before does nothing.
function stepButton(attrs, text, action) {
  return el('button', {
    type: 'button',
    ...attrs,
    onclick: (event) => {
      if (performance.now() - shownAt >= TAP_GUARD_MS) {
        action(event);
      }
    },
  }, text);
}

// Puts a step on screen: a small label, the title, the text, then the buttons.
function present(step, { label, note = '', title, text, facts = null, actions }) {
  if (!ui) {
    build();
  }
  const heading = el('h2', { id: 'duel-prompt-title', tabindex: '-1' }, title);
  ui.sheet.replaceChildren(
    el('div', { class: 'duel-marks' },
      el('p', { class: 'label accent' }, label),
      note && el('p', { class: 'label' }, note)),
    el('div', { class: 'duel-body' }, heading,
      el('div', { id: 'duel-prompt-text' }, facts, text)),
    el('div', { class: 'duel-actions' }, actions));

  view = step;
  shownAt = performance.now();
  if (!ui.dialog.open) {
    savedOverflow = document.documentElement.style.overflow;
    document.documentElement.style.overflow = 'hidden';
    ui.dialog.showModal();
  }
  ui.dialog.scrollTop = 0;
  heading.focus({ preventScroll: true });
}

function factList(rows) {
  return el('dl', { class: 'duel-facts' }, rows.map(([name, value]) => el('div', {},
    el('dt', {}, name), el('dd', {}, value))));
}

// "Done", or the way to the next step when there is one.
function onward() {
  const next = nextStep();
  const isChallenge = next && next.kind === 'ask' && !isProposal(next.duel);
  const text = isChallenge ? 'Next challenge' : next ? 'Next' : 'Done';
  return stepButton({ class: 'btn block' }, text, () => {
    const step = nextStep();
    if (step) {
      show(step);
    } else {
      leave();
    }
  });
}

function show(step) {
  if (step.kind === 'ask') {
    showChallenge(step);
  } else if (step.kind === 'news') {
    showNews(step);
  } else {
    showToday(step);
  }
}

// A challenge or a proposal to answer. One tap on either button answers it.
function showChallenge(step) {
  const s = ctx.state();
  const d = step.duel;
  const proposed = isProposal(d);
  const waiting = toAnswer(s).length;
  const isTomorrow = d.day === dayAfter(s.today);

  present(step, {
    label: proposed ? 'The Matchmaker' : 'Duel challenge',
    note: waiting > 1 ? `${waiting} to answer` : '',
    title: proposed ? `${s.name}, you against ${otherName(d)} ${onDay(d, s)}.`
      : `${otherName(d)} challenges you to a duel.`,
    facts: [proposed && d.other_accepted
      && el('p', { class: 'duel-yes' }, `${otherName(d)} said yes.`),
    factList([
      ['Day', isTomorrow ? `Tomorrow, ${formatDate(d.day, false)}` : formatDate(d.day)],
      ['Stake', el('b', {}, formatPoints(d.stake))],
      ['Answer by', d.answer_by === s.today ? 'The end of today'
        : `The end of ${formatDate(d.answer_by)}`],
    ])],
    text: el('p', {}, proposed ? bothMustAccept(d) : '',
      'Whoever beats their usual day or daily target, whichever is more, by the bigger factor '
      + `that day wins ${formatPoints(d.stake)}. The loser keeps their points. Only what you `
      + 'log in the hours you are both between 6 AM and midnight counts.'),
    actions: [
      el('p', { class: 'notice', id: 'duel-prompt-error', role: 'alert', hidden: true }),
      el('div', { class: 'duel-choice' },
        stepButton({ class: 'btn', 'data-answer': 'yes' }, 'Accept',
          (event) => answer(d, true, event.currentTarget)),
        stepButton({ class: 'btn ghost', 'data-answer': 'no' }, 'Decline',
          (event) => answer(d, false, event.currentTarget))),
      el('p', { class: 'small muted duel-final' }, 'Your answer is final.'),
      stepButton({ class: 'linklike small duel-later' }, 'Decide later', leave),
    ],
  });
}

// "on Saturday", or "tomorrow".
function onDay(d, s) {
  return d.day === dayAfter(s.today) ? 'tomorrow' : `on ${formatDate(d.day).split(',')[0]}`;
}

function bothMustAccept(d) {
  return d.other_accepted ? 'The Matchmaker proposes this duel. If you accept too, it is on. '
    : 'The Matchmaker proposes this duel. It is on only if you both accept. ';
}

async function answer(duel, accept, button) {
  if (answering) {
    return;
  }
  answering = true;
  const buttons = [...ui.sheet.querySelectorAll('[data-answer]')];
  const failure = document.getElementById('duel-prompt-error');
  const label = button.textContent;
  for (const other of buttons) {
    other.disabled = true;
  }
  button.textContent = accept ? 'Accepting…' : 'Declining…';
  failure.hidden = true;

  let result = null;
  let problem = null;
  try {
    result = await api.respondDuel(ctx.token(), duel.id, accept);
  } catch (error) {
    problem = error;
  }

  const closed = problem !== null && CLOSED_CODES.includes(problem.code);
  if (result || closed) {
    answered.add(duel.id);
  }
  if (result) {
    ctx.accept(result);
  } else if (closed) {
    await ctx.reload();
  }
  answering = false;

  // Put off while the answer was on its way: the page underneath already shows the outcome.
  if (!ui.dialog.open) {
    renderTop();
    return;
  }
  if (result) {
    showAnswered(duel, accept);
  } else if (closed) {
    // A first try that got through without its reply counts as answered.
    const now = knownDuel(duel.id);
    if ((now && now.status === (accept ? 'accepted' : 'declined'))
      || (accept && isWaiting(duel.id))) {
      showAnswered(duel, accept);
    } else {
      showClosed(duel, problem.message);
    }
  } else {
    for (const other of buttons) {
      other.disabled = false;
    }
    button.textContent = label;
    failure.textContent = problem.message;
    failure.hidden = false;
    button.focus({ preventScroll: true });
  }
}

function showAnswered(duel, accept) {
  const name = otherName(duel);
  if (isProposal(duel) && accept && isWaiting(duel.id)) {
    present({ kind: 'said', duel }, {
      label: 'You said yes',
      title: `You are in. Waiting for ${name}.`,
      text: el('p', {}, `If ${name} says yes too, you duel on ${formatDate(duel.day)} for `
        + `${formatPoints(duel.stake)}. You will be told here.`),
      actions: [onward()],
    });
    return;
  }
  if (isProposal(duel)) {
    // Said here and now: not told again as news.
    rememberTold([`answer:${duel.id}`]);
  }
  present({ kind: 'said', duel }, {
    label: accept ? 'Duel accepted' : 'Duel declined',
    title: accept ? 'It is on.' : 'You declined.',
    text: el('p', {}, accept
      ? `You duel ${name} on ${formatDate(duel.day)} for ${formatPoints(duel.stake)}. Your `
        + 'check-in page will remind you on the day.'
      : 'There is no duel and no points move.'
        + (isProposal(duel) ? '' : ` ${name} will see your answer.`)),
    actions: [onward()],
  });
}

function knownDuel(id) {
  return ((ctx.state() || {}).duels || []).find((d) => d.id === id) || null;
}

// True while a proposal the athlete accepted waits for the other side.
function isWaiting(id) {
  return ((ctx.state() || {}).duel_proposals || []).some((d) => d.id === id && d.accepted);
}

function offText(d) {
  return d.closed ? `One of you has another duel on ${formatDate(d.day)}. No points move.`
    : `You do not duel on ${formatDate(d.day)} and no points move.`;
}

// A challenge that was settled elsewhere or ran out, in the words of its present status.
function showClosed(duel, fallback) {
  const name = otherName(duel);
  const proposed = isProposal(duel);
  const now = knownDuel(duel.id);
  const status = now ? now.status : '';
  let title = proposed ? 'This duel is closed.' : 'This challenge is closed.';
  let text = fallback || 'It can no longer be answered.';

  if (status === 'accepted' || status === 'declined') {
    title = 'Already answered.';
    text = proposed ? `You have already ${status} this duel with ${name}.`
      : `You have already ${status} this challenge from ${name}.`;
  } else if (proposed && isWaiting(duel.id)) {
    title = 'Already answered.';
    text = `You said yes. Waiting for ${name}.`;
  } else if (status === 'cancelled' && (proposed || now.closed)) {
    title = `Your duel with ${name} is off.`;
    text = offText(now);
  } else if (status === 'cancelled') {
    title = `${name} took it back.`;
    text = 'The challenge was cancelled. There is nothing to answer.';
  } else if (status === 'expired') {
    title = 'Too late to answer.';
    text = `${proposed ? 'This duel' : 'The challenge'} closed at the end of `
      + `${formatDate(duel.answer_by)}. No points move.`;
  }
  if (proposed && !isWaiting(duel.id)) {
    rememberTold([`answer:${duel.id}`]);
  }
  present({ kind: 'said', duel }, {
    label: proposed ? 'The Matchmaker' : 'Duel challenge',
    title,
    text: el('p', {}, text),
    actions: [onward()],
  });
}

// What became of one duel: a headline and a sentence.
function newsOf(d) {
  if (isOff(d)) {
    return { title: `Your duel with ${d.opponent.name} is off.`, text: offText(d) };
  }
  if (d.status === 'declined') {
    return { title: `${d.opponent.name} declined.`,
      text: `There is no duel on ${formatDate(d.day)} and no points move.` };
  }
  const when = `${formatDate(d.day)} for ${formatPoints(d.stake)}.`;
  return d.source === 'matchmaker'
    ? { title: 'It is on.', text: `${d.opponent.name} said yes too. You duel on ${when}` }
    : { title: `${d.opponent.name} accepted.`, text: `You duel on ${when}` };
}

// What became of the athlete's own challenges and of the proposals they accepted, told once.
function showNews(step) {
  rememberTold(step.duels.map((d) => `answer:${d.id}`));
  const one = step.duels.length === 1 ? step.duels[0] : null;
  const proposed = step.duels.filter((d) => d.source === 'matchmaker').length;
  let label = one ? 'Your challenge' : 'Your challenges';
  if (proposed > 0) {
    label = proposed === step.duels.length ? 'The Matchmaker' : 'Your duels';
  }

  present(step, {
    label,
    title: one ? newsOf(one).title : proposed > 0 ? 'You have news.' : 'You have answers.',
    text: one ? el('p', {}, newsOf(one).text)
      : el('ul', { class: 'move-list' }, step.duels.map((d) => el('li', {},
        el('b', {}, d.source === 'matchmaker' && !isOff(d)
          ? `${d.opponent.name}: it is on.` : newsOf(d).title),
        el('span', {}, newsOf(d).text)))),
    actions: [onward()],
  });
}

// The first look at the day of a duel. The card at the top of the page stays all day.
function showToday(step) {
  const s = ctx.state();
  const d = step.duel;
  rememberTold([`today:${d.id}`]);
  present(step, {
    label: 'Duel day',
    title: `Today you duel ${d.opponent.name}.`,
    facts: factList([
      ['Stake', el('b', {}, formatPoints(d.stake))],
      ['You are at', `${duelFactor(d, s)} times your duel target`],
      duelHours(d, s.tz) ? ['Hours', `${duelHours(d, s.tz)}, ${zoneTime(s.tz)}`]
        : ['Until', `Midnight, ${zoneTime(s.tz)}`],
    ]),
    text: el('p', {}, whatToDo(d, s)),
    actions: [onward()],
  });
}

function whatToDo(d, s) {
  const hours = duelHours(d, s.tz);
  return 'Beat your usual day or daily target, whichever is more, by a bigger factor than '
    + `${d.opponent.name} beats theirs. `
    + (hours ? `Only what you log from ${hours} counts.` : 'Everything you log today counts.');
}

// "Decide later": nothing opens by itself for the rest of this visit but a new challenge or
// proposal.
function putOffAll() {
  for (const d of toAnswer(ctx.state())) {
    later.add(d.id);
  }
  hushed = true;
}

// Closed by a button, Esc or the phone's back gesture. A challenge left open is put off.
function leave() {
  if (!view) {
    return;
  }
  if (view.kind === 'ask') {
    putOffAll();
    rememberLater();
  }
  view = null;
  document.documentElement.style.overflow = savedOverflow;
  ui.dialog.close();
  look();
}

// ---------------------------------------------------------------------------------------
// The right moment: never over another dialog, Gab, a call in flight or someone typing
// ---------------------------------------------------------------------------------------

function isTyping() {
  const node = document.activeElement;
  // A field that has just been hidden (the log-in form) can keep the focus for a while.
  return Boolean(node && node.matches(TYPING) && node.getClientRects().length > 0);
}

function isTaken() {
  return document.visibilityState !== 'visible' || ctx.busy() || isTyping()
    || document.querySelector('dialog[open], .gab-overlay:not([hidden])') !== null;
}

function look() {
  clearTimeout(lookTimer);
  if (!CAN_PROMPT || (ui && ui.dialog.open)) {
    return;
  }
  const step = nextStep();
  if (!step) {
    return;
  }
  const now = performance.now();
  if (isTaken()) {
    lastTaken = now;
  } else if (now - Math.max(lastTaken, lastTouch) >= QUIET_MS) {
    show(step);
    return;
  }
  lookTimer = setTimeout(look, LOOK_MS);
}

// ---------------------------------------------------------------------------------------
// The top of the check-in page
// ---------------------------------------------------------------------------------------

// The banner's button: the prompt again, or the list further down on an old browser.
function reopen() {
  later.clear();
  hushed = false;
  const step = nextStep();
  if (CAN_PROMPT && step) {
    show(step);
  } else {
    const fold = document.getElementById('duel-move');
    if (fold) {
      fold.open = true;
    }
    document.getElementById('duel-incoming')?.scrollIntoView({ block: 'center' });
  }
}

function bannerText(waiting) {
  const [first] = waiting;
  if (waiting.length > 1) {
    const challenged = !waiting.some(isProposal);
    return `${challenged ? plural(waiting.length, 'duel challenge', 'duel challenges')
      : plural(waiting.length, 'duel', 'duels')} waiting for your answer.`;
  }
  const when = `on ${formatDate(first.day, false)} for ${formatPoints(first.stake)}.`;
  return isProposal(first)
    ? `The Matchmaker: you against ${otherName(first)} ${when}`
      + `${first.other_accepted ? ` ${otherName(first)} said yes.` : ''}`
    : `${otherName(first)} challenges you to a duel ${when}`;
}

function bannerOf(waiting) {
  return el('section', { class: 'duel-banner',
    'aria-label': waiting.some(isProposal) ? 'Duels to answer' : 'Duel challenge' },
    el('p', {}, bannerText(waiting)),
    el('button', { class: 'btn small', type: 'button', onclick: reopen }, 'Answer'));
}

function cardOf(d, s) {
  return el('section', { class: 'duel-card', 'aria-labelledby': 'duel-card-title' },
    el('div', { class: 'duel-marks' },
      el('p', { class: 'label accent' }, 'Duel day'),
      el('p', { class: 'label' }, formatPoints(d.stake))),
    el('h2', { id: 'duel-card-title' }, `Today you duel ${d.opponent.name}.`),
    el('p', { class: 'duel-factor' }, el('b', { class: 'num' }, duelFactor(d, s)),
      ' times your duel target so far'),
    d.plan && renderPlan(d, s, { id: 'duel-card-plan', title: 'What wins it', compact: true }),
    el('p', { class: 'small muted' }, duelHours(d, s.tz)
      ? `${whatToDo(d, s)} Times are ${zoneTime(s.tz)}.`
      : `${whatToDo(d, s)} Your day ends at midnight, ${zoneTime(s.tz)}.`),
    el('p', { class: 'small' }, el('a', { href: 'duels.html' }, 'Follow it live')));
}

function renderTop() {
  const s = ctx.state();
  if (!top || !s) {
    return;
  }
  const waiting = toAnswer(s);
  const during = s.phase === 'during';
  const today = during ? duelOn(s, s.today) : null;
  const tomorrow = duelOn(s, dayAfter(s.today));

  // Built again only when something in it changed, so a focused button keeps its focus.
  const signature = JSON.stringify([waiting, today, today && duelFactor(today, s), tomorrow,
    s.tz]);
  if (top.dataset.signature !== signature) {
    top.dataset.signature = signature;
    top.replaceChildren(...[
      waiting.length > 0 && bannerOf(waiting),
      today && cardOf(today, s),
      tomorrow && el('p', { class: 'small muted' },
        `Tomorrow you duel ${tomorrow.opponent.name} for ${formatPoints(tomorrow.stake)}.`),
    ].filter(Boolean));
  }
  top.hidden = top.childElementCount === 0;
}

// ---------------------------------------------------------------------------------------
// Start, and follow the athlete's state
// ---------------------------------------------------------------------------------------

// Call after every new state.
function update() {
  renderTop();

  // The challenge on screen was answered elsewhere, taken back or ran out meanwhile.
  if (view && view.kind === 'ask' && !answering
    && !toAnswer(ctx.state()).some((d) => d.id === view.duel.id)) {
    showClosed(view.duel);
    return;
  }
  clearTimeout(lookTimer);
  lookTimer = setTimeout(look, LOOK_MS);
}

function start(options) {
  ctx = options;
  for (const type of ['pointerdown', 'keydown', 'input']) {
    document.addEventListener(type, () => {
      lastTouch = performance.now();
    }, { capture: true, passive: true });
  }
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState !== 'visible') {
      awaySince = Date.now();
    } else if (awaySince && Date.now() - awaySince > AWAY_MS) {
      later.clear();
      hushed = false;
    }
  });
}

// The check-in page. `options`: state() and token() read the page's current values,
// accept(newState) takes a state returned by a call, reload() fetches a fresh one, busy()
// tells whether a call is in flight. Returns { update() }, to call after every new state.
export function setupDuelPrompt(options) {
  top = el('div', { class: 'duel-top', id: 'duel-top', hidden: true });
  document.querySelector('main').prepend(top);
  start(options);
  return { update };
}

// The leaderboard and the Duels page, on a device that knows its athlete: what is to answer
// and what came of their own duels, nothing else. Every failure is silent. `refresh` redraws
// the page; `onState(state)`, if given, gets each new state of the athlete (null once the
// device forgets them). Returns { reload() }, to fetch the state again.
export function promptOnLeaderboard({ refresh, onState = null }) {
  let me = null;
  // "Decide later" on the check-in page a moment ago holds here too.
  let putOff = saidLaterRecently();

  const load = async () => {
    const token = storedToken();
    if (!token) {
      if (me) {
        me = null;
        onState?.(null);
      }
      return;
    }
    try {
      me = await api.getMe(token);
    } catch (error) {
      return;
    }
    onState?.(me);
    if (putOff) {
      putOff = false;
      putOffAll();
    }
    update();
  };

  start({
    state: () => me,
    token: storedToken,
    accept: (newState) => {
      me = newState;
      onState?.(me);
      refresh();
    },
    reload: load,
    busy: () => false,
  });

  load();
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') {
      load();
    }
  });
  return { reload: load };
}
