import { apiErrorCode } from '@/lib/api-error-code';
import { usePaycheckHoursPrompt } from './usePaycheckHoursPrompt';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { useState, useEffect, useMemo, useCallback, useRef } from 'react';
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
  DialogDescription,
  DialogFooter,
} from '@/components/ui/dialog';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { NumericInput } from '@/components/ui/numeric-input';
import { Textarea } from '@/components/ui/textarea';
import { Link } from 'react-router';
import { payPeriodsApi } from '@/services/api';
import { payRunPath } from '@/lib/routes';
import { formatCurrency } from '@/lib/utils';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { tooManyHoursMessage } from '@/lib/periodHours';
import type {
  CorrectionIncomeTaxFigures,
  Form941AmendmentNeeded,
  CorrectivePayLine,
  CorrectivePaycheckInputs,
  CorrectivePaycheckPreview,
  CorrectivePaycheckSnapshot,
  PayPeriod,
  PayrollItem,
} from '@/types';

interface CorrectivePaycheckModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  originalPayPeriod: PayPeriod;
  originalItem: PayrollItem;
  onIssued: (result: {
    supplemental: PayPeriod;
    correctiveItem: PayrollItem;
  }) => void;
}

interface FormState {
  hours_worked: string;
  overtime_hours: string;
  holiday_hours: string;
  pto_hours: string;
  bonus: string;
  reported_tips: string;
  tips_paid_out: string;
  pay_date: string;
  reason: string;
  notes: string;
}

function toStr(value: number | null | undefined): string {
  if (value === null || value === undefined || Number.isNaN(value)) return '';
  return String(value);
}

function num(value: string): number {
  const parsed = parseFloat(value);
  return Number.isFinite(parsed) ? parsed : 0;
}

function recordedFormInputs(recorded: CorrectivePaycheckSnapshot) {
  return { hours_worked: toStr(recorded.hours_worked), overtime_hours: toStr(recorded.overtime_hours),
    holiday_hours: toStr(recorded.holiday_hours), pto_hours: toStr(recorded.pto_hours), bonus: toStr(recorded.bonus),
    reported_tips: toStr(recorded.reported_tips), tips_paid_out: toStr(recorded.tips_paid_out) };
}

const HOUR_FIELDS = ['hours_worked', 'overtime_hours', 'holiday_hours', 'pto_hours'] as const;

function correctionInputs(form: Pick<FormState, keyof ReturnType<typeof recordedFormInputs>>): CorrectivePaycheckInputs {
  return {
    hours_worked: num(form.hours_worked), overtime_hours: num(form.overtime_hours),
    holiday_hours: num(form.holiday_hours), pto_hours: num(form.pto_hours),
    bonus: num(form.bonus), reported_tips: num(form.reported_tips), tips_paid_out: num(form.tips_paid_out),
  };
}

function reviewKey(payDate: string, inputs: CorrectivePaycheckInputs) {
  return JSON.stringify([payDate, inputs]);
}

type LineAmounts = Record<string, string>;
const MONEY_TEXT = /^\d+(?:\.\d{1,2})?$/;

// The original paycheck's own extra-pay lines (a saved Bonus adjustment or
// payroll field), sent by key; only their amounts can change.
function recordedLineAmounts(lines: CorrectivePayLine[]): LineAmounts {
  return Object.fromEntries(lines.map(line => [line.key, toStr(line.recorded)]));
}

type FormTotals = ReturnType<typeof recordedFormInputs>;
const TOTAL_FIELDS = ['hours_worked', 'overtime_hours', 'holiday_hours', 'pto_hours', 'bonus', 'reported_tips', 'tips_paid_out'] as const;
/** The recorded totals and line amounts this window loaded. */
type Loaded = { totals: FormTotals; lines: LineAmounts };

function loadedFrom(totals: FormTotals, lines: CorrectivePayLine[]): Loaded {
  return { totals, lines: recordedLineAmounts(lines) };
}

function differs(value: string, loaded: string | undefined): boolean {
  if (loaded === undefined) return true;
  return value.trim() !== loaded && (!/^-?\d+(?:\.\d+)?$/.test(value.trim()) || Math.abs(num(value) - num(loaded)) > 0.0001);
}

// Send only what staff changed in this window: a box they edited whose
// amount differs from what was loaded or what is recorded now. Anything else
// keeps whatever is recorded when the correction is issued, so a window
// opened before someone else's correction can't quietly undo it.
function changedInputs(form: FormTotals, lines: CorrectivePayLine[], amounts: LineAmounts, loaded: Loaded | null,
  current: CorrectivePaycheckSnapshot | null, edited: ReadonlySet<string>): CorrectivePaycheckInputs {
  if (!loaded) return {};
  const all = correctionInputs(form);
  const now = current ? recordedFormInputs(current) : loaded.totals;
  const inputs: CorrectivePaycheckInputs = {};
  for (const field of TOTAL_FIELDS) {
    if (edited.has(field) && (differs(form[field], loaded.totals[field]) || differs(form[field], now[field]))) inputs[field] = all[field];
  }
  const changedLines = lines.filter(line => edited.has(`line:${line.key}`) && amounts[line.key] !== undefined &&
    (differs(amounts[line.key], loaded.lines[line.key]) || differs(amounts[line.key], toStr(line.recorded))))
    .map(line => ({ key: line.key, amount: amounts[line.key] }));
  return changedLines.length ? { ...inputs, pay_lines: changedLines } : inputs;
}

// Two saved lines with the same name say where each came from (a recurring
// field, or a recurring or pay-period adjustment, as the payroll register
// says), then how it's taxed, then its note, until they read apart, on screen
// and for screen readers.
function lineDetail(line: CorrectivePayLine, lines: CorrectivePayLine[]): string | null {
  const same = lines.filter(other => other.label === line.label);
  if (same.length < 2) return null;
  const sameOrigin = same.filter(other => other.origin === line.origin);
  if (line.origin && sameOrigin.length === 1) return line.origin;
  const kind = line.kind === 'taxable_addition' ? 'taxed' : 'not taxed';
  const detail = line.origin ? `${line.origin}, ${kind}` : kind;
  return sameOrigin.filter(other => other.kind === line.kind).length > 1 && line.note ? `${detail}, ${line.note}` : detail;
}

function lineName(line: CorrectivePayLine, lines: CorrectivePayLine[]): string {
  const detail = lineDetail(line, lines);
  return detail ? `${line.label} (${detail})` : line.label;
}

