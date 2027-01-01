// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError, type Invoice, type InvoiceBillingProfile } from '@/services/api';
import { InvoiceCenter } from './InvoiceCenter';

const api = vi.hoisted(() => ({
  invoices: { list: vi.fn(), get: vi.fn(), updateEmail: vi.fn(), create: vi.fn(), update: vi.fn(), recordPayment: vi.fn(), voidCredit: vi.fn() },
  recipients: { list: vi.fn() },
  profiles: { list: vi.fn() },
  receivables: { summary: vi.fn() },
  recurrences: { list: vi.fn(), create: vi.fn(), update: vi.fn() },
  sendSchedules: { list: vi.fn(), create: vi.fn(), update: vi.fn() },
}));

vi.mock('@/services/api', async (original) => ({
  ApiError: (await original<typeof import('@/services/api')>()).ApiError,
  invoicesApi: api.invoices,
  invoiceRecipientsApi: api.recipients,
  invoiceBillingProfilesApi: api.profiles,
  invoiceReceivablesApi: api.receivables,
  invoiceRecurrencesApi: api.recurrences,
  invoiceSendSchedulesApi: api.sendSchedules,
  organizationsApi: { get: vi.fn() },
}));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, actions }: { title: string; actions?: ReactNode }) => <div><h1>{title}</h1>{actions}</div>,
}));
const auth = vi.hoisted(() => ({ user: { id: 1, organization_id: 1, role: 'admin', organization_name: 'Cornerstone' } as Record<string, unknown> }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));
const tax = vi.hoisted(() => ({ listBills: vi.fn(), syncInvoicePayment: vi.fn(), updateReturn: vi.fn() }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: tax }));
const companyContext = vi.hoisted(() => ({
  activeCompany: { id: 1, name: 'Cornerstone', organization_id: 1 },
  activeOrganizationId: 1,
  activeOrganizationName: 'Cornerstone',
  companies: [] as Array<{ id: number; name: string; organization_id: number; organization_name?: string }>,
  billingCompanyIds: null as number[] | null,
}));
const finance = vi.hoisted(() => ({ switchBook: vi.fn(), canAdd: true, books: [{ id: 1 }, { id: 9 }] }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => companyContext }));
vi.mock('@/contexts/FinanceBookContext', () => ({
  useFinanceBook: () => ({ activeBook: { id: 1, name: 'Cornerstone' }, books: finance.books, switchBook: finance.switchBook }),
  FinanceBookSelector: ({ compactLabel }: { compactLabel?: string }) => <p>{compactLabel}</p>,
  useCanAddFinanceBook: () => finance.canAdd,
  AddFinanceBookForm: () => <form aria-label="Add financial book" />,
  ADD_FINANCE_BOOK_HELP: 'Choose whose finances this book will hold.',
}));

const SUBJECT = "Invoice 07052 - MoSa's Hot Box, Inc. - November 2026";
const BODY = 'Hello,\n\nPlease find attached invoice 07052 for November 2026. The amount due is $300.00, due by December 15, 2026.\n\nThank you for your business.\nCornerstone Payroll LLC';

const profile: InvoiceBillingProfile = {
  id: 2, organization_id: 1, name: 'Cornerstone', active: true, is_default: true,
  numbering_style: 'continuing', next_invoice_number: 7055, invoice_number_width: 5, next_invoice_number_preview: '07055', service_catalog: [],
} as InvoiceBillingProfile;

