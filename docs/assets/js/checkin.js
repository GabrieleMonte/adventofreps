// Check-in page: today's target and progress, the "I did it" button, optional photo, note
// and song (songs.js), the big moves (moves.js), change commitment, change time zone.

import {
  api, forgetToken, photoUrl, readToken, rememberName, rememberToken, storedToken, uploadPhoto,
  withHints,
} from './api.js';
import { confetti } from './confetti.js';
import { renderMoves, setupMoves } from './moves.js';
import { buildProgress, extraParts } from './progress.js';
import {
  SNIPPET_SEC, START_MAX, artworkAt, cleanSong, formatClock, playSong, playingKey, sameSong,
  searchSongs, songStrip, stopSong,
} from './songs.js';
import {
  ACTIVITIES, ICONS, ZONES, buildCalendar, buildPicker, chosen, describe, el, formatAmount,
  formatCount, formatPoints, formatTimeLeft, formatValue, ordinal, plural, unitFor, writeSummary,
  zoneOf, zoneTime,
} from './ui.js';

const PHOTO_MAX_SIDE = 1400;     // px, longest side after shrinking
const PHOTO_QUALITY = 0.82;      // JPEG quality
const CLOCK_TICK_MS = 20000;
const NOTE_MAX = 140;            // characters (code points), as the database counts them
const SEARCH_WAIT_MS = 350;      // pause in typing before a song search goes out
const SEARCH_MIN = 2;            // characters before searching
const SLIDE_PLAY_MS = 250;       // pause while dragging the 15 seconds before they play
const PICKER_KEY = 'picker';     // the player's name for the song being chosen
const GAB_MAX_MS = 12000;        // Gab's moment never holds up the note step longer than this

const $ = (id) => document.getElementById(id);
const VIEWS = ['nolink', 'before', 'todo', 'done', 'finished'];

let token = readToken();
let state = null;
let loadedAt = 0;            // performance.now() when `state` arrived
let pendingPhoto = null;     // JPEG blob chosen before the day was logged
let celebrated = false;
let busy = false;            // a check-in or progress call is in flight
let lastChange = null;       // { key, amount, day }: what "Undo" would take back
let addingMore = false;      // done view: the "Add more" buttons are open
const progressLists = {};    // list id -> { signature, has, update, fail, clearErrors }
let noteAskedDay = null;     // the day the note dialog last opened by itself
let noteAuto = false;        // the note dialog is open because the day was just completed
let songAskedDay = null;     // the day the song dialog last opened by itself
let songAuto = false;        // the song dialog is open because the day was just completed
let songChoice = null;       // the song being chosen, with its start
let searchTimer = 0;
let searchAbort = null;      // the search in flight
let slideTimer = 0;
let hints = null;            // the last answer of api.hints: duel plans and pass
let hintsBusy = false;       // a hints call is in flight
let hintsAgain = false;      // the state changed while it was: ask once more after it

// Gab's congratulations when a day becomes complete (gab.js). Loaded on its own, so the page
// works the same if it is missing or broken.
let gab = null;
import('./gab.js').then((module) => {
  gab = module;
}).catch(() => {});

// Duel challenges and duel days, on top of the page (duel-prompt.js). Loaded the same way.
let duelPrompt = null;
import('./duel-prompt.js').then((module) => {
  duelPrompt = module.setupDuelPrompt({
    state: () => state,
    token: () => token,
    accept: (newState) => accept(newState),
    reload: () => load(),
    busy: () => busy,
  });
  if (state) {
    duelPrompt.update();
  }
}).catch(() => {});

// The final wager, asked on top of the page until it is answered (wager-prompt.js). Loaded the
// same way.
let wagerPrompt = null;
import('./wager-prompt.js').then((module) => {
  wagerPrompt = module.setupWagerPrompt({
    state: () => state,
    token: () => token,
    accept: (newState) => accept(newState),
    reload: () => load(),
    busy: () => busy,
  });
  if (state) {
    wagerPrompt.update();
  }
}).catch(() => {});

// ---------------------------------------------------------------------------------------
// Small render helpers
// ---------------------------------------------------------------------------------------

function fill(name, text) {
  for (const node of document.querySelectorAll(`[data-fill="${name}"]`)) {
    node.textContent = text;
  }
}

function fillTargets(commitment) {
  for (const list of document.querySelectorAll('[data-fill="targets"]')) {
    list.replaceChildren(...chosen(commitment).map((part) => el('li', {},
      el('span', { html: ICONS[part.key] }).firstChild,
      el('span', { class: 'value' }, formatValue(part.value)),
      el('span', { class: 'unit' }, part.unit))));
  }
}

function show(view) {
  $('loading').hidden = true;
  for (const name of VIEWS) {
    $(`view-${name}`).hidden = name !== view;
  }
  if (view === 'nolink') {
    for (const id of ['moves-section', 'calendar-section', 'change-section', 'tz-section',
      'pin-section', 'settings', 'duel-top']) {
      if ($(id)) {
        $(id).hidden = true;
      }
    }
  }
}

function showError(id, message) {
  $(id).textContent = message;
  $(id).hidden = !message;
}

function secondsLeft() {
  return state.seconds_left - (performance.now() - loadedAt) / 1000;
}

// ---------------------------------------------------------------------------------------
// Render the whole page from the athlete's state
// ---------------------------------------------------------------------------------------

