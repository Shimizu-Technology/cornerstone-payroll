import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { AlertTriangle, CalendarClock } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { useFeedback } from '@/components/ui/action-feedback';
import { formatDate, formatDateRange } from '@/lib/display-date';
import {
  createPayRunPath,
  cutoffBadge,
  notifyPayPeriodReadinessChanged,
  PAY_PERIOD_READINESS_CHANGED,
  payScheduleSettingsPath,
  publishOutcome,
  readinessDetail,
  readinessKey,
  type CreatedPayRun,
} from '@/lib/pay-period-readiness';
import { payRunPath } from '@/lib/routes';
import { payPeriodsApi } from '@/services/api';
import { clientInboxApi, type PayPeriodReadinessAlert } from '@/services/clientInbox';

/** Cutoffs move into the lead window and pass while a page stays open. */
export const READINESS_REFRESH_MS = 5 * 60 * 1000;

interface NextPayPeriodReadinessProps {
  /** One client (pay-runs list, Client overview); omit for every accessible client (Inbox). */
  companyId?: number | null;
  /** Opens a path for that alert's client. The Inbox switches client first. */
  onNavigate: (alert: PayPeriodReadinessAlert, path: string) => void;
  showCompany?: boolean;
  className?: string;
  /** Called after each check answers, so a page can hold content below until this notice has its height. */
  onSettled?: () => void;
}

/**
 * Warns that a client's next regular pay period is not ready before its time
 * cutoff: no pay run yet, or (for a calendar source such as AIRE) a pay run
 * whose cutoff the source hasn't confirmed. Renders nothing while every
 * period is ready.
 */