function issuedInvoice(overrides: Partial<Invoice> = {}): Invoice {
  return {
    id: 7, organization_id: 1, invoice_recipient_id: 3, invoice_billing_profile_id: 2, recipient_name: "MoSa's Hot Box, Inc.",
    billing_profile_name: 'Cornerstone', invoice_number: '07052', invoice_date: '2026-11-30', due_date: '2026-12-15', currency: 'USD',
    origin: 'native', service_period_start: '2026-11-01', service_period_end: '2026-11-30', discount_type: 'none', discount_value: 0,
    subtotal_amount: 300, discount_amount: 0, total_amount: 300, amount_paid: 0, credit_total: 0, balance_due: 300, status: 'open',
    base_status: 'open', archived: false, payment_terms: 'Net 15', line_item_count: 1, has_artifact: true,
    created_at: '2026-11-30T00:00:00Z', updated_at: '2026-11-30T00:00:00Z',
    artifacts: [{ id: 1, kind: 'issued_pdf', filename: '07052.pdf', content_type: 'application/pdf', byte_size: 10, sha256: 'abc', created_at: '2026-11-30T00:00:00Z' }],
    payments: [], credit_notes: [], events: [],
    deliveries: [{ id: 11, channel: 'email', recipient: 'billing@mosas.example', delivered_at: '2026-11-30T01:00:00Z', created_at: '2026-11-30T01:00:00Z',
      email_subject: 'Invoice 07052 (first send)', email_body: 'Hi Mo, attached.', correctable: false }],
    invoice_recipient: { id: 3, name: "MoSa's Hot Box, Inc.", email: 'billing@mosas.example', payment_terms: 'Net 15' },
    email: { subject: SUBJECT, body: BODY, default_subject: SUBJECT, default_body: BODY, subject_customized: false, body_customized: false },
    recurring_terms: { payment_terms: 'Net 15', due_after_days: 15 },
    ...overrides,
  } as Invoice;
}

async function openInvoice() {
  const user = userEvent.setup();
  render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
  await user.click(await screen.findByRole('button', { name: /07052/ }));
  const dialog = await screen.findByRole('dialog', { name: /07052/ });
  return { user, dialog };
}

// The draft form is reached by Edit draft; New invoice opens the one-page
// invoice (InvoiceNew) instead.
function draftInvoice(overrides: Partial<Invoice> = {}): Invoice {
  return issuedInvoice({
    id: 9, invoice_number: 'DRAFT-a', status: 'draft', base_status: 'draft', artifacts: [], deliveries: [], company_id: null,
    line_items: [{ id: 21, description: '', quantity: 1, rate: 0, position: 0, line_kind: 'service_fee' }],
    ...overrides,
  });
}

async function openDraftForm(overrides: Partial<Invoice> = {}) {
  const draft = draftInvoice(overrides);
  api.invoices.list.mockResolvedValue({ invoices: [draft] });
  api.invoices.get.mockResolvedValue({ invoice: draft });
  const user = userEvent.setup();
  render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
  await user.click(await screen.findByRole('button', { name: /Draft/ }));
  const details = await screen.findByRole('dialog', { name: /Draft/ });
  await user.click(within(details).getByRole('button', { name: 'Edit draft' }));
  const dialog = await screen.findByRole('dialog', { name: 'Edit draft invoice' });
  return { user, dialog };
}

