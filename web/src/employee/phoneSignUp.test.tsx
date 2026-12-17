// @vitest-environment jsdom
// Phone sign-up (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md): step 2 offers a phone
// instead of an email, the API answers sign_in_phone, and the person signs
// in with a text code on /sign-up/phone before /sign-up/done binds the login.
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { brandFrom } from './brand';
import { parseActivation } from './contracts';
import { signInPhone } from './signupState';

type Answer = { status?: number; body: unknown };

function stubApi(activation: (body: Record<string, unknown>) => Answer): Array<Record<string, unknown>> {
  const bodies: Array<Record<string, unknown>> = [];
  vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    if (path === '/public/employee_terms') {
      return Response.json({ version: '2026-12-12-test', title: 'Employee App Terms', terms_url: '/terms', privacy_url: '/privacy' });
    }
    if (path === '/employee/activation') {
      const body = JSON.parse(String(init?.body)) as Record<string, unknown>;
      bodies.push(body);
      const answer = activation(body);
      return Response.json(answer.body, { status: answer.status ?? 200 });
    }
    return new Response(null, { status: 404 });
  }));
  return bodies;
}

async function passStepOne(): Promise<void> {
  await userEvent.type(await screen.findByLabelText('Sign-up code'), 'ACDEF-GHJKM');
  await userEvent.selectOptions(screen.getByLabelText('Month'), '4');
  await userEvent.type(screen.getByLabelText('Day'), '12');
  await userEvent.type(screen.getByLabelText('Year'), '1990');
  await userEvent.type(screen.getByLabelText('Last 4 of your Social Security number'), '1234');
  await userEvent.click(screen.getByRole('button', { name: 'Continue' }));
}

