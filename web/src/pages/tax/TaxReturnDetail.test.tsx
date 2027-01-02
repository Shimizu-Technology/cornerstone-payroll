// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useNavigate } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxBillDelivery, TaxClientEmail, TaxClientEmailState, TaxReturnDetail as TaxReturnRecord, TaxReturnPayment, TaxReturnPayments, TaxWorkflowStage } from '@/services/tax-practice';
import { TaxReturnDetail } from './TaxReturnDetail';

const mocks = vi.hoisted(() => ({
  api: {
    getReturn: vi.fn(), refreshReturn: vi.fn(), previewBill: vi.fn(), sendBill: vi.fn(), updateReturn: vi.fn(), moveReturn: vi.fn(), listWorkflowStages: vi.fn(), listReturnEvents: vi.fn(),
    listReturns: vi.fn(),
    createIncomeSource: vi.fn(), updateIncomeSource: vi.fn(), deleteIncomeSource: vi.fn(), listDocuments: vi.fn(), uploadDocument: vi.fn(), deleteDocument: vi.fn(), downloadPreparerPacket: vi.fn(),
    listConsentsWithForms: vi.fn(), getInvoiceLink: vi.fn(), syncInvoicePayment: vi.fn(), listClients: vi.fn(), listPayments: vi.fn(), recordPayment: vi.fn(), removePayment: vi.fn(), correctPaidBefore: vi.fn(),
    listClientEmails: vi.fn(), previewClientEmail: vi.fn(), skipClientEmail: vi.fn(), setClientEmailsOff: vi.fn(),
    listDocumentRequests: vi.fn(), receiveDocumentRequest: vi.fn(), listClientReturns: vi.fn(), listStaffMembers: vi.fn(),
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

/** What a move sends unless staff saw "Email the client" and left it on. */
const NO_EMAIL = { skipClientEmail: true, realSkipReason: true };
function queued(overrides: Partial<TaxClientEmail> = {}): TaxClientEmail {
  return {
    id: 12, status: 'pending', subject: 'Your tax return is ready for your review and signature', skip_reason: null, skip_label: null,
    failure_reason: null, attempts: 0, stage_id: 4, sent_to_portal: null, created_by_id: 3, deliver_after: '2026-12-22T01:05:00Z',
    sent_at: null, skipped_at: null, created_at: '2026-12-22T01:00:00Z', ...overrides,
  };
}
const STAFF_SKIPPED = queued({ status: 'skipped', skip_reason: 'staff_skipped', skip_label: 'Staff chose not to email the client' });

const status = () => screen.findByRole('combobox', { name: /^Status for/ });
const person = () => screen.findByRole('combobox', { name: /^Person assigned to/ });
const nextStep = () => screen.findByRole('region', { name: 'Next step' });
const section = (name: string | RegExp) => screen.findByRole('region', { name });
/** The header's picker, once the firm's stages are in it. */
async function pickStage(name: string): Promise<void> {
  const select = await status();
  await waitFor(() => expect(within(select).getByRole('option', { name })).toBeTruthy());
  await userEvent.selectOptions(select, name);
}
const notes = () => screen.findByRole<HTMLTextAreaElement>('textbox', { name: 'Notes for the team' });
const openDetails = async () => userEvent.click(await screen.findByRole('button', { name: 'Details' }));

function renderDetail(path = '/tax/returns/71') {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={context}>
        <GoTo path="/tax/returns/72" />
        <GoTo path="/tax/returns/71/consents" />
        <GoTo path="/tax/returns/71/history" />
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
  mocks.api.listDocuments.mockResolvedValue({ documents: [], nextAfterId: null });
  mocks.api.listConsentsWithForms.mockResolvedValue({ consents: [], firmForms: [] });
  mocks.api.listClientReturns.mockResolvedValue({ returns: [], total: 0 });
  mocks.api.listReturnEvents.mockResolvedValue([]);
  mocks.api.listStaffMembers.mockRejectedValue(new ApiError('Not here', 404));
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
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

describe('Signature before filing', () => {
  it('says a refused stage move in the server’s words, with what puts it right, then moves', async () => {
    mocks.api.moveReturn.mockRejectedValueOnce(new ApiError('The return needs a signed or waived signature before it can be filed or enter this stage', 422, undefined, { code: 'signature_required_before_filing' }));
    renderDetail();
    await pickStage('Ready to File');
    expect(await screen.findByText('The return needs a signed or waived signature before it can be filed or enter this stage. It stayed where it was.')).toBeTruthy();
    expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 2, NO_EMAIL);
    expect(screen.getByRole('button', { name: 'Add the signed form' })).toBeTruthy();

    // One press: the signature and the move that waited for it are one save.
    mocks.api.moveReturn.mockResolvedValue({ return: record({ signature_status: 'signed', stage: { id: 2, name: 'Ready to File', color: null, is_terminal: false } }), previous_stage_id: 1, client_email: null });
    await userEvent.click(screen.getByRole('button', { name: 'Mark as signed' }));
    expect(await screen.findByText('Moved to Ready to File. It’s marked signed.')).toBeTruthy();
    expect(mocks.api.moveReturn).toHaveBeenLastCalledWith(71, 2, {
      ...NO_EMAIL, facts: { signature_status: 'signed' }, expected: expect.objectContaining({ stage_id: 1, signature_status: 'requested', filing_status: 'not_filed' }),
    });
    expect(mocks.api.updateReturn).not.toHaveBeenCalled();
  });

  it('keeps the way to try again when nobody answered, and takes in what somebody else changed', async () => {
    mocks.api.moveReturn.mockRejectedValueOnce(new ApiError('The signature comes first', 422, undefined, { code: 'signature_required_before_filing' }));
    renderDetail();
    await pickStage('Ready to File');
    const mark = await screen.findByRole('button', { name: 'Mark as signed' });
    mocks.api.moveReturn.mockRejectedValueOnce(new TypeError('Failed to fetch'));
    await userEvent.click(mark);
    expect(await screen.findByText('We couldn’t tell whether it was saved. Try again: it’s saved only once.')).toBeTruthy();
    const latest = record({ signature_status: 'waived', stage: { id: 3, name: 'In Review', color: null, is_terminal: false }, updated_at: '2026-12-09T00:00:00Z' });
    mocks.api.moveReturn.mockRejectedValueOnce(new ApiError('Someone else changed this return while you had this open.', 409, undefined, { code: 'return_changed', return: latest }));
    await userEvent.click(screen.getByRole('button', { name: 'Mark as signed' }));
    expect(await screen.findByText(/^Someone else changed this return while you had this open, so your change to the return wasn’t saved\. It’s in In Review, its signature is “Waived” and its filing is “Not filed” now\./)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Mark as signed' })).toBeNull();
  });

  it('takes the signature warning away when somebody else changed the return, still unsigned', async () => {
    mocks.api.moveReturn.mockRejectedValueOnce(new ApiError('The signature comes first', 422, undefined, { code: 'signature_required_before_filing' }));
    renderDetail();
    await pickStage('Ready to File');
    const latest = record({ stage: { id: 3, name: 'In Review', color: null, is_terminal: false }, updated_at: '2026-12-09T00:00:00Z' });
    mocks.api.moveReturn.mockRejectedValueOnce(new ApiError('Someone else changed this return while you had this open.', 409, undefined, { code: 'return_changed', return: latest }));
    await userEvent.click(await screen.findByRole('button', { name: 'Mark as signed' }));
    expect(await screen.findByText(/^Someone else changed this return while you had this open/)).toBeTruthy();
    expect(screen.queryByText(/The signature comes first/)).toBeNull();
    expect(screen.queryByRole('button', { name: 'Mark as signed' })).toBeNull();
  });

  it('takes the signature warning away when marking it signed is refused for another reason', async () => {
    mocks.api.moveReturn.mockRejectedValueOnce(new ApiError('The signature comes first', 422, undefined, { code: 'signature_required_before_filing' }));
    renderDetail();
    await pickStage('Ready to File');
    mocks.api.moveReturn.mockRejectedValueOnce(new ApiError('That status isn’t used anymore', 422));
    await userEvent.click(await screen.findByRole('button', { name: 'Mark as signed' }));
    expect(await screen.findByText('That status isn’t used anymore. Nothing was saved.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Mark as signed' })).toBeNull();
  });

  it('links to payroll agency letters for someone who can open them', async () => {
    mocks.user.capabilities = ['payroll_operations'];
    mocks.api.getReturn.mockResolvedValue(record({ return_type: 'notice' }));
    renderDetail();
    await openDetails();
    await userEvent.click(await screen.findByRole('button', { name: 'Which letters go where' }));
    expect(screen.getByRole('link', { name: 'Tax agency letters' }).getAttribute('href')).toBe('/app/agency-notices');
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

  it('says a refused filing in the server’s words, in the form, with the way to fix it, and keeps what was typed', async () => {
    mocks.api.updateReturn.mockRejectedValueOnce(new ApiError('The signature comes first', 422, undefined, { code: 'signature_required_before_filing' }));
    renderDetail();
    await userEvent.click(await screen.findByRole('button', { name: 'Change signature or filing' }));
    const dialog = screen.getByRole('dialog', { name: 'Signature and filing' });
    await userEvent.selectOptions(within(dialog).getByLabelText('Filing'), 'filed_drt');
    await userEvent.type(within(dialog).getByLabelText('Guam DRT confirmation number'), 'DRT-0001');
    expect(within(dialog).getByText(/set the signature to Signed or Waived too/)).toBeTruthy();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save filing details' }));
    expect(await within(dialog).findByText('The signature comes first. Nothing was saved.')).toBeTruthy();
    expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, {
      signature_status: 'requested', filing_status: 'filed_drt', drt_confirmation: 'DRT-0001', irs_confirmation: null, filed_at: expect.any(String),
    });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Mark as signed' }));
    mocks.api.updateReturn.mockResolvedValue(record({ signature_status: 'signed', filing_status: 'filed_drt', filed_at: '2026-12-08T00:00:00Z', drt_confirmation: 'DRT-0001' }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save filing details' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenLastCalledWith(71, expect.objectContaining({ signature_status: 'signed', filing_status: 'filed_drt', drt_confirmation: 'DRT-0001' })));
    expect(await screen.findByText('Signature and filing saved.')).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it('sends a filing the review rule stops to the reviewer', async () => {
    mocks.api.updateReturn.mockRejectedValueOnce(new ApiError('Someone else must review this return first', 422, undefined, { code: 'tax_review_required' }));
    mocks.api.moveReturn.mockResolvedValue({ return: record({ stage: { id: 3, name: 'In Review', color: null, is_terminal: false } }), previous_stage_id: 1, client_email: null });
    mocks.api.getReturn.mockResolvedValue(record({ signature_status: 'signed', reviewed_by: { id: 9, name: 'Sample Checker' } }));
    renderDetail();
    await userEvent.click(await screen.findByRole('button', { name: 'Change signature or filing' }));
    await userEvent.selectOptions(screen.getByLabelText('Filing'), 'filed_drt');
    await userEvent.click(screen.getByRole('button', { name: 'Save filing details' }));
    const dialog = screen.getByRole('dialog');
    expect(await within(dialog).findByText('Someone else must review this return first. Nothing was saved.')).toBeTruthy();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send for review' }));
    await waitFor(() => expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 3, NO_EMAIL));
  });
});

describe('Notice Responses', () => {
  it('gives no warning on a letter already logged, and keeps which letters go where one press away', async () => {
    mocks.api.getReturn.mockResolvedValue(record({
      return_type: 'notice', notice_category: 'income_tax', notice_number: 'CP2000',
      notice_routing: { handled_in_tax_practice: ['income_tax', 'guam_grt'], payroll_agency_notice_forms: ['941', 'W-1', 'SSA', 'W-2'], payroll_destination: 'Payroll Agency Notices', message: '', cross_reference_fields: [] },
    }));
    renderDetail();
    const cue = await screen.findByRole('region', { name: 'Where this notice belongs' });
    expect(within(cue).queryByText(/Log it in Tax agency letters, not here/)).toBeNull();
    expect(within(cue).queryByText(/Is this an employer payroll notice/)).toBeNull();
    // The rest is one press away, so the letter itself comes first.
    await userEvent.click(within(cue).getByRole('button', { name: 'Which letters go where' }));
    expect(within(cue).getByText(/Notices about Forms 941, W-1, and W-2, SSA filings, and Guam DOL letters belong in Tax agency letters/)).toBeTruthy();
    // On the return's page the reference field is under Edit details, not "below".
    expect(within(cue).getByText(/“Payroll notice reference” under Edit details/)).toBeTruthy();
    expect(within(cue).getByText(/Income tax and Guam GRT notices stay here/)).toBeTruthy();
  });

  it('has no review or signature, and its answer-by date is set right at the top', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ return_type: 'notice', due_on: null }));
    renderDetail();
    const date = await screen.findByLabelText('Answer by');
    const answer = await section('Answer');
    expect(within(answer).queryByText('Reviewed')).toBeNull();
    expect(within(answer).queryByText('Signed form')).toBeNull();
    expect(screen.queryByText(/signature/i)).toBeNull();
    await userEvent.type(date, '2027-02-10');
    mocks.api.updateReturn.mockResolvedValue(record({ return_type: 'notice', due_on: '2027-02-10' }));
    await userEvent.click(screen.getByRole('button', { name: 'Save date' }));
    expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { due_on: '2027-02-10' });
    expect(await screen.findByText('Answer by Feb 10, 2027. Saved.')).toBeTruthy();
  });

  it('keeps edits in the dialog and retries against the latest values after a conflict', async () => {
    const original = record({
      return_type: 'notice', form_type: 'The original subject', agency_name: 'Social Security', jurisdiction: 'federal',
      edit_fields: { letter_subject: 'The original subject', return_type: 'notice' },
    });
    const latest = { ...original, form_type: 'A colleague’s correction', edit_fields: { letter_subject: 'A colleague’s correction', return_type: 'notice' } };
    mocks.api.getReturn.mockResolvedValue(original);
    mocks.api.updateReturn
      .mockRejectedValueOnce(new ApiError('Someone changed these details', 409, undefined, {
        code: 'letter_stale', changed_fields: ['letter_subject'], return: latest,
      }))
      .mockResolvedValueOnce({ ...latest, form_type: 'My correction' });
    renderDetail('/tax/returns/71?edit=1');
    const dialog = await screen.findByRole('dialog');
    const subject = within(dialog).getByRole('textbox', { name: 'What the letter is about' });
    fireEvent.change(subject, { target: { value: 'My correction' } });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    expect(await within(dialog).findByText(/Someone changed what the letter is about/)).toBeTruthy();
    expect((subject as HTMLInputElement).value).toBe('My correction');
    expect(screen.getByText(/2026 Notice response · A colleague’s correction/)).toBeTruthy();
    expect(screen.getByText('Social Security', { selector: 'span' })).toBeTruthy();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    expect(mocks.api.updateReturn).toHaveBeenLastCalledWith(71, {}, {
      expected_fields: latest.edit_fields, letter: { subject: 'My correction' },
    });
    expect(await screen.findByText(/2026 Notice response · My correction/)).toBeTruthy();
  });

  it('shows the date error on Answer by and clears it on the next edit', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ return_type: 'notice', due_on: null }));
    renderDetail();
    const date = await screen.findByLabelText('Answer by');
    await userEvent.type(date, '0207-01-12');
    await userEvent.click(screen.getByRole('button', { name: 'Save date' }));
    expect(await screen.findByText('Enter a date with a year from 1990 to 2100.')).toBeTruthy();
    expect(date.getAttribute('aria-invalid')).toBe('true');
    expect(mocks.api.updateReturn).not.toHaveBeenCalled();
    fireEvent.change(date, { target: { value: '2027-01-12' } });
    expect(date.getAttribute('aria-invalid')).toBe('false');
  });

  it('writes down that a letter needs no signature when its answer is recorded', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ return_type: 'notice', signature_status: 'not_needed' }));
    mocks.api.updateReturn.mockResolvedValue(record({ return_type: 'notice', signature_status: 'waived', filing_status: 'filed_drt' }));
    renderDetail();
    await userEvent.click(await screen.findByRole('button', { name: 'Change the answer' }));
    const dialog = screen.getByRole('dialog', { name: 'Mark as answered' });
    expect(within(dialog).queryByLabelText('Taxpayer’s signature')).toBeNull();
    await userEvent.selectOptions(within(dialog).getByLabelText('How it was sent'), 'filed_drt');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save the answer' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, expect.objectContaining({ signature_status: 'waived', filing_status: 'filed_drt' })));
  });

  it.each([
    ['tax_return_duplicate', /This client already has a 2026 individual return on Form 1040/, { tax_year: ['has already been taken'] }],
    ['tax_client_archived', /This client is archived/, { tax_year: ['has already been taken'] }],
    ['tax_return_invalid', /Check the agency and save again/, { letter_agency: ['is not included in the list'] }],
    ['tax_return_invalid', /Check the notice number and save again/, { notice_number: ['is only for Notice Responses'] }],
  ] as const)('explains a refused edit in plain words (%s)', async (code, message, fields) => {
    mocks.api.updateReturn.mockRejectedValue(new ApiError('Validation failed', 422, undefined, { code, field_errors: fields }));
    renderDetail('/tax/returns/71?edit=1');
    const dialog = await screen.findByRole('dialog');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    expect((await within(dialog).findByRole('alert')).textContent).toMatch(message);
    expect(dialog.textContent).not.toMatch(/has already been taken|is not included in the list|is only for Notice Responses/);
  });

  it('shows no routing cue on an ordinary return', async () => {
    renderDetail();
    await screen.findByRole('heading', { level: 1, name: 'Sample Taxpayer' });
    expect(screen.queryByRole('region', { name: 'Where this notice belongs' })).toBeNull();
  });
});

