import { PaymentHoldNote } from '@/components/payroll/PaymentHoldNote';
import { paymentHoldFromError } from '@/lib/payrollSourceHold';
import { forPurpose } from '@/lib/file-purpose';
import { companyModulesPath } from '@/lib/routes';
import { useSupportSession } from '@/lib/support-session';
import { PaymentReleaseReasonSelect } from '@/components/checks/PaymentReleaseReasonSelect';
import { refreshWarning } from '@/components/ui/run-with-feedback';
import type { PaymentReleaseReason } from '@/types';
import { formatDate, payPeriodEnding } from '@/lib/display-date';
import { stagingFilename } from '../lib/staging';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { Link, useLocation, useNavigate, useSearchParams } from 'react-router';
import { canCatchUpTaxCheck, catchUpPath } from '@/pages/check-catch-up/catchUps';
import { useCatchUpClient, useCatchUpCompany } from '@/pages/check-catch-up/useCatchUpCompany';
import { Ban, CheckCircle2, ChevronDown, ChevronLeft, ChevronRight, CircleHelp, Copy, Download, FileText, Landmark, Link2, Pencil, Printer, Search, Trash2 } from 'lucide-react';
import { PdfPreview, type PdfArtifact } from '@/components/documents/PdfPreview';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Card } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { NumericInput } from '@/components/ui/numeric-input';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { ApiError, nonEmployeeChecksApi, companiesApi, payrollLiabilityCenterApi, type CompanyDetail, type PaymentSaveOptions } from '@/services/api';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import type { ListPagination, NonEmployeeCheck, NonEmployeeCheckType, OutgoingPaymentMethod, PaymentListSummary, PaymentPeriodType, PayrollLiabilityCenter as PayrollLiabilityCenterData, PayrollLiabilityCenterObligation } from '@/types';
import { NonEmployeeCheckEditModal } from '@/components/checks/NonEmployeeCheckEditModal';
import { PaymentDetails } from '@/components/checks/PaymentDetails';
import { FILTER_CONTROL, FilterField, FilterRow } from '@/components/checks/FilterRow';
import { ActionMenu, type ActionMenuItem } from '@/components/ui/action-menu';
import { PaymentStatusLegend } from '@/components/checks/PaymentStatusLegend';
import { OUTSIDE_APP, PAYMENT_STATUS, PAYMENT_STATUS_FILTERS, paymentStatusWord } from '@/components/checks/paymentStatus';
import { VoucherLineItemsEditor } from '@/components/checks/VoucherLineItemsEditor';
import { normalizeVoucherLineItems, type VoucherLineItemForm } from '@/components/checks/voucherLineItems';
import { DRT } from '@/lib/constants';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { PayrollLiabilityCenter } from '@/components/payroll/PayrollLiabilityCenter';
import { CatchUpMenu } from '@/components/checks/CheckCatchUpLink';
import { CheckRegister } from '@/components/checks/CheckRegister';
import { PaychecksPointer } from '@/components/checks/PaychecksPointer';
import { isTestWorkspaceCompany, canWriteCompany } from '@/lib/company-write-access';
import { amountQuestion, paydayList, taxPaymentOwed } from '@/components/checks/taxPaymentOwed';
import { LOST_CHECK_LABEL } from '@/components/checks/lostCheck';
import { StopPaymentQuestion } from '@/components/checks/StopPaymentQuestion';
import type { BankStopPaymentAnswer } from '@/types';
import { useScrollToLinkedPayment } from '@/components/checks/useScrollToLinkedPayment';
import { cn, formatDateRange } from '@/lib/utils';
import { guamBusinessDate, guamTaxPeriod } from '@/lib/payrollBusinessDate';
import { defaultTemplatePeriod, paymentTypeName, periodLabel as templatePeriodLabel } from '@/components/checks/savedPayeeLabels';
import { appScroller } from '@/lib/app-scroll';
import { CheckNumberSuggestionField } from '@/components/checks/CheckNumberSuggestionField';
import { PaymentSaveQuestionPanel } from '@/components/checks/PaymentSaveQuestionPanel';
import { answerOptions, optionsForQuestion, counterChangedFromError, paymentSaveQuestionFromError, suggestionOption, type PaymentSaveQuestion } from '@/components/checks/paymentSaveQuestions';
import { changedChecksFromError, checkChangedMessage } from '@/components/checks/checkChanged';
import { useCheckNumberSuggestion } from '@/components/checks/useCheckNumberSuggestion';
import { hasNoCheckToPreview, previewBlockedReason } from '@/components/checks/checkPreview';
import { SavedPaymentPicker } from '@/components/checks/SavedPaymentPicker';
import {
  applyPick, clearPick, editedSincePick, fieldList, followTemplateMemo, pickFields, typedFieldsOverwritten, withoutPick, withPrefillFields,
  type AppliedPick, type PrefillField, type SavedPick,
} from '@/components/checks/savedPaymentPrefill';

const STANDALONE_TYPES: NonEmployeeCheckType[] = [
  'tax_deposit',
  'grt',
  'estimated_tax',
  'w1_balance',
  'swica',
  'child_support',
  'garnishment',
  'vendor',
  'reimbursement',
  'contractor',
  'other',
];

const PERIOD_LABELS: Record<PaymentPeriodType, string> = {
  none: 'No tax period',
  pay_period: 'Pay period',
  month: 'Monthly',
  quarter: 'Quarterly',
  year: 'Annual',
};

interface FormState {
  pay_period_id: number | null;
  payable_to: string;
  amount: string;
  // Blank until the person says what the payment is for.
  check_type: NonEmployeeCheckType | '';
  check_number: string;
  payment_method: OutgoingPaymentMethod;
  payment_period_type: PaymentPeriodType;
  tax_year: string;
  tax_quarter: string;
  tax_month: string;
  due_date: string;
  payment_date: string;
  confirmation_number: string;
  memo: string;
  reference_number: string;
  description: string;
  line_items: VoucherLineItemForm[];
  liability_entry_ids: number[];
  // The memo a payment template last wrote, so it can follow the period. Never sent.
  template_memo: string | null;
}

// Defaults follow the Guam business date, like the register export. GRT is
// paid for the month before, so the tax month starts on the last full month,
// as a template's does.
// eslint-disable-next-line react-refresh/only-export-components
export function lastFullTaxMonth(date = new Date()): Pick<FormState, 'tax_year' | 'tax_quarter' | 'tax_month'> {
  const { tax_year: year, tax_month: month } = defaultTemplatePeriod('month', guamBusinessDate(date));
  return { tax_year: String(year), tax_quarter: String(Math.ceil(Number(month) / 3)), tax_month: String(month) };
}

// eslint-disable-next-line react-refresh/only-export-components
export function initialFormState(): FormState {
  const today = new Date();
  return {
    pay_period_id: null,
    payable_to: '',
    amount: '',
    check_type: '',
    check_number: '',
    payment_method: 'check',
    payment_period_type: 'none',
    ...lastFullTaxMonth(today),
    due_date: '',
    payment_date: guamBusinessDate(today),
    confirmation_number: '',
    memo: '',
    reference_number: '',
    description: '',
    line_items: [],
    liability_entry_ids: [],
    template_memo: null,
  };
}

// GRT is paid every month; nothing else starts with a tax period.
function periodForType(type: FormState['check_type']) {
  return { payment_period_type: (type === 'grt' ? 'month' : 'none') as PaymentPeriodType, ...lastFullTaxMonth() };
}

// The tax period a new type starts with, or nothing when the person (or a
// template, a clone or a tax owed) already set another period.
function periodForNewType(form: FormState, type: FormState['check_type']): Partial<FormState> {
  const was = periodForType(form.check_type);
  const untouched = form.payment_period_type === was.payment_period_type
    && (was.payment_period_type === 'none' || (form.tax_year === was.tax_year && form.tax_month === was.tax_month));
  const next = periodForType(type);
  return untouched && next.payment_period_type !== form.payment_period_type ? next : {};
}

// The period a saved payee's usual type starts with, worked out without the
// last pick: its untouched period goes when the payee replaces it.
function periodForPayee(form: FormState, pick: AppliedPick | null, type: FormState['check_type']): Partial<FormState> {
  if (!pick) return periodForNewType(form, type);
  const period = periodForNewType(withoutPick(form, pick), type);
  const edited = editedSincePick(form, pick).some((field) => field === 'tax_year' || field === 'tax_month');
  // A month or year changed by hand stays when the new payee uses the same kind of period.
  return edited && period.payment_period_type === form.payment_period_type
    ? { ...period, tax_year: form.tax_year, tax_month: form.tax_month } : period;
}

// A clone keeps the source payment's tax period and fills any missing field,
// and the payment date, from the Guam business date.
// eslint-disable-next-line react-refresh/only-export-components
export function cloneFormState(check: NonEmployeeCheck): FormState {
  const now = new Date();
  const today = guamTaxPeriod(now);
  return {
    // A clone is a new standalone payment. Never carry an old payroll run
    // association forward without also carrying its exact liability journal
    // allocation, which intentionally cannot be cloned.
    pay_period_id: null,
    payable_to: check.payable_to || '',
    amount: check.amount != null ? String(check.amount) : '',
    check_type: check.check_type,
    check_number: '',
    payment_method: check.payment_method || 'check',
    payment_period_type: check.payment_period_type === 'pay_period'
      ? 'none'
      : check.payment_period_type || 'none',
    tax_year: check.tax_year ? String(check.tax_year) : today.tax_year,
    tax_quarter: check.tax_quarter ? String(check.tax_quarter) : today.tax_quarter,
    tax_month: check.tax_month ? String(check.tax_month) : today.tax_month,
    due_date: check.due_date || '',
    payment_date: guamBusinessDate(now),
    confirmation_number: '',
    memo: check.memo || '',
    reference_number: check.reference_number || '',
    description: check.description || '',
    line_items: (check.line_items || []).map((lineItem) => ({
      description: lineItem.description || '',
      reference_number: lineItem.reference_number || '',
      service_period: lineItem.service_period || '',
      amount: lineItem.amount != null ? String(lineItem.amount) : '',
    })),
    liability_entry_ids: [],
    template_memo: null,
  };
}

const fieldClassName = 'rounded-xl';

function periodPayload(form: Pick<FormState, 'payment_period_type' | 'tax_year' | 'tax_quarter' | 'tax_month'>) {
  const usesTaxYear = ['month', 'quarter', 'year'].includes(form.payment_period_type);
  return {
    payment_period_type: form.payment_period_type,
    tax_year: usesTaxYear && form.tax_year ? Number(form.tax_year) : null,
    tax_quarter: form.payment_period_type === 'quarter' && form.tax_quarter
      ? Number(form.tax_quarter)
      : null,
    tax_month: form.payment_period_type === 'month' && form.tax_month
      ? Number(form.tax_month)
      : null,
  };
}

