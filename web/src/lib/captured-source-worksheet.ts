import type { Employee, PayrollItem, PayrollItemWageRateHours } from '@/types';
import { formatDate } from '@/lib/utils';
import { highHoursMessage, hoursAcrossEntries, hoursTextMessage, isHoursNumber, roundHours, tooManyHoursMessage, type PaidHours } from '@/lib/periodHours';

interface WorksheetHours {
  regular: number;
  overtime: number;
  /** The worksheet never edits it: a confirmation names the paycheck's saved holiday hours, which are paid beside the typed ones. */
  holiday?: number;
  wage_rates?: PayrollItemWageRateHours[];
}

export function capturedSourceHoursLocked(item?: PayrollItem): boolean {
  return Boolean(item?.import_source?.startsWith('time_tracking:')
    || item?.wage_rate_hours?.some(rate => rate.source_bucket_key));
}

export function worksheetPayBasisHold(item?: PayrollItem, employee?: Employee): { reason: string } | null {
  if (item?.correction_pay_basis_hold) return item.correction_pay_basis_hold;
  if (!item || !capturedSourceHoursLocked(item)) return null;
  if (employee && item.employment_type !== employee.employment_type) {
    return { reason: 'Retained Source pay basis differs from current employee setup. Review the captured work and pay setup before recalculating.' };
  }
  if (item.employment_type === 'hourly' && !item.wage_rate_hours?.length) {
    return { reason: 'Retained Source earning evidence is unavailable. Review original imported work and earning rates before recalculating.' };
  }
  return null;
}

function comparableRate(rate: PayrollItemWageRateHours) {
  return {
    source_bucket_key: rate.source_bucket_key,
    source_lines: rate.source_lines,
    employee_wage_rate_id: rate.employee_wage_rate_id,
    label: rate.label,
    rate: Number(rate.rate),
    regular_hours: Number(rate.regular_hours),
    overtime_hours: Number(rate.overtime_hours),
    holiday_hours: Number(rate.holiday_hours),
    pto_hours: Number(rate.pto_hours),
    is_primary: rate.is_primary ?? false,
    active: rate.active ?? true,
  };
}

/** A typed box that isn't a number, or hours below zero outside an unchanged captured correction. */
export function worksheetHoursInvalid(entry: WorksheetHours, item: PayrollItem | undefined): boolean {
  const savedRates = item?.wage_rate_hours;
  // A signed exception belongs only to the unchanged captured import. The server
  // still verifies its allocation, line versions, rates and final earnings.
  const unchangedCapture = Boolean(item?.import_source?.startsWith('time_tracking:')
    && savedRates?.length && entry.wage_rates?.length === savedRates.length
    && Number(item.hours_worked) === Number(entry.regular)
    && Number(item.overtime_hours) === Number(entry.overtime)
    && savedRates.every((rate, index) => rate.source_bucket_key && rate.source_lines?.length
      && JSON.stringify(comparableRate(rate)) === JSON.stringify(comparableRate(entry.wage_rates![index]))));
  const validTotal = (value: number) => Number.isFinite(Number(value)) && Number(value) >= 0;
  if (!validTotal(entry.regular) || !validTotal(entry.overtime)) return true;
  return (entry.wage_rates || []).some(rate => [rate.regular_hours, rate.overtime_hours].some(value => (
    !Number.isFinite(Number(value)) || (!unchangedCapture && Number(value) < 0)
  )));
}

/**
 * The hours a worksheet row would pay, read as the server reads them: its job
 * hours added up when it has them, otherwise the typed regular and overtime
 * beside the paycheck's saved holiday and PTO.
 */
function worksheetPaidHours(entry: WorksheetHours, item: PayrollItem | undefined): PaidHours {
  if (entry.wage_rates?.length) return hoursAcrossEntries(entry.wage_rates);
  return { hours_worked: entry.regular, overtime_hours: entry.overtime, holiday_hours: item?.holiday_hours, pto_hours: item?.pto_hours };
}

function savedPaidHours(entry: WorksheetHours, item: PayrollItem | undefined): PaidHours | null {
  if (!item) return null;
  if (entry.wage_rates?.length && item.wage_rate_hours?.length) return hoursAcrossEntries(item.wage_rate_hours);
  return { hours_worked: item.hours_worked, overtime_hours: item.overtime_hours, holiday_hours: item.holiday_hours, pto_hours: item.pto_hours };
}

/**
 * What is wrong with a worksheet row's hours, checked by the rule the server
 * uses (PayrollHoursLimit): `problem` stops Recalculate, `warning` asks the
 * person to confirm. Correction paychecks keep their own signed hours.
 */
