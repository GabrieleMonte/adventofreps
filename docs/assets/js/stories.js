// Stories: the leaderboard's stories full screen, one athlete's day at a time. A photo (or
// the note, or the song's cover, on a plain card), the athlete, the day and its numbers on
// top, the song and the note at the bottom. A story with a song plays its 15 seconds and
// then moves on; one without lasts STILL_MS. Tap the right of the card for the next story,
// the left for the one before; press and hold to pause; swipe down, the X or Esc to close;
// arrow keys on a keyboard. Built entirely here, so a page cached from before stories needs
// no markup for it.

import {
  artworkAt, holdSong, playSong, preloadSong, setSongMuted, songProgress, songStrip, stopSong,
} from './songs.js';
import { el } from './ui.js';

const STILL_MS = 5000;           // a story without a song (or whose song cannot play)
const SOUND_WAIT_MS = 6000;      // a song that has not started by then plays as a still
const HOLD_MS = 220;             // a press longer than this pauses instead of navigating
const SWIPE_CLOSE_PX = 90;       // a downward swipe this long closes the stories
const COVER_TOLERANCE = 0.22;    // |log(photo ratio / card ratio)| under which a photo fills

const ICONS = {
  close: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" '
    + 'stroke-linecap="round" aria-hidden="true"><path d="M6 6l12 12M18 6 6 18"/></svg>',
  sound: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" '
    + 'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
    + '<path d="M4 9.5h3.5L12 5.5v13l-4.5-4H4z"/><path d="M15.5 9a4.5 4.5 0 0 1 0 6"/>'
    + '<path d="M18 6.5a8 8 0 0 1 0 11"/></svg>',
  muted: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" '
    + 'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
    + '<path d="M4 9.5h3.5L12 5.5v13l-4.5-4H4z"/><path d="M16 9.5l5 5M21 9.5l-5 5"/></svg>',
  prev: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" '
    + 'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
    + '<path d="M14.5 6 8.5 12l6 6"/></svg>',
  next: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" '
    + 'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
    + '<path d="M9.5 6l6 6-6 6"/></svg>',
};

const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');

let ui = null;                   // the viewer's elements, built on first use
let groups = [];                 // [{ title, items: [story] }], newest day first
let at = { group: 0, item: 0 };
let opener = null;               // the element to focus again on close
let savedOverflow = '';
let muted = false;
let hooks = {};                  // { onShow(story), onClose() } of the current opening

// The clock of the story in view.
let mode = 'still';              // 'still' (timed) or 'sound' (follows the song)
let elapsed = 0;                 // ms, for a still
let lastTick = 0;
let ready = false;               // the photo has loaded (or there is none)
let held = false;                // press-and-hold, or the tab is hidden
let soundTimer = 0;
let frame = 0;
let serial = 0;                  // increases with every story shown, to drop stale callbacks

// ---------------------------------------------------------------------------------------
// Building the viewer
// ---------------------------------------------------------------------------------------

function build() {
  const close = el('button', {
    class: 'story-icon', type: 'button', 'aria-label': 'Close stories', html: ICONS.close,
    onclick: () => closeStories(),
  });
  const mute = el('button', {
    class: 'story-icon', type: 'button', 'aria-pressed': 'false', 'aria-label': 'Mute',
    html: ICONS.sound, onclick: () => setMuted(!muted),
  });
  const prev = el('button', {
    class: 'story-step story-prev', type: 'button', 'aria-label': 'Previous story',
    html: ICONS.prev, onclick: () => step(-1),
  });
  const next = el('button', {
    class: 'story-step story-next', type: 'button', 'aria-label': 'Next story',
    html: ICONS.next, onclick: () => step(1),
  });

  const parts = {
    bars: el('div', { class: 'story-bars', 'aria-hidden': 'true' }),
    name: el('span', { class: 'story-name' }),
    when: el('span', { class: 'story-when' }),
    stats: el('p', { class: 'story-stats num' }),
    backdrop: el('img', { class: 'story-backdrop', alt: '', 'aria-hidden': 'true' }),
    photo: el('img', { class: 'story-photo', alt: '' }),
    plain: el('div', { class: 'story-plain' }),
    song: el('div', { class: 'story-song' }),
    note: el('p', { class: 'story-note' }),
    live: el('p', { class: 'visually-hidden', 'aria-live': 'polite' }),
  };

  const card = el('div', { class: 'story-card', tabindex: '-1' },
    el('div', { class: 'story-media' }, parts.backdrop, parts.photo, parts.plain),
    el('div', { class: 'story-top' },
      parts.bars,
      el('div', { class: 'story-head' },
        el('p', { class: 'story-who' }, parts.name, parts.when),
        mute, close),
      parts.stats),
    el('div', { class: 'story-bottom' }, parts.song, parts.note),
    parts.live);

  const dialog = el('dialog', {
    class: 'stories', 'aria-label': 'Stories', 'aria-roledescription': 'stories',
  }, prev, card, next);
  document.body.append(dialog);

  parts.photo.addEventListener('load', () => photoReady(parts.photo));
  parts.photo.addEventListener('error', () => photoFailed());

  dialog.addEventListener('cancel', (event) => {
    event.preventDefault();
    closeStories();
  });
  dialog.addEventListener('keydown', onKey);
  setupPointer(card);

  document.addEventListener('visibilitychange', () => {
    if (dialog.open) {
      setHeld(document.visibilityState !== 'visible');
    }
  });

  ui = { dialog, card, mute, close, ...parts };
}

