// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

// The portal reads the Clerk key when it loads; without one it runs the local
// no-sign-in mode these tests drive. Every person and firm here is fictional.
vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
  vi.stubEnv('VITE_PAYROLL_APP_URL', 'https://payroll.example.test');
});

const mocks = vi.hoisted(() => ({
  portal: {
    branding: vi.fn(), context: vi.fn(), returns: vi.fn(), getReturn: vi.fn(), documents: vi.fn(), upload: vi.fn(), downloadLink: vi.fn(),
    preferences: vi.fn(), updatePreferences: vi.fn(), consents: vi.fn(), consent: vi.fn(), signConsent: vi.fn(), revokeConsent: vi.fn(),
    downloadConsent: vi.fn(), accountLinks: vi.fn(), revokeAccountLink: vi.fn(), redeemInvite: vi.fn(),
  },
  me: vi.fn(),
  supportToken: null as string | null,
}));

vi.mock('@/support/grant', () => ({
  SUPPORT_HEADER: 'X-View-As-Grant',
  get supportToken() { return mocks.supportToken; },
}));
vi.mock('@/services/tax-portal', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/tax-portal')>()),
  taxPortalApi: mocks.portal,
}));
vi.mock('@/services/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/api')>()),
  authApi: { me: mocks.me },
  setAuthTokenProvider: vi.fn(),
}));

import { ApiError } from '@/services/api';
import type { TaxPortalConsentForm, TaxPortalDocumentRequest, TaxPortalLink, TaxPortalReturn } from '@/services/tax-portal';
import { askedReturn, BILL_BELOW, clientFile, clientReturn, NOTHING_TO_DO, paperRequest, quietReturn, steps } from '@/test-support/tax-client-return';
import { SCAN_POLL_MS } from '@/components/tax-portal/PortalDocuments';
import TaxPortalApp from './TaxPortalApp';

const HOST = { host: 'sample-firm.portal.portal-base.example.test', label: 'sample-firm' };

function link(overrides: Partial<TaxPortalLink> = {}): TaxPortalLink {
  return {
    id: 11, organization_id: 1, organization_name: 'Sample Tax Firm', portal_host_label: 'sample-firm',
    portal_url: 'https://sample-firm.portal.portal-base.example.test', tax_client_id: 101, relationship: 'self',
    authorization_basis: 'self', notification_preference: 'email', accepted_at: '2026-12-01T00:00:00Z', ...overrides,
  };
}

const selfLink = link();
const businessLink = link({ id: 12, tax_client_id: 102, relationship: 'business_owner', authorization_basis: 'entity_officer' });
const viewOnlyLink = link({ id: 13, tax_client_id: 103, relationship: 'parent', authorization_basis: 'form_8821' });

function context(active: TaxPortalLink, links: TaxPortalLink[] = [selfLink, businessLink], role = 'tax_client') {
  return {
    user: { id: 5, email: 'sample.taxpayer@example.test', name: 'Sample Taxpayer', role },
    organization: { id: 1, name: 'Sample Tax Firm', portal_host_label: 'sample-firm', portal_url: 'https://sample-firm.portal.portal-base.example.test' },
    active_link: active,
    links,
  };
}

const W2 = { id: 301, label: 'W-2', note: 'From Sample Employer', needed_by: '2027-01-31' };
const asked = (overrides: Partial<TaxPortalDocumentRequest> = {}) => paperRequest({ ...W2, ...overrides });
const pdf = (name = 'w2.pdf') => new File(['%PDF'], name, { type: 'application/pdf' });

const consentForm: TaxPortalConsentForm = {
  id: 'portal_third_party_access', purpose_key: 'portal_third_party_access', consent_kind: 'disclosure', title: 'Consent to share access',
  disclosure_version: '2026.1', template_sha256: 'a'.repeat(64), default_expiry_days: 365, scope: 'client', recipient_required: true,
  preview_text: 'Federal law requires this consent form be provided to you.\n\nThe full consent text continues here in the firm’s exact words.',
  can_sign: true,
};

let currentLocation = '';
function LocationProbe() {
  const location = useLocation();
  currentLocation = `${location.pathname}${location.search}`;
  return null;
}

function renderPortal(path: string) {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPortalApp host={HOST} />
      <LocationProbe />
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  mocks.supportToken = null;
  mocks.portal.branding.mockResolvedValue({ name: 'Sample Tax Firm', portal_host_label: 'sample-firm' });
  mocks.portal.context.mockImplementation(async (linkId: number | null) => context(linkId === 12 ? businessLink : selfLink));
  mocks.portal.returns.mockResolvedValue([]);
  mocks.me.mockResolvedValue({ user: { id: 5 }, tax_portal_workspaces: [] });
});
afterEach(() => {
  cleanup();
  vi.useRealTimers();
});

describe('portal host and branding', () => {
  it('shows the firm’s name and an empty-return state before anything is published', async () => {
    renderPortal('/returns');
    expect(await screen.findByText('No returns to show yet')).toBeTruthy();
    expect(screen.getAllByText('Sample Tax Firm').length).toBeGreaterThan(0);
    expect(mocks.portal.branding).toHaveBeenCalledWith(HOST.host, expect.anything());
    // The acting profile goes into the URL so back and reload keep it.
    await waitFor(() => expect(currentLocation).toBe('/returns?profile=11'));
    expect(screen.getAllByRole('main')).toHaveLength(1);
  });

  it('stays closed when the host isn’t an open portal', async () => {
    mocks.portal.branding.mockResolvedValue(null);
    renderPortal('/returns');
    expect(await screen.findByText(/This page isn’t open/)).toBeTruthy();
    expect(mocks.portal.context).not.toHaveBeenCalled();
  });

  it('asks for a second sign-in step when the server requires it', async () => {
    mocks.portal.context.mockRejectedValue(new ApiError('Set up two-step sign-in', 403, undefined, { code: 'mfa_enrollment_required' }));
    renderPortal('/returns');
    expect(await screen.findByRole('heading', { name: 'Add your phone to protect your tax information' })).toBeTruthy();
  });

  it('explains a sign-in with no profile at this firm', async () => {
    mocks.portal.context.mockRejectedValue(new ApiError('Not found', 404, undefined, { error: 'Not found' }));
    renderPortal('/returns');
    expect(await screen.findByText(/This sign-in doesn’t have a tax profile with Sample Tax Firm yet/)).toBeTruthy();
  });
});

