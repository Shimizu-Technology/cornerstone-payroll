// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useNavigate } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxClientEmailState, TaxReturnDetail as TaxReturnRecord, TaxReturnPayment, TaxReturnPayments, TaxWorkflowStage } from '@/services/tax-practice';
import { TaxReturnDetail } from './TaxReturnDetail';

const mocks = vi.hoisted(() => ({
  api: {
    getReturn: vi.fn(), updateReturn: vi.fn(), transitionReturn: vi.fn(), listWorkflowStages: vi.fn(), listReturnEvents: vi.fn(),
    listReturns: vi.fn(),
    createIncomeSource: vi.fn(), updateIncomeSource: vi.fn(), deleteIncomeSource: vi.fn(), listDocuments: vi.fn(), uploadDocument: vi.fn(), deleteDocument: vi.fn(), downloadPreparerPacket: vi.fn(),
    listConsents: vi.fn(), getInvoiceLink: vi.fn(), syncInvoicePayment: vi.fn(), listClients: vi.fn(), listPayments: vi.fn(), recordPayment: vi.fn(), removePayment: vi.fn(), correctPaidBefore: vi.fn(),
    listClientEmails: vi.fn(), previewClientEmail: vi.fn(), skipClientEmail: vi.fn(), setClientEmailsOff: vi.fn(),
    listDocumentRequests: vi.fn(), receiveDocumentRequest: vi.fn(),
  },
  user: { id: 3, role: 'org_admin', organization_modules: [] as string[], capabilities: [] as string[] },
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: mocks.user }) }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee' as const };

const stage = (overrides: Partial<TaxWorkflowStage>): TaxWorkflowStage => ({
  id: 1, name: 'In Preparation', slug: 'in_preparation', description: null, color: '#3B82F6', position: 0, notify_client: false,
  is_active: true, requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false,
  portal_action_kind: 'none', platform_default_key: 'in_preparation', ...overrides,
});
const STAGES = [
  stage({}),
  stage({ id: 2, name: 'Ready to File', slug: 'ready_to_file_renamed', position: 10, requires_signature_before_entry: true }),
  stage({ id: 3, name: 'In Review', slug: 'in_review', position: 5, platform_default_key: 'in_review' }),
];

function record(overrides: Partial<TaxReturnRecord> = {}): TaxReturnRecord {
  return {
    id: 71, tax_client_id: 5, client_display_name: 'Sample Taxpayer', tax_year: 2026, return_type: 'individual', form_type: '1040',
    jurisdiction: 'guam', source: 'admin_created', priority: 'normal', due_on: '2027-04-15',
    stage: { id: 1, name: 'In Preparation', color: '#3B82F6', is_terminal: false }, assigned_to: null, reviewed_by: null,
    filing_status: 'not_filed', filed_at: null, signature_status: 'requested', tax_outcome_status: 'unknown', tax_outcome_amount_cents: 0,
    payment_status: 'unpaid', final_fee_cents: 25000, balance_due_cents: 25000, portal_visible: false, documents_enabled: true,
    notice_category: null, received_at: '2026-12-01T00:00:00Z', completed_at: null, created_at: '2026-12-01T00:00:00Z',
    updated_at: '2026-12-02T00:00:00Z', drt_confirmation: null, irs_confirmation: null, signature_requested_at: '2026-12-02T00:00:00Z',
    signed_at: null, tax_outcome_notes: null, base_fee_cents: 25000, fee_line_items: [], fee_line_items_total_cents: 0,
    gross_fee_cents: 25000, discount_amount_cents: 0, discount_reason: null, amount_paid_cents: 0, credit_cents: 0, paid_at: null,
    payment_notes: null, notes: null, notice_number: null, notice_received_on: null, payroll_notice_reference: null,
    related_tax_return_id: null, income_sources: [], events: [],
    ...overrides,
  };
}

function payments(overrides: Partial<TaxReturnPayments> = {}): TaxReturnPayments {
  return {
    payments: [], paid_before_cents: 0, recorded_cents: 0, amount_paid_cents: 0, final_fee_cents: 25000, balance_due_cents: 25000,
    credit_cents: 0, payment_status: 'unpaid', payment_notes: null, recorded_on: 'return', payment_instructions_set: true, ...overrides,
  };
}

const CASH: TaxReturnPayment = {
  id: 301, amount_cents: 15000, received_on: '2026-12-05', payment_method: 'cash', reference: '1042', note: null,
  recorded_at: '2026-12-05T02:00:00Z', recorded_by: 'Example Preparer', removed_at: null, removed_by: null, removal_reason: null,
};

function emailState(overrides: Partial<TaxClientEmailState> = {}): TaxClientEmailState {
  return { client_emails: [], client_emails_off: false, client_wants_email: true, client_has_email: true, ...overrides };
}

function GoTo({ path }: { path: string }) {
  const navigate = useNavigate();
  return <button type="button" onClick={() => navigate(path)}>Go {path}</button>;
}

function renderDetail(path = '/tax/returns/71') {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={context}>
        <GoTo path="/tax/returns/72" />
        <Routes><Route path="/tax/returns/:returnId/:tab?" element={<TaxReturnDetail />} /></Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.clear();
  mocks.user.organization_modules = [];
  mocks.user.capabilities = [];
  mocks.user.role = 'org_admin';
  mocks.api.getReturn.mockResolvedValue(record());
  mocks.api.listWorkflowStages.mockResolvedValue(STAGES);
  mocks.api.listClientEmails.mockResolvedValue(emailState());
  mocks.api.listPayments.mockResolvedValue(payments());
  mocks.api.listDocumentRequests.mockResolvedValue({
    document_requests: [], email: { will_email: true, subject: null, skip_reason: null, skip_label: null, hold_minutes: 5 },
    portal: { portal_on: true, return_shown: true, uploads_on: true, client_has_login: true },
  });
  mocks.api.listReturns.mockResolvedValue({
    items: [
      { id: 99, tax_client_id: 5, tax_year: 2026, return_type: 'individual', form_type: '1040', jurisdiction: 'guam', due_on: null, stage: null, filed_at: null, assigned_to: { id: 3, name: 'Example Preparer' }, reviewed_by: { id: 9, name: 'Sample Checker' } },
    ],
    page: 1,
    perPage: 100,
    total: 1,
  });
});
afterEach(cleanup);

