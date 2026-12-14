import { formatGuamDateTime } from '@/lib/utils';
import { payRunsPath } from '@/lib/routes';
import type { PayPeriodReadinessAlert } from '@/services/clientInbox';

const HOUR = 60 * 60 * 1000;
export const PAY_PERIOD_READINESS_CHANGED = 'pay-period-readiness-changed';
/** AIRE refused the cutoff; anything else that failed may still reach it. */
export const REFUSED_RESPONSE_STATUSES = [409, 422];

export type CreatedPayRun = { companyId: number; startDate: string; endDate: string };

/**
 * Tell every "Next pay period not ready" warning on screen to check again.
 * With the pay run just created, its Create button is withdrawn at once,
 * before the refreshed warning arrives.
 */
export function notifyPayPeriodReadinessChanged(created?: CreatedPayRun): void {
  window.dispatchEvent(new CustomEvent<CreatedPayRun | undefined>(PAY_PERIOD_READINESS_CHANGED, { detail: created }));
}

export function readinessKey(companyId: number, startDate: string, endDate: string): string {
  return `${companyId}:${startDate}:${endDate}`;
}

export function formatReadinessCutoff(cutoffAt: string): string {
  return formatGuamDateTime(cutoffAt, { year: undefined, second: undefined });
}

export function cutoffBadge(alert: PayPeriodReadinessAlert, now = Date.now()): string {
  const remaining = new Date(alert.cutoff_at).getTime() - now;
  if (alert.state === 'cutoff_missed' || remaining <= 0) return 'Cutoff missed';
  const hours = Math.max(1, Math.floor(remaining / HOUR));
  if (hours < 24) return `Cutoff in ${hours} hour${hours === 1 ? '' : 's'}`;
  const days = Math.floor(hours / 24);
  return `Cutoff in ${days} day${days === 1 ? '' : 's'}`;
}

// Manual-lock steps are only for a period known to be unpublished: nothing
// sent, or a definitive refusal. Anything unconfirmed may already be there.
function retryAdvice(source: string): string {
  return `Retry delivery from the pay run; if ${source} still doesn't confirm, contact Shimizu Technology`;
}

function reason(alert: PayPeriodReadinessAlert): string {
  return alert.publication_error ? ` ${alert.source_name} said: ${alert.publication_error}` : '';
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
    case 'needs_schedule_fix':
      return `No pay run yet, and the pay schedule can't set this period's payday. Fix the pay schedule, then create the pay run by ${cutoff}.`;
    case 'needs_publication':
      return `The pay run exists, but its cutoff isn't published to ${source} yet. Publish it by ${cutoff}.`;
    case 'publication_pending':
      return `The cutoff was sent to ${source}, but ${source} hasn't confirmed it${alert.publication_status === 'unconfirmed' ? '' : ' yet'}.${reason(alert)} ${retryAdvice(source)} before the cutoff (${cutoff}).`;
    case 'publication_failed':
      return `${source} didn't accept the cutoff.${reason(alert)} Open the pay run, fix the problem and send it again by ${cutoff}.`;
    default:
      if (!calendar) {
        return `The cutoff passed on ${cutoff} with no pay run. Create the pay run now and check that time for the period is reviewed before you run payroll.`;
      }
      if (alert.recovery === 'retry_delivery') {
        return `The cutoff passed on ${cutoff}, and ${source} hasn't confirmed it. It may already have it.${reason(alert)} ${retryAdvice(source)}.`;
      }
      return `The cutoff passed on ${cutoff} before ${source} had this period, so Payroll can't publish it now.${reason(alert)} In ${source}, use “Lock without a published period”. Then open the pay run and choose “Retrieve Finalized Batch”.`;
  }
}

export function createPayRunPath(alert: PayPeriodReadinessAlert): string {
  const dates = [alert.start_date, alert.end_date, alert.pay_date].filter(Boolean).join('_');
  return payRunsPath(alert.company_id, `?new_regular=${dates}`);
}

export function payScheduleSettingsPath(companyId: number): string {
  return `/companies/${companyId}/pay-schedule-settings`;
}

/** The toast after one-click publish: confirmed, refused (with the reason), or not confirmed yet. */
export function publishOutcome(
  sourceName: string,
  period: string,
  publication: { delivery_status?: string; last_response_status?: number | null; last_error?: string | null } | null | undefined,
): { tone: 'success' | 'error' | 'info'; message: string } {
  if (publication?.delivery_status === 'delivered') return { tone: 'success', message: `${sourceName} confirmed the cutoff for ${period}.` };
  const refused = publication?.delivery_status === 'failed' && REFUSED_RESPONSE_STATUSES.includes(publication.last_response_status ?? 0);
  if (refused) {
    const why = publication?.last_error?.replace(/^[\w:]+: /, '').replace(`${sourceName}: `, '');
    return { tone: 'error', message: `${sourceName} refused the cutoff for ${period}${why ? `: ${why}` : '.'} Open the pay run to fix it and send it again.` };
  }
  return { tone: 'info', message: `Cutoff sent to ${sourceName} for ${period}, but ${sourceName} hasn't confirmed it yet. If it doesn't confirm soon, retry delivery from the pay run; if ${sourceName} still doesn't confirm, contact Shimizu Technology before the cutoff.` };
}
