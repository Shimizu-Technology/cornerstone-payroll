import { formatGuamDateTimeShort } from '@/lib/utils';
import { formatDate } from '@/lib/display-date';
import { raisePayText } from '@/lib/raisePay';
import type { SubmissionStatus, ChangeRow, PeriodSummary } from '@/services/payrollSubmissions';

export function formatGuam(value?: string | null): string {
  if (!value) return '';
  return formatGuamDateTimeShort(value);
}

export { formatDate } from '@/lib/display-date';

export function statusVariant(status: SubmissionStatus): 'default' | 'success' | 'warning' | 'info' | 'danger' {
  if (status === 'paid' || status === 'approved') return 'success';
  if (status === 'changes_requested') return 'warning';
  if (status === 'waiting_for_files') return 'default';
  return 'info';
}

/** "Still needed: hours for A, pay for B", for entries the client said they'd send later. */
export function stillNeededText(period: { still_needed?: { text: string }[] }): string | null {
  return period.still_needed?.length ? `Still needed: ${period.still_needed.map(entry => entry.text).join(', ')}` : null;
}

/** The words for a deduction, the same in the form's list and in what was sent. */
export const DEDUCTION_ACTIONS = { start: 'Start', continue: 'Keep going', stop: 'Stop' } as const;

export function changeSummary(row: ChangeRow): string {
  const who = row.employee_name || (row.employee_names?.length ? row.employee_names.join(', ') : '');
  if (row.later) return [who, 'Still to come'].filter(Boolean).join(' · ');
  if (row.skipped) return [who, 'Not this period'].filter(Boolean).join(' · ');
  const parts: string[] = [];
  switch (row.kind) {
    case 'extra_hours': {
      if (row.regular_hours !== undefined || row.overtime_hours !== undefined) {
        const reg = Number(row.regular_hours || 0);
        const ot = Number(row.overtime_hours || 0);
        const splitParts: string[] = [];
        if (reg > 0) splitParts.push(`${row.regular_hours} regular`);
        if (ot > 0) splitParts.push(`${row.overtime_hours} overtime`);
        parts.push(`${splitParts.join(' + ') || row.hours || '0'} hours`);
      } else if (row.workweek) {
        const range = row.workweek_start_date && row.workweek_end_date
          ? ` (${formatDate(row.workweek_start_date)} – ${formatDate(row.workweek_end_date)})`
          : '';
        parts.push(`${row.hours} hours · Week ${row.workweek}${range}`);
      } else {
        parts.push(`${row.hours} hours`);
      }
      break;
    }
    case 'paid_leave': parts.push(`${row.hours} hours`); break;
    case 'owner_pay': parts.push(row.employee_id ? `$${row.amount} for this person` : `$${row.amount} ${row.basis === 'each' ? 'for each owner' : 'total'}`); break;
    case 'new_hire': parts.push(`${row.name}, starting at $${row.starting_wage} ${row.wage_unit === 'salary' ? 'salary' : 'per hour'}`); if (row.start_date) parts.push(`starts ${formatDate(row.start_date)}`); if (row.hours) parts.push(`${row.hours} hours worked this payday`); break;
    case 'wage_change': parts.push(row.wage_per ? `new pay ${raisePayText(row.new_wage || 0, row.wage_per)}` : `new pay $${row.new_wage} ${row.wage_unit === 'salary' ? 'salary' : 'per hour'}`); if (row.effective_date) parts.push(`from ${formatDate(row.effective_date)}`); break;
    case 'deduction': parts.push([row.deduction_action && DEDUCTION_ACTIONS[row.deduction_action], row.description].filter(Boolean).join(': ')); if (row.amount) parts.push(`$${row.amount}`); break;
    // Its name says it all: "Switch to direct deposit: Avery Sample".
    case 'direct_deposit_addition': break;
  }
  return [who, ...parts].filter(Boolean).join(' · ');
}

// Newest first. The period the client most likely needs to act on comes first, then any open one,
// then the next one coming up.
const CLIENT_TURN = new Set(['waiting_for_files', 'changes_requested', 'draft_ready']);

export function currentSubmissionPeriod(rows: PeriodSummary[]): PeriodSummary | null {
  return rows.find(row => row.open_for_files && CLIENT_TURN.has(row.status))
    ?? rows.find(row => row.open_for_files && row.status !== 'paid')
    // Rows arrive newest first; the next period to open is the earliest unpaid one.
    ?? [...rows].reverse().find(row => row.status !== 'paid')
    ?? rows[0]
    ?? null;
}