describe('Return page', () => {
  it('says whose it is, what it is, when it’s due and how to reach them', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ client: { short_name: 'Sample', phone: '671-555-0100', email: 'sample@example.com', mailing_address: '12 Example Street, Hagåtña' } }));
    renderDetail();
    expect(await screen.findByRole('heading', { level: 1, name: 'Sample Taxpayer' })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Sample Taxpayer' }).getAttribute('href')).toBe('/tax/clients/5');
    expect(screen.getByText(/Due Apr 15, 2027/)).toBeTruthy();
    expect(screen.getByRole('link', { name: '671-555-0100' }).getAttribute('href')).toBe('tel:6715550100');
    expect(screen.getByText('sample@example.com')).toBeTruthy();
    expect(screen.getByText('12 Example Street, Hagåtña')).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'What Sample can see' })).toBeTruthy();
    // No tabs: everything is on the page.
    expect(screen.queryByRole('navigation', { name: 'Return sections' })).toBeNull();
    for (const name of ['Papers', 'Our fee', 'Review, signature, filing', 'Income sources', 'Notes for the team', 'Also for Sample', 'History']) {
      expect(screen.getByRole('heading', { level: 2, name })).toBeTruthy();
    }
    await openDetails();
    expect(screen.getByText('All dates and times on this page are Guam time.')).toBeTruthy();
    expect(document.body.textContent).not.toContain('ChST');
  });

  it('changes who has it, the reviewer and the notes right in place', async () => {
    const assigned = { assigned_to: { id: 3, name: 'Example Preparer' } };
    const reviewed = { ...assigned, reviewed_by: { id: 9, name: 'Sample Checker' } };
    mocks.api.updateReturn
      .mockResolvedValueOnce(record(assigned))
      .mockResolvedValueOnce(record(reviewed))
      .mockResolvedValueOnce(record({ ...reviewed, notes: 'Check Schedule B' }));
    renderDetail();
    await userEvent.selectOptions(await person(), '3');
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { assigned_to_id: 3 }));
    expect(await screen.findByText('Example Preparer has it now.')).toBeTruthy();

    await openDetails();
    await userEvent.selectOptions(screen.getByLabelText('Reviewer'), '9');
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { reviewed_by_id: 9 }));
    expect(await screen.findByText('Sample Checker will review it.')).toBeTruthy();

    await userEvent.type(await notes(), 'Check Schedule B');
    await userEvent.click(screen.getByRole('button', { name: 'Save notes' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { notes: 'Check Schedule B' }));
    expect(await screen.findByText('Notes saved.')).toBeTruthy();
  });

  it('sends for review with who in one press, and moves the stage before naming the reviewer', async () => {
    const callOrder: string[] = [];
    const inReview = { stage: { id: 3, name: 'In Review', slug: 'in_review', color: null, is_terminal: false } };
    mocks.api.getReturn.mockResolvedValue(record({ next_step: { key: 'prepare', waiting_on: 'us', text: 'Prepare the return', detail: null } }));
    mocks.api.moveReturn.mockImplementationOnce(async () => { callOrder.push('transition'); return { return: record(inReview), previous_stage_id: 1, client_email: null }; });
    mocks.api.updateReturn.mockImplementationOnce(async () => { callOrder.push('assign'); return record({ ...inReview, reviewed_by: { id: 9, name: 'Sample Checker' } }); });
    renderDetail();
    const box = await nextStep();
    const reviewer = within(box).getByLabelText('Who reviews it');
    await waitFor(() => expect(within(reviewer).getByRole('option', { name: 'Sample Checker' })).toBeTruthy());
    await userEvent.selectOptions(reviewer, '9');
    await userEvent.click(await within(box).findByRole('button', { name: 'Send for review' }));
    expect(await screen.findByText('Sent to In Review for Sample Checker.')).toBeTruthy();
    expect(callOrder).toEqual(['transition', 'assign']);
    expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 3, NO_EMAIL);
    expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { reviewed_by_id: 9 });
  });

  it('asks who reviews it when the stage picker sends it to review, and names nobody when the move is refused', async () => {
    mocks.api.moveReturn.mockRejectedValueOnce(new ApiError('Signature required', 422, undefined, { code: 'signature_required_before_filing' }));
    renderDetail();
    await pickStage('In Review');
    const dialog = await screen.findByRole('dialog', { name: 'Send for review' });
    await userEvent.selectOptions(within(dialog).getByLabelText('Who should review it?'), '9');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send for review' }));
    expect(await screen.findByText('Signature required. It stayed where it was.')).toBeTruthy();
    expect(mocks.api.updateReturn).not.toHaveBeenCalled();
  });

  it('returns to the list with the same filters it was opened from', async () => {
    sessionStorage.setItem('tax-practice:3:1:return-list-search', '?type=notice&year=2026');
    renderDetail();
    expect((await screen.findByRole('link', { name: 'Back to Letters' })).getAttribute('href')).toBe('/tax/returns?type=notice&year=2026');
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
    expect(screen.getByText(/2025 Individual/)).toBeTruthy();
  });

  it('records fees, an itemized line, and a discount with its reason', async () => {
    mocks.api.updateReturn.mockResolvedValue(record({ amount_paid_cents: 10000, payment_status: 'partially_paid', balance_due_cents: 13000, final_fee_cents: 23000 }));
    renderDetail('/tax/returns/71/fees');
    await userEvent.click(await screen.findByRole('button', { name: 'Change the fee' }));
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
    expect(await screen.findByText('Fee saved.')).toBeTruthy();
  });

  it('records a payment as its own line, and takes one off with a reason', async () => {
    const recorded = { payment: CASH, ...payments({ payments: [CASH], paid_before_cents: 5000, recorded_cents: 15000, amount_paid_cents: 20000, balance_due_cents: 5000, payment_status: 'partially_paid' }) };
    mocks.api.recordPayment.mockResolvedValue(recorded);
    renderDetail('/tax/returns/71/fees');
    await userEvent.click(await screen.findByRole('button', { name: 'Record a payment' }));
    const dialog = screen.getByRole('dialog', { name: 'Record a payment' });
    // It starts on what's still owed.
    expect(within(dialog).getByLabelText<HTMLInputElement>('Amount received ($)').value).toBe('250.00');
    await userEvent.clear(within(dialog).getByLabelText('Amount received ($)'));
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
    }, { expectedBalanceCents: 25000 }));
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
      await userEvent.clear(within(dialog).getByLabelText('Amount received ($)'));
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
    expect(await screen.findByText('Pay by Feb 4, 2027.')).toBeTruthy();
    expect(await screen.findByText(/The invoice shows \$100.00 paid and \$110.00 still owed/)).toBeTruthy();
    const fee = screen.getByRole('region', { name: 'Our fee' });
    expect(within(fee).getAllByText('$250.00').length).toBeGreaterThan(0);
    expect(within(fee).getByText('Owes $110.00')).toBeTruthy();
    expect(within(fee).getAllByText('$40.00').length).toBeGreaterThan(0);
    expect(within(fee).queryByText('$900.00')).toBeNull();
    await userEvent.click(within(fee).getByRole('button', { name: 'Change the fee' }));
    expect(screen.getByText(/Changing the fee here doesn’t change that invoice/)).toBeTruthy();
    cleanup();

    const own = { source: 'voided_invoice' as const, fee_cents: 90000, paid_cents: 0, credit_cents: 0, overpaid_cents: 0, balance_cents: 90000, due_on: null };
    mocks.api.getReturn.mockResolvedValue(record({ ...behind, bill: own, bill_shared: true, portal_visible: true }));
    mocks.api.listPayments.mockResolvedValue(payments({ ...behind, bill: own, recorded_on: 'invoice' }));
    renderDetail('/tax/returns/71/fees');
    expect(await screen.findByText('The invoice was voided. Unlink it before sending a new bill.')).toBeTruthy();
    cleanup();

    // Hidden with a voided invoice: showing "the bill" would show the return and no bill.
    mocks.api.getReturn.mockResolvedValue(record({ ...behind, bill: own, bill_shared: false, portal_visible: false }));
    renderDetail('/tax/returns/71/fees');
    expect(await screen.findByText('The invoice was voided. Unlink it before sending a new bill.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Send the bill' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Open the invoice' })).toBeNull();
    // Saving the fee again doesn't offer it either.
    mocks.api.updateReturn.mockResolvedValue(record({ ...behind, bill: own, bill_shared: false, portal_visible: false }));
    await userEvent.click(screen.getByRole('button', { name: 'Change the fee' }));
    await userEvent.click(screen.getByRole('button', { name: 'Save fees' }));
    expect(await screen.findByText('Fee saved.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Send the bill' })).toBeNull();
  });

  it('sends payments to the invoice when the return has one, so nothing is counted twice', async () => {
    mocks.api.listPayments.mockResolvedValue(payments({ recorded_on: 'invoice', amount_paid_cents: 10000, balance_due_cents: 15000 }));
    renderDetail('/tax/returns/71/fees');
    expect(await screen.findByText(/its payments are recorded on the invoice, in one place/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Record a payment' })).toBeNull();
  });

  it('sends the bill and shows the return, then can hide just the bill', async () => {
    const plan = { method: 'portal', show_return: true, skip_reason: null, balance_cents: 25000, test_capture: false, confirmation_digest: 'bill-preview' };
    mocks.api.previewBill.mockResolvedValue({ ...plan, skip_label: null, recipient_email: 'taxpayer@example.test' });
    const sent = record({ bill_shared: true, portal_visible: true });
    mocks.api.sendBill.mockImplementation(async () => {
      mocks.api.getReturn.mockResolvedValue(sent);
      return { bill_shared: true, portal_visible: true, bill_due_on: '2027-01-23', bill_delivery: { portal_shown: true, last: null } };
    });
    renderDetail('/tax/returns/71/fees');
    expect(await screen.findByText('The client can’t see this bill online.')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Send the bill' }));
    const dialog = screen.getByRole('dialog');
    expect(await within(dialog).findByText(/This also shows them the return’s progress/)).toBeTruthy();
    expect(within(dialog).getByText(/taxpayer@example.test/)).toBeTruthy();
    fireEvent.change(within(dialog).getByLabelText('Pay by (optional)'), { target: { value: '2027-01-23' } });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send the bill' }));
    await waitFor(() => expect(mocks.api.sendBill).toHaveBeenCalledWith(71, '2027-01-23', expect.any(String), plan));
    expect(await screen.findByText('The client can see this bill online.')).toBeTruthy();
    mocks.api.updateReturn.mockResolvedValue(record({ bill_shared: false, portal_visible: true }));
    await userEvent.click(screen.getByRole('button', { name: 'Stop showing the bill' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenLastCalledWith(71, { bill_shared: false }));
    expect(await screen.findByText('The client can’t see this bill online.')).toBeTruthy();
  });

  it('says before anything is pressed that a client with no email can’t be emailed a bill, and what works instead', async () => {
    const client = { short_name: 'Sample', phone: '671-555-0100', email: null, mailing_address: null };
    const delivery = (next_method: 'print' | 'portal') => ({ portal_shown: false, next_method, last: null });
    // The page being marked to show online isn't enough: this client has no sign-in to see it with.
    mocks.api.getReturn.mockResolvedValue(record({ client, portal_visible: true, bill_delivery: delivery('print') }));
    renderDetail('/tax/returns/71/fees');
    expect(await screen.findByText(/has no email, so a bill can’t be emailed\. Print it and hand it over, or/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'add an email' }).getAttribute('href')).toBe('/tax/clients/5?edit=1');
    cleanup();

    // Somebody who can see it online gets it there, so there is nothing to warn about.
    mocks.api.getReturn.mockResolvedValue(record({ client, bill_delivery: delivery('portal') }));
    renderDetail('/tax/returns/71/fees');
    await screen.findByRole('button', { name: 'Send the bill' });
    expect(screen.queryByText(/has no email/)).toBeNull();
  });

  it.each([
    ['ready_to_file', 'Ready to file'], ['not_filed', 'Not yet'], ['rejected', 'Rejected'],
  ] as const)('never gives a return that is %s the day it was once filed', async (filing_status, says) => {
    mocks.api.getReturn.mockResolvedValue(record({ filing_status, filed_at: '2026-12-02T00:00:00Z' }));
    renderDetail('/tax/returns/71');
    await screen.findByRole('heading', { level: 1 });
    expect(screen.getByText('Filed', { selector: 'dt' }).nextElementSibling?.textContent).toBe(says);
    expect(document.body.textContent).not.toMatch(/Filed Dec 2/);
  });

  it.each([
    ['rejected', '2026-12-02T00:00:00Z', 'To answer'], ['not_filed', '2026-12-02T00:00:00Z', 'To answer'], ['paper_filed', null, 'Answer sent'],
  ] as const)('a letter that is %s (sent %s) is at “%s”', async (filing_status, filed_at, step) => {
    mocks.api.getReturn.mockResolvedValue(record({ return_type: 'notice', filing_status, filed_at }));
    renderDetail('/tax/returns/71');
    const progress = await screen.findByRole('region', { name: 'Progress' });
    expect(progress.querySelector('[aria-current="step"]')?.textContent).toBe(step);
  });

  it('says when a bill can’t tell the client how to pay yet', async () => {
    const plan = { method: 'pdf', show_return: false, skip_reason: null, skip_label: null, balance_cents: 25000, test_capture: false, recipient_email: 'taxpayer@example.test', confirmation_digest: 'bill-preview' };
    mocks.api.previewBill.mockResolvedValueOnce({ ...plan, payment_instructions_set: true }).mockResolvedValue({ ...plan, payment_instructions_set: false });
    renderDetail('/tax/returns/71/fees');
    await userEvent.click(await screen.findByRole('button', { name: 'Send the bill' }));
    expect(await within(screen.getByRole('dialog')).findByText(/by email as a PDF/)).toBeTruthy();
    expect(within(screen.getByRole('dialog')).queryByText(/how to pay yet/)).toBeNull();
    await userEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Cancel' }));
    await userEvent.click(screen.getByRole('button', { name: 'Send the bill' }));
    expect(await within(screen.getByRole('dialog')).findByText(/The bill doesn’t say how to pay yet\./)).toBeTruthy();
  });

  it('tells someone without billing access why the invoice won’t open', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ linked_invoice_id: 401 }));
    mocks.api.getInvoiceLink.mockRejectedValue(new ApiError('Forbidden', 403));
    renderDetail('/tax/returns/71/fees');
    await userEvent.click(await screen.findByRole('button', { name: 'Open the invoice' }));
    expect(await screen.findByText('You need access to firm billing to open the invoice.')).toBeTruthy();
    expect(screen.queryByText(/Forbidden/)).toBeNull();
  });

  it('saves the signed form, the day and what follows with one button, and never uploads it twice', async () => {
    const sign = { key: 'sign', waiting_on: 'client' as const, text: 'Waiting for a signature', detail: null };
    mocks.api.getReturn.mockResolvedValue(record({ next_step: sign }));
    mocks.api.uploadDocument.mockResolvedValue({
      id: 92, tax_return_id: 71, tax_client_id: 5, category: 'other', filename: 'scan-1.pdf', content_type: 'application/pdf', byte_size: 9,
      checksum_sha256: null, description: 'Signed signature form (Form 8879)', client_visible: false, scan_status: 'pending', scanned_at: null, downloadable: false,
      upload_source: 'staff', uploaded_by: null, created_at: '2026-12-02T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
    });
    renderDetail();
    await userEvent.click(within(await nextStep()).getByRole('button', { name: 'Add the signed form' }));
    const dialog = screen.getByRole('dialog', { name: 'Add the signed form' });
    const file = new File(['%PDF'], 'scan-1.pdf', { type: 'application/pdf' });
    await userEvent.upload(within(dialog).getByLabelText('Choose the file'), file);
    fireEvent.change(within(dialog).getByLabelText('Day they signed'), { target: { value: '2026-12-01' } });
    const save = { name: 'Save and move to Ready to File' };
    mocks.api.moveReturn.mockRejectedValueOnce(new ApiError('Something went wrong', 500));
    await userEvent.click(within(dialog).getByRole('button', save));
    expect(await within(dialog).findByText(/^The form is saved in Papers\. We couldn’t tell whether it was saved/)).toBeTruthy();

    mocks.api.moveReturn.mockResolvedValue({ return: record({
      signature_status: 'signed', signed_at: '2026-12-01T00:00:00+10:00', stage: { id: 2, name: 'Ready to File', color: null, is_terminal: false },
    }), previous_stage_id: 1, client_email: null });
    await userEvent.click(within(dialog).getByRole('button', save));
    expect(await screen.findByText('Signed form saved, signed Dec 1, 2026. Moved to Ready to File.')).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(mocks.api.uploadDocument).toHaveBeenCalledTimes(1);
    expect(mocks.api.uploadDocument).toHaveBeenCalledWith(71, file, { category: 'other', description: 'Signed signature form (Form 8879)', client_visible: false });
    expect(mocks.api.moveReturn).toHaveBeenLastCalledWith(71, 2, {
      ...NO_EMAIL, facts: { signature_status: 'signed', signed_at: '2026-12-01T00:00:00+10:00' }, expected: expect.objectContaining({ stage_id: 1, signature_status: 'requested' }),
    });
    expect(mocks.api.updateReturn).not.toHaveBeenCalled();
  });

  it('looks for its own upload when the same file is chosen again after one that was never answered', async () => {
    const sign = { key: 'sign' as const, waiting_on: 'client' as const, text: 'Waiting for a signature', detail: null };
    const file = new File(['%PDF'], 'scan-1.pdf', { type: 'application/pdf' });
    Object.defineProperty(file, 'arrayBuffer', { value: async () => new TextEncoder().encode('%PDF').buffer });
    const checksum = '19b2cf7e1abe1a9c02bba5c4abec4d5d24e4b0d5fb3dbbf2e1e0b37ab3ecf9b2';
    vi.stubGlobal('crypto', { getRandomValues: globalThis.crypto.getRandomValues.bind(globalThis.crypto), subtle: { digest: async () => Uint8Array.from(checksum.match(/../g) ?? [], (pair) => parseInt(pair, 16)).buffer } });
    mocks.api.getReturn.mockResolvedValue(record({ next_step: sign }));
    mocks.api.uploadDocument.mockRejectedValueOnce(new TypeError('Failed to fetch'));
    renderDetail();
    await userEvent.click(within(await nextStep()).getByRole('button', { name: 'Add the signed form' }));
    const dialog = screen.getByRole('dialog', { name: 'Add the signed form' });
    await userEvent.upload(within(dialog).getByLabelText('Choose the file'), file);
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save and move to Ready to File' }));
    expect(await within(dialog).findByText(/^We couldn’t tell whether the form was uploaded\./)).toBeTruthy();

    mocks.api.listDocuments.mockResolvedValue({ documents: [{
      id: 92, tax_return_id: 71, tax_client_id: 5, category: 'other', filename: 'scan-1.pdf', content_type: 'application/pdf', byte_size: 4,
      checksum_sha256: checksum, description: 'Signed signature form (Form 8879)', client_visible: false, scan_status: 'pending', scanned_at: null, downloadable: false,
      upload_source: 'staff', uploaded_by: null, created_at: '2026-12-02T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
    }], nextAfterId: null });
    mocks.api.moveReturn.mockResolvedValue({ return: record({ signature_status: 'signed', stage: { id: 2, name: 'Ready to File', color: null, is_terminal: false } }), previous_stage_id: 1, client_email: null });
    await userEvent.upload(within(dialog).getByLabelText('Choose another file'), file);
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save and move to Ready to File' }));
    expect(await screen.findByText(/Moved to Ready to File\.$/)).toBeTruthy();
    expect(mocks.api.uploadDocument).toHaveBeenCalledTimes(1);
  });

  it('keeps a half-typed note when a payment is saved', async () => {
    mocks.api.recordPayment.mockResolvedValue({ payment: CASH, ...payments({ payments: [CASH], recorded_cents: 15000, amount_paid_cents: 15000, balance_due_cents: 10000, payment_status: 'partially_paid' }) });
    renderDetail();
    await userEvent.type(await notes(), 'Call after');
    mocks.api.getReturn.mockResolvedValue(record({ amount_paid_cents: 15000, balance_due_cents: 10000, payment_status: 'partially_paid', updated_at: '2026-12-08T00:00:00Z' }));
    await userEvent.click(screen.getByRole('button', { name: 'Record a payment' }));
    const dialog = screen.getByRole('dialog', { name: 'Record a payment' });
    await userEvent.clear(within(dialog).getByLabelText('Amount received ($)'));
    await userEvent.type(within(dialog).getByLabelText('Amount received ($)'), '150');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record payment' }));
    expect(await screen.findByText('$150.00 recorded. $100.00 still owed.')).toBeTruthy();
    expect(await screen.findByText('Owes $100.00')).toBeTruthy();
    expect((await notes()).value).toBe('Call after');
    expect(screen.getByRole('button', { name: 'Save notes' })).toBeTruthy();
  });

  it('never puts older facts back when a slow save answers after a quicker one', async () => {
    let finishNotes: (value: TaxReturnRecord) => void = () => undefined;
    mocks.api.updateReturn.mockImplementationOnce(() => new Promise<TaxReturnRecord>((resolve) => { finishNotes = resolve; }))
      .mockResolvedValueOnce(record({ assigned_to: { id: 3, name: 'Example Preparer' }, notes: 'Old', updated_at: '2026-12-09T00:00:00Z' }));
    renderDetail();
    await userEvent.type(await notes(), 'Old');
    await userEvent.click(screen.getByRole('button', { name: 'Save notes' }));
    await userEvent.selectOptions(await person(), '3');
    await waitFor(async () => expect((await person() as HTMLSelectElement).value).toBe('3'));
    await act(async () => { finishNotes(record({ notes: 'Old', updated_at: '2026-12-08T00:00:00Z' })); });
    expect((await person() as HTMLSelectElement).value).toBe('3');
  });

  it('keeps what’s being typed when a payment sync reloads the return, and a fee saved after never undoes the payment', async () => {
    mocks.user.organization_modules = ['org.tax_practice', 'org.firm_ops'];
    mocks.user.capabilities = ['manage_organization'];
    const linked = { tax_return_id: 71, linked: true, invoice_id: 401, invoice_number: 'INV-0042', status: 'sent', total: '250.0', amount_paid: '250.0', balance_due: '0.0', paid: true, invoice_recipient_id: 501, recipient_tax_practice_origin: true, finance_book_id: 9 };
    mocks.api.getReturn.mockResolvedValue(record({ linked_invoice_id: 401 }));
    mocks.api.getInvoiceLink.mockResolvedValue(linked);
    mocks.api.syncInvoicePayment.mockResolvedValue({ return: { id: 71, amount_paid_cents: 25000, paid_at: null }, invoice_link: linked });
    renderDetail('/tax/returns/71/fees');
    expect((await screen.findByRole('link', { name: 'Open the bill' })).getAttribute('href')).toBe('/tools/invoices?invoice=401&finance_book_id=9&organization_id=1');
    const note = await notes();
    await userEvent.type(note, 'Half a note');
    mocks.api.getReturn.mockResolvedValue(record({ linked_invoice_id: 401, amount_paid_cents: 25000, payment_status: 'paid', updated_at: '2026-12-08T00:00:00Z' }));
    await userEvent.click(await screen.findByRole('button', { name: /Update paid amount/ }));
    await waitFor(() => expect(mocks.api.getReturn).toHaveBeenCalledTimes(2));
    // The payments are read again.
    await waitFor(() => expect(mocks.api.listPayments).toHaveBeenCalledTimes(2));
    expect((await notes()).value).toBe('Half a note');
    await userEvent.click(screen.getByRole('button', { name: 'Change the fee' }));
    const base = screen.getByLabelText('Base fee ($)');
    await userEvent.clear(base);
    await userEvent.type(base, '300');

    mocks.api.updateReturn.mockResolvedValue(record({ linked_invoice_id: 401, base_fee_cents: 30000, amount_paid_cents: 25000, payment_status: 'paid', updated_at: '2026-12-09T00:00:00Z' }));
    await userEvent.click(screen.getByRole('button', { name: 'Save fees' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, expect.objectContaining({ base_fee_cents: 30000 })));
    // The save never sends a stale copy of the synced payment.
    expect(mocks.api.updateReturn.mock.calls[0][1]).not.toHaveProperty('amount_paid_cents');
    expect(await screen.findByText('Fee saved.')).toBeTruthy();
  });

  it('says when stages couldn’t load instead of claiming there are none', async () => {
    mocks.api.listWorkflowStages.mockRejectedValueOnce(new ApiError('Offline', 0));
    renderDetail();
    expect(await screen.findByText(/Stages couldn’t load, so the return can’t be moved right now/)).toBeTruthy();
    expect((await status() as HTMLSelectElement).disabled).toBe(true);
    await userEvent.click(within(screen.getByText(/Stages couldn’t load/).closest<HTMLElement>('[role="alert"]') as HTMLElement).getByRole('button', { name: 'Try again' }));
    expect(await within(await status()).findByRole('option', { name: 'Ready to File' })).toBeTruthy();
    expect(screen.queryByText(/Stages couldn’t load/)).toBeNull();
  });

  it('shows the latest four of its history, newest first, and asks for the rest only when wanted', async () => {
    const event = (id: number) => ({
      id, event_type: 'stage_changed', description: `Change ${id}`, old_value: null, new_value: null, metadata: {}, actor_type: 'staff' as const,
      actor_user_id: 3, actor_name: 'Example Preparer', occurred_at: `2026-12-0${id}T00:00:00Z`,
    });
    const events = [1, 2, 3, 4, 5, 6].map(event);
    mocks.api.getReturn.mockResolvedValue(record({ events }));
    mocks.api.listReturnEvents.mockResolvedValue(events);
    renderDetail();
    const card = await section('History');
    expect(within(card).getAllByText(/^Change /).map((item) => item.textContent)).toEqual(['Change 6', 'Change 5', 'Change 4', 'Change 3']);
    expect(mocks.api.listReturnEvents).not.toHaveBeenCalled();
    await userEvent.click(within(card).getByRole('button', { name: /Show all/ }));
    await waitFor(() => expect(within(card).getAllByText(/^Change /)).toHaveLength(6));
    cleanup();

    // Its own address opens the whole of it.
    renderDetail('/tax/returns/71/history');
    expect(await screen.findByText('Change 1')).toBeTruthy();
  });

  it('hides Invoice Center linking from an organization without Firm Operations and sends no request', async () => {
    renderDetail('/tax/returns/71/fees');
    await screen.findByRole('heading', { name: 'Our fee' });
    await waitFor(() => expect(mocks.api.listPayments).toHaveBeenCalled());
    expect(screen.queryByRole('heading', { name: 'Invoice' })).toBeNull();
    expect(mocks.api.getInvoiceLink).not.toHaveBeenCalled();
  });
});

