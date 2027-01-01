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
// A special day's rule in a few words, with its bar when it has one.
function ruleText(s) {
  if (s.all_three_bonus > 0) {
    return `All three: ${ALL_THREE.miles}+ mile, ${ALL_THREE.pushups}+ push-ups, `
      + `${ALL_THREE.situps}+ sit-ups.`;
  }
  return s.label.replace(/ today\.?$/, '.');
}

// Why a special day brought no bonus, from what was logged that day (none when nothing was:
// the card's grey dash says it).
function missedText(s, d) {
  if (!d || !(d.miles || d.pushups || d.situps)) {
    return null;
  }
  if (s.all_three_bonus > 0) {
    const short = Object.entries(ALL_THREE).filter(([k, bar]) => (d[k] || 0) < bar)
      .map(([k, bar]) => (d[k] ? `${fmt(d[k])} of ${bar} `
        + `${k === 'miles' ? 'mile' : ACTIVITY_WORDS[k]}` : `no ${ACTIVITY_WORDS[k]}`));
    return `${d.completed ? 'Day done, but' : 'Day not finished:'} ${short.join(', ')}`;
  }
  if (s.double_activity) {
    return `No ${ACTIVITY_WORDS[s.double_activity]} that day`;
  }
  return d.completed ? 'No bonus that day' : 'Day not finished';
}

// The all-three day's bar, as aor_daily_parts scores it (supabase/schema.sql).
const ALL_THREE = { miles: 1, pushups: 25, situps: 50 };
const ACTIVITY_WORDS = { miles: 'run/walk', pushups: 'push-ups', situps: 'sit-ups' };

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

// Points of one activity on one day, as the database scores it (aor_activity_score): 100 x
// (amount / benchmark)^0.75, with big days of push-ups and sit-ups eased in to weigh more.
function eased(amount, from, full, weight) {
  if (amount <= from) {
    return amount;
  }
  if (amount < full) {
    const x = (amount - from) / (full - from);
    return amount + (weight - 1) * (full - from) * (x ** 3 - x ** 4 / 2);
  }
  return amount + (weight - 1) * ((full - from) / 2 + amount - full);
}

function activityPoints(activity, amount) {
  const value = Math.max(Number(amount) || 0, 0);
  const shaped = { miles: value, pushups: eased(value, 200, 300, 1.5),
    situps: eased(value, 1200, 1600, 1.25) }[activity];
  const benchmark = { miles: 1, pushups: 75, situps: 200 }[activity];
  return Math.round(100 * (shaped / benchmark) ** 0.75);
}

// Share (0 to 1) of an athlete's work points that came from each activity.
function pointShares(days) {
  const points = { miles: 0, pushups: 0, situps: 0 };
  for (const d of days) {
    for (const a of Object.keys(points)) {
      points[a] += activityPoints(a, d[a]);
    }
  }
  const sum = points.miles + points.pushups + points.situps || 1;
  return { miles: points.miles / sum, pushups: points.pushups / sum, situps: points.situps / sum };
}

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
    return { ...s, gained, done: Boolean(d && d.completed), rule: ruleText(s),
      missed: gained > 0 ? null : missedText(s, d) };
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
    shares: pointShares(days),
  };
  stats.type = null;           // given in buildAll, against everyone (giveTypes)
  return stats;
}

// ---------------------------------------------------------------------------------------
// Athlete type: "The <adjective> <noun>", different for every athlete. The noun is the
// activity they leaned on more than the group did; the adjective is the trait where they
// stand out most, handed out best place first, each adjective to one athlete only.
// ---------------------------------------------------------------------------------------

const WORTH = { miles: 100, pushups: 100 / 75, situps: 100 / 200 };   // points per unit, about

const NOUNS = {
  miles: ['Road Runner', 'the miles are your thing'],
  pushups: ['Push-up Machine', 'the floor knows your face'],
  situps: ['Core Crusher', 'sit-ups by the hundred'],
};

