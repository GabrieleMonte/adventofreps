// Songs: a track from Apple's public iTunes catalogue with each day. This module searches the
// catalogue, checks a song the way the database does (aor_clean_song in supabase/schema.sql),
// plays a day's 15 seconds and builds the song strip used on the check-in page and in the
// stories.
//
// One <audio> element plays for the whole page, so only one song is ever heard at a time,
// and iOS keeps it unlocked once a tap has started it. Nothing plays without a tap.

import { el } from './ui.js';

export const SNIPPET_SEC = 15;         // seconds of the 30-second preview that go with a day
export const START_MAX = 15;           // latest start of those seconds within the preview
const SEARCH_URL = 'https://itunes.apple.com/search';
const SEARCH_LIMIT = 15;
const ARTWORK_SIZE = 600;              // px, the stored cover art (Apple serves 100 by default)
const TEXT_MAX = 200;                  // characters of a title or an artist
const URL_MAX = 500;

// Hosts the database accepts, https only, with no spaces, quotes or angle brackets.
const URL_TAIL = '/[^\\s\\u0000-\\u001f\\u007f-\\u009f"\'<>\\\\`]*$';
const URL_RULES = {
  artwork_url: new RegExp(`^https://([a-z0-9-]+\\.)+mzstatic\\.com${URL_TAIL}`),
  preview_url: new RegExp(`^https://([a-z0-9-]+\\.)+apple\\.com${URL_TAIL}`),
  apple_music_url: new RegExp(`^https://(music|itunes)\\.apple\\.com${URL_TAIL}`),
};

const SVG_OPEN = '<svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">';
export const SONG_ICONS = {
  play: `${SVG_OPEN}<path d="M8 5.5v13l10.5-6.5z"/></svg>`,
  pause: `${SVG_OPEN}<rect x="6.5" y="5.5" width="3.8" height="13" rx="1"/>`
    + '<rect x="13.7" y="5.5" width="3.8" height="13" rx="1"/></svg>',
  note: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" '
    + 'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
    + '<path d="M9 18V5.5l10-2V16"/><circle cx="6.5" cy="18" r="2.5"/>'
    + '<circle cx="16.5" cy="16" r="2.5"/></svg>',
};

// ---------------------------------------------------------------------------------------
// Songs as data
// ---------------------------------------------------------------------------------------

function oneLine(text) {
  return typeof text === 'string' ? text.replace(/\s+/g, ' ').trim() : '';
}

function okText(text) {
  return text.length >= 1 && [...text].length <= TEXT_MAX
    && !/[\u0000-\u001f\u007f-\u009f]/.test(text);
}

function okUrl(key, url) {
  return typeof url === 'string' && url.length <= URL_MAX && URL_RULES[key].test(url);
}

// A start within the preview: 0 to START_MAX seconds, to a tenth. 0 for anything else.
export function clampStart(value) {
  const number = Number(value);
  if (!Number.isFinite(number)) {
    return 0;
  }
  return Math.round(Math.min(START_MAX, Math.max(0, number)) * 10) / 10;
}

// The song in the form the database stores, or null when it would not accept it.
export function cleanSong(song) {
  if (!song || typeof song !== 'object') {
    return null;
  }

  const title = oneLine(song.title);
  const artist = oneLine(song.artist);
  const trackId = Number(song.track_id);
  const start = Number(song.start_sec);
  const urlsOk = Object.keys(URL_RULES).every((key) => okUrl(key, song[key]));

  if ((song.provider ?? 'itunes') !== 'itunes' || !Number.isSafeInteger(trackId) || trackId < 1
    || !okText(title) || !okText(artist) || !urlsOk
    || !Number.isFinite(start) || start < 0 || start > START_MAX) {
    return null;
  }

  return {
    provider: 'itunes',
    track_id: trackId,
    title,
    artist,
    artwork_url: song.artwork_url,
    preview_url: song.preview_url,
    apple_music_url: song.apple_music_url,
    start_sec: clampStart(start),
  };
}

// True when two songs are the same track from the same start.
export function sameSong(a, b) {
  if (!a || !b) {
    return !a && !b;
  }
  return Number(a.track_id) === Number(b.track_id)
    && clampStart(a.start_sec) === clampStart(b.start_sec);
}

// The cover art at `size` pixels square (Apple's URLs carry the size: ".../600x600bb.jpg").
export function artworkAt(song, size) {
  return song.artwork_url.replace(/\/\d+x\d+bb\./, `/${size}x${size}bb.`);
}

