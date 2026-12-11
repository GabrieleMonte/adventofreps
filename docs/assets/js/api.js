// Every call the pages make to the database, plus photo upload.

import { CONFIG } from './config.js';

const IS_LOCAL = ['localhost', '127.0.0.1'].includes(location.hostname);

// For local testing only: point the pages at a bare PostgREST server.
const LOCAL_REST = IS_LOCAL ? localStorage.getItem('aor_rest_base') : null;

const REST_BASE = LOCAL_REST || (CONFIG.supabaseUrl ? `${CONFIG.supabaseUrl}/rest/v1` : '');
const STORAGE_BASE = CONFIG.supabaseUrl ? `${CONFIG.supabaseUrl}/storage/v1` : '';

const MESSAGES = {
  bad_email: 'That email does not look right.',
  bad_name: 'Use a name of 1 to 30 characters.',
  email_taken: 'This email is already signed up. Use the link in your welcome email.',
  signup_closed: 'Sign-up is closed.',
  signup_full: 'Sign-up is full.',
  bad_pin: 'The code must be exactly 6 digits.',
  bad_login: 'Email or code not recognised.',
  locked: 'Too many wrong codes. Wait 15 minutes, or use the link in your email.',
  no_activity: 'Switch on at least one activity.',
  bad_miles: 'Run/walk must be 1 to 10 miles.',
  bad_pushups: 'Push-ups must be 20 to 500.',
  bad_situps: 'Sit-ups must be 50 to 500.',
  unknown_token: 'This link is not valid. Use the link in your email.',
  not_started: 'The challenge starts on Monday, December 7.',
  challenge_over: 'The challenge is over.',
  bad_activity: 'That activity is not recognised.',
  bad_amount: 'That amount does not work. Use whole reps or miles to one decimal, '
    + 'up to 30 miles and 2,000 reps a day.',
  bad_tz: 'Pick one of the five time zones.',
  bad_photo: 'That photo could not be attached.',
  not_logged: 'Log today first, then add a note.',
  bad_note: 'Keep it to one line of 140 characters or fewer.',
  photo_failed: 'The photo did not upload.',
  not_configured: 'The site is not connected to its database yet.',
  network: 'No connection. Check your signal and try again.',
  server: 'Something went wrong. Try again in a moment.',
};

export class ApiError extends Error {
  constructor(code) {
    super(MESSAGES[code] || MESSAGES.server);
    this.code = code;
  }
}

// Supabase's publishable keys (sb_publishable_...) go in the apikey header only. The older
// anon keys are JWTs (eyJ...) and are also sent as a bearer token.
function authHeaders() {
  const key = CONFIG.supabaseKey;
  if (!key) {
    return {};
  }
  return key.startsWith('eyJ') ? { apikey: key, Authorization: `Bearer ${key}` } : { apikey: key };
}