describe('Signature before filing', () => {
  it('explains a refused stage move in plain English and lets staff mark the signature, then move', async () => {
    mocks.api.transitionReturn.mockRejectedValueOnce(new ApiError('The return needs a signed or waived signature before it can be filed or enter this stage', 422, undefined, { code: 'signature_required_before_filing' }));
    renderDetail();
    const select = await screen.findByLabelText('Move to');
    await waitFor(() => expect(within(select).getByRole('option', { name: /Ready to File \(needs signature\)/ })).toBeTruthy());
    await userEvent.selectOptions(select, '2');
    // Before trying: the rule is already explained next to the choice.
    expect(screen.getByText(/needs the taxpayer’s signature marked Signed or Waived first/)).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: /Move return/ }));
    expect(await screen.findByText('The taxpayer’s signature comes first.')).toBeTruthy();
    // The refusal goes straight to the setting.
    await userEvent.click(screen.getAllByRole('link', { name: 'Go to the Taxpayer’s signature setting' })[0]);
    expect(document.activeElement).toBe(screen.getByLabelText('Taxpayer’s signature'));
    expect(screen.queryByText(/signed or waived signature before it can be filed or enter this stage/)).toBeNull();
    expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 2);

    mocks.api.updateReturn.mockResolvedValue(record({ signature_status: 'signed', signed_at: '2026-12-08T00:00:00Z' }));
    await userEvent.click(screen.getByRole('button', { name: 'Mark as signed' }));
    expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { signature_status: 'signed' });
    expect(await screen.findByText(/Marked as signed/)).toBeTruthy();
    expect(within(select).getByRole('option', { name: 'Ready to File' })).toBeTruthy();

    mocks.api.transitionReturn.mockResolvedValue(record({ signature_status: 'signed', stage: { id: 2, name: 'Ready to File', color: null, is_terminal: false } }));
    await userEvent.selectOptions(screen.getByLabelText('Move to'), '2');
    await userEvent.click(screen.getByRole('button', { name: /Move return/ }));
    expect(await screen.findByText('Moved to Ready to File.')).toBeTruthy();
  });

  it('links to payroll agency letters for someone who can open them', async () => {
    mocks.user.capabilities = ['payroll_operations'];
    mocks.api.getReturn.mockResolvedValue(record({ return_type: 'notice' }));
    renderDetail();
    expect((await screen.findByRole('link', { name: 'Tax agency letters' })).getAttribute('href')).toBe('/app/agency-notices');
    await userEvent.click(screen.getByRole('button', { name: 'Edit details' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByRole('link', { name: 'Tax agency letters' }).getAttribute('target')).toBe('_blank');
  });

  it.each([
    { role: 'tax_only', capabilities: ['payroll_operations'] },
    { role: 'org_admin', capabilities: [] },
  ])('hides the payroll link for $role with capabilities $capabilities', async ({ role, capabilities }) => {
    mocks.user.role = role;
    mocks.user.capabilities = capabilities;
    mocks.api.getReturn.mockResolvedValue(record({ return_type: 'notice' }));
    renderDetail();
    const cue = await screen.findByRole('region', { name: 'Where this notice belongs' });
    expect(within(cue).queryByRole('link', { name: 'Tax agency letters' })).toBeNull();
  });

  it('refuses recording a filed status without a signature in plain English', async () => {
    mocks.api.updateReturn.mockRejectedValue(new ApiError('Refused', 422, undefined, { code: 'signature_required_before_filing' }));
    renderDetail();
    await userEvent.selectOptions(await screen.findByLabelText('Filing'), 'filed_drt');
    await userEvent.type(screen.getByLabelText('Guam DRT confirmation number'), 'DRT-0001');
    expect(screen.getByText(/set the signature to Signed or Waived too/)).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: /Save filing details/ }));
    expect(await screen.findByText('The taxpayer’s signature comes first.')).toBeTruthy();
    // The refusal goes straight to the setting.
    await userEvent.click(screen.getAllByRole('link', { name: 'Go to the Taxpayer’s signature setting' })[0]);
    expect(document.activeElement).toBe(screen.getByLabelText('Taxpayer’s signature'));
    expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { signature_status: 'requested', filing_status: 'filed_drt', drt_confirmation: 'DRT-0001', irs_confirmation: null });
  });
});

describe('Notice Responses', () => {
  it('shows the Payroll-notice routing cue prominently on a Notice Response', async () => {
    mocks.api.getReturn.mockResolvedValue(record({
      return_type: 'notice', notice_category: 'income_tax', notice_number: 'CP2000',
      notice_routing: { handled_in_tax_practice: ['income_tax', 'guam_grt'], payroll_agency_notice_forms: ['941', 'W-1', 'SSA', 'W-2'], payroll_destination: 'Payroll Agency Notices', message: '', cross_reference_fields: [] },
    }));
    renderDetail();
    const cue = await screen.findByRole('region', { name: 'Where this notice belongs' });
    expect(within(cue).getByText(/Log it in Tax agency letters, not here/)).toBeTruthy();
    expect(within(cue).getByText(/Notices about Forms 941, W-1, and W-2, SSA filings, and Guam DOL letters belong in Tax agency letters/)).toBeTruthy();
    // On the return's page the reference field is under Edit details, not "below".
    expect(within(cue).getByText(/“Payroll notice reference” under Edit details/)).toBeTruthy();
    expect(within(cue).getByText(/Income-tax and Guam GRT notices stay here/)).toBeTruthy();
  });

  it('shows no routing cue on an ordinary return', async () => {
    renderDetail();
    await screen.findByRole('heading', { name: /2026 Individual/ });
    expect(screen.queryByRole('region', { name: 'Where this notice belongs' })).toBeNull();
  });
});

