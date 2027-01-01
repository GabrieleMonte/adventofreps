// Wrapped: the month of one athlete, then the group's, as a full-screen story of cards
// (wrapped.html?a=<public_id>; wrapped.html alone lists everyone). Every card is drawn on a
// 1080 x 1920 canvas, so the same drawing makes the screen and the image a card saves to.
// The athlete's own songs play underneath (15 seconds of each preview), the radio card plays
// clips of the episodes that name them, and pixel Gab runs in on a few cards with a line.
// Tap the right of the card for the next one, the left for the one before; press and hold
// to pause; arrow keys and Esc on a keyboard.

import { api, photoUrl, storedName } from './api.js';
import { RUN_FRAMES, SPRITE_SIZE, spriteFrames } from './gab.js';
import { artworkAt } from './songs.js';
import { el } from './ui.js';
import {
  buildAll, clock, dateOf, ordinal, timesText,
} from './wrapped-stats.js';

// ---------------------------------------------------------------------------------------
// Settings
// ---------------------------------------------------------------------------------------

const W = 1080;                         // card size, in canvas pixels (an Instagram story)
const H = 1920;
const CARD_SECONDS = 7;                 // a card without a longer reason to stay
const HOLD_MS = 220;                    // a press longer than this pauses instead of moving on
const SNIPPET = 15;                     // seconds of each song preview that play
const MUSIC_LEVEL = 0.55;
const MUSIC_DUCKED = 0.12;              // under Gab's voice and the radio clips
const CLIPS_URL = 'assets/wrapped/clips.json';
const MOSAIC_URL = 'assets/wrapped/mosaic.json';   // {path}: in the photos bucket

const SANS = 'system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif';
const SERIF = '"Latin Modern Roman", Georgia, serif';

const C = {
  ink: '#0c0e11', cream: '#f3f1ea', lime: '#d4ff3a', pink: '#ff5fa2', blue: '#3d5afe',
  orange: '#ff8a1f', violet: '#8f4dff', teal: '#14c9a5', yellow: '#ffd23f', red: '#ff4b3e',
};

// Gab's recordings (docs/assets/audio), by moment. The text is his speech bubble.
const GAB = {
  welcome: [
    { text: 'Ciao! Sei pronto for your Advent of Reps?', src: 'gab-welcome-1' },
    { text: 'Andiamo, andiamo! Let\u2019s look at your month!', src: 'gab-welcome-2' },
  ],
  big: [
    { text: 'Mamma mia, look at this! Incredibile!', src: 'gab-big-1' },
    { text: 'Ma che forza! Incredibile davvero!', src: 'gab-big-2' },
    { text: 'Mortacci\u2026 not bad!', src: 'gab-big-3' },
  ],
  funny: [
    { text: 'Ooh, sneaky! Look at that!', src: 'gab-funny-1' },
    { text: 'That hurts!', src: 'gab-funny-2' },
    { text: 'Ma dai! Ma come fai? Wow!', src: 'gab-funny-3' },
  ],
  together: [
    { text: 'Look at what we did together! Impressive!', src: 'gab-together-1' },
    { text: 'Look at that! Tutti insieme, bravissimi!', src: 'gab-together-2' },
  ],
  bye: [
    { text: 'What a fun time we had together! Can\u2019t wait for next year! Ciao ciao!',
      src: 'gab-bye-3' },
  ],
};

const GAB_SCALE = 5;                    // sprite pixels to canvas pixels
const GAB_RUN_IN = 0.55;                // seconds from the edge to his spot
const GAB_TALK_FPS = 8;

const $ = (id) => document.getElementById(id);

// ---------------------------------------------------------------------------------------
// Drawing helpers
// ---------------------------------------------------------------------------------------

// 0 to 1 between `start` and `start + length` seconds, eased out.
function ease(t, start = 0, length = 0.6) {
  const x = Math.min(Math.max((t - start) / length, 0), 1);
  return 1 - (1 - x) ** 3;
}

function font(size, { weight = 800, serif = false, italic = false } = {}) {
  return `${italic ? 'italic ' : ''}${serif ? 400 : weight} ${size}px ${serif ? SERIF : SANS}`;
}

function fmt(value, digits = 0) {
  return Number(value).toLocaleString('en-US', { maximumFractionDigits: digits });
}

// Lines of `text` that fit in `width` at the context's font.
function wrap(ctx, text, width) {
  const lines = [];
  let line = '';
  for (const word of String(text).split(/\s+/)) {
    const next = line ? `${line} ${word}` : word;
    if (ctx.measureText(next).width > width && line) {
      lines.push(line);
      line = word;
    } else {
      line = next;
    }
  }
  if (line) {
    lines.push(line);
  }
  return lines;
}

// Text that slides up and fades in from `at` seconds. Returns the y under it.
// opts: size, weight, serif, italic, color, align ('left' | 'center'), width, lead, at, x.
function text(ctx, t, value, y, opts = {}) {
  const {
    size = 64, color = C.cream, align = 'left', width = W - 160, lead = 1.12, at = 0,
    x = align === 'center' ? W / 2 : 80, fit = false,
  } = opts;
  let px = size;
  ctx.font = font(px, opts);
  if (fit) {
    while (ctx.measureText(value).width > width && px > 20) {
      px -= 4;
      ctx.font = font(px, opts);
    }
  }
  const lines = fit ? [String(value)] : wrap(ctx, value, width);
  const e = ease(t, at, 0.55);
  ctx.save();
  ctx.globalAlpha *= e;
  ctx.fillStyle = color;
  ctx.textAlign = align;
  ctx.textBaseline = 'alphabetic';
  lines.forEach((line, i) => {
    ctx.fillText(line, x, y + px + i * px * lead + (1 - e) * 50);
  });
  ctx.restore();
  return y + px + (lines.length - 1) * px * lead + px * 0.35;
}

// A number that counts up from 0, then shows `suffix` after it.
function counter(ctx, t, value, y, opts = {}) {
  const { at = 0.2, digits = 0, suffix = '' } = opts;
  const shown = value * ease(t, at, 1.1);
  return text(ctx, t, `${fmt(digits ? shown : Math.round(shown), digits)}${suffix}`, y,
    { size: 220, weight: 900, fit: true, ...opts });
}

function roundRect(ctx, x, y, w, h, r) {
  ctx.beginPath();
  ctx.moveTo(x + r, y);
  ctx.arcTo(x + w, y, x + w, y + h, r);
  ctx.arcTo(x + w, y + h, x, y + h, r);
  ctx.arcTo(x, y + h, x, y, r);
  ctx.arcTo(x, y, x + w, y, r);
  ctx.closePath();
}

// An image cropped to fill the box, with rounded corners.
function picture(ctx, image, x, y, w, h, r = 36) {
  if (!image) {
    return;
  }
  const scale = Math.max(w / image.naturalWidth, h / image.naturalHeight);
  const sw = w / scale;
  const sh = h / scale;
  ctx.save();
  roundRect(ctx, x, y, w, h, r);
  ctx.clip();
  ctx.drawImage(image, (image.naturalWidth - sw) / 2, (image.naturalHeight - sh) / 2, sw, sh,
    x, y, w, h);
  ctx.restore();
}

// Background: a flat color and a few big shapes that turn slowly.
function backdrop(ctx, t, bg, shape, kind = 0) {
  ctx.fillStyle = bg;
  ctx.fillRect(0, 0, W, H);
  ctx.save();
  ctx.fillStyle = shape;
  const turn = t * 0.12;
  if (kind % 3 === 0) {
    ctx.beginPath();
    ctx.arc(W * 0.92, H * 0.12, 330 + 20 * Math.sin(t), 0, Math.PI * 2);
    ctx.fill();
    ctx.beginPath();
    ctx.arc(W * 0.05, H * 0.95, 260, 0, Math.PI * 2);
    ctx.fill();
  } else if (kind % 3 === 1) {
    ctx.translate(W * 0.85, H * 0.85);
    ctx.rotate(turn);
    star(ctx, 0, 0, 12, 360, 250);
    ctx.fill();
  } else {
    ctx.translate(W * 0.5, H * 0.08);
    ctx.rotate(-0.2 + turn * 0.3);
    for (let i = -4; i <= 4; i += 1) {
      ctx.fillRect(i * 150 - 40, -220, 70, 440);
    }
  }
  ctx.restore();
}

function star(ctx, x, y, points, outer, inner) {
  ctx.beginPath();
  for (let i = 0; i < points * 2; i += 1) {
    const r = i % 2 ? inner : outer;
    const a = (Math.PI * i) / points;
    ctx.lineTo(x + r * Math.sin(a), y - r * Math.cos(a));
  }
  ctx.closePath();
}

function brand(ctx, color) {
  ctx.save();
  ctx.font = font(30, { serif: true, italic: true });
  ctx.fillStyle = color;
  ctx.globalAlpha = 0.85;
  ctx.textAlign = 'left';
  ctx.fillText('Advent of Reps \u00b7 Wrapped 2026', 80, H - 70);
  ctx.restore();
}

// ---------------------------------------------------------------------------------------
// Cards. Each: { key, seconds, gab (a moment of GAB), alt (what it says, for screen
// readers), draw(ctx, t) }. Cards that have nothing to show are left out.
// ---------------------------------------------------------------------------------------