async function rpc(name, params = {}) {
  if (!REST_BASE) {
    throw new ApiError('not_configured');
  }

  let response;
  try {
    response = await fetch(`${REST_BASE}/rpc/${name}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(params),
    });
  } catch (error) {
    throw new ApiError('network');
  }

  const data = await response.json().catch(() => null);
  if (!response.ok) {
    const code = data && typeof data.message === 'string' ? data.message : 'server';
    throw new ApiError(code in MESSAGES ? code : 'server');
  }
  return data;
}

export const api = {
  // `tz` is one of the five IANA names in ui.js.
  signUp: ({ email, name, miles, pushups, situps, pin, tz }) => rpc('sign_up', {
    p_email: email, p_name: name, p_miles: miles, p_pushups: pushups, p_situps: situps,
    p_pin: pin, p_tz: tz,
  }),
  setPin: (token, pin) => rpc('set_pin', { p_token: token, p_pin: pin }),
  // Email + 6-digit code. Resolves with { token, ...state }; throws bad_login or locked.
  logIn: async (email, pin) => {
    const result = await rpc('log_in', { p_email: email, p_pin: pin });
    if (!result.ok) {
      throw new ApiError(result.error in MESSAGES ? result.error : 'bad_login');
    }
    return result;
  },
  getMe: (token) => rpc('get_me', { p_token: token }),
  checkIn: (token, photoPath = null) => rpc('check_in', {
    p_token: token, p_photo_path: photoPath,
  }),
  changeCommitment: (token, { miles, pushups, situps }) => rpc('change_commitment', {
    p_token: token, p_miles: miles, p_pushups: pushups, p_situps: situps,
  }),
  // Adds `amount` (negative to correct a mistake) to today's total of 'miles', 'pushups' or
  // 'situps'. Resolves with the state plus `completed_now`.
  logProgress: (token, activity, amount) => rpc('log_progress', {
    p_token: token, p_activity: activity, p_amount: amount,
  }),
  // Switches zone from the athlete's next day. Their current zone cancels a pending switch.
  setTimezone: (token, tz) => rpc('set_timezone', { p_token: token, p_tz: tz }),
  // Today's public note, once today is logged. An empty note clears it.
  setNote: (token, note) => rpc('set_note', { p_token: token, p_note: note }),
  leaderboard: () => rpc('leaderboard'),
};

function uuid() {
  if (crypto.randomUUID) {
    return crypto.randomUUID();
  }
  const b = crypto.getRandomValues(new Uint8Array(16));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  const h = [...b].map((x) => x.toString(16).padStart(2, '0')).join('');
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

// Uploads a JPEG blob for the given day ('YYYY-MM-DD') and returns its storage path.
export async function uploadPhoto(blob, day) {
  if (!STORAGE_BASE) {
    throw new ApiError('photo_failed');
  }

  const path = `${day}/${uuid()}.jpg`;
  let response;
  try {
    response = await fetch(`${STORAGE_BASE}/object/photos/${path}`, {
      method: 'POST',
      headers: { 'Content-Type': 'image/jpeg', ...authHeaders() },
      body: blob,
    });
  } catch (error) {
    throw new ApiError('photo_failed');
  }

  if (!response.ok) {
    throw new ApiError('photo_failed');
  }
  return path;
}

export function photoUrl(path) {
  return `${STORAGE_BASE}/object/public/photos/${path}`;
}

// The personal token: from the link (?t=...) first, then from this device's memory.
const TOKEN_KEY = 'aor_token';
const NAME_KEY = 'aor_name';

// The token this device remembers from an earlier visit, if any.
export function storedToken() {
  try {
    return localStorage.getItem(TOKEN_KEY);
  } catch (error) {
    return null;
  }
}

// A well-formed token in the link wins. A damaged link falls back to the remembered token.
export function readToken() {
  const fromLink = new URLSearchParams(location.search).get('t');
  if (fromLink !== null && /^[0-9a-f]{64}$/.test(fromLink)) {
    return fromLink;
  }
  return storedToken();
}

export function rememberToken(token) {
  try {
    localStorage.setItem(TOKEN_KEY, token);
  } catch (error) {
    // Private browsing: the link in the email still works.
  }
}

export function forgetToken() {
  try {
    localStorage.removeItem(TOKEN_KEY);
    localStorage.removeItem(NAME_KEY);
  } catch (error) {
    // Nothing to forget.
  }
}

// The athlete's display name, kept next to the token so that the leaderboard can mark
// "your line" without asking the database who is looking.
export function storedName() {
  try {
    return localStorage.getItem(NAME_KEY);
  } catch (error) {
    return null;
  }
}

export function rememberName(name) {
  try {
    if (typeof name === 'string' && name) {
      localStorage.setItem(NAME_KEY, name);
    }
  } catch (error) {
    // Private browsing: the leaderboard just shows no line as "yours".
  }
}

export function checkinLink(token) {
  return new URL(`checkin.html?t=${token}`, location.href).href;
}