describe('profile and workspace switching', () => {
  it('switches between linked profiles and keeps the choice in the URL', async () => {
    renderPortal('/returns?profile=11');
    const select = await screen.findAllByLabelText('Taxes for');
    expect(within(select[0] as HTMLElement).getAllByRole('option').map((option) => option.textContent)).toEqual(['Your own taxes', 'Your business']);
    await userEvent.selectOptions(select[0], '12');
    await waitFor(() => expect(currentLocation).toBe('/returns?profile=12'));
    await waitFor(() => expect(mocks.portal.returns).toHaveBeenLastCalledWith(12, expect.anything()));
    expect(mocks.portal.context).toHaveBeenLastCalledWith(12);
  });

  it('opens the first available profile when the one in the URL is gone', async () => {
    mocks.portal.context.mockImplementation(async (linkId: number | null) => {
      if (linkId === 99) throw new ApiError('Not found', 404, undefined, {});
      return context(selfLink);
    });
    renderPortal('/returns?profile=99');
    expect(await screen.findByText(/That profile isn’t available anymore/)).toBeTruthy();
    await waitFor(() => expect(currentLocation).toBe('/returns?profile=11'));
  });

  it('clears the “profile isn’t available” notice once you pick another profile', async () => {
    mocks.portal.context.mockImplementation(async (linkId: number | null) => {
      if (linkId === 99) throw new ApiError('Not found', 404, undefined, {});
      return context(linkId === 12 ? businessLink : selfLink);
    });
    renderPortal('/returns?profile=99');
    expect(await screen.findByText(/That profile isn’t available anymore/)).toBeTruthy();
    await userEvent.selectOptions((await screen.findAllByLabelText('Taxes for'))[0], '12');
    await waitFor(() => expect(currentLocation).toBe('/returns?profile=12'));
    await screen.findByText('No returns to show yet');
    expect(screen.queryByText(/That profile isn’t available anymore/)).toBeNull();
  });

  it('never shows one taxpayer’s page under another’s URL, and stops an in-flight virus-check poll on a switch', async () => {
    let releaseBusiness!: () => void;
    mocks.portal.context.mockImplementation((linkId: number | null) => (linkId === 12
      ? new Promise((resolve) => { releaseBusiness = () => resolve(context(businessLink)); })
      : Promise.resolve(context(selfLink))));
    mocks.portal.getReturn.mockResolvedValue(quietReturn());
    const pollSignals: AbortSignal[] = [];
    mocks.portal.documents.mockImplementation((_link: number, _return: number, signal?: AbortSignal) => {
      if (mocks.portal.documents.mock.calls.length === 1) {
        return Promise.resolve({ documents: [clientFile({ id: 503, filename: 'self-only-w2.jpg', scan_status: 'pending', downloadable: false })], meta: { truncated: false } });
      }
      if (signal) pollSignals.push(signal);
      return new Promise(() => {});
    });

    vi.useFakeTimers({ shouldAdvanceTime: true });
    renderPortal('/returns/71?profile=11');
    expect(await screen.findByText('self-only-w2.jpg')).toBeTruthy();
    await act(async () => { await vi.advanceTimersByTimeAsync(SCAN_POLL_MS); });
    await waitFor(() => expect(pollSignals).toHaveLength(1));
    expect(pollSignals[0].aborted).toBe(false);

    await userEvent.selectOptions((await screen.findAllByLabelText('Taxes for'))[0], '12');
    await waitFor(() => expect(currentLocation).toBe('/returns?profile=12'));
    // Until profile 12 loads, nothing from profile 11 renders and nothing is read for it.
    expect(screen.getByText('Opening this profile')).toBeTruthy();
    expect(screen.queryByText('self-only-w2.jpg')).toBeNull();
    expect(pollSignals[0].aborted).toBe(true);
    const returnsCalls = mocks.portal.returns.mock.calls.length;

    await act(async () => { releaseBusiness(); });
    expect(await screen.findByText('No returns to show yet')).toBeTruthy();
    expect(mocks.portal.returns.mock.calls.slice(returnsCalls).every(([linkId]) => linkId === 12)).toBe(true);
    expect(mocks.portal.returns.mock.calls.slice(returnsCalls).length).toBeGreaterThan(0);
  });

  it('offers Payroll and other firms’ portals to a dual Payroll and tax sign-in', async () => {
    mocks.portal.context.mockResolvedValue(context(selfLink, [selfLink], 'client'));
    mocks.me.mockResolvedValue({
      user: { id: 5 },
      tax_portal_workspaces: [
        { organization_id: 1, organization_name: 'Sample Tax Firm', portal_url: 'https://sample-firm.portal.portal-base.example.test' },
        { organization_id: 2, organization_name: 'Other Sample Firm', portal_url: 'https://other-firm.portal.portal-base.example.test' },
      ],
    });
    renderPortal('/returns');
    const payroll = (await screen.findAllByRole('link', { name: 'Payroll' }))[0];
    expect(payroll.getAttribute('href')).toBe('https://payroll.example.test/app');
    const other = (await screen.findAllByRole('link', { name: 'Taxes with Other Sample Firm' }))[0];
    expect(other.getAttribute('href')).toBe('https://other-firm.portal.portal-base.example.test');
    expect(screen.queryByRole('link', { name: 'Taxes with Sample Tax Firm' })).toBeNull();
  });

  it('shows no switcher to a tax-only sign-in', async () => {
    renderPortal('/returns');
    await screen.findByText('No returns to show yet');
    expect(screen.queryByRole('link', { name: 'Payroll' })).toBeNull();
    expect(screen.queryByRole('navigation', { name: 'Switch workspace' })).toBeNull();
  });

  it('refuses a support (View-As) session without asking the server for taxpayer data', async () => {
    mocks.supportToken = 'x'.repeat(43);
    renderPortal('/returns');
    expect(await screen.findByText(/Support views can’t open a client’s tax pages/)).toBeTruthy();
    expect(mocks.portal.context).not.toHaveBeenCalled();
    expect(mocks.me).not.toHaveBeenCalled();
    expect(screen.queryByRole('link', { name: 'Payroll' })).toBeNull();
  });

  it('opens the phone menu from one toggle', async () => {
    renderPortal('/returns');
    const toggle = await screen.findByRole('button', { name: 'Menu' });
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    await userEvent.click(toggle);
    expect(toggle.getAttribute('aria-expanded')).toBe('true');
    expect(screen.getAllByRole('button', { name: 'Menu' })).toHaveLength(1);
  });
});

/** Opens one return's page with what the server says about it. */
async function openReturn(taxReturn: TaxPortalReturn, path = '/returns/71?profile=11') {
  mocks.portal.getReturn.mockResolvedValue(taxReturn);
  renderPortal(path);
  return screen.findByRole('heading', { level: 1, name: taxReturn.headline });
}

const fileInput = (form: HTMLElement) => form.querySelector<HTMLInputElement>('input[type=file]')!;
const sendForm = (name: string) => screen.getByRole('form', { name });

async function choose(form: HTMLElement, file: File) {
  await userEvent.upload(fileInput(form), file);
  return within(form).findByText(file.name);
}

describe('one return', () => {
  beforeEach(() => {
    mocks.portal.documents.mockResolvedValue({ documents: [clientFile(), clientFile({ id: 502, filename: 'sample-1099.pdf', scan_status: 'infected', downloadable: false, upload_source: 'portal', uploaded_by_you: true })], meta: { truncated: false } });
  });

  it('says where things stand first, then the four steps, and downloads only clean files', async () => {
    await openReturn(quietReturn({ office_words: 'We work on returns in the order they came in.' }));
    expect(screen.getByText('2026 tax return')).toBeTruthy();
    expect(screen.getByText(NOTHING_TO_DO)).toBeTruthy();
    expect(screen.getByText('We work on returns in the order they came in.')).toBeTruthy();
    const line = screen.getByRole('list', { name: 'Where your return is' });
    expect(within(line).getAllByRole('listitem').map((item) => item.textContent)).toEqual(['Papers, finished', 'Preparing, we’re here now', 'Signing, not yet', 'Done, not yet']);
    expect(line.querySelector('[aria-current="step"]')?.textContent).toContain('Preparing');
    expect(screen.queryByRole('list', { name: 'Papers we need' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Your other returns' })).toBeNull();

    const clean = (await screen.findByText('sample-w2.pdf')).closest('li') as HTMLElement;
    expect(within(clean).getByText(/From Sample Tax Firm, Dec 2/)).toBeTruthy();
    const infected = screen.getByText('sample-1099.pdf').closest('li') as HTMLElement;
    expect(within(infected).getByText('This file has a virus, so nobody can open it. Please send a clean copy.')).toBeTruthy();
    expect(within(infected).queryByRole('button')).toBeNull();

    mocks.portal.downloadLink.mockResolvedValue({ url: 'https://files.example.test/signed', disposition: 'attachment', expires_in: 60, expires_at: '' });
    const assign = vi.fn();
    vi.stubGlobal('location', { ...window.location, assign });
    await userEvent.click(within(clean).getByRole('button', { name: 'Download sample-w2.pdf' }));
    await waitFor(() => expect(assign).toHaveBeenCalledWith('https://files.example.test/signed'));
    expect(mocks.portal.downloadLink).toHaveBeenCalledWith(11, 71, 501);
    vi.unstubAllGlobals();
  });

  it('shows which letter it is, with no steps', async () => {
    await openReturn(quietReturn({ title: '2026 tax letter', letter_about: 'Missing page · IRS · dated Dec 1, 2026', letter: true, headline: 'We’re answering your letter', steps: null }));
    expect(screen.getByText('Missing page · IRS · dated Dec 1, 2026')).toBeTruthy();
    expect(screen.queryByRole('list', { name: 'Where your return is' })).toBeNull();
  });

  it('says a signature nobody had to give wasn’t needed', async () => {
    await openReturn(quietReturn({ finished: true, steps: steps('done').map((step) => (step.key === 'signing' ? { ...step, state: 'not_needed' as const } : step)) }));
    // In words anyone can see, not only ones that are read out.
    expect(screen.getByText('Not needed').className).not.toContain('sr-only');
    expect(screen.getByText('Signing').textContent).toBe('Signing, Not needed');
    expect(screen.getAllByText('finished').every((words) => words.className === 'sr-only')).toBe(true);
  });

  it('shows the bill the firm shared as its own fee, and nothing about money when it hasn’t', async () => {
    await openReturn(quietReturn());
    expect(screen.queryByRole('heading', { name: 'Your bill' })).toBeNull();
    expect(screen.queryByText(/owe|\$/)).toBeNull();
    cleanup();

    const bill = { status: 'partially_paid' as const, fee_cents: 40000, paid_cents: 25000, credit_cents: 0, overpaid_cents: 0, balance_cents: 15000, due_on: '2031-01-31', how_to_pay: 'Make checks payable to Sample Tax Firm.\n100 Example Road' };
    const shown = async (taxReturn: Partial<TaxPortalReturn>) => {
      await openReturn(quietReturn({ line: BILL_BELOW, ...taxReturn }));
      const text = (screen.getByRole('heading', { name: 'Your bill' }).closest('section') as HTMLElement).textContent;
      cleanup();
      return text;
    };
    expect(await shown({ bill })).toBe('Your billYou owe Sample Tax Firm$150.00This is our fee for preparing your return. It isn’t your tax. Please pay by Jan 31, 2031.'
      + 'The fee is $400.00, and you’ve paid $250.00.Make checks payable to Sample Tax Firm.\n100 Example Road');
    expect(await shown({ bill: { ...bill, credit_cents: 5000, balance_cents: 10000, how_to_pay: null, due_on: null }, fee_for: 'answering your letter', letter: true, steps: null }))
      .toBe('Your billYou owe Sample Tax Firm$100.00This is our fee for answering your letter. It isn’t your tax.'
        + 'The fee is $400.00, and you’ve paid $250.00 and we took off $50.00.Ask Sample Tax Firm how to pay. You can’t pay here.');
    expect(await shown({ bill, fee_for: 'your request for more time' })).toContain('This is our fee for your request for more time. It isn’t your tax.');
    expect(await shown({ bill: { ...bill, status: 'paid', paid_cents: 45000, overpaid_cents: 5000, balance_cents: 0, due_on: null, how_to_pay: null } }))
      .toBe('Your billPaid, thank you. Our fee was $400.00. You paid $50.00 extra.');
    expect(await shown({ bill: { status: 'waived' } })).toBe('Your billYou don’t owe Sample Tax Firm anything.');
  });

  it('offers no sending when the return takes no papers, and says where to bring them', async () => {
    await openReturn(askedReturn([asked()], { documents_enabled: false }));
    expect(screen.getByText('You can’t send papers here right now. Bring them to our office, or call us.')).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'W-2' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: /^Send/ })).toBeNull();
  });

  it('gives a view-only link the facts, says why once, and shows nothing it can’t use', async () => {
    mocks.portal.context.mockResolvedValue(context(viewOnlyLink, [viewOnlyLink]));
    await openReturn(askedReturn([asked({ file_problem: 'infected' })], { headline: 'We’re waiting for one paper' }), '/returns/71?profile=13');
    expect(screen.getByRole('heading', { name: 'W-2' })).toBeTruthy();
    expect(screen.getByText('The file sent for this has a virus in it, so we can’t open it.')).toBeTruthy();
    await screen.findByText('sample-1099.pdf');
    expect(screen.queryByText(/Please send/)).toBeNull();
    expect(screen.getAllByText(/Only the taxpayer can/)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /^Send/ })).toBeNull();
    expect(window.document.querySelector('input[type=file]')).toBeNull();
    expect(screen.queryByRole('link', { name: /Share with someone/ })).toBeNull();
    expect(screen.getByRole('link', { name: /^Sharing ?Who/ })).toBeTruthy();
  });

  it('leads to the other returns, sharing and settings', async () => {
    await openReturn(quietReturn({ other_returns_count: 2 }));
    const to = (name: RegExp) => screen.getByRole('link', { name }).getAttribute('href');
    expect(to(/Your other returns/)).toBe('/returns?all=1&profile=11');
    expect(to(/Share with someone/)).toBe('/consents/sign/portal_third_party_access?profile=11');
    expect(to(/^Sharing ?Who/)).toBe('/consents?profile=11');
    expect(within(screen.getByRole('list', { name: 'More' })).getByRole('link', { name: /Settings/ }).getAttribute('href')).toBe('/settings?profile=11');
  });
});