// ---------------------------------------------------------------------------------------
// Open, close, move
// ---------------------------------------------------------------------------------------

// Opens the stories. `days`: [{ title, items }], newest day first; each item is
// { key, name, image (URL or null), note, song (a clean song or null), stats (one line) }.
// Starts at item `item` of day `day`. `from` is the element to focus again on close.
// `onShow(story)` is called for every story put in view, `onClose()` once the stories close.
export function openStories(days, {
  day = 0, item = 0, from = null, onShow = null, onClose = null,
} = {}) {
  groups = days.filter((group) => group.items.length > 0);
  if (groups.length === 0) {
    return;
  }
  if (!ui) {
    build();
  }

  at = {
    group: Math.min(Math.max(0, day), groups.length - 1),
    item: 0,
  };
  at.item = Math.min(Math.max(0, item), groups[at.group].items.length - 1);
  opener = from || document.activeElement;
  hooks = { onShow, onClose };

  // The mute button keeps its setting from one opening to the next; the page is never muted.
  setSongMuted(muted);
  if (!ui.dialog.open) {
    savedOverflow = document.documentElement.style.overflow;
    document.documentElement.style.overflow = 'hidden';
    ui.dialog.showModal();
  }
  ui.card.focus({ preventScroll: true });
  show();
  loop();
}

export function closeStories() {
  if (!ui || !ui.dialog.open) {
    return;
  }
  serial += 1;
  clearTimeout(soundTimer);
  cancelAnimationFrame(frame);
  stopSong();
  setSongMuted(false);
  held = false;
  ui.dialog.classList.remove('held');
  ui.card.style.transform = '';

  ui.dialog.close();
  document.documentElement.style.overflow = savedOverflow;
  if (opener && opener.isConnected) {
    opener.focus({ preventScroll: true });
  }
  opener = null;

  const closed = hooks.onClose;
  hooks = {};
  closed?.();
}

// The next (+1) or previous (-1) story. Past the last story of a day come the stories of the
// day before; past the very last one, the stories close.
function step(direction) {
  const items = groups[at.group].items;
  if (direction > 0) {
    if (at.item + 1 < items.length) {
      at.item += 1;
    } else if (at.group + 1 < groups.length) {
      at = { group: at.group + 1, item: 0 };
    } else {
      closeStories();
      return;
    }
  } else if (at.item > 0) {
    at.item -= 1;
  } else if (at.group > 0) {
    at = { group: at.group - 1, item: groups[at.group - 1].items.length - 1 };
  }
  show();
}

// The first story of the next (+1, earlier) or previous (-1, later) day.
function stepDay(direction) {
  const target = at.group + direction;
  if (target >= 0 && target < groups.length) {
    at = { group: target, item: 0 };
    show();
  }
}

function setMuted(on) {
  muted = on;
  setSongMuted(on);
  ui.mute.innerHTML = on ? ICONS.muted : ICONS.sound;
  ui.mute.setAttribute('aria-pressed', String(on));
  ui.mute.setAttribute('aria-label', on ? 'Unmute' : 'Mute');
}

function setHeld(on) {
  if (held === on) {
    return;
  }
  held = on;
  ui.dialog.classList.toggle('held', on);
  if (mode === 'sound') {
    holdSong(on);
  }
}

