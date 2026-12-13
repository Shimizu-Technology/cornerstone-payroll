import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { AlertTriangle, CalendarClock } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { useFeedback } from '@/components/ui/action-feedback';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { createPayRunPath, cutoffBadge, notifyPayPeriodReadinessChanged, PAY_PERIOD_READINESS_CHANGED, readinessDetail } from '@/lib/pay-period-readiness';
import { payRunPath } from '@/lib/routes';
import { payPeriodsApi } from '@/services/api';
import { clientInboxApi, type PayPeriodReadinessAlert } from '@/services/clientInbox';

interface NextPayPeriodReadinessProps {
  /** One client (pay-runs list, Client overview); omit for every accessible client (Inbox). */
  companyId?: number | null;
  /** Opens a path for that alert's client. The Inbox switches client first. */
  onNavigate: (alert: PayPeriodReadinessAlert, path: string) => void;
  showCompany?: boolean;
  className?: string;
}

/**
 * Warns that a client's next regular pay period is not ready before its time
 * cutoff: no pay run yet, or (for a calendar source such as AIRE) a pay run
 * whose cutoff is not published. Renders nothing while every period is ready.
 */
export function NextPayPeriodReadiness({ companyId, onNavigate, showCompany = false, className }: NextPayPeriodReadinessProps): ReactElement | null {
  const { notify } = useFeedback();
  const [alerts, setAlerts] = useState<PayPeriodReadinessAlert[]>([]);
  const [error, setError] = useState(false);
  const [publishing, setPublishing] = useState<string | null>(null);
  const request = useRef(0);

  const load = useCallback(async (): Promise<void> => {
    const current = ++request.current;
    try {
      const response = await clientInboxApi.payPeriodReadiness(companyId ? { company_id: companyId } : {});
      if (current !== request.current) return;
      setAlerts(response.data);
      setError(false);
    } catch {
      if (current !== request.current) return;
      setAlerts([]);
      setError(true);
    }
  }, [companyId]);

  useEffect(() => {
    if (companyId === null) return;
    void load();
    const reload = (): void => { void load(); };
    window.addEventListener(PAY_PERIOD_READINESS_CHANGED, reload);
    const requests = request;
    return () => {
      requests.current += 1;
      window.removeEventListener(PAY_PERIOD_READINESS_CHANGED, reload);
    };
  }, [companyId, load]);

  const publish = async (alert: PayPeriodReadinessAlert): Promise<void> => {
    if (!alert.pay_period_id) return;
    setPublishing(alert.key);
    try {
      const response = await payPeriodsApi.publishAireCalendar(alert.pay_period_id, alert.company_id);
      const period = formatDateRange(alert.start_date, alert.end_date);
      const delivery = response.aire_payroll_calendar?.publication?.delivery_status;
      if (delivery === 'delivered') {
        notify({ tone: 'success', message: `${alert.source_name} confirmed the cutoff for ${period}.` });
      } else if (delivery === 'failed') {
        notify({ tone: 'error', message: `${alert.source_name} didn't accept the cutoff for ${period}. Open the pay run to see why and send it again.` });
      } else {
        notify({ tone: 'info', message: `Cutoff sent to ${alert.source_name} for ${period}. Waiting for ${alert.source_name} to confirm it.` });
      }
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
      <div role="status" className={`flex flex-wrap items-center justify-between gap-3 rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-700 ${className ?? ''}`}>
        <span>Couldn't check whether the next pay period is ready.</span>
        <Button variant="outline" onClick={() => void load()}>Try again</Button>
      </div>
    );
  }
  if (!alerts.length) return null;

  const missed = alerts.some(alert => alert.state === 'cutoff_missed' || alert.state === 'publication_failed');
  const title = alerts.length === 1 ? 'Next pay period not ready' : `${alerts.length} pay periods not ready`;

  return (
    <section
      aria-label={title}
      className={`rounded-xl border p-4 ${missed ? 'border-danger-200 bg-danger-50' : 'border-warning-200 bg-warning-50'} ${className ?? ''}`}
    >
      <div className="flex items-start gap-3">
        {missed
          ? <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-danger-700" aria-hidden="true" />
          : <CalendarClock className="mt-0.5 h-5 w-5 shrink-0 text-warning-700" aria-hidden="true" />}
        <div className="min-w-0 flex-1">
          <h2 className={`font-semibold ${missed ? 'text-danger-950' : 'text-warning-950'}`}>{title}</h2>
          <p className={`mt-1 text-sm ${missed ? 'text-danger-900' : 'text-warning-900'}`}>
            Each pay run needs to be ready before its time cutoff.
          </p>
          <ul className="mt-3 space-y-3">
            {alerts.map(alert => {
              const period = formatDateRange(alert.start_date, alert.end_date);
              const openPath = alert.pay_period_id ? payRunPath(alert.company_id, alert.pay_period_id, 'work') : null;
              return (
                <li key={alert.key} className="rounded-lg border border-neutral-200 bg-white p-3 sm:p-4">
                  <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
                    <div className="min-w-0">
                      <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
                        <span className="break-words">{showCompany ? `${alert.company_name} · ${period}` : period}</span>
                        <Badge variant={alert.state === 'cutoff_missed' || alert.state === 'publication_failed' ? 'danger' : 'warning'}>{cutoffBadge(alert)}</Badge>
                      </p>
                      <p className="mt-1 text-xs text-neutral-600">
                        {alert.source_name}{alert.pay_date ? ` · Pay date ${formatDate(alert.pay_date)}${alert.dates_provisional && !alert.pay_period_id ? ' (from the pay schedule)' : ''}` : ''}
                      </p>
                      <p className="mt-2 text-sm leading-6 text-neutral-800">{readinessDetail(alert)}</p>
                      {alert.schedule_blocker && (
                        <p className="mt-1 text-sm leading-6 text-danger-800">Check the pay schedule: {alert.schedule_blocker}</p>
                      )}
                      {alert.state === 'needs_publication' && alert.publish_blocker && (
                        <p className="mt-1 text-sm leading-6 text-danger-800">Fix this first: {alert.publish_blocker}</p>
                      )}
                      {alert.state === 'needs_publication' && !alert.connected_payroll_enabled && (
                        <p className="mt-1 text-sm leading-6 text-neutral-700">Connected payroll is paused, so publishing waits until it is turned back on.</p>
                      )}
                    </div>
                    <div className="flex shrink-0 flex-wrap gap-2">
                      {alert.state === 'needs_publication' && alert.can_publish && (
                        <Button loading={publishing === alert.key} loadingLabel="Publishing…" disabled={publishing !== null} onClick={() => void publish(alert)}>
                          Publish cutoff
                        </Button>
                      )}
                      {openPath ? (
                        <Button variant={alert.state === 'needs_publication' && alert.can_publish ? 'outline' : 'primary'} onClick={() => onNavigate(alert, openPath)}>
                          Open pay run
                        </Button>
                      ) : (
                        <Button onClick={() => onNavigate(alert, createPayRunPath(alert))}>Create pay run</Button>
                      )}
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