describe('sending a paper', () => {
  const photoId = asked({ id: 302, label: 'Photo ID', category: 'id', note: null, needed_by: null });

  beforeEach(() => {
    mocks.portal.documents.mockResolvedValue({ documents: [], meta: { truncated: false } });
  });

  it('sends the one paper we need from one button, then says it is in', async () => {
    await openReturn(askedReturn([asked()]));
    const card = within(screen.getByRole('list', { name: 'Papers we need' })).getByRole('listitem');
    expect(within(card).getByText('From Sample Employer')).toBeTruthy();
    expect(within(card).getByText(/^We need it by Jan 31/)).toBeTruthy();
    const form = sendForm('Send W-2');
    const click = vi.spyOn(fileInput(form), 'click');
    await userEvent.click(within(form).getByRole('button', { name: 'Send W-2' }));
    // The first tap opens the phone's own camera or files.
    expect(click).toHaveBeenCalledTimes(1);

    const file = pdf();
    await choose(form, file);
    expect(within(form).queryByLabelText('What is it?')).toBeNull();
    const received = asked({ status: 'received', received_at: '2026-12-12T00:00:00Z', document_id: 510 });
    mocks.portal.upload.mockResolvedValue({
      document: clientFile({ id: 510, filename: 'w2.pdf', scan_status: 'pending', downloadable: false, upload_source: 'portal', uploaded_by_you: true }),
      document_request: { outcome: 'received', request: received },
    });
    mocks.portal.getReturn.mockResolvedValue(askedReturn([received]));
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));

    expect(await screen.findByRole('heading', { level: 1, name: 'We have your papers' })).toBeTruthy();
    expect(mocks.portal.upload).toHaveBeenCalledWith(11, 71, { file, category: 'w2', description: undefined, request: { id: 301, ask_round: 1 } });
    expect(window.document.activeElement?.textContent).toBe('Thanks, we got “W-2”. If there’s a problem with the file, it will say so here.');
    expect(screen.queryByRole('list', { name: 'Papers we need' })).toBeNull();
    // The file is listed once, under what we asked for, and more can still be sent.
    const row = within(screen.getByRole('list', { name: 'Your papers' })).getByRole('listitem');
    expect(row.textContent).toContain('w2.pdf');
    expect(row.textContent).toMatch(/W-2 · Sent by you/);
    expect(screen.getByRole('button', { name: 'Send another paper' })).toBeTruthy();
  });

  it('takes a photo when nothing was named, and follows the virus check', async () => {
    await openReturn(clientReturn());
    expect(screen.queryByRole('button', { name: 'Send another paper' })).toBeNull();
    const form = sendForm('Send a paper');
    expect(fileInput(form).accept).toContain('image/jpeg');
    const photo = new File(['image'], 'photo-of-w2.jpg', { type: 'image/jpeg' });
    await choose(form, photo);
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    expect(await within(form).findByText('Choose what this is first.')).toBeTruthy();
    await userEvent.selectOptions(within(form).getByLabelText('What is it?'), 'w2');
    const pending = clientFile({ id: 503, filename: 'photo-of-w2.jpg', content_type: 'image/jpeg', scan_status: 'pending', downloadable: false, uploaded_by_you: true, upload_source: 'portal' });
    mocks.portal.upload.mockResolvedValue({ document: pending });
    mocks.portal.getReturn.mockResolvedValue(quietReturn({ headline: 'We got what you sent' }));
    mocks.portal.documents.mockResolvedValue({ documents: [{ ...pending, scan_status: 'clean', downloadable: true }], meta: { truncated: false } });

    vi.useFakeTimers({ shouldAdvanceTime: true });
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'We got what you sent' })).toBeTruthy();
    expect(screen.getByText('Thanks, we got “photo-of-w2.jpg”. If there’s a problem with the file, it will say so here.')).toBeTruthy();
    expect(mocks.portal.upload).toHaveBeenCalledWith(11, 71, { file: photo, category: 'w2', description: undefined });
    expect(screen.getByText(/We’re checking this file for viruses/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Download photo-of-w2.jpg' })).toBeNull();

    await act(async () => { await vi.advanceTimersByTimeAsync(SCAN_POLL_MS); });
    expect(await screen.findByRole('button', { name: 'Download photo-of-w2.jpg' })).toBeTruthy();
    expect(screen.getByText('photo-of-w2.jpg: ready to open.')).toBeTruthy();
  });

  it('brings the ask back when the virus check refuses the file', async () => {
    const pending = clientFile({ scan_status: 'pending', downloadable: false, upload_source: 'portal' });
    mocks.portal.documents.mockResolvedValueOnce({ documents: [pending], meta: { truncated: false } });
    vi.useFakeTimers({ shouldAdvanceTime: true });
    await openReturn(quietReturn({ headline: 'We got what you sent' }));
    expect(await screen.findByText(/We’re checking this file for viruses/)).toBeTruthy();

    mocks.portal.documents.mockResolvedValue({ documents: [{ ...pending, scan_status: 'infected' }], meta: { truncated: false } });
    mocks.portal.getReturn.mockResolvedValue(clientReturn());
    await act(async () => { await vi.advanceTimersByTimeAsync(SCAN_POLL_MS); });
    // On the file, and read out.
    expect(await screen.findAllByText(/This file has a virus, so nobody can open it/)).toHaveLength(2);
    expect(await screen.findByRole('heading', { level: 1, name: 'We need papers from you' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Send a paper' })).toBeTruthy();
  });

  it('refuses a file that is too big or empty before sending it, and says what to do', async () => {
    await openReturn(askedReturn([asked()]));
    const form = sendForm('Send W-2');
    const big = pdf('large-scan.pdf');
    Object.defineProperty(big, 'size', { value: 51 * 1024 * 1024 });
    await userEvent.upload(fileInput(form), big);
    expect(within(form).getByText('large-scan.pdf is too big (51.0 MB). Files can be up to 50 MB. Take a photo of it, or choose a smaller file.')).toBeTruthy();
    await userEvent.upload(fileInput(form), new File([], 'empty.pdf', { type: 'application/pdf' }));
    expect(within(form).getByText('empty.pdf is empty. Choose another file.')).toBeTruthy();
    expect(within(form).getByRole('button', { name: 'Send W-2' })).toBeTruthy();
    expect(mocks.portal.upload).not.toHaveBeenCalled();
  });

  it.each([
    [new ApiError('Off', 403, undefined, { code: 'documents_upload_disabled' }), 'You can’t send papers here right now, so nothing was sent. Bring it to our office instead.'],
    [new ApiError('Gone', 404, undefined, { code: 'document_request_not_found' }), 'Nothing was sent. We don’t need this any more. To send it anyway, use “Send another paper” below.'],
    [new ApiError('Busy', 503), 'We can’t take files for a moment, so nothing was sent. Try again in a few minutes.'],
  ])('keeps the chosen file and says what to do when it can’t be sent (%#)', async (error, words) => {
    await openReturn(askedReturn([asked()]));
    const form = sendForm('Send W-2');
    await choose(form, pdf());
    mocks.portal.upload.mockRejectedValue(error);
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    expect(await within(form).findByText(words)).toBeTruthy();
    expect(within(form).getByText('w2.pdf')).toBeTruthy();
    expect(within(form).getByRole<HTMLButtonElement>('button', { name: 'Send it' }).disabled).toBe(false);
  });

  it('asks for another file when the office can’t take the one that was sent', async () => {
    await openReturn(askedReturn([asked()]));
    const form = sendForm('Send W-2');
    await choose(form, pdf());
    mocks.portal.upload.mockRejectedValue(new ApiError('That kind of file can’t be used', 422, undefined, { code: 'tax_document_file_invalid' }));
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    expect(await within(form).findByText('That kind of file can’t be used. Nothing was sent. Choose a PDF or take a photo.')).toBeTruthy();
    expect(within(form).queryByRole('button', { name: 'Send it' })).toBeNull();
    expect(window.document.activeElement).toBe(within(form).getByRole('button', { name: 'Send W-2' }));
  });

  it('says why something is needed again', async () => {
    await openReturn(askedReturn([asked({ ask_again_reason: 'the picture was blurry', ask_round: 2 }), { ...photoId, file_problem: 'infected' }]));
    expect(screen.getByText('We need this again: the picture was blurry')).toBeTruthy();
    expect(screen.getByText('The file sent for this has a virus in it, so we can’t open it. Please send a clean copy.')).toBeTruthy();
    expect(screen.getAllByRole('button', { name: /^Send (W-2|Photo ID)$/ })).toHaveLength(2);
  });

  it.each([
    ['asked_again', /asked for “W-2” again while you were sending it/],
    ['not_needed', /We don’t need “W-2” any more/],
    ['already_received', /We already had “W-2”/],
  ] as const)('explains a file that crossed with a change by staff (%s)', async (outcome, words) => {
    await openReturn(askedReturn([asked()]));
    const form = sendForm('Send W-2');
    await choose(form, pdf());
    // What the server has now: cancelled is off the list, asked again is on it, already in shows as received.
    const now = { asked_again: [asked({ ask_round: 2 })], not_needed: [], already_received: [asked({ status: 'received', received_at: '2026-12-12T00:00:00Z' })] }[outcome];
    mocks.portal.getReturn.mockResolvedValue(askedReturn(now, now.length === 0 ? { headline: 'We don’t need any papers right now' } : {}));
    mocks.portal.upload.mockResolvedValue({ document: clientFile({ id: 511, filename: 'w2.pdf' }), document_request: { outcome, request: now[0] ?? null } });
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    await waitFor(() => expect(mocks.portal.getReturn).toHaveBeenCalledTimes(2));
    if (outcome !== 'asked_again') await waitFor(() => expect(screen.queryByRole('list', { name: 'Papers we need' })).toBeNull());
    expect(await screen.findByText(words)).toBeTruthy();
    expect(window.document.activeElement?.textContent).toMatch(words);
    expect(screen.getByText(words).className).toContain('warning');
    expect(screen.queryByText(/Thanks, we got “/)).toBeNull();
  });

  it('never sends a file chosen before staff asked again as the answer to the new ask', async () => {
    await openReturn(askedReturn([asked()]));
    const form = sendForm('Send W-2');
    const old = pdf('blurry.pdf');
    await choose(form, old);

    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked({ ask_round: 2, ask_again_reason: 'the picture was blurry' })]));
    act(() => { window.document.dispatchEvent(new Event('visibilitychange')); });
    expect(await screen.findByText('We need this again: the picture was blurry')).toBeTruthy();
    expect(within(form).queryByText('blurry.pdf')).toBeNull();
    expect(within(form).getByText('We asked for this again after you chose a file. Check what we need, then choose the file to send.')).toBeTruthy();
    expect(within(form).queryByRole('button', { name: 'Send it' })).toBeNull();

    // The same file can still be chosen on purpose, and answers the new ask.
    await userEvent.click(within(form).getByRole('button', { name: 'Send W-2' }));
    await choose(form, old);
    mocks.portal.upload.mockResolvedValue({ document: clientFile({ id: 513, filename: 'blurry.pdf' }), document_request: { outcome: 'received', request: asked({ ask_round: 2, status: 'received' }) } });
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    await waitFor(() => expect(mocks.portal.upload).toHaveBeenCalledWith(11, 71, expect.objectContaining({ file: old, request: { id: 301, ask_round: 2 } })));
  });

  it('keeps the chosen file, and the page where it was, when the phone comes back from its camera', async () => {
    await openReturn(askedReturn([asked()]));
    const form = sendForm('Send W-2');
    await choose(form, pdf('photo.jpg'));
    act(() => { window.document.dispatchEvent(new Event('visibilitychange')); });
    await waitFor(() => expect(mocks.portal.getReturn).toHaveBeenCalledTimes(2));
    // The same form, not a fresh one behind a loading screen.
    expect(sendForm('Send W-2')).toBe(form);
    expect(within(form).getByText('photo.jpg')).toBeTruthy();
  });

  it('keeps an upload on the page until it settles, so its answer or problem is never lost', async () => {
    let fail: (reason: unknown) => void = () => undefined;
    mocks.portal.upload.mockImplementation(() => new Promise((_resolve, reject) => { fail = reject; }));
    await openReturn(askedReturn([asked(), photoId]));
    const form = sendForm('Send W-2');
    await choose(form, pdf());
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    expect(within(form).getByText('Sending your file. Keep this page open until it’s done.')).toBeTruthy();
    const other = screen.getByRole<HTMLButtonElement>('button', { name: 'Send Photo ID' });
    expect(other.disabled).toBe(true);

    // Staff take it off meanwhile: its card stays until the file has settled.
    mocks.portal.getReturn.mockResolvedValue(askedReturn([photoId]));
    act(() => { window.document.dispatchEvent(new Event('visibilitychange')); });
    expect(await screen.findByRole('heading', { level: 1, name: 'We need one paper from you' })).toBeTruthy();
    expect(sendForm('Send W-2')).toBe(form);
    act(() => fail(new ApiError('Service unavailable', 503)));
    await waitFor(() => expect(other.disabled).toBe(false));
    // The card is gone, and what happened to the file is still said, with no advice to send it again.
    expect(screen.queryByRole('form', { name: 'Send W-2' })).toBeNull();
    expect(screen.getByText('We can’t take files for a moment, so nothing was sent. We don’t need “W-2” any more.')).toBeTruthy();
    expect(window.document.activeElement?.textContent).toContain('We don’t need “W-2” any more.');
    await choose(sendForm('Send Photo ID'), pdf('id.pdf'));
    expect(screen.queryByText(/We don’t need “W-2” any more/)).toBeNull();
  });

  it('says what became of a file when staff already had the paper by the time it failed', async () => {
    await openReturn(askedReturn([asked()]));
    const form = sendForm('Send W-2');
    await choose(form, pdf());
    mocks.portal.upload.mockRejectedValue(new ApiError('Service unavailable', 503));
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    expect(await within(form).findByText('We can’t take files for a moment, so nothing was sent. Try again in a few minutes.')).toBeTruthy();
    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked({ status: 'received', on_paper: true, received_at: '2026-12-12T00:00:00Z' })]));
    act(() => { window.document.dispatchEvent(new Event('visibilitychange')); });
    expect(await screen.findByText('We can’t take files for a moment, so nothing was sent. We already have “W-2”.')).toBeTruthy();
  });

  /** The client comes back to the page and the server says something new. */
  const comeBack = (taxReturn: TaxPortalReturn) => {
    mocks.portal.getReturn.mockResolvedValue(taxReturn);
    act(() => { window.document.dispatchEvent(new Event('visibilitychange')); });
    return screen.findByRole('heading', { level: 1, name: taxReturn.headline });
  };
  const busy503 = new ApiError('Service unavailable', 503);

  it('has one form for any paper, which moves to where it is wanted only when it has no file in it', async () => {
    const forAny = () => screen.queryAllByRole('form', { name: /^Send (a|another) paper$/ });
    await openReturn(quietReturn());
    const form = await screen.findByRole('form', { name: 'Send another paper' });
    await choose(form, pdf('spare.pdf'));
    await comeBack(clientReturn());
    expect(forAny()).toEqual([form]);
    expect(within(form).getByText('spare.pdf')).toBeTruthy();

    // Still there while it is sent, whatever we need by then.
    let fail: (reason: unknown) => void = () => undefined;
    mocks.portal.upload.mockImplementation(() => new Promise((_resolve, reject) => { fail = reject; }));
    await userEvent.selectOptions(within(form).getByLabelText('What is it?'), 'w2');
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    await comeBack(askedReturn([asked()]));
    await comeBack(clientReturn());
    expect(forAny()).toEqual([form]);

    // Refused, it has no file any more, so an error alone doesn't keep it there. The error goes along.
    act(() => fail(new ApiError('That kind of file can’t be used', 422, undefined, { code: 'tax_document_file_invalid' })));
    await waitFor(() => expect(forAny()).toEqual([sendForm('Send a paper')]));
    expect(within(sendForm('Send a paper')).getByText(/That kind of file can’t be used/)).toBeTruthy();
    expect(screen.getAllByText(/That kind of file can’t be used/)).toHaveLength(1);
  });

  it('takes the form away when sending is turned off before the file was sent, and says so', async () => {
    await openReturn(quietReturn());
    await choose(await screen.findByRole('form', { name: 'Send another paper' }), pdf('spare.pdf'));
    await comeBack(quietReturn({ headline: 'We’re finishing your return', documents_enabled: false }));
    expect(screen.queryByRole('form')).toBeNull();
    expect(screen.getByText('You can’t send papers here right now.')).toBeTruthy();
  });

  it('locks every other form, and its note, while a file is on its way', async () => {
    await openReturn(askedReturn([asked()]));
    const card = sendForm('Send W-2');
    await choose(card, pdf());
    await userEvent.click(within(card).getByText('Add a note'));
    const more = await screen.findByRole('form', { name: 'Send another paper' });
    await choose(more, pdf('spare.pdf'));
    await userEvent.selectOptions(within(more).getByLabelText('What is it?'), 'id');
    let fail: (reason: unknown) => void = () => undefined;
    mocks.portal.upload.mockImplementation(() => new Promise((_resolve, reject) => { fail = reject; }));
    await userEvent.click(within(more).getByRole('button', { name: 'Send it' }));
    const controls = () => [within(card).getByLabelText<HTMLInputElement>('Note for our office'), ...within(card).getAllByRole<HTMLButtonElement>('button')];
    expect(controls()).toHaveLength(3);
    expect(controls().map((control) => control.disabled)).toEqual([true, true, true]);
    act(() => fail(busy503));
    await waitFor(() => expect(controls().map((control) => control.disabled)).toEqual([false, false, false]));
  });

  it('never takes the focus from where the client has gone since', async () => {
    let finish: (result: unknown) => void = () => undefined;
    mocks.portal.upload.mockImplementation(() => new Promise((resolve) => { finish = resolve; }));
    await openReturn(askedReturn([asked()]));
    const form = sendForm('Send W-2');
    await choose(form, pdf());
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    const elsewhere = screen.getByRole('link', { name: /^Sharing ?Who/ });
    elsewhere.focus();
    const received = asked({ status: 'received', document_id: 530 });
    mocks.portal.getReturn.mockResolvedValue(askedReturn([received]));
    await act(async () => { finish({ document: clientFile({ id: 530, filename: 'w2.pdf' }), document_request: { outcome: 'received', request: received } }); });
    expect(await screen.findByText(/^Thanks, we got “W-2”/)).toBeTruthy();
    expect(window.document.activeElement).toBe(elsewhere);
  });

  it('forgets a file that wasn’t sent once another is chosen anywhere on the page', async () => {
    await openReturn(askedReturn([asked(), photoId]));
    const card = sendForm('Send W-2');
    await choose(card, pdf());
    mocks.portal.upload.mockRejectedValue(busy503);
    await userEvent.click(within(card).getByRole('button', { name: 'Send it' }));
    expect(await within(card).findByText(/nothing was sent/)).toBeTruthy();
    await choose(await screen.findByRole('form', { name: 'Send another paper' }), pdf('spare.pdf'));
    expect(screen.queryByText(/nothing was sent/)).toBeNull();
    await comeBack(askedReturn([photoId]));
    await waitFor(() => expect(screen.queryByRole('form', { name: 'Send W-2' })).toBeNull());
    expect(screen.queryByText(/nothing was sent/)).toBeNull();
  });

  it('forgets why a file wasn’t sent once it is sent again', async () => {
    await openReturn(askedReturn([asked()]));
    const card = sendForm('Send W-2');
    await choose(card, pdf());
    mocks.portal.upload.mockRejectedValueOnce(busy503);
    await userEvent.click(within(card).getByRole('button', { name: 'Send it' }));
    expect(await within(card).findByText(/nothing was sent/)).toBeTruthy();
    const received = asked({ status: 'received', document_id: 531 });
    mocks.portal.upload.mockResolvedValue({ document: clientFile({ id: 531, filename: 'w2.pdf' }), document_request: { outcome: 'received', request: received } });
    mocks.portal.getReturn.mockResolvedValue(askedReturn([received]));
    await userEvent.click(within(card).getByRole('button', { name: 'Send it' }));
    expect(await screen.findByText(/^Thanks, we got “W-2”/)).toBeTruthy();
    // The thank-you goes when the next file is chosen, and the old problem doesn't come back in its place.
    await choose(await screen.findByRole('form', { name: 'Send another paper' }), pdf('spare.pdf'));
    expect(screen.queryByText(/Thanks, we got|nothing was sent/)).toBeNull();
  });

  it('sends a note only with the file it was typed for', async () => {
    await openReturn(askedReturn([asked()]));
    const form = sendForm('Send W-2');
    const typeNote = async (words: string) => {
      const note = within(form).getByLabelText<HTMLInputElement>('Note for our office');
      if (!note.closest('details')!.open) await userEvent.click(within(form).getByText('Add a note'));
      await userEvent.type(note, words);
    };
    const note = () => within(form).getByLabelText<HTMLInputElement>('Note for our office').value;
    await choose(form, pdf('first.pdf'));
    await typeNote('About the first one');
    await choose(form, pdf('second.pdf'));
    expect(note()).toBe('');

    // Refused by the office's check.
    await typeNote('About the second one');
    mocks.portal.upload.mockRejectedValueOnce(new ApiError('That kind of file can’t be used', 422, undefined, { code: 'tax_document_file_invalid' }));
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    await within(form).findByText(/That kind of file can’t be used/);
    await choose(form, pdf('third.pdf'));
    expect(note()).toBe('');

    // Dropped because we asked again.
    await typeNote('About the third one');
    await comeBack(askedReturn([asked({ ask_round: 2, ask_again_reason: 'the picture was blurry' })]));
    await waitFor(() => expect(within(form).queryByText('third.pdf')).toBeNull());
    await choose(form, pdf('fourth.pdf'));
    expect(note()).toBe('');
    mocks.portal.upload.mockResolvedValue({ document: clientFile({ id: 532 }), document_request: { outcome: 'received', request: asked({ status: 'received', ask_round: 2 }) } });
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    await waitFor(() => expect(mocks.portal.upload).toHaveBeenLastCalledWith(11, 71, expect.objectContaining({ description: undefined })));
  });

  it.each([
    ['Send a paper', clientReturn(), quietReturn({ headline: 'We got what you sent' }), clientReturn()],
    ['Send another paper', quietReturn(), quietReturn(), quietReturn()],
  ])('stops saying thank you once the virus check refuses the file (%s)', async (name, before, after, then) => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    await openReturn(before);
    const form = await screen.findByRole('form', { name });
    await choose(form, pdf());
    await userEvent.selectOptions(within(form).getByLabelText('What is it?'), 'w2');
    const pending = clientFile({ id: 520, filename: 'w2.pdf', scan_status: 'pending', downloadable: false, upload_source: 'portal', uploaded_by_you: true });
    mocks.portal.upload.mockResolvedValue({ document: pending });
    mocks.portal.getReturn.mockResolvedValue(after);
    mocks.portal.documents.mockResolvedValue({ documents: [{ ...pending, scan_status: 'infected' }], meta: { truncated: false } });
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    expect(await screen.findByText(/^Thanks, we got “w2.pdf”/)).toBeTruthy();
    mocks.portal.getReturn.mockResolvedValue(then);
    await act(async () => { await vi.advanceTimersByTimeAsync(SCAN_POLL_MS); });
    expect(await screen.findByText('This file has a virus, so nobody can open it. Please send a clean copy.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByText(/Thanks, we got/)).toBeNull());
  });

  it('says thank you for each file, and stops when another is chosen', async () => {
    await openReturn(quietReturn());
    const form = await screen.findByRole('form', { name: 'Send another paper' });
    const send = async (id: number) => {
      await choose(form, pdf('photo.pdf'));
      expect(screen.queryByText(/Thanks, we got/)).toBeNull();
      await userEvent.selectOptions(within(form).getByLabelText('What is it?'), 'w2');
      mocks.portal.upload.mockResolvedValue({ document: clientFile({ id, filename: 'photo.pdf' }) });
      await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
      await waitFor(() => expect(window.document.activeElement?.textContent).toMatch(/^Thanks, we got “photo.pdf”/));
    };
    await send(521);
    // A second file with the same name is said, and takes the focus, all over again.
    await send(522);
  });

  it('warns when a file sent from “Send another paper” was for something that had changed', async () => {
    await openReturn(askedReturn([asked()]));
    const form = await screen.findByRole('form', { name: 'Send another paper' });
    await choose(form, pdf());
    await userEvent.selectOptions(within(form).getByLabelText('What is it?'), 'W-2');
    mocks.portal.upload.mockResolvedValue({ document: clientFile({ id: 523, filename: 'w2.pdf' }), document_request: { outcome: 'not_needed', request: null } });
    mocks.portal.getReturn.mockResolvedValue(askedReturn([]));
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    expect((await screen.findByText(/We don’t need “W-2” any more/)).className).toContain('warning');
  });

  it('lets them add a note to a paper we asked for, without asking for one', async () => {
    await openReturn(askedReturn([asked()]));
    const form = sendForm('Send W-2');
    expect(within(form).queryByText('Add a note')).toBeNull();
    await choose(form, pdf());
    const fold = within(form).getByText('Add a note').closest('details') as HTMLDetailsElement;
    expect(fold.open).toBe(false);
    await userEvent.click(within(form).getByText('Add a note'));
    await userEvent.type(within(form).getByLabelText('Note for our office'), 'My second job');
    mocks.portal.upload.mockResolvedValue({ document: clientFile({ id: 524, filename: 'w2.pdf' }), document_request: { outcome: 'received', request: asked({ status: 'received', document_id: 524 }) } });
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    await waitFor(() => expect(mocks.portal.upload).toHaveBeenCalledWith(11, 71, expect.objectContaining({ description: 'My second job', request: { id: 301, ask_round: 1 } })));
  });

  it('offers what was asked for first when sending another paper', async () => {
    mocks.portal.upload.mockResolvedValue({ document: clientFile({ id: 512, filename: 'id.jpg' }), document_request: { outcome: 'received', request: { ...photoId, status: 'received' } } });
    await openReturn(askedReturn([asked(), photoId]));
    const form = await screen.findByRole('form', { name: 'Send another paper' });
    const file = new File(['image'], 'id.jpg', { type: 'image/jpeg' });
    await choose(form, file);
    const select = within(form).getByLabelText('What is it?');
    await userEvent.selectOptions(select, within(within(select).getByRole('group', { name: 'What we asked for' })).getByRole('option', { name: 'Photo ID' }));
    await userEvent.type(within(form).getByLabelText('Note for our office'), 'Front side');
    await userEvent.click(within(form).getByRole('button', { name: 'Send it' }));
    await waitFor(() => expect(mocks.portal.upload).toHaveBeenCalledWith(11, 71, { file, category: 'id', description: 'Front side', request: { id: 302, ask_round: 1 } }));
  });

  it('looks again when the client comes back to the page', async () => {
    await openReturn(askedReturn([asked({ status: 'received', received_at: '2026-12-12T00:00:00Z', on_paper: true })]));
    expect(within(await screen.findByRole('list', { name: 'Your papers' })).getByText(/^We got it on paper Dec 12/)).toBeTruthy();
    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked({ ask_round: 2, ask_again_reason: 'page 2 is missing' })]));
    act(() => { window.document.dispatchEvent(new Event('visibilitychange')); });
    expect(await screen.findByText('We need this again: page 2 is missing')).toBeTruthy();
    expect(screen.queryByText(new RegExp(NOTHING_TO_DO))).toBeNull();
  });
});