describe('Each part has its own address', () => {
  it.each([
    ['income', 'Income sources'], ['fees', 'Our fee'], ['documents', 'Papers'], ['consents', 'Signed permissions'], ['history', 'History'],
  ])('/%s opens the page at %s, with the focus there', async (part, name) => {
    const seen: Element[] = [];
    const before = Element.prototype.scrollIntoView;
    Element.prototype.scrollIntoView = function remember(this: Element) { seen.push(this); };
    try {
      renderDetail(`/tax/returns/71/${part}`);
      const heading = await screen.findByRole('heading', { name });
      await waitFor(() => expect(document.activeElement).toBe(heading));
      expect(seen.some((element) => element.contains(heading))).toBe(true);
    } finally {
      Element.prototype.scrollIntoView = before;
    }
  });

  it('keeps the page where it is for the return’s own address', async () => {
    renderDetail();
    await screen.findByRole('heading', { level: 1 });
    expect(document.activeElement).toBe(document.body);
  });

  it('starts handing papers over with this client and return chosen', async () => {
    renderDetail();
    expect((await screen.findByRole('link', { name: /Hand over documents/ })).getAttribute('href')).toBe('/tax/transmittals?new=1&client=5&return=71');
  });
});

describe('Client status emails', () => {
  const readyToSign = stage({ id: 4, name: 'Ready to Sign', slug: 'ready_to_sign', position: 8, notify_client: true, platform_default_key: 'ready_to_sign' });

  it('shows what a move will email, and skips that one email when staff untick it', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([...STAGES, readyToSign]);
    mocks.api.previewClientEmail.mockResolvedValue({
      will_email: true, subject: 'Your tax return is ready for your review and signature', skip_reason: null, skip_label: null, hold_minutes: 5,
    });
    mocks.api.moveReturn.mockResolvedValue({ return: record({ stage: { id: 4, name: 'Ready to Sign', color: null, is_terminal: false } }), previous_stage_id: 1, client_email: null });
    renderDetail();
    await pickStage('Ready to Sign');
    expect(await screen.findByText(/‘Your tax return is ready for your review and signature’/)).toBeTruthy();
    expect(mocks.api.previewClientEmail).toHaveBeenCalledWith(71, 4, expect.anything());
    const box = screen.getByRole('checkbox', { name: /Email the client/ });
    expect((box as HTMLInputElement).checked).toBe(true);
    // The notice comes before the button, so it is read before the move is made.
    const notice = screen.getByTestId('client-email-notice');
    const moveButton = screen.getByRole('button', { name: 'Move to Ready to Sign' });
    expect(notice.compareDocumentPosition(moveButton) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(within(notice).getByRole('status').textContent).toMatch(/The client will be emailed/);
    await userEvent.click(box);
    expect(within(notice).getByRole('status').textContent).toMatch(/The client won’t be emailed about this move\./);
    await userEvent.click(moveButton);
    expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 4, NO_EMAIL);
    expect(await screen.findByText('Moved to Ready to Sign. The client wasn’t emailed.')).toBeTruthy();
  });

  it('says why the client won’t be emailed, and moves without asking', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([...STAGES, readyToSign]);
    mocks.api.previewClientEmail.mockResolvedValue({
      will_email: false, subject: 'Your tax return is ready for your review and signature', skip_reason: 'client_emails_off',
      skip_label: 'The client is set to no email', hold_minutes: 5,
    });
    mocks.api.moveReturn.mockResolvedValue({ return: record({ stage: { id: 4, name: 'Ready to Sign', color: null, is_terminal: false } }), previous_stage_id: 1, client_email: queued({ status: 'skipped', skip_reason: 'client_emails_off', skip_label: 'The client is set to no email' }) });
    renderDetail();
    await pickStage('Ready to Sign');
    expect(await screen.findByText(/The client won’t be emailed: The client is set to no email/)).toBeTruthy();
    expect(screen.queryByRole('checkbox', { name: /Email the client/ })).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'Move to Ready to Sign' }));
    expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 4, NO_EMAIL);
    expect(await screen.findByText('Moved to Ready to Sign. The client wasn’t emailed: the client is set to no email.')).toBeTruthy();
  });

  it('still lets staff move the return when the email data is missing or malformed', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([...STAGES, readyToSign]);
    // An older API or an outage: a bare list envelope, and no preview.
    mocks.api.listClientEmails.mockResolvedValue({ data: [], meta: {} } as never);
    mocks.api.previewClientEmail.mockResolvedValue(null as never);
    mocks.api.moveReturn.mockResolvedValue({ return: record({ stage: { id: 4, name: 'Ready to Sign', color: null, is_terminal: false } }), previous_stage_id: 1, client_email: queued() });
    renderDetail();
    expect(await screen.findByText('No client emails yet.')).toBeTruthy();
    await pickStage('Ready to Sign');
    // No usable preview: assume the stage emails, so the skip box is still there.
    expect(await screen.findByRole('checkbox', { name: /Email the client/ })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Move to Ready to Sign' }));
    expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 4, {});
    expect(await screen.findByText('Moved to Ready to Sign. The client will be emailed in 5 minutes.')).toBeTruthy();
  });

  describe('when the stage began emailing after the page loaded', () => {
    const said = 'This stage emails clients now, and the client wasn’t emailed.';

    it('sends nothing for a move from the picker, says so, and asks the next time', async () => {
      const quiet = stage({ id: 4, name: 'Papers wanted', slug: 'papers_wanted', position: 8, platform_default_key: null });
      mocks.api.listWorkflowStages.mockResolvedValueOnce([...STAGES, quiet]).mockResolvedValue([...STAGES, { ...quiet, notify_client: true }]);
      mocks.api.moveReturn.mockResolvedValueOnce({ return: record({ stage: { id: 4, name: 'Papers wanted', color: null, is_terminal: false } }), previous_stage_id: 1, client_email: STAFF_SKIPPED });
      renderDetail();
      await pickStage('Papers wanted');
      expect(await screen.findByText(`Moved to Papers wanted. ${said}`)).toBeTruthy();
      expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 4, NO_EMAIL);
      expect(mocks.api.previewClientEmail).not.toHaveBeenCalled();

      mocks.api.moveReturn.mockResolvedValueOnce({ return: record({ updated_at: '2026-12-03T00:00:00Z' }), previous_stage_id: 4, client_email: null });
      await pickStage('In Preparation');
      expect(await screen.findByText('Moved to In Preparation.')).toBeTruthy();
      mocks.api.previewClientEmail.mockResolvedValue({ will_email: true, subject: 'We need a few papers', skip_reason: null, skip_label: null, hold_minutes: 5 });
      await pickStage('Papers wanted');
      expect(await screen.findByRole('checkbox', { name: /Email the client/ })).toBeTruthy();
    });

    it('sends nothing when the signature that was missing is marked and the move goes through', async () => {
      mocks.api.moveReturn.mockRejectedValueOnce(new ApiError('The signature comes first', 422, undefined, { code: 'signature_required_before_filing' }));
      renderDetail();
      await pickStage('Ready to File');
      mocks.api.moveReturn.mockResolvedValue({ return: record({ signature_status: 'signed', stage: { id: 2, name: 'Ready to File', color: null, is_terminal: false } }), previous_stage_id: 1, client_email: STAFF_SKIPPED });
      await userEvent.click(await screen.findByRole('button', { name: 'Mark as signed' }));
      expect(await screen.findByText(`Moved to Ready to File. It’s marked signed. ${said}`)).toBeTruthy();
      expect(mocks.api.moveReturn).toHaveBeenLastCalledWith(71, 2, expect.objectContaining(NO_EMAIL));
    });

    it('sends nothing for a joined save, and says so', async () => {
      mocks.api.getReturn.mockResolvedValue(record({ next_step: { key: 'sign', waiting_on: 'client', text: 'Waiting for a signature', detail: null } }));
      mocks.api.moveReturn.mockResolvedValue({ return: record({ signature_status: 'waived', stage: { id: 2, name: 'Ready to File', color: null, is_terminal: false } }), previous_stage_id: 1, client_email: STAFF_SKIPPED });
      renderDetail();
      await userEvent.click(within(await nextStep()).getByRole('button', { name: 'Signature not needed' }));
      const read = mocks.api.listWorkflowStages.mock.calls.length;
      await userEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: /Ready to File/ }));
      expect(await screen.findByText(`Marked as not needing a signature. Moved to Ready to File. ${said}`)).toBeTruthy();
      expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 2, expect.objectContaining({ ...NO_EMAIL, facts: { signature_status: 'waived' } }));
      await waitFor(() => expect(mocks.api.listWorkflowStages.mock.calls.length).toBe(read + 1));
    });

    it('sends nothing when a payment closes the return, and says so', async () => {
      const done = stage({ id: 9, name: 'Complete', slug: 'complete', position: 90, is_terminal: true, platform_default_key: 'complete' });
      mocks.api.listWorkflowStages.mockResolvedValue([...STAGES, done]);
      mocks.api.getReturn.mockResolvedValue(record({
        signature_status: 'signed', filing_status: 'filed_drt', filed_at: '2026-12-02T00:00:00Z', next_step: { key: 'pickup_owing', waiting_on: 'client', text: 'Ready for pickup', detail: null },
      }));
      mocks.api.recordPayment.mockResolvedValue({
        payment: { ...CASH, amount_cents: 25000 }, ...payments({ amount_paid_cents: 25000, balance_due_cents: 0, payment_status: 'paid' }),
        closed: true, stage: { id: 9, name: 'Complete', color: null, is_terminal: true }, previous_stage_id: 1, client_email: STAFF_SKIPPED,
      });
      renderDetail();
      await userEvent.click(await within(await nextStep()).findByRole('button', { name: 'Take payment and close' }));
      await userEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Take payment and close' }));
      expect(await screen.findByText(`$250.00 recorded. Nothing more is owed. The return is closed, in Complete. ${said}`)).toBeTruthy();
      expect(mocks.api.recordPayment).toHaveBeenCalledWith(71, expect.anything(), { expectedBalanceCents: 25000, close: true, ...NO_EMAIL });
    });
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
    expect(await status()).toBeTruthy();
  });

  it('never asks about email for a stage that doesn’t email the client', async () => {
    renderDetail();
    await pickStage('In Review');
    expect(await screen.findByRole('dialog', { name: 'Send for review' })).toBeTruthy();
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
  const packetButton = () => screen.queryByRole('button', { name: /download all papers/i });

  it('follows uploads and deletes without a reload', async () => {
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

    await screen.findByRole('heading', { name: 'Papers' });
    expect(packetButton()).toBeNull();

    const file = new File(['%PDF'], 'sample-w2.pdf', { type: 'application/pdf' });
    await userEvent.click(screen.getByRole('button', { name: 'Add a paper' }));
    await userEvent.upload(screen.getByLabelText('Choose files'), file);
    await userEvent.selectOptions(screen.getByLabelText('What is sample-w2.pdf?'), 'w2');
    await userEvent.click(screen.getByRole('button', { name: /^Upload$/ }));
    await waitFor(() => expect(packetButton()).toBeTruthy());
    expect(mocks.api.getReturn).toHaveBeenCalledTimes(1);

    await userEvent.click(await screen.findByRole('button', { name: 'Delete sample-w2.pdf' }));
    const dialog = screen.getByRole('dialog', { name: 'Delete sample-w2.pdf?' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Delete file' }));
    await waitFor(() => expect(packetButton()).toBeNull());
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

    await screen.findByRole('heading', { name: 'Papers' });
    await userEvent.click(screen.getByRole('button', { name: 'Add a paper' }));
    await userEvent.upload(screen.getByLabelText('Choose files'), new File(['%PDF'], 'sample-w2.pdf', { type: 'application/pdf' }));
    await userEvent.selectOptions(screen.getByLabelText('What is sample-w2.pdf?'), 'w2');
    await userEvent.click(screen.getByRole('button', { name: /^Upload$/ }));
    await waitFor(() => expect(packetButton()).toBeTruthy());

    await openDetails();
    await userEvent.click(screen.getByRole('button', { name: 'Edit details' }));
    await userEvent.click(await screen.findByRole('button', { name: 'Save changes' }));
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalled());
    expect(await screen.findByText('Changes saved.')).toBeTruthy();
    expect(screen.getByText('High priority')).toBeTruthy();
    expect(packetButton()).toBeTruthy();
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
  const packetButton = () => screen.queryByRole('button', { name: /download all papers/i });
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

  const open = { version: 'v1', papers_version: 'p1', document_count: 0 };
  /** The page's next look, a minute on, finds the client's file once nobody is in the middle of something. */
  async function clientSends(): Promise<void> {
    mocks.api.listDocumentRequests.mockResolvedValue({ document_requests: [sent], email, portal });
    mocks.api.refreshReturn.mockResolvedValue(record({ version: 'v2', papers_version: 'p2', document_count: 1 }));
    await act(async () => { await vi.advanceTimersByTimeAsync(64_000); });
  }

  it('keeps what staff have typed in Edit details, and still lets the packet be downloaded', async () => {
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    mocks.api.getReturn.mockResolvedValue(record(open));
    renderDetail('/tax/returns/71/documents');
    await screen.findByText('Waiting for 1 of 1 paper.');
    await user.click(screen.getByRole('button', { name: 'Details' }));
    await user.click(screen.getByRole('button', { name: 'Edit details' }));
    const form = await screen.findByLabelText<HTMLInputElement>('Form (optional)');
    await user.clear(form);
    await user.type(form, '1040-X');
    await clientSends();
    // An open form is left alone: nothing is even asked.
    expect(mocks.api.refreshReturn).not.toHaveBeenCalled();
    expect(screen.getByLabelText<HTMLInputElement>('Form (optional)').value).toBe('1040-X');
    await user.click(screen.getByRole('button', { name: 'Cancel' }));
    await act(async () => { await vi.advanceTimersByTimeAsync(4_000); });
    await waitFor(() => expect(packetButton()).toBeTruthy());
    expect(await screen.findByText('Everything you asked for is in.')).toBeTruthy();
    expect(mocks.api.refreshReturn).toHaveBeenCalledWith(71, 'v1', expect.any(AbortSignal));
    // The lists it read again are marked as the page's own doing.
    expect(mocks.api.listDocumentRequests).toHaveBeenLastCalledWith(71, expect.any(AbortSignal), true);
    expect(mocks.api.listDocuments).toHaveBeenLastCalledWith(71, { refresh: true, per_page: 50 }, expect.any(AbortSignal));
  });

  it('drops an answer asked for before an upload made here, and never puts the older count back', async () => {
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    mocks.api.getReturn.mockResolvedValue(record(open));
    mocks.api.uploadDocument.mockResolvedValue(staffFile);
    renderDetail('/tax/returns/71/documents');
    await screen.findByText('Waiting for 1 of 1 paper.');
    let answer: (value: unknown) => void = () => undefined;
    mocks.api.refreshReturn.mockImplementationOnce(() => new Promise((resolve) => { answer = resolve; }));
    await act(async () => { await vi.advanceTimersByTimeAsync(64_000); });
    expect(mocks.api.refreshReturn).toHaveBeenCalledTimes(1);
    await user.click(screen.getByRole('button', { name: 'Add a paper' }));
    await user.upload(screen.getByLabelText('Choose files'), new File(['%PDF'], 'sample-w2.pdf', { type: 'application/pdf' }));
    await user.selectOptions(screen.getByLabelText('What is sample-w2.pdf?'), 'w2');
    await user.click(screen.getByRole('button', { name: /^Upload$/ }));
    await waitFor(() => expect(packetButton()).toBeTruthy());
    await act(async () => { answer(record({ version: 'v2', document_count: 0, notes: 'From before' })); await vi.advanceTimersByTimeAsync(4_000); });
    expect(packetButton()).toBeTruthy();
    expect((await notes()).value).toBe('');
  });

  it('asks for the return again, without what was on it, when it may no longer be theirs to see', async () => {
    mocks.api.getReturn.mockResolvedValueOnce(record(open));
    mocks.api.getReturn.mockRejectedValue(new ApiError('Return not found', 404));
    mocks.api.refreshReturn.mockRejectedValue(new ApiError('Return not found', 404));
    renderDetail();
    await nextStep();
    await act(async () => { await vi.advanceTimersByTimeAsync(64_000); });
    expect(screen.getByText('This return isn’t in your practice, or the link is out of date.')).toBeTruthy();
    expect(screen.queryByText(/Sample Taxpayer/)).toBeNull();
  });
});

describe('An open page keeping itself current', () => {
  beforeEach(() => { vi.useFakeTimers({ shouldAdvanceTime: true }); });
  afterEach(() => { vi.useRealTimers(); });
  const passes = (ms: number) => act(async () => { await vi.advanceTimersByTimeAsync(ms); });
  const bill = (last: Partial<NonNullable<TaxBillDelivery['last']>>): TaxBillDelivery => ({
    portal_shown: false, test_capture: false, billed_directly: true, blocked_by_invoice: false, invoice_message: null,
    last: { id: 51, method: 'pdf', status: 'pending', at: '2026-12-22T01:00:00Z', deliver_after: '2026-12-22T01:05:00Z', skip_label: null, changed: false, test_capture: false, ...last },
  });

  it('shows a bill somebody else sent, then that it went out, and reads the client’s emails again each time', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ version: 'v1', client_emails_version: 'none', bill_delivery: { ...bill({}), last: null } }));
    mocks.api.refreshReturn.mockResolvedValueOnce(record({ version: 'v2', client_emails_version: 'queued', client_email_waiting: true, bill_delivery: bill({}) }));
    renderDetail('/tax/returns/71/fees');
    expect(await screen.findByRole('button', { name: 'Send the bill' })).toBeTruthy();
    await waitFor(() => expect(mocks.api.listClientEmails).toHaveBeenCalledTimes(1));
    await passes(61_000);
    expect(mocks.api.refreshReturn).toHaveBeenCalledWith(71, 'v1', expect.any(AbortSignal));
    expect(await screen.findByText(/^Bill email to .* queued\.$/)).toBeTruthy();
    expect(mocks.api.listClientEmails).toHaveBeenCalledTimes(2);

    // While it waits to go, the page looks twice as often, and still with the one small question.
    mocks.api.refreshReturn.mockResolvedValueOnce(record({ version: 'v3', client_emails_version: 'sent', client_email_waiting: false, bill_delivery: bill({ status: 'sent', at: '2026-12-22T01:05:00Z' }) }));
    await passes(31_000);
    expect(mocks.api.refreshReturn).toHaveBeenLastCalledWith(71, 'v2', expect.any(AbortSignal));
    expect(await screen.findByText(/^Bill sent to .* on Dec 22, 2026\.$/)).toBeTruthy();
    expect(mocks.api.listClientEmails).toHaveBeenCalledTimes(3);
    expect(mocks.api.getReturn).toHaveBeenCalledTimes(1);
  });

  it('shows what became of any other email to the client, and looks twice as often while one waits', async () => {
    const waiting = { version: 'v1', client_emails_version: '1-a', client_email_waiting: true };
    mocks.api.getReturn.mockResolvedValue(record(waiting));
    mocks.api.listClientEmails.mockResolvedValueOnce(emailState({ client_emails: [queued()] }))
      .mockResolvedValue(emailState({ client_emails: [queued({ status: 'sent', sent_at: '2026-12-22T01:05:00Z' })] }));
    renderDetail();
    const list = await screen.findByRole('list', { name: 'Client emails' });
    expect(within(list).getByText('Waiting to send')).toBeTruthy();
    expect(within(list).getByRole('button', { name: 'Don’t send' })).toBeTruthy();
    // Nothing else on the return changed.
    mocks.api.refreshReturn.mockResolvedValue(record({ ...waiting, version: 'v2', client_emails_version: '1-b', client_email_waiting: false }));
    await passes(31_000);
    expect(mocks.api.refreshReturn).toHaveBeenCalledTimes(1);
    expect(await within(list).findByText('Sent')).toBeTruthy();
    expect(within(list).queryByRole('button', { name: 'Don’t send' })).toBeNull();
    // With none waiting, once a minute again.
    await passes(31_000);
    expect(mocks.api.refreshReturn).toHaveBeenCalledTimes(1);
  });

  it('doesn’t wait for good on a list somebody went to and left alone', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ version: 'v1' }));
    mocks.api.refreshReturn.mockResolvedValue(record({ version: 'v2', due_on: '2027-10-15' }));
    renderDetail();
    const picker = await status();
    picker.focus();
    fireEvent.keyDown(picker, { key: 'Escape' });
    await passes(50_000);
    fireEvent.keyDown(picker, { key: 'Escape' });
    await passes(50_000);
    expect(mocks.api.refreshReturn).not.toHaveBeenCalled();
    await passes(20_000);
    expect(mocks.api.refreshReturn).toHaveBeenCalledTimes(1);
    expect(document.activeElement).toBe(picker);
  });

  it('reads the payments again when one took the place of another of the same amount', async () => {
    const event = (id: number, event_type: string) => ({ id, event_type, description: 'Changed', old_value: null, new_value: null, metadata: {}, actor_type: 'staff' as const, actor_user_id: 3, actor_name: 'Example Preparer', occurred_at: '2026-12-02T00:00:00Z' });
    const paid = { amount_paid_cents: 15000, balance_due_cents: 10000, payment_status: 'partially_paid' as const };
    mocks.api.getReturn.mockResolvedValue(record({ version: 'v1', ...paid, events: [event(1, 'payment_updated')] }));
    mocks.api.listPayments.mockResolvedValue(payments({ ...paid, payments: [CASH] }));
    renderDetail('/tax/returns/71/fees');
    await screen.findByText(/1042/);
    const reads = mocks.api.listPayments.mock.calls.length;
    // A note is no reason to read them.
    mocks.api.refreshReturn.mockResolvedValueOnce(record({ version: 'v2', ...paid, events: [event(1, 'payment_updated'), event(2, 'note_updated')] }));
    await passes(64_000);
    expect(mocks.api.listPayments).toHaveBeenCalledTimes(reads);
    mocks.api.listPayments.mockResolvedValue(payments({ ...paid, payments: [{ ...CASH, id: 302, reference: '2077' }] }));
    mocks.api.refreshReturn.mockResolvedValueOnce(record({ version: 'v3', ...paid, events: [event(1, 'payment_updated'), event(2, 'note_updated'), event(3, 'payment_updated'), event(4, 'payment_updated')] }));
    await passes(64_000);
    expect(await screen.findByText(/2077/)).toBeTruthy();
    expect(mocks.api.listPayments).toHaveBeenCalledTimes(reads + 1);
  });

  it('takes the warning away once the server answers again, even with nothing new', async () => {
    mocks.api.getReturn.mockResolvedValueOnce(record({ version: 'v1' })).mockRejectedValue(new ApiError('Offline', 0));
    mocks.api.refreshReturn.mockRejectedValueOnce(new ApiError('Offline', 0)).mockResolvedValue(undefined);
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    renderDetail();
    await nextStep();
    await passes(61_000);
    const warning = 'The latest changes couldn’t be loaded. What you see may be out of date.';
    await user.click(within(screen.getByText(warning).parentElement as HTMLElement).getByRole('button', { name: 'Try again' }));
    await passes(1_000);
    expect(screen.getByText(warning)).toBeTruthy();
    await passes(130_000);
    expect(screen.queryByText(warning)).toBeNull();
  });

  it('doesn’t call the page out of date for an older check that failed after something was saved here', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ version: 'v1' }));
    let fail: (error: Error) => void = () => undefined;
    mocks.api.refreshReturn.mockImplementationOnce(() => new Promise((_, reject) => { fail = reject; }));
    mocks.api.updateReturn.mockResolvedValue(record({ version: 'v2', notes: 'Call after', updated_at: '2026-12-09T00:00:00Z' }));
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    renderDetail();
    await nextStep();
    await passes(61_000);
    expect(mocks.api.refreshReturn).toHaveBeenCalledTimes(1);
    await user.type(await notes(), 'Call after');
    await user.click(screen.getByRole('button', { name: 'Save notes' }));
    await screen.findByText('Notes saved.');
    await act(async () => { fail(new ApiError('Offline', 0)); });
    expect(screen.queryByText(/What you see may be out of date/)).toBeNull();
  });

  it('lets the reviewer follow the return once “Send for review” has saved who was picked', async () => {
    const inReview = { stage: { id: 3, name: 'In Review', slug: 'in_review', color: null, is_terminal: false }, next_step: { key: 'with_reviewer' as const, waiting_on: 'us' as const, text: 'With Sample for review', detail: null } };
    mocks.api.getReturn.mockResolvedValue(record({ version: 'v1', next_step: { key: 'prepare', waiting_on: 'us', text: 'Prepare the return', detail: null } }));
    mocks.api.moveReturn.mockResolvedValue({ return: record({ ...inReview, version: 'v2' }), previous_stage_id: 1, client_email: null });
    mocks.api.updateReturn.mockResolvedValue(record({ ...inReview, version: 'v3', reviewed_by: { id: 9, name: 'Sample Checker' } }));
    mocks.api.refreshReturn.mockResolvedValue(record({ ...inReview, version: 'v4', reviewed_by: { id: 3, name: 'Example Preparer' } }));
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    renderDetail();
    const reviewer = () => within(screen.getByRole('region', { name: 'Next step' })).getByLabelText<HTMLSelectElement>('Who reviews it');
    await nextStep();
    await waitFor(() => expect(within(reviewer()).getByRole('option', { name: 'Sample Checker' })).toBeTruthy());
    await user.selectOptions(reviewer(), '9');
    await user.click(await within(await nextStep()).findByRole('button', { name: 'Send for review' }));
    await screen.findByText('Sent to In Review for Sample Checker.');
    expect(reviewer().value).toBe('9');
    await user.click(document.body);
    await passes(64_000);
    expect(reviewer().value).toBe('3');
  });

  it('marks reading the history again as its own, and opening it by hand as somebody’s', async () => {
    const event = (id: number) => ({ id, event_type: 'note', description: `Change ${id}`, old_value: null, new_value: null, metadata: {}, actor_type: 'staff' as const, actor_user_id: 3, actor_name: 'Example Preparer', occurred_at: '2026-12-02T00:00:00Z' });
    mocks.api.getReturn.mockResolvedValue(record({ version: 'v1', events: [event(1)] }));
    mocks.api.listReturnEvents.mockResolvedValue([event(1)]);
    mocks.api.refreshReturn.mockResolvedValueOnce(record({ version: 'v2', events: [event(1), event(2)] })).mockResolvedValue(undefined);
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    renderDetail('/tax/returns/71/history');
    await waitFor(() => expect(mocks.api.listReturnEvents).toHaveBeenLastCalledWith(71, expect.any(AbortSignal), false));
    await passes(64_000);
    expect(mocks.api.listReturnEvents).toHaveBeenLastCalledWith(71, expect.any(AbortSignal), true);
    await user.click(screen.getByRole('button', { name: 'Go /tax/returns/71/consents' }));
    const before = mocks.api.listReturnEvents.mock.calls.length;
    await user.click(screen.getByRole('button', { name: 'Go /tax/returns/71/history' }));
    await waitFor(() => expect(mocks.api.listReturnEvents.mock.calls.length).toBe(before + 1));
    expect(mocks.api.listReturnEvents).toHaveBeenLastCalledWith(71, expect.any(AbortSignal), false);
  });
});

