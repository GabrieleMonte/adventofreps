// Check-in page: the big moves (heist, duels, final wager). Each is measured against the
// athlete's own target day with plain work points: what was logged, without bonuses or
// theme doubling. The database checks every rule; this file only shows the state and asks.

import { api } from './api.js';
import { barWidth, el, formatCount, formatDate, formatPoints } from './ui.js';

const STAKES = [100, 200, 300];

const $ = (id) => document.getElementById(id);

let ctx = null;              // { state(), token(), accept(newState), reload() }
let board = null;            // the leaderboard, read once the challenge form opens
let stake = STAKES[0];
let heistOpen = false;       // the list of athletes above is open
let duelOpen = false;        // the challenge form is open
let wagerEditing = false;    // the wager form is open over a wager already set
let dialogAction = null;     // what the confirm button of the dialog does

// ---------------------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------------------

function showText(id, text) {
  $(id).textContent = text;
  $(id).hidden = !text;
}

// "December 15", the date as words without the weekday.
function day(iso) {
  return formatDate(iso, false);
}

// A factor to two decimals: 1.4 -> "1.40".
function factor(value) {
  return Number(value).toFixed(2);
}

// Today's work against the athlete's own target day, as a factor (also in duel-prompt.js).
export function todayFactor(s) {
  return factor(s.target_day > 0 ? s.work_points_today / s.target_day : 0);
}

// "1 more work point", "161 more work points".
function moreWork(count) {
  return `${formatCount(count)} more work ${count === 1 ? 'point' : 'points'}`;
}

// "log today, add a photo and 161 more work points"
function joinSteps(steps) {
  if (steps.length <= 1) {
    return steps.join('');
  }
  return `${steps.slice(0, -1).join(', ')} and ${steps[steps.length - 1]}`;
}

// A move call: the state it returns replaces the page's, and an error is shown in `errorId`.
// Resolves true when it worked.
async function act(call, errorId, button = null) {
  showText(errorId, '');
  if (button) {
    button.disabled = true;
  }
  try {
    ctx.accept(await call());
    return true;
  } catch (error) {
    showText(errorId, error.message);
    if (['challenge_over', 'not_started', 'wager_locked', 'too_late', 'not_pending']
      .includes(error.code)) {
      ctx.reload();
    }
    return false;
  } finally {
    if (button) {
      button.disabled = false;
    }
  }
}

// ---------------------------------------------------------------------------------------
// The confirm step: the note dialog's look, a title, one sentence and two buttons
// ---------------------------------------------------------------------------------------

function confirmMove({ title, text, confirm, action }) {
  $('move-title').textContent = title;
  $('move-text').textContent = text;
  $('move-confirm').textContent = confirm;
  $('move-confirm').disabled = false;
  showText('move-error', '');
  dialogAction = action;
  $('move-dialog').showModal();
}

function setupDialog() {
  $('move-back').addEventListener('click', () => $('move-dialog').close());
  $('move-form').addEventListener('submit', async (event) => {
    event.preventDefault();
    if (!dialogAction) {
      return;
    }
    const done = await act(dialogAction, 'move-error', $('move-confirm'));
    if (done) {
      dialogAction = null;
      $('move-dialog').close();
    }
  });
}

// ---------------------------------------------------------------------------------------
// Heist
// ---------------------------------------------------------------------------------------

