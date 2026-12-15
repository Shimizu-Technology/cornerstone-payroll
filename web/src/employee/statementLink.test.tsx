// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { StatementLinkScreen } from './statementLink';
import { currentStatementLinkToken, forgetStatementLinkToken, parseLinkSummary, takeStatementLinkToken } from './statementLinkToken';

const TOKEN = 'A'.repeat(40) + '_-9';
const ACTIVE = {
  state: 'active', message: null, employer: 'Harbor Finch Kitchen', first_name: 'Kai', pay_date: '2026-11-27',
  period_start: '2026-11-14', period_end: '2026-11-21', expires_at: '2026-12-10T23:00:00Z', uses_left: 3,
};
const USED_UP = { state: 'used_up', uses_left: 0, message: 'This link has been used the most times it can. Ask your employer to send a new one.' };

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
}

describe('emailed pay stub link (#880)', () => {
  beforeEach(() => {
    forgetStatementLinkToken();
    window.history.replaceState(null, '', '/pay-stub');
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
    forgetStatementLinkToken();
  });

  it('takes the token out of the address bar and keeps it for this tab only', () => {
    window.history.replaceState(null, '', `/pay-stub#link=${TOKEN}`);
    takeStatementLinkToken(window.location);
    expect(window.location.hash).toBe('');
    expect(currentStatementLinkToken()).toBe(TOKEN);
    expect(window.sessionStorage.getItem('employee-statement-link')).toBe(TOKEN);

    forgetStatementLinkToken();
    window.history.replaceState(null, '', '/pay-stub#link=short');
    takeStatementLinkToken(window.location);
    expect(window.location.hash).toBe('');
    expect(currentStatementLinkToken()).toBeNull();
  });

  it('shows the employer, first name and downloads left, posting the token in the body only', async () => {
    window.history.replaceState(null, '', `/pay-stub#link=${TOKEN}`);
    takeStatementLinkToken(window.location);
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => json(ACTIVE));
    render(<StatementLinkScreen />);
    expect(await screen.findByText(/Hi Kai\. Here.s your pay stub from Harbor Finch Kitchen for November 27, 2026\./)).toBeTruthy();
    expect(screen.getByText(/3 downloads left/)).toBeTruthy();
    const [url, init] = fetchMock.mock.calls[0];
    expect(String(url)).toMatch(/\/public\/statement_links\/lookup$/);
    expect(String(url)).not.toContain(TOKEN);
    expect(init).toMatchObject({ method: 'POST', credentials: 'omit', body: JSON.stringify({ token: TOKEN }) });
    expect(screen.getByRole('button', { name: /Download pay stub/ })).toBeTruthy();
  });

  it('treats a link that is still finishing as retryable, not as unusable', async () => {
    window.history.replaceState(null, '', `/pay-stub#link=${TOKEN}`);
    takeStatementLinkToken(window.location);
    const fetchMock = vi.spyOn(globalThis, 'fetch')
      .mockImplementationOnce(async () => json({ state: 'pending', uses_left: 0, message: "This link isn't active. Ask your employer to send a new one." }))
      .mockImplementation(async () => json(ACTIVE));
    render(<StatementLinkScreen />);
    expect(await screen.findByText('Your link is still finishing. Try again in a moment.')).toBeTruthy();
    expect(screen.queryByText(/Ask your employer to send a new one/)).toBeNull();
    // Not terminal: the token is kept so the retry can look it up again.
    expect(currentStatementLinkToken()).toBe(TOKEN);

    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText(/Hi Kai\./)).toBeTruthy();
    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(screen.getByRole('button', { name: /Download pay stub/ })).toBeTruthy();
  });

  it('explains a used-up link without leaking employer/pay-date metadata, and forgets the token', async () => {
    window.history.replaceState(null, '', `/pay-stub#link=${TOKEN}`);
    takeStatementLinkToken(window.location);
    expect(currentStatementLinkToken()).toBe(TOKEN);
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => json(USED_UP));
    render(<StatementLinkScreen />);
    expect(await screen.findByText(/used the most times it can/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Download pay stub/ })).toBeNull();
    // No greeting, employer or pay-date shown for non-active state.
    expect(screen.queryByText(/Hi Kai/)).toBeNull();
    expect(screen.queryByText(/Harbor Finch Kitchen/)).toBeNull();
    // Token cleared from storage on terminal state.
    expect(currentStatementLinkToken()).toBeNull();
    cleanup();

    forgetStatementLinkToken();
    render(<StatementLinkScreen />);
    expect(screen.getByText(/This link isn.t valid/)).toBeTruthy();
  });

  it('forgets the token on a 404 response', async () => {
    window.history.replaceState(null, '', `/pay-stub#link=${TOKEN}`);
    takeStatementLinkToken(window.location);
    expect(currentStatementLinkToken()).toBe(TOKEN);
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => json({ code: 'link_not_found' }, 404));
    render(<StatementLinkScreen />);
    expect(await screen.findByText(/This link isn.t valid/)).toBeTruthy();
    expect(currentStatementLinkToken()).toBeNull();
  });

  it('forgets the token on a malformed hash fragment', () => {
    window.history.replaceState(null, '', `/pay-stub#link=short`);
    // Store a good token first so we can verify it is cleared.
    takeStatementLinkToken({ hash: `#link=${TOKEN}` });
    expect(currentStatementLinkToken()).toBe(TOKEN);
    takeStatementLinkToken({ hash: '#link=bad-token' });
    expect(currentStatementLinkToken()).toBeNull();
  });

  it('shows a refused download without moving the button', async () => {
    window.history.replaceState(null, '', `/pay-stub#link=${TOKEN}`);
    takeStatementLinkToken(window.location);
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => (
      String(input).endsWith('/download') ? json({ code: 'link_used_up', error: 'Ask your employer to send a new one.' }, 410) : json(ACTIVE)
    ));
    render(<StatementLinkScreen />);
    const button = await screen.findByRole('button', { name: /Download pay stub/ });
    fireEvent.click(button);
    await waitFor(() => expect(screen.getByRole('alert').textContent).toBe('Ask your employer to send a new one.'));
    expect(screen.getByRole('button', { name: /Download pay stub/ })).toBe(button);
  });

  it('parses only the expected shape', () => {
    expect(parseLinkSummary(ACTIVE)).toMatchObject({ state: 'active', firstName: 'Kai', usesLeft: 3, employer: 'Harbor Finch Kitchen' });
    expect(parseLinkSummary({ ...ACTIVE, state: 'other' })).toBeNull();
    // Active without required active-only fields fails.
    expect(parseLinkSummary({ state: 'active' })).toBeNull();
    // Non-active succeeds without employer/pay_date/expires_at.
    const usedUp = parseLinkSummary(USED_UP);
    expect(usedUp).not.toBeNull();
    expect(usedUp?.state).toBe('used_up');
    expect(usedUp?.usesLeft).toBe(0);
    expect(usedUp).not.toHaveProperty('employer');
    expect(usedUp).not.toHaveProperty('payDate');
    expect(usedUp).not.toHaveProperty('expiresAt');
  });
});
