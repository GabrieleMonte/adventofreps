// Check-in page: the big moves (heist, duels, final wager). Heists are measured against the
// athlete's own target day, duels against their duel target (the more of that and their
// usual day), with plain work points: what was logged, without bonuses or theme doubling.
// The wager is in plain miles and reps. The database checks every rule; this file only shows
// the state and asks.

import { api } from './api.js';
import { findEpisode, loadEpisodes, playButton } from './radio-player.js';
import {
  ACTIVITIES, barWidth, chosen, clockIn, el, formatAmount, formatCount, formatDate, formatPoints,
  unitFor,
} from './ui.js';

const STAKES = [100, 200, 300];

const $ = (id) => document.getElementById(id);

let ctx = null;              // { state(), token(), accept(newState), reload() }
let board = null;            // the leaderboard, read once the challenge form opens
let stake = STAKES[0];
let heistOpen = false;       // the list of athletes above is open
let duelOpen = false;        // the challenge form is open
let wagerEditing = false;    // the choices are open over a wager already set
let wagerTimes = null;       // the choice picked, not saved yet
let dialogAction = null;     // what the confirm button of the dialog does
let radioEpisodes = [];      // the radio episodes (radio_list()), for the finished duels
const plansOpen = new Set(); // ids of the duels whose "What wins it" card is open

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

// Today's work against the athlete's duel target, as a factor (also in duel-prompt.js). An
// older database sends no duel target: the target day then.
export function todayFactor(s) {
  const target = s.duel_target ?? s.target_day;
  return factor(target > 0 ? s.work_points_today / target : 0);
}

// Where the athlete stands in a duel that is on: their work in its window over their duel
// target. Without a standing (an older database), today's work over the duel target.
export function duelFactor(d, s) {
  const standing = d?.standing;
  return standing ? factor(standing.my_target > 0 ? standing.my_work / standing.my_target : 0)
    : todayFactor(s);
}