describe('InvoiceCenter', () => {
  beforeEach(() => {
    finance.switchBook.mockReset();
    vi.useFakeTimers({ toFake: ['Date'], shouldAdvanceTime: true });
    vi.setSystemTime(new Date('2026-11-21T02:00:00Z'));
    Object.values(api).forEach((group) => Object.values(group).forEach((mock) => mock.mockReset()));
    api.invoices.list.mockResolvedValue({ invoices: [issuedInvoice()] });
    api.invoices.get.mockResolvedValue({ invoice: issuedInvoice() });
    api.recipients.list.mockResolvedValue({ invoice_recipients: [] });
    api.profiles.list.mockResolvedValue({ invoice_billing_profiles: [profile] });
    api.receivables.summary.mockResolvedValue({ as_of: '2026-11-21', totals: {}, aging: {}, by_recipient: [] });
    api.recurrences.list.mockResolvedValue({ invoice_recurrences: [] });
    api.sendSchedules.list.mockResolvedValue({ invoice_send_schedules: [] });
    api.sendSchedules.create.mockResolvedValue({ invoice_send_schedule: {} });
    api.recurrences.create.mockResolvedValue({ invoice_recurrence: {} });
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    companyContext.companies = [];
    companyContext.billingCompanyIds = null;
  });

  it('switches to the book named by a direct invoice link before looking up the invoice', async () => {
    render(<MemoryRouter initialEntries={['/tools/invoices?invoice=9&finance_book_id=9']}><InvoiceCenter /></MemoryRouter>);
    await waitFor(() => expect(finance.switchBook).toHaveBeenCalledWith(9, { remember: false }));
    expect(api.invoices.get).not.toHaveBeenCalled();
  });

  it('refuses an unavailable book without looking up the invoice', async () => {
    render(<MemoryRouter initialEntries={['/tools/invoices?invoice=9&finance_book_id=99']}><InvoiceCenter /></MemoryRouter>);
    expect(await screen.findByText('This invoice belongs to a financial book you can’t open.')).toBeTruthy();
    expect(finance.switchBook).not.toHaveBeenCalled();
    expect(api.invoices.get).not.toHaveBeenCalled();
  });

  it('names a different organization only when a switchable company supplies its name', async () => {
    companyContext.companies = [{ id: 4, name: 'Sample Company', organization_id: 2, organization_name: 'Sample Firm' }];
    render(<MemoryRouter initialEntries={['/tools/invoices?invoice=9&finance_book_id=99&organization_id=2']}><InvoiceCenter /></MemoryRouter>);
    expect(await screen.findByText('Switch to Sample Firm to open this invoice.')).toBeTruthy();
    expect(api.invoices.get).not.toHaveBeenCalled();
  });

  it('links a tax draft back to its return instead of opening the invoice editor', async () => {
    api.invoices.get.mockResolvedValue({ invoice: { ...draftInvoice(), manual_delivery_only: true } });
    render(<MemoryRouter initialEntries={[{ pathname: '/tools/invoices', search: '?invoice=9&finance_book_id=1', state: { taxInvoice: { invoiceId: 9, returnId: 71 } } }]}><InvoiceCenter /></MemoryRouter>);
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('Invoice · Draft · Cornerstone')).toBeTruthy();
    expect(within(dialog).queryByRole('button', { name: 'Edit draft' })).toBeNull();
    expect(within(dialog).getByRole('link', { name: 'Change the fee on the return' }).getAttribute('href')).toBe('/tax/returns/71/fees');
  });

  it('opens a tax invoice outside the list and shows its manual delivery actions', async () => {
    api.invoices.list.mockResolvedValue({ invoices: [] });
    api.invoices.get.mockResolvedValue({ invoice: { ...issuedInvoice(), recipient_name: 'Sample Tax Client', manual_delivery_only: true } });
    render(<MemoryRouter initialEntries={['/tools/invoices?invoice=7&finance_book_id=1']}><InvoiceCenter /></MemoryRouter>);
    const dialog = await screen.findByRole('dialog', { name: /Sample Tax Client/ });
    expect(within(dialog).getByRole('button', { name: 'Download original' })).toBeTruthy();
    // It already has a delivery, so it isn't offered as if it were still waiting to go out.
    expect(within(dialog).getByText('This bill is sent')).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Record another send' })).toBeTruthy();
    expect(within(dialog).queryByRole('button', { name: 'Mark as sent (by my own email)' })).toBeNull();
    expect(within(dialog).queryByRole('button', { name: 'Send now' })).toBeNull();
    expect(within(dialog).queryByRole('button', { name: 'Schedule email' })).toBeNull();
    expect(within(dialog).queryByRole('button', { name: 'Make recurring' })).toBeNull();
  });

  describe('tax bills', () => {
    const PLAIN = auth.user;
    const bill = {
      invoice_id: 7, invoice_number: '07052', status: 'open', total: '300.0', amount_paid: '0.0', balance_due: '300.0', due_date: null, invoice_date: '2026-11-30',
      sent: true, recipient_name: 'Sample Tax Client', finance_book_id: 1,
      tax_return: { id: 71, tax_client_id: 5, client_name: 'Sample Tax Client', tax_year: 2026, return_type: 'individual', bill_shared: false, portal_visible: true },
    };
    beforeEach(() => {
      Object.values(tax).forEach((mock) => mock.mockReset());
      auth.user = { ...PLAIN, tax_staff: true, tax_workspace_active: true, organization_modules: ['org.tax_practice', 'org.firm_ops'], capabilities: ['manage_organization'] };
      tax.listBills.mockResolvedValue({ bills: [bill], truncated: false });
      api.invoices.list.mockResolvedValue({ invoices: [] });
      api.invoices.get.mockResolvedValue({ invoice: { ...issuedInvoice(), recipient_name: 'Sample Tax Client', manual_delivery_only: true } });
    });
    afterEach(() => { auth.user = PLAIN; });

    it('asks for no tax bills without Tax access', async () => {
      auth.user = PLAIN;
      render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
      await screen.findByText('No invoices yet');
      expect(screen.queryByRole('heading', { name: 'Tax bills' })).toBeNull();
      expect(tax.listBills).not.toHaveBeenCalled();
    });

    it('lists tax bills apart from the other invoices, says so, and copies a payment to the return', async () => {
      const user = userEvent.setup();
      render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
      expect(await screen.findByRole('link', { name: 'Tax bills are in their own list above.' })).toBeTruthy();
      const list = await screen.findByRole('list', { name: 'Tax bills' });
      await user.click(within(list).getByRole('button', { name: /Sample Tax Client/ }));
      const dialog = await screen.findByRole('dialog', { name: /Sample Tax Client/ });
      expect(within(dialog).getByRole('link', { name: 'Back to Sample Tax Client’s 2026 return' }).getAttribute('href')).toBe('/tax/returns/71/fees');
      expect(within(dialog).getByRole('button', { name: 'Show this bill to the client' })).toBeTruthy();

      // The first answer is lost, so the form is sent again: the message says what was saved.
      const saved = { id: 5, amount: 100, received_on: '2026-11-21', payment_method: 'check', created_at: '2026-11-21T00:00:00Z' };
      api.invoices.recordPayment.mockRejectedValueOnce(new Error('Network lost'));
      api.invoices.recordPayment.mockResolvedValue({ payment_id: 5, repeated: true, invoice: { ...issuedInvoice(), manual_delivery_only: true, amount_paid: 100, balance_due: 200, payments: [saved] } });
      tax.syncInvoicePayment.mockResolvedValue({});
      await user.click(within(dialog).getByRole('button', { name: 'Record payment' }));
      const save = await within(dialog).findByRole('button', { name: 'Save payment' });
      await user.click(save);
      expect(await screen.findByText('Network lost')).toBeTruthy();
      await user.click(save);
      await waitFor(() => expect(tax.syncInvoicePayment).toHaveBeenCalledWith(71, 1));
      expect(await screen.findByText('$100.00 was already recorded. The tax return is updated too.')).toBeTruthy();
      const keys = api.invoices.recordPayment.mock.calls.map((call) => call[1].request_key);
      expect(keys[0]).toMatch(/^[0-9a-f]{32}$/);
      expect(keys).toEqual([keys[0], keys[0]]);

      // Another payment is another form, so it gets its own key.
      api.invoices.recordPayment.mockResolvedValue({ payment_id: 6, repeated: false, invoice: { ...issuedInvoice(), manual_delivery_only: true, amount_paid: 150, balance_due: 150, payments: [saved, { ...saved, id: 6, amount: 50 }] } });
      await user.click(within(dialog).getByRole('button', { name: 'Record payment' }));
      await user.click(await within(dialog).findByRole('button', { name: 'Save payment' }));
      expect(await screen.findByText('$50.00 recorded. The tax return is updated too.')).toBeTruthy();
      expect(api.invoices.recordPayment.mock.calls[2][1].request_key).not.toBe(keys[0]);
    });

    it('says what was saved when a payment is changed and sent again, and shows it', async () => {
      const user = userEvent.setup();
      render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
      const list = await screen.findByRole('list', { name: 'Tax bills' });
      await user.click(within(list).getByRole('button', { name: /Sample Tax Client/ }));
      const dialog = await screen.findByRole('dialog', { name: /Sample Tax Client/ });
      const saved = { id: 5, amount: 100, received_on: '2026-11-21', payment_method: 'check', created_at: '2026-11-21T00:00:00Z' };
      const refusal = '$100.00 was already recorded from this form. If that’s wrong, reverse it under Payments and credits, then record it again.';
      api.invoices.recordPayment.mockRejectedValue(new ApiError(refusal, 409, undefined, {
        code: 'payment_already_recorded', error: refusal, payment_id: 5,
        invoice: { ...issuedInvoice(), recipient_name: 'Sample Tax Client', manual_delivery_only: true, amount_paid: 100, balance_due: 200, payments: [saved] },
      }));
      tax.syncInvoicePayment.mockResolvedValue({});
      await user.click(within(dialog).getByRole('button', { name: 'Record payment' }));
      await user.click(await within(dialog).findByRole('button', { name: 'Save payment' }));
      expect(await screen.findByText(refusal)).toBeTruthy();
      expect(within(dialog).queryByRole('button', { name: 'Save payment' })).toBeNull();
      expect(within(dialog).getByRole('button', { name: 'Reverse' })).toBeTruthy();
      await waitFor(() => expect(tax.syncInvoicePayment).toHaveBeenCalledWith(71, 1));
    });

    it('voids a credit on a tax bill from Payments and credits', async () => {
      const user = userEvent.setup();
      const credit = { id: 9, credit_number: 'CN-1', total_amount: 300, issue_date: '2026-11-22', reason: 'Sample credit', status: 'issued', created_at: '2026-11-22T00:00:00Z' };
      const credited = { ...issuedInvoice(), recipient_name: 'Sample Tax Client', manual_delivery_only: true, balance_due: 0, credit_notes: [credit] };
      api.invoices.get.mockResolvedValue({ invoice: credited });
      api.invoices.voidCredit.mockResolvedValue({ invoice: { ...credited, balance_due: 300, credit_notes: [{ ...credit, status: 'voided', void_reason: 'Moving it to the return', voided_at: '2026-11-23T00:00:00Z' }] } });
      render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
      const list = await screen.findByRole('list', { name: 'Tax bills' });
      await user.click(within(list).getByRole('button', { name: /Sample Tax Client/ }));
      const dialog = await screen.findByRole('dialog', { name: /Sample Tax Client/ });
      expect(await within(dialog).findByText('Payments and credits')).toBeTruthy();
      await user.click(within(dialog).getByRole('button', { name: 'Void' }));
      const confirm = await screen.findByRole('dialog', { name: 'Void credit note?' });
      await user.type(within(confirm).getByRole('textbox'), 'Moving it to the return');
      await user.click(within(confirm).getByRole('button', { name: 'Void credit note' }));
      await waitFor(() => expect(api.invoices.voidCredit).toHaveBeenCalledWith(7, 9, 'Moving it to the return'));
      expect(await screen.findByText(/Voided .*: Moving it to the return/)).toBeTruthy();
    });
  });

  it('never copies a customer\'s non-billable payroll client into the draft', async () => {
    companyContext.companies = [
      { id: 2, name: 'Live Client', organization_id: 1 },
      { id: 5, name: 'Harbor Finch Kitchen', organization_id: 1 },
    ];
    companyContext.billingCompanyIds = [ 2 ];
    api.recipients.list.mockResolvedValue({ invoice_recipients: [
      { id: 3, name: 'Kitchen customer', payment_terms: 'Net 15', active: true, company_id: 5 },
      { id: 4, name: 'Live customer', payment_terms: 'Net 15', active: true, company_id: 2 },
    ] });
    api.invoices.update.mockResolvedValue({ invoice: draftInvoice() });
    const { user, dialog } = await openDraftForm({ invoice_recipient_id: 4, company_id: 2 });
    const payrollClient = within(dialog).getByLabelText('Payroll client (optional)') as HTMLSelectElement;
    expect(within(payrollClient).queryByRole('option', { name: 'Harbor Finch Kitchen' })).toBeNull();

    await user.selectOptions(within(dialog).getByLabelText('Bill to'), '4');
    expect(payrollClient.value).toBe('2');
    await user.selectOptions(within(dialog).getByLabelText('Bill to'), '3');
    expect(payrollClient.value).toBe('');

    await user.type(within(dialog).getByRole('textbox', { name: 'Line 1 description' }), 'Payroll services');
    await user.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await waitFor(() => expect(api.invoices.update).toHaveBeenCalled());
    expect(api.invoices.update.mock.calls[0][1]).toMatchObject({ invoice_recipient_id: 3, company_id: null });
  });

  it('starts a new invoice on its own page, with the assistant as a named second choice', async () => {
    render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
    await screen.findByRole('button', { name: /07052/ });
    expect(screen.getByRole('link', { name: 'New invoice' }).getAttribute('href')).toBe('/tools/invoices/new');
    await userEvent.click(screen.getByRole('button', { name: 'More for invoices' }));
    expect(screen.getByRole('menuitem', { name: 'Write one with the AI assistant' }).getAttribute('href')).toBe('/tools/invoices/assistant');
    expect(screen.queryByRole('button', { name: 'New invoice' })).toBeNull();
  });

  it.each([['one book', [{ id: 1 }]], ['several books', [{ id: 1 }, { id: 9 }]]])('adds a financial book from More with %s, only for people who may', async (_label, books) => {
    finance.books = books;
    try {
      const view = render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
      await screen.findByRole('button', { name: /07052/ });
      expect(screen.getByText('Whose invoices')).toBeTruthy();
      await userEvent.click(screen.getByRole('button', { name: 'More for invoices' }));
      await userEvent.click(screen.getByRole('menuitem', { name: 'Add financial book' }));
      expect(within(screen.getByRole('dialog', { name: 'Add financial book' })).getByRole('form', { name: 'Add financial book' })).toBeTruthy();
      view.unmount();

      finance.canAdd = false;
      render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
      await screen.findByRole('button', { name: /07052/ });
      await userEvent.click(screen.getByRole('button', { name: 'More for invoices' }));
      expect(screen.queryByRole('menuitem', { name: 'Add financial book' })).toBeNull();
    } finally {
      finance.books = [{ id: 1 }, { id: 9 }];
      finance.canAdd = true;
    }
  });

  it('leads with the list: totals in one block, recurring after the invoices, plain words', async () => {
    render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
    await screen.findByRole('button', { name: /07052/ });
    const list = screen.getByRole('heading', { name: 'Invoices', level: 2 });
    const recurring = screen.getByRole('heading', { name: 'Recurring invoices' });
    expect(list.compareDocumentPosition(recurring) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(screen.getByText('Not paid yet').closest('dl')!.querySelectorAll('dt')).toHaveLength(5);
    expect(document.body.textContent).not.toMatch(/native invoice|Receivables aging|Payroll client:|non-reversed/);
  });

  it('prefills the send panel with the default email and sends the edited subject', async () => {
    const { user, dialog } = await openInvoice();

    await user.click(within(dialog).getByRole('button', { name: 'Send now' }));
    const subject = within(dialog).getByRole('textbox', { name: 'Subject' });
    expect(subject).toHaveProperty('value', SUBJECT);
    expect(within(dialog).getByRole('textbox', { name: 'Message' })).toHaveProperty('value', BODY);

    await user.clear(subject);
    await user.type(subject, 'Invoice 07052 - November 2026 (corrected)');
    await user.click(within(dialog).getByRole('button', { name: 'Confirm and send' }));

    await waitFor(() => expect(api.sendSchedules.create).toHaveBeenCalledWith({
      invoice_id: 7, recipients: ['billing@mosas.example'], send_now: true, subject: 'Invoice 07052 - November 2026 (corrected)', body: BODY,
    }));
  });

  it('edits an issued invoice email and shows what each send said', async () => {
    api.invoices.updateEmail.mockResolvedValue({ invoice: issuedInvoice() });
    const { user, dialog } = await openInvoice();

    const history = within(dialog).getByText('Delivery history').closest('div')!.parentElement!;
    expect(within(history).getByText('Subject: Invoice 07052 (first send)')).toBeTruthy();

    const card = within(dialog).getByRole('region', { name: 'Email message' });
    expect(within(card).getByText(SUBJECT)).toBeTruthy();
    await user.click(within(card).getByRole('button', { name: 'Edit email' }));
    const message = within(card).getByRole('textbox', { name: 'Message' });
    await user.clear(message);
    await user.type(message, 'Hi Mo,{enter}{enter}November is attached.');
    await user.click(within(card).getByRole('button', { name: 'Save email' }));

    // The unchanged subject is the default, so it is saved blank and keeps following the invoice.
    await waitFor(() => expect(api.invoices.updateEmail).toHaveBeenCalledWith(7, { email_subject: '', email_body: 'Hi Mo,\n\nNovember is attached.' }));
  });

  it('labels the draft dialog and previews the continuing number', async () => {
    const { dialog } = await openDraftForm();
    expect(dialog.getAttribute('aria-modal')).toBe('true');
    expect(within(dialog).getByRole('textbox', { name: /Invoice number/ }).getAttribute('placeholder')).toBe('Next: 07055 (assigned when issued)');
  });

  it('keeps each line-item field labelled after the row layout change', async () => {
    const { user, dialog } = await openDraftForm();

    await user.type(within(dialog).getByRole('textbox', { name: 'Line 1 product or service' }), 'Bookkeeping');
    await user.selectOptions(within(dialog).getByRole('combobox', { name: 'Line 1 kind' }), 'reimbursement');
    expect(within(dialog).getByRole('textbox', { name: 'Line 1 description' })).toBeTruthy();
    expect(within(dialog).getByRole('textbox', { name: 'Quantity' })).toBeTruthy();
    expect(within(dialog).getByRole('textbox', { name: 'Rate' })).toBeTruthy();
    expect(within(dialog).getByRole('textbox', { name: 'Line 1 product or service' })).toHaveProperty('value', 'Bookkeeping');
    expect(within(dialog).getByRole('combobox', { name: 'Line 1 kind' })).toHaveProperty('value', 'reimbursement');

    // In the five-column layout each label is a subgrid over one shared label row and one
    // shared input row, so the inputs line up even when a narrow column wraps its label.
    for (const field of [
      within(dialog).getByRole('textbox', { name: 'Line 1 product or service' }),
      within(dialog).getByRole('textbox', { name: 'Line 1 description' }),
      within(dialog).getByRole('textbox', { name: 'Quantity' }),
      within(dialog).getByRole('textbox', { name: 'Rate' }),
    ]) {
      const label = field.closest('label')!.className.split(/\s+/);
      expect(label).toEqual(expect.arrayContaining(['@2xl:grid', '@2xl:grid-rows-subgrid', '@2xl:row-start-1']));
    }
    expect(within(dialog).getByRole('button', { name: 'Remove line 1' }).className.split(/\s+/)).toContain('@2xl:row-start-2');

    await user.click(within(dialog).getByRole('button', { name: 'Remove line 1' }));
    expect(within(dialog).queryByRole('textbox', { name: 'Line 1 product or service' })).toBeNull();
  });

  it('lets a cleared rate or quantity stay blank while a new value is typed', async () => {
    const { user, dialog } = await openDraftForm();

    const rate = within(dialog).getByRole('textbox', { name: 'Rate' });
    await user.clear(rate);
    expect(rate).toHaveProperty('value', '');
    await user.type(rate, '624.85');
    expect(rate).toHaveProperty('value', '624.85');

    const quantity = within(dialog).getByRole('textbox', { name: 'Quantity' });
    await user.clear(quantity);
    await user.type(quantity, '2');
    expect(quantity).toHaveProperty('value', '2');
  });

  it('starts a recurrence the period after the invoice and follows the customer terms', async () => {
    const { user, dialog } = await openInvoice();

    await user.click(within(dialog).getByRole('button', { name: 'Make recurring' }));
    expect(within(dialog).getByLabelText('First invoice date')).toHaveProperty('value', '2026-12-01');
    expect(within(dialog).queryByLabelText('Due after days')).toBeNull();
    expect(within(dialog).getByText('Net 15')).toBeTruthy();

    await user.selectOptions(within(dialog).getByLabelText('Repeat'), 'week');
    expect(within(dialog).getByLabelText('First invoice date')).toHaveProperty('value', '2026-11-22');
    await user.selectOptions(within(dialog).getByLabelText('Repeat'), 'month');
    await user.click(within(dialog).getByRole('button', { name: 'Create schedule' }));

    await waitFor(() => expect(api.recurrences.create).toHaveBeenCalledWith({
      source_invoice_id: 7, start_on: '2026-12-01', ends_on: null, interval_unit: 'month', interval_count: 1,
    }));
  });

  it('asks for due days, defaulted from the terms, when the sender does not follow customer terms', async () => {
    api.invoices.get.mockResolvedValue({ invoice: issuedInvoice({ recurring_terms: null }) });
    const { user, dialog } = await openInvoice();

    await user.click(within(dialog).getByRole('button', { name: 'Make recurring' }));

    expect(within(dialog).getByLabelText('Due after days')).toHaveProperty('value', '15');
  });

  it("doesn't carry one invoice's unsaved email edit into the next invoice it shows", async () => {
    const B_SUBJECT = "Invoice 07055 - MoSa's Hot Box, Inc. - December 2026";
    const draftB = issuedInvoice({
      id: 9, invoice_number: 'DRAFT-b', status: 'draft', base_status: 'draft', artifacts: [], deliveries: [],
      line_items: [{ id: 22, description: '', quantity: 1, rate: 300, position: 0, line_kind: 'service_fee' }],
      email: { subject: B_SUBJECT, body: BODY, default_subject: B_SUBJECT, default_body: BODY, subject_customized: false, body_customized: false },
    });
    api.recipients.list.mockResolvedValue({ invoice_recipients: [{ id: 3, name: "MoSa's Hot Box, Inc.", payment_terms: 'Net 15', active: true }] });
    api.invoices.list.mockResolvedValue({ invoices: [issuedInvoice(), draftB] });
    api.invoices.get.mockImplementation(async (id: number) => ({ invoice: id === 9 ? draftB : issuedInvoice() }));
    api.invoices.update.mockResolvedValue({ invoice: draftB });
    const { user, dialog } = await openInvoice();

    const card = within(dialog).getByRole('region', { name: 'Email message' });
    await user.click(within(card).getByRole('button', { name: 'Edit email' }));
    const subject = within(card).getByRole('textbox', { name: 'Subject' });
    await user.clear(subject);
    await user.type(subject, 'Unsaved text for 07052');
    await user.click(within(dialog).getByRole('button', { name: 'Close' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

    await user.click(screen.getByRole('button', { name: /Draft/ }));
    await user.click(within(await screen.findByRole('dialog', { name: /Draft/ })).getByRole('button', { name: 'Edit draft' }));
    const newDialog = await screen.findByRole('dialog', { name: 'Edit draft invoice' });
    await user.type(within(newDialog).getByRole('textbox', { name: 'Line 1 description' }), 'Payroll services');
    await user.click(within(newDialog).getByRole('button', { name: 'Save changes' }));

    const dialogB = await screen.findByRole('dialog', { name: /Draft/ });
    const cardB = within(dialogB).getByRole('region', { name: 'Email message' });
    expect(within(cardB).getByText(B_SUBJECT)).toBeTruthy();
    expect(within(cardB).queryByRole('textbox', { name: 'Subject' })).toBeNull();
    expect(within(dialogB).queryByDisplayValue('Unsaved text for 07052')).toBeNull();
    expect(api.invoices.updateEmail).not.toHaveBeenCalled();
  });

  it.each([
    ['Subject', { email_subject: '', email_body: 'Custom message' }],
    ['Message', { email_subject: 'Custom subject', email_body: '' }],
  ])('clearing only the %s restores just that default', async (field, expected) => {
    const custom = { subject: 'Custom subject', body: 'Custom message', default_subject: SUBJECT, default_body: BODY, subject_customized: true, body_customized: true };
    api.invoices.get.mockResolvedValue({ invoice: issuedInvoice({ email: custom }) });
    api.invoices.updateEmail.mockResolvedValue({ invoice: issuedInvoice() });
    const { user, dialog } = await openInvoice();

    const card = within(dialog).getByRole('region', { name: 'Email message' });
    await user.click(within(card).getByRole('button', { name: 'Edit email' }));
    await user.clear(within(card).getByRole('textbox', { name: field }));
    await user.click(within(card).getByRole('button', { name: 'Save email' }));

    await waitFor(() => expect(api.invoices.updateEmail).toHaveBeenCalledWith(7, expected));
  });

  describe('keyboard focus in the invoice dialog', () => {
    // jsdom has no layout, so offsetParent is always null; treat attached
    // elements as visible so the dialog's Tab cycling sees its controls.
    let restoreOffsetParent: () => void = () => {};
    beforeEach(() => {
      const original = Object.getOwnPropertyDescriptor(HTMLElement.prototype, 'offsetParent');
      Object.defineProperty(HTMLElement.prototype, 'offsetParent', { configurable: true, get() { return (this as HTMLElement).parentElement; } });
      restoreOffsetParent = () => { if (original) Object.defineProperty(HTMLElement.prototype, 'offsetParent', original); };
    });
    afterEach(() => restoreOffsetParent());

    it('moves focus in, keeps Tab inside, closes on Escape and returns focus to the invoice', async () => {
      const user = userEvent.setup();
      render(<MemoryRouter><InvoiceCenter /></MemoryRouter>);
      const trigger = await screen.findByRole('button', { name: /07052/ });
      await user.click(trigger);
      const dialog = await screen.findByRole('dialog', { name: /07052/ });

      await waitFor(() => expect(dialog.contains(document.activeElement)).toBe(true));
      const close = within(dialog).getByRole('button', { name: 'Close' });
      expect(document.activeElement).toBe(close);

      await user.tab({ shift: true });
      expect(dialog.contains(document.activeElement)).toBe(true);
      expect(document.activeElement).not.toBe(close);
      await user.tab();
      expect(document.activeElement).toBe(close);
      for (let step = 0; step < 25; step += 1) {
        await user.tab();
        expect(dialog.contains(document.activeElement)).toBe(true);
      }

      await user.keyboard('{Escape}');
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(document.activeElement).toBe(trigger);
    });
  });
});
