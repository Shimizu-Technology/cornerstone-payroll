// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { brandFrom } from './brand';
import { BrandContext } from './contexts';
import { parseProfile } from './contracts';
import { ContactUpdatesOff, OtherRequestNote } from './myinfo';

const { useReadySession, useEmployeeData } = vi.hoisted(() => ({ useReadySession: vi.fn(), useEmployeeData: vi.fn() }));
vi.mock('./contexts', async (importOriginal) => ({ ...await importOriginal<typeof import('./contexts')>(), useReadySession }));
vi.mock('./useEmployeeData', async (importOriginal) => ({ ...await importOriginal<typeof import('./useEmployeeData')>(), useEmployeeData }));

afterEach(() => { cleanup(); vi.clearAllMocks(); });

const brand = brandFrom({ name: 'Harbor Finch Kitchen', logo_url: null, primary_color: null, accent_color: null });

describe('a change already waiting on My info', () => {
  it.each([
    { from: 'manager', contractor: false, text: 'A manager at Harbor Finch Kitchen asked for a change to your address on Dec 28, 2026. It\'s waiting for review.' },
    { from: 'manager', contractor: true, text: 'Harbor Finch Kitchen asked for a change to your address on Dec 28, 2026.' },
    { from: 'payroll', contractor: false, text: 'Your payroll office asked for a change to your address on Dec 28, 2026.' },
    { from: 'you', contractor: false, text: 'You asked for a change to your address on Dec 28, 2026.' },
  ] as const)('says who asked ($from) and when, never their name or the change', ({ from, contractor, text }) => {
    render(<OtherRequestNote request={{ from, address: true, sentOn: '2026-12-28' }} brand={brand} contractor={contractor} />);
    const note = screen.getByTestId('other-request-note').textContent ?? '';
    expect(note).toContain(text);
    expect(note).toContain('You can request a new address after it\'s decided.');
    if (contractor) expect(note).not.toMatch(/manager/i);
  });

  it('a change to something other than the address says only "your details"', () => {
    render(<OtherRequestNote request={{ from: 'manager', address: false, sentOn: null }} brand={brand} contractor={false} />);
    expect(screen.getByTestId('other-request-note').textContent).toMatch(/^A manager at Harbor Finch Kitchen asked for a change to your details\./);
  });

  it('says "A manager" when the app doesn\'t know the company\'s name', () => {
    render(<OtherRequestNote request={{ from: 'manager', address: true, sentOn: null }} brand={{ ...brand, isFallback: true }} contractor={false} />);
    expect(screen.getByTestId('other-request-note').textContent).toMatch(/^A manager asked for a change to your address\./);
  });

  it('reads who and when from the server, and nothing else', () => {
    const profile = parseProfile({
      other_request_pending: true,
      other_request: { from: 'manager', address: true, sent_at: '2026-12-28T09:15:00+10:00', requested_by: 'Someone Else', pay_rate: '99' },
    });
    expect(profile.otherRequest).toEqual({ from: 'manager', address: true, sentOn: '2026-12-28' });
    expect(parseProfile({ other_request_pending: true, other_request: { from: 'stranger' } }).otherRequest).toBeNull();
  });
});

describe('My info with contact updates off', () => {
  it('says who to tell, instead of promising details that will never show', () => {
    useReadySession.mockReturnValue({
      state: { link: { id: 'link-1', companyName: 'Harbor Finch Kitchen' }, info: { workerType: 'w2', features: { stubs: true, taxForms: true, profileRequests: false, deliveryConsent: false } } },
      readOnly: false, isFormer: false, isViewOnly: false,
    });
    useEmployeeData.mockImplementation((key: string | null) => (key === 'help-contacts'
      ? { state: { status: 'ready', data: [{ name: 'Ana Example', role: 'Office manager', phone: '6715550123', email: null, textOk: false }] }, reload: vi.fn() }
      : { state: { status: 'loading' }, reload: vi.fn(), update: vi.fn() }));
    render(<BrandContext.Provider value={brand}><MemoryRouter><ContactUpdatesOff /></MemoryRouter></BrandContext.Provider>);
    expect(screen.getByText(/can't be changed in this app\. If any of them change, tell Ana Example \(Office manager\)\./)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'See Help' }).getAttribute('href')).toBe('/help');
  });
});