export function worksheetHoursCheck(entry: WorksheetHours, item: PayrollItem | undefined, startDate?: string | null, endDate?: string | null): { problem: string | null; warning: string | null } {
  // Text that isn't a number ("400 hours") is refused, never read as 0 or as 400.
  const values: unknown[] = [entry.regular, entry.overtime, ...(entry.wage_rates || []).flatMap(rate => [rate.regular_hours, rate.overtime_hours, rate.holiday_hours, rate.pto_hours])];
  const text = values.find(value => !isHoursNumber(value));
  if (text !== undefined) return { problem: hoursTextMessage(text), warning: null };
  // A correction paycheck may take hours back (-8), as the server allows.
  if (item?.correction_for_payroll_item_id) return { problem: null, warning: null };
  if (worksheetHoursInvalid(entry, item)) return { problem: 'Hours can\'t be below zero. Enter 0 or more.', warning: null };
  const hours = worksheetPaidHours(entry, item);
  const already = savedPaidHours(entry, item);
  const warning = [highHoursMessage(hours, already, startDate, endDate), clientTimeOffMessage(entry, item, hours)].filter(Boolean).join(' ') || null;
  return { problem: tooManyHoursMessage(hours, already, startDate, endDate), warning };
}

/**
 * Asked before hours are added on a time-off job of a paycheck that has the
 * client's approved paid time off: both would be paid. The same question as
 * PayrollIntake::TimeOffJobs on the server, which refuses hours nobody confirmed.
 */
function clientTimeOffMessage(entry: WorksheetHours, item: PayrollItem | undefined, hours: PaidHours): string | null {
  const client = item?.client_paid_time_off;
  if (!client || !(Number(hours.pto_hours) > 0)) return null;
  const worked = (row: PaidHours) => [row.hours_worked, row.overtime_hours, row.holiday_hours].reduce<number>((sum, value) => sum + (Number(value) || 0), 0);
  const jobHours = (rates: PayrollItemWageRateHours[] | undefined, total: number) => {
    const found = new Map<string, number>();
    if (!rates?.length) {
      if (client.only_kind && client.jobs[0]) found.set(client.jobs[0].label, total);
      return found;
    }
    rates.forEach(rate => {
      const job = client.jobs.find(candidate => (rate.employee_wage_rate_id && candidate.employee_wage_rate_id
        ? String(candidate.employee_wage_rate_id) === String(rate.employee_wage_rate_id) : candidate.label === rate.label));
      if (job) found.set(job.label, (found.get(job.label) || 0) + worked({ hours_worked: rate.regular_hours, overtime_hours: rate.overtime_hours, holiday_hours: rate.holiday_hours }));
    });
    return found;
  };
  const before = jobHours(item.wage_rate_hours, worked(item));
  const more = [...jobHours(entry.wage_rates, worked(hours))].filter(([label, total]) => roundHours(total) > roundHours(before.get(label) || 0));
  if (more.length === 0) return null;
  const added = more.map(([label, total]) => `${roundHours(total)} hours on the ${label} job`).join(' and ');
  return `This paycheck already has ${client.hours} hours of paid time off from the client. ${added} would be paid too. Only continue if both are owed.`;
}

export function capturedSourceContext(rate: PayrollItemWageRateHours): string | null {
  if (!rate.source_lines?.length) return null;
  const labels: Record<string, string> = { current: 'Current-period hours', carryover: 'Prior-period hours', correction: 'Correction' };
  const parts = rate.source_lines.map(line => `${labels[line.source_kind] || line.source_kind} · ${formatDate(line.original_work_date)}`);
  return [...new Set(parts)].join('; ');
}

export function priorPeriodHours(item: PayrollItem): number {
  const lines = item.wage_rate_hours?.flatMap(rate => rate.source_lines || []);
  return lines?.length ? lines.filter(line => line.source_kind === 'carryover').reduce((sum, line) => sum + Number(line.total_hours), 0)
    : Number(item.time_tracking_provenance?.carryover_hours || 0);
}

/**
 * The exact hours a confirmation covers, to the hundredth as they are paid:
 * regular, overtime, holiday and each job's regular, overtime and holiday
 * hours, so 200 + 6 confirmed never covers 199 + 7. Jobs are compared by job,
 * in any order. The same key as PayrollHoursLimit.confirmation_key on the server.
 */
export function worksheetHoursKey(entry: WorksheetHours): string {
  const hours = (value: unknown) => roundHours(Number(value) || 0);
  const jobs = (entry.wage_rates || []).map(rate => JSON.stringify([
    String(rate.employee_wage_rate_id || rate.label || ''), hours(rate.regular_hours), hours(rate.overtime_hours), hours(rate.holiday_hours),
  ])).sort();
  return JSON.stringify([hours(entry.regular), hours(entry.overtime), hours(entry.holiday), jobs]);
}