// The hours of a duel from December 20 on the athlete's clock, "6:00 AM to 9:00 PM", or null
// for an earlier duel (each side then had their own whole day).
export function duelHours(d, tz) {
  return d?.starts && d.day >= '2026-12-20'
    ? `${clockIn(d.starts, tz)} to ${clockIn(d.ends, tz)}` : null;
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
  const during = s.phase === 'during' && h.open !== false;
  const lastDay = s.phase === 'during' && h.open === false;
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
  } else if (lastDay) {
    $('heist-text').textContent = 'Not used. Heists ended on December 30: today is for the '
      + 'final wager.';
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
  if (r.outcome === 'lost') {
    return `You lost, ${factor(r.my_factor)} against ${factor(r.their_factor)}. `
      + 'Your points stay.';
  }
  return `You won ${formatPoints(d.stake)}: ${factor(r.my_factor)} against `
    + `${factor(r.their_factor)}.`;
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

// The card of "What wins it": what the athlete needs, as things stand, to pass the other
// side of a duel that is on, from the plan in their own state (aor_duel_plan).
function planCard(d, s) {
  const p = d.plan;
  const other = d.opponent.name;
  const end = clockIn(d.ends, s.tz);
  const rows = [];

  if (p.ahead) {
    rows.push(el('p', {}, `You lead: ${other} needs `,
      el('b', {}, `${formatCount(p.their_need)} more ${p.their_need === 1 ? 'point' : 'points'}`),
      ' to pass you.'));
    const extras = [['pushups', 50], ['miles', 1], ['situps', 50]]
      .filter(([key]) => p.per_extra?.[key] != null);
    if (extras.length) {
      rows.push(el('p', { class: 'plan-label' }, 'To build your lead, per extra:'),
        el('ul', { class: 'plan-chips' }, ...extras.map(([key, amount]) =>
          el('li', { class: 'plan-chip' }, planAmount(key, amount, false),
            el('b', { class: 'num' }, ` +${formatCount(p.per_extra[key])}`)))));
    }
  } else {
    const where = p.level ? `${other} is level with you at ${factor(p.their_factor)}×. `
      : `${other} is at ${factor(p.their_factor)}×. `;
    rows.push(el('p', {}, where, 'You need ',
      el('b', {}, `${formatCount(p.need)} more ${p.need === 1 ? 'point' : 'points'}`),
      ` (${formatCount(p.goal)} in total) by ${end}.`));
    const quickest = p.quickest || [];
    const mixed = p.mixed || [];
    if (quickest.length) {
      rows.push(el('p', { class: 'plan-label' }, 'Quickest:'),
        el('ul', { class: 'plan-chips' }, ...quickest.map(planOption)));
    }
    if (mixed.length) {
      rows.push(el('p', { class: 'plan-label' }, 'Or a mix:'),
        el('ul', { class: 'plan-chips' }, ...mixed.map(planOption)));
    }
    if (!quickest.length && !mixed.length) {
      rows.push(el('p', {}, 'Nothing that fits in what is left of your day gets there.'));
    }
  }

  rows.push(el('p', { class: 'plan-note' }, `As things stand: ${other} can keep logging `
    + `until ${end}. Duels count plain points.`));
  return el('div', { class: 'plan-card', id: `plan-${d.id}` }, ...rows);
}

// The "What wins it" button of a duel that is on, and its card when open.
function planToggle(d, s) {
  const open = plansOpen.has(d.id);
  const button = el('button', {
    class: 'linklike small', type: 'button', 'aria-expanded': String(open),
    'aria-controls': `plan-${d.id}`,
    onclick: () => {
      if (plansOpen.has(d.id)) {
        plansOpen.delete(d.id);
      } else {
        plansOpen.add(d.id);
      }
      renderDuels(ctx.state());
      // The list was drawn again: keep the focus on the button.
      document.querySelector(`[aria-controls="plan-${d.id}"]`)?.focus({ preventScroll: true });
    },
  }, open ? 'Hide' : 'What wins it');
  return [button, open ? planCard(d, s) : null];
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
    const hours = duelHours(d, s.tz);
    line = `Today${hours ? `, ${hours}` : ''}. Beat your duel target by more than ${other} `
      + `beats theirs. You are at ${duelFactor(d, s)} times yours.`;
    if (d.plan) {
      action = planToggle(d, s);
    }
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

  // A finished duel's radio episode, once the list has come.
  const episode = d.result && findEpisode(radioEpisodes, { duelId: d.id });
  const radio = episode
    ? el('div', { class: 'move-radio' }, playButton(episode, { label: 'Radio' })) : null;

  return el('li', {}, head, el('span', { class: 'move-line' }, line), action, radio);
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
    ? 'Pick a day at least two days ahead, up to December 30, and a stake. On the day, '
      + 'whoever beats their duel target by the bigger factor wins the stake, and the loser '
      + 'keeps their points. Your duel target is your usual day or your target day, whichever '
      + 'is more. Only what you log in the hours you are both between 6 AM and midnight '
      + 'counts. The Matchmaker also proposes duels.'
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

// "Win about 1,714 points". The stake follows the points, which can move until December 30
// is over for everyone ("about"). The number and "points" stay on one line.
function showStake(id, verb, amount, settled) {
  $(id).replaceChildren(`${verb} ${settled ? '' : 'about '}`, el('span', {}, formatPoints(amount)));
}

// "21%", "23.57%"
function share(percent) {
  return `${Number(percent)}%`;
}

// { miles, pushups, situps } in words: "3 miles, 90 push-ups and 180 sit-ups".
function amounts(values) {
  return joinSteps(chosen(values).map((c) => `${formatCount(c.value)} ${c.unit}`));
}

// One choice in full: the amounts to reach and what is won or lost, side by side. `o` is an
// item of options, or the wager itself.
function renderStake(o, w, s) {
  $('wager-stake').hidden = !o;
  if (!o) {
    return;
  }
  $('wager-work').hidden = w.locked;             // the bars above say it on the day
  $('wager-work').replaceChildren(`${o.times} times your usual day: `,
    el('b', {}, amounts(o.goals)), ' on December 31, with a photo.');
  showText('wager-all', chosen(o.goals).length > 1 && !o.reached
    ? 'You need all of them. Extra in one does not make up for another.' : '');
  showStake('wager-win', 'Win', o.amount, w.settled);
  showStake('wager-lose', 'Lose', o.amount, w.settled);
  let note = '';
  if (w.open) {
    note = `${share(o.percent)} of your points at the end of ${day(w.deadline)}. You have `
      + `${formatPoints(s.score)} now, so the number can still move.`;
  } else if (!w.settled) {
    note = `${share(o.percent)} of your points at the end of ${day(w.deadline)}. A late duel of `
      + 'that day can still move the number for a few hours.';
  }
  showText('wager-share', note);
}

// December 31: one line per activity of the wager, like the done view of today's progress.
function renderWagerProgress(w) {
  $('wager-progress').replaceChildren(...chosen(w.goals).map((goal) => {
    const done = Number(w.done[goal.key]);
    const reached = done >= goal.value ? ' reached' : '';
    return el('li', {}, el('div', { class: 'progress-meter' },
      el('span', { class: 'progress-name' }, ACTIVITIES.find((a) => a.key === goal.key).name),
      el('div', { class: 'bar', 'aria-hidden': 'true' },
        el('span', { style: `width:${barWidth(done, goal.value)}` })),
      el('span', { class: `progress-count num${reached}` },
        el('b', {}, formatCount(done)), ` of ${formatCount(goal.value)}`)));
  }));
}

// What was short on December 31: "60 of 90 push-ups and 100 of 180 sit-ups".
function shortfall(w) {
  return joinSteps(chosen(w.goals).filter((goal) => Number(w.done[goal.key]) < goal.value)
    .map((goal) => `${formatCount(w.done[goal.key])} of ${formatCount(goal.value)} ${goal.unit}`));
}

// The choices as chips. One that does not fit in a day is shown, but cannot be picked.
function renderChoices(w) {
  $('wager-choices').replaceChildren(...w.options.map((o) => el('button', {
    class: 'chip', type: 'button', 'aria-pressed': String(o.times === wagerTimes),
    'aria-label': `${o.times} times, ${share(o.percent)} of your points`,
    disabled: !o.fits,
    onclick: () => {
      wagerTimes = o.times;
      showText('wager-pick-error', '');
      renderWager(ctx.state());
      $('wager-choices').querySelector('[aria-pressed="true"]').focus({ preventScroll: true });
      $('wager-pick-save').scrollIntoView({ behavior: 'smooth', block: 'nearest' });
    },
  }, el('b', {}, `${o.times}x`), el('span', {}, share(o.percent)))));
  $('wager-too-much').hidden = w.options.every((o) => o.fits);
}

function renderWager(s) {
  // A page still cached from before December 17 has no chips: nothing to set there.
  if (!$('wager-pick')) {
    $('wager-text').textContent = 'The final wager has new rules. Reload this page in a few '
      + 'minutes to see them.';
    return;
  }
  const w = s.wager;
  const has = w.times !== null;
  const deadline = day(w.deadline);
  const picking = w.open && w.options.length > 0 && (!has || wagerEditing);
  let text = '';
  let meter = false;
  let stakeOf = null;          // the choice or the wager shown in full

  if (w.result) {
    const r = w.result;
    const points = formatPoints(w.amount);
    if (r.won) {
      text = `You did ${w.times} times your usual day, with a photo, and won ${points}.`;
    } else if (r.reached) {
      text = `You did ${w.times} times your usual day but had no photo, so you lost ${points}.`;
    } else {
      text = `You fell short of ${w.times} times your usual day, with ${shortfall(w)}, and lost `
        + `${points}.`;
    }
  } else if (w.locked && has) {
    if (w.reached && w.photo) {
      text = 'You did it, with a photo. The points are yours at your midnight.';
    } else if (w.reached) {
      const add = s.checked_in_today ? 'Add' : 'Now complete your day and add';
      text = `You did ${w.times} times your usual day. ${add} a photo before your midnight: `
        + 'without one the wager is lost.';
    } else {
      text = `Today is the day. Do ${w.times} times your usual day before your midnight`
        + `${w.photo ? '. Your photo is in.' : ', and add a photo.'}`;
    }
    meter = true;
    stakeOf = w;
  } else if (w.locked) {
    text = 'You did not set a final wager. Nothing to win, nothing to lose.';
  } else if (picking) {
    text = 'If you like, pick how many times your usual day you will do on December 31. The '
      + 'more you pick, the more points you win, or lose. Without a wager nothing happens.';
    stakeOf = w.options.find((o) => o.times === wagerTimes && o.fits) || null;
  } else if (has) {
    text = `Your wager is set. You can change or remove it until the end of ${deadline}.`;
    stakeOf = w;
  } else if (w.usual_day) {
    text = 'There is nothing to wager yet: it takes a few points first. You have until the '
      + `end of ${deadline}.`;
  } else {
    text = 'Your usual day comes from the days you have finished, and none of them has work '
      + `logged yet.${s.today < w.deadline ? ' Log some today and come back tomorrow.' : ''}`;
  }

  $('wager-text').textContent = text;
  $('wager-progress').hidden = !meter;
  if (meter) {
    renderWagerProgress(w);
  }

  $('wager-pick').hidden = !picking;
  $('wager-pick-end').hidden = !picking;
  if (picking) {
    $('wager-usual').replaceChildren('Your usual day: ', el('b', {}, amounts(w.usual_day)),
      '. It is your average over the days you logged.');
    renderChoices(w);
    $('wager-pick-save').hidden = !stakeOf;
    $('wager-pick-save').textContent = stakeOf ? `Set the wager at ${stakeOf.times} times` : '';
    $('wager-pick-close').hidden = !has;
  }
  renderStake(stakeOf, w, s);
  $('wager-actions').hidden = !(has && w.open && !picking);
}

function setupWager() {
  if (!$('wager-pick')) {
    return;
  }

  $('wager-change').addEventListener('click', () => {
    wagerEditing = true;
    wagerTimes = ctx.state().wager.times;
    showText('wager-pick-error', '');
    renderWager(ctx.state());
    $('wager-choices').querySelector('[aria-pressed="true"]')?.focus();
  });

  $('wager-pick-close').addEventListener('click', () => {
    wagerEditing = false;
    renderWager(ctx.state());
  });

  $('wager-clear').addEventListener('click', async (event) => {
    const removed = await act(() => api.clearWager(ctx.token()), 'wager-list-error',
      event.currentTarget);
    if (removed) {
      wagerEditing = false;
      wagerTimes = null;
      renderWager(ctx.state());
    }
  });

  $('wager-pick-save').addEventListener('click', async (event) => {
    const saved = await act(() => api.setWager(ctx.token(), wagerTimes), 'wager-pick-error',
      event.currentTarget);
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
  if (s.phase !== 'during' || h.open === false) {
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
  if (w.times) {
    return { text: `${w.times} times your usual day${w.locked ? ', today' : ''}`,
      due: w.locked };
  }
  return { text: w.locked ? 'Not set' : `Optional, by ${day(w.deadline)}` };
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

  const usual = s.duel_target > s.target_day
    ? ` In a duel your usual day counts, as it is more: ${formatPoints(s.duel_target)}.` : '';
  $('moves-target').textContent = s.phase === 'during'
    ? `Your target day today: ${formatPoints(s.target_day)}.${usual} Work points are what you `
      + 'log, without bonuses or theme days.'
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

  // The radio episodes, once: a play button joins each finished duel that has one.
  loadEpisodes().then((list) => {
    radioEpisodes = list;
    if (list.length && ctx.state()) {
      renderDuels(ctx.state());
    }
  });

  $('heist-open').addEventListener('click', () => {
    heistOpen = !heistOpen;
    renderHeist(ctx.state());
  });
}