function renderHeist(s) {
  const h = s.heist;
  const during = s.phase === 'during';
  const ready = Boolean(h.ready);
  const targets = h.targets || [];

  // Heists on this athlete, quietly, whatever the state of their own.
  const suffered = h.suffered || [];
  $('heist-suffered').hidden = suffered.length === 0;
  $('heist-suffered').replaceChildren(...suffered.map((item) => el('li', { class: 'muted' },
    `Day ${item.day_number}: ${item.name} took ${formatPoints(item.amount)} from you.`)));

  if (h.used) {
    const c = h.claimed;
    $('heist-text').replaceChildren(`Day ${c.day_number}: you took `,
      el('b', {}, formatPoints(c.amount)), ` from ${c.name}.`);
  } else if (!during) {
    $('heist-text').textContent = 'Not used.';
  } else if (ready && targets.length === 0) {
    $('heist-text').textContent = 'Ready, but you are in first place: nobody is above you.';
  } else if (ready) {
    $('heist-text').textContent = 'Ready. Take 10% of the points of anyone ranked above you, '
      + 'before your midnight.';
  } else {
    $('heist-text').textContent = 'Score 3 times your target day today, work only, and add '
      + 'a photo. Then take 10% of the points of anyone ranked above you.';
  }

  // Today's way to the threshold.
  const meter = during && !h.used;
  $('heist-meter').hidden = !meter;
  if (meter) {
    $('heist-count').replaceChildren(el('b', {}, formatCount(h.work)),
      ` of ${formatCount(h.threshold)} work points today`);
    $('heist-bar').style.width = barWidth(h.work, h.threshold);
    const steps = [];
    if (h.missing.includes('log')) {
      steps.push('log today');
    }
    if (h.missing.includes('photo')) {
      steps.push('add a photo');
    }
    if (h.missing.includes('work')) {
      steps.push(moreWork(h.threshold - h.work));
    }
    showText('heist-missing', steps.length ? `Still to do: ${joinSteps(steps)}.` : '');
  }

  const canPick = during && ready && targets.length > 0;
  if (!canPick) {
    heistOpen = false;
  }
  $('heist-open').hidden = !canPick;
  $('heist-open').setAttribute('aria-expanded', String(heistOpen));
  $('heist-open').textContent = heistOpen ? 'Close' : 'Pull a heist';
  $('heist-open').classList.toggle('ghost', heistOpen);
  $('heist-targets').hidden = !heistOpen;
  $('heist-targets').replaceChildren(...targets.map((t) => el('li', {},
    el('button', {
      class: 'pick-row', type: 'button', disabled: t.hit_today,
      onclick: () => confirmMove({
        title: `Pull the heist on ${t.name}?`,
        text: `You take ${formatPoints(t.take)} from ${t.name}. You can pull a heist only once.`,
        confirm: 'Pull the heist',
        action: () => api.claimHeist(ctx.token(), t.public_id),
      }),
    },
    el('span', { class: 'pick-name' }, t.name,
      el('span', { class: 'muted num' }, ` · ${formatPoints(t.score)}`)),
    el('span', { class: 'pick-take num' },
      t.hit_today ? 'hit today' : `takes ${formatCount(t.take)}`)))));
}

// ---------------------------------------------------------------------------------------
// Duels
// ---------------------------------------------------------------------------------------

// The result of a duel that is over, in one sentence.
function resultText(d) {
  const r = d.result;
  if (r.outcome === 'tie') {
    return `A tie at ${factor(r.my_factor)} each. No points moved.`;
  }
  const verb = r.outcome === 'won' ? 'You won' : 'You lost';
  return `${verb} ${formatPoints(d.stake)}: ${factor(r.my_factor)} against `
    + `${factor(r.their_factor)}.`;
}