// ---------------------------------------------------------------------------------------
// One story
// ---------------------------------------------------------------------------------------

function current() {
  return groups[at.group].items[at.item];
}

// The story after the one in view, across days, or null.
function upcoming() {
  const items = groups[at.group].items;
  if (at.item + 1 < items.length) {
    return items[at.item + 1];
  }
  return at.group + 1 < groups.length ? groups[at.group + 1].items[0] : null;
}

function show() {
  const story = current();
  const items = groups[at.group].items;
  serial += 1;
  const shown = serial;

  clearTimeout(soundTimer);
  elapsed = 0;
  lastTick = performance.now();
  held = false;
  ui.dialog.classList.remove('held');

  // Progress: one segment per story of the day.
  ui.bars.replaceChildren(...items.map((_, index) => el('span', { class: 'story-seg' },
    el('span', {
      class: 'story-fill',
      style: `transform: scaleX(${index < at.item ? 1 : 0})`,
    }))));

  ui.name.textContent = story.name;
  ui.when.textContent = groups[at.group].title;
  ui.stats.textContent = story.stats || '';
  ui.stats.hidden = !story.stats;
  ui.live.textContent = `${story.name}, ${groups[at.group].title}, story ${at.item + 1} `
    + `of ${items.length}.`;

  // The picture: the photo; otherwise the note, or the song's cover, on a plain card.
  ui.card.classList.toggle('has-photo', Boolean(story.image));
  ui.backdrop.hidden = !story.image;
  ui.photo.hidden = !story.image;
  ui.plain.hidden = Boolean(story.image);
  if (story.image) {
    ready = false;
    ui.photo.classList.remove('cover');
    ui.photo.alt = `${story.name}, ${groups[at.group].title}`;
    ui.photo.src = story.image;
    ui.backdrop.src = story.image;
    if (ui.photo.complete && ui.photo.naturalWidth > 0) {
      photoReady(ui.photo);
    }
  } else {
    ready = true;
    ui.photo.removeAttribute('src');
    ui.backdrop.removeAttribute('src');
    plainCard(story);
  }

  // The bottom: the song, and the note when the card does not already show it.
  ui.song.replaceChildren(...(story.song
    ? [songStrip(story.song, { key: story.key, play: false, artSize: 160 })] : []));
  ui.song.hidden = !story.song;
  const noteOnCard = !story.image && Boolean(story.note);
  ui.note.textContent = story.note && !noteOnCard ? `“${story.note}”` : '';
  ui.note.hidden = !story.note || noteOnCard;

  // Sound: the song plays from its start and decides how long the story lasts. A song that
  // fails, or has not started after SOUND_WAIT_MS, leaves a still of STILL_MS.
  if (story.song) {
    mode = 'sound';
    playSong(story.key, story.song, {
      onEnd: () => shown === serial && step(1),
      onFail: () => shown === serial && silent(),
    });
    soundTimer = setTimeout(() => {
      if (shown === serial && songProgress() === 0) {
        silent();
      }
    }, SOUND_WAIT_MS);
  } else {
    mode = 'still';
    stopSong();
  }

  preload(upcoming());
  hooks.onShow?.(story);
}

// The song cannot play: the story stays as a still.
function silent() {
  clearTimeout(soundTimer);
  stopSong();
  mode = 'still';
  elapsed = 0;
  lastTick = performance.now();
}

function plainCard(story) {
  if (story.note) {
    ui.plain.replaceChildren(el('p', { class: 'story-plain-note' }, `“${story.note}”`));
  } else if (story.song) {
    ui.plain.replaceChildren(el('img', {
      class: 'story-plain-art', src: artworkAt(story.song, 600), alt: '',
    }));
  } else {
    ui.plain.replaceChildren();
  }
}

// A photo close to the card's shape fills it; any other is shown whole over a blurred copy.
function photoReady(photo) {
  if (photo.hidden || !photo.naturalWidth) {
    return;
  }
  const card = ui.card.getBoundingClientRect();
  const fit = Math.abs(Math.log((photo.naturalWidth / photo.naturalHeight)
    / (card.width / card.height)));
  photo.classList.toggle('cover', fit < COVER_TOLERANCE);
  ready = true;
  lastTick = performance.now();
}

