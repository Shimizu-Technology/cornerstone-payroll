/**
 * A server-sent link that may become an href: https only (or http on
 * localhost in development), so a javascript: or data: value never does.
 * Returns the URL without a trailing slash, or null.
 */
export function safeExternalUrl(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  try {
    const url = new URL(value);
    const local = url.hostname === 'localhost' || url.hostname === '127.0.0.1';
    return url.protocol === 'https:' || (local && url.protocol === 'http:') ? url.toString().replace(/\/$/, '') : null;
  } catch {
    return null;
  }
}