// The recorded amounts a preview came back with, for comparing two reads.
function recordedFingerprint(recorded: CorrectivePaycheckSnapshot, lines: CorrectivePayLine[]) {
  return JSON.stringify([recordedFormInputs(recorded), recordedLineAmounts(lines)]);
}

function previewLines(result: CorrectivePaycheckPreview): CorrectivePayLine[] {
  return result.meta.pay_lines ?? [];
}

function baselineFormInputs(result: CorrectivePaycheckPreview) {
  const recorded = result.recorded ?? result.original;
  const inputs = recordedFormInputs(recorded);
  for (const field of HOUR_FIELDS) {
    if ((recorded[field] ?? 0) >= 0) continue;
    const original = result.original[field];
    if (typeof original !== 'number' || !Number.isFinite(original) || original < 0) {
      throw new Error('The original absolute hours could not be verified. Review the original payroll before correcting it.');
    }
    inputs[field] = toStr(original);
  }
  return inputs;
}

// Recorded hours below zero can't stay as they are, so the original hours the
// window puts in those boxes count as edits and are sent.
function repairedHours(result: CorrectivePaycheckPreview): ReadonlySet<string> {
  const recorded = result.recorded ?? result.original;
  return new Set(HOUR_FIELDS.filter(field => (recorded[field] ?? 0) < 0));
}

async function fetchRecordedBaseline(periodId: number, originalItem: PayrollItem) {
  const employee_id = originalItem.employee_id;
  try {
    return await payPeriodsApi.correctivePaycheckPreview(periodId, { employee_id, corrected_inputs: {} });
  } catch (error) {
    if (!(error instanceof Error) || !/the corrected absolute hours must be nonnegative/i.test(error.message)) throw error;
    const originalHours: CorrectivePaycheckInputs = {};
    for (const field of HOUR_FIELDS) {
      const value = originalItem[field];
      if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) {
        throw new Error('The original absolute hours could not be verified. Review the original payroll before correcting it.');
      }
      originalHours[field] = value;
    }
    return payPeriodsApi.correctivePaycheckPreview(periodId, { employee_id, corrected_inputs: originalHours });
  }
}

function defaultCorrectivePayDate(originalPayDate: string): string {
  const today = guamBusinessDate();
  return today.slice(0, 4) === originalPayDate.slice(0, 4) && today >= originalPayDate ? today : originalPayDate;
}

