import type { Dispatch, SetStateAction } from 'react';
import type { NamedLoanDraft } from '@/components/payroll/NamedLoanInputs';
import type { NamedLoanOption, PayPeriodPayrollFieldAssignment, PayRunWorksheetDraftPayload, PayRunWorksheetDraftPayloadEntry } from '@/types';
import { hoursRecordsEqual, payrollFieldAmountsEqual, toNumber, type HoursEntry, type PayrollFieldDraftEntry } from './payRunSupport';

// B-06: the saved worksheet draft holds only staged edits, the values that
// differ from the saved (calculated) payroll, keyed by employee.

type TipEntry = { amount: number; pool: string };

export interface WorksheetDraftInputs {
  hoursMap: Record<string, HoursEntry>;
  savedHoursMap: Record<string, HoursEntry>;
  salaryOverrideMap: Record<string, number>;
  bonusEdits: Record<string, number>;
  tipsMap: Record<string, TipEntry>;
  tipsPaidOutMap: Record<string, number>;
  loansMap: Record<string, number>;
  saved: { salaryOverrides: Record<string, number>; tips: Record<string, TipEntry>; tipsPaidOut: Record<string, number>; loans: Record<string, number> };
  namedLoanDrafts: Record<string, Record<string, NamedLoanDraft>>;
  namedLoanOptions: NamedLoanOption[];
  payrollFieldDrafts: Record<string, PayrollFieldDraftEntry>;
  payrollFieldAssignments: PayPeriodPayrollFieldAssignment[];
  additionalEmployeeIds: Set<number>;
}

const differs = (left: unknown, right: unknown) => Math.abs(toNumber(left) - toNumber(right)) >= 0.005;
const withoutSourceLines = (rate: NonNullable<HoursEntry['wage_rates']>[number]) => {
  const copy = { ...rate };
  delete copy.source_lines;
  return copy;
};
const hoursEntered = (hours: HoursEntry) => [hours.regular, hours.overtime, ...(hours.wage_rates || []).flatMap((rate) => [
  rate.regular_hours, rate.overtime_hours, rate.holiday_hours, rate.pto_hours,
])].some((value) => toNumber(value) !== 0);

export function buildWorksheetDraftPayload(inputs: WorksheetDraftInputs): PayRunWorksheetDraftPayload {
  const employees: Record<string, PayRunWorksheetDraftPayloadEntry> = {};
  const entry = (employeeId: string | number) => (employees[String(employeeId)] ||= {});

  Object.entries(inputs.hoursMap).forEach(([employeeId, hours]) => {
    const saved = inputs.savedHoursMap[employeeId];
    if (saved ? hoursRecordsEqual({ [employeeId]: hours }, { [employeeId]: saved }) : !hoursEntered(hours)) return;
    entry(employeeId).hours = {
      regular: toNumber(hours.regular),
      overtime: toNumber(hours.overtime),
      // Source lines are read-only evidence the saved run already holds.
      ...(hours.wage_rates?.length ? { wage_rates: hours.wage_rates.map(withoutSourceLines) } : {}),
    };
  });
  Object.entries(inputs.salaryOverrideMap).forEach(([employeeId, amount]) => {
    if (differs(amount, inputs.saved.salaryOverrides[employeeId])) entry(employeeId).salary_override = toNumber(amount);
  });
  Object.entries(inputs.bonusEdits).forEach(([employeeId, amount]) => { entry(employeeId).bonus = toNumber(amount); });
  Object.entries(inputs.tipsMap).forEach(([employeeId, tip]) => {
    const saved = inputs.saved.tips[employeeId];
    if (differs(tip.amount, saved?.amount) || (tip.pool || '') !== (saved?.pool || '')) {
      entry(employeeId).tips = { amount: toNumber(tip.amount), pool: tip.pool || '' };
    }
  });
  Object.entries(inputs.tipsPaidOutMap).forEach(([employeeId, amount]) => {
    if (differs(amount, inputs.saved.tipsPaidOut[employeeId])) entry(employeeId).tips_paid_out = toNumber(amount);
  });
  Object.entries(inputs.loansMap).forEach(([employeeId, amount]) => {
    if (differs(amount, inputs.saved.loans[employeeId])) entry(employeeId).loan_deduction = toNumber(amount);
  });
  inputs.namedLoanOptions.forEach((option) => {
    const draft = inputs.namedLoanDrafts[String(option.employee_id)]?.[String(option.loan_id)];
    if (!draft || (draft.mode === option.mode && (draft.mode !== 'override' || !differs(draft.amount, option.requested_amount)))) return;
    const loans = (entry(option.employee_id).named_loan_payments ||= {});
    loans[String(option.loan_id)] = { mode: draft.mode, amount: draft.amount };
  });
  inputs.payrollFieldAssignments.forEach((assignment) => {
    const draft = inputs.payrollFieldDrafts[`${assignment.employee_id}:${assignment.payroll_field_definition_id}`];
    const savedMode = assignment.overridden ? 'override' : 'default';
    const savedAmount = assignment.requested_amount ?? assignment.current_amount ?? assignment.suggested_amount ?? null;
    if (!draft || (draft.mode === savedMode && payrollFieldAmountsEqual(draft.amount, savedAmount))) return;
    const fields = (entry(assignment.employee_id).payroll_field_inputs ||= {});
    fields[String(assignment.payroll_field_definition_id)] = {
      mode: draft.mode, amount: draft.amount, ...(draft.replace_request ? { replace_request: true } : {}),
    };
  });

  return { employees, additional_employee_ids: [...inputs.additionalEmployeeIds].sort((left, right) => left - right) };
}

