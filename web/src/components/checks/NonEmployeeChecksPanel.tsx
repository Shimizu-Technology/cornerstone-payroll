import { PaymentHoldNote } from '@/components/payroll/PaymentHoldNote';
import { paymentHoldFromError } from '@/lib/payrollSourceHold';
import { notifyPayrollSourceFreshness } from '@/lib/payroll-source-freshness-event';
import { PaymentReleaseReasonSelect } from './PaymentReleaseReasonSelect';
import { forPurpose } from '@/lib/file-purpose';
import { openPrintWindow } from '@/lib/print-window';
import type { PaymentReleaseReason } from '@/types';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { useState, useEffect, useLayoutEffect, useCallback, useId, useMemo, useRef } from 'react';
import { PdfPreview, type PdfArtifact } from '@/components/documents/PdfPreview';
import { Button } from '@/components/ui/button';
import { controlClassName } from '@/components/ui/field-styles';
import { Card } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import { Input } from '@/components/ui/input';
import { NumericInput } from '@/components/ui/numeric-input';
import { checksApi, nonEmployeeChecksApi, payPeriodsApi, companiesApi, type PaymentSaveOptions } from '@/services/api';
import type { CompanyDetail } from '@/services/api';
import type { NonEmployeeCheck, NonEmployeeCheckType } from '@/types';
import { DRT } from '@/lib/constants';
import { NonEmployeeCheckEditModal } from './NonEmployeeCheckEditModal';
import { NonEmployeeCheckHistory } from './NonEmployeeCheckHistory';
import { Form500EditorModal } from '@/components/form500/Form500EditorModal';
import { formatGuamDate, formatCurrency } from '@/lib/utils';
import { InlineCheckNumberField } from './InlineCheckNumberField';
import { PAYMENT_TYPES, paymentTypeName } from './savedPayeeLabels';
import { checkNumberValidationError } from './checkNumberDrafts';
import { NextCheckNumberAdvancePrompt } from './NextCheckNumberAdvancePrompt';
import { advanceConfirmation, nextCheckNumberAdvanceFromError, nextCheckNumberChangedFromError, type NextCheckNumberAdvance } from './nextCheckNumberAdvance';
import { CheckNumberSuggestionField } from './CheckNumberSuggestionField';
import { PaymentSaveQuestionPanel } from './PaymentSaveQuestionPanel';
import { answerOptions, optionsForQuestion, checkNumberConflictFromError, counterChangedFromError, paymentSaveQuestionFromError, suggestionOption, type PaymentSaveQuestion, type RecordLink } from './paymentSaveQuestions';
import { useCheckNumberSuggestion } from './useCheckNumberSuggestion';
import { CheckNumberConflictLink } from './CheckNumberConflictLink';
import { hasNoCheckToPreview, previewBlockedReason } from './checkPreview';
import { changedChecksFromError, checkChangedMessage } from './checkChanged';

const UNSAVED_NUMBERS_REASON = 'Save or discard the check-number changes before printing';

interface NonEmployeeChecksPanelProps {
  payPeriodId: number;
  companyId: number;
  payPeriodStatus?: string;
  payPeriodVoided?: boolean;
  payDate?: string;
  refreshToken?: number;
  /**
   * Fired whenever the set of checks is (re)loaded or a single check is
   * updated locally. Lets parent pages observe non-employee-check state
   * without owning the fetch — used by the pay period page to detect when
   * the FIT deposit amount has been overridden away from the calculated
   * value derived from PayrollItems.
   */
  onChecksLoaded?: (checks: NonEmployeeCheck[]) => void;
  /** A mutation was saved, independently of whether the subsequent list reload succeeds. */
  onChecksChanged?: () => void;
}

function CopyField({ label, value }: { label: string; value: string }) {
  const [copied, setCopied] = useState(false);
  const handleCopy = () => {
    navigator.clipboard.writeText(value).then(() => {
      setCopied(true);
      setTimeout(() => setCopied(false), 1500);
    });
  };
  return (
    <div className="flex items-center gap-1.5">
      <span className="font-medium">{label}:</span>{' '}
      <span className="font-mono">{value}</span>
      <button
        onClick={handleCopy}
        className="inline-flex items-center text-amber-600 hover:text-amber-800 p-0.5 rounded"
        title={`Copy ${label}`}
      >
        {copied ? (
          <svg className="w-3.5 h-3.5 text-green-600" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={2}>
            <path strokeLinecap="round" strokeLinejoin="round" d="M5 13l4 4L19 7" />
          </svg>
        ) : (
          <svg className="w-3.5 h-3.5" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={2}>
            <path strokeLinecap="round" strokeLinejoin="round" d="M8 16H6a2 2 0 01-2-2V6a2 2 0 012-2h8a2 2 0 012 2v2m-6 12h8a2 2 0 002-2v-8a2 2 0 00-2-2h-8a2 2 0 00-2 2v8a2 2 0 002 2z" />
          </svg>
        )}
      </button>
    </div>
  );
}

function getTaxQuarter(dateStr?: string): { year: number; quarter: number } | null {
  if (!dateStr) return null;
  const d = new Date(dateStr);
  if (isNaN(d.getTime())) return null;
  const month = d.getMonth();
  return { year: d.getFullYear(), quarter: Math.floor(month / 3) + 1 };
}

// Make income tax check refuses a FIT check already paid without a number
// (422, outcome paid_without_number). Its message, or null.
function paidWithoutNumberFromError(err: unknown): string | null {
  if (typeof err !== 'object' || err === null) return null;
  const { data } = err as { data?: { outcome?: unknown; error?: unknown } | null };
  if (data?.outcome !== 'paid_without_number') return null;
  return typeof data.error === 'string' && data.error ? data.error : 'This FIT check is already paid without a check number.';
}