// "0:07"
export function formatClock(seconds) {
  const whole = Math.max(0, Math.round(seconds));
  return `${Math.floor(whole / 60)}:${String(whole % 60).padStart(2, '0')}`;
}

// One iTunes search result as a song starting at 0, or null when it is not a playable song.
function fromResult(result) {
  if (!result || result.kind !== 'song' || typeof result.artworkUrl100 !== 'string') {
    return null;
  }
  return cleanSong({
    track_id: result.trackId,
    title: result.trackName,
    artist: result.artistName,
    artwork_url: result.artworkUrl100.replace(/\/100x100bb\./,
      `/${ARTWORK_SIZE}x${ARTWORK_SIZE}bb.`),
    preview_url: result.previewUrl,
    apple_music_url: result.trackViewUrl,
    start_sec: 0,
  });
}

// Songs matching `term` from Apple's public search (no key, CORS open). Throws on a network
// or server failure, and with an AbortError when `signal` aborts.
// No `media=music`: with it, Apple answers iPhones with a redirect to the Music app
// (musics://...), which a page cannot follow. `entity=song` alone returns the same songs.
export async function searchSongs(term, signal) {
  const query = new URLSearchParams({
    term, entity: 'song', limit: String(SEARCH_LIMIT),
  });
  const response = await fetch(`${SEARCH_URL}?${query}`, {
    signal, credentials: 'omit', referrerPolicy: 'no-referrer',
  });
  if (!response.ok) {
    throw new Error(`search failed: ${response.status}`);
  }

  const data = await response.json();
  const seen = new Set();
  const songs = [];
  for (const result of Array.isArray(data.results) ? data.results : []) {
    const song = fromResult(result);
    if (song && !seen.has(song.track_id)) {
      seen.add(song.track_id);
      songs.push(song);
    }
  }
  return songs;
}

// ---------------------------------------------------------------------------------------
// The player: one <audio> for the page, playing one song's 15 seconds at a time
// ---------------------------------------------------------------------------------------

let audio = null;
let spare = null;            // a second element that only preloads the next song
let now = null;              // { key, song, start, end, hooks, started }
let muted = false;
let frame = 0;

function media() {
  if (audio) {
    return audio;
  }
  audio = new Audio();
  audio.preload = 'auto';

  audio.addEventListener('loadedmetadata', () => {
    // A browser that ignored the #t= fragment starts at 0: move to the snippet.
    if (now && audio.currentTime < now.start - 0.5) {
      audio.currentTime = now.start;
    }
  });
  audio.addEventListener('playing', () => {
    if (now && !now.started) {
      now.started = true;
      now.hooks.onStart?.();
    }
    changed();
  });
  audio.addEventListener('timeupdate', () => {
    if (now && now.started && audio.currentTime >= now.end) {
      finish('onEnd');
    }
  });
  audio.addEventListener('ended', () => finish('onEnd'));
  audio.addEventListener('error', () => {
    if (now) {
      finish('onFail');
    }
  });
  return audio;
}

// Ends the current song, then calls its hook `which` (onEnd or onFail), if any.
function finish(which) {
  if (!now) {
    return;
  }
  const ended = now;
  now = null;
  audio.pause();
  changed();
  ended.hooks[which]?.();
}

// Plays `song` from its start for SNIPPET_SEC seconds. `key` names what is playing (one strip,
// one story) so that the strips can show it. Call it from a tap: it starts the sound in that
// gesture. hooks: onStart (sound has begun), onEnd (the 15 seconds are over), onFail (the
// preview could not play). Whatever was playing stops without its hooks.
export function playSong(key, song, hooks = {}) {
  const player = media();
  stopSong();

  // A song someone taps to hear plays like any music (pixel Gab sets 'ambient' for himself).
  try {
    if (navigator.audioSession && navigator.audioSession.type !== 'auto') {
      navigator.audioSession.type = 'auto';
    }
  } catch (error) {
    // Older browsers: the default session.
  }

  const start = clampStart(song.start_sec);
  now = { key, song, start, end: start + SNIPPET_SEC, hooks, started: false };
  const playing = now;

  player.muted = muted;
  player.src = `${song.preview_url}#t=${start}`;
  const attempt = player.play();
  if (attempt && typeof attempt.catch === 'function') {
    attempt.catch((error) => {
      // A newer song took over (AbortError) or this one was stopped: nothing to report.
      if (now === playing && error.name !== 'AbortError') {
        finish('onFail');
      }
    });
  }
  changed();
}