describe('Return page', () => {
  it('shows the due date in Guam time without ChST jargon and links back to the client', async () => {
    renderDetail();
    expect(await screen.findByText(/Due Apr 15, 2027 · All dates and times are Guam time\./)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Sample Taxpayer' }).getAttribute('href')).toBe('/tax/clients/5/returns');
    expect(screen.getByRole('navigation', { name: 'Return sections' }).textContent).toContain('Client consents');
  });

  it('lets staff edit Preparer, Reviewer and team notes right in place and send for review in one step', async () => {
    mocks.api.updateReturn
      .mockResolvedValueOnce(record({ assigned_to: { id: 3, name: 'Example Preparer' } }))
      .mockResolvedValueOnce(record({ assigned_to: { id: 3, name: 'Example Preparer' }, reviewed_by: { id: 3, name: 'Example Preparer' } }))
      .mockResolvedValueOnce(record({ assigned_to: { id: 3, name: 'Example Preparer' }, reviewed_by: { id: 3, name: 'Example Preparer' }, notes: 'Check Schedule B' }));
    mocks.api.transitionReturn.mockResolvedValueOnce(record({
      stage: { id: 3, name: 'In Review', slug: 'in_review', color: null, is_terminal: false },
      reviewed_by: { id: 3, name: 'Example Preparer' },
    }));

    renderDetail();
    await screen.findByRole('heading', { name: 'Details & team' });

    await userEvent.selectOptions(screen.getByLabelText('Preparer'), '3');
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { assigned_to_id: 3 }));
    expect(await screen.findByText('Preparer updated.')).toBeTruthy();

    await userEvent.selectOptions(screen.getByLabelText('Reviewer'), '3');
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { reviewed_by_id: 3 }));
    expect(await screen.findByText('Reviewer updated.')).toBeTruthy();

    await userEvent.type(screen.getByLabelText('Notes for your team'), 'Check Schedule B');
    await userEvent.click(screen.getByRole('button', { name: 'Save notes' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { notes: 'Check Schedule B' }));

    await userEvent.click(screen.getByRole('button', { name: /Send for review/ }));
    await waitFor(() => expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 3));
    expect(await screen.findByText(/Sent to In Review for Example Preparer/)).toBeTruthy();
  });

  it('lets a preparer pick another staff reviewer when sending for review and moves the stage before assigning', async () => {
    const callOrder: string[] = [];
    mocks.api.transitionReturn.mockImplementationOnce(async () => {
      callOrder.push('transition');
      return record({ stage: { id: 3, name: 'In Review', slug: 'in_review', color: null, is_terminal: false } });
    });
    mocks.api.updateReturn.mockImplementationOnce(async () => {
      callOrder.push('assign');
      return record({
        stage: { id: 3, name: 'In Review', slug: 'in_review', color: null, is_terminal: false },
        reviewed_by: { id: 9, name: 'Sample Checker' },
      });
    });

    renderDetail();
    await screen.findByRole('heading', { name: 'Details & team' });

    // Colleague appears in Details & team Reviewer picker
    const detailsReviewer = screen.getByLabelText('Reviewer');
    await waitFor(() => expect(within(detailsReviewer).getByRole('option', { name: 'Sample Checker' })).toBeTruthy());

    // Clicking Send for review without a reviewer opens the hand-off picker with Sample Checker available
    await userEvent.click(screen.getByRole('button', { name: /Send for review/ }));
    const handoffReviewer = await screen.findByLabelText('Reviewer for this hand-off');
    expect(within(handoffReviewer).getByRole('option', { name: 'Sample Checker' })).toBeTruthy();
    await userEvent.selectOptions(handoffReviewer, '9');
    await userEvent.click(screen.getByRole('button', { name: /Confirm & send for review/ }));

    await waitFor(() => expect(screen.getByText('Sent to In Review for Sample Checker.')).toBeTruthy());
    expect(callOrder).toEqual(['transition', 'assign']);
    expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 3);
    expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { reviewed_by_id: 9 });
  });

  it('does not assign a reviewer when Send for review stage move is refused', async () => {
    mocks.api.transitionReturn.mockRejectedValueOnce(new ApiError('Signature required', 422, undefined, { code: 'signature_required_before_filing' }));

    renderDetail();
    await screen.findByRole('heading', { name: 'Details & team' });
    await userEvent.click(screen.getByRole('button', { name: /Send for review/ }));
    const handoffReviewer = await screen.findByLabelText('Reviewer for this hand-off');
    await waitFor(() => expect(within(handoffReviewer).getByRole('option', { name: 'Sample Checker' })).toBeTruthy());
    await userEvent.selectOptions(handoffReviewer, '9');
    await userEvent.click(screen.getByRole('button', { name: /Confirm & send for review/ }));

    expect(await screen.findByText('The taxpayer’s signature comes first.')).toBeTruthy();
    // The refusal goes straight to the setting.
    await userEvent.click(screen.getAllByRole('link', { name: 'Go to the Taxpayer’s signature setting' })[0]);
    expect(document.activeElement).toBe(screen.getByLabelText('Taxpayer’s signature'));
    expect(mocks.api.updateReturn).not.toHaveBeenCalled();
  });

  it('returns to the list with the same filters it was opened from', async () => {
    sessionStorage.setItem('tax-practice:3:1:return-list-search', '?type=notice&year=2026');
    renderDetail();
    await screen.findByRole('heading', { name: /2026 Individual/ });
    expect(screen.getByRole('link', { name: /All returns/ }).getAttribute('href')).toBe('/tax/returns?type=notice&year=2026');
  });

  it('never shows the last return while the next one loads, and drops the late answer', async () => {
    let finishFirst: (value: TaxReturnRecord) => void = () => undefined;
    mocks.api.getReturn.mockImplementation((id: number) => (id === 71
      ? new Promise<TaxReturnRecord>((resolve) => { finishFirst = resolve; })
      : Promise.resolve(record({ id: 72, client_display_name: 'Example Trading LLC', tax_year: 2025 }))));
    renderDetail();
    await userEvent.click(screen.getByRole('button', { name: 'Go /tax/returns/72' }));
    expect(await screen.findByText('Example Trading LLC')).toBeTruthy();
    await act(async () => { finishFirst(record()); });
    expect(screen.queryByText('Sample Taxpayer')).toBeNull();
    expect(screen.getByRole('heading', { name: /2025 Individual/ })).toBeTruthy();
  });

  it('records fees, an itemized line, and a discount with its reason', async () => {
    mocks.api.updateReturn.mockResolvedValue(record({ amount_paid_cents: 10000, payment_status: 'partially_paid', balance_due_cents: 13000, final_fee_cents: 23000 }));
    renderDetail('/tax/returns/71/fees');
    await userEvent.click(await screen.findByRole('button', { name: /Add a fee line/ }));
    await userEvent.type(screen.getByLabelText('Fee 1'), 'Schedule C');
    await userEvent.type(screen.getAllByLabelText('Amount ($)')[0], '30');
    await userEvent.type(screen.getByLabelText('Discount ($)'), '50');
    await userEvent.click(screen.getByRole('button', { name: 'Save fees' }));
    expect(await screen.findByText('Say why the discount was given.')).toBeTruthy();
    expect(mocks.api.updateReturn).not.toHaveBeenCalled();
    await userEvent.type(screen.getByLabelText('Reason for the discount'), 'Returning client');
    await userEvent.click(screen.getByRole('button', { name: 'Save fees' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, expect.objectContaining({
      base_fee_cents: 25000, fee_line_items: [{ label: 'Schedule C', amount_cents: 3000 }], discount_amount_cents: 5000,
      discount_reason: 'Returning client', payment_status: 'unpaid',
    })));
    // Payments are their own lines: saving a fee never sends a total paid.
    expect(mocks.api.updateReturn.mock.calls[0][1]).not.toHaveProperty('amount_paid_cents');
    expect(await screen.findByText('Saved.')).toBeTruthy();
  });

  it('records a payment as its own line, and takes one off with a reason', async () => {
    const recorded = { payment: CASH, ...payments({ payments: [CASH], paid_before_cents: 5000, recorded_cents: 15000, amount_paid_cents: 20000, balance_due_cents: 5000, payment_status: 'partially_paid' }) };
    mocks.api.recordPayment.mockResolvedValue(recorded);
    renderDetail('/tax/returns/71/fees');
    await userEvent.click(await screen.findByRole('button', { name: 'Record a payment' }));
    const dialog = screen.getByRole('dialog', { name: 'Record a payment' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record payment' }));
    expect(within(dialog).getByText('Enter the amount received, like 150.00.')).toBeTruthy();
    expect(mocks.api.recordPayment).not.toHaveBeenCalled();
    await userEvent.type(within(dialog).getByLabelText('Amount received ($)'), '150');
    await userEvent.type(within(dialog).getByLabelText('Receipt number (optional)'), '1042');
    mocks.api.listPayments.mockResolvedValue(recorded);
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record payment' }));
    await waitFor(() => expect(mocks.api.recordPayment).toHaveBeenCalledWith(71, {
      amount_cents: 15000, received_on: expect.stringMatching(/^\d{4}-\d{2}-\d{2}$/), payment_method: 'cash', reference: '1042', note: null,
      request_key: expect.stringMatching(/^[0-9a-f]{32}$/),
    }));
    expect(await screen.findByText('$150.00 recorded. $50.00 still owed.')).toBeTruthy();
    const list = screen.getByRole('list', { name: 'Payments' });
    expect(within(list).getByText(/receipt 1042/)).toBeTruthy();
    expect(within(list).getByText('Paid before')).toBeTruthy();

    mocks.api.removePayment.mockResolvedValue(payments({ payments: [{ ...CASH, removed_at: '2026-12-06T00:00:00Z', removed_by: 'Example Preparer', removal_reason: 'Typed twice' }], paid_before_cents: 5000, amount_paid_cents: 5000, balance_due_cents: 20000, payment_status: 'partially_paid' }));
    await userEvent.click(within(list).getByRole('button', { name: /Remove the \$150.00 payment/ }));
    const remove = screen.getByRole('dialog', { name: 'Remove the $150.00 payment?' });
    await userEvent.type(within(remove).getByLabelText('Why is it being removed?'), 'Typed twice');
    await userEvent.click(within(remove).getByRole('button', { name: 'Remove payment' }));
    await waitFor(() => expect(mocks.api.removePayment).toHaveBeenCalledWith(71, 301, 'Typed twice'));
    expect(await screen.findByText('The $150.00 payment was removed from the total.')).toBeTruthy();
  });

  it('says what was saved, not what was typed, when a payment had already gone through', async () => {
    renderDetail('/tax/returns/71/fees');
    const type = async (amount: string) => {
      await userEvent.click(await screen.findByRole('button', { name: 'Record a payment' }));
      const dialog = screen.getByRole('dialog', { name: 'Record a payment' });
      await userEvent.type(within(dialog).getByLabelText('Amount received ($)'), amount);
      await userEvent.click(within(dialog).getByRole('button', { name: 'Record payment' }));
    };
    const saved = { ...CASH, amount_cents: 10000 };
    const after = payments({ payments: [saved], recorded_cents: 10000, amount_paid_cents: 10000, balance_due_cents: 15000, payment_status: 'partially_paid' });
    mocks.api.recordPayment.mockResolvedValueOnce({ payment: saved, ...after });
    await type('150');
    expect(await screen.findByText('$100.00 recorded. $150.00 still owed.')).toBeTruthy();

    mocks.api.recordPayment.mockRejectedValueOnce(new ApiError('$100.00 was already recorded. Remove it to change it.', 409, undefined, { code: 'payment_already_recorded', payment: saved }));
    mocks.api.listPayments.mockResolvedValue(after);
    const reads = mocks.api.listPayments.mock.calls.length;
    await type('200');
    expect(await screen.findByText('$100.00 was already recorded. Remove it to change it.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    await waitFor(() => expect(mocks.api.listPayments.mock.calls.length).toBeGreaterThan(reads));
  });

  it('shows the issued invoice’s own amounts everywhere, and says when it was voided', async () => {
    const bill = { source: 'invoice' as const, fee_cents: 25000, paid_cents: 10000, credit_cents: 4000, overpaid_cents: 0, balance_cents: 11000, due_on: '2027-02-04' };
    // The return's own fee moved on and its paid amount is behind: neither is the bill.
    const behind = { linked_invoice_id: 401, final_fee_cents: 90000, amount_paid_cents: 0, balance_due_cents: 90000 };
    mocks.api.getReturn.mockResolvedValue(record({ ...behind, bill }));
    mocks.api.listPayments.mockResolvedValue(payments({ ...behind, bill, recorded_on: 'invoice' }));
    renderDetail('/tax/returns/71/fees');
    expect(await screen.findByText('Fee $250.00, paid $100.00, credit $40.00, still owed $110.00, due Feb 4, 2027.')).toBeTruthy();
    expect(await screen.findByText(/The invoice shows \$100.00 paid and \$110.00 still owed/)).toBeTruthy();
    const fee = screen.getByRole('region', { name: 'Fee' });
    expect(within(fee).getByText('$250.00')).toBeTruthy();
    expect(within(fee).getByText('$110.00')).toBeTruthy();
    expect(within(fee).getByText('Credit of $40.00.')).toBeTruthy();
    expect(within(fee).getByText(/Changing the fee here doesn’t change that invoice/)).toBeTruthy();
    expect(within(fee).queryByText('$900.00')).toBeNull();
    cleanup();

    const own = { source: 'voided_invoice' as const, fee_cents: 90000, paid_cents: 0, credit_cents: 0, overpaid_cents: 0, balance_cents: 90000, due_on: null };
    mocks.api.getReturn.mockResolvedValue(record({ ...behind, bill: own, bill_shared: true, portal_visible: true }));
    mocks.api.listPayments.mockResolvedValue(payments({ ...behind, bill: own, recorded_on: 'invoice' }));
    renderDetail('/tax/returns/71/fees');
    expect((await screen.findAllByText(/This invoice was voided. Unlink it or make a new one./)).length).toBeGreaterThan(0);
    expect(within(screen.getByTestId('client-bill-preview')).getByText('No bill, because this return’s invoice was voided.')).toBeTruthy();
    cleanup();

    // Hidden with a voided invoice: showing "the bill" would show the return and no bill.
    mocks.api.getReturn.mockResolvedValue(record({ ...behind, bill: own, bill_shared: false, portal_visible: false }));
    renderDetail('/tax/returns/71/fees');
    expect(await screen.findByText('There’s no bill to show the client, because this return’s invoice was voided.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Show this bill to the client' })).toBeNull();
    // Saving the fee again doesn't offer it either.
    mocks.api.updateReturn.mockResolvedValue(record({ ...behind, bill: own, bill_shared: false, portal_visible: false }));
    await userEvent.click(screen.getByRole('button', { name: 'Save fees' }));
    expect(await screen.findByText('Saved.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Show this bill to the client' })).toBeNull();
  });

  it('sends payments to the invoice when the return has one, so nothing is counted twice', async () => {
    mocks.api.listPayments.mockResolvedValue(payments({ recorded_on: 'invoice', amount_paid_cents: 10000, balance_due_cents: 15000 }));
    renderDetail('/tax/returns/71/fees');
    expect(await screen.findByText(/its payments are recorded on the invoice, in one place/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Record a payment' })).toBeNull();
  });

  it('shows the bill to the client only when staff choose it, together with the return', async () => {
    mocks.api.updateReturn.mockResolvedValue(record({ bill_shared: true, portal_visible: true }));
    renderDetail('/tax/returns/71/fees');
    expect(await screen.findByText('The client doesn’t see what they owe until you choose to show it.')).toBeTruthy();
    expect(screen.getByText('The client can’t see this bill yet. Showing this bill also shows the return: its progress, the documents you ask for and any files marked “Client can see it”.')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Show this bill to the client' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { bill_shared: true, portal_visible: true, bill_due_on: null }));
    expect(await screen.findByText('The client sees “Your bill” on this return in their portal.')).toBeTruthy();
    mocks.api.updateReturn.mockResolvedValue(record({ bill_shared: false, portal_visible: true }));
    await userEvent.click(screen.getByRole('button', { name: 'Stop showing the bill' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenLastCalledWith(71, { bill_shared: false }));
    expect(await screen.findByText('The client no longer sees this bill. They still see the return.')).toBeTruthy();
    // The return stays shown, so showing the bill again says only that.
    expect(screen.getByText('The client can’t see this bill yet.')).toBeTruthy();
  });

  it('offers to mark the return signed when the signed Form 8879 is added, and never does it alone', async () => {
    mocks.api.listDocuments.mockResolvedValue({ documents: [], nextAfterId: null });
    mocks.api.uploadDocument.mockResolvedValue({
      id: 92, tax_return_id: 71, tax_client_id: 5, category: 'other', filename: 'signed-8879.pdf', content_type: 'application/pdf', byte_size: 9,
      checksum_sha256: null, description: 'Signed signature form (Form 8879)', client_visible: false, scan_status: 'pending', scanned_at: null, downloadable: false,
      upload_source: 'staff', uploaded_by: null, created_at: '2026-12-02T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
    });
    renderDetail('/tax/returns/71/documents');
    const file = new File(['%PDF'], 'signed-8879.pdf', { type: 'application/pdf' });
    await userEvent.upload(await screen.findByLabelText('Choose files'), file);
    await userEvent.selectOptions(screen.getByLabelText('What is signed-8879.pdf?'), 'Signed signature form (Form 8879)');
    await userEvent.click(screen.getByRole('button', { name: /^Upload$/ }));
    await waitFor(() => expect(mocks.api.uploadDocument).toHaveBeenCalledWith(71, file, expect.objectContaining({ category: 'other', description: 'Signed signature form (Form 8879)' })));
    const offer = await screen.findByRole('group', { name: 'Signed form added' });
    expect(mocks.api.updateReturn).not.toHaveBeenCalled();
    const day = within(offer).getByLabelText('Day they signed');
    await userEvent.clear(day);
    await userEvent.type(day, '2026-12-01');
    mocks.api.updateReturn.mockResolvedValue(record({
      signature_status: 'signed',
      signed_at: '2026-12-01T00:00:00+10:00',
      review: {
        expected_updated_at: '2026-12-05T00:00:00.000000Z', approved_at: null, approved_by: null,
        before_rule: false, in_review: false, can_send_back: false, next_stage: null,
      },
    }));
    await userEvent.click(within(offer).getByRole('button', { name: /Mark the return signed on Dec 1, 2026/ }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { signature_status: 'signed', signed_at: expect.stringMatching(/^2026-12-01T00:00:00/) }));
    expect(await screen.findByText(/marked signed on Dec 1, 2026/)).toBeTruthy();
    expect(screen.getByText(/A reviewer needs to approve it before filing/)).toBeTruthy();
  });

  it('keeps unsaved filing edits when another panel saves', async () => {
    mocks.api.updateReturn.mockResolvedValue(record({ tax_outcome_status: 'no_balance', updated_at: '2026-12-08T00:00:00Z' }));
    renderDetail();
    await userEvent.type(await screen.findByLabelText('Guam DRT confirmation number'), 'DRT-UNSAVED-1');
    await userEvent.selectOptions(screen.getByLabelText('Result'), 'no_balance');
    await userEvent.click(screen.getByRole('button', { name: 'Save outcome' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { tax_outcome_status: 'no_balance', tax_outcome_amount_cents: 0, tax_outcome_notes: null }));
    expect(await screen.findByText('Saved.')).toBeTruthy();
    expect((screen.getByLabelText('Guam DRT confirmation number') as HTMLInputElement).value).toBe('DRT-UNSAVED-1');
  });

  it('lets an untouched filing field follow a signature marked in the stage panel, keeping typed confirmations', async () => {
    mocks.api.transitionReturn.mockRejectedValueOnce(new ApiError('Refused', 422, undefined, { code: 'signature_required_before_filing' }));
    mocks.api.updateReturn.mockResolvedValueOnce(record({ signature_status: 'signed', signed_at: '2026-12-08T00:00:00Z' }));
    renderDetail();
    await userEvent.type(await screen.findByLabelText('Guam DRT confirmation number'), 'DRT-TYPED-2');
    const move = screen.getByLabelText('Move to');
    await waitFor(() => expect(within(move).getByRole('option', { name: /Ready to File/ })).toBeTruthy());
    await userEvent.selectOptions(move, '2');
    await userEvent.click(screen.getByRole('button', { name: /Move return/ }));
    await userEvent.click(await screen.findByRole('button', { name: 'Mark as signed' }));
    await waitFor(() => expect((screen.getByLabelText('Taxpayer’s signature') as HTMLSelectElement).value).toBe('signed'));
    expect((screen.getByLabelText('Guam DRT confirmation number') as HTMLInputElement).value).toBe('DRT-TYPED-2');

    mocks.api.updateReturn.mockResolvedValueOnce(record({ signature_status: 'signed', drt_confirmation: 'DRT-TYPED-2' }));
    await userEvent.click(screen.getByRole('button', { name: /Save filing details/ }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenLastCalledWith(71, expect.objectContaining({ signature_status: 'signed', drt_confirmation: 'DRT-TYPED-2' })));
  });

  it('keeps unsaved fee edits when a payment sync reloads the return, and follows the return again once saved', async () => {
    mocks.user.organization_modules = ['org.tax_practice', 'org.firm_ops'];
    mocks.user.capabilities = ['manage_organization'];
    const linked = { tax_return_id: 71, linked: true, invoice_id: 401, invoice_number: 'INV-0042', status: 'sent', total: '250.0', amount_paid: '250.0', balance_due: '0.0', paid: true, invoice_recipient_id: 501, recipient_tax_practice_origin: true, finance_book_id: 9 };
    mocks.api.getInvoiceLink.mockResolvedValue(linked);
    mocks.api.syncInvoicePayment.mockResolvedValue({ return: { id: 71, amount_paid_cents: 25000, paid_at: null }, invoice_link: linked });
    renderDetail('/tax/returns/71/fees');
    const base = await screen.findByLabelText('Base fee ($)');
    expect((await screen.findByRole('link', { name: 'Open the bill' })).getAttribute('href')).toBe('/tools/invoices?invoice=401&finance_book_id=9&organization_id=1');
    await userEvent.clear(base);
    await userEvent.type(base, '300');
    mocks.api.getReturn.mockResolvedValue(record({ amount_paid_cents: 25000, payment_status: 'paid', updated_at: '2026-12-08T00:00:00Z' }));
    await userEvent.click(await screen.findByRole('button', { name: /Update paid amount/ }));
    await waitFor(() => expect(mocks.api.getReturn).toHaveBeenCalledTimes(2));
    // The edited base fee is kept, and the payments are read again.
    await waitFor(() => expect(mocks.api.listPayments).toHaveBeenCalledTimes(2));
    expect((screen.getByLabelText('Base fee ($)') as HTMLInputElement).value).toBe('300');

    mocks.api.updateReturn.mockResolvedValue(record({ base_fee_cents: 30000, amount_paid_cents: 25000, payment_status: 'paid' }));
    await userEvent.click(screen.getByRole('button', { name: 'Save fees' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, expect.objectContaining({ base_fee_cents: 30000 })));
    // The save never sends a stale copy of the synced payment.
    expect(mocks.api.updateReturn.mock.calls[0][1]).not.toHaveProperty('amount_paid_cents');
    expect(await screen.findByText('Saved.')).toBeTruthy();
    expect((screen.getByLabelText('Base fee ($)') as HTMLInputElement).value).toBe('300.00');
  });

  it('says when stages couldn’t load instead of claiming there are none', async () => {
    mocks.api.listWorkflowStages.mockRejectedValueOnce(new ApiError('Offline', 0));
    renderDetail();
    expect(await screen.findByText(/Stages couldn’t load, so the return can’t be moved right now/)).toBeTruthy();
    expect(within(screen.getByLabelText('Move to')).getByRole('option', { name: 'Stages couldn’t load' })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await within(screen.getByLabelText('Move to')).findByRole('option', { name: /Ready to File/ })).toBeTruthy();
    expect(screen.queryByText(/Stages couldn’t load/)).toBeNull();
  });

  it('shows the append-only history on its tab', async () => {
    mocks.api.listReturnEvents.mockResolvedValue([
      { id: 1, event_type: 'stage_changed', description: 'Stage changed to In Preparation', old_value: null, new_value: 'In Preparation', metadata: {}, actor_type: 'staff', actor_user_id: 3, actor_name: 'Example Preparer', occurred_at: '2026-12-02T00:00:00Z' },
    ]);
    renderDetail('/tax/returns/71/history');
    expect(await screen.findByText('Stage changed to In Preparation')).toBeTruthy();
    expect(screen.getByText(/can’t be edited or deleted/)).toBeTruthy();
    expect(screen.getByText(/Example Preparer/)).toBeTruthy();
    expect(document.body.textContent).not.toContain('ChST');
  });

  it('hides Invoice Center linking from an organization without Firm Operations and sends no request', async () => {
    renderDetail('/tax/returns/71/fees');
    await screen.findByRole('heading', { name: 'Payments received' });
    expect(screen.queryByRole('heading', { name: 'Invoice' })).toBeNull();
    expect(mocks.api.getInvoiceLink).not.toHaveBeenCalled();
  });
});

describe('Return page top strip', () => {
  it('shows who prepares and who reviews above the tabs, with a Hand over documents shortcut', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ assigned_to: { id: 3, name: 'Example Preparer' }, reviewed_by: { id: 9, name: 'Sample Checker' } }));
    renderDetail();
    const team = await screen.findByTestId('return-team-strip');
    expect(within(team).getByText('Preparer')).toBeTruthy();
    expect(within(team).getByText('Example Preparer')).toBeTruthy();
    expect(within(team).getByText('Reviewer')).toBeTruthy();
    expect(within(team).getByText('Sample Checker')).toBeTruthy();
    const tabs = screen.getByRole('navigation', { name: 'Return sections' });
    expect(team.compareDocumentPosition(tabs) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(screen.getByRole('link', { name: /Hand over documents/ }).getAttribute('href')).toBe('/tax/transmittals?new=1&client=5&return=71');
  });

  it('says Nobody yet when no one is assigned, and keeps the same tab names on every screen size', async () => {
    renderDetail();
    const team = await screen.findByTestId('return-team-strip');
    expect(within(team).getAllByText('Nobody yet')).toHaveLength(2);
    const tabs = screen.getByRole('navigation', { name: 'Return sections' });
    for (const label of ['Overview', 'Income sources', 'Fees and payments', 'Documents', 'Client consents', 'History']) {
      expect(within(tabs).getByRole('link', { name: label })).toBeTruthy();
    }
    expect(tabs.querySelector('.sm\\:hidden')).toBeNull();
  });
});


describe('Client status emails', () => {
  const readyToSign = stage({ id: 4, name: 'Ready to Sign', slug: 'ready_to_sign', position: 8, notify_client: true, platform_default_key: 'ready_to_sign' });

  it('shows what a move will email, and skips that one email when staff untick it', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([...STAGES, readyToSign]);
    mocks.api.previewClientEmail.mockResolvedValue({
      will_email: true, subject: 'Your tax return is ready for your review and signature', skip_reason: null, skip_label: null, hold_minutes: 5,
    });
    mocks.api.transitionReturn.mockResolvedValue(record({ stage: { id: 4, name: 'Ready to Sign', color: null, is_terminal: false } }));
    renderDetail();
    const select = await screen.findByLabelText('Move to');
    await waitFor(() => expect(within(select).getByRole('option', { name: 'Ready to Sign' })).toBeTruthy());
    await userEvent.selectOptions(select, '4');
    expect(await screen.findByText(/‘Your tax return is ready for your review and signature’/)).toBeTruthy();
    expect(mocks.api.previewClientEmail).toHaveBeenCalledWith(71, 4, expect.anything());
    const box = screen.getByRole('checkbox', { name: /Email the client/ });
    expect((box as HTMLInputElement).checked).toBe(true);
    // The notice comes before the button, so it is read before the move is made.
    const notice = screen.getByTestId('client-email-notice');
    const moveButton = screen.getByRole('button', { name: /Move return/ });
    expect(notice.compareDocumentPosition(moveButton) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(within(notice).getByRole('status').textContent).toMatch(/The client will be emailed/);
    await userEvent.click(box);
    expect(within(notice).getByRole('status').textContent).toMatch(/The client won’t be emailed about this move\./);
    await userEvent.click(moveButton);
    expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 4, { skipClientEmail: true });
    expect(await screen.findByText('Moved to Ready to Sign. The client wasn’t emailed.')).toBeTruthy();
  });

  it('says why the client won’t be emailed, and moves without asking', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([...STAGES, readyToSign]);
    mocks.api.previewClientEmail.mockResolvedValue({
      will_email: false, subject: 'Your tax return is ready for your review and signature', skip_reason: 'client_emails_off',
      skip_label: 'The client is set to no email', hold_minutes: 5,
    });
    mocks.api.transitionReturn.mockResolvedValue(record({ stage: { id: 4, name: 'Ready to Sign', color: null, is_terminal: false } }));
    renderDetail();
    const select = await screen.findByLabelText('Move to');
    await waitFor(() => expect(within(select).getByRole('option', { name: 'Ready to Sign' })).toBeTruthy());
    await userEvent.selectOptions(select, '4');
    expect(await screen.findByText(/The client won’t be emailed: The client is set to no email/)).toBeTruthy();
    expect(screen.queryByRole('checkbox', { name: /Email the client/ })).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: /Move return/ }));
    expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 4);
  });

  it('still lets staff move the return when the email data is missing or malformed', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([...STAGES, readyToSign]);
    // An older API or an outage: a bare list envelope, and no preview.
    mocks.api.listClientEmails.mockResolvedValue({ data: [], meta: {} } as never);
    mocks.api.previewClientEmail.mockResolvedValue(null as never);
    mocks.api.transitionReturn.mockResolvedValue(record({ stage: { id: 4, name: 'Ready to Sign', color: null, is_terminal: false } }));
    renderDetail();
    const select = await screen.findByLabelText('Move to');
    expect(await screen.findByText('No client emails yet.')).toBeTruthy();
    await waitFor(() => expect(within(select).getByRole('option', { name: 'Ready to Sign' })).toBeTruthy());
    await userEvent.selectOptions(select, '4');
    // No usable preview: assume the stage emails, so the skip box is still there.
    expect(await screen.findByRole('checkbox', { name: /Email the client/ })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: /Move return/ }));
    expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 4);
  });

  it('shows an email with a status this page doesn’t know yet', async () => {
    mocks.api.listClientEmails.mockResolvedValue(emailState({ client_emails: [{
      id: 5, status: 'bounced' as never, subject: 'We received your documents', skip_reason: null, skip_label: null, failure_reason: null,
      attempts: 0, stage_id: 2, sent_to_portal: null, created_by_id: 3, deliver_after: null, sent_at: null, skipped_at: null,
      created_at: '2026-12-22T01:00:00Z',
    }] }));
    renderDetail();
    const list = await screen.findByRole('list', { name: 'Client emails' });
    expect(within(list).getByText('Unknown')).toBeTruthy();
    expect(await screen.findByLabelText('Move to')).toBeTruthy();
  });

  it('never asks about email for a stage that doesn’t email the client', async () => {
    renderDetail();
    const select = await screen.findByLabelText('Move to');
    await waitFor(() => expect(within(select).getByRole('option', { name: 'In Review' })).toBeTruthy());
    await userEvent.selectOptions(select, '3');
    expect(screen.queryByTestId('client-email-notice')).toBeNull();
    expect(mocks.api.previewClientEmail).not.toHaveBeenCalled();
  });

  it('lists the return’s client emails, stops one still waiting and turns email off for the return', async () => {
    const waiting = {
      id: 9, status: 'pending' as const, subject: 'We need more information for your tax return', skip_reason: null, skip_label: null,
      failure_reason: null, attempts: 0, stage_id: 2, sent_to_portal: null, created_by_id: 3, deliver_after: '2026-12-22T01:05:00Z',
      sent_at: null, skipped_at: null, created_at: '2026-12-22T01:00:00Z',
    };
    const sent = { ...waiting, id: 8, status: 'sent' as const, subject: 'We received your documents', sent_at: '2026-12-21T01:05:00Z', sent_to_portal: true };
    mocks.api.listClientEmails.mockResolvedValue(emailState({ client_emails: [waiting, sent] }));
    mocks.api.skipClientEmail.mockResolvedValue({ ...waiting, status: 'skipped', skip_reason: 'staff_skipped', skip_label: 'Staff chose not to email the client' });
    mocks.api.setClientEmailsOff.mockResolvedValue(emailState({ client_emails_off: true }));
    renderDetail();
    const list = await screen.findByRole('list', { name: 'Client emails' });
    expect(within(list).getByText('We received your documents')).toBeTruthy();
    expect(within(list).getByText(/with a portal link/)).toBeTruthy();
    await userEvent.click(within(list).getByRole('button', { name: 'Don’t send' }));
    expect(mocks.api.skipClientEmail).toHaveBeenCalledWith(71, 9);
    expect(await within(list).findByText('Staff chose not to email the client')).toBeTruthy();
    expect(within(list).queryByRole('button', { name: 'Don’t send' })).toBeNull();

    await userEvent.click(screen.getByRole('checkbox', { name: /Don’t email this client about this return/ }));
    expect(mocks.api.setClientEmailsOff).toHaveBeenCalledWith(71, true);
    await waitFor(() => expect((screen.getByRole('checkbox', { name: /Don’t email this client about this return/ }) as HTMLInputElement).checked).toBe(true));
  });
});

