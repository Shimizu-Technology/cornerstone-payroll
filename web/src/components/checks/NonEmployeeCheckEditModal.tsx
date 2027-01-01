import { formatCurrency, formatGuamDate } from '@/lib/utils';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useState, useEffect, useMemo, useRef } from 'react';
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Button } from '@/components/ui/button';
import { X } from 'lucide-react';
import { controlClassName } from '@/components/ui/field-styles';
import { Badge } from '@/components/ui/badge';
import { NumericInput } from '@/components/ui/numeric-input';
import { nonEmployeeChecksApi, type PaymentSaveOptions } from '@/services/api';
import { CheckNumberSuggestionField } from './CheckNumberSuggestionField';
import { PaymentSaveQuestionPanel } from './PaymentSaveQuestionPanel';
import { answerOptions, optionsForQuestion, counterChangedFromError, paymentSaveQuestionFromError, suggestionOption, type PaymentSaveQuestion } from './paymentSaveQuestions';
import { PAYMENT_TYPES, paymentTypeName } from './savedPayeeLabels';
import { useCheckNumberSuggestion } from './useCheckNumberSuggestion';
import { changedChecksFromError, checkChangedMessage } from './checkChanged';
import type { NonEmployeeCheck, NonEmployeeCheckType, PaymentPeriodType } from '@/types';
import { VoucherLineItemsEditor } from '@/components/checks/VoucherLineItemsEditor';
import { normalizeVoucherLineItems, type VoucherLineItemForm } from '@/components/checks/voucherLineItems';
import { DRT } from '@/lib/constants';

interface NonEmployeeCheckEditModalProps {
  check: NonEmployeeCheck | null;
  onClose: () => void;
  onSaved: (updated: NonEmployeeCheck) => void;
}

const PERIOD_LABELS: Record<PaymentPeriodType, string> = {
  none: 'No tax period',
  pay_period: 'Pay period',
  month: 'Monthly',
  quarter: 'Quarterly',
  year: 'Annual',
};

const currentYear = new Date().getFullYear();
const currentMonth = new Date().getMonth() + 1;
const currentQuarter = Math.floor(new Date().getMonth() / 3) + 1;

interface FormState {
  payable_to: string;
  amount: string;
  check_type: NonEmployeeCheckType;
  check_number: string;
  payment_period_type: PaymentPeriodType;
  tax_year: string;
  tax_quarter: string;
  tax_month: string;
  due_date: string;
  payment_date: string;
  confirmation_number: string;
  reference_number: string;
  memo: string;
  description: string;
  line_items: VoucherLineItemForm[];
  reason: string;
}

function buildInitialState(check: NonEmployeeCheck): FormState {
  return {
    payable_to: check.payable_to,
    amount: String(check.amount),
    check_type: check.check_type,
    check_number: check.check_number || '',
    payment_period_type: check.payment_period_type,
    tax_year: check.tax_year ? String(check.tax_year) : '',
    tax_quarter: check.tax_quarter ? String(check.tax_quarter) : '',
    tax_month: check.tax_month ? String(check.tax_month) : '',
    due_date: check.due_date || '',
    payment_date: check.payment_date || '',
    confirmation_number: check.confirmation_number || '',
    reference_number: check.reference_number || '',
    memo: check.memo || '',
    description: check.description || '',
    line_items: (check.line_items || []).map(item => ({
      id: item.id,
      description: item.description || '',
      reference_number: item.reference_number || '',
      service_period: item.service_period || '',
      amount: String(item.amount),
    })),
    reason: '',
  };
}

function periodPayload(form: Pick<FormState, 'payment_period_type' | 'tax_year' | 'tax_quarter' | 'tax_month'>) {
  return {
    payment_period_type: form.payment_period_type,
    tax_year: form.payment_period_type === 'none' ? null : form.tax_year ? Number(form.tax_year) : null,
    tax_quarter: form.payment_period_type === 'quarter' && form.tax_quarter
      ? Number(form.tax_quarter)
      : null,
    tax_month: form.payment_period_type === 'month' && form.tax_month
      ? Number(form.tax_month)
      : null,
  };
}

