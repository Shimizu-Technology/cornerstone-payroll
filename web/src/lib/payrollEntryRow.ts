import { parseDecimalHundredths } from '@/lib/extraHoursPreview';
import type { ChangeRow, ExtraHoursConfig } from '@/services/payrollSubmissions';

export type HoursMode = 'split' | 'workweek' | 'straight_time';

/** Said under the regular and overtime boxes, wherever both show. Names 40 hours only where the server says that's the client's whole rule. */
export const overtimeHint = (config: ExtraHoursConfig): string => config.overtime_past_40_only
  ? 'Count each week on its own. Only hours past 40 in one week are overtime.'
  : 'Count each week on its own, using your usual overtime rule.';

/** Whether two rows are the same every-payday entry, for the same person and job. The firm can change who or which job an entry is for. */
export const sameEntry = (a: ChangeRow, b: ChangeRow): boolean => a.standing_change_id === b.standing_change_id && a.kind === b.kind
  && a.employee_id === b.employee_id && a.employee_wage_rate_id === b.employee_wage_rate_id;

/** Which hours boxes a row gets: regular and overtime, hours in a workweek, or straight time. */
export function hoursMode(contractor: boolean | undefined, config: ExtraHoursConfig): HoursMode {
  if (contractor) return 'straight_time';
  return config.mode === 'workweek' && config.workweeks.length > 0 ? 'workweek' : 'split';
}

/** What to send for one change: only the boxes its kind uses, blanks left out. */
export function rowFields(row: ChangeRow, extraMode?: HoursMode, singleWorkweek?: boolean): ChangeRow {
  // Nothing typed beside "I'll send this later" goes with it.
  if (row.later) {
    const { kind, employee_id, standing_change_id, employee_wage_rate_id, rate_source } = row;
    return Object.fromEntries(Object.entries({ kind, employee_id, standing_change_id, employee_wage_rate_id, rate_source, later: true }).filter(([, value]) => value !== undefined)) as unknown as ChangeRow;
  }
  const {
    kind, employee_id, employee_ids, standing_change_id, skipped, employee_wage_rate_id, rate_source,
    hours, regular_hours, overtime_hours, workweek,
    amount, basis, name, starting_wage, new_wage, wage_unit, wage_per, start_date, effective_date,
    deduction_action, description, note,
  } = row;
  const payload: Record<string, unknown> = {
    kind, employee_id, employee_ids, standing_change_id, skipped, employee_wage_rate_id, rate_source,
    amount, basis, name, starting_wage, new_wage, wage_unit, wage_per, start_date, effective_date,
    deduction_action, description, note,
  };
  if (kind === 'extra_hours' && !skipped) {
    if (extraMode === 'split') {
      const reg = (regular_hours ?? '').trim();
      const ot = (overtime_hours ?? '').trim();
      if (reg !== '' || ot !== '') {
        payload.regular_hours = reg || '0';
        payload.overtime_hours = ot || '0';
      }
    } else if (extraMode === 'workweek') {
      payload.hours = hours;
      payload.workweek = singleWorkweek ? 1 : workweek;
    } else {
      payload.hours = hours;
    }
  } else {
    payload.hours = hours;
  }
  return Object.fromEntries(Object.entries(payload).filter(([, value]) => value !== undefined && value !== '')) as unknown as ChangeRow;
}

/** Pay or hours not filled in, or out of range. */
export function incompleteEntry(row: ChangeRow, mode: HoursMode, singleWorkweek?: boolean): boolean {
  if (row.skipped || row.later) return false;
  if (row.kind === 'owner_pay') {
    return !row.employee_id || !/^\d+(\.\d{1,2})?$/.test(row.amount || '') || Number(row.amount) <= 0 || Number(row.amount) > 10_000_000;
  }
  if (row.kind !== 'extra_hours') return false;
  if (!row.employee_id || (!row.employee_wage_rate_id && row.rate_source !== 'regular')) return true;
  if (mode === 'split') {
    const regText = (row.regular_hours ?? '').trim();
    const otText = (row.overtime_hours ?? '').trim();
    if (!regText && !otText) return true;
    const reg = regText ? parseDecimalHundredths(regText) : 0;
    const ot = otText ? parseDecimalHundredths(otText) : 0;
    if (reg === null || ot === null) return true;
    const total = reg + ot;
    return total <= 0 || total > 100000;
  }
  const hours = parseDecimalHundredths(row.hours);
  if (mode === 'workweek') return hours === null || hours <= 0 || hours > 16800 || !(singleWorkweek ? 1 : row.workweek);
  return hours === null || hours <= 0 || hours > 100000;
}

// A pay rate at its saved precision: whole cents as $20.00, more places kept ($20.125).
export function rateText(rate: number | string): string {
  const value = Number(rate);
  if (!Number.isFinite(value)) return `$${rate}`;
  return new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD', minimumFractionDigits: 2, maximumFractionDigits: 6 }).format(value);
}
