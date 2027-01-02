import { apiErrorCode } from '@/lib/api-error-code';
import { usePaycheckHoursPrompt } from './usePaycheckHoursPrompt';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { cloneElement, useState, useEffect, useId, useMemo, useRef, type ReactElement } from 'react';
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
  DialogDescription,
  DialogFooter,
} from '@/components/ui/dialog';
import { Button } from '@/components/ui/button';
import { Label } from '@/components/ui/label';
import { NumericInput } from '@/components/ui/numeric-input';
import { Textarea } from '@/components/ui/textarea';
import { checksApi } from '@/services/api';
import { formatCurrency } from '@/lib/utils';
import { hoursAcrossEntries, tooManyHoursMessage } from '@/lib/periodHours';
import type {
  PayPeriod,
  PayrollItem,
  PayrollItemWageRateHours,
  ReplaceCheckPreview,
  ReplaceCheckResult,
} from '@/types';
import { overtimeMultiplier } from '@/lib/overtime';
import { InAppLink } from '@/components/checks/InAppLink';
import { LOST_CHECK_LABEL, paycheckPath } from '@/components/checks/lostCheck';
import { HOLD_SECTION_ID, paymentHoldPath, REPLACE_DURING_HOLD } from '@/lib/payrollSourceHold';

// ---------------------------------------------------------------------------
// ReplaceCheckModal
//
// Used when an employee's check is *not in the wild* (never given out, or
// returned uncashed) and the financial values need to change. Unlike
// CorrectivePaycheckModal — which leaves the original alone and cuts a
// separate supplemental delta check — this modal voids the original check
// in place and produces ONE corrected replacement check.
//
// Mode auto-detection:
//   - Unprepared item -> in_place: same check #, just update financials.
//   - Prepared or printed item -> void_and_reissue: old # is voided, a new # is
//     assigned, and the new check becomes the canonical one.
// ---------------------------------------------------------------------------

interface ReplaceCheckModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  payPeriod: PayPeriod;
  payrollItem: PayrollItem;
  onReplaced: (result: ReplaceCheckResult) => void;
  /** Payment for this payroll is on hold, while the hold rule is on. canClear: this person can clear it. */
  hold?: { canClear: boolean; companyId: number };
}

interface FormState {
  hours_worked: string;
  overtime_hours: string;
  holiday_hours: string;
  pto_hours: string;
  pay_rate: string;
  bonus: string;
  reported_tips: string;
  tips_paid_out: string;
  reason: string;
  // Per-bucket hours for multi-rate employees. Empty array for single-rate.
  // Each bucket carries its label + rate (immutable in this UI) plus the
  // four hour columns the operator can edit.
  wage_rate_hours: WageRateRowForm[];
}

interface WageRateRowForm {
  employee_wage_rate_id?: number;
  label: string;
  rate: number;
  is_primary?: boolean;
  active?: boolean;
  regular_hours: string;
  overtime_hours: string;
  holiday_hours: string;
  pto_hours: string;
}

const MIN_REASON_LENGTH = 10;

function toStr(value: number | null | undefined): string {
  if (value === null || value === undefined || Number.isNaN(value)) return '';
  return String(value);
}

function num(value: string): number {
  const parsed = parseFloat(value);
  return Number.isFinite(parsed) ? parsed : 0;
}

function isMultiRateItem(item: PayrollItem): boolean {
  // We treat any item with at least one active wage_rate_hours entry as
  // multi-rate. The calculator only takes the bucket path when the array
  // is present, so this matches the backend's branching.
  const entries = (item.wage_rate_hours ?? []).filter((e) => e.active !== false);
  return entries.length > 0;
}

function bucketsToForm(entries: PayrollItemWageRateHours[] | undefined): WageRateRowForm[] {
  return (entries ?? [])
    .filter((e) => e.active !== false)
    .map((e) => ({
      employee_wage_rate_id: e.employee_wage_rate_id,
      label: e.label,
      rate: e.rate,
      is_primary: e.is_primary,
      active: e.active,
      regular_hours: toStr(e.regular_hours),
      overtime_hours: toStr(e.overtime_hours),
      holiday_hours: toStr(e.holiday_hours),
      pto_hours: toStr(e.pto_hours),
    }));
}

