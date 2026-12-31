// Wrapped: the numbers behind the story. Pure functions over three public answers and a file:
// wrapped() (every day of every athlete, targets, wager, special days), leaderboard()
// (scores by day, duels, heists, photos, notes, songs), radio_list() (episodes) and
// assets/wrapped/clips.json (radio clips per athlete, made by jobs/wrapped/clips.py).
// wrapped.js draws the cards from what these return.

// ---------------------------------------------------------------------------------------
// Settings
// ---------------------------------------------------------------------------------------

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov',
  'Dec'];

// Distances to compare miles with: [miles, phrase]. Road distances, rounded: "about".
const TRIPS = [
  [6.2, 'a 10K'],
  [13.1, 'a half marathon'],
  [26.2, 'a marathon'],
  [92, 'Chicago to Milwaukee'],
  [140, 'Rome to Naples'],
  [147, 'Chicago to Madison'],
  [170, 'Rome to Florence'],
  [215, 'New York to Boston'],
  [300, 'Chicago to St. Louis'],
  [355, 'Milan to Rome'],
];

// The group's miles, on a bigger map.
const LONG_TRIPS = [
  [740, 'the length of Italy, from the Alps to Sicily'],
  [790, 'Chicago to New York'],
  [885, 'Rome to Paris'],
  [1000, 'Chicago to Denver'],
  [2000, 'Chicago to Los Angeles'],
];

// Push-ups as stairs, one rep a step: [steps, phrase].
const CLIMBS = [
  [294, 'the Leaning Tower of Pisa'],
  [354, 'the Statue of Liberty, to the crown'],
  [463, 'Brunelleschi\'s Dome in Florence'],
  [1576, 'the Empire State Building'],
  [1665, 'the Eiffel Tower'],
  [2109, 'the Willis Tower'],
  [2909, 'the Burj Khalifa'],
];

// The group's push-ups: a bigger staircase than any athlete's.
const LONG_CLIMBS = [
  [11674, 'the longest staircase in the world, up the Niesen in Switzerland'],
];

// Sit-ups as seats, one sit-up a seat: [seats, phrase].
const SEATS = [
  [500, 'a Broadway theater'],
  [2000, 'La Scala in Milan'],
  [2800, 'Carnegie Hall'],
  [6000, 'Radio City Music Hall'],
  [19500, 'Madison Square Garden'],
  [20900, 'the United Center'],
  [41600, 'Wrigley Field'],
  [75800, 'San Siro'],
];

// The duel of the year, as the organizer picked it: Cook Chris vs Lane, December 18 (day 12).
const DUEL_OF_THE_YEAR = {
  day_number: 12,
  sides: ['6dfa309f-ffcd-40e8-8fbe-8f1e4e0c4a52', '045af0bf-911b-42ef-9681-767fb26ca968'],
};

// Time: a rep takes about 2 seconds, a mile about 12 minutes. Films to compare with: minutes.
const SECONDS_PER_REP = 2;
const MINUTES_PER_MILE = 12;
const FILMS = [
  [97, 'Elf'],
  [103, 'Home Alone'],
  [130, 'It\'s a Wonderful Life'],
  [175, 'The Godfather'],
  [682, 'the extended Lord of the Rings trilogy'],
  [1179, 'all eight Harry Potter films'],
];

// ---------------------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------------------

export function dateOf(startDate, dayNumber) {
  const [y, m, d] = startDate.split('-').map(Number);
  const date = new Date(Date.UTC(y, m - 1, d + dayNumber - 1));
  return `${MONTHS[date.getUTCMonth()]} ${date.getUTCDate()}`;
}

export function weekdayOf(startDate, dayNumber) {
  const [y, m, d] = startDate.split('-').map(Number);
  const date = new Date(Date.UTC(y, m - 1, d + dayNumber - 1));
  return date.toLocaleDateString('en-US', { timeZone: 'UTC', weekday: 'long' });
}