describe('Preparer packet button', () => {
  const packetButton = () => screen.getByRole<HTMLButtonElement>('button', { name: /download preparer packet/i });

  it('follows uploads and deletes on the Documents tab without a reload', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ document_count: 0 }));
    mocks.api.listDocuments.mockResolvedValue({ documents: [], nextAfterId: null });
    mocks.api.uploadDocument.mockResolvedValue({
      id: 92, tax_return_id: 71, tax_client_id: 5, category: 'w2', filename: 'sample-w2.pdf', content_type: 'application/pdf',
      byte_size: 2048, checksum_sha256: 'a'.repeat(64), description: null, client_visible: false, scan_status: 'clean',
      scanned_at: '2026-12-02T00:00:00Z', downloadable: true, upload_source: 'staff', uploaded_by: { id: 3, name: 'Example Preparer' },
      created_at: '2026-12-02T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
    });
    mocks.api.deleteDocument.mockResolvedValue(undefined);
    renderDetail('/tax/returns/71/documents');

    await screen.findByRole('heading', { name: 'Documents' });
    expect(packetButton().disabled).toBe(true);

    const file = new File(['%PDF'], 'sample-w2.pdf', { type: 'application/pdf' });
    await userEvent.upload(screen.getByLabelText('Choose files'), file);
    await userEvent.selectOptions(screen.getByLabelText('What is sample-w2.pdf?'), 'w2');
    await userEvent.click(screen.getByRole('button', { name: /^Upload$/ }));
    await waitFor(() => expect(packetButton().disabled).toBe(false));
    expect(mocks.api.getReturn).toHaveBeenCalledTimes(1);

    await userEvent.click(await screen.findByRole('button', { name: 'Delete sample-w2.pdf' }));
    const dialog = screen.getByRole('dialog', { name: 'Delete sample-w2.pdf?' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Delete file' }));
    await waitFor(() => expect(packetButton().disabled).toBe(true));
  });

  it('keeps the count from an upload when an Edit details save answers with an older one', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ document_count: 0 }));
    mocks.api.listDocuments.mockResolvedValue({ documents: [], nextAfterId: null });
    mocks.api.uploadDocument.mockResolvedValue({
      id: 92, tax_return_id: 71, tax_client_id: 5, category: 'w2', filename: 'sample-w2.pdf', content_type: 'application/pdf',
      byte_size: 2048, checksum_sha256: 'a'.repeat(64), description: null, client_visible: false, scan_status: 'clean',
      scanned_at: '2026-12-02T00:00:00Z', downloadable: true, upload_source: 'staff', uploaded_by: { id: 3, name: 'Example Preparer' },
      created_at: '2026-12-02T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
    });
    // The save's answer was read before the upload landed, so it still says no documents.
    mocks.api.updateReturn.mockResolvedValue(record({ document_count: 0, priority: 'high' }));
    renderDetail('/tax/returns/71/documents');

    await screen.findByRole('heading', { name: 'Documents' });
    await userEvent.upload(screen.getByLabelText('Choose files'), new File(['%PDF'], 'sample-w2.pdf', { type: 'application/pdf' }));
    await userEvent.selectOptions(screen.getByLabelText('What is sample-w2.pdf?'), 'w2');
    await userEvent.click(screen.getByRole('button', { name: /^Upload$/ }));
    await waitFor(() => expect(packetButton().disabled).toBe(false));

    await userEvent.click(screen.getByRole('button', { name: 'Edit details' }));
    await userEvent.click(await screen.findByRole('button', { name: 'Save changes' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalled());
    expect(await screen.findByText('Changes saved.')).toBeTruthy();
    expect(screen.getByText('High priority')).toBeTruthy();
    expect(packetButton().disabled).toBe(false);
  });

});

