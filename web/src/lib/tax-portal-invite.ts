// A portal invitation's single-use token (#990). It arrives in the link's
// fragment (#token=...), which never reaches a server or its logs. The portal
// takes it out of the address bar the moment it opens and keeps it in this tab
// only until it's used, so signing in first (or the URL changing) doesn't lose it.

export const INVITE_TOKEN_KEY = 'tax-portal:invite-token';
const TOKEN = /^[A-Za-z0-9_-]{20,200}$/;

/** Moves a #token=... fragment into tab storage and out of the address bar. */
export function captureInviteToken(): void {
  const fragment = new URLSearchParams(window.location.hash.slice(1)).get('token');
  if (fragment === null) return;
  window.history.replaceState(window.history.state, '', window.location.pathname + window.location.search);
  try {
    if (TOKEN.test(fragment)) window.sessionStorage.setItem(INVITE_TOKEN_KEY, fragment);
    else window.sessionStorage.removeItem(INVITE_TOKEN_KEY);
  } catch { /* Storage can be unavailable; the invite page then asks for the link again. */ }
}

export function storedInviteToken(): string | null {
  try {
    const stored = window.sessionStorage.getItem(INVITE_TOKEN_KEY);
    return stored && TOKEN.test(stored) ? stored : null;
  } catch {
    return null;
  }
}

export function forgetInviteToken(): void {
  try { window.sessionStorage.removeItem(INVITE_TOKEN_KEY); } catch { /* Nothing to forget. */ }
}
