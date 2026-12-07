// An emailed pay stub link (/pay-stub#link=…, #880) carries its token after
// "#", so it never reaches a server log or a Referer header. It's read once,
// before analytics starts, and taken out of the address bar. It's kept in this
// tab's sessionStorage only, so a reload still works, and never with pay data.
const STORAGE_KEY = 'employee-statement-link';
const TOKEN = /^[A-Za-z0-9_-]{43}$/;
export const STATEMENT_LINK_PATH = '/pay-stub';

let linkToken: string | null = null;

function storage(): Storage | null {
  try {
    return window.sessionStorage;
  } catch {
    return null;
  }
}

export function takeStatementLinkToken(location: { hash: string }): void {
  const token = new URLSearchParams(location.hash.replace(/^#/, '')).get('link');
  if (token === null) return;
  if (TOKEN.test(token)) {
    linkToken = token;
    try {
      storage()?.setItem(STORAGE_KEY, token);
    } catch {
      // Storage full or blocked: the token still lasts until the page reloads.
    }
  } else {
    forgetStatementLinkToken();
  }
  window.history.replaceState(window.history.state, '', `${window.location.pathname}${window.location.search}`);
}

/** Strips an initial #link= fragment before analytics (posthog-js) initializes. */
export function captureInitialStatementLinkToken(): void {
  if (typeof window === 'undefined') return;
  takeStatementLinkToken(window.location);
}

export function currentStatementLinkToken(): string | null {
  if (linkToken) return linkToken;
  let stored: string | null = null;
  try {
    stored = storage()?.getItem(STORAGE_KEY) ?? null;
  } catch {
    stored = null;
  }
  if (stored && TOKEN.test(stored)) linkToken = stored;
  return linkToken;
}

export function forgetStatementLinkToken(): void {
  linkToken = null;
  try {
    storage()?.removeItem(STORAGE_KEY);
  } catch {
    // Nothing stored.
  }
}

// What the link page reads from POST /public/statement_links/lookup.
export type LinkState = 'active' | 'expired' | 'used_up' | 'revoked' | 'failed' | 'pending' | 'inactive';
export const TERMINAL_STATES: ReadonlySet<LinkState> = new Set<LinkState>(['expired', 'used_up', 'revoked', 'failed', 'inactive']);

export interface LinkSummary {
  state: LinkState;
  message: string | null;
  usesLeft: number;
  // Only present on active links — omitted entirely by the server otherwise.
  employer?: string;
  firstName?: string | null;
  payDate?: string;
  periodStart?: string | null;
  periodEnd?: string | null;
  expiresAt?: string;
}

function summaryRecord(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

export function parseLinkSummary(data: unknown): LinkSummary | null {
  const body = summaryRecord(data);
  const state = body?.state;
  const states: readonly string[] = ['active', 'expired', 'used_up', 'revoked', 'failed', 'pending', 'inactive'];
  if (!body || typeof state !== 'string' || !states.includes(state)) return null;
  const summary: LinkSummary = {
    state: state as LinkState,
    message: typeof body.message === 'string' ? body.message : null,
    usesLeft: typeof body.uses_left === 'number' ? body.uses_left : 0,
  };
  if (state === 'active') {
    if (typeof body.employer !== 'string' || typeof body.pay_date !== 'string' || typeof body.expires_at !== 'string') return null;
    summary.employer = body.employer;
    summary.firstName = typeof body.first_name === 'string' ? body.first_name : null;
    summary.payDate = body.pay_date;
    summary.periodStart = typeof body.period_start === 'string' ? body.period_start : null;
    summary.periodEnd = typeof body.period_end === 'string' ? body.period_end : null;
    summary.expiresAt = body.expires_at;
  }
  return summary;
}