export function worksheetDraftHasEdits(payload?: PayRunWorksheetDraftPayload | null): boolean {
  return Boolean(payload && (Object.keys(payload.employees || {}).length > 0 || (payload.additional_employee_ids || []).length > 0));
}

// Key order never changes what was saved, so comparisons sort keys.
export function stableWorksheetJson(value: unknown): string {
  const sort = (input: unknown): unknown => {
    if (Array.isArray(input)) return input.map(sort);
    if (input && typeof input === 'object') {
      return Object.fromEntries(Object.keys(input as Record<string, unknown>).sort().map((key) => [key, sort((input as Record<string, unknown>)[key])]));
    }
    return input;
  };
  return JSON.stringify(sort(value));
}

// Extracts only fields edited locally since `baseline`, omitting hours for an
// employee whose hours were just written (e.g. OCR apply). Any locally edited
// field that `remote` also changed since `baseline` is flagged as `overlapped`
// and excluded from `overlay` so a reload never overwrites a newer remote draft.
export function extractUnsavedWorksheetDelta(
  baseline: PayRunWorksheetDraftPayload | null | undefined,
  current: PayRunWorksheetDraftPayload,
  remote: PayRunWorksheetDraftPayload | null | undefined,
  omitHoursForEmployeeId?: string,
): { overlay: PayRunWorksheetDraftPayload; overlapped: boolean } {
  const baseEmployees = baseline?.employees || {};
  const remoteEmployees = remote?.employees || {};
  const overlayEmployees: Record<string, PayRunWorksheetDraftPayloadEntry> = {};
  let overlapped = false;

  for (const [employeeId, fields] of Object.entries(current.employees || {})) {
    const baseFields = baseEmployees[employeeId] || {};
    const remoteFields = remoteEmployees[employeeId] || {};
    const kept: Record<string, unknown> = {};
    for (const [field, value] of Object.entries(fields)) {
      if (employeeId === omitHoursForEmployeeId && field === 'hours') continue;
      const baseValue = (baseFields as Record<string, unknown>)[field];
      if (stableWorksheetJson(value) === stableWorksheetJson(baseValue)) continue;
      const remoteValue = (remoteFields as Record<string, unknown>)[field];
      const remoteChanged = stableWorksheetJson(remoteValue) !== stableWorksheetJson(baseValue)
        && stableWorksheetJson(remoteValue) !== stableWorksheetJson(value);
      if (remoteChanged) {
        overlapped = true;
        continue;
      }
      kept[field] = value;
    }
    if (Object.keys(kept).length > 0) {
      overlayEmployees[employeeId] = kept as PayRunWorksheetDraftPayloadEntry;
    }
  }

  const baseAdded = new Set(baseline?.additional_employee_ids || []);
  const overlayAdded = (current.additional_employee_ids || []).filter((id) => !baseAdded.has(id));
  return {
    overlay: { employees: overlayEmployees, additional_employee_ids: overlayAdded },
    overlapped,
  };
}

