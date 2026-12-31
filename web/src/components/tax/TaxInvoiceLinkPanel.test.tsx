// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from './TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxReturnDetail } from '@/services/tax-practice';
import { TaxInvoiceLinkPanel } from './TaxInvoiceLinkPanel';

const mocks = vi.hoisted(() => ({
  api: { getInvoiceLink: vi.fn(), createInvoiceLink: vi.fn(), syncInvoicePayment: vi.fn(), unlinkInvoice: vi.fn() },
  books: vi.fn(),
  recipients: vi.fn(),
  user: { id: 3, role: 'org_admin', organization_modules: ['org.tax_practice', 'org.firm_ops'], capabilities: ['manage_organization'] },
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: mocks.user }) }));
vi.mock('@/services/api', async (original) => ({
  ...(await original<typeof import('@/services/api')>()),
  financeBooksApi: { list: mocks.books },
  invoiceRecipientsApi: { list: mocks.recipients },
}));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee' as const };
const taxReturn = { id: 71, tax_client_id: 5, final_fee_cents: 25000 } as TaxReturnDetail;
const linked = {
  tax_return_id: 71, linked: true, invoice_id: 401, invoice_number: 'INV-0042', status: 'sent', total: '250.0', amount_paid: '100.0',
  balance_due: '150.0', paid: false, invoice_recipient_id: 501, recipient_tax_practice_origin: true, finance_book_id: 9,
};

function renderPanel(onReturnChanged = vi.fn(), changes: Partial<TaxReturnDetail> = {}) {
  render(
    <MemoryRouter>
      <TaxPracticeContextProvider value={context}>
        <TaxInvoiceLinkPanel taxReturn={{ ...taxReturn, ...changes }} onReturnChanged={onReturnChanged} />
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
  return onReturnChanged;
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.clear();
  mocks.user.organization_modules = ['org.tax_practice', 'org.firm_ops'];
  mocks.user.capabilities = ['manage_organization'];
});
afterEach(cleanup);