function bucketsToPayload(rows: WageRateRowForm[]): PayrollItemWageRateHours[] {
  return rows.map((row) => ({
    employee_wage_rate_id: row.employee_wage_rate_id,
    label: row.label,
    rate: row.rate,
    is_primary: row.is_primary,
    active: row.active ?? true,
    regular_hours: num(row.regular_hours),
    overtime_hours: num(row.overtime_hours),
    holiday_hours: num(row.holiday_hours),
    pto_hours: num(row.pto_hours),
  }));
}

function bucketGross(rows: WageRateRowForm[], employmentType?: string | null): number {
  return rows.reduce((sum, row) => {
    const reg = num(row.regular_hours) * row.rate;
    const ot = num(row.overtime_hours) * row.rate * overtimeMultiplier(employmentType);
    const hol = num(row.holiday_hours) * row.rate;
    const pto = num(row.pto_hours) * row.rate;
    return sum + reg + ot + hol + pto;
  }, 0);
}

export function ReplaceCheckModal({
  open,
  onOpenChange,
  payPeriod,
  payrollItem,
  onReplaced,
  hold,
}: ReplaceCheckModalProps) {
  const isMultiRate = useMemo(() => isMultiRateItem(payrollItem), [payrollItem]);

  const [form, setForm] = useState<FormState>(() => initialForm(payrollItem));
  // What the preview is worked out from on the recorded side: if any of it
  // changes while this window is open, the preview on screen no longer counts.
  const recordKey = JSON.stringify([
    payrollItem.id, payrollItem.check_number, payrollItem.check_prepared_at, payrollItem.check_printed_at,
    payrollItem.gross_pay, payrollItem.net_pay, initialForm(payrollItem),
  ]);
  // The last preview, with the exact record and inputs it was calculated from.
  const [previewed, setPreviewed] = useState<{ recordKey: string; inputs: Record<string, unknown>; result: ReplaceCheckPreview } | null>(null);
  const [previewLoading, setPreviewLoading] = useState(false);
  const [previewError, setPreviewError, previewErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  // Only the newest preview may show; an older one can answer late.
  const previewGeneration = useRef(0);
  const [submitting, setSubmitting] = useState(false);
  const [submitError, setSubmitError, submitErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const { notify } = useFeedback();

  // Reset on open / item change so previous submissions don't leak in.
  useEffect(() => {
    if (!open) return;
    previewGeneration.current += 1;
    setForm(initialForm(payrollItem));
    setPreviewed(null);
    setPreviewError(null);
    setSubmitError(null);
  }, [open, payrollItem.id]); // eslint-disable-line react-hooks/exhaustive-deps

  // The Lost check note comes first; keep first focus on the first value, as before.
  const inputsRef = useRef<HTMLDivElement>(null);
  const noteRef = useRef<HTMLDivElement>(null);
  const holdRef = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!open) return;
    const frame = window.requestAnimationFrame(() => {
      // Move only the focus the window placed itself, never a field someone already chose.
      const active = document.activeElement;
      const unplaced = !active || active === document.body || active.getAttribute('role') === 'dialog'
        || Boolean(noteRef.current?.contains(active)) || Boolean(holdRef.current?.contains(active));
      if (unplaced) inputsRef.current?.querySelector<HTMLInputElement>('input')?.focus();
    });
    return () => window.cancelAnimationFrame(frame);
  }, [open]);

  const correctedInputs = useMemo(() => {
    // For multi-rate items the calculator overwrites the aggregate scalar
    // hour fields from the wage_rate_hours sums — so sending those scalars
    // would be silently ignored. Instead, send the per-bucket payload (and
    // omit pay_rate, which is per-bucket too). Bonus/tips remain useful for
    // both modes.
    if (isMultiRate) {
      return {
        wage_rate_hours: bucketsToPayload(form.wage_rate_hours),
        bonus: num(form.bonus),
        reported_tips: num(form.reported_tips),
        tips_paid_out: num(form.tips_paid_out),
      };
    }
    return {
      hours_worked: num(form.hours_worked),
      overtime_hours: num(form.overtime_hours),
      holiday_hours: num(form.holiday_hours),
      pto_hours: num(form.pto_hours),
      pay_rate: num(form.pay_rate),
      bonus: num(form.bonus),
      reported_tips: num(form.reported_tips),
      tips_paid_out: num(form.tips_paid_out),
    };
  }, [
    isMultiRate,
    form.wage_rate_hours,
    form.hours_worked,
    form.overtime_hours,
    form.holiday_hours,
    form.pto_hours,
    form.pay_rate,
    form.bonus,
    form.reported_tips,
    form.tips_paid_out,
  ]);
  const inputsChanged = useMemo(() => {
    const o = payrollItem;
    if (isMultiRate) {
      const original = bucketsToForm(o.wage_rate_hours);
      // Length mismatch (e.g., a hidden inactive bucket) implies a change.
      if (form.wage_rate_hours.length !== original.length) return true;
      const bucketDiff = form.wage_rate_hours.some((row, i) => {
        const orig = original[i];
        if (!orig) return true;
        return (
          Math.abs(num(row.regular_hours) - num(orig.regular_hours)) > 0.001 ||
          Math.abs(num(row.overtime_hours) - num(orig.overtime_hours)) > 0.001 ||
          Math.abs(num(row.holiday_hours) - num(orig.holiday_hours)) > 0.001 ||
          Math.abs(num(row.pto_hours) - num(orig.pto_hours)) > 0.001
        );
      });
      return (
        bucketDiff ||
        Math.abs(num(form.bonus) - (o.bonus ?? 0)) > 0.005 ||
        Math.abs(num(form.reported_tips) - (o.reported_tips ?? 0)) > 0.005 ||
        Math.abs(num(form.tips_paid_out) - (o.tips_paid_out ?? 0)) > 0.005
      );
    }
    return (
      Math.abs(num(form.hours_worked) - (o.hours_worked ?? 0)) > 0.001 ||
      Math.abs(num(form.overtime_hours) - (o.overtime_hours ?? 0)) > 0.001 ||
      Math.abs(num(form.holiday_hours) - (o.holiday_hours ?? 0)) > 0.001 ||
      Math.abs(num(form.pto_hours) - (o.pto_hours ?? 0)) > 0.001 ||
      Math.abs(num(form.pay_rate) - (o.pay_rate ?? 0)) > 0.005 ||
      Math.abs(num(form.bonus) - (o.bonus ?? 0)) > 0.005 ||
      Math.abs(num(form.reported_tips) - (o.reported_tips ?? 0)) > 0.005 ||
      Math.abs(num(form.tips_paid_out) - (o.tips_paid_out ?? 0)) > 0.005
    );
  }, [form, payrollItem, isMultiRate]);

  const enteredHours = isMultiRate ? hoursAcrossEntries(form.wage_rate_hours) : form;
  const recordedHours = isMultiRate ? hoursAcrossEntries(bucketsToForm(payrollItem.wage_rate_hours)) : payrollItem;
  const hoursError = tooManyHoursMessage(enteredHours, recordedHours, payPeriod.start_date, payPeriod.end_date);

  // A preview counts only for the inputs and record on screen, never for earlier ones.
  const previewWanted = inputsChanged && !hoursError;
  const preview = previewWanted && previewed?.recordKey === recordKey && previewed.inputs === correctedInputs ? previewed.result : null;

  // Debounced preview fetch — same pattern as CorrectivePaycheckModal so the
  // UI doesn't fire on every keystroke. Any change retires the preview before it,
  // including one still on its way.
  useEffect(() => {
    const generation = ++previewGeneration.current;
    const wanted = open && previewWanted;
    setPreviewError(null);
    setPreviewLoading(wanted);
    if (!wanted) return;
    const handle = setTimeout(() => {
      checksApi.replaceCheckPreview(payrollItem.id, { corrected_inputs: correctedInputs })
        .then(result => { if (generation === previewGeneration.current) setPreviewed({ recordKey, inputs: correctedInputs, result }); })
        .catch((err: unknown) => { if (generation === previewGeneration.current) setPreviewError(err instanceof Error ? err.message : 'Preview failed'); })
        .finally(() => { if (generation === previewGeneration.current) setPreviewLoading(false); });
    }, 350);
    return () => {
      clearTimeout(handle);
      previewGeneration.current += 1;
    };
  }, [open, previewWanted, setPreviewError, payrollItem.id, recordKey, correctedInputs]);

  const reasonValid = form.reason.trim().length >= MIN_REASON_LENGTH;
  // For single-rate, the gating used to ensure pay_rate stayed non-negative.
  // For multi-rate the rate is per-bucket and immutable in this UI, so the
  // analogous guard is "no bucket has a negative hour entry."
  const numericValid = isMultiRate
    ? form.wage_rate_hours.every(
        (row) =>
          num(row.regular_hours) >= 0 &&
          num(row.overtime_hours) >= 0 &&
          num(row.holiday_hours) >= 0 &&
          num(row.pto_hours) >= 0,
      )
    : num(form.pay_rate) >= 0;
  const canSubmit =
    inputsChanged &&
    !!preview &&
    !previewLoading &&
    !previewError &&
    !preview.meta.is_zero_change &&
    reasonValid &&
    !submitting &&
    numericValid &&
    !hoursError;

  const hoursPrompt = usePaycheckHoursPrompt();

  const handleSubmit = async () => {
    if (hoursPrompt.inFlight.current || !canSubmit) return;
    hoursPrompt.inFlight.current = true;
    setSubmitting(true);
    setSubmitError(null);
    try {
      const result = await checksApi.replaceCheck(payrollItem.id, {
        corrected_inputs: correctedInputs,
        reason: form.reason.trim(),
        expected_check_number: payrollItem.check_number ?? null,
      }, hoursPrompt.confirmHighHours);
      onReplaced(result);
      notify({ tone: 'success', message: 'Replacement check created.' });
      onOpenChange(false);
    } catch (err) {
      if (apiErrorCode(err) === 'high_hours_canceled') return;
      setSubmitError(err instanceof Error ? err.message : 'Failed to replace check');
    } finally {
      hoursPrompt.inFlight.current = false;
      setSubmitting(false);
    }
  };

  const original = preview?.original;
  const corrected = preview?.corrected;
  const mode = preview?.mode;
  const employeeName = payrollItem.employee_name ?? 'this employee';
  // The right tool for a lost, stolen or damaged check: the same amount on a new check.
  const lostCheckHref = payPeriod.company_id ? paycheckPath(payPeriod.company_id, payPeriod.id, payrollItem.id, { lost: true }) : null;
  const lostCheckLink = lostCheckHref
    ? <InAppLink to={lostCheckHref} onClick={() => onOpenChange(false)} className="font-semibold text-primary-700 underline">{LOST_CHECK_LABEL}</InAppLink>
    : <strong>{LOST_CHECK_LABEL}</strong>;
  const goToHold = (): void => {
    onOpenChange(false);
    // The link's own page may already be open at that section, so nothing would
    // move: go there once the closing window has given the focus back.
    window.setTimeout(() => {
      const section = document.getElementById(HOLD_SECTION_ID);
      section?.scrollIntoView?.({ block: 'start' });
      section?.focus({ preventScroll: true });
    }, 50);
  };
  const handleDialogOpenChange = (nextOpen: boolean): void => {
    if (!nextOpen && submitting) return;
    onOpenChange(nextOpen);
  };

  return (<>
    <Dialog open={open} onOpenChange={handleDialogOpenChange} dismissOnEscape={!submitting}>
      <DialogContent className="dialog-wide max-h-[90dvh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Replace check (uncashed)</DialogTitle>
          <DialogDescription>
            Replace <strong>{employeeName}</strong>'s check on the committed
            period{' '}
            <strong>
              {payPeriod.period_description ?? `${payPeriod.start_date} – ${payPeriod.end_date}`}
            </strong>
            . Use this when the original check is in your possession (never
            distributed, or returned uncashed). The original check number is
            voided and a single corrected replacement is issued. YTDs and
            reports update atomically.
          </DialogDescription>
        </DialogHeader>

        {hold && (
          <div ref={holdRef} role="note" aria-label="Payment hold" className="mb-3 rounded-lg border border-warning-200 bg-warning-50 p-3 text-sm leading-6 text-warning-900">
            <p>{REPLACE_DURING_HOLD}</p>
            <InAppLink to={paymentHoldPath(hold.companyId, payPeriod.id)} onClick={goToHold}
              className="inline-flex min-h-11 items-center font-semibold underline underline-offset-2">
              {hold.canClear ? 'Clear the hold' : 'See what has to be cleared'}
            </InAppLink>
          </div>
        )}

        <div ref={noteRef} role="note" className="rounded-lg border border-blue-200 bg-blue-50 p-3 text-sm leading-6 text-blue-950">
          <p><strong>This is for changing the amount.</strong> Check lost, stolen or damaged, and the amount is right? This is the wrong tool: use {lostCheckLink}{lostCheckHref ? '' : ' on the pay run\'s Paychecks tab'}. It makes a new check for the same amount.</p>
        </div>

        <ModeBanner mode={mode} originalCheckNumber={payrollItem.check_number} payrollItem={payrollItem} />

        <div className="grid grid-cols-1 gap-6 lg:grid-cols-2">
          {/* Inputs */}
          <div ref={inputsRef} className="space-y-3">
            <h3 className="text-sm font-semibold text-gray-900">Corrected values</h3>
            {isMultiRate ? (
              <p className="text-xs text-gray-500">
                Enter the corrected hours for each earning entry below.
                Gross is recalculated using each entry's saved rate, then
                taxes are recalculated from the corrected gross.
              </p>
            ) : (
              <p className="text-xs text-gray-500">
                Enter what the values should be on the replacement check. Pay
                rate is editable in case the original used the wrong rate.
              </p>
            )}

            {hoursError && <p role="alert" className="text-sm text-red-700">{hoursError}</p>}

            {isMultiRate ? (
              <div className="space-y-3">
                {form.wage_rate_hours.map((row, i) => (
                  <div
                    key={`${row.label}-${row.employee_wage_rate_id ?? i}`}
                    className="rounded border border-gray-200 bg-white p-3"
                  >
                    <div className="mb-2 flex items-center justify-between">
                      <span className="text-sm font-medium text-gray-900">{row.label}</span>
                      <span className="text-xs text-gray-500">
                        {formatCurrency(row.rate)}/hr
                      </span>
                    </div>
                    <div className="grid grid-cols-2 gap-2 sm:grid-cols-4">
                      <BucketInput
                        label="Regular"
                        value={row.regular_hours}
                        onChange={(v) =>
                          setForm((f) => ({
                            ...f,
                            wage_rate_hours: f.wage_rate_hours.map((r, idx) =>
                              idx === i ? { ...r, regular_hours: v } : r,
                            ),
                          }))
                        }
                      />
                      <BucketInput
                        label="Overtime"
                        value={row.overtime_hours}
                        onChange={(v) =>
                          setForm((f) => ({
                            ...f,
                            wage_rate_hours: f.wage_rate_hours.map((r, idx) =>
                              idx === i ? { ...r, overtime_hours: v } : r,
                            ),
                          }))
                        }
                      />
                      <BucketInput
                        label="Holiday"
                        value={row.holiday_hours}
                        onChange={(v) =>
                          setForm((f) => ({
                            ...f,
                            wage_rate_hours: f.wage_rate_hours.map((r, idx) =>
                              idx === i ? { ...r, holiday_hours: v } : r,
                            ),
                          }))
                        }
                      />
                      <BucketInput
                        label="PTO"
                        value={row.pto_hours}
                        onChange={(v) =>
                          setForm((f) => ({
                            ...f,
                            wage_rate_hours: f.wage_rate_hours.map((r, idx) =>
                              idx === i ? { ...r, pto_hours: v } : r,
                            ),
                          }))
                        }
                      />
                    </div>
                  </div>
                ))}
                <div className="rounded bg-gray-100 px-3 py-2 text-xs text-gray-700">
                  Bucket gross (locally computed):{' '}
                  <span className="font-semibold">
                    {formatCurrency(bucketGross(form.wage_rate_hours, payrollItem.employment_type))}
                  </span>{' '}
                  — final taxes & net come from the server preview on the right.
                </div>
                <FieldRow label="Bonus" original={payrollItem.bonus} prefix="$">
                  <NumericInput
                    min={0}
                    inputMode="decimal"
                    value={form.bonus === '' ? null : Number(form.bonus)}
                    onValueChange={(value) => setForm((f) => ({ ...f, bonus: value == null ? '' : String(value) }))}
                  />
                </FieldRow>
                <FieldRow label="Reported tips" original={payrollItem.reported_tips} prefix="$">
                  <NumericInput
                    min={0}
                    inputMode="decimal"
                    value={form.reported_tips === '' ? null : Number(form.reported_tips)}
                    onValueChange={(value) =>
                      setForm((f) => ({ ...f, reported_tips: value == null ? '' : String(value) }))
                    }
                  />
                </FieldRow>
                <FieldRow label="Tips paid out" original={payrollItem.tips_paid_out} prefix="$">
                  <NumericInput
                    min={0}
                    inputMode="decimal"
                    value={form.tips_paid_out === '' ? null : Number(form.tips_paid_out)}
                    onValueChange={(value) =>
                      setForm((f) => ({ ...f, tips_paid_out: value == null ? '' : String(value) }))
                    }
                  />
                </FieldRow>
              </div>
            ) : (
              <>
                <FieldRow label="Regular hours" original={payrollItem.hours_worked}>
                  <NumericInput min={0} inputMode="decimal"
                    value={form.hours_worked === '' ? null : Number(form.hours_worked)}
                    onValueChange={value => setForm(f => ({ ...f, hours_worked: value == null ? '' : String(value) }))} />
                </FieldRow>
                <FieldRow label="Overtime hours" original={payrollItem.overtime_hours}>
                  <NumericInput min={0} inputMode="decimal"
                    value={form.overtime_hours === '' ? null : Number(form.overtime_hours)}
                    onValueChange={value => setForm(f => ({ ...f, overtime_hours: value == null ? '' : String(value) }))} />
                </FieldRow>
                <FieldRow label="Holiday hours" original={payrollItem.holiday_hours}>
                  <NumericInput min={0} inputMode="decimal"
                    value={form.holiday_hours === '' ? null : Number(form.holiday_hours)}
                    onValueChange={value => setForm(f => ({ ...f, holiday_hours: value == null ? '' : String(value) }))} />
                </FieldRow>
                <FieldRow label="PTO hours" original={payrollItem.pto_hours}>
                  <NumericInput min={0} inputMode="decimal"
                    value={form.pto_hours === '' ? null : Number(form.pto_hours)}
                    onValueChange={value => setForm(f => ({ ...f, pto_hours: value == null ? '' : String(value) }))} />
                </FieldRow>
                <FieldRow label="Pay rate" original={payrollItem.pay_rate} prefix="$">
                  <NumericInput min={0} inputMode="decimal"
                    value={form.pay_rate === '' ? null : Number(form.pay_rate)}
                    onValueChange={value => setForm(f => ({ ...f, pay_rate: value == null ? '' : String(value) }))} />
                </FieldRow>
                <FieldRow label="Bonus" original={payrollItem.bonus} prefix="$">
                  <NumericInput min={0} inputMode="decimal"
                    value={form.bonus === '' ? null : Number(form.bonus)}
                    onValueChange={value => setForm(f => ({ ...f, bonus: value == null ? '' : String(value) }))} />
                </FieldRow>
                <FieldRow label="Reported tips" original={payrollItem.reported_tips} prefix="$">
                  <NumericInput min={0} inputMode="decimal"
                    value={form.reported_tips === '' ? null : Number(form.reported_tips)}
                    onValueChange={value => setForm(f => ({ ...f, reported_tips: value == null ? '' : String(value) }))} />
                </FieldRow>
                <FieldRow label="Tips paid out" original={payrollItem.tips_paid_out} prefix="$">
                  <NumericInput min={0} inputMode="decimal"
                    value={form.tips_paid_out === '' ? null : Number(form.tips_paid_out)}
                    onValueChange={value => setForm(f => ({ ...f, tips_paid_out: value == null ? '' : String(value) }))} />
                </FieldRow>
              </>
            )}
          </div>

          {/* Preview */}
          <div className="space-y-3 rounded-lg border bg-gray-50 p-4">
            <div className="flex items-center justify-between">
              <h3 className="text-sm font-semibold text-gray-900">Replacement check preview</h3>
              {previewLoading && <span className="text-xs text-gray-500">Calculating…</span>}
            </div>

            {!inputsChanged && (
              <p className="text-sm italic text-gray-500">
                No changes yet — adjust an input above to see the replacement.
              </p>
            )}

            {previewError && <ActionFeedback retryKey={previewErrorFeedbackAttempt} tone="error" message={previewError} />}

            {preview?.meta.is_zero_change && (
              <p className="text-sm text-gray-600">
                The corrected inputs match the original — nothing to replace.
                If the check is just lost or damaged, use {lostCheckLink}{lostCheckHref ? '' : ' on the pay run\'s Paychecks tab'} instead.
              </p>
            )}

            {preview && !preview.meta.is_zero_change && original && corrected && (
              <div className="space-y-2 text-sm">
                <DeltaLine label="Gross pay" original={original.gross_pay} corrected={corrected.gross_pay} />
                <DeltaLine label="Guam income tax" original={original.withholding_tax} corrected={corrected.withholding_tax} />
                <DeltaLine label="Social Security" original={original.social_security_tax} corrected={corrected.social_security_tax} />
                <DeltaLine label="Medicare" original={original.medicare_tax} corrected={corrected.medicare_tax} />
                <DeltaLine label="Tips paid out" original={original.tips_paid_out} corrected={corrected.tips_paid_out} />
                <hr />
                <DeltaLine label="Net (the new check)" original={original.net_pay} corrected={corrected.net_pay} bold />

                <div className="mt-2 rounded border-l-4 border-amber-400 bg-amber-50 p-3 text-xs text-amber-900">
                  <p className="font-medium">
                    {mode === 'void_and_reissue' ? (
                      <>
                        Old check #{payrollItem.check_number} will be voided in
                        the audit trail; a new check # will be assigned for{' '}
                        {formatCurrency(corrected.net_pay)}.
                      </>
                    ) : (
                      <>
                        Check #{payrollItem.check_number} stays the same — the
                        item is rewritten in place to {formatCurrency(corrected.net_pay)}.
                        Make sure no copy of the old version was distributed.
                      </>
                    )}
                  </p>
                  <p className="mt-1">
                    YTDs, Guam income tax deposit (if enabled), tax sync, and reports
                    update from the new values automatically.
                  </p>
                </div>
              </div>
            )}
          </div>
        </div>

        <div>
          <Label htmlFor="rcm-reason">
            Reason <span className="text-red-500">*</span>
          </Label>
          <Textarea
            id="rcm-reason"
            rows={2}
            value={form.reason}
            onChange={e => setForm(f => ({ ...f, reason: e.target.value }))}
            placeholder="e.g. Original check returned uncashed; correcting hours from 60 to 80"
          />
          <p className="mt-1 text-xs text-gray-500">
            Required ({MIN_REASON_LENGTH}+ characters). Recorded on the
            payroll item's check_events as a permanent audit entry.
          </p>
        </div>

        {submitError && (
          <ActionFeedback retryKey={submitErrorFeedbackAttempt} tone="error" message={submitError} />
        )}

        <DialogFooter>
          <Button variant="outline" onClick={() => onOpenChange(false)} disabled={submitting}>
            Cancel
          </Button>
          <Button onClick={handleSubmit} disabled={!canSubmit}>
            {submitting
              ? 'Replacing…'
              : mode === 'void_and_reissue'
                ? 'Void original & cut replacement'
                : 'Replace check'}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
    {hoursPrompt.dialog}
  </>);
}