function personalCards(s, img) {
  const cards = [];
  const range = 'December 7 \u2013 31, 2026';

  cards.push({
    key: 'cover', gab: 'welcome', alt: `${s.name}'s Advent of Reps Wrapped`,
    draw(ctx, t) {
      backdrop(ctx, t, C.ink, '#1b1f26', 0);
      let y = text(ctx, t, 'Advent of Reps', 330, { size: 96, serif: true, italic: true,
        color: C.lime });
      y = text(ctx, t, 'WRAPPED', y, { size: 210, weight: 900, at: 0.15, fit: true });
      y = text(ctx, t, range, y + 10, { size: 44, color: C.cream, at: 0.3, serif: true });
      y = text(ctx, t, s.name, y + 200, { size: 190, weight: 900, color: C.lime, at: 0.5,
        fit: true });
      text(ctx, t, s.active ? `${s.completed.length} days · ${ordinal(s.rank)} place`
        : 'and the group’s month', y + 10, { size: 56, weight: 800, at: 0.7 });
    },
  });

  const all = s.completed.length === s.possible;
  cards.push({
    key: 'days', gab: all ? 'big' : null, alt: `${s.completed.length} of ${s.possible} days`,
    draw(ctx, t) {
      backdrop(ctx, t, C.lime, '#c2ee22', 1);
      let y = text(ctx, t, 'You showed up', 150, { size: 70, color: C.ink, serif: true,
        italic: true });
      y = text(ctx, t, `${s.completed.length} of ${s.possible} days`, y, { size: 150,
        weight: 900, color: C.ink, at: 0.15, fit: true });
      // The calendar: 25 squares, the days done filled in one after the other.
      const done = new Set(s.completed);
      const size = 114;
      const gap = 16;
      const left = (W - 5 * size - 4 * gap) / 2;
      for (let n = 1; n <= 25; n += 1) {
        const col = (n - 1) % 5;
        const row = Math.floor((n - 1) / 5);
        const x = left + col * (size + gap);
        const top = y + 60 + row * (size + gap);
        const on = done.has(n) && ease(t, 0.5 + n * 0.05, 0.25) > 0.5;
        ctx.fillStyle = on ? C.ink : 'rgba(12,14,17,0.12)';
        roundRect(ctx, x, top, size, size, 24);
        ctx.fill();
        ctx.fillStyle = on ? C.lime : 'rgba(12,14,17,0.45)';
        ctx.font = font(40);
        ctx.textAlign = 'center';
        ctx.fillText(String(n + 6), x + size / 2, top + size / 2 + 14);
      }
      y += 60 + 5 * (size + gap) + 30;
      y = text(ctx, t, all ? 'Every. Single. Day.' : `Longest streak: ${s.streak} days in a row`,
        y, { size: 64, weight: 900, color: C.ink, at: 1.9 });
      if (all) {
        text(ctx, t, `A ${s.streak}-day streak, start to finish.`, y, { size: 46,
          color: C.ink, serif: true, at: 2.2 });
      }
    },
  });

  if (s.totals.miles > 0) {
    cards.push({
      key: 'miles', alt: `${fmt(s.totals.miles, 1)} miles`,
      draw(ctx, t) {
        backdrop(ctx, t, C.blue, '#3150ef', 2);
        let y = text(ctx, t, 'You covered', 300, { size: 70, serif: true, italic: true });
        y = counter(ctx, t, s.totals.miles, y, { digits: 1, color: C.lime });
        y = text(ctx, t, 'miles', y - 20, { size: 110, weight: 900, at: 0.3 });
        // A dotted road with a runner dot.
        const roadY = y + 180;
        ctx.save();
        ctx.strokeStyle = 'rgba(243,241,234,0.5)';
        ctx.lineWidth = 10;
        ctx.setLineDash([2, 34]);
        ctx.lineCap = 'round';
        ctx.beginPath();
        ctx.moveTo(100, roadY);
        ctx.bezierCurveTo(400, roadY - 160, 680, roadY + 160, W - 100, roadY);
        ctx.stroke();
        const p = ease(t, 0.6, 2.2);
        const bx = (u) => (1 - u) ** 3 * 100 + 3 * (1 - u) ** 2 * u * 400
          + 3 * (1 - u) * u ** 2 * 680 + u ** 3 * (W - 100);
        const by = (u) => (1 - u) ** 3 * roadY + 3 * (1 - u) ** 2 * u * (roadY - 160)
          + 3 * (1 - u) * u ** 2 * (roadY + 160) + u ** 3 * roadY;
        ctx.setLineDash([]);
        ctx.fillStyle = C.lime;
        ctx.beginPath();
        ctx.arc(bx(p), by(p), 30, 0, Math.PI * 2);
        ctx.fill();
        ctx.restore();
        text(ctx, t, `That's about ${timesText(s.analogies.miles)}.`, roadY + 220, {
          size: 62, weight: 800, at: 1.2 });
      },
    });
  }

  for (const [activity, color, shade, label] of [
    ['pushups', C.orange, '#f57a0c', 'push-ups'], ['situps', C.violet, '#8140f2', 'sit-ups']]) {
    const amount = s.totals[activity];
    if (amount <= 0) {
      continue;
    }
    const climb = s.analogies[activity];
    cards.push({
      key: activity, alt: `${fmt(amount)} ${label}`,
      draw(ctx, t) {
        backdrop(ctx, t, color, shade, activity === 'pushups' ? 0 : 1);
        let y = text(ctx, t, 'You did', 260, { size: 70, serif: true, italic: true,
          color: C.ink });
        y = counter(ctx, t, amount, y, { color: C.ink });
        y = text(ctx, t, label, y - 20, { size: 110, weight: 900, color: C.ink, at: 0.3 });
        if (activity === 'situps') {
          // Seats that fill up, row by row.
          const cols = 12;
          const rows = 9;
          const seat = 58;
          const gap = 14;
          const left = (W - cols * seat - (cols - 1) * gap) / 2;
          const top = y + 70;
          const filled = Math.round(cols * rows * Math.min(climb.times, 1)
            * ease(t, 0.8, 1.6));
          for (let k = 0; k < cols * rows; k += 1) {
            const row = rows - 1 - Math.floor(k / cols);
            const col = k % cols;
            ctx.fillStyle = k < filled ? C.ink : 'rgba(12,14,17,0.15)';
            roundRect(ctx, left + col * (seat + gap), top + row * (seat + gap), seat, seat * 0.8,
              14);
            ctx.fill();
          }
          text(ctx, t, `One sit-up a seat: you filled ${timesText(climb)}.`,
            top + rows * (seat + gap) + 40, { size: 58, weight: 800, color: C.ink, at: 1.6 });
          return;
        }
        // A tower that fills up, one band per time through.
        const towerH = 640;
        const towerW = 260;
        const x = (W - towerW) / 2;
        const top = y + 60;
        const fill = Math.min(climb.times, 1) * ease(t, 0.8, 1.6);
        ctx.fillStyle = 'rgba(12,14,17,0.15)';
        roundRect(ctx, x, top, towerW, towerH, 20);
        ctx.fill();
        ctx.fillStyle = C.ink;
        roundRect(ctx, x, top + towerH * (1 - fill), towerW, towerH * fill, 20);
        ctx.fill();
        for (let k = 1; k < 12; k += 1) {
          ctx.fillStyle = 'rgba(243,241,234,0.25)';
          ctx.fillRect(x + 30, top + (towerH * k) / 12, towerW - 60, 6);
        }
        text(ctx, t, `One rep a step: you climbed ${timesText(climb)}.`, top + towerH + 40, {
          size: 58, weight: 800, color: C.ink, at: 1.6 });
      },
    });
  }

  const time = s.analogies.time;
  if (time.film) {
    cards.push({
      key: 'time', alt: `About ${Math.round(time.hours)} hours of work`,
      draw(ctx, t) {
        backdrop(ctx, t, C.yellow, '#f5c52a', 2);
        let y = text(ctx, t, 'All of it took about', 360, { size: 70, serif: true,
          italic: true, color: C.ink });
        y = counter(ctx, t, Math.round(time.hours), y, { color: C.ink, suffix: ' h' });
        y = text(ctx, t, 'of work*', y - 20, { size: 90, weight: 900, color: C.ink, at: 0.3 });
        y = text(ctx, t, `That's ${timesText(time.film)}.`, y + 80, { size: 70, weight: 900,
          color: C.ink, at: 1.1 });
        text(ctx, t, '* about 2 seconds a rep and 12 minutes a mile', H - 260, { size: 34,
          color: C.ink, serif: true, italic: true, at: 1.4 });
      },
    });
  }

  if (s.best && s.best.plain > 0) {
    const b = s.best;
    const photo = img.best;
    cards.push({
      key: 'best', gab: 'big', alt: `Biggest day: ${b.weekday}, ${b.date}, ${b.plain} points`,
      draw(ctx, t) {
        backdrop(ctx, t, C.pink, '#f74e94', 0);
        let y = text(ctx, t, 'Your biggest day', 110, { size: 60, serif: true, italic: true,
          color: C.ink });
        y = text(ctx, t, `${b.weekday}, ${b.date}`, y, { size: 84, weight: 900, color: C.ink,
          at: 0.15, fit: true });
        y = counter(ctx, t, b.plain, y, { color: C.ink, suffix: ' pts', size: 150 });
        const parts = [b.miles > 0 && `${fmt(b.miles, 1)} mi`, b.pushups > 0
          && `${fmt(b.pushups)} push-ups`, b.situps > 0 && `${fmt(b.situps)} sit-ups`]
          .filter(Boolean).join(' \u00b7 ');
        y = text(ctx, t, parts, y, { size: 46, weight: 800, color: C.ink, at: 0.9 });
        if (photo) {
          // As big as the card allows: edge to edge, down to just above Gab's bubble.
          ctx.save();
          ctx.globalAlpha = ease(t, 1.1, 0.6);
          picture(ctx, photo, 60, y + 24, W - 120, gabTop('big') - y - 64);
          ctx.restore();
        }
      },
    });
  }

  if (s.journey.length) {
    const points = s.journey.slice(Math.max(s.completed[0] || 1, 1) - 1);
    const worst = Math.max(...points.map((p) => p.rank), 3);
    const daysTop = points.filter((p) => p.rank === 1).length;
    cards.push({
      key: 'rank', alt: `Finished ${ordinal(s.rank)}`,
      draw(ctx, t) {
        backdrop(ctx, t, C.ink, '#161a20', 2);
        let y = text(ctx, t, 'Your month on the leaderboard', 170, { size: 66, serif: true,
          italic: true, color: C.lime });
        y = text(ctx, t, `Finished ${ordinal(s.rank)}`, y, { size: 150, weight: 900, at: 0.15,
          fit: true });
        const box = { x: 120, y: y + 80, w: W - 240, h: 820 };
        ctx.strokeStyle = 'rgba(243,241,234,0.18)';
        ctx.lineWidth = 3;
        for (let r = 1; r <= worst; r += Math.max(1, Math.round(worst / 6))) {
          const ry = box.y + ((r - 1) / (worst - 1)) * box.h;
          ctx.beginPath();
          ctx.moveTo(box.x, ry);
          ctx.lineTo(box.x + box.w, ry);
          ctx.stroke();
          ctx.fillStyle = 'rgba(243,241,234,0.5)';
          ctx.font = font(34, { weight: 700 });
          ctx.textAlign = 'right';
          ctx.fillText(ordinal(r), box.x - 16, ry + 12);
        }
        const shown = ease(t, 0.5, 2.2) * (points.length - 1);
        const xy = (i) => [box.x + (points.length > 1 ? (i / (points.length - 1)) * box.w : 0),
          box.y + ((points[i].rank - 1) / (worst - 1)) * box.h];
        ctx.strokeStyle = C.lime;
        ctx.lineWidth = 14;
        ctx.lineJoin = 'round';
        ctx.lineCap = 'round';
        ctx.beginPath();
        for (let i = 0; i <= Math.floor(shown); i += 1) {
          const [px, py] = xy(i);
          if (i === 0) {
            ctx.moveTo(px, py);
          } else {
            ctx.lineTo(px, py);
          }
        }
        const i0 = Math.floor(shown);
        if (i0 < points.length - 1) {
          const [ax, ay] = xy(i0);
          const [bx, by] = xy(i0 + 1);
          const f = shown - i0;
          ctx.lineTo(ax + (bx - ax) * f, ay + (by - ay) * f);
        }
        ctx.stroke();
        y = box.y + box.h + 70;
        const high = points.reduce((a, b) => (b.rank < a.rank ? b : a));
        const low = Math.max(...points.map((p) => p.rank));
        let line = 'Rock steady, all month.';
        if (daysTop) {
          line = `${daysTop} ${daysTop === 1 ? 'day' : 'days'} at the top.`;
        } else if (high.rank < s.rank) {
          line = `As high as ${ordinal(high.rank)}, on ${dateOf('2026-12-07', high.day)}.`;
        } else if (low > s.rank) {
          line = `From ${ordinal(low)} at your lowest to ${ordinal(s.rank)} at the end.`;
        }
        text(ctx, t, line, y, { size: 56, weight: 800, at: 2.4 });
      },
    });
  }

  if (s.timing) {
    cards.push({
      key: 'timing', gab: s.hour >= 21 ? 'funny' : null, alt: s.timing.label,
      draw(ctx, t) {
        backdrop(ctx, t, C.teal, '#0fb895', 1);
        let y = text(ctx, t, 'Your rhythm', 170, { size: 70, serif: true, italic: true,
          color: C.ink });
        y = text(ctx, t, s.timing.label, y, { size: 130, weight: 900, color: C.ink, at: 0.15,
          fit: true });
        // A 24-hour dial with a dot for each day, at the time it was done.
        const cx = W / 2;
        const cy = y + 360;
        const r = 280;
        ctx.strokeStyle = C.ink;
        ctx.lineWidth = 10;
        ctx.beginPath();
        ctx.arc(cx, cy, r, 0, Math.PI * 2);
        ctx.stroke();
        ctx.fillStyle = C.ink;
        ctx.font = font(40);
        ctx.textAlign = 'center';
        [['midnight', 0], ['6 AM', 6], ['noon', 12], ['6 PM', 18]].forEach(([label, h]) => {
          const a = (h / 24) * Math.PI * 2 - Math.PI / 2;
          ctx.fillText(label, cx + (r + 70) * Math.cos(a), cy + (r + 70) * Math.sin(a) + 14);
        });
        s.hours.forEach((h, i) => {
          if (ease(t, 0.6 + i * 0.06, 0.2) < 0.5) {
            return;
          }
          const a = (h / 24) * Math.PI * 2 - Math.PI / 2;
          const rr = r - 46 - (i % 3) * 32;
          ctx.fillStyle = C.cream;
          ctx.beginPath();
          ctx.arc(cx + rr * Math.cos(a), cy + rr * Math.sin(a), 20, 0, Math.PI * 2);
          ctx.fill();
        });
        y = cy + r + 120;
        y = text(ctx, t, `Usually done by ${clock(s.hour)}.`, y, { size: 64, weight: 900,
          color: C.ink, at: 1.8 });
        text(ctx, t, s.timing.line, y, { size: 50, color: C.ink, serif: true, at: 2.1 });
      },
    });
  }

  if (s.duels.length) {
    const lost = s.duels.length - s.wins;
    cards.push({
      key: 'duels', gab: lost > s.wins ? 'funny' : 'big',
      alt: `Duels: ${s.wins} won, ${lost} lost`,
      draw(ctx, t) {
        backdrop(ctx, t, C.red, '#f23b2e', 2);
        let y = text(ctx, t, 'Duels', 170, { size: 80, serif: true, italic: true, color: C.ink });
        y = text(ctx, t, `${s.wins} won`, y, { size: 190, weight: 900, color: C.cream, at: 0.15 });
        y = text(ctx, t, `${lost} lost`, y - 30, { size: 190, weight: 900, color: C.ink,
          at: 0.35 });
        if (s.rival && s.rival.count > 1) {
          y = text(ctx, t, 'Your rival', y + 60, { size: 54, serif: true, italic: true,
            color: C.ink, at: 0.9 });
          y = text(ctx, t, `${s.rival.name}`, y, { size: 100, weight: 900, color: C.cream,
            at: 1.0, fit: true });
          y = text(ctx, t, `${s.rival.count} duels, ${s.rival.wins} won by you`, y, {
            size: 50, weight: 800, color: C.ink, at: 1.1 });
        }
        if (s.bestWin) {
          const w = s.bestWin;
          y = text(ctx, t, 'Best win', y + 60, { size: 54, serif: true, italic: true,
            color: C.ink, at: 1.4 });
          text(ctx, t, `${w.stake} points from ${w.opponent} on ${dateOf('2026-12-07',
            w.day_number)}: ${Math.round(w.factor * 100)}% of your target against `
            + `${Math.round(w.opponent_factor * 100)}%.`, y, { size: 54, weight: 800,
            color: C.cream, at: 1.5 });
        }
      },
    });
  }

  if (s.stole || s.robbed.length) {
    cards.push({
      key: 'heist', gab: 'funny',
      alt: s.stole ? `You stole ${s.stole.amount} points from ${s.stole.victim}` : 'Robbed',
      draw(ctx, t) {
        backdrop(ctx, t, C.ink, '#1d2129', 1);
        let y = text(ctx, t, 'The heist', 180, { size: 80, serif: true, italic: true,
          color: C.yellow });
        if (s.stole) {
          y = text(ctx, t, `You stole`, y + 20, { size: 90, weight: 900, at: 0.15 });
          y = counter(ctx, t, s.stole.amount, y, { color: C.yellow, suffix: ' pts' });
          y = text(ctx, t, `from ${s.stole.victim}, on ${dateOf('2026-12-07',
            s.stole.day_number)}.`, y, { size: 64, weight: 800, at: 0.8 });
        }
        if (s.robbed.length) {
          const taken = s.robbed.reduce((sum, m) => sum + m.amount, 0);
          const and = s.stole ? 'And ' : '';
          y = text(ctx, t, s.robbed.length === 1 ? `${and}${s.stole ? 'you' : 'You'} were `
            + 'robbed by' : `${and}${s.robbed.length} people robbed you:`,
          y + (s.stole ? 80 : 40), { size: 60, weight: 800,
            color: C.yellow, at: 1.2 });
          s.robbed.forEach((m, i) => {
            y = text(ctx, t, `${m.thief}  \u2212${fmt(m.amount)}`, y, { size: 64, weight: 900,
              at: 1.4 + i * 0.25 });
          });
          if (s.robbed.length > 1) {
            text(ctx, t, `${fmt(taken)} points gone. Most wanted.`, y + 30, { size: 54,
              serif: true, italic: true, at: 1.6 + s.robbed.length * 0.25 });
          }
        }
      },
    });
  }

  const special = s.special.filter((d) => d.label);
  if (special.length) {
    const gained = special.reduce((sum, d) => sum + d.gained, 0);
    const hit = special.filter((d) => d.gained > 0).length;
    cards.push({
      key: 'special', seconds: 9, alt: `Special days: ${hit} of ${special.length}`,
      draw(ctx, t) {
        backdrop(ctx, t, C.cream, '#e7e4da', 0);
        let y = text(ctx, t, 'The secret days, revealed', 120, { size: 62, serif: true,
          italic: true, color: C.ink });
        y = text(ctx, t, `You cashed in ${hit} of ${special.length}`, y, { size: 84,
          weight: 900, color: C.ink, at: 0.15 });
        y += 20;
        // Rows: the rule in up to two lines, and why when a logged day brought nothing. A
        // long list packs its lines closer so the total stays on the card.
        ctx.font = font(36, { weight: 600 });
        const rows = special.map((d) => ({ d, lines: wrap(ctx, d.rule, 640).slice(0, 2) }));
        const count = rows.reduce((n, r) => n + r.lines.length + (r.d.missed ? 1 : 0), 0);
        const lead = Math.min(42, (H - 220 - y - rows.length * 34) / count);
        rows.forEach(({ d, lines }, i) => {
          const at = 0.5 + i * 0.12;
          const e = ease(t, at, 0.4);
          ctx.save();
          ctx.globalAlpha = e;
          ctx.fillStyle = d.gained > 0 ? C.ink : 'rgba(12,14,17,0.35)';
          ctx.font = font(40, { weight: 900 });
          ctx.textAlign = 'left';
          ctx.fillText(dateOf('2026-12-07', d.day_number), 80, y + 46);
          ctx.font = font(36, { weight: 600 });
          lines.forEach((line, k) => ctx.fillText(line, 260, y + 46 + k * lead));
          if (d.missed) {
            ctx.font = font(30, { weight: 600, italic: true });
            ctx.fillText(d.missed, 260, y + 46 + lines.length * lead);
          }
          ctx.textAlign = 'right';
          ctx.font = font(40, { weight: 900 });
          ctx.fillText(d.gained > 0 ? `+${d.gained}` : '\u2013', W - 80, y + 46);
          ctx.restore();
          y += (lines.length + (d.missed ? 1 : 0)) * lead + 34;
        });
        text(ctx, t, `${fmt(gained)} bonus points from the special days.`, y + 20, {
          size: 52, weight: 900, color: C.ink, at: 0.6 + special.length * 0.12 });
      },
    });
  }

  if (s.wager && s.wager.times) {
    const w = s.wager;
    const over = w.is_over;
    cards.push({
      key: 'wager', gab: over ? (w.won ? 'big' : 'funny') : null,
      alt: `Final wager: ${w.times} times the usual day`,
      draw(ctx, t) {
        backdrop(ctx, t, C.blue, '#3150ef', 0);
        let y = text(ctx, t, 'The final wager', 200, { size: 74, serif: true, italic: true });
        y = text(ctx, t, `You bet ${w.times}\u00d7`, y, { size: 170, weight: 900, color: C.lime,
          at: 0.15, fit: true });
        y = text(ctx, t, 'your usual day on December 31', y, { size: 60, weight: 800,
          at: 0.3 });
        if (!over) {
          text(ctx, t, 'The result is still out.', y + 120, { size: 70, weight: 900,
            at: 0.9 });
          return;
        }
        y = text(ctx, t, w.won ? '\u2026and you made it.' : '\u2026and it got away.',
          y + 140, { size: 86, weight: 900, at: 1.0 });
        counter(ctx, t, w.amount, y + 20, { at: 1.4, color: w.won ? C.lime : C.cream,
          suffix: ' pts', size: 200, prefix: '' });
        text(ctx, t, w.won ? 'won' : 'lost', y + 280, { size: 70, serif: true,
          italic: true, at: 1.6 });
      },
    });
  }

  if (s.bestPhoto || s.bestNote) {
    const post = s.bestPhoto || s.bestNote;
    const photo = img.photo;
    cards.push({
      key: 'photo', alt: post.note ? `Note: ${post.note}` : 'Best photo',
      draw(ctx, t) {
        backdrop(ctx, t, C.ink, '#15181e', 2);
        let y = text(ctx, t, 'A moment from your month', 140, { size: 62, serif: true,
          italic: true, color: C.pink });
        y = text(ctx, t, dateOf('2026-12-07', post.day_number), y, { size: 80, weight: 900,
          at: 0.1 });
        if (photo) {
          const h = s.bestNote && s.bestNote.note ? 1000 : 1300;
          ctx.save();
          ctx.globalAlpha = ease(t, 0.3, 0.6);
          picture(ctx, photo, 100, y + 30, W - 200, h);
          ctx.restore();
          y += h + 60;
        }
        if (s.bestNote && s.bestNote.note) {
          text(ctx, t, `\u201c${s.bestNote.note}\u201d`, y + 20, { size: photo ? 54 : 80,
            serif: true, italic: true, at: 0.8 });
        }
      },
    });
  }

  if (s.clips.length || s.episodes.length) {
    const clips = s.clips;
    const length = clips.reduce((sum, c) => sum + c.seconds + 0.6, 0);
    cards.push({
      key: 'radio', clips, seconds: Math.max(CARD_SECONDS, length + 1.5),
      alt: `On the radio: ${s.episodes.length} episodes`,
      draw(ctx, t) {
        backdrop(ctx, t, C.orange, '#f57a0c', 1);
        let y = text(ctx, t, 'Advent of Reps Radio', 160, { size: 66, serif: true,
          italic: true, color: C.ink });
        y = text(ctx, t, `${s.episodes.length} ${s.episodes.length === 1 ? 'episode'
          : 'episodes'}`, y, { size: 150, weight: 900, color: C.ink, at: 0.15 });
        y = text(ctx, t, 'Bruno and Kev on you:', y + 20, { size: 56, weight: 800,
          color: C.ink, at: 0.3 });
        let start = 0.8;
        clips.forEach((clip) => {
          const playing = t >= start && t < start + clip.seconds;
          ctx.save();
          ctx.globalAlpha = ease(t, start - 0.3, 0.4) * (playing || t > start ? 1 : 0.4);
          y = text(ctx, t, `\u201c${clip.text}\u201d`, y + 30, { size: 50, serif: true,
            italic: true, color: playing ? C.cream : C.ink, at: start - 0.3 });
          y = text(ctx, t, `\u2014 ${clip.speaker}`, y - 10, { size: 36, weight: 800,
            color: C.ink, at: start - 0.3 });
          ctx.restore();
          start += clip.seconds + 0.6;
        });
        if (!clips.length) {
          s.episodes.slice(0, 5).forEach((e, i) => {
            y = text(ctx, t, e.title, y + 20, { size: 50, weight: 800, color: C.ink,
              at: 0.6 + i * 0.2 });
          });
        }
      },
    });
  }

  if (s.type) {
    cards.push({
      key: 'type', gab: 'big', alt: `Athlete type: ${s.type.title}`,
      draw(ctx, t) {
        const g = ctx.createLinearGradient(0, 0, W, H);
        g.addColorStop(0, C.pink);
        g.addColorStop(1, C.violet);
        ctx.fillStyle = g;
        ctx.fillRect(0, 0, W, H);
        ctx.save();
        ctx.translate(W / 2, H * 0.42);
        ctx.rotate(t * 0.15);
        ctx.fillStyle = 'rgba(255,255,255,0.12)';
        star(ctx, 0, 0, 14, 520, 380);
        ctx.fill();
        ctx.restore();
        let y = text(ctx, t, 'Your athlete type', 360, { size: 70, serif: true, italic: true,
          align: 'center' });
        y = text(ctx, t, s.type.title.toUpperCase(), y + 60, { size: 130, weight: 900,
          align: 'center', at: 0.4, lead: 1.0, width: W - 140 });
        text(ctx, t, s.type.line, y + 60, { size: 56, serif: true, italic: true,
          align: 'center', at: 1.0 });
      },
    });
  }

  cards.push({
    key: 'summary', alt: `${s.name}: summary`, seconds: 9, gab: null,
    draw(ctx, t) {
      ctx.fillStyle = C.ink;
      ctx.fillRect(0, 0, W, H);
      ctx.fillStyle = C.lime;
      ctx.fillRect(0, 0, W, 24);
      const photo = img.photo || img.best;
      let y = 110;
      if (photo) {
        picture(ctx, photo, 80, y, 400, 400, 28);
      }
      if (img.cover) {
        picture(ctx, img.cover, photo ? 520 : 80, y, 400, 400, 28);
      }
      y = text(ctx, t, s.name, y + 440, { size: 110, weight: 900, color: C.lime, fit: true,
        at: 0 });
      y = text(ctx, t, s.type ? s.type.title : 'Advent of Reps 2026', y - 10, { size: 52,
        serif: true, italic: true, at: 0 });
      const rows = [
        ['Final place', ordinal(s.rank)],
        ['Points', fmt(s.score)],
        ['Days', `${s.completed.length} of ${s.possible}`],
        ['Longest streak', `${s.streak} days`],
        ['Miles', fmt(s.totals.miles, 1)],
        ['Push-ups', fmt(s.totals.pushups)],
        ['Sit-ups', fmt(s.totals.situps)],
        ['Duels', s.duels.length ? `${s.wins}\u2013${s.duels.length - s.wins}` : '\u2013'],
      ];
      y += 30;
      rows.forEach(([label, value], i) => {
        const col = i % 2;
        const row = Math.floor(i / 2);
        const x = 80 + col * 470;
        const top = y + row * 190;
        ctx.save();
        ctx.globalAlpha = ease(t, 0.1 + i * 0.08, 0.4);
        ctx.fillStyle = C.cream;
        ctx.globalAlpha *= 0.7;
        ctx.font = font(40, { serif: true, italic: true });
        ctx.textAlign = 'left';
        ctx.fillText(label, x, top + 40);
        ctx.globalAlpha /= 0.7;
        ctx.font = font(92, { weight: 900 });
        ctx.fillText(value, x, top + 140);
        ctx.restore();
      });
      if (s.songs[0]) {
        const song = `\u266b ${s.songs[0].title} \u2014 ${s.songs[0].artist}`;
        const short = song.length > 42 ? `${song.slice(0, 41).trimEnd()}\u2026` : song;
        text(ctx, t, short, y + 4 * 190 + 10, { size: 40, weight: 700, at: 0.8, fit: true });
      }
      brand(ctx, C.lime);
    },
  });

  return cards;
}

