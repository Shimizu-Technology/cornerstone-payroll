import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Link2Off, ReceiptText, RefreshCw } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button, ButtonLink } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { useAuth } from '@/contexts/AuthContext';
import {
  errorCode, formatCents, guamToday, INVOICE_VOIDED, invoiceBookKey, readTaxSession, taxInvoicePath, taxReturnPath, validationMessage, writeTaxSession,
} from '@/lib/tax-practice';
import { formatCurrency } from '@/lib/utils';
import { ApiError, financeBooksApi, invoiceRecipientsApi, type FinanceBook, type InvoiceRecipient } from '@/services/api';
import { taxPracticeApi, type TaxInvoiceLink, type TaxReturnDetail } from '@/services/tax-practice';
import { ConfirmDialog, Segmented } from './TaxFormParts';
import { useSingleFlight } from './useSingleFlight';
import { useTaxPractice } from './TaxPracticeContext';

const FIRM_OPS_MODULE = 'org.firm_ops';
const BILLING_CAPABILITY = 'manage_organization';

type PanelState =
  | { kind: 'ready'; link: TaxInvoiceLink }
  | { kind: 'choose_book'; books: FinanceBook[] }
  | { kind: 'refused'; message: string };

const NO_BILLING_ACCESS = 'Billing tax returns through Invoice Center needs firm billing access as well as Tax access. An organization admin who can open the financial book can create the invoice.';

const INVOICE_STATUS: Record<string, string> = {
  draft: 'Draft, not sent', open: 'Issued', sent: 'Sent', partially_paid: 'Partly paid', paid: 'Paid', overdue: 'Overdue',
  void: 'Cancelled', voided: 'Cancelled', uncollectible: 'Written off',
};

/** A refused invoice action, in plain English. */
function invoiceProblem(error: unknown): string {
  switch (errorCode(error)) {
    case 'tax_consent_required':
      return 'Billing an existing Invoice Center customer shares this taxpayer’s information outside Tax Practice, so it needs their signed Use consent for other firm services covering this return. Record it under Signed permissions, or bill the tax client instead. Nothing was created.';
    case 'invoice_fee_missing':
      return 'Add the return’s fee before invoicing it. Nothing was created.';
    case 'invoice_payments_on_return':
      return 'Payments are already recorded on this return, and an invoice would count them again. Record the rest of the payments here, or remove those payments first and record them on the invoice. Nothing was created.';
    case 'invoice_credit_counts':
    case 'invoice_fee_waived':
      return validationMessage(error, 'The invoice couldn’t be changed. Nothing was changed.');
    case 'invoice_already_linked':
      return 'This return already has an invoice. Unlink it first if you need a new one.';
    case 'invoice_recipient_invalid':
      return 'That customer isn’t active in this financial book. Choose another, or bill the tax client. Nothing was created.';
    case 'invoice_billing_profile_invalid':
      return 'The financial book’s billing profile isn’t active. Check it in Invoice Center, then try again.';
    case 'firm_billing_required':
      return NO_BILLING_ACCESS;
    case 'firm_ops_required':
      return 'Invoice Center isn’t part of your organization’s plan.';
    default:
      return `${validationMessage(error, 'The invoice couldn’t be changed.')} Nothing was changed.`;
  }
}

function dollars(value?: string): string {
  return value === undefined ? '—' : formatCurrency(value);
}

interface Props {
  taxReturn: TaxReturnDetail;
  /** After a payment sync or a new invoice, so the return's fees and history reload. */
  onReturnChanged: () => void;
}

/**
 * The return's optional Invoice Center invoice (#976). Shown only for an
 * organization with Firm Operations; creating, syncing or unlinking also
 * needs firm billing access, which the server checks on every request.
 * Invoices made here are tagged as tax-originated and stay out of Payroll
 * reports, AI features and outside finance tools.
 */
