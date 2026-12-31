import { ActionReasonDialog, type ActionReason } from '@/components/ui/action-reason-dialog';
import { formatGuamDateTime } from '@/lib/utils';
import { formatDate as formatCalendarDate, formatDateRange } from '@/lib/display-date';
import { invoiceBusinessDate, customerDefaults, invoiceIsOverdue, invoiceDraftDueDate as withDueDate } from '@/lib/invoice-defaults';
import { isBillingClient, isTestWorkspaceCompany } from '@/lib/company-write-access';
import { financeWriteBlockedMessage } from '@/components/finance/FinanceWriteNotice';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useId, useMemo, useRef, useState } from 'react';
import { Link, useLocation, useSearchParams } from 'react-router';
import { requestKey, taxReturnPath } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxBill } from '@/services/tax-practice';
import { TaxBillNextSteps, TaxBillsCard } from '@/components/tax/TaxBills';
import { useTaxBills } from '@/hooks/useTaxBills';
import {
  Archive,
  Bot,
  Building2,
  CalendarClock,
  CheckCircle2,
  CircleDollarSign,
  Download,
  Eye,
  FilePlus2,
  FileText,
  History,
  Import,
  Loader2,
  MailCheck,
  Pause,
  Plus,
  ReceiptText,
  RotateCcw,
  Search,
  Send,
  Undo2,
  Upload,
  WalletCards,
  X,
} from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { FinanceBookSelector, useFinanceBook } from '@/contexts/FinanceBookContext';
import { Badge } from '@/components/ui/badge';
import { Button, ButtonLink } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { NumericInput } from '@/components/ui/numeric-input';
import { CONTROL_HEIGHT, controlClassName, SUBGRID_FIELD } from '@/components/ui/field-styles';
import { Dialog, DialogContent } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';
import { invoiceSubtotal as sumInvoiceLines, invoicePercentDiscount, roundInvoiceCurrency } from '@/lib/invoice-money';
import { invoiceSendState, type SendState } from '@/lib/invoice-send-state';
import { nextRecurrenceStart, termsDueDays } from '@/lib/invoice-recurrence';
import {
  ApiError,
  invoiceBillingProfilesApi,
  invoiceReceivablesApi,
  invoiceRecurrencesApi,
  invoiceRecipientsApi,
  invoiceSendSchedulesApi,
  invoicesApi,
  organizationsApi,
  type BlobDownload,
  type Invoice,
  type InvoiceBillingProfile,
  type InvoiceDiscountType,
  type InvoiceLineItem,
  type InvoiceReceivablesSummary,
  type InvoiceRecurrence,
  type InvoiceRecipient,
  type InvoiceSendSchedule,
  type InvoiceStatus,
} from '@/services/api';

type Modal = 'new' | 'import' | 'details' | null;
type DetailAction = 'voided' | 'uncollectible' | 'payment' | 'delivery' | 'credit' | 'recurrence' | 'schedule_email' | null;
type Payment = NonNullable<Invoice['payments']>[number];
type CreditNote = NonNullable<Invoice['credit_notes']>[number];
type FinancialActivity =
  | { kind: 'payment'; activityAt: string; payment: Payment }
  | { kind: 'credit'; activityAt: string; credit: CreditNote };

interface DraftLine extends InvoiceLineItem {
  localId: string;
  customerDefaultRate?: boolean;
}

interface DraftForm {
  invoice_billing_profile_id: string;
  invoice_recipient_id: string;
  company_id: string;
  service_period_start: string;
  service_period_end: string;
  invoice_number: string;
  invoice_date: string;
  due_date: string;
  customer_reference: string;
  payment_terms: string;
  customerDefaultTerms?: boolean;
  servicePeriodEdited?: boolean;
  due_date_manual?: boolean;
  notes: string;
  discount_type: InvoiceDiscountType;
  discount_value: string;
  line_items: DraftLine[];
}

interface ImportForm {
  file: File | null;
  invoice_billing_profile_id: string;
  invoice_recipient_id: string;
  invoice_number: string;
  invoice_date: string;
  due_date: string;
  total_amount: string;
  subtotal_amount: string;
  discount_type: InvoiceDiscountType;
  discount_value: string;
  customer_reference: string;
  notes: string;
  delivered_at: string;
  delivery_channel: string;
}

const dateOnly = invoiceBusinessDate;
const serviceMonth = (date: string) => ({ service_period_start: `${date.slice(0, 7)}-01`, service_period_end: new Date(Date.UTC(Number(date.slice(0, 4)), Number(date.slice(5, 7)), 0)).toISOString().slice(0, 10) });
const newLine = (): DraftLine => ({ localId: crypto.randomUUID(), customerDefaultRate: true, description: '', quantity: 1, rate: 0, position: 0 });
const emptyDraft = (): DraftForm => ({
  invoice_billing_profile_id: '',
  invoice_recipient_id: '',
  company_id: '',
  service_period_start: '',
  service_period_end: '',
  invoice_number: '',
  invoice_date: dateOnly(),
  due_date: '',
  customer_reference: '',
  payment_terms: '',
  customerDefaultTerms: true,
  notes: '',
  discount_type: 'none',
  discount_value: '',
  line_items: [newLine()],
});
const monthLabel = (date: string) => date ? new Date(`${date}T12:00:00Z`).toLocaleDateString('en-US', { month: 'long', year: 'numeric', timeZone: 'Pacific/Guam' }) : '';
const expandDescription = (template: string, date: string) => template.replaceAll('{month}', monthLabel(date));
const withPeriod = (draft: DraftForm, start: string, end: string): DraftForm => ({
  ...draft, service_period_start: start, service_period_end: end,
  line_items: draft.line_items.map((line) => line.description_template && line.description === expandDescription(line.description_template, draft.service_period_start || draft.invoice_date)
    ? { ...line, description: expandDescription(line.description_template, start || draft.invoice_date) } : line),
});
const emptyImport = (): ImportForm => ({
  file: null,
  invoice_billing_profile_id: '',
  invoice_recipient_id: '',
  invoice_number: '',
  invoice_date: dateOnly(),
  due_date: '',
  total_amount: '',
  subtotal_amount: '',
  discount_type: 'none',
  discount_value: '',
  customer_reference: '',
  notes: '',
  delivered_at: '',
  delivery_channel: 'email',
});

// Line-item fields: label above control, same label height in every column so inputs share a top edge.
// Invoice line row. Phones and narrow dialogs stack the fields; once the line list is at least
// 42rem wide (a container query, so the dialog's own layout decides, not the viewport) the row
// becomes five columns. Each label is then a subgrid spanning two shared rows: every label sits
// in row 1 and every input in row 2, so the inputs' top edges match even when a label wraps.
const LINE_ROW = 'grid grid-cols-2 gap-x-3 gap-y-3 rounded-xl border border-neutral-200 p-3 @2xl:grid-cols-[minmax(0,1fr)_minmax(0,2fr)_5rem_6.5rem_auto] @2xl:grid-rows-[auto_auto_auto_1fr] @2xl:gap-y-1.5';
const LINE_LABEL = 'flex min-w-0 flex-col gap-1.5 text-xs text-neutral-600 @2xl:grid @2xl:grid-rows-subgrid';
const LINE_REMOVE_ICON_SIZE = '@2xl:w-10 @2xl:px-0 @2xl:pointer-coarse:w-11';
const displayNumber = (number: string) => number.startsWith('DRAFT-') ? 'Draft' : number;

const statusStyles: Record<InvoiceStatus, string> = {
  draft: 'bg-neutral-100 text-neutral-700',
  open: 'bg-blue-100 text-blue-700',
  partially_paid: 'bg-violet-100 text-violet-700',
  paid: 'bg-green-100 text-green-700',
  overdue: 'bg-amber-100 text-amber-800',
  voided: 'bg-red-100 text-red-700',
  uncollectible: 'bg-rose-100 text-rose-800',
  generated: 'bg-blue-100 text-blue-700',
  sent: 'bg-amber-100 text-amber-800',
  archived: 'bg-neutral-200 text-neutral-700',
};

const statusLabel = (status: InvoiceStatus) => ({
  draft: 'Draft',
  open: 'Open',
  partially_paid: 'Partially paid',
  paid: 'Paid',
  overdue: 'Overdue',
  voided: 'Voided',
  uncollectible: 'Uncollectible',
  generated: 'PDF ready',
  sent: 'Sent',
  archived: 'Archived',
}[status]);

const sendStateLabel: Record<SendState, string> = {
  not_sent: 'Needs sending', scheduled: 'Email pending', failed: 'Send failed',
  provider_accepted: 'Provider accepted', recorded_delivery: 'Delivery recorded',
};
const sendStateStyle: Record<SendState, string> = {
  not_sent: 'bg-neutral-100 text-neutral-600', scheduled: 'bg-sky-50 text-sky-800',
  failed: 'bg-red-50 text-red-800', provider_accepted: 'bg-emerald-50 text-emerald-800',
  recorded_delivery: 'bg-emerald-50 text-emerald-800',
};

const money = (value?: number | null, currency = 'USD') => new Intl.NumberFormat('en-US', {
  style: 'currency',
  currency,
}).format(Number(value || 0));

const formatDate = (value?: string | null) => formatCalendarDate(value) || '—';

const formatDateTime = (value?: string | null) => value ? formatGuamDateTime(value) : '—';
const localTimeToIso = (value: string) => {
  const date = new Date(value);
  if (!Number.isFinite(date.getTime())) throw new Error('Enter a valid date and time');
  return date.toISOString();
};
const localDateTimeInput = (value: string) => {
  const date = new Date(value);
  const offset = date.getTimezoneOffset() * 60_000;
  return new Date(date.getTime() - offset).toISOString().slice(0, 16);
};
const localDateTimeInputWithSeconds = (value: string) => {
  const date = new Date(value);
  const offset = date.getTimezoneOffset() * 60_000;
  return new Date(date.getTime() - offset).toISOString().slice(0, 19);
};

function downloadBlob(data: BlobDownload, fallback: string) {
  const url = URL.createObjectURL(data.blob);
  const anchor = document.createElement('a');
  anchor.href = url;
  anchor.download = data.filename || fallback;
  anchor.click();
  URL.revokeObjectURL(url);
}

function ModalShell({ title, subtitle, onClose, children, wide = false }: {
  title: string;
  subtitle?: string;
  onClose: () => void;
  children: React.ReactNode;
  wide?: boolean;
}) {
  const titleId = useId();
  const subtitleId = useId();
  // The shared Dialog moves focus in, keeps Tab inside, closes on Escape and
  // returns focus to the control that opened it. The panel itself scrolls,
  // with a sticky header.
  return (
    <Dialog open onOpenChange={(open) => { if (!open) onClose(); }}>
      <DialogContent variant="drawer" aria-labelledby={titleId} aria-describedby={subtitle ? subtitleId : undefined}
        className={`dialog-wide dialog-center-mobile mx-auto max-h-[94dvh] flex-col rounded-2xl shadow-2xl ${wide ? 'max-w-6xl' : 'max-w-3xl'}`}>
        <div className="sticky top-0 z-10 flex items-start justify-between gap-4 border-b border-neutral-200 bg-white px-5 py-4 sm:px-6">
          <div className="min-w-0 flex-1">
            <h2 id={titleId} className="break-words text-xl font-semibold text-neutral-950">{title}</h2>
            {subtitle && <p id={subtitleId} className="mt-1 text-sm text-neutral-500">{subtitle}</p>}
          </div>
          <button type="button" onClick={onClose} className="rounded-lg p-2 text-neutral-400 hover:bg-neutral-100 hover:text-neutral-700" aria-label="Close">
            <X className="h-5 w-5" />
          </button>
        </div>
        <div className="p-5 sm:p-6">{children}</div>
      </DialogContent>
    </Dialog>
  );
}