function groupCards(g, img) {
  const cards = [];
  const a = g.analogies;

  cards.push({
    key: 'together', gab: 'together', alt: `Together: ${fmt(g.totals.miles)} miles`,
    draw(ctx, t) {
      backdrop(ctx, t, C.lime, '#c2ee22', 2);
      let y = text(ctx, t, 'And together,', 170, { size: 80, serif: true, italic: true,
        color: C.ink });
      y = text(ctx, t, `${g.athletes} of you logged ${fmt(g.daysLogged)} days`, y, {
        size: 76, weight: 900, color: C.ink, at: 0.15 });
      const rows = [
        [g.totals.miles, 'miles', `about ${timesText(a.miles)}`, 1],
        [g.totals.pushups, 'push-ups', `${timesText(a.pushups)}, one rep a step`, 0],
        [g.totals.situps, 'sit-ups', `${timesText(a.situps)} filled, one sit-up a seat`, 0],
      ];
      y += 40;
      rows.forEach(([value, label, line, digits], i) => {
        const at = 0.5 + i * 0.6;
        y = counter(ctx, t, value, y, { at, digits, color: C.ink, size: 150,
          suffix: ` ${label}` });
        y = text(ctx, t, line, y - 20, { size: 46, weight: 700, color: C.ink, at: at + 0.4 });
        y += 20;
      });
    },
  });

  if (a.time.film) {
    cards.push({
      key: 'together-time', alt: `About ${Math.round(a.time.hours)} hours together`,
      draw(ctx, t) {
        backdrop(ctx, t, C.ink, '#1b1f26', 1);
        let y = text(ctx, t, 'Altogether, about', 380, { size: 76, serif: true, italic: true,
          color: C.lime });
        y = counter(ctx, t, Math.round(a.time.hours), y, { suffix: ' hours' });
        y = text(ctx, t, 'of sweat.', y - 10, { size: 100, weight: 900, at: 0.3 });
        const days = a.time.hours / 24;
        text(ctx, t, `That's ${days >= 1.95 ? `${Math.round(days)} days` : 'a day'} and nights `
          + 'without a single break.', y + 100, { size: 70, weight: 900, color: C.lime,
          at: 1.1 });
      },
    });
  }

  if (g.busiest) {
    const b = g.busiest;
    cards.push({
      key: 'busiest', alt: `Busiest day: ${b.date}`,
      draw(ctx, t) {
        backdrop(ctx, t, C.orange, '#f57a0c', 0);
        let y = text(ctx, t, 'The busiest day', 220, { size: 76, serif: true, italic: true,
          color: C.ink });
        y = text(ctx, t, `${b.weekday}, ${b.date}`, y, { size: 120, weight: 900, color: C.ink,
          at: 0.15, fit: true });
        y = counter(ctx, t, b.plain, y + 20, { color: C.ink, suffix: ' pts', size: 190 });
        y = text(ctx, t, `${b.athletes} athletes done`, y, { size: 64, weight: 900,
          color: C.ink, at: 0.9 });
        [[b.miles, 'miles', 1], [b.pushups, 'push-ups', 0], [b.situps, 'sit-ups', 0]]
          .forEach(([value, label, digits], i) => {
            y = text(ctx, t, `${fmt(value, digits)} ${label}`, y + 10, { size: 70,
              weight: 800, color: C.cream, at: 1.2 + i * 0.2 });
          });
      },
    });
  }

  if (g.duelOfYear) {
    const d = g.duelOfYear;
    cards.push({
      key: 'duel-of-year', alt: `Duel of the year: ${d.challenger} vs ${d.opponent}`,
      draw(ctx, t) {
        backdrop(ctx, t, C.red, '#f23b2e', 1);
        let y = text(ctx, t, 'Duel of the year', 200, { size: 80, serif: true, italic: true,
          color: C.ink });
        y = text(ctx, t, d.challenger, y + 40, { size: 120, weight: 900, at: 0.15, fit: true });
        y = text(ctx, t, 'vs', y, { size: 70, serif: true, italic: true, color: C.ink,
          at: 0.3 });
        y = text(ctx, t, d.opponent, y, { size: 120, weight: 900, at: 0.45, fit: true });
        y = text(ctx, t, `${d.date}, ${d.stake} points on the line`, y + 40, { size: 56,
          weight: 800, color: C.ink, at: 0.8 });
        y = text(ctx, t, `${Math.round(d.challenger_factor * 100)}% against `
          + `${Math.round(d.opponent_factor * 100)}% of their targets`, y + 20, { size: 64,
          weight: 900, at: 1.1 });
        y = text(ctx, t, `${d.winner} took it.`, y + 40, { size: 90, weight: 900, color: C.ink,
          at: 1.5 });
        if (d.picked) {
          text(ctx, t, 'Both sides near 3\u00d7 their target, and still this close.', y + 20, {
            size: 50, serif: true, italic: true, at: 1.8 });
        }
      },
    });
  }

  if (img.mosaic) {
    cards.push({
      key: 'mosaic', alt: `${g.photoCount} photos`,
      draw(ctx, t) {
        ctx.fillStyle = C.ink;
        ctx.fillRect(0, 0, W, H);
        const m = img.mosaic;
        const scale = Math.max(W / m.naturalWidth, H / m.naturalHeight) * (1.08 - 0.03 * t / 7);
        const dw = m.naturalWidth * scale;
        const dh = m.naturalHeight * scale;
        ctx.globalAlpha = ease(t, 0, 0.8);
        ctx.drawImage(m, (W - dw) / 2, (H - dh) / 2, dw, dh);
        ctx.globalAlpha = 1;
        const grd = ctx.createLinearGradient(0, H * 0.55, 0, H);
        grd.addColorStop(0, 'rgba(12,14,17,0)');
        grd.addColorStop(1, 'rgba(12,14,17,0.92)');
        ctx.fillStyle = grd;
        ctx.fillRect(0, H * 0.55, W, H * 0.45);
        const y = text(ctx, t, `${g.photoCount} photos`, H - 520, { size: 150, weight: 900,
          color: C.lime, at: 0.6 });
        text(ctx, t, `and ${g.songCount} songs, ${g.duelCount} duels, ${g.heistCount} heists.`,
          y, { size: 58, weight: 800, at: 0.9 });
      },
    });
  }

  if (g.awards.length) {
    // One award at a time: it comes in big in the middle, holds, then shrinks into its row,
    // and the rows fill the card from the top.
    const first = 0.8;
    const step = 2.0;                // seconds per award
    const hold = 1.3;                // in the spotlight before it moves to its row
    cards.push({
      key: 'awards', seconds: first + g.awards.length * step + 2.5, alt: 'Awards',
      draw(ctx, t) {
        backdrop(ctx, t, C.ink, '#161a20', 0);
        const top = text(ctx, t, 'And the awards go to\u2026', 110, { size: 66, serif: true,
          italic: true, color: C.yellow }) + 30;
        const row = Math.min(150, (H - top - 120) / g.awards.length);

        g.awards.forEach((award, i) => {
          const at = first + i * step;
          if (t < at) {
            return;
          }
          const move = ease(t, at + hold, 0.5);
          const y = top + i * row;

          // Its row, fading in as the spotlight shrinks into it.
          if (move > 0) {
            ctx.save();
            ctx.globalAlpha = move;
            ctx.textAlign = 'left';
            ctx.fillStyle = C.yellow;
            ctx.font = font(row * 0.34, { weight: 900 });
            ctx.fillText(award.title, 80, y + row * 0.38);
            const room = W - 160 - ctx.measureText(award.title).width - 30;
            ctx.fillStyle = C.cream;
            let px = row * 0.34;
            ctx.font = font(px, { weight: 800 });
            while (ctx.measureText(award.name).width > room && px > 18) {
              px -= 2;
              ctx.font = font(px, { weight: 800 });
            }
            ctx.textAlign = 'right';
            ctx.fillText(award.name, W - 80, y + row * 0.38);
            ctx.textAlign = 'left';
            ctx.globalAlpha = move * 0.7;
            px = row * 0.25;
            ctx.font = font(px, { serif: true, italic: true });
            while (ctx.measureText(award.detail).width > W - 160 && px > 18) {
              px -= 1;
              ctx.font = font(px, { serif: true, italic: true });
            }
            ctx.fillText(award.detail, 80, y + row * 0.74);
            ctx.restore();
          }

          // The spotlight: big, in the middle, then shrinking towards its row.
          if (move < 1) {
            const come = ease(t, at, 0.35);
            const scale = 1 - 0.6 * move;
            const cy = H * 0.55 + (y + row * 0.4 - H * 0.55) * move;
            ctx.save();
            ctx.globalAlpha = come * (1 - move);
            ctx.fillStyle = 'rgba(12,14,17,0.88)';
            ctx.fillRect(0, cy - 330 * scale, W, 660 * scale);
            ctx.translate(W / 2, cy);
            ctx.scale(scale, scale);
            ctx.textAlign = 'center';
            ctx.fillStyle = C.yellow;
            let size = 96;
            ctx.font = font(size, { weight: 900 });
            while (ctx.measureText(award.title).width > W - 120 && size > 40) {
              size -= 4;
              ctx.font = font(size, { weight: 900 });
            }
            ctx.fillText(award.title, 0, -110 + (1 - come) * 40);
            ctx.fillStyle = C.cream;
            size = 130;
            ctx.font = font(size, { weight: 900 });
            while (ctx.measureText(award.name).width > W - 120 && size > 40) {
              size -= 4;
              ctx.font = font(size, { weight: 900 });
            }
            ctx.fillText(award.name, 0, 60 + (1 - come) * 40);
            ctx.font = font(44, { serif: true, italic: true });
            wrap(ctx, award.detail, W - 200).slice(0, 2).forEach((line, k) => {
              ctx.fillText(line, 0, 150 + k * 54 + (1 - come) * 40);
            });
            ctx.restore();
          }
        });
      },
    });
  }

  if (g.podium.length) {
    cards.push({
      key: 'podium', gab: 'together', confetti: true, alt: `Podium: ${g.podium.map((p) => p.name)
        .join(', ')}`,
      draw(ctx, t) {
        backdrop(ctx, t, C.violet, '#8140f2', 2);
        text(ctx, t, 'The final podium', 170, { size: 84, serif: true, italic: true,
          align: 'center' });
        const order = [1, 0, 2];
        const heights = [760, 560, 420];
        const colW = 300;
        const base = H - 380;
        order.forEach((place, k) => {
          const p = g.podium[place];
          if (!p) {
            return;
          }
          const x = 90 + k * (colW + 15);
          const h = heights[place] * ease(t, 0.4 + (2 - place) * 0.5, 0.8);
          ctx.fillStyle = [C.yellow, C.cream, C.orange][place];
          roundRect(ctx, x, base - h, colW, h, 20);
          ctx.fill();
          ctx.fillStyle = C.ink;
          ctx.font = font(120, { weight: 900 });
          ctx.textAlign = 'center';
          if (h > 160) {
            ctx.fillText(String(place + 1), x + colW / 2, base - h + 140);
          }
          const e = ease(t, 0.9 + (2 - place) * 0.5, 0.5);
          ctx.save();
          ctx.globalAlpha = e;
          ctx.fillStyle = C.cream;
          let size = 64;
          ctx.font = font(size, { weight: 900 });
          while (ctx.measureText(p.first).width > colW + 10 && size > 30) {
            size -= 4;
            ctx.font = font(size, { weight: 900 });
          }
          ctx.fillText(p.first, x + colW / 2, base - heights[place] - 70);
          ctx.font = font(40, { weight: 700 });
          ctx.fillText(`${fmt(p.score)} pts`, x + colW / 2, base - heights[place] - 20);
          ctx.restore();
        });
        confettiLayer(ctx, t);
      },
    });
  }

  cards.push({
    key: 'bye', gab: 'bye', alt: 'Grazie, see you next December',
    draw(ctx, t) {
      backdrop(ctx, t, C.ink, '#1b1f26', 1);
      let y = text(ctx, t, 'Grazie', 520, { size: 230, weight: 900, color: C.lime,
        align: 'center' });
      y = text(ctx, t, 'for 25 days of reps, miles,', y + 20, { size: 60, serif: true,
        italic: true, align: 'center', at: 0.4 });
      y = text(ctx, t, 'heists, duels and songs.', y, { size: 60, serif: true, italic: true,
        align: 'center', at: 0.5 });
      text(ctx, t, 'See you next December.', y + 80, { size: 70, weight: 900, align: 'center',
        at: 0.9 });
      brand(ctx, C.cream);
    },
  });

  return cards;
}