// One line for a duel of the athlete's list, and the button that goes with it, if any.
function duelItem(d, s) {
  const other = d.opponent.name;
  const head = el('span', { class: 'move-when' },
    `${day(d.day)} · ${other} · ${formatPoints(d.stake)}`);
  let line = '';
  let action = null;

  if (d.result) {
    line = resultText(d);
  } else if (d.accepted) {
    line = `You said yes. Waiting for ${other}.`;      // an open proposal of the Matchmaker
  } else if (d.status === 'pending') {
    line = `Waiting for ${other} to answer, by the end of ${day(d.answer_by)}.`;
    action = el('button', {
      class: 'linklike small', type: 'button',
      onclick: (event) => act(() => api.cancelDuel(ctx.token(), d.id), 'duel-list-error',
        event.currentTarget),
    }, 'Cancel the challenge');
  } else if (d.status === 'accepted' && d.day === s.today) {
    line = `Today. Beat your target day by more than ${other} beats theirs. `
      + `You are at ${todayFactor(s)} times yours.`;
  } else if (d.status === 'accepted' && d.day < s.today) {
    line = `Waiting for ${other}'s day to end.`;
  } else if (d.status === 'accepted') {
    line = 'Accepted.';
  } else if (d.status === 'declined') {
    line = d.role === 'challenger' ? `${other} declined.` : 'You declined.';
  } else if (d.closed) {
    line = 'Off: one of you has another duel that day.';
  } else if (d.source === 'matchmaker' && (d.status === 'cancelled' || d.said_yes)) {
    line = 'This duel is off.';
  } else if (d.status === 'cancelled') {
    line = 'Cancelled.';
  } else if (d.status === 'expired') {
    line = 'Not answered in time.';
  }

  return el('li', {}, head, el('span', { class: 'move-line' }, line), action);
}

// What the athlete has to answer: the challenges, then the proposals of the Matchmaker.
function duelsToAnswer(s) {
  return [...(s.incoming_duels || []), ...(s.duel_proposals || []).filter((d) => !d.accepted)];
}

function incomingText(d) {
  const when = `${formatDate(d.day)} for `;
  return d.challenger ? `${d.challenger.name} challenges you to a duel on ${when}`
    : `The Matchmaker: you against ${d.opponent.name} on ${when}`;
}

function renderDuels(s) {
  const during = s.phase === 'during';
  const incoming = duelsToAnswer(s);
  const duels = s.duels || [];
  const live = (d) => !d.result && ['pending', 'accepted'].includes(d.status);
  const upcoming = [...duels.filter(live), ...(s.duel_proposals || []).filter((d) => d.accepted)];
  const past = duels.filter((d) => !live(d)).reverse();

  $('duel-text').textContent = during || s.phase === 'before'
    ? 'Pick a day at least two days ahead and a stake. On the day, whoever beats their own '
      + 'target day by the bigger factor wins the stake from the other. The Matchmaker also '
      + 'proposes duels.'
    : '';
  $('duel-text').hidden = !$('duel-text').textContent;

  $('duel-incoming').hidden = incoming.length === 0;
  $('duel-incoming').replaceChildren(...incoming.map((d) => el('li', {},
    el('span', { class: 'move-line' },
      incomingText(d), el('b', {}, formatPoints(d.stake)), '.',
      d.other_accepted ? ` ${d.opponent.name} said yes.` : ''),
    el('span', { class: 'move-line muted' }, `Answer by the end of ${day(d.answer_by)}.`),
    el('span', { class: 'move-actions' },
      el('button', {
        class: 'btn small', type: 'button',
        onclick: (event) => act(() => api.respondDuel(ctx.token(), d.id, true),
          'duel-list-error', event.currentTarget),
      }, 'Accept'),
      el('button', {
        class: 'btn small ghost', type: 'button',
        onclick: (event) => act(() => api.respondDuel(ctx.token(), d.id, false),
          'duel-list-error', event.currentTarget),
      }, 'Decline')))));

  $('duel-upcoming').hidden = upcoming.length === 0;
  $('duel-upcoming').replaceChildren(...upcoming.map((d) => duelItem(d, s)));
  $('duel-past').hidden = past.length === 0;
  $('duel-past').replaceChildren(...past.map((d) => duelItem(d, s)));

  // A new challenge needs a free day ahead.
  const days = s.duel_days || [];
  const canChallenge = s.status === 'active' && days.length > 0;
  if (!canChallenge) {
    duelOpen = false;
  }
  $('duel-open-row').hidden = !canChallenge || duelOpen;
  $('duel-panel').hidden = !duelOpen;
  if (duelOpen) {
    fillDayChoices(days);
  }
}

