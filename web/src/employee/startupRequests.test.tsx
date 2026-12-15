// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

// Clear the Clerk key before the app loads, so these tests use the dev preview sign-in.
vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';

// What opening the app asks the API, in order. Each read is a round trip on a
// phone, so the count and the order are the startup cost; the terms gate must
// still come before any pay read.
const PAY_READS = /^GET \/employee\/(statements|job|workspaces|tax_forms)/;

function startupApi(context: Record<string, unknown>) {
  const requests: string[] = [];
  const fetchMock = vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const request = `${init?.method ?? 'GET'} ${path}`;
    requests.push(request);
    if (request === 'GET /employee/links') return Response.json({ links: [{ id: 42, company_name: 'Coral Kitchen', status: 'active' }] });
    if (request === 'GET /employee/context') return Response.json(context);
    if (request === 'GET /employee/statements') return Response.json({ statements: [], years: [], next_page: null });
    // Any other read answers empty: a 404 would make the client re-check the context to see if the link is gone.
    if (request.startsWith('GET /employee/')) return Response.json({});
    return new Response(null, { status: 404 });
  });
  vi.stubGlobal('fetch', fetchMock);
  return requests;
}

const terms = (accepted: boolean) => ({
  version: '2026-12-11.terms-v2.privacy-static', title: 'Employee App Terms',
  terms_url: '/legal/terms/2', privacy_url: '/privacy', accepted,
});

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

describe('opening the employee app', () => {
  it('asks for the employer, then the context once, then Home’s pay', async () => {
    const requests = startupApi({
      first_name: 'Tala', features: { stubs: true, w4_drafts: true }, terms: terms(true),
      w4_task: { state: 'open', due_on: '2026-12-04' },
    });
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Hi, Tala' })).toBeTruthy();
    await waitFor(() => expect(requests).toContain('GET /employee/statements'));

    expect(requests.indexOf('GET /employee/links')).toBe(0);
    expect(requests.indexOf('GET /employee/context')).toBeGreaterThan(requests.indexOf('GET /employee/links'));
    // Home's W-4 card uses the context the session just read instead of asking again.
    expect(requests.filter((request) => request === 'GET /employee/context')).toHaveLength(1);
    const firstPayRead = requests.findIndex((request) => PAY_READS.test(request));
    expect(firstPayRead).toBeGreaterThan(requests.indexOf('GET /employee/context'));
    expect(screen.getByRole('link', { name: 'Open Withholding' })).toBeTruthy();
  });

  it('still refreshes the W-4 task when Home opens again later in the visit', async () => {
    const requests = startupApi({
      first_name: 'Tala', features: { stubs: true, w4_drafts: true }, terms: terms(true),
      w4_task: { state: 'open', due_on: '2026-12-04' },
    });
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Hi, Tala' })).toBeTruthy();

    await userEvent.click(screen.getAllByRole('link', { name: 'Pay' })[0]);
    expect(await screen.findByRole('heading', { level: 1, name: 'Pay stubs' })).toBeTruthy();
    await userEvent.click(screen.getAllByRole('link', { name: 'Home' })[0]);
    expect(await screen.findByRole('heading', { level: 1, name: 'Hi, Tala' })).toBeTruthy();

    await waitFor(() => expect(requests.filter((request) => request === 'GET /employee/context')).toHaveLength(2));
  });

  it('reads no pay while new terms wait for an answer', async () => {
    const requests = startupApi({ first_name: 'Tala', features: { stubs: true, w4_drafts: true }, terms: terms(false) });
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Updated Terms and Privacy Notice' })).toBeTruthy();
    expect(requests).toEqual(['GET /employee/links', 'GET /employee/context']);
  });
});
