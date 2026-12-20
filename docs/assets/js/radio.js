// Radio page: every episode of Advent of Reps Radio, newest first, each with the two
// athletes, the day, the stake, its length, a play button and its transcript. A preview link
// (radio.html?preview=<id>) shows one episode, also one that is not listed yet.

import { api } from './api.js';
import { el, formatDate, formatPoints } from './ui.js';
import { formatLength, loadEpisodes, playButton } from './radio-player.js';

const $ = (id) => document.getElementById(id);
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

// "Day 12 · Friday, December 18 · 200 points"
function about(episode) {
  const parts = [`Day ${episode.day_number}`, formatDate(episode.day)];
  if (episode.stake) {
    parts.push(formatPoints(episode.stake));
  }
  return parts.join(' \u00b7 ');
}

function transcript(episode) {
  const lines = Array.isArray(episode.transcript) ? episode.transcript : [];
  const items = lines.map((line) => (line.cue
    ? el('li', { class: 'radio-cue' }, cueText(line.cue))
    : el('li', {}, el('b', {}, `${line.speaker}: `), line.text)));
  return el('details', { class: 'fold radio-transcript' },
    el('summary', { class: 'small' }, 'Transcript'),
    el('ol', { class: 'radio-lines' }, ...items));
}

function cueText(cue) {
  return {
    jingle: 'Jingle',
    applause: 'Applause',
    crowd: 'The crowd roars',
    cheer: 'The audience cheers',
    laugh: 'Laughter',
    ooh: 'Ooooh!',
    rimshot: 'Ba-dum-tss',
    drumroll: 'Drumroll…',
    airhorn: 'Airhorn',
  }[cue] || cue;
}

function item(episode) {
  const names = Array.isArray(episode.sides)
    ? episode.sides.map((side) => side.name).join(' vs ') : 'Season finale';
  return el('li', { class: 'radio-episode', id: `episode-${episode.id}` },
    el('p', { class: 'caption muted' }, about(episode)),
    el('h3', { class: 'radio-episode-title' }, episode.title),
    el('p', { class: 'small muted' }, names),
    el('div', { class: 'radio-actions' }, playButton(episode)),
    transcript(episode));
}

async function showPreview() {
  const id = new URLSearchParams(location.search).get('preview');
  if (!id || !UUID.test(id)) {
    return;
  }
  try {
    const episode = await api.radioEpisode(id);
    if (episode && episode.id) {
      $('preview-list').replaceChildren(item(episode));
      $('preview-section').hidden = false;
    }
  } catch (error) {
    // A broken preview link just shows the list.
  }
}

async function load() {
  const [episodes] = await Promise.all([loadEpisodes(), showPreview()]);
  $('loading').hidden = true;
  $('radio-list').replaceChildren(...episodes.map(item));
  $('radio-list').hidden = episodes.length === 0;
  $('radio-empty').hidden = episodes.length > 0 || !$('preview-section').hidden;

  const target = location.hash && document.querySelector(location.hash);
  if (target) {
    target.scrollIntoView();
  }
}

load();