// The days on offer, keeping the one picked when it is still free.
function fillDayChoices(days) {
  const select = $('duel-day');
  const kept = select.value;
  select.replaceChildren(...days.map((d) => el('option', { value: d.day }, formatDate(d.day))));
  if (days.some((d) => d.day === kept)) {
    select.value = kept;
  }
}

// Everyone on the leaderboard but the athlete, by their public id.
function fillOpponents() {
  const s = ctx.state();
  const select = $('duel-opponent');
  const kept = select.value;
  const others = board.athletes.filter((a) => a.public_id && a.public_id !== s.public_id);
  select.replaceChildren(...others.map((a) => el('option', { value: a.public_id },
    `${a.name} · ${formatPoints(a.score)}`)));
  if (others.some((a) => a.public_id === kept)) {
    select.value = kept;
  }
  $('duel-send').disabled = others.length === 0;
}

function setStake(value) {
  stake = value;
  for (const button of $('duel-stake').querySelectorAll('button')) {
    button.setAttribute('aria-pressed', String(Number(button.dataset.stake) === value));
  }
}

function setupDuels() {
  for (const button of $('duel-stake').querySelectorAll('button')) {
    button.addEventListener('click', () => setStake(Number(button.dataset.stake)));
  }

  $('duel-open').addEventListener('click', async () => {
    showText('duel-error', '');
    duelOpen = true;
    setStake(STAKES[0]);
    renderDuels(ctx.state());
    $('duel-opponent').replaceChildren(el('option', { value: '' }, 'Loading…'));
    $('duel-send').disabled = true;
    try {
      board = await api.leaderboard();
      fillOpponents();
    } catch (error) {
      showText('duel-error', error.message);
    }
    $('duel-opponent').focus({ preventScroll: true });
    $('duel-panel').scrollIntoView({ behavior: 'smooth', block: 'nearest' });
  });

  $('duel-close').addEventListener('click', () => {
    duelOpen = false;
    renderDuels(ctx.state());
  });

  $('duel-panel').addEventListener('submit', (event) => {
    event.preventDefault();
    const opponent = board && board.athletes.find((a) => a.public_id === $('duel-opponent').value);
    const when = $('duel-day').value;
    if (!opponent || !when) {
      showText('duel-error', 'Pick an opponent and a day.');
      return;
    }
    showText('duel-error', '');
    const answerBy = new Date(`${when}T12:00:00Z`);
    answerBy.setUTCDate(answerBy.getUTCDate() - 1);
    confirmMove({
      title: `Challenge ${opponent.name}?`,
      text: `A duel on ${formatDate(when)} for ${formatPoints(stake)}. ${opponent.name} can `
        + `accept until the end of ${day(answerBy.toISOString().slice(0, 10))}.`,
      confirm: 'Send the challenge',
      action: async () => {
        const result = await api.challengeDuel(ctx.token(), opponent.public_id, when, stake);
        duelOpen = false;
        return result;
      },
    });
  });
}

// ---------------------------------------------------------------------------------------
// Final wager
// ---------------------------------------------------------------------------------------

