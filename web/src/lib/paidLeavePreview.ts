import Decimal from 'decimal.js';
import type { ClientChangePrefillRow } from '@/services/api';
import { formatCompactHours, parseDecimalHundredths } from './extraHoursPreview';

const MAX_HOURS_HUNDREDTHS = 100000; // 1000.00 hours

export type PaidLeaveOption = NonNullable<ClientChangePrefillRow['wage_rate_options']>[number];

export interface PaidLeaveState {
  hoursDraft: string;
  job: PaidLeaveOption | undefined;
  needsJob: boolean;
  valid: boolean;
  error?: string;
  /** Staff's hours differ from what the client sent. */
  adjusted: boolean;
  /** This row's pay, and the person's total when they have more than one row. */
  pay: number | null;
  combined: { hours: string; pay: number } | null;
}

const lineCents = (hundredths: number, rate: string): Decimal =>
  new Decimal(hundredths).times(rate).toDecimalPlaces(0, Decimal.ROUND_HALF_UP);

// The client's vacation or other paid time off as staff review it. Pay follows
// the server: one amount per job, rounded once, so two rows on one job add up
// to what the paycheck shows.
export function paidLeaveStates(
  rows: ClientChangePrefillRow[],
  drafts: { hours: Record<number, string>; jobs: Record<number, number> },
  counts: (row: ClientChangePrefillRow) => boolean,
): Map<number, PaidLeaveState> {
  const states = new Map<number, PaidLeaveState>();
  const lines = new Map<string, number>();
  const totals = new Map<number, { rows: number; hours: number; cents: Decimal; complete: boolean }>();
  const leave = rows.filter(row => row.kind === 'paid_leave');

  for (const row of leave) {
    const hoursDraft = drafts.hours[row.change_index] ?? row.hours ?? '';
    const options = row.wage_rate_options ?? [];
    const picked = drafts.jobs[row.change_index];
    const job = picked !== undefined
      ? options.find(option => option.id === picked)
      : row.wage_rate_chosen ? options.find(option => (option.id ?? null) === (row.selected_wage_rate_id ?? null)) : undefined;
    const hundredths = parseDecimalHundredths(hoursDraft);
    const hoursOk = hundredths !== null && hundredths > 0 && hundredths <= MAX_HOURS_HUNDREDTHS;
    const valid = hoursOk && !!job;
    let pay: Decimal | null = null;
    if (counts(row) && row.employee_id) {
      const total = totals.get(row.employee_id) ?? { rows: 0, hours: 0, cents: new Decimal(0), complete: true };
      total.rows += 1;
      if (valid) {
        const line = `${row.employee_id}:${job.id ?? ''}`;
        const before = lines.get(line) ?? 0;
        pay = lineCents(before + hundredths, job.rate).minus(lineCents(before, job.rate));
        lines.set(line, before + hundredths);
        total.hours += hundredths;
        total.cents = total.cents.plus(pay);
      } else {
        total.complete = false;
      }
      totals.set(row.employee_id, total);
    }
    states.set(row.change_index, {
      hoursDraft, job, needsJob: !job && options.length > 0, valid,
      error: hoursOk ? undefined : 'Enter hours greater than zero (up to 1000).',
      adjusted: hundredths !== parseDecimalHundredths(row.hours),
      pay: pay ? pay.dividedBy(100).toNumber() : null,
      combined: null,
    });
  }

  for (const row of leave) {
    const total = row.employee_id ? totals.get(row.employee_id) : undefined;
    if (counts(row) && total && total.complete && total.rows > 1) {
      states.get(row.change_index)!.combined = { hours: formatCompactHours(total.hours), pay: total.cents.dividedBy(100).toNumber() };
    }
  }
  return states;
}
