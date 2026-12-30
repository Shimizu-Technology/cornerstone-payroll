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
import { payPeriodsApi } from '@/services/api';
import { formatCurrency } from '@/lib/utils';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { tooManyHoursMessage } from '@/lib/periodHours';
import type {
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
  const reviewedKey = useRef<string | null>(null);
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
        baselineLoaded.current = true;
        setBaseline(recorded);
        reviewedKey.current = reviewKey(payDate, correctionInputs(inputs));
        setForm(current => ({ ...current, ...inputs }));
        setPreview(result);
      }).catch(err => {
        if (generation === previewGeneration.current) setPreviewError(err instanceof Error ? err.message : 'Could not verify the recorded correction baseline');
      }).finally(() => {
        if (generation === previewGeneration.current) setPreviewLoading(false);
      });
    return () => { previewGeneration.current += 1; baselineLoaded.current = false; };
  }, [open, originalItem.id, originalItem.employee_id, originalPayPeriod.id, setIssueError, setPreviewError]); // eslint-disable-line react-hooks/exhaustive-deps

  const numberError = Object.entries(form).filter(([key]) => !['pay_date', 'reason', 'notes'].includes(key))
    .some(([, value]) => value !== '' && (!Number.isFinite(Number(value)) || !/^-?\d+(?:\.\d{1,2})?$/.test(value)))
    ? 'Hours and money must use no more than two decimal places. Review the value before requesting a preview or issuing.'
    : null;
  const hoursError = baseline && tooManyHoursMessage(form, baseline, originalPayPeriod.start_date, originalPayPeriod.end_date);
  const inputError = numberError ?? hoursError;

  const payDateError = form.pay_date && form.pay_date.slice(0, 4) !== originalPayPeriod.pay_date.slice(0, 4)
    ? 'Prior-year corrections require a separately reviewed prior-year process; this paycheck cannot move wages between tax years.'
    : null;

  const { hours_worked, overtime_hours, holiday_hours, pto_hours, bonus, reported_tips, tips_paid_out } = form;
  const correctedInputs = useMemo(
    () => correctionInputs({ hours_worked, overtime_hours, holiday_hours, pto_hours, bonus, reported_tips, tips_paid_out }),
    [hours_worked, overtime_hours, holiday_hours, pto_hours, bonus, reported_tips, tips_paid_out],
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
      Math.abs(num(form.tips_paid_out) - (o.tips_paid_out ?? 0)) > 0.005
    );
  }, [form, baseline]);

  // Debounced preview fetch when corrected inputs change.
  const fetchPreview = useCallback(async (refresh = false) => {
    if (numberError || payDateError || (hoursError && !refresh)) return;
    setPreviewLoading(true);
    setPreviewError(null);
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
        const recordedKey = (recorded: typeof latest.original) => reviewKey(form.pay_date, correctionInputs(recordedFormInputs(recorded)));
        if (baseline && recordedKey(latest.recorded ?? latest.original) === recordedKey(baseline)) throw error;
        baselineOnly = true;
        return latest;
      });
      if (generation === previewGeneration.current) {
        const recorded = result.recorded ?? result.original;
        if (!baseline) {
          const inputs = baselineFormInputs(result);
          baselineLoaded.current = true;
          reviewedKey.current = reviewKey(form.pay_date, correctionInputs(inputs));
          setForm(current => ({ ...current, ...inputs }));
        } else {
          reviewedKey.current = baselineOnly ? reviewKey(form.pay_date, correctionInputs(recordedFormInputs(recorded))) : currentReviewKey;
        }
        setBaseline(recorded);
        setPreview(!baseline || reviewedKey.current === currentReviewKey ? result : null);
      }
    } catch (err) {
      if (generation === previewGeneration.current) {
        setPreviewError(err instanceof Error ? err.message : 'Preview failed');
        setPreview(null);
      }
    } finally {
      if (generation === previewGeneration.current) setPreviewLoading(false);
    }
  }, [baseline, currentReviewKey, setPreviewError, originalPayPeriod.id, originalItem, correctedInputs, numberError, hoursError, form.pay_date, payDateError]);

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
    /^[0-9a-f]{64}$/.test(preview.meta.review_digest ?? '') &&
    Object.entries(correctedInputs).every(([key, value]) => preview.corrected[key as keyof CorrectivePaycheckSnapshot] === value) &&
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
      onIssued({
        supplemental: result.supplemental_pay_period,
        correctiveItem: result.corrective_payroll_item,
      });
      notify({ tone: 'success', message: `Corrective paycheck issued for ${originalItem.employee_name || 'this employee'}.` });
      onOpenChange(false);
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
  const handleDialogOpenChange = (nextOpen: boolean): void => {
    if (!nextOpen && issuing) return;
    onOpenChange(nextOpen);
  };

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
                onValueChange={value => setForm(f => ({ ...f, hours_worked: value == null ? '' : String(value) }))}
              />
            </FieldRow>
            <FieldRow label="Overtime hours" recorded={baseline ? baseline.overtime_hours ?? 0 : undefined} value={form.overtime_hours}>
              <NumericInput
                aria-label="Overtime hours" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.overtime_hours === '' ? null : Number(form.overtime_hours)}
                onValueChange={value => setForm(f => ({ ...f, overtime_hours: value == null ? '' : String(value) }))}
              />
            </FieldRow>
            <FieldRow label="Holiday hours" recorded={baseline ? baseline.holiday_hours ?? 0 : undefined} value={form.holiday_hours}>
              <NumericInput
                aria-label="Holiday hours" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.holiday_hours === '' ? null : Number(form.holiday_hours)}
                onValueChange={value => setForm(f => ({ ...f, holiday_hours: value == null ? '' : String(value) }))}
              />
            </FieldRow>
            <FieldRow label="PTO hours" recorded={baseline ? baseline.pto_hours ?? 0 : undefined} value={form.pto_hours}>
              <NumericInput
                aria-label="PTO hours" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.pto_hours === '' ? null : Number(form.pto_hours)}
                onValueChange={value => setForm(f => ({ ...f, pto_hours: value == null ? '' : String(value) }))}
              />
            </FieldRow>
            <FieldRow label="Bonus" recorded={baseline ? baseline.bonus ?? 0 : undefined} value={form.bonus} prefix="$">
              <NumericInput
                aria-label="Bonus" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.bonus === '' ? null : Number(form.bonus)}
                onValueChange={value => setForm(f => ({ ...f, bonus: value == null ? '' : String(value) }))}
              />
            </FieldRow>
            <FieldRow label="Reported tips" recorded={baseline ? baseline.reported_tips ?? 0 : undefined} value={form.reported_tips} prefix="$">
              <NumericInput
                aria-label="Reported tips" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.reported_tips === '' ? null : Number(form.reported_tips)}
                onValueChange={value => setForm(f => ({ ...f, reported_tips: value == null ? '' : String(value) }))}
              />
            </FieldRow>
            <FieldRow label="Tips paid out" recorded={baseline ? baseline.tips_paid_out ?? 0 : undefined} value={form.tips_paid_out} prefix="$">
              <NumericInput
                aria-label="Tips paid out" disabled={!baseline || issuing}
                min={0}
                notifyEmptyOnChange
                inputMode="decimal"
                value={form.tips_paid_out === '' ? null : Number(form.tips_paid_out)}
                onValueChange={value => setForm(f => ({ ...f, tips_paid_out: value == null ? '' : String(value) }))}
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
                <DeltaLine label="Gross pay" original={recorded.gross_pay} corrected={corrected.gross_pay} delta={deltas.gross_pay} />
                <DeltaLine label="Guam income tax" original={recorded.withholding_tax} corrected={corrected.withholding_tax} delta={deltas.withholding_tax} />
                <DeltaLine label="Social Security" original={recorded.social_security_tax} corrected={corrected.social_security_tax} delta={deltas.social_security_tax} />
                <DeltaLine label="Medicare" original={recorded.medicare_tax} corrected={corrected.medicare_tax} delta={deltas.medicare_tax} />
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
                  ) : (
                    <>
                      <p className="font-medium">No payment will be issued (change in take-home pay is {formatCurrency(deltas.net_pay)}).</p>
                      <p>The correction will be recorded as an accounting
                      adjustment so YTDs/W-2s correct themselves, but you'll
                      need to recover any overpayment (e.g. via a deduction
                      in the next regular period).</p>
                    </>
                  )}
                </div>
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
              onChange={e => setForm(f => ({ ...f, pay_date: e.target.value }))}
              min={originalPayPeriod.pay_date}
            />
            {payDateError && <ActionFeedback tone="error" message={payDateError} />}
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

interface FieldRowProps {
  label: string;
  recorded?: number;
  value: string;
  prefix?: string;
  children: React.ReactNode;
}

function FieldRow({ label, recorded, value, prefix, children }: FieldRowProps) {
  const formatAmount = (amount: number) => prefix === '$' ? formatCurrency(amount) : amount.toFixed(2);
  const difference = recorded === undefined ? null : Math.round((num(value) - recorded) * 100) / 100;
  return (
    <div className="grid grid-cols-1 gap-2 rounded-lg border border-neutral-100 p-2 sm:grid-cols-12 sm:items-center sm:border-0 sm:p-0">
      <Label className="text-sm sm:col-span-5">{label}</Label>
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