function renderWager(s) {
  const w = s.wager;
  const has = w.goal !== null && w.goal !== undefined;
  const deadline = day(w.deadline);
  let text = '';
  let meter = false;
  let showForm = false;

  if (w.result) {
    const r = w.result;
    if (r.won) {
      text = `You hit your goal of ${formatCount(w.goal)} with a photo and won `
        + `${formatPoints(w.amount)}.`;
    } else if (r.work >= w.goal) {
      text = `You reached your goal of ${formatCount(w.goal)} but had no photo, so you lost `
        + `${formatPoints(w.amount)}.`;
    } else {
      text = `You scored ${formatCount(r.work)} of your goal of ${formatCount(w.goal)} and `
        + `lost ${formatPoints(w.amount)}.`;
    }
  } else if (w.locked && has) {
    text = `Locked: ${formatPoints(w.amount)} on a goal of ${formatCount(w.goal)} work points `
      + `today. Hit it, with a photo, to win.${w.photo ? '' : ' No photo yet.'}`;
    meter = s.phase === 'during';
  } else if (w.locked) {
    text = `No final wager. The deadline was the end of ${deadline}.`;
  } else if (has && !wagerEditing) {
    text = `Your wager: ${formatPoints(w.amount)} on a goal of ${formatCount(w.goal)} work `
      + `points on December 31. You can change it until the end of ${deadline}.`;
  } else if (w.max_amount < 1) {
    text = 'You need a few more points before you can wager.';
  } else {
    text = `By the end of ${deadline}, set a goal for December 31 and wager up to 15% of your `
      + 'points. Hit the goal on the day, with a photo, and win the wager. Miss it and lose it.';
    showForm = true;
  }

  $('wager-text').textContent = text;
  $('wager-meter').hidden = !meter;
  if (meter) {
    $('wager-count').replaceChildren(el('b', {}, formatCount(w.work)),
      ` of ${formatCount(w.goal)} work points today`);
    $('wager-bar').style.width = barWidth(w.work, w.goal);
  }

  $('wager-actions').hidden = !(has && w.open && !wagerEditing);
  const formWasHidden = $('wager-form').hidden;
  $('wager-form').hidden = !showForm;
  $('wager-close').hidden = !has;
  if (showForm) {
    $('wager-goal').min = String(w.min_goal);
    $('wager-amount').max = String(w.max_amount);
    $('wager-goal-hint').textContent = `At least ${formatCount(w.min_goal)}, 2 times your `
      + 'target day for December 31.';
    $('wager-amount-hint').textContent = `From 1 to ${formatCount(w.max_amount)}, 15% of your `
      + 'points.';
    $('wager-save').textContent = has ? 'Save the wager' : 'Set the wager';
    if (formWasHidden) {
      $('wager-goal').value = has ? String(w.goal) : '';
      $('wager-amount').value = has ? String(w.amount) : '';
    }
  }
}

function setupWager() {
  $('wager-change').addEventListener('click', () => {
    wagerEditing = true;
    showText('wager-error', '');
    renderWager(ctx.state());
    $('wager-goal').focus();
  });

  $('wager-close').addEventListener('click', () => {
    wagerEditing = false;
    renderWager(ctx.state());
  });

  $('wager-clear').addEventListener('click', async (event) => {
    await act(() => api.clearWager(ctx.token()), 'wager-list-error', event.currentTarget);
  });

  $('wager-form').addEventListener('submit', async (event) => {
    event.preventDefault();
    const w = ctx.state().wager;
    const goal = Number($('wager-goal').value);
    const amount = Number($('wager-amount').value);

    if (!Number.isInteger(goal) || goal < w.min_goal) {
      showText('wager-error', `The goal must be a whole number of at least `
        + `${formatCount(w.min_goal)}.`);
      return;
    }
    if (!Number.isInteger(amount) || amount < 1 || amount > w.max_amount) {
      showText('wager-error', `The wager must be a whole number from 1 to `
        + `${formatCount(w.max_amount)}.`);
      return;
    }

    const saved = await act(() => api.setWager(ctx.token(), goal, amount), 'wager-error',
      $('wager-save'));
    if (saved) {
      wagerEditing = false;
      renderWager(ctx.state());
    }
  });
}

// ---------------------------------------------------------------------------------------
// The section
// ---------------------------------------------------------------------------------------

