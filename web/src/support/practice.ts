// "Practice as": this tab runs as one person at a demo company. The server
// hands over a practice pass in the URL fragment, and the tab sends that pass
// and nothing else. Clerk isn't loaded here, so a super admin's own sign-in is
// never in the tab to fall back to. See docs/runbooks/PRACTICE_AS.md.

const PASS_KEY = 'payroll-practice-pass';
const STAFF_SITE_KEY = 'payroll-practice-staff-site';
const PASS_PATTERN = /^practice_[A-Za-z0-9_-]{43}$/;

/** Fired on window when a request says the session may be over. detail.certain: it is. */
export const PRACTICE_OVER_EVENT = 'payroll:practice-over';
/** Fired on window to stop practicing, for example from Sign out. */
export const PRACTICE_STOP_EVENT = 'payroll:practice-stop';

/** Forgets the pass and everything the practice person left in this tab. */
export function clearTab(): void {
  try { window.sessionStorage.clear(); } catch { /* Storage can be unavailable. */ }
}

function openPass(): string | null {
  if (typeof window === 'undefined') return null;
  const hash = new URLSearchParams(window.location.hash.slice(1));
  const handoff = hash.get('practice');
  if (handoff !== null) {
    window.history.replaceState(window.history.state, '', window.location.pathname + window.location.search);
    // A new tab starts with a copy of the opener's tab storage. Nothing of theirs stays.
    clearTab();
    // A bad handoff still can't open anything else, here or after a reload: the server refuses it.
    const pass = PASS_PATTERN.test(handoff) ? handoff : 'invalid';
    try { window.sessionStorage.setItem(PASS_KEY, pass); } catch { /* This page can still use the pass. */ }
    return pass;
  }
  try {
    if (hash.has('support-view')) {
      window.sessionStorage.removeItem(PASS_KEY);
      return null;
    }
    return window.sessionStorage.getItem(PASS_KEY);
  } catch {
    return null;
  }
}

/** This tab's practice pass, or null in every ordinary tab. Fixed for the life of the page. */
export const practicePass = openPass();

export const PRACTICE_SIGN_IN_NOTE = 'You’re practicing, so sign-in settings are closed. Password, email, phone and two-step sign-in can’t be changed here.';

export interface PracticeDetails {
  name: string;
  company_id: number;
  company_name: string;
  expires_at: string;
  /** The staff site's origin, sent for employee-app sessions so Stop can return there. */
  staff_url: string | null;
}

/** Where practicing starts and where Stop returns. */
export const PRACTICE_HOME = '/settings/demo-access';

export function rememberStaffSite(url: string | null): void {
  if (!url) return;
  try { window.sessionStorage.setItem(STAFF_SITE_KEY, url); } catch { /* Stop still has it from this page. */ }
}

/** The staff site's Demo access page, from the session or an earlier load of this tab. Null when neither names one. */
export function practiceReturnUrl(staffUrl: string | null): string | null {
  let origin = staffUrl;
  try { origin ??= window.sessionStorage.getItem(STAFF_SITE_KEY); } catch { /* Use what the session said. */ }
  if (!origin) return null;
  try {
    const url = new URL(PRACTICE_HOME, origin);
    return url.protocol === 'https:' || url.protocol === 'http:' ? url.toString() : null;
  } catch {
    return null;
  }
}

/** Forgets the session, then goes back. */
export function leavePractice(destination: string): void {
  clearTab();
  window.location.replace(destination);
}

export function practiceOver(certain: boolean): void {
  if (practicePass) window.dispatchEvent(new CustomEvent(PRACTICE_OVER_EVENT, { detail: { certain } }));
}

/**
 * A pass answered with 401 may be over, or may have asked for a page outside
 * this person's own. usePractice asks the server which.
 */
export function watchPracticeResponse(response: Response): void {
  if (response.status === 401) practiceOver(false);
}