// ---------------------------------------------------------------------------
// Helpers / sub-components
// ---------------------------------------------------------------------------

function initialForm(item: PayrollItem): FormState {
  return {
    hours_worked: toStr(item.hours_worked),
    overtime_hours: toStr(item.overtime_hours),
    holiday_hours: toStr(item.holiday_hours),
    pto_hours: toStr(item.pto_hours),
    pay_rate: toStr(item.pay_rate),
    bonus: toStr(item.bonus),
    reported_tips: toStr(item.reported_tips),
    tips_paid_out: toStr(item.tips_paid_out),
    reason: '',
    wage_rate_hours: bucketsToForm(item.wage_rate_hours),
  };
}

interface BucketInputProps {
  label: string;
  value: string;
  onChange: (v: string) => void;
}

function BucketInput({ label, value, onChange }: BucketInputProps) {
  const id = useId();
  return (
    <div className="flex flex-col gap-1">
      <Label htmlFor={id} className="text-xs text-gray-600">{label}</Label>
      <NumericInput
        id={id}
        min={0}
        inputMode="decimal"
        value={value === '' ? null : Number(value)}
        onValueChange={(next) => onChange(next == null ? '' : String(next))}
      />
    </div>
  );
}

interface ModeBannerProps {
  mode: ReplaceCheckPreview['mode'] | undefined;
  originalCheckNumber: string | null | undefined;
  payrollItem: PayrollItem;
}