function render({ celebrate = false } = {}) {
  const s = state;
  const during = s.phase === 'during';

  fill('score', `${formatPoints(s.score)} · ${placeOf(s)}`);
  fill('days', `${daysDone(s)} · streak ${s.streak}`);
  fill('score-today', todayText(s));
  fill('zone-time', zoneTime(s.tz));
  fillTargets(s.commitment);
  renderRule();
  renderProgress();
  renderPass();

  if (s.status === 'finished') {
    celebrate = renderFinished() && !celebrated;
    show('finished');
  } else if (s.phase === 'before') {
    fill('hello-in', `You are in, ${s.name}.`);
    show('before');
  } else if (s.checked_in_today) {
    renderDone();
    show('done');
  } else {
    fill('day', `Day ${s.day_number} of ${s.total_days}`);
    fill('hello-today', `Today, ${s.name}.`);
    fill('time-left', formatTimeLeft(secondsLeft()));
    renderNote();
    show('todo');
  }

  // Heist, duels and the final wager, under today's card.
  renderMoves();
  duelPrompt?.update();
  wagerPrompt?.update();

  // The 25-day calendar, once the challenge has started.
  $('calendar-section').hidden = s.phase === 'before';
  buildCalendar($('calendar'), {
    totalDays: s.total_days,
    done: s.days_done,
    today: during && s.status === 'active' ? s.day_number : null,
    missed: s.days_missed,
    firstDay: s.first_day_number || 1,
  });

  // Changing the commitment needs at least one more day to apply to.
  const canChange = s.status === 'active' && s.today < s.end_date;
  $('change-section').hidden = !canChange;
  $('change-pending').hidden = !s.next_commitment;
  if (s.next_commitment) {
    $('change-pending').textContent = `From tomorrow: ${describe(s.next_commitment)}.`;
  }

  renderZone(canChange);

  // The log-in code can be set or changed by anyone who is logged in.
  $('pin-section').hidden = false;
  if ($('settings')) {
    $('settings').hidden = false;
  }
  $('pin-open').textContent = s.has_pin ? 'Change my 6-digit code' : 'Set my 6-digit code';

  if (celebrate) {
    celebrated = true;
    confetti($('confetti'));
  }
}

// "3rd of 10". Athletes with the same points share a place.
function placeOf(s) {
  return `${ordinal(s.rank)} of ${s.total}`;
}

// "3 days done", or for someone who joined late "2 days done since day 3".
function daysDone(s) {
  const first = s.first_day_number || 1;
  return `${plural(s.points, 'day', 'days')} done${first > 1 ? ` since day ${first}` : ''}`;
}

// The bonus earned today (streak, tough day, theme): 0 on most days, and from an older
// database.
function bonusToday(s) {
  return Number(s.bonus_today) || 0;
}

// Today's special rule, { label, completion_bonus, double_activity, all_three_bonus }, or
// null on an ordinary day (and from an older database).
function todayRule(s) {
  return s.today_rule && typeof s.today_rule.label === 'string' ? s.today_rule : null;
}

// The name a tough day gives itself at the start of its label ("Saturday: 50 bonus points
// for completing your day." -> "Saturday"), or "Tough day".
function toughDayName(rule) {
  const match = rule ? /^([A-Z][A-Za-z ]{0,24}):\s/.exec(rule.label) : null;
  return match ? match[1] : 'Tough day';
}

// What today's bonus was earned for: "5 days in a row", "Saturday", "All three", joined
// with "and" when there are several. An older database sends no parts: the bonus was then
// always a streak bonus.
function bonusReasons(s) {
  const parts = s.bonus_today_parts || { streak: bonusToday(s), tough_day: 0, theme: 0 };
  const rule = todayRule(s);
  const reasons = [];
  if (Number(parts.streak) > 0) {
    reasons.push(`${s.streak} days in a row`);
  }
  if (Number(parts.tough_day) > 0) {
    reasons.push(toughDayName(rule));
  }
  if (Number(parts.theme) > 0) {
    reasons.push(rule && rule.all_three_bonus > 0 ? 'All three' : 'Theme day');
  }
  if (reasons.length < 2) {
    return reasons[0] || 'Bonus';
  }
  return `${reasons.slice(0, -1).join(', ')} and ${reasons[reasons.length - 1]}`;
}

// "Today: 168 points", or on a bonus day "Today: 168 points + 50 bonus" (short enough for
// one line on a phone). score_today includes the bonus, score_by_activity does not.
function todayText(s) {
  const bonus = bonusToday(s);
  if (bonus <= 0) {
    return `Today: ${formatPoints(s.score_today)}`;
  }
  return `Today: ${formatPoints(s.score_today - bonus)} + ${formatCount(bonus)} bonus`;
}

// The way to the next streak bonus: "2 more days in a row for a 75-point bonus.", or "Log
// today for a 50-point bonus." when today is the day. Empty when none can be earned before
// the last day, or when an older database sends none.
function nextBonusText(s) {
  const next = s.next_bonus;
  if (!next || s.status !== 'active') {
    return '';
  }
  const prize = `a ${formatCount(next.amount)}-point bonus`;
  if (next.days === 1 && !s.checked_in_today) {
    return `Log today for ${prize}.`;
  }
  const more = s.streak > 0 ? ' more' : '';
  return `${next.days}${more} ${next.days === 1 ? 'day' : 'days'} in a row for ${prize}.`;
}

function showLine(id, text) {
  $(id).textContent = text;
  $(id).hidden = !text;
}

// Today's special rule, one highlighted line near the top of the to-do and done views.
function renderRule() {
  const rule = todayRule(state);
  for (const node of document.querySelectorAll('[data-rule]')) {
    node.textContent = rule ? rule.label : '';
    node.hidden = !rule;
  }
}

// "1.7 miles", "46 push-ups": an amount of one activity, kept on one line, and what it adds
// when `points` is given ("50 push-ups +148").
function passAmount(key, value, points = null) {
  const activity = ACTIVITIES.find((a) => a.key === key);
  const text = `${key === 'miles' ? formatAmount(value) : formatCount(value)} `
    + unitFor(activity, value) + (points === null ? '' : ` +${formatCount(points)}`);
  return el('span', { class: 'pass-amount' }, text);
}

// Nodes joined as words: "a, b or c" (or "a, b, c" with last ', ').
function passJoin(nodes, last) {
  return nodes.flatMap((node, i) => {
    if (i === 0) {
      return [node];
    }
    return [i === nodes.length - 1 ? last : ', ', node];
  });
}