describe('Invoice Center link', () => {
  it('creates a tax-originated invoice billed to the tax client', async () => {
    mocks.api.getInvoiceLink.mockResolvedValue({ tax_return_id: 71, linked: false });
    mocks.api.createInvoiceLink.mockResolvedValue({ ...linked, status: 'draft', amount_paid: '0.0', balance_due: '250.0' });
    const changed = renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: /Make the draft invoice/ }));
    await waitFor(() => expect(mocks.api.createInvoiceLink).toHaveBeenCalledWith(71, expect.objectContaining({ invoice_recipient_id: undefined })));
    expect(await screen.findByText(/Draft invoice INV-0042 is made. Nothing has been sent yet/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open the bill to send it' }).getAttribute('href')).toBe('/tools/invoices?invoice=401&finance_book_id=9&organization_id=1');
    expect(changed).toHaveBeenCalled();
  });

  it('explains the §7216 consent needed to bill an existing customer', async () => {
    mocks.api.getInvoiceLink.mockResolvedValue({ tax_return_id: 71, linked: false });
    mocks.books.mockResolvedValue({ finance_books: [{ id: 9, name: 'Firm book', active: true }], effective_finance_book_id: 9 });
    mocks.recipients.mockResolvedValue({ invoice_recipients: [{ id: 601, name: 'Example Holdings' }] });
    mocks.api.createInvoiceLink.mockRejectedValue(new ApiError('Refused', 403, undefined, { code: 'tax_consent_required' }));
    renderPanel();
    await userEvent.click(await screen.findByRole('radio', { name: 'An existing customer' }));
    await screen.findByRole('option', { name: 'Example Holdings' });
    // With one open book, customers come from that book, named explicitly.
    expect(mocks.recipients).toHaveBeenCalledWith({ active: true }, { financeBookId: 9, signal: expect.any(AbortSignal) });
    await userEvent.selectOptions(screen.getByLabelText('Invoice Center customer'), '601');
    await userEvent.click(screen.getByRole('button', { name: /Make the draft invoice/ }));
    expect(await screen.findByText(/needs their signed Use consent for other firm services covering this return/)).toBeTruthy();
    expect(mocks.api.createInvoiceLink).toHaveBeenCalledWith(71, expect.objectContaining({ invoice_recipient_id: 601 }));
  });

  it('says a voided invoice was voided, and offers only to unlink it', async () => {
    mocks.api.getInvoiceLink.mockResolvedValue({ ...linked, status: 'voided', amount_paid: '0.0', balance_due: '0.0' });
    renderPanel();
    expect(await screen.findByText(/This invoice was voided. Unlink it or make a new one./)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Update paid amount/ })).toBeNull();
    expect(screen.queryByText(/Record payments on the invoice/)).toBeNull();
    expect(screen.getByRole('button', { name: /Unlink invoice/ })).toBeTruthy();
  });

  it('syncs payments in one click and unlinks cleanly', async () => {
    mocks.api.getInvoiceLink.mockResolvedValue(linked);
    mocks.api.syncInvoicePayment.mockResolvedValue({ return: { id: 71, amount_paid_cents: 10000, paid_at: null }, invoice_link: linked });
    mocks.api.unlinkInvoice.mockResolvedValue({ tax_return_id: 71, linked: false });
    const changed = renderPanel();
    expect(await screen.findByText('INV-0042')).toBeTruthy();
    expect(screen.getByText('$150.00')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: /Update paid amount/ }));
    expect(await screen.findByText('This return now shows $100.00 paid, the same as the invoice.')).toBeTruthy();
    expect(changed).toHaveBeenCalledTimes(1);
    // After unlinking, the panel checks again with no book chosen and finds a single, unlinked book.
    mocks.api.getInvoiceLink.mockResolvedValue({ tax_return_id: 71, linked: false });
    await userEvent.click(screen.getByRole('button', { name: /Unlink invoice/ }));
    const dialog = screen.getByRole('dialog', { name: 'Unlink the invoice?' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Unlink invoice' }));
    expect(await screen.findByText(/The invoice is unlinked/)).toBeTruthy();
    expect(await screen.findByRole('button', { name: /Make the draft invoice/ })).toBeTruthy();
  });

  it('keeps the invoice linked while a credit counts on it, and says what to do', async () => {
    const refusal = 'This invoice has a credit of $90.00, and unlinking it would make the client owe that again. To unlink it, open the bill and void the credit under Payments and credits first.';
    mocks.api.getInvoiceLink.mockResolvedValue(linked);
    mocks.api.unlinkInvoice.mockRejectedValue(new ApiError(refusal, 422, undefined, { code: 'invoice_credit_counts', error: refusal }));
    const changed = renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: /Unlink invoice/ }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Unlink invoice' }));
    expect(await within(dialog).findByText(refusal)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open the bill', hidden: true })).toBeTruthy();
    expect(changed).not.toHaveBeenCalled();
  });

  it('offers no invoice while the fee is waived, and says how to bill after all', async () => {
    mocks.api.getInvoiceLink.mockResolvedValue({ tax_return_id: 71, linked: false });
    renderPanel(vi.fn(), { payment_status: 'waived' });
    expect(await screen.findByText(/The fee is waived, so there’s nothing to invoice\./)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Make the draft invoice/ })).toBeNull();
  });

  it('says when the return’s paid amount is behind the invoice', async () => {
    mocks.api.getInvoiceLink.mockResolvedValue({ ...linked, sent: true });
    render(
      <MemoryRouter>
        <TaxPracticeContextProvider value={context}>
          <TaxInvoiceLinkPanel taxReturn={{ ...taxReturn, amount_paid_cents: 0 }} onReturnChanged={vi.fn()} />
        </TaxPracticeContextProvider>
      </MemoryRouter>,
    );
    expect(await screen.findByText(/The invoice shows \$100.00 paid, but this return’s own record says \$0.00/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open the bill' })).toBeTruthy();
  });

  it('explains missing firm billing access without asking the server', async () => {
    mocks.user.capabilities = [];
    renderPanel();
    expect(screen.getByText(/needs firm billing access as well as Tax access/)).toBeTruthy();
    expect(mocks.api.getInvoiceLink).not.toHaveBeenCalled();
  });

  it('asks which financial book bills tax clients when there’s more than one', async () => {
    mocks.api.getInvoiceLink.mockRejectedValueOnce(new ApiError('Refused', 403, undefined, { code: 'firm_billing_required' }));
    mocks.books.mockResolvedValue({ finance_books: [{ id: 9, name: 'Firm book', active: true }, { id: 10, name: 'Second book', active: true }], effective_finance_book_id: 9 });
    mocks.api.getInvoiceLink.mockResolvedValue({ tax_return_id: 71, linked: false });
    renderPanel();
    await userEvent.selectOptions(await screen.findByLabelText('Financial book for tax invoices'), '10');
    await waitFor(() => expect(mocks.api.getInvoiceLink).toHaveBeenLastCalledWith(71, 10, expect.any(AbortSignal)));
    expect(sessionStorage.getItem('tax-practice:3:1:invoice-finance-book')).toBe('10');
    expect(await screen.findByRole('button', { name: /Make the draft invoice/ })).toBeTruthy();
  });

  it('shows nothing for an organization without Firm Operations', () => {
    mocks.user.organization_modules = ['org.tax_practice'];
    renderPanel();
    expect(screen.queryByRole('heading', { name: 'Invoice' })).toBeNull();
    expect(mocks.api.getInvoiceLink).not.toHaveBeenCalled();
  });

  it('loads customers from the chosen book and reloads them when the book changes', async () => {
    sessionStorage.setItem('tax-practice:3:1:invoice-finance-book', '10');
    mocks.api.getInvoiceLink.mockImplementation(async (_id: number, bookId?: number) => {
      if (!bookId) throw new ApiError('Refused', 403, undefined, { code: 'firm_billing_required' });
      return { tax_return_id: 71, linked: false };
    });
    mocks.books.mockResolvedValue({ finance_books: [{ id: 9, name: 'Firm book', active: true }, { id: 10, name: 'Second book', active: true }], effective_finance_book_id: 9 });
    mocks.recipients.mockImplementation(async (_params: unknown, options: { financeBookId?: number }) => ({
      invoice_recipients: options.financeBookId === 10 ? [{ id: 610, name: 'Second Book Customer' }] : [{ id: 690, name: 'Firm Book Customer' }],
    }));
    renderPanel();
    await userEvent.click(await screen.findByRole('radio', { name: 'An existing customer' }));
    expect(await screen.findByRole('option', { name: 'Second Book Customer' })).toBeTruthy();
    expect(mocks.recipients).toHaveBeenCalledWith({ active: true }, { financeBookId: 10, signal: expect.any(AbortSignal) });

    await userEvent.click(screen.getByRole('button', { name: 'Choose another financial book' }));
    await userEvent.selectOptions(await screen.findByLabelText('Financial book for tax invoices'), '9');
    await userEvent.click(await screen.findByRole('radio', { name: 'An existing customer' }));
    expect(await screen.findByRole('option', { name: 'Firm Book Customer' })).toBeTruthy();
    expect(screen.queryByRole('option', { name: 'Second Book Customer' })).toBeNull();
    expect(mocks.recipients).toHaveBeenLastCalledWith({ active: true }, { financeBookId: 9, signal: expect.any(AbortSignal) });
  });

  it('forgets a remembered book the server refuses and asks for another', async () => {
    sessionStorage.setItem('tax-practice:3:1:invoice-finance-book', '10');
    mocks.api.getInvoiceLink.mockImplementation(async (_id: number, bookId?: number) => {
      if (bookId !== 9) throw new ApiError('Refused', 403, undefined, { code: 'firm_billing_required' });
      return { tax_return_id: 71, linked: false };
    });
    mocks.books.mockResolvedValue({ finance_books: [{ id: 9, name: 'Firm book', active: true }, { id: 10, name: 'Second book', active: true }], effective_finance_book_id: 9 });
    renderPanel();
    expect(await screen.findByText(/The financial book chosen before can’t bill tax returns for you any more/)).toBeTruthy();
    expect(sessionStorage.getItem('tax-practice:3:1:invoice-finance-book')).toBeNull();
    await userEvent.selectOptions(screen.getByLabelText('Financial book for tax invoices'), '9');
    expect(await screen.findByRole('button', { name: /Make the draft invoice/ })).toBeTruthy();
    expect(sessionStorage.getItem('tax-practice:3:1:invoice-finance-book')).toBe('9');
  });

  it('asks for another book when a create is refused for the remembered book', async () => {
    sessionStorage.setItem('tax-practice:3:1:invoice-finance-book', '10');
    mocks.api.getInvoiceLink.mockImplementation(async (_id: number, bookId?: number) => {
      if (!bookId) throw new ApiError('Refused', 403, undefined, { code: 'firm_billing_required' });
      return { tax_return_id: 71, linked: false };
    });
    mocks.api.createInvoiceLink.mockRejectedValue(new ApiError('Refused', 403, undefined, { code: 'firm_billing_required' }));
    mocks.books.mockResolvedValue({ finance_books: [{ id: 9, name: 'Firm book', active: true }, { id: 10, name: 'Second book', active: true }], effective_finance_book_id: 9 });
    renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: /Make the draft invoice/ }));
    expect(await screen.findByLabelText('Financial book for tax invoices')).toBeTruthy();
    expect(screen.getByText(/can’t bill tax returns for you any more/)).toBeTruthy();
    expect(sessionStorage.getItem('tax-practice:3:1:invoice-finance-book')).toBeNull();
  });

  const twoBooks = { finance_books: [{ id: 9, name: 'Firm book', active: true }, { id: 10, name: 'Second book', active: true }], effective_finance_book_id: 9 };

  it('offers the book choice after unlinking in a fresh session with several books', async () => {
    let unlinked = false;
    mocks.api.getInvoiceLink.mockImplementation(async (_id: number, bookId?: number) => {
      if (!unlinked) return linked;
      if (!bookId) throw new ApiError('Refused', 403, undefined, { code: 'firm_billing_required' });
      return { tax_return_id: 71, linked: false };
    });
    mocks.api.unlinkInvoice.mockImplementation(async () => { unlinked = true; return { tax_return_id: 71, linked: false }; });
    mocks.books.mockResolvedValue(twoBooks);
    renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: /Unlink invoice/ }));
    const dialog = screen.getByRole('dialog', { name: 'Unlink the invoice?' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Unlink invoice' }));
    expect(mocks.api.unlinkInvoice).toHaveBeenCalledWith(71, undefined);
    await userEvent.selectOptions(await screen.findByLabelText('Financial book for tax invoices'), '10');
    expect(await screen.findByRole('button', { name: /Make the draft invoice/ })).toBeTruthy();
    expect(mocks.api.getInvoiceLink).toHaveBeenLastCalledWith(71, 10, expect.any(AbortSignal));
  });

  it('asks for a book when a create without one is refused for billing access', async () => {
    let refusedOnce = false;
    mocks.api.getInvoiceLink.mockImplementation(async (_id: number, bookId?: number) => {
      if (refusedOnce && !bookId) throw new ApiError('Refused', 403, undefined, { code: 'firm_billing_required' });
      return { tax_return_id: 71, linked: false };
    });
    mocks.api.createInvoiceLink.mockImplementation(async () => {
      refusedOnce = true;
      throw new ApiError('Refused', 403, undefined, { code: 'firm_billing_required' });
    });
    mocks.books.mockResolvedValue(twoBooks);
    renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: /Make the draft invoice/ }));
    expect(mocks.api.createInvoiceLink).toHaveBeenCalledWith(71, expect.objectContaining({ finance_book_id: undefined }));
    expect(await screen.findByLabelText('Financial book for tax invoices')).toBeTruthy();
  });

  it('shows the real refusal when no book can bill and a create has no book', async () => {
    mocks.api.getInvoiceLink.mockResolvedValueOnce({ tax_return_id: 71, linked: false });
    mocks.api.getInvoiceLink.mockRejectedValue(new ApiError('Refused', 403, undefined, { code: 'firm_billing_required' }));
    mocks.api.createInvoiceLink.mockRejectedValue(new ApiError('Refused', 403, undefined, { code: 'firm_billing_required' }));
    mocks.books.mockResolvedValue({ finance_books: [], effective_finance_book_id: null });
    renderPanel();
    await userEvent.click(await screen.findByRole('button', { name: /Make the draft invoice/ }));
    expect((await screen.findAllByText(/needs firm billing access as well as Tax access/)).length).toBeGreaterThan(0);
    expect(screen.queryByLabelText('Financial book for tax invoices')).toBeNull();
  });
});
