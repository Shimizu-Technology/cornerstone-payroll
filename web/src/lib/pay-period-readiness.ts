import { formatGuamDateTime } from '@/lib/utils';
import { payRunsPath } from '@/lib/routes';
import type { PayPeriodReadinessAlert } from '@/services/clientInbox';

const HOUR = 60 * 60 * 1000;

export function formatReadinessCutoff(cutoffAt: string): string {
  return formatGuamDateTime(cutoffAt, { year: undefined, second: undefined });
}

export function cutoffBadge(alert: PayPeriodReadinessAlert, now = Date.now()): string {
  if (alert.state === 'cutoff_missed') return 'Cutoff missed';
  const hours = Math.max(1, Math.floor((new Date(alert.cutoff_at).getTime() - now) / HOUR));
  if (hours < 24) return `Cutoff in ${hours} hour${hours === 1 ? '' : 's'}`;
  const days = Math.floor(hours / 24);
  return `Cutoff in ${days} day${days === 1 ? '' : 's'}`;
}

// What is wrong and what to do, in the source's own terms.
export function readinessDetail(alert: PayPeriodReadinessAlert): string {
  const cutoff = formatReadinessCutoff(alert.cutoff_at);
  const calendar = alert.source_kind === 'calendar_source';
  if (alert.state === 'needs_pay_run') {
    return calendar
      ? `No pay run yet. Create it and publish its cutoff to ${alert.source_name} by ${cutoff}.`
      : `No pay run yet. Create it by ${cutoff} so Timekeeping can apply the cutoff and remind workers.`;
  }
  if (alert.state === 'needs_publication') {
    return `The pay run exists, but its cutoff isn't published to ${alert.source_name} yet. Publish it by ${cutoff}.`;
  }
  return calendar
    ? `The cutoff passed on ${cutoff} before this period was published, so Payroll can't publish it now. In ${alert.source_name}, use “Lock without a published period”, then import the finalized batch into the pay run.`
    : `The cutoff passed on ${cutoff} with no pay run. Create the pay run now and check that time for the period is reviewed before you run payroll.`;
}

export function createPayRunPath(alert: PayPeriodReadinessAlert): string {
  const dates = [alert.start_date, alert.end_date, alert.pay_date].filter(Boolean).join('_');
  return payRunsPath(alert.company_id, `?new_regular=${dates}`);
}
