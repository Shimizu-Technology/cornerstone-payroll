import { redirectTarget } from './routing';

// Sign-up helpers kept out of signup.tsx so it exports only components.

// An invite link (/activate#token=…, /claim#token=…, /reactivate#token=…,
// EmployeeLinks::AppUrl) carries its token after "#", so it never reaches a
// server log or a Referer header. It's read once and taken out of the
// address bar. Claim and reactivate need a sign-in first, which can leave the
// page (Google sign-in is a full-page redirect), so the token is also kept in
// sessionStorage: this tab only, gone when the tab closes, and cleared once
// it's used, on Back to Welcome and on sign-out unless switching accounts. Nothing else from sign-up,
// and never pay data, is stored.
const STORAGE_KEY = 'employee-invite-token';

let inviteToken: string | null = null;

const TOKEN = /^[A-Za-z0-9_-]{16,256}$/;

function storage(): Storage | null {
  try {
    return window.sessionStorage;
  } catch {
    return null;
  }
}

// Where the app opens once sign-up finishes, when the invite asked for a form
// (#token=…&next=w4, EmployeeLinks::AppUrl). Only known pages: never a path
// from the link itself. Kept in this tab with the token, and cleared once the
// page opens (arrivedAt).
const AFTER_SIGN_UP_KEY = 'employee-after-sign-up';
const AFTER_SIGN_UP_PAGES: Record<string, string> = { w4: '/taxes/withholding/form' };

/** The page to open after sign-up (the W-4 for a W-4 invite), else Home. Doesn't clear it. */
export function afterSignUpPath(): string {
  try {
    const page = storage()?.getItem(AFTER_SIGN_UP_KEY);
    return (page && AFTER_SIGN_UP_PAGES[page]) || '/';
  } catch {
    return '/';
  }
}

