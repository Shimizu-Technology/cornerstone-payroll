// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';

// Fictional worker and company.
const PIN_STATUS = {
  worker_code: '1101',
  set_by: 'staff',
  configured_at: '2026-12-07T22:00:00Z',
  locked_until: null,
  can_change: true,
  identification_mode: 'worker_code_and_pin',
  pin_length: 4,
};

type Handler = (init?: RequestInit) => Response;

function mockRoutes(kioskPin: Handler, context: Record<string, unknown> = {}): ReturnType<typeof vi.fn<typeof fetch>> {
  const routes: Record<string, Handler> = {
    '/employee/links': () => Response.json({ links: [{ id: 42, company_name: 'Harbor Finch Kitchen', status: 'active' }] }),
    '/employee/context': () => Response.json({
      first_name: 'Maren', status: 'active', next_payday: '2026-12-04', w2_delivery: 'mailed',
      features: { stubs: false, tax_forms: false, profile_requests: false, phone_clock: true }, ...context,
    }),
    '/employee/help': () => Response.json({ help_contacts: [] }),
    '/employee/kiosk_pin': kioskPin,
    '/employee/kiosk_pin/generate': () => Response.json({ pin: '482910', kiosk_pin: { ...PIN_STATUS, identification_mode: 'pin_only', pin_length: 6, can_generate: true } }),
  };
  return vi.fn<typeof fetch>(async (input, init) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const handler = routes[path];
    return handler ? handler(init) : new Response(null, { status: 404 });
  });
}

function show(kioskPin: Handler, context?: Record<string, unknown>): ReturnType<typeof vi.fn<typeof fetch>> {
  window.history.pushState({}, '', '/my-info');
  const fetchMock = mockRoutes(kioskPin, context);
  vi.stubGlobal('fetch', fetchMock);
  render(<EmployeeApp />);
  return fetchMock;
}

function pinCalls(fetchMock: ReturnType<typeof vi.fn<typeof fetch>>): RequestInit[] {
  return fetchMock.mock.calls
    .filter(([input]) => String(input).endsWith('/employee/kiosk_pin'))
    .map(([, init]) => init ?? {});
}

beforeEach(() => {
  sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
});

afterAll(() => {
  vi.unstubAllEnvs();
});

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  vi.unstubAllGlobals();
});