export function ChecksPayments() {
  const { activeCompanyId, activeCompany } = useCompany();
  // The check preview harness renders this page without an auth provider; no provider, no printer link.
  const canWrite = canWriteCompany(activeCompany);
  const auth = useOptionalAuth();
  const canUsePrinterProfiles = auth?.hasCapability('use_printer_profiles') === true;
  const supportSession = useSupportSession();
  const canSetUpEstimates = canWrite && auth?.isAdmin && auth.hasCapability('manage_organization') && !supportSession && !isTestWorkspaceCompany(activeCompany);
  const [checks, setChecks] = useState<NonEmployeeCheck[]>([]);
  // The count and total of every payment the filters match, and which page
  // of them is shown: both from the server, never worked out from one page.
  const [summary, setSummary] = useState<PaymentListSummary | null>(null);
  const [pagination, setPagination] = useState<ListPagination | null>(null);
  const [page, setPage] = useState(1);
  const [exporting, setExporting] = useState(false);
  const [company, setCompany] = useState<CompanyDetail | null>(null);
  const [liabilityCenter, setLiabilityCenter] = useState<PayrollLiabilityCenterData | null>(null);
  const [liabilityLoading, setLiabilityLoading] = useState(true);
  const [liabilityError, setLiabilityError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const { notify } = useFeedback();
  const [showForm, setShowForm] = useState(false);
  const [creating, setCreating] = useState(false);
  const [form, setForm] = useState<FormState>(() => initialFormState());
  // Create payment was pressed with a required field blank: each one says so.
  const [showMissing, setShowMissing] = useState(false);
  // The form was opened from "Already paid this?" on Taxes owed.
  const [alreadyPaid, setAlreadyPaid] = useState<PayrollLiabilityCenterObligation | null>(null);
  const navigate = useNavigate();
  const catchUpClient = useCatchUpClient();
  const catchUpCompany = useCatchUpCompany();
  const [optionalOpen, setOptionalOpen] = useState(false);
  const [typeFilter, setTypeFilter] = useState<string>('all');
  const [statusFilter, setStatusFilter] = useState<string>('active');
  const [search, setSearch] = useState('');
  // The search the list was asked for: typing settles before it is sent.
  const [query, setQuery] = useState('');
  const [fromDate, setFromDate] = useState('');
  const [toDate, setToDate] = useState('');
  const [editingCheck, setEditingCheck] = useState<NonEmployeeCheck | null>(null);
  // Rows opened to show everything about the payment.
  const [expandedIds, setExpandedIds] = useState<Set<number>>(new Set());
  // The payment a link opened, read on its own so it shows even when the
  // list's filters or pages leave it out.
  const [linkedCheck, setLinkedCheck] = useState<NonEmployeeCheck | null>(null);
  const [linkedLoadedFor, setLinkedLoadedFor] = useState<number | null>(null);
  // The payment just created: the page lands on it like a link, and says it is new.
  const [createdPaymentId, setCreatedPaymentId] = useState<number | null>(null);
  // Why the linked payment couldn't be shown: the server said it isn't this
  // client's (missing), or the request failed (failed, with a retry).
  const [linkedProblem, setLinkedProblem] = useState<{ id: number; kind: 'missing' | 'failed'; message?: string } | null>(null);
  // A change was saved but the list and totals didn't reload after it.
  const [listWarning, setListWarning] = useState<string | null>(null);
  // The last list load failed: the rows, count and total on screen are from
  // an earlier load (or none), so the page offers a retry and hides them.
  const [listFailed, setListFailed] = useState(false);

  const [voidTarget, setVoidTarget] = useState<{ check: NonEmployeeCheck; lost: boolean } | null>(null);
  const [bankAnswer, setBankAnswer] = useState<BankStopPaymentAnswer | ''>('');
  const voidingId = voidTarget?.check.id;
  const [voidReason, setVoidReason] = useState('');
  const [voidError, setVoidError, voidErrorAttempt] = useFeedbackState<string | null>(null);
  const [releasedReason, setReleasedReason] = useState<PaymentReleaseReason | ''>('');
  const [confirmedUnsent, setConfirmedUnsent] = useState(false);
  const [busyId, setBusyId] = useState<number | null>(null);
  const [previewBusyId, setPreviewBusyId] = useState<number | null>(null);
  const [preview, setPreview] = useState<PdfArtifact | null>(null);
  const previewRequest = useRef(0);
  const invalidatePreview = useCallback(() => { previewRequest.current++; }, []);
  const currentPreviewCompany = useRef(activeCompanyId);
  currentPreviewCompany.current = activeCompanyId;
  const [startingSlot, setStartingSlot] = useState(1);
  const [payingCheck, setPayingCheck] = useState<NonEmployeeCheck | null>(null);
  // Mark Paid's dialog takes focus as it opens (not a frame later, which a
  // background tab may never run), and gives it back to the button that
  // opened it, even when that button wasn't focused (a scripted click).
  const payingTrigger = useRef<HTMLElement | null>(null);
  const paymentDateInput = useRef<HTMLInputElement>(null);
  const payingCheckId = payingCheck?.id ?? null;
  useLayoutEffect(() => {
    if (payingCheckId !== null) paymentDateInput.current?.focus();
  }, [payingCheckId]);
  const [linkingCheck, setLinkingCheck] = useState<NonEmployeeCheck | null>(null);
  const [payrollMatches, setPayrollMatches] = useState<Array<{ payroll_item_id: number; employee_name: string; pay_period_id: number; pay_date: string; check_number: string; net_pay: number }>>([]);
  const [selectedPayrollItemId, setSelectedPayrollItemId] = useState<number | null>(null);
  const [linkReason, setLinkReason] = useState('');
  const [linkError, setLinkError] = useState<string | null>(null);
  const [recipientVerified, setRecipientVerified] = useState(false);
  const [linkLoading, setLinkLoading] = useState(false);
  const [checkRegisterRefreshVersion, setCheckRegisterRefreshVersion] = useState(0);
  const [paymentConfirmation, setPaymentConfirmation] = useState('');
  const [paymentDate, setPaymentDate] = useState(guamBusinessDate());
  // What the server asked instead of saving (a used number, a stale
  // suggestion, a possible duplicate, a counter move), with the answers
  // the next save carries. Editing the form drops the question.
  const [question, setQuestion] = useState<{ question: PaymentSaveQuestion; options: PaymentSaveOptions } | null>(null);
  const [confirmingDeleteId, setConfirmingDeleteId] = useState<number | null>(null);
  const { suggested: suggestedNumber, setSuggested: setSuggestedNumber, refresh: refreshSuggestion, reset: resetSuggestion, markEdited: markNumberEdited } = useCheckNumberSuggestion();
  // The tab and a linked payment live in the URL, so a link opens the right
  // tab with the payment open (?tab=payments&payment=<id>). An older link
  // with only ?payment=<id> opens Payments.
  const [searchParams, setSearchParams] = useSearchParams();
  const { key: locationKey } = useLocation();
  const focusedPaymentId = Number(searchParams.get('payment')) || null;
  const requestedPaydayId = Number(searchParams.get('payday'));
  const paydayId = activeCompanyId !== null && searchParams.get('company') === String(activeCompanyId) &&
    Number.isSafeInteger(requestedPaydayId) && requestedPaydayId > 0 ? requestedPaydayId : undefined;
  const tab = pageTab(searchParams.get('tab'));
  const tabRef = useRef(tab);
  tabRef.current = tab;
  const setTab = useCallback((next: PageTab, paymentId?: number) => {
    setSearchParams(previous => {
      const params = new URLSearchParams(previous);
      params.set('tab', next);
      if (next !== 'payments') params.delete('payment');
      else if (paymentId !== undefined) params.set('payment', String(paymentId));
      if (next !== pageTab(previous.get('tab'))) {
        params.delete('payday');
        params.delete('company');
      }
      return params;
    });
  }, [setSearchParams]);
  const pageRef = useRef<HTMLDivElement>(null);
  const linkedPaymentRef = useRef<HTMLDivElement>(null);
  // A saved payee or template the form was filled in from, and the form as it
  // opened, so a pick can tell what the person typed from what was already there.
  const [savedPick, setSavedPick] = useState<AppliedPick | null>(null);
  const savedPickRef = useRef(savedPick);
  savedPickRef.current = savedPick;
  const formBaseline = useRef<FormState>(form);
  // Each opening of the form gets its own picker, so a template still
  // loading for an earlier one (before a Clone, say) can never fill this one.
  const [formSession, setFormSession] = useState(0);
  // A pick or a clear that would lose what the person typed waits for their answer.
  const [savedConfirm, setSavedConfirm] = useState<
    { kind: 'replace'; pick: SavedPick; label: string; fields: PrefillField[] } | { kind: 'clear'; label: string; fields: PrefillField[] } | null
  >(null);
  const editForm = useCallback((update: (previous: FormState) => FormState) => {
    setQuestion(null);
    // A template's memo follows a period change until the memo is edited.
    setForm((previous) => followTemplateMemo(previous, update(previous), savedPickRef.current));
  }, []);
  // The form as it is now. A save's answer (a question, a replacement
  // number) belongs to the values that were submitted: if the form changed
  // while the save was pending, the answer is dropped.
  const formRef = useRef(form);
  formRef.current = form;
  // Offer the suggested next number in an empty paper-check field, without
  // overwriting a number the person typed or cleared while it loaded
  // (refresh resolves to null then).
  const offerSuggestedNumber = useCallback(async () => {
    const offered = await refreshSuggestion();
    if (!offered) return;
    setForm((current) => (current.payment_method === 'check' && current.check_number === '' ? { ...current, check_number: offered } : current));
  }, [refreshSuggestion]);

  // After a save, the caller reports a failed reload itself (one "saved, reload" warning),
  // so the list clears an older load error but doesn't add a second, contradictory one.
  const listFilters = useMemo(() => listFilterParams({ typeFilter, statusFilter, query, fromDate, toDate }),
    [fromDate, query, statusFilter, toDate, typeFilter]);
  // A new search starts again at the first page, like every filter change.
  useEffect(() => {
    const settle = window.setTimeout(() => {
      const next = search.trim();
      setQuery(previous => {
        if (previous !== next) setPage(1);
        return next;
      });
    }, 300);
    return () => window.clearTimeout(settle);
  }, [search]);

  // The linked payment loads on its own, apart from the list: only the
  // latest link's answer counts, and only a 404 means it isn't this client's.
  // The caller names the payment to read (the one linked now), so a reload
  // that runs before a new link renders never reads the link from before.
  const linkedRequest = useRef(0);
  const loadLinked = useCallback(async (paymentId: number | null) => {
    const request = ++linkedRequest.current;
    if (!paymentId) {
      setLinkedCheck(null);
      setLinkedLoadedFor(null);
      setLinkedProblem(null);
      return;
    }
    setLinkedProblem(previous => (previous?.id === paymentId ? previous : null));
    try {
      const response = await nonEmployeeChecksApi.get(paymentId);
      if (request !== linkedRequest.current) return;
      setLinkedCheck(response.non_employee_check);
      setLinkedProblem(null);
    } catch (err) {
      if (request !== linkedRequest.current) return;
      setLinkedCheck(null);
      setLinkedProblem(err instanceof ApiError && err.status === 404
        ? { id: paymentId, kind: 'missing' }
        : { id: paymentId, kind: 'failed', message: err instanceof Error ? err.message : undefined });
    } finally {
      if (request === linkedRequest.current) setLinkedLoadedFor(paymentId);
    }
  }, []);

  // A payment just created is already on its card from the create answer:
  // the link to it needs no read of its own, which could only repeat that
  // answer, or wipe the card if it failed.
  const seededLinkedId = useRef<number | null>(null);
  useEffect(() => {
    if (focusedPaymentId !== null && seededLinkedId.current === focusedPaymentId) return;
    seededLinkedId.current = null;
    void loadLinked(focusedPaymentId);
  }, [focusedPaymentId, loadLinked]);

  // Only the latest list request may change the rows, totals, pages,
  // errors or loading state: an older search answering late is dropped.
  const listRequest = useRef(0);
  const loadChecks = useCallback(async ({ afterSave = false }: { afterSave?: boolean } = {}) => {
    const request = ++listRequest.current;
    setLoading(true);
    setError(null);
    try {
      const response = await nonEmployeeChecksApi.list({ ...listFilters, page, per_page: PAGE_SIZE });
      if (request !== listRequest.current) return;
      setChecks(response.non_employee_checks);
      setSummary(response.summary ?? null);
      setPagination(response.pagination ?? null);
      setListWarning(null);
      setListFailed(false);
      // A delete or a status change can empty the last page: go to the
      // last page there is (the page change loads it).
      const lastPage = Math.max(response.pagination?.total_pages ?? 1, 1);
      if (page > lastPage) setPage(lastPage);
    } catch (err) {
      if (request !== listRequest.current) return;
      setListFailed(true);
      if (afterSave) throw err;
      setError(err instanceof Error ? err.message : 'Failed to load checks');
    } finally {
      if (request === listRequest.current) setLoading(false);
    }
  }, [listFilters, page, setError]);
  // Handlers that finish after the filters or page changed reload what is
  // selected now, not what was selected when they started.
  const loadChecksRef = useRef(loadChecks);
  loadChecksRef.current = loadChecks;
  const reloadChecks = useCallback((options?: { afterSave?: boolean }) => loadChecksRef.current(options), []);
  // After a saved change: reload the list, totals and linked payment, and
  // say so when the reload fails (the change itself was saved).
  // The payment a link opened, read again; nothing when no link is open.
  // Through a ref, like reloadChecks: a handler that finishes after the link
  // changed reads the payment linked now, never the one linked when it started,
  // even before the new link has rendered (Create Payment sets the ref first).
  // React Router sets the URL in a transition, so an urgent render (the form
  // closing, the list loading) can run with the old link after Create Payment
  // or Delete already moved the ref. Only a committed navigation moves the ref
  // here, so such a render never puts the old link back; Back/Forward, a link,
  // or the handler's own URL change still do, once they commit.
  const focusedPaymentIdRef = useRef(focusedPaymentId);
  useLayoutEffect(() => {
    focusedPaymentIdRef.current = focusedPaymentId;
  }, [focusedPaymentId, locationKey]);
  const reloadLinked = useCallback(async () => {
    const id = focusedPaymentIdRef.current;
    if (id) await loadLinked(id);
  }, [loadLinked]);
  // A saved answer for the linked payment is its newest copy: it goes on the
  // card at once, even while the first read is still loading, and that older
  // read is dropped so it can't put the copy from before the save back.
  const showLinkedCopy = useCallback((saved: NonEmployeeCheck) => {
    if (saved.id !== focusedPaymentIdRef.current) return;
    linkedRequest.current += 1;
    setLinkedCheck(saved);
    setLinkedProblem(null);
    setLinkedLoadedFor(saved.id);
  }, []);
  // A refused change (someone renumbered or saved the payment meanwhile):
  // show the list and the linked payment as they are now.
  const reloadAfterRefusal = useCallback(
    (options?: { afterSave?: boolean }) => Promise.all([reloadChecks(options).catch(() => undefined), reloadLinked()]),
    [reloadChecks, reloadLinked],
  );
  const refreshAfterChange = useCallback(async ({ linked = true }: { linked?: boolean } = {}) => {
    try {
      await Promise.all([reloadChecks({ afterSave: true }), linked ? reloadLinked() : undefined]);
    } catch {
      setListWarning('The change was saved, but the list and totals didn’t refresh, so they may be out of date.');
    }
  }, [reloadChecks, reloadLinked]);

  // A link opens its payment.
  useEffect(() => {
    if (focusedPaymentId) setExpandedIds(previous => (previous.has(focusedPaymentId) ? previous : new Set(previous).add(focusedPaymentId)));
  }, [focusedPaymentId]);

  // Only the latest Taxes owed request may change what it shows: one for
  // the client before a switch, or before a save's reload, is dropped.
  const liabilityRequest = useRef(0);
  const loadLiabilities = useCallback(async () => {
    const request = ++liabilityRequest.current;
    setLiabilityLoading(true);
    setLiabilityError(null);
    try {
      const response = await payrollLiabilityCenterApi.get();
      if (request !== liabilityRequest.current) return;
      setLiabilityCenter(response.payroll_liability_center);
    } catch (err) {
      if (request !== liabilityRequest.current) return;
      setLiabilityError(err instanceof Error ? err.message : 'Failed to load payroll liabilities');
    } finally {
      if (request === liabilityRequest.current) setLiabilityLoading(false);
    }
  }, []);

  useEffect(() => {
    loadChecks();
  }, [loadChecks]);

  useEffect(() => {
    void loadLiabilities();
  }, [activeCompanyId, loadLiabilities]);

  useEffect(() => {
    if (!activeCompanyId) return;
    companiesApi.get(activeCompanyId).then(res => setCompany(res.company)).catch(() => {});
  }, [activeCompanyId]);

  // A new payment belongs to the client it was started for: switching clients
  // closes the form, so nothing typed or picked for one is saved for another.
  const formCompany = useRef(activeCompanyId);
  useEffect(() => {
    resetSuggestion();
    setQuestion(null);
    setSavedPick(null);
    setSavedConfirm(null);
    if (formCompany.current !== activeCompanyId) {
      formCompany.current = activeCompanyId;
      setShowForm(false);
      setForm(initialFormState());
    }
  }, [activeCompanyId, resetSuggestion]);

  // The linked payment shows in its place in the list when this page has
  // it, and above the list otherwise.
  const linkedInList = focusedPaymentId !== null && checks.some(check => check.id === focusedPaymentId);
  // A payment just created waits for the list that reloads with it: it may be
  // on this page, and must not flash as "not on this page" first.
  const awaitingCreatedList = loading && createdPaymentId !== null && createdPaymentId === focusedPaymentId;
  const pinnedCheck = focusedPaymentId && !linkedInList && !awaitingCreatedList && linkedCheck?.id === focusedPaymentId ? linkedCheck : null;
  // A link to one payment lands on it.
  useScrollToLinkedPayment(linkedPaymentRef, pageRef, tab === 'payments' ? focusedPaymentId : null,
    !loading && (linkedInList || linkedLoadedFor === focusedPaymentId));

  // How a payment already made gets marked paid once it's saved. A paper
  // check waits for Print checks, which one already handed over never goes
  // through, so a Guam income tax check is caught up instead. The server
  // catches up no other agency's check.
  const paidRoute: PaidRoute | null = !alreadyPaid || form.liability_entry_ids.length === 0 ? null
    : form.payment_method !== 'check' ? 'mark-paid'
      : !catchUpClient || !canCatchUpTaxCheck(form, alreadyPaid.period_end) ? 'print-checks'
        : catchUpCompany ? 'catch-up' : 'ask-admin';
  // A caught-up check carries no confirmation number: the server takes one to mean it's already recorded.
  const caughtUp = paidRoute === 'catch-up' || paidRoute === 'ask-admin';

  const handleCreate = async (options: PaymentSaveOptions = {}) => {
    // One create at a time in a view: a double click, or answering a question
    // while the button's create is still out, sends nothing more. The state
    // flag would let both through before it renders.
    if (createInFlight.current === createView.current) return;
    setError(null);
    const checkType = form.check_type;
    const missing = !checkType ? REQUIRED_IDS.type : !form.payable_to.trim() ? REQUIRED_IDS.payee : !form.amount ? REQUIRED_IDS.amount : null;
    if (!checkType || missing) {
      setShowMissing(true);
      if (missing) document.getElementById(missing)?.focus();
      return;
    }

    if (caughtUp && alreadyPaid && form.payment_date && form.payment_date < alreadyPaid.period_end) {
      setError(`The payment date can’t be before the payroll ended, ${formatDate(alreadyPaid.period_end)}.`);
      return;
    }

    if (paidRoute && form.payment_date > guamBusinessDate()) {
      setError('The payment date can’t be in the future. Enter the day it was paid.');
      return;
    }

    const payload = {
      pay_period_id: form.pay_period_id,
      payable_to: form.payable_to.trim(),
      amount: Number(form.amount),
      check_type: checkType,
      check_number: form.check_number.trim() || undefined,
      ...periodPayload(form),
      due_date: form.due_date || null,
      payment_date: form.payment_date || null,
      confirmation_number: caughtUp ? null : form.confirmation_number.trim() || null,
      payment_method: form.payment_method,
      liability_entry_ids: form.liability_entry_ids,
      memo: form.memo.trim() || undefined,
      reference_number: form.reference_number.trim() || undefined,
      description: form.description.trim() || undefined,
    };
    const lineItems = normalizeVoucherLineItems(form.line_items);
    if (form.line_items.length > 0 && lineItems.length !== form.line_items.length) {
      setOptionalOpen(true);
      setError('Each voucher detail line needs an amount, or remove the incomplete line');
      return;
    }
    if (lineItems.length > 0) {
      const lineTotal = lineItems.reduce((sum, item) => sum + item.amount, 0);
      if (Math.abs(lineTotal - Number(form.amount)) > 0.005) {
        setOptionalOpen(true);
        setError('Voucher line items must total the check amount');
        return;
      }
      Object.assign(payload, { line_items_attributes: lineItems });
    }

    const saveOptions = { ...options, ...(form.payment_method === 'check' ? suggestionOption(form.check_number, suggestedNumber) : {}) };
    const submitted = form;
    // Each create gets its own view, so an older one answering late can never
    // act as the current one.
    const view = ++createView.current;
    createInFlight.current = view;
    // Still the client (and the page) the create was started in. Once the
    // client changes or the page closes, the answer belongs to a view that is
    // gone: nothing in the next client's page is reset, reloaded or set.
    const sameClient = () => view === createView.current;
    setCreating(true);
    try {
      const response = await nonEmployeeChecksApi.create(payload, saveOptions);
      const created = response.non_employee_check;
      const number = created.check_number;
      notify({ tone: 'success', message: caughtUp ? `Check to ${payload.payable_to} saved. It isn’t marked paid yet.`
        : submitted.payment_method === 'check' && !number
        ? `Draft check to ${payload.payable_to} saved without a number. Add a number before printing it.`
        : submitted.payment_method === 'check' ? `Check to ${payload.payable_to} created.`
          : `Draft ${submitted.payment_method === 'eftps' ? 'EFTPS ' : ''}payment to ${payload.payable_to} saved.` });
      if (!sameClient()) return;
      // And on the Payments view, where the new payment can be shown.
      const landHere = tabRef.current === 'payments';
      setShowForm(false);
      setQuestion(null);
      setForm(initialFormState());
      setSavedPick(null);
      setSavedConfirm(null);
      if (landHere && paidRoute === 'catch-up' && activeCompanyId) {
        navigate(catchUpPath(created.id, activeCompanyId));
        return;
      }
      // Land on the new payment, outlined, as a payment link does: it may be
      // far down the list or on another page of it.
      if (landHere) {
        linkedRequest.current += 1;
        setLinkedCheck(created);
        setLinkedProblem(null);
        setLinkedLoadedFor(created.id);
        setCreatedPaymentId(created.id);
        // The link changes on the next render; the refs know it now, so nothing
        // reads the payment linked before, and the new one isn't read again.
        focusedPaymentIdRef.current = created.id;
        seededLinkedId.current = created.id;
        setSearchParams(previous => {
          const params = new URLSearchParams(previous);
          params.set('payment', String(created.id));
          return params;
        }, { replace: true });
      }
      refreshRegister();
      await Promise.all([refreshAfterChange({ linked: !landHere }), loadLiabilities()]);
    } catch (err) {
      if (!sameClient()) return;
      const asked = paymentSaveQuestionFromError(err);
      if (asked && formRef.current !== submitted) {
        // The question was about values the person has since changed.
        setQuestion(null);
        setError('Nothing was saved. The form changed while saving; review it and save again.');
        return;
      }
      const counterChanged = asked ? null : counterChangedFromError(err);
      if (asked?.kind === 'suggestion_changed') {
        setSuggestedNumber(asked.suggested);
        setForm(current => ({ ...current, check_number: asked.suggested }));
      }
      if (asked) setQuestion({ question: asked, options: optionsForQuestion(asked, options) });
      else if (counterChanged) {
        setQuestion(null);
        setError(counterChanged);
      } else setError(err instanceof Error ? err.message : 'Failed to create check');
    } finally {
      // A newer view (another client, or the page closed) has its own state.
      if (sameClient()) {
        createInFlight.current = null;
        setCreating(false);
      }
    }
  };

  const answerQuestion = (reason?: string) => {
    if (!question) return;
    void handleCreate(answerOptions(question.question, question.options, reason));
  };

  // fillSuggestion false shows the suggested number beside the empty field
  // (with "Use #N") without writing it in: liability Prepare leaves the
  // number blank, so saving it as is makes a draft.
  const openForm = (next: FormState, { fillSuggestion = true, paid = null }: { fillSuggestion?: boolean; paid?: PayrollLiabilityCenterObligation | null } = {}) => {
    setError(null);
    setShowMissing(false);
    setAlreadyPaid(paid);
    setOptionalOpen(false);
    setQuestion(null);
    setShowForm(true);
    setForm(next);
    formBaseline.current = next;
    setFormSession((session) => session + 1);
    setSavedPick(null);
    setSavedConfirm(null);
    if (next.payment_method !== 'check' || next.check_number !== '') return;
    if (fillSuggestion) void offerSuggestedNumber();
    else void refreshSuggestion();
  };

  const appliedForPicker = useMemo(
    () => (savedPick ? { kind: savedPick.source.kind, id: savedPick.source.id, label: savedPick.source.name } : null),
    [savedPick],
  );

  // Fills the form in from a saved payee or template. Saving it is the same
  // create request as a payment typed by hand; the pick is not sent.
  const applySavedPick = (pick: SavedPick, { force = false }: { force?: boolean } = {}) => {
    // A form being saved is never changed underneath the save.
    if (creating) {
      setSavedConfirm(null);
      return;
    }
    const { source, fields: picked } = pickFields(pick);
    // A payee's usual type brings that type's period, as choosing the type does.
    const fields = pick.kind === 'payee' && picked.check_type ? { ...periodForPayee(form, savedPick, picked.check_type), ...picked } : picked;
    const typed = typedFieldsOverwritten(form, formBaseline.current, savedPick, fields);
    if (typed.length > 0 && !force) {
      setSavedConfirm({ kind: 'replace', pick, label: source.name, fields: typed });
      return;
    }
    const { next, applied } = applyPick(form, savedPick, source, fields);
    setQuestion(null);
    setSavedConfirm(null);
    // Only the prefill fields change; a check number filled in meanwhile stays.
    setForm((current) => withPrefillFields(current, next));
    setSavedPick(applied);
  };

  // Puts back what the form held before the pick. Changes made since are lost, so it asks first.
  const clearSavedPick = ({ force = false }: { force?: boolean } = {}) => {
    if (!savedPick) return;
    const edited = editedSincePick(form, savedPick);
    if (edited.length > 0 && !force) {
      setSavedConfirm({ kind: 'clear', label: savedPick.source.name, fields: edited });
      return;
    }
    setQuestion(null);
    setSavedConfirm(null);
    const cleared = clearPick(form, savedPick);
    // The period a type brought with it goes when that type does.
    const period = periodForNewType({ ...cleared, check_type: form.check_type }, cleared.check_type);
    setForm((current) => withPrefillFields(current, { ...cleared, ...period }));
    setSavedPick(null);
  };

  const handleCloneCheck = (check: NonEmployeeCheck) => {
    openForm(cloneFormState(check));
    window.requestAnimationFrame(() => appScroller().scrollTo({ top: 0, behavior: 'smooth' }));
  };

  // The register shows the same checks (numbers, printed and paid dates),
  // so every saved change reloads it too.
  const refreshRegister = useCallback(() => setCheckRegisterRefreshVersion(value => value + 1), []);

  // Shows the saved payment at once, then reloads the filtered page and its
  // totals: a Mark Paid under the Printed filter leaves the list, and an
  // edited amount changes the total.
  const handleSavedCheck = (updated: NonEmployeeCheck, { refresh = true }: { refresh?: boolean } = {}) => {
    setChecks(prev => prev.map(check => (check.id === updated.id ? updated : check)));
    showLinkedCopy(updated);
    refreshRegister();
    if (refresh) void refreshAfterChange();
  };

  // Prepare on Taxes owed makes the payment on Payments.
  const handlePrepareLiabilities = (obligations: PayrollLiabilityCenterObligation[], { paid = false }: { paid?: boolean } = {}) => {
    setTab('payments');
    const amount = obligations.reduce((sum, obligation) => sum + Math.max(obligation.unreserved_amount, 0), 0);
    const authority = obligations[0]?.authority || '';
    const payableTo = authority === 'Guam Department of Revenue and Taxation' ? 'Treasurer of Guam' : authority;
    openForm({
      ...initialFormState(),
      pay_period_id: obligations.length === 1 ? obligations[0].pay_period_id : null,
      payable_to: payableTo,
      amount: amount.toFixed(2),
      check_type: liabilityPaymentType(obligations),
      // The Treasury is paid on EFTPS, so a payment already made starts there.
      ...(paid && authority === 'United States Treasury' ? { payment_method: 'eftps' as const } : {}),
      payment_period_type: obligations.length === 1 ? 'pay_period' : 'none',
      memo: obligations.length === 1
        ? `Payroll liabilities · PPE ${formatVoucherDate(obligations[0].period_end)}`
        : `Combined payroll liabilities · ${obligations.length} pay periods`,
      description: `Prepared from committed payroll liability journal for ${authority}.`,
      liability_entry_ids: obligations.flatMap((obligation) => obligation.entry_ids),
      line_items: obligations.map((obligation) => ({
        description: `${authority} · PPE ${formatVoucherDate(obligation.period_end)}`,
        reference_number: '',
        service_period: formatDateRange(obligation.period_start, obligation.period_end),
        amount: Math.max(obligation.unreserved_amount, 0).toFixed(2),
      })),
    }, { fillSuggestion: false, paid: paid ? obligations[0] : null });
    window.requestAnimationFrame(() => appScroller().scrollTo({ top: 0, behavior: 'smooth' }));
  };

  const handleMarkPrinted = async (check: NonEmployeeCheck) => {
    setBusyId(check.id);
    try {
      // Marks printed only the check as shown: a renumber or edit since is refused (409).
      const response = await nonEmployeeChecksApi.markPrinted(check);
      handleSavedCheck(response.non_employee_check);
      notify({ tone: 'success', message: 'Check marked printed.' });
      await loadLiabilities();
    } catch (err) {
      const changed = changedChecksFromError(err);
      if (changed) {
        // Show the check as it is now, so the person reviews the current number before marking it.
        await reloadAfterRefusal({ afterSave: true });
        setError(checkChangedMessage(changed, 'marked printed'));
      } else {
        setError(err instanceof Error ? err.message : 'Failed to mark printed');
      }
    } finally {
      setBusyId(null);
    }
  };

  const handleMarkPaid = async () => {
    if (!payingCheck || !paymentDate) return;
    setBusyId(payingCheck.id);
    setError(null);
    try {
      // Records only the payment as the dialog showed it: a renumber or edit since is refused (409).
      const response = await nonEmployeeChecksApi.markPaid(payingCheck, {
        payment_date: paymentDate,
        confirmation_number: paymentConfirmation.trim() || undefined,
      });
      handleSavedCheck(response.non_employee_check);
      notify({ tone: 'success', message: 'Payment marked paid.' });
      setPayingCheck(null);
      setPaymentConfirmation('');
      await loadLiabilities();
    } catch (err) {
      const changed = changedChecksFromError(err);
      if (changed) {
        // Close the dialog and show the payment as saved, so the person
        // confirms the number it has now.
        setPayingCheck(null);
        await reloadAfterRefusal({ afterSave: true });
        setError(checkChangedMessage(changed, 'marked paid'));
        return;
      }
      const message = err instanceof Error ? err.message : 'Failed to mark payment paid';
      const hold = paymentHoldFromError(err);
      if (!hold) {
        setError(message);
        return;
      }
      // Its payroll is on hold, so nothing was recorded: say why, link to
      // where it is cleared, and show the payment as it is now. The server
      // names a hold only while the hold rule is on.
      setPayingCheck(null);
      notify({ tone: 'error', message,
        children: <PaymentHoldNote code={hold.code} companyId={payingCheck.company_id} payPeriodId={hold.payPeriodId} recording /> });
      void reloadAfterRefusal();
    } finally {
      setBusyId(null);
    }
  };

  const openPayrollLink = async (check: NonEmployeeCheck) => {
    setLinkingCheck(check);
    setPayrollMatches([]);
    setSelectedPayrollItemId(null);
    setLinkReason('');
    setRecipientVerified(false);
    setLinkLoading(true);
    setLinkError(null);
    try {
      const response = await nonEmployeeChecksApi.payrollMatches(check.id);
      setPayrollMatches(response.payroll_matches);
      if (response.payroll_matches.length === 1) setSelectedPayrollItemId(response.payroll_matches[0].payroll_item_id);
    } catch (err) {
      setLinkError(err instanceof Error ? err.message : 'Could not load matching payroll checks');
    } finally {
      setLinkLoading(false);
    }
  };

  const confirmPayrollLink = async () => {
    if (!linkingCheck || !selectedPayrollItemId || linkReason.trim().length < 20 || !recipientVerified) return;
    setBusyId(linkingCheck.id);
    setLinkError(null);
    try {
      const response = await nonEmployeeChecksApi.supersedeWithPayrollItem(linkingCheck.id, selectedPayrollItemId, linkReason.trim(), recipientVerified);
      handleSavedCheck(response.non_employee_check, { refresh: false });
      setLinkingCheck(null);
      const linked = 'Check linked to the payroll check it duplicated. It no longer counts as a separate payment.';
      // The link is saved; a list that fails to reload is a warning, not a failed link.
      void reloadLinked();
      await reloadChecks({ afterSave: true }).then(() => notify({ tone: 'success', message: linked }), () => notify({ tone: 'warning', message: refreshWarning(linked) }));
    } catch (err) {
      setLinkError(err instanceof Error ? err.message : 'Could not link this check');
    } finally {
      setBusyId(null);
    }
  };

  const openVoid = (check: NonEmployeeCheck, lost: boolean) => {
    setVoidTarget({ check, lost });
    setBankAnswer('');
    setVoidReason('');
    setReleasedReason('');
    setConfirmedUnsent(false);
    setVoidError(null);
  };

  const closeVoid = () => {
    setVoidTarget(null);
    setVoidError(null);
  };

  const handleVoid = async () => {
    if (!canWrite || !voidTarget || busyId !== null) return;
    const { check, lost } = voidTarget;
    if (!(lost ? bankAnswer : voidReason.trim()) || (check.remittance_settlement_id && !releasedReason) ||
      (check.confirm_destroyed_or_unsent && !(lost ? bankAnswer === 'destroyed_or_never_left' : confirmedUnsent))) return;
    setBusyId(check.id);
    setVoidError(null);
    try {
      const response = await nonEmployeeChecksApi.voidCheck(check.id, {
        expected_check_number: check.check_number ?? null,
        ...(lost && bankAnswer ? { purpose: 'lost_check', bank_stop_payment: bankAnswer } : { reason: voidReason.trim() }),
        ...(releasedReason ? { released_reason: releasedReason } : {}),
        ...(check.confirm_destroyed_or_unsent ? { confirmed_destroyed_or_unsent: lost ? bankAnswer === 'destroyed_or_never_left' : confirmedUnsent } : {}),
      });
      notify({ tone: 'success', message: response.replacement_check
        ? `Check voided. ${check.liability_payment ? 'The new payment reserves the same tax amounts.' : 'The new payment is for the same amount.'} Add its check number before printing.`
        : 'Check voided.' });
      handleSavedCheck(response.non_employee_check, { refresh: false });
      closeVoid();
      if (response.replacement_check) {
        const replacement = response.replacement_check;
        setCreatedPaymentId(replacement.id);
        setTab('payments', replacement.id);
      } else if (lost && isPayrollTaxCheck(check)) {
        setTab('taxes-owed');
      } else if (lost) {
        handleCloneCheck(response.non_employee_check);
      }
      await Promise.all([refreshAfterChange(), loadLiabilities()]);
    } catch (err) {
      setVoidError(err instanceof Error ? err.message : 'Failed to void check');
    } finally {
      setBusyId(null);
    }
  };

  const handleDelete = async (check: NonEmployeeCheck) => {
    setBusyId(check.id);
    try {
      await nonEmployeeChecksApi.delete(check.id);
      notify({ tone: 'success', message: 'Check deleted.' });
      setConfirmingDeleteId(null);
      setChecks(prev => prev.filter(c => c.id !== check.id));
      setLinkedCheck(previous => (previous?.id === check.id ? null : previous));
      // Deleting the payment a link (or a create) opened closes that link:
      // it is gone on purpose, so nothing reads it again or says it's missing.
      if (focusedPaymentIdRef.current === check.id) {
        // Drop a first read of it still on its way, as a create or a saved
        // copy does, so it can't put the deleted payment (or a 404) back.
        linkedRequest.current += 1;
        focusedPaymentIdRef.current = null;
        setCreatedPaymentId(null);
        setSearchParams(previous => { const next = new URLSearchParams(previous); next.delete('payment'); return next; }, { replace: true });
      }
      refreshRegister();
      await Promise.all([refreshAfterChange(), loadLiabilities()]);
    } catch (err) {
      // Someone may have voided or printed it meanwhile; show it as it is
      // now (the reload clears older errors, so this one is set after it).
      setConfirmingDeleteId(null);
      await Promise.all([reloadChecks(), reloadLinked()]);
      setError(err instanceof Error ? err.message : 'Failed to delete check');
    } finally {
      setBusyId(null);
    }
  };

  useEffect(() => {
    previewRequest.current++;
    setPreview(null);
    setPreviewBusyId(null);
    return invalidatePreview;
  }, [activeCompanyId, invalidatePreview]);

  // Only the latest export may download or report: a client switch, or
  // leaving the page, abandons the one on its way and frees the button.
  // Switching away and back to the same client doesn't revive it.
  const exportRequest = useRef(0);
  useEffect(() => () => { exportRequest.current++; }, []);
  // The view a create was started in: a client switch or leaving the page
  // ends it, so a create answering after that never moves the page (or the
  // next client's page) to the payment it made.
  const createView = useRef(0);
  // The view whose create is still out, if any.
  const createInFlight = useRef<number | null>(null);
  useEffect(() => () => { createView.current++; }, []);
  useEffect(() => {
    void activeCompanyId;
    // The next client starts with no create out; one still out for the last
    // client answers into nothing here.
    createView.current++;
    createInFlight.current = null;
    setCreating(false);
  }, [activeCompanyId]);
  useEffect(() => {
    void activeCompanyId;
    exportRequest.current++;
    setExporting(false);
  }, [activeCompanyId]);

  const openPreview = async (check: NonEmployeeCheck, voucher = false) => {
    const request = ++previewRequest.current;
    const scope = currentPreviewCompany.current;
    setPreviewBusyId(check.id);
    try {
      const blob = await forPurpose('view', () => voucher ? nonEmployeeChecksApi.voucherPdf(check)
        : nonEmployeeChecksApi.checkPdf(check, company?.check_stock_type === 'first_hawaiian_4up' ? { startingSlot } : undefined));
      if (request !== previewRequest.current || scope !== currentPreviewCompany.current) return;
      setPreview({ blob,
        filename: voucher ? `payment_voucher_${check.id}.pdf` : `ne_check_${check.check_number || check.id}.pdf`,
        title: voucher ? 'Payment voucher' : 'Check preview',
        note: `${check.payable_to} · ${formatCurrency(Number(check.amount))} · Check #${check.check_number || '-'}` });
    } catch (err) {
      if (request !== previewRequest.current || scope !== currentPreviewCompany.current) return;
      const changed = changedChecksFromError(err);
      if (changed) {
        // The check was renumbered or saved since the list showed it: show
        // it as saved, so the person previews the number it has now.
        await reloadAfterRefusal({ afterSave: true });
        if (request === previewRequest.current && scope === currentPreviewCompany.current) setError(checkChangedMessage(changed, voucher ? 'shown' : 'printed'));
      } else {
        const hold = paymentHoldFromError(err);
        const message = err instanceof Error ? err.message : 'Failed to generate PDF';
        // Its payroll is on hold: no open copy stays, and the refusal links to
        // where the hold is cleared.
        if (hold) {
          setPreview(null);
          notify({ tone: 'error', message, children: <PaymentHoldNote code={hold.code} companyId={check.company_id} payPeriodId={hold.payPeriodId} /> });
          void reloadAfterRefusal();
        } else setError(message);
      }
    } finally {
      if (request === previewRequest.current && scope === currentPreviewCompany.current) setPreviewBusyId(null);
    }
  };

  const handlePreview = (check: NonEmployeeCheck) => openPreview(check);
  const handleVoucherPreview = (check: NonEmployeeCheck) => openPreview(check, true);
  const closePreview = () => {
    previewRequest.current++;
    setPreview(null);
    setPreviewBusyId(null);
  };

  // Every payment the filters match, from the server: never just this page.
  const exportPaymentsCsv = async () => {
    const request = ++exportRequest.current;
    const latest = () => request === exportRequest.current;
    setExporting(true);
    try {
      const result = await nonEmployeeChecksApi.exportCsv(listFilters);
      // Another client was chosen, or the page closed, while the file was
      // coming: it is the old client's file, so it isn't saved.
      if (!latest()) return;
      const url = URL.createObjectURL(result.blob);
      const link = document.createElement('a');
      link.href = url;
      link.download = stagingFilename(result.filename || `checks_payments_${guamBusinessDate()}.csv`);
      document.body.appendChild(link);
      link.click();
      link.remove();
      setTimeout(() => URL.revokeObjectURL(url), 100);
    } catch (err) {
      if (!latest()) return;
      setError(err instanceof Error ? err.message : 'Could not export the payments');
    } finally {
      if (latest()) setExporting(false);
    }
  };

  const toggleExpanded = (id: number) => {
    setExpandedIds(prev => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id); else next.add(id);
      return next;
    });
  };

  // Choosing Void, Lost check or Delete opens a question under the row: focus
  // goes to it from the menu, and back to the row's More button on Cancel.
  const actionPanelRef = useRef<HTMLDivElement>(null);
  const openPanel = voidTarget ? `void-${voidTarget.check.id}-${voidTarget.lost}` : confirmingDeleteId ? `delete-${confirmingDeleteId}` : null;
  useEffect(() => {
    if (openPanel) actionPanelRef.current?.focus();
  }, [openPanel]);
  const focusActions = (id: number) => {
    const row = `[data-payment-id="${id}"]`;
    document.querySelector<HTMLElement>(`${row} [aria-haspopup="menu"]`)?.focus();
  };

  // What a payment offers, the same in the list and on a linked payment: the
  // one thing most likely to be next as a button, and the rest under More.
  const renderActions = (check: NonEmployeeCheck) => {
    const paper = check.payment_method === 'check';
    const open = !check.voided && !check.supersession;
    const canVoid = open && paymentStatusWord(check) !== 'cleared';
    const taxCheck = isPayrollTaxCheck(check);
    const draft = open && isUnnumberedDraft(check);
    const printFirst = paper && !['prepared', 'printed'].includes(check.check_status);
    const icon = 'h-4 w-4';
    const actions: ActionMenuItem[] = [];
    if (paper && !check.supersession) actions.push({ key: 'preview', label: 'Preview', icon: <FileText className={icon} />,
      unavailable: hasNoCheckToPreview(check) ? previewBlockedReason(check) : undefined, onSelect: () => void handlePreview(check) });
    actions.push({ key: 'voucher', label: 'Voucher', icon: <FileText className={icon} />, onSelect: () => void handleVoucherPreview(check) });
    if (canWrite) {
      // A caught-up payment was issued outside the app: the server refuses to print it.
      if (open && !check.pay_period_id && paper && !check.printed_at && !check.caught_up) actions.push({ key: 'mark-printed', label: 'Mark Printed', icon: <Printer className={icon} />,
        unavailable: check.check_number ? undefined : 'Add a check number before printing', onSelect: () => void handleMarkPrinted(check) });
      if (open && !check.paid_at) actions.push({ key: 'mark-paid', label: 'Mark Paid', icon: <CheckCircle2 className={icon} />,
        unavailable: !printFirst ? undefined : check.pay_period_id ? 'Get the check ready in Print checks first' : 'Record the physical print first',
        onSelect: (trigger) => {
          payingTrigger.current = trigger;
          setPayingCheck(check);
          setPaymentDate(check.payment_date || guamBusinessDate());
          setPaymentConfirmation(check.confirmation_number || '');
        } });
      if (open && !check.pay_period_id && check.printed_at && !check.paid_at && paper && !check.liability_payment) {
        actions.push({ key: 'link', label: 'Link payroll duplicate', icon: <Link2 className={icon} />, onSelect: () => void openPayrollLink(check) });
      }
      if (open) actions.push({ key: 'edit', label: draft ? 'Add check number' : check.paid_at ? 'Edit memo and notes' : 'Edit', icon: <Pencil className={icon} />, onSelect: () => setEditingCheck(check) });
      if (!check.supersession && !taxCheck) actions.push({ key: 'clone', label: 'Clone', icon: <Copy className={icon} />, onSelect: () => handleCloneCheck(check) });
      if (check.voided && taxCheck) actions.push({ key: 'taxes-owed', label: 'View taxes owed', icon: <Landmark className={icon} />, onSelect: () => setTab('taxes-owed') });
      if (canVoid && voidingId !== check.id) {
        if (paper && check.check_number) actions.push({ key: 'lost', label: LOST_CHECK_LABEL, ariaLabel: `${LOST_CHECK_LABEL} #${check.check_number} to ${check.payable_to}`, icon: <CircleHelp className={icon} />, onSelect: () => openVoid(check, true) });
        actions.push({ key: 'void', label: check.remittance_settlement_id ? 'Void payment record' : 'Void', tone: 'danger', icon: <Ban className={icon} />, onSelect: () => openVoid(check, false) });
      }
      // A payment with catch-up history, even a reversed one, is kept for it: Void only.
      if (!check.liability_payment && !check.catch_up_history && !check.printed_at && !check.prepared_at && !check.paid_at && !check.voided && confirmingDeleteId !== check.id) {
        actions.push({ key: 'delete', label: 'Delete', ariaLabel: `Delete the payment to ${check.payable_to}`, tone: 'danger', icon: <Trash2 className={icon} />, onSelect: () => setConfirmingDeleteId(check.id) });
      }
    }
    const ready = (key: string) => actions.find((action) => action.key === key && !action.unavailable);
    // Mark Paid comes next once a check is printed (or ready in its pay run), and at once for an electronic payment.
    const main = (draft ? ready('edit') : undefined) ?? ready('taxes-owed')
      ?? (!paper || check.printed_at || check.pay_period_id ? ready('mark-paid') : undefined) ?? ready('preview') ?? ready('voucher');
    const busy = busyId === check.id || previewBusyId === check.id;
    return (
      <div className="flex gap-2 xl:justify-end">
        {main && <Button size="sm" variant={['mark-paid', 'edit'].includes(main.key) ? 'primary' : 'outline'} className="flex-1 sm:flex-none" disabled={busy}
          onClick={(event) => main.onSelect?.(event.currentTarget)}>
          <span className="mr-1.5 [&_svg]:h-3.5 [&_svg]:w-3.5">{main.icon}</span> {main.label}
        </Button>}
        <ActionMenu className="flex-1 sm:flex-none" ariaLabel={`More actions for the payment to ${check.payable_to}`} menuLabel={`Payment to ${check.payable_to}`}
          disabled={busy} items={actions.filter((action) => action !== main)} />
      </div>
    );
  };

  // The question Void, Lost check or Delete asks before it does anything.
  const renderQuestion = (check: NonEmployeeCheck) => {
    const reviewed = voidTarget?.check;
    const lost = voidTarget?.lost;
    const taxCheck = isPayrollTaxCheck(check);
    const canVoid = !check.voided && !check.supersession && paymentStatusWord(check) !== 'cleared';
    if (!canWrite || !((canVoid && voidingId === check.id) || confirmingDeleteId === check.id)) return null;
    return (
      <div className="px-4 pb-4">
        {canVoid && reviewed && voidingId === check.id && (
          <div ref={actionPanelRef} tabIndex={-1} role="group" aria-label={lost ? `${LOST_CHECK_LABEL} #${check.check_number}` : `Void the payment to ${check.payable_to}`}
            className="max-w-lg space-y-3 rounded-lg border border-neutral-200 bg-white p-3 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
            {lost && reviewed.check_number ? (
              <>
                <p className="text-sm font-semibold">Lost, stolen or damaged check #{reviewed.check_number}</p>
                <p className="text-sm text-neutral-700">
                  {hasPaymentExposureRecord(reviewed)
                    ? 'Payroll has a record of this check being saved for printing, printed or issued. It may already be on paper.'
                    : 'Payroll has no record of this check being printed or issued. Was it printed outside Payroll?'}
                  {' '}Ask the bank to stop payment if the check was lost or stolen.
                </p>
                <StopPaymentQuestion checkNumber={reviewed.check_number} value={bankAnswer} onChange={setBankAnswer} disabled={busyId === check.id} />
                <p className="text-sm text-neutral-700">
                  {taxCheck && !reviewed.remittance_settlement_id && !reviewed.confirm_destroyed_or_unsent
                    ? `${check.liability_payment ? 'The new payment reserves the same tax amounts.' : 'The new payment is for the same amount.'} Add its check number before printing.`
                    : taxCheck
                      ? 'After you void this check, use Taxes owed to prepare a payment for the same tax amounts.'
                      : 'When you confirm, you can review the details for the new payment.'}
                </p>
              </>
            ) : <Input aria-label="Void reason" placeholder="Void reason" value={voidReason} onChange={e => setVoidReason(e.target.value)} />}
            {reviewed.remittance_settlement_id && <PaymentReleaseReasonSelect paper={reviewed.payment_method === 'check'} value={releasedReason} onChange={setReleasedReason} />}
            {reviewed.confirm_destroyed_or_unsent && !lost && (
              <label className="flex items-center gap-2 text-sm">
                <input type="checkbox" checked={confirmedUnsent} onChange={(event) => setConfirmedUnsent(event.target.checked)} />
                This check was destroyed or never sent
              </label>
            )}
            {reviewed.confirm_destroyed_or_unsent && lost && <p className="text-sm text-neutral-700">To void this check here, it must have been destroyed or never sent.</p>}
            {voidError && <ActionFeedback retryKey={voidErrorAttempt} tone="error" message={voidError} />}
            <div className="flex flex-wrap gap-2">
              <Button size="sm" variant="destructive" onClick={() => void handleVoid()} disabled={busyId === check.id || !(lost ? bankAnswer : voidReason.trim()) || (!!reviewed.remittance_settlement_id && !releasedReason) || (!!reviewed.confirm_destroyed_or_unsent && !(lost ? bankAnswer === 'destroyed_or_never_left' : confirmedUnsent))}>Confirm</Button>
              <Button size="sm" variant="outline" disabled={busyId === check.id} onClick={() => { closeVoid(); focusActions(check.id); }}>Cancel</Button>
            </div>
          </div>
        )}
        {confirmingDeleteId === check.id && (
          <div ref={actionPanelRef} tabIndex={-1} role="group" aria-label={`Delete the payment to ${check.payable_to}?`}
            className="flex flex-col gap-2 rounded-xl border border-red-200 bg-red-50 p-3 text-sm text-red-900 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:flex-row sm:items-center">
            <span>Delete this unprinted payment? It is removed, not voided.</span>
            <div className="grid grid-cols-2 gap-2 sm:flex">
              <Button size="sm" variant="outline" onClick={() => { setConfirmingDeleteId(null); focusActions(check.id); }} disabled={busyId === check.id}>Keep it</Button>
              <Button size="sm" variant="destructive" onClick={() => void handleDelete(check)} loading={busyId === check.id} loadingLabel="Deleting…">Delete payment</Button>
            </div>
          </div>
        )}
      </div>
    );
  };

  const renderRow = (check: NonEmployeeCheck, { pinned = false }: { pinned?: boolean } = {}) => {
    const status = paymentStatusWord(check);
    const expanded = expandedIds.has(check.id);
    const linked = check.id === focusedPaymentId;
    const detailsId = `payment-details-${pinned ? 'linked-' : ''}${check.id}`;
    return (
      <div key={check.id} ref={linked ? linkedPaymentRef : undefined} data-payment-id={check.id} data-linked-payment={linked || undefined}
        className={cn(check.voided ? 'bg-red-50' : check.supersession ? 'bg-blue-50' : 'bg-white', linked && 'ring-2 ring-inset ring-primary-400')}>
        <div className="flex flex-col gap-3 p-4 xl:flex-row xl:items-center xl:justify-between">
          <div className="min-w-0">
            <div className="flex flex-wrap items-center gap-2">
              <span className="font-medium text-neutral-900 [overflow-wrap:anywhere]">{check.payable_to}</span>
              <Badge variant={PAYMENT_STATUS[status].tone}>{PAYMENT_STATUS[status].label}</Badge>
              {check.issued_outside_app && <Badge variant="outline">{OUTSIDE_APP.label}</Badge>}
              <Badge variant="outline">{paymentTypeName(check.check_type, check.payable_to)}</Badge>
              {check.liability_payment && <Badge variant="outline">{liabilityBadgeLabel(check)}</Badge>}
            </div>
            <div className="mt-1 flex flex-wrap gap-x-4 gap-y-1 text-xs text-neutral-600">
              <span className="font-semibold text-neutral-900">{formatCurrency(Number(check.amount))}</span>
              <span>{check.payment_method === 'check' ? check.check_number ? `Check #${check.check_number}` : isUnnumberedDraft(check) ? 'Draft · no check number yet' : 'No check number' : check.payment_method.toUpperCase()}</span>
              <span>{check.pay_period ? payPeriodEnding(check.pay_period.end_date) : periodLabel(check)}</span>
              {check.payment_date && <span>{check.paid_at ? 'Paid' : 'Payment date'} {formatDate(check.payment_date)}</span>}
              {check.due_date && !check.paid_at && <span>Due {formatDate(check.due_date)}</span>}
            </div>
            {(check.memo || check.description) && (
              <p className="mt-1 max-w-3xl truncate text-sm text-neutral-600">{check.memo || check.description}</p>
            )}
          </div>
          <div className="flex flex-col gap-2 xl:shrink-0 xl:items-end">
            {renderActions(check)}
            <Button size="sm" variant="ghost" className="self-start xl:self-end" aria-expanded={expanded} aria-controls={detailsId}
              onClick={() => toggleExpanded(check.id)}>
              <ChevronDown className={cn('mr-1.5 h-3.5 w-3.5 transition-transform motion-reduce:transition-none', expanded && 'rotate-180')} aria-hidden="true" />
              {expanded ? 'Hide details' : 'Details'}
              <span className="sr-only"> for the payment to {check.payable_to}</span>
            </Button>
          </div>
        </div>
        {renderQuestion(check)}
        {expanded && <div id={detailsId}><PaymentDetails check={check} periodLabel={periodLabel(check)} /></div>}
      </div>
    );
  };

  // What Payroll says is owed for the tax payment being written.
  const owedNow = showForm ? taxPaymentOwed(liabilityCenter, activeCompanyId, form) : null;
  const owedWarning = owedNow && amountQuestion(owedNow, form.amount);

  // A tax is paid for a period, so its fields show with the rest; for anything
  // else they wait under More details unless one is already set.
  const periodUpFront = TAX_TYPES.includes(form.check_type) || form.payment_period_type !== 'none';
  const periodFields = <>
              <Select
                label="Tax/reporting period"
                value={form.payment_period_type}
                disabled={form.liability_entry_ids.length > 0 && form.pay_period_id !== null}
                onChange={e => editForm(p => ({
                  ...p,
                  payment_period_type: e.target.value as PaymentPeriodType,
                  pay_period_id: e.target.value === 'pay_period' ? p.pay_period_id : null,
                }))}
              >
                {form.pay_period_id !== null && <option value="pay_period">Pay period</option>}
                {(['none', 'month', 'quarter', 'year'] as PaymentPeriodType[]).map(type => <option key={type} value={type}>{PERIOD_LABELS[type]}</option>)}
              </Select>
              {(['month', 'quarter', 'year'] as PaymentPeriodType[]).includes(form.payment_period_type) && (
                <Input
                  label="Tax year"
                  placeholder="e.g., 2026"
                  inputMode="numeric"
                  value={form.tax_year}
                  onChange={e => editForm(p => ({ ...p, tax_year: e.target.value }))}
                />
              )}
              {form.payment_period_type === 'quarter' && (
                <Select
                  label="Tax quarter"
                  value={form.tax_quarter}
                  onChange={e => editForm(p => ({ ...p, tax_quarter: e.target.value }))}
                >
                  {[1, 2, 3, 4].map(q => <option key={q} value={q}>Q{q}</option>)}
                </Select>
              )}
              {form.payment_period_type === 'month' && (
                <Select
                  label="Tax month"
                  value={form.tax_month}
                  onChange={e => editForm(p => ({ ...p, tax_month: e.target.value }))}
                >
                  {Array.from({ length: 12 }, (_, i) => i + 1).map(month => <option key={month} value={month}>{new Date(2026, month - 1, 1).toLocaleString(undefined, { month: 'long' })}</option>)}
                </Select>
              )}
  </>;
  const optionalFilled = [form.due_date && 'due date', !caughtUp && form.confirmation_number.trim() && 'confirmation number', form.reference_number.trim() && 'reference',
    form.description.trim() && 'description', form.line_items.length > 0 && 'detail lines'].filter(Boolean);

  const filtering = statusFilter !== 'active' || typeFilter !== 'all' || Boolean(query) || Boolean(fromDate) || Boolean(toDate);
  const closeLink = () => {
    // A later link to the same payment is a link, not "your new payment".
    setCreatedPaymentId(null);
    setSearchParams(previous => { const next = new URLSearchParams(previous); next.delete('payment'); return next; });
  };
  const activeTab = TABS.find(item => item.id === tab) ?? TABS[0];
  const onTabKeyDown = (event: React.KeyboardEvent<HTMLDivElement>) => {
    const at = TABS.findIndex(item => item.id === tab);
    const next = event.key === 'ArrowRight' ? TABS[(at + 1) % TABS.length]
      : event.key === 'ArrowLeft' ? TABS[(at - 1 + TABS.length) % TABS.length]
        : event.key === 'Home' ? TABS[0]
          : event.key === 'End' ? TABS[TABS.length - 1]
            : null;
    if (!next) return;
    event.preventDefault();
    setTab(next.id);
    window.requestAnimationFrame(() => document.getElementById(`checks-payments-${next.id}-tab`)?.focus());
  };

  return (
    <div className="min-h-full bg-neutral-50">
      <Header
        title="Payments & check register"
        description="Prepare tax and other payments, track the payroll taxes owed, and match every paper check to the bank. Paychecks are printed from each payday's Paychecks tab."
        actions={
          <>
            {canUsePrinterProfiles && (
              <Link
                to="/check-settings"
                className="inline-flex min-h-11 w-full items-center justify-center rounded-xl border border-neutral-300 bg-white px-3.5 py-2 text-sm font-semibold text-neutral-800 shadow-sm hover:bg-neutral-50 sm:w-auto"
              >
                <Printer className="mr-1.5 h-4 w-4" aria-hidden="true" /> Check printing setup
              </Link>
            )}
            {canWrite && tab === 'payments' && <CatchUpMenu />}
            {/* While the form is open its own Cancel closes it. */}
            {canWrite && tab === 'payments' && !showForm && <Button onClick={() => openForm(initialFormState())}>New payment</Button>}
          </>
        }
      />

      <div ref={pageRef} className="min-w-0 space-y-4 p-4 sm:p-6 lg:p-8">
        <div className="space-y-2">
          <div role="tablist" aria-label="Payments & check register" onKeyDown={onTabKeyDown}
            className="grid grid-cols-3 gap-1 rounded-2xl bg-neutral-100 p-1 sm:inline-grid sm:w-auto">
            {TABS.map(item => (
              <button
                key={item.id}
                id={`checks-payments-${item.id}-tab`}
                type="button"
                role="tab"
                aria-selected={tab === item.id}
                aria-controls={tab === item.id ? `checks-payments-${item.id}-panel` : undefined}
                tabIndex={tab === item.id ? 0 : -1}
                onClick={() => setTab(item.id)}
                className={cn(
                  'min-h-11 rounded-xl px-2 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:px-4',
                  tab === item.id ? 'bg-white text-neutral-950 shadow-sm' : 'text-neutral-600 hover:text-neutral-900',
                )}
              >
                {item.label}
              </button>
            ))}
          </div>
          <p className="text-sm text-neutral-600">{activeTab.purpose}</p>
        </div>

        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />
        )}

        <div role="tabpanel" id={`checks-payments-${tab}-panel`} aria-labelledby={`checks-payments-${tab}-tab`} className="min-w-0 space-y-4">
        {tab === 'payments' && <>
        {showForm && (
          <Card className="p-4 sm:p-5">
            <h2 className="text-base font-semibold text-neutral-950">New payment</h2>
            <p className="mb-4 mt-1 text-sm text-neutral-600">Fields marked <span className="text-danger-700">*</span> are required.</p>
            {form.liability_entry_ids.length > 0 && (
              <div className="mb-4 rounded-xl border border-primary-200 bg-primary-50 p-4 text-sm leading-6 text-primary-950">
                <p className="font-semibold">Pays the taxes owed for {form.line_items.length} payday{form.line_items.length === 1 ? '' : 's'}{owedNow ? `: ${paydayList(owedNow.paydays)}` : ''}</p>
                {paidRoute
                  ? <ol className="mt-1 list-inside list-decimal">
                      {paidSteps(paidRoute, form.payment_method).map((step) => <li key={step}>{step}</li>)}
                    </ol>
                  : <p className="mt-1">Nothing is paid yet. It counts as paid only after you choose Mark Paid on the saved payment.</p>}
                {caughtUp && form.confirmation_number.trim() && (
                  <div role="status" className="mt-3 border-t border-primary-200 pt-3">
                    <p>A paper check is saved without a confirmation number, so “{form.confirmation_number.trim()}” won’t be kept.</p>
                    <Button type="button" size="sm" variant="outline" className="mt-2" onClick={() => editForm(p => ({
                      ...p, reference_number: [p.reference_number, p.confirmation_number].map(part => part.trim()).filter(Boolean).join(' · '), confirmation_number: '',
                    }))}>Keep it as the reference number</Button>
                  </div>
                )}
              </div>
            )}
            {form.liability_entry_ids.length === 0 && form.pay_period_id === null && activeCompanyId && (
              <div className="mb-4">
                <SavedPaymentPicker
                  key={`${activeCompanyId}-${formSession}`}
                  companyId={activeCompanyId}
                  disabled={creating}
                  applied={appliedForPicker}
                  onPick={(pick) => applySavedPick(pick)}
                  onClear={() => clearSavedPick()}
                  note={savedPick && <SavedPickNote pick={savedPick} form={form} />}
                />
              </div>
            )}
            {/* Payable to and Memo take two columns, so a payee's name fits at laptop
                widths, and Memo sits near the top, where a template's memo is seen
                to change with the period. */}
            <div className="grid grid-cols-1 gap-4 md:grid-cols-4">
              <div className={cn('md:col-span-4 md:max-w-md', REQUIRED_LABEL)}>
                <Select
                  id={REQUIRED_IDS.type}
                  label="What is this payment for?"
                  aria-required="true"
                  placeholder="Choose one"
                  value={form.check_type}
                  error={showMissing && !form.check_type ? 'Choose what this payment is for.' : undefined}
                  onChange={e => {
                    const type = e.target.value as NonEmployeeCheckType;
                    editForm(p => ({ ...p, ...periodForNewType(p, type), check_type: type }));
                  }}
                >
                  {STANDALONE_TYPES.map(type => <option key={type} value={type}>{paymentTypeName(type, form.payable_to)}</option>)}
                </Select>
              </div>
              <div className={cn('md:col-span-2', REQUIRED_LABEL)}>
                <Input
                  id={REQUIRED_IDS.payee}
                  label="Payable to"
                  aria-required="true"
                  placeholder="e.g., Treasurer of Guam"
                  helperText={form.liability_entry_ids.length > 0 ? 'Set by the taxes owed you chose.' : undefined}
                  error={showMissing && !form.payable_to.trim() ? 'Enter who the payment is to.' : undefined}
                  value={form.payable_to}
                  disabled={form.liability_entry_ids.length > 0}
                  onChange={e => editForm(p => ({ ...p, payable_to: e.target.value }))}
                />
              </div>
              <div className={cn('space-y-1.5', REQUIRED_LABEL)}>
                <label htmlFor={REQUIRED_IDS.amount} className={FIELD_LABEL}>Amount</label>
                <NumericInput
                  id={REQUIRED_IDS.amount}
                  aria-required="true"
                  aria-invalid={showMissing && !form.amount}
                  aria-describedby={[showMissing && !form.amount && `${REQUIRED_IDS.amount}-error`, owedNow && 'new-payment-owed'].filter(Boolean).join(' ') || undefined}
                  placeholder="e.g., 256.78"
                  min={0.01}
                  fixedDecimalsOnBlur={2}
                  value={form.amount === '' ? null : Number(form.amount)}
                  onValueChange={value => editForm(p => ({ ...p, amount: value == null ? '' : String(value) }))}
                />
                {showMissing && !form.amount && <p id={`${REQUIRED_IDS.amount}-error`} className="text-sm text-danger-600">Enter the amount.</p>}
                {owedNow && <p id="new-payment-owed" className="text-sm text-neutral-700">Owed: <span className="font-semibold tabular-nums text-neutral-950">{formatCurrency(owedNow.owed + owedNow.prepared)}</span>{owedNow.prepared > 0 && `, with ${formatCurrency(owedNow.prepared)} already in a payment`}</p>}
              </div>
              <Input
                label="Payment date"
                helperText={paidRoute ? 'The day it was paid.' : form.payment_method === 'check' ? 'The date on the check.' : 'The day you plan to pay.'}
                max={paidRoute ? guamBusinessDate() : undefined}
                type="date"
                value={form.payment_date}
                onChange={e => editForm(p => ({ ...p, payment_date: e.target.value }))}
              />
              <div className="md:col-span-2">
                <Input
                  label="Memo"
                  placeholder="e.g., May GRT payment"
                  value={form.memo}
                  onChange={e => editForm(p => ({ ...p, memo: e.target.value }))}
                />
              </div>
              <Select
                label="Payment method"
                value={form.payment_method}
                onChange={e => {
                  const method = e.target.value as OutgoingPaymentMethod;
                  editForm(p => ({ ...p, payment_method: method, check_number: method === 'check' ? p.check_number || suggestedNumber || '' : '' }));
                  if (method === 'check' && !suggestedNumber) void offerSuggestedNumber();
                }}
              >
                <option value="check">Paper check</option>
                <option value="ach">ACH</option>
                <option value="eftps">EFTPS</option>
                <option value="wire">Wire</option>
                <option value="card">Card</option>
                <option value="cash">Cash</option>
                <option value="other">Other</option>
              </Select>
              {form.payment_method === 'check' && <CheckNumberSuggestionField
                  value={form.check_number}
                  suggested={suggestedNumber}
                  onChange={value => { markNumberEdited(); editForm(p => ({ ...p, check_number: value })); }}
                />}
              {periodUpFront && periodFields}
            </div>
            <div role="status">
              {owedNow && !owedNow.linked && (
                <div className="mt-4 rounded-xl border border-primary-200 bg-primary-50 p-4 text-sm leading-6 text-primary-950">
                  {owedNow.paydays.length > 0
                    && <p>Payroll shows {formatCurrency(owedNow.owed)} owed to {owedNow.office}{owedNow.prepared > 0 && ' that isn’t in a payment yet,'} for {owedNow.paydays.length === 1 ? 'the payday ' : ''}{paydayList(owedNow.paydays)}.</p>}
                  {owedNow.prepared > 0
                    && <p className={owedNow.paydays.length > 0 ? 'mt-1' : undefined}>{owedNow.paydays.length > 0 ? 'Another ' : ''}{formatCurrency(owedNow.prepared)} owed to {owedNow.paydays.length > 0 ? 'them' : owedNow.office} is already in a payment that isn’t marked paid. Mark it paid on Payments once the money has gone out.</p>}
                  {owedNow.paydays.length === 0 && owedNow.prepared === 0 && <p>Payroll shows nothing owed to {owedNow.office} right now.</p>}
                  {owedNow.paydays.length > 0 && <>
                    <p className="mt-1">A payment typed here doesn’t mark those taxes paid. Start from Taxes owed so it does.</p>
                    <Button type="button" size="sm" variant="outline" className="mt-2" onClick={() => setTab('taxes-owed')}>Choose from taxes owed</Button>
                  </>}
                </div>
              )}
              {owedWarning && <p className="mt-4 rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm font-medium text-warning-900">{owedWarning}</p>}
            </div>
            {form.check_type === 'grt' && (
              <div className="mt-4 rounded-xl border border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-900">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <p className="font-semibold">GRT / Business Privilege Tax workflow</p>
                  <div className="flex flex-wrap gap-2 text-xs font-medium">
                    <a href={DRT.GUAMTAX_HOME} target="_blank" rel="noopener noreferrer" className="text-blue-700 underline underline-offset-2">Open GuamTax</a>
                    <a href={DRT.GUAMTAX_GRT_HELP} target="_blank" rel="noopener noreferrer" className="text-blue-700 underline underline-offset-2">GRT filing help</a>
                    <a href={DRT.BPT_EFILE_GUIDANCE_PDF} target="_blank" rel="noopener noreferrer" className="text-blue-700 underline underline-offset-2">BPT e-file guidance</a>
                  </div>
                </div>
                <ul className="mt-1 list-inside list-disc space-y-1">
                  <li>Total the client’s gross receipts/payments received for the filing month from the accounting records.</li>
                  <li>File the monthly GRT/BPT return through GuamTax.com; GuamTax calculates the tax due from the entered values.</li>
                  <li>Create this check for the GuamTax balance due, payable to Treasurer of Guam when paying in person.</li>
                  <li>If paying in person, bring two printed copies of the e-filed return: one for DRT/Treasurer and one stamped copy for the firm/client file.</li>
                  <li>Record the GuamTax confirmation number and keep this separate from payroll income tax payments (Form 500).</li>
                </ul>
              </div>
            )}
            <details className="group mt-4 rounded-xl border border-neutral-200" open={optionalOpen} onToggle={event => setOptionalOpen(event.currentTarget.open)}>
              <summary className="flex min-h-11 cursor-pointer list-none items-center gap-2 rounded-xl px-4 py-2 text-sm font-semibold text-neutral-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 [&::-webkit-details-marker]:hidden">
                <span>More details <span className="font-normal text-neutral-600">(optional){optionalFilled.length > 0 && ` · filled in: ${optionalFilled.join(', ')}`}</span></span>
                <ChevronDown aria-hidden="true" className="ml-auto h-4 w-4 shrink-0 group-open:rotate-180" />
              </summary>
              <div className="px-4 pb-4 pt-2">
            <div className="grid grid-cols-1 gap-4 md:grid-cols-3">
              {!periodUpFront && periodFields}
              <Input
                label="Due date"
                helperText="Deadline for the tax bill or obligation."
                type="date"
                value={form.due_date}
                onChange={e => editForm(p => ({ ...p, due_date: e.target.value }))}
              />
              {!caughtUp && <Input
                label="Confirmation number"
                placeholder="e.g., GRT-2026-05"
                value={form.confirmation_number}
                onChange={e => editForm(p => ({ ...p, confirmation_number: e.target.value }))}
              />}
              <Input
                label="Reference number"
                placeholder="e.g., invoice or tax voucher #"
                value={form.reference_number}
                onChange={e => editForm(p => ({ ...p, reference_number: e.target.value }))}
              />
            </div>
            <FormField label="Description" className="mt-4">
              <textarea
                className={`${fieldClassName} min-h-[88px] w-full border border-neutral-300 bg-white px-3.5 py-2.5 text-sm text-neutral-900 shadow-sm transition-all duration-200 placeholder:text-neutral-400 focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200`}
                rows={2}
                placeholder="e.g., Notes about what this payment covers or how it was calculated"
                value={form.description}
                onChange={e => editForm(p => ({ ...p, description: e.target.value }))}
              />
            </FormField>
            <VoucherLineItemsEditor
              items={form.line_items}
              amount={form.amount}
              onChange={line_items => editForm(p => ({ ...p, line_items }))}
              className="mt-4"
            />
              </div>
            </details>
            {form.payment_method === 'check' && !caughtUp && <div className="mt-4 rounded-xl border border-primary-100 bg-primary-50 p-4 text-sm text-primary-900">
              This prints on the same check paper, with the same printer setup, as paychecks.
              Test on plain paper before you print on a real check.
              {canUsePrinterProfiles && (
                <Link to="/check-settings" className="ml-1 font-medium text-blue-700 underline underline-offset-2">
                  Open Check printing setup
                </Link>
              )}
            </div>}
            {question && (
              <div className="mt-4">
                <PaymentSaveQuestionPanel
                  question={question.question}
                  saving={creating}
                  onAnswer={answerQuestion}
                  onCancel={() => setQuestion(null)}
                />
              </div>
            )}
            {/* Stays on screen while the form scrolls, so saving is never out of sight. */}
            <div className="sticky bottom-(--app-sticky-bottom) z-10 -mx-4 -mb-4 mt-4 grid grid-cols-2 gap-2 rounded-b-xl border-t border-neutral-200 bg-white px-4 pb-[max(0.75rem,env(safe-area-inset-bottom))] pt-3 sm:-mx-5 sm:-mb-5 sm:flex sm:px-5">
              <Button onClick={() => void handleCreate()} disabled={creating}>{creating ? 'Creating...' : paidRoute === 'catch-up' ? 'Save and continue' : form.liability_entry_ids.length > 0 ? 'Prepare payment' : 'Create payment'}</Button>
              <Button variant="outline" onClick={() => { setShowForm(false); setQuestion(null); }} disabled={creating}>Cancel</Button>
            </div>
          </Card>
        )}

        <FilterRow label="Filter payments"
          activeCount={Number(typeFilter !== 'all') + Number(statusFilter !== 'active') + Number(Boolean(fromDate || toDate))}
          search={
            <label className="relative block">
              <span className="sr-only">Search payments</span>
              <Search aria-hidden="true" className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" />
              <input
                type="search"
                aria-label="Search payments"
                className={cn(FILTER_CONTROL, 'pl-9 lg:w-full')}
                placeholder="Payee, number, memo or confirmation"
                value={search}
                onChange={e => setSearch(e.target.value)}
              />
            </label>
          }
          actions={<>
            {company?.check_stock_type === 'first_hawaiian_4up' && (
              <select aria-label="Starting check slot" className={cn(FILTER_CONTROL, 'w-auto')} value={startingSlot} onChange={e => setStartingSlot(Number(e.target.value))}>
                {[1, 2, 3, 4].map(slot => <option key={slot} value={slot}>Slot {slot}</option>)}
              </select>
            )}
            <Button type="button" variant="outline" className="flex-1 sm:flex-none" onClick={() => void exportPaymentsCsv()} disabled={exporting || !summary || summary.count === 0}>
              <Download className="mr-1.5 h-4 w-4" aria-hidden="true" /> {exporting ? 'Exporting…' : 'Export CSV'}
            </Button>
          </>}>
          <select aria-label="Filter payments by type" className={FILTER_CONTROL} value={typeFilter} onChange={e => { setTypeFilter(e.target.value); setPage(1); }}>
            <option value="all">All types</option>
            {STANDALONE_TYPES.map(type => <option key={type} value={type}>{type === 'tax_deposit' ? 'Income and payroll tax payments' : paymentTypeName(type)}</option>)}
          </select>
          <select aria-label="Filter payments by status" className={FILTER_CONTROL} value={statusFilter} onChange={e => { setStatusFilter(e.target.value); setPage(1); }}>
            <option value="active">Not voided or duplicate</option>
            <option value="all">Every status, voided included</option>
            {PAYMENT_STATUS_FILTERS.map(status => <option key={status} value={status}>{PAYMENT_STATUS[status].label}</option>)}
            <option value="outside_app">{OUTSIDE_APP.label}</option>
          </select>
          <FilterField label="From">
            <input type="date" aria-label="Payments from" className={FILTER_CONTROL} value={fromDate} onChange={e => { setFromDate(e.target.value); setPage(1); }} />
          </FilterField>
          <FilterField label="Through">
            <input type="date" aria-label="Payments through" className={FILTER_CONTROL} value={toDate} onChange={e => { setToDate(e.target.value); setPage(1); }} />
          </FilterField>
        </FilterRow>

        <PaymentStatusLegend />

        {pinnedCheck && (
          <section aria-label="Payment from a link" className="overflow-hidden rounded-xl border border-primary-200 bg-white shadow-sm">
            <div className="flex flex-col gap-2 border-b border-primary-200 bg-primary-50 px-4 py-3 text-sm text-primary-950 sm:flex-row sm:items-center sm:justify-between">
              <span>{createdPaymentId === pinnedCheck.id ? 'Your new payment. It isn’t on this page of the list.' : 'Opened from a link. It isn’t on this page of the list.'}</span>
              <Button size="sm" variant="outline" onClick={closeLink}>Close</Button>
            </div>
            {renderRow(pinnedCheck, { pinned: true })}
          </section>
        )}
        {focusedPaymentId && linkedProblem?.id === focusedPaymentId && !linkedInList && (
          <div role="status" className="flex flex-col gap-2 rounded-xl border border-warning-200 bg-warning-50 px-4 py-3 text-sm text-warning-900 sm:flex-row sm:items-center sm:justify-between">
            <span>{linkedProblem.kind === 'missing'
              ? 'The linked payment isn’t in this client’s payments.'
              : `The linked payment couldn’t be loaded${linkedProblem.message ? `: ${linkedProblem.message}` : '.'}`}</span>
            <div className="flex gap-2">
              {linkedProblem.kind === 'failed' && <Button size="sm" variant="outline" onClick={() => void loadLinked(focusedPaymentId)}>Try again</Button>}
              <Button size="sm" variant="outline" onClick={closeLink}>Close</Button>
            </div>
          </div>
        )}
        {listWarning && (
          <div role="status" className="flex flex-col gap-2 rounded-xl border border-warning-200 bg-warning-50 px-4 py-3 text-sm text-warning-900 sm:flex-row sm:items-center sm:justify-between">
            <span>{listWarning}</span>
            <Button size="sm" variant="outline" disabled={loading} onClick={() => void refreshAfterChange()}>Refresh the list</Button>
          </div>
        )}
        {listFailed && !listWarning && !loading && (
          <div role="status" className="flex flex-col gap-2 rounded-xl border border-warning-200 bg-warning-50 px-4 py-3 text-sm text-warning-900 sm:flex-row sm:items-center sm:justify-between">
            <span>The payments list didn’t load, so what’s below may be out of date.</span>
            <Button size="sm" variant="outline" onClick={() => void reloadChecks()}>Try again</Button>
          </div>
        )}

        <Card className="overflow-hidden">
          <div className="border-b bg-white px-4 py-3 text-sm text-neutral-700" aria-live="polite">
            {listFailed
              ? 'Count and total not available until the list loads.'
              : summary
              ? <>{summary.count} payment{summary.count === 1 ? '' : 's'}{filtering ? ' match' + (summary.count === 1 ? 'es' : '') + ' these filters' : ''} · <span className="font-semibold text-neutral-900">{formatCurrency(summary.active_amount)}</span> total, drafts and unpaid payments included{summary.active_count !== summary.count ? `; ${summary.count - summary.active_count} voided or duplicate not counted` : ''}</>
              : loading ? 'Loading payments…' : '0 payments'}
          </div>
          {loading && checks.length === 0 ? (
            <div className="p-6 text-sm text-neutral-500">Loading payments…</div>
          ) : checks.length === 0 ? (listFailed ? null :
            <div className="space-y-2 p-6 text-sm text-neutral-500"><p>{filtering ? 'No payments match these filters.' : 'No tax or other payments yet.'}</p><PaychecksPointer companyId={activeCompanyId} /></div>
          ) : (
            <div className={cn('divide-y', loading && 'opacity-60')}>
              {checks.map(check => renderRow(check))}
            </div>
          )}
          {pagination && pagination.total_pages > 1 && (
            <nav aria-label="Payments pages" className="flex items-center justify-between gap-2 border-t border-neutral-200 px-4 py-3 text-sm text-neutral-700">
              <Button size="sm" variant="outline" onClick={() => setPage(value => Math.max(1, value - 1))} disabled={loading || pagination.page <= 1}>
                <ChevronLeft className="mr-1 h-4 w-4" aria-hidden="true" /> Newer
              </Button>
              <span aria-live="polite">Page {pagination.page} of {pagination.total_pages}</span>
              <Button size="sm" variant="outline" onClick={() => setPage(value => value + 1)} disabled={loading || !pagination.next_page}>
                Older <ChevronRight className="ml-1 h-4 w-4" aria-hidden="true" />
              </Button>
            </nav>
          )}
        </Card>
        </>}

        {tab === 'taxes-owed' && (
          <PayrollLiabilityCenter
            selectedCompanyId={activeCompanyId}
            readOnly={!canWrite}
            estimateSettingsPath={canSetUpEstimates && activeCompanyId ? companyModulesPath(activeCompanyId) : undefined}
            paydayId={paydayId}
            center={liabilityCenter}
            loading={liabilityLoading}
            error={liabilityError}
            onPrepare={handlePrepareLiabilities}
            onUpdated={(updated) => {
              if (updated.company_id !== currentPreviewCompany.current) return;
              setLiabilityCenter(updated);
              void reloadChecks();
              // Recording a payment can mark a check paid or void a reservation,
              // which changes what the register shows.
              refreshRegister();
            }}
          />
        )}

        {tab === 'register' && <CheckRegister companyId={activeCompanyId} readOnly={!canWrite} refreshVersion={checkRegisterRefreshVersion} />}
        </div>
      </div>

      <Dialog open={savedConfirm !== null} onOpenChange={(open) => { if (!open) setSavedConfirm(null); }}>
        {savedConfirm && <DialogContent aria-describedby="saved-pick-confirm-description">
          <DialogHeader>
            <DialogTitle>{savedConfirm.kind === 'replace' ? 'Replace what you typed?' : `Clear “${savedConfirm.label}”?`}</DialogTitle>
            <DialogDescription id="saved-pick-confirm-description">
              {savedConfirm.kind === 'replace'
                ? `“${savedConfirm.label}” fills in ${fieldList(savedConfirm.fields)}, which you already typed. Replacing loses what you typed there.`
                : `Clearing puts back what the form had before you chose it. Your changes to ${fieldList(savedConfirm.fields)} would be lost.`}
            </DialogDescription>
          </DialogHeader>
          <DialogFooter className="mt-4 gap-2 sm:gap-0">
            <Button type="button" variant="outline" onClick={() => setSavedConfirm(null)}>
              {savedConfirm.kind === 'replace' ? 'Keep what I typed' : 'Keep my changes'}
            </Button>
            <Button
              type="button"
              variant="danger"
              onClick={() => (savedConfirm.kind === 'replace' ? applySavedPick(savedConfirm.pick, { force: true }) : clearSavedPick({ force: true }))}
            >
              {savedConfirm.kind === 'replace' ? 'Replace' : 'Clear and lose changes'}
            </Button>
          </DialogFooter>
        </DialogContent>}
      </Dialog>

      <Dialog open={payingCheck !== null} returnFocusRef={payingTrigger} onOpenChange={(open) => { if (!open && busyId === null) setPayingCheck(null); }}>
        {payingCheck && <DialogContent>
          <DialogHeader>
            <DialogTitle>Confirm payment was issued</DialogTitle>
            <DialogDescription>{formatCurrency(Number(payingCheck.amount))} to {payingCheck.payable_to}{payingCheck.payment_method === 'check' && payingCheck.check_number ? `, check #${payingCheck.check_number}` : ''}. This is the moment connected payroll liabilities will count as paid.</DialogDescription>
          </DialogHeader>
          <div className="mt-4 grid gap-4 sm:grid-cols-2">
            <Input ref={paymentDateInput} label="Payment date" type="date" value={paymentDate} onChange={(event) => setPaymentDate(event.target.value)} />
            <Input label="Confirmation number" helperText={CONFIRMED_METHODS.includes(payingCheck.payment_method) ? 'Required for this electronic payment.' : 'Optional reference.'} value={paymentConfirmation} onChange={(event) => setPaymentConfirmation(event.target.value)} />
          </div>
          <div className="mt-4 rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm leading-5 text-warning-900">Confirm only after the check was issued or the electronic transfer succeeded. A prepared payment is not the same as a paid liability.</div>
          <DialogFooter className="mt-4"><Button type="button" variant="outline" onClick={() => setPayingCheck(null)} disabled={busyId !== null}>Cancel</Button><Button type="button" onClick={() => void handleMarkPaid()} disabled={busyId !== null || !paymentDate || (CONFIRMED_METHODS.includes(payingCheck.payment_method) && !paymentConfirmation.trim())}>{busyId !== null ? 'Confirming…' : 'Confirm Paid'}</Button></DialogFooter>
        </DialogContent>}
      </Dialog>

      <Dialog open={linkingCheck !== null} onOpenChange={(open) => { if (!open && busyId === null) setLinkingCheck(null); }}>
        {linkingCheck && <DialogContent>
          <DialogHeader>
            <DialogTitle>Link duplicate to payroll</DialogTitle>
            <DialogDescription>Use this only when this software record and a committed payroll item represent the same physical check. The standalone record remains in the audit history; this does not issue, void, or pay a check.</DialogDescription>
          </DialogHeader>
          <div className="mt-4 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm"><span className="font-medium">Standalone record:</span> {linkingCheck.payable_to} · Check #{linkingCheck.check_number} · {formatCurrency(Number(linkingCheck.amount))}</div>
          {linkLoading ? <p className="mt-4 text-sm text-neutral-500">Finding matching payroll checks…</p> : payrollMatches.length === 0 ? (
            <p className="mt-4 rounded-xl border border-amber-200 bg-amber-50 p-3 text-sm text-amber-900">No issued payroll check matches this check number and net amount. Confirm payroll check delivery, then refresh this match. Only link a check after it has been issued.</p>
          ) : (
            <div className="mt-4 space-y-4">
              <div className="space-y-2" role="radiogroup" aria-label="Matching payroll check">
                {payrollMatches.map(match => <label key={match.payroll_item_id} className="flex cursor-pointer items-start gap-3 rounded-xl border border-neutral-200 p-3 text-sm">
                  <input type="radio" name="payroll-match" checked={selectedPayrollItemId === match.payroll_item_id} onChange={() => setSelectedPayrollItemId(match.payroll_item_id)} />
                  <span><span className="font-medium">{match.employee_name}</span> · Check #{match.check_number} · {formatCurrency(Number(match.net_pay))}<br /><span className="text-neutral-500">Pay period #{match.pay_period_id} · pay date {formatDate(match.pay_date)}</span></span>
                </label>)}
              </div>
              <div><label htmlFor="payroll-duplicate-reason" className="mb-1 block text-sm font-medium">Why are these the same physical check?</label><textarea id="payroll-duplicate-reason" className="w-full rounded-xl border border-neutral-300 p-3 text-sm" rows={3} value={linkReason} onChange={event => setLinkReason(event.target.value)} placeholder="Verified check number, recipient, amount, and paper check issued…" /><p className="text-xs text-neutral-500">At least 20 characters; saved permanently in the audit record.</p></div>
              <label className="flex items-start gap-2 text-sm"><input type="checkbox" checked={recipientVerified} onChange={event => setRecipientVerified(event.target.checked)} /><span>I verified that the standalone payee and payroll employee received the same physical check, even if the names are written differently.</span></label>
            </div>
          )}
          {linkError && <p role="alert" className="mt-4 rounded-xl border border-red-200 bg-red-50 p-3 text-sm text-red-800">{linkError}</p>}
          <DialogFooter className="mt-4"><Button type="button" variant="outline" onClick={() => setLinkingCheck(null)} disabled={busyId !== null}>Cancel</Button><Button type="button" onClick={() => void confirmPayrollLink()} disabled={busyId !== null || !selectedPayrollItemId || linkReason.trim().length < 20 || !recipientVerified}>Link duplicate</Button></DialogFooter>
        </DialogContent>}
      </Dialog>

      <NonEmployeeCheckEditModal check={editingCheck} onClose={() => setEditingCheck(null)} onSaved={(updated) => { handleSavedCheck(updated); void loadLiabilities(); }} />

      <PdfPreview artifact={preview} onClose={closePreview} />
    </div>
  );
}

