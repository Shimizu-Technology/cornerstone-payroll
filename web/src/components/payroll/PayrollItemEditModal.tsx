import { apiErrorCode } from '@/lib/api-error-code';
import { usePaycheckHoursPrompt } from './usePaycheckHoursPrompt';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { useState, useLayoutEffect, useId } from 'react';
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
  DialogDescription,
  DialogFooter,
} from '@/components/ui/dialog';
import { Button } from '@/components/ui/button';
import { BusyStatus } from '@/components/ui/busy-status';
import { Input } from '@/components/ui/input';
import { NumericInput } from '@/components/ui/numeric-input';
import { Select } from '@/components/ui/select';
import { payrollItemsApi } from '@/services/api';
import { payrollFieldRequestedAmount } from '@/lib/payroll-field-request';
import { hoursAcrossEntries, tooManyHoursMessage } from '@/lib/periodHours';
import { formatCurrency } from '@/lib/utils';
import type { EmployeeWageRate, PayrollItem, PayrollItemWageRateHours, PayrollAdjustmentTreatment, PayrollItemFieldEntry } from '@/types';

interface PayrollAdjustmentField {
  label: string;
  amount: string;
  treatment: PayrollAdjustmentTreatment;
  notes: string;
  active: boolean;
}

interface NormalizedPayrollAdjustment {
  label: string;
  amount: number;
  treatment: PayrollAdjustmentTreatment;
  notes: string;
  active: boolean;
}

function normalizePayrollAdjustments(adjustments: PayrollAdjustmentField[]): NormalizedPayrollAdjustment[] {
  return adjustments
    .filter(adjustment => adjustment.label.trim() && parseFloat(adjustment.amount) > 0)
    .map(adjustment => ({
      label: adjustment.label.trim(),
      amount: parseFloat(adjustment.amount) || 0,
      treatment: adjustment.treatment,
      notes: adjustment.notes.trim(),
      active: adjustment.active !== false,
    }));
}

const adjustmentTreatmentOptions: Array<{ value: PayrollAdjustmentTreatment; label: string; helper: string }> = [
  { value: 'taxable_addition', label: 'Adds taxable pay', helper: 'Increases gross wages and payroll taxes.' },
  { value: 'non_taxable_addition', label: 'Adds non-taxable reimbursement', helper: 'Increases net pay only.' },
  { value: 'post_tax_deduction', label: 'Deducts after taxes', helper: 'Taxes first, then this lowers the check.' },
  { value: 'pre_tax_deduction', label: 'Deducts before taxes', helper: 'Use only for approved pre-tax deductions confirmed by an accountant or payroll administrator.' },
];

export type EditablePaycheck = Omit<PayrollItem, 'id'> & { id?: number };

interface PayrollItemEditModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  payPeriodId: number;
  /** The payroll's pay date (YYYY-MM-DD); check dates must share its tax year. */
  payDate?: string;
  /** The payroll's first and last day, for its hours limit. */
  startDate?: string;
  endDate?: string;
  item: EditablePaycheck | null;
  onSaved: (updated: PayrollItem) => void;
  onRemoved?: (id: number) => void;
  contractorPayType?: 'hourly' | 'flat_fee';
  wageRates?: EmployeeWageRate[];
}

type EditablePayrollItemFieldEntry = PayrollItemFieldEntry & { dirty?: boolean; applied_amount?: number };
const EMPTY_WAGE_RATES: EmployeeWageRate[] = [];

interface SavedDeductionField {
  label: string;
  amount: number | null;
}

interface EditableFields {
  hours_worked: number;
  overtime_hours: number;
  holiday_hours: number;
  pto_hours: number;
  bonus: number;
  reported_tips: number;
  tips_paid_out: number;
  service_charge_wages: number;
  qualified_overtime_compensation: string;
  salary_override: string;
  non_taxable_pay: number;
  additional_withholding_override: string;
  withholding_tax_adjustment: string;
  withholding_tax_override: string;
  wage_rate_hours: PayrollItemWageRateHours[];
  check_date: string;
  check_memo: string;
  custom_deductions: SavedDeductionField[];
  payroll_adjustments: PayrollAdjustmentField[];
  payroll_field_entries: EditablePayrollItemFieldEntry[];
}

