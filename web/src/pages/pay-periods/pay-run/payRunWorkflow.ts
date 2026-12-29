import { payrollClientCommitReason } from '@/lib/payrollClientCommitReason';
import type { PayPeriod } from '@/types';

// Disclosure state is deliberately separate from progress. Only saved payroll
// state advances the workflow; committed results remain open for review.
export function payRunSteps(period: PayPeriod, sourceHold?: string) {
  const current = period.status === 'draft' ? 'hours' : period.status === 'approved' ? 'commit' : 'results';
  const approvalHold = period.status === 'approved'
    ? sourceHold ? 'Commit is on hold. See the time notice above.' : payrollClientCommitReason(period)
    : undefined;
  return {
    current,
    committed: period.status === 'committed',
    hoursReason: period.late_hours_origin_pay_period_id
      ? 'Selected late hours only; the original payroll is unchanged.'
      : period.run_purpose !== 'regular'
        ? 'Hours and pay for selected employees only; regular-period hours are not added automatically.'
        : period.time_tracking?.aire_calendar?.enabled ? 'Review source hours and exclusions before calculating.' : 'Enter hours and pay, then calculate payroll.',
    commitReason: approvalHold || (period.parallel_run ? 'Parallel comparison · cannot commit.'
      : period.status === 'draft' ? 'Calculate payroll and review the results first.'
      : period.status === 'calculated' ? 'Approve the reviewed results before commitment.' : ''),
  };
}

// The header's next step when nothing needs attention. It follows the saved
// status, so it moves on as soon as an approve or unapprove response lands.
export function payRunNextStep(status: PayPeriod['status'], sourceHold?: string, sendsToClient = false): { text: string; hash: string } {
  if (status === 'draft') return { text: 'Enter or review pay, then calculate', hash: '#payroll-results' };
  if (status === 'approved' && sourceHold) return { text: 'Commit is on hold. Review the time notice.', hash: '#payroll-source-freshness' };
  if (status === 'approved') return { text: 'Approved. Commit when you\'re ready.', hash: '#payroll-commit' };
  if (status === 'committed') return { text: 'Committed. Review checks and reports.', hash: '#payroll-results' };
  return { text: sendsToClient ? 'Review employee pay, then approve and send to the client' : 'Review employee pay, then approve', hash: '#payroll-results' };
}