describe('When the client sends a file while staff are on the page', () => {
  const portal = { portal_on: true, return_shown: true, uploads_on: true, client_has_login: true };
  const email = { will_email: true, subject: null, skip_reason: null, skip_label: null, hold_minutes: 5 };
  const waiting = {
    id: 301, label: '1099-INT', category: '1099_int', note: null, needed_by: null, status: 'needed', ask_round: 1, asked_at: '2026-12-10T00:00:00Z',
    asked_by: null, ask_again_reason: null, received_at: null, received_via: null, received_by: null, document: null, file_problem: null,
    cancelled_at: null, cancelled_by: null,
  };
  const sent = { ...waiting, status: 'received', received_at: '2026-12-12T00:00:00Z', received_via: 'portal', document: { id: 92, filename: 'interest.pdf', scan_status: 'clean' } };
  const packetButton = () => screen.getByRole<HTMLButtonElement>('button', { name: /download preparer packet/i });
  const staffFile = {
    id: 95, tax_return_id: 71, tax_client_id: 5, category: 'w2', filename: 'sample-w2.pdf', content_type: 'application/pdf', byte_size: 2048,
    checksum_sha256: 'a'.repeat(64), description: null, client_visible: false, scan_status: 'clean', scanned_at: '2026-12-02T00:00:00Z',
    downloadable: true, upload_source: 'staff', uploaded_by: { id: 3, name: 'Example Preparer' }, created_at: '2026-12-02T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
  };

  beforeEach(() => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    mocks.api.listDocuments.mockResolvedValue({ documents: [], nextAfterId: null });
    mocks.api.listDocumentRequests.mockResolvedValue({ document_requests: [waiting], email, portal });
  });
  afterEach(() => { vi.useRealTimers(); });

  /** The list's next look, a minute on, finds the client's file. */
  async function clientSends(): Promise<void> {
    mocks.api.listDocumentRequests.mockResolvedValue({ document_requests: [sent], email, portal });
    await act(async () => { await vi.advanceTimersByTimeAsync(61_000); });
    expect(screen.getByText('Everything you asked for is in.')).toBeTruthy();
  }

  it('keeps what staff have typed in Edit details, and still lets the packet be downloaded', async () => {
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    mocks.api.getReturn.mockResolvedValue(record({ document_count: 0 }));
    renderDetail('/tax/returns/71/documents');
    await screen.findByText('Waiting for 1 of 1 document.');
    await user.click(screen.getByRole('button', { name: 'Edit details' }));
    const form = await screen.findByLabelText<HTMLInputElement>('Form (optional)');
    await user.clear(form);
    await user.type(form, '1040-X');
    mocks.api.getReturn.mockResolvedValue(record({ document_count: 1 }));
    await clientSends();
    expect(screen.getByLabelText<HTMLInputElement>('Form (optional)').value).toBe('1040-X');
    await user.click(screen.getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(packetButton().disabled).toBe(false));
  });

  it('never puts back an older document count over an upload made here meanwhile', async () => {
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    mocks.api.getReturn.mockResolvedValue(record({ document_count: 0 }));
    mocks.api.uploadDocument.mockResolvedValue(staffFile);
    renderDetail('/tax/returns/71/documents');
    await screen.findByText('Waiting for 1 of 1 document.');
    let answer: (value: unknown) => void = () => undefined;
    mocks.api.getReturn.mockImplementationOnce(() => new Promise((resolve) => { answer = resolve; }));
    await clientSends();
    await user.upload(screen.getByLabelText('Choose files'), new File(['%PDF'], 'sample-w2.pdf', { type: 'application/pdf' }));
    await user.selectOptions(screen.getByLabelText('What is sample-w2.pdf?'), 'w2');
    await user.click(screen.getByRole('button', { name: /^Upload$/ }));
    await waitFor(() => expect(packetButton().disabled).toBe(false));
    mocks.api.getReturn.mockResolvedValue(record({ document_count: 2 }));
    await act(async () => { answer(record({ document_count: 0 })); await vi.advanceTimersByTimeAsync(10); });
    expect(packetButton().disabled).toBe(false);
    expect(mocks.api.getReturn).toHaveBeenCalledTimes(3);
  });
});