// How to move up the leaderboard as things stand (aor_pass), under today's progress:
// "You are 5th. 42 points to pass Sherry: 46 push-ups, 0.9 miles or 120 sit-ups today.
// Then 130 to pass Gab." or, when first, "You lead Sherry by 120 points." with what more of
// each adds today. Hidden outside the challenge, and when an older database sends no pass.
function renderPass() {
  const s = state;
  const p = s.pass;
  const ok = p && typeof p === 'object' && Array.isArray(p.ahead) && s.status === 'active'
    && s.phase === 'during' && (p.ahead.length > 0 || p.lead);
  const rows = [];

  if (ok && p.ahead.length > 0) {
    const [next, then] = p.ahead;
    const options = ['miles', 'pushups', 'situps']
      .filter((key) => next[key] != null)
      .map((key) => passAmount(key, next[key]));
    rows.push(el('p', {}, `You are ${ordinal(p.rank)}. `,
      el('b', {}, formatPoints(next.need)), ` to pass ${next.name}`,
      ...(options.length ? [': ', ...passJoin(options, ' or '), ' today.'] : ['.']),
      then ? ` Then ${formatCount(then.need)} to pass ${then.name}.` : ''));
    rows.push(el('p', { class: 'pass-note' }, `As things stand: ${next.name} can log too.`));
  } else if (ok) {
    const extras = [['miles', 1], ['pushups', 50], ['situps', 50]]
      .filter(([key]) => p.per_extra && p.per_extra[key] != null)
      .map(([key, amount]) => passAmount(key, amount, p.per_extra[key]));
    rows.push(el('p', {}, `You lead ${p.lead.name} by `, el('b', {}, formatPoints(p.lead.by)),
      '.', ...(extras.length ? [' More today adds to it: ', ...passJoin(extras, ', '), '.'] : [])));
    rows.push(el('p', { class: 'pass-note' }, `As things stand: ${p.lead.name} can log too.`));
  }

  for (const id of ['todo-pass', 'done-pass']) {
    if ($(id)) {                      // a page cached from before has neither
      $(id).replaceChildren(...rows.map((row) => row.cloneNode(true)));
      $(id).hidden = rows.length === 0;
    }
  }
}

// Quiet lines under "Today": after a missed day, and the next streak bonus. The streak is
// in the summary above.
function renderNote() {
  const s = state;
  const missedYesterday = s.days_missed.includes(s.day_number - 1);

  showLine('todo-note', missedYesterday ? 'Yesterday did not count. Today is yours to take.' : '');
  showLine('todo-bonus', nextBonusText(s));
}

function renderDone() {
  const s = state;
  const lastDay = s.day_number >= s.total_days;

  fill('day-done', `Day ${s.day_number} of ${s.total_days} · logged`);
  fill('done-title', lastDay ? 'Finished.' : 'Done.');
  fill('days-done', daysDone(s));
  fill('points', formatCount(s.score));
  fill('points-label', s.score === 1 ? 'point' : 'points');
  fill('place', ordinal(s.rank));
  fill('place-label', `of ${s.total}`);
  fill('streak', `${s.streak}`);

  // A bonus earned today stays in view all day, under the title, with what it was for:
  // "5 days in a row: 50 bonus points.", "5 days in a row and Saturday: 100 bonus points."
  const bonus = bonusToday(s);
  $('done-bonus-earned').hidden = bonus <= 0;
  $('done-bonus-earned').replaceChildren(...(bonus > 0
    ? [`${bonusReasons(s)}: `, el('b', {}, `${formatCount(bonus)} bonus points`), '.']
    : []));
  showLine('done-bonus-next', nextBonusText(s));

  fill('next', lastDay
    ? `That was the last day. You have ${formatPoints(s.score)} and `
      + `${s.points} of ${plural(s.possible_days, 'day', 'days')}.`
    : `Tomorrow: ${describe(s.next_commitment || s.commitment)}.`);

  // Today's photo can be changed until the day is over: a new one replaces it everywhere.
  const hasPhoto = Boolean(s.photo_path);
  $('done-photo').hidden = !hasPhoto;
  $('done-photo-add').hidden = false;
  if ($('photo-late-text')) {                 // a page cached from before has neither
    $('photo-late-text').textContent = hasPhoto ? 'Change the photo' : 'Add a selfie or photo';
    $('photo-late-help').hidden = hasPhoto;
  } else {
    $('done-photo-add').hidden = hasPhoto;
  }
  if (hasPhoto) {
    $('done-photo').src = photoUrl(s.photo_path);
  }

  // Today's public note, quietly under the photo. An older database sends no note.
  const canNote = 'note' in s;
  $('done-note-row').hidden = !canNote;
  $('done-note').hidden = !s.note;
  $('done-note').textContent = s.note ? `“${s.note}”` : '';
  $('note-open').textContent = s.note ? 'Edit note' : 'Add a note';

  renderSong();
}

// The closing view, after the athlete's last day: final points and place, then days.
// Returns true for perfect days: every one of the 25, which only someone who started on
// day 1 can have.
function renderFinished() {
  const s = state;
  const perfect = s.points === s.possible_days && s.first_day_number === 1;

  fill('finished-title', perfect ? `All ${s.possible_days} days, ${s.name}.`
    : `Finished, ${s.name}.`);
  $('finished-score').replaceChildren('You finished with ',
    el('b', {}, formatPoints(s.score)), `, ${placeOf(s)}.`);
  $('finished-text').textContent = perfect
    ? `${s.points} of ${s.possible_days} days. You did not miss a single day.`
    : `${s.points} of ${plural(s.possible_days, 'day', 'days')} done.`;
  return perfect;
}

// The lists of progress rows on the page in view: the commitment and the extra work while
// the day is open; one list of all three activities once it is logged.
function listIds() {
  return state.checked_in_today ? ['done-progress'] : ['todo-progress', 'todo-extra'];
}

// The list that holds `key`, or the first one, for an error message.
function listFor(key) {
  const lists = listIds().map((id) => progressLists[id]).filter(Boolean);
  return lists.find((list) => list.has(key)) || lists[0];
}