const PERIOD_FIELDS = ['payment_period_type', 'tax_year', 'tax_month', 'tax_quarter'] as const;

/** What a pick filled in, and what is still the person's to enter. */
function SavedPickNote({ pick, form }: { pick: AppliedPick; form: FormState }) {
  const { source } = pick;
  const filled = fieldList(Object.keys(pick.wrote) as PrefillField[], { collapsePeriod: true });
  const periodWord = source.kind === 'template' ? { month: 'month', quarter: 'quarter', year: 'year', none: '' }[source.periodKind] : '';
  // The note speaks of the period the template filled in only while the form
  // still has it; after a change it names the period the form has now.
  const periodKept = PERIOD_FIELDS.every((field) => pick.wrote[field] === undefined || pick.wrote[field] === form[field]);
  const kind = form.payment_period_type;
  const periodNow = kind === 'month' || kind === 'quarter' || kind === 'year'
    ? templatePeriodLabel({ payment_period_type: kind, tax_year: Number(form.tax_year) || null, tax_month: Number(form.tax_month) || null, tax_quarter: Number(form.tax_quarter) || null })
    : null;
  return (
    <p>
      Filled in {filled} from {source.kind === 'template' ? 'the template' : 'the saved payee'} “{source.name}”.
      {source.kind === 'template' && source.periodDefaulted && source.periodText && periodKept && (
        <> The period is {source.periodText}, the last full {periodWord}; change it if this payment is for another one.</>
      )}
      {source.kind === 'template' && source.periodText && !periodKept && (
        <> You changed the period{periodNow && periodNow !== 'No period' ? <> to {periodNow}</> : null}.</>
      )}
      {' '}Enter the amount and payment method yourself.
    </p>
  );
}