export function NonEmployeeChecksPanel({ payPeriodId, companyId, payPeriodStatus, payPeriodVoided = false, payDate, refreshToken = 0, onChecksLoaded, onChecksChanged }: NonEmployeeChecksPanelProps) {
  const { notify } = useFeedback();
  const formId = useId();
  const [checks, setChecks] = useState<NonEmployeeCheck[]>([]);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError, loadErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const listScope = useMemo(() => ({ companyId, payPeriodId }), [companyId, payPeriodId]);
  const currentListScope = useRef<typeof listScope | null>(listScope);
  const listRequest = useRef(0);
  const [loadedScope, setLoadedScope] = useState<typeof listScope | null>(null);
  // Edits belong to the pay run they were typed in; another run's reload starts fresh.
  const loadedScopeRef = useRef<typeof listScope | null>(null);
  loadedScopeRef.current = loadedScope;
  const runGenerationRef = useRef(0);
  const saveTokenRef = useRef(0);
  const viewRevisionRef = useRef(0);
  const invalidateRunGeneration = useCallback(() => { runGenerationRef.current += 1; }, []);
  useLayoutEffect(() => {
    currentListScope.current = listScope;
    listRequest.current++;
    invalidateRunGeneration();
    return () => {
      currentListScope.current = null;
      invalidateRunGeneration();
    };
  }, [listScope, invalidateRunGeneration]);
  const listUnavailable = loading || Boolean(loadError) || loadedScope !== listScope;
  const [company, setCompany] = useState<CompanyDetail | null>(null);
  const [showForm, setShowForm] = useState(false);
  const [formData, setFormData] = useState({
    payable_to: '',
    amount: '',
    check_type: 'other' as NonEmployeeCheckType,
    memo: '',
    description: '',
    reference_number: '',
    check_number: '',
  });
  const [formError, setFormError, formErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [createQuestion, setCreateQuestion] = useState<{ question: PaymentSaveQuestion; options: PaymentSaveOptions } | null>(null);
  const [confirmingDeleteId, setConfirmingDeleteId] = useState<number | null>(null);
  const { suggested: suggestedNumber, setSuggested: setSuggestedNumber, refresh: refreshSuggestion, reset: resetSuggestion, markEdited: markNumberEdited } = useCheckNumberSuggestion();
  type PanelForm = typeof formData;
  const editFormData = (update: (previous: PanelForm) => PanelForm) => {
    setCreateQuestion(null);
    setFormData(update);
  };
  // The form as it is now: a save's question or replacement number belongs
  // to the submitted values, and is dropped if the form changed meanwhile.
  const formDataRef = useRef(formData);
  formDataRef.current = formData;
  const openCreateForm = async () => {
    setShowForm(true);
    setCreateQuestion(null);
    setFormError(null);
    const offered = await refreshSuggestion();
    if (offered) setFormData((current) => (current.check_number === '' ? { ...current, check_number: offered } : current));
  };
  const [voidTarget, setVoidTarget] = useState<NonEmployeeCheck | null>(null);
  const voidingId = voidTarget?.id;
  const [voidReason, setVoidReason] = useState('');
  const [releasedReason, setReleasedReason] = useState<PaymentReleaseReason | ''>('');
  const [confirmedUnsent, setConfirmedUnsent] = useState(false);
  const [voidError, setVoidError] = useState('');
  const [preview, setPreview] = useState<PdfArtifact | null>(null);
  const previewRequest = useRef(0);
  const invalidatePreview = useCallback(() => { previewRequest.current++; }, []);
  const previewScope = `${companyId}:${payPeriodId}`;
  const currentPreviewScope = useRef(previewScope);
  currentPreviewScope.current = previewScope;

  const [pdfLoading, setPdfLoading] = useState<number | null>(null);
  const [creating, setCreating] = useState(false);
  const [deletingId, setDeletingId] = useState<number | null>(null);
  const [voidConfirming, setVoidConfirming] = useState(false);
  const [fitNotice, setFitNotice] = useState<{ scope: typeof listScope; message: string } | null>(null);
  const [generatingFit, setGeneratingFit] = useState(false);
  const [fitError, setFitError, fitErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [editingCheck, setEditingCheck] = useState<NonEmployeeCheck | null>(null);
  const [expandedHistoryIds, setExpandedHistoryIds] = useState<Set<number>>(new Set());
  const [form500Open, setForm500Open] = useState(false);
  const [startingSlot, setStartingSlot] = useState(1);
  const [checkNumberDrafts, setCheckNumberDrafts] = useState<Record<number, string>>({});
  // The saved number each draft was last synced from. A draft that differs
  // from it is an unsaved edit, which a reload keeps instead of replacing.
  const draftBaselineRef = useRef<Record<number, string>>({});
  const syncDrafts = useCallback((nextChecks: NonEmployeeCheck[], { keepEdits }: { keepEdits: boolean }) => {
    const baseline = draftBaselineRef.current;
    draftBaselineRef.current = Object.fromEntries(nextChecks.map((check) => [check.id, check.check_number || '']));
    setCheckNumberDrafts((current) => Object.fromEntries(nextChecks.map((check) => {
      const saved = check.check_number || '';
      const draft = current[check.id];
      const edited = keepEdits && draft !== undefined && draft !== (baseline[check.id] ?? '');
      return [check.id, edited && !check.voided ? draft : saved];
    })));
  }, []);
  const [savingCheckNumbers, setSavingCheckNumbers] = useState(false);
  // The server asked to confirm moving the next check number forward, for
  // these exact drafts; any edit makes new drafts and drops the question.
  const [pendingAdvance, setPendingAdvance] = useState<{ advance: NextCheckNumberAdvance; drafts: Record<number, string> } | null>(null);
  const activeAdvance = pendingAdvance && pendingAdvance.drafts === checkNumberDrafts ? pendingAdvance.advance : null;
  const checkNumberDraftsRef = useRef(checkNumberDrafts);
  checkNumberDraftsRef.current = checkNumberDrafts;
  // Counts the person's edits to each row's check number (typing, reset)
  // and to the whole worksheet (Discard). A suggestion filled in after any
  // of them is dropped, even if the field is back to what it was.
  const rowEditRevisionsRef = useRef<Record<number, number>>({});
  const worksheetResetRevisionRef = useRef(0);
  const draftEditRevision = (checkId: number) => `${worksheetResetRevisionRef.current}:${rowEditRevisionsRef.current[checkId] ?? 0}`;
  const markDraftEdited = (checkId: number) => {
    viewRevisionRef.current += 1;
    rowEditRevisionsRef.current = { ...rowEditRevisionsRef.current, [checkId]: (rowEditRevisionsRef.current[checkId] ?? 0) + 1 };
  };
  const saveCheckNumbersButtonRef = useRef<HTMLButtonElement>(null);
  // Set when Cancel answers the question, so focus goes back to Save check numbers.
  const restoreSaveFocusRef = useRef(false);
  useEffect(() => {
    if (activeAdvance || !restoreSaveFocusRef.current) return;
    restoreSaveFocusRef.current = false;
    saveCheckNumbersButtonRef.current?.focus();
  }, [activeAdvance]);
  const [checkNumberSaveError, setCheckNumberSaveError, checkNumberSaveErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  // The record a refused number belongs to, when the server named one.
  const [checkNumberConflictLink, setCheckNumberConflictLink] = useState<RecordLink | null>(null);
  useEffect(() => {
    // Switching pay runs or companies drops any pending save state from the previous run.
    resetSuggestion();
    setCreateQuestion(null);
    setSavingCheckNumbers(false);
    setPendingAdvance(null);
    setCheckNumberSaveError(null);
  }, [listScope, resetSuggestion, setCheckNumberSaveError]);

  const toggleHistory = (id: number) => {
    setExpandedHistoryIds(prev => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id); else next.add(id);
      return next;
    });
  };

  const handleSavedCheck = (updated: NonEmployeeCheck) => {
    // Pure state update — the onChecksLoaded notification is fired by the
    // effect below (we used to call it from inside the setter, which is a
    // side-effect-during-render anti-pattern that double-fires under
    // React StrictMode).
    //
    // To force the history list to reload when a save adds a new edit, we
    // include `updated_at` in the <NonEmployeeCheckHistory key=...> below.
    // When the saved check comes back with a new updated_at, React unmounts
    // and remounts the history component, which re-runs its fetch effect —
    // no fragile setTimeout(0) remount trick needed.
    setChecks(prev => prev.map(c => (c.id === updated.id ? updated : c)));
    draftBaselineRef.current = { ...draftBaselineRef.current, [updated.id]: updated.check_number || '' };
    setCheckNumberDrafts(prev => ({ ...prev, [updated.id]: updated.check_number || '' }));
  };

  // Keep the parent's onChecksLoaded callback in a ref so loadChecks doesn't
  // need it in its dependency array. This avoids re-creating loadChecks every
  // time the parent re-renders (which would re-trigger the load effect).
  const onChecksLoadedRef = useRef(onChecksLoaded);
  useEffect(() => {
    onChecksLoadedRef.current = onChecksLoaded;
  }, [onChecksLoaded]);

  // A reload keeps unsaved check-number edits (a filled-in FIT number, or a
  // number typed into another row) unless keepEdits is false, which only a
  // finished save of those edits passes.
  const loadChecks = useCallback(async ({ keepEdits = true }: { keepEdits?: boolean } = {}) => {
    if (currentListScope.current !== listScope) return;
    const request = ++listRequest.current;
    const isCurrent = () => request === listRequest.current && currentListScope.current === listScope;
    setLoading(true);
    setLoadError(null);
    try {
      const res = await nonEmployeeChecksApi.list({ pay_period_id: payPeriodId });
      if (!isCurrent()) return;
      setChecks(res.non_employee_checks);
      syncDrafts(res.non_employee_checks, { keepEdits: keepEdits && loadedScopeRef.current === listScope });
      setLoadedScope(listScope);
    } catch {
      if (isCurrent()) setLoadError('Could not reload non-employee checks. Saved changes are retained. Reload the checks before continuing.');
    } finally {
      if (isCurrent()) setLoading(false);
    }
  }, [payPeriodId, listScope, setLoadError, syncDrafts]);

  useEffect(() => { void loadChecks(); }, [loadChecks, refreshToken]);

  // Notify the parent whenever the local checks array changes (initial load,
  // reloads, or single-check updates). Done in an effect so it stays out of
  // any render-phase setState updater. The empty list before the first load
  // finishes isn't saved state, so it isn't reported.
  useEffect(() => {
    if (loadedScope !== listScope) return;
    onChecksLoadedRef.current?.(checks);
  }, [checks, loadedScope, listScope]);

  useEffect(() => {
    if (companyId) {
      companiesApi.get(companyId).then(data => setCompany(data.company)).catch(() => {});
    }
  }, [companyId]);

  const isFirstHawaiian4Up = company?.check_stock_type === 'first_hawaiian_4up';
  // Only paper checks get numbers or print; EFTPS, ACH and other electronic
  // payments are listed but never numbered, previewed or printed.
  const printableChecks = checks.filter(check => !check.voided && check.payment_method === 'check' && Boolean(check.check_number));

  const handleCreate = async (options: PaymentSaveOptions = {}) => {
    if (payPeriodVoided || listUnavailable || creating) return;
    setFormError(null);
    if (!formData.payable_to || !formData.amount) {
      setFormError('Payable To and Amount are required');
      return;
    }
    const submitted = formData;
    setCreating(true);
    try {
      await nonEmployeeChecksApi.create({
        pay_period_id: payPeriodId,
        payable_to: formData.payable_to,
        amount: parseFloat(formData.amount),
        check_type: formData.check_type,
        memo: formData.memo || undefined,
        description: formData.description || undefined,
        reference_number: formData.reference_number || undefined,
        check_number: formData.check_number.trim() || undefined,
      }, { ...options, ...suggestionOption(formData.check_number, suggestedNumber) });
      onChecksChanged?.();
      notify({ tone: 'success', message: formData.check_number.trim()
        ? `Check to ${formData.payable_to} added.`
        : `Draft check to ${formData.payable_to} saved without a number. Add a number before printing it.` });
      setShowForm(false);
      setCreateQuestion(null);
      setFormData({ payable_to: '', amount: '', check_type: 'other', memo: '', description: '', reference_number: '', check_number: '' });
      loadChecks();
    } catch (err) {
      const asked = paymentSaveQuestionFromError(err);
      if (asked && formDataRef.current !== submitted) {
        // The question was about values the person has since changed.
        setCreateQuestion(null);
        setFormError('Nothing was saved. The form changed while saving; review it and save again.');
        return;
      }
      const counterChanged = asked ? null : counterChangedFromError(err);
      if (asked?.kind === 'suggestion_changed') {
        setSuggestedNumber(asked.suggested);
        setFormData((current) => ({ ...current, check_number: asked.suggested }));
      }
      if (asked) setCreateQuestion({ question: asked, options: optionsForQuestion(asked, options) });
      else if (counterChanged) {
        setCreateQuestion(null);
        setFormError(counterChanged);
      } else setFormError(err instanceof Error ? err.message : 'Failed to create check');
    } finally {
      setCreating(false);
    }
  };

  const handleVoid = async () => {
    const check = voidTarget;
    if (!check || !voidReason || (check.remittance_settlement_id && !releasedReason) || (check.confirm_destroyed_or_unsent && !confirmedUnsent)) return;
    setVoidConfirming(true);
    setVoidError('');
    try {
      await nonEmployeeChecksApi.voidCheck(check.id, {
        reason: voidReason,
        expected_check_number: check.check_number ?? null,
        ...(releasedReason ? { released_reason: releasedReason } : {}),
        ...(check.confirm_destroyed_or_unsent ? { confirmed_destroyed_or_unsent: confirmedUnsent } : {}),
      });
      onChecksChanged?.();
      notify({ tone: 'success', message: 'Check voided.' });
      setVoidTarget(null);
      setFitNotice(null);
      setVoidReason('');
      loadChecks();
    } catch (error) {
      setVoidError(error instanceof Error ? error.message : 'Failed to void payment');
    } finally {
      setVoidConfirming(false);
    }
  };

  const handleDelete = async (id: number) => {
    setDeletingId(id);
    try {
      await nonEmployeeChecksApi.delete(id);
      onChecksChanged?.();
      setConfirmingDeleteId(null);
      notify({ tone: 'success', message: 'Check deleted.' });
      loadChecks();
    } catch (err) {
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'The check was not deleted. Try again.' });
    } finally {
      setDeletingId(null);
    }
  };

  useEffect(() => {
    previewRequest.current++;
    setPreview(null);
    setPdfLoading(null);
    return invalidatePreview;
  }, [previewScope, invalidatePreview]);

  // A check renumbered or saved since the list showed it (409
  // check_changed): reload, keeping unsaved worksheet numbers, and name
  // the checks that changed. Any other refusal is shown as sent.
  const refuseChangedOr = (err: unknown, fallback: string) => {
    const changed = changedChecksFromError(err);
    if (changed) {
      void loadChecks();
      notify({ tone: 'error', message: checkChangedMessage(changed, 'printed') });
      return;
    }
    const message = err instanceof Error ? err.message : fallback;
    const hold = paymentHoldFromError(err);
    if (!hold) {
      notify({ tone: 'error', message });
      return;
    }
    // This payroll went on hold (the server says so only with the hold rule
    // on): no open copy stays, and the list and the time check load again.
    handleClosePreview();
    void loadChecks();
    notifyPayrollSourceFreshness();
    notify({ tone: 'error', message, children: <PaymentHoldNote code={hold.code} companyId={companyId} payPeriodId={hold.payPeriodId} /> });
  };

  const handlePreviewPdf = async (check: NonEmployeeCheck) => {
    const request = ++previewRequest.current;
    const scope = currentPreviewScope.current;
    setPdfLoading(check.id);
    try {
      const blob = await forPurpose('view', () => nonEmployeeChecksApi.checkPdf(check, isFirstHawaiian4Up ? { startingSlot } : undefined));
      if (request !== previewRequest.current || scope !== currentPreviewScope.current) return;
      setPreview({ blob, filename: `ne_check_${check.check_number || check.id}.pdf`,
        title: `${check.payable_to}${check.check_number ? ` — Check #${check.check_number}` : ''}`,
        note: `${paymentTypeName(check.check_type, check.payable_to)} · ${fmt(check.amount)}` });
    } catch (err) {
      if (request === previewRequest.current && scope === currentPreviewScope.current) refuseChangedOr(err, 'Failed to load check PDF');
    } finally {
      if (request === previewRequest.current && scope === currentPreviewScope.current) setPdfLoading(null);
    }
  };

  const handleClosePreview = () => {
    previewRequest.current++;
    setPreview(null);
    setPdfLoading(null);
  };

  const handlePrintSingle = async (check: NonEmployeeCheck) => {
    // Opened on the click, before the file is asked for, so a blocked pop-up is never recorded as a print.
    const printWindow = openPrintWindow();
    if (!printWindow) {
      notify({ tone: 'error', message: 'Pop-up blocked. Please allow pop-ups to print checks.' });
      return;
    }
    setPdfLoading(check.id);
    try {
      const blob = await forPurpose('print', () => nonEmployeeChecksApi.checkPdf(
        check,
        isFirstHawaiian4Up ? { startingSlot } : undefined
      ));
      printWindow.print(blob);
    } catch (err) {
      printWindow.close();
      refuseChangedOr(err, 'Failed to generate PDF');
    } finally {
      setPdfLoading(null);
    }
  };

  // Electronic payments never take a check number here, so they are never a
  // pending change or a validation error, even if an older row stored one.
  const checkNumberChanges = useMemo(() => checks.filter((check) =>
    !check.voided && check.payment_method === 'check' && (checkNumberDrafts[check.id] ?? check.check_number ?? '').trim() !== (check.check_number || '').trim()
  ), [checkNumberDrafts, checks]);
  // While check numbers are typed but unsaved, the saved number is not the
  // one on screen: Print is off for every check, and Preview for those rows.
  const unsavedNumberIds = useMemo(() => new Set(checkNumberChanges.map((check) => check.id)), [checkNumberChanges]);
  const checkNumberErrors = useMemo(() => {
    const errors: Record<number, string> = {};
    const owners = new Map<string, number[]>();
    checks.filter((check) => !check.voided && check.payment_method === 'check').forEach((check) => {
      const value = (checkNumberDrafts[check.id] ?? check.check_number ?? '').trim();
      const validationError = checkNumberValidationError(value, true);
      if (validationError) errors[check.id] = validationError;
      if (value) owners.set(value, [...(owners.get(value) || []), check.id]);
    });
    owners.forEach((ids, number) => {
      if (ids.length > 1) ids.forEach((id) => { errors[id] = `Check #${number} is entered more than once.`; });
    });
    return errors;
  }, [checkNumberDrafts, checks]);

  const discardCheckNumberChanges = () => {
    viewRevisionRef.current += 1;
    worksheetResetRevisionRef.current += 1;
    syncDrafts(checks, { keepEdits: false });
    setCheckNumberSaveError(null);
    setCheckNumberConflictLink(null);
  };

  const saveCheckNumberChanges = async (confirmed?: NextCheckNumberAdvance) => {
    if (checkNumberChanges.length === 0 || Object.keys(checkNumberErrors).length > 0) return;
    setSavingCheckNumbers(true);
    setCheckNumberSaveError(null);
    setCheckNumberConflictLink(null);
    // A save answered after the panel left this visit to the pay run belongs
    // to that visit, and every step of it is ignored.
    const generation = runGenerationRef.current;
    const token = ++saveTokenRef.current;
    const viewRevision = viewRevisionRef.current;
    const active = () => generation === runGenerationRef.current && token === saveTokenRef.current;
    try {
      // Each row also says the number and saved version this worksheet
      // showed, so a check renumbered or saved since is never overwritten.
      const changes = checkNumberChanges.map((check) => ({
        source_type: 'non_employee_check' as const,
        source_id: check.id,
        check_number: (checkNumberDrafts[check.id] || '').trim() || null,
        expected_check_number: check.check_number ?? '',
        expected_version: check.version,
      }));
      const reason = 'Saved from the non-employee Checks worksheet';
      // Only a confirmed save carries the counter change it agreed to.
      if (confirmed) await checksApi.updateCheckNumbers(payPeriodId, changes, reason, advanceConfirmation(confirmed));
      else await checksApi.updateCheckNumbers(payPeriodId, changes, reason);
    } catch (err) {
      if (!active()) return;
      // Nothing was saved. Ask again with the server's numbers (unless the
      // drafts changed since), or say that someone else moved the next check
      // number after it was confirmed.
      const advance = nextCheckNumberAdvanceFromError(err);
      const changed = advance ? null : nextCheckNumberChangedFromError(err);
      const changedChecks = advance || changed ? null : changedChecksFromError(err);
      if (advance) {
        if (viewRevision === viewRevisionRef.current) setPendingAdvance({ advance, drafts: checkNumberDrafts });
      } else if (changed) {
        setPendingAdvance(null);
        setCheckNumberSaveError(changed.message);
      } else if (changedChecks) {
        // A check changed after this worksheet showed it: nothing was saved.
        // Reload the saved numbers (typed ones stay) and name the checks.
        setPendingAdvance(null);
        setCheckNumberSaveError(checkChangedMessage(changedChecks, 'saved'));
        void loadChecks();
      } else {
        const conflict = checkNumberConflictFromError(err);
        if (conflict) {
          setCheckNumberSaveError(conflict.message);
          setCheckNumberConflictLink(conflict.link);
        } else setCheckNumberSaveError(err instanceof Error ? err.message : 'Could not save check numbers. No changes were applied.');
      }
      setSavingCheckNumbers(false);
      return;
    }
    if (!active()) return;
    setPendingAdvance(null);
    notify({ tone: 'success', message: confirmed ? `Check numbers saved. The next check number is now ${confirmed.proposed}.` : 'Check numbers saved.' });
    // The saved numbers are the new baseline: a reload replaces them with the
    // server's values, while any row edited during the save stays edited.
    const submitted = Object.fromEntries(checkNumberChanges.map((check) => [check.id, (checkNumberDrafts[check.id] || '').trim()]));
    draftBaselineRef.current = { ...draftBaselineRef.current, ...submitted };
    onChecksChanged?.();
    try {
      await loadChecks();
    } finally {
      if (active()) setSavingCheckNumbers(false);
    }
  };

  // Identify the auto-generated FIT deposit by its stable marker, falling back
  // to the legacy string match for any rows not yet caught by the data backfill.
  const fitCheck = checks.find(
    c =>
      !c.voided &&
      (c.auto_generated_type === 'fit_deposit' ||
        (c.check_type === 'tax_deposit' && !c.remittance_settlement_id &&
          (c.payable_to === 'Treasurer of Guam' || c.payable_to === 'EFTPS - Federal Income Tax')))
  );
  // A paid or printed FIT check with no number is history: its number is
  // locked, so Fill in FIT number is never offered for it.
  const fitCheckNumberLocked = Boolean(fitCheck && (fitCheck.paid_at || fitCheck.printed_at));
  const fitCheckNeedsNumber = Boolean(fitCheck && fitCheck.payment_method === 'check' && !fitCheck.check_number && !fitCheckNumberLocked);
  const noFitCheckNeeded = fitNotice?.scope === listScope;
  const showGenerateFit = !noFitCheckNeeded && payPeriodStatus === 'committed' && (!fitCheck || fitCheckNeedsNumber);

  // Fills the suggested next number into this payment's check-number field.
  // Nothing is saved: the number is used only when the person saves the
  // check numbers (and confirms any move of the next check number). A value
  // the person typed or cleared in that field meanwhile, or a Discard, is
  // kept: any edit since the request started drops the fill.
  const fillSuggestedNumber = async (checkId: number, generation: number, revision = draftEditRevision(checkId)) => {
    const before = checkNumberDraftsRef.current[checkId] ?? '';
    let offered: string | null = null;
    try {
      offered = (await nonEmployeeChecksApi.nextCheckNumber()).suggested_check_number || null;
    } catch {
      offered = null;
    }
    if (generation !== runGenerationRef.current) return;
    if (!offered) {
      setFitError('Could not load the suggested check number. Type the FIT check number in its field, then save check numbers.');
      return;
    }
    if (draftEditRevision(checkId) !== revision || (checkNumberDraftsRef.current[checkId] ?? '') !== before) return;
    viewRevisionRef.current += 1;
    setCheckNumberDrafts((current) => ((current[checkId] ?? '') === before ? { ...current, [checkId]: offered } : current));
    notify({ tone: 'info', message: `Check #${offered} is filled in for the FIT check. Review it, then save check numbers to use it.` });
  };

  // The FIT check is created as a draft without a number. Its number is
  // never assigned here: the suggested next number is filled into its
  // check-number field. "Fill in FIT number" works on the FIT payment already
  // listed, by id, and never asks the server to generate one, so it can't
  // create a second payment.
  const handleGenerateFitCheck = async () => {
    if (payPeriodVoided) return;
    const generation = runGenerationRef.current;
    setGeneratingFit(true);
    setFitError(null);
    try {
      if (fitCheck) {
        if (fitCheckNeedsNumber) await fillSuggestedNumber(fitCheck.id, generation);
        return;
      }
      const result = await payPeriodsApi.generateFitCheck(payPeriodId);
      if (generation !== runGenerationRef.current) return;
      if (result?.message && result.check_id == null) {
        setFitNotice({ scope: listScope, message: result.message });
        return;
      }
      if (result?.outcome === 'paid_without_number' || result?.outcome === 'printed_without_number') {
        // Already paid (or printed) without a number: nothing to fill in.
        setFitNotice({ scope: listScope, message: result.message });
        onChecksChanged?.();
        await loadChecks();
        return;
      }
      onChecksChanged?.();
      await loadChecks();
      const draftId = result?.check_id;
      // An existing FIT payment (numbered, or electronic and never numbered)
      // has nothing to fill in; only a draft gets the suggested number.
      if (draftId != null && !result.check_number && result.outcome !== 'existing') await fillSuggestedNumber(draftId, generation);
    } catch (err) {
      if (generation !== runGenerationRef.current) return;
      const paid = paidWithoutNumberFromError(err);
      if (paid) {
        // The server refuses a paid FIT check (this list was out of date): it
        // has no number to fill in, so show it and say so.
        setFitNotice({ scope: listScope, message: paid });
        onChecksChanged?.();
        await loadChecks();
        return;
      }
      setFitError(err instanceof Error ? err.message : 'Failed to generate FIT check');
    } finally {
      setGeneratingFit(false);
    }
  };

  const fmt = (v: number | string) => formatCurrency(Number(v));

  return (
    <Card>
      <div className="p-4 border-b bg-blue-50">
        <div className="flex items-center justify-between">
          <div>
            <h3 className="font-semibold text-blue-900">Other checks for this payday</h3>
            <p className="text-sm text-blue-700 mt-1">
              Tax payments, garnishments, vendors and other payments that aren’t paychecks.
            </p>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            {isFirstHawaiian4Up && (
              <label className="flex items-center gap-2 text-sm text-blue-900">
                Start slot
                <select
                  className={controlClassName('w-auto')}
                  value={startingSlot}
                  onChange={(e) => setStartingSlot(Number(e.target.value))}
                  disabled={pdfLoading !== null}
                >
                  <option value={1}>1</option>
                  <option value={2}>2</option>
                  <option value={3}>3</option>
                  <option value={4}>4</option>
                </select>
              </label>
            )}
            {showGenerateFit && (
              <Button
                size="sm"
                variant="outline"
                onClick={handleGenerateFitCheck}
                disabled={payPeriodVoided || generatingFit || listUnavailable}
                className="border-amber-300 text-amber-700 hover:bg-amber-50"
              >
                {generatingFit
                  ? fitCheckNeedsNumber ? 'Loading…' : 'Generating...'
                  : fitCheckNeedsNumber ? 'Fill in FIT number' : 'Make income tax check'}
              </Button>
            )}
            <Button size="sm" variant="outline" onClick={() => { if (showForm) { setShowForm(false); setCreateQuestion(null); } else void openCreateForm(); }} disabled={!showForm && (payPeriodVoided || listUnavailable)}>
              {showForm ? 'Cancel' : 'Add a check'}
            </Button>
          </div>
        </div>
      </div>

      {noFitCheckNeeded && <p className="p-4 text-sm" role="status">{fitNotice.message}</p>}
      {payPeriodVoided && (
        <p role="status" className="mx-4 mt-4 rounded-lg border border-neutral-200 bg-neutral-50 px-3 py-2 text-sm text-neutral-700">
          This payroll is voided. New payments and FIT checks cannot be created. Saved payment records remain available for review.
        </p>
      )}

      {!listUnavailable && checkNumberChanges.length > 0 && (
        <div className="mx-4 mt-4 flex flex-col gap-3 rounded-xl border border-amber-300 bg-amber-50 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
          <div>
            <p className="text-sm font-semibold text-amber-950">
              {checkNumberChanges.length} unsaved check-number change{checkNumberChanges.length === 1 ? '' : 's'}
            </p>
            <p className="mt-0.5 text-xs text-amber-800">Review the highlighted fields. Nothing changes until you save.</p>
          </div>
          {!activeAdvance && <div className="flex gap-2">
            <Button size="sm" variant="outline" onClick={discardCheckNumberChanges} disabled={savingCheckNumbers}>Discard</Button>
            <Button ref={saveCheckNumbersButtonRef} size="sm" onClick={() => void saveCheckNumberChanges()} disabled={savingCheckNumbers || Object.keys(checkNumberErrors).length > 0}>
              {savingCheckNumbers ? 'Saving…' : 'Save check numbers'}
            </Button>
          </div>}
        </div>
      )}
      {!listUnavailable && checkNumberChanges.length > 0 && activeAdvance && (
        <div className="mx-4 mt-3">
          <NextCheckNumberAdvancePrompt
            advance={activeAdvance}
            saving={savingCheckNumbers}
            onConfirm={() => void saveCheckNumberChanges(activeAdvance)}
            onCancel={() => { restoreSaveFocusRef.current = true; setPendingAdvance(null); }}
          />
        </div>
      )}
      {checkNumberSaveError && <ActionFeedback retryKey={checkNumberSaveErrorFeedbackAttempt} tone="error" message={checkNumberSaveError} />}
      {checkNumberSaveError && <CheckNumberConflictLink link={checkNumberConflictLink} className="mx-4 mt-1" />}

      {showForm && (
        <div className="p-4 border-b bg-blue-50/30">
          {formError && <ActionFeedback retryKey={formErrorFeedbackAttempt} tone="error" message={formError} />}
          <div className="grid grid-cols-1 md:grid-cols-3 gap-3">
            <Input id={`${formId}-payable-to`} label="Payable To *" className="px-3 py-2 text-sm" placeholder="Payable To *" value={formData.payable_to} onChange={e => editFormData(p => ({ ...p, payable_to: e.target.value }))} />
            <div className="space-y-1.5">
              <label htmlFor={`${formId}-amount`} className="block text-sm font-medium text-neutral-700">Amount *</label>
              <NumericInput
                id={`${formId}-amount`}
                className="px-3 py-2 text-sm"
                placeholder="Amount *"
                min={0.01}
                fixedDecimalsOnBlur={2}
                inputMode="decimal"
                value={formData.amount === '' ? null : Number(formData.amount)}
                onValueChange={(value) => editFormData(p => ({ ...p, amount: value == null ? '' : String(value) }))}
              />
            </div>
            <div className="space-y-1.5">
              <label htmlFor={`${formId}-check-type`} className="block text-sm font-medium text-neutral-700">Check Type</label>
              <select id={`${formId}-check-type`} className={controlClassName()} value={formData.check_type} onChange={e => editFormData(p => ({ ...p, check_type: e.target.value as NonEmployeeCheckType }))}>
                {PAYMENT_TYPES.map((type) => (
                  <option key={type} value={type}>{paymentTypeName(type, formData.payable_to)}</option>
                ))}
              </select>
            </div>
            <CheckNumberSuggestionField label="Check #" value={formData.check_number} suggested={suggestedNumber} onChange={(value) => { markNumberEdited(); editFormData(p => ({ ...p, check_number: value })); }} />
            <Input id={`${formId}-memo`} label="Memo" className="px-3 py-2 text-sm" placeholder="Memo" value={formData.memo} onChange={e => editFormData(p => ({ ...p, memo: e.target.value }))} />
            <Input id={`${formId}-reference-number`} label="Reference #" className="px-3 py-2 text-sm" placeholder="Reference #" value={formData.reference_number} onChange={e => editFormData(p => ({ ...p, reference_number: e.target.value }))} />
          </div>
          <div className="mt-2 space-y-1.5">
            <label htmlFor={`${formId}-description`} className="block text-sm font-medium text-neutral-700">Description</label>
            <textarea id={`${formId}-description`} className="w-full border rounded px-3 py-2 text-sm" placeholder="Description" rows={2} value={formData.description} onChange={e => editFormData(p => ({ ...p, description: e.target.value }))} />
          </div>
          {formData.check_type === 'grt' && (
            <div className="mt-3 rounded-lg border border-amber-200 bg-amber-50 px-3 py-2 text-sm text-amber-900">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <p className="font-medium">GRT / Business Privilege Tax workflow</p>
                <div className="flex flex-wrap gap-2 text-xs font-medium">
                  <a href={DRT.GUAMTAX_HOME} target="_blank" rel="noopener noreferrer" className="text-blue-700 underline underline-offset-2">Open GuamTax</a>
                  <a href={DRT.GUAMTAX_GRT_HELP} target="_blank" rel="noopener noreferrer" className="text-blue-700 underline underline-offset-2">GRT filing help</a>
                  <a href={DRT.BPT_EFILE_GUIDANCE_PDF} target="_blank" rel="noopener noreferrer" className="text-blue-700 underline underline-offset-2">BPT e-file guidance</a>
                </div>
              </div>
              <p className="mt-0.5">Total the client’s gross receipts/payments received for the month, file the monthly return through GuamTax.com, then create this check for the GuamTax balance due. If paying in person, bring two printed copies of the e-filed return: one for DRT/Treasurer and one stamped copy for the firm/client file. Record the GuamTax confirmation number and keep this separate from payroll FIT/Form 500 deposits.</p>
            </div>
          )}
          {createQuestion && (
            <div className="mt-3">
              <PaymentSaveQuestionPanel
                question={createQuestion.question}
                saving={creating}
                onAnswer={(reason) => void handleCreate(answerOptions(createQuestion.question, createQuestion.options, reason))}
                onCancel={() => setCreateQuestion(null)}
              />
            </div>
          )}
          <div className="mt-3 flex gap-2">
            <Button size="sm" onClick={() => void handleCreate()} disabled={payPeriodVoided || creating || listUnavailable}>
              {creating ? 'Creating...' : 'Create Check'}
            </Button>
            <Button size="sm" variant="outline" onClick={() => { setShowForm(false); setCreateQuestion(null); }} disabled={creating}>Cancel</Button>
          </div>
        </div>
      )}

      {fitError && (
        <ActionFeedback retryKey={fitErrorFeedbackAttempt} tone="error" message={fitError} />
      )}

      {/* Form 500 callout — anchored to auto_generated_type so renaming the
          auto-FIT check or changing its check_type via the Edit modal doesn't
          silently hide the quick-fill helper. Falls back to legacy payee
          matching for pre-marker rows. */}
      {!listUnavailable && checks.some(c =>
        !c.voided &&
        (c.auto_generated_type === 'fit_deposit' ||
          (c.check_type === 'tax_deposit' &&
            (c.payable_to === 'Treasurer of Guam' || c.payable_to === 'EFTPS - Federal Income Tax')))
      ) && (
        <div className="mx-4 mt-4 p-3 bg-amber-50 border border-amber-200 rounded-lg flex items-start gap-3">
          <svg className="w-5 h-5 text-amber-600 mt-0.5 shrink-0" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={2}>
            <path strokeLinecap="round" strokeLinejoin="round" d="M9 12h6m-6 4h6m2 5H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z" />
          </svg>
          <div className="text-sm flex-1">
            <p className="font-medium text-amber-800">DRT Form 500 Required</p>
            <p className="text-amber-700 mt-0.5">
              Tax deposit checks require a Guam DRT Form 500 (Depository Receipt for Income Tax Withheld).{' '}
              <button
                type="button"
                onClick={() => setForm500Open(true)}
                className="text-blue-600 hover:text-blue-800 underline font-medium"
              >
                Open saved Form 500
              </button>
              {' · '}
              <a href={DRT.FORMS_PAGE} target="_blank" rel="noopener noreferrer" className="text-blue-600 hover:text-blue-800 underline">
                All DRT Forms
              </a>
            </p>
            {(() => {
              // Same lookup shape as the outer guard — match the auto-FIT
              // marker first, then fall back to known FIT payee strings.
              const taxDeposit = checks.find(c =>
                !c.voided &&
                (c.auto_generated_type === 'fit_deposit' ||
                  (c.check_type === 'tax_deposit' &&
                    (c.payable_to === 'Treasurer of Guam' || c.payable_to === 'EFTPS - Federal Income Tax')))
              );
              const taxQ = getTaxQuarter(payDate);
              const fullAddress = company?.address_line1
                ? [
                    company.address_line1,
                    company.address_line2,
                    [company.city, company.state, company.zip].filter(Boolean).join(', ')
                  ].filter(Boolean).join(', ')
                : null;

              return (company || taxDeposit || taxQ) ? (
                <div className="mt-2 pt-2 border-t border-amber-200 text-amber-800">
                  <p className="text-xs font-medium text-amber-600 uppercase tracking-wide mb-1.5">Form 500 Quick-Fill</p>
                  <div className="grid grid-cols-1 sm:grid-cols-2 gap-x-6 gap-y-1.5">
                    {taxDeposit && (
                      <CopyField label="Total Taxes" value={formatCurrency(Number(taxDeposit.amount))} />
                    )}
                    {company?.ein && (
                      <CopyField label="EIN" value={company.ein} />
                    )}
                    {taxQ && (
                      <CopyField label="Tax Year" value={String(taxQ.year)} />
                    )}
                    {taxQ && (
                      <div className="flex items-center gap-1.5">
                        <span className="font-medium">Quarter:</span>{' '}
                        <span>Q{taxQ.quarter} ({['Jan–Mar', 'Apr–Jun', 'Jul–Sep', 'Oct–Dec'][taxQ.quarter - 1]})</span>
                      </div>
                    )}
                    {company?.name && (
                      <CopyField label="Company" value={company.name} />
                    )}
                    {fullAddress && (
                      <div className="sm:col-span-2">
                        <CopyField label="Address" value={fullAddress} />
                      </div>
                    )}
                  </div>
                </div>
              ) : null;
            })()}
          </div>
        </div>
      )}

      {!listUnavailable && isFirstHawaiian4Up && printableChecks.length > 0 && (
        <div className="mx-4 mt-4 rounded-lg border border-blue-100 bg-blue-50 px-3 py-2 text-sm text-blue-900">
          Batch printing packs non-employee checks together in check-number order, starting at the selected slot, so multiple pay-period payments can share one First Hawaiian 4-Up sheet.
        </div>
      )}

      <div className="p-4">
        {loading || (!loadError && loadedScope !== listScope) ? (
          <p className="text-sm text-gray-500">Loading...</p>
        ) : loadError ? (
          <div className="space-y-2">
            <ActionFeedback retryKey={loadErrorFeedbackAttempt} tone="error" message={loadError} />
            <Button size="sm" variant="outline" onClick={() => void loadChecks()}>Reload checks</Button>
          </div>
        ) : checks.length === 0 ? (
          <p className="text-sm text-gray-500 italic">No non-employee checks for this pay period.</p>
        ) : (
          <div className="space-y-3">
            {checks.map(check => {
              const historyOpen = expandedHistoryIds.has(check.id);
              const editCount = check.edit_count ?? 0;
              return (
                <div
                  key={check.id}
                  className={`border rounded-lg overflow-hidden ${check.voided ? 'bg-red-50 border-red-200' : 'hover:bg-gray-50'}`}
                >
                  <div className="flex flex-col gap-3 p-3 sm:flex-row sm:items-center sm:justify-between">
                    <div className="min-w-0 flex-1">
                      <div className="flex items-center gap-2 flex-wrap">
                        <span className="font-medium text-sm">{check.payable_to}</span>
                        <Badge variant="outline">{paymentTypeName(check.check_type, check.payable_to)}</Badge>
                        {check.list_status === 'cleared' && <Badge variant="success">Cleared</Badge>}
                        {check.auto_generated_type === 'fit_deposit' && (
                          <Badge className="bg-amber-100 text-amber-800">Auto FIT</Badge>
                        )}
                        {editCount > 0 && (
                          <button
                            onClick={() => toggleHistory(check.id)}
                            className="inline-flex items-center gap-1 rounded-full bg-blue-50 px-2 py-0.5 text-xs font-medium text-blue-700 hover:bg-blue-100"
                            title={historyOpen ? 'Hide edit history' : 'Show edit history'}
                          >
                            <svg className="h-3 w-3" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={2}>
                              <path strokeLinecap="round" strokeLinejoin="round" d="M12 8v4l3 3m6-3a9 9 0 11-18 0 9 9 0 0118 0z" />
                            </svg>
                            {editCount} edit{editCount === 1 ? '' : 's'}
                          </button>
                        )}
                      </div>
                      <div className="flex items-center gap-4 text-xs text-gray-500 mt-1 flex-wrap">
                        <span className="font-semibold text-gray-900">{fmt(check.amount)}</span>
                        {check.payment_method !== 'check' ? (
                          <span className="font-medium text-gray-700">{(check.payment_method || 'electronic').toUpperCase()} · no check number</span>
                        ) : (
                        <div className="inline-flex items-center gap-1.5">
                          <span>Check #</span>
                          {check.voided ? (
                            <span className="font-mono">{check.check_number || '—'}</span>
                          ) : (
                            <InlineCheckNumberField
                              value={checkNumberDrafts[check.id] ?? check.check_number ?? ''}
                              ariaLabel={`Check number for ${check.payable_to}`}
                              allowBlank
                              disabled={savingCheckNumbers}
                              dirty={checkNumberChanges.some((changed) => changed.id === check.id)}
                              error={checkNumberErrors[check.id]}
                              onChange={(value) => {
                                markDraftEdited(check.id);
                                setCheckNumberDrafts((current) => ({ ...current, [check.id]: value }));
                              }}
                              onReset={() => {
                                markDraftEdited(check.id);
                                setCheckNumberDrafts((current) => ({ ...current, [check.id]: check.check_number || '' }));
                              }}
                            />
                          )}
                        </div>
                        )}
                        {check.memo && <span>{check.memo}</span>}
                        {check.reference_number && <span>Ref: {check.reference_number}</span>}
                        <span>Created {check.created_by_name ? `by ${check.created_by_name} ` : ''}{formatGuamDate(check.created_at)}</span>
                        {check.check_type === 'grt' && (
                          <span className="text-amber-700">
                            GRT: confirm monthly receipts total, GuamTax filing/confirmation, and two printed return copies if paying in person.{' '}
                            <a href={DRT.GUAMTAX_HOME} target="_blank" rel="noopener noreferrer" className="font-medium text-blue-700 underline underline-offset-2">Open GuamTax</a>
                            {' · '}
                            <a href={DRT.GUAMTAX_GRT_HELP} target="_blank" rel="noopener noreferrer" className="font-medium text-blue-700 underline underline-offset-2">GRT help</a>
                          </span>
                        )}
                        {check.check_type === 'tax_deposit' && (
                          <button
                            type="button"
                            onClick={() => setForm500Open(true)}
                            className="inline-flex items-center gap-1 text-blue-600 hover:text-blue-800 font-medium"
                          >
                            <svg className="w-3 h-3" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={2}>
                              <path strokeLinecap="round" strokeLinejoin="round" d="M10 6H6a2 2 0 00-2 2v10a2 2 0 002 2h10a2 2 0 002-2v-4M14 4h6m0 0v6m0-6L10 14" />
                            </svg>
                            Form 500
                          </button>
                        )}
                      </div>
                    </div>
                    <div className="grid grid-cols-2 gap-2 sm:flex sm:shrink-0 sm:gap-1 [&>button]:w-full sm:[&>button]:w-auto">
                      {check.payment_method === 'check' && (<>
                      <Button
                        size="sm"
                        variant="outline"
                        onClick={() => handlePreviewPdf(check)}
                        disabled={pdfLoading === check.id || hasNoCheckToPreview(check) || unsavedNumberIds.has(check.id)}
                        title={unsavedNumberIds.has(check.id) ? UNSAVED_NUMBERS_REASON : previewBlockedReason(check)}
                        className="text-xs px-2 py-1"
                      >
                        {pdfLoading === check.id ? '...' : 'Preview'}
                      </Button>
                      <Button
                        size="sm"
                        variant="outline"
                        onClick={() => handlePrintSingle(check)}
                        disabled={pdfLoading === check.id || !check.check_number || checkNumberChanges.length > 0}
                        title={checkNumberChanges.length > 0 ? UNSAVED_NUMBERS_REASON : !check.check_number ? 'Add a check number before printing' : undefined}
                        className="text-xs px-2 py-1"
                      >
                        Print
                      </Button>
                      </>)}
                      {!check.voided && (
                        <Button
                          size="sm"
                          variant="outline"
                          onClick={() => setEditingCheck(check)}
                          className="text-xs px-2 py-1"
                        >
                          Edit
                        </Button>
                      )}
                      {!check.voided && check.list_status !== 'cleared' && voidingId !== check.id && (
                        <Button size="sm" variant="outline" className="text-red-600 border-red-300" onClick={() => { setVoidTarget(check); setVoidReason(''); setReleasedReason(''); setConfirmedUnsent(false); setVoidError(''); }}>
                          {check.remittance_settlement_id ? 'Void payment record' : 'Void'}
                        </Button>
                      )}
                      {check.list_status !== 'cleared' && voidTarget && voidingId === check.id && (
                        <div className="col-span-2 grid grid-cols-1 gap-2 sm:flex sm:gap-1">
                          <input className="w-full rounded border px-2 py-2 text-xs sm:w-32 sm:py-1" placeholder="Reason..." value={voidReason} onChange={e => setVoidReason(e.target.value)} />
                          {voidTarget.remittance_settlement_id && <PaymentReleaseReasonSelect paper={check.payment_method === "check"} value={releasedReason} onChange={setReleasedReason} />}
                          {voidError && <p className="text-sm text-danger-700" role="alert">{voidError}</p>}
                          {voidTarget.confirm_destroyed_or_unsent && (
                            <label className="col-span-2 flex items-center gap-2 text-sm">
                              <input type="checkbox" checked={confirmedUnsent} onChange={(event) => setConfirmedUnsent(event.target.checked)} />
                              This check was destroyed or never sent
                            </label>
                          )}
                          <Button size="sm" variant="destructive" onClick={() => handleVoid()} disabled={voidConfirming || (!!voidTarget.remittance_settlement_id && !releasedReason) || (!!voidTarget.confirm_destroyed_or_unsent && !confirmedUnsent)}>
                            {voidConfirming ? 'Voiding...' : 'Confirm'}
                          </Button>
                          <Button size="sm" variant="outline" onClick={() => { setVoidTarget(null); setVoidReason(''); setReleasedReason(''); setConfirmedUnsent(false); setVoidError(''); }} disabled={voidConfirming}>Cancel</Button>
                        </div>
                      )}
                      {!check.printed_at && !check.prepared_at && !check.voided && confirmingDeleteId !== check.id && (
                        <Button size="sm" variant="outline" className="border-red-300 text-red-600" onClick={() => setConfirmingDeleteId(check.id)} disabled={deletingId === check.id}>
                          Delete
                        </Button>
                      )}
                      {confirmingDeleteId === check.id && (
                        <div role="group" aria-label={`Delete the check to ${check.payable_to}?`} className="col-span-2 flex flex-col gap-2 rounded-lg border border-red-200 bg-red-50 p-2 text-sm text-red-900 sm:flex-row sm:items-center">
                          <span>Delete this unprinted check?</span>
                          <div className="grid grid-cols-2 gap-2 sm:flex sm:gap-1">
                            <Button size="sm" variant="outline" onClick={() => setConfirmingDeleteId(null)} disabled={deletingId === check.id}>Keep it</Button>
                            <Button size="sm" variant="destructive" onClick={() => void handleDelete(check.id)} disabled={deletingId === check.id}>
                              {deletingId === check.id ? 'Deleting…' : 'Delete check'}
                            </Button>
                          </div>
                        </div>
                      )}
                    </div>
                  </div>
                  {historyOpen && (
                    <div className="border-t bg-gray-50">
                      <div className="px-3 py-1.5 text-xs font-medium text-gray-600 uppercase tracking-wide">
                        Edit History
                      </div>
                      {/* Keying on updated_at forces a remount whenever a save
                          adds a new edit, which re-runs the history fetch. */}
                      <NonEmployeeCheckHistory
                        key={`${check.id}-${check.updated_at ?? ''}`}
                        checkId={check.id}
                      />
                    </div>
                  )}
                </div>
              );
            })}

            <div className="pt-2 border-t flex justify-between text-sm font-semibold">
              <span>Total ({checks.filter(c => !c.voided).length} checks)</span>
              <span>{fmt(checks.filter(c => !c.voided).reduce((sum, c) => sum + Number(c.amount), 0))}</span>
            </div>
          </div>
        )}
      </div>

      <NonEmployeeCheckEditModal
        check={editingCheck}
        onClose={() => setEditingCheck(null)}
        onSaved={handleSavedCheck}
      />

      <Form500EditorModal open={form500Open} onClose={() => setForm500Open(false)} payPeriodId={payPeriodId} />

      <PdfPreview artifact={preview} onClose={handleClosePreview} />
    </Card>
  );
}