// Stops whatever is playing, without its hooks.
export function stopSong() {
  if (!now) {
    return;
  }
  now = null;
  audio.pause();
  changed();
}

// Holds and resumes the current song (press-and-hold in the stories).
export function holdSong(on) {
  if (!now || !audio) {
    return;
  }
  if (on) {
    audio.pause();
  } else {
    audio.play().catch(() => {});
  }
}

export function setSongMuted(on) {
  muted = on;
  if (audio) {
    audio.muted = on;
  }
}

// The key of what is playing, or null.
export function playingKey() {
  return now ? now.key : null;
}

// How far into its 15 seconds the current song is, 0 to 1 (0 until the sound begins).
export function songProgress() {
  if (!now || !now.started) {
    return 0;
  }
  return Math.max(0, Math.min(1, (audio.currentTime - now.start) / SNIPPET_SEC));
}

// Starts loading `song` in the background, so that it is ready when its turn comes.
export function preloadSong(song) {
  if (!spare) {
    spare = new Audio();
    spare.preload = 'auto';
    spare.muted = true;
  }
  const source = `${song.preview_url}#t=${clampStart(song.start_sec)}`;
  if (spare.src !== source) {
    spare.src = source;
    spare.load();
  }
}

// ---------------------------------------------------------------------------------------
// The song strip: cover art, title, artist, a link to Apple Music, and play or pause
// ---------------------------------------------------------------------------------------

// Every strip on the page shows whether its song is the one playing, with a hairline that
// fills over the 15 seconds.
function changed() {
  const key = playingKey();
  for (const strip of document.querySelectorAll('.song-strip[data-song-key]')) {
    const on = key !== null && strip.dataset.songKey === key;
    strip.classList.toggle('playing', on);
    const button = strip.querySelector('.song-play');
    if (button && button.dataset.on !== String(on)) {
      button.dataset.on = String(on);
      button.setAttribute('aria-pressed', String(on));
      button.innerHTML = on ? SONG_ICONS.pause : SONG_ICONS.play;
    }
    if (!on) {
      strip.style.setProperty('--song-p', '0');
    }
  }

  cancelAnimationFrame(frame);
  if (key !== null) {
    const tick = () => {
      const fraction = songProgress();
      for (const strip of document.querySelectorAll('.song-strip.playing')) {
        strip.style.setProperty('--song-p', String(fraction));
      }
      if (playingKey() !== null) {
        frame = requestAnimationFrame(tick);
      }
    };
    frame = requestAnimationFrame(tick);
  }
}

// A strip for `song` (or a function that returns the song, for a start that can change).
// Options: key (names it for the player; strips with one key light up together), play
// (show the play button, default true), link (the Apple Music link, default true),
// artSize (px of the cover image to load).
export function songStrip(song, { key, play = true, link = true, artSize = 120 } = {}) {
  const current = () => (typeof song === 'function' ? song() : song);
  const first = current();
  const label = `${first.title} by ${first.artist}`;

  const button = play && el('button', {
    class: 'song-play', type: 'button', 'aria-pressed': 'false', 'data-on': 'false',
    'aria-label': `Play 15 seconds of ${label}`, html: SONG_ICONS.play,
    onclick: (event) => {
      event.stopPropagation();
      if (playingKey() === key) {
        stopSong();
      } else {
        playSong(key, current());
      }
    },
  });

  const strip = el('div', { class: 'song-strip', 'data-song-key': key },
    el('img', {
      class: 'song-art', src: artworkAt(first, artSize), alt: '', loading: 'lazy',
      width: 48, height: 48,
    }),
    el('div', { class: 'song-text' },
      el('span', { class: 'song-title', title: first.title }, first.title),
      el('span', { class: 'song-artist', title: first.artist }, first.artist),
      link && el('a', {
        class: 'song-link', href: first.apple_music_url, target: '_blank',
        rel: 'noopener noreferrer', onclick: (event) => event.stopPropagation(),
      }, 'Apple Music')),
    button,
    el('span', { class: 'song-bar', 'aria-hidden': 'true' }));

  if (playingKey() === key) {
    queueMicrotask(changed);
  }
  return strip;
}