// Confetti that falls for the first seconds of a card, the same every time (seeded).
function confettiLayer(ctx, t) {
  const colors = [C.lime, C.pink, C.yellow, C.cream, C.teal, C.orange];
  for (let i = 0; i < 140; i += 1) {
    const seed = Math.sin(i * 999.7) * 10000;
    const r = seed - Math.floor(seed);
    const x = (r * W + Math.sin(t * 2 + i) * 30) % W;
    const y = ((t * (380 + r * 320) + r * 2400) % (H + 200)) - 100;
    ctx.save();
    ctx.translate(x, y);
    ctx.rotate(t * 3 + i);
    ctx.fillStyle = colors[i % colors.length];
    ctx.fillRect(-12, -6, 24, 12);
    ctx.restore();
  }
}

// ---------------------------------------------------------------------------------------
// Gab on a card: he runs in from the right, says his line (mouth moving while the
// recording plays), then stands there; on the last card he waves.
// ---------------------------------------------------------------------------------------

// Where Gab stands and where his bubble goes, once he has landed: the drawing and the layout
// check (wrappedOverlaps) both use these boxes.
function gabBoxes(ctx, line) {
  const w = SPRITE_SIZE.width * GAB_SCALE;
  const h = SPRITE_SIZE.height * GAB_SCALE;
  const x = W - w - 30;
  const ground = H - 60;
  const body = { x, y: ground - h, w, h };
  if (!line) {
    return { body, bubble: null, lines: [] };
  }
  ctx.save();
  ctx.font = font(36, { weight: 800 });
  const lines = wrap(ctx, line.text, 560);
  const bw = Math.max(...lines.map((l) => ctx.measureText(l).width)) + 60;
  ctx.restore();
  const bh = lines.length * 46 + 40;
  const bx = Math.min(W - bw - 30, x + w / 2 - bw / 2 - 60);
  const bubble = { x: bx, y: body.y - bh - 30, w: bw, h: bh };
  return { body, bubble, lines };
}