// Today's progress rows. They are built once per list, day and commitment and then only
// updated, so an open "Other amount" field and the keyboard focus survive a refresh.
function renderProgress() {
  const s = state;
  const view = s.checked_in_today ? 'done' : 'todo';

  // An older database sends no progress: the plain targets stay and the rows are hidden.
  const tracked = Boolean(s.progress) && typeof s.progress === 'object';
  const extras = extraParts(s.commitment);
  $('todo-targets').hidden = tracked;
  $('todo-progress').hidden = !tracked;
  $('todo-score').hidden = !tracked;
  $('todo-hint').hidden = !tracked;
  $('todo-extra-section').hidden = !tracked || extras.length === 0;
  $('done-today').hidden = !tracked;
  if (!tracked || s.status !== 'active' || s.phase !== 'during') {
    return;
  }

  const parts = {
    'todo-progress': chosen(s.commitment),
    'todo-extra': extras,
    'done-progress': [...chosen(s.commitment), ...extras],
  };
  const signature = JSON.stringify([s.today, s.commitment]);
  for (const id of listIds()) {
    if (!progressLists[id] || progressLists[id].signature !== signature) {
      progressLists[id] = {
        signature,
        ...buildProgress($(id), parts[id], {
          compact: view === 'done', onAdd: addProgress, onUndo: undoLastChange,
        }),
      };
    }

    // Everything logged today, in or outside the commitment (an older database: progress).
    progressLists[id].update(s.work_today || s.progress, {
      busy,
      open: view === 'todo' || addingMore,
      undo: lastChange && lastChange.day === s.today ? lastChange : null,
      points: s.score_by_activity || null,
      doubled: todayRule(s)?.double_activity || null,
    });
  }

  $('more-open').textContent = addingMore ? 'Close' : 'Add more';
  $('more-open').setAttribute('aria-expanded', String(addingMore));
}

// ---------------------------------------------------------------------------------------
// Load and keep fresh
// ---------------------------------------------------------------------------------------

function accept(newState, options = {}) {
  // A new day starts clean: nothing to undo, and the done view is calm again.
  if (state && newState.today !== state.today) {
    lastChange = null;
    addingMore = false;
    hints = null;
  }
  // The last hints stay in until fresh ones come (refreshHints).
  state = options.hinted ? newState : withHints(newState, hints);
  if (!options.hinted) {
    loadedAt = performance.now();
  }
  rememberName(state.name);
  render(options);
  if (!options.hinted) {
    refreshHints();
  }
}

// Asks for the hints (what wins a duel, how to pass people) after each new state, one call at
// a time, and draws them in when they come. A failure, such as an older database, leaves
// them out.
async function refreshHints() {
  if (!token) {
    return;
  }
  if (hintsBusy) {
    hintsAgain = true;
    return;
  }
  hintsBusy = true;
  try {
    hints = await api.hints(token);
    if (state) {
      accept(withHints(state, hints), { hinted: true });
    }
  } catch {
    hints = null;
  } finally {
    hintsBusy = false;
    if (hintsAgain) {
      hintsAgain = false;
      refreshHints();
    }
  }
}

async function load() {
  if (!token) {
    show('nolink');
    return;
  }

  try {
    accept(await api.getMe(token));
    rememberToken(token);
  } catch (error) {
    // A link with a wrong token (a typo in an email, say) falls back to this device's own.
    const remembered = storedToken();
    if (error.code === 'unknown_token' && remembered && remembered !== token) {
      token = remembered;
      await load();
      return;
    }

    if (error.code === 'unknown_token') {
      forgetToken();
      $('nolink-text').textContent = error.message;
      show('nolink');
    } else if (!state) {
      $('loading').replaceChildren(`${error.message} `,
        el('button', { class: 'linklike', type: 'button', onclick: load }, 'Try again'));
    }
  }
}

// The countdown, and a reload when midnight passes or the tab comes back to the front.
setInterval(() => {
  if (!state || state.phase !== 'during' || busy) {
    return;
  }
  if (secondsLeft() <= 0) {
    load();
  } else {
    fill('time-left', formatTimeLeft(secondsLeft()));
  }
}, CLOCK_TICK_MS);

document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && state && !busy) {
    load();
  }
});

// ---------------------------------------------------------------------------------------
// Photo: shrink to a JPEG in the browser, then upload
// ---------------------------------------------------------------------------------------

function loadImageElement(file) {
  return new Promise((resolve, reject) => {
    const image = new Image();
    image.onload = () => resolve(image);
    image.onerror = reject;
    image.src = URL.createObjectURL(file);
  });
}

async function toJpeg(file) {
  let source;
  try {
    source = await createImageBitmap(file, { imageOrientation: 'from-image' });
  } catch (error) {
    source = await loadImageElement(file);
  }

  const scale = Math.min(1, PHOTO_MAX_SIDE / Math.max(source.width, source.height));
  const canvas = document.createElement('canvas');
  canvas.width = Math.round(source.width * scale);
  canvas.height = Math.round(source.height * scale);
  canvas.getContext('2d').drawImage(source, 0, 0, canvas.width, canvas.height);

  const blob = await new Promise((resolve) => {
    canvas.toBlob(resolve, 'image/jpeg', PHOTO_QUALITY);
  });
  if (!blob) {
    throw new Error('photo could not be read');
  }
  return blob;
}

$('photo-add-icon').innerHTML = ICONS.camera;
$('photo-late-icon').innerHTML = ICONS.camera;
$('photo-add').addEventListener('click', () => $('photo-input').click());
$('photo-late').addEventListener('click', () => $('photo-input').click());

$('photo-input').addEventListener('change', async () => {
  const file = $('photo-input').files[0];
  $('photo-input').value = '';
  if (!file) {
    return;
  }

  let blob;
  try {
    blob = await toJpeg(file);
  } catch (error) {
    showError(state.checked_in_today ? 'done-error' : 'todo-error',
      'That file is not a photo this phone can read. Try another one.');
    return;
  }

  if (state.checked_in_today) {
    await addPhotoToLoggedDay(blob);
    return;
  }

  // Not logged yet: keep the photo and send it when the day is logged.
  pendingPhoto = blob;
  showError('todo-error', '');
  $('photo-thumb').src = URL.createObjectURL(blob);
  $('photo-thumb').hidden = false;
  $('photo-add-text').textContent = 'Change the photo';
});

function clearPendingPhoto() {
  pendingPhoto = null;
  $('photo-thumb').hidden = true;
  $('photo-add-text').textContent = 'Add a selfie or photo';
}

async function addPhotoToLoggedDay(blob) {
  showError('done-error', '');
  $('photo-late').disabled = true;

  try {
    const path = await uploadPhoto(blob, state.today);
    accept(await api.checkIn(token, path));
  } catch (error) {
    showError('done-error', `${error.message} Your check-in still counts.`);
  }
  $('photo-late').disabled = false;
}

// ---------------------------------------------------------------------------------------
// "I did it"
// ---------------------------------------------------------------------------------------