export function CorrectivePaycheckModal({
  open,
  onOpenChange,
  originalPayPeriod,
  originalItem,
  onIssued,
}: CorrectivePaycheckModalProps) {
  const [form, setForm] = useState<FormState>(() => ({
    hours_worked: toStr(originalItem.hours_worked),
    overtime_hours: toStr(originalItem.overtime_hours),
    holiday_hours: toStr(originalItem.holiday_hours),
    pto_hours: toStr(originalItem.pto_hours),
    bonus: toStr(originalItem.bonus),
    reported_tips: toStr(originalItem.reported_tips),
    tips_paid_out: toStr(originalItem.tips_paid_out),
    pay_date: defaultCorrectivePayDate(originalPayPeriod.pay_date),
    reason: '',
    notes: '',
  }));
  const [preview, setPreview] = useState<CorrectivePaycheckPreview | null>(null);
  const [baseline, setBaseline] = useState<CorrectivePaycheckSnapshot | null>(null);
  const [payLines, setPayLines] = useState<CorrectivePayLine[]>([]);
  const [lineAmounts, setLineAmounts] = useState<LineAmounts>({});
  const [loaded, setLoaded] = useState<Loaded | null>(null);
  const [edited, setEdited] = useState<ReadonlySet<string>>(() => new Set());
  // A box counts as edited while it differs from what the server last said
  // is recorded; putting it back clears the edit, so it follows what is
  // recorded instead of undoing someone else's correction.
  const setEditedKey = (key: string, isEdited: boolean) => setEdited(current => {
    if (current.has(key) === isEdited) return current;
    const next = new Set(current);
    if (isEdited) next.add(key); else next.delete(key);
    return next;
  });
  const editTotal = (field: (typeof TOTAL_FIELDS)[number], value: number | null | undefined) => {
    const text = value == null ? '' : String(value);
    setEditedKey(field, !loaded || differs(text, loaded.totals[field]));
    setForm(f => ({ ...f, [field]: text }));
  };
  const editLine = (key: string, value: number | null | undefined) => {
    const text = value == null ? '' : String(value);
    setEditedKey(`line:${key}`, !loaded || differs(text, loaded.lines[key]));
    setLineAmounts(current => ({ ...current, [key]: text }));
  };
  const [issued, setIssued] = useState<{ result: { supplemental: PayPeriod; correctiveItem: PayrollItem }; incomeTax: CorrectionIncomeTaxFigures } | null>(null);
  // A pay cut is dated in the corrected paycheck's quarter (Form 941 counts
  // wages by pay date). Until staff pick a date, the window moves its default
  // date to one the server says works; after that it only offers it.
  const payDateTouched = useRef(false);
  const [payDateMoved, setPayDateMoved] = useState<string | null>(null);
  const [quarterRefusal, setQuarterRefusal] = useState<{ suggested: string; amendment: Form941AmendmentNeeded | null } | null>(null);
  const reviewedKey = useRef<string | null>(null);
  // The pay date and amounts the preview on screen was made for. Issue needs
  // them to match the form: the server's review covers the pay date too.
  const [previewKey, setPreviewKey] = useState<string | null>(null);
  const previewGeneration = useRef(0);
  const baselineLoaded = useRef(false);
  const [previewLoading, setPreviewLoading] = useState(false);
  const [previewError, setPreviewError, previewErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [issuing, setIssuing] = useState(false);
  const [issueError, setIssueError, issueErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const { notify } = useFeedback();

  // When the modal re-opens for a different item, reset the form.
  useEffect(() => {
    if (!open) return;
    const generation = ++previewGeneration.current;
    baselineLoaded.current = false;
    setBaseline(null);
    setPayLines([]);
    setLineAmounts({});
    setLoaded(null);
    setEdited(new Set());
    setIssued(null);
    payDateTouched.current = false;
    setPayDateMoved(null);
    setQuarterRefusal(null);
    reviewedKey.current = null;
    const payDate = defaultCorrectivePayDate(originalPayPeriod.pay_date);
    setForm({
      hours_worked: toStr(originalItem.hours_worked),
      overtime_hours: toStr(originalItem.overtime_hours),
      holiday_hours: toStr(originalItem.holiday_hours),
      pto_hours: toStr(originalItem.pto_hours),
      bonus: toStr(originalItem.bonus),
      reported_tips: toStr(originalItem.reported_tips),
      tips_paid_out: toStr(originalItem.tips_paid_out),
      pay_date: payDate,
      reason: '',
      notes: '',
    });
    setPreview(null);
    setPreviewError(null);
    setIssueError(null);
    setPreviewLoading(true);
    void fetchRecordedBaseline(originalPayPeriod.id, originalItem)
      .then(result => {
        if (generation !== previewGeneration.current) return;
        const recorded = result.recorded ?? result.original;
        const inputs = baselineFormInputs(result);
        const lines = previewLines(result);
        baselineLoaded.current = true;
        setBaseline(recorded);
        setPayLines(lines);
        setLineAmounts(recordedLineAmounts(lines));
        setLoaded(loadedFrom(recordedFormInputs(recorded), lines));
        setEdited(repairedHours(result));
        reviewedKey.current = reviewKey(payDate, {});
        setForm(current => ({ ...current, ...inputs }));
        setPreviewKey(reviewedKey.current);
        setPreview(result);
      }).catch(err => {
        if (generation === previewGeneration.current) setPreviewError(err instanceof Error ? err.message : 'Could not verify the recorded correction baseline');
      }).finally(() => {
        if (generation === previewGeneration.current) setPreviewLoading(false);
      });
    return () => { previewGeneration.current += 1; baselineLoaded.current = false; };
  }, [open, originalItem.id, originalItem.employee_id, originalPayPeriod.id, setIssueError, setPreviewError]); // eslint-disable-line react-hooks/exhaustive-deps

  const numberError = (Object.entries(form).filter(([key]) => !['pay_date', 'reason', 'notes'].includes(key))
    .some(([, value]) => value !== '' && (!Number.isFinite(Number(value)) || !/^-?\d+(?:\.\d{1,2})?$/.test(value))) ||
    Object.values(lineAmounts).some(value => !MONEY_TEXT.test(value)))
    ? 'Hours and money must use no more than two decimal places. Review the value before requesting a preview or issuing.'
    : null;
  const hoursError = baseline && tooManyHoursMessage(form, baseline, originalPayPeriod.start_date, originalPayPeriod.end_date);
  const negativeLine = payLines.find(line => (lineAmounts[line.key] ?? '').trim().startsWith('-'));
  const negativeError = negativeLine ? `${lineName(negativeLine, payLines)} can’t be less than zero.` : null;
  const inputError = negativeError ?? numberError ?? hoursError;

  const payDateError = form.pay_date && form.pay_date.slice(0, 4) !== originalPayPeriod.pay_date.slice(0, 4)
    ? 'Prior-year corrections require a separately reviewed prior-year process; this paycheck cannot move wages between tax years.'
    : null;

  const { hours_worked, overtime_hours, holiday_hours, pto_hours, bonus, reported_tips, tips_paid_out } = form;
  const correctedInputs = useMemo(
    () => changedInputs({ hours_worked, overtime_hours, holiday_hours, pto_hours, bonus, reported_tips, tips_paid_out }, payLines, lineAmounts, loaded, baseline, edited),
    [hours_worked, overtime_hours, holiday_hours, pto_hours, bonus, reported_tips, tips_paid_out, payLines, lineAmounts, loaded, baseline, edited],
  );
  const currentReviewKey = reviewKey(form.pay_date, correctedInputs);

  // Compare the typed totals with the latest amounts the server recorded.
  const inputsChanged = useMemo(() => {
    if (!baseline) return false;
    const o = baseline;
    return (
      Math.abs(num(form.hours_worked) - (o.hours_worked ?? 0)) > 0.001 ||
      Math.abs(num(form.overtime_hours) - (o.overtime_hours ?? 0)) > 0.001 ||
      Math.abs(num(form.holiday_hours) - (o.holiday_hours ?? 0)) > 0.001 ||
      Math.abs(num(form.pto_hours) - (o.pto_hours ?? 0)) > 0.001 ||
      Math.abs(num(form.bonus) - (o.bonus ?? 0)) > 0.005 ||
      Math.abs(num(form.reported_tips) - (o.reported_tips ?? 0)) > 0.005 ||
      Math.abs(num(form.tips_paid_out) - (o.tips_paid_out ?? 0)) > 0.005 ||
      payLines.some(line => Math.abs(num(lineAmounts[line.key] ?? '') - line.recorded) > 0.005)
    );
  }, [form, baseline, payLines, lineAmounts]);

  // Debounced preview fetch when corrected inputs change.
  const fetchPreview = useCallback(async (refresh = false) => {
    if (negativeError || numberError || payDateError || (hoursError && !refresh)) return;
    setPreviewLoading(true);
    setPreviewError(null);
    setQuarterRefusal(null);
    const generation = ++previewGeneration.current;
    try {
      const readRecorded = () => fetchRecordedBaseline(originalPayPeriod.id, originalItem);
      let baselineOnly = !baseline || Boolean(hoursError);
      const result = baselineOnly ? await readRecorded() : await payPeriodsApi.correctivePaycheckPreview(originalPayPeriod.id, {
        employee_id: originalItem.employee_id,
        corrected_inputs: correctedInputs,
        pay_date: form.pay_date,
      }).catch(async (error: unknown) => {
        if (!(error instanceof Error) || !/hours is too many for one paycheck/i.test(error.message)) throw error;
        // The typed hours may have passed against the older recorded amounts.
        // If those haven't changed, the refusal stands and is shown.
        const latest = await readRecorded();
        if (baseline && recordedFingerprint(latest.recorded ?? latest.original, previewLines(latest)) === recordedFingerprint(baseline, payLines)) throw error;
        baselineOnly = true;
        return latest;
      });
      if (generation === previewGeneration.current) {
        const recorded = result.recorded ?? result.original;
        const lines = previewLines(result);
        let nextReviewKey = currentReviewKey;
        if (!baseline) {
          const inputs = baselineFormInputs(result);
          baselineLoaded.current = true;
          reviewedKey.current = reviewKey(form.pay_date, {});
          setForm(current => ({ ...current, ...inputs }));
          setLineAmounts(recordedLineAmounts(lines));
          setLoaded(loadedFrom(recordedFormInputs(recorded), lines));
          setEdited(repairedHours(result));
        } else {
          // Someone else's correction changed what is recorded: a box whose
          // amount is now what is recorded isn't an edit any more, and boxes
          // staff haven't edited follow it, so they still mean "leave as is".
          const fresh = loadedFrom(recordedFormInputs(recorded), lines);
          const stillEdited = new Set([...edited].filter(key => key.startsWith('line:')
            ? differs(lineAmounts[key.slice(5)] ?? '', fresh.lines[key.slice(5)])
            : differs(form[key as (typeof TOTAL_FIELDS)[number]], fresh.totals[key as (typeof TOTAL_FIELDS)[number]])));
          const follow = TOTAL_FIELDS.filter(field => !stillEdited.has(field) && differs(form[field], fresh.totals[field]));
          const followLines = lines.filter(line => !stillEdited.has(`line:${line.key}`) && differs(lineAmounts[line.key] ?? '', fresh.lines[line.key]));
          const followedTotals = Object.fromEntries(follow.map(field => [field, fresh.totals[field]]));
          const followedLines = Object.fromEntries(followLines.map(line => [line.key, fresh.lines[line.key]]));
          if (follow.length) setForm(current => ({ ...current, ...followedTotals }));
          if (followLines.length) setLineAmounts(current => ({ ...current, ...followedLines }));
          if (stillEdited.size !== edited.size) setEdited(stillEdited);
          // Putting a box back means back to what is recorded now: typing the
          // older amount after seeing someone else's correction is an edit.
          setLoaded(fresh);
          // The preview reviews only what the server really previewed. When
          // what this window sends from now on differs, it previews that next.
          const next = changedInputs({ hours_worked, overtime_hours, holiday_hours, pto_hours, bonus, reported_tips, tips_paid_out, ...followedTotals },
            lines, { ...lineAmounts, ...followedLines }, fresh, recorded, stillEdited);
          reviewedKey.current = reviewKey(form.pay_date, baselineOnly ? {} : correctedInputs);
          nextReviewKey = reviewKey(form.pay_date, next);
        }
        setPayLines(lines);
        setBaseline(recorded);
        setPreviewKey(reviewedKey.current);
        setPreview(!baseline || reviewedKey.current === nextReviewKey ? result : null);
      }
    } catch (err) {
      if (generation === previewGeneration.current) {
        const refusal = quarterRefusalFrom(err);
        if (refusal && !payDateTouched.current && refusal.suggested !== form.pay_date) {
          // The default date doesn't work for a pay cut: use one that does.
          setPayDateMoved(refusal.suggested);
          setQuarterRefusal(null);
          setForm(current => ({ ...current, pay_date: refusal.suggested }));
        } else {
          setQuarterRefusal(refusal);
          setPreviewError(err instanceof Error ? err.message : 'Preview failed');
        }
        setPreview(null);
      }
    } finally {
      if (generation === previewGeneration.current) setPreviewLoading(false);
    }
  }, [baseline, payLines, currentReviewKey, setPreviewError, originalPayPeriod.id, originalItem, correctedInputs, negativeError, numberError, hoursError, form, payDateError, lineAmounts, edited,
    hours_worked, overtime_hours, holiday_hours, pto_hours, bonus, reported_tips, tips_paid_out]);

  useEffect(() => {
    if (!open || !baseline || !baselineLoaded.current) return;
    if (inputError || payDateError) {
      previewGeneration.current += 1;
      reviewedKey.current = null;
      setPreview(null);
      setPreviewLoading(false);
      return;
    }
    // Updating the baseline from this request must not schedule it again.
    if (reviewedKey.current === currentReviewKey) return;
    previewGeneration.current += 1;
    reviewedKey.current = null;
    setPreview(null);
    setPreviewLoading(true);
    const handle = setTimeout(() => void fetchPreview(), 350);
    return () => clearTimeout(handle);
  }, [open, baseline, currentReviewKey, fetchPreview, inputError, payDateError]);

  const canSubmit =
    !!baseline &&
    !inputError && !payDateError &&
    !!preview &&
    previewKey === currentReviewKey &&
    /^[0-9a-f]{64}$/.test(preview.meta.review_digest ?? '') &&
    Object.entries(correctedInputs).every(([key, value]) => key === 'pay_lines' || preview.corrected[key as keyof CorrectivePaycheckSnapshot] === value) &&
    payLines.every(line => previewLines(preview).some(reviewed => reviewed.key === line.key &&
      (line.follows_pay || Math.abs(reviewed.corrected - num(lineAmounts[line.key] ?? '')) < 0.005))) &&
    !previewLoading && !previewError &&
    !preview.meta.is_zero_change &&
    form.reason.trim().length > 0 &&
    form.pay_date.length > 0 &&
    !issuing;

  const hoursPrompt = usePaycheckHoursPrompt();

  const handleSubmit = async () => {
    if (hoursPrompt.inFlight.current || !canSubmit || !preview?.meta.review_digest) return;
    hoursPrompt.inFlight.current = true;
    setIssuing(true);
    setIssueError(null);
    try {
      const result = await payPeriodsApi.issueCorrectivePaycheck(originalPayPeriod.id, {
        employee_id: originalItem.employee_id,
        corrected_inputs: correctedInputs,
        expected_review_digest: preview!.meta.review_digest!,
        pay_date: form.pay_date,
        reason: form.reason.trim(),
        notes: form.notes.trim() || undefined,
      }, hoursPrompt.confirmHighHours);
      const issuedResult = { supplemental: result.supplemental_pay_period, correctiveItem: result.corrective_payroll_item };
      notify({ tone: 'success', message: `Corrective paycheck issued for ${originalItem.employee_name || 'this employee'}.` });
      // The preview's tax figures were an estimate; show what the server
      // counted once this correction (and anyone else's) was in.
      const incomeTax = result.income_tax;
      if (incomeTax?.income_tax_checks_on_record != null && Math.abs(incomeTax.income_tax_deposit_difference ?? 0) > 0.005) {
        setIssued({ result: issuedResult, incomeTax });
      } else {
        onIssued(issuedResult);
        onOpenChange(false);
      }
    } catch (err) {
      if (apiErrorCode(err) === 'high_hours_canceled') return;
      setIssueError(err instanceof Error ? err.message : 'Failed to issue corrective paycheck');
      setPreview(null);
    } finally {
      hoursPrompt.inFlight.current = false;
      setIssuing(false);
    }
  };

  const deltas = preview?.deltas;
  const reportedTipsDelta = deltas?.reported_tips_delta ?? deltas?.reported_tips ?? 0;
  const tipsPaidOutDelta = deltas?.tips_paid_out_delta ?? deltas?.tips_paid_out ?? 0;
  const corrected = preview?.corrected;
  const recorded = preview?.recorded ?? preview?.original;
  const willGenerateCheck = preview?.meta.will_generate_check ?? false;
  // The supplemental pays the way the employee is paid today: the service
  // copies the employee's delivery method, or paper_check when it is unset.
  const paidByDirectDeposit = (originalItem.employee_payment_delivery_method || 'paper_check') === 'direct_deposit';
  const previewTitle = willGenerateCheck
    ? (paidByDirectDeposit ? 'Extra pay by direct deposit' : 'Extra pay on a separate check')
    : 'What this correction changes';
  const employeeName = originalItem.employee_name ?? 'this employee';
  // How the original paycheck was paid, for what to do when pay goes down.
  const originalPaidByDirectDeposit = (originalItem.effective_payment_delivery_method ?? originalItem.payment_delivery_method) === 'direct_deposit';
  const payGoesDown = !!deltas && deltas.net_pay < -0.005;
  const incomeTaxDown = preview?.meta.income_tax_change !== undefined && preview.meta.income_tax_change < -0.005
    ? -preview.meta.income_tax_change : null;
  const taxChange = preview?.meta.income_tax_change ?? 0;
  const taxFigures: CorrectionIncomeTaxFigures | null = preview?.meta.income_tax_checks_on_record != null ? preview.meta : null;
  // The figures show whenever the tax checks on record (with any this
  // correction adds) won't match the tax after it, whichever way tax moves.
  const taxMismatch = !!taxFigures && Math.abs(taxFigures.income_tax_deposit_difference ?? 0) > 0.005;
  const newTaxCheck = preview?.meta.income_tax_new_check ?? null;
  const autoTaxDeposits = preview?.meta.auto_income_tax_deposits === true;
  // Reopen unpaid payroll is offered only to people who can void the payroll.
  const canReopen = originalPayPeriod.can_void === true;
  const correctionsPath = originalPayPeriod.company_id
    ? `${payRunPath(originalPayPeriod.company_id, originalPayPeriod.id, 'activity')}#payroll-corrections` : null;
  const reviewedLines = preview ? previewLines(preview) : [];
  // A generic Bonus box beside a saved line called Bonus reads as the same
  // thing. Hide it while it has nothing in it; otherwise name the difference.
  const savedBonusLine = payLines.some(line => /\bbonus\b/i.test(line.label));
  const showGenericBonus = !savedBonusLine || (baseline?.bonus ?? 0) !== 0 || num(form.bonus) !== 0;
  const genericBonusLabel = savedBonusLine ? 'Other bonus (not a saved line)' : 'Bonus';
  const handleDialogOpenChange = (nextOpen: boolean): void => {
    if (!nextOpen && issuing) return;
    if (!nextOpen && issued) {
      onIssued(issued.result);
      return;
    }
    onOpenChange(nextOpen);
  };

  if (issued) return (
    <Dialog open={open} onOpenChange={handleDialogOpenChange}>
      <DialogContent className="max-h-[90dvh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Corrective paycheck issued</DialogTitle>
          <DialogDescription>Guam income tax for this payroll now, counting every correction issued so far.</DialogDescription>
        </DialogHeader>
        <div role="note" className="rounded border-l-4 border-amber-400 bg-amber-50 p-3 text-sm text-amber-950">
          <IncomeTaxFigures figures={issued.incomeTax} afterLabel="Tax for this payroll now" />
        </div>
        <DialogFooter>
          <Button onClick={() => onIssued(issued.result)}>Done</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );

  return (<>
    <Dialog open={open} onOpenChange={handleDialogOpenChange} dismissOnEscape={!issuing}>
      <DialogContent className="dialog-wide max-h-[90dvh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Issue Corrective Paycheck</DialogTitle>
          <DialogDescription>
            Issue a one-off corrective check for <strong>{employeeName}</strong> for pay period{' '}
            <strong>{originalPayPeriod.period_description ?? `${originalPayPeriod.start_date} – ${originalPayPeriod.end_date}`}</strong>.
            Payroll records the difference separately and updates year-to-date totals, taxes and reports.
          </DialogDescription>
        </DialogHeader>

        <div className="grid grid-cols-1 gap-6 lg:grid-cols-2">
          {/* Inputs */}
          <div className="space-y-3">
            <h3 className="text-sm font-semibold text-gray-900">What the totals should be</h3>
            <p className="text-xs text-gray-500">
              Enter what each total should have been, not the difference. The difference uses the amounts already recorded, including earlier corrections.
            </p>
            {baseline && HOUR_FIELDS.some(field => (baseline[field] ?? 0) < 0) && (
              <p className="text-sm text-gray-700" role="status">
                Voiding earlier corrections left some recorded hours below zero.
                Check what the total hours should have been before issuing this correction.
              </p>
            )}

            {inputError && <p role="alert" className="text-sm text-red-700">{inputError}</p>}

            <FieldRow label="Regular hours" recorded={baseline ? baseline.hours_worked ?? 0 : undefined} value={form.hours_worked}>
              <NumericInput
                aria-label="Regular hours" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.hours_worked === '' ? null : Number(form.hours_worked)}
                onValueChange={value => editTotal('hours_worked', value)}
              />
            </FieldRow>
            <FieldRow label="Overtime hours" recorded={baseline ? baseline.overtime_hours ?? 0 : undefined} value={form.overtime_hours}>
              <NumericInput
                aria-label="Overtime hours" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.overtime_hours === '' ? null : Number(form.overtime_hours)}
                onValueChange={value => editTotal('overtime_hours', value)}
              />
            </FieldRow>
            <FieldRow label="Holiday hours" recorded={baseline ? baseline.holiday_hours ?? 0 : undefined} value={form.holiday_hours}>
              <NumericInput
                aria-label="Holiday hours" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.holiday_hours === '' ? null : Number(form.holiday_hours)}
                onValueChange={value => editTotal('holiday_hours', value)}
              />
            </FieldRow>
            <FieldRow label="PTO hours" recorded={baseline ? baseline.pto_hours ?? 0 : undefined} value={form.pto_hours}>
              <NumericInput
                aria-label="PTO hours" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.pto_hours === '' ? null : Number(form.pto_hours)}
                onValueChange={value => editTotal('pto_hours', value)}
              />
            </FieldRow>
            {payLines.length > 0 && (
              <div className="space-y-3 rounded-lg border border-neutral-200 p-3">
                <div>
                  <h4 className="text-sm font-semibold text-gray-900">Extra pay on this paycheck</h4>
                  <p className="text-xs text-gray-500">These are the paycheck’s own saved lines. Change the amount; the name and how it’s taxed stay the same.</p>
                </div>
                {payLines.map(line => {
                  const hint = [line.kind === 'taxable_addition' ? 'Taxed' : 'Not taxed', line.follows_pay ? 'a percentage of pay' : null].filter(Boolean).join(' · ');
                  return (
                    <FieldRow key={line.key} label={lineName(line, payLines)} hint={hint}
                      recorded={line.recorded} value={lineAmounts[line.key] ?? ''} prefix="$">
                      {/* No minimum here: a typed minus sign must show as a refusal, never turn -100 into 100. */}
                      <NumericInput
                        aria-label={lineName(line, payLines)}
                        disabled={!baseline || issuing || !!line.ambiguous || !!line.follows_pay}
                        notifyEmptyOnChange
                        inputMode="decimal"
                        value={(lineAmounts[line.key] ?? '') === '' ? null : Number(lineAmounts[line.key])}
                        onValueChange={value => editLine(line.key, value)}
                      />
                      {line.ambiguous && <p className="mt-1 text-xs text-gray-600">Two saved lines have this name, so this one can’t be changed here. Ask an admin.</p>}
                      {line.follows_pay && <p className="mt-1 text-xs text-gray-600">This line follows the pay. Change the pay and it moves with it.</p>}
                    </FieldRow>
                  );
                })}
              </div>
            )}
            {showGenericBonus && (
              <FieldRow label={genericBonusLabel} recorded={baseline ? baseline.bonus ?? 0 : undefined} value={form.bonus} prefix="$">
                <NumericInput
                  aria-label={genericBonusLabel} disabled={!baseline || issuing}
                  min={0}
                  notifyEmptyOnChange
                  inputMode="decimal"
                  value={form.bonus === '' ? null : Number(form.bonus)}
                  onValueChange={value => editTotal('bonus', value)}
                />
              </FieldRow>
            )}
            <FieldRow label="Reported tips" recorded={baseline ? baseline.reported_tips ?? 0 : undefined} value={form.reported_tips} prefix="$">
              <NumericInput
                aria-label="Reported tips" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.reported_tips === '' ? null : Number(form.reported_tips)}
                onValueChange={value => editTotal('reported_tips', value)}
              />
            </FieldRow>
            <FieldRow label="Tips paid out" recorded={baseline ? baseline.tips_paid_out ?? 0 : undefined} value={form.tips_paid_out} prefix="$">
              <NumericInput
                aria-label="Tips paid out" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.tips_paid_out === '' ? null : Number(form.tips_paid_out)}
                onValueChange={value => editTotal('tips_paid_out', value)}
              />
            </FieldRow>
          </div>

          {/* Preview */}
          <div className="space-y-3 rounded-lg border bg-gray-50 p-4">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <h3 className="text-sm font-semibold text-gray-900">{previewTitle}</h3>
              <Button type="button" size="sm" variant="outline" disabled={issuing || previewLoading}
                onClick={() => void fetchPreview(true)}>Refresh correction preview</Button>
              {previewLoading && (
                <span className="text-xs text-gray-500">Calculating…</span>
              )}
            </div>

            {!inputsChanged && (!preview || preview.meta.is_zero_change) && (
              <p className="text-sm italic text-gray-500">
                Change a total to see what the correction adds or takes off.
              </p>
            )}

            {previewError && (
              <ActionFeedback retryKey={previewErrorFeedbackAttempt} tone="error" message={previewError} />
            )}
            {previewError && quarterRefusal && (
              <div className="flex flex-wrap items-center gap-3 text-sm">
                <Button type="button" size="sm" variant="outline" disabled={issuing}
                  onClick={() => setForm(f => ({ ...f, pay_date: quarterRefusal.suggested }))}>Use {formatDateText(quarterRefusal.suggested)}</Button>
                {quarterRefusal.amendment && <Form941xLink amendment={quarterRefusal.amendment} />}
              </div>
            )}
            {preview?.meta.form_941_amendment && (
              <div role="note" className="rounded border-l-4 border-amber-400 bg-amber-50 p-3 text-sm text-amber-950">
                The app shows the {preview.meta.form_941_amendment.quarter} Form 941 as filed. This correction lowers taxable wages in that
                quarter, so that 941 must be amended with a Form 941-X too.{' '}
                <Form941xLink amendment={preview.meta.form_941_amendment} />
              </div>
            )}
            {preview && !/^[0-9a-f]{64}$/.test(preview.meta.review_digest ?? '') && (
              <p role="alert" className="text-sm text-red-700">A verified preview is required. Refresh the correction preview before issuing.</p>
            )}

            {preview?.meta.is_zero_change && (
              <p className="text-sm text-gray-600">
                The corrected inputs match the recorded amounts — nothing to issue.
              </p>
            )}
            {preview?.meta.earlier_pay_cut_note && (
              <p role="note" className="rounded border border-amber-300 bg-amber-50 p-3 text-sm text-gray-900">
                {preview.meta.earlier_pay_cut_note}
              </p>
            )}

            {!!preview?.meta.legacy_unposted_employer_component?.length && (
              <div role="note" className="space-y-2 rounded border border-amber-300 bg-amber-50 p-3 text-sm text-gray-900">
                <p className="font-semibold">Reviewed legacy employer omissions</p>
                <p>These employer amounts were saved on the original paycheck but omitted by the old liability rules. This correction posts only the change; the historical omission remains recorded for reconciliation.</p>
                <ul className="list-disc space-y-1 pl-5">
                  {preview.meta.legacy_unposted_employer_component.map((component) => (
                    <li key={`${component.payroll_item_id}:${component.component_key}`}>
                      <span className="tabular-nums">{component.label}: {formatCurrency(Number(component.amount))}</span>
                      <span className="block text-xs">{component.reason}</span>
                    </li>
                  ))}
                </ul>
              </div>
            )}
            {preview?.meta.legacy_employer_posting_compatibility?.filter((evidence) => Number(evidence.legacy_insurance_classification) !== 0).map((evidence) => (
              <p key={evidence.payroll_item_id} role="note" className="text-sm text-gray-900">
                The old insurance aggregate included <span className="tabular-nums">{formatCurrency(Number(evidence.legacy_insurance_classification))}</span> of employer contributions. Its historical posting is retained in the correction audit for reconciliation.
              </p>
            ))}

            {preview && !preview.meta.is_zero_change && deltas && recorded && corrected && (
              <div className="space-y-2 text-sm">
                <p className="text-xs text-gray-600">Recorded amounts include the original paycheck and {preview.meta.active_corrective_count ?? 0} active corrections. Each line shows the recorded amount, the corrected amount and the difference.</p>
                <p className="text-xs text-gray-600">Original paycheck: gross {formatCurrency(preview.original.gross_pay)} · net {formatCurrency(preview.original.net_pay)}.</p>
                {reviewedLines.filter(line => Math.abs(line.corrected - line.recorded) > 0.005).map(line => (
                  <DeltaLine key={line.key} label={lineName(line, reviewedLines)} original={line.recorded} corrected={line.corrected}
                    delta={Math.round((line.corrected - line.recorded) * 100) / 100} />
                ))}
                {reviewedLines.filter(line => line.follows_pay && Math.abs(line.corrected - line.recorded) > 0.005).map(line => (
                  <p key={`follows:${line.key}`} role="note" className="text-xs font-medium text-gray-700">{lineName(line, reviewedLines)} changes too, because it’s a percentage of pay.</p>
                ))}
                <DeltaLine label="Gross pay" original={recorded.gross_pay} corrected={corrected.gross_pay} delta={deltas.gross_pay} />
                <DeltaLine label="Guam income tax" original={recorded.withholding_tax} corrected={corrected.withholding_tax} delta={deltas.withholding_tax} />
                <DeltaLine label="Social Security" original={recorded.social_security_tax} corrected={corrected.social_security_tax} delta={deltas.social_security_tax} />
                <DeltaLine label="Medicare" original={recorded.medicare_tax} corrected={corrected.medicare_tax} delta={deltas.medicare_tax} />
                {(Math.abs(recorded.retirement_payment) > 0.005 || Math.abs(deltas.retirement_payment ?? 0) > 0.005) && (
                  <DeltaLine label="401(k)" original={recorded.retirement_payment} corrected={corrected.retirement_payment} delta={deltas.retirement_payment ?? 0} />
                )}
                {(Math.abs(recorded.roth_retirement_payment) > 0.005 || Math.abs(deltas.roth_retirement_payment ?? 0) > 0.005) && (
                  <DeltaLine label="Roth 401(k)" original={recorded.roth_retirement_payment} corrected={corrected.roth_retirement_payment} delta={deltas.roth_retirement_payment ?? 0} />
                )}
                <DeltaLine label="Reported tips" original={recorded.reported_tips} corrected={corrected.reported_tips} delta={reportedTipsDelta} />
                <DeltaLine label="Tips paid out" original={recorded.tips_paid_out} corrected={corrected.tips_paid_out} delta={tipsPaidOutDelta} />
                <hr />
                <DeltaLine label="Net pay" original={recorded.net_pay} corrected={corrected.net_pay} delta={deltas.net_pay} bold />
                <div className="mt-2 rounded border-l-4 border-blue-400 bg-blue-50 p-3 text-xs text-blue-900">
                  {willGenerateCheck ? (
                    <>
                      {paidByDirectDeposit ? (
                        <>
                          <p className="font-medium">A new direct-deposit payment of {formatCurrency(deltas.net_pay)} will be recorded.</p>
                          <p>Send the transfer at the bank, then confirm it on
                          the correction’s Paychecks tab. It gets its own
                          pay stub, FIT deposit (if enabled), tax sync, and
                          transmittal. YTDs and reports update automatically.</p>
                        </>
                      ) : (
                        <>
                          <p className="font-medium">A new check will be cut for {formatCurrency(deltas.net_pay)}.</p>
                          <p>The correction gets its own check number, FIT
                          deposit (if enabled), tax sync, and transmittal.
                          YTDs and reports update automatically.</p>
                        </>
                      )}
                    </>
                  ) : payGoesDown ? (
                    <>
                      {/* The app knows the change in recorded pay, not what was really paid or got back. */}
                      <p className="font-medium">Take-home pay goes down by {formatCurrency(-deltas.net_pay)}. No payment will be issued.</p>
                      {canReopen && <p>If nobody has been paid yet, close this and check whether you can reopen it with Reopen unpaid payroll in{' '}
                        {correctionsPath
                          ? <Link className="font-semibold underline" to={correctionsPath} onClick={() => onOpenChange(false)}>Payroll corrections</Link>
                          : 'Payroll corrections'}{' '}
                        instead. Reopening redoes the checks{autoTaxDeposits ? ', deposits and tax deposit' : ' and deposits'} at the right amounts.</p>}
                      {/* The original payment itself, not the amount after earlier corrections. */}
                      <p>Already paid? The original {originalPaidByDirectDeposit ? 'deposit' : 'check'} stays at {formatCurrency(preview.original.net_pay)} in the app.
                        {' '}Correct pay is {formatCurrency(corrected.net_pay)}. Compare that with what was actually paid and arrange any difference.</p>
                      <p>Year-to-date totals, W-2s and reports update when you issue this.</p>
                    </>
                  ) : (
                    <>
                      <p className="font-medium">Take-home pay doesn’t change. No payment will be issued.</p>
                      <p>Year-to-date totals, W-2s and reports update when you issue this.</p>
                    </>
                  )}
                </div>
                {(taxMismatch || incomeTaxDown !== null) && (
                  <div role="note" className="rounded border-l-4 border-amber-400 bg-amber-50 p-3 text-xs text-amber-950">
                    {taxMismatch && taxFigures ? <>
                      {incomeTaxDown !== null && <p className="font-medium">Guam income tax goes down by {formatCurrency(incomeTaxDown)}.</p>}
                      {taxChange > 0.005 && <p className="font-medium">Guam income tax goes up by {formatCurrency(taxChange)}.</p>}
                      {newTaxCheck !== null && newTaxCheck > 0.005 && <p>Issuing this adds a Guam income tax check of {formatCurrency(newTaxCheck)}, counted below.</p>}
                      <p>{incomeTaxDown !== null ? 'The app doesn’t lower Guam income tax checks it already made. ' : ''}For this payroll, counting every correction (estimate until you issue: someone else may be correcting it too):</p>
                      <IncomeTaxFigures figures={taxFigures} afterLabel="Tax after this correction" />
                    </> : <p className="font-medium">Guam income tax for this payroll goes down by {formatCurrency(incomeTaxDown ?? 0)}.</p>}
                  </div>
                )}
              </div>
            )}
          </div>
        </div>

        {/* Why + when */}
        <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
          <div>
            <Label htmlFor="cpr-reason">Reason <span className="text-red-500">*</span></Label>
            <Textarea
              id="cpr-reason"
              rows={2}
              value={form.reason}
              onChange={e => setForm(f => ({ ...f, reason: e.target.value }))}
              placeholder="e.g. Client reported actual 80h worked, original entry was 60h"
            />
            <p className="mt-1 text-xs text-gray-500">Saved with the correction.</p>
          </div>
          <div>
            <Label htmlFor="cpr-pay-date">Corrective check pay date <span className="text-red-500">*</span></Label>
            <Input
              id="cpr-pay-date"
              type="date"
              value={form.pay_date}
              onChange={e => { payDateTouched.current = true; setPayDateMoved(null); setForm(f => ({ ...f, pay_date: e.target.value })); }}
              min={originalPayPeriod.pay_date}
            />
            {payDateError && <ActionFeedback tone="error" message={payDateError} />}
            {payDateMoved && form.pay_date === payDateMoved && (
              <p className="mt-1 text-xs text-gray-700">Set to {formatDateText(payDateMoved)}: a correction that lowers taxable wages is dated in the same quarter as the paycheck it corrects.</p>
            )}
            <p className="mt-1 text-xs text-gray-500">Must be in the original tax year and on or after the original period's pay date ({originalPayPeriod.pay_date}).</p>
          </div>
        </div>

        {issueError && (
          <ActionFeedback retryKey={issueErrorFeedbackAttempt} tone="error" message={issueError} />
        )}

        <DialogFooter>
          <Button variant="outline" onClick={() => onOpenChange(false)} disabled={issuing}>
            Cancel
          </Button>
          <Button onClick={handleSubmit} disabled={!canSubmit}>
            {issuing ? 'Issuing…' : 'Issue corrective paycheck'}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
    {hoursPrompt.dialog}
  </>);
}