// Hour of the day (0 to 24, fractional) of an instant on a zone's clock.
function localHour(iso, tz) {
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone: tz, hour: 'numeric', minute: 'numeric', hourCycle: 'h23',
  }).formatToParts(new Date(iso));
  const get = (type) => Number(parts.find((p) => p.type === type).value);
  return get('hour') + get('minute') / 60;
}

function median(values) {
  if (!values.length) {
    return null;
  }
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.floor(sorted.length / 2)];
}

// The comparison that fits best: the largest item at most `value` (as "N times" when it goes
// in more than once), or the smallest as a fraction when `value` is below all of them.
function compare(value, items) {
  const fits = items.filter(([size]) => size <= value);
  if (!fits.length) {
    const [size, phrase] = items[0];
    return { times: value / size, phrase };
  }
  // Prefer an item that goes in 1 to 3 times; among those the largest.
  const close = fits.filter(([size]) => value / size < 3.5);
  const [size, phrase] = (close.length ? close : fits)[(close.length ? close : fits).length - 1];
  return { times: value / size, phrase };
}

export function timesText({ times, phrase }) {
  if (times < 0.95) {
    return `${Math.round(times * 100)}% of ${phrase}`;
  }
  const rounded = times < 1.15 ? 1 : Math.round(times * 2) / 2;
  if (rounded === 1) {
    return phrase;
  }
  return `${phrase}, ${String(rounded).replace('.5', '½')} times`;
}

export function milesAnalogy(miles, items = TRIPS) {
  return miles > 0 ? compare(miles, items) : null;
}

export function climbAnalogy(reps, items = CLIMBS) {
  return reps > 0 ? compare(reps, items) : null;
}

export function seatAnalogy(reps, items = SEATS) {
  return reps > 0 ? compare(reps, items) : null;
}

export function timeAnalogy(totals) {
  const minutes = totals.miles * MINUTES_PER_MILE
    + (totals.pushups + totals.situps) * SECONDS_PER_REP / 60;
  return { hours: minutes / 60, film: minutes > 0 ? compare(minutes, FILMS) : null };
}

// ---------------------------------------------------------------------------------------
// Ranks by day: from each athlete's score of each day (work, bonuses and big moves).
// ---------------------------------------------------------------------------------------

function rankHistory(board, totalDays) {
  const running = new Map(board.athletes.map((a) => [a.public_id, 0]));
  const byDay = new Map(board.athletes.map((a) => [a.public_id,
    new Map(a.daily_scores.map((s) => [s.day_number, s.score]))]));
  const history = new Map(board.athletes.map((a) => [a.public_id, []]));

  for (let day = 1; day <= totalDays; day += 1) {
    for (const [id, scores] of byDay) {
      running.set(id, running.get(id) + (scores.get(day) || 0));
    }
    const values = [...running.values()];
    for (const [id, score] of running) {
      history.get(id).push({ day, score, rank: 1 + values.filter((v) => v > score).length });
    }
  }
  return history;
}

// ---------------------------------------------------------------------------------------
// One athlete
// ---------------------------------------------------------------------------------------

function longestStreak(dayNumbers) {
  let best = 0;
  let run = 0;
  let previous = null;
  for (const n of dayNumbers) {
    run = previous === n - 1 ? run + 1 : 1;
    best = Math.max(best, run);
    previous = n;
  }
  return best;
}

function timingLabel(hour) {
  if (hour === null) {
    return null;
  }
  if (hour < 10) {
    return { label: 'Early bird', line: 'Done before most people finish breakfast.' };
  }
  if (hour < 14) {
    return { label: 'Lunch-break legend', line: 'The day is done by lunch.' };
  }
  if (hour < 18) {
    return { label: 'Afternoon athlete', line: 'The afternoon belongs to you.' };
  }
  if (hour < 21) {
    return { label: 'After-work warrior', line: 'Work ends, the reps begin.' };
  }
  return { label: 'Night owl', line: 'When everybody sleeps, you log.' };
}

function songList(posts) {
  const songs = new Map();
  for (const post of posts) {
    if (post.song && post.song.preview_url) {
      const key = post.song.track_id || post.song.preview_url;
      const entry = songs.get(key) || { song: post.song, count: 0, last: 0 };
      entry.count += 1;
      entry.last = Math.max(entry.last, post.day_number);
      songs.set(key, entry);
    }
  }
  return [...songs.values()].sort((a, b) => b.count - a.count || b.last - a.last)
    .map((e) => e.song);
}