$('did-it').addEventListener('click', async () => {
  const button = $('did-it');
  primeGab();
  setBusy(true);
  button.textContent = 'Logging…';
  showError('todo-error', '');

  // The photo is optional: if it fails to upload, the check-in still goes through.
  let photoPath = null;
  let photoFailed = false;
  if (pendingPhoto) {
    try {
      photoPath = await uploadPhoto(pendingPhoto, state.today);
    } catch (error) {
      photoFailed = true;
    }
  }

  try {
    accept(await api.checkIn(token, photoPath), { celebrate: true });
    clearPendingPhoto();
    window.scrollTo({ top: 0, behavior: 'smooth' });
    if (photoFailed) {
      showError('done-error',
        'The photo did not upload. Your check-in counts. You can add the photo again.');
    }
    celebrateDay();
  } catch (error) {
    showError('todo-error', error.message);
    if (['challenge_over', 'not_started'].includes(error.code)) {
      load();
    }
  }

  button.textContent = 'I did it';
  setBusy(false);
});

// ---------------------------------------------------------------------------------------
// Progress during the day: quick-add buttons, "Other amount", "Undo", "Add more"
// ---------------------------------------------------------------------------------------

// One call at a time: "I did it" and every progress button wait for the one in flight.
function setBusy(on) {
  busy = on;
  $('did-it').disabled = on;
  if (state) {
    renderProgress();
  }
}

// Adds `amount` (negative to take some off) to today's total. Resolves true when saved.
async function addProgress(key, amount, { isUndo = false } = {}) {
  if (busy) {
    return false;
  }

  const before = state;
  const list = listFor(key);
  if (!before.checked_in_today && completesDay(before, key, amount)) {
    primeGab();
  }
  for (const id of listIds()) {
    progressLists[id]?.clearErrors();
  }
  setBusy(true);

  let result;
  try {
    result = await api.logProgress(token, key, amount);
  } catch (error) {
    setBusy(false);
    list.fail(key, error.message);
    if (['challenge_over', 'not_started'].includes(error.code)) {
      load();
    }
    return false;
  }

  // "Undo" takes back what the total really moved by: a total never goes below zero.
  const sameDay = result.today === before.today;
  const totalOf = (s) => Number((s.work_today || s.progress || {})[key] ?? 0);
  const moved = sameDay ? Math.round((totalOf(result) - totalOf(before)) * 10) / 10 : 0;
  lastChange = isUndo || !moved ? null : { key, amount: moved, day: result.today };

  // Reaching the last target logs the day: celebrate exactly as "I did it" does.
  const completed = result.completed_now === true
    || (sameDay && !before.checked_in_today && result.checked_in_today === true);

  busy = false;
  $('did-it').disabled = false;
  accept(result, { celebrate: completed });

  if (completed) {
    window.scrollTo({ top: 0, behavior: 'smooth' });
    celebrateDay();
    await attachPendingPhoto();
  }
  return true;
}

// ---------------------------------------------------------------------------------------
// The day just became complete: the confetti is already flying (render), Gab runs in, and
// once he has gone the note and song steps follow. Gab comes first because the note dialog
// is modal and raises the phone keyboard, which would cover him.
// ---------------------------------------------------------------------------------------

// Whether adding `amount` of `key` brings every activity of today's target to its target.
// Only that tap wakes Gab's sound: on an iPhone, waking it can pause the music of other apps.
function completesDay(s, key, amount) {
  const work = s.work_today || s.progress || {};
  const parts = chosen(s.commitment || {});
  return parts.length > 0 && parts.every((part) => (Number(work[part.key]) || 0)
    + (part.key === key ? amount : 0) >= part.value);
}

// Inside the tap that may complete the day, so that his sound is allowed to play.
function primeGab() {
  try {
    gab?.prime();
  } catch (error) {
    // No sound, nothing else lost.
  }
}

async function celebrateDay() {
  if (gab && state.checked_in_today) {
    let timer = 0;
    try {
      await Promise.race([
        gab.celebrate(),
        new Promise((resolve) => {
          timer = setTimeout(resolve, GAB_MAX_MS);
        }),
      ]);
    } catch (error) {
      // Gab failed: straight on to the note.
    }
    clearTimeout(timer);
    try {
      gab.skip();
    } catch (error) {
      // Already gone.
    }
  }
  askForNote();
}

function undoLastChange() {
  if (lastChange) {
    addProgress(lastChange.key, -lastChange.amount, { isUndo: true });
  }
}

// A photo picked before the day was complete is attached as a late photo would be.
async function attachPendingPhoto() {
  if (!pendingPhoto) {
    return;
  }
  const blob = pendingPhoto;
  clearPendingPhoto();
  await addPhotoToLoggedDay(blob);
}

$('more-open').addEventListener('click', () => {
  addingMore = !addingMore;
  renderProgress();
});

// ---------------------------------------------------------------------------------------
// Today's note: one public line of up to 140 characters, once the day is logged
// ---------------------------------------------------------------------------------------

// Characters as the database counts them: code points, so an emoji counts once.
function noteLength(text) {
  return [...text].length;
}

// The start of `text`, at most `count` code points long, never ending inside an emoji.
function cutNote(text, count) {
  const pieces = typeof Intl.Segmenter === 'function'
    ? [...new Intl.Segmenter(undefined, { granularity: 'grapheme' }).segment(text)]
      .map((piece) => piece.segment)
    : [...text];

  let kept = '';
  let used = 0;
  for (const piece of pieces) {
    used += noteLength(piece);
    if (used > count) {
      break;
    }
    kept += piece;
  }
  return kept;
}

// Keeps the field to one line of NOTE_MAX characters. Text that does not fit is dropped
// where it was typed or pasted, so the rest of the note stays as it was.
function limitNote() {
  const field = $('note-text');
  // Line breaks and other control characters become spaces, one for one, so the caret
  // keeps its place. The database collapses the spaces.
  const flat = field.value.replace(/[\u0000-\u001f\u007f-\u009f]/g, ' ');
  let value = flat;
  let caret = field.selectionEnd;

  if (noteLength(flat) > NOTE_MAX) {
    const after = flat.slice(caret);
    const room = NOTE_MAX - noteLength(after);
    const before = room >= 0 ? cutNote(flat.slice(0, caret), room) : '';
    value = room >= 0 ? before + after : cutNote(flat, NOTE_MAX);
    caret = room >= 0 ? before.length : value.length;
  }

  if (value !== field.value) {
    field.value = value;
    field.setSelectionRange(caret, caret);
  }

  const left = NOTE_MAX - noteLength(value);
  $('note-count').textContent = `${left}`;
  $('note-count').classList.toggle('low', left <= 10);

  // The field grows with the note, so all of it stays in view.
  field.style.height = 'auto';
  field.style.height = `${field.scrollHeight + field.offsetHeight - field.clientHeight}px`;
}