describe('Deleting a copy of something the client was asked for', () => {
  const file = (id: number, filename: string) => ({
    id, tax_return_id: 71, tax_client_id: 5, category: 'w2', filename, content_type: 'application/pdf', byte_size: 2048,
    checksum_sha256: 'a'.repeat(64), description: null, client_visible: true, scan_status: 'clean', scanned_at: '2026-12-02T00:00:00Z',
    downloadable: true, upload_source: 'portal', uploaded_by: null, created_at: '2026-12-02T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
  });
  const list = (item: object) => ({
    document_requests: [{
      id: 301, label: 'W-2', category: 'w2', note: null, needed_by: null, status: 'needed', ask_round: 1, asked_at: '2026-12-01T00:00:00Z',
      asked_by: null, ask_again_reason: null, received_at: null, received_via: null, received_by: null, document: null, file_problem: null,
      cancelled_at: null, cancelled_by: null, ...item,
    }],
    email: { will_email: true, subject: null, skip_reason: null, skip_label: null, hold_minutes: 5 },
    portal: { portal_on: true, return_shown: true, uploads_on: true, client_has_login: true },
  });

  async function deleteFirstCopy(): Promise<void> {
    mocks.api.getReturn.mockResolvedValue(record({ document_count: 2 }));
    mocks.api.listDocuments.mockResolvedValue({ documents: [file(91, 'w2.pdf'), file(92, 'w2-again.pdf')], nextAfterId: null });
    mocks.api.listDocumentRequests.mockResolvedValue(list({ status: 'received', received_at: '2026-12-02T00:00:00Z', received_via: 'portal', document: { id: 91, filename: 'w2.pdf', scan_status: 'clean' } }));
    mocks.api.deleteDocument.mockResolvedValue({ document: file(91, 'w2.pdf'), storage_purged: true, asked_for_again: [{ id: 301, label: 'W-2' }] });
    renderDetail('/tax/returns/71/documents');
    await screen.findByText('Everything you asked for is in.');
    await userEvent.click(await screen.findByRole('button', { name: 'Delete w2.pdf' }));
    const confirm = screen.getByRole('dialog', { name: 'Delete w2.pdf?' });
    expect(within(confirm).getByText('This is the file for “W-2”. Deleting it asks the client for it again.')).toBeTruthy();
    mocks.api.listDocuments.mockResolvedValue({ documents: [file(92, 'w2-again.pdf')], nextAfterId: null });
    mocks.api.listDocumentRequests.mockResolvedValue(list({ ask_again_reason: 'the file we had was removed' }));
    await userEvent.click(within(confirm).getByRole('button', { name: 'Delete file' }));
  }

  it('lets staff put the other copy on it right away', async () => {
    await deleteFirstCopy();
    await userEvent.click(await screen.findByRole('button', { name: 'We have it in another file' }));
    const dialog = await screen.findByRole('dialog', { name: 'Mark “W-2” received' });
    expect((await within(dialog).findByLabelText<HTMLSelectElement>('Which file?')).value).toBe('92');
    mocks.api.receiveDocumentRequest.mockResolvedValue(list({ status: 'received', received_at: '2026-12-03T00:00:00Z', received_via: 'staff_file', document: { id: 92, filename: 'w2-again.pdf', scan_status: 'clean' } }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Mark received' }));
    await waitFor(() => expect(mocks.api.receiveDocumentRequest).toHaveBeenCalledWith(71, expect.objectContaining({ id: 301, status: 'needed' }), { document_id: 92 }));
    expect(await screen.findByText('“W-2” is marked received.')).toBeTruthy();
    expect(screen.queryByText(/is back on the client’s list/)).toBeNull();
  });

  it('doesn’t say the client is asked while the return is hidden from them', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ document_count: 1 }));
    mocks.api.listDocuments.mockResolvedValue({ documents: [file(91, 'w2.pdf')], nextAfterId: null });
    mocks.api.listDocumentRequests.mockResolvedValue({
      ...list({ status: 'received', received_at: '2026-12-02T00:00:00Z', received_via: 'staff_file', document: { id: 91, filename: 'w2.pdf', scan_status: 'clean' } }),
      portal: { portal_on: true, return_shown: false, uploads_on: true, client_has_login: true },
    });
    renderDetail('/tax/returns/71/documents');
    await screen.findByText('Everything you asked for is in.');
    await userEvent.click(await screen.findByRole('button', { name: 'Delete w2.pdf' }));
    expect(screen.getByRole('dialog', { name: 'Delete w2.pdf?' }).textContent).toContain('back on this return’s list as needed. The client can’t see that list');
  });

  it('says so instead when the client has sent it again meanwhile', async () => {
    await deleteFirstCopy();
    const button = await screen.findByRole('button', { name: 'We have it in another file' });
    mocks.api.listDocumentRequests.mockResolvedValue(list({ status: 'received', received_at: '2026-12-03T00:00:00Z', received_via: 'portal', document: { id: 93, filename: 'w2-new.pdf', scan_status: 'pending' } }));
    await userEvent.click(button);
    expect(await screen.findByText('“W-2” is no longer waiting, so there’s nothing to choose. The list below is up to date.')).toBeTruthy();
    expect(screen.queryByRole('dialog', { name: /^Mark/ })).toBeNull();
  });
});

describe('Asking from another page', () => {
  it('opens “Ask for a document” from its link, and closing it leaves the Documents tab', async () => {
    mocks.api.listDocuments.mockResolvedValue({ documents: [], nextAfterId: null });
    renderDetail('/tax/returns/71/documents?ask=1');
    const dialog = await screen.findByRole('dialog', { name: 'Ask for a document' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(screen.getByRole('heading', { name: 'Asked of the client' })).toBeTruthy();
  });
});
