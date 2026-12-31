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
import type { TaxPortalConsentForm, TaxPortalDocument, TaxPortalDocumentRequest, TaxPortalLink, TaxPortalReturn } from '@/services/tax-portal';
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

function taxReturn(overrides: Partial<TaxPortalReturn> = {}): TaxPortalReturn {
  return {
    id: 71, tax_year: 2026, return_type: 'individual', form_type: '1040', jurisdiction: 'guam', filing_status: 'not_filed',
    signature_status: 'not_needed', documents_enabled: true, received_at: '2026-12-01T00:00:00Z', completed_at: null,
    current_stage: { id: 2, name: 'Waiting on documents', description: null, color: null, portal_action_kind: 'documents_needed', is_terminal: false },
    progress: [
      { id: 1, name: 'Received', color: null, state: 'complete' },
      { id: 2, name: 'Waiting on documents', color: null, state: 'current' },
      { id: 3, name: 'Ready for pickup', color: null, state: 'upcoming' },
    ],
    action_items: [{ kind: 'documents_needed', message: 'Upload the documents your tax preparer asked for.', upload_allowed: true }],
    documents: { available_count: 1, processing_count: 0, blocked_count: 0 },
    ...overrides,
  };
}

function document(overrides: Partial<TaxPortalDocument> = {}): TaxPortalDocument {
  return {
    id: 501, tax_return_id: 71, category: 'w2', filename: 'sample-w2.pdf', content_type: 'application/pdf', byte_size: 2048,
    description: null, scan_status: 'clean', downloadable: true, upload_source: 'staff', uploaded_by_you: false,
    created_at: '2026-12-02T00:00:00Z', ...overrides,
  };
}

function asked(overrides: Partial<TaxPortalDocumentRequest> = {}): TaxPortalDocumentRequest {
  return {
    id: 301, label: '1099-INT', category: '1099_int', note: 'From Sample Bank', needed_by: '2027-01-31', status: 'needed', ask_round: 1,
    asked_at: '2026-12-10T00:00:00Z', ask_again_reason: null, file_problem: null, received_at: null, on_paper: false, ...overrides,
  };
}