describe('A payment that isn’t taken', () => {
  const pay = async () => {
    renderDetail('/tax/returns/71/fees');
    await userEvent.click(await screen.findByRole('button', { name: 'Record a payment' }));
    return screen.getByRole('dialog', { name: 'Record a payment' });
  };

  it('never says nothing was recorded after a try that was never answered', async () => {
    const dialog = await pay();
    const again = () => userEvent.click(within(dialog).getByRole('button', { name: 'Record payment' }));
    mocks.api.recordPayment.mockRejectedValueOnce(new ApiError('No filing is recorded', 422, undefined, { code: 'return_not_filed' }));
    await again();
    expect(await within(dialog).findByText('No filing is recorded. Nothing was recorded.')).toBeTruthy();
    mocks.api.recordPayment.mockRejectedValueOnce(new TypeError('Failed to fetch'));
    await again();
    expect(await within(dialog).findByText(/^We couldn’t tell whether the payment was recorded\./)).toBeTruthy();
    mocks.api.recordPayment.mockRejectedValueOnce(new ApiError('The last filing was rejected', 422, undefined, { code: 'return_not_filed' }));
    await again();
    expect(await within(dialog).findByText('The last filing was rejected. An earlier try may have been recorded: close this to see the payments.')).toBeTruthy();
  });

  it('works out what will still be owed from what is owed now', async () => {
    const done = stage({ id: 9, name: 'Complete', slug: 'complete', position: 90, is_terminal: true, platform_default_key: 'complete' });
    mocks.api.listWorkflowStages.mockResolvedValue([...STAGES, done]);
    mocks.api.getReturn.mockResolvedValue(record({ signature_status: 'signed', filing_status: 'filed_drt', filed_at: '2026-12-02T00:00:00Z' }));
    const dialog = await pay();
    await userEvent.clear(within(dialog).getByLabelText('Amount received ($)'));
    await userEvent.type(within(dialog).getByLabelText('Amount received ($)'), '100');
    expect(await within(dialog).findByText(/^\$150\.00 will still be owed\./)).toBeTruthy();
    mocks.api.recordPayment.mockRejectedValueOnce(new ApiError('What’s owed changed', 422, undefined, { code: 'payment_balance_changed' }));
    mocks.api.listPayments.mockResolvedValue(payments({ amount_paid_cents: 13000, balance_due_cents: 12000, payment_status: 'partially_paid' }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Take payment and close' }));
    expect(await within(dialog).findByText('$120.00 is still owed on this return.')).toBeTruthy();
    expect(within(dialog).getByText(/^\$20\.00 will still be owed\./)).toBeTruthy();
  });

  it('takes a payment in part after somebody else took one, once the page says what is owed now', async () => {
    const dialog = await pay();
    const amount = within(dialog).getByLabelText<HTMLInputElement>('Amount received ($)');
    await userEvent.clear(amount);
    await userEvent.type(amount, '100');
    const again = () => userEvent.click(within(dialog).getByRole('button', { name: 'Record payment' }));
    const changed = new ApiError('What’s owed changed', 422, undefined, { code: 'payment_balance_changed' });
    mocks.api.recordPayment.mockRejectedValueOnce(changed).mockRejectedValueOnce(changed);
    let loaded: (value: TaxReturnPayments) => void = () => undefined;
    mocks.api.listPayments.mockImplementation(() => new Promise((resolve) => { loaded = resolve; }));
    await again();
    await within(dialog).findByText('What’s owed changed. Nothing was recorded.');
    // Still loading: what was seen first goes again, and is refused again.
    await again();
    await waitFor(() => expect(mocks.api.recordPayment).toHaveBeenCalledTimes(2));
    await within(dialog).findByText('What’s owed changed. Nothing was recorded.');
    await act(async () => { loaded(payments({ amount_paid_cents: 13000, balance_due_cents: 12000, payment_status: 'partially_paid' })); });
    expect(await within(dialog).findByText('$120.00 is still owed on this return.')).toBeTruthy();
    expect(amount.value).toBe('100');
    mocks.api.recordPayment.mockResolvedValueOnce({ payment: { ...CASH, amount_cents: 10000 }, ...payments({ amount_paid_cents: 23000, balance_due_cents: 2000, payment_status: 'partially_paid' }) });
    await again();
    expect(await screen.findByText('$100.00 recorded. $20.00 still owed.')).toBeTruthy();
    expect(mocks.api.recordPayment.mock.calls.map(([, sent, choice]) => [(sent as { amount_cents: number }).amount_cents, (choice as { expectedBalanceCents: number }).expectedBalanceCents]))
      .toEqual([[10000, 25000], [10000, 25000], [10000, 12000]]);
  });

  it('says what will be a credit when more than what’s owed is typed, also after somebody else took a payment', async () => {
    const dialog = await pay();
    const amount = within(dialog).getByLabelText('Amount received ($)');
    await userEvent.clear(amount);
    await userEvent.type(amount, '250');
    expect(within(dialog).queryByText(/more than what’s owed/)).toBeNull();
    await userEvent.type(amount, '.50');
    expect(within(dialog).getByText('That’s $0.50 more than what’s owed. The extra will show as a credit.')).toBeTruthy();
    mocks.api.recordPayment.mockRejectedValueOnce(new ApiError('What’s owed changed', 422, undefined, { code: 'payment_balance_changed' }));
    mocks.api.listPayments.mockResolvedValue(payments({ amount_paid_cents: 13000, balance_due_cents: 12000, payment_status: 'partially_paid' }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record payment' }));
    expect(await within(dialog).findByText('That’s $130.50 more than what’s owed. The extra will show as a credit.')).toBeTruthy();
  });

  it('goes to the invoice somebody else just made', async () => {
    mocks.user.organization_modules = ['org.firm_ops'];
    mocks.api.getInvoiceLink.mockRejectedValue(new ApiError('Forbidden', 403));
    // Paid up, so there is nothing about invoices on the page yet.
    const paid = { amount_paid_cents: 25000, balance_due_cents: 0, payment_status: 'paid' as const };
    mocks.api.getReturn.mockResolvedValue(record(paid));
    mocks.api.listPayments.mockResolvedValue(payments(paid));
    const dialog = await pay();
    await userEvent.type(within(dialog).getByLabelText('Amount received ($)'), '10');
    mocks.api.recordPayment.mockRejectedValueOnce(new ApiError('This return has an invoice. Record payments on the invoice, not here.', 422, undefined, { code: 'payment_on_invoice' }));
    let loaded: (value: TaxReturnRecord) => void = () => undefined;
    mocks.api.getReturn.mockImplementation(() => new Promise((resolve) => { loaded = resolve; }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record payment' }));
    await userEvent.click(await within(dialog).findByRole('button', { name: 'Go to the invoice' }));
    expect(screen.queryByRole('heading', { name: 'Invoice' })).toBeNull();
    await act(async () => { loaded(record({ ...paid, linked_invoice_id: 401, updated_at: '2026-12-09T00:00:00Z' })); });
    const heading = await screen.findByRole('heading', { name: 'Invoice' });
    await waitFor(() => expect(document.activeElement).toBe(heading));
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
  it('opens “Ask for papers” from its link, and closing it leaves the page at the papers', async () => {
    mocks.api.listDocuments.mockResolvedValue({ documents: [], nextAfterId: null });
    renderDetail('/tax/returns/71/documents?ask=1');
    const dialog = await screen.findByRole('dialog', { name: 'Ask for papers' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(screen.getByRole('heading', { name: 'Papers' })).toBeTruthy();
  });
});

const WAITING = {
  expected_updated_at: '2026-12-02T00:00:00.000001Z', approved_by: null, approved_at: null, before_rule: false, in_review: true, can_send_back: true, next_stage: null,
};
const PREPARE = { key: 'prepare', waiting_on: 'us' as const, text: 'Prepare the return', detail: 'It needs a review when it’s done.' };

/** In Review turned off, and nothing in its place. */
const NO_REVIEW_STAGE = [{ ...STAGES[0], is_review_stage: false }, { ...STAGES[2], is_active: false, is_review_stage: false }];

describe('A firm that changed its review stage', () => {
  it('offers Approve and Send back where the server allows them, with no review stage at all', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue(NO_REVIEW_STAGE);
    mocks.api.getReturn.mockResolvedValue(record({ next_step: PREPARE, review: { ...WAITING, can_approve: true } }));
    renderDetail();
    const box = await nextStep();
    expect(within(box).getByRole('button', { name: 'Send back' })).toBeTruthy();
    await userEvent.click(within(box).getByRole('button', { name: 'Approve' }));
    expect(await screen.findByRole('dialog', { name: /Approve/ })).toBeTruthy();
  });

  it('lets the preparer there say who reviews it, without an Approve they can’t use', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue(NO_REVIEW_STAGE);
    mocks.api.getReturn.mockResolvedValue(record({ next_step: PREPARE, review: { ...WAITING, can_approve: false, can_send_back: false, is_own_work: true } }));
    mocks.api.updateReturn.mockResolvedValue(record({ next_step: PREPARE, reviewed_by: { id: 9, name: 'Sample Checker' } }));
    renderDetail();
    const box = await nextStep();
    const reviewer = within(box).getByLabelText('Who reviews it');
    await waitFor(() => expect(within(reviewer).getByRole('option', { name: 'Sample Checker' })).toBeTruthy());
    expect(within(box).queryByRole('button', { name: 'Approve' })).toBeNull();
    await userEvent.selectOptions(reviewer, '9');
    expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { reviewed_by_id: 9 });
  });

  it('never offers a review on a letter', async () => {
    mocks.api.getReturn.mockResolvedValue(record({
      return_type: 'notice', next_step: { key: 'letter', waiting_on: 'us', text: 'Answer the letter', detail: null }, review: { ...WAITING, can_approve: true },
    }));
    renderDetail();
    expect(within(await nextStep()).getByRole('button', { name: 'Mark as answered' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Approve' })).toBeNull();
    await openDetails();
    expect(screen.queryByLabelText('Reviewer')).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'Edit details' }));
    expect(within(await screen.findByRole('dialog')).queryByLabelText('Reviewer')).toBeNull();
  });

  it('sends for review to the firm’s own stage, from the next step and from the status picker', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([
      ...NO_REVIEW_STAGE,
      stage({ id: 8, name: 'Partner check', slug: 'partner_check', position: 7, platform_default_key: null, is_review_stage: true }),
    ]);
    mocks.api.getReturn.mockResolvedValue(record({ next_step: PREPARE }));
    mocks.api.moveReturn.mockRejectedValue(new ApiError('Not now', 422));
    renderDetail();
    await userEvent.click(await within(await nextStep()).findByRole('button', { name: 'Send for review' }));
    await waitFor(() => expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 8, NO_EMAIL));
    await screen.findByText('Not now. It stayed where it was.');
    await pickStage('Partner check');
    expect(within(await screen.findByRole('dialog', { name: 'Send for review' })).getByLabelText('Who should review it?')).toBeTruthy();
  });

  it('says on every width when the return is in a stage the firm turned off', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([STAGES[1], { ...STAGES[0], is_active: false }]);
    renderDetail();
    expect((await screen.findByText('In In Preparation, a stage your firm has turned off')).className).not.toContain('sr-only');
  });
});

describe('What our fee says', () => {
  const noFee = { base_fee_cents: 0, gross_fee_cents: 0, final_fee_cents: 0, balance_due_cents: 0 };

  it('takes a deposit before there is a fee, and shows it as paid ahead', async () => {
    mocks.api.getReturn.mockResolvedValue(record(noFee));
    renderDetail();
    expect(within(await section('Our fee')).getByText('No fee yet')).toBeTruthy();
    await userEvent.click(within(await section('Our fee')).getByRole('button', { name: 'Record a payment' }));
    expect(await screen.findByRole('dialog', { name: 'Record a payment' })).toBeTruthy();
    cleanup();

    mocks.api.getReturn.mockResolvedValue(record({ ...noFee, amount_paid_cents: 5000, credit_cents: 5000, payment_status: 'paid', paid_at: '2026-12-05T02:00:00Z' }));
    renderDetail();
    const owed = within(await section('Our fee')).getByLabelText('What is owed');
    expect(owed.textContent).toContain('Paid$50.00, Dec 5, 2026');
    expect(owed.textContent).toContain('Paid ahead$50.00');
  });

  it('shows a fee that was discounted to nothing, with its reason', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ gross_fee_cents: 25000, final_fee_cents: 0, balance_due_cents: 0, discount_amount_cents: 25000, discount_reason: 'Family' }));
    renderDetail();
    const card = await section('Our fee');
    expect(within(card).queryByText('No fee yet')).toBeNull();
    expect(within(card).getByText('Nothing owed')).toBeTruthy();
    expect(within(card).getByLabelText('What is owed').textContent).toContain('Discount$250.00, Family');
    expect(within(card).getByRole('button', { name: 'Change the fee' })).toBeTruthy();
  });

  it('shows payment notes when they are all there is', async () => {
    mocks.api.getReturn.mockResolvedValue(record({ ...noFee, payment_notes: 'Will pay in March' }));
    renderDetail();
    expect(within(await section('Our fee')).getByText('Will pay in March')).toBeTruthy();
  });

  it('lists what the fee is for without opening the form', async () => {
    mocks.api.getReturn.mockResolvedValue(record({
      base_fee_cents: 20000, fee_line_items: [{ label: 'Schedule C', amount_cents: 5000 }], amount_paid_cents: 25000, balance_due_cents: 0, payment_status: 'paid', paid_at: '2026-12-05T02:00:00Z',
    }));
    renderDetail();
    const card = await section('Our fee');
    await userEvent.click(within(card).getByRole('button', { name: 'What the fee is for' }));
    const lines = card.querySelector('dl[aria-label="What the fee is for"]');
    expect(lines?.textContent).toBe('Base fee$200.00Schedule C$50.00');
    expect(within(card).getByText(/Dec 5, 2026/)).toBeTruthy();
  });
});