function openNote({ auto = false } = {}) {
  const hasPhoto = Boolean(state.photo_path || pendingPhoto);
  noteAuto = auto;

  $('note-help').textContent = hasPhoto
    ? 'One line, shown under your photo on the leaderboard.'
    : 'One line, shown on the leaderboard, with your photo if you add one.';
  $('note-text').value = state.note || '';
  $('note-skip').textContent = auto ? 'Skip' : 'Cancel';
  showError('note-error', '');

  $('note-dialog').showModal();
  limitNote();
  const end = $('note-text').value.length;
  $('note-text').setSelectionRange(end, end);
}

// Right after the day is completed, once a day, unless there is a note already.
function askForNote() {
  const s = state;
  if (!('note' in s) || s.note || !s.checked_in_today || noteAskedDay === s.today
    || $('note-dialog').open) {
    return;
  }
  noteAskedDay = s.today;
  openNote({ auto: true });
}

$('note-open').addEventListener('click', () => openNote());
$('note-skip').addEventListener('click', () => $('note-dialog').close());

$('note-text').addEventListener('input', (event) => {
  if (!event.isComposing) {
    limitNote();
  }
});
$('note-text').addEventListener('compositionend', limitNote);

// One line: Enter posts.
$('note-text').addEventListener('keydown', (event) => {
  if (event.key === 'Enter' && !event.isComposing) {
    event.preventDefault();
    $('note-form').requestSubmit();
  }
});

// Opened by itself, the dialog is followed by the song step; after both, the keyboard focus
// is left next to the photo button, so a photo is one step away.
function focusAfterAsking() {
  const next = state?.photo_path ? $('note-open') : $('photo-late');
  if (!next.closest('[hidden]')) {
    next.focus({ preventScroll: true });
  }
}

$('note-dialog').addEventListener('close', () => {
  if (!noteAuto) {
    return;
  }
  noteAuto = false;
  if (!askForSong()) {
    focusAfterAsking();
  }
});

$('note-form').addEventListener('submit', async (event) => {
  event.preventDefault();
  const button = $('note-post');
  const note = $('note-text').value.replace(/\s+/g, ' ').trim();

  // Nothing changed: nothing to save.
  if (note === (state.note || '')) {
    $('note-dialog').close();
    return;
  }

  button.disabled = true;
  button.textContent = 'Posting…';
  showError('note-error', '');

  try {
    accept(await api.setNote(token, note));
    $('note-dialog').close();
  } catch (error) {
    showError('note-error', error.message);
    if (['challenge_over', 'not_started'].includes(error.code)) {
      load();
    }
  }

  button.textContent = 'Post';
  button.disabled = false;
});

// ---------------------------------------------------------------------------------------
// Today's song: a track from Apple's catalogue and its 15 seconds, once the day is logged
// ---------------------------------------------------------------------------------------

// Every element the song needs. A page cached from before songs has none of them, and an
// older database sends no song: then the song stays out of the way.
const SONG_IDS = ['done-song-row', 'done-song', 'song-open', 'song-dialog', 'song-form',
  'song-title', 'song-search', 'song-status', 'song-results', 'song-pick', 'song-chosen',
  'song-start', 'song-window', 'song-error', 'song-save', 'song-skip', 'song-remove',
  'song-remove-row'];
const SONGS = SONG_IDS.every((id) => $(id)) && typeof api.setSong === 'function'
  && typeof HTMLDialogElement === 'function';

// The song under the note in the done view, with "Add a song" or "Change the song".
function renderSong() {
  if (!SONGS) {
    return;
  }
  const s = state;
  const can = 'song' in s;
  $('done-song-row').hidden = !can;
  if (!can) {
    return;
  }

  // Built again only when the song changes, so a song that is playing keeps its button.
  const song = cleanSong(s.song);
  const box = $('done-song');
  const signature = song ? JSON.stringify(song) : '';
  if (box.dataset.signature !== signature) {
    box.dataset.signature = signature;
    box.replaceChildren(...(song ? [songStrip(song, { key: `today|${s.today}` })] : []));
  }
  box.hidden = !song;
  $('song-open').textContent = song ? 'Change the song' : 'Add a song';
}

function setSongStatus(text) {
  $('song-status').textContent = text;
  $('song-status').hidden = !text;
}

function showResults(songs) {
  $('song-results').replaceChildren(...songs.map((song) => el('li', {},
    el('button', {
      class: 'song-result', type: 'button', 'aria-label': `${song.title} by ${song.artist}`,
      onclick: () => choose(song),
    },
    el('img', {
      class: 'song-art', src: artworkAt(song, 100), alt: '', loading: 'lazy',
      width: 48, height: 48,
    }),
    el('span', { class: 'song-text' },
      el('span', { class: 'song-title' }, song.title),
      el('span', { class: 'song-artist' }, song.artist))))));
  $('song-results').hidden = songs.length === 0;
}

// The chosen song and its slider. The strip is built again only for another track.
function renderChoice() {
  const has = Boolean(songChoice);
  $('song-pick').hidden = !has;
  $('song-save').disabled = !has;
  if (!has) {
    $('song-chosen').replaceChildren();
    delete $('song-chosen').dataset.track;
    return;
  }

  if ($('song-chosen').dataset.track !== String(songChoice.track_id)) {
    $('song-chosen').dataset.track = String(songChoice.track_id);
    $('song-chosen').replaceChildren(songStrip(() => songChoice, { key: PICKER_KEY }));
  }
  const slider = $('song-start');
  slider.max = String(START_MAX);
  slider.value = String(songChoice.start_sec);
  showWindow();
}

// "0:07 to 0:22", and the slider's filled part.
function showWindow() {
  const start = songChoice ? songChoice.start_sec : 0;
  $('song-window').textContent = `${formatClock(start)} to ${formatClock(start + SNIPPET_SEC)}`;
  $('song-start').style.setProperty('--p', `${(start / START_MAX) * 100}%`);
}