export function InvoiceCenter() {
  const { user } = useAuth();
  const { activeBook, books, switchBook } = useFinanceBook();
  const { activeCompany, activeOrganizationId, activeOrganizationName, companies, billingCompanyIds } = useCompany();
  const financeReadOnly = isTestWorkspaceCompany(activeCompany);
  const invoiceOrganizationId = activeOrganizationId || user?.organization_id;
  // A customer's payroll client is copied into the draft only when the
  // Payroll client selector offers it, so the two always agree.
  const billableCompanyId = (companyId: number | string | null | undefined) => {
    const value = String(companyId || '');
    return value && companies.some((c) => String(c.id) === value && c.organization_id === invoiceOrganizationId && isBillingClient(c, billingCompanyIds)) ? value : '';
  };
  const [invoices, setInvoices] = useState<Invoice[]>([]);
  const [recipients, setRecipients] = useState<InvoiceRecipient[]>([]);
  const [profiles, setProfiles] = useState<InvoiceBillingProfile[]>([]);
  const [summary, setSummary] = useState<InvoiceReceivablesSummary | null>(null);
  const [recurrences, setRecurrences] = useState<InvoiceRecurrence[]>([]);
  const [sendSchedules, setSendSchedules] = useState<InvoiceSendSchedule[]>([]);
  const [otherOrganization, setOtherOrganization] = useState<{ id: number; name: string } | null>(null);
  const [selected, setSelected] = useState<(Invoice & { manual_delivery_only?: boolean }) | null>(null);
  const [modal, setModal] = useState<Modal>(null);
  const [detailAction, setDetailAction] = useState<DetailAction>(null);
  const [correctingDeliveryId, setCorrectingDeliveryId] = useState<number | null>(null);
  const [draft, setDraft] = useState<DraftForm>(emptyDraft);
  const [editingDraftId, setEditingDraftId] = useState<number | null>(null);
  const [importForm, setImportForm] = useState<ImportForm>(emptyImport);
  const [sendRecipients, setSendRecipients] = useState('');
  const [sendSubject, setSendSubject] = useState('');
  const [sendBody, setSendBody] = useState('');
  // Keyed to its invoice: details can switch to another invoice (create,
  // import) without passing through openDetails, and a stale editor must
  // never show or save one invoice's text under another invoice.
  const [emailEdit, setEmailEdit] = useState<{ invoiceId: number; subject: string; body: string } | null>(null);
  const [recurrenceForm, setRecurrenceForm] = useState({ start_on: '', interval_unit: 'month' as 'week' | 'month', interval_count: '1', startEdited: false });
  const [sendAt, setSendAt] = useState('');
  const [sendMode, setSendMode] = useState<'now' | 'later'>('later');
  const [editingSendScheduleId, setEditingSendScheduleId] = useState<number | null>(null);
  const [statusFilter, setStatusFilter] = useState<'active' | InvoiceStatus | 'archived' | 'all'>('active');
  const [sendFilter, setSendFilter] = useState<'all' | SendState>('all');
  const [businessFilter, setBusinessFilter] = useState<'all' | string>('all');
  const [search, setSearch] = useState('');
  const [loading, setLoading] = useState(true);
  const [scopeLoading, setScopeLoading] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [success, setSuccess] = useState<string | null>(null);
  const [previewUrl, setPreviewUrl] = useState<string | null>(null);
  // Preview is disabled while the PDF loads, so focus has left it by the
  // time the preview opens; return focus to it explicitly on close.
  const previewButtonRef = useRef<HTMLButtonElement>(null);
  const loadSequence = useRef(0);
  const loadedOrganizationId = useRef<number | undefined>(undefined);

  useEffect(() => {
    if (!invoiceOrganizationId || invoiceOrganizationId === user?.organization_id || user?.role !== 'super_admin') return;
    let active = true;
    void organizationsApi.get(invoiceOrganizationId).then((response) => {
      if (active) setOtherOrganization({ id: invoiceOrganizationId, name: response.data.name });
    }).catch(() => {
      if (active) setOtherOrganization(null);
    });
    return () => { active = false; };
  }, [invoiceOrganizationId, user?.organization_id, user?.role]);

  const load = useCallback(async ({ silent = false }: { silent?: boolean } = {}) => {
    const sequence = ++loadSequence.current;
    const billingProfileId = businessFilter === 'all' ? undefined : Number(businessFilter);
    if (loadedOrganizationId.current !== invoiceOrganizationId) {
      loadedOrganizationId.current = invoiceOrganizationId;
      setInvoices([]);
      setRecipients([]);
      setProfiles([]);
      setRecurrences([]);
      setSendSchedules([]);
      setSummary(null);
      setSelected(null);
      setBusy(false);
      setPreviewUrl((current) => {
        if (current) URL.revokeObjectURL(current);
        return null;
      });
      setDraft(emptyDraft());
      setImportForm(emptyImport());
      setEditingDraftId(null);
      setModal(null);
      setDetailAction(null);
      setEditingSendScheduleId(null);
      setSendRecipients('');
      setSendAt('');
      setBusinessFilter('all');
      setLoading(true);
    }
    if (!silent) setLoading(true);
    setError(null);
    try {
      const [invoiceResult, recipientResult, profileResult, summaryResult, recurrenceResult, sendScheduleResult] = await Promise.all([
        invoicesApi.list({ billing_profile_id: billingProfileId }),
        invoiceRecipientsApi.list({ active: true }),
        invoiceBillingProfilesApi.list(),
        invoiceReceivablesApi.summary({ billing_profile_id: billingProfileId }),
        invoiceRecurrencesApi.list(),
        invoiceSendSchedulesApi.list(),
      ]);
      if (sequence !== loadSequence.current) return;
      setInvoices(invoiceResult.invoices);
      setRecipients(recipientResult.invoice_recipients);
      setProfiles(profileResult.invoice_billing_profiles);
      setSummary(summaryResult);
      setRecurrences(recurrenceResult.invoice_recurrences);
      setSendSchedules(sendScheduleResult.invoice_send_schedules);
      const activeProfiles = profileResult.invoice_billing_profiles.filter((profile) => profile.active);
      const defaultProfile = activeProfiles.find((profile) => profile.is_default) || activeProfiles[0];
      setDraft((current) => ({ ...current, invoice_billing_profile_id: current.invoice_billing_profile_id || String(defaultProfile?.id || '') }));
      setImportForm((current) => ({ ...current, invoice_billing_profile_id: current.invoice_billing_profile_id || String(defaultProfile?.id || '') }));
    } catch (loadError) {
      if (sequence === loadSequence.current) {
        setError(loadError instanceof Error ? loadError.message : 'Unable to load the Invoice Center');
      }
    } finally {
      if (sequence === loadSequence.current) setLoading(false);
    }
  }, [businessFilter, invoiceOrganizationId, setError]);

  useEffect(() => {
    let active = true;
    setScopeLoading(true);
    void load({ silent: true }).finally(() => {
      if (active) setScopeLoading(false);
    });
    return () => { active = false; };
  }, [load]);
  useEffect(() => () => { if (previewUrl) URL.revokeObjectURL(previewUrl); }, [previewUrl]);

  const filteredInvoices = useMemo(() => invoices.filter((invoice) => {
    const matchesStatus = statusFilter === 'all'
      || (statusFilter === 'active' && !invoice.archived && !['voided', 'uncollectible'].includes(invoice.status))
      || (statusFilter === 'archived' && invoice.archived)
      || (statusFilter === 'overdue' && invoiceIsOverdue(invoice))
      || invoice.status === statusFilter;
    const needle = search.trim().toLowerCase();
    const matchesSearch = !needle || [invoice.invoice_number, invoice.recipient_name, invoice.billing_profile_name, invoice.customer_reference]
      .some((value) => value?.toLowerCase().includes(needle));
    const matchesSend = sendFilter === 'all' || (invoiceSendState(invoice, sendSchedules) === sendFilter
      && (sendFilter !== 'not_sent' || (invoice.base_status === 'open' && invoice.balance_due > 0)));
    return matchesStatus && matchesSearch && matchesSend;
  }), [invoices, search, statusFilter, sendFilter, sendSchedules]);

  const activeProfiles = useMemo(() => profiles.filter((profile) => profile.active), [profiles]);
  // A continuing sender numbers a draft when it's issued; a yearly sender
  // numbers it when it's saved. Either way the preview can be overtaken.
  const draftProfile = profiles.find((profile) => String(profile.id) === draft.invoice_billing_profile_id);
  const draftNumberPlaceholder = !draftProfile?.next_invoice_number_preview
    ? 'Assigned automatically'
    : draftProfile.numbering_style === 'continuing'
      ? `Next: ${draftProfile.next_invoice_number_preview} (assigned when issued)`
      : draft.invoice_date && !draftProfile.next_invoice_number_preview.includes(`-${draft.invoice_date.slice(0, 4)}-`)
        ? 'Assigned when saved'
        : `Next: ${draftProfile.next_invoice_number_preview} (assigned when saved)`;
  const selectedBusiness = businessFilter === 'all'
    ? null
    : profiles.find((profile) => String(profile.id) === businessFilter) || null;

  const financialActivity = useMemo<FinancialActivity[]>(() => {
    if (!selected) return [];
    const payments: FinancialActivity[] = (selected.payments || []).map((payment) => ({
      kind: 'payment',
      payment,
      activityAt: payment.reversed_at || payment.created_at,
    }));
    const credits: FinancialActivity[] = (selected.credit_notes || []).map((credit) => ({
      kind: 'credit',
      credit,
      activityAt: credit.voided_at || credit.created_at,
    }));
    return [...payments, ...credits].sort((left, right) =>
      new Date(right.activityAt).getTime() - new Date(left.activityAt).getTime()
    );
  }, [selected]);

  const deliveryHistory = useMemo(() => [...(selected?.deliveries || [])].sort((left, right) =>
    new Date(right.created_at).getTime() - new Date(left.created_at).getTime()
  ), [selected]);

  const auditTimeline = useMemo(() => [...(selected?.events || [])].sort((left, right) =>
    new Date(right.created_at).getTime() - new Date(left.created_at).getTime()
  ), [selected]);

  const applyInvoice = (invoice: Invoice) => {
    setSelected(invoice);
    setInvoices((current) => current.map((row) => row.id === invoice.id ? invoice : row));
  };

  const refreshSelected = async (id: number) => {
    const response = await invoicesApi.get(id);
    applyInvoice(response.invoice);
    return response.invoice;
  };

  const openDetails = async (id: number) => {
    setBusy(true);
    setError(null);
    try {
      const invoice = await refreshSelected(id);
      setSelected(invoice);
      setModal('details');
      setDetailAction(null);
      setEditingSendScheduleId(null);
      setEmailEdit(null);
    } catch (requestError) {
      setError(requestError instanceof Error ? requestError.message : 'Unable to open invoice');
    } finally {
      setBusy(false);
    }
  };

  // Tax drafts link to their book as well as their ID. They never appear in the list.
  const [searchParams, setSearchParams] = useSearchParams();
  const { state: locationState } = useLocation();
  const linkedReturn = (locationState as { taxInvoice?: { invoiceId: number; returnId: number } } | null)?.taxInvoice;
  const linkedInvoiceId = Number(searchParams.get('invoice'));
  const linkedBookId = searchParams.has('finance_book_id') ? Number(searchParams.get('finance_book_id')) : null;
  const linkedOrganizationId = searchParams.has('organization_id') ? Number(searchParams.get('organization_id')) : null;
  useEffect(() => {
    if (loading || !Number.isSafeInteger(linkedInvoiceId) || linkedInvoiceId <= 0) return;
    const otherOrganization = linkedOrganizationId !== null && linkedOrganizationId !== invoiceOrganizationId;
    const unavailableBook = otherOrganization || (linkedBookId !== null && !books.some((book) => book.id === linkedBookId));
    if (linkedBookId !== null && !unavailableBook && linkedBookId !== activeBook.id) {
      switchBook(linkedBookId, { remember: false });
      return;
    }
    setSearchParams((current) => {
      const next = new URLSearchParams(current);
      next.delete('invoice');
      next.delete('finance_book_id');
      next.delete('organization_id');
      return next;
    }, { replace: true, state: locationState });
    if (unavailableBook) {
      const organizationName = otherOrganization && companies.find((company) =>
        company.organization_id === linkedOrganizationId && company.organization_name?.trim())?.organization_name;
      setError(organizationName ? `Switch to ${organizationName} to open this invoice.` : 'This invoice belongs to a financial book you can’t open.');
    } else void openDetails(linkedInvoiceId);
    // The URL is cleared after a book is selected, so the invoice opens once.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [loading, linkedInvoiceId, linkedBookId, linkedOrganizationId, invoiceOrganizationId, activeBook.id, books, companies, switchBook, locationState]);

  // Tax bills have their own list, for someone with Tax access who can bill for this organization.
  const mayBillTax = user?.tax_staff === true && user.tax_workspace_active === true && invoiceOrganizationId === user.organization_id
    && user.organization_modules?.includes('org.firm_ops') === true && user.capabilities?.includes('manage_organization') === true;
  const taxBills = useTaxBills(mayBillTax);
  const selectedBill = selected?.manual_delivery_only ? taxBills.bills?.find((bill) => bill.invoice_id === selected.id) : undefined;
  const linkedReturnId = selected && linkedReturn?.invoiceId === selected.id && Number.isSafeInteger(linkedReturn.returnId) && linkedReturn.returnId > 0
    ? linkedReturn.returnId : undefined;
  const selectedReturnId = selected?.manual_delivery_only ? selectedBill?.tax_return?.id ?? linkedReturnId : undefined;
  const openTaxBill = (bill: TaxBill) => {
    if (bill.finance_book_id === activeBook.id) {
      void openDetails(bill.invoice_id);
      return;
    }
    // In another book: the link switches to it first.
    setSearchParams({ invoice: String(bill.invoice_id), finance_book_id: String(bill.finance_book_id) }, {
      replace: true, state: bill.tax_return ? { taxInvoice: { invoiceId: bill.invoice_id, returnId: bill.tax_return.id } } : null,
    });
  };
  /** Copies a tax bill's payments to its return right away. The payment itself is already saved, so a failure here only says so. */
  const copyPaymentsToReturn = async (message: string): Promise<string> => {
    if (!mayBillTax || !selected || !selectedReturnId) return message;
    try {
      await taxPracticeApi.syncInvoicePayment(selectedReturnId, activeBook.id);
      return `${message} The tax return is updated too.`;
    } catch {
      return `${message} The tax return couldn’t be updated: open it and choose Update paid amount.`;
    }
  };

  const run = async (action: () => Promise<string | void>, message: string) => {
    if (financeReadOnly) { setError(financeWriteBlockedMessage); return; }
    setBusy(true);
    setError(null);
    setSuccess(null);
    try {
      const outcome = await action();
      await Promise.all([load({ silent: true }), taxBills.reload()]);
      setSuccess(outcome || message);
    } catch (requestError) {
      setError(requestError instanceof Error ? requestError.message : 'Invoice action failed');
    } finally {
      setBusy(false);
    }
  };

  const editSelectedDraft = () => {
    if (!selected || selected.status !== 'draft') return;
    setEditingDraftId(selected.id);
    setDraft({
      invoice_billing_profile_id: String(selected.invoice_billing_profile_id),
      invoice_recipient_id: String(selected.invoice_recipient_id),
      company_id: String(selected.company_id || ''),
      service_period_start: selected.service_period_start || '',
      service_period_end: selected.service_period_end || '',
      invoice_number: selected.invoice_number.startsWith('DRAFT-') ? '' : selected.invoice_number,
      invoice_date: selected.invoice_date,
      due_date: selected.due_date || '',
      due_date_manual: selected.due_date_manual,
      servicePeriodEdited: selected.service_period_manual ?? !!selected.service_period_start,
      customer_reference: selected.customer_reference || '',
      payment_terms: selected.payment_terms || '',
      notes: selected.notes || '',
      discount_type: selected.discount_type || 'none',
      discount_value: selected.discount_type === 'none' ? '' : String(selected.discount_value ?? ''),
      line_items: (selected.line_items || []).map((line, position) => ({
        ...line,
        localId: `saved-${line.id || position}`,
        position,
      })),
    });
    setModal('new');
  };

  const closeDraftModal = () => {
    setModal(null);
    setEditingDraftId(null);
  };

  const submittedDraftLines = draft.line_items.filter((line) => line.description.trim() && Number(line.quantity) > 0);

  const submitDraft = () => run(async () => {
    if (!draft.invoice_recipient_id) throw new Error('Choose a customer');
    const lines = submittedDraftLines;
    if (!lines.length) throw new Error('Add at least one invoice line');
    if ((draft.service_period_start || draft.service_period_end) && (!draft.service_period_start || !draft.service_period_end || draft.service_period_end < draft.service_period_start)) throw new Error('Enter a valid service period');
    const discountValue = draft.discount_type === 'none' ? 0 : Number(draft.discount_value);
    const subtotal = sumInvoiceLines(lines);
    if (draft.discount_type !== 'none' && draft.discount_value.trim() === '') throw new Error('Enter a discount');
    if (!Number.isFinite(discountValue) || discountValue < 0) throw new Error('Enter a valid discount');
    if (draft.discount_type === 'percent' && discountValue > 100) throw new Error('Percentage discount cannot exceed 100%');
    if (draft.discount_type === 'amount' && discountValue > subtotal) throw new Error('Fixed discount cannot exceed the subtotal');
    const payload = {
      company_id: draft.company_id ? Number(draft.company_id) : null,
      service_period_manual: !!draft.servicePeriodEdited,
      service_period_start: draft.service_period_start || null,
      service_period_end: draft.service_period_end || null,
      invoice_recipient_id: Number(draft.invoice_recipient_id),
      invoice_billing_profile_id: Number(draft.invoice_billing_profile_id),
      invoice_number: draft.invoice_number.trim() || null,
      invoice_date: draft.invoice_date,
      due_date: draft.due_date || null,
      due_date_manual: !!draft.due_date_manual,
      currency: 'USD',
      customer_reference: draft.customer_reference || null,
      payment_terms: draft.payment_terms || null,
      notes: draft.notes || null,
      discount_type: draft.discount_type,
      discount_value: discountValue,
      line_items: lines.map((line, position) => ({ ...line, position })),
    };
    const result = editingDraftId
      ? await invoicesApi.update(editingDraftId, payload)
      : await invoicesApi.create(payload);
    setDraft(emptyDraft());
    setEditingDraftId(null);
    applyInvoice(result.invoice);
    setModal('details');
    setDetailAction(null);
  }, editingDraftId ? 'Draft invoice updated.' : 'Draft invoice created. Review it, then issue it when ready.');

  const submitImport = () => run(async () => {
    if (!importForm.file) throw new Error('Choose the original invoice PDF or image');
    if (!importForm.invoice_number.trim()) throw new Error('Enter the invoice number shown on the original');
    if (importForm.discount_type !== 'none') {
      const subtotal = Number(importForm.subtotal_amount);
      const discount = Number(importForm.discount_value);
      if (!importForm.subtotal_amount.trim() || !Number.isFinite(subtotal) || subtotal <= 0) throw new Error('Enter the original subtotal');
      if (!importForm.discount_value.trim() || !Number.isFinite(discount) || discount < 0) throw new Error('Enter the original discount');
      if (importForm.discount_type === 'percent' && discount > 100) throw new Error('Percentage discount cannot exceed 100%');
      if (importForm.discount_type === 'amount' && discount > subtotal) throw new Error('Fixed discount cannot exceed the subtotal');
      const discountedTotal = roundInvoiceCurrency(subtotal - (importForm.discount_type === 'percent' ? invoicePercentDiscount(subtotal, discount) : discount));
      if (discountedTotal !== roundInvoiceCurrency(Number(importForm.total_amount))) throw new Error('Subtotal minus discount must equal the invoice total');
    }
    const result = await invoicesApi.import({
      file: importForm.file,
      invoice_recipient_id: Number(importForm.invoice_recipient_id),
      invoice_billing_profile_id: Number(importForm.invoice_billing_profile_id),
      invoice_number: importForm.invoice_number,
      invoice_date: importForm.invoice_date,
      due_date: importForm.due_date || undefined,
      total_amount: Number(importForm.total_amount),
      subtotal_amount: importForm.discount_type === 'none' ? undefined : Number(importForm.subtotal_amount),
      discount_type: importForm.discount_type === 'none' ? undefined : importForm.discount_type,
      discount_value: importForm.discount_type === 'none' ? undefined : Number(importForm.discount_value),
      customer_reference: importForm.customer_reference || undefined,
      notes: importForm.notes || undefined,
      delivered_at: importForm.delivered_at ? localTimeToIso(importForm.delivered_at) : undefined,
      delivery_channel: importForm.delivery_channel,
    });
    setImportForm(emptyImport());
    applyInvoice(result.invoice);
    setModal('details');
    setDetailAction(null);
  }, 'External invoice imported with its original file preserved.');

  const issueSelected = () => selected && run(async () => {
    const response = await invoicesApi.issue(selected.id);
    applyInvoice(response.invoice);
  }, 'Invoice issued. Its PDF is saved.');

  const closePreview = (): void => {
    setPreviewUrl((current) => {
      if (current) URL.revokeObjectURL(current);
      return null;
    });
  };

  const previewSelected = async () => {
    if (!selected) return;
    const organizationId = loadedOrganizationId.current;
    setBusy(true);
    try {
      const data = selected.status === 'draft'
        ? await invoicesApi.previewPdf(selected.id)
        : await invoicesApi.downloadArtifact(selected.id, 'inline');
      if (organizationId !== loadedOrganizationId.current) return;
      if (previewUrl) URL.revokeObjectURL(previewUrl);
      setPreviewUrl(URL.createObjectURL(data.blob));
    } catch (requestError) {
      if (organizationId === loadedOrganizationId.current) setError(requestError instanceof Error ? requestError.message : 'Unable to preview invoice');
    } finally {
      if (organizationId === loadedOrganizationId.current) setBusy(false);
    }
  };

  const downloadSelected = async () => {
    if (!selected) return;
    setBusy(true);
    try {
      const data = selected.status === 'draft'
        ? await invoicesApi.generatePdf(selected.id)
        : await invoicesApi.downloadArtifact(selected.id);
      downloadBlob(data, `${displayNumber(selected.invoice_number)}.pdf`);
      await refreshSelected(selected.id);
      await load({ silent: true });
    } catch (requestError) {
      setError(requestError instanceof Error ? requestError.message : 'Unable to download invoice');
    } finally {
      setBusy(false);
    }
  };

  // One key per opened payment form, so sending it again after a lost answer records the money once.
  const paymentKey = useRef(requestKey());
  const openPayment = () => {
    paymentKey.current = requestKey();
    setDetailAction('payment');
  };

  const submitPayment = async (event: React.FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (!selected) return;
    const form = new FormData(event.currentTarget);
    await run(async () => {
      const response = await invoicesApi.recordPayment(selected.id, {
        amount: Number(form.get('amount')),
        received_on: String(form.get('received_on')),
        payment_method: String(form.get('payment_method')),
        reference_number: String(form.get('reference_number') || '') || undefined,
        notes: String(form.get('notes') || '') || undefined,
        request_key: paymentKey.current,
      }).catch(async (requestError: unknown) => {
        const answer = requestError instanceof ApiError ? requestError.data as { code?: string; invoice?: Invoice } | undefined : undefined;
        if (answer?.code === 'payment_already_recorded' && answer.invoice) {
          // An earlier send was saved, and the form was changed since: show what was saved, with the reason beside it.
          applyInvoice(answer.invoice);
          setDetailAction(null);
          await copyPaymentsToReturn('');
          await Promise.all([load({ silent: true }), taxBills.reload()]);
        }
        throw requestError;
      });
      applyInvoice(response.invoice);
      setDetailAction(null);
      // The saved payment speaks, not the form: after a lost answer the two can differ.
      const saved = response.invoice.payments?.find((payment) => payment.id === response.payment_id);
      const amount = saved ? money(saved.amount, response.invoice.currency) : 'The payment';
      const message = `${amount} ${response.repeated ? 'was already recorded' : saved ? 'recorded' : 'is recorded'}.`;
      return selectedReturnId ? copyPaymentsToReturn(message) : `${message} The balance is up to date.`;
    }, 'Payment recorded.');
  };

  // A tax bill that already says it's sent doesn't also ask to be marked as sent.
  const sentBefore = selected?.manual_delivery_only === true && (selected.deliveries?.length ?? 0) > 0;
  const sendLabel = sentBefore ? 'Record another send' : 'Mark as sent (by my own email)';

  const submitDelivery = async (event: React.FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (!selected) return;
    const form = new FormData(event.currentTarget);
    await run(async () => {
      const response = await invoicesApi.recordDelivery(selected.id, {
        channel: String(form.get('channel')),
        recipient: String(form.get('recipient') || '') || undefined,
        delivered_at: form.get('delivered_at') ? localTimeToIso(String(form.get('delivered_at'))) : undefined,
        provider_reference: String(form.get('provider_reference') || '') || undefined,
        notes: String(form.get('notes') || '') || undefined,
      });
      applyInvoice(response.invoice);
      setDetailAction(null);
    }, sentBefore ? 'Send recorded.' : 'Marked as sent.');
  };

  const submitDeliveryCorrection = async (event: React.FormEvent<HTMLFormElement>, deliveryId: number) => {
    event.preventDefault();
    if (!selected) return;
    const form = new FormData(event.currentTarget);
    await run(async () => {
      const response = await invoicesApi.correctDelivery(selected.id, deliveryId, {
        delivered_at: localTimeToIso(String(form.get('delivered_at'))),
        reason: String(form.get('reason')).trim(),
      });
      applyInvoice(response.invoice);
      setCorrectingDeliveryId(null);
    }, 'Delivery time corrected with an audit record.');
  };

  const submitCredit = async (event: React.FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (!selected) return;
    const form = new FormData(event.currentTarget);
    await run(async () => {
      const response = await invoicesApi.issueCredit(selected.id, {
        amount: Number(form.get('amount')),
        issue_date: String(form.get('issue_date')),
        reason: String(form.get('reason')),
      });
      applyInvoice(response.invoice);
      setDetailAction(null);
    }, 'Credit note issued and applied to the balance.');
  };

  const [invoiceReasonAction, setInvoiceReasonAction] = useState<ActionReason | null>(null);
  useEffect(() => {
    setInvoiceReasonAction(null);
  }, [selected?.id, financeReadOnly]);

  const openInvoiceAction = (kind: 'payment' | 'credit', id: number) => {
    if (!selected || financeReadOnly || busy) return;
    const reversing = kind === 'payment';
    setInvoiceReasonAction({
      title: reversing ? 'Reverse payment?' : 'Void credit note?',
      description: reversing
        ? 'The payment will no longer count toward this invoice. The amount due may go up. The original payment stays in the invoice history.'
        : 'The credit will no longer reduce the amount due. The original credit note stays in the invoice history.',
      actionLabel: reversing ? 'Reverse payment' : 'Void credit note',
      focusFallback: () => document.getElementById('invoice-payments-and-credits'),
      submit: async (reason) => {
        setBusy(true);
        setError(null);
        setSuccess(null);
        try {
          const response = reversing
            ? await invoicesApi.reversePayment(selected.id, id, reason)
            : await invoicesApi.voidCredit(selected.id, id, reason);
          applyInvoice(response.invoice);
          const reversed = 'Payment reversed; the original record remains in history.';
          const message = reversing ? await copyPaymentsToReturn(reversed) : 'Credit note voided; its history remains intact.';
          await Promise.all([load({ silent: true }), taxBills.reload()]);
          setSuccess(message);
        } finally {
          setBusy(false);
        }
      },
    });
  };

  const changeLifecycle = async (status: 'voided' | 'uncollectible' | 'archived' | 'restored') => {
    if (!selected) return;
    if (status === 'voided' || status === 'uncollectible') { setDetailAction(status); return; }
    await run(async () => {
      const response = await invoicesApi.updateStatus(selected.id, status);
      applyInvoice(response.invoice);
    }, status === 'archived' ? 'Invoice archived.' : status === 'restored' ? 'Invoice restored.' : `Invoice marked ${status}.`);
  };

  const submitRecurrence = (event: React.FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (!selected) return;
    const values = new FormData(event.currentTarget);
    void run(async () => {
      await invoiceRecurrencesApi.create({
        source_invoice_id: selected.id,
        start_on: String(values.get('start_on')),
        ends_on: String(values.get('ends_on') || '') || null,
        interval_unit: String(values.get('interval_unit')) as 'week' | 'month',
        interval_count: Number(values.get('interval_count')),
        ...(values.has('due_after_days') ? { due_after_days: Number(values.get('due_after_days')) } : {}),
      });
      setDetailAction(null);
    }, 'Recurring schedule created. Each occurrence becomes a draft for review and issue.');
  };

  const updateRecurrence = (recurrence: InvoiceRecurrence) => {
    void run(async () => {
      await invoiceRecurrencesApi.update(recurrence.id, !recurrence.active);
    }, recurrence.active ? 'Recurring schedule paused.' : 'Recurring schedule resumed.');
  };

  const openRecurrence = (): void => {
    if (!selected) return;
    setRecurrenceForm({ start_on: nextRecurrenceStart(selected, 'month', 1, dateOnly()), interval_unit: 'month', interval_count: '1', startEdited: false });
    setDetailAction('recurrence');
  };

  // Until the date is picked by hand, the first date follows the interval:
  // the period after the source invoice's.
  const changeRecurrenceInterval = (change: Partial<{ interval_unit: 'week' | 'month'; interval_count: string }>): void => {
    setRecurrenceForm((current) => {
      const next = { ...current, ...change };
      const count = Math.max(1, Math.trunc(Number(next.interval_count)) || 1);
      return selected && !current.startEdited ? { ...next, start_on: nextRecurrenceStart(selected, next.interval_unit, count, dateOnly()) } : next;
    });
  };

  // The panel starts from what would be sent: the schedule's reviewed text,
  // else the invoice's email (saved text or the default).
  const fillSendEmail = (schedule?: InvoiceSendSchedule): void => {
    setSendSubject(schedule?.subject || selected?.email?.subject || '');
    setSendBody(schedule?.body || selected?.email?.body || '');
  };

  const openScheduleEmail = (schedule?: InvoiceSendSchedule) => {
    setSendMode('later');
    setEditingSendScheduleId(schedule?.id || null);
    setSendRecipients(schedule?.recipients.join(', ') || selected?.invoice_recipient?.email || '');
    setSendAt(schedule ? localDateTimeInput(schedule.send_at) : '');
    fillSendEmail(schedule);
    setDetailAction('schedule_email');
  };

  const openSendNow = () => {
    setSendMode('now');
    setEditingSendScheduleId(null);
    setSendRecipients(selected?.invoice_recipient?.email || '');
    setSendAt('');
    fillSendEmail();
    setDetailAction('schedule_email');
  };

  const saveInvoiceEmail = (reset = false): void => {
    if (!selected || !emailEdit || emailEdit.invoiceId !== selected.id) return;
    const subject = reset ? '' : emailEdit.subject.trim();
    const body = reset ? '' : emailEdit.body.trim();
    void run(async () => {
      // Text matching the default is saved blank so it keeps following the
      // invoice (number, balance) instead of freezing today's wording.
      const response = await invoicesApi.updateEmail(selected.id, {
        email_subject: subject === selected.email?.default_subject ? '' : subject,
        email_body: body === selected.email?.default_body.trim() ? '' : body,
      });
      applyInvoice(response.invoice);
      setEmailEdit(null);
    }, reset ? 'Email set back to the default.' : 'Invoice email saved. The issued PDF is unchanged.');
  };

  const submitScheduledEmail = (event: React.FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (!selected) return;
    const recipients = [...new Set(sendRecipients.split(/[;,\n]/).map((value) => value.trim()).filter(Boolean))];
    if (!recipients.length || recipients.length > 10) {
      setError('Enter 1 to 10 recipient email addresses');
      return;
    }
    const at = sendMode === 'later' ? new Date(sendAt) : null;
    if (sendMode === 'later' && (!at || !Number.isFinite(at.getTime()) || at.getTime() <= Date.now())) {
      setError('Choose a future send time');
      return;
    }
    const subject = sendSubject.trim();
    const body = sendBody.trim();
    if (!subject || !body) {
      setError('Enter a subject and a message for the email');
      return;
    }
    // The text reviewed here is what is sent.
    const content = { subject, body };
    void run(async () => {
      if (editingSendScheduleId) {
        await invoiceSendSchedulesApi.update(editingSendScheduleId, { recipients, send_at: at!.toISOString(), ...content });
      } else {
        await invoiceSendSchedulesApi.create(sendMode === 'now'
          ? { invoice_id: selected.id, recipients, send_now: true, ...content }
          : { invoice_id: selected.id, recipients, send_at: at!.toISOString(), ...content });
      }
      setDetailAction(null);
      setEditingSendScheduleId(null);
    }, editingSendScheduleId ? 'Scheduled email updated.' : sendMode === 'now'
      ? 'Send request saved. Check email status for provider acceptance or a failure.'
      : 'Invoice email scheduled. A provider acceptance will be recorded when it sends.');
  };

  const cancelScheduledEmail = (schedule: InvoiceSendSchedule) => {
    void run(async () => {
      await invoiceSendSchedulesApi.update(schedule.id, { cancel: true });
      if (editingSendScheduleId === schedule.id) {
        setDetailAction(null);
        setEditingSendScheduleId(null);
      }
    }, 'Scheduled email cancelled.');
  };

  const retryScheduledEmail = (schedule: InvoiceSendSchedule) => {
    void run(async () => {
      await invoiceSendSchedulesApi.update(schedule.id, { retry: true });
    }, 'Email retry queued with the same provider idempotency key. Check provider delivery before retrying an interrupted send.');
  };

  const selectedSendSchedules = selected ? sendSchedules.filter((schedule) => schedule.invoice_id === selected.id) : [];
  const activeRecurrences = recurrences.filter((recurrence) => recurrence.active);
  const invoiceOrganizationName = activeOrganizationName || (!invoiceOrganizationId
    ? 'Organization-wide finance'
    : invoiceOrganizationId === user?.organization_id
      ? user?.organization_name || `Organization #${invoiceOrganizationId}`
      : otherOrganization?.id === invoiceOrganizationId ? otherOrganization.name : `Organization #${invoiceOrganizationId}`);

  const invoiceSubtotal = sumInvoiceLines(submittedDraftLines);
  const discountInput = Number(draft.discount_value || 0);
  const invoiceDiscount = draft.discount_type === 'none' || !Number.isFinite(discountInput)
    ? 0
    : draft.discount_type === 'percent'
      ? invoicePercentDiscount(invoiceSubtotal, discountInput)
      : discountInput;
  const invoiceTotal = Math.max(0, roundInvoiceCurrency(invoiceSubtotal - invoiceDiscount));

  return (
    <div className="space-y-6">
      {invoiceReasonAction && !financeReadOnly && <ActionReasonDialog action={invoiceReasonAction} onClose={() => setInvoiceReasonAction(null)} />}
      <Header
        title="Invoices"
        description="Create invoices, preserve outside invoices, and track each book's receivables from issue through payment."
        contextLabel="Organization"
        contextValue={invoiceOrganizationName || 'Organization-wide finance'}
        actions={(
          <div className="flex flex-wrap gap-2">
            {/* New invoice opens the one-page invoice; the assistant is a named second choice. */}
            <ButtonLink to="/tools/invoices/new" state={{ fresh: true }} disabled={financeReadOnly || loading || scopeLoading}><Plus className="mr-1.5 h-4 w-4" />New invoice</ButtonLink>
            <Link to="/tools/invoices/assistant#billing-profiles" className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white/80 px-4 py-2.5 text-sm font-semibold text-neutral-700 transition hover:border-primary-300 hover:bg-primary-50 hover:text-primary-800"><Building2 className="mr-1.5 h-4 w-4" />Senders & logos</Link>
            <Link to="/tools/invoices/assistant" className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white/80 px-4 py-2.5 text-sm font-semibold text-neutral-700 transition hover:border-primary-300 hover:bg-primary-50 hover:text-primary-800"><Bot className="mr-1.5 h-4 w-4" />Write one with the AI assistant</Link>
            <Button variant="outline" disabled={financeReadOnly} onClick={() => setModal('import')}><Import className="mr-1.5 h-4 w-4" />Import invoice</Button>
          </div>
        )}
      />

      {/* Content gets the header's side gutter (px-4 / sm:px-6 / lg:px-8). */}
      <div className="space-y-6 px-4 pb-8 sm:px-6 lg:px-8">
      <FinanceBookSelector disabled={busy || scopeLoading} />

      <div className="flex flex-col gap-4 rounded-2xl border border-primary-100 bg-gradient-to-r from-primary-50/80 to-white p-4 sm:flex-row sm:items-center sm:justify-between sm:px-5">
        <div className="flex items-start gap-3">
          <div className="rounded-xl bg-white p-2.5 text-primary-700 shadow-sm"><Building2 className="h-5 w-5" /></div>
          <div>
            <p className="font-semibold text-neutral-950">Organization: {invoiceOrganizationName}</p>
            <p className="mt-1 max-w-2xl text-sm leading-5 text-neutral-600">
              {activeCompany ? `Payroll client: ${activeCompany.name}. ` : ''}New invoices and customers belong to the {activeBook.name} book. Changing the payroll client does not change this book. The From business sets the invoice sender.
            </p>
          </div>
        </div>
        <label className="min-w-64 text-sm font-medium text-neutral-700">
          Invoice business
          <div className="relative mt-1">
            <select
              value={businessFilter}
              onChange={(event) => setBusinessFilter(event.target.value)}
              disabled={scopeLoading}
              className="h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 pr-9 text-sm font-semibold text-neutral-900 disabled:opacity-70"
            >
              <option value="all">All invoice businesses</option>
              {profiles.map((profile) => (
                <option key={profile.id} value={profile.id}>{profile.name}{profile.active ? '' : ' (archived)'}</option>
              ))}
            </select>
            {scopeLoading && <Loader2 className="absolute right-3 top-1/2 h-4 w-4 -translate-y-1/2 animate-spin text-primary-600" />}
          </div>
        </label>
      </div>

      {(error || success) && (
        <ActionFeedback retryKey={errorFeedbackAttempt} tone={error ? "error" : "success"} message={error || success || ""} />
      )}

      {mayBillTax && <TaxBillsCard state={taxBills} disabled={busy || scopeLoading} onOpen={openTaxBill} />}

      <div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-4">
        {[
          { label: 'Billed service fees', value: money(summary?.totals.billed_service_fees), detail: 'Excludes pass-throughs; net of discounts', icon: ReceiptText, tone: 'text-green-700 bg-green-50' },
          { label: 'Outstanding', value: money(summary?.totals.outstanding), detail: `${summary?.totals.open_count || 0} open invoices`, icon: WalletCards, tone: 'text-blue-700 bg-blue-50' },
          { label: 'Overdue', value: money(summary?.totals.overdue), detail: `${summary?.totals.overdue_count || 0} need attention`, icon: CalendarClock, tone: 'text-amber-700 bg-amber-50' },
          { label: 'Payments recorded', value: money(summary?.totals.paid), detail: 'All non-reversed payments', icon: CircleDollarSign, tone: 'text-green-700 bg-green-50' },
          { label: 'Drafts', value: String(summary?.totals.draft_count || 0), detail: 'Not yet official', icon: FilePlus2, tone: 'text-violet-700 bg-violet-50' },
        ].map(({ label, value, detail, icon: Icon, tone }) => (
          <Card key={label}><CardContent className="flex items-start justify-between gap-4 p-5">
            <div><p className="text-sm font-medium text-neutral-500">{label}</p><p className="mt-2 text-2xl font-semibold text-neutral-950">{value}</p><p className="mt-1 text-xs text-neutral-500">{detail}</p></div>
            <div className={`rounded-xl p-2.5 ${tone}`}><Icon className="h-5 w-5" /></div>
          </CardContent></Card>
        ))}
      </div>

      <Card>
        <CardContent className="p-5">
          <div className="flex flex-wrap items-start justify-between gap-3">
            <div>
              <h2 className="flex items-center gap-2 font-semibold text-neutral-950"><CalendarClock className="h-4 w-4 text-primary-700" />Recurring invoices</h2>
              <p className="mt-1 text-sm text-neutral-600">{activeRecurrences.length} active in this book. Each occurrence creates a draft for review; it is not sent automatically.</p>
            </div>
            <span className="rounded-full bg-primary-50 px-3 py-1 text-xs font-semibold text-primary-800">Book schedules</span>
          </div>
          {recurrences.length ? <div className="mt-4 divide-y divide-neutral-100 rounded-xl border border-neutral-200">
            {[...recurrences].sort((a, b) => Number(b.active) - Number(a.active) || a.next_on.localeCompare(b.next_on)).map((recurrence) => {
              const source = invoices.find((invoice) => invoice.id === recurrence.source_invoice_id);
              return <div key={recurrence.id} className="flex flex-wrap items-center justify-between gap-3 px-4 py-3 text-sm">
                <div>
                  <button type="button" onClick={() => openDetails(recurrence.source_invoice_id)} className="font-semibold text-neutral-900 underline-offset-2 hover:text-primary-700 hover:underline">{source?.invoice_number || `Invoice #${recurrence.source_invoice_id}`}</button>
                  <p className="mt-0.5 text-neutral-500">Every {recurrence.interval_count > 1 ? `${recurrence.interval_count} ` : ''}{recurrence.interval_unit}{recurrence.interval_count > 1 ? 's' : ''} · Next {formatDate(recurrence.next_on)} · {recurrence.due_terms ? `Due per customer terms (${recurrence.due_terms.payment_terms})` : `Due ${recurrence.due_after_days} days after invoice date`}{recurrence.ends_on ? ` · Ends ${formatDate(recurrence.ends_on)}` : ''}</p>
                </div>
                <div className="flex items-center gap-2"><Badge className={recurrence.active ? 'bg-emerald-50 text-emerald-800' : 'bg-neutral-100 text-neutral-600'}>{recurrence.active ? 'Active' : 'Paused'}</Badge><Button variant="outline" size="sm" onClick={() => updateRecurrence(recurrence)} disabled={busy || financeReadOnly}>{recurrence.active ? <Pause className="mr-1 h-3.5 w-3.5" /> : <RotateCcw className="mr-1 h-3.5 w-3.5" />}{recurrence.active ? 'Pause' : 'Resume'}</Button></div>
              </div>;
            })}
          </div> : <p className="mt-4 rounded-xl border border-dashed border-neutral-200 p-4 text-sm text-neutral-500">No recurring schedules yet. Open an issued native invoice to create one.</p>}
        </CardContent>
      </Card>

      <div className="grid gap-6 xl:grid-cols-[minmax(0,1fr)_360px]">
        <Card>
          <CardContent className="p-0">
            <div className="flex flex-col gap-3 border-b border-neutral-200 p-4 sm:flex-row sm:items-center sm:justify-between">
              <div><h2 className="font-semibold text-neutral-950">Invoices</h2><p className="text-sm text-neutral-500">{selectedBusiness ? `Issued by ${selectedBusiness.name}` : 'All senders in this book'}</p></div>
              <div className="flex flex-col gap-2 sm:flex-row">
                <div className="relative"><Search className="absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" /><Input aria-label="Search invoices" value={search} onChange={(event) => setSearch(event.target.value)} placeholder="Search number or customer" className="pl-9 sm:w-64" /></div>
                <select aria-label="Filter invoices by status" value={statusFilter} onChange={(event) => setStatusFilter(event.target.value as typeof statusFilter)} className={controlClassName('sm:w-auto')}>
                  <option value="active">Active</option><option value="draft">Draft</option><option value="open">Open</option><option value="overdue">Overdue</option><option value="partially_paid">Partially paid</option><option value="paid">Paid</option><option value="voided">Voided</option><option value="uncollectible">Uncollectible</option><option value="archived">Archived</option><option value="all">All</option>
                </select>
                <select aria-label="Filter invoices by email status" value={sendFilter} onChange={(event) => setSendFilter(event.target.value as typeof sendFilter)} className={controlClassName('sm:w-auto')}>
                  <option value="all">All email statuses</option><option value="not_sent">Needs sending</option><option value="scheduled">Email pending</option><option value="failed">Send failed</option><option value="provider_accepted">Provider accepted</option><option value="recorded_delivery">Delivery recorded</option>
                </select>
              </div>
            </div>
            {loading ? (
              <div className="flex min-h-64 items-center justify-center text-neutral-500"><Loader2 className="mr-2 h-5 w-5 animate-spin" />Loading invoices</div>
            ) : filteredInvoices.length === 0 ? (
              <div className="flex min-h-64 flex-col items-center justify-center p-8 text-center"><ReceiptText className="h-10 w-10 text-neutral-300" /><h3 className="mt-3 font-semibold text-neutral-900">No invoices in this view</h3><p className="mt-1 max-w-sm text-sm text-neutral-500">Create a new invoice here or import one that was made outside Cornerstone.</p>{(taxBills.bills?.length ?? 0) > 0 && <p className="mt-2 max-w-sm text-sm font-medium text-neutral-700"><a href="#tax-bills-title" className="text-primary-800 underline underline-offset-4">Tax bills are in their own list above.</a></p>}</div>
            ) : (
              <div className="divide-y divide-neutral-100">
                {filteredInvoices.map((invoice) => (
                  <button key={invoice.id} type="button" onClick={() => openDetails(invoice.id)} className="grid w-full gap-3 px-4 py-4 text-left transition-colors hover:bg-neutral-50 sm:grid-cols-[minmax(0,1fr)_130px_130px_28px] sm:items-center">
                    <div className="min-w-0"><div className="flex flex-wrap items-center gap-2"><span className="font-semibold text-neutral-950">{displayNumber(invoice.invoice_number)}</span><Badge className={statusStyles[invoice.status]}>{statusLabel(invoice.status)}</Badge>{(invoice.base_status === 'open' && invoice.balance_due > 0 || invoiceSendState(invoice, sendSchedules) !== 'not_sent') && <Badge className={sendStateStyle[invoiceSendState(invoice, sendSchedules)]}>{sendStateLabel[invoiceSendState(invoice, sendSchedules)]}</Badge>}{invoice.origin === 'imported' && <Badge className="bg-sky-50 text-sky-700">Imported</Badge>}{invoice.archived && <Badge className="bg-neutral-200 text-neutral-700">Archived</Badge>}</div><p className="mt-1 truncate text-sm text-neutral-600">{invoice.recipient_name}</p><p className="mt-0.5 text-xs text-neutral-400">From {invoice.billing_profile_name || 'Invoice business'} · Invoice {formatDate(invoice.invoice_date)} · Due {formatDate(invoice.due_date)}</p></div>
                    <div><p className="text-xs uppercase tracking-wide text-neutral-400">Balance</p><p className={`font-semibold ${invoice.status === 'overdue' ? 'text-amber-700' : 'text-neutral-900'}`}>{money(invoice.balance_due, invoice.currency)}</p></div>
                    <div><p className="text-xs uppercase tracking-wide text-neutral-400">Invoice total</p><p className="font-medium text-neutral-700">{money(invoice.total_amount, invoice.currency)}</p></div>
                    <Eye className="h-4 w-4 text-neutral-400" />
                  </button>
                ))}
              </div>
            )}
          </CardContent>
        </Card>

        <div className="space-y-6">
          <Card><CardContent className="p-5"><h2 className="font-semibold text-neutral-950">Receivables aging</h2><p className="mt-1 text-sm text-neutral-500">What remains unpaid as of today</p><div className="mt-5 space-y-3">
            {[
              ['Current', summary?.aging.current], ['1–30 days', summary?.aging.days_1_30], ['31–60 days', summary?.aging.days_31_60], ['61–90 days', summary?.aging.days_61_90], ['91+ days', summary?.aging.days_91_plus],
            ].map(([label, value]) => <div key={String(label)} className="flex items-center justify-between border-b border-neutral-100 pb-2 text-sm last:border-0"><span className="text-neutral-600">{label}</span><span className="font-semibold text-neutral-900">{money(Number(value || 0))}</span></div>)}
          </div></CardContent></Card>
          <Card><CardContent className="p-5"><h2 className="font-semibold text-neutral-950">Customer balances</h2><p className="mt-1 text-sm text-neutral-500">Open receivables by customer</p><div className="mt-4 space-y-2">
            {(summary?.by_recipient || []).slice(0, 8).map((row) => <div key={row.recipient_id} className="rounded-xl border border-neutral-200 p-3"><div className="flex items-center justify-between gap-3"><div className="min-w-0"><p className="truncate text-sm font-medium text-neutral-900">{row.recipient_name}</p><p className="text-xs text-neutral-500">{row.invoice_count} invoice{row.invoice_count === 1 ? '' : 's'} · oldest due {formatDate(row.oldest_due_date)}</p></div><span className="shrink-0 text-sm font-semibold">{money(row.outstanding)}</span></div></div>)}
            {!summary?.by_recipient.length && <p className="py-4 text-sm text-neutral-500">No outstanding customer balances.</p>}
          </div></CardContent></Card>
        </div>
      </div>

      </div>

      {modal === 'new' && <ModalShell title={editingDraftId ? "Edit draft invoice" : "New invoice"} subtitle="Save a draft first. Issuing it freezes the financial details and preserves the exact PDF." onClose={closeDraftModal} wide>
        <div className="grid gap-6 lg:grid-cols-[minmax(0,1fr)_280px]">
          <div className="space-y-5">
            <div className="grid gap-4 sm:grid-cols-2">
              <label className="text-sm font-medium">From<select value={draft.invoice_billing_profile_id} onChange={(e) => { const continuing = profiles.find((p) => String(p.id) === e.target.value)?.numbering_style === 'continuing'; setDraft({ ...draft, invoice_billing_profile_id: e.target.value, ...(!draft.servicePeriodEdited ? continuing && draft.invoice_date ? serviceMonth(draft.invoice_date) : { service_period_start: '', service_period_end: '' } : {}) }); }} className={controlClassName('mt-1')}><option value="">Choose billing profile</option>{activeProfiles.map((profile) => <option key={profile.id} value={profile.id}>{profile.name}</option>)}</select></label>
              <label className="text-sm font-medium">Bill to<select value={draft.invoice_recipient_id} onChange={(e) => { const customer = recipients.find((r) => String(r.id) === e.target.value); setDraft(withDueDate(customerDefaults({ ...draft, invoice_recipient_id: e.target.value, company_id: !draft.company_id || draft.company_id === String(recipients.find((r) => String(r.id) === draft.invoice_recipient_id)?.company_id || '') ? billableCompanyId(customer?.company_id) : draft.company_id }, customer))); }} className={controlClassName('mt-1')}><option value="">Choose customer</option>{recipients.map((recipient) => <option key={recipient.id} value={recipient.id}>{recipient.name}</option>)}</select></label>
              <label className="text-sm font-medium">Payroll client (optional)<select className={controlClassName('mt-1')} value={draft.company_id} onChange={(e) => setDraft({ ...draft, company_id: e.target.value })}><option value="">Unallocated</option>{companies.filter((c) => c.organization_id === invoiceOrganizationId && isBillingClient(c, billingCompanyIds)).map((c) => <option key={c.id} value={c.id}>{c.name}</option>)}</select></label>
              <label className="text-sm font-medium">Service month<Input className="mt-1" type="month" value={draft.service_period_start.slice(0, 7)} onChange={(e) => { if (e.target.value) setDraft({ ...withPeriod(draft, serviceMonth(`${e.target.value}-01`).service_period_start, serviceMonth(`${e.target.value}-01`).service_period_end), servicePeriodEdited: true }); }} /></label>
              <label className="text-sm font-medium">Service period start<Input className="mt-1" type="date" value={draft.service_period_start} onChange={(e) => setDraft({ ...withPeriod(draft, e.target.value, draft.service_period_end), servicePeriodEdited: true })} /></label>
              <label className="text-sm font-medium">Service period end<Input className="mt-1" type="date" value={draft.service_period_end} onChange={(e) => setDraft({ ...draft, service_period_end: e.target.value, servicePeriodEdited: true })} /></label>
              <label className="text-sm font-medium">Invoice number <span className="font-normal text-neutral-400">(automatic if blank)</span><Input className="mt-1" value={draft.invoice_number} onChange={(e) => setDraft({ ...draft, invoice_number: e.target.value })} placeholder={draftNumberPlaceholder} /></label>
              <label className="text-sm font-medium">Customer reference<Input className="mt-1" value={draft.customer_reference} onChange={(e) => setDraft({ ...draft, customer_reference: e.target.value })} placeholder="PO number or project" /></label>
              <label className="text-sm font-medium">Invoice date<Input className="mt-1" type="date" value={draft.invoice_date} onChange={(e) => setDraft(withDueDate({ ...(!draft.servicePeriodEdited && e.target.value && profiles.find((p) => String(p.id) === draft.invoice_billing_profile_id)?.numbering_style === 'continuing' ? withPeriod(draft, serviceMonth(e.target.value).service_period_start, serviceMonth(e.target.value).service_period_end) : draft), invoice_date: e.target.value }))} /></label>
              <label className="text-sm font-medium">Due date<Input className="mt-1" type="date" value={draft.due_date} onChange={(e) => setDraft({ ...draft, due_date: e.target.value, due_date_manual: !!e.target.value })} /></label>
            </div>
            <label className="block text-sm font-medium">Saved service<select className={controlClassName('mt-1')} value="" onChange={(e) => { const service = profiles.find((p) => String(p.id) === draft.invoice_billing_profile_id)?.service_catalog?.[Number(e.target.value)]; if (!service) return; const customer = recipients.find((r) => String(r.id) === draft.invoice_recipient_id); const takesMonthlyFee = service.line_kind === 'service_fee' && !draft.line_items.some((l) => l.description.trim() && (l.line_kind || 'service_fee') === 'service_fee'); const line = { ...newLine(), line_kind: service.line_kind, customerDefaultRate: takesMonthlyFee, item_name: service.name, description_template: service.description_template, description: expandDescription(service.description_template, draft.service_period_start || draft.invoice_date), rate: takesMonthlyFee ? customer?.default_rate || 0 : 0 }; setDraft({ ...draft, line_items: [...draft.line_items.filter((l) => l.description.trim()), line] }); }}><option value="">Choose a saved service</option>{profiles.find((p) => String(p.id) === draft.invoice_billing_profile_id)?.service_catalog?.map((service, index) => <option key={index} value={index}>{service.name}</option>)}</select></label>
            <div><div className="mb-2 flex items-center justify-between"><h3 className="text-sm font-semibold">Line items</h3><Button type="button" size="sm" variant="outline" onClick={() => setDraft({ ...draft, line_items: [...draft.line_items, { ...newLine(), position: draft.line_items.length }] })}><Plus className="mr-1 h-3.5 w-3.5" />Add line</Button></div><div className="@container space-y-2">
              {draft.line_items.map((line, index) => <div key={line.localId} className={LINE_ROW}>
                <label className={`${LINE_LABEL} col-span-2 @2xl:col-span-1 @2xl:col-start-1 @2xl:row-span-2 @2xl:row-start-1`}>Product or service<Input aria-label={`Line ${index + 1} product or service`} value={line.item_name || ''} onChange={(e) => setDraft({ ...draft, line_items: draft.line_items.map((item) => item.localId === line.localId ? { ...item, item_name: e.target.value } : item) })} /></label>
                <label className={`${LINE_LABEL} col-span-2 @2xl:col-span-1 @2xl:col-start-1 @2xl:row-span-2 @2xl:row-start-3 @2xl:mt-1.5`}>Line kind (internal)<select aria-label={`Line ${index + 1} kind`} className={controlClassName()} value={line.line_kind || 'service_fee'} onChange={(e) => setDraft({ ...draft, line_items: draft.line_items.map((item) => item.localId === line.localId ? { ...item, line_kind: e.target.value as 'service_fee' | 'reimbursement', customerDefaultRate: e.target.value === 'reimbursement' ? false : item.customerDefaultRate } : item) })}><option value="service_fee">Service fee</option><option value="reimbursement">Reimbursement</option></select></label>
                <label className={`${LINE_LABEL} col-span-2 @2xl:col-span-1 @2xl:col-start-2 @2xl:row-span-4 @2xl:row-start-1`}>Description
                <Input value={line.description} onChange={(e) => setDraft({ ...draft, line_items: draft.line_items.map((item) => item.localId === line.localId ? { ...item, description: e.target.value } : item) })} placeholder="Description" aria-label={`Line ${index + 1} description`} />
                {((line.description_template?.includes('{month}') && line.description !== expandDescription(line.description_template, draft.service_period_start || draft.invoice_date)) || (line.reimbursement_review_required && !line.rate)) && <span className="flex flex-col gap-1.5 @2xl:row-span-2">
                {line.description_template?.includes('{month}') && line.description !== expandDescription(line.description_template, draft.service_period_start || draft.invoice_date) && <span role="status" className="block text-xs font-normal text-amber-800">Description was edited. Check that it covers {monthLabel(draft.service_period_start || draft.invoice_date)}.</span>}
                {line.reimbursement_review_required && !line.rate && <span role="status" className="block text-xs font-normal text-amber-800">Set this month's amount or remove this line before issuing.</span>}</span>}</label>
                <label className={`${LINE_LABEL} @2xl:col-start-3 @2xl:row-span-2 @2xl:row-start-1`}>Quantity<NumericInput min={0} value={line.quantity} notifyEmptyOnChange onValueChange={(quantity) => setDraft({ ...draft, line_items: draft.line_items.map((item) => item.localId === line.localId ? { ...item, quantity: quantity ?? 0 } : item) })} aria-label="Quantity" /></label>
                <label className={`${LINE_LABEL} @2xl:col-start-4 @2xl:row-span-2 @2xl:row-start-1`}>Rate (USD)<NumericInput min={0} value={line.rate} notifyEmptyOnChange onValueChange={(rate) => setDraft({ ...draft, line_items: draft.line_items.map((item) => item.localId === line.localId ? { ...item, rate: rate ?? 0, customerDefaultRate: false } : item) })} aria-label="Rate" /></label>
                <button type="button" onClick={() => setDraft({ ...draft, line_items: draft.line_items.filter((item) => item.localId !== line.localId) })} className={`col-span-2 inline-flex items-center justify-center gap-1.5 justify-self-end rounded-full px-3 text-sm font-medium text-neutral-500 hover:bg-red-50 hover:text-red-600 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 ${CONTROL_HEIGHT} @2xl:col-span-1 @2xl:col-start-5 @2xl:row-start-2 @2xl:self-start ${LINE_REMOVE_ICON_SIZE}`} aria-label={`Remove line ${index + 1}`}><X className="h-4 w-4" aria-hidden="true" /><span className="@2xl:sr-only">Remove</span></button>
              </div>)}
            </div></div>
            <div className="rounded-xl border border-neutral-200 bg-white p-4">
              <h3 className="text-sm font-semibold text-neutral-900">Discount</h3>
              <p className="mt-1 text-xs text-neutral-500">Applied to the invoice subtotal before it is issued.</p>
              <div className="mt-3 grid gap-3 sm:grid-cols-2">
                <label className="text-sm font-medium">Type
                  <select value={draft.discount_type} onChange={(event) => setDraft({ ...draft, discount_type: event.target.value as InvoiceDiscountType, discount_value: '' })} className={controlClassName('mt-1')}>
                    <option value="none">No discount</option>
                    <option value="percent">Percentage</option>
                    <option value="amount">Fixed amount</option>
                  </select>
                </label>
                {draft.discount_type !== 'none' && <label className="text-sm font-medium">{draft.discount_type === 'percent' ? 'Percent off' : 'Amount off'}
                  <Input className="mt-1" type="number" min="0" max={draft.discount_type === 'percent' ? 100 : Math.max(0, invoiceSubtotal)} step="0.01" value={draft.discount_value} onChange={(event) => setDraft({ ...draft, discount_value: event.target.value })} placeholder="0.00" />
                </label>}
              </div>
            </div>
            <div className="grid gap-4 sm:grid-cols-2"><label className="text-sm font-medium">Payment terms<Textarea className="mt-1" value={draft.payment_terms} onChange={(e) => setDraft(withDueDate({ ...draft, payment_terms: e.target.value, customerDefaultTerms: false }))} rows={3} /></label><label className="text-sm font-medium">Notes<Textarea className="mt-1" value={draft.notes} onChange={(e) => setDraft({ ...draft, notes: e.target.value })} rows={3} /></label></div>
          </div>
          <div className="rounded-2xl border border-neutral-200 bg-neutral-50 p-5">
            <p className="text-sm font-medium text-neutral-500">Draft total</p>
            <p className="mt-2 text-3xl font-semibold">{money(invoiceTotal)}</p>
            <dl className="mt-4 space-y-2 border-t border-neutral-200 pt-4 text-sm">
              <div className="flex justify-between gap-3"><dt className="text-neutral-600">Subtotal</dt><dd className="font-medium">{money(invoiceSubtotal)}</dd></div>
              <div className="flex justify-between gap-3"><dt className="text-neutral-600">Discount{draft.discount_type === 'percent' && draft.discount_value ? ` (${draft.discount_value}%)` : ''}</dt><dd className="font-medium">−{money(invoiceDiscount)}</dd></div>
            </dl>
            <p className="mt-4 text-sm leading-relaxed text-neutral-600">A draft can be edited and previewed. Once issued, financial fields are locked; changes require a credit or a replacement invoice so the audit trail stays trustworthy.</p>
            <div className="mt-6 space-y-2"><Button className="w-full" onClick={submitDraft} disabled={busy || financeReadOnly}>{busy && <Loader2 className="mr-2 h-4 w-4 animate-spin" />}{editingDraftId ? 'Save changes' : 'Save draft'}</Button><Button className="w-full" variant="outline" onClick={closeDraftModal}>Cancel</Button></div>
          </div>
        </div>
      </ModalShell>}

      {modal === 'import' && <ModalShell title="Import an outside invoice" subtitle="For outgoing invoices created somewhere else. Vendor bills and expenses do not belong here." onClose={() => setModal(null)}>
        <div className="space-y-5">
          <label className="flex cursor-pointer flex-col items-center justify-center rounded-2xl border-2 border-dashed border-neutral-300 bg-neutral-50 px-6 py-8 text-center hover:border-primary-400"><Upload className="h-8 w-8 text-primary-600" /><span className="mt-3 font-medium text-neutral-900">{importForm.file?.name || 'Choose the original PDF or image'}</span><span className="mt-1 text-sm text-neutral-500">PDF, JPEG, PNG, or WebP · up to 15 MB</span><input type="file" className="sr-only" accept="application/pdf,image/jpeg,image/png,image/webp" onChange={(e) => setImportForm({ ...importForm, file: e.target.files?.[0] || null })} /></label>
          <div className="grid gap-4 sm:grid-cols-2">
            <label className="text-sm font-medium">From<select value={importForm.invoice_billing_profile_id} onChange={(e) => setImportForm({ ...importForm, invoice_billing_profile_id: e.target.value })} className={controlClassName('mt-1')}><option value="">Choose billing profile</option>{activeProfiles.map((profile) => <option key={profile.id} value={profile.id}>{profile.name}</option>)}</select></label>
            <label className="text-sm font-medium">Customer<select value={importForm.invoice_recipient_id} onChange={(e) => setImportForm({ ...importForm, invoice_recipient_id: e.target.value })} className={controlClassName('mt-1')}><option value="">Choose customer</option>{recipients.map((recipient) => <option key={recipient.id} value={recipient.id}>{recipient.name}</option>)}</select></label>
            <label className="text-sm font-medium">Invoice number<Input className="mt-1" value={importForm.invoice_number} onChange={(e) => setImportForm({ ...importForm, invoice_number: e.target.value })} /></label>
            <label className="text-sm font-medium">Invoice total<Input className="mt-1" type="number" min="0.01" step="0.01" value={importForm.total_amount} onChange={(e) => setImportForm({ ...importForm, total_amount: e.target.value })} /></label>
            <label className="text-sm font-medium">Invoice date<Input className="mt-1" type="date" value={importForm.invoice_date} onChange={(e) => setImportForm({ ...importForm, invoice_date: e.target.value })} /></label>
            <label className="text-sm font-medium">Due date<Input className="mt-1" type="date" value={importForm.due_date} onChange={(e) => setImportForm({ ...importForm, due_date: e.target.value })} /></label>
            <label className="text-sm font-medium">Customer reference<Input className="mt-1" value={importForm.customer_reference} onChange={(e) => setImportForm({ ...importForm, customer_reference: e.target.value })} /></label>
            <label className="text-sm font-medium">Already sent at <span className="font-normal text-neutral-400">(optional)</span><Input className="mt-1" type="datetime-local" value={importForm.delivered_at} onChange={(e) => setImportForm({ ...importForm, delivered_at: e.target.value })} /></label>
          </div>
          <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-4">
            <label className="text-sm font-medium">Discount shown on the original invoice
              <select value={importForm.discount_type} onChange={(event) => setImportForm({ ...importForm, discount_type: event.target.value as InvoiceDiscountType, discount_value: '', subtotal_amount: '' })} className={controlClassName('mt-1')}>
                <option value="none">No discount</option><option value="percent">Percentage</option><option value="amount">Fixed amount</option>
              </select>
            </label>
            {importForm.discount_type !== 'none' && <div className="mt-3 grid gap-3 sm:grid-cols-2">
              <label className="text-sm font-medium">Original subtotal<Input className="mt-1" type="number" min="0.01" step="0.01" value={importForm.subtotal_amount} onChange={(event) => setImportForm({ ...importForm, subtotal_amount: event.target.value })} /></label>
              <label className="text-sm font-medium">{importForm.discount_type === 'percent' ? 'Percent off' : 'Amount off'}<Input className="mt-1" type="number" min="0" max={importForm.discount_type === 'percent' ? 100 : undefined} step="0.01" value={importForm.discount_value} onChange={(event) => setImportForm({ ...importForm, discount_value: event.target.value })} /></label>
              <p className="sm:col-span-2 text-xs text-neutral-600">Subtotal minus discount must match the invoice total above. The original file remains unchanged.</p>
            </div>}
          </div>
          <label className="text-sm font-medium">Internal notes<Textarea className="mt-1" value={importForm.notes} onChange={(e) => setImportForm({ ...importForm, notes: e.target.value })} rows={3} /></label>
          <div className="flex justify-end gap-2"><Button variant="outline" onClick={() => setModal(null)}>Cancel</Button><Button onClick={submitImport} disabled={busy || financeReadOnly}><Import className="mr-1.5 h-4 w-4" />Import and track</Button></div>
        </div>
      </ModalShell>}

      {modal === 'details' && selected && <ModalShell title={`${displayNumber(selected.invoice_number)} · ${selected.recipient_name || 'Customer'}`} subtitle={`${selected.origin === 'imported' ? 'Imported invoice' : 'Invoice'} · ${statusLabel(selected.status)} · ${activeBook.name}`} onClose={() => { setModal(null); setDetailAction(null); }} wide>
        <div className={`space-y-6 transition-opacity duration-200 ${busy ? 'opacity-70' : 'opacity-100'}`}>
          <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
            {[['Invoice total', money(selected.total_amount, selected.currency)], ['Paid', money(selected.amount_paid, selected.currency)], ['Credits', money(selected.credit_total, selected.currency)], ['Balance due', money(selected.balance_due, selected.currency)]].map(([label, value]) => <div key={label} className="rounded-xl border border-neutral-200 p-4"><p className="text-xs font-medium uppercase tracking-wide text-neutral-400">{label}</p><p className="mt-2 text-xl font-semibold">{value}</p></div>)}
          </div>
          {selected.discount_type !== 'none' && <div className="flex flex-wrap gap-x-6 gap-y-1 rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-3 text-sm text-neutral-700"><span>Subtotal <strong>{money(selected.subtotal_amount, selected.currency)}</strong></span><span>Discount{selected.discount_type === 'percent' ? ` (${selected.discount_value}%)` : ''} <strong>−{money(selected.discount_amount, selected.currency)}</strong></span></div>}
          {selected.legacy_artifact_missing && <div className="rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-800">This legacy invoice has lifecycle history but no exact preserved file. New and imported invoices always preserve immutable evidence.</div>}
          {selected.manual_delivery_only && (
            <TaxBillNextSteps status={selected.status} sent={(selected.deliveries?.length ?? 0) > 0} taxReturn={mayBillTax ? selectedBill?.tax_return : undefined} returnId={selectedReturnId} onShared={() => { void taxBills.reload(); }} />
          )}
          <div className="flex min-h-11 flex-wrap gap-2 transition-all duration-200">
            <Button ref={previewButtonRef} variant="outline" onClick={previewSelected} disabled={busy}><Eye className="mr-1.5 h-4 w-4" />Preview</Button>
            {selected.status === 'draft' ? <>{!selected.manual_delivery_only && <Button variant="outline" disabled={financeReadOnly} onClick={editSelectedDraft}>Edit draft</Button>}<Button onClick={issueSelected} disabled={busy || financeReadOnly}><CheckCircle2 className="mr-1.5 h-4 w-4" />Issue invoice</Button></> : <Button variant="outline" onClick={downloadSelected} disabled={!selected.has_artifact || busy}><Download className="mr-1.5 h-4 w-4" />Download original</Button>}
            {!selected.manual_delivery_only && selected.origin === 'native' && selected.base_status === 'open' && <Button variant="outline" onClick={openRecurrence} disabled={busy || financeReadOnly}><CalendarClock className="mr-1.5 h-4 w-4" />Make recurring</Button>}
            {!selected.manual_delivery_only && selected.base_status === 'open' && selected.artifacts?.some((artifact) => artifact.content_type === 'application/pdf' && ['issued_pdf', 'imported_original', 'legacy_snapshot'].includes(artifact.kind)) && <><Button onClick={openSendNow} disabled={busy || financeReadOnly}><Send className="mr-1.5 h-4 w-4" />Send now</Button><Button variant="outline" onClick={() => openScheduleEmail()} disabled={busy || financeReadOnly}><CalendarClock className="mr-1.5 h-4 w-4" />Schedule email</Button></>}
            {!['draft', 'voided'].includes(selected.status) && <Button variant="outline" disabled={financeReadOnly} onClick={() => setDetailAction('delivery')}><MailCheck className="mr-1.5 h-4 w-4" />{sendLabel}</Button>}
            {!['draft', 'voided', 'uncollectible'].includes(selected.status) && <><Button variant="outline" onClick={openPayment} disabled={financeReadOnly || selected.balance_due <= 0}><CircleDollarSign className="mr-1.5 h-4 w-4" />Record payment</Button><Button variant="outline" onClick={() => setDetailAction('credit')} disabled={financeReadOnly || selected.balance_due <= 0}><FileText className="mr-1.5 h-4 w-4" />Issue credit</Button></>}
            {selected.archived ? <Button variant="outline" disabled={financeReadOnly} onClick={() => changeLifecycle('restored')}><RotateCcw className="mr-1.5 h-4 w-4" />Restore</Button> : <Button variant="outline" disabled={financeReadOnly} onClick={() => changeLifecycle('archived')}><Archive className="mr-1.5 h-4 w-4" />Archive</Button>}
            {selected.status === 'open' || selected.status === 'overdue' || selected.status === 'partially_paid' ? <Button variant="outline" disabled={financeReadOnly} onClick={() => changeLifecycle('uncollectible')}>Mark uncollectible</Button> : null}
            {!['draft', 'voided', 'paid'].includes(selected.status) && <Button variant="outline" className="text-red-700" disabled={financeReadOnly} onClick={() => changeLifecycle('voided')}>Void invoice</Button>}
          </div>
          {selected.manual_delivery_only && selected.status === 'draft' && (
            <p className="text-sm text-neutral-700">
              {selectedReturnId
                ? <Link className="font-semibold text-primary-800 underline" to={taxReturnPath(selectedReturnId, 'fees')}>Change the fee on the return</Link>
                : 'Change the fee on the return'}.
              {' '}Then unlink this draft there and make a new one to bill the updated fee.
            </p>
          )}

          {detailAction && <div key={detailAction} className="invoice-action-panel rounded-2xl border border-primary-200 bg-primary-50/40 p-4">
            {(detailAction === 'voided' || detailAction === 'uncollectible') && <Dialog open onOpenChange={(open) => { if (!open) setDetailAction(null); }}><DialogContent aria-label={detailAction === 'voided' ? 'Void invoice' : 'Mark invoice uncollectible'}><form aria-label={detailAction === 'voided' ? 'Void invoice' : 'Mark invoice uncollectible'} onSubmit={(event) => { event.preventDefault(); const reason = String(new FormData(event.currentTarget).get('reason') || '').trim(); if (!reason) return; void run(async () => { const response = await invoicesApi.updateStatus(selected.id, detailAction, reason); applyInvoice(response.invoice); setDetailAction(null); }, detailAction === 'voided' ? 'Invoice voided.' : 'Invoice marked uncollectible.'); }} className="space-y-3"><label className="block text-sm font-medium">{detailAction === 'voided' ? 'Void reason' : 'Uncollectible reason'}<Textarea autoFocus required name="reason" className="mt-1" /></label><div className="flex gap-2"><Button type="submit" disabled={busy || financeReadOnly}>{detailAction === 'voided' ? 'Confirm void' : 'Confirm uncollectible'}</Button><Button type="button" variant="ghost" onClick={() => setDetailAction(null)}>Cancel</Button></div></form></DialogContent></Dialog>}
            {detailAction === 'payment' && <form onSubmit={submitPayment} className="grid gap-3 sm:grid-cols-2 lg:grid-cols-5"><label className="text-sm font-medium">Amount<Input required name="amount" type="number" min="0.01" max={selected.balance_due} step="0.01" defaultValue={selected.balance_due} className="mt-1" /></label><label className="text-sm font-medium">Received on<Input required name="received_on" type="date" defaultValue={dateOnly()} className="mt-1" /></label><label className="text-sm font-medium">Method<select name="payment_method" className={controlClassName('mt-1')}><option value="check">Check</option><option value="ach">ACH</option><option value="cash">Cash</option><option value="card">Card</option><option value="wire">Wire</option><option value="other">Other</option></select></label><label className="text-sm font-medium">Reference<Input name="reference_number" className="mt-1" /></label><div className="flex items-end gap-2"><Button type="submit" disabled={busy || financeReadOnly}>Save payment</Button><Button type="button" variant="ghost" onClick={() => setDetailAction(null)}>Cancel</Button></div></form>}
            {detailAction === 'recurrence' && <form onSubmit={submitRecurrence} className="space-y-4">
              <div><h3 className="font-semibold text-neutral-900">Create recurring drafts</h3><p className="mt-1 text-sm text-neutral-600">The issued invoice supplies the line items, discount, and sender. New occurrences are drafts that need review and issue.</p></div>
              <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-5">
                <label className="text-sm font-medium">First invoice date<Input required name="start_on" type="date" min={dateOnly()} value={recurrenceForm.start_on} onChange={(event) => setRecurrenceForm((current) => ({ ...current, start_on: event.target.value, startEdited: true }))} className="mt-1" /></label>
                <label className="text-sm font-medium">Repeat<select name="interval_unit" value={recurrenceForm.interval_unit} onChange={(event) => changeRecurrenceInterval({ interval_unit: event.target.value as 'week' | 'month' })} className={controlClassName('mt-1')}><option value="month">Monthly</option><option value="week">Weekly</option></select></label>
                <label className="text-sm font-medium">Every<Input required name="interval_count" type="number" min="1" step="1" value={recurrenceForm.interval_count} onChange={(event) => changeRecurrenceInterval({ interval_count: event.target.value })} className="mt-1" /></label>
                {!selected.recurring_terms && <label className="text-sm font-medium">Due after days<Input required name="due_after_days" type="number" min="0" step="1" defaultValue={termsDueDays(selected.payment_terms) ?? 30} className="mt-1" /></label>}
                <label className="text-sm font-medium">End date (optional)<Input name="ends_on" type="date" min={dateOnly()} className="mt-1" /></label>
              </div>
              {selected.recurring_terms && <p className="text-sm text-neutral-600">Each draft is due by {selected.recipient_name || 'the customer'}'s terms: <strong>{selected.recurring_terms.payment_terms}</strong>{selected.recurring_terms.due_after_days ? ` (${selected.recurring_terms.due_after_days} days after the invoice date)` : ''}. Change the customer's terms to change this.</p>}
              <p className="text-xs text-neutral-500">The first draft covers {formatDate(recurrenceForm.start_on)} to the day before the next one. It starts with the default email for its own number and month.</p>
              <div className="flex flex-wrap gap-2"><Button type="submit" disabled={busy || financeReadOnly}>Create schedule</Button><Button type="button" variant="ghost" onClick={() => setDetailAction(null)}>Cancel</Button></div>
            </form>}
            {detailAction === 'schedule_email' && <form onSubmit={submitScheduledEmail} className="space-y-4">
              <div><h3 className="font-semibold text-neutral-900">{editingSendScheduleId ? 'Change scheduled email' : sendMode === 'now' ? 'Send invoice now' : 'Schedule invoice email'}</h3><p className="mt-1 text-sm text-neutral-600">Review the email before sending the preserved PDF for {displayNumber(selected.invoice_number)} as an attachment. A send is recorded when the provider accepts it; inbox delivery is not confirmed.</p></div>
              <div className="grid gap-3 sm:grid-cols-2">
                <label className={`${SUBGRID_FIELD} text-sm font-medium`}><span>Recipients <span className="font-normal text-neutral-500">(up to 10, separated by commas)</span></span><Textarea required value={sendRecipients} onChange={(event) => setSendRecipients(event.target.value)} rows={2} placeholder="billing@example.com, owner@example.com" /></label>
                {sendMode === 'later' && <label className={`${SUBGRID_FIELD} text-sm font-medium`}><span>Send at <span className="font-normal text-neutral-500">({Intl.DateTimeFormat().resolvedOptions().timeZone})</span></span><Input required type="datetime-local" value={sendAt} onChange={(event) => setSendAt(event.target.value)} /></label>}
                <label className="text-sm font-medium sm:col-span-2">Subject<Input required maxLength={300} value={sendSubject} onChange={(event) => setSendSubject(event.target.value)} className="mt-1" /></label>
                <label className="text-sm font-medium sm:col-span-2">Message<Textarea aria-label="Message" required maxLength={10000} value={sendBody} onChange={(event) => setSendBody(event.target.value)} rows={8} className="mt-1" /></label>
              </div>
              <p className="text-xs text-neutral-500">Changes here apply to this send and are kept in the delivery history. To change the email this invoice uses every time, edit it under Email message.</p>
              <div className="flex flex-wrap gap-2"><Button type="submit" disabled={busy || financeReadOnly}>{editingSendScheduleId ? 'Save changes' : sendMode === 'now' ? 'Confirm and send' : 'Schedule email'}</Button><Button type="button" variant="ghost" onClick={() => { setDetailAction(null); setEditingSendScheduleId(null); }}>Cancel</Button></div>
            </form>}
            {detailAction === 'delivery' && <form onSubmit={submitDelivery} className="grid gap-3 sm:grid-cols-2 lg:grid-cols-6"><label className="text-sm font-medium">Channel<select name="channel" className={controlClassName('mt-1')}><option value="email">Email</option><option value="mail">Mail</option><option value="hand_delivery">Hand delivery</option><option value="portal">Portal</option><option value="other">Other</option></select></label><label className="text-sm font-medium">Recipient<Input name="recipient" defaultValue={selected.invoice_recipient?.email || ''} className="mt-1" /></label><label className="text-sm font-medium">Delivered at<Input name="delivered_at" type="datetime-local" className="mt-1" /></label><label className="text-sm font-medium">Reference<Input name="provider_reference" className="mt-1" /></label><label className="text-sm font-medium">Notes<Input name="notes" className="mt-1" /></label><div className="flex items-end gap-2"><Button type="submit" disabled={busy || financeReadOnly}>{sendLabel}</Button><Button type="button" variant="ghost" onClick={() => setDetailAction(null)}>Cancel</Button></div></form>}
            {detailAction === 'credit' && <form onSubmit={submitCredit} className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4"><label className="text-sm font-medium">Amount<Input required name="amount" type="number" min="0.01" max={selected.balance_due} step="0.01" className="mt-1" /></label><label className="text-sm font-medium">Issue date<Input required name="issue_date" type="date" defaultValue={dateOnly()} className="mt-1" /></label><label className="text-sm font-medium">Reason<Input required name="reason" className="mt-1" /></label><div className="flex items-end gap-2"><Button type="submit" disabled={busy || financeReadOnly}>Issue credit</Button><Button type="button" variant="ghost" onClick={() => setDetailAction(null)}>Cancel</Button></div></form>}
          </div>}

          <div className="grid min-w-0 grid-cols-1 gap-6 lg:grid-cols-2">
            <div className="min-w-0 space-y-4"><div className="rounded-xl border border-neutral-200 p-4"><h3 className="font-semibold">Invoice details</h3><dl className="mt-3 grid grid-cols-2 gap-x-4 gap-y-3 text-sm [&>div]:min-w-0 [&_dd]:break-words"><div><dt className="text-neutral-400">From</dt><dd className="font-medium">{selected.billing_profile_name}</dd></div><div><dt className="text-neutral-400">Customer</dt><dd className="font-medium">{selected.recipient_name}</dd></div><div><dt className="text-neutral-400">Invoice date</dt><dd>{formatDate(selected.invoice_date)}</dd></div><div><dt className="text-neutral-400">Due date</dt><dd>{formatDate(selected.due_date)}</dd></div><div><dt className="text-neutral-400">Reference</dt><dd>{selected.customer_reference || '—'}</dd></div><div><dt className="text-neutral-400">Payroll client</dt><dd>{selected.company_name || 'Unallocated'}</dd></div><div><dt className="text-neutral-400">Service period</dt><dd>{formatDateRange(selected.service_period_start, selected.service_period_end) || '—'}</dd></div><div><dt className="text-neutral-400">Source</dt><dd className="capitalize">{selected.origin}</dd></div></dl></div>
              {!!selected.line_items?.length && <div className="rounded-xl border border-neutral-200 p-4"><h3 className="font-semibold">Line items</h3><div className="mt-3 overflow-x-auto"><table className="w-full text-left text-sm"><thead><tr className="border-b text-neutral-500"><th className="p-2">#</th><th className="p-2">Product or service</th><th className="p-2">Description</th><th className="p-2 text-right">Qty</th><th className="p-2 text-right">Rate</th><th className="p-2 text-right">Amount</th></tr></thead><tbody>{selected.line_items.map((line, index) => <tr key={line.id || index} className="border-b border-neutral-100"><td className="p-2">{index + 1}</td><td className="p-2 font-medium">{line.item_name || '—'}</td><td className="min-w-40 p-2">{line.description}{line.reimbursement_review_required && !line.amount && <p className="mt-1 text-xs text-amber-800">Set this month's reimbursement amount or remove this line before issuing.</p>}</td><td className="p-2 text-right">{line.quantity}</td><td className="whitespace-nowrap p-2 text-right">{money(line.rate, selected.currency)}</td><td className="whitespace-nowrap p-2 text-right font-semibold">{money(line.amount, selected.currency)}</td></tr>)}</tbody></table></div></div>}
            </div>
            <div className="space-y-4">
              <div className="rounded-xl border border-neutral-200 p-4"><div className="flex items-center justify-between gap-3"><h3 id="invoice-payments-and-credits" tabIndex={-1} className="flex items-center gap-2 font-semibold"><History className="h-4 w-4" />Payments and credits</h3><span className="text-xs text-neutral-400">Newest activity first</span></div><div className="mt-3 space-y-2">
                {financialActivity.map((activity) => activity.kind === 'payment' ? (
                  <div key={`payment-${activity.payment.id}`} className="flex items-start justify-between gap-3 rounded-lg bg-neutral-50 p-3 text-sm"><div><p className="font-medium">Payment · {money(activity.payment.amount, selected.currency)}</p><p className="text-neutral-500">Effective {formatDate(activity.payment.received_on)} · {activity.payment.payment_method}{activity.payment.reference_number ? ` · ${activity.payment.reference_number}` : ''}</p><p className="mt-1 text-xs text-neutral-400">Recorded {formatDateTime(activity.payment.created_at)}{activity.payment.recorded_by_name ? ` · ${activity.payment.recorded_by_name}` : ''}</p>{activity.payment.reversed && <p className="mt-1 text-red-600">Reversed {formatDateTime(activity.payment.reversed_at)}: {activity.payment.reversal_reason}</p>}</div>{!activity.payment.reversed && <button disabled={busy || financeReadOnly} onClick={() => openInvoiceAction('payment', activity.payment.id)} className="text-xs font-medium text-red-600"><Undo2 className="mr-1 inline h-3 w-3" />Reverse</button>}</div>
                ) : (
                  <div key={`credit-${activity.credit.id}`} className="flex items-start justify-between gap-3 rounded-lg bg-neutral-50 p-3 text-sm"><div><p className="font-medium">Credit {activity.credit.credit_number} · {money(activity.credit.total_amount, selected.currency)}</p><p className="text-neutral-500">Effective {formatDate(activity.credit.issue_date)} · {activity.credit.reason}</p><p className="mt-1 text-xs text-neutral-400">Recorded {formatDateTime(activity.credit.created_at)}{activity.credit.issued_by_name ? ` · ${activity.credit.issued_by_name}` : ''}</p>{activity.credit.status === 'voided' && <p className="mt-1 text-red-600">Voided {formatDateTime(activity.credit.voided_at)}: {activity.credit.void_reason}</p>}</div>{activity.credit.status === 'issued' && <button disabled={busy || financeReadOnly} onClick={() => openInvoiceAction('credit', activity.credit.id)} className="text-xs font-medium text-red-600">Void</button>}</div>
                ))}
                {!financialActivity.length && <p className="py-3 text-sm text-neutral-500">No payments or credits recorded.</p>}
              </div></div>
              {selected.email && selected.base_status !== 'voided' && <section aria-labelledby="invoice-email-heading" className="rounded-xl border border-neutral-200 p-4">
                <div className="flex flex-wrap items-center justify-between gap-3"><h3 id="invoice-email-heading" className="flex items-center gap-2 font-semibold"><Send className="h-4 w-4" />Email message</h3><span className="text-xs text-neutral-400">{selected.email.subject_customized || selected.email.body_customized ? 'Edited' : 'Default'}</span></div>
                <p className="mt-1 text-xs text-neutral-500">Sent with the invoice PDF attached. Changing it doesn't change the {selected.base_status === 'draft' ? 'invoice' : 'issued PDF'}.</p>
                {emailEdit?.invoiceId === selected.id ? <form aria-label="Edit invoice email" onSubmit={(event) => { event.preventDefault(); saveInvoiceEmail(); }} className="mt-3 space-y-3">
                  <label className="block text-sm font-medium">Subject<Input maxLength={300} value={emailEdit.subject} onChange={(event) => setEmailEdit({ ...emailEdit, subject: event.target.value })} className="mt-1" /></label>
                  <label className="block text-sm font-medium">Message<Textarea aria-label="Message" maxLength={10000} value={emailEdit.body} onChange={(event) => setEmailEdit({ ...emailEdit, body: event.target.value })} rows={8} className="mt-1" /></label>
                  <p className="text-xs text-neutral-500">Leave the subject or message blank to use its default.</p>
                  <div className="flex flex-wrap gap-2"><Button type="submit" disabled={busy || financeReadOnly}>Save email</Button>{(selected.email.subject_customized || selected.email.body_customized) && <Button type="button" variant="outline" disabled={busy || financeReadOnly} onClick={() => saveInvoiceEmail(true)}>Use default</Button>}<Button type="button" variant="ghost" onClick={() => setEmailEdit(null)}>Cancel</Button></div>
                </form> : <div className="mt-3 space-y-2 text-sm">
                  <p className="break-words"><span className="text-neutral-400">Subject </span><span className="font-medium text-neutral-900">{selected.email.subject}</span></p>
                  <p className="whitespace-pre-wrap break-words rounded-lg bg-neutral-50 p-3 text-neutral-700">{selected.email.body}</p>
                  <Button type="button" size="sm" variant="outline" disabled={busy || financeReadOnly} onClick={() => setEmailEdit({ invoiceId: selected.id, subject: selected.email!.subject, body: selected.email!.body })}>Edit email</Button>
                </div>}
              </section>}
              <div className="rounded-xl border border-neutral-200 p-4">
                <div className="flex items-center justify-between gap-3"><h3 className="flex items-center gap-2 font-semibold"><CalendarClock className="h-4 w-4" />Scheduled email</h3><span className="text-xs text-neutral-400">{selectedSendSchedules.length} records</span></div>
                <p className="mt-1 text-xs text-neutral-500">Sent means accepted by the email provider. Inbox delivery is not confirmed.</p>
                <div className="mt-3 space-y-2">
                  {selectedSendSchedules.map((schedule) => <div key={schedule.id} className="rounded-lg bg-neutral-50 p-3 text-sm">
                    <div className="flex flex-wrap items-center justify-between gap-2"><p className="font-medium capitalize">{schedule.status === 'sent' ? 'Provider accepted' : schedule.status}</p><span className="text-xs text-neutral-500">{formatDateTime(schedule.send_at)}</span></div>
                    <p className="mt-1 break-words text-neutral-600">To {schedule.recipients.join(', ')}</p>
                    <p className="mt-1 break-words text-xs text-neutral-500">{schedule.subject ? `Subject: ${schedule.subject}` : "Uses the invoice's email when it sends"}</p>
                    {schedule.last_error && <p className="mt-1 text-xs text-red-700">Send failed: {schedule.last_error}</p>}
                    {schedule.provider_reference && <p className="mt-1 text-xs text-neutral-500">Provider reference: {schedule.provider_reference}</p>}
                    {schedule.status === 'pending' && <div className="mt-2 flex gap-2"><Button type="button" size="sm" variant="outline" onClick={() => openScheduleEmail(schedule)} disabled={busy || financeReadOnly}>Edit</Button><Button type="button" size="sm" variant="outline" onClick={() => cancelScheduledEmail(schedule)} disabled={busy || financeReadOnly}>Cancel send</Button></div>}
                    {schedule.status === 'failed' && <Button type="button" size="sm" variant="outline" className="mt-2" onClick={() => retryScheduledEmail(schedule)} disabled={busy || financeReadOnly}>Retry send</Button>}
                  </div>)}
                  {!selectedSendSchedules.length && <p className="py-2 text-sm text-neutral-500">No email is scheduled for this invoice.</p>}
                </div>
              </div>
              <div className="rounded-xl border border-neutral-200 p-4">
                <div className="flex items-center justify-between gap-3"><h3 className="flex items-center gap-2 font-semibold"><MailCheck className="h-4 w-4" />Delivery history</h3><span className="text-xs text-neutral-400">Newest first</span></div>
                <div className="mt-3 space-y-2">{deliveryHistory.map((delivery) => <div key={delivery.id} className="rounded-lg bg-neutral-50 p-3 text-sm">
                  <div className="flex flex-wrap items-center justify-between gap-2"><p className="font-medium capitalize">{delivery.channel.replaceAll('_', ' ')}</p><span className="text-xs text-neutral-400">{formatDateTime(delivery.delivered_at)}</span></div>
                  <p className="mt-1 text-neutral-600">To {delivery.recipient || 'Recipient not recorded'}</p>
                  {delivery.email_subject && <p className="mt-1 break-words text-neutral-700">Subject: {delivery.email_subject}</p>}
                  {delivery.email_body && <details className="mt-1 text-xs text-neutral-600"><summary className="cursor-pointer font-medium text-primary-700">Message sent</summary><p className="mt-1 whitespace-pre-wrap break-words rounded-md bg-white p-2">{delivery.email_body}</p></details>}
                  {delivery.provider_reference && <p className="mt-1 text-xs text-neutral-500">Reference: {delivery.provider_reference}</p>}
                  {delivery.notes && <p className="mt-1 text-xs text-neutral-500">{delivery.notes}</p>}
                  <p className="mt-1 text-xs text-neutral-400">Recorded {formatDateTime(delivery.created_at)}{delivery.recorded_by_name ? ` · ${delivery.recorded_by_name}` : ''}{delivery.artifact_id ? ' · Preserved invoice attached' : ''}</p>
                  {delivery.correctable && (correctingDeliveryId === delivery.id ? <form onSubmit={(event) => submitDeliveryCorrection(event, delivery.id)} className="mt-3 grid gap-2 sm:grid-cols-2">
                    <label className="text-xs font-medium">Corrected local time<Input required name="delivered_at" type="datetime-local" step="1" defaultValue={localDateTimeInputWithSeconds(delivery.delivered_at)} className="mt-1" /></label>
                    <label className="text-xs font-medium">Reason<Input required name="reason" placeholder="For example, corrected time zone" className="mt-1" /></label>
                    <div className="flex gap-2 sm:col-span-2"><Button type="submit" disabled={busy || financeReadOnly}>Save correction</Button><Button type="button" variant="ghost" onClick={() => setCorrectingDeliveryId(null)}>Cancel</Button></div>
                  </form> : <button type="button" className="mt-2 text-xs font-medium text-primary-700 underline-offset-2 hover:underline" disabled={financeReadOnly} onClick={() => setCorrectingDeliveryId(delivery.id)}>Correct time</button>)}
                </div>)}{!deliveryHistory.length && <p className="py-3 text-sm text-neutral-500">No delivery has been recorded.</p>}</div>
              </div>
              <div className="rounded-xl border border-neutral-200 p-4"><div className="flex items-center justify-between gap-3"><h3 className="flex items-center gap-2 font-semibold"><History className="h-4 w-4" />Audit timeline</h3><span className="text-xs text-neutral-400">Recorded order</span></div><div className="mt-3 space-y-3">{auditTimeline.map((event) => { const effectiveDiffers = Math.abs(new Date(event.created_at).getTime() - new Date(event.occurred_at).getTime()) > 60_000; return <div key={event.id} className="flex gap-3 text-sm"><span className="mt-1.5 h-2 w-2 shrink-0 bg-primary-500" /><div><p className="font-medium capitalize">{event.event_type.replaceAll('_', ' ')}</p><p className="text-xs text-neutral-400">Recorded {formatDateTime(event.created_at)}{event.actor_name ? ` · ${event.actor_name}` : ''}</p>{effectiveDiffers && <p className="text-xs text-neutral-400">Effective {formatDateTime(event.occurred_at)}</p>}{event.event_type === 'voided' && event.metadata.reason != null && <p className="text-xs text-neutral-500">Reason: {String(event.metadata.reason)}</p>}{event.event_type === 'delivery_corrected' && <p className="text-xs text-neutral-500">Changed from {formatDateTime(String(event.metadata.original_delivered_at))} to {formatDateTime(String(event.metadata.corrected_delivered_at))}. Reason: {String(event.metadata.reason)}</p>}</div></div>; })}</div></div>
            </div>
          </div>
        </div>
      </ModalShell>}

      {previewUrl && <Dialog open onOpenChange={(open) => { if (!open) closePreview(); }} returnFocusRef={previewButtonRef}><DialogContent variant="drawer" aria-labelledby="invoice-preview-title" className="dialog-wide dialog-center-mobile mx-auto h-[92dvh]! max-w-6xl flex-col overflow-hidden! rounded-2xl"><div className="flex items-center justify-between border-b px-4 py-3"><div><span id="invoice-preview-title" className="font-semibold">Invoice preview</span>{selected && <span className="ml-2 text-sm text-neutral-400">{displayNumber(selected.invoice_number)}</span>}</div><Button variant="ghost" onClick={closePreview}>Close</Button></div><iframe title="Invoice preview" src={previewUrl} className="min-h-0 w-full flex-1" /></DialogContent></Dialog>}

      {busy && !modal && <div className="fixed bottom-6 right-6 z-50 flex items-center gap-2 rounded-full bg-neutral-950 px-4 py-2 text-sm text-white shadow-lg"><Loader2 className="h-4 w-4 animate-spin" />Working</div>}
    </div>
  );
}
