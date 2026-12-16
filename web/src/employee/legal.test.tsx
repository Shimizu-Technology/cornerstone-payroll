// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

// Clear the Clerk key before the app loads, so these tests use the dev preview sign-in.
vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';

type Route = (init: RequestInit | undefined) => Response;

function respond(routes: Record<string, Route>): ReturnType<typeof vi.fn<typeof fetch>> {
  return vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const handler = routes[`${init?.method ?? 'GET'} ${path}`];
    return handler ? handler(init) : new Response(null, { status: 404 });
  });
}

const signedIn = (): void => sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
const terms = (accepted: boolean) => ({
  version: '2026-12-11.terms-v2.privacy-static', title: 'Employee App Terms',
  terms_url: '/legal/terms/2', privacy_url: '/privacy', accepted,
});

beforeEach(() => {
  window.history.pushState({}, '', '/');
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

describe('new terms at sign-in', () => {
  it('asks before the app opens, records the answer, then opens the app', async () => {
    signedIn();
    let accepted = false;
    const fetchMock = respond({
      'GET /employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' }]),
      'GET /employee/context': () => Response.json({ first_name: 'Maya', features: { stubs: true }, terms: terms(accepted) }),
      'POST /employee/terms_acceptance': () => {
        accepted = true;
        return Response.json({ terms: terms(true) });
      },
      'GET /employee/statements': () => Response.json({ statements: [], years: [], next_page: null }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Please review and accept again' })).toBeTruthy();
    expect(screen.getByText(/An updated version of the Employee App Terms or Privacy Notice is now in effect, so we’re asking you to review and accept again\./)).toBeTruthy();
    expect(screen.getByText(/Nothing is wrong with your account\./)).toBeTruthy();
    expect(screen.getByText('Harbor Finch Kitchen')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Employee App Terms' }).getAttribute('href')).toBe('/legal/terms/2');
    expect(screen.getByRole('link', { name: 'Privacy Notice' }).getAttribute('href')).toBe('/privacy');
    expect(screen.queryByRole('navigation', { name: /main|tabs/i })).toBeNull();

    // Nothing is sent until the box is ticked.
    await userEvent.click(screen.getByRole('button', { name: 'Agree and continue' }));
    expect(screen.getByText('To keep using the app, agree to the Terms and Privacy Notice.')).toBeTruthy();
    expect(fetchMock.mock.calls.some(([, init]) => init?.method === 'POST')).toBe(false);

    await userEvent.click(screen.getByRole('checkbox'));
    await userEvent.click(screen.getByRole('button', { name: 'Agree and continue' }));
    await waitFor(() => expect(screen.queryByRole('heading', { name: 'Please review and accept again' })).toBeNull());
    const post = fetchMock.mock.calls.find(([, init]) => init?.method === 'POST');
    expect(JSON.parse(String(post?.[1]?.body))).toEqual({ terms_version: '2026-12-11.terms-v2.privacy-static' });
  });

  it('shows a privacy-only heading and copy when only the Privacy Notice changed and records re-acceptance', async () => {
    signedIn();
    let accepted = false;
    const updatedPrivacy = () => ({
      version: '2026-12-15',
      title: 'Employee App Terms',
      terms_url: '/legal/employee-terms-2026-12-11.html',
      privacy_url: '/legal/employee-privacy-2026-12-15.html',
      changed_documents: ['privacy'],
      accepted,
    });
    const fetchMock = respond({
      'GET /employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' }]),
      'GET /employee/context': () => Response.json({ first_name: 'Maya', features: { stubs: true }, terms: updatedPrivacy() }),
      'POST /employee/terms_acceptance': () => {
        accepted = true;
        return Response.json({ terms: updatedPrivacy() });
      },
      'GET /employee/statements': () => Response.json({ statements: [], years: [], next_page: null }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Updated Privacy Notice' })).toBeTruthy();
    expect(screen.getByText(/An updated Privacy Notice is now in effect.*phone clock-in location checks when enabled/i)).toBeTruthy();
    expect(screen.getByText(/Nothing is wrong with your account\./)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Employee App Terms' }).getAttribute('href')).toBe('/legal/employee-terms-2026-12-11.html');
    expect(screen.getByRole('link', { name: 'Privacy Notice' }).getAttribute('href')).toBe('/legal/employee-privacy-2026-12-15.html');

    await userEvent.click(screen.getByRole('checkbox'));
    await userEvent.click(screen.getByRole('button', { name: 'Agree and continue' }));
    await waitFor(() => expect(screen.queryByRole('heading', { name: 'Updated Privacy Notice' })).toBeNull());
    const post = fetchMock.mock.calls.find(([, init]) => init?.method === 'POST');
    expect(JSON.parse(String(post?.[1]?.body))).toEqual({ terms_version: '2026-12-15' });
  });

  it('recovers from a failed acceptance submission on retry', async () => {
    signedIn();
    let accepted = false;
    let attempts = 0;
    const fetchMock = respond({
      'GET /employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' }]),
      'GET /employee/context': () => Response.json({ first_name: 'Maya', features: { stubs: true }, terms: { ...terms(accepted), changed_documents: ['terms', 'privacy'] } }),
      'POST /employee/terms_acceptance': () => {
        attempts += 1;
        if (attempts === 1) return Response.json({ error: 'Temporary failure' }, { status: 500 });
        accepted = true;
        return Response.json({ terms: terms(true) });
      },
      'GET /employee/statements': () => Response.json({ statements: [], years: [], next_page: null }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Updated Terms and Privacy Notice' })).toBeTruthy();
    await userEvent.click(screen.getByRole('checkbox'));
    await userEvent.click(screen.getByRole('button', { name: 'Agree and continue' }));
    expect(await screen.findByText('Couldn’t save your answer. Check your connection and try again.')).toBeTruthy();
    expect((screen.getByRole('checkbox') as HTMLInputElement).checked).toBe(true);

    await userEvent.click(screen.getByRole('button', { name: 'Agree and continue' }));
    await waitFor(() => expect(screen.queryByRole('heading', { name: 'Updated Terms and Privacy Notice' })).toBeNull());
    expect(attempts).toBe(2);
  });

  it('reloads the newest version when submission hits a terms_updated conflict', async () => {
    signedIn();
    let accepted = false;
    let version = '2026-12-13';
    const currentTerms = () => ({
      version,
      title: 'Employee App Terms',
      terms_url: '/legal/employee-terms-2026-12-11.html',
      privacy_url: `/legal/employee-privacy-${version}.html`,
      changed_documents: ['privacy'],
      accepted,
    });
    const fetchMock = respond({
      'GET /employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' }]),
      'GET /employee/context': () => Response.json({ first_name: 'Maya', features: { stubs: true }, terms: currentTerms() }),
      'POST /employee/terms_acceptance': (init) => {
        const sent = JSON.parse(String(init?.body)) as { terms_version: string };
        if (sent.terms_version === '2026-12-13') {
          version = '2026-12-15';
          return Response.json({ error: 'The terms were updated. Please review them again.', code: 'terms_updated' }, { status: 409 });
        }
        accepted = true;
        return Response.json({ terms: currentTerms() });
      },
      'GET /employee/statements': () => Response.json({ statements: [], years: [], next_page: null }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Updated Privacy Notice' })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Privacy Notice' }).getAttribute('href')).toBe('/legal/employee-privacy-2026-12-13.html');

    await userEvent.click(screen.getByRole('checkbox'));
    await userEvent.click(screen.getByRole('button', { name: 'Agree and continue' }));

    await waitFor(() => expect(screen.getByRole('link', { name: 'Privacy Notice' }).getAttribute('href')).toBe('/legal/employee-privacy-2026-12-15.html'));
    await userEvent.click(screen.getByRole('button', { name: 'Agree and continue' }));
    await waitFor(() => expect(screen.queryByRole('heading', { name: 'Updated Privacy Notice' })).toBeNull());
  });

  it('lets the worker sign out from the re-acceptance screen', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({
      'GET /employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' }]),
      'GET /employee/context': () => Response.json({ first_name: 'Maya', features: { stubs: true }, terms: { ...terms(false), changed_documents: ['privacy'] } }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Updated Privacy Notice' })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Sign out' }));
    await waitFor(() => expect(sessionStorage.getItem('employee-dev-preview-signed-in')).toBeNull());
    expect(await screen.findByRole('link', { name: 'Sign in' })).toBeTruthy();
  });

  it('never asks a former employee, who keeps read-only access to their documents', async () => {
    signedIn();
    vi.stubGlobal('fetch', respond({
      'GET /employee/links': () => Response.json([{ id: 3, company_name: 'Harbor Finch Kitchen', status: 'former', former_access_until: '2099-01-31T09:59:59Z' }]),
      'GET /employee/context': () => Response.json({ status: 'former', former_access_until: '2099-01-31T09:59:59Z', features: { stubs: true, tax_forms: true }, terms: terms(false) }),
      'GET /employee/statements': () => Response.json({ statements: [], years: [], next_page: null }),
    }));
    render(<EmployeeApp />);

    expect(await screen.findByText(/Jan 31, 2099/)).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Please review and accept again' })).toBeNull();
  });

  it('names the employer and offers the other employers to someone with more than one', async () => {
    signedIn();
    localStorage.clear();
    vi.stubGlobal('fetch', respond({
      'GET /employee/links': () => Response.json([
        { id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' },
        { id: 4, company_name: 'Reef Line Cafe', status: 'active' },
      ]),
      'GET /employee/context': () => Response.json({ features: { stubs: true }, terms: terms(false) }),
    }));
    render(<EmployeeApp />);

    await userEvent.click(await screen.findByRole('button', { name: /Harbor Finch Kitchen/ }));
    expect(await screen.findByRole('heading', { name: 'Please review and accept again' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Switch to Reef Line Cafe' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Switch to Harbor Finch Kitchen' })).toBeNull();
  });
});

