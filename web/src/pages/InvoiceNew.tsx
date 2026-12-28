import { useCallback, useEffect, useId, useMemo, useRef, useState } from 'react';
import { useLocation, useNavigate } from 'react-router';
import { CheckCircle2, Loader2, Mail, Plus, Send, X } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Button, ButtonLink } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { controlClassName } from '@/components/ui/field-styles';
import { Input } from '@/components/ui/input';
import { NumericInput } from '@/components/ui/numeric-input';
import { Textarea } from '@/components/ui/textarea';
import { financeWriteBlockedMessage } from '@/components/finance/FinanceWriteNotice';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useFinanceBook } from '@/contexts/FinanceBookContext';
import { isTestWorkspaceCompany } from '@/lib/company-write-access';
import { formatDate } from '@/lib/display-date';
import { invoiceNewStorageKey } from '@/lib/invoice-new-storage';
import { customerDefaults, invoiceBusinessDate, invoiceDraftDueDate } from '@/lib/invoice-defaults';
import { invoiceLineAmount, invoicePercentDiscount, invoiceSubtotal, roundInvoiceCurrency } from '@/lib/invoice-money';
import {
  ApiError,
  invoiceBillingProfilesApi,
  invoiceRecipientsApi,
  invoicesApi,
  type Invoice,
  type InvoiceBillingProfile,
  type InvoiceDiscountType,
  type InvoiceFirmDetails,
  type InvoicePayload,
  type InvoicePayrollClient,
  type InvoiceRecipient,
  type InvoiceSaveAndSendRequest,
  type InvoiceSaveAndSendResult,
} from '@/services/api';

// Sending an invoice, start to finish, on one page (usability piece 6b).
// Who it's from and who it's for can be set up here; "Save and send" asks
// once, then saves, numbers, makes the PDF and emails it through the normal
// send schedule. The page keeps one key per invoice (in sessionStorage, so a
// reload or Back finds it again); the server answers the same key with the
// same invoice, so nothing is made or sent twice.
//
// What happened to the invoice and its email is the server's to say
// (email_state: the sentence, and what to do next). The browser keeps only the
// key, the typing of an invoice not yet numbered, and what was last confirmed;
// coming back asks the server again and never shows an earlier answer.

interface Line {
  localId: string;
  description: string;
  quantity: number;
  rate: number;
  customerDefaultRate?: boolean;
  line_kind?: 'service_fee' | 'reimbursement';
  item_name?: string;
  description_template?: string | null;
}

interface FormState {
  profileId: string;
  recipientId: string;
  companyId: string;
  invoice_date: string;
  due_date: string;
  due_date_manual?: boolean;
  invoice_number: string;
  payment_terms: string;
  customerDefaultTerms?: boolean;
  notes: string;
  customer_reference: string;
  service_period_start: string;
  service_period_end: string;
  servicePeriodEdited?: boolean;
  discount_type: InvoiceDiscountType;
  discount_value: string;
  line_items: Line[];
}

/** What the person saw and said yes to in "Send this invoice?". */
interface Confirmation {
  email: string;
  recipientId: number;
  total: string;
  amountDue: string;
  /** The form and email as confirmed; any change after that asks again. */
  fingerprint: string | null;
}

interface StoredPage {
  key: string;
  form: FormState;
  confirmation: Confirmation | null;
  /** The server has answered with an invoice for this key. */
  saved: boolean;
}

/** The "Send this invoice?" question as shown. */
interface Ask {
  customer: string;
  email: string;
  recipientId: number;
  total: number;
  amountDue: number;
  dueDate: string | null;
  seenSendId: number | null;
  fingerprint: string | null;
  /** The server's warning that an earlier email may have gone; sending says yes to it. */
  note: string | null;
}

type CustomerDraft =
  | { mode: 'client'; companyId: number; saved: InvoiceRecipient | null }
  | { mode: 'new' }
  | { mode: 'edit'; recipientId: number };

const newLine = (): Line => ({ localId: crypto.randomUUID(), description: '', quantity: 1, rate: 0, customerDefaultRate: true, line_kind: 'service_fee' });
const emptyForm = (): FormState => ({
  profileId: '', recipientId: '', companyId: '', invoice_date: invoiceBusinessDate(), due_date: '', invoice_number: '',
  payment_terms: '', customerDefaultTerms: true, notes: '', customer_reference: '', service_period_start: '', service_period_end: '',
  discount_type: 'none', discount_value: '', line_items: [newLine()],
});
const freshPage = (): StoredPage => ({ key: crypto.randomUUID(), form: emptyForm(), confirmation: null, saved: false });
const money = (value: number) => new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' }).format(value || 0);
const EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

const sameEmails = (left: string, right: string) => {
  const list = (value: string) => value.split(/[;,]/).map((email) => email.trim().toLowerCase()).filter(Boolean).sort().join(',');
  return list(left) === list(right);
};
/** Addresses as the server reads them: separated by commas or semicolons. */
const emailList = (value: string) => [...new Set(value.split(/[;,]/).map((email) => email.trim()).filter(Boolean))];
const validEmails = (value: string) => {
  const list = emailList(value);
  return list.length > 0 && list.length <= 10 && list.every((email) => EMAIL_PATTERN.test(email));
};

/** A numbered (or deleted) invoice's form is the invoice as saved, never what was typed before. */
const formFromInvoice = (invoice: Invoice): FormState => ({
  profileId: String(invoice.invoice_billing_profile_id), recipientId: String(invoice.invoice_recipient_id),
  companyId: invoice.company_id ? String(invoice.company_id) : '', invoice_date: invoice.invoice_date, due_date: invoice.due_date || '',
  due_date_manual: Boolean(invoice.due_date_manual), invoice_number: invoice.invoice_number.startsWith('DRAFT-') ? '' : invoice.invoice_number,
  payment_terms: invoice.payment_terms || '', customerDefaultTerms: false, notes: invoice.notes || '', customer_reference: invoice.customer_reference || '',
  service_period_start: invoice.service_period_start || '', service_period_end: invoice.service_period_end || '', servicePeriodEdited: true,
  discount_type: invoice.discount_type, discount_value: invoice.discount_type === 'none' ? '' : String(invoice.discount_value),
  line_items: invoice.line_items?.length ? invoice.line_items.map((line) => ({
    localId: line.id ? `saved-${line.id}` : crypto.randomUUID(), description: line.description, quantity: Number(line.quantity), rate: Number(line.rate),
    customerDefaultRate: false, line_kind: line.line_kind, item_name: line.item_name, description_template: line.description_template ?? null,
  })) : [newLine()],
});

// A continuing-number sender bills by month (as on the Invoices page).
const serviceMonth = (date: string) => ({
  start: `${date.slice(0, 7)}-01`,
  end: new Date(Date.UTC(Number(date.slice(0, 4)), Number(date.slice(5, 7)), 0)).toISOString().slice(0, 10),
});
const monthLabel = (date: string) => {
  const parsed = new Date(`${date}T12:00:00Z`);
  return date && !Number.isNaN(parsed.getTime()) ? parsed.toLocaleDateString('en-US', { month: 'long', year: 'numeric', timeZone: 'Pacific/Guam' }) : '';
};
/** "{month}" in a saved service: the service period's month, or the invoice date's when there is none. */
const expandDescription = (template: string, form: Pick<FormState, 'service_period_start' | 'invoice_date'>) =>
  template.replaceAll('{month}', monthLabel(form.service_period_start) || monthLabel(form.invoice_date) || monthLabel(invoiceBusinessDate()));