// [adjective, metric (higher stands out more; 0 or less: not eligible), line].
const ADJECTIVES = [
  ['Relentless', (s) => (s.completed.length === s.possible ? 1000 + s.possible : 0),
    (s) => `${s.completed.length} of ${s.possible} days`],
  ['Sunrise', (s) => (s.hour === null ? 0 : 24 - s.hour),
    (s) => `usually done by ${clock(s.hour)}`],
  ['Midnight', (s) => (s.hour === null ? 0 : s.hour), (s) => `usually done at ${clock(s.hour)}`],
  ['Ruthless', (s) => (s.stole ? s.stole.amount : 0),
    (s) => `${fmt(s.stole.amount)} points stolen from ${s.stole.victim}`],
  ['Rockstar', (s) => s.songs.length, (s) => `${s.songs.length} songs shared`],
  ['Lightning', (s) => (s.tapDays >= 3 ? 20 - s.taps / s.tapDays : 0),
    () => 'the whole day logged in a few taps'],
  ['Gladiator', (s) => s.duels.length, (s) => `${s.duels.length} duels fought`],
  ['Poetic', (s) => s.noteCount, (s) => `${s.noteCount} notes written`],
  ['Rising', (s) => (s.worstRank ? s.worstRank - s.rank : 0),
    (s) => `from ${ordinal(s.worstRank)} to ${ordinal(s.rank)}`],
  ['Explosive', (s) => (s.best ? s.best.plain : 0),
    (s) => `${fmt(s.best.plain)} points in one day`],
  ['Mysterious', (s) => s.possible - s.completed.length,
    () => 'rare, but memorable, appearances'],
  ['Steady', () => 0.001, () => 'day after day'],
];

function giveTypes(everyone) {
  const active = everyone.filter((s) => s.active);
  const group = { miles: 0, pushups: 0, situps: 0 };
  for (const s of active) {
    for (const a of Object.keys(group)) {
      group[a] += s.totals[a] * WORTH[a];
    }
  }
  const groupSum = group.miles + group.pushups + group.situps || 1;

  const pairs = [];
  ADJECTIVES.forEach(([word, metric, line], order) => {
    active.map((s) => ({ s, v: metric(s) })).filter((x) => x.v > 0).sort((a, b) => b.v - a.v)
      .forEach((x, place) => pairs.push({ word, line, s: x.s, place, order }));
  });
  pairs.sort((a, b) => a.place - b.place || a.order - b.order);
  const adjective = new Map();
  const used = new Set();
  for (const pair of pairs) {
    if (!adjective.has(pair.s.id) && !used.has(pair.word)) {
      adjective.set(pair.s.id, pair);
      used.add(pair.word);
    }
  }

  for (const s of active) {
    const sum = Object.keys(group).reduce((t, a) => t + s.totals[a] * WORTH[a], 0) || 1;
    const lean = Object.keys(group).map((a) => [a, (s.totals[a] * WORTH[a] / sum)
      / (group[a] / groupSum || 1)]).sort((a, b) => b[1] - a[1])[0][0];
    const [noun, nounLine] = NOUNS[lean];
    const adj = adjective.get(s.id) || { word: 'Steady', line: () => 'day after day' };
    s.type = { title: `The ${adj.word} ${noun}`, line: `${adj.line(s)}; ${nounLine}.` };
    if (TYPE_PICKS[s.id]) {
      const [title, line] = TYPE_PICKS[s.id];
      s.type = { title, line: line(s) };
    }
  }
}

// Athlete types as the organizer picked them (December 31 polls), by public id; the line
// under each is worked out from the month. Anyone not listed keeps the type worked out above.
const running = (s) => `${Math.round(s.shares.miles * 100)}% of the points running`;
const TYPE_PICKS = {
  '4d7d33df-058a-45e7-a701-7344957549c1': ['The Relentless Road Runner', (s) =>
    `${s.completed.length} of ${s.possible} days, and ${running(s)}: `
    + `${fmt(s.totals.miles)} miles.`],
  'f6e03fa8-7d40-4601-9cbb-2866accf58bc': ['The Rising Distance Demon', (s) =>
    `From ${ordinal(s.worstRank)} to ${ordinal(s.rank)}, on ${fmt(s.totals.miles)} miles.`],
  'ff88cefc-cd57-4ec6-af4c-6a7900bfb906': ['The Undefeated Trail Blazer', (s) =>
    `${s.duels.length} duels, ${s.wins} wins, and ${running(s)}.`],
  '6dfa309f-ffcd-40e8-8fbe-8f1e4e0c4a52': ['The Gladiator All-Rounder', (s) =>
    `${s.duels.length} duels; the points split between the road and the floor.`],
  '548bd089-53a1-421d-aa4b-d549c5b4a088': ['The Steady Triathlete', (s) =>
    `A bit of all three, ${s.completed.length} days out of ${s.possible}.`],
  '9ce45910-58e1-45e8-a766-90721cb48d14': ['The Sunrise Road Runner', (s) =>
    `Done by ${clock(s.hour)}, and ${running(s)}.`],
  '20fe4e78-c72b-43d7-9592-f481354ae33d': ['The Iron-Arms Early Riser', (s) =>
    `${fmt(s.totals.pushups)} push-ups, usually done by ${clock(s.hour)}.`],
  '045af0bf-911b-42ef-9681-767fb26ca968': ['The Night-Shift Mile Muncher', (s) =>
    `${fmt(s.totals.miles)} miles, usually done at ${clock(s.hour)}.`],
  'dc6ce662-e4c4-44bb-8149-bbead62556d6': ['The Lightning All-Rounder', () =>
    'The whole day logged in a few taps.'],
  'e2e6faed-babf-4beb-939c-fb1f165b68ab': ['The Mysterious All-Rounder', () =>
    'Rare, but memorable, appearances.'],
  '740b1f5d-8ceb-443b-b830-dd7d3cfbda77': ['The Retired Legend', (s) =>
    `${fmt(s.best.plain)} points in one day, and then retired.`],
  '35ea470a-28c4-4adf-b8c9-c18ca6caed7a': ['The Night Owl Marathoner', (s) =>
    `Usually done at ${clock(s.hour)}, and ${running(s)}.`],
};