describe('What is read only when it is seen', () => {
  type Tell = (entries: { isIntersecting: boolean; intersectionRatio: number }[]) => void;
  // Watches what is asked for. `belowBy` is how far under the screen it is: 0 and less is on it.
  function watch(belowBy: number): void {
    vi.stubGlobal('IntersectionObserver', class {
      private readonly margin: number;
      private readonly tell: Tell;
      constructor(tell: Tell, options?: IntersectionObserverInit) {
        this.tell = tell;
        const sides = (options?.rootMargin ?? '0px').split(' ');
        this.margin = Number.parseFloat(sides[2] ?? sides[0]);
      }
      observe(): void {
        const seen = belowBy <= 0 || belowBy < this.margin;
        queueMicrotask(() => this.tell([{ isIntersecting: seen, intersectionRatio: seen ? 1 : 0 }]));
      }
      disconnect(): void { /* nothing to stop */ }
    });
  }
  const pause = () => act(async () => { await new Promise((resolve) => { setTimeout(resolve, 400); }); });

  it('leaves permissions, client emails, payments and other returns alone while they are just under the screen', async () => {
    watch(100);
    renderDetail();
    await section('Our fee');
    await pause();
    for (const read of [mocks.api.listConsentsWithForms, mocks.api.listClientEmails, mocks.api.listClientReturns, mocks.api.listPayments]) expect(read).not.toHaveBeenCalled();
    await userEvent.click(screen.getByRole('button', { name: 'Show signed permissions' }));
    expect(mocks.api.listConsentsWithForms).toHaveBeenCalledTimes(1);
  });

  it('reads them once they are on the screen', async () => {
    watch(0);
    renderDetail();
    await section('Our fee');
    await pause();
    for (const read of [mocks.api.listConsentsWithForms, mocks.api.listClientEmails, mocks.api.listClientReturns, mocks.api.listPayments]) expect(read).toHaveBeenCalledTimes(1);
  });

  it('waits while the tab is in the background', async () => {
    const hidden = vi.spyOn(document, 'hidden', 'get').mockReturnValue(true);
    watch(0);
    renderDetail();
    await section('Our fee');
    await pause();
    for (const read of [mocks.api.listConsentsWithForms, mocks.api.listClientEmails, mocks.api.listClientReturns, mocks.api.listPayments]) expect(read).not.toHaveBeenCalled();
    hidden.mockReturnValue(false);
    act(() => { document.dispatchEvent(new Event('visibilitychange')); });
    await pause();
    expect(mocks.api.listConsentsWithForms).toHaveBeenCalledTimes(1);
    hidden.mockRestore();
  });

  it('waits while the page is being printed', async () => {
    // Nothing is read before printing starts, however slow the page was to load.
    const hidden = vi.spyOn(document, 'hidden', 'get').mockReturnValue(true);
    watch(0);
    renderDetail();
    await section('Our fee');
    act(() => { window.dispatchEvent(new Event('beforeprint')); });
    hidden.mockRestore();
    act(() => { document.dispatchEvent(new Event('visibilitychange')); });
    await pause();
    expect(mocks.api.listConsentsWithForms).not.toHaveBeenCalled();
    act(() => { window.dispatchEvent(new Event('afterprint')); });
    await pause();
    expect(mocks.api.listConsentsWithForms).toHaveBeenCalledTimes(1);
  });
});