// A tap on a result: that song, from the start of its preview, playing straight away.
function choose(song) {
  songChoice = { ...song, start_sec: 0 };
  showError('song-error', '');
  showResults([]);
  setSongStatus('');
  renderChoice();
  playSong(PICKER_KEY, songChoice);
  $('song-start').focus({ preventScroll: true });
  $('song-pick').scrollIntoView({ block: 'nearest' });
}

async function runSearch(term) {
  searchAbort?.abort();
  const controller = new AbortController();
  searchAbort = controller;
  setSongStatus('Searching…');

  try {
    const songs = await searchSongs(term, controller.signal);
    if (controller !== searchAbort) {
      return;
    }
    showResults(songs);
    setSongStatus(songs.length ? '' : 'No songs found. Try other words.');
  } catch (error) {
    if (error.name !== 'AbortError' && controller === searchAbort) {
      showResults([]);
      setSongStatus('The search is not answering. Try again in a moment.');
    }
  }
}

function openSong({ auto = false } = {}) {
  const saved = cleanSong(state.song);
  songAuto = auto;
  songChoice = saved ? { ...saved } : null;

  stopSong();
  $('song-title').textContent = saved ? 'Your song for today' : 'A song for today?';
  $('song-skip').textContent = auto ? 'Skip' : 'Cancel';
  $('song-remove-row').hidden = !saved;
  $('song-search').value = '';
  showResults([]);
  setSongStatus('');
  showError('song-error', '');
  renderChoice();

  $('song-dialog').showModal();
  (saved ? $('song-start') : $('song-search')).focus();
}

// Right after the note step, once a day, unless there is a song already. True if it opened.
function askForSong() {
  const s = state;
  if (!SONGS || !('song' in s) || s.song || !s.checked_in_today || songAskedDay === s.today
    || $('song-dialog').open) {
    return false;
  }
  songAskedDay = s.today;
  openSong({ auto: true });
  return true;
}

async function saveSong(song, button, busyText) {
  const label = button.textContent;
  button.disabled = true;
  button.textContent = busyText;
  showError('song-error', '');

  try {
    accept(await api.setSong(token, song));
    $('song-dialog').close();
  } catch (error) {
    showError('song-error', error.message);
    if (['challenge_over', 'not_started'].includes(error.code)) {
      load();
    }
  }

  button.textContent = label;
  button.disabled = false;
}

if (SONGS) {
  $('song-open').addEventListener('click', () => openSong());
  $('song-skip').addEventListener('click', () => $('song-dialog').close());

  $('song-search').addEventListener('input', () => {
    clearTimeout(searchTimer);
    const term = $('song-search').value.trim();
    if ([...term].length < SEARCH_MIN) {
      searchAbort?.abort();
      searchAbort = null;
      showResults([]);
      setSongStatus('');
      return;
    }
    searchTimer = setTimeout(() => runSearch(term), SEARCH_WAIT_MS);
  });

  // Enter searches at once; it never saves.
  $('song-search').addEventListener('keydown', (event) => {
    if (event.key === 'Enter' && !event.isComposing) {
      event.preventDefault();
      clearTimeout(searchTimer);
      const term = $('song-search').value.trim();
      if ([...term].length >= SEARCH_MIN) {
        runSearch(term);
      }
    }
  });

  // Dragging moves the 15 seconds; they play once the finger rests or lets go.
  $('song-start').addEventListener('input', () => {
    if (!songChoice) {
      return;
    }
    songChoice = { ...songChoice, start_sec: Number($('song-start').value) };
    showWindow();
    clearTimeout(slideTimer);
    slideTimer = setTimeout(() => playSong(PICKER_KEY, songChoice), SLIDE_PLAY_MS);
  });
  $('song-start').addEventListener('change', () => {
    if (songChoice) {
      clearTimeout(slideTimer);
      playSong(PICKER_KEY, songChoice);
    }
  });

  $('song-form').addEventListener('submit', (event) => {
    event.preventDefault();
    if (!songChoice) {
      return;
    }
    const song = cleanSong(songChoice);
    if (!song) {
      showError('song-error', 'That song cannot be used. Pick another one.');
      return;
    }
    // Nothing changed: nothing to save.
    if (sameSong(song, cleanSong(state.song))) {
      $('song-dialog').close();
      return;
    }
    saveSong(song, $('song-save'), 'Saving…');
  });

  $('song-remove').addEventListener('click', () => {
    saveSong(null, $('song-remove'), 'Removing…');
  });

  $('song-dialog').addEventListener('close', () => {
    clearTimeout(searchTimer);
    clearTimeout(slideTimer);
    searchAbort?.abort();
    searchAbort = null;
    if (playingKey() === PICKER_KEY) {
      stopSong();
    }
    if (songAuto) {
      songAuto = false;
      focusAfterAsking();
    }
  });
}

// ---------------------------------------------------------------------------------------
// Change commitment
// ---------------------------------------------------------------------------------------

let changePicker = null;

function refreshChange(commitment) {
  $('change-save').disabled = !writeSummary($('change-summary'), commitment, 'You will commit to');
}

$('change-open').addEventListener('click', () => {
  const s = state;
  const current = s.next_commitment || s.commitment;

  changePicker = buildPicker($('change-picker'), current, refreshChange);
  refreshChange(changePicker.get());

  $('change-when').textContent = s.phase === 'before'
    ? 'It applies from day 1, Monday, December 7.'
    : `It starts tomorrow. Today stays at ${describe(s.commitment)}.`;

  showError('change-error', '');
  $('change-panel').hidden = false;
  $('change-open').hidden = true;
  $('change-panel').scrollIntoView({ behavior: 'smooth', block: 'start' });
});

function closeChange() {
  $('change-panel').hidden = true;
  $('change-open').hidden = false;
}

$('change-cancel').addEventListener('click', closeChange);

$('change-save').addEventListener('click', async () => {
  const button = $('change-save');
  button.disabled = true;
  showError('change-error', '');

  try {
    accept(await api.changeCommitment(token, changePicker.get()));
    closeChange();
    if (!state.next_commitment) {
      $('change-pending').textContent = 'Saved.';
      $('change-pending').hidden = false;
    }
    $('change-section').scrollIntoView({ behavior: 'smooth', block: 'center' });
  } catch (error) {
    showError('change-error', error.message);
  }
  button.disabled = false;
});