// The highest point Gab or any of his bubbles for a kind of moment reaches: cards keep their
// words and pictures above it.
function gabTop(kind) {
  const ctx = document.createElement('canvas').getContext('2d');
  return Math.min(...GAB[kind].map((line) => gabBoxes(ctx, line).bubble.y));
}

function drawGab(ctx, t, gab, talking, waving) {
  const sprites = spriteFrames();
  const { body, bubble, lines } = gabBoxes(ctx, gab.line);
  const { w, h } = body;
  const run = Math.min(t / GAB_RUN_IN, 1);
  const x = body.x + (1 - ease(t, 0, GAB_RUN_IN)) * (w + 120);
  let frame = 'idle';
  if (run < 1) {
    frame = RUN_FRAMES[Math.floor(t * 12) % RUN_FRAMES.length];
  } else if (waving) {
    frame = Math.floor(t * 3) % 2 ? 'wave' : 'idle';
  } else if (talking) {
    frame = Math.floor(t * GAB_TALK_FPS) % 2 ? 'talk' : 'idle';
  }
  ctx.save();
  ctx.imageSmoothingEnabled = false;
  ctx.drawImage(sprites[frame], x, body.y, w, h);
  ctx.restore();

  if (run >= 1 && bubble) {
    // Speech bubble above him, right-aligned.
    const { x: bx, y: by, w: bw, h: bh } = bubble;
    ctx.save();
    ctx.font = font(36, { weight: 800 });
    ctx.globalAlpha = ease(t, GAB_RUN_IN, 0.25);
    ctx.fillStyle = C.cream;
    roundRect(ctx, bx, by, bw, bh, 26);
    ctx.fill();
    ctx.beginPath();
    ctx.moveTo(x + w * 0.45, by + bh + 26);
    ctx.lineTo(x + w * 0.35, by + bh - 2);
    ctx.lineTo(x + w * 0.58, by + bh - 2);
    ctx.fill();
    ctx.fillStyle = C.ink;
    ctx.textAlign = 'left';
    lines.forEach((line, i) => ctx.fillText(line, bx + 30, by + 58 + i * 46));
    ctx.restore();
  }
}