describe('the list of returns', () => {
  const needing = askedReturn([asked()], { id: 72, title: '2025 tax return' });
  const done = quietReturn({ id: 73, title: '2024 tax return', headline: 'Your 2024 return is finished', finished: true, steps: steps('done') });
  const due = { status: 'due' as const, fee_cents: 15000, paid_cents: 0, credit_cents: 0, overpaid_cents: 0, balance_cents: 15000, due_on: null, how_to_pay: null };

  beforeEach(() => {
    mocks.portal.documents.mockResolvedValue({ documents: [], meta: { truncated: false } });
  });

  it('puts what needs something first, with the same words as its page, and folds the finished ones', async () => {
    mocks.portal.returns.mockResolvedValue([quietReturn({ bill: due }), needing, done]);
    renderPortal('/returns?profile=11');
    const open = await screen.findByRole('list', { name: 'Returns we’re working on' });
    expect(within(open).getAllByRole('link').map((item) => item.textContent)).toEqual([
      '2025 tax returnWe need one paper from you', '2026 tax returnWe’re preparing your returnYou owe Sample Tax Firm $150.00',
    ]);
    const finished = screen.getByText('Finished (1)').closest('details') as HTMLDetailsElement;
    expect(finished.open).toBe(false);
    expect(within(finished).getByText('Your 2024 return is finished')).toBeTruthy();
  });

  it('opens the one return still open, and shows the list when asked for', async () => {
    mocks.portal.returns.mockResolvedValue([needing, done]);
    mocks.portal.getReturn.mockResolvedValue({ ...needing, other_returns_count: 1 });
    renderPortal('/returns?profile=11');
    await waitFor(() => expect(currentLocation).toBe('/returns/72?profile=11'));
    await userEvent.click(await screen.findByRole('link', { name: 'Your other returns' }));
    expect(await screen.findByText('Finished (1)')).toBeTruthy();
    expect(currentLocation).toBe('/returns?all=1&profile=11');
  });

  it('opens the finished ones when that is all there is', async () => {
    mocks.portal.returns.mockResolvedValue([done]);
    renderPortal('/returns?profile=11');
    expect(((await screen.findByText('Finished (1)')).closest('details') as HTMLDetailsElement).open).toBe(true);
    expect(screen.getByText(NOTHING_TO_DO)).toBeTruthy();
  });
});