describe('Going to a part of the page', () => {
  const scrolled: Element[] = [];
  const before = Element.prototype.scrollIntoView;
  beforeEach(() => {
    scrolled.length = 0;
    Element.prototype.scrollIntoView = function remember(this: Element) { scrolled.push(this); };
  });
  afterEach(() => { Element.prototype.scrollIntoView = before; });
  const landed = async () => {
    const heading = await screen.findByRole('heading', { name: 'Signed permissions' });
    await waitFor(() => expect(document.activeElement).toBe(heading));
    return heading;
  };

  it('goes again when the link to the open part is followed, and not when a form opens or closes', async () => {
    renderDetail('/tax/returns/71/consents');
    const heading = await landed();
    await openDetails();
    scrolled.length = 0;
    await userEvent.click(screen.getByRole('button', { name: 'Edit details' }));
    await userEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(scrolled).toEqual([]);
    await userEvent.click(screen.getByRole('button', { name: 'Go /tax/returns/71/consents' }));
    expect(scrolled.length).toBeGreaterThan(0);
    expect(document.activeElement).toBe(heading);
  });

  it('lines up again when one card above grows, until the reader types or moves on', async () => {
    const watchers: { grow: () => void; watched: Element[] }[] = [];
    vi.stubGlobal('ResizeObserver', class {
      private readonly mine: { grow: () => void; watched: Element[] };
      constructor(tell: () => void) { this.mine = { grow: tell, watched: [] }; watchers.push(this.mine); }
      observe(element: Element): void { this.mine.watched.push(element); }
      unobserve(): void { /* not used here */ }
      disconnect(): void { this.mine.watched = []; }
    });
    const grow = (card: Element) => act(() => watchers.filter((item) => item.watched.includes(card)).forEach((item) => item.grow()));
    renderDetail('/tax/returns/71/consents');
    await landed();
    const fee = (await section('Our fee')).parentElement as Element;
    scrolled.length = 0;
    grow(fee);
    expect(scrolled.length).toBe(1);
    await userEvent.type(await notes(), 'A');
    scrolled.length = 0;
    grow(fee);
    expect(scrolled).toEqual([]);
  });
});

describe('Between saves and returns', () => {
  it('keeps what is typed in the notes while they are being saved', async () => {
    let finish: (value: TaxReturnRecord) => void = () => undefined;
    mocks.api.updateReturn.mockImplementationOnce(() => new Promise<TaxReturnRecord>((resolve) => { finish = resolve; }));
    renderDetail();
    await userEvent.type(await notes(), 'Call');
    await userEvent.click(screen.getByRole('button', { name: 'Save notes' }));
    await userEvent.type(await notes(), ' after five');
    await act(async () => { finish(record({ notes: 'Call', updated_at: '2026-12-08T00:00:00Z' })); });
    expect((await notes()).value).toBe('Call after five');
    expect(screen.queryByText('Notes saved.')).toBeNull();
    mocks.api.updateReturn.mockResolvedValueOnce(record({ notes: 'Call after five', updated_at: '2026-12-09T00:00:00Z' }));
    await userEvent.click(await screen.findByRole('button', { name: 'Save notes' }));
    expect(mocks.api.updateReturn).toHaveBeenLastCalledWith(71, { notes: 'Call after five' });
    expect(await screen.findByText('Notes saved.')).toBeTruthy();
  });
});