describe('Time clock PIN card', () => {
  it('shows the worker number and who set the PIN, never a PIN', async () => {
    show(() => Response.json({ kiosk_pin: PIN_STATUS }));
    const card = await screen.findByRole('region', { name: 'Time clock PIN' });
    expect(within(card).getByText('1101')).toBeTruthy();
    expect(card.textContent).toContain('Set by your manager on Dec 8, 2026');
    expect(within(card).getByText('Change it to one only you know')).toBeTruthy();
  });

  it('offers no change, and no change prompt, when the time clock gives out PINs', async () => {
    show(() => Response.json({ kiosk_pin: { ...PIN_STATUS, can_change: false } }));
    const card = await screen.findByRole('region', { name: 'Time clock PIN' });
    expect(within(card).queryByText('Change it to one only you know')).toBeNull();
    expect(within(card).queryByRole('button', { name: 'Change time clock PIN' })).toBeNull();
    expect(card.textContent).toContain("gives out PINs automatically, so you can't choose your own");
  });

  it('hides the worker number in PIN-only mode, takes the company’s range, refuses weak PINs, and keeps a refusal generic', async () => {
    const fetchMock = show((init) => init?.method === 'PATCH'
      ? Response.json({ code: 'pin_unavailable', error: "That PIN can't be used. Pick a different one." }, { status: 422 })
      : Response.json({ kiosk_pin: { ...PIN_STATUS, identification_mode: 'pin_only', pin_length: 6, pin_self_set_pending: true } }));
    const card = await screen.findByRole('region', { name: 'Time clock PIN' });
    expect(within(card).queryByText('Worker number')).toBeNull();
    expect(within(card).getByText('Set your 6–8 digit time clock PIN to start clocking in.')).toBeTruthy();
    expect(within(card).getByRole('button', { name: 'Choose my own PIN' })).toBeTruthy();
    await userEvent.click(within(card).getByRole('button', { name: 'Choose my own PIN' }));
    expect(within(card).getByLabelText(/^New PIN/).getAttribute('maxlength')).toBe('8');
    expect(card.textContent).toContain('Choose 6 to 8 digits. Not one digit repeated (1111), a straight run (1234 or 4321)');
    await userEvent.type(within(card).getByLabelText(/^New PIN/), '123456');
    await userEvent.type(within(card).getByLabelText('Type the new PIN again'), '123456');
    await userEvent.click(within(card).getByRole('button', { name: 'Save new PIN' }));
    expect(await within(card).findByText(/That PIN is too easy to guess/)).toBeTruthy();
    await userEvent.clear(within(card).getByLabelText(/^New PIN/));
    await userEvent.clear(within(card).getByLabelText('Type the new PIN again'));
    await userEvent.type(within(card).getByLabelText(/^New PIN/), '582039');
    await userEvent.type(within(card).getByLabelText('Type the new PIN again'), '582039');
    await userEvent.click(within(card).getByRole('button', { name: 'Save new PIN' }));
    expect(await within(card).findByText("That PIN can't be used. Pick a different one.")).toBeTruthy();
    expect(card.textContent).not.toMatch(/already uses|another worker/i);
    const patches = pinCalls(fetchMock).filter((init) => init.method === 'PATCH');
    expect(patches.map((init) => JSON.parse(String(init.body)))).toEqual([{ pin: '582039', pin_confirmation: '582039' }]);
  });

  it('asks for a 4–8 digit PIN, not a 6-digit one, while the company signs in with a worker number', async () => {
    show(() => Response.json({ kiosk_pin: { ...PIN_STATUS, identification_mode: 'worker_code_and_pin', pin_self_set_pending: true } }));
    const card = await screen.findByRole('region', { name: 'Time clock PIN' });
    expect(within(card).getByText('Set your 4–8 digit time clock PIN to start clocking in.')).toBeTruthy();
    expect(card.textContent).not.toContain('6-digit');
  });

  it('generates a one-time PIN and clears it when the worker confirms saving it', async () => {
    const fetchMock = show((init) => Response.json(init?.method === 'POST'
      ? { pin: '482910', kiosk_pin: { ...PIN_STATUS, identification_mode: 'pin_only', pin_length: 6, can_generate: true } }
      : { kiosk_pin: { ...PIN_STATUS, identification_mode: 'pin_only', pin_length: 6, can_generate: true } }));
    const card = await screen.findByRole('region', { name: 'Time clock PIN' });
    // One way in: Change opens the form, with "Get a new PIN" under it.
    expect(within(card).queryByRole('button', { name: 'Get a new PIN' })).toBeNull();
    expect(card.textContent).not.toContain('..');
    await userEvent.click(within(card).getByRole('button', { name: 'Choose my own PIN' }));
    await userEvent.click(within(card).getByRole('button', { name: 'Get a new PIN' }));
    expect(await within(card).findByText('482910')).toBeTruthy();
    expect(card.textContent).toContain('Save this PIN now. It will only be shown once.');
    await userEvent.click(within(card).getByRole('button', { name: 'Done — I saved it' }));
    expect(within(card).queryByText('482910')).toBeNull();
    expect(fetchMock.mock.calls.some(([input]) => String(input).endsWith('/employee/kiosk_pin/generate'))).toBe(true);
  });

  it('changes the PIN after checking it on the device first, and sends it only in the request', async () => {
    const fetchMock = show((init) => {
      if (init?.method === 'PATCH') {
        return Response.json({ kiosk_pin: { ...PIN_STATUS, set_by: 'you', configured_at: '2026-12-08T01:00:00Z' } });
      }
      return Response.json({ kiosk_pin: PIN_STATUS });
    });
    const card = await screen.findByRole('region', { name: 'Time clock PIN' });
    await userEvent.click(within(card).getByRole('button', { name: 'Change time clock PIN' }));

    const pin = within(card).getByLabelText(/^New PIN/);
    const again = within(card).getByLabelText('Type the new PIN again');
    expect(pin.getAttribute('type')).toBe('password');
    expect(pin.getAttribute('inputmode')).toBe('numeric');

    await userEvent.type(pin, '1101');
    await userEvent.type(again, '1101');
    await userEvent.click(within(card).getByRole('button', { name: 'Save new PIN' }));
    expect(await within(card).findByText("Your PIN can't be the same as your worker number.")).toBeTruthy();
    expect(pinCalls(fetchMock).filter((init) => init.method === 'PATCH')).toHaveLength(0);

    await userEvent.clear(pin);
    await userEvent.clear(again);
    await userEvent.type(pin, '58a21');
    expect((pin as HTMLInputElement).value).toBe('5821');
    await userEvent.type(again, '5821');
    await userEvent.click(within(card).getByRole('button', { name: 'Save new PIN' }));

    expect(await within(card).findByText('PIN changed. Use your new PIN at the time clock.')).toBeTruthy();
    const patch = pinCalls(fetchMock).find((init) => init.method === 'PATCH');
    expect(JSON.parse(String(patch?.body))).toEqual({ pin: '5821', pin_confirmation: '5821' });
    expect(card.textContent).toContain('Set by you on Dec 8, 2026');
    expect(card.textContent).not.toContain('5821');
  });

  it('says a locked number unlocks with a new PIN', async () => {
    show(() => Response.json({ kiosk_pin: { ...PIN_STATUS, locked_until: '2026-12-07T23:15:00Z' } }));
    const card = await screen.findByRole('region', { name: 'Time clock PIN' });
    expect(card.textContent).toContain('Your number is locked until 9:15 AM after too many wrong PINs. Changing your PIN unlocks it now.');
  });

  it('explains a refused change without leaving the form', async () => {
    show((init) => (init?.method === 'PATCH'
      ? Response.json({ code: 'pin_change_limited', error: 'Too many' }, { status: 429, headers: { 'Retry-After': '3600' } })
      : Response.json({ kiosk_pin: PIN_STATUS })));
    const card = await screen.findByRole('region', { name: 'Time clock PIN' });
    await userEvent.click(within(card).getByRole('button', { name: 'Change time clock PIN' }));
    await userEvent.type(within(card).getByLabelText(/^New PIN/), '5821');
    await userEvent.type(within(card).getByLabelText('Type the new PIN again'), '5821');
    await userEvent.click(within(card).getByRole('button', { name: 'Save new PIN' }));
    expect(await within(card).findByText(/changed your PIN too many times today/)).toBeTruthy();
    expect(within(card).getByRole('button', { name: 'Save new PIN' })).toBeTruthy();
  });

  it('stays hidden without a time clock number or without the phone clock', async () => {
    const withoutNumber = show(() => Response.json({ kiosk_pin: null }));
    await screen.findByRole('heading', { name: 'My info' });
    await vi.waitFor(() => expect(pinCalls(withoutNumber)).toHaveLength(1));
    expect(screen.queryByRole('region', { name: 'Time clock PIN' })).toBeNull();
    cleanup();

    const clockOff = show(() => Response.json({ kiosk_pin: PIN_STATUS }), {
      features: { stubs: false, tax_forms: false, profile_requests: false, phone_clock: false },
    });
    await screen.findByRole('heading', { name: 'My info' });
    expect(pinCalls(clockOff)).toHaveLength(0);
    expect(screen.queryByRole('region', { name: 'Time clock PIN' })).toBeNull();
  });
});