export function athleteStats(id, data) {
  const { wrapped, board, radio, clips } = data;
  const athlete = wrapped.athletes.find((a) => a.public_id === id);
  const row = board.athletes.find((a) => a.public_id === id);
  if (!athlete || !row) {
    return null;
  }

  const total = wrapped.total_days;
  const possible = total - athlete.first_day_number + 1;
  const days = athlete.days;
  const completed = days.filter((d) => d.completed).map((d) => d.day_number);
  const posts = board.photos.filter((p) => p.public_id === id);
  const postOn = new Map(posts.map((p) => [p.day_number, p]));

  // Best day: the most work points, plain (no theme doubling).
  const best = days.length ? days.reduce((a, b) => (b.plain > a.plain ? b : a)) : null;

  // Timing: when the day was done, on the athlete's own clock.
  const hours = days.filter((d) => d.completed_at).map((d) => localHour(d.completed_at, d.tz));
  const hour = median(hours);

  // Duels that are over.
  const duels = board.moves.filter((m) => m.kind === 'duel' && m.over
    && (m.challenger_id === id || m.opponent_id === id)).map((m) => {
    const mine = m.challenger_id === id;
    return {
      day_number: m.day_number,
      stake: m.stake,
      won: m.winner_id === id,
      opponent: mine ? m.opponent : m.challenger,
      opponent_id: mine ? m.opponent_id : m.challenger_id,
      factor: mine ? m.challenger_factor : m.opponent_factor,
      opponent_factor: mine ? m.opponent_factor : m.challenger_factor,
    };
  });
  const rivals = new Map();
  for (const duel of duels) {
    const entry = rivals.get(duel.opponent_id) || { name: duel.opponent, count: 0, wins: 0 };
    entry.count += 1;
    entry.wins += duel.won ? 1 : 0;
    rivals.set(duel.opponent_id, entry);
  }
  const rival = [...rivals.values()].sort((a, b) => b.count - a.count)[0] || null;
  const wins = duels.filter((d) => d.won);
  const bestWin = wins.sort((a, b) => b.stake - a.stake
    || (b.factor - b.opponent_factor) - (a.factor - a.opponent_factor))[0] || null;

  // Heists.
  const heists = board.moves.filter((m) => m.kind === 'heist');
  const stole = heists.find((m) => m.thief_id === id) || null;
  const robbed = heists.filter((m) => m.victim_id === id);

  // Special days.
  const dayOf = new Map(days.map((d) => [d.day_number, d]));
  const special = wrapped.special_days.map((s) => {
    const d = dayOf.get(s.day_number);
    const gained = d ? d.tough_bonus + d.theme_bonus + Math.max(d.work - d.plain, 0) : 0;
    return { ...s, gained, done: Boolean(d && d.completed) };
  }).filter((s) => s.day_number >= athlete.first_day_number);

  // Photos, notes, songs.
  // The photo card shows another day than the best day's: one with a note first.
  const photoDays = posts.filter((p) => p.photo_path);
  const others = photoDays.filter((p) => !best || p.day_number !== best.day_number);
  const bestPhoto = [...(others.length ? others : photoDays)].sort((a, b) =>
    Number(Boolean(b.note)) - Number(Boolean(a.note))
    || (dayOf.get(b.day_number)?.plain || 0) - (dayOf.get(a.day_number)?.plain || 0))[0]
    || null;
  const notes = posts.filter((p) => p.note);
  const bestNote = (bestPhoto && bestPhoto.note ? bestPhoto
    : [...notes].sort((a, b) => b.note.length - a.note.length)[0]) || null;

  // Rank journey.
  const journey = data.ranks.get(id) || [];
  const ranks = journey.map((j) => j.rank);
  const worst = ranks.length ? Math.max(...ranks.slice(athlete.first_day_number - 1)) : null;

  const totals = row.totals;
  const reps = totals.pushups + totals.situps;
  const stats = {
    id,
    name: athlete.name,
    first: athlete.name.split(/[\s(]/)[0].replace(/[^\p{L}\p{N}'-]/gu, '') || athlete.name,
    active: days.length > 0,
    rank: row.rank,
    score: row.score,
    possible,
    completed,
    streak: longestStreak(completed),
    totals,
    best: best && {
      ...best,
      date: dateOf(wrapped.start_date, best.day_number),
      weekday: weekdayOf(wrapped.start_date, best.day_number),
      post: postOn.get(best.day_number) || null,
    },
    hour,
    hours,
    timing: timingLabel(hour),
    taps: days.reduce((sum, d) => sum + d.taps, 0),
    tapDays: days.filter((d) => d.taps > 0).length,
    duels,
    wins: wins.length,
    rival,
    bestWin,
    stole,
    robbed,
    special,
    wager: athlete.wager && athlete.wager.is_over !== null ? athlete.wager : null,
    posts,
    photoCount: photoDays.length,
    noteCount: notes.length,
    songs: songList(posts),
    bestPhoto,
    bestNote,
    journey,
    worstRank: worst,
    episodes: radio.filter((e) => e.sides.some((s) => s.public_id === id)),
    clips: (clips && clips.athletes && clips.athletes[id]) || [],
    analogies: {
      miles: milesAnalogy(totals.miles),
      pushups: climbAnalogy(totals.pushups),
      situps: seatAnalogy(totals.situps),
      time: timeAnalogy(totals),
    },
    reps,
  };
  stats.type = athleteType(stats);
  return stats;
}

// ---------------------------------------------------------------------------------------
// Athlete type: an adjective from how they played and a noun from what they did.
// ---------------------------------------------------------------------------------------

function athleteType(s) {
  if (!s.active) {
    return null;
  }
  const miles = s.totals.miles * 100;          // a mile is worth about 100 points
  const pushups = s.totals.pushups * 100 / 75;
  const situps = s.totals.situps * 100 / 200;
  const sum = miles + pushups + situps || 1;
  const shares = { miles: miles / sum, pushups: pushups / sum, situps: situps / sum };
  const top = Object.entries(shares).sort((a, b) => b[1] - a[1])[0];
  const noun = top[1] < 0.45 ? ['All-Rounder', 'a bit of everything, every day']
    : { miles: ['Road Runner', 'the miles are your thing'],
      pushups: ['Push-up Machine', 'the floor knows your face'],
      situps: ['Core Crusher', 'sit-ups by the hundred'] }[top[0]];

  const perDay = s.tapDays ? s.taps / s.tapDays : 0;
  let adjective;
  if (s.completed.length === s.possible && s.possible >= 20) {
    adjective = ['Relentless', `${s.completed.length} of ${s.possible} days`];
  } else if (s.stole && s.wins >= 2) {
    adjective = ['Ruthless', 'a heist and duels won'];
  } else if (s.hour !== null && s.hour >= 21) {
    adjective = ['Midnight', 'logged in the dark'];
  } else if (s.hour !== null && s.hour < 10) {
    adjective = ['Sunrise', 'done before breakfast'];
  } else if (s.tapDays >= 3 && perDay <= 2) {
    adjective = ['Lightning', 'the whole day logged in one go'];
  } else if (s.songs.length >= 8) {
    adjective = ['Rockstar', `${s.songs.length} songs shared`];
  } else if (s.wins >= 2) {
    adjective = ['Gladiator', `${s.wins} duels won`];
  } else if (s.completed.length < s.possible / 2) {
    adjective = ['Mysterious', 'rare, but memorable, appearances'];
  } else {
    adjective = ['Steady', 'day after day'];
  }
  return { title: `The ${adjective[0]} ${noun[0]}`, line: `${adjective[1]}; ${noun[1]}.` };
}

// ---------------------------------------------------------------------------------------
// The group
// ---------------------------------------------------------------------------------------

// Awards: every active athlete gets exactly one. Each award ranks the athletes by a metric
// (higher is better); the pairs are handed out best place first.
const AWARDS = [
  ['The Iron Streak', 'longest streak', (s) => s.streak * 1000 + s.completed.length,
    (s) => `${s.streak} days in a row`],
  ['Mileage Monster', 'most miles', (s) => s.totals.miles, (s) => `${fmt(s.totals.miles)} miles`],
  ['Push-up Pro', 'most push-ups', (s) => s.totals.pushups,
    (s) => `${fmt(s.totals.pushups)} push-ups`],
  ['Sit-up Supreme', 'most sit-ups', (s) => s.totals.situps,
    (s) => `${fmt(s.totals.situps)} sit-ups`],
  ['Most Wanted', 'robbed the most', (s) => s.robbed.length,
    (s) => `robbed ${s.robbed.length} times`],
  ['The Cat Burglar', 'biggest heist', (s) => (s.stole ? s.stole.amount : 0),
    (s) => `${fmt(s.stole.amount)} points stolen from ${s.stole.victim}`],
  ['Duel Master', 'best duel record', (s) => s.wins * 10 - (s.duels.length - s.wins),
    (s) => `${s.wins} won, ${s.duels.length - s.wins} lost`],
  ['Biggest Single Day', 'best day', (s) => (s.best ? s.best.plain : 0),
    (s) => `${fmt(s.best.plain)} points on ${s.best.date}`],
  ['Night Owl', 'latest logger', (s) => (s.hour === null ? -1 : s.hour),
    (s) => `usually done at ${clock(s.hour)}`],
  ['Early Bird', 'earliest logger', (s) => (s.hour === null ? -1 : 24 - s.hour),
    (s) => `usually done at ${clock(s.hour)}`],
  ['The DJ', 'most songs', (s) => s.songs.length, (s) => `${s.songs.length} songs shared`],
  ['Paparazzi Favorite', 'most photos', (s) => s.photoCount, (s) => `${s.photoCount} photos`],
  ['The Poet', 'most notes', (s) => s.noteCount, (s) => `${s.noteCount} notes written`],
  ['High Roller', 'biggest wager', (s) => (s.wager ? s.wager.times : 0),
    (s) => `bet ${s.wager.times} times the usual day`],
  ['The Sniper', 'whole day in one go', (s) => (s.tapDays >= 3 ? 10 - s.taps / s.tapDays : -1),
    (s) => 'logs the whole day at once'],
  ['The Climber', 'biggest climb', (s) => (s.worstRank ? s.worstRank - s.rank : 0),
    (s) => `from ${ordinal(s.worstRank)} to ${ordinal(s.rank)}`],
  ['Special Ops', 'special days', (s) => s.special.reduce((sum, d) => sum + d.gained, 0),
    (s) => `${fmt(s.special.reduce((sum, d) => sum + d.gained, 0))} bonus points on special days`],
  ['The Cameo', 'quality over quantity', (s) => (s.completed.length ? s.score
    / s.completed.length / 1000 : 0), (s) => `${s.completed.length} days, every one counted`],
];

function fmt(value) {
  return Number(value).toLocaleString('en-US', { maximumFractionDigits: 1 });
}

export function ordinal(n) {
  const s = ['th', 'st', 'nd', 'rd'];
  const v = n % 100;
  return n + (s[(v - 20) % 10] || s[v] || s[0]);
}

export function clock(hour) {
  const h = Math.floor(hour);
  const m = Math.round((hour - h) * 60 / 5) * 5;
  const hh = (m === 60 ? h + 1 : h) % 24;
  const mm = m === 60 ? 0 : m;
  return `${hh % 12 || 12}:${String(mm).padStart(2, '0')} ${hh < 12 ? 'AM' : 'PM'}`;
}

function giveAwards(athletes) {
  const pairs = [];
  AWARDS.forEach(([title, what, metric, text], order) => {
    const ranked = athletes.map((s) => ({ s, v: metric(s) })).filter((x) => x.v > 0)
      .sort((a, b) => b.v - a.v);
    ranked.forEach((x, place) => pairs.push({ title, what, text, s: x.s, place, order }));
  });
  pairs.sort((a, b) => a.place - b.place || a.order - b.order);

  const given = new Map();
  const used = new Set();
  for (const pair of pairs) {
    if (!given.has(pair.s.id) && !used.has(pair.title)) {
      given.set(pair.s.id, { title: pair.title, detail: pair.text(pair.s), name: pair.s.name });
      used.add(pair.title);
    }
  }
  return athletes.filter((s) => given.has(s.id)).sort((a, b) => a.rank - b.rank)
    .map((s) => ({ ...given.get(s.id), rank: s.rank, id: s.id }));
}

export function groupStats(data, everyone) {
  const { wrapped, board } = data;
  const active = everyone.filter((s) => s.active);
  const totals = { miles: 0, pushups: 0, situps: 0 };
  for (const s of active) {
    totals.miles += s.totals.miles;
    totals.pushups += s.totals.pushups;
    totals.situps += s.totals.situps;
  }

  // Busiest day: the most work points across everyone.
  const perDay = new Map();
  for (const a of wrapped.athletes) {
    for (const d of a.days) {
      const e = perDay.get(d.day_number) || { day_number: d.day_number, plain: 0, miles: 0,
        pushups: 0, situps: 0, athletes: 0 };
      e.plain += d.plain;
      e.miles += d.miles;
      e.pushups += d.pushups;
      e.situps += d.situps;
      e.athletes += d.completed ? 1 : 0;
      perDay.set(d.day_number, e);
    }
  }
  const busiest = [...perDay.values()].sort((a, b) => b.plain - a.plain)[0] || null;

  // Duel of the year: the one the organizer picked (Cook Chris vs Lane on December 18,
  // 298% against 315%); without it, the most combined effort.
  const duels = board.moves.filter((m) => m.kind === 'duel' && m.over && m.winner_id
    && m.challenger_factor > 0 && m.opponent_factor > 0);
  const picked = duels.find((m) => m.day_number === DUEL_OF_THE_YEAR.day_number
    && [m.challenger_id, m.opponent_id].sort().join() === [...DUEL_OF_THE_YEAR.sides].sort()
      .join());
  const closest = picked || [...duels].sort((a, b) => (b.challenger_factor + b.opponent_factor)
    - (a.challenger_factor + a.opponent_factor))[0] || null;

  const podium = [...active].sort((a, b) => a.rank - b.rank).slice(0, 3);
  const photos = board.photos.filter((p) => p.photo_path);

  return {
    athletes: active.length,
    totals,
    reps: totals.pushups + totals.situps,
    daysLogged: active.reduce((sum, s) => sum + s.completed.length, 0),
    photoCount: photos.length,
    songCount: board.photos.filter((p) => p.song).length,
    duelCount: duels.length,
    heistCount: board.moves.filter((m) => m.kind === 'heist').length,
    busiest: busiest && {
      ...busiest,
      date: dateOf(wrapped.start_date, busiest.day_number),
      weekday: weekdayOf(wrapped.start_date, busiest.day_number),
    },
    duelOfYear: closest && { ...closest, picked: Boolean(picked),
      date: dateOf(wrapped.start_date, closest.day_number) },
    podium,
    // Awards go to those who logged at least half of the days they could.
    awards: giveAwards(active.filter((s) => s.completed.length >= s.possible / 2)),
    songs: songList(board.photos),
    analogies: {
      miles: milesAnalogy(totals.miles, LONG_TRIPS),
      pushups: climbAnalogy(totals.pushups, LONG_CLIMBS),
      situps: seatAnalogy(totals.situps, SEATS.filter(([seats]) => seats >= 19500)),
      time: timeAnalogy(totals),
    },
  };
}

// Everything the page needs: {byId: Map id -> stats, group}.
export function buildAll(data) {
  data.ranks = rankHistory(data.board, data.wrapped.total_days);
  const everyone = data.wrapped.athletes.map((a) => athleteStats(a.public_id, data))
    .filter(Boolean);
  return { byId: new Map(everyone.map((s) => [s.id, s])), everyone,
    group: groupStats(data, everyone) };
}