const PAGE_SIZE = 25;

/** Where a payment already made is marked paid once it's saved. */
type PaidRoute = 'mark-paid' | 'catch-up' | 'ask-admin' | 'print-checks';

const CONFIRMED_METHODS: OutgoingPaymentMethod[] = ['ach', 'eftps', 'wire', 'card'];

function paidSteps(route: PaidRoute, method: OutgoingPaymentMethod): string[] {
  const checkDetails = 'Enter the number on the check and the day it was paid';
  if (route === 'catch-up') return [
    `${checkDetails}, then choose Save and continue.`,
    'Catch up past payments opens with this check ready to pick. Confirm it there and mark it paid. Nothing is printed.',
  ];
  if (route === 'ask-admin') return [
    `${checkDetails}, then choose Prepare payment.`,
    'Ask a firm admin to mark it paid in Catch up past payments. Don’t print it.',
  ];
  if (route === 'print-checks') return [
    `${checkDetails}, then choose Prepare payment.`,
    'On this payday’s Paychecks tab, open Print checks and get this check ready. You don’t need to print it again.',
    'Back on the saved payment, choose Mark Paid.',
  ];
  return [
    'Choose how it was paid and the day, then choose Prepare payment.',
    CONFIRMED_METHODS.includes(method)
      ? 'On the saved payment, choose Mark Paid and enter the confirmation number.'
      : 'On the saved payment, choose Mark Paid.',
  ];
}

