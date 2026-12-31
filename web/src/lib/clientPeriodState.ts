import { clientPayrollStatus } from './clientPayrollStatus';
import { formatDate } from './display-date';
import { formatGuam } from './payrollSubmissionFormat';
import { sentenceStart, UNNAMED_FIRM } from './firmName';

/** What the server sends about one pay period. Every client screen reads it through clientPeriodState. */
export type ClientPeriodFacts = {
  client_state?: string;
  pay_date_expected?: boolean;
  opens_on?: string;
  client_payroll_status?: string | null;
  status_label?: string;
  /** When the client last sent files for this period. */
  last_submitted_at?: string | null;
};

export type ClientPeriodState = { key?: string; badge: string; sentence: string; payDateLabel: string };

// One status, one wording. Screens add what to do next, never a second status.
// Files: the app knows when they were sent and when the firm confirmed it has
// them. It doesn't know whether staff opened them (they can download from
// several places that leave no record), so nothing says "opened".
const STATES: Record<string, (firm: string, sent: string) => { badge: string; sentence: string }> = {
  not_open: () => ({ badge: 'Not open yet', sentence: 'This pay period isn’t open for files yet.' }),
  waiting_for_files: firm => ({ badge: 'Waiting for files', sentence: `${sentenceStart(firm)} is waiting for your payroll files.` }),
  files_requested: firm => ({ badge: 'Files requested', sentence: `${sentenceStart(firm)} asked for files for this pay period. The request is in Messages.` }),
  files_sent: (firm, sent) => ({ badge: 'Sent', sentence: `${sent ? `Sent ${sent}.` : 'Sent.'} Waiting for ${firm} to confirm they have your files.` }),
  files_received: firm => ({ badge: 'Received', sentence: `Received by ${firm}.` }),
  files_in_review: firm => ({ badge: 'In review', sentence: `Received by ${firm}. ${sentenceStart(firm)} is checking your files.` }),
  draft_shared: firm => ({ badge: 'Draft ready', sentence: `${sentenceStart(firm)} shared a draft of this payroll.` }),
  not_started: firm => ({ badge: 'Not started yet', sentence: `${sentenceStart(firm)} hasn’t started this payroll yet.` }),
  preparing: firm => ({ badge: 'Being prepared', sentence: `${sentenceStart(firm)} is preparing this payroll.` }),
  pending: () => ({ badge: 'Ready for your review', sentence: 'The payroll preview is ready for review.' }),
  // Never asks for files again: the firm has what it needs (payroll usability Lane 5).
  changes_requested: firm => ({ badge: 'Changes requested', sentence: `You asked for a change. ${sentenceStart(firm)} is working on it. This payroll isn’t approved yet.` }),
  approved: firm => ({ badge: 'Client approved', sentence: `This payroll is approved. ${sentenceStart(firm)} is finishing it.` }),
  committed: () => ({ badge: 'Finalized', sentence: 'This payroll is finalized.' }),
  paid: firm => ({ badge: 'Paid', sentence: `${sentenceStart(firm)} marked this payroll as paid.` }),
  // Pay periods never lists a voided run to clients, so this doesn't say voided either.
  voided: () => ({ badge: 'No longer active', sentence: 'This payroll is no longer active. Any replacement shows in Pay periods.' }),
};

/** Until Cornerstone creates the pay period, its pay date is only expected from the schedule. */
export function payDateLabel(expected?: boolean): string {
  return expected ? 'Expected pay date' : 'Pay date';
}

export function clientPeriodState(period: ClientPeriodFacts, firm = UNNAMED_FIRM): ClientPeriodState {
  const key = period.client_state;
  const known = key && Object.hasOwn(STATES, key) ? STATES[key](firm, formatGuam(period.last_submitted_at)) : null;
  const label = payDateLabel(period.pay_date_expected);
  // A server without client_state yet: say only what it said before.
  if (!known) {
    // "preparing" is all that server says about a payroll with no preview, so its label for the files says more.
    const review = period.client_payroll_status;
    if ((!review || review === 'preparing') && period.status_label === 'Sent to Cornerstone') {
      return { ...STATES.files_sent(firm, formatGuam(period.last_submitted_at)), payDateLabel: label };
    }
    const preparing = STATES.preparing(firm, '');
    const badge = review && review !== 'preparing' ? clientPayrollStatus(review) : period.status_label ?? preparing.badge;
    return { badge, sentence: badge === preparing.badge ? preparing.sentence : '', payDateLabel: label };
  }
  const sentence = key === 'not_open' && period.opens_on ? `This period opens for files on ${formatDate(period.opens_on)}.` : known.sentence;
  return { key, badge: known.badge, sentence, payDateLabel: label };
}

/** A payday that is already approved, finalized, paid or no longer active: nothing is left to send or approve. */
export function paydayIsFinished(period: { status?: string; client_state?: string | null; client_payroll_status?: string | null }): boolean {
  const finished = ['approved', 'paid', 'committed', 'voided'];
  return period.status === 'paid' || finished.includes(period.client_state ?? '') || finished.includes(period.client_payroll_status ?? '');
}

/**
 * A payday the client sent files for, or that is paid, with nothing left for
 * them to do: no file the firm asked for or entry they said they'd send later is
 * still missing, no payroll waits
 * for their approval, and the last word in its conversation isn't a question
 * from the firm. `questionWaiting` is null while that isn't known yet, and the
 * answer is then no, so the page never says nothing is owed by mistake.
 */
export function nothingOwedForPayday(period: {
  status?: string;
  client_state?: string | null;
  client_payroll_status?: string | null;
  current_revision?: number | null;
  file_requests?: { status: string }[];
  still_needed?: unknown[];
}, questionWaiting: boolean | null): boolean {
  if (questionWaiting !== false || period.client_state === 'voided') return false;
  const sentOrPaid = Boolean(period.current_revision) || period.status === 'paid'
    || ['paid', 'committed'].includes(period.client_state ?? '') || period.client_payroll_status === 'committed';
  if (!sentOrPaid || period.still_needed?.length) return false;
  const filesMissing = period.client_state === 'files_requested' || Boolean(period.file_requests?.some(request => request.status === 'requested'));
  // Payroll is done, but the page still says "Requested files outstanding".
  if (period.status === 'in_review' && period.client_payroll_status === 'committed') return false;
  const approvalWaiting = period.client_state === 'pending' || period.client_payroll_status === 'pending';
  return !filesMissing && !approvalWaiting;
}