// ---------------------------------------------------------------------------------------
// The group
// ---------------------------------------------------------------------------------------

// Awards, as the organizer picked them (December 31 polls), by public id. The numbers come
// from the stats, so the last logs of the month still count. Only athletes who logged at
// least half of their days get one.
const AWARD_PICKS = {
  '4d7d33df-058a-45e7-a701-7344957549c1': ['The Triple Crown', (s, all) =>
    `the most miles, push-ups and sit-ups: ${fmt(s.totals.miles)}, ${fmt(s.totals.pushups)} `
    + `and ${fmt(s.totals.situps)}${leads(s, all) ? '' : ' (or close to it)'}`],
  'f6e03fa8-7d40-4601-9cbb-2866accf58bc': ['Road Warrior', (s, all) =>
    `${fmt(s.totals.miles)} miles, ${placeText(s, all, (x) => x.totals.miles)}`],
  'ff88cefc-cd57-4ec6-af4c-6a7900bfb906': ['Undefeated', (s) =>
    `${s.duels.length} duels, ${s.wins} won, ${s.duels.length - s.wins} lost`],
  '6dfa309f-ffcd-40e8-8fbe-8f1e4e0c4a52': ['The Gladiator', (s, all) =>
    `${s.duels.length} duels, ${placeText(s, all, (x) => x.duels.length, 'of anyone')}, `
    + `${s.wins} won`],
  '548bd089-53a1-421d-aa4b-d549c5b4a088': ['Sit-up Sultan', (s, all) =>
    `${fmt(s.totals.situps)} sit-ups, ${placeText(s, all, (x) => x.totals.situps)}`],
  '9ce45910-58e1-45e8-a766-90721cb48d14': ['Clockwork Early Bird', (s) =>
    `${s.completed.length} of ${s.possible} days, usually done by ${clock(s.hour)}`],
  '20fe4e78-c72b-43d7-9592-f481354ae33d': ['Push-up Pro', (s, all) =>
    `${fmt(s.totals.pushups)} push-ups in ${s.completed.length} days, `
    + `${placeText(s, all, (x) => x.totals.pushups)}`],
  '045af0bf-911b-42ef-9681-767fb26ca968': ['Night Owl Sniper', (s) =>
    `usually done at ${clock(s.hour)}; ${s.wins} duels won after dark`],
  'dc6ce662-e4c4-44bb-8149-bbead62556d6': ['Lunch-Break Legend', (s) =>
    `usually done by ${clock(s.hour)}`],
};

function fmt(value) {
  return Number(value).toLocaleString('en-US', { maximumFractionDigits: 1 });
}

// "the most", "second only to Gab", "the 4th most": where s stands on a metric.
function placeText(s, all, metric, most = '') {
  const ranked = [...all].sort((a, b) => metric(b) - metric(a));
  const place = ranked.findIndex((x) => x.id === s.id);
  if (place === 0) {
    return most ? `the most ${most}` : 'the most of anyone';
  }
  if (place === 1) {
    return `second only to ${ranked[0].first}`;
  }
  return `the ${ordinal(place + 1)} most`;
}

function leads(s, all) {
  return ['miles', 'pushups', 'situps'].every((a) => all.every((x) => x.totals[a] <= s.totals[a]));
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

function giveAwards(athletes, all) {
  return athletes.filter((s) => AWARD_PICKS[s.id]).sort((a, b) => a.rank - b.rank)
    .map((s) => ({ title: AWARD_PICKS[s.id][0], detail: AWARD_PICKS[s.id][1](s, all),
      name: s.name, rank: s.rank, id: s.id }));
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
    awards: giveAwards(active.filter((s) => s.completed.length >= s.possible / 2), active),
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
  giveTypes(everyone);
  return { byId: new Map(everyone.map((s) => [s.id, s])), everyone,
    group: groupStats(data, everyone) };
}
