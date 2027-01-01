// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

// Clear the Clerk key before the app loads, so these tests use the dev preview sign-in.
vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { parseContext } from './contracts';

const PROMPT = 'Your employer asked you to complete a new W-4';

const terms = {
  version: '2026-12-11.terms-v2.privacy-static', title: 'Employee App Terms',
  terms_url: '/legal/terms/2', privacy_url: '/privacy', accepted: true,
};

// Each read of the context answers with the next one in the list (the last repeats).
function contextApi(...contexts: Record<string, unknown>[]) {
  let reads = 0;
  vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const request = `${init?.method ?? 'GET'} ${path}`;
    if (request === 'GET /employee/links') return Response.json({ links: [{ id: 42, company_name: 'Coral Kitchen', status: 'active' }] });
    if (request === 'GET /employee/context') {
      const context = contexts[Math.min(reads, contexts.length - 1)];
      reads += 1;
      return Response.json({ first_name: 'Tala', features: { stubs: true, w4_drafts: true }, terms, ...context });
    }
    if (request === 'GET /employee/statements') return Response.json({ statements: [], years: [], next_page: null });
    if (request.startsWith('GET /employee/')) return Response.json({});
    return new Response(null, { status: 404 });
  }));
}

beforeEach(() => {
  window.history.pushState({}, '', '/');
  sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
});

afterAll(() => {
  vi.unstubAllEnvs();
});

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  localStorage.clear();
  vi.unstubAllGlobals();
});

describe('the W-4 request prompt on Home', () => {
  it('leads to the form while the request is open, and goes away once it is answered', async () => {
    contextApi({ w4_request: { state: 'open', wording: 'optional_update', requested_on: '2026-12-20' } }, {});
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { name: PROMPT })).toBeTruthy();
    expect(screen.getByText("If you don't, your current withholding stays the same.")).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open your W-4' }).getAttribute('href')).toBe('/taxes/withholding/form');

    // Home reads the context again when it opens later; the answered request is gone.
    await userEvent.click(screen.getAllByRole('link', { name: 'Pay' })[0]);
    expect(await screen.findByRole('heading', { level: 1, name: 'Pay stubs' })).toBeTruthy();
    await userEvent.click(screen.getAllByRole('link', { name: 'Home' })[0]);
    expect(await screen.findByRole('heading', { level: 1, name: 'Hi, Tala' })).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('heading', { name: PROMPT })).toBeNull());
  });

  it('names the payroll firm reviewing a signed W-4', async () => {
    contextApi({ payroll_firm_name: 'Tasa Bookkeeping', w4_request: { state: 'submitted', wording: 'please_complete', requested_on: '2026-12-20' } });
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { name: PROMPT })).toBeTruthy();
    expect(screen.getByText('Submitted. Tasa Bookkeeping is reviewing your form.')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Open your W-4' })).toBeNull();
  });

  it("keeps a new hire's W-4 task instead of a second card", async () => {
    contextApi({
      w4_task: { state: 'open', due_on: '2026-12-04' },
      w4_request: { state: 'open', wording: 'please_complete', requested_on: '2026-12-20' },
    });
    render(<EmployeeApp />);

    expect(await screen.findByRole('link', { name: 'Open Withholding' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: PROMPT })).toBeNull();
  });

  it.each([
    ['2026-12-04', 'This was due Dec 4, 2026. Complete it as soon as you can.'],
    ['2027-01-02', 'Please complete it by Jan 2, 2027.'],
    [null, 'Your employer asked you to fill out this form.'],
  ])('describes the due date for an open W-4 task (%s)', async (dueOn, message) => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2027-01-01T00:00:00+10:00'));
    try {
      contextApi({ w4_task: { state: 'open', due_on: dueOn } });
      render(<EmployeeApp />);

      expect(await screen.findByText(message)).toBeTruthy();
      expect(screen.queryByText(/before your first payday/i)).toBeNull();
    } finally {
      vi.useRealTimers();
    }
  });
});

describe('parseContext w4_request', () => {
  it('reads an open request and drops anything it does not know', () => {
    expect(parseContext({ w4_request: { state: 'open', wording: 'exempt_renewal' } }).w4Request)
      .toEqual({ state: 'open', wording: 'exempt_renewal' });
    expect(parseContext({ w4_request: { state: 'open', wording: 'something_new' } }).w4Request)
      .toEqual({ state: 'open', wording: 'optional_update' });
    expect(parseContext({ w4_request: { state: 'closed' } }).w4Request).toBeUndefined();
    expect(parseContext({}).w4Request).toBeUndefined();
  });
});