/** A return with documents asked for by name, with the page's words as the server sends them. */
function askedReturn(requests: TaxPortalDocumentRequest[], overrides: Partial<TaxPortalReturn> = {}): TaxPortalReturn {
  const waiting = requests.filter((item) => item.status === 'needed').length;
  return taxReturn({
    document_requests: requests, documents_waiting_count: waiting,
    action_items: [waiting > 0
      ? { kind: 'document_requests', count: waiting, upload_allowed: true, message: waiting === 1 ? '1 thing is waiting for you to send.' : `${waiting} things are waiting for you to send.` }
      : { kind: 'all_documents_received', message: 'You’ve sent everything we asked for. Nothing else is needed from you right now.' }],
    ...overrides,
  });
}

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
    expect(await screen.findByText(/This tax portal isn’t open/)).toBeTruthy();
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
    mocks.portal.getReturn.mockResolvedValue(taxReturn());
    const pollSignals: AbortSignal[] = [];
    mocks.portal.documents.mockImplementation((_link: number, _return: number, signal?: AbortSignal) => {
      if (mocks.portal.documents.mock.calls.length === 1) {
        return Promise.resolve({ documents: [document({ id: 503, filename: 'self-only-w2.jpg', scan_status: 'pending', downloadable: false })], meta: { truncated: false } });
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
    const other = (await screen.findAllByRole('link', { name: 'Other Sample Firm tax portal' }))[0];
    expect(other.getAttribute('href')).toBe('https://other-firm.portal.portal-base.example.test');
    expect(screen.queryByRole('link', { name: 'Sample Tax Firm tax portal' })).toBeNull();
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
    expect(await screen.findByText(/Support views can’t open a tax portal/)).toBeTruthy();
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

describe('returns and documents', () => {
  beforeEach(() => {
    mocks.portal.getReturn.mockResolvedValue(taxReturn());
    mocks.portal.documents.mockResolvedValue({ documents: [document(), document({ id: 502, filename: 'sample-1099.pdf', scan_status: 'infected', downloadable: false })], meta: { truncated: false } });
  });

  it('shows progress, the action item, and downloads only clean files', async () => {
    renderPortal('/returns/71?profile=11');
    expect(await screen.findByRole('heading', { name: '2026 Individual return (Form 1040)' })).toBeTruthy();
    const steps = screen.getByRole('list', { name: 'Return progress' });
    expect(within(steps).getAllByRole('listitem')).toHaveLength(3);
    expect(within(steps).getByText('Waiting on documents').closest('li')?.getAttribute('aria-current')).toBe('step');
    expect(screen.getByText('Upload the documents your tax preparer asked for.')).toBeTruthy();

    const clean = (await screen.findByText('sample-w2.pdf')).closest('li') as HTMLElement;
    const infected = screen.getByText('sample-1099.pdf').closest('li') as HTMLElement;
    expect(within(infected).getByText('Blocked: virus found')).toBeTruthy();
    expect(within(infected).queryByRole('button', { name: 'Download' })).toBeNull();

    mocks.portal.downloadLink.mockResolvedValue({ url: 'https://files.example.test/signed', disposition: 'attachment', expires_in: 60, expires_at: '' });
    const assign = vi.fn();
    vi.stubGlobal('location', { ...window.location, assign });
    await userEvent.click(within(clean).getByRole('button', { name: 'Download' }));
    await waitFor(() => expect(assign).toHaveBeenCalledWith('https://files.example.test/signed'));
    expect(mocks.portal.downloadLink).toHaveBeenCalledWith(11, 71, 501);
    vi.unstubAllGlobals();
  });

  it('lists what is owed with what is left to do, and points to the bill', async () => {
    const bill = { status: 'due' as const, fee_cents: 15000, paid_cents: 0, credit_cents: 0, overpaid_cents: 0, balance_cents: 15000, due_on: null, how_to_pay: null };
    const owing = taxReturn({ bill, action_items: [
      { kind: 'bill_due', message: 'You still owe your tax preparer $150.00 for this return.' }, { kind: 'nothing_needed', message: 'Something already done.' },
    ] });
    mocks.portal.getReturn.mockResolvedValue(owing);
    renderPortal('/returns/71');
    const todo = (await screen.findByRole('heading', { name: 'What you need to do' })).closest('section') as HTMLElement;
    expect(within(todo).getByText(/You still owe your tax preparer \$150\.00 for this return\./).textContent).toContain('See Your bill below.');
    cleanup();

    // The list has one line about money, not two.
    mocks.portal.returns.mockResolvedValue([owing]);
    renderPortal('/returns');
    expect(await screen.findByText('You owe Sample Tax Firm $150.00')).toBeTruthy();
    expect(screen.queryByText(/You still owe/)).toBeNull();
    expect(screen.getByText('Something already done.')).toBeTruthy();
  });

  it('shows the bill the firm shared, and nothing about money when it hasn’t', async () => {
    renderPortal('/returns/71?profile=11');
    await screen.findByRole('heading', { name: '2026 Individual return (Form 1040)' });
    expect(screen.queryByRole('heading', { name: 'Your bill' })).toBeNull();
    cleanup();

    const bill = { status: 'partially_paid' as const, fee_cents: 40000, paid_cents: 25000, credit_cents: 0, overpaid_cents: 0, balance_cents: 15000, due_on: '2027-01-31', how_to_pay: 'Make checks payable to Sample Tax Firm.\n100 Example Road' };
    mocks.portal.getReturn.mockResolvedValue(taxReturn({ bill }));
    renderPortal('/returns/71?profile=11');
    const section = (await screen.findByRole('heading', { name: 'Your bill' })).closest('section') as HTMLElement;
    expect(within(section).getByText('$400.00')).toBeTruthy();
    expect(within(section).getByText('$250.00')).toBeTruthy();
    expect(within(section).getByText('$150.00')).toBeTruthy();
    expect(within(section).getByText('Please pay by Jan 31, 2027')).toBeTruthy();
    expect(within(section).getByText(/Make checks payable to Sample Tax Firm/)).toBeTruthy();
    cleanup();

    const amounts = async (changes: Partial<typeof bill>) => {
      mocks.portal.getReturn.mockResolvedValue(taxReturn({ bill: { ...bill, ...changes } }));
      renderPortal('/returns/71?profile=11');
      const shown = (await screen.findByRole('heading', { name: 'Your bill' })).closest('section') as HTMLElement;
      const rows = Array.from(shown.querySelectorAll('dl > div')).map((row) => row.textContent);
      cleanup();
      return rows;
    };
    expect(await amounts({ credit_cents: 5000, balance_cents: 10000 })).toEqual(['Fee$400.00', 'Paid so far$250.00', 'Credit$50.00', 'You owe$100.00']);
    expect(await amounts({ paid_cents: 45000, overpaid_cents: 5000, balance_cents: 0 })).toEqual(['Fee$400.00', 'Paid so far$450.00', 'You owe$0.00', 'You paid extra$50.00']);

    mocks.portal.getReturn.mockResolvedValue(taxReturn({ bill: { status: 'waived' } }));
    renderPortal('/returns/71?profile=11');
    expect(await screen.findByText('Nothing owed')).toBeTruthy();
    cleanup();

    mocks.portal.returns.mockResolvedValue([taxReturn({ bill })]);
    renderPortal('/returns?profile=11');
    expect(await screen.findByText('You owe Sample Tax Firm $150.00')).toBeTruthy();
  });

  it('is read-only when the return takes no documents', async () => {
    mocks.portal.getReturn.mockResolvedValue(taxReturn({ documents_enabled: false, action_items: [] }));
    renderPortal('/returns/71?profile=11');
    expect(await screen.findByText(/This return isn’t taking documents right now/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Send document' })).toBeNull();
  });

  it('refuses a file over 50 MB before sending it', async () => {
    renderPortal('/returns/71?profile=11');
    await screen.findByRole('button', { name: 'Send document' });
    const big = new File(['x'], 'large-scan.pdf', { type: 'application/pdf' });
    Object.defineProperty(big, 'size', { value: 51 * 1024 * 1024 });
    await userEvent.upload(screen.getByLabelText('Choose a file'), big);
    expect(screen.getByText('large-scan.pdf is 51.0 MB. Files can be up to 50 MB.')).toBeTruthy();
    expect(mocks.portal.upload).not.toHaveBeenCalled();
  });

  it('uploads from the camera and shows the virus check finishing', async () => {
    renderPortal('/returns/71?profile=11');
    await screen.findByRole('button', { name: 'Send document' });
    const camera = screen.getByLabelText('Take a photo') as HTMLInputElement;
    expect(camera.getAttribute('capture')).toBe('environment');
    const photo = new File(['image'], 'photo-of-w2.jpg', { type: 'image/jpeg' });
    await userEvent.upload(camera, photo);
    await userEvent.selectOptions(screen.getByLabelText('What is it?'), 'w2');
    const pending = document({ id: 503, filename: 'photo-of-w2.jpg', content_type: 'image/jpeg', scan_status: 'pending', downloadable: false, uploaded_by_you: true });
    mocks.portal.upload.mockResolvedValue({ document: pending });
    mocks.portal.getReturn.mockResolvedValue(taxReturn({ action_items: [{
      kind: 'documents_received', message: 'We received an upload for this return. Your tax preparer can tell you if anything else is needed.', upload_allowed: true,
    }] }));
    mocks.portal.documents.mockResolvedValue({ documents: [{ ...pending, scan_status: 'clean', downloadable: true }], meta: { truncated: false } });

    vi.useFakeTimers({ shouldAdvanceTime: true });
    await userEvent.click(screen.getByRole('button', { name: 'Send document' }));
    expect(await screen.findByText('photo-of-w2.jpg was sent. We’re checking it for viruses now.')).toBeTruthy();
    expect(await screen.findByRole('heading', { name: 'Documents update' })).toBeTruthy();
    expect(screen.queryByText('Upload the documents your tax preparer asked for.')).toBeNull();
    expect(mocks.portal.upload).toHaveBeenCalledWith(11, 71, { file: photo, category: 'w2', description: undefined });
    const row = screen.getAllByText('photo-of-w2.jpg')[0].closest('li') as HTMLElement;
    expect(within(row).getByText('Checking for viruses')).toBeTruthy();

    await act(async () => { await vi.advanceTimersByTimeAsync(SCAN_POLL_MS); });
    await waitFor(() => expect(within(screen.getAllByText('photo-of-w2.jpg')[0].closest('li') as HTMLElement).getByText('Ready')).toBeTruthy());
    expect(screen.getByText('photo-of-w2.jpg: Ready')).toBeTruthy();
  });

  it('gives a view-only link no upload controls', async () => {
    mocks.portal.context.mockResolvedValue(context(viewOnlyLink, [viewOnlyLink]));
    renderPortal('/returns/71?profile=13');
    expect(await screen.findByText(/Your access is view and download only, so you can’t send documents here/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Send document' })).toBeNull();
    expect(screen.queryByLabelText('Take a photo')).toBeNull();
  });

  it('brings back the request when the virus check blocks the only upload', async () => {
    const pending = document({ scan_status: 'pending', downloadable: false, upload_source: 'portal' });
    mocks.portal.documents.mockResolvedValueOnce({ documents: [pending], meta: { truncated: false } });
    mocks.portal.getReturn.mockResolvedValueOnce(taxReturn({ action_items: [{
      kind: 'documents_received', message: 'We received an upload for this return.', upload_allowed: true,
    }] }));
    vi.useFakeTimers({ shouldAdvanceTime: true });
    renderPortal('/returns/71?profile=11');
    expect(await screen.findByRole('heading', { name: 'Documents update' })).toBeTruthy();
    expect(await screen.findByText('Checking for viruses')).toBeTruthy();

    mocks.portal.documents.mockResolvedValue({ documents: [{ ...pending, scan_status: 'infected' }], meta: { truncated: false } });
    await act(async () => { await vi.advanceTimersByTimeAsync(SCAN_POLL_MS); });
    expect(await screen.findByText('Blocked: virus found')).toBeTruthy();
    expect(await screen.findByText('Upload the documents your tax preparer asked for.')).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Documents update' })).toBeNull();
  });
});

describe('documents asked for by name', () => {
  const photoId = asked({ id: 302, label: 'Photo ID', category: 'id', note: null, needed_by: null });

  beforeEach(() => {
    mocks.portal.documents.mockResolvedValue({ documents: [], meta: { truncated: false } });
  });

  it('lists each one, sends a file for it in place, and then says nothing else is needed', async () => {
    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked()]));
    renderPortal('/returns/71?profile=11');
    const list = await screen.findByRole('list', { name: 'Documents we asked for' });
    expect(screen.getByText('1 thing is waiting for you to send.')).toBeTruthy();
    expect(within(list).getByText('Needed by Jan 31, 2027')).toBeTruthy();
    expect(within(list).getByText('From Sample Bank')).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'What you need to do' })).toBeNull();

    await userEvent.click(within(list).getByRole('button', { name: 'Send this: 1099-INT' }));
    const form = within(list).getByRole('form', { name: 'Send “1099-INT”' });
    expect(within(form).queryByLabelText('What is it?')).toBeNull();
    expect(window.document.activeElement).toBe(within(form).getByRole('button', { name: 'Choose a file' }));
    const file = new File(['%PDF'], 'interest.pdf', { type: 'application/pdf' });
    await userEvent.upload(within(form).getByLabelText('Choose a file'), file);
    const received = asked({ status: 'received', received_at: '2026-12-12T00:00:00Z' });
    mocks.portal.upload.mockResolvedValue({
      document: document({ id: 510, filename: 'interest.pdf', category: '1099_int', scan_status: 'pending', downloadable: false, uploaded_by_you: true }),
      document_request: { outcome: 'received', request: received },
    });
    mocks.portal.getReturn.mockResolvedValue(askedReturn([received]));
    await userEvent.click(within(form).getByRole('button', { name: 'Send document' }));

    expect(await within(list).findByText(/^Thanks, we got it · Dec 12, 2026$/)).toBeTruthy();
    expect(mocks.portal.upload).toHaveBeenCalledWith(11, 71, { file, category: '1099_int', description: undefined, request: { id: 301, ask_round: 1 } });
    expect(await screen.findByText('You’ve sent everything we asked for. Nothing else is needed from you right now.')).toBeTruthy();
    expect(screen.getByText('Thanks, we got “1099-INT”. We’re checking the file for viruses now.')).toBeTruthy();
    expect(within(list).queryByRole('button')).toBeNull();
    expect(window.document.activeElement).toBe(within(list).getByRole('listitem'));
    // The file shows below, and there's still a way to send something else.
    expect(screen.getByText('interest.pdf')).toBeTruthy();
    expect(screen.getByRole('form', { name: 'Send a document' })).toBeTruthy();
  });

  it('says why something is needed again', async () => {
    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked({ ask_again_reason: 'the picture was blurry', ask_round: 2 }), { ...photoId, file_problem: 'infected' }]));
    renderPortal('/returns/71?profile=11');
    expect(await screen.findByText('We need this again: the picture was blurry')).toBeTruthy();
    expect(screen.getByText(/The file you sent has a virus in it.*Please send a clean copy/)).toBeTruthy();
    expect(screen.getAllByRole('button', { name: /^Send this:/ })).toHaveLength(2);
  });

  it.each([
    ['asked_again', /asked for “1099-INT” again while you were sending it/],
    ['not_needed', /no longer needs “1099-INT”/],
    ['already_received', /We already had “1099-INT”/],
  ] as const)('explains a file that crossed with a change by staff (%s)', async (outcome, words) => {
    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked()]));
    renderPortal('/returns/71?profile=11');
    await userEvent.click(await screen.findByRole('button', { name: 'Send this: 1099-INT' }));
    const form = screen.getByRole('form', { name: 'Send “1099-INT”' });
    await userEvent.upload(within(form).getByLabelText('Choose a file'), new File(['%PDF'], 'interest.pdf', { type: 'application/pdf' }));
    // What the server has now: cancelled is off the list, asked again is on it, already in shows as received.
    const now = { asked_again: [asked({ ask_round: 2 })], not_needed: [], already_received: [asked({ status: 'received', received_at: '2026-12-12T00:00:00Z' })] }[outcome];
    mocks.portal.getReturn.mockResolvedValue(askedReturn(now, now.length === 0 ? { action_items: [{ kind: 'nothing_needed', message: 'Nothing is needed from you right now.' }] } : {}));
    mocks.portal.upload.mockResolvedValue({ document: document({ id: 511, filename: 'interest.pdf' }), document_request: { outcome, request: now[0] ?? null } });
    await userEvent.click(within(form).getByRole('button', { name: 'Send document' }));
    await waitFor(() => expect(mocks.portal.getReturn).toHaveBeenCalledTimes(2));
    if (outcome === 'not_needed') await waitFor(() => expect(screen.queryByRole('list', { name: 'Documents we asked for' })).toBeNull());
    expect(await screen.findByText(words)).toBeTruthy();
    expect(window.document.activeElement?.textContent).toMatch(words);
    expect(screen.queryByText(/Thanks, we got “/)).toBeNull();
  });

  it('never sends a file chosen before staff asked again as the answer to the new ask', async () => {
    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked()]));
    renderPortal('/returns/71?profile=11');
    await userEvent.click(await screen.findByRole('button', { name: 'Send this: 1099-INT' }));
    const form = screen.getByRole('form', { name: 'Send “1099-INT”' });
    const old = new File(['%PDF'], 'blurry.pdf', { type: 'application/pdf' });
    await userEvent.upload(within(form).getByLabelText('Choose a file'), old);
    expect(within(form).getByText('blurry.pdf')).toBeTruthy();

    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked({ ask_round: 2, ask_again_reason: 'the picture was blurry' })]));
    act(() => { window.document.dispatchEvent(new Event('visibilitychange')); });
    expect(await screen.findByText('We need this again: the picture was blurry')).toBeTruthy();
    expect(within(form).queryByText('blurry.pdf')).toBeNull();
    expect(within(form).getByText('Your tax preparer asked for this again after you chose a file. Check what they need, then choose the file to send.')).toBeTruthy();
    await userEvent.click(within(form).getByRole('button', { name: 'Send document' }));
    expect(mocks.portal.upload).not.toHaveBeenCalled();

    // The same file can still be chosen on purpose, and answers the new ask.
    await userEvent.click(within(form).getByRole('button', { name: 'Choose a file' }));
    await userEvent.upload(within(form).getByLabelText('Choose a file'), old);
    mocks.portal.upload.mockResolvedValue({ document: document({ id: 513, filename: 'blurry.pdf' }), document_request: { outcome: 'received', request: asked({ ask_round: 2, status: 'received' }) } });
    await userEvent.click(within(form).getByRole('button', { name: 'Send document' }));
    await waitFor(() => expect(mocks.portal.upload).toHaveBeenCalledWith(11, 71, expect.objectContaining({ file: old, request: { id: 301, ask_round: 2 } })));
  });

  it('keeps an upload on the page until it settles, so its answer or problem is never lost', async () => {
    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked(), photoId]));
    let fail: (reason: unknown) => void = () => undefined;
    mocks.portal.upload.mockImplementation(() => new Promise((_resolve, reject) => { fail = reject; }));
    renderPortal('/returns/71?profile=11');
    await userEvent.click(await screen.findByRole('button', { name: 'Send this: 1099-INT' }));
    const form = screen.getByRole('form', { name: 'Send “1099-INT”' });
    await userEvent.upload(within(form).getByLabelText('Choose a file'), new File(['%PDF'], 'interest.pdf', { type: 'application/pdf' }));
    await userEvent.click(within(form).getByRole('button', { name: 'Send document' }));
    const other = screen.getByRole<HTMLButtonElement>('button', { name: 'Send this: Photo ID' });
    expect(other.disabled).toBe(true);
    await userEvent.click(other);
    act(() => fail(new ApiError('Service unavailable', 503)));
    expect(await within(form).findByText(/Uploads are briefly unavailable/)).toBeTruthy();
    expect(other.disabled).toBe(false);
  });

  it('offers what was asked for first in the general form too', async () => {
    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked(), photoId]));
    mocks.portal.upload.mockResolvedValue({ document: document({ id: 512, filename: 'id.jpg' }), document_request: { outcome: 'received', request: { ...photoId, status: 'received' } } });
    renderPortal('/returns/71?profile=11');
    const form = await screen.findByRole('form', { name: 'Send a document' });
    const file = new File(['image'], 'id.jpg', { type: 'image/jpeg' });
    await userEvent.upload(within(form).getByLabelText('Take a photo'), file);
    const select = within(form).getByLabelText('What is it?');
    await userEvent.selectOptions(select, within(within(select).getByRole('group', { name: 'What we asked for' })).getByRole('option', { name: 'Photo ID' }));
    await userEvent.click(within(form).getByRole('button', { name: 'Send document' }));
    await waitFor(() => expect(mocks.portal.upload).toHaveBeenCalledWith(11, 71, { file, category: 'id', description: undefined, request: { id: 302, ask_round: 1 } }));
  });

  it('shows a view-only link the list with no way to send', async () => {
    mocks.portal.context.mockResolvedValue(context(viewOnlyLink, [viewOnlyLink]));
    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked()], { action_items: [{ kind: 'document_requests', count: 1, upload_allowed: false, message: '1 thing is still needed from the taxpayer.' }] }));
    renderPortal('/returns/71?profile=13');
    expect(await screen.findByText('1099-INT')).toBeTruthy();
    expect(screen.getByText('1 thing is still needed from the taxpayer.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /^Send/ })).toBeNull();
  });

  it('says how many things are waiting on the returns list, and across returns', async () => {
    mocks.portal.returns.mockResolvedValue([askedReturn([asked(), photoId]), askedReturn([asked({ id: 303 })], { id: 72, tax_year: 2025 })]);
    renderPortal('/returns?profile=11');
    expect(await screen.findByText('3 things are waiting for you to send, on 2 returns.')).toBeTruthy();
    expect(screen.getByText('2 things are waiting for you to send.')).toBeTruthy();
    expect(screen.getByText('1 thing is waiting for you to send.')).toBeTruthy();
  });

  it('looks again when the client comes back to the page', async () => {
    mocks.portal.getReturn.mockResolvedValueOnce(askedReturn([asked({ status: 'received', received_at: '2026-12-12T00:00:00Z' })]));
    renderPortal('/returns/71?profile=11');
    expect(await screen.findByText(/Nothing else is needed from you right now/)).toBeTruthy();
    mocks.portal.getReturn.mockResolvedValue(askedReturn([asked({ ask_round: 2, ask_again_reason: 'page 2 is missing' })]));
    act(() => { window.document.dispatchEvent(new Event('visibilitychange')); });
    expect(await screen.findByText('We need this again: page 2 is missing')).toBeTruthy();
    expect(screen.queryByText(/Nothing else is needed/)).toBeNull();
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
    await userEvent.click(await screen.findByRole('link', { name: /Read and decide/ }));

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

    expect(screen.getByText('Enter their email, for example name@example.com.')).toBeTruthy();
    expect(screen.getByText('Choose how they’re related to you.')).toBeTruthy();
    await userEvent.type(screen.getByLabelText('Name of the person who gets access'), 'Sample Helper');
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

  it('says who the firm still has to invite, under who can see the profile', async () => {
    const access = await mocks.portal.accountLinks();
    const asked = { email: 'sample.son@example.test', relationship: 'child', consent_id: 32, requested_at: '2026-12-04T00:00:00Z' };
    mocks.portal.accountLinks.mockResolvedValue({ ...access, share_requests: [
      { ...asked, id: 1, person_name: 'Sample Son', status: 'waiting' }, { ...asked, id: 2, person_name: 'Sample Neighbor', status: 'dismissed' },
      { ...asked, id: 3, person_name: 'Already Invited', status: 'invited' },
    ] });
    renderPortal('/consents?profile=11');
    const waiting = (await screen.findByText('Waiting for Sample Tax Firm to invite Sample Son')).closest('li') as HTMLElement;
    expect(within(waiting).getByText('They can’t see anything yet.')).toBeTruthy();
    expect(screen.getByText('Sample Tax Firm didn’t invite Sample Neighbor')).toBeTruthy();
    expect(screen.queryByText(/Already Invited/)).toBeNull();
  });

  it('ends a non-self link’s access after confirming, and never offers it on the taxpayer’s own link', async () => {
    mocks.portal.revokeAccountLink.mockResolvedValue({
      id: 14, relationship: 'spouse', authorization_basis: 'form_8821', status: 'revoked', email: 'p***r@example.test', current: false,
      invited_at: '2026-12-01T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-02T00:00:00Z', revoked_at: '2026-12-05T00:00:00Z', can_revoke: false,
    });
    renderPortal('/consents?profile=11');
    const own = (await screen.findByText('You (you)')).closest('li') as HTMLElement;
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
    await screen.findByText('Parent (you)');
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
    await userEvent.click(screen.getByRole('button', { name: 'Revoke consent' }));
    await userEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Revoke consent' }));
    await waitFor(() => expect(mocks.portal.revokeConsent).toHaveBeenCalledWith(11, 31, undefined));
    expect(await screen.findByText('Revoked. Your tax preparer can no longer rely on it.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Revoke consent' })).toBeNull());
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