const REQUIRED_IDS = { type: 'new-payment-type', payee: 'new-payment-payee', amount: 'new-payment-amount' } as const;

// A star after the label, drawn in CSS so the field's name stays its name.
const REQUIRED_LABEL = "[&_label]:after:ml-0.5 [&_label]:after:text-danger-700 [&_label]:after:content-['*'/'']";

// Types that pay a tax for a period, so the form asks for it up front.
const TAX_TYPES: ReadonlyArray<FormState['check_type']> = ['tax_deposit', 'grt', 'estimated_tax', 'w1_balance', 'swica'];

type PageTab = 'payments' | 'taxes-owed' | 'register';

const TABS: Array<{ id: PageTab; label: string; purpose: string }> = [
  { id: 'payments', label: 'Payments', purpose: 'Every check and electronic payment for this client, newest first: create, print, mark paid and open any one to see its whole story.' },
  { id: 'taxes-owed', label: 'Taxes owed', purpose: 'Payroll taxes and withholdings owed to each agency, what is prepared and what is paid; prepare a payment, or record one you already made.' },
  { id: 'register', label: 'Check register', purpose: 'Every paper check, paychecks included, to check against the bank statement: planned, printed, issued, cleared or needing replacement.' },
];

function pageTab(value: string | null): PageTab {
  return value === 'taxes-owed' || value === 'register' ? value : 'payments';
}