export interface WorksheetDraftSetters {
  setHoursMap: Dispatch<SetStateAction<Record<string, HoursEntry>>>;
  setSalaryOverrideMap: Dispatch<SetStateAction<Record<string, number>>>;
  setBonusEdits: Dispatch<SetStateAction<Record<string, number>>>;
  setBonusMap: Dispatch<SetStateAction<Record<string, number>>>;
  setTipsMap: Dispatch<SetStateAction<Record<string, TipEntry>>>;
  setTipsPaidOut: (employeeId: string, amount: number) => void;
  setLoansMap: Dispatch<SetStateAction<Record<string, number>>>;
  setNamedLoanDrafts: Dispatch<SetStateAction<Record<string, Record<string, NamedLoanDraft>>>>;
  setPayrollFieldDrafts: Dispatch<SetStateAction<Record<string, PayrollFieldDraftEntry>>>;
  setAdditionalEmployeeIds: Dispatch<SetStateAction<Set<number>>>;
}

// Drafts omit source lines; put back the ones the reloaded run has for the
// same job bucket.
function withSourceLines(entry: HoursEntry, loaded?: HoursEntry): HoursEntry {
  if (!entry.wage_rates?.length || !loaded?.wage_rates?.length) return entry;
  const key = (rate: { employee_wage_rate_id?: number | null; source_bucket_key?: string | null }) => `${rate.employee_wage_rate_id ?? ''}:${rate.source_bucket_key ?? ''}`;
  const lines = new Map(loaded.wage_rates.filter((rate) => rate.source_lines?.length).map((rate) => [key(rate), rate.source_lines]));
  return { ...entry, wage_rates: entry.wage_rates.map((rate) => (lines.has(key(rate)) && !rate.source_lines ? { ...rate, source_lines: lines.get(key(rate)) } : rate)) };
}

// Puts a saved draft back on top of the freshly loaded worksheet.
export function applyWorksheetDraftPayload(payload: PayRunWorksheetDraftPayload | null | undefined, setters: WorksheetDraftSetters) {
  if (!worksheetDraftHasEdits(payload)) return;
  const entries = Object.entries(payload!.employees || {});
  const pick = <T,>(select: (fields: PayRunWorksheetDraftPayloadEntry) => T | undefined) => Object.fromEntries(
    entries.flatMap(([employeeId, fields]) => {
      const value = select(fields);
      return value === undefined ? [] : [[employeeId, value] as const];
    }),
  ) as Record<string, T>;

  const hours = pick((fields) => fields.hours && ({
    regular: toNumber(fields.hours.regular), overtime: toNumber(fields.hours.overtime),
    ...(fields.hours.wage_rates?.length ? { wage_rates: fields.hours.wage_rates } : {}),
  } satisfies HoursEntry));
  const bonuses = pick((fields) => fields.bonus);
  setters.setHoursMap((previous) => ({
    ...previous,
    ...Object.fromEntries(Object.entries(hours).map(([employeeId, entry]) => [employeeId, withSourceLines(entry, previous[employeeId])])),
  }));
  setters.setSalaryOverrideMap((previous) => ({ ...previous, ...pick((fields) => fields.salary_override) }));
  setters.setBonusEdits((previous) => ({ ...previous, ...bonuses }));
  setters.setBonusMap((previous) => ({ ...previous, ...bonuses }));
  setters.setTipsMap((previous) => ({ ...previous, ...pick((fields) => fields.tips && { amount: toNumber(fields.tips.amount), pool: fields.tips.pool || '' }) }));
  Object.entries(pick((fields) => fields.tips_paid_out)).forEach(([employeeId, amount]) => setters.setTipsPaidOut(employeeId, toNumber(amount)));
  setters.setLoansMap((previous) => ({ ...previous, ...pick((fields) => fields.loan_deduction) }));
  const loans = pick((fields) => fields.named_loan_payments);
  setters.setNamedLoanDrafts((previous) => {
    const next = { ...previous };
    Object.entries(loans).forEach(([employeeId, drafts]) => {
      next[employeeId] = { ...next[employeeId] };
      Object.entries(drafts).forEach(([loanId, draft]) => { next[employeeId][loanId] = { mode: draft.mode, amount: draft.amount ?? null }; });
    });
    return next;
  });
  const fields = pick((employee) => employee.payroll_field_inputs);
  setters.setPayrollFieldDrafts((previous) => {
    const next = { ...previous };
    Object.entries(fields).forEach(([employeeId, inputs]) => {
      Object.entries(inputs).forEach(([fieldId, input]) => {
        next[`${employeeId}:${fieldId}`] = { mode: input.mode, amount: input.amount ?? null, ...(input.replace_request ? { replace_request: true } : {}) };
      });
    });
    return next;
  });
  if (payload!.additional_employee_ids?.length) {
    setters.setAdditionalEmployeeIds((previous) => new Set([...previous, ...payload!.additional_employee_ids]));
  }
}