export function TaxInvoiceLinkPanel({ taxReturn, onReturnChanged }: Props): ReactElement | null {
  const { user } = useAuth();
  const context = useTaxPractice();
  const bookKey = invoiceBookKey(context);
  const hasFirmOps = user?.organization_modules?.includes(FIRM_OPS_MODULE) === true;
  const mayBill = user?.capabilities?.includes(BILLING_CAPABILITY) === true;
  const [bookId, setBookId] = useState<number | undefined>(() => Number(readTaxSession(bookKey)) || undefined);
  // The organization's only open book, found when customers are needed without a chosen book.
  const [soleBookId, setSoleBookId] = useState<number>();
  const [bookRejected, setBookRejected] = useState(false);
  const [state, setState] = useState<PanelState>();
  const [attempt, setAttempt] = useState(0);
  const [billTo, setBillTo] = useState<'client' | 'customer'>('client');
  const [customers, setCustomers] = useState<InvoiceRecipient[]>();
  const [customerId, setCustomerId] = useState('');
  const [invoiceDate, setInvoiceDate] = useState(guamToday());
  const [dueDate, setDueDate] = useState('');
  const [problem, setProblem] = useState<string>();
  const [notice, setNotice] = useState<string>();
  const [unlinking, setUnlinking] = useState(false);
  const [busy, run] = useSingleFlight();
  const returnId = taxReturn.id;

  useEffect(() => {
    if (!hasFirmOps || !mayBill) return;
    const controller = new AbortController();
    taxPracticeApi.getInvoiceLink(returnId, bookId, controller.signal)
      .then((link) => { if (!controller.signal.aborted) setState({ kind: 'ready', link }); })
      .catch(async (error: unknown) => {
        if (controller.signal.aborted) return;
        if (errorCode(error) === 'firm_billing_required' && bookId) {
          // The remembered book no longer works (closed, or out of reach): forget it and ask again.
          writeTaxSession(bookKey, null);
          setBookRejected(true);
          setState(undefined);
          setBookId(undefined);
          return;
        }
        if (errorCode(error) === 'firm_billing_required') {
          // With more than one financial book the server needs to know which one bills tax clients.
          const books = await financeBooksApi.list().then((response) => response.finance_books.filter((book) => book.active !== false)).catch(() => []);
          if (controller.signal.aborted) return;
          setState(books.length > 1 ? { kind: 'choose_book', books } : { kind: 'refused', message: NO_BILLING_ACCESS });
          return;
        }
        setState({
          kind: 'refused',
          message: error instanceof ApiError && error.status === 404 && !errorCode(error)
            ? 'Invoices aren’t available yet. Track this return’s fee and payments here.'
            : error instanceof ApiError && error.status >= 500
              ? 'Invoice Center couldn’t be reached. Try again in a few minutes.'
              : invoiceProblem(error),
        });
      });
    return () => controller.abort();
  }, [hasFirmOps, mayBill, returnId, bookId, bookKey, attempt]);

  const linkedBookId = state?.kind === 'ready' ? state.link.finance_book_id : undefined;
  const linkedDraft = state?.kind === 'ready' && state.link.status === 'draft';
  const linkedVoided = state?.kind === 'ready' && ['void', 'voided'].includes(state.link.status ?? '');
  const behind = state?.kind === 'ready' && state.link.linked && !linkedVoided && state.link.amount_paid !== undefined
    && Math.round(Number(state.link.amount_paid) * 100) !== (taxReturn.amount_paid_cents ?? 0);
  const customerBookId = bookId ?? linkedBookId ?? soleBookId;

  // Customers come from the book the invoice will bill from, never whichever book Payroll last had open.
  useEffect(() => {
    if (billTo !== 'customer') return;
    const controller = new AbortController();
    setCustomers(undefined);
    setCustomerId('');
    if (!customerBookId) {
      financeBooksApi.list()
        .then((response) => {
          if (controller.signal.aborted) return;
          const books = response.finance_books.filter((book) => book.active !== false);
          if (books.length === 1) setSoleBookId(books[0].id);
          else if (books.length > 1) setState({ kind: 'choose_book', books });
          else setCustomers([]);
        })
        .catch(() => { if (!controller.signal.aborted) setCustomers([]); });
      return () => controller.abort();
    }
    invoiceRecipientsApi.list({ active: true }, { financeBookId: customerBookId, signal: controller.signal })
      .then((response) => { if (!controller.signal.aborted) setCustomers(response.invoice_recipients); })
      .catch(() => { if (!controller.signal.aborted) setCustomers([]); });
    return () => controller.abort();
  }, [billTo, customerBookId]);

  if (!hasFirmOps) return null;

  const heading = (
    <div>
      <h3 id="tax-invoice-title" tabIndex={-1} className="rounded text-base font-bold text-neutral-950 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">Invoice</h3>
      <p className="mt-1 text-sm text-neutral-600">
        {taxReturn.linked_invoice_id ? 'This invoice stays with the other Tax bills.'
          : 'Use Invoices when a customer pays for several things on one invoice.'}
      </p>
    </div>
  );

  if (!mayBill) {
    return (
      <section aria-labelledby="tax-invoice-title" className="@container space-y-3">
        {heading}
        <Alert tone="info">{NO_BILLING_ACCESS}</Alert>
      </section>
    );
  }

  function chooseBook(value: string): void {
    const id = Number(value) || undefined;
    writeTaxSession(bookKey, id ? String(id) : null);
    setBookRejected(false);
    setState(undefined);
    setBookId(id);
    // Choosing the same book again still checks it again.
    setAttempt((current) => current + 1);
  }

  /** Clears the remembered book and checks again, which offers the book choice when there's more than one. */
  function forgetBook(rejected: boolean): void {
    writeTaxSession(bookKey, null);
    setBookRejected(rejected);
    setState(undefined);
    setBookId(undefined);
    setAttempt((current) => current + 1);
  }

  /** A mutation refused because the chosen book can't bill: ask for another book instead of leaving staff stuck. */
  function refused(error: unknown): boolean {
    if (errorCode(error) !== 'firm_billing_required') return false;
    if (bookId) {
      forgetBook(true);
    } else {
      // No book was named (the server picked one from the linked invoice): check again, which lists the
      // books to choose from, or shows the real refusal when none of them can bill.
      setState(undefined);
      setAttempt((value) => value + 1);
    }
    return true;
  }

  function create(event: FormEvent): void {
    event.preventDefault();
    if (billTo === 'customer' && !customerId) {
      setProblem('Choose the Invoice Center customer to bill.');
      return;
    }
    void run(async () => {
      setProblem(undefined);
      setNotice(undefined);
      try {
        const link = await taxPracticeApi.createInvoiceLink(returnId, {
          finance_book_id: bookId, invoice_recipient_id: billTo === 'customer' ? Number(customerId) : undefined,
          invoice_date: invoiceDate || undefined, due_date: dueDate || undefined,
        });
        setState({ kind: 'ready', link });
        const numbered = link.invoice_number && link.invoice_number !== 'Draft';
        setNotice(`${numbered ? `Draft invoice ${link.invoice_number}` : 'The draft invoice'} is made. Nothing has been sent yet: open it to send it.`);
        onReturnChanged();
      } catch (error) {
        if (refused(error)) return;
        setProblem(invoiceProblem(error));
        if (errorCode(error) === 'invoice_already_linked') setAttempt((value) => value + 1);
      }
    });
  }

  function sync(): void {
    void run(async () => {
      setProblem(undefined);
      setNotice(undefined);
      try {
        const result = await taxPracticeApi.syncInvoicePayment(returnId, bookId);
        setState({ kind: 'ready', link: result.invoice_link });
        setNotice(`This return now shows ${formatCents(result.return.amount_paid_cents)} paid, the same as the invoice.`);
        onReturnChanged();
      } catch (error) {
        if (refused(error)) return;
        if (errorCode(error) === 'invoice_link_missing') {
          setProblem('This return has no linked invoice any more.');
          setAttempt((value) => value + 1);
        } else {
          setProblem(invoiceProblem(error));
        }
      }
    });
  }

  function unlink(): void {
    void run(async () => {
      setProblem(undefined);
      try {
        const link = await taxPracticeApi.unlinkInvoice(returnId, bookId);
        if (bookId) {
          setState({ kind: 'ready', link });
        } else {
          // Without a chosen book the server found the invoice's book itself; creating the next invoice
          // needs a book, so check again and offer the book choice when there's more than one.
          setState(undefined);
          setAttempt((value) => value + 1);
        }
        setUnlinking(false);
        setNotice('The invoice is unlinked. It stays in Invoices with the other tax bills.');
        onReturnChanged();
      } catch (error) {
        if (refused(error)) {
          setUnlinking(false);
          return;
        }
        setProblem(invoiceProblem(error));
      }
    });
  }

  return (
    <section aria-labelledby="tax-invoice-title" className="@container space-y-3">
      {heading}
      {!state ? (
        <WorkspaceLoader label="Checking Invoice Center" minHeightClassName="min-h-20" />
      ) : state.kind === 'refused' ? (
        <Alert tone="info" className="flex flex-col items-start gap-3">
          <span>{state.message}</span>
          <Button type="button" variant="outline" onClick={() => { setState(undefined); setAttempt((value) => value + 1); }}>Check again</Button>
        </Alert>
      ) : state.kind === 'choose_book' ? (
        <div className="max-w-96 space-y-2">
          <Select label="Financial book for tax invoices" value="" onChange={(event) => chooseBook(event.target.value)}>
            <option value="">Choose a financial book</option>
            {state.books.map((book) => <option key={book.id} value={book.id}>{book.name}</option>)}
          </Select>
          <p className="text-sm text-neutral-600">
            {bookRejected
              ? 'The financial book chosen before can’t bill tax returns for you any more. Choose another one.'
              : 'Your organization has more than one financial book. Choose the one that bills tax clients.'}
          </p>
        </div>
      ) : state.link.linked ? (
        <div className="space-y-3">
          <dl className="grid grid-cols-2 gap-3 rounded-xl bg-neutral-50 p-3 text-sm @min-[30rem]:grid-cols-4">
            <div>
              <dt className="text-xs font-semibold text-neutral-600">Invoice</dt>
              <dd className="flex flex-wrap items-center gap-1.5 font-semibold text-neutral-950">
                {state.link.invoice_number === 'Draft' ? null : state.link.invoice_number ?? 'Linked'}
                <Badge variant={state.link.paid ? 'success' : 'outline'}>{INVOICE_STATUS[state.link.status ?? ''] ?? 'Open'}</Badge>
              </dd>
            </div>
            <div><dt className="text-xs font-semibold text-neutral-600">Total</dt><dd className="font-semibold tabular-nums text-neutral-950">{dollars(state.link.total)}</dd></div>
            <div><dt className="text-xs font-semibold text-neutral-600">Paid</dt><dd className="font-semibold tabular-nums text-neutral-950">{dollars(state.link.amount_paid)}</dd></div>
            <div><dt className="text-xs font-semibold text-neutral-600">Balance due</dt><dd className="font-semibold tabular-nums text-neutral-950">{dollars(state.link.balance_due)}</dd></div>
          </dl>
          {linkedVoided ? <Alert tone="warning">{INVOICE_VOIDED} Once it’s unlinked, you can make a new one here.</Alert> : <p className="text-sm text-neutral-600">
            {state.link.recipient_tax_practice_origin === false ? 'Billed to an existing Invoice Center customer under the taxpayer’s consent. ' : 'Billed to the tax client. '}
            {linkedDraft
              ? 'It hasn’t been sent. Open it to check it and send it.'
              : 'Record payments on the invoice. They’re copied to this return.'}
          </p>}
          {behind && (
            <Alert tone="warning">The invoice shows {dollars(state.link.amount_paid)} paid, but this return’s own record says {formatCents(taxReturn.amount_paid_cents)}. Update the paid amount to match.</Alert>
          )}
          <div className="flex flex-wrap gap-2">
            {state.link.invoice_id && state.link.finance_book_id && (
              <ButtonLink
                to={taxInvoicePath(state.link.invoice_id, state.link.finance_book_id, context.organization_id)}
                state={{ taxInvoice: { invoiceId: state.link.invoice_id, returnId } }}
                variant={behind ? 'outline' : 'default'}
              >
                {linkedDraft ? 'Open the bill to send it' : 'Open the bill'}
              </ButtonLink>
            )}
            {!linkedVoided && <Button type="button" variant={behind ? 'default' : 'outline'} loading={busy} onClick={sync}><RefreshCw aria-hidden="true" className="mr-2 h-4 w-4" />Update paid amount</Button>}
            <Button type="button" variant={linkedVoided ? 'outline' : 'ghost'} disabled={busy} onClick={() => { setProblem(undefined); setUnlinking(true); }}>
              <Link2Off aria-hidden="true" className="mr-2 h-4 w-4" />Unlink invoice
            </Button>
          </div>
        </div>
      ) : taxReturn.bill_delivery?.billed_directly ? (
        <p className="text-sm text-neutral-700">This return already has its own bill. Keep billing it here so the client gets one bill.</p>
      ) : taxReturn.bill_delivery?.blocked_by_invoice ? (
        <p className="text-sm text-neutral-700">{taxReturn.bill_delivery.invoice_message ?? 'An invoice from this return is still in Invoices. Open it there before preparing a new bill.'}</p>
      ) : taxReturn.payment_status === 'waived' ? (
        <p className="text-sm text-neutral-700">The fee is waived, so there’s nothing to invoice. To bill the client after all, turn off “Waive the fee” in the fee and save.</p>
      ) : taxReturn.final_fee_cents && taxReturn.final_fee_cents > 0 ? (
        <form noValidate onSubmit={create} className="space-y-3">
          <Segmented<'client' | 'customer'>
            label="Bill to"
            value={billTo}
            options={[{ value: 'client', label: 'This tax client' }, { value: 'customer', label: 'An existing customer' }]}
            onChange={(value) => { setBillTo(value); setProblem(undefined); }}
          />
          {billTo === 'customer' && (
            <div className="max-w-96 space-y-1">
              <Select label="Invoice Center customer" value={customerId} disabled={!customers} onChange={(event) => setCustomerId(event.target.value)}>
                <option value="">{customers ? 'Choose a customer' : 'Loading customers'}</option>
                {customers?.map((customer) => <option key={customer.id} value={customer.id}>{customer.name}</option>)}
              </Select>
              <p className="text-sm text-neutral-600">
                Needs the taxpayer’s signed Use consent for other firm services covering this return (
                <Link to={taxReturnPath(returnId, 'consents')} className="font-semibold text-primary-800 underline underline-offset-4">Signed permissions</Link>).
              </p>
            </div>
          )}
          <div className="grid gap-3 @min-[26rem]:grid-cols-2">
            <Input label="Invoice date" type="date" value={invoiceDate} onChange={(event) => setInvoiceDate(event.target.value)} />
            <Input label="Due date (optional)" type="date" value={dueDate} onChange={(event) => setDueDate(event.target.value)} />
          </div>
          <p className="text-sm text-neutral-600">Nothing is sent yet. The draft lists the base fee and each fee line, less any discount: {formatCents(taxReturn.final_fee_cents)} in all.</p>
          <div className="flex flex-wrap gap-2">
            <Button type="submit" loading={busy}><ReceiptText aria-hidden="true" className="mr-2 h-4 w-4" />Make the draft invoice</Button>
            {bookId && (
              <Button type="button" variant="ghost" disabled={busy} onClick={() => forgetBook(false)}>Choose another financial book</Button>
            )}
          </div>
        </form>
      ) : (
        <p className="text-sm text-neutral-700">Add the return’s fee, then you can invoice it here.</p>
      )}
      <div aria-live="polite" className="space-y-2">
        {problem && !unlinking && <Alert tone="error">{problem}</Alert>}
        {notice && <Alert tone="success">{notice}</Alert>}
      </div>

      <ConfirmDialog
        open={unlinking}
        title="Unlink the invoice?"
        description="The return stops showing this invoice. The invoice stays in Invoices with the other tax bills, and what was already paid stays on the return as “Paid before”."
        confirmLabel="Unlink invoice"
        busy={busy}
        error={unlinking ? problem : undefined}
        onCancel={() => setUnlinking(false)}
        onConfirm={unlink}
      />
    </section>
  );
}
