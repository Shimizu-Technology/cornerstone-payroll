// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useNavigate } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import type { TaxClientDetail as TaxClientRecord } from '@/services/tax-practice';
import { TaxClientDetail } from './TaxClientDetail';

const mocks = vi.hoisted(() => ({
  api: {
    getClient: vi.fn(), updateClient: vi.fn(), archiveClient: vi.fn(), unarchiveClient: vi.fn(), revealSensitive: vi.fn(),
    createContact: vi.fn(), updateContact: vi.fn(), deleteContact: vi.fn(),
    createDependent: vi.fn(), updateDependent: vi.fn(), deleteDependent: vi.fn(),
    listServiceTypes: vi.fn(), assignServiceType: vi.fn(), removeServiceType: vi.fn(),
    listClientReturns: vi.fn(), getPayrollLink: vi.fn(), listConsentsWithForms: vi.fn(),
  },
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 3, role: 'org_admin' } }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ companies: [] }) }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' as const };

function record(overrides: Partial<TaxClientRecord> = {}): TaxClientRecord {
  return {
    id: 5, client_type: 'individual', display_name: 'Sample Taxpayer', first_name: 'Sample', last_name: 'Taxpayer', business_name: null,
    email: 'sample@example.com', phone: '671-555-0100', filing_status: 'single', system_kind: null, internal: false, archived: false,
    archived_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
    date_of_birth: '****-**-**', has_date_of_birth: true, spouse_name: null, spouse_dob: null, has_spouse_dob: false,
    mailing_address: '123 Example Street', notification_preference: 'email', has_tax_returns: true, is_new_client: false,
    has_prior_year_return: true, changes_from_prior_year: null, denied_eic_actc: false, denied_eic_actc_year: null,
    has_crypto_transactions: false, other_income: null, comments: null, wants_direct_deposit: true, bank_account_type: 'checking',
    bank_routing_number: '****0021', bank_account_number: '****6789', has_bank_details: true, legacy_source_id: null,
    contacts: [{ id: 31, tax_client_id: 5, first_name: 'First', last_name: 'Contact', email: null, phone: null, role: 'spouse', is_primary: true }],
    dependents: [{ id: 41, tax_client_id: 5, name: 'Sample Dependent', relationship: 'child', months_lived_with_client: 12, is_student: false, is_disabled: false, can_be_claimed_by_other: false, date_of_birth: '****-**-**', has_date_of_birth: true }],
    service_types: [{ id: 51, name: 'Tax preparation', color: '#2563eb', is_active: true }],
    ...overrides,
  };
}

function GoToClient({ id }: { id: number }) {
  const navigate = useNavigate();
  return <button type="button" onClick={() => navigate(`/tax/clients/${id}`)}>Open client {id}</button>;
}

function renderDetail(path = '/tax/clients/5', role: 'admin' | 'employee' = 'admin') {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={{ ...context, tax_role: role }}>
        <GoToClient id={6} />
        <Routes><Route path="/tax/clients/:clientId/:tab?" element={<TaxClientDetail />} /></Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.clear();
  mocks.api.getClient.mockResolvedValue(record());
  mocks.api.listServiceTypes.mockResolvedValue([
    { id: 51, name: 'Tax preparation', description: null, color: '#2563eb', position: 1, is_active: true, tasks: [] },
    { id: 52, name: 'Bookkeeping', description: null, color: '#0f766e', position: 2, is_active: true, tasks: [] },
  ]);
});
afterEach(() => {
  cleanup();
  vi.useRealTimers();
});

