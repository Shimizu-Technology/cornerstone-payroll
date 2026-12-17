import { clientPayrollStatus } from './clientPayrollStatus';
import { formatDate } from './display-date';

/** What the server sends about one pay period. Every client screen reads it through clientPeriodState. */
export type ClientPeriodFacts = {
  client_state?: string;
  pay_date_expected?: boolean;
  opens_on?: string;
  client_payroll_status?: string | null;
  status_label?: string;
};

export type ClientPeriodState = { key?: string; badge: string; sentence: string; payDateLabel: string };

// One status, one wording. Screens add what to do next, never a second status.
const STATES: Record<string, { badge: string; sentence: string }> = {
  not_open: { badge: 'Not open yet', sentence: 'This pay period isn’t open for files yet.' },
  waiting_for_files: { badge: 'Waiting for files', sentence: 'Cornerstone is waiting for your payroll files.' },
  files_requested: { badge: 'Files requested', sentence: 'Cornerstone asked for files for this pay period. The request is in Messages.' },
  files_sent: { badge: 'Sent to Cornerstone', sentence: 'Cornerstone has your files.' },
  files_received: { badge: 'Received', sentence: 'Cornerstone has your files.' },
  files_in_review: { badge: 'In review', sentence: 'Cornerstone has your files and is reviewing them.' },
  draft_shared: { badge: 'Draft ready', sentence: 'Cornerstone shared a draft of this payroll.' },
  not_started: { badge: 'Not started yet', sentence: 'Cornerstone hasn’t started this payroll yet.' },
  preparing: { badge: 'Being prepared', sentence: 'Cornerstone is preparing this payroll.' },
  pending: { badge: 'Ready for your review', sentence: 'The payroll preview is ready for review.' },
  changes_requested: { badge: 'Changes requested', sentence: 'Cornerstone is updating payroll with the changes you asked for.' },
  approved: { badge: 'Client approved', sentence: 'This payroll is approved. Cornerstone is finishing it.' },
  committed: { badge: 'Finalized', sentence: 'This payroll is finalized.' },
  paid: { badge: 'Paid', sentence: 'Cornerstone marked this payroll as paid.' },
  // Pay periods never lists a voided run to clients, so this doesn't say voided either.
  voided: { badge: 'No longer active', sentence: 'This payroll is no longer active. Any replacement shows in Pay periods.' },
};

/** Until Cornerstone creates the pay period, its pay date is only expected from the schedule. */
export function payDateLabel(expected?: boolean): string {
  return expected ? 'Expected pay date' : 'Pay date';
}

export function clientPeriodState(period: ClientPeriodFacts): ClientPeriodState {
  const key = period.client_state;
  const known = key && Object.hasOwn(STATES, key) ? STATES[key] : null;
  const label = payDateLabel(period.pay_date_expected);
  // A server without client_state yet: say only what it said before.
  if (!known) {
    // "preparing" is all that server says about a payroll with no preview, so its label for the files says more.
    const review = period.client_payroll_status;
    const badge = review && review !== 'preparing' ? clientPayrollStatus(review) : period.status_label ?? STATES.preparing.badge;
    return { badge, sentence: badge === STATES.preparing.badge ? STATES.preparing.sentence : '', payDateLabel: label };
  }
  const sentence = key === 'not_open' && period.opens_on ? `This period opens for files on ${formatDate(period.opens_on)}.` : known.sentence;
  return { key, badge: known.badge, sentence, payDateLabel: label };
}