// ---------------------------------------------------------------------------------------
// Time zone: a switch starts the next day; the current zone again cancels it
// ---------------------------------------------------------------------------------------

// "tomorrow" during the challenge; before it starts a switch applies from the first day.
function zoneStart() {
  return state.phase === 'before' ? 'day 1' : 'tomorrow';
}

function renderZone(canSwitch) {
  const s = state;

  // An older database sends no zone: everyone is on Central and there is nothing to change.
  const shown = canSwitch && Boolean(s.tz);
  $('tz-section').hidden = !shown;
  if (!shown) {
    return;
  }

  const current = zoneOf(s.tz);
  const pending = s.next_tz && s.next_tz.tz !== s.tz ? s.next_tz : null;

  $('tz-current').textContent = current.label;
  $('tz-pending').hidden = !pending;
  if (pending) {
    const start = zoneStart();
    $('tz-pending-text').textContent = `From ${start}: ${zoneTime(pending.tz)}.`;
    $('tz-keep').textContent = `Stay on ${current.label}`;
    $('tz-saved').hidden = true;
  }
}

function selectedZone() {
  const picked = $('tz-picker').querySelector('input:checked');
  return picked ? picked.value : null;
}

// Nothing to save while the choice is the zone that is already set to apply.
function refreshZoneSave() {
  const s = state;
  const applies = s.next_tz ? s.next_tz.tz : s.tz;
  $('tz-save').disabled = selectedZone() === applies;
}

$('tz-open').addEventListener('click', () => {
  const s = state;
  const current = zoneOf(s.tz);
  const pending = s.next_tz && s.next_tz.tz !== s.tz ? s.next_tz.tz : null;

  $('tz-picker').replaceChildren(...ZONES.map((zone) => {
    const note = zone.tz === s.tz ? 'today' : zone.tz === pending ? `from ${zoneStart()}` : '';
    return el('label', { class: 'zone-option' },
      el('input', {
        type: 'radio', name: 'tz-choice', value: zone.tz, checked: zone.tz === (pending || s.tz),
        onchange: refreshZoneSave,
      }),
      el('span', { class: 'dot', 'aria-hidden': 'true' }),
      el('span', { class: 'zone-name' }, zone.label),
      el('span', { class: 'small muted' }, zone.city),
      note && el('span', { class: 'zone-note caption muted' }, note));
  }));

  const rule = s.phase === 'before'
    ? 'It applies from day 1.'
    : `It starts tomorrow. Today still ends at midnight, ${zoneTime(s.tz)}.`;
  $('tz-when').textContent = pending
    ? `${rule} Pick ${current.label} again to cancel the change.` : rule;

  showError('tz-error', '');
  showError('tz-keep-error', '');
  refreshZoneSave();
  $('tz-saved').hidden = true;
  $('tz-panel').hidden = false;
  $('tz-open').hidden = true;
  $('tz-panel').scrollIntoView({ behavior: 'smooth', block: 'start' });
});

function closeZone() {
  $('tz-panel').hidden = true;
  $('tz-open').hidden = false;
}

$('tz-cancel').addEventListener('click', closeZone);

async function saveZone(tz, button, errorId) {
  button.disabled = true;
  showError('tz-error', '');
  showError('tz-keep-error', '');

  try {
    accept(await api.setTimezone(token, tz));
    closeZone();
    if (!state.next_tz) {
      $('tz-saved').textContent = `Saved. You are on ${zoneTime(state.tz)}.`;
      $('tz-saved').hidden = false;
    }
    $('tz-section').scrollIntoView({ behavior: 'smooth', block: 'center' });
  } catch (error) {
    showError(errorId, error.message);
    if (error.code === 'challenge_over') {
      load();
    }
  }
  button.disabled = false;
}

$('tz-save').addEventListener('click', () => {
  saveZone(selectedZone(), $('tz-save'), 'tz-error');
});

// The shortcut next to "From tomorrow: ...": the current zone again cancels the switch.
$('tz-keep').addEventListener('click', () => {
  saveZone(state.tz, $('tz-keep'), 'tz-keep-error');
});

// ---------------------------------------------------------------------------------------
// Log in with email + 6-digit code, set the code, log out
// ---------------------------------------------------------------------------------------

$('login-form').addEventListener('submit', async (event) => {
  event.preventDefault();
  const email = $('login-email').value.trim();
  const pin = $('login-pin').value.trim();

  if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email) || !/^[0-9]{6}$/.test(pin)) {
    showError('login-error', 'Enter your email and your 6-digit code.');
    return;
  }

  $('login-submit').disabled = true;
  showError('login-error', '');

  try {
    const result = await api.logIn(email, pin);
    token = result.token;
    rememberToken(token);
    history.replaceState(null, '', 'checkin.html');
    accept(result);
  } catch (error) {
    showError('login-error', error.message);
  }
  $('login-submit').disabled = false;
});

$('pin-open').addEventListener('click', () => {
  showError('pin-error', '');
  $('pin-saved').hidden = true;
  $('pin-new').value = '';
  $('pin-panel').hidden = false;
  $('pin-open').hidden = true;
  $('pin-new').focus();
});

function closePinPanel() {
  $('pin-panel').hidden = true;
  $('pin-open').hidden = false;
}

$('pin-cancel').addEventListener('click', closePinPanel);

$('pin-panel').addEventListener('submit', async (event) => {
  event.preventDefault();
  const pin = $('pin-new').value.trim();

  if (!/^[0-9]{6}$/.test(pin)) {
    showError('pin-error', 'Choose a code of exactly 6 digits.');
    return;
  }

  $('pin-save').disabled = true;
  showError('pin-error', '');

  try {
    accept(await api.setPin(token, pin));
    closePinPanel();
    $('pin-saved').hidden = false;
  } catch (error) {
    showError('pin-error', error.message);
  }
  $('pin-save').disabled = false;
});

$('log-out').addEventListener('click', () => {
  forgetToken();
  location.href = 'checkin.html';
});

setupMoves({
  state: () => state,
  token: () => token,
  accept: (newState) => accept(newState),
  reload: () => load(),
});

load();
