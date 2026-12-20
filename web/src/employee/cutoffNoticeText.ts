import type { PhoneCutoffNotice, PhoneWaitingForApproval } from './api';

/** "Thu, Dec 17, 5:00 PM" in the cutoff's own time zone (#879). */
export function cutoffWhen(iso: string, timeZone: string): string {
  return new Intl.DateTimeFormat('en-US', {
    timeZone, weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit',
  }).format(new Date(iso));
}

/** "Dec 1–15", or "Dec 16–Jan 1" across months. */
export function cutoffPeriodLabel(startDate: string, endDate: string): string {
  const parse = (value: string) => new Date(`${value}T00:00:00Z`);
  const month = (date: Date) => date.toLocaleString('en-US', { month: 'short', timeZone: 'UTC' });
  const start = parse(startDate);
  const end = parse(endDate);
  const tail = month(start) === month(end) ? `${end.getUTCDate()}` : `${month(end)} ${end.getUTCDate()}`;
  return `${month(start)} ${start.getUTCDate()}–${tail}`;
}

export function cutoffNoticeTitle(notice: PhoneCutoffNotice): string {
  const period = cutoffPeriodLabel(notice.period.startDate, notice.period.endDate);
  if (notice.stage === 'locked') return `Time cutoff for ${period} has passed.`;
  const when = cutoffWhen(notice.cutoffAt, notice.timeZone);
  return notice.stage === '4h' ? `Time cutoff for ${period} is soon, ${when}.` : `Time cutoff for ${period} is ${when}.`;
}

/** "2 shifts waiting for approval." */
export function waitingForApprovalText(waiting: Pick<PhoneWaitingForApproval, 'count'>): string {
  return `${waiting.count} ${waiting.count === 1 ? 'shift' : 'shifts'} waiting for approval.`;
}

/** When the count stands alone: what it covers and when the cutoff is. */
export function waitingForApprovalDetail(waiting: PhoneWaitingForApproval): string {
  const period = cutoffPeriodLabel(waiting.period.startDate, waiting.period.endDate);
  return waiting.cutoffPassed
    ? `Time cutoff for ${period} has passed. Your manager can still review them.`
    : `Your manager reviews your time for ${period}. Time cutoff is ${cutoffWhen(waiting.cutoffAt, waiting.timeZone)}.`;
}
