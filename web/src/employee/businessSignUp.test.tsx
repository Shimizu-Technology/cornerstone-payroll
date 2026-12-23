// @vitest-environment jsdom
// A business contractor (EIN on file, no SSN) signs up with the business's
// full 9-digit EIN in place of date of birth and SSN last 4. The form sends
// only the EIN on that path, and only date of birth and SSN last 4 on the
// person's path, so the API never gets both.
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { identityBody } from './contracts';

function stubApi(): Array<Record<string, unknown>> {
  const bodies: Array<Record<string, unknown>> = [];
  vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    if (path === '/public/employee_terms') {
      return Response.json({ version: '2026-12-12-test', title: 'Employee App Terms', terms_url: '/terms', privacy_url: '/privacy' });
    }
    if (path === '/employee/phone_sign_in') return Response.json({ available: false });
    if (path === '/employee/activation') {
      bodies.push(JSON.parse(String(init?.body)) as Record<string, unknown>);
      return Response.json({ next: 'sign_in', sign_up_url: null, message: 'Sign in instead.' });
    }
    return new Response(null, { status: 404 });
  }));
  return bodies;
}

beforeEach(() => {
  window.history.pushState({}, '', '/activate');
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

describe('business sign-up with an EIN', () => {
  it('swaps date of birth and SSN for the EIN and sends only the EIN', async () => {
    const bodies = stubApi();
    render(<EmployeeApp />);
    await userEvent.type(await screen.findByLabelText('Sign-up code'), 'ACDEF-GHJKM');
    await userEvent.click(screen.getByRole('button', { name: 'Signing up for a business? Use its EIN instead' }));
    expect(screen.queryByLabelText('Month')).toBeNull();
    expect(screen.queryByLabelText('Last 4 of your Social Security number')).toBeNull();

    const ein = screen.getByLabelText(/Business EIN/);
    await userEvent.type(ein, '1234');
    await userEvent.click(screen.getByRole('button', { name: 'Continue' }));
    expect(await screen.findByText('Enter all 9 digits of the business’s EIN.')).toBeTruthy();

    await userEvent.type(ein, '56789');
    expect((ein as HTMLInputElement).value).toBe('12-3456789');
    await userEvent.click(screen.getByRole('button', { name: 'Continue' }));

    await userEvent.type(await screen.findByLabelText('Your email'), 'books@example.net');
    await userEvent.click(screen.getByRole('checkbox', { name: /Employee App Terms/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Create account' }));

    await waitFor(() => expect(bodies).toHaveLength(1));
    expect(bodies[0]).toMatchObject({ code: 'ACDEFGHJKM', ein: '123456789', email: 'books@example.net' });
    expect(bodies[0]).not.toHaveProperty('date_of_birth');
    expect(bodies[0]).not.toHaveProperty('ssn_last4');
  });

  it('switches back to the person path, which never sends an EIN', () => {
    expect(identityBody({ token: 't', dateOfBirth: '1990-04-12', ssnLast4: '1234' })).toEqual({ token: 't', date_of_birth: '1990-04-12', ssn_last4: '1234' });
    expect(identityBody({ code: 'ACDEFGHJKM', ein: '123456789' })).toEqual({ code: 'ACDEFGHJKM', ein: '123456789' });
  });
});