// The list's filters as the server reads them (also used for the CSV).
function listFilterParams({ typeFilter, statusFilter, query, fromDate, toDate }: {
  typeFilter: string; statusFilter: string; query: string; fromDate: string; toDate: string;
}) {
  return {
    ...(typeFilter !== 'all' ? { check_type: typeFilter } : {}),
    ...(statusFilter === 'active' ? { active: 'true' } : {}),
    ...(statusFilter === 'outside_app' ? { issued_outside_app: 'true' } : {}),
    ...(PAYMENT_STATUS_FILTERS.includes(statusFilter as never) ? { status: statusFilter } : {}),
    ...(query ? { q: query } : {}),
    ...(fromDate ? { from: fromDate } : {}),
    ...(toDate ? { to: toDate } : {}),
  };
}

function formatCurrency(value: number) {
  return value.toLocaleString(undefined, { style: 'currency', currency: 'USD' });
}

function formatVoucherDate(value: string) {
  const date = value.includes('T') ? new Date(value) : new Date(`${value}T00:00:00`);
  return date.toLocaleDateString();
}

// A paper check with no number that isn't voided or paid is a draft: it
// can't be previewed or printed until a number is confirmed. A paid check is
// never called a draft.
function isUnnumberedDraft(check: NonEmployeeCheck) {
  return check.payment_method === 'check' && !check.check_number && !check.voided && !check.paid_at;
}