function ModeBanner({ mode, originalCheckNumber, payrollItem }: ModeBannerProps) {
  // Until preview returns, infer the mode locally from preparation or print status so
  // the operator sees the right context immediately.
  const inferred = mode ?? (payrollItem.check_prepared_at || payrollItem.check_printed_at ? 'void_and_reissue' : 'in_place');
  const isReissue = inferred === 'void_and_reissue';

  return (
    <div
      className={`rounded-md border p-3 text-xs ${isReissue ? 'border-orange-200 bg-orange-50 text-orange-900' : 'border-blue-200 bg-blue-50 text-blue-900'}`}
    >
      <p className="font-semibold">
        {isReissue
          ? `Mode: void & reissue (check #${originalCheckNumber} was ${payrollItem.check_printed_at ? 'already printed' : 'prepared in a saved package'})`
          : `Keeps check #${originalCheckNumber}`}
      </p>
      <p className="mt-1">
        {isReissue
          ? 'The old check number will be invalidated in the audit trail. A new number will be assigned; generate a new package for the corrected check.'
          : 'Use this option if the check was never printed or you still have it. Review the corrected values before saving.'}
      </p>
    </div>
  );
}

interface FieldRowProps {
  label: string;
  original?: number | null;
  prefix?: string;
  children: ReactElement<{ id?: string }>;
}

function FieldRow({ label, original, prefix, children }: FieldRowProps) {
  const id = useId();
  return (
    <div className="grid grid-cols-1 gap-2 rounded-lg border border-neutral-100 p-2 sm:grid-cols-12 sm:items-center sm:border-0 sm:p-0">
      <Label htmlFor={id} className="text-sm sm:col-span-5">{label}</Label>
      <div className="sm:col-span-4">{cloneElement(children, { id })}</div>
      <div className="text-xs text-gray-500 sm:col-span-3 sm:text-right">
        was {prefix === '$' ? formatCurrency(original ?? 0) : (original ?? 0)}
      </div>
    </div>
  );
}

interface DeltaLineProps {
  label: string;
  original: number;
  corrected: number;
  bold?: boolean;
}

function DeltaLine({ label, original, corrected, bold }: DeltaLineProps) {
  const delta = corrected - original;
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
        Δ {positive ? '+' : ''}
        {formatCurrency(delta)}
      </span>
    </div>
  );
}