export function NextPayPeriodReadiness({ companyId, onNavigate, showCompany = false, className, onSettled }: NextPayPeriodReadinessProps): ReactElement | null {
  const { notify } = useFeedback();
  const [alerts, setAlerts] = useState<PayPeriodReadinessAlert[]>([]);
  const [error, setError] = useState(false);
  const [publishing, setPublishing] = useState<string | null>(null);
  // Periods whose regular run was just created, by the refresh that will
  // report it. Create stays withdrawn until that refresh returns; from then
  // the server's answer decides (a deleted draft offers Create again).
  const [created, setCreated] = useState<Map<string, number>>(() => new Map());
  const request = useRef(0);
  const settled = useRef(onSettled);
  useEffect(() => { settled.current = onSettled; });

  const load = useCallback(async (): Promise<void> => {
    const current = ++request.current;
    try {
      const response = await clientInboxApi.payPeriodReadiness(companyId ? { company_id: companyId } : {});
      if (current !== request.current) return;
      setAlerts(response.data);
      setCreated(marks => (marks.size ? new Map([...marks].filter(([, refresh]) => refresh > current)) : marks));
      setError(false);
      settled.current?.();
    } catch {
      if (current !== request.current) return;
      setAlerts([]);
      setError(true);
      settled.current?.();
    }
  }, [companyId]);

  useEffect(() => {
    if (companyId === null) return;
    void load();
    const changed = (event: Event): void => {
      const detail = (event as CustomEvent<CreatedPayRun | undefined>).detail;
      if (detail) {
        const refresh = request.current + 1;
        setCreated(marks => new Map(marks).set(readinessKey(detail.companyId, detail.startDate, detail.endDate), refresh));
      }
      void load();
    };
    const refreshIfVisible = (): void => {
      if (document.visibilityState === 'visible') void load();
    };
    const timer = window.setInterval(refreshIfVisible, READINESS_REFRESH_MS);
    window.addEventListener(PAY_PERIOD_READINESS_CHANGED, changed);
    window.addEventListener('focus', refreshIfVisible);
    document.addEventListener('visibilitychange', refreshIfVisible);
    const requests = request;
    return () => {
      requests.current += 1;
      window.clearInterval(timer);
      window.removeEventListener(PAY_PERIOD_READINESS_CHANGED, changed);
      window.removeEventListener('focus', refreshIfVisible);
      document.removeEventListener('visibilitychange', refreshIfVisible);
    };
  }, [companyId, load]);

  const publish = async (alert: PayPeriodReadinessAlert): Promise<void> => {
    if (!alert.pay_period_id) return;
    setPublishing(alert.key);
    try {
      const response = await payPeriodsApi.publishAireCalendar(alert.pay_period_id, alert.company_id);
      notify(publishOutcome(alert.source_name, formatDateRange(alert.start_date, alert.end_date), response.aire_payroll_calendar?.publication));
      notifyPayPeriodReadinessChanged();
    } catch (err) {
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'Could not publish the cutoff. Open the pay run to try again.' });
    } finally {
      setPublishing(null);
    }
  };

  if (companyId === null) return null;
  if (error) {
    return (
      <div role="status" className={`flex flex-wrap items-center justify-between gap-4 rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-700 ${className ?? ''}`}>
        <span>Couldn't check whether the next pay period is ready.</span>
        <Button variant="outline" onClick={() => void load()}>Try again</Button>
      </div>
    );
  }
  if (!alerts.length) return null;

  const missed = alerts.some(alert => alert.state === 'cutoff_missed' || alert.state === 'publication_failed');
  const title = alerts.length === 1 ? 'Next pay period not ready' : `${alerts.length} pay periods not ready`;

  const action = (alert: PayPeriodReadinessAlert): ReactElement => {
    if (alert.pay_period_id) {
      const openPath = payRunPath(alert.company_id, alert.pay_period_id, 'work');
      return (
        <Button variant={alert.state === 'needs_publication' && alert.can_publish ? 'outline' : 'primary'} onClick={() => onNavigate(alert, openPath)}>
          Open pay run
        </Button>
      );
    }
    if (created.has(alert.key)) return <Button disabled>Pay run created</Button>;
    if (alert.create_blocked) {
      return <Button variant="outline" onClick={() => onNavigate(alert, payScheduleSettingsPath(alert.company_id))}>Fix pay schedule</Button>;
    }
    const prerequisite = alert.create_prerequisite;
    if (prerequisite) {
      return (
        <p className="max-w-xs text-sm leading-6 text-neutral-700">
          {prerequisite.message}{' '}
          <button type="button" className="min-h-11 font-semibold text-primary-800 underline" onClick={() => onNavigate(alert, prerequisite.path)}>
            {prerequisite.link_label}
          </button>
        </p>
      );
    }
    return <Button onClick={() => onNavigate(alert, createPayRunPath(alert))}>Create pay run</Button>;
  };

  return (
    <section
      aria-label={title}
      className={`rounded-xl border p-4 ${missed ? 'border-danger-200 bg-danger-50' : 'border-warning-200 bg-warning-50'} ${className ?? ''}`}
    >
      <div className="flex items-start gap-4">
        {missed
          ? <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-danger-700" aria-hidden="true" />
          : <CalendarClock className="mt-0.5 h-5 w-5 shrink-0 text-warning-700" aria-hidden="true" />}
        <div className="min-w-0 flex-1">
          <h2 className={`font-semibold ${missed ? 'text-danger-950' : 'text-warning-950'}`}>{title}</h2>
          <p className={`mt-2 text-sm ${missed ? 'text-danger-900' : 'text-warning-900'}`}>
            Each pay run needs to be ready before its time cutoff.
          </p>
          <ul className="mt-4 space-y-4">
            {alerts.map(alert => {
              const period = formatDateRange(alert.start_date, alert.end_date);
              return (
                <li key={alert.key} className="rounded-lg border border-neutral-200 bg-white p-4">
                  <div className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
                    <div className="min-w-0">
                      <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
                        <span className="break-words">{showCompany ? `${alert.company_name} · ${period}` : period}</span>
                        <Badge variant={alert.state === 'cutoff_missed' || alert.state === 'publication_failed' ? 'danger' : 'warning'}>{cutoffBadge(alert)}</Badge>
                      </p>
                      <p className="mt-2 text-xs text-neutral-600">
                        {alert.source_name}{alert.pay_date ? ` · Pay date ${formatDate(alert.pay_date)}${alert.dates_provisional && !alert.pay_period_id ? ' (from the pay schedule)' : ''}` : ''}
                      </p>
                      <p className="mt-2 text-sm leading-6 text-neutral-800">{readinessDetail(alert)}</p>
                      {alert.schedule_blocker && (
                        <p className="mt-2 text-sm leading-6 text-danger-800">Check the pay schedule: {alert.schedule_blocker}</p>
                      )}
                      {alert.state === 'needs_publication' && alert.publish_blocker && (
                        <p className="mt-2 text-sm leading-6 text-danger-800">Fix this first: {alert.publish_blocker}</p>
                      )}
                      {alert.state === 'needs_publication' && !alert.connected_payroll_enabled && (
                        <p className="mt-2 text-sm leading-6 text-neutral-700">Connected payroll is paused, so publishing waits until it is turned back on.</p>
                      )}
                    </div>
                    <div className="flex shrink-0 flex-wrap gap-2">
                      {alert.state === 'needs_publication' && alert.can_publish && (
                        <Button loading={publishing === alert.key} loadingLabel="Publishing…" disabled={publishing !== null} onClick={() => void publish(alert)}>
                          Publish cutoff
                        </Button>
                      )}
                      {action(alert)}
                    </div>
                  </div>
                </li>
              );
            })}
          </ul>
        </div>
      </div>
    </section>
  );
}