function photoFailed() {
  const story = current();
  if (!story || !story.image) {
    return;
  }
  ui.photo.hidden = true;
  ui.backdrop.hidden = true;
  ui.plain.hidden = false;
  plainCard(story);
  if (!story.note && !story.song) {
    ui.plain.replaceChildren(el('p', { class: 'story-plain-note muted' },
      'The photo did not load.'));
  }
  ready = true;
}

function preload(story) {
  if (!story) {
    return;
  }
  if (story.image) {
    new Image().src = story.image;
  }
  if (story.song) {
    preloadSong(story.song);
  }
}

// ---------------------------------------------------------------------------------------
// The clock: fills the current segment and moves on when a still is over
// ---------------------------------------------------------------------------------------

function loop() {
  cancelAnimationFrame(frame);
  const tick = (time) => {
    if (!ui.dialog.open) {
      return;
    }
    const delta = time - lastTick;
    lastTick = time;

    let fraction;
    if (mode === 'sound') {
      fraction = songProgress();
    } else {
      if (ready && !held) {
        elapsed += Math.min(delta, 250);
      }
      fraction = elapsed / STILL_MS;
    }

    const fill = ui.bars.children[at.item]?.firstChild;
    if (fill) {
      fill.style.transform = `scaleX(${Math.min(1, fraction)})`;
    }
    if (mode === 'still' && fraction >= 1) {
      step(1);
    }
    frame = requestAnimationFrame(tick);
  };
  frame = requestAnimationFrame(tick);
}

// ---------------------------------------------------------------------------------------
// Touch, mouse and keys
// ---------------------------------------------------------------------------------------

function setupPointer(card) {
  let down = null;               // { x, y, time, id }
  let holdTimer = 0;

  card.addEventListener('pointerdown', (event) => {
    if (event.target.closest('button, a') || (event.button ?? 0) !== 0) {
      return;
    }
    down = { x: event.clientX, y: event.clientY, time: performance.now(), id: event.pointerId };
    try {
      card.setPointerCapture(event.pointerId);
    } catch (error) {
      // No capture (an old browser, or the pointer is already gone): taps still work.
    }
    clearTimeout(holdTimer);
    holdTimer = setTimeout(() => down && setHeld(true), HOLD_MS);
  });

  card.addEventListener('pointermove', (event) => {
    if (!down || event.pointerId !== down.id) {
      return;
    }
    const dy = event.clientY - down.y;
    if (dy > 12 && Math.abs(event.clientX - down.x) < dy) {
      clearTimeout(holdTimer);
      setHeld(true);
      if (!reducedMotion.matches) {
        card.style.transform = `translateY(${dy}px)`;
      }
    }
  });

  const release = (event, cancelled) => {
    if (!down || event.pointerId !== down.id) {
      return;
    }
    clearTimeout(holdTimer);
    const dx = event.clientX - down.x;
    const dy = event.clientY - down.y;
    const long = performance.now() - down.time >= HOLD_MS;
    down = null;
    card.style.transform = '';

    if (!cancelled && dy > SWIPE_CLOSE_PX && Math.abs(dx) < dy) {
      closeStories();
      return;
    }
    if (held) {
      setHeld(false);
      return;
    }
    if (cancelled || long || Math.hypot(dx, dy) > 12) {
      return;
    }

    // A tap: the left third goes back, the rest goes on.
    const bounds = card.getBoundingClientRect();
    step(event.clientX - bounds.left < bounds.width / 3 ? -1 : 1);
  };
  card.addEventListener('pointerup', (event) => release(event, false));
  card.addEventListener('pointercancel', (event) => release(event, true));

  // A long press must not open the phone's image menu.
  card.addEventListener('contextmenu', (event) => event.preventDefault());
}

function onKey(event) {
  if (event.altKey || event.ctrlKey || event.metaKey) {
    return;
  }
  const onButton = event.target.closest?.('button, a');
  const actions = {
    ArrowRight: () => step(1),
    ArrowLeft: () => step(-1),
    ArrowDown: () => stepDay(1),
    ArrowUp: () => stepDay(-1),
    PageDown: () => stepDay(1),
    PageUp: () => stepDay(-1),
    ' ': onButton ? null : () => setHeld(!held),
    m: () => setMuted(!muted),
  };
  const action = actions[event.key];
  if (action) {
    event.preventDefault();
    action();
  }
}