function formatDateText(iso: string): string {
  const [year, month, day] = iso.split('-').map(Number);
  return new Date(Date.UTC(year, month - 1, day)).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' });
}

// The server's refusal of a pay cut dated in another quarter, with the date
// that works and, when that quarter's 941 is on file, the 941-X page.
function quarterRefusalFrom(error: unknown): { suggested: string; amendment: Form941AmendmentNeeded | null } | null {
  if (apiErrorCode(error) !== 'pay_date_outside_quarter') return null;
  const data = (error as { data?: { suggested_pay_date?: unknown; form_941_amendment?: Form941AmendmentNeeded | null } }).data ?? {};
  if (typeof data.suggested_pay_date !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(data.suggested_pay_date)) return null;
  return { suggested: data.suggested_pay_date, amendment: data.form_941_amendment ?? null };
}

// A new tab, so the correction being typed here isn't lost.
function Form941xLink({ amendment }: { amendment: Form941AmendmentNeeded }) {
  return <><Link className="font-semibold underline" to={amendment.path} target="_blank" rel="noopener noreferrer">Open Form 941-X corrections</Link> (opens in a new tab)</>;
}

// Three plain figures for the payroll's Guam income tax. The app can't see
// what was really deposited or credited, so it gives figures, not steps.
function IncomeTaxFigures({ figures, afterLabel }: { figures: CorrectionIncomeTaxFigures; afterLabel: string }) {
  const onRecord = figures.income_tax_checks_on_record ?? 0;
  const after = figures.income_tax_after_correction ?? 0;
  const difference = figures.income_tax_deposit_difference ?? Math.round((onRecord - after) * 100) / 100;
  return (
    <div className="space-y-2">
      <dl className="grid grid-cols-[minmax(0,1fr)_auto] gap-x-3 gap-y-1">
        <dt>Tax checks on record</dt><dd className="text-right tabular-nums">{formatCurrency(onRecord)}</dd>
        <dt>{afterLabel}</dt><dd className="text-right tabular-nums">{formatCurrency(after)}</dd>
        <dt className="font-medium">Difference</dt><dd className="text-right font-medium tabular-nums">{formatCurrency(difference)}</dd>
      </dl>
      <p>Before changing or sending any tax check, compare these figures with what has really been deposited and any credit already taken.</p>
    </div>
  );
}