describe('Private details', () => {
  it('shows masked values until someone asks, then hides them again after a minute', async () => {
    renderDetail();
    const panel = (await screen.findByRole('heading', { name: 'Private details' })).closest('section') as HTMLElement;
    expect(within(panel).getByText('****0021')).toBeTruthy();
    expect(within(panel).getByText('****6789')).toBeTruthy();
    expect(within(panel).getAllByText('****-**-**').length).toBe(2);
    expect(within(panel).queryByText('021000021')).toBeNull();

    mocks.api.revealSensitive.mockResolvedValue({ id: 5, date_of_birth: '1980-01-02', spouse_dob: null, bank_routing_number: '021000021', bank_account_number: '123456789', dependents: [] });
    vi.useFakeTimers({ shouldAdvanceTime: true });
    await userEvent.click(within(panel).getByRole('button', { name: /Show for 60 seconds/ }));
    expect(await within(panel).findByText('021000021')).toBeTruthy();
    expect(within(panel).getByText('1980-01-02')).toBeTruthy();
    await act(async () => { vi.advanceTimersByTime(60_000); });
    await waitFor(() => expect(within(panel).queryByText('021000021')).toBeNull());
    expect(within(panel).getByText('****0021')).toBeTruthy();
  });

  it('keeps dependents’ dates of birth masked until shown, then masks them again on Hide and on a client switch', async () => {
    mocks.api.getClient.mockImplementation((id: number) => Promise.resolve(id === 5 ? record() : record({ id: 6, display_name: 'Second Taxpayer' })));
    mocks.api.revealSensitive.mockResolvedValue({
      id: 5, date_of_birth: '1980-01-02', spouse_dob: null, bank_routing_number: '021000021', bank_account_number: '123456789',
      dependents: [{ id: 41, date_of_birth: '2015-06-07' }],
    });
    renderDetail();
    const panel = (await screen.findByRole('heading', { name: 'Private details' })).closest('section') as HTMLElement;
    expect(within(panel).getByText('Sample Dependent’s birth date')).toBeTruthy();
    expect(within(panel).queryByText('2015-06-07')).toBeNull();

    await userEvent.click(within(panel).getByRole('button', { name: /Show for 60 seconds/ }));
    expect(await within(panel).findByText('2015-06-07')).toBeTruthy();

    await userEvent.click(within(panel).getByRole('button', { name: 'Hide' }));
    expect(within(panel).queryByText('2015-06-07')).toBeNull();
    expect(within(panel).getAllByText('****-**-**').length).toBe(2);

    await userEvent.click(within(panel).getByRole('button', { name: /Show for 60 seconds/ }));
    expect(await within(panel).findByText('2015-06-07')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Open client 6' }));
    expect(await screen.findByRole('heading', { name: 'Second Taxpayer' })).toBeTruthy();
    expect(screen.queryByText('2015-06-07')).toBeNull();
  });

  it('adds no dependent rows to the private details when the client has none', async () => {
    mocks.api.getClient.mockResolvedValue(record({ dependents: [] }));
    renderDetail();
    const panel = (await screen.findByRole('heading', { name: 'Private details' })).closest('section') as HTMLElement;
    // Only what is on file has a row.
    expect(within(panel).getAllByText(/birth date/i, { selector: 'dt' }).map((label) => label.textContent)).toEqual(['Birth date']);
  });

  it('hides one client’s revealed details the moment another client opens, even with the same timestamp', async () => {
    let finishB: (value: TaxClientRecord) => void = () => undefined;
    mocks.api.getClient.mockImplementation((id: number) => (id === 5
      ? Promise.resolve(record())
      : new Promise((resolve) => { finishB = resolve; })));
    mocks.api.revealSensitive.mockResolvedValue({ id: 5, date_of_birth: '1980-01-02', spouse_dob: null, bank_routing_number: '021000021', bank_account_number: '123456789', dependents: [] });
    renderDetail();
    const panel = (await screen.findByRole('heading', { name: 'Private details' })).closest('section') as HTMLElement;
    await userEvent.click(within(panel).getByRole('button', { name: /Show for 60 seconds/ }));
    expect(await screen.findByText('021000021')).toBeTruthy();

    await userEvent.click(screen.getByRole('button', { name: 'Open client 6' }));
    expect(screen.queryByText('021000021')).toBeNull();
    expect(screen.queryByText('1980-01-02')).toBeNull();
    expect(screen.queryByRole('heading', { name: 'Sample Taxpayer' })).toBeNull();

    await act(async () => { finishB(record({ id: 6, display_name: 'Second Taxpayer', bank_routing_number: '****9999' })); });
    expect(await screen.findByRole('heading', { name: 'Second Taxpayer' })).toBeTruthy();
    expect(screen.getByText('****9999')).toBeTruthy();
    expect(screen.queryByText('021000021')).toBeNull();
    expect(mocks.api.revealSensitive).toHaveBeenCalledTimes(1);
  });

  it('drops a reveal that comes back after another client opened', async () => {
    let finishReveal: (value: unknown) => void = () => undefined;
    mocks.api.getClient.mockImplementation((id: number) => Promise.resolve(id === 5 ? record() : record({ id: 6, display_name: 'Second Taxpayer' })));
    mocks.api.revealSensitive.mockReturnValue(new Promise((resolve) => { finishReveal = resolve; }));
    renderDetail();
    const panel = (await screen.findByRole('heading', { name: 'Private details' })).closest('section') as HTMLElement;
    await userEvent.click(within(panel).getByRole('button', { name: /Show for 60 seconds/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Open client 6' }));
    expect(await screen.findByRole('heading', { name: 'Second Taxpayer' })).toBeTruthy();
    await act(async () => { finishReveal({ id: 5, date_of_birth: '1980-01-02', spouse_dob: null, bank_routing_number: '021000021', bank_account_number: '123456789', dependents: [] }); });
    expect(screen.queryByText('021000021')).toBeNull();
    expect(screen.getByText('****0021')).toBeTruthy();
  });

  it('never prefills stored bank numbers and sends only what changed', async () => {
    mocks.api.updateClient.mockResolvedValue(record({ bank_account_number: '****4321', updated_at: '2026-12-03T00:00:00Z' }));
    renderDetail();
    await userEvent.click(await screen.findByRole('button', { name: /Update refund bank details/ }));
    const dialog = screen.getByRole('dialog', { name: 'Update refund bank details' });
    expect((within(dialog).getByLabelText('Routing number') as HTMLInputElement).value).toBe('');
    await userEvent.type(within(dialog).getByLabelText('Account number'), '0987654321');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save bank details' }));
    await waitFor(() => expect(mocks.api.updateClient).toHaveBeenCalledWith(5, { bank_account_number: '0987654321', bank_account_type: 'checking', wants_direct_deposit: true }));
    expect(await screen.findByText('****4321')).toBeTruthy();
  });

  it('clears bank details only after confirming', async () => {
    mocks.api.updateClient.mockResolvedValue(record({ bank_routing_number: null, bank_account_number: null, has_bank_details: false, wants_direct_deposit: false, bank_account_type: null }));
    renderDetail();
    await userEvent.click(await screen.findByRole('button', { name: 'Remove bank details' }));
    const dialog = screen.getByRole('dialog', { name: 'Remove refund bank details?' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Remove bank details' }));
    await waitFor(() => expect(mocks.api.updateClient).toHaveBeenCalledWith(5, { bank_routing_number: null, bank_account_number: null, bank_account_type: null, wants_direct_deposit: false }));
    expect(await screen.findByRole('button', { name: /Add refund bank details/ })).toBeTruthy();
  });
});

describe('Client sections', () => {
  it('opens the tab named in the URL and offers no Payroll link for an individual', async () => {
    renderDetail('/tax/clients/5/people');
    expect(await screen.findByRole('heading', { name: 'Contacts' })).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'Dependents' })).toBeTruthy();
    const tabs = screen.getByRole('navigation', { name: 'Client sections' });
    expect(within(tabs).queryByRole('link', { name: /Payroll/ })).toBeNull();
    expect(within(tabs).getByRole('link', { name: /Returns/ }).getAttribute('href')).toBe('/tax/clients/5/returns');
  });

  it('offers Hand over documents for the client, with the client already chosen', async () => {
    renderDetail('/tax/clients/5');
    const link = await screen.findByRole('link', { name: /Hand over documents/ });
    expect(link.getAttribute('href')).toBe('/tax/transmittals?new=1&client=5');
    const tabs = screen.getByRole('navigation', { name: 'Client sections' });
    expect(within(tabs).getByRole('link', { name: 'Contacts & dependents' })).toBeTruthy();
    expect(within(tabs).getByRole('link', { name: 'Consents' })).toBeTruthy();
    expect(within(tabs).queryByText('People')).toBeNull();
  });

  it('makes a new primary contact the only primary', async () => {
    mocks.api.createContact.mockResolvedValue({ id: 32, tax_client_id: 5, first_name: 'Second', last_name: 'Contact', email: null, phone: null, role: null, is_primary: true });
    renderDetail('/tax/clients/5/people');
    await userEvent.click(await screen.findByRole('button', { name: /Add contact/ }));
    const dialog = screen.getByRole('dialog', { name: 'Add a contact' });
    await userEvent.type(within(dialog).getByLabelText('First name'), 'Second');
    await userEvent.type(within(dialog).getByLabelText('Last name'), 'Contact');
    await userEvent.click(within(dialog).getByRole('checkbox', { name: /Primary contact/ }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save contact' }));
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Add a contact' })).toBeNull());
    expect(mocks.api.createContact).toHaveBeenCalledWith(5, expect.objectContaining({ first_name: 'Second', is_primary: true }));
    expect(screen.getAllByText('Primary').length).toBe(1);
  });

  it('adds a dependent with a write-only date of birth', async () => {
    mocks.api.createDependent.mockResolvedValue({ id: 42, tax_client_id: 5, name: 'Second Dependent', relationship: null, months_lived_with_client: 12, is_student: true, is_disabled: false, can_be_claimed_by_other: false, date_of_birth: '****-**-**', has_date_of_birth: true });
    renderDetail('/tax/clients/5/people');
    await userEvent.click(await screen.findByRole('button', { name: /Add dependent/ }));
    const dialog = screen.getByRole('dialog', { name: 'Add a dependent' });
    await userEvent.type(within(dialog).getByLabelText('Name'), 'Second Dependent');
    await userEvent.type(within(dialog).getByLabelText('Date of birth (optional)'), '2015-04-05');
    await userEvent.click(within(dialog).getByRole('checkbox', { name: 'Full-time student' }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save dependent' }));
    await waitFor(() => expect(mocks.api.createDependent).toHaveBeenCalledWith(5, expect.objectContaining({ name: 'Second Dependent', date_of_birth: '2015-04-05', is_student: true, months_lived_with_client: 12 })));
    expect(await screen.findByText('Second Dependent')).toBeTruthy();
  });

  it('lets a Tax admin assign a service and shows staff a read-only list', async () => {
    mocks.api.assignServiceType.mockResolvedValue({ id: 52, name: 'Bookkeeping', color: '#0f766e', is_active: true });
    const admin = renderDetail('/tax/clients/5/services');
    await screen.findByRole('option', { name: 'Bookkeeping' });
    await userEvent.selectOptions(screen.getByLabelText('Add a service'), '52');
    await userEvent.click(screen.getByRole('button', { name: /Add service/ }));
    expect(await screen.findByText('Bookkeeping')).toBeTruthy();
    expect(mocks.api.assignServiceType).toHaveBeenCalledWith(5, 52);
    admin.unmount();

    renderDetail('/tax/clients/5/services', 'employee');
    expect(await screen.findByText(/A Tax admin adds or removes services/)).toBeTruthy();
    expect(screen.queryByLabelText('Add a service')).toBeNull();
    expect(screen.queryByRole('button', { name: /Remove Tax preparation/ })).toBeNull();
    expect(mocks.api.listServiceTypes).toHaveBeenCalledTimes(1);
  });

  it('closes an open archive dialog when history moves to another client', async () => {
    mocks.api.getClient.mockImplementation((id: number) => Promise.resolve(id === 5 ? record() : record({ id: 6, display_name: 'Second Taxpayer' })));
    renderDetail();
    await userEvent.click(await screen.findByRole('button', { name: /Archive/ }));
    expect(screen.getByRole('dialog', { name: 'Archive Sample Taxpayer?' })).toBeTruthy();
    // The open dialog makes the page inert, so move the way browser history would.
    fireEvent.click(screen.getByRole('button', { name: 'Open client 6', hidden: true }));
    expect(await screen.findByRole('heading', { name: 'Second Taxpayer' })).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it('archives a client after confirming', async () => {
    mocks.api.archiveClient.mockResolvedValue({ ...record(), archived: true, archived_at: '2026-12-08T00:00:00Z' });
    renderDetail();
    await userEvent.click(await screen.findByRole('button', { name: /Archive/ }));
    const dialog = screen.getByRole('dialog', { name: 'Archive Sample Taxpayer?' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Archive client' }));
    expect(await screen.findByText('Sample Taxpayer is archived.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(screen.getByRole('button', { name: /Make active/ })).toBeTruthy();
  });

  it('lists the client’s returns on the Returns tab', async () => {
    mocks.api.listClientReturns.mockResolvedValue({ returns: [{ id: 71, tax_client_id: 5, tax_year: 2026, return_type: 'individual', form_type: '1040', jurisdiction: 'federal', due_on: '2027-04-15', stage: { id: 1, name: 'In preparation', color: null, is_terminal: false }, filed_at: null }], meta: { total: 1 } });
    renderDetail('/tax/clients/5/returns');
    expect(await screen.findByText('2026 Individual · Form 1040')).toBeTruthy();
    expect(screen.getByText('In preparation')).toBeTruthy();
    expect(screen.getByText(/due Apr 15, 2027/)).toBeTruthy();
    expect(document.body.textContent).not.toContain('ChST');
    expect(mocks.api.listClientReturns).toHaveBeenCalledWith(5, expect.any(AbortSignal));
    // Two-way links (UX-04): each return opens its page, and new returns start for this client.
    expect(screen.getByRole('link', { name: /2026 Individual · Form 1040/ }).getAttribute('href')).toBe('/tax/returns/71');
    expect(screen.getByRole('link', { name: /New return/ }).getAttribute('href')).toBe('/tax/returns?client=5&new=return');
    expect(screen.getByRole('link', { name: /Log a letter/ }).getAttribute('href')).toBe('/tax/letters?client=5&new=1');
    expect(screen.getByRole('link', { name: 'Open these in the returns list' }).getAttribute('href')).toBe('/tax/returns?client=5');
  });

  it('shows the latest return card on the Overview tab', async () => {
    mocks.api.listClientReturns.mockResolvedValue({
      returns: [{
        id: 71, tax_client_id: 5, tax_year: 2026, return_type: 'individual', form_type: '1040', jurisdiction: 'guam',
        due_on: '2027-04-15', stage: { id: 1, name: 'In Review', color: null, is_terminal: false }, filed_at: null,
        assigned_to: { id: 3, name: 'Example Preparer' }, reviewed_by: { id: 4, name: 'Example Checker' },
      }],
      meta: { total: 1 },
    });
    renderDetail('/tax/clients/5');
    const card = (await screen.findByRole('heading', { name: 'Latest return' })).closest('section') as HTMLElement;
    expect(within(card).getByText('2026 Individual · Form 1040')).toBeTruthy();
    expect(within(card).getByText('In Review')).toBeTruthy();
    expect(within(card).getByRole('link', { name: 'Open return' }).getAttribute('href')).toBe('/tax/returns/71');
  });

  it('names what is still missing in one line, and lists only what is on file', async () => {
    mocks.api.getClient.mockResolvedValue(record({ email: null, mailing_address: null, filing_status: 'married_filing_jointly', has_date_of_birth: false, date_of_birth: null }));
    renderDetail();
    const line = await screen.findByText('Still missing:');
    expect(line.parentElement?.textContent).toBe('Still missing: email, mailing address, spouse’s name, and birth date.');
    expect(document.body.textContent).not.toContain('None on file');
    await userEvent.click(screen.getByRole('button', { name: 'Add what’s missing' }));
    expect(await screen.findByRole('dialog', { name: 'Edit Sample Taxpayer' })).toBeTruthy();
  });

  it('says nothing is missing when nothing is', async () => {
    renderDetail();
    await screen.findByRole('heading', { name: 'Private details' });
    expect(screen.queryByText('Still missing:')).toBeNull();
  });

  it('shows what each return needs next and the day one was filed', async () => {
    const item = { tax_client_id: 5, return_type: 'individual', form_type: '1040', jurisdiction: 'guam', due_on: '2026-01-15', filing_status: 'not_filed', filed_at: null, stage: { id: 1, name: 'Ready to Sign', color: null, is_terminal: false } };
    mocks.api.listClientReturns.mockResolvedValue({ returns: [
      { ...item, id: 71, tax_year: 2026, next_step: { key: 'sign', waiting_on: 'client', text: 'Sample needs to sign', detail: '' } },
      { ...item, id: 72, tax_year: 2025, filing_status: 'filed_drt', filed_at: '2026-02-03T00:00:00Z' },
      { ...item, id: 73, tax_year: 2024, filing_status: 'rejected', filed_at: '2025-02-03T00:00:00Z' },
      { ...item, id: 74, tax_year: 2023, filing_status: 'ready_to_file', filed_at: '2024-02-03T00:00:00Z' },
      { ...item, id: 75, tax_year: 2022, return_type: 'notice', filing_status: 'paper_filed', filed_at: '2023-02-03T00:00:00Z' },
    ], meta: { total: 5 } });
    renderDetail('/tax/clients/5/returns');
    expect(await screen.findByRole('heading', { name: 'Returns and letters' })).toBeTruthy();
    expect(screen.getByText('Sample needs to sign')).toBeTruthy();
    expect(screen.getByText(/due Jan 15, 2026 · Filed Feb 3, 2026/)).toBeTruthy();
    // The agency sent this one back, so it still has to be filed.
    expect(screen.queryByText(/Filed Feb 3, 2025/)).toBeNull();
    // Put back to ready, and its old day is still on it.
    expect(screen.queryByText(/Filed Feb 3, 2024/)).toBeNull();
    // A letter is answered, not filed.
    expect(screen.getByText(/Answered Feb 3, 2023/)).toBeTruthy();
  });

  it('draws the Overview without a duplicate React key warning', async () => {
    const consoleError = vi.spyOn(console, 'error').mockImplementation(() => undefined);
    try {
      mocks.api.listClientReturns.mockResolvedValue({ returns: [], meta: { total: 0 } });
      renderDetail('/tax/clients/5');
      await screen.findByRole('heading', { name: 'Latest return' });
      await screen.findByRole('heading', { name: 'Details' });
      const keyWarnings = consoleError.mock.calls.filter((call) => call.map(String).join(' ').includes('same key'));
      expect(keyWarnings).toEqual([]);
    } finally {
      consoleError.mockRestore();
    }
  });

  it('manages client consents on their own tab with §7216 explained inside', async () => {
    mocks.api.listConsentsWithForms.mockResolvedValue({ consents: [], firmForms: [] });
    renderDetail('/tax/clients/5/consents');
    expect(await screen.findByRole('heading', { name: 'Consents' })).toBeTruthy();
    expect(screen.getByText(/IRS §7216/)).toBeTruthy();
    expect(screen.getByRole('button', { name: /Record a signed paper consent/ })).toBeTruthy();
    expect(await screen.findByRole('heading', { name: 'Use consents' })).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'Disclosure consents' })).toBeTruthy();
  });

  it('explains a client outside the practice instead of a raw error', async () => {
    const { ApiError } = await import('@/services/api');
    mocks.api.getClient.mockRejectedValue(new ApiError('Not found', 404));
    renderDetail('/tax/clients/999');
    expect(await screen.findByText(/isn’t in your practice/)).toBeTruthy();
    expect(screen.getByRole('link', { name: /All clients/ }).getAttribute('href')).toBe('/tax/clients');
  });
});

describe('Portal access tab', () => {
  function renderWithPortal(portalActive: boolean, role: 'admin' | 'employee' = 'admin', path = '/tax/clients/5') {
    return render(
      <MemoryRouter initialEntries={[path]}>
        <TaxPracticeContextProvider value={{ ...context, tax_role: role, client_portal_active: portalActive }}>
          <Routes><Route path="/tax/clients/:clientId/:tab?" element={<TaxClientDetail />} /></Routes>
        </TaxPracticeContextProvider>
      </MemoryRouter>,
    );
  }

  it('shows Portal access to a Tax admin once the portal is on', async () => {
    renderWithPortal(true);
    const tab = await screen.findByRole('link', { name: 'Portal access' });
    expect(tab.getAttribute('href')).toBe('/tax/clients/5/portal');
  });

  it('stays dark while the portal is off, and never shows to a Tax employee', async () => {
    renderWithPortal(false);
    await screen.findByRole('heading', { name: /Sample Taxpayer/ });
    expect(screen.queryByRole('link', { name: 'Portal access' })).toBeNull();
    cleanup();
    renderWithPortal(true, 'employee');
    await screen.findByRole('heading', { name: /Sample Taxpayer/ });
    expect(screen.queryByRole('link', { name: 'Portal access' })).toBeNull();
  });

  it('sends a Tax employee who opens the address back to the overview', async () => {
    renderWithPortal(true, 'employee', '/tax/clients/5/portal');
    expect(await screen.findByRole('heading', { name: 'Details' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Portal access' })).toBeNull();
  });
});