/** A new service period; saved-service lines still showing the old month follow it. */
const withPeriod = (form: FormState, start: string, end: string): FormState => ({
  ...form, service_period_start: start, service_period_end: end,
  line_items: form.line_items.map((line) => line.description_template && line.description === expandDescription(line.description_template, form)
    ? { ...line, description: expandDescription(line.description_template, { service_period_start: start, invoice_date: form.invoice_date }) } : line),
});

function readStored(storageKey: string): StoredPage | null {
  try {
    const raw = window.sessionStorage.getItem(storageKey);
    if (!raw) return null;
    // An answer stored by an older version of this page ("result") is never shown: the server is asked again.
    const value = JSON.parse(raw) as Partial<StoredPage> & { result?: unknown };
    if (!value || typeof value.key !== 'string' || !value.form) return null;
    return { key: value.key, form: value.form, confirmation: value.confirmation ?? null, saved: Boolean(value.saved ?? value.result) };
  } catch {
    return null;
  }
}

/** When the server didn't answer: say only what is known, and that trying again is safe. */
function noAnswerMessage(mode: 'send' | 'draft', number: string | null): string {
  if (mode === 'draft') return 'The server didn’t answer, so this page can’t tell whether the draft was saved. Save it again: it updates this same draft.';
  if (number) {
    return `The server didn’t answer. Invoice ${number} is saved and numbered, but this page can’t tell whether its email went out. `
      + 'Reload the page to see, before you send again. Sending again never emails it twice.';
  }
  return 'The server didn’t answer, so this page can’t tell whether the invoice was saved, numbered or emailed. '
    + 'Sending it again is safe: it finds this same invoice and never makes a second one or emails it twice.';
}

function errorMessage(error: unknown, fallback: string): string {
  return error instanceof Error && error.message ? error.message : fallback;
}

function Field({ label, hint, children, htmlFor }: { label: string; hint?: React.ReactNode; children: React.ReactNode; htmlFor: string }) {
  const hintId = `${htmlFor}-hint`;
  return (
    <div className="min-w-0">
      <label htmlFor={htmlFor} className="block text-sm font-medium text-neutral-800">{label}</label>
      <div className="mt-1">{children}</div>
      {hint && <p id={hintId} className="mt-1.5 text-xs leading-5 text-neutral-600">{hint}</p>}
    </div>
  );
}

function Section({ title, step, children, description }: { title: string; step: number; children: React.ReactNode; description?: string }) {
  const headingId = useId();
  return (
    <section aria-labelledby={headingId} className="rounded-2xl border border-neutral-200 bg-white p-4 shadow-sm sm:p-5">
      <h2 id={headingId} className="flex items-center gap-2.5 text-base font-semibold text-neutral-950">
        <span aria-hidden="true" className="inline-flex h-7 w-7 shrink-0 items-center justify-center rounded-full bg-primary-50 text-sm font-semibold text-primary-800">{step}</span>
        {title}
      </h2>
      {description && <p className="mt-1 text-sm text-neutral-600">{description}</p>}
      <div className="mt-4">{children}</div>
    </section>
  );
}