function handlePeriodTypeChange(
  prev: FormState,
  paymentPeriodType: PaymentPeriodType
): FormState {
  const taxYear = prev.tax_year || String(currentYear);

  switch (paymentPeriodType) {
  case 'month':
    return {
      ...prev,
      payment_period_type: paymentPeriodType,
      tax_year: taxYear,
      tax_month: prev.tax_month || String(currentMonth),
      tax_quarter: '',
    };
  case 'quarter':
    return {
      ...prev,
      payment_period_type: paymentPeriodType,
      tax_year: taxYear,
      tax_quarter: prev.tax_quarter || String(currentQuarter),
      tax_month: '',
    };
  case 'year':
    return {
      ...prev,
      payment_period_type: paymentPeriodType,
      tax_year: taxYear,
      tax_month: '',
      tax_quarter: '',
    };
  case 'none':
    return {
      ...prev,
      payment_period_type: paymentPeriodType,
      tax_year: '',
      tax_month: '',
      tax_quarter: '',
    };
  default:
    return { ...prev, payment_period_type: paymentPeriodType };
  }
}

export function NonEmployeeCheckEditModal({ check: openedCheck, onClose, onSaved }: NonEmployeeCheckEditModalProps) {
  // The check the form edits: as it was opened, or as saved when a save was
  // refused because someone changed it first (409 check_changed). Saving
  // sends this check's number and version, so a stale form is refused
  // instead of putting back a number it never showed.
  const [reloaded, setReloaded] = useState<{ opened: NonEmployeeCheck; current: NonEmployeeCheck; message: string } | null>(null);
  const isReloaded = reloaded !== null && reloaded.opened === openedCheck;
  const check = isReloaded ? reloaded.current : openedCheck;
  const reloadedMessage = isReloaded ? reloaded.message : null;
  const [form, setForm] = useState<FormState | null>(null);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [saving, setSaving] = useState(false);
  // Warnings the person must acknowledge in place before saving (an edited
  // FIT deposit amount, an already printed check).
  const [pendingWarnings, setPendingWarnings] = useState<string[] | null>(null);
  // What the server asked instead of saving, and the answers the retry carries.
  const [question, setQuestion] = useState<{ question: PaymentSaveQuestion; options: PaymentSaveOptions } | null>(null);
  const keepQuestionRef = useRef(false);
  // The form as it is now: a save's question or replacement number belongs
  // to the submitted values, and is dropped if the form changed meanwhile.
  const formRef = useRef(form);
  formRef.current = form;
  const { suggested: suggestedNumber, setSuggested: setSuggestedNumber, refresh: refreshSuggestion, reset: resetSuggestion } = useCheckNumberSuggestion();

  // Reset form whenever the modal is opened with a (possibly different) check.
  useEffect(() => {
    resetSuggestion();
    setPendingWarnings(null);
    setQuestion(null);
    if (check) {
      setForm(buildInitialState(check));
      setError(reloadedMessage);
      // A draft with no number is offered the next number (not filled in).
      if (check.payment_method === 'check' && !check.check_number && !check.voided) void refreshSuggestion();
    } else {
      setForm(null);
    }
  }, [check, reloadedMessage, refreshSuggestion, resetSuggestion, setError]);

  // Editing the form drops any pending question; the answers were for other values.
  useEffect(() => {
    if (keepQuestionRef.current) {
      keepQuestionRef.current = false;
      return;
    }
    setPendingWarnings(null);
    setQuestion(null);
  }, [form]);

  // Track which fields have changed so we can show a clear summary of pending
  // edits and warn loudly when the amount is being changed.
  //
  // Amount needs numeric (not string) comparison: the API returns amounts like
  // "125.5" while a user editing the field may save "125.50" — these are the
  // same value and shouldn't register as a change.
  const changedSummary = useMemo(() => {
    if (!check || !form) return { fields: [] as string[], amountChanged: false };
    const before = buildInitialState(check);
    const fields: string[] = [];
    (Object.keys(before) as (keyof FormState)[]).forEach(key => {
      if (key === 'reason') return;
      if (key === 'line_items') {
        if (JSON.stringify(normalizeVoucherLineItems(form.line_items)) !== JSON.stringify(normalizeVoucherLineItems(before.line_items))) {
          fields.push('line_items');
        }
        return;
      }
      if (key === 'amount') {
        const beforeNum = parseFloat(before.amount);
        const afterNum = parseFloat(form.amount);
        const beforeValid = Number.isFinite(beforeNum);
        const afterValid = Number.isFinite(afterNum);
        // Treat unparseable values as a change so we still surface the issue.
        if (!beforeValid || !afterValid) {
          if ((form.amount || '') !== (before.amount || '')) fields.push('amount');
        } else if (Math.abs(beforeNum - afterNum) > 0.005) {
          fields.push('amount');
        }
        return;
      }
      if ((form[key] || '') !== (before[key] || '')) fields.push(key);
    });
    return { fields, amountChanged: fields.includes('amount') };
  }, [check, form]);

  if (!check || !form) return null;

  const isPrinted = !!check.printed_at;
  // The server refuses a change to a paid payment's amount, payee, type,
  // method, period, dates paid or numbers (PAID_LOCKED_FIELDS), so the form
  // offers and sends only the rest.
  const isPaid = !!check.paid_at;
  const isCleared = check.list_status === 'cleared';
  const isFitDeposit = check.auto_generated_type === 'fit_deposit';
  // Only a paper check has a check number; an electronic payment shows none.
  const isPaperCheck = check.payment_method === 'check';
  const dirty = changedSummary.fields.length > 0;
  const numberLockedReason = check.paid_at
    ? 'This payment is paid, so its check number can’t change.'
    : isPrinted
      ? 'This check is printed, so its number can’t change. Void it and create a new check instead.'
      : null;
  const numberHint = !numberLockedReason && check.prepared_at && check.check_number
    ? 'This check is saved for printing. You can change its number to match the check paper, and the old file will be out of date. You must keep a number.'
    : null;

  const handleSave = async (options: PaymentSaveOptions = {}, acknowledged = false) => {
    if (!dirty) {
      onClose();
      return;
    }

    // Asked in place, not with a browser prompt.
    const warnings: string[] = [];
    if (changedSummary.amountChanged && isFitDeposit) {
      warnings.push('You are changing an income tax amount that came from payroll. Payroll will not work it out again after this.');
    }
    if (isPrinted) {
      warnings.push('This check has already been marked printed. Editing it will not reprint or void the physical check. For a new physical check, void this one and create a replacement.');
    }
    if (warnings.length > 0 && !acknowledged) {
      setPendingWarnings(warnings);
      return;
    }
    setPendingWarnings(null);

    setError(null);
    setSaving(true);
    let submitted: FormState | null = null;

    try {
      const amountNum = parseFloat(form.amount);
      if (Number.isNaN(amountNum) || amountNum <= 0) {
        throw new Error('Amount must be a positive number');
      }

      // Coerce blank check_number to null. Postgres treats "" as NOT NULL,
      // so the partial unique index on (company_id, check_number) would
      // fire on the second blank check in the same company saved through
      // this modal. The backend coerces too, but normalising here also
      // keeps audit-log diffs clean ("" → null no-ops, not "no-op edits").
      const checkNumberValue = form.check_number.trim() === '' ? null : form.check_number;

      const notes = {
        due_date: check.pay_period_id ? undefined : form.due_date || null,
        reference_number: form.reference_number,
        memo: form.memo,
        description: form.description,
      };
      const payload: Parameters<typeof nonEmployeeChecksApi.update>[1] = isPaid ? notes : {
        ...notes,
        payable_to: form.payable_to,
        amount: amountNum,
        check_type: form.check_type,
        // Only a paper check has a check number: an electronic payment's
        // edit leaves the number out (the server refuses one).
        ...(isPaperCheck ? { check_number: checkNumberValue } : {}),
        ...(check.pay_period_id ? {} : periodPayload(form)),
        payment_date: check.pay_period_id ? undefined : form.payment_date || null,
        confirmation_number: check.pay_period_id ? undefined : form.confirmation_number.trim() || null,
      };
      const lineItems = normalizeVoucherLineItems(form.line_items);
      if (form.line_items.length > 0 && lineItems.length !== form.line_items.length) {
        throw new Error('Each voucher detail line needs an amount, or remove the incomplete line');
      }
      if (lineItems.length > 0 || (check.line_items || []).length > 0) {
        const lineTotal = lineItems.reduce((sum, item) => sum + Number(item.amount || 0), 0);
        if (lineItems.length > 0 && Math.abs(lineTotal - amountNum) > 0.005) {
          throw new Error('Voucher line items must total the check amount');
        }

        payload.line_items_attributes = [
          ...lineItems.map((item, index) => ({
            id: item.id,
            description: item.description,
            reference_number: item.reference_number || null,
            service_period: item.service_period || null,
            amount: Number(item.amount),
            position: index,
          })),
          ...(check.line_items || [])
            .filter(existing => existing.id && !lineItems.some(item => item.id === existing.id))
            .map(existing => ({ id: existing.id, _destroy: true })),
        ];
      }

      const saveOptions = check.check_number ? options : { ...options, ...suggestionOption(form.check_number, suggestedNumber) };
      submitted = form;
      const res = await nonEmployeeChecksApi.update(check, payload, form.reason || undefined, saveOptions);
      onSaved(res.non_employee_check);
      onClose();
    } catch (err) {
      const changed = changedChecksFromError(err);
      if (changed) {
        // Someone saved this check after the form opened. Nothing was saved:
        // show the check as saved now and say what changed.
        const message = checkChangedMessage(changed, 'saved');
        const current = (err as { data?: { non_employee_check?: NonEmployeeCheck } }).data?.non_employee_check;
        setQuestion(null);
        if (current && openedCheck && current.id === openedCheck.id) {
          onSaved(current);
          setReloaded({ opened: openedCheck, current, message });
        } else {
          setError(message);
        }
        return;
      }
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
        keepQuestionRef.current = true;
        setForm(p => p && { ...p, check_number: asked.suggested });
      }
      if (asked) setQuestion({ question: asked, options: optionsForQuestion(asked, options) });
      else if (counterChanged) {
        setQuestion(null);
        setError(counterChanged);
      } else setError(err instanceof Error ? err.message : 'Failed to save check');
    } finally {
      setSaving(false);
    }
  };

  // The app's shared dialog: Escape and the backdrop close it unless a save is running.
  return (
    <Dialog open onOpenChange={(open) => { if (!open && !saving) onClose(); }} dismissOnEscape={!saving}>
      <DialogContent aria-labelledby="non-employee-check-edit-title" className="dialog-wide mx-auto flex w-full max-w-2xl flex-col overflow-hidden p-0 sm:p-0">
        <DialogHeader className="flex-row items-start justify-between space-y-0 border-b px-4 py-4 text-left sm:px-6">
          <div>
            <DialogTitle id="non-employee-check-edit-title" className="text-lg font-semibold text-neutral-900">Edit payment</DialogTitle>
            <DialogDescription className="mt-1 text-sm text-neutral-600">
              {check.payable_to} · {formatCurrency(Number(check.amount))}
              {check.check_number && ` · #${check.check_number}`}
            </DialogDescription>
            <div className="mt-2 flex flex-wrap items-center gap-2">
              {isFitDeposit && (
                <Badge className="bg-amber-100 text-amber-800">Made from payroll</Badge>
              )}
              {isPrinted && (
                <Badge className="bg-green-100 text-green-800">
                  Printed {formatGuamDate(check.printed_at!)}
                </Badge>
              )}
            </div>
          </div>
          <button
            type="button"
            onClick={onClose}
            disabled={saving}
            className="inline-flex h-11 w-11 shrink-0 items-center justify-center rounded-full text-neutral-500 hover:bg-neutral-100 hover:text-neutral-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
            aria-label="Close"
          >
            <X className="h-5 w-5" aria-hidden="true" />
          </button>
        </DialogHeader>

        <div className="flex-1 space-y-4 overflow-y-auto px-4 py-4 sm:px-6">
          {isPaid && (
            <p className="rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-800">
              {isCleared ? 'Paid, and the bank shows it cleared, so the amount can’t change.' : 'Paid. Void it to change the amount.'} You can still change {check.pay_period_id ? '' : 'the due date, '}the memo, reference, description and detail lines.
            </p>
          )}
          {isPrinted && !isPaid && (
            <div className="rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-800">
              This check has been printed. Edits update the record and downstream reports
              but do <strong>not</strong> affect the physical check that already went out.
              For amount or payee corrections that require a new physical check, void this
              one and create a replacement.
            </div>
          )}

          {error && (
            <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />
          )}

          <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
            {!isPaid && <>
            <Field label="Payable To" required>
              <input
                className={controlClassName()}
                placeholder="e.g., Treasurer of Guam"
                value={form.payable_to}
                onChange={e => setForm(p => p && { ...p, payable_to: e.target.value })}
              />
            </Field>

            <Field label="Amount" required>
              <NumericInput
                min={0.01}
                fixedDecimalsOnBlur={2}
                inputMode="decimal"
                placeholder="e.g., 256.78"
                className="w-full px-3 py-2 text-sm"
                value={form.amount === '' ? null : Number(form.amount)}
                onValueChange={(value) =>
                  setForm(p => (p ? { ...p, amount: value == null ? '' : String(value) } : p))
                }
              />
            </Field>

            <Field label="Check Type">
              <select
                className={controlClassName()}
                value={form.check_type}
                onChange={e => setForm(p => p && { ...p, check_type: e.target.value as NonEmployeeCheckType })}
              >
                {PAYMENT_TYPES.map((type) => (
                  <option key={type} value={type}>{paymentTypeName(type, form.payable_to)}</option>
                ))}
              </select>
            </Field>

            {isPaperCheck && (
              <CheckNumberSuggestionField
                label="Check Number"
                value={form.check_number}
                suggested={check.check_number ? null : suggestedNumber}
                disabled={Boolean(numberLockedReason)}
                lockedReason={numberLockedReason ?? numberHint}
                onChange={value => setForm(p => p && { ...p, check_number: value })}
              />
            )}

            </>}

            {!check.pay_period_id && (
              <>
                {!isPaid && <>
                <Field label="Tax/reporting period">
                  <select
                    className={controlClassName()}
                    value={form.payment_period_type}
                    onChange={e => setForm(p => p && handlePeriodTypeChange(p, e.target.value as PaymentPeriodType))}
                  >
                    {(['none', 'month', 'quarter', 'year'] as PaymentPeriodType[]).map(type => (
                      <option key={type} value={type}>{PERIOD_LABELS[type]}</option>
                    ))}
                  </select>
                </Field>

                {form.payment_period_type !== 'none' && (
                  <Field label="Tax year">
                    <input
                      className={controlClassName()}
                      inputMode="numeric"
                      placeholder="e.g., 2026"
                      value={form.tax_year}
                      onChange={e => setForm(p => p && { ...p, tax_year: e.target.value })}
                    />
                  </Field>
                )}

                {form.payment_period_type === 'quarter' && (
                  <Field label="Tax quarter">
                    <select
                      className={controlClassName()}
                      value={form.tax_quarter}
                      onChange={e => setForm(p => p && { ...p, tax_quarter: e.target.value })}
                    >
                      <option value="" disabled>Select quarter</option>
                      {[1, 2, 3, 4].map(q => <option key={q} value={q}>Q{q}</option>)}
                    </select>
                  </Field>
                )}

                {form.payment_period_type === 'month' && (
                  <Field label="Tax month">
                    <select
                      className={controlClassName()}
                      value={form.tax_month}
                      onChange={e => setForm(p => p && { ...p, tax_month: e.target.value })}
                    >
                      <option value="" disabled>Select month</option>
                      {Array.from({ length: 12 }, (_, i) => i + 1).map(month => (
                        <option key={month} value={month}>
                          {new Date(2026, month - 1, 1).toLocaleString(undefined, { month: 'long' })}
                        </option>
                      ))}
                    </select>
                  </Field>
                )}

                <Field label="Payment date" hint="Date the check/payment is issued.">
                  <input
                    className={controlClassName()}
                    type="date"
                    value={form.payment_date}
                    onChange={e => setForm(p => p && { ...p, payment_date: e.target.value })}
                  />
                </Field>

                </>}

                <Field label="Due date" hint="Deadline for the tax bill or obligation.">
                  <input
                    className={controlClassName()}
                    type="date"
                    value={form.due_date}
                    onChange={e => setForm(p => p && { ...p, due_date: e.target.value })}
                  />
                </Field>

                {!isPaid && <Field label="Confirmation Number">
                  <input
                    className={controlClassName()}
                    placeholder="e.g., GRT-2026-05"
                    value={form.confirmation_number}
                    onChange={e => setForm(p => p && { ...p, confirmation_number: e.target.value })}
                  />
                </Field>}
              </>
            )}

            <Field label="Memo" className="md:col-span-2">
              <input
                className={controlClassName()}
                placeholder="e.g., May GRT payment"
                value={form.memo}
                onChange={e => setForm(p => p && { ...p, memo: e.target.value })}
              />
            </Field>

            <Field label="Reference #" className="md:col-span-2">
              <input
                className={controlClassName()}
                placeholder="e.g., invoice or tax voucher #"
                value={form.reference_number}
                onChange={e => setForm(p => p && { ...p, reference_number: e.target.value })}
              />
            </Field>

            <Field label="Description" className="md:col-span-2">
              <textarea
                rows={2}
                className="w-full rounded-xl border border-neutral-300 px-3.5 py-2.5 text-sm shadow-sm focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200"
                placeholder="e.g., Notes about what this payment covers or how it was calculated"
                value={form.description}
                onChange={e => setForm(p => p && { ...p, description: e.target.value })}
              />
            </Field>

            {form.check_type === 'grt' && !isPaid && (
              <div className="md:col-span-2 rounded-xl border border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-900">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <p className="font-semibold">GRT / Business Privilege Tax workflow</p>
                  <div className="flex flex-wrap gap-2 text-xs font-medium">
                    <a href={DRT.GUAMTAX_HOME} target="_blank" rel="noopener noreferrer" className="text-blue-700 underline underline-offset-2">Open GuamTax</a>
                    <a href={DRT.GUAMTAX_GRT_HELP} target="_blank" rel="noopener noreferrer" className="text-blue-700 underline underline-offset-2">GRT filing help</a>
                    <a href={DRT.BPT_EFILE_GUIDANCE_PDF} target="_blank" rel="noopener noreferrer" className="text-blue-700 underline underline-offset-2">BPT e-file guidance</a>
                  </div>
                </div>
                <ul className="mt-1 list-inside list-disc space-y-1">
                  <li>Total the client’s gross receipts/payments received for the filing month from accounting records.</li>
                  <li>File the monthly return through GuamTax.com; GuamTax calculates the tax due from the entered values.</li>
                  <li>Create this check for the GuamTax balance due, payable to Treasurer of Guam when paying in person.</li>
                  <li>If paying in person, bring two printed copies of the e-filed return: one for DRT/Treasurer and one stamped copy for the firm/client file.</li>
                  <li>Record the GuamTax confirmation number and keep source calculation details in the voucher lines or description.</li>
                </ul>
              </div>
            )}

            <VoucherLineItemsEditor
              items={form.line_items}
              amount={form.amount}
              onChange={line_items => setForm(p => p && { ...p, line_items })}
              className="md:col-span-2"
            />

            <Field
              label="Reason for change (optional)"
              hint="Recorded in the audit history. Leave blank for routine fixes; fill in for anything you want documented."
              className="md:col-span-2"
            >
              <input
                className={controlClassName()}
                placeholder="e.g. Updated check number after re-run"
                value={form.reason}
                onChange={e => setForm(p => p && { ...p, reason: e.target.value })}
              />
            </Field>
          </div>

          {dirty && (
            <div className="rounded-lg border border-blue-200 bg-blue-50 p-3 text-sm">
              <p className="font-medium text-blue-900">
                Pending changes ({changedSummary.fields.length})
              </p>
              <p className="mt-1 text-blue-800">
                {changedSummary.fields.map(f => fieldLabel(f)).join(', ')}
              </p>
              {changedSummary.amountChanged && (
                <p className="mt-2 text-amber-800">
                  ⚠ Amount change will flow into transmittal totals and any other report that
                  pulls from this check.
                </p>
              )}
            </div>
          )}
        </div>

        {(pendingWarnings || question) && (
          <div className="space-y-3 border-t bg-white px-6 py-4">
            {pendingWarnings && (
              <section role="group" aria-label="Confirm before saving" className="rounded-xl border border-amber-400 bg-amber-50 p-4 text-sm leading-6 text-amber-950">
                <p className="font-semibold">Before you save</p>
                <ul className="mt-1 list-disc space-y-1 pl-5">
                  {pendingWarnings.map(warning => <li key={warning}>{warning}</li>)}
                </ul>
                <div className="mt-3 flex flex-col gap-2 sm:flex-row sm:justify-end">
                  <Button variant="outline" size="sm" onClick={() => setPendingWarnings(null)} disabled={saving}>Go back</Button>
                  <Button size="sm" onClick={() => void handleSave({}, true)} disabled={saving}>Save anyway</Button>
                </div>
              </section>
            )}
            {question && (
              <PaymentSaveQuestionPanel
                question={question.question}
                saving={saving}
                onAnswer={(reason) => void handleSave(answerOptions(question.question, question.options, reason), true)}
                onCancel={() => setQuestion(null)}
                onOpenLink={onClose}
                action="edit"
              />
            )}
          </div>
        )}

        <div className="flex flex-col gap-2 border-t bg-neutral-50 px-4 py-3 sm:flex-row sm:items-center sm:justify-between sm:px-6">
          <p className="text-xs text-gray-500">
            All edits are logged with your name and timestamp.
          </p>
          <div className="flex gap-2">
            <Button variant="outline" size="sm" onClick={onClose} disabled={saving}>
              Cancel
            </Button>
            <Button size="sm" onClick={() => void handleSave()} disabled={saving || !dirty || Boolean(pendingWarnings)}>
              {saving ? 'Saving…' : 'Save Changes'}
            </Button>
          </div>
        </div>
      </DialogContent>
    </Dialog>
  );
}

function Field({
  label,
  required,
  hint,
  className,
  children,
}: {
  label: string;
  required?: boolean;
  hint?: string;
  className?: string;
  children: React.ReactNode;
}) {
  return (
    <div className={className}>
      <label className="block text-xs font-medium text-gray-700 mb-1">
        {label}
        {required && <span className="text-red-500 ml-0.5">*</span>}
      </label>
      {children}
      {hint && <p className="mt-1 text-xs text-gray-500">{hint}</p>}
    </div>
  );
}

function fieldLabel(field: string): string {
  const map: Record<string, string> = {
    payable_to: 'Payable To',
    amount: 'Amount',
    check_type: 'Check Type',
    check_number: 'Check Number',
    payment_period_type: 'Tax/reporting Period',
    tax_year: 'Tax Year',
    tax_quarter: 'Tax Quarter',
    tax_month: 'Tax Month',
    due_date: 'Due Date',
    payment_date: 'Payment Date',
    confirmation_number: 'Confirmation Number',
    reference_number: 'Reference #',
    memo: 'Memo',
    description: 'Description',
    line_items: 'Voucher Detail Lines',
  };
  return map[field] || field;
}
