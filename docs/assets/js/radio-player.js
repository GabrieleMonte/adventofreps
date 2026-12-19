// Advent of Reps Radio: the mini player and the play buttons, shared by every page.
//
// One <audio> element in a bar at the bottom of the page, with play and pause, a progress
// bar that works from the keyboard, the episode's title and a close button. It never starts
// by itself: only a tap on a play button starts it. Moving to another page keeps the episode
// and the place in it (sessionStorage), and the bar comes back paused there.
//
// Episodes come from radio_list() (supabase/radio.sql), fetched once per page.

import { api, radioUrl } from './api.js';
import { el } from './ui.js';

const STATE_KEY = 'aor_radio';
const SAVE_EVERY_MS = 2000;

let episodesPromise = null;
let current = null;           // { id, title, path, seconds }
let bar = null;
let audio = null;
let lastSave = 0;
const buttons = new Set();    // play buttons on the page, kept in step with the player

// ---------------------------------------------------------------------------------------
// Episodes
// ---------------------------------------------------------------------------------------

// Every ready, public episode (newest first), or [] when the list cannot be read.
export function loadEpisodes() {
  if (!episodesPromise) {
    episodesPromise = api.radioList()
      .then((reply) => (Array.isArray(reply?.episodes) ? reply.episodes : []))
      .catch(() => []);
  }
  return episodesPromise;
}

// The episode of one duel: by its id, or else by its day and the two athletes' public ids.
export function findEpisode(episodes, { duelId = null, day = null, ids = [] } = {}) {
  return episodes.find((episode) => episode.duel_id && (duelId ? episode.duel_id === duelId
    : episode.day === day && Array.isArray(episode.sides)
      && ids.every((id) => episode.sides.some((side) => side.public_id === id)))) || null;
}

// "2:35"
export function formatLength(seconds) {
  const total = Math.max(0, Math.round(Number(seconds) || 0));
  return `${Math.floor(total / 60)}:${String(total % 60).padStart(2, '0')}`;
}

// ---------------------------------------------------------------------------------------
// The bar
// ---------------------------------------------------------------------------------------

function saveState(force = false) {
  if (!current || !audio) {
    return;
  }
  const time = Date.now();
  if (!force && time - lastSave < SAVE_EVERY_MS) {
    return;
  }
  lastSave = time;
  try {
    sessionStorage.setItem(STATE_KEY, JSON.stringify({ ...current, at: audio.currentTime }));
  } catch (error) {
    // Private browsing: the bar just does not follow to the next page.
  }
}

function clearState() {
  try {
    sessionStorage.removeItem(STATE_KEY);
  } catch (error) {
    // Nothing to clear.
  }
}

function playing() {
  return Boolean(audio && current && !audio.paused && !audio.ended);
}

function syncButtons() {
  for (const button of buttons) {
    if (!button.isConnected) {
      buttons.delete(button);
      continue;
    }
    const on = playing() && button.dataset.episode === current.id;
    button.setAttribute('aria-pressed', String(on));
    button.querySelector('.radio-play-word').textContent = on ? 'Pause' : 'Listen';
  }
}

function syncBar() {
  if (!bar) {
    return;
  }
  const length = audio.duration && Number.isFinite(audio.duration) ? audio.duration
    : current?.seconds || 0;
  const toggle = bar.querySelector('.radio-toggle');
  toggle.textContent = playing() ? 'Pause' : 'Play';
  toggle.setAttribute('aria-label', `${playing() ? 'Pause' : 'Play'} ${current?.title || ''}`);
  const range = bar.querySelector('.radio-progress');
  range.max = String(Math.max(1, Math.round(length)));
  range.value = String(Math.round(audio.currentTime));
  range.setAttribute('aria-valuetext',
    `${formatLength(audio.currentTime)} of ${formatLength(length)}`);
  bar.querySelector('.radio-time').textContent =
    `${formatLength(audio.currentTime)} / ${formatLength(length)}`;
  syncButtons();
}

