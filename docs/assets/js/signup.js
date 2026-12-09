// Sign-up page: name, email, code, time zone, three activity cards, summary, submit,
// confirmation.

import { api, checkinLink, readToken, rememberName, rememberToken } from './api.js';
import {
  ZONES, animateNumber, browserZone, buildPicker, el, formatDate, writeSummary, zoneTime,
} from './ui.js';

const $ = (id) => document.getElementById(id);

const form = $('form');
const submit = $('submit');
const summary = $('summary');
const formError = $('form-error');

const picker = buildPicker($('picker'), { miles: null, pushups: null, situps: null }, refresh);

// The five zones, with the browser's own preselected when it is one of them.
$('tz').replaceChildren(...ZONES.map((zone) => el('option', { value: zone.tz },
  `${zone.label} (${zone.city})`)));
$('tz').value = browserZone();

function refresh(commitment) {
  const valid = writeSummary(summary, commitment);
  submit.disabled = !valid;
}

function setFieldError(field, message) {
  const wrap = $(`field-${field}`);
  const hint = $(`hint-${field}`);
  if (!hint.dataset.rest) {
    hint.dataset.rest = hint.textContent;
  }
  wrap.classList.toggle('bad', Boolean(message));
  hint.textContent = message || hint.dataset.rest;
}

function validate() {
  const name = $('name').value.trim().replace(/\s+/g, ' ');
  const email = $('email').value.trim();
  const pin = $('pin').value.trim();

  const nameError = name.length < 1 || name.length > 30 ? 'Enter a name of 1 to 30 characters.'
    : /[<>]/.test(name) ? 'Leave out < and >.' : '';
  const emailError = /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email) ? ''
    : 'Enter a valid email address.';

  const pinError = /^[0-9]{6}$/.test(pin) ? '' : 'Choose a code of exactly 6 digits.';

  setFieldError('name', nameError);
  setFieldError('email', emailError);
  setFieldError('pin', pinError);

  if (nameError) {
    $('name').focus();
  } else if (emailError) {
    $('email').focus();
  } else if (pinError) {
    $('pin').focus();
  }
  return nameError || emailError || pinError ? null : { name, email, pin, tz: $('tz').value };
}

function showWelcome(state) {
  rememberToken(state.token);
  rememberName(state.name);
  const link = checkinLink(state.token);

  $('welcome-title').textContent = `Welcome, ${state.name}.`;
  writeSummary($('welcome-summary'), state.commitment, 'You committed to');
  $('welcome-zone').textContent = zoneTime(state.tz || $('tz').value);
  $('welcome-open').href = link;
  $('welcome-link').textContent = link;

  $('welcome-copy').addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(link);
      $('welcome-copy').textContent = 'Copied';
    } catch (error) {
      $('welcome-copy').textContent = 'Press and hold the link to copy it';
    }
  });

  $('signup').hidden = true;
  $('returning').hidden = true;
  $('welcome').hidden = false;
  $('welcome').scrollIntoView({ behavior: 'smooth', block: 'start' });
}

form.addEventListener('submit', async (event) => {
  event.preventDefault();
  formError.hidden = true;

  const who = validate();
  if (!who) {
    return;
  }

  submit.disabled = true;
  submit.textContent = 'Joining…';

  try {
    const state = await api.signUp({ ...who, ...picker.get() });
    showWelcome(state);
  } catch (error) {
    if (error.code === 'email_taken' || error.code === 'bad_email') {
      setFieldError('email', error.message);
      $('email').focus();
    } else if (error.code === 'bad_name') {
      setFieldError('name', error.message);
      $('name').focus();
    } else if (error.code === 'bad_pin') {
      setFieldError('pin', error.message);
      $('pin').focus();
    } else if (error.code === 'bad_tz') {
      setFieldError('tz', error.message);
      $('tz').focus();
    } else if (error.code === 'signup_closed') {
      showClosed();
    } else {
      formError.textContent = error.message;
      formError.hidden = false;
    }
    submit.disabled = false;
    submit.textContent = 'Join the challenge';
  }
});

for (const field of ['name', 'email', 'pin', 'tz']) {
  $(field).addEventListener('input', () => setFieldError(field, ''));
}

function showClosed() {
  $('signup').hidden = true;
  $('closed').hidden = false;
}

// Live head count, and whether sign-up is still open.
async function loadStatus() {
  try {
    const board = await api.leaderboard();
    animateNumber($('count'), board.total, 1, 600);

    // The closing day comes from the database, so reopening sign-up needs no new page.
    if (/^\d{4}-\d{2}-\d{2}$/.test(board.signup_deadline || '')) {
      for (const node of document.querySelectorAll('[data-fill="deadline"]')) {
        node.textContent = formatDate(board.signup_deadline);
      }
    }
    if (!board.signup_open && $('welcome').hidden) {
      showClosed();
    }
  } catch (error) {
    // The form still works; the count just stays at zero.
  }
}

refresh(picker.get());
$('returning').hidden = !readToken();
loadStatus();