describe('switching employers from the terms screen', () => {
  async function openTermsWithTwoEmployers(discard: Route): Promise<ReturnType<typeof vi.fn<typeof fetch>>> {
    signedIn();
    const fetchMock = respond({
      'GET /employee/links': () => Response.json([
        { id: 3, company_name: 'Harbor Finch Kitchen', status: 'active' },
        { id: 4, company_name: 'Reef Line Cafe', status: 'active' },
      ]),
      'GET /employee/context': () => Response.json({ features: { stubs: true, w4_drafts: true }, terms: terms(false) }),
      'DELETE /employee/w4/draft': discard,
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: /Harbor Finch Kitchen/ }));
    expect(await screen.findByRole('heading', { name: 'Please review and accept again' })).toBeTruthy();
    return fetchMock;
  }

  const linkOf = (init: RequestInit | undefined): string | null => new Headers(init?.headers).get('X-Employee-Link-Id');

  it('switches cleanly with W-4 drafts on, without asking to discard a draft the API would refuse', async () => {
    const fetchMock = await openTermsWithTwoEmployers(() => Response.json({ error: 'Agree', code: 'terms_acceptance_required' }, { status: 409 }));
    await userEvent.click(screen.getByRole('button', { name: 'Switch to Reef Line Cafe' }));

    await waitFor(() => expect(fetchMock.mock.calls.some(([url, init]) => String(url).endsWith('/employee/context') && linkOf(init) === '4')).toBe(true));
    expect(fetchMock.mock.calls.some(([, init]) => init?.method === 'DELETE')).toBe(false);
    expect(await screen.findByText('Reef Line Cafe')).toBeTruthy();
    expect(screen.queryByText('Couldn’t switch employers. Check your connection and try again.')).toBeNull();
  });
});

describe('published Terms and Privacy pages', () => {
  it('shows a published version to anyone, rendered as text', async () => {
    window.history.pushState({}, '', '/legal/terms/2');
    vi.stubGlobal('fetch', respond({
      'GET /public/employee_terms/terms/2': () => Response.json({
        kind: 'terms', version: 'v2', title: 'Employee App Terms', effective_date: '2026-12-11',
        body: '## Using the app\n\nBe kind. <img src=x onerror=alert(1)>\n\n- Keep your login private',
      }),
    }));
    const { container } = render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { level: 1, name: 'Employee App Terms' })).toBeTruthy();
    expect(screen.getByRole('heading', { level: 2, name: 'Using the app' })).toBeTruthy();
    expect(screen.getByText(/Version 2 · Effective/)).toBeTruthy();
    expect(screen.getByRole('listitem').textContent).toBe('Keep your login private');
    expect(container.querySelector('img')).toBeNull();
  });

  it('says so when the version does not exist', async () => {
    window.history.pushState({}, '', '/legal/privacy/9');
    vi.stubGlobal('fetch', respond({}));
    render(<EmployeeApp />);

    expect(await screen.findByText('This version isn’t available.')).toBeTruthy();
  });
});