function isPayrollTaxCheck(check: NonEmployeeCheck): boolean {
  return Boolean(check.liability_payment || check.auto_generated_type === 'fit_deposit');
}

function hasPaymentExposureRecord(check: NonEmployeeCheck): boolean {
  return Boolean(check.check_exposure_recorded || check.printed_at || check.prepared_at || check.paid_at ||
    ['prepared', 'printed', 'paid', 'replacement_needed'].includes(paymentStatusWord(check)));
}

function liabilityBadgeLabel(check: NonEmployeeCheck) {
  return !check.paid_at && !check.voided && check.check_status === 'pending' ? 'Reserves taxes owed' : 'Payroll liability';
}

function liabilityPaymentType(obligations: PayrollLiabilityCenterObligation[]): NonEmployeeCheckType {
  const authority = obligations[0]?.authority;
  if (
    authority === 'Guam Department of Revenue and Taxation'
    || authority === 'United States Treasury'
  ) return 'tax_deposit';

  const categories = obligations.flatMap((obligation) => obligation.categories.map((category) => category.category));
  if (categories.length > 0 && categories.every((category) => category === 'child_support')) return 'child_support';
  if (categories.length > 0 && categories.every((category) => category === 'garnishment')) return 'garnishment';
  return 'other';
}

function periodLabel(check: NonEmployeeCheck) {
  if (check.payment_period_type === 'month' && check.tax_year && check.tax_month) {
    return `${new Date(check.tax_year, check.tax_month - 1, 1).toLocaleString(undefined, { month: 'long' })} ${check.tax_year}`;
  }
  if (check.payment_period_type === 'quarter' && check.tax_year && check.tax_quarter) return `Q${check.tax_quarter} ${check.tax_year}`;
  if (check.payment_period_type === 'year' && check.tax_year) return String(check.tax_year);
  return PERIOD_LABELS[check.payment_period_type] || 'No tax period';
}

function FormField({
  label,
  className,
  children,
}: {
  label: string;
  className?: string;
  children: React.ReactNode;
}) {
  return (
    <div className={className}>
      <label className="block">
        <span className={`${FIELD_LABEL} mb-1.5`}>{label}</span>
        {children}
      </label>
    </div>
  );
}