export function InvoiceNew() {
  const navigate = useNavigate();
  const location = useLocation();
  const { user } = useAuth();
  const { activeBook } = useFinanceBook();
  const { activeCompany, activeOrganizationId, activeOrganizationName } = useCompany();
  const readOnly = isTestWorkspaceCompany(activeCompany);
  // One person's invoice: the signed-in user is in the key, and sign-out clears the prefix.
  const storageKey = invoiceNewStorageKey(user?.id, activeOrganizationId, activeBook.id);
  const freshRequested = Boolean((location.state as { fresh?: boolean } | null)?.fresh);
  const [initial] = useState(() => {
    const stored = readStored(storageKey);
    // "New invoice" starts over once the last one was saved; typing that was
    // never saved is kept.
    if (stored && (!freshRequested || !stored.saved)) return { page: stored, restored: true };
    return { page: freshPage(), restored: false };
  });
  const [page, setPage] = useState<StoredPage>(initial.page);
  const { form, confirmation } = page;
  // A page coming back (reload, Back) asks the server what happened to its key.
  const checkKey = useRef<string | null>(initial.restored ? initial.page.key : null);
  // The server's last answer, in memory only: a reload asks again.
  const [result, setResult] = useState<InvoiceSaveAndSendResult | null>(null);
  const [correctedEmail, setCorrectedEmail] = useState<string | null>(null);
  const [profiles, setProfiles] = useState<InvoiceBillingProfile[]>([]);
  const [recipients, setRecipients] = useState<InvoiceRecipient[]>([]);
  const [payrollClients, setPayrollClients] = useState<InvoicePayrollClient[]>([]);
  const [firm, setFirm] = useState<InvoiceFirmDetails | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [busy, setBusy] = useState<null | 'send' | 'draft' | 'firm' | 'customer'>(null);
  const busyRef = useRef(false);
  const [problem, setProblem] = useState<string | null>(null);
  const [ask, setAskState] = useState<Ask | null>(null);
  const askedAt = useRef(0);
  const setAsk = useCallback((next: Ask | null) => {
    if (next) askedAt.current = Date.now();
    setAskState(next);
  }, []);
  // The last press got no answer, so what the server said before it may no longer be true.
  const [unanswered, setUnanswered] = useState(false);
  const [pollingStopped, setPollingStopped] = useState(false);
  const [firmForm, setFirmForm] = useState({ name: '', address: '', email: '' });
  const [customerDraft, setCustomerDraft] = useState<CustomerDraft | null>(null);
  const [customerForm, setCustomerForm] = useState({ name: '', email: '', address: '' });
  const [customerError, setCustomerError] = useState<string | null>(null);
  const [customerNote, setCustomerNote] = useState<string | null>(null);
  const [firmError, setFirmError] = useState<string | null>(null);
  const formId = useId();

  // Drop the "fresh" marker so Back to this page finds the stored invoice.
  useEffect(() => {
    if (freshRequested) navigate(location.pathname, { replace: true, state: null });
  }, [freshRequested, location.pathname, navigate]);

  // Once numbered (or deleted), the form is the server's: only the key and the
  // last confirmation are kept.
  const numberedInvoice = Boolean(result && (result.invoice.archived || result.invoice.base_status !== 'draft'));
  useEffect(() => {
    const kept = numberedInvoice ? { ...page, form: emptyForm() } : page;
    try { window.sessionStorage.setItem(storageKey, JSON.stringify(kept)); } catch { /* private mode: the page still works */ }
  }, [page, storageKey, numberedInvoice]);

  const setForm = useCallback((update: (current: FormState) => FormState) => {
    setPage((current) => ({ ...current, form: update(current.form) }));
  }, []);

  /** The customer as the server has it now (an email changed elsewhere, or a customer no longer listed). */
  const upsertRecipient = useCallback((row?: InvoiceRecipient | null) => {
    if (!row) return;
    setRecipients((current) => current.some((item) => item.id === row.id)
      ? current.map((item) => item.id === row.id ? { ...item, ...row } : item)
      : [...current, row].sort((a, b) => a.name.localeCompare(b.name)));
  }, []);

  /** What the server says now about this page's invoice. */
  const applyAnswer = useCallback((answer: InvoiceSaveAndSendResult) => {
    setResult(answer);
    setUnanswered(false);
    upsertRecipient(answer.invoice?.invoice_recipient);
    const numbered = answer.invoice && (answer.invoice.archived || answer.invoice.base_status !== 'draft');
    setPage((current) => ({ ...current, saved: true, form: numbered ? formFromInvoice(answer.invoice) : current.form }));
  }, [upsertRecipient]);

  const load = useCallback(async () => {
    setLoading(true);
    setLoadError(null);
    try {
      const [profileResult, recipientResult, clientResult, firmResult] = await Promise.all([
        invoiceBillingProfilesApi.list(),
        invoiceRecipientsApi.list({ active: true }),
        invoiceRecipientsApi.payrollClients(),
        invoiceBillingProfilesApi.firmDetails(),
      ]);
      setProfiles(profileResult.invoice_billing_profiles);
      setRecipients(recipientResult.invoice_recipients);
      setPayrollClients(clientResult.payroll_clients);
      setFirm(firmResult.firm_details);
      setFirmForm((current) => current.name ? current : {
        name: firmResult.firm_details.name || '', address: firmResult.firm_details.address || '', email: firmResult.firm_details.email || '',
      });
      const active = profileResult.invoice_billing_profiles.filter((profile) => profile.active);
      const preferred = active.find((profile) => profile.is_default) || active[0];
      setForm((current) => (current.profileId && active.some((profile) => String(profile.id) === current.profileId))
        ? current : { ...current, profileId: preferred ? String(preferred.id) : '' });
    } catch (error) {
      setLoadError(`Your senders and customers didn’t load, so this invoice can’t be filled in yet: ${errorMessage(error, 'This page didn’t load.')} Anything you typed is kept.`);
      setLoading(false);
      return;
    }
    // Coming back: the invoice and its email as they are now, or nothing saved yet.
    const key = checkKey.current;
    if (key) {
      try {
        applyAnswer(await invoicesApi.saveAndSendState(key));
      } catch (error) {
        if (!(error instanceof ApiError && error.status === 404)) {
          setLoadError(`This page couldn’t check whether this invoice was saved or emailed: ${errorMessage(error, 'The server didn’t answer.')} Try again before you send it.`);
          setLoading(false);
          return;
        }
      }
      checkKey.current = null;
    }
    setLoading(false);
  }, [setForm, applyAnswer]);

  useEffect(() => { void load(); }, [load]);

  const activeProfiles = useMemo(() => profiles.filter((profile) => profile.active), [profiles]);
  const profile = activeProfiles.find((row) => String(row.id) === form.profileId) || null;
  const recipient = recipients.find((row) => String(row.id) === form.recipientId) || null;
  const clientsWithoutCustomer = payrollClients.filter((client) => !client.customer || !recipients.some((row) => row.id === client.customer?.id));
  const clientName = (companyId?: number | null) => payrollClients.find((client) => client.company_id === companyId)?.name;
  const emailState = result?.email_state ?? null;
  const deleted = Boolean(emailState?.deleted || result?.step === 'deleted');
  const issued = Boolean(result && !deleted && result.invoice.base_status !== 'draft');
  const locked = issued || deleted || readOnly;

  const lines = form.line_items.filter((line) => line.description.trim() && Number(line.quantity) > 0);
  const subtotal = invoiceSubtotal(lines);
  const discountInput = Number(form.discount_value || 0);
  const discount = form.discount_type === 'none' || !Number.isFinite(discountInput)
    ? 0 : form.discount_type === 'percent' ? invoicePercentDiscount(subtotal, discountInput) : discountInput;
  const total = Math.max(0, roundInvoiceCurrency(subtotal - discount));
  const savedFor = issued && result ? result.invoice : null;
  const shownTotal = savedFor ? Number(savedFor.total_amount) : total;
  const amountDue = savedFor ? Number(savedFor.balance_due) : shownTotal;
  const sendTo = recipient?.email?.trim() || '';

  // After the number, the server says what can happen next (send, send
  // again or nothing) and where it goes; only the address may be corrected.
  const nextAction = issued && emailState ? emailState.next_action : 'none';
  const canSend = issued && !readOnly && nextAction !== 'none';
  const lastEmail = (emailState?.send_to ?? []).join(', ');
  const emailField = correctedEmail ?? lastEmail;
  const emailChanged = canSend && Boolean(emailField.trim()) && !sameEmails(emailField, lastEmail);
  const emailFieldValid = validEmails(emailField);
  const forName = savedFor ? savedFor.recipient_name || savedFor.invoice_recipient?.name || '' : recipient?.name || '';
  const forDueDate = savedFor ? savedFor.due_date : form.due_date;

  // A continuing-number sender bills by month, as in the Invoices form: start
  // with the invoice date's month as the service period.
  const continuingSender = profile?.numbering_style === 'continuing';
  useEffect(() => {
    if (!continuingSender || issued) return;
    setForm((current) => {
      if (current.service_period_start || current.service_period_end || !current.invoice_date) return current;
      const month = serviceMonth(current.invoice_date);
      return withPeriod(current, month.start, month.end);
    });
  }, [continuingSender, issued, setForm]);

  // Ask the server again while an email waits or goes out (real-time is polling for now).
  // Once its state moves on, what the last answer said no longer applies.
  const pollingKey = emailState?.sending ? page.key : null;
  useEffect(() => {
    if (!pollingKey) return;
    let tries = 0;
    let active = true;
    setPollingStopped(false);
    const timer = window.setInterval(async () => {
      tries += 1;
      try {
        const next = await invoicesApi.saveAndSendState(pollingKey);
        if (active) {
          upsertRecipient(next.invoice?.invoice_recipient);
          setUnanswered(false);
          setResult((current) => current && JSON.stringify(current.email_state) === JSON.stringify(next.email_state)
            ? { ...current, invoice: next.invoice } : next);
        }
      } catch { /* keep the last known state; the next try may work */ }
      if (tries >= 45 && active) { setPollingStopped(true); window.clearInterval(timer); }
    }, 2000);
    return () => { active = false; window.clearInterval(timer); };
  }, [pollingKey, upsertRecipient]);

  const chooseRecipient = (value: string) => {
    setCustomerError(null);
    setCustomerNote(null);
    setProblem(null);
    if (value.startsWith('c:')) {
      const client = payrollClients.find((row) => String(row.company_id) === value.slice(2));
      if (!client) return;
      // A customer removed before comes back as it was saved.
      const saved = client.customer && client.customer_removed ? client.customer : null;
      setCustomerDraft({ mode: 'client', companyId: client.company_id, saved });
      setCustomerForm(saved
        ? { name: saved.name, email: saved.email || '', address: saved.address || '' }
        : { name: client.name, email: client.email || '', address: client.address || '' });
      setForm((current) => ({ ...current, recipientId: '' }));
      return;
    }
    if (value === 'new') {
      setCustomerDraft({ mode: 'new' });
      setCustomerForm({ name: '', email: '', address: '' });
      setForm((current) => ({ ...current, recipientId: '' }));
      return;
    }
    setCustomerDraft(null);
    const chosen = recipients.find((row) => String(row.id) === value);
    applyRecipient(chosen || null);
  };

  const applyRecipient = (chosen: InvoiceRecipient | null) => {
    setForm((current) => {
      const terms = chosen ? { ...chosen, payment_terms: chosen.payment_terms || profile?.default_payment_terms || null } : undefined;
      const billableClient = chosen?.company_id && payrollClients.some((client) => client.company_id === chosen.company_id) ? String(chosen.company_id) : '';
      return invoiceDraftDueDate(customerDefaults({ ...current, recipientId: chosen ? String(chosen.id) : '', companyId: billableClient }, terms));
    });
  };

  const saveFirm = async () => {
    if (busyRef.current) return;
    if (!firmForm.name.trim()) { setFirmError('Enter your firm’s name.'); return; }
    if (firmForm.email.trim() && !EMAIL_PATTERN.test(firmForm.email.trim())) { setFirmError('That email doesn’t look right. Check it, or leave it blank.'); return; }
    busyRef.current = true;
    setBusy('firm');
    setFirmError(null);
    try {
      const name = firmForm.name.trim();
      const response = await invoiceBillingProfilesApi.create({
        name, legal_name: name, remit_to: name, email: firmForm.email.trim() || null, address: firmForm.address.trim() || null,
        phone: firm?.phone || null, invoice_prefix: 'INV', is_default: true, active: true,
      });
      const saved = response.invoice_billing_profile;
      setProfiles((current) => [...current, saved]);
      setForm((current) => ({ ...current, profileId: String(saved.id) }));
    } catch (error) {
      setFirmError(errorMessage(error, 'Your firm’s details weren’t saved. Try again.'));
    } finally {
      busyRef.current = false;
      setBusy(null);
    }
  };

  const saveCustomer = async () => {
    if (busyRef.current || !customerDraft) return;
    const name = customerForm.name.trim();
    const email = customerForm.email.trim();
    if (!name) { setCustomerError('Enter the customer’s name.'); return; }
    if (email && !EMAIL_PATTERN.test(email)) { setCustomerError('That email doesn’t look right. Check it and try again.'); return; }
    busyRef.current = true;
    setBusy('customer');
    setCustomerError(null);
    setCustomerNote(null);
    try {
      const data = { name, email: email || null, address: customerForm.address.trim() || null };
      let saved: InvoiceRecipient;
      let note: string | null = null;
      if (customerDraft.mode === 'client') {
        // An existing customer comes back exactly as saved. Changes are saved
        // only when the person saw the saved details here and edited them.
        const response = await invoiceRecipientsApi.forPayrollClient(customerDraft.companyId, customerDraft.saved ? {} : data);
        saved = response.invoice_recipient;
        if (response.reused) {
          const edited = saved.name !== data.name || (saved.email || null) !== data.email || (saved.address || null) !== data.address;
          if (customerDraft.saved && customerDraft.saved.id === saved.id && edited) {
            saved = (await invoiceRecipientsApi.update(saved.id, data)).invoice_recipient;
          }
          note = response.restored
            ? `Brought back the customer you removed before${customerDraft.saved && edited ? ', with your changes' : ', as it was saved'}.`
            : 'This client already had a customer, so that one is used as it was saved. Use Change details to edit it.';
          if (response.customer_choice && (response.customer_count ?? 0) > 1) {
            note += ` This client has ${response.customer_count} customer records; this is the one ${response.customer_choice === 'last_billed' ? 'you billed last' : 'added most recently'}.`;
          }
        }
      } else {
        saved = customerDraft.mode === 'edit'
          ? (await invoiceRecipientsApi.update(customerDraft.recipientId, data)).invoice_recipient
          : (await invoiceRecipientsApi.create(data)).invoice_recipient;
      }
      setRecipients((current) => [...current.filter((row) => row.id !== saved.id), saved].sort((a, b) => a.name.localeCompare(b.name)));
      if (saved.company_id) {
        setPayrollClients((current) => current.map((client) => client.company_id === saved.company_id ? { ...client, customer: saved, customer_removed: false } : client));
      }
      setCustomerDraft(null);
      setCustomerNote(note);
      applyRecipient(saved);
    } catch (error) {
      setCustomerError(errorMessage(error, 'The customer wasn’t saved. Try again.'));
    } finally {
      busyRef.current = false;
      setBusy(null);
    }
  };

  const payload = (): InvoicePayload => ({
    company_id: form.companyId ? Number(form.companyId) : null,
    invoice_recipient_id: Number(form.recipientId),
    invoice_billing_profile_id: Number(form.profileId),
    invoice_number: form.invoice_number.trim() || null,
    invoice_date: form.invoice_date,
    due_date: form.due_date || null,
    due_date_manual: Boolean(form.due_date_manual),
    currency: 'USD',
    customer_reference: form.customer_reference.trim() || null,
    payment_terms: form.payment_terms.trim() || null,
    notes: form.notes.trim() || null,
    service_period_start: form.service_period_start || null,
    service_period_end: form.service_period_end || null,
    service_period_manual: Boolean(form.servicePeriodEdited),
    discount_type: form.discount_type,
    discount_value: form.discount_type === 'none' ? 0 : Number(form.discount_value),
    line_items: lines.map((line, position) => ({
      line_kind: line.line_kind || 'service_fee', item_name: line.item_name || '', description: line.description.trim(),
      description_template: line.description_template ?? null, quantity: Number(line.quantity), rate: Number(line.rate), position,
    })),
  });
  /** Everything a confirmation covers; any change after it asks again. */
  const fingerprint = () => JSON.stringify({ invoice: payload(), email: sendTo });

  // What must be true before saving at all, and before sending.
  const checkDraft = (): string | null => {
    if (!profile) return 'Set up who the invoice is from first (step 1).';
    if (!recipient) return 'Choose who the invoice is for (step 2).';
    if (!lines.length) return 'Add what you’re billing for: a description and a price (step 3).';
    if ((form.service_period_start || form.service_period_end) && (!form.service_period_start || !form.service_period_end || form.service_period_end < form.service_period_start)) return 'The service period needs a start and an end, in order.';
    if (form.due_date && form.invoice_date && form.due_date < form.invoice_date) return 'The due date can’t be before the invoice date.';
    if (form.discount_type !== 'none') {
      if (form.discount_value.trim() === '' || !Number.isFinite(discountInput) || discountInput < 0) return 'Enter the discount, or choose No discount.';
      if (form.discount_type === 'percent' && discountInput > 100) return 'A percentage discount can’t be more than 100%.';
      if (form.discount_type === 'amount' && discountInput > subtotal) return 'The discount can’t be more than the subtotal.';
    }
    return null;
  };
  const checkSend = (): string | null => {
    const draftProblem = checkDraft();
    if (draftProblem) return draftProblem;
    if (!sendTo) return `There’s no email address for ${recipient?.name}. Add one in step 2, or save it as a draft for now.`;
    if (!validEmails(sendTo)) return `The email address for ${recipient?.name} doesn’t look right. Change it in step 2, or save it as a draft for now.`;
    if (total <= 0) return 'The total is $0.00. Add a price before sending.';
    return null;
  };

  const submit = async (mode: 'send' | 'draft', confirmed?: Ask) => {
    if (busyRef.current) return;
    busyRef.current = true;
    setBusy(mode);
    setProblem(null);
    const request: InvoiceSaveAndSendRequest = mode === 'draft' || !confirmed
      ? { request_key: page.key, invoice: payload(), draft_only: true }
      : {
        request_key: page.key, invoice: payload(), recipients: emailList(confirmed.email), confirmed_recipient_id: confirmed.recipientId,
        confirmed_total: confirmed.total.toFixed(2), confirmed_amount_due: confirmed.amountDue.toFixed(2), seen_send_id: confirmed.seenSendId,
        unknown_acknowledged: Boolean(confirmed.note),
      };
    // A refused answer (changed since, deleted) never replaces what the person
    // last confirmed. The customer as saved now replaces the page's copy, so a
    // changed email is what the next question shows.
    const remember = (answer: InvoiceSaveAndSendResult) => {
      const refused = !answer.saved || answer.step === 'confirm' || answer.step === 'deleted';
      applyAnswer(answer);
      if (answer.email_state?.next_action === 'none') setCorrectedEmail(null);
      // The draft isn't what was confirmed: show the draft as saved, so the
      // form, the total and the next question agree with the answer.
      if (confirmed && answer.step === 'confirm'
        && (Number(answer.invoice.total_amount) !== confirmed.total || answer.invoice.invoice_recipient_id !== confirmed.recipientId)) {
        setForm(() => formFromInvoice(answer.invoice));
      }
      if (confirmed && !refused) {
        setPage((current) => ({
          ...current,
          confirmation: {
            email: confirmed.email, recipientId: confirmed.recipientId, total: confirmed.total.toFixed(2),
            amountDue: confirmed.amountDue.toFixed(2), fingerprint: confirmed.fingerprint,
          },
        }));
      }
    };
    try {
      remember(await invoicesApi.saveAndSend(request));
    } catch (error) {
      const body = error instanceof ApiError ? error.data as Partial<InvoiceSaveAndSendResult> | undefined : undefined;
      if (body?.invoice && (body.saved || body.step === 'deleted')) {
        remember(body as InvoiceSaveAndSendResult);
      } else if (!(error instanceof ApiError) || error.status === 0 || error.status >= 500) {
        // No answer to go by: say only what is known, without the older answer beside it.
        setUnanswered(true);
        setProblem(noAnswerMessage(mode, issued ? invoiceNumber : null));
      } else {
        setProblem(errorMessage(error, mode === 'draft' ? 'The draft wasn’t saved. Try again.' : 'Nothing was saved or sent. Try again.'));
      }
    } finally {
      busyRef.current = false;
      setBusy(null);
    }
  };

  /** The question for a draft: what this page will number and email. */
  const askToSend = () => {
    const issue = checkSend();
    if (issue) { setProblem(issue); return; }
    setProblem(null);
    setAsk({
      customer: recipient!.name, email: sendTo, recipientId: recipient!.id, total, amountDue: total, dueDate: form.due_date || null,
      seenSendId: null, fingerprint: fingerprint(), note: null,
    });
  };

  // Send again for a draft (it was saved but not numbered): the same confirmation
  // when nothing changed since this page asked; otherwise ask again.
  const sendDraftAgain = () => {
    if (confirmation && result?.step !== 'confirm' && confirmation.fingerprint === fingerprint() && validEmails(confirmation.email)) {
      void submit('send', {
        customer: recipient?.name || '', email: confirmation.email, recipientId: confirmation.recipientId, total: Number(confirmation.total),
        amountDue: Number(confirmation.amountDue), dueDate: form.due_date || null, seenSendId: null, fingerprint: confirmation.fingerprint, note: null,
      });
    } else {
      askToSend();
    }
  };

  // After the number: what the saved invoice says now, to the address shown.
  // Only a repeat of the stopped send, confirmed just like this before, goes
  // without asking; anything else is a new choice.
  const sendIssued = () => {
    if (!savedFor || !emailState || !canSend) return;
    const email = emailChanged ? emailList(emailField).join(', ') : lastEmail;
    if (!validEmails(email)) { setProblem('Enter the email address to send it to.'); return; }
    const next: Ask = {
      customer: savedFor.recipient_name || recipient?.name || 'the customer', email, recipientId: savedFor.invoice_recipient_id,
      total: Number(savedFor.total_amount), amountDue: Number(savedFor.balance_due), dueDate: savedFor.due_date || null,
      seenSendId: emailState.seen_send_id, fingerprint: null,
      note: !emailState.repeat || emailChanged ? emailState.confirm_note : null,
    };
    const sameAsConfirmed = Boolean(confirmation) && confirmation!.recipientId === next.recipientId
      && confirmation!.total === next.total.toFixed(2) && confirmation!.amountDue === next.amountDue.toFixed(2)
      && sameEmails(confirmation!.email, next.email);
    setProblem(null);
    if (emailState.repeat && !emailChanged && result?.step !== 'confirm' && sameAsConfirmed) void submit('send', next);
    else setAsk(next);
  };

  const startAnother = () => {
    if (busyRef.current) return;
    setPage({ ...freshPage(), form: { ...emptyForm(), profileId: form.profileId } });
    setResult(null);
    setUnanswered(false);
    setCorrectedEmail(null);
    setProblem(null);
    setCustomerDraft(null);
    setCustomerNote(null);
  };

  const leave = () => {
    if (!page.saved && !result) { try { window.sessionStorage.removeItem(storageKey); } catch { /* ignore */ } }
    navigate('/tools/invoices');
  };

  const updateLine = (localId: string, change: Partial<Line>) =>
    setForm((current) => ({ ...current, line_items: current.line_items.map((line) => line.localId === localId ? { ...line, ...change } : line) }));

  const numberHint = profile?.next_invoice_number_preview
    ? <>Leave it blank and the next number is used ({profile.next_invoice_number_preview}). Type one only to match a number you already gave out.</>
    : <>Leave it blank and the next number is used. Type one only to match a number you already gave out.</>;

  const invoiceNumber = result?.invoice.invoice_number && !result.invoice.invoice_number.startsWith('DRAFT-') ? result.invoice.invoice_number : null;

  return (
    <div className="space-y-6">
      <Header
        title="New invoice"
        contextLabel="Organization"
        contextValue={activeOrganizationName || activeBook.legal_name || activeBook.name}
        description="Fill in the four steps, then press Save and send. Nothing is emailed until you say yes."
        actions={<ButtonLink to="/tools/invoices" variant="outline" onClick={(event) => { event.preventDefault(); leave(); }}>Back to invoices</ButtonLink>}
      />
      <div className="px-4 pb-8 sm:px-6 lg:px-8">
        {readOnly && <Alert className="mb-6">{financeWriteBlockedMessage}</Alert>}
        {loadError ? (
          // Never the empty "isn't set up" form when the page simply didn't load.
          <Alert tone="error">
            <span className="block">{loadError}</span>
            <Button size="sm" variant="outline" className="mt-2" onClick={() => void load()} loading={loading}>Try again</Button>
          </Alert>
        ) : loading ? (
          <p role="status" className="flex items-center gap-2 text-sm text-neutral-600"><Loader2 aria-hidden="true" className="h-4 w-4 animate-spin motion-reduce:animate-none" />Loading your senders and customers…</p>
        ) : (
          <div className="grid gap-6 xl:grid-cols-[minmax(0,1fr)_19rem] xl:items-start">
            <fieldset id={formId} disabled={locked || Boolean(busy)} aria-busy={Boolean(busy)} className="min-w-0 space-y-6">
              <legend className="sr-only">Invoice details</legend>

              <Section step={1} title="Who it’s from">
                {activeProfiles.length === 0 ? (
                  <div className="space-y-4">
                    <Alert tone="info">Your firm isn’t set up to send invoices yet. Check these details from your firm’s record. They print at the top of every invoice, and replies to the email go to this address.</Alert>
                    <div className="grid gap-4 sm:grid-cols-2">
                      <Field label="Your firm’s name" htmlFor="firm-name"><Input id="firm-name" value={firmForm.name} onChange={(event) => setFirmForm({ ...firmForm, name: event.target.value })} /></Field>
                      <Field label="Email for replies" htmlFor="firm-email" hint={firm?.email ? undefined : 'Not on file yet. Add the address customers should write back to.'}><Input id="firm-email" type="email" inputMode="email" value={firmForm.email} onChange={(event) => setFirmForm({ ...firmForm, email: event.target.value })} /></Field>
                      <div className="sm:col-span-2"><Field label="Address" htmlFor="firm-address"><Textarea id="firm-address" rows={3} value={firmForm.address} onChange={(event) => setFirmForm({ ...firmForm, address: event.target.value })} /></Field></div>
                    </div>
                    {firmError && <Alert tone="error">{firmError}</Alert>}
                    <Button onClick={() => void saveFirm()} loading={busy === 'firm'} disabled={Boolean(busy)}>Save your firm’s details</Button>
                  </div>
                ) : (
                  <div className="space-y-3">
                    {activeProfiles.length > 1 && (
                      <Field label="Send as" htmlFor="invoice-sender">
                        <select id="invoice-sender" className={controlClassName()} value={form.profileId} onChange={(event) => {
                          const value = event.target.value;
                          const continuing = activeProfiles.find((row) => String(row.id) === value)?.numbering_style === 'continuing';
                          setForm((current) => {
                            const next = { ...current, profileId: value };
                            if (current.servicePeriodEdited) return next;
                            if (!continuing || !current.invoice_date) return withPeriod(next, '', '');
                            const month = serviceMonth(current.invoice_date);
                            return withPeriod(next, month.start, month.end);
                          });
                        }}>
                          {activeProfiles.map((row) => <option key={row.id} value={row.id}>{row.name}</option>)}
                        </select>
                      </Field>
                    )}
                    {profile && (
                      <div className="rounded-xl bg-neutral-50 p-3 text-sm leading-6 text-neutral-700">
                        <p className="font-semibold text-neutral-950">{profile.name}</p>
                        {profile.address && <p className="whitespace-pre-line">{profile.address}</p>}
                        <p>{profile.email || 'No reply email set'}</p>
                      </div>
                    )}
                  </div>
                )}
              </Section>

              <Section step={2} title="Who it’s for" description="Pick one of your payroll clients, a customer you’ve billed before, or someone new.">
                <div className="space-y-4">
                  <Field label="Customer" htmlFor="invoice-customer">
                    <select id="invoice-customer" className={controlClassName()} value={customerDraft?.mode === 'client' ? `c:${customerDraft.companyId}` : customerDraft?.mode === 'new' ? 'new' : form.recipientId}
                      onChange={(event) => chooseRecipient(event.target.value)}>
                      <option value="">Choose who it’s for</option>
                      {recipients.length > 0 && <optgroup label="Your customers">
                        {recipients.map((row) => <option key={row.id} value={row.id}>{row.name}{row.company_id && clientName(row.company_id) ? ' (payroll client)' : ''}</option>)}
                      </optgroup>}
                      {clientsWithoutCustomer.length > 0 && <optgroup label="Payroll clients not billed yet">
                        {clientsWithoutCustomer.map((client) => <option key={client.company_id} value={`c:${client.company_id}`}>{client.name}{client.customer_removed ? ' (removed before)' : ''}</option>)}
                      </optgroup>}
                      <option value="new">Someone new (not a payroll client)</option>
                    </select>
                  </Field>

                  {customerDraft && (
                    <div className="space-y-4 rounded-xl border border-primary-100 bg-primary-50/40 p-4">
                      <p className="text-sm text-neutral-700">
                        {customerDraft.mode === 'client' && customerDraft.saved ? 'You removed this customer before. These are its saved details; saving brings it back. Change anything that’s wrong first.'
                          : customerDraft.mode === 'client' ? 'Filled in from your payroll client’s record. Check it, change anything, then save.'
                          : customerDraft.mode === 'edit' ? 'Change the customer’s details, then save.' : 'Who should get this invoice?'}
                      </p>
                      <div className="grid gap-4 sm:grid-cols-2">
                        <Field label="Name on the invoice" htmlFor="customer-name"><Input id="customer-name" value={customerForm.name} onChange={(event) => setCustomerForm({ ...customerForm, name: event.target.value })} /></Field>
                        <Field label="Billing email" htmlFor="customer-email"
                          hint={customerDraft.mode === 'client' && !(customerDraft.saved ? customerDraft.saved.email : payrollClients.find((client) => client.company_id === customerDraft.companyId)?.email)
                            ? <span className="font-medium text-warning-900">No email is on file for this client. Enter the address that should get invoices.</span> : 'The invoice is emailed here.'}>
                          <Input id="customer-email" type="email" inputMode="email" value={customerForm.email} onChange={(event) => setCustomerForm({ ...customerForm, email: event.target.value })} />
                        </Field>
                        <div className="sm:col-span-2"><Field label="Billing address (optional)" htmlFor="customer-address"><Textarea id="customer-address" rows={3} value={customerForm.address} onChange={(event) => setCustomerForm({ ...customerForm, address: event.target.value })} /></Field></div>
                      </div>
                      {customerError && <Alert tone="error">{customerError}</Alert>}
                      <div className="flex flex-col gap-2 sm:flex-row">
                        <Button onClick={() => void saveCustomer()} loading={busy === 'customer'} disabled={Boolean(busy)}>Save customer</Button>
                        <Button variant="outline" onClick={() => { setCustomerDraft(null); setCustomerError(null); }}>Cancel</Button>
                      </div>
                    </div>
                  )}

                  {!customerDraft && recipient && (
                    <div className="rounded-xl bg-neutral-50 p-3 text-sm leading-6 text-neutral-700">
                      <p className="font-semibold text-neutral-950">{recipient.name}</p>
                      {recipient.address && <p className="whitespace-pre-line">{recipient.address}</p>}
                      {recipient.email
                        ? <p className="flex min-w-0 items-center gap-1.5"><Mail aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-500" /><span className="break-all">{recipient.email}</span></p>
                        : <p className="font-medium text-warning-900">No email address on file. Add one to send this invoice.</p>}
                      {recipient.company_id && clientName(recipient.company_id) && <p className="text-neutral-600">Payroll client: {clientName(recipient.company_id)}</p>}
                      {customerNote && <p className="mt-1 text-neutral-700" role="status">{customerNote}</p>}
                      <Button size="sm" variant="outline" className="mt-2" onClick={() => { setCustomerNote(null); setCustomerDraft({ mode: 'edit', recipientId: recipient.id }); setCustomerForm({ name: recipient.name, email: recipient.email || '', address: recipient.address || '' }); }}>
                        {recipient.email ? 'Change details' : 'Add email'}
                      </Button>
                    </div>
                  )}
                </div>
              </Section>

              <Section step={3} title="What you’re billing for">
                <div className="space-y-3">
                  {form.line_items.map((line, index) => (
                    <div key={line.localId} className="rounded-xl border border-neutral-200 p-3">
                      <Field label={form.line_items.length > 1 ? `Description, line ${index + 1}` : 'Description'} htmlFor={`line-${line.localId}-description`}>
                        <Textarea id={`line-${line.localId}-description`} rows={2} className="min-h-[3.5rem]" value={line.description}
                          placeholder="For example: Payroll services, December 2026"
                          onChange={(event) => updateLine(line.localId, { description: event.target.value })} />
                      </Field>
                      <div className="mt-3 grid grid-cols-2 gap-3 sm:grid-cols-[6rem_9rem_minmax(0,1fr)_auto] sm:items-end">
                        <Field label="Quantity" htmlFor={`line-${line.localId}-quantity`}>
                          <NumericInput id={`line-${line.localId}-quantity`} min={0} value={line.quantity} notifyEmptyOnChange onValueChange={(quantity) => updateLine(line.localId, { quantity: quantity ?? 0 })} />
                        </Field>
                        <Field label="Price (USD)" htmlFor={`line-${line.localId}-rate`}>
                          <NumericInput id={`line-${line.localId}-rate`} min={0} value={line.rate} notifyEmptyOnChange onValueChange={(rate) => updateLine(line.localId, { rate: rate ?? 0, customerDefaultRate: false })} />
                        </Field>
                        <p className="col-span-2 text-sm text-neutral-600 sm:col-span-1 sm:pb-2.5">Amount <span className="font-semibold text-neutral-950">{money(invoiceLineAmount(Number(line.quantity) || 0, Number(line.rate) || 0))}</span></p>
                        {form.line_items.length > 1 && (
                          <Button size="sm" variant="ghost" className="col-span-2 justify-self-end sm:col-span-1" aria-label={`Remove line ${index + 1}`}
                            onClick={() => setForm((current) => ({ ...current, line_items: current.line_items.filter((item) => item.localId !== line.localId) }))}>
                            <X aria-hidden="true" className="mr-1 h-4 w-4" />Remove
                          </Button>
                        )}
                      </div>
                    </div>
                  ))}
                  <div className="flex flex-col gap-3 sm:flex-row sm:items-center">
                    <Button variant="outline" onClick={() => setForm((current) => ({ ...current, line_items: [...current.line_items, { ...newLine(), customerDefaultRate: false }] }))}>
                      <Plus aria-hidden="true" className="mr-1.5 h-4 w-4" />Add another line
                    </Button>
                    {Boolean(profile?.service_catalog?.length) && (
                      <select aria-label="Add a saved service" className={controlClassName('sm:max-w-xs')} value=""
                        onChange={(event) => {
                          const service = profile?.service_catalog?.[Number(event.target.value)];
                          if (!service) return;
                          setForm((current) => {
                            const line: Line = {
                              ...newLine(), customerDefaultRate: false, item_name: service.name, line_kind: service.line_kind, description_template: service.description_template,
                              description: expandDescription(service.description_template, current),
                            };
                            // The service fills the first line with no description, keeping a
                            // price typed there; only lines with nothing in them are dropped.
                            const blank = current.line_items.find((item) => !item.description.trim());
                            const filled = blank ? { ...line, localId: blank.localId, quantity: blank.quantity || 1, rate: blank.rate } : line;
                            const kept = current.line_items
                              .filter((item) => item.localId === blank?.localId || item.description.trim() || Number(item.rate) > 0)
                              .map((item) => item.localId === blank?.localId ? filled : item);
                            return { ...current, line_items: blank ? kept : [...kept, filled] };
                          });
                        }}>
                        <option value="">Add a saved service</option>
                        {profile?.service_catalog?.map((service, serviceIndex) => <option key={serviceIndex} value={serviceIndex}>{service.name}</option>)}
                      </select>
                    )}
                  </div>
                </div>
              </Section>

              <Section step={4} title="Dates and number">
                <div className="grid gap-4 sm:grid-cols-2">
                  <Field label="Invoice date" htmlFor="invoice-date" hint="The date printed on the invoice. Usually today.">
                    <Input id="invoice-date" type="date" value={form.invoice_date} onChange={(event) => {
                      const value = event.target.value;
                      // The automatic month follows the invoice date until the person sets the period.
                      setForm((current) => {
                        const moved = continuingSender && !current.servicePeriodEdited && value
                          ? withPeriod(current, serviceMonth(value).start, serviceMonth(value).end) : current;
                        return invoiceDraftDueDate({ ...moved, invoice_date: value });
                      });
                    }} />
                  </Field>
                  <Field label="Due date" htmlFor="invoice-due-date" hint={form.payment_terms
                    ? `The day you want to be paid by. Filled in from the payment terms (${form.payment_terms}); you can change it.`
                    : 'The day you want to be paid by. Leave it blank if there’s no deadline.'}>
                    <Input id="invoice-due-date" type="date" value={form.due_date} onChange={(event) => setForm((current) => ({ ...current, due_date: event.target.value, due_date_manual: Boolean(event.target.value) }))} />
                  </Field>
                  <Field label="Invoice number (optional)" htmlFor="invoice-number" hint={numberHint}>
                    <Input id="invoice-number" value={form.invoice_number} placeholder="Next number" onChange={(event) => setForm((current) => ({ ...current, invoice_number: event.target.value }))} />
                  </Field>
                </div>
                <details className="group mt-5 rounded-xl border border-neutral-200 open:bg-neutral-50/60">
                  <summary className="flex min-h-11 cursor-pointer items-center px-3 text-sm font-medium text-neutral-800">More options: discount, payment terms, notes</summary>
                  <div className="grid gap-4 border-t border-neutral-200 p-3 sm:grid-cols-2">
                    <Field label="Payroll client this bill is for" htmlFor="invoice-company" hint="Used in your reports. Filled in when the customer is a payroll client.">
                      <select id="invoice-company" className={controlClassName()} value={form.companyId} onChange={(event) => setForm((current) => ({ ...current, companyId: event.target.value }))}>
                        <option value="">None</option>
                        {payrollClients.map((client) => <option key={client.company_id} value={client.company_id}>{client.name}</option>)}
                      </select>
                    </Field>
                    <Field label="Reference (optional)" htmlFor="invoice-reference" hint="A PO number or project name the customer asked for.">
                      <Input id="invoice-reference" value={form.customer_reference} onChange={(event) => setForm((current) => ({ ...current, customer_reference: event.target.value }))} />
                    </Field>
                    <Field label="Service period start" htmlFor="invoice-period-start">
                      <Input id="invoice-period-start" type="date" value={form.service_period_start} onChange={(event) => setForm((current) => ({ ...withPeriod(current, event.target.value, current.service_period_end), servicePeriodEdited: true }))} />
                    </Field>
                    <Field label="Service period end" htmlFor="invoice-period-end">
                      <Input id="invoice-period-end" type="date" value={form.service_period_end} onChange={(event) => setForm((current) => ({ ...current, service_period_end: event.target.value, servicePeriodEdited: true }))} />
                    </Field>
                    <Field label="Discount" htmlFor="invoice-discount-type">
                      <select id="invoice-discount-type" className={controlClassName()} value={form.discount_type} onChange={(event) => setForm((current) => ({ ...current, discount_type: event.target.value as InvoiceDiscountType, discount_value: '' }))}>
                        <option value="none">No discount</option>
                        <option value="percent">Percentage off</option>
                        <option value="amount">Dollar amount off</option>
                      </select>
                    </Field>
                    {form.discount_type !== 'none' && (
                      <Field label={form.discount_type === 'percent' ? 'Percent off' : 'Amount off (USD)'} htmlFor="invoice-discount-value">
                        <Input id="invoice-discount-value" type="number" min="0" step="0.01" value={form.discount_value} onChange={(event) => setForm((current) => ({ ...current, discount_value: event.target.value }))} />
                      </Field>
                    )}
                    <Field label="Payment terms" htmlFor="invoice-terms" hint="Like “Net 15” (due in 15 days) or “Due on receipt”. Sets the due date.">
                      <Input id="invoice-terms" value={form.payment_terms} onChange={(event) => setForm((current) => invoiceDraftDueDate({ ...current, payment_terms: event.target.value, customerDefaultTerms: false }))} />
                    </Field>
                    <div className="sm:col-span-2"><Field label="Note on the invoice" htmlFor="invoice-notes"><Textarea id="invoice-notes" rows={3} value={form.notes} onChange={(event) => setForm((current) => ({ ...current, notes: event.target.value }))} /></Field></div>
                  </div>
                </details>
              </Section>
            </fieldset>

            <aside aria-label="Total and send" className="rounded-2xl border border-neutral-200 bg-white p-5 shadow-sm xl:sticky xl:top-32">
              <p className="text-sm font-medium text-neutral-600">Total</p>
              <p className="mt-1 text-3xl font-semibold text-neutral-950" data-testid="invoice-total">{money(shownTotal)}</p>
              {(discount > 0 && !issued) && <p className="mt-1 text-sm text-neutral-600">{money(subtotal)} less {money(discount)} discount</p>}
              {issued && amountDue !== shownTotal && (
                <p className="mt-1 text-sm text-neutral-700" data-testid="invoice-amount-due">Amount due <span className="font-semibold text-neutral-950">{money(amountDue)}</span> ({money(shownTotal - amountDue)} already paid or credited)</p>
              )}
              {forName && <p className="mt-3 text-sm text-neutral-700">For <span className="font-medium text-neutral-950">{forName}</span>{forDueDate ? <>, due {formatDate(forDueDate)}</> : null}</p>}

              <div className="mt-5 space-y-3" aria-live="polite">
                {problem && <Alert tone="error">{problem}</Alert>}
                {/* The server's answer to this press, else what it says now about the invoice's email. */}
                {!unanswered && (result?.error ? <Alert tone="error">{result.error}</Alert> : emailState && (
                  <Alert tone={emailState.tone} data-testid="invoice-email-state">
                    {emailState.sending
                      ? <span className="flex items-start gap-2"><Loader2 aria-hidden="true" className="mt-1 h-4 w-4 shrink-0 animate-spin motion-reduce:animate-none" /><span>{emailState.sentence}</span></span>
                      : emailState.tone === 'success'
                        ? <span className="flex items-start gap-2"><CheckCircle2 aria-hidden="true" className="mt-1 h-4 w-4 shrink-0" /><span>{emailState.sentence}</span></span>
                        : emailState.sentence}
                    {emailState.sending && pollingStopped && <span className="mt-1 block">It’s waiting in the send queue and goes out within a few minutes. You can leave this page.</span>}
                  </Alert>
                ))}
                {!unanswered && result?.notice && <Alert tone="info">{result.notice}</Alert>}
              </div>

              {canSend && (
                <div className="mt-5">
                  <Field label="Send to" htmlFor="invoice-send-to"
                    hint="Only the email address can change now; the invoice itself is numbered and locked. Separate several addresses with commas.">
                    <Input id="invoice-send-to" type="text" inputMode="email" autoComplete="email" value={emailField} disabled={Boolean(busy)}
                      error={emailField.trim() && !emailFieldValid ? 'Enter up to 10 email addresses, separated by commas.' : undefined}
                      onChange={(event) => setCorrectedEmail(event.target.value)} />
                  </Field>
                </div>
              )}

              <div className="mt-5 flex flex-col gap-2">
                {!issued && !deleted && (
                  <>
                    {result && (result.step === 'issue' || result.step === 'email' || result.step === 'confirm') ? (
                      <Button onClick={sendDraftAgain} loading={busy === 'send'} loadingLabel="Sending…" disabled={Boolean(busy) || readOnly}><Send aria-hidden="true" className="mr-1.5 h-4 w-4" />Send again</Button>
                    ) : (
                      <Button onClick={askToSend} loading={busy === 'send'} loadingLabel="Sending…" disabled={Boolean(busy) || readOnly}><Send aria-hidden="true" className="mr-1.5 h-4 w-4" />Save and send</Button>
                    )}
                    <Button variant="outline" onClick={() => { const issue = checkDraft(); if (issue) { setProblem(issue); return; } void submit('draft'); }} loading={busy === 'draft'} disabled={Boolean(busy) || readOnly}>Save as draft</Button>
                  </>
                )}
                {canSend && (
                  <Button onClick={sendIssued} loading={busy === 'send'} loadingLabel="Sending…" disabled={Boolean(busy) || !emailFieldValid}>
                    <Send aria-hidden="true" className="mr-1.5 h-4 w-4" />{emailChanged ? 'Send to this address' : nextAction === 'send_again' ? 'Send again' : 'Send'}
                  </Button>
                )}
                {result && !deleted && <ButtonLink to={`/tools/invoices?invoice=${result.invoice.id}`} variant="outline">Open it in Invoices</ButtonLink>}
                {(issued || deleted) && <Button variant="ghost" onClick={startAnother} disabled={Boolean(busy)}>Start another invoice</Button>}
                {!result && <Button variant="ghost" onClick={leave} disabled={Boolean(busy)}>Cancel</Button>}
              </div>
            </aside>
          </div>
        )}
      </div>

      <Dialog open={Boolean(ask)} onOpenChange={(open) => {
        // The second click of a double click lands on the backdrop: keep the question open.
        if (!open && Date.now() - askedAt.current > 400) setAsk(null);
      }}>
        <DialogContent className="dialog-center-mobile mx-auto w-full max-w-md">
          <DialogHeader>
            <DialogTitle>Send this invoice?</DialogTitle>
            <DialogDescription>{issued
              ? 'It’s emailed with its PDF attached, exactly as numbered.'
              : 'It’s saved, numbered and emailed with the PDF attached. After that the amount can’t be changed.'}</DialogDescription>
          </DialogHeader>
          {ask && (
            <dl className="mt-4 space-y-2 rounded-xl bg-neutral-50 p-4 text-sm">
              <div className="flex justify-between gap-4"><dt className="text-neutral-600">To</dt><dd className="min-w-0 text-right font-medium text-neutral-950">{ask.customer}</dd></div>
              <div className="flex justify-between gap-4"><dt className="text-neutral-600">Email</dt><dd className="min-w-0 break-all text-right font-medium text-neutral-950">{ask.email}</dd></div>
              <div className="flex justify-between gap-4"><dt className="text-neutral-600">Total</dt><dd className="text-right text-base font-semibold text-neutral-950" data-testid="confirm-total">{money(ask.total)}</dd></div>
              {ask.amountDue !== ask.total && (
                <div className="flex justify-between gap-4"><dt className="text-neutral-600">Amount due</dt><dd className="text-right text-base font-semibold text-neutral-950" data-testid="confirm-amount-due">{money(ask.amountDue)}</dd></div>
              )}
              {ask.dueDate && <div className="flex justify-between gap-4"><dt className="text-neutral-600">Due</dt><dd className="text-right text-neutral-950">{formatDate(ask.dueDate)}</dd></div>}
            </dl>
          )}
          {ask?.note && <Alert tone="warning" className="mt-3" data-testid="confirm-note">{ask.note}</Alert>}
          <DialogFooter className="gap-2">
            <Button variant="outline" onClick={() => setAsk(null)}>Go back</Button>
            <Button disabled={!ask || !validEmails(ask.email)} onClick={() => { const confirmed = ask; setAsk(null); if (confirmed && validEmails(confirmed.email)) void submit('send', confirmed); }}>Yes, send it</Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
