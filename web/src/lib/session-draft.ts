// Unsaved staff drafts kept in sessionStorage so they survive reload and
// Back. Every prefix used with these is listed in STAFF_DRAFT_STORAGE_PREFIXES
// (services/api.ts), so signing out or an ended session clears them.

export function readSessionDraft<T>(key: string): T | null {
  try {
    const raw = window.sessionStorage.getItem(key);
    return raw ? JSON.parse(raw) as T : null;
  } catch { return null; }
}

export function writeSessionDraft<T>(key: string, value: T | null): void {
  try {
    if (value === null) window.sessionStorage.removeItem(key);
    else window.sessionStorage.setItem(key, JSON.stringify(value));
  } catch { /* Storage can be unavailable; the draft then lives only on this page. */ }
}