// ---------------------------------------------------------------------------------------
// Sound: one AudioContext made in the first tap. Music and voices are <audio> elements routed
// through gains, so the music can dip under Gab and the radio clips (iOS ignores the volume
// of an <audio> element, but not a gain).
// ---------------------------------------------------------------------------------------

const sound = {
  context: null, music: null, musicGain: null, voice: null, songs: [], index: 0,
  songStarted: 0, muted: false, voiceEnds: 0,
};

function startSound(songs) {
  const Context = window.AudioContext || window.webkitAudioContext;
  sound.songs = songs;
  sound.music = new Audio();
  sound.music.crossOrigin = 'anonymous';
  sound.music.preload = 'auto';
  sound.voice = new Audio();
  sound.voice.preload = 'auto';
  if (Context) {
    try {
      sound.context = new Context();
      sound.musicGain = sound.context.createGain();
      sound.musicGain.gain.value = MUSIC_LEVEL;
      sound.context.createMediaElementSource(sound.music).connect(sound.musicGain)
        .connect(sound.context.destination);
    } catch (error) {
      sound.context = null;
    }
  }
  if (songs.length) {
    playSongAt(0);
  }
}

function playSongAt(index) {
  if (!sound.songs.length) {
    return;
  }
  sound.index = index % sound.songs.length;
  const song = sound.songs[sound.index];
  const start = Math.min(Math.max(Number(song.start_sec) || 0, 0), 15);
  sound.music.src = `${song.preview_url}#t=${start}`;
  sound.songStarted = performance.now();
  sound.songStart = start;
  sound.music.muted = sound.muted;
  sound.music.play().catch(() => {});
}

// Called every frame: the next song when this one's 15 seconds are over, and the level.
function tickSound(paused) {
  if (!sound.music) {
    return;
  }
  if (sound.songs.length && !paused && sound.music.currentTime - sound.songStart >= SNIPPET) {
    playSongAt(sound.index + 1);
  }
  const ducked = !sound.voice.paused && !sound.voice.ended;
  const level = ducked ? MUSIC_DUCKED : MUSIC_LEVEL;
  if (sound.musicGain) {
    sound.musicGain.gain.setTargetAtTime(level, sound.context.currentTime, 0.15);
  } else {
    sound.music.volume = level;
  }
}