// Where each move stands, in one line under its name: { text, due }. `due` is true when it
// waits for the athlete; a heist or a wager then opens by itself, once, and can be closed
// again. Duels stay folded: duel-prompt.js already puts them at the top of the page.
function heistNow(s) {
  const h = s.heist;
  if (h.used) {
    return { text: `Used on day ${h.claimed.day_number}` };
  }
  if (s.phase !== 'during') {
    return { text: 'Not used' };
  }
  return h.ready && h.targets?.length
    ? { text: 'Ready until your midnight', due: true }
    : { text: `${formatCount(h.work)} of ${formatCount(h.threshold)} work points today` };
}

function duelNow(s) {
  const toAnswer = duelsToAnswer(s);
  const waiting = toAnswer.length;
  if (waiting) {
    const kind = toAnswer.every((d) => d.challenger) ? 'challenge' : 'duel';
    return { text: `${waiting} ${waiting === 1 ? kind : `${kind}s`} to answer`, due: true };
  }
  const agreed = s.duels.filter((d) => d.status === 'accepted' && !d.result);
  const today = agreed.find((d) => d.day === s.today);
  if (today) {
    return { text: `Today against ${today.opponent.name}`, due: true };
  }
  const next = agreed.filter((d) => d.day > s.today)
    .sort((a, b) => a.day.localeCompare(b.day))[0];
  if (next) {
    return { text: `Next: ${day(next.day)}, against ${next.opponent.name}` };
  }
  if (s.phase === 'after') {
    return { text: 'Over' };
  }
  const sent = s.duels.some((d) => d.status === 'pending')
    || (s.duel_proposals || []).some((d) => d.accepted);
  return { text: sent ? 'Waiting for an answer' : 'None planned' };
}

function wagerNow(s) {
  const w = s.wager;
  if (w.result) {
    return { text: `${w.result.won ? 'Won' : 'Lost'} ${formatPoints(w.amount)}` };
  }
  if (w.goal !== null && w.goal !== undefined) {
    return { text: `${formatPoints(w.amount)} on a goal of ${formatCount(w.goal)}`,
      due: w.locked };
  }
  return { text: w.locked ? 'Not set' : `To set by ${day(w.deadline)}` };
}

const opened = new Set();    // what has already opened a move by itself: "heist:<line>"

function renderFolds(s) {
  for (const [name, now] of [['heist', heistNow(s)], ['duel', duelNow(s)],
    ['wager', wagerNow(s)]]) {
    const line = $(`${name}-now`);
    // A page still cached from before the moves folded has no such line.
    if (!line) {
      return;
    }
    line.textContent = now.text;
    line.classList.toggle('due', Boolean(now.due));
    const key = `${name}:${now.text}`;
    if (now.due && name !== 'duel' && !opened.has(key)) {
      opened.add(key);
      $(`${name}-move`).open = true;
    }
  }
}

// Shows the big moves from the athlete's state. An older database sends none: hidden.
export function renderMoves() {
  // A page still cached from before the big moves has no section for them.
  if (!ctx) {
    return;
  }
  const s = ctx.state();
  const known = s && s.heist && s.wager && Array.isArray(s.duels);
  $('moves-section').hidden = !known || s.phase === 'before';
  if ($('moves-section').hidden) {
    return;
  }

  $('moves-target').textContent = s.phase === 'during'
    ? `Your target day today: ${formatPoints(s.target_day)}. Work points are what you log, `
      + 'without bonuses or theme days.'
    : '';
  $('moves-target').hidden = !$('moves-target').textContent;

  renderHeist(s);
  renderDuels(s);
  renderWager(s);
  renderFolds(s);
}

// Wires the buttons once. `options`: state() and token() read the page's current values,
// accept(newState) takes a state returned by a call, reload() asks for a fresh one.
export function setupMoves(options) {
  if (!$('moves-section')) {
    return;
  }
  ctx = options;
  setupDialog();
  setupDuels();
  setupWager();

  $('heist-open').addEventListener('click', () => {
    heistOpen = !heistOpen;
    renderHeist(ctx.state());
  });
}