/** Reads #token from the address, keeps it for this tab, and takes it out of the address bar. */
export function takeInviteToken(location: { hash: string }): void {
  const params = new URLSearchParams(location.hash.replace(/^#/, ''));
  const token = params.get('token');
  if (token === null) return;
  const next = params.get('next');
  try {
    if (next && Object.hasOwn(AFTER_SIGN_UP_PAGES, next)) storage()?.setItem(AFTER_SIGN_UP_KEY, next);
    else storage()?.removeItem(AFTER_SIGN_UP_KEY);
  } catch {
    // Storage blocked: sign-up still finishes on Home.
  }
  if (TOKEN.test(token)) {
    inviteToken = token;
    try {
      storage()?.setItem(STORAGE_KEY, token);
    } catch {
      // Storage full or blocked: the token still lasts until the page reloads.
    }
  }
  window.history.replaceState(window.history.state, '', `${window.location.pathname}${window.location.search}`);
}

/** Strips any initial #token= fragment before analytics (posthog-js) initializes. */
export function captureInitialInviteToken(): void {
  if (typeof window === 'undefined') return;
  takeInviteToken(window.location);
}

export function currentInviteToken(): string | null {
  if (inviteToken) return inviteToken;
  let stored: string | null = null;
  try {
    stored = storage()?.getItem(STORAGE_KEY) ?? null;
  } catch {
    stored = null;
  }
  if (stored && TOKEN.test(stored)) inviteToken = stored;
  return inviteToken;
}

/**
 * Leaves sign-up behind (Back to Welcome, Cancel setup, sign-out): the token
 * and the page it was going to open. A finished activation or claim uses
 * forgetInviteToken alone, so its final redirect still opens that page.
 */
export function abandonSignUp(): void {
  forgetInviteToken();
  try {
    storage()?.removeItem(AFTER_SIGN_UP_KEY);
  } catch {
    // Nothing stored.
  }
}

export function forgetInviteToken(): void {
  inviteToken = null;
  try {
    storage()?.removeItem(STORAGE_KEY);
  } catch {
    // Nothing stored.
  }
  forgetSignInReturn();
}

// Where sign-in returns to (/claim, /reactivate or a deep link). Kept in this
// tab's sessionStorage too, because Clerk's new-device step (#/client-trust)
// drops the router state and a phone may reload the tab while the person
// copies the emailed code. Always re-checked through redirectTarget.
const RETURN_KEY = 'employee-sign-in-return';

/** The return path from router state, else the one this tab kept; Home when neither is usable. */
export function signInReturn(state: unknown): string {
  const fromState = redirectTarget(state);
  if (fromState !== '/') {
    try {
      storage()?.setItem(RETURN_KEY, fromState);
    } catch {
      // Storage blocked: the router state still covers this page.
    }
    return fromState;
  }
  let stored: string | null = null;
  try {
    stored = storage()?.getItem(RETURN_KEY) ?? null;
  } catch {
    stored = null;
  }
  return redirectTarget({ from: stored });
}

export function forgetSignInReturn(): void {
  try {
    storage()?.removeItem(RETURN_KEY);
  } catch {
    // Nothing stored.
  }
}

/** Clears the kept return path once the signed-in app has reached it. */
export function arrivedAt(path: string): void {
  try {
    const after = storage()?.getItem(AFTER_SIGN_UP_KEY);
    if (after && AFTER_SIGN_UP_PAGES[after] === path) storage()?.removeItem(AFTER_SIGN_UP_KEY);
    // Normalised like AppRoutes' path: no query or hash, no trailing slash, "/" kept.
    const saved = storage()?.getItem(RETURN_KEY)?.split(/[?#]/)[0].replace(/\/+$/, '') || '/';
    if (storage()?.getItem(RETURN_KEY) && saved === path) storage()?.removeItem(RETURN_KEY);
  } catch {
    // Nothing stored.
  }
}

/** Codes are 10 unambiguous letters; people type them with spaces, dashes and any case. */
export function normalizeCode(value: string): string {
  return value.toUpperCase().replace(/[^A-Z0-9]/g, '');
}

/** "1990-04-07", or null when it isn't a real date someone could be born on. */
export function birthDate(draft: { month: string; day: string; year: string }, now = new Date()): string | null {
  const [month, day, year] = [Number(draft.month), Number(draft.day), Number(draft.year)];
  if (!Number.isInteger(month) || !Number.isInteger(day) || !Number.isInteger(year)) return null;
  if (year < 1900 || year > now.getFullYear() - 10) return null;
  const date = new Date(year, month - 1, day);
  if (date.getFullYear() !== year || date.getMonth() !== month - 1 || date.getDate() !== day) return null;
  return `${year}-${String(month).padStart(2, '0')}-${String(day).padStart(2, '0')}`;
}

/** The 429 message, using the Retry-After the API sent (a code's lockout window can be 15 minutes). */
export function rateLimitedText(retryAfterSeconds: number | null | undefined): string {
  if (!retryAfterSeconds || retryAfterSeconds <= 60) return 'Too many tries. Wait a minute, then try again.';
  return `Too many tries. Wait about ${Math.ceil(retryAfterSeconds / 60)} minutes, then try again.`;
}

/**
 * A typed mobile number as E.164, or null: 10 digits (or 11 starting with 1)
 * are +1; anything else needs its + and country code. Which places are
 * allowed is the API's call (phone_number_unsupported).
 */
export function signInPhone(raw: string): string | null {
  const trimmed = raw.trim();
  const digits = trimmed.replace(/[\s().+-]/g, '');
  if (!/^\d+$/.test(digits)) return null;
  if (trimmed.startsWith('+')) return /^[1-9]\d{6,14}$/.test(digits) ? `+${digits}` : null;
  const national = digits.length === 11 && digits.startsWith('1') ? digits.slice(1) : digits;
  return /^[2-9]\d{2}[2-9]\d{6}$/.test(national) ? `+1${national}` : null;
}