async function choosePhone(phone: string, password = 'Fictional-Pass-2026', again = password): Promise<void> {
  await userEvent.click(await screen.findByRole('button', { name: 'Use my phone number instead' }));
  expect(screen.getByRole('heading', { level: 1, name: 'Your phone number' })).toBeTruthy();
  expect(screen.queryByLabelText('Your email')).toBeNull();
  await userEvent.type(screen.getByLabelText('Your mobile number'), phone);
  if (password) await userEvent.type(screen.getByLabelText('Choose a password'), password);
  if (again) await userEvent.type(screen.getByLabelText('Type the password again'), again);
  await userEvent.click(screen.getByRole('checkbox', { name: /Employee App Terms/ }));
  await userEvent.click(screen.getByRole('button', { name: 'Create account' }));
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

describe('phone sign-up', () => {
  it('sends the phone instead of an email, then opens a text-code sign-in for that number', async () => {
    const bodies = stubApi(() => ({ body: { next: 'sign_in_phone', sign_up_url: null, message: null } }));
    render(<EmployeeApp />);

    await passStepOne();
    await choosePhone('(671) 555-0123');

    expect(await screen.findByTestId('dev-preview-sign-in')).toBeTruthy();
    expect(window.location.pathname).toBe('/sign-up/phone');
    expect(screen.getByTestId('dev-preview-sign-in-phone').textContent).toContain('+16715550123');
    expect(bodies.at(-1)).toMatchObject({ code: 'ACDEFGHJKM', phone: '+16715550123', password: 'Fictional-Pass-2026', terms_version: '2026-12-12-test' });
    expect(bodies.at(-1)).not.toHaveProperty('email');
    expect(bodies.at(-1)).not.toHaveProperty('use_for_notices');
  });

  it('checks the password and its repeat before sending anything', async () => {
    const bodies = stubApi(() => ({ body: {} }));
    render(<EmployeeApp />);

    await passStepOne();
    await choosePhone('671 555 0123', 'short', 'short');
    expect(await screen.findByText('Choose a password of at least 8 characters.')).toBeTruthy();
    await userEvent.clear(screen.getByLabelText('Choose a password'));
    await userEvent.type(screen.getByLabelText('Choose a password'), 'Fictional-Pass-2026');
    await userEvent.click(screen.getByRole('button', { name: 'Create account' }));
    expect(await screen.findByText("The passwords don't match.")).toBeTruthy();
    expect(bodies).toHaveLength(0);
  });

  it("shows Clerk's reason when it refuses the password, at the password", async () => {
    stubApi(() => ({ status: 422, body: { error: 'Password has been found in an online data breach.', code: 'password_rejected' } }));
    render(<EmployeeApp />);

    await passStepOne();
    await choosePhone('671 555 0123');

    expect(await screen.findByText('Password has been found in an online data breach.')).toBeTruthy();
    expect(screen.getByRole('heading', { level: 1, name: 'Your phone number' })).toBeTruthy();
  });

  it('checks the number before sending anything', async () => {
    const bodies = stubApi(() => ({ body: {} }));
    render(<EmployeeApp />);

    await passStepOne();
    await choosePhone('555-0123');

    expect(await screen.findByText('Enter your mobile number, like 671 555 0123. Outside +1, start with + and the country code.')).toBeTruthy();
    expect(bodies).toHaveLength(0);
  });

  it.each([
    ['phone_sign_in_off', "Phone sign-up isn't available for this employer. Use your email, or ask your manager."],
    ['phone_code_only', 'Phone sign-up needs the printed sign-up code from your employer. Use your email, or ask your manager for a printed code.'],
  ])('explains a %s refusal and offers the email instead', async (code, message) => {
    stubApi(() => ({ status: 422, body: { error: 'refused', code } }));
    render(<EmployeeApp />);

    await passStepOne();
    await choosePhone('671 555 0123');

    expect(await screen.findByText(message)).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Use my email instead' }));
    expect(screen.getByRole('heading', { level: 1, name: 'Your email' })).toBeTruthy();
  });

  it('says a number that can\'t start an account here, and offers a different number', async () => {
    stubApi(() => ({ body: { next: 'sign_in', sign_up_url: null, message: 'Sign in instead.' } }));
    render(<EmployeeApp />);

    await passStepOne();
    await choosePhone('671 555 0123');

    expect(await screen.findByRole('heading', { level: 1, name: "We couldn't start a new account with that phone number" })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Use a different number' })).toBeTruthy();
  });
});

describe('phone numbers outside the allowed places', () => {
  it('shows the places the API allows, at the number, without leaving step 2', async () => {
    stubApi(() => ({ status: 422, body: { error: 'nope', code: 'phone_number_unsupported', regions: ['Guam', 'Northern Mariana Islands', 'United States'] } }));
    render(<EmployeeApp />);

    await passStepOne();
    await choosePhone('+44 20 7946 0958');

    expect(await screen.findByText("We can't text that number. Use a mobile number from: Guam, Northern Mariana Islands, United States.")).toBeTruthy();
    expect(screen.getByRole('heading', { level: 1, name: 'Your phone number' })).toBeTruthy();
  });
});

describe('phone sign-up from an emailed invite link', () => {
  it('offers only the email: phone sign-up needs a printed code', async () => {
    window.history.pushState({}, '', '/activate#token=invite-token-g20-1234567890');
    stubApi(() => ({ body: {} }));
    render(<EmployeeApp />);

    await screen.findByText('Your invite link is ready. Enter two details to continue.');
    await userEvent.selectOptions(screen.getByLabelText('Month'), '4');
    await userEvent.type(screen.getByLabelText('Day'), '12');
    await userEvent.type(screen.getByLabelText('Year'), '1990');
    await userEvent.type(screen.getByLabelText('Last 4 of your Social Security number'), '1234');
    await userEvent.click(screen.getByRole('button', { name: 'Continue' }));

    expect(await screen.findByRole('heading', { level: 1, name: 'Your email' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Use my phone number instead' })).toBeNull();
  });
});

describe('finishing a sign-up whose session still needs its second step', () => {
  it('offers to sign in again, which comes back to finish, instead of moving on unbound', async () => {
    sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
    window.history.pushState({}, '', '/sign-up/done');
    vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input) => {
      const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
      if (path === '/auth/me') return Response.json({ mfa_required: true, mfa_verified: false, code: 'mfa_required', error: 'Finish two-step sign-in.' });
      return new Response(null, { status: 404 });
    }));
    render(<EmployeeApp />);

    expect(await screen.findByText('Sign in again and finish your second step. Then we\'ll connect your pay.')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Sign in again' })).toBeTruthy();
    expect(window.location.pathname).toBe('/sign-up/done');
  });
});

describe('phone sign-up helpers', () => {
  it('normalizes 10-digit numbers to +1, keeps international ones, and refuses anything else', () => {
    expect(signInPhone('671-555-0123')).toBe('+16715550123');
    expect(signInPhone('+1 (212) 555-0123')).toBe('+12125550123');
    expect(signInPhone('1 671 555 0123')).toBe('+16715550123');
    expect(signInPhone('670 555 0123')).toBe('+16705550123');
    expect(signInPhone('+44 20 7946 0958')).toBe('+442079460958');
    for (const raw of ['', '555-0123', '671-055-0123', 'phone', '+0 123']) expect(signInPhone(raw)).toBeNull();
  });

  it('reads sign_in_phone and the branding flag', () => {
    expect(parseActivation({ next: 'sign_in_phone', sign_up_url: null }, 'https://employees.example.test')).toEqual({ next: 'sign_in_phone' });
    const base = { name: 'Example Diner', logo_url: null, primary_color: null, accent_color: null };
    expect(brandFrom({ ...base, phone_sign_in: true }).phoneSignIn).toBe(true);
    expect(brandFrom({ ...base }).phoneSignIn).toBe(false);
  });
});