function playVoice(src) {
  if (!sound.voice) {
    return;
  }
  sound.voice.src = src;
  sound.voice.muted = sound.muted;
  sound.voice.currentTime = 0;
  sound.voice.play().catch(() => {});
}

function stopVoice() {
  if (sound.voice) {
    sound.voice.pause();
  }
}

function holdSound(on) {
  for (const media of [sound.music, sound.voice]) {
    if (!media) {
      continue;
    }
    if (on) {
      media.pause();
    } else if (media === sound.music || (media.src && !media.ended && media.currentTime > 0)) {
      media.play().catch(() => {});
    }
  }
}

function setMuted(on) {
  sound.muted = on;
  for (const media of [sound.music, sound.voice]) {
    if (media) {
      media.muted = on;
    }
  }
}

// ---------------------------------------------------------------------------------------
// The viewer
// ---------------------------------------------------------------------------------------

const view = {
  cards: [], index: 0, t: 0, last: 0, paused: false, held: false, raf: 0, gabLine: null,
  clipAt: -1, pressAt: 0, started: false,
};

function buildViewer(cards) {
  const canvas = $('wrapped-canvas');
  const bars = $('wrapped-bars');
  bars.replaceChildren(...cards.map(() => el('span', { class: 'wrapped-bar' },
    el('i', {}))));
  view.cards = cards;
  view.ctx = canvas.getContext('2d');
  return canvas;
}

function cardSeconds(card) {
  return card.seconds || CARD_SECONDS;
}

function pickLine(moment, used) {
  const lines = GAB[moment];
  const fresh = lines.filter((l) => !used.has(l.src));
  const line = (fresh.length ? fresh : lines)[used.size % (fresh.length || lines.length)];
  used.add(line.src);
  return line;
}

function goTo(index) {
  if (index < 0) {
    index = 0;
  }
  if (index >= view.cards.length) {
    closeViewer();
    return;
  }
  stopVoice();
  view.index = index;
  view.t = 0;
  view.clipAt = -1;
  view.voiceStarted = false;
  const card = view.cards[index];
  view.gab = card.gab ? { line: card.gabLine } : null;
  $('wrapped-alt').textContent = card.alt || '';
  [...$('wrapped-bars').children].forEach((bar, i) => {
    bar.firstChild.style.width = i < index ? '100%' : '0%';
  });
}

function frame(now) {
  const dt = Math.min((now - view.last) / 1000, 0.1);
  view.last = now;
  const card = view.cards[view.index];
  if (!view.paused && !view.held && view.started) {
    view.t += dt;
  }
  const t = view.t;
  let seconds = cardSeconds(card);

  // Gab's line starts as he lands; the card waits for it to end.
  if (view.gab && view.started) {
    if (!view.voiceStarted && t >= GAB_RUN_IN) {
      view.voiceStarted = true;
      playVoice(`assets/audio/${view.gab.line.src}.m4a`);
    }
    if (sound.voice && view.voiceStarted && !sound.voice.paused && sound.voice.duration) {
      seconds = Math.max(seconds, t + (sound.voice.duration - sound.voice.currentTime) + 1);
    }
  }

  // Radio clips, one after the other.
  if (card.clips && card.clips.length && view.started) {
    let start = 0.8;
    card.clips.forEach((clip, i) => {
      if (view.clipAt < i && t >= start) {
        view.clipAt = i;
        playVoice(`assets/wrapped/${clip.file}`);
      }
      start += clip.seconds + 0.6;
    });
  }

  // Before the first tap the cover stands still, as it looks once it has come in.
  view.ctx.clearRect(0, 0, W, H);
  card.draw(view.ctx, view.started ? t : 3);
  if (view.gab) {
    const talking = view.voiceStarted && sound.voice && !sound.voice.paused;
    drawGab(view.ctx, t, view.gab, talking, card.key === 'bye');
  }

  tickSound(view.paused || view.held);
  const bar = $('wrapped-bars').children[view.index];
  if (bar) {
    bar.firstChild.style.width = `${Math.min(t / seconds, 1) * 100}%`;
  }
  if (t >= seconds && view.started) {
    goTo(view.index + 1);
  }
  view.raf = requestAnimationFrame(frame);
}

function openViewer(cards, songs) {
  buildViewer(cards);
  const used = new Set();
  for (const card of cards) {
    if (card.gab) {
      card.gabLine = pickLine(card.gab, used);
    }
  }
  $('wrapped-viewer').hidden = false;
  document.body.classList.add('wrapped-open');
  goTo(0);
  view.started = false;
  $('wrapped-start').hidden = false;
  view.last = performance.now();
  view.raf = requestAnimationFrame(frame);

  $('wrapped-start').onclick = () => {
    $('wrapped-start').hidden = true;
    startSound(songs);
    view.started = true;
    goTo(0);
  };
}

function closeViewer() {
  cancelAnimationFrame(view.raf);
  stopVoice();
  if (sound.music) {
    sound.music.pause();
  }
  $('wrapped-viewer').hidden = true;
  document.body.classList.remove('wrapped-open');
  const url = new URL(location.href);
  url.searchParams.delete('a');
  history.replaceState(null, '', url);
  showChooser();
}

function wireControls() {
  const stage = $('wrapped-stage');
  let timer = 0;
  stage.addEventListener('pointerdown', (event) => {
    if (!view.started || event.target.closest('button')) {
      return;
    }
    view.pressAt = performance.now();
    timer = setTimeout(() => {
      view.held = true;
      holdSound(true);
    }, HOLD_MS);
  });
  stage.addEventListener('pointerup', (event) => {
    if (!view.started || event.target.closest('button')) {
      return;
    }
    clearTimeout(timer);
    if (view.held) {
      view.held = false;
      holdSound(false);
      return;
    }
    const box = stage.getBoundingClientRect();
    goTo(view.index + (event.clientX - box.left < box.width * 0.3 ? -1 : 1));
  });
  stage.addEventListener('pointercancel', () => {
    clearTimeout(timer);
    if (view.held) {
      view.held = false;
      holdSound(false);
    }
  });
  document.addEventListener('keydown', (event) => {
    if ($('wrapped-viewer').hidden) {
      return;
    }
    if (event.key === 'ArrowRight') {
      goTo(view.index + 1);
    } else if (event.key === 'ArrowLeft') {
      goTo(view.index - 1);
    } else if (event.key === 'Escape') {
      closeViewer();
    } else if (event.key === ' ') {
      event.preventDefault();
      view.paused = !view.paused;
      holdSound(view.paused);
    }
  });
  $('wrapped-close').addEventListener('click', closeViewer);
  $('wrapped-mute').addEventListener('click', () => {
    setMuted(!sound.muted);
    $('wrapped-mute').setAttribute('aria-pressed', String(sound.muted));
    $('wrapped-mute').textContent = sound.muted ? 'Sound off' : 'Sound on';
  });
  $('wrapped-save').addEventListener('click', saveCard);
  document.addEventListener('visibilitychange', () => {
    if (document.hidden && view.started) {
      view.paused = true;
      holdSound(true);
    } else if (view.paused && view.started) {
      view.paused = false;
      holdSound(false);
    }
  });
}

// The card as a PNG, as it looks at its end, without Gab: shared on a phone (the share sheet
// has "Save Image"), downloaded elsewhere.
async function saveCard() {
  const card = view.cards[view.index];
  const wasPaused = view.paused;
  view.paused = true;
  holdSound(true);
  const canvas = document.createElement('canvas');
  canvas.width = W;
  canvas.height = H;
  card.draw(canvas.getContext('2d'), 60);
  const blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/png'));
  const name = `advent-of-reps-wrapped-${card.key}.png`;
  try {
    const file = new File([blob], name, { type: 'image/png' });
    if (navigator.canShare && navigator.canShare({ files: [file] })) {
      await navigator.share({ files: [file] });
    } else {
      const link = el('a', { href: URL.createObjectURL(blob), download: name });
      document.body.append(link);
      link.click();
      link.remove();
      setTimeout(() => URL.revokeObjectURL(link.href), 4000);
    }
  } catch (error) {
    // The share sheet was closed: nothing to do.
  }
  view.paused = wasPaused;
  holdSound(wasPaused);
}

// ---------------------------------------------------------------------------------------
// Loading
// ---------------------------------------------------------------------------------------

function loadImage(url) {
  if (!url) {
    return Promise.resolve(null);
  }
  return new Promise((resolve) => {
    const image = new Image();
    image.crossOrigin = 'anonymous';
    image.onload = () => resolve(image);
    image.onerror = () => resolve(null);
    image.src = url;
  });
}

let all = null;

// The Wrapped opens when the last day is over for everyone: midnight after the last day in
// the latest athlete's zone (Los Angeles is done 9 hours after Rome). ?preview skips it.
// Remembered for the visit, so that every link and reload stays in the preview.
const PREVIEW = (() => {
  try {
    if (new URLSearchParams(location.search).has('preview')) {
      sessionStorage.setItem('aor_wrapped_preview', '1');
    }
    return sessionStorage.getItem('aor_wrapped_preview') === '1';
  } catch (error) {
    return new URLSearchParams(location.search).has('preview');
  }
})();
const PREVIEW_ARG = PREVIEW ? '&preview' : '';

