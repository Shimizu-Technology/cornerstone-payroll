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
  /** What the check pays: this row's, or the person's total when they have more than one row. */
  pay: number | null;
  combined: { hours: string; pay: number } | null;
}

const pays = (hundredths: number, rate: string): number =>
  new Decimal(hundredths).times(rate).toDecimalPlaces(0, Decimal.ROUND_HALF_UP).dividedBy(100).toNumber();

// The client's vacation or other paid time off as staff review it. All of one
// person's goes on one job as one total, rounded once, as the server saves it.
export function paidLeaveStates(
  rows: ClientChangePrefillRow[],
  drafts: { hours: Record<number, string>; jobs: Record<number, number> },
  counts: (row: ClientChangePrefillRow) => boolean,
): Map<number, PaidLeaveState> {
  const states = new Map<number, PaidLeaveState & { hundredths: number }>();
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
    states.set(row.change_index, {
      hoursDraft, job, needsJob: !job && options.length > 0, valid, hundredths: hundredths ?? 0,
      error: hoursOk ? undefined : 'Enter hours greater than zero (up to 1000).',
      adjusted: hundredths !== parseDecimalHundredths(row.hours),
      pay: valid && counts(row) ? pays(hundredths, job.rate) : null,
      combined: null,
    });
  }

  for (const row of leave.filter(counts)) {
    const own = leave.filter(other => counts(other) && other.employee_id === row.employee_id).map(other => states.get(other.change_index)!);
    const state = states.get(row.change_index)!;
    if (own.length < 2 || !own.every(other => other.job)) continue;
    if (own.some(other => other.job!.id !== state.job!.id)) {
      Object.assign(state, { valid: false, pay: null, error: `Choose the same job for all of ${row.employee_name || 'this person'}’s paid time off.` });
    } else if (own.every(other => other.valid)) {
      const total = own.reduce((sum, other) => sum + other.hundredths, 0);
      state.pay = pays(total, state.job!.rate);
      state.combined = { hours: formatCompactHours(total), pay: state.pay };
    }
  }
  return states;
}
