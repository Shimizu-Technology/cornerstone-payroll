// @vitest-environment jsdom
// Phone sign-up (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md): step 2 offers a phone
// instead of an email, the API answers sign_in_phone, and the person signs in
// with the password and a text code on /sign-up/phone before /sign-up/done
// binds the login. Signing in later uses the same form (phoneSignIn.tsx).
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { createEmployeeApi } from './api';
import { brandFrom } from './brand';
import { beginClerkPhoneSignIn } from './clerkPhoneSignIn';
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
    if (path === '/employee/phone_sign_in') return Response.json({ available: true });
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
  it('sends the phone instead of an email, then opens the phone sign-in for that number', async () => {
    const bodies = stubApi(() => ({ body: { next: 'sign_in_phone', sign_up_url: null, message: null } }));
    render(<EmployeeApp />);

    await passStepOne();
    await choosePhone('(671) 555-0123');

    expect(await screen.findByRole('heading', { level: 1, name: 'Sign in with your phone' })).toBeTruthy();
    expect(window.location.pathname).toBe('/sign-up/phone');
    expect(screen.getByLabelText<HTMLInputElement>('Mobile number').value).toBe('+16715550123');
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

  it('points to the manager when phone sign-up itself is failing', async () => {
    stubApi(() => ({ status: 503, body: { error: 'nope', code: 'activation_unavailable' } }));
    render(<EmployeeApp />);

    await passStepOne();
    await choosePhone('671 555 0123');

    expect(await screen.findByText("Phone sign-up isn't working right now. If trying again doesn't help, use your email or ask your manager.")).toBeTruthy();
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
    stubApi(() => ({ status: 422, body: { error: 'nope', code: 'phone_number_unsupported', regions: ['Guam', 'United States'] } }));
    render(<EmployeeApp />);

    await passStepOne();
    await choosePhone('+44 20 7946 0958');

    expect(await screen.findByText("We can't text that number. Use a mobile number from: Guam, United States.")).toBeTruthy();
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
  it('asks for the code right there, then finishes, instead of moving on unbound', async () => {
    sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
    window.history.pushState({}, '', '/sign-up/done');
    let verified = false;
    vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input, init) => {
      const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
      verified ||= new Headers(init?.headers).get('Authorization') === 'Bearer dev-preview-token-verified';
      if (path === '/auth/me') {
        return Response.json(verified ? { roles: { employee_links_count: 1 } }
          : { mfa_required: true, mfa_verified: false, code: 'mfa_required', error: 'Finish two-step sign-in.' });
      }
      return new Response(null, { status: 404 });
    }));
    render(<EmployeeApp />);

    expect(await screen.findByRole('heading', { name: 'One more step to keep your pay secure' })).toBeTruthy();
    expect(window.location.pathname).toBe('/sign-up/done');
    await userEvent.click(await screen.findByRole('button', { name: 'Confirm' }));
    await waitFor(() => expect(window.location.pathname).not.toBe('/sign-up/done'));
    expect(screen.queryByText('Sign in again')).toBeNull();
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

describe('signing in with a phone', () => {
  function stubSignIn(answer: () => Response): Array<{ body: unknown; authorization: string | null }> {
    const calls: Array<{ body: unknown; authorization: string | null }> = [];
    vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input, init) => {
      const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
      if (path !== '/employee/phone_sign_in') return new Response(null, { status: 404 });
      if (init?.method !== 'POST') return Response.json({ available: true });
      calls.push({ body: JSON.parse(String(init?.body)), authorization: new Headers(init?.headers).get('Authorization') });
      return answer();
    }));
    return calls;
  }

  async function enterPhone(): Promise<void> {
    window.history.pushState({}, '', '/sign-in');
    render(<EmployeeApp />);
    await userEvent.click(await screen.findByRole('button', { name: 'Sign in with my phone number' }));
    await userEvent.type(screen.getByLabelText('Mobile number'), '671 555 0123');
    await userEvent.type(screen.getByLabelText('Password'), 'Fictional-Pass-2026');
    await userEvent.click(screen.getByRole('button', { name: 'Continue' }));
  }

  it('sends the number and password to Payroll without a session, then asks for the texted code', async () => {
    const calls = stubSignIn(() => Response.json({ ticket: 'one-use' }));
    await enterPhone();

    expect(await screen.findByRole('heading', { level: 1, name: 'Enter the code' })).toBeTruthy();
    expect(screen.getByText('We sent a 6-digit code to the phone ending in 0123.')).toBeTruthy();
    expect(calls).toEqual([{ body: { phone: '+16715550123', password: 'Fictional-Pass-2026' }, authorization: null }]);

    // The password alone marks nothing; the mark comes with a signed-in session's links.
    expect(localStorage.getItem('employee-phone-sign-in-device')).toBeNull();

    await userEvent.type(screen.getByLabelText('Code'), '111111');
    await userEvent.click(screen.getByRole('button', { name: 'Sign in' }));
    expect(await screen.findByText("That code isn't right. Check the newest text and try again.")).toBeTruthy();
    await userEvent.clear(screen.getByLabelText('Code'));
    await userEvent.type(screen.getByLabelText('Code'), '424 242');
    await userEvent.click(screen.getByRole('button', { name: 'Sign in' }));
    await vi.waitFor(() => expect(sessionStorage.getItem('employee-dev-preview-signed-in')).toBe('true'));
  });

  it('keeps the mark a signed-in phone login is given, and ignores an answer without one', async () => {
    const answers = [{ links: [], phone_device_token: 'device-mark' }, { links: [] }];
    vi.stubGlobal('fetch', vi.fn<typeof fetch>(async () => Response.json(answers.shift())));
    const api = createEmployeeApi({ baseUrl: '/api/v1', getToken: async () => 'session' });
    await api.links();
    expect(localStorage.getItem('employee-phone-sign-in-device')).toBe('device-mark');
    await api.links();
    expect(localStorage.getItem('employee-phone-sign-in-device')).toBe('device-mark');
  });

  it('sends back the mark this device was given', async () => {
    localStorage.setItem('employee-phone-sign-in-device', 'device-mark');
    const calls = stubSignIn(() => Response.json({ error: 'no', code: 'phone_sign_in_failed' }, { status: 422 }));
    await enterPhone();
    await screen.findByText(/don't match/);
    expect(calls[0].body).toMatchObject({ device_token: 'device-mark' });
  });

  it.each([[{ available: false }, 200], [{}, 500]])('shows no phone button on the shared address while no employer offers it (%j %s)', async (body, status) => {
    const fetched = vi.fn<typeof fetch>(async () => Response.json(body, { status }));
    vi.stubGlobal('fetch', fetched);
    window.history.pushState({}, '', '/sign-in');
    render(<EmployeeApp />);
    await screen.findByTestId('dev-preview-sign-in');
    await vi.waitFor(() => expect(fetched).toHaveBeenCalled());
    await new Promise((resolve) => setTimeout(resolve, 20));
    expect(screen.queryByRole('button', { name: 'Sign in with my phone number' })).toBeNull();
    await screen.findByText("Can't sign in?");
    expect(screen.queryByText(/If you sign in with your phone number/)).toBeNull();
  });

  it('on the shared address, "Can\'t sign in?" gives the phone advice wherever the phone button shows, with no extra request', async () => {
    const fetched = vi.fn<typeof fetch>(async () => Response.json({ available: true }));
    vi.stubGlobal('fetch', fetched);
    window.history.pushState({}, '', '/sign-in');
    render(<EmployeeApp />);
    await screen.findByRole('button', { name: 'Sign in with my phone number' });
    expect(await screen.findByText(/If you sign in with your phone number: there's no password reset by text, and backup codes don't work there\. Ask your manager for a new sign-up code\./)).toBeTruthy();
    expect(fetched.mock.calls.filter(([input]) => String(input).includes('/employee/phone_sign_in'))).toHaveLength(1);
  });

  it.each([
    [422, 'phone_sign_in_failed', "That phone number and password don't match. Check them and try again, or ask your manager for help."],
    [503, 'phone_sign_in_unavailable', "We couldn't sign you in right now. Try again in a minute."],
  ])('explains a %s %s', async (status, code, message) => {
    stubSignIn(() => Response.json({ error: 'no', code }, { status }));
    await enterPhone();
    expect(await screen.findByText(message)).toBeTruthy();
  });
});

describe('the Clerk half of a phone sign-in', () => {
  type SignIn = { status: string; supportedSecondFactors: Array<{ strategy: string }>; prepareSecondFactor: ReturnType<typeof vi.fn>; attemptSecondFactor: ReturnType<typeof vi.fn> };

  function clerkWith(signIn: Partial<SignIn>) {
    const full = { status: 'needs_second_factor', supportedSecondFactors: [{ strategy: 'phone_code' }], prepareSecondFactor: vi.fn(async () => undefined),
      attemptSecondFactor: vi.fn(async () => ({ status: 'complete', createdSessionId: 'sess_1' })), ...signIn };
    const create = vi.fn(async () => full);
    const setActive = vi.fn(async () => undefined);
    return { clerk: { client: { signIn: { create } }, setActive } as unknown as Parameters<typeof beginClerkPhoneSignIn>[0], create, setActive, signIn: full };
  }

  it('uses the ticket, texts the code, and opens the session only once the code is right', async () => {
    const { clerk, create, setActive, signIn } = clerkWith({});
    const step = await beginClerkPhoneSignIn(clerk, 'one-use');
    expect(create).toHaveBeenCalledExactlyOnceWith({ strategy: 'ticket', ticket: 'one-use' });
    expect(signIn.prepareSecondFactor).toHaveBeenCalledExactlyOnceWith({ strategy: 'phone_code' });
    expect(setActive).not.toHaveBeenCalled();

    await expect(step.verify('424242')).resolves.toBeNull();
    expect(setActive).toHaveBeenCalledExactlyOnceWith({ session: 'sess_1' });
  });

  it('never opens a sign-in that Clerk finished without the text code', async () => {
    const { clerk, setActive, signIn } = clerkWith({ status: 'complete' });
    await expect(beginClerkPhoneSignIn(clerk, 'one-use')).rejects.toThrow('text code');
    expect(signIn.prepareSecondFactor).not.toHaveBeenCalled();
    expect(setActive).not.toHaveBeenCalled();
  });
});
