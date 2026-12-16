import type { PayrollSourceFreshness } from '@/types';

export function payrollTimeHold(freshness: PayrollSourceFreshness | null): string | undefined {
  if (freshness?.commit_allowed !== false) return;
  if (freshness.code === 'payroll_time_not_authorized') return 'Commit is on hold because Payroll time is no longer authorized.';
  if (freshness.code === 'payroll_time_stale') return 'Commit is on hold until you reapply Payroll time.';
  if (freshness.state === 'awaiting_client_approval') return 'Commit is on hold until the client approves this payroll.';
  return 'Commit is on hold pending a time review.';
}

type TimeCheck = Pick<PayrollSourceFreshness, 'code' | 'disposition_allowed'>;

export function payrollTimeRecovery({ code, disposition_allowed }: TimeCheck): string | undefined {
  if (code !== 'payroll_time_not_authorized' && code !== 'payroll_time_stale' &&
      !(code === 'payroll_source_changed' && disposition_allowed === false)) return;

  const reason = code === 'payroll_time_not_authorized'
    ? 'Payroll time is no longer authorized to pay this payroll. Restore the authorization first.'
    : 'The Payroll time applied to this run is out of date.';
  return `${reason} Choose More payroll actions → Roll Back Approval. In Hours, refresh the preview and select Apply Payroll time. Recalculate payroll, then review and approve it again.`;
}