interface FieldRowProps {
  label: string;
  hint?: string;
  recorded?: number;
  value: string;
  prefix?: string;
  children: React.ReactNode;
}

function FieldRow({ label, hint, recorded, value, prefix, children }: FieldRowProps) {
  const formatAmount = (amount: number) => prefix === '$' ? formatCurrency(amount) : amount.toFixed(2);
  const difference = recorded === undefined ? null : Math.round((num(value) - recorded) * 100) / 100;
  return (
    <div className="grid grid-cols-1 gap-2 rounded-lg border border-neutral-100 p-2 sm:grid-cols-12 sm:items-center sm:border-0 sm:p-0">
      <Label className="text-sm sm:col-span-5">
        {label}
        {hint && <span className="block text-xs font-normal text-gray-500">{hint}</span>}
      </Label>
      <div className="sm:col-span-4">{children}</div>
      <div className="text-xs text-gray-500 sm:col-span-3 sm:text-right">
        <div>Recorded {recorded === undefined ? '—' : formatAmount(recorded)}</div>
        <div className="font-semibold">Difference {difference === null ? '—' : `${difference > 0 ? '+' : ''}${formatAmount(difference)}`}</div>
      </div>
    </div>
  );
}

interface DeltaLineProps {
  label: string;
  original: number;
  corrected: number;
  delta: number;
  bold?: boolean;
}

function DeltaLine({ label, original, corrected, delta, bold }: DeltaLineProps) {
  const positive = delta > 0.005;
  const negative = delta < -0.005;
  const deltaClass = positive ? 'text-green-700' : negative ? 'text-red-700' : 'text-gray-500';
  return (
    <div className={`grid grid-cols-[minmax(0,1fr)_auto_auto] gap-2 sm:grid-cols-12 ${bold ? 'font-semibold' : ''}`}>
      <span className="col-span-3 sm:col-span-5">{label}</span>
      <span className="text-right text-gray-600 sm:col-span-3">{formatCurrency(original)}</span>
      <span className="text-center text-gray-400 sm:col-span-1">→</span>
      <span className="text-right sm:col-span-3">{formatCurrency(corrected)}</span>
      <span className={`col-span-3 text-right text-xs sm:col-span-12 ${deltaClass}`}>
        Difference {positive ? '+' : ''}
        {formatCurrency(delta)}
      </span>
    </div>
  );
}