describe('consents and account links', () => {
  beforeEach(() => {
    mocks.portal.consents.mockResolvedValue({
      consents: [{
        id: 31, consent_kind: 'use', purpose_key: 'payroll_entity_link', tax_year: null, tax_return_id: null, recipient_name: null,
        disclosure_version: '2026.1', disclosure_text_sha256: 'b'.repeat(64), signature_method: 'portal_esign', signer_name: 'Sample Taxpayer',
        signed_by_you: true, granted_at: '2026-12-03T00:00:00Z', expires_at: '2027-12-03T00:00:00Z', copy_delivered_at: '2026-12-03T00:00:00Z',
        copy_delivery_channel: 'portal', status: 'active', revoked_at: null, can_sign: false, can_revoke: true,
      }],
      consent_forms: [consentForm],
    });
    mocks.portal.accountLinks.mockResolvedValue({
      can_manage_links: true,
      links: [
        { id: 11, relationship: 'self', authorization_basis: 'self', status: 'active', email: 's***r@example.test', current: true, invited_at: '2026-12-01T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-01T00:00:00Z', revoked_at: null, can_revoke: true },
        { id: 14, relationship: 'spouse', authorization_basis: 'form_8821', status: 'active', email: 'p***r@example.test', current: false, invited_at: '2026-12-01T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-02T00:00:00Z', revoked_at: null, can_revoke: true },
      ],
    });
  });

  it('signs a consent with the full text at 12 points or larger and an unticked box', async () => {
    mocks.portal.signConsent.mockResolvedValue({ id: 32 });
    mocks.portal.consent.mockResolvedValue({ id: 32, purpose_key: 'portal_third_party_access', status: 'active' });
    renderPortal('/consents?profile=11');
    // Who can see the taxes now comes first, with the way to let someone else in.
    const now = await screen.findByRole('region', { name: 'Who can see your taxes' });
    expect(screen.getAllByRole('heading', { level: 2 })[0]).toBe(within(now).getByRole('heading'));
    await userEvent.click(within(now).getByRole('link', { name: 'Share with someone' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Share with someone' })).toBeTruthy();
    expect(within(screen.getByRole('list', { name: 'What happens' })).getAllByRole('listitem').length).toBeGreaterThan(1);

    const text = await screen.findByTestId('consent-text');
    expect(text.textContent).toBe(consentForm.preview_text);
    // 12pt is 16px; jsdom reports it in pixels.
    expect(text.style.fontSize).toMatch(/^max\(1rem, (12pt|16px)\)$/);
    const box = screen.getByRole('checkbox', { name: /I have read this consent and I agree to it/ }) as HTMLInputElement;
    expect(box.checked).toBe(false);
    expect(screen.getByRole('button', { name: 'Don’t sign' })).toBeTruthy();

    await userEvent.click(screen.getByRole('button', { name: 'Sign consent' }));
    expect(screen.getByText('Type your full name to sign.')).toBeTruthy();
    expect(screen.getByText('Tick the box to show you agree, or choose Don’t sign.')).toBeTruthy();
    expect(mocks.portal.signConsent).not.toHaveBeenCalled();
    // The first thing that needs fixing has the cursor, and the signature stays after the form's own words.
    expect(document.activeElement).toBe(screen.getByLabelText('Their full name'));
    expect(text.compareDocumentPosition(screen.getByLabelText('Type your full name to sign'))).toBe(Node.DOCUMENT_POSITION_FOLLOWING);

    expect(screen.getByText('Enter their email, for example name@example.com.')).toBeTruthy();
    expect(screen.getByText('Choose how they’re related to you.')).toBeTruthy();
    await userEvent.type(screen.getByLabelText('Their full name'), 'Sample Helper');
    await userEvent.type(screen.getByLabelText('Their email'), 'sample.helper@example.test');
    await userEvent.selectOptions(screen.getByLabelText('How are they related to you?'), 'Son or daughter');
    await userEvent.type(screen.getByLabelText('Type your full name to sign'), 'Sample Taxpayer');
    await userEvent.click(box);
    await userEvent.click(screen.getByRole('button', { name: 'Sign consent' }));
    await waitFor(() => expect(mocks.portal.signConsent).toHaveBeenCalledWith(11, 'portal_third_party_access', {
      typed_signature_name: 'Sample Taxpayer', affirmative_consent: true, disclosure_version: '2026.1', template_sha256: 'a'.repeat(64),
      recipient_name: 'Sample Helper', recipient_email: 'sample.helper@example.test', recipient_relationship: 'child',
    }));
    await waitFor(() => expect(currentLocation).toBe('/consents/32?signed=share&profile=11'));
    expect(await screen.findByText(/Sample Tax Firm will invite the person you named/)).toBeTruthy();
  });

  it('lists only who can see the taxes now, and puts everybody else under their own heading', async () => {
    const access = await mocks.portal.accountLinks();
    const other = { ...access.links[1], can_revoke: true };
    const asked = { email: 'sample.son@example.test', relationship: 'child', consent_id: 32, requested_at: '2026-12-04T00:00:00Z' };
    mocks.portal.accountLinks.mockResolvedValue({
      can_manage_links: true,
      links: [
        // The taxpayer's own link can have no basis written down.
        { ...access.links[0], access: 'now', authorization_basis: null }, { ...other, access: 'now', email: 'now@example.test' },
        { ...other, id: 15, access: 'waiting', status: 'invited', email: 'waiting@example.test', accepted_at: null, invite_expires_at: '2026-12-20T00:00:00Z' },
        { ...other, id: 16, access: 'expired', status: 'invited', email: 'expired@example.test', accepted_at: null, invite_expires_at: '2026-12-02T00:00:00Z' },
        // Still marked active, but the consent it rested on ended.
        { ...other, id: 17, access: 'ended', authorization_basis: 'sec_7216_disclosure_consent', email: 'consent.ended@example.test' },
        { ...other, id: 18, access: 'ended', status: 'revoked', email: 'stopped@example.test', revoked_at: '2026-12-05T00:00:00Z', can_revoke: false },
      ],
      share_requests: [
        { ...asked, id: 1, person_name: 'Sample Son', status: 'waiting' }, { ...asked, id: 2, person_name: 'Sample Neighbor', status: 'dismissed' },
        { ...asked, id: 3, person_name: 'Already Invited', status: 'invited' },
      ],
    });
    renderPortal('/consents?profile=11');
    const under = (name: string) => within(screen.getByRole('region', { name })).getAllByRole('listitem').map((item) => item.textContent);
    await screen.findByRole('region', { name: 'Who can see your taxes' });
    expect(under('Who can see your taxes')).toEqual([expect.stringMatching(/^Yous\*\*\*r@example.test/), expect.stringContaining('now@example.test')]);
    expect(under('Waiting. They can’t see anything yet')).toEqual([expect.stringContaining('Waiting for Sample Tax Firm to invite them'), expect.stringContaining('waiting@example.test')]);
    expect(under('Invitations that ran out')).toEqual([expect.stringContaining('expired@example.test')]);
    expect(under('Not invited')).toEqual([expect.stringContaining('Sample Neighbor')]);
    expect(under('Access that ended')).toEqual([expect.stringContaining('consent.ended@example.test'), expect.stringContaining('stopped@example.test')]);
    expect(screen.queryByText(/Already Invited/)).toBeNull();
    expect(document.body.textContent).not.toContain('undefined');
    expect(screen.getByRole('heading', { name: 'What you’ve signed' })).toBeTruthy();
  });

  it.each([['a spouse', 'spouse', 'joint_return_spouse'], ['a view-only person', 'parent', 'form_8821']] as const)('tells %s the list shows only them, and who signed', async (_, relationship, authorization_basis) => {
    const mine = { ...viewOnlyLink, relationship, authorization_basis };
    const { consents } = await mocks.portal.consents();
    mocks.portal.context.mockResolvedValue(context(mine, [mine]));
    mocks.portal.consents.mockResolvedValue({
      consents: [{ ...consents[0], signed_by_you: false }, { ...consents[0], id: 32, signer_name: 'Sample Partner', signed_by_you: relationship === 'spouse' }], consent_forms: [],
    });
    mocks.portal.accountLinks.mockResolvedValue({ can_manage_links: false, links: [
      { id: 13, relationship, authorization_basis, status: 'active', access: 'now', email: 'p***t@example.test', current: true, invited_at: '2026-12-01T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-01T00:00:00Z', revoked_at: null, can_revoke: false },
    ] });
    renderPortal('/consents?profile=13');
    const own = await screen.findByRole('region', { name: 'Your own access' });
    expect(within(own).getByText(/This shows only you\. Other people may see these taxes too/)).toBeTruthy();
    expect(screen.queryByRole('heading', { name: /Who can see/ })).toBeNull();
    expect(screen.queryByText(/you’ve signed/i)).toBeNull();
    const signed = within(screen.getByRole('region', { name: 'What was signed for these taxes' })).getAllByRole('listitem').map((item) => item.textContent);
    expect(signed).toEqual([expect.stringContaining('Signed by Sample Taxpayer'), expect.stringContaining(relationship === 'spouse' ? 'Signed by you' : 'Signed by Sample Partner')]);
  });

  it('says beside the form that the signed copy names the year and the person, and leaves the form’s own words alone', async () => {
    mocks.portal.consents.mockResolvedValue({ consents: [], consent_forms: [{ ...consentForm, scope: 'client_or_year' }] });
    renderPortal('/consents/sign/portal_third_party_access?profile=11');
    const text = await screen.findByTestId('consent-text');
    expect(screen.getByText(/Your signed copy will name the person from step 1\./)).toBeTruthy();
    await userEvent.type(screen.getByLabelText('Their full name'), 'Sample Helper');
    await userEvent.click(screen.getByRole('radio', { name: 'One tax year' }));
    await userEvent.type(screen.getByLabelText('Tax year'), '2026');
    expect(screen.getByText(/Your signed copy will name Sample Helper and tax year 2026 only\./)).toBeTruthy();
    expect(text.textContent).toBe(consentForm.preview_text);
  });

  it('ends a non-self link’s access after confirming, and never offers it on the taxpayer’s own link', async () => {
    mocks.portal.revokeAccountLink.mockResolvedValue({
      id: 14, relationship: 'spouse', authorization_basis: 'form_8821', status: 'revoked', email: 'p***r@example.test', current: false,
      invited_at: '2026-12-01T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-02T00:00:00Z', revoked_at: '2026-12-05T00:00:00Z', can_revoke: false,
    });
    renderPortal('/consents?profile=11');
    const own = (await screen.findByText('You')).closest('li') as HTMLElement;
    // Even if the server said so, the taxpayer's own link never offers to end itself.
    expect(within(own).queryByRole('button', { name: 'End access' })).toBeNull();
    const spouse = screen.getByText('Spouse').closest('li') as HTMLElement;
    await userEvent.click(within(spouse).getByRole('button', { name: 'End access' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.click(within(dialog).getByRole('button', { name: 'End access' }));
    await waitFor(() => expect(mocks.portal.revokeAccountLink).toHaveBeenCalledWith(11, 14, undefined));
    expect(await screen.findByText(/Access ended for spouse/)).toBeTruthy();
  });

  it('shows a view-only link its consents with no sign, revoke or access controls', async () => {
    mocks.portal.context.mockResolvedValue(context(viewOnlyLink, [viewOnlyLink]));
    mocks.portal.consents.mockResolvedValue({ consents: [], consent_forms: [{ ...consentForm, can_sign: false }] });
    mocks.portal.accountLinks.mockResolvedValue({ can_manage_links: false, links: [
      { id: 13, relationship: 'parent', authorization_basis: 'form_8821', status: 'active', email: 'p***t@example.test', current: true, invited_at: '2026-12-01T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-01T00:00:00Z', revoked_at: null, can_revoke: false },
    ] });
    renderPortal('/consents?profile=13');
    expect(await screen.findByText(/Your access is view and download only. Only the taxpayer can sign/)).toBeTruthy();
    await screen.findByText('You');
    expect(screen.queryByRole('link', { name: 'Share with someone' })).toBeNull();
    expect(screen.queryByRole('link', { name: /Read and decide/ })).toBeNull();
    expect(screen.queryByRole('button', { name: 'End access' })).toBeNull();
  });

  it('revokes a consent from its page', async () => {
    mocks.portal.consent.mockResolvedValue({
      id: 31, consent_kind: 'use', purpose_key: 'payroll_entity_link', tax_year: null, tax_return_id: null, recipient_name: null,
      disclosure_version: '2026.1', disclosure_text_sha256: 'b'.repeat(64), signature_method: 'portal_esign', signer_name: 'Sample Taxpayer',
      signed_by_you: true, granted_at: '2026-12-03T00:00:00Z', expires_at: '2027-12-03T00:00:00Z', copy_delivered_at: '2026-12-03T00:00:00Z',
      copy_delivery_channel: 'portal', status: 'active', revoked_at: null, can_sign: false, can_revoke: true,
      disclosure_text: 'The signed consent text.', disclosure_text_verified: true,
    });
    mocks.portal.revokeConsent.mockResolvedValue({ consent: { status: 'revoked', revoked_at: '2026-12-06T00:00:00Z', can_revoke: false }, revoked_link_ids: [] });
    renderPortal('/consents/31?profile=11');
    expect((await screen.findByTestId('consent-text')).textContent).toBe('The signed consent text.');
    await userEvent.click(screen.getByRole('button', { name: 'Take it back' }));
    await userEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Take it back' }));
    await waitFor(() => expect(mocks.portal.revokeConsent).toHaveBeenCalledWith(11, 31, undefined));
    expect(await screen.findByText('Done. Your tax preparer can no longer rely on it.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Take it back' })).toBeNull());
  });
});

describe('consent copies', () => {
  it('offers no download when there is no copy to give', async () => {
    mocks.portal.consent.mockResolvedValue({
      id: 33, consent_kind: 'disclosure', purpose_key: 'third_party_disclosure', tax_year: 2026, tax_return_id: null, recipient_name: 'Sample Lender',
      disclosure_version: '2026.1', disclosure_text_sha256: 'c'.repeat(64), signature_method: 'staff_offline', signer_name: 'Sample Taxpayer',
      signed_by_you: false, granted_at: '2026-12-03T00:00:00Z', expires_at: '2027-12-03T00:00:00Z', copy_delivered_at: '2026-12-03T00:00:00Z',
      copy_delivery_channel: 'in_person', status: 'active', revoked_at: null, can_sign: false, can_revoke: false,
      disclosure_text: null, disclosure_text_verified: false, signed_document_id: null,
    });
    renderPortal('/consents/33?profile=11');
    expect(await screen.findByText('You signed this consent on paper. Ask your tax preparer for a copy.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Download a copy' })).toBeNull();
  });
});

describe('preferences', () => {
  it('shows a view-only link its choice with no way to change it, whatever the server says', async () => {
    mocks.portal.context.mockResolvedValue(context(viewOnlyLink, [viewOnlyLink]));
    mocks.portal.preferences.mockResolvedValue({ link_id: 13, notification_preference: 'email', options: ['email', 'none'], editable: true });
    renderPortal('/settings?profile=13');
    expect(await screen.findByText(/Your access is view and download only/)).toBeTruthy();
    expect(screen.queryByRole('radio')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Save' })).toBeNull();
  });

  it('offers emails only when there is something to do', async () => {
    const options = ['email', 'action_needed', 'none'];
    mocks.portal.preferences.mockResolvedValue({ link_id: 11, notification_preference: 'email', options, editable: true });
    mocks.portal.updatePreferences.mockResolvedValue({ link_id: 11, notification_preference: 'action_needed', options, editable: true });
    renderPortal('/settings?profile=11');
    expect(await screen.findAllByRole('radio')).toHaveLength(3);
    await userEvent.click(screen.getByRole('radio', { name: /Only when I need to do something/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(mocks.portal.updatePreferences).toHaveBeenCalledWith(11, 'action_needed'));
  });

  it('saves the email preference for the acting link', async () => {
    mocks.portal.preferences.mockResolvedValue({ link_id: 11, notification_preference: 'email', options: ['email', 'none'], editable: true });
    mocks.portal.updatePreferences.mockResolvedValue({ link_id: 11, notification_preference: 'none', options: ['email', 'none'], editable: true });
    renderPortal('/settings?profile=11');
    await userEvent.click(await screen.findByRole('radio', { name: /Don’t email me/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(mocks.portal.updatePreferences).toHaveBeenCalledWith(11, 'none'));
    expect(await screen.findByText('Saved.')).toBeTruthy();
  });
});

describe('invitations', () => {
  it('accepts an invitation from the link’s fragment and opens the new profile', async () => {
    window.history.replaceState(null, '', `/invite#token=${'c'.repeat(64)}`);
    mocks.portal.redeemInvite.mockResolvedValue({ link: { id: 12 } });
    renderPortal('/invite');
    const accept = await screen.findByRole('button', { name: 'Accept invitation' });
    // Nothing asks for a profile before accepting, so a first-time invitee logs no refusal.
    expect(mocks.portal.context).not.toHaveBeenCalled();
    await userEvent.click(accept);
    await waitFor(() => expect(mocks.portal.redeemInvite).toHaveBeenCalledWith('c'.repeat(64)));
    await waitFor(() => expect(currentLocation).toBe('/returns?profile=12'));
    await waitFor(() => expect(mocks.portal.context).toHaveBeenCalledWith(12));
    expect(window.location.hash).toBe('');
    expect(window.sessionStorage.getItem('tax-portal:invite-token')).toBeNull();
  });

  it('signs a mismatched account out back to the invitation, keeping it for the right sign-in', async () => {
    window.history.replaceState(null, '', `/invite#token=${'e'.repeat(64)}`);
    mocks.portal.redeemInvite.mockRejectedValue(new ApiError('Mismatch', 403, undefined, { code: 'invite_email_mismatch', error: 'Mismatch' }));
    const assign = vi.fn();
    vi.stubGlobal('location', { ...window.location, assign });
    try {
      renderPortal('/invite');
      await userEvent.click(await screen.findByRole('button', { name: 'Accept invitation' }));
      expect(await screen.findByText(/This invitation went to a different email address/)).toBeTruthy();
      await userEvent.click(screen.getByRole('button', { name: 'Sign out' }));
      expect(assign).toHaveBeenCalledWith('/invite');
      expect(window.sessionStorage.getItem('tax-portal:invite-token')).toBe('e'.repeat(64));
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it('forgets the invitation when the profile is already open', async () => {
    window.history.replaceState(null, '', `/invite#token=${'a'.repeat(64)}`);
    mocks.portal.redeemInvite.mockRejectedValue(new ApiError('Active', 409, undefined, { code: 'portal_link_already_active', error: 'Active' }));
    renderPortal('/invite');
    await userEvent.click(await screen.findByRole('button', { name: 'Accept invitation' }));
    expect(await screen.findByText('You already have access to this profile.')).toBeTruthy();
    expect(window.sessionStorage.getItem('tax-portal:invite-token')).toBeNull();
  });

  it('explains an expired or used invitation', async () => {
    window.history.replaceState(null, '', `/invite#token=${'d'.repeat(64)}`);
    mocks.portal.redeemInvite.mockRejectedValue(new ApiError('Not found', 404, undefined, { error: 'Not found' }));
    renderPortal('/invite');
    await userEvent.click(await screen.findByRole('button', { name: 'Accept invitation' }));
    expect(await screen.findByText(/This invitation has expired, was already used, or was cancelled/)).toBeTruthy();
  });
});
