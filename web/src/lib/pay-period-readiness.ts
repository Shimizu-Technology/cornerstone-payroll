import { formatGuamDateTime } from '@/lib/utils';
import { payRunsPath } from '@/lib/routes';
import type { PayPeriodReadinessAlert } from '@/services/clientInbox';

const HOUR = 60 * 60 * 1000;
export const PAY_PERIOD_READINESS_CHANGED = 'pay-period-readiness-changed';

/** Tell every "Next pay period not ready" warning on screen to check again. */
export function notifyPayPeriodReadinessChanged(): void {
  window.dispatchEvent(new Event(PAY_PERIOD_READINESS_CHANGED));
}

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

// What is wrong and what to do, in the source's own terms. Native timekeeping
// doesn't enforce cutoffs or send worker notices yet (#1091), so its copy
// only asks for the pay run.
export function readinessDetail(alert: PayPeriodReadinessAlert): string {
  const cutoff = `${formatReadinessCutoff(alert.cutoff_at)}${alert.dates_provisional ? ' (estimated from the pay schedule)' : ''}`;
  const source = alert.source_name;
  const calendar = alert.source_kind === 'calendar_source';
  switch (alert.state) {
    case 'needs_pay_run':
      return calendar
        ? `No pay run yet. Create it and publish its cutoff to ${source} by ${cutoff}.`
        : `No pay run yet. Create it by ${cutoff}.`;
    case 'needs_publication':
      return `The pay run exists, but its cutoff isn't published to ${source} yet. Publish it by ${cutoff}.`;
    case 'publication_pending':
      return `The cutoff was sent to ${source}, but ${source} hasn't confirmed it yet. If it isn't confirmed soon, open the pay run to check the connection and retry. Cutoff: ${cutoff}.`;
    case 'publication_failed':
      return `${source} didn't accept the cutoff${alert.publication_error ? `: ${alert.publication_error}` : '.'} Open the pay run, fix the problem and send it again by ${cutoff}.`;
    default:
      return calendar
        ? `The cutoff passed on ${cutoff} before ${source} confirmed this period, so Payroll can't publish it now. In ${source}, use “Lock without a published period”. Then open the pay run and choose “Retrieve Finalized Batch”.`
        : `The cutoff passed on ${cutoff} with no pay run. Create the pay run now and check that time for the period is reviewed before you run payroll.`;
  }
}

export function createPayRunPath(alert: PayPeriodReadinessAlert): string {
  const dates = [alert.start_date, alert.end_date, alert.pay_date].filter(Boolean).join('_');
  return payRunsPath(alert.company_id, `?new_regular=${dates}`);
}
