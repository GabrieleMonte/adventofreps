// Check-in page: today's target, the "I did it" button, optional photo, change commitment.

import {
  api, forgetToken, photoUrl, readToken, rememberToken, storedToken, uploadPhoto,
} from './api.js';
import { confetti } from './confetti.js';
import {
  ICONS, buildCalendar, buildPicker, chosen, describe, el, formatDate, formatTimeLeft,
  formatValue, plural, writeSummary,
} from './ui.js';

const PHOTO_MAX_SIDE = 1400;     // px, longest side after shrinking
const PHOTO_QUALITY = 0.82;      // JPEG quality
const CLOCK_TICK_MS = 20000;

const $ = (id) => document.getElementById(id);
const VIEWS = ['nolink', 'before', 'todo', 'done', 'out', 'finisher'];

let token = readToken();
let state = null;
let loadedAt = 0;            // performance.now() when `state` arrived
let pendingPhoto = null;     // JPEG blob chosen before tapping "I did it"
let celebrated = false;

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
    for (const id of ['calendar-section', 'change-section', 'pin-section']) {
      $(id).hidden = true;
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

  fill('standing', `${s.remaining} still standing`);
  fillTargets(s.commitment);

  if (s.status === 'eliminated') {
    fill('out-label', `Out on day ${s.eliminated_day}`);
    fill('out-title', `You are out, ${s.name}.`);
    fill('out-text', `You missed ${formatDate(s.eliminated_on)}. `
      + `You logged ${plural(s.streak, 'day', 'days')}.`);
    show('out');
  } else if (s.status === 'finisher') {
    fill('finisher-title', `You made it, ${s.name}.`);
    show('finisher');
    celebrate = !celebrated;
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
    show('todo');
  }

  // The 25-day calendar, once the challenge has started.
  $('calendar-section').hidden = s.phase === 'before';
  buildCalendar($('calendar'), {
    totalDays: s.total_days,
    done: s.days_done,
    today: during && s.status === 'active' ? s.day_number : null,
    missed: s.eliminated_day,
    firstDay: s.first_day_number || 1,
  });

  // Changing the commitment needs at least one more day to apply to.
  const canChange = s.status === 'active' && s.today < s.end_date;
  $('change-section').hidden = !canChange;
  $('change-pending').hidden = !s.next_commitment;
  if (s.next_commitment) {
    $('change-pending').textContent = `From tomorrow: ${describe(s.next_commitment)}.`;
  }

  // The log-in code can be set or changed by anyone who is logged in.
  $('pin-section').hidden = false;
  $('pin-open').textContent = s.has_pin ? 'Change my 6-digit code' : 'Set my 6-digit code';

  if (celebrate) {
    celebrated = true;
    confetti($('confetti'));
  }
}

function renderDone() {
  const s = state;
  const lastDay = s.day_number >= s.total_days;

  fill('day-done', `Day ${s.day_number} of ${s.total_days} · logged`);
  fill('done-title', lastDay ? 'Finished.' : 'Done.');
  fill('streak', `${s.streak}`);
  fill('streak-label', s.streak === 1 ? 'day logged' : 'days in a row');
  fill('days-left', `${s.total_days - s.day_number}`);
  fill('remaining', `${s.remaining}`);
  fill('next', lastDay
    ? 'That was the last day. You did all 25.'
    : `Tomorrow: ${describe(s.next_commitment || s.commitment)}.`);

  const hasPhoto = Boolean(s.photo_path);
  $('done-photo').hidden = !hasPhoto;
  $('done-photo-add').hidden = hasPhoto;
  if (hasPhoto) {
    $('done-photo').src = photoUrl(s.photo_path);
  }
}

// ---------------------------------------------------------------------------------------
// Load and keep fresh
// ---------------------------------------------------------------------------------------

function accept(newState, options) {
  state = newState;
  loadedAt = performance.now();
  render(options);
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
  if (!state || state.phase !== 'during') {
    return;
  }
  if (secondsLeft() <= 0) {
    load();
  } else {
    fill('time-left', formatTimeLeft(secondsLeft()));
  }
}, CLOCK_TICK_MS);

document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && state) {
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

  // Not logged yet: keep the photo and send it with "I did it".
  pendingPhoto = blob;
  showError('todo-error', '');
  $('photo-thumb').src = URL.createObjectURL(blob);
  $('photo-thumb').hidden = false;
  $('photo-add-text').textContent = 'Change the photo';
});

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
  button.disabled = true;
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
    pendingPhoto = null;
    window.scrollTo({ top: 0, behavior: 'smooth' });
    if (photoFailed) {
      showError('done-error',
        'The photo did not upload. Your check-in counts. You can add the photo again.');
    }
  } catch (error) {
    showError('todo-error', error.message);
    if (['eliminated', 'challenge_over', 'not_started'].includes(error.code)) {
      load();
    }
  }

  button.disabled = false;
  button.textContent = 'I did it';
});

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

load();