export function PayrollItemEditModal({
  open,
  onOpenChange,
  payPeriodId,
  payDate,
  startDate,
  endDate,
  item,
  onSaved,
  onRemoved,
  contractorPayType,
  wageRates = EMPTY_WAGE_RATES,
}: PayrollItemEditModalProps) {
  const inputId = useId();
  const taxYear = payDate?.slice(0, 4);
  const [fields, setFields] = useState<EditableFields>({
    hours_worked: 0,
    overtime_hours: 0,
    holiday_hours: 0,
    pto_hours: 0,
    bonus: 0,
    reported_tips: 0,
    tips_paid_out: 0,
    service_charge_wages: 0,
    qualified_overtime_compensation: '',
    salary_override: '',
    non_taxable_pay: 0,
    additional_withholding_override: '',
    withholding_tax_adjustment: '',
    withholding_tax_override: '',
    wage_rate_hours: [],
    check_date: '',
    check_memo: '',
    custom_deductions: [],
    payroll_adjustments: [],
    payroll_field_entries: [],
  });
  const [initialCustomDeductions, setInitialCustomDeductions] = useState<SavedDeductionField[]>([]);
  const [fitOverrideReason, setFitOverrideReason] = useState('');
  const [saving, setSaving] = useState<'save' | 'calculate' | null>(null);
  const hoursPrompt = usePaycheckHoursPrompt();
  const [initialPayrollAdjustments, setInitialPayrollAdjustments] = useState<NormalizedPayrollAdjustment[]>([]);
  const [payrollFieldEntriesDirty, setPayrollFieldEntriesDirty] = useState(false);
  const [removing, setRemoving] = useState(false);
  const [confirmRemove, setConfirmRemove] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const { notify } = useFeedback();

  useLayoutEffect(() => {
    if (item && open) {
      const initialWageRateHours = item.wage_rate_hours && item.wage_rate_hours.length > 0
        ? item.wage_rate_hours
        : wageRates.map((rate) => ({
            employee_wage_rate_id: rate.id,
            label: rate.label,
            rate: Number(rate.rate) || 0,
            regular_hours: rate.is_primary ? (item.hours_worked || 0) : 0,
            overtime_hours: 0,
            holiday_hours: 0,
            pto_hours: 0,
            is_primary: rate.is_primary,
            active: rate.active,
          }));

      const itemPayrollAdjustments: PayrollAdjustmentField[] = (item.payroll_adjustments && item.payroll_adjustments.length > 0)
        ? item.payroll_adjustments.map(adjustment => ({
            label: adjustment.label,
            amount: String(adjustment.amount),
            treatment: adjustment.treatment,
            notes: adjustment.notes || '',
            active: adjustment.active !== false,
          }))
        : [];

      const savedDeductions = (item.custom_deductions || []).map(deduction => ({
        label: deduction.label,
        amount: Number(deduction.amount),
      }));
      setInitialCustomDeductions(savedDeductions);
      setFitOverrideReason('');
      setFields({
        hours_worked: item.hours_worked || 0,
        overtime_hours: item.overtime_hours || 0,
        holiday_hours: item.holiday_hours || 0,
        pto_hours: item.pto_hours || 0,
        bonus: item.bonus || 0,
        reported_tips: item.reported_tips || 0,
        tips_paid_out: item.tips_paid_out || 0,
        service_charge_wages: item.service_charge_wages || 0,
        qualified_overtime_compensation: item.qualified_overtime_compensation != null ? String(item.qualified_overtime_compensation) : '',
        salary_override: item.salary_override != null ? String(item.salary_override) : '',
        non_taxable_pay: item.non_taxable_pay || 0,
        additional_withholding_override: item.additional_withholding_override != null ? String(item.additional_withholding_override) : '',
        withholding_tax_adjustment: item.withholding_tax_adjustment != null ? String(item.withholding_tax_adjustment) : '',
        withholding_tax_override: item.withholding_tax_override != null ? String(item.withholding_tax_override) : '',
        wage_rate_hours: initialWageRateHours,
        check_date: item.check_date || '',
        check_memo: item.check_memo || '',
        custom_deductions: savedDeductions,
        payroll_adjustments: itemPayrollAdjustments,
        payroll_field_entries: (item.payroll_field_entries || [])
          .filter(entry => entry.active === true)
          .map(entry => ({
            ...entry,
            amount: payrollFieldRequestedAmount(entry),
            applied_amount: Number(entry.amount) || 0,
            active: true,
          })),
      });
      setInitialPayrollAdjustments(normalizePayrollAdjustments(itemPayrollAdjustments));
      setError(null);
      setPayrollFieldEntriesDirty(false);
      setConfirmRemove(false);
    }
  }, [item, wageRates, open, setError]);

  if (!item) return null;

  const isSalary = item.employment_type === 'salary';
  const isContractor = item.employment_type === 'contractor';
  const isContractorHourly = isContractor && contractorPayType === 'hourly';
  const isContractorFlat = isContractor && contractorPayType !== 'hourly';
  // Hours saved under a job are paid from that job's row, so even a single one
  // is edited there: totals typed beside it would be ignored.
  const hasMultiRate = (item.employment_type === 'hourly' || isContractorHourly) && (fields.wage_rate_hours.length > 1 || Boolean(item.wage_rate_hours?.length));
  const hoursError = tooManyHoursMessage(
    hasMultiRate ? hoursAcrossEntries(fields.wage_rate_hours) : fields,
    hasMultiRate && item.wage_rate_hours?.length ? hoursAcrossEntries(item.wage_rate_hours) : item, startDate, endDate,
  );
  const hoursAlert = hoursError && <p role="alert" className="mb-2 text-sm text-red-700">{hoursError}</p>;
  const employeeAdditionalWithholding = Number(item.additional_withholding || 0);
  const employeePaidPayrollFieldEntries = fields.payroll_field_entries.filter(entry => entry.tax_treatment !== 'employer_contribution');
  const employerContributionPayrollFieldEntries = fields.payroll_field_entries.filter(entry => entry.tax_treatment === 'employer_contribution');
  const reportedTipsInput = Number(fields.reported_tips || 0);
  const tipsPaidOutInput = Number(fields.tips_paid_out || 0);
  const effectiveReportedTips = Math.max(reportedTipsInput, tipsPaidOutInput);
  const tipsPaidOutExceedsReportedTips = tipsPaidOutInput > reportedTipsInput;
  const normalizedPayrollAdjustments = normalizePayrollAdjustments(fields.payroll_adjustments);
  const customDeductionsDirty = JSON.stringify(fields.custom_deductions) !== JSON.stringify(initialCustomDeductions);
  const payrollAdjustmentsDirty = JSON.stringify(normalizedPayrollAdjustments) !== JSON.stringify(initialPayrollAdjustments);

  const handleChange = (field: keyof EditableFields, value: string) => {
    setFields((prev) => ({
      ...prev,
      [field]: value,
    }));
  };

  const handleNumberFieldChange = (
    field: 'hours_worked' | 'overtime_hours' | 'holiday_hours' | 'pto_hours' | 'bonus' | 'reported_tips' | 'tips_paid_out' | 'service_charge_wages' | 'non_taxable_pay',
    value: number | null
  ) => {
    setFields((prev) => ({
      ...prev,
      [field]: value ?? 0,
    }));
  };

  const handleWageRateHourChange = (
    index: number,
    field: 'regular_hours' | 'overtime_hours' | 'holiday_hours' | 'pto_hours',
    value: string
  ) => {
    const numericValue = parseFloat(value) || 0;
    setFields((prev) => {
      const wageRateHours = [...prev.wage_rate_hours];
      wageRateHours[index] = {
        ...wageRateHours[index],
        [field]: numericValue,
      };

      return {
        ...prev,
        wage_rate_hours: wageRateHours,
        hours_worked: wageRateHours.reduce((sum, entry) => sum + (Number(entry.regular_hours) || 0), 0),
        overtime_hours: wageRateHours.reduce((sum, entry) => sum + (Number(entry.overtime_hours) || 0), 0),
        holiday_hours: wageRateHours.reduce((sum, entry) => sum + (Number(entry.holiday_hours) || 0), 0),
        pto_hours: wageRateHours.reduce((sum, entry) => sum + (Number(entry.pto_hours) || 0), 0),
      };
    });
  };

  const handlePayrollAdjustmentChange = (index: number, patch: Partial<PayrollAdjustmentField>) => {
    setFields((prev) => {
      const updated = [...prev.payroll_adjustments];
      updated[index] = { ...updated[index], ...patch };
      return { ...prev, payroll_adjustments: updated };
    });
  };

  const addPayrollAdjustment = () => {
    setFields((prev) => ({
      ...prev,
      payroll_adjustments: [...prev.payroll_adjustments, { label: '', amount: '0', treatment: 'post_tax_deduction', notes: '', active: true }],
    }));
  };

  const removePayrollAdjustment = (index: number) => {
    setFields((prev) => ({
      ...prev,
      payroll_adjustments: prev.payroll_adjustments.filter((_, i) => i !== index),
    }));
  };

  const finalFitOverride = fields.withholding_tax_override === '' ? null : Number(fields.withholding_tax_override);
  const fitOverrideChanged = !!item && finalFitOverride !== (item.withholding_tax_override == null ? null : Number(item.withholding_tax_override));

  const handleSavedDeductionAmountChange = (index: number, amount: number | null) => {
    setFields(prev => ({
      ...prev,
      custom_deductions: prev.custom_deductions.map((deduction, i) => i === index ? { ...deduction, amount } : deduction),
    }));
  };

  const removeSavedDeduction = (index: number) => {
    setFields(prev => ({ ...prev, custom_deductions: prev.custom_deductions.filter((_, i) => i !== index) }));
  };

  const handlePayrollFieldEntryAmountChange = (index: number, amount: number | null) => {
    if (Number(fields.payroll_field_entries[index]?.amount) === (amount ?? 0)) return;
    setPayrollFieldEntriesDirty(true);
    setFields((prev) => {
      const updated = [...prev.payroll_field_entries];
      updated[index] = { ...updated[index], amount: amount ?? 0, source: 'manual', dirty: true, replace_request: true };
      return { ...prev, payroll_field_entries: updated };
    });
  };

  const handleSave = async (calculate: boolean) => {
    if (hoursPrompt.inFlight.current || removing) return;
    hoursPrompt.inFlight.current = true;
    setSaving(calculate ? 'calculate' : 'save');
    setError(null);
    try {
      if (hoursError) throw new Error(hoursError);
      if (customDeductionsDirty) {
        const invalid = fields.custom_deductions.find(deduction => deduction.amount == null || !Number.isFinite(deduction.amount) || deduction.amount <= 0);
        if (invalid) throw new Error(`Enter a positive amount for ${invalid.label}, or remove that deduction.`);
      }
      // Mirrors the API rule (PayrollItem.check_date_year_problem): a changed
      // check date must share the pay date's tax year.
      if (taxYear && fields.check_date && fields.check_date !== (item.check_date || '') && fields.check_date.slice(0, 4) !== taxYear) {
        throw new Error(`Check date must be in ${taxYear}, the year of this payroll's pay date. W-2GU and year-to-date totals count this check in that year.`);
      }
      const tipsPaidOut = parseFloat(String(fields.tips_paid_out)) || 0;
      const reportedTips = Math.max(parseFloat(String(fields.reported_tips)) || 0, tipsPaidOut);
      const qualifiedOvertime = Number(fields.qualified_overtime_compensation);
      const payload: Record<string, unknown> = {
        hours_worked: parseFloat(String(fields.hours_worked)) || 0,
        overtime_hours: parseFloat(String(fields.overtime_hours)) || 0,
        holiday_hours: parseFloat(String(fields.holiday_hours)) || 0,
        pto_hours: parseFloat(String(fields.pto_hours)) || 0,
        ...((parseFloat(String(fields.bonus)) || 0) !== (Number(item.bonus) || 0)
          ? { bonus: parseFloat(String(fields.bonus)) || 0 } : {}),
        reported_tips: reportedTips,
        tips_paid_out: tipsPaidOut,
        service_charge_wages: parseFloat(String(fields.service_charge_wages)) || 0,
        qualified_overtime_compensation:
          fields.qualified_overtime_compensation.trim() === '' || !Number.isFinite(qualifiedOvertime)
            ? null
            : qualifiedOvertime,
        non_taxable_pay: parseFloat(String(fields.non_taxable_pay)) || 0,
        additional_withholding_override: fields.additional_withholding_override.trim() === '' ? null : (Number.isFinite(parseFloat(fields.additional_withholding_override)) ? parseFloat(fields.additional_withholding_override) : null),
        withholding_tax_adjustment: fields.withholding_tax_adjustment.trim() === '' ? null : (Number.isFinite(parseFloat(fields.withholding_tax_adjustment)) ? parseFloat(fields.withholding_tax_adjustment) : null),
        withholding_tax_override: fields.withholding_tax_override.trim() === '' ? null : (Number.isFinite(parseFloat(fields.withholding_tax_override)) ? parseFloat(fields.withholding_tax_override) : null),
        check_date: fields.check_date || null,
        check_memo: fields.check_memo || null,
      };

      if (customDeductionsDirty) {
        payload.custom_deductions = fields.custom_deductions.map(deduction => ({ label: deduction.label, amount: deduction.amount }));
      }

      if (payrollAdjustmentsDirty) {
        payload.payroll_adjustments = normalizedPayrollAdjustments;
      }

      if (payrollFieldEntriesDirty) {
        payload.payroll_field_entries = fields.payroll_field_entries
          .filter(entry => entry.dirty && entry.active === true)
          .map(({ dirty: _dirty, applied_amount: _applied, ...entry }) => {
            void _dirty;
            void _applied;
            return {
            ...entry,
            amount: Number(entry.amount) || 0,
            source: 'manual' as const,
            active: entry.active !== false,
          };
          });
      }

      if (hasMultiRate) {
        payload.wage_rate_hours = fields.wage_rate_hours;
      }

      if (fields.salary_override !== '') {
        payload.salary_override = parseFloat(fields.salary_override) || 0;
      } else {
        payload.salary_override = null;
      }

      if (fitOverrideChanged && fitOverrideReason.trim().length < 10) {
        throw new Error('Enter at least 10 characters explaining the Guam income tax override change.');
      }
      const data = { ...payload, ...(calculate ? { auto_calculate: true } : {}) } as Partial<PayrollItem> & { auto_calculate?: boolean };
      const options = {
        ...(fitOverrideChanged ? { fitOverrideReason: fitOverrideReason.trim() } : {}),
        confirmHighHours: hoursPrompt.confirmHighHours,
      };
      const result = item.id === undefined
        ? await payrollItemsApi.create(payPeriodId, { ...data, employee_id: item.employee_id }, options)
        : await payrollItemsApi.update(payPeriodId, item.id, data, options);
      onSaved(result.payroll_item);
      notify({ tone: 'success', message: `Paycheck for ${item.employee_name || 'this employee'} ${calculate ? 'saved and recalculated' : 'saved'}.` });
      onOpenChange(false);
    } catch (err) {
      if (apiErrorCode(err) !== 'high_hours_canceled') setError(err instanceof Error ? err.message : 'Failed to save');
    } finally {
      hoursPrompt.inFlight.current = false;
      setSaving(null);
    }
  };

  const handleRemoveFromPayroll = async () => {
    if (hoursPrompt.inFlight.current || removing || item.id === undefined) return;
    if (!confirmRemove) {
      setConfirmRemove(true);
      return;
    }
    setRemoving(true);
    setError(null);
    try {
      await payrollItemsApi.delete(payPeriodId, item.id);
      onRemoved?.(item.id);
      notify({ tone: 'success', message: `${item.employee_name || 'Employee'} removed from this payroll.` });
      onOpenChange(false);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to remove');
    } finally {
      setRemoving(false);
      setConfirmRemove(false);
    }
  };

  const handleDialogOpenChange = (nextOpen: boolean): void => {
    if (!nextOpen && (saving || removing)) return;
    onOpenChange(nextOpen);
  };

  return (<>
    <Dialog open={open} onOpenChange={handleDialogOpenChange} dismissOnEscape={!saving && !removing}>
      <DialogContent className="dialog-wide w-full max-w-5xl max-h-[90dvh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>{item.id === undefined ? 'Add paycheck' : 'Edit Payroll Item'}</DialogTitle>
          <DialogDescription>
            {item.employee_name} ({isContractor ? '1099 contractor' : item.employment_type}) — {hasMultiRate ? `${fields.wage_rate_hours.length} earning entries` : `Rate: ${formatCurrency(Number(item.pay_rate))}`}
          </DialogDescription>
        </DialogHeader>

        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />
        )}

        <div className="space-y-4 mt-4">
          {/* Current calculated values (read-only) */}
          <div className={`p-3 ${isContractor ? 'bg-emerald-50' : 'bg-gray-50'} rounded-lg text-sm grid grid-cols-1 gap-2 sm:grid-cols-3`}>
            <div>
              <span className="text-gray-500">Gross:</span>{' '}
              <span className="font-medium">{formatCurrency(item.gross_pay || 0)}</span>
            </div>
            <div>
              <span className="text-gray-500">{isContractor ? 'Tax:' : 'Guam income tax:'}</span>{' '}
              <span className="font-medium">{isContractor ? '$0.00' : formatCurrency(item.withholding_tax || 0)}</span>
            </div>
            <div>
              <span className="text-gray-500">Net:</span>{' '}
              <span className="font-medium text-green-600">{formatCurrency(item.net_pay || 0)}</span>
            </div>
          </div>

          {/* Flat-fee contractor payment override */}
          {isContractorFlat && (
            <div>
              <h4 className="text-sm font-medium text-gray-700 mb-2">Contract Payment</h4>
              <div className="grid grid-cols-1 gap-3">
                <div>
                  <label htmlFor={`${inputId}-salary_override`} className="block text-xs text-gray-500 mb-1">
                    Payment Amount Override
                  </label>
                  <NumericInput
                    id={`${inputId}-salary_override`}
                    emptyValue={null}
                    placeholder={`Default: ${formatCurrency(Number(item.pay_rate))}/period`}
                    value={fields.salary_override === '' ? null : Number(fields.salary_override)}
                    onValueChange={(value) => handleChange('salary_override', value == null ? '' : String(value))}
                    min={0}
                    fixedDecimalsOnBlur={2}
                  />
                  <p className="text-xs text-gray-400 mt-1">Leave blank to use default rate. Set to 0 to skip payment this period.</p>
                </div>
              </div>
              <p className="text-xs text-amber-600 mt-2">
                No payroll taxes withheld — year-end 1099 eligibility uses the configured payment-year threshold
              </p>
            </div>
          )}

          {/* Hours (for hourly employees AND hourly contractors) */}
          {!isSalary && !isContractorFlat && (
            <div>
              <h4 className="text-sm font-medium text-gray-700 mb-2">Hours</h4>
              {hoursAlert}
              {item.wage_rate_hours?.some(entry => entry.source_bucket_key) && <p className="mb-3 text-xs text-neutral-600">Imported hours and earning rates are retained. Use source review and the correction workflow to change work.</p>}
              {hasMultiRate ? (
                <div className="space-y-3">
                  {fields.wage_rate_hours.map((rateEntry, index) => (
                    <div key={`${rateEntry.label}-${index}`} className="rounded-lg border border-gray-200 p-3">
                      <div className="mb-2 flex items-center justify-between">
                        <div id={`${inputId}-rate-${index}-name`} className="text-sm font-medium text-gray-900">{rateEntry.label}</div>
                        <div className="text-xs text-gray-500">{formatCurrency(Number(rateEntry.rate))}/hr</div>
                      </div>
                      <div className="grid grid-cols-1 sm:grid-cols-2 md:grid-cols-4 gap-3">
                        <div>
                          <label htmlFor={`${inputId}-rate-${index}-regular_hours`} id={`${inputId}-rate-${index}-regular_hours-label`} className="block text-xs text-gray-500 mb-1">Regular</label>
                          <NumericInput
                            id={`${inputId}-rate-${index}-regular_hours`}
                            aria-labelledby={`${inputId}-rate-${index}-name ${inputId}-rate-${index}-regular_hours-label`}
                            disabled={Boolean(item.wage_rate_hours?.some(entry => entry.source_bucket_key))} value={rateEntry.regular_hours}
                            onValueChange={(value) => handleWageRateHourChange(index, 'regular_hours', String(value ?? 0))}
                            min={0}
                          />
                        </div>
                        <div>
                          <label htmlFor={`${inputId}-rate-${index}-overtime_hours`} id={`${inputId}-rate-${index}-overtime_hours-label`} className="block text-xs text-gray-500 mb-1">Overtime</label>
                          <NumericInput
                            id={`${inputId}-rate-${index}-overtime_hours`}
                            aria-labelledby={`${inputId}-rate-${index}-name ${inputId}-rate-${index}-overtime_hours-label`}
                            disabled={Boolean(item.wage_rate_hours?.some(entry => entry.source_bucket_key))} value={rateEntry.overtime_hours}
                            onValueChange={(value) => handleWageRateHourChange(index, 'overtime_hours', String(value ?? 0))}
                            min={0}
                          />
                        </div>
                        <div>
                          <label htmlFor={`${inputId}-rate-${index}-holiday_hours`} id={`${inputId}-rate-${index}-holiday_hours-label`} className="block text-xs text-gray-500 mb-1">Holiday</label>
                          <NumericInput
                            id={`${inputId}-rate-${index}-holiday_hours`}
                            aria-labelledby={`${inputId}-rate-${index}-name ${inputId}-rate-${index}-holiday_hours-label`}
                            value={rateEntry.holiday_hours}
                            onValueChange={(value) => handleWageRateHourChange(index, 'holiday_hours', String(value ?? 0))}
                            min={0}
                          />
                        </div>
                        <div>
                          <label htmlFor={`${inputId}-rate-${index}-pto_hours`} id={`${inputId}-rate-${index}-pto_hours-label`} className="block text-xs text-gray-500 mb-1">PTO</label>
                          <NumericInput
                            id={`${inputId}-rate-${index}-pto_hours`}
                            aria-labelledby={`${inputId}-rate-${index}-name ${inputId}-rate-${index}-pto_hours-label`}
                            value={rateEntry.pto_hours}
                            onValueChange={(value) => handleWageRateHourChange(index, 'pto_hours', String(value ?? 0))}
                            min={0}
                          />
                        </div>
                      </div>
                    </div>
                  ))}
                </div>
              ) : (
                <div className="grid grid-cols-1 sm:grid-cols-2 md:grid-cols-4 gap-3">
                  <div>
                    <label htmlFor={`${inputId}-hours_worked`} className="block text-xs text-gray-500 mb-1">Regular</label>
                    <NumericInput
                      id={`${inputId}-hours_worked`}
                      disabled={Boolean(item.wage_rate_hours?.some(entry => entry.source_bucket_key))} value={fields.hours_worked}
                      onValueChange={(value) => handleNumberFieldChange('hours_worked', value)}
                      min={0}
                    />
                  </div>
                  <div>
                    <label htmlFor={`${inputId}-overtime_hours`} className="block text-xs text-gray-500 mb-1">Overtime</label>
                    <NumericInput
                      id={`${inputId}-overtime_hours`}
                      disabled={Boolean(item.wage_rate_hours?.some(entry => entry.source_bucket_key))} value={fields.overtime_hours}
                      onValueChange={(value) => handleNumberFieldChange('overtime_hours', value)}
                      min={0}
                    />
                  </div>
                  <div>
                    <label htmlFor={`${inputId}-holiday_hours`} className="block text-xs text-gray-500 mb-1">Holiday</label>
                    <NumericInput
                      id={`${inputId}-holiday_hours`}
                      value={fields.holiday_hours}
                      onValueChange={(value) => handleNumberFieldChange('holiday_hours', value)}
                      min={0}
                    />
                  </div>
                  <div>
                    <label htmlFor={`${inputId}-pto_hours`} className="block text-xs text-gray-500 mb-1">PTO</label>
                    <NumericInput
                      id={`${inputId}-pto_hours`}
                      value={fields.pto_hours}
                      onValueChange={(value) => handleNumberFieldChange('pto_hours', value)}
                      min={0}
                    />
                  </div>
                </div>
              )}
            </div>
          )}

          {/* Salary Override (for salary employees) */}
          {isSalary && (
            <div>
              <h4 className="text-sm font-medium text-gray-700 mb-2">Salary</h4>
              {hoursAlert}
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                <div>
                  <label htmlFor={`${inputId}-salary_override`} className="block text-xs text-gray-500 mb-1">
                    Salary Override (per period)
                  </label>
                  <NumericInput
                    id={`${inputId}-salary_override`}
                    emptyValue={null}
                    placeholder="Leave blank for default"
                    value={fields.salary_override === '' ? null : Number(fields.salary_override)}
                    onValueChange={(value) => handleChange('salary_override', value == null ? '' : String(value))}
                    min={0}
                    fixedDecimalsOnBlur={2}
                  />
                  <p className="text-xs text-gray-400 mt-0.5">
                    Override the per-period salary amount for this pay period only
                  </p>
                </div>
                <div>
                  <label htmlFor={`${inputId}-pto_hours`} className="block text-xs text-gray-500 mb-1">PTO Hours</label>
                  <NumericInput
                    id={`${inputId}-pto_hours`}
                    value={fields.pto_hours}
                    onValueChange={(value) => handleNumberFieldChange('pto_hours', value)}
                    min={0}
                  />
                </div>
              </div>
            </div>
          )}

          {/* Additional Earnings */}
          <div>
            <h4 className="text-sm font-medium text-gray-700 mb-2">Additional Earnings</h4>
            <div className="grid grid-cols-1 sm:grid-cols-2 md:grid-cols-3 gap-3">
              <div>
                <label htmlFor={`${inputId}-bonus`} className="block text-xs text-gray-500 mb-1">One-Time Bonus</label>
                <NumericInput
                  id={`${inputId}-bonus`}
                  value={fields.bonus}
                  onValueChange={(value) => handleNumberFieldChange('bonus', value)}
                  min={0}
                  fixedDecimalsOnBlur={2}
                />
                <p className="mt-0.5 text-xs text-gray-400">
                  Applies only to this payroll. Use the employee profile for a recurring bonus.
                </p>
              </div>
              <div>
                <label htmlFor={`${inputId}-reported_tips`} className="block text-xs text-gray-500 mb-1">Reported Tips</label>
                <NumericInput
                  id={`${inputId}-reported_tips`}
                  value={fields.reported_tips}
                  onValueChange={(value) => handleNumberFieldChange('reported_tips', value)}
                  min={0}
                  fixedDecimalsOnBlur={2}
                />
                {tipsPaidOutExceedsReportedTips ? (
                  <p className="text-xs text-amber-600 mt-0.5">
                    Will save as {formatCurrency(effectiveReportedTips)} so paid-out tips stay included in taxable reported tips.
                  </p>
                ) : null}
              </div>
              <div>
                <label htmlFor={`${inputId}-non_taxable_pay`} className="block text-xs text-gray-500 mb-1">Non-Taxable Pay</label>
                <NumericInput
                  id={`${inputId}-non_taxable_pay`}
                  value={fields.non_taxable_pay}
                  onValueChange={(value) => handleNumberFieldChange('non_taxable_pay', value)}
                  min={0}
                  fixedDecimalsOnBlur={2}
                />
                <p className="text-xs text-gray-400 mt-0.5">
                  Reimbursements, allotments (not taxed)
                </p>
              </div>
              <div>
                <label htmlFor={`${inputId}-service_charge_wages`} className="block text-xs text-gray-500 mb-1">Mandatory Service Charges</label>
                <NumericInput
                  id={`${inputId}-service_charge_wages`}
                  value={fields.service_charge_wages}
                  onValueChange={(value) => handleNumberFieldChange('service_charge_wages', value)}
                  min={0}
                  fixedDecimalsOnBlur={2}
                />
                <p className="text-xs text-gray-400 mt-0.5">
                  Taxable wages distributed from mandatory charges; do not include these in reported tips.
                </p>
              </div>
              <div>
                <label htmlFor={`${inputId}-qualified_overtime_compensation`} className="block text-xs text-gray-500 mb-1">Qualified Overtime Premium</label>
                <Input
                  id={`${inputId}-qualified_overtime_compensation`}
                  type="number"
                  min="0"
                  step="0.01"
                  value={fields.qualified_overtime_compensation}
                  onChange={(event) => handleChange('qualified_overtime_compensation', event.target.value)}
                  placeholder="Requires review"
                />
                <p className="text-xs text-gray-400 mt-0.5">
                  Enter only the overtime premium required under FLSA section 7. Leave blank until eligibility is confirmed.
                </p>
              </div>
              <div>
                <label htmlFor={`${inputId}-tips_paid_out`} className="block text-xs text-gray-500 mb-1">Tips Paid Out</label>
                <NumericInput
                  id={`${inputId}-tips_paid_out`}
                  value={fields.tips_paid_out}
                  onValueChange={(value) => handleNumberFieldChange('tips_paid_out', value)}
                  min={0}
                  fixedDecimalsOnBlur={2}
                />
                <p className="text-xs text-gray-400 mt-0.5">
                  Already paid to the employee; included in reported tips/taxable gross, then offset from this check.
                </p>
              </div>
            </div>
          </div>

          {/* Company Payroll Fields */}
          {fields.payroll_field_entries.length > 0 && (
            <div className="rounded-lg border border-blue-200 bg-blue-50 p-3">
              <div className="mb-2">
                <h4 className="text-sm font-medium text-gray-700">Company Payroll Fields</h4>
                <p className="mt-0.5 text-xs text-gray-500">
                  Client-wide fields assigned to this employee. Amounts can be overridden for this check without changing employee defaults.
                </p>
                <p className="mt-2 text-xs leading-5 text-gray-600">Inputs show requested amounts. Limits may reduce the applied amount. Enter zero to intentionally clear a request, including an amount previously capped to zero.</p>
              </div>
              <div className="space-y-4">
                {employeePaidPayrollFieldEntries.length > 0 && (
                  <div className="space-y-2">
                    <p className="text-xs font-semibold uppercase tracking-wide text-blue-700">Employee additions and deductions</p>
                    {employeePaidPayrollFieldEntries.map((entry) => {
                      const idx = fields.payroll_field_entries.indexOf(entry);
                      return (
                        <div key={`${entry.payroll_field_definition_id || entry.label}-${idx}`} className="grid grid-cols-1 gap-2 rounded-lg border border-blue-100 bg-white p-3 md:grid-cols-[minmax(0,1fr)_9rem] md:items-center">
                          <div>
                            <p className="text-sm font-medium text-gray-900">{entry.label}</p>
                            <p className="text-xs capitalize text-gray-500">{entry.kind.replace(/_/g, ' ')} · {entry.tax_treatment.replace(/_/g, ' ')} · {entry.category.replace(/_/g, ' ')}{entry.reporting_group ? ` · ${entry.reporting_group.replace(/_/g, ' ')}` : ''}</p>
                            {entry.applied_amount != null && entry.applied_amount !== Number(entry.amount) && <p className="mt-1 text-xs text-amber-800">Previously applied {formatCurrency(entry.applied_amount)} after limits; requested {formatCurrency(Number(entry.amount))}.</p>}
                          </div>
                          <NumericInput
                            value={Number(entry.amount) || 0}
                            aria-label={`${entry.label} requested amount`}
                            onValueChange={(value) => handlePayrollFieldEntryAmountChange(idx, value)}
                            min={0}
                            fixedDecimalsOnBlur={2}
                          />
                        </div>
                      );
                    })}
                  </div>
                )}
                {employerContributionPayrollFieldEntries.length > 0 && (
                  <div className="space-y-2 rounded-lg border border-violet-200 bg-violet-50 p-3">
                    <p className="text-xs font-semibold uppercase tracking-wide text-violet-700">Employer contributions — do not reduce employee net pay</p>
                    {employerContributionPayrollFieldEntries.map((entry) => {
                      const idx = fields.payroll_field_entries.indexOf(entry);
                      return (
                        <div key={`${entry.payroll_field_definition_id || entry.label}-${idx}`} className="grid grid-cols-1 gap-2 rounded-lg border border-violet-100 bg-white p-3 md:grid-cols-[minmax(0,1fr)_9rem] md:items-center">
                          <div>
                            <p className="text-sm font-medium text-gray-900">{entry.label}</p>
                            <p className="text-xs capitalize text-gray-500">Employer-paid · {entry.category.replace(/_/g, ' ')}{entry.reporting_group ? ` · ${entry.reporting_group.replace(/_/g, ' ')}` : ''}</p>
                          </div>
                          <NumericInput
                            value={Number(entry.amount) || 0}
                            aria-label={`${entry.label} requested amount`}
                            onValueChange={(value) => handlePayrollFieldEntryAmountChange(idx, value)}
                            min={0}
                            fixedDecimalsOnBlur={2}
                          />
                        </div>
                      );
                    })}
                  </div>
                )}
              </div>
            </div>
          )}

          {/* Retained one-time deductions are separate from recurring setup. */}
          {initialCustomDeductions.length > 0 && (
            <div className="rounded-lg border border-slate-200 bg-slate-50 p-3">
              <h4 className="text-sm font-medium text-gray-700">Saved one-time deductions</h4>
              <p className="mt-1 text-xs text-gray-500">After-tax amounts saved on this payroll. Edit an amount or remove a mistaken deduction; employee defaults and linked loans stay separate.</p>
              <div className="mt-3 space-y-3">
                {fields.custom_deductions.map((deduction, index) => (
                  <div key={`${deduction.label}-${index}`} className="grid grid-cols-1 gap-2 rounded-lg border border-slate-200 bg-white p-3 sm:grid-cols-[minmax(0,1fr)_8rem_auto] sm:items-center">
                    <p className="break-words text-sm font-medium text-gray-900">{deduction.label}</p>
                    <NumericInput
                      aria-label={`${deduction.label} amount`}
                      className="min-h-11"
                      value={deduction.amount}
                      onValueChange={amount => handleSavedDeductionAmountChange(index, amount)}
                      emptyValue={null}
                      notifyEmptyOnChange
                      min={0}
                      fixedDecimalsOnBlur={2}
                      disabled={Boolean(saving) || removing}
                    />
                    <Button
                      type="button"
                      variant="outline"
                      className="min-h-11"
                      aria-label={`Remove ${deduction.label}`}
                      disabled={Boolean(saving) || removing}
                      onClick={() => removeSavedDeduction(index)}
                    >Remove</Button>
                  </div>
                ))}
                {fields.custom_deductions.length === 0 && <p className="text-sm text-gray-600">All saved one-time deductions removed. Save and recalculate to apply this change.</p>}
              </div>
            </div>
          )}

          {/* Payroll Adjustments */}
          <div className="rounded-lg border border-slate-200 bg-slate-50 p-3">
            <div className="mb-2 flex items-center justify-between gap-3">
              <div>
                <h4 className="text-sm font-medium text-gray-700">This Payroll's Adjustments</h4>
                <p className="mt-0.5 text-xs text-gray-500">
                  Employee defaults refresh here when payroll is rerun. Changing this list creates a manual override for this check.
                </p>
              </div>
              <button
                type="button"
                onClick={addPayrollAdjustment}
                className="shrink-0 text-xs font-medium text-blue-600 hover:text-blue-800"
              >
                + Add Adjustment
              </button>
            </div>
            {fields.payroll_adjustments.length === 0 && (
              <p className="text-xs italic text-gray-400">No payroll adjustments added.</p>
            )}
            <div className="space-y-3">
              {fields.payroll_adjustments.map((adjustment, idx) => {
                const selected = adjustmentTreatmentOptions.find((option) => option.value === adjustment.treatment) || adjustmentTreatmentOptions[0];
                return (
                  <div key={idx} className="rounded-lg border border-slate-200 bg-white p-3">
                    <div className="grid grid-cols-1 gap-2 md:grid-cols-[minmax(0,1fr)_8rem_13rem_auto] md:items-end">
                      <Input
                        placeholder="Label (e.g. Uniform repayment)"
                        value={adjustment.label}
                        onChange={(e) => handlePayrollAdjustmentChange(idx, { label: e.target.value })}
                      />
                      <label htmlFor={`${inputId}-adjustment-${idx}-amount`} className="sr-only">Payroll adjustment {idx + 1} amount</label>
                      <NumericInput
                        id={`${inputId}-adjustment-${idx}-amount`}
                        placeholder="Amount"
                        value={adjustment.amount === '' ? null : Number(adjustment.amount)}
                        onValueChange={(value) => handlePayrollAdjustmentChange(idx, { amount: value == null ? '' : String(value) })}
                        min={0}
                        fixedDecimalsOnBlur={2}
                      />
                      <Select
                        value={adjustment.treatment}
                        onChange={(e) => handlePayrollAdjustmentChange(idx, { treatment: e.target.value as PayrollAdjustmentTreatment })}
                      >
                        {adjustmentTreatmentOptions.map((option) => (
                          <option key={option.value} value={option.value}>{option.label}</option>
                        ))}
                      </Select>
                      <button
                        type="button"
                        onClick={() => removePayrollAdjustment(idx)}
                        className="text-sm font-medium text-red-500 hover:text-red-700 md:px-2"
                        title="Remove"
                      >
                        ×
                      </button>
                    </div>
                    {adjustment.treatment === 'pre_tax_deduction' && adjustment.active
                      && (!/\b(?:retirement|401[\s(-]*k\)?|403[\s(-]*b\)?|457[\s(-]*b\)?|simple[\s_-]+ira)\b/i.test(adjustment.label)
                        || /(?:^|[^a-z0-9])(?:(?:section[\s_-]*|sec\.?[\s_-]*)?125|cafeteria|health|healthcare|insurance|life|cancer|aflac|premium[\s_-]+only|medical|dental|vision|fsa|hsa|flexible[\s_-]+spending)(?:$|[^a-z0-9])/i.test(adjustment.label))
                      ? <p className="mt-1 text-xs text-warning-900">Confirm this deduction’s tax treatment with Cornerstone. Pre-tax health and other Section 125 benefits need different Social Security and Medicare treatment.</p>
                      : <p className="mt-1 text-xs text-slate-500">{selected.helper}</p>}
                    <Input
                      className="mt-2"
                      placeholder="Source / notes"
                      value={adjustment.notes}
                      onChange={(e) => handlePayrollAdjustmentChange(idx, { notes: e.target.value })}
                    />
                  </div>
                );
              })}
            </div>
          </div>

          {/* Tax Adjustments — not applicable to contractors */}
          {!isContractor && (
            <div>
              <h4 className="text-sm font-medium text-gray-700 mb-2">Tax Adjustments</h4>
              <div className="grid grid-cols-1 gap-4 md:grid-cols-3">
                <div>
                  <label htmlFor={`${inputId}-additional_withholding_override`} className="block text-xs text-gray-500 mb-1 min-h-4">
                    Additional Guam income tax (W-4 4c)
                  </label>
                  <NumericInput
                    id={`${inputId}-additional_withholding_override`}
                    emptyValue={null}
                    placeholder={employeeAdditionalWithholding > 0 ? employeeAdditionalWithholding.toFixed(2) : 'Use employee default'}
                    value={fields.additional_withholding_override === '' ? null : Number(fields.additional_withholding_override)}
                    onValueChange={(value) => handleChange('additional_withholding_override', value == null ? '' : String(value))}
                    min={0}
                    fixedDecimalsOnBlur={2}
                  />
                  <p className="text-xs text-gray-400 mt-0.5">
                    Blank uses the employee default of {formatCurrency(employeeAdditionalWithholding)}. Set 0.00 to skip it for this pay period.
                  </p>
                </div>
                <div>
                  <label htmlFor={`${inputId}-withholding_tax_adjustment`} className="block text-xs text-gray-500 mb-1 min-h-4">
                    Guam income tax adjustment
                  </label>
                  <NumericInput
                    id={`${inputId}-withholding_tax_adjustment`}
                    emptyValue={null}
                    placeholder="0.00"
                    value={fields.withholding_tax_adjustment === '' ? null : Number(fields.withholding_tax_adjustment)}
                    onValueChange={(value) => handleChange('withholding_tax_adjustment', value == null ? '' : String(value))}
                    fixedDecimalsOnBlur={2}
                  />
                  <p className="text-xs text-gray-400 mt-0.5">
                    One-time adjustment to the calculated Guam income tax only. This does not change the W-4 4(c) amount shown to the left.
                  </p>
                </div>
                <div>
                  <label htmlFor={`${inputId}-withholding_tax_override`} className="block text-xs text-gray-500 mb-1 min-h-4">
                    Final Guam income tax override
                  </label>
                  <NumericInput
                    id={`${inputId}-withholding_tax_override`}
                    emptyValue={null}
                    placeholder="Auto-calculated"
                    value={fields.withholding_tax_override === '' ? null : Number(fields.withholding_tax_override)}
                    onValueChange={(value) => handleChange('withholding_tax_override', value == null ? '' : String(value))}
                    min={0}
                    fixedDecimalsOnBlur={2}
                  />
                  <p className="text-xs text-gray-400 mt-0.5">
                    Advanced: leave blank for normal calculation; set to force the final Guam income tax amount for this pay period.
                  </p>
                  {fitOverrideChanged && <div className="mt-2">
                    <label htmlFor={`${inputId}-fit-reason`} className="block text-xs font-medium">Reason for changing Guam income tax override</label>
                    <textarea id={`${inputId}-fit-reason`} className="w-full rounded border p-2 text-sm" value={fitOverrideReason}
                      onChange={event => setFitOverrideReason(event.target.value)} maxLength={1000} required />
                  </div>}
                </div>
              </div>
            </div>
          )}

          {/* Check Overrides */}
          <div>
            <h4 className="text-sm font-medium text-gray-700 mb-2">Check Overrides</h4>
            <p className="text-xs text-gray-400 mb-2">
              Override the date or memo printed on this person's check. Leave blank to use defaults.
            </p>
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <div>
                <label htmlFor={`${inputId}-check_date`} className="block text-xs text-gray-500 mb-1">Check Date</label>
                <Input
                  id={`${inputId}-check_date`}
                  type="date"
                  value={fields.check_date}
                  min={taxYear ? `${taxYear}-01-01` : undefined}
                  max={taxYear ? `${taxYear}-12-31` : undefined}
                  onChange={(e) => handleChange('check_date', e.target.value)}
                />
                <p className="text-xs text-gray-400 mt-0.5">
                  Overrides the pay date shown on this check
                </p>
                {taxYear && (
                  <p className="text-xs text-gray-400">Must be in {taxYear}, the pay date&apos;s tax year</p>
                )}
              </div>
              <div>
                <label htmlFor={`${inputId}-check_memo`} className="block text-xs text-gray-500 mb-1">Check Memo</label>
                <Input
                  id={`${inputId}-check_memo`}
                  type="text"
                  placeholder="Default memo"
                  value={fields.check_memo}
                  onChange={(e) => handleChange('check_memo', e.target.value)}
                />
                <p className="text-xs text-gray-400 mt-0.5">
                  Overrides the memo line on this check
                </p>
              </div>
            </div>
          </div>
        </div>

        <BusyStatus className="mt-4" busy={Boolean(saving) || removing}>{removing ? 'Removing employee from payroll…' : saving === 'calculate' ? 'Saving and recalculating payroll…' : 'Saving paycheck…'}</BusyStatus>
        <DialogFooter className="!flex-row flex-wrap !items-center gap-3 !justify-between sm:!space-x-0">
          <div>
            {item.id !== undefined && (confirmRemove ? (
              <div className="flex flex-wrap items-center gap-2">
                <span className="text-sm text-red-600">Remove this employee from payroll?</span>
                <Button className="h-11" variant="destructive" loading={removing} loadingLabel="Removing…" onClick={handleRemoveFromPayroll} disabled={Boolean(saving) || removing}>
                  Yes, Remove
                </Button>
                <Button className="h-11" variant="outline" onClick={() => setConfirmRemove(false)} disabled={removing}>
                  No
                </Button>
              </div>
            ) : (
              <Button
                variant="ghost"
                size="sm"
                className="text-red-600 hover:text-red-700 hover:bg-red-50"
                onClick={handleRemoveFromPayroll}
                disabled={Boolean(saving) || removing}
              >
                Remove from Payroll
              </Button>
            ))}
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <Button className="h-11" variant="outline" onClick={() => onOpenChange(false)} disabled={Boolean(saving) || removing}>
              Cancel
            </Button>
            <Button className="h-11" loading={saving === 'calculate'} loadingLabel="Saving and recalculating…" onClick={() => void handleSave(true)} disabled={Boolean(saving) || removing}>
              Save & Recalculate
            </Button>
            <Button className="h-11" variant="outline" loading={saving === 'save'} loadingLabel="Saving…" onClick={() => void handleSave(false)} disabled={Boolean(saving) || removing}>
              Save
            </Button>
          </div>
        </DialogFooter>
      </DialogContent>
    </Dialog>
    {hoursPrompt.dialog}
  </>);
}