// The instant when the clock in `tz` reads 00:00 on `iso` (YYYY-MM-DD).
function midnightIn(tz, iso) {
  const [y, m, d] = iso.split('-').map(Number);
  let guess = Date.UTC(y, m - 1, d);
  for (let i = 0; i < 2; i += 1) {
    const parts = Object.fromEntries(new Intl.DateTimeFormat('en-US', {
      timeZone: tz, year: 'numeric', month: 'numeric', day: 'numeric', hour: 'numeric',
      minute: 'numeric', hourCycle: 'h23',
    }).formatToParts(new Date(guess)).map((part) => [part.type, Number(part.value)]));
    const shown = Date.UTC(parts.year, parts.month - 1, parts.day, parts.hour, parts.minute);
    guess -= shown - Date.UTC(y, m - 1, d);
  }
  return guess;
}

function opensAt(data) {
  const [y, m, d] = data.wrapped.end_date.split('-').map(Number);
  const after = new Date(Date.UTC(y, m - 1, d + 1)).toISOString().slice(0, 10);
  const zones = new Set(data.board.athletes.map((a) => a.tz).filter(Boolean));
  zones.add(data.board.tz || 'America/Chicago');
  return Math.max(...[...zones].map((tz) => midnightIn(tz, after)));
}

async function loadData() {
  const [wrapped, board, radio, clips] = await Promise.all([
    api.wrapped(), api.leaderboard(), api.radioList().catch(() => ({ episodes: [] })),
    fetch(CLIPS_URL).then((r) => (r.ok ? r.json() : null)).catch(() => null),
  ]);
  all = buildAll({ wrapped, board, radio: radio.episodes || [], clips });
  all.opensAt = opensAt({ wrapped, board });
  return all;
}

// The cards of one story (an athlete's id, or 'group') and the songs under them.
async function storyCards(id) {
  const s = id === 'group' ? null : all.byId.get(id);
  const g = all.group;
  await Promise.all([document.fonts.load(font(60, { serif: true, italic: true })),
    document.fonts.load(font(60, { serif: true }))]).catch(() => {});
  const img = {};
  const [best, photo, cover, mosaic] = await Promise.all([
    loadImage(s && s.best && s.best.post && s.best.post.photo_path
      && photoUrl(s.best.post.photo_path)),
    loadImage(s && s.bestPhoto && s.bestPhoto.photo_path && photoUrl(s.bestPhoto.photo_path)),
    loadImage(s && s.songs[0] && artworkAt(s.songs[0], 600)),
    fetch(MOSAIC_URL).then((r) => (r.ok ? r.json() : null)).catch(() => null)
      .then((m) => loadImage(m && m.path && photoUrl(m.path))),
  ]);
  Object.assign(img, { best, photo, cover, mosaic });

  if (s && s.active) {
    return { cards: [...personalCards(s, img), ...groupCards(g, img)],
      songs: s.songs.length ? s.songs : g.songs.slice(0, 8) };
  }
  const cards = groupCards(g, img);
  if (s) {
    cards.unshift(personalCards(s, img)[0]);
  }
  return { cards, songs: g.songs.slice(0, 8) };
}

async function openStory(id) {
  const { cards, songs } = await storyCards(id);
  openViewer(cards, songs);
}

function showChooser() {
  const list = $('wrapped-list');
  const mine = storedName();
  const people = [...all.everyone].sort((a, b) => a.rank - b.rank || a.name.localeCompare(b.name));
  list.replaceChildren(
    ...people.map((s) => el('li', {}, el('a', {
      href: `?a=${s.id}${PREVIEW_ARG}`, class: s.name === mine ? 'mine' : '',
      onclick: (event) => {
        event.preventDefault();
        history.pushState(null, '', `?a=${s.id}${PREVIEW_ARG}`);
        openStory(s.id);
      },
    }, el('b', {}, s.active ? ordinal(s.rank) : '\u2013'), ` ${s.name}`))),
  );
  $('wrapped-group').href = `?a=group${PREVIEW_ARG}`;
  $('wrapped-group').onclick = (event) => {
    event.preventDefault();
    history.pushState(null, '', `?a=group${PREVIEW_ARG}`);
    openStory('group');
  };
  $('wrapped-chooser').hidden = false;
  $('loading').hidden = true;
}

async function main() {
  wireControls();
  try {
    await loadData();
  } catch (error) {
    $('loading').textContent = 'The Wrapped could not load. Try again in a minute.';
    return;
  }
  if (Date.now() < all.opensAt && !PREVIEW) {
    const when = new Date(all.opensAt).toLocaleString('en-US', {
      weekday: 'long', hour: 'numeric', minute: '2-digit', timeZoneName: 'short' });
    $('loading').textContent = `Wrapped opens once everyone's December 31 is over: ${when}. `
      + 'See you then!';
    return;
  }
  showChooser();
  const id = new URLSearchParams(location.search).get('a');
  if (id && (id === 'group' || all.byId.has(id))) {
    openStory(id);
  }
}

window.addEventListener('popstate', () => {
  const id = new URLSearchParams(location.search).get('a');
  if (!id && !$('wrapped-viewer').hidden) {
    closeViewer();
  }
});

main();

// Checks while building (wrapped.html?a=<id>&sheet=<first card>): four cards as they end, side
// by side, instead of the story.
const SHEET = new URLSearchParams(location.search).get('sheet');
if (SHEET !== null) {
  // times: one card at four moments instead of four cards at their end.
  window.wrappedSheet = (first = Number(SHEET), times = null) => {
    const sheet = document.createElement('canvas');
    sheet.width = W;
    sheet.height = H;
    const ctx = sheet.getContext('2d');
    const shown = times ? times.map(() => view.cards[first]) : view.cards.slice(first, first + 4);
    shown.forEach((card, i) => {
      const one = document.createElement('canvas');
      one.width = W;
      one.height = H;
      const t = times ? times[i] : 60;
      card.draw(one.getContext('2d'), t);
      if (card.gab) {
        // Gab with the longest of his lines for the card, the most it can cover.
        const line = [...GAB[card.gab]].sort((a, b) => b.text.length - a.text.length)[0];
        drawGab(one.getContext('2d'), t, { line }, false, card.key === 'bye');
      }
      ctx.drawImage(one, (i % 2) * W / 2, Math.floor(i / 2) * H / 2, W / 2, H / 2);
    });
    const image = new Image();
    image.src = sheet.toDataURL();
    image.style.cssText = 'position:fixed;inset:0;height:100vh;margin:auto;z-index:99;';
    document.getElementById('wrapped-sheet')?.remove();
    image.id = 'wrapped-sheet';
    document.body.append(image);
    return view.cards.map((c) => c.key).join(' ');
  };

  // Every card of every story, drawn as it ends (and at `times`): the words and pictures that
  // land under Gab or under any of his speech bubbles for that card, or off the card.
  window.wrappedOverlaps = async (times = [60]) => {
    const meet = (a, b) => b && a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h
      && b.y < a.y + a.h;
    const found = [];
    const ids = ['group', ...all.everyone.map((s) => s.id)];
    for (const id of ids) {
      const name = id === 'group' ? 'group' : all.byId.get(id).name;
      const { cards } = await storyCards(id);
      for (const card of cards) {
        const canvas = document.createElement('canvas');
        canvas.width = W;
        canvas.height = H;
        const ctx = canvas.getContext('2d');
        const zones = (card.gab ? GAB[card.gab] : []).flatMap((line) => {
          const { body, bubble } = gabBoxes(ctx, line);
          const pad = (box) => ({ x: box.x - 20, y: box.y - 20, w: box.w + 40, h: box.h + 40 });
          return [{ what: 'Gab', ...pad(body) }, { what: 'bubble', ...pad(bubble) }];
        });
        const boxes = [];
        const place = (what, x, y, w, h) => {
          const m = ctx.getTransform();
          const xs = [x, x + w].map((px) => m.a * px + m.e);
          const ys = [y, y + h].map((py) => m.d * py + m.f);
          boxes.push({ what, x: Math.min(...xs), y: Math.min(...ys),
            w: Math.abs(xs[1] - xs[0]), h: Math.abs(ys[1] - ys[0]) });
        };
        const fillText = ctx.fillText.bind(ctx);
        ctx.fillText = (value, x, y, ...rest) => {
          const m = ctx.measureText(value);
          if (ctx.globalAlpha > 0.05 && String(value).trim()) {
            place(String(value), x - m.actualBoundingBoxLeft, y - m.actualBoundingBoxAscent,
              m.actualBoundingBoxLeft + m.actualBoundingBoxRight,
              m.actualBoundingBoxAscent + m.actualBoundingBoxDescent);
          }
          fillText(value, x, y, ...rest);
        };
        const drawImage = ctx.drawImage.bind(ctx);
        ctx.drawImage = (image, ...a) => {
          const [x, y, w, h] = a.length >= 8 ? a.slice(4, 8) : a;
          if (ctx.globalAlpha > 0.05) {
            place('[picture]', x, y, w ?? image.width, h ?? image.height);
          }
          drawImage(image, ...a);
        };
        for (const t of times) {
          boxes.length = 0;
          card.draw(ctx, t);
          for (const box of boxes) {
            const off = box.what !== '[picture]' && (box.y < 40 || box.y + box.h > H - 40
              || box.x < 30 || box.x + box.w > W - 30);
            const hit = zones.find((z) => meet(box, z)) || (off && { what: 'edge' });
            if (hit) {
              found.push({ story: name, card: card.key, t, under: hit.what,
                what: box.what.slice(0, 50), y: Math.round(box.y),
                bottom: Math.round(box.y + box.h) });
            }
          }
        }
      }
    }
    return found;
  };
}