function buildBar() {
  if (bar) {
    return;
  }
  audio = new Audio();
  audio.preload = 'none';
  for (const name of ['play', 'pause', 'ended', 'loadedmetadata']) {
    audio.addEventListener(name, () => {
      syncBar();
      saveState(true);
    });
  }
  audio.addEventListener('timeupdate', () => {
    syncBar();
    saveState();
  });
  audio.addEventListener('error', () => {
    bar.querySelector('.radio-time').textContent = 'The audio did not load.';
  });

  const range = el('input', {
    class: 'radio-progress', type: 'range', min: '0', max: '1', step: '1', value: '0',
    'aria-label': 'Position in the episode',
  });
  range.addEventListener('input', () => {
    audio.currentTime = Number(range.value);
    syncBar();
  });

  bar = el('div', { class: 'radio-bar', role: 'region', 'aria-label': 'Radio player' },
    el('button', {
      class: 'radio-toggle', type: 'button',
      onclick: () => (playing() ? audio.pause() : start()),
    }, 'Play'),
    el('div', { class: 'radio-meta' },
      el('a', { class: 'radio-title', href: 'radio.html' }, ''),
      el('span', { class: 'radio-time caption muted num' }, '0:00')),
    range,
    el('button', {
      class: 'radio-close', type: 'button', 'aria-label': 'Close the player',
      onclick: close,
    }, '\u00d7'));
  document.body.append(bar);
}

function show(episode, at = 0) {
  buildBar();
  const same = current && current.id === episode.id;
  current = {
    id: episode.id, title: episode.title, path: episode.audio_path, seconds: episode.seconds,
  };
  if (!same) {
    audio.src = radioUrl(current.path);
    audio.currentTime = 0;
    if (at > 0) {
      audio.addEventListener('loadedmetadata', () => {
        audio.currentTime = Math.min(at, audio.duration || at);
        syncBar();
      }, { once: true });
      audio.preload = 'metadata';
      audio.load();
    }
  }
  const title = bar.querySelector('.radio-title');
  title.textContent = current.title;
  title.href = `radio.html#episode-${current.id}`;
  bar.hidden = false;
  document.body.classList.add('has-radio-bar');
  syncBar();
}

function start() {
  audio.play().catch(() => {
    bar.querySelector('.radio-time').textContent = 'Tap play again to listen.';
  });
}

function close() {
  if (audio) {
    audio.pause();
  }
  if (bar) {
    bar.hidden = true;
  }
  document.body.classList.remove('has-radio-bar');
  current = null;
  clearState();
  syncButtons();
}

// Plays an episode from the start of where it was, or pauses it when it is playing.
export function toggleEpisode(episode) {
  if (playing() && current.id === episode.id) {
    audio.pause();
    return;
  }
  show(episode);
  start();
}

// A play button for an episode: "Listen · 2:35", "Pause" while it plays.
export function playButton(episode, { label = 'Listen' } = {}) {
  const button = el('button', {
    class: 'radio-play', type: 'button', 'data-episode': episode.id, 'aria-pressed': 'false',
    'aria-label': `Play the radio episode: ${episode.title}`,
    onclick: () => toggleEpisode(episode),
  },
  el('span', { class: 'radio-play-icon', 'aria-hidden': 'true' }),
  el('span', { class: 'radio-play-word' }, label),
  el('span', { class: 'radio-play-length muted' }, ` \u00b7 ${formatLength(episode.seconds)}`));
  buttons.add(button);
  queueMicrotask(syncButtons);
  return button;
}

// The episode that was playing on the previous page comes back, paused where it was.
function restore() {
  let saved = null;
  try {
    saved = JSON.parse(sessionStorage.getItem(STATE_KEY) || 'null');
  } catch (error) {
    saved = null;
  }
  if (saved && typeof saved.id === 'string' && typeof saved.path === 'string') {
    show({
      id: saved.id, title: saved.title || 'Advent of Reps Radio', audio_path: saved.path,
      seconds: saved.seconds,
    }, Number(saved.at) || 0);
  }
}

addEventListener('pagehide', () => saveState(true));
restore();
