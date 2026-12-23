import { useEffect, useState } from 'react';
import { Link } from 'react-router';
import {
  AlertTriangle,
  ArrowRight,
  CalendarClock,
  Clock3,
  RefreshCw,
  Send,
  ShieldCheck,
} from 'lucide-react';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany } from '@/lib/company-write-access';
import { cutoffDistance, lockedBatchCopy, lockScheduleCopy } from '@/lib/aire-payroll-calendar';
import { formatGuamDateTime } from '@/lib/utils';
import { payPeriodsApi } from '@/services/api';
import type { AirePayrollCalendarState, AirePayrollRecord, PayPeriodStatus } from '@/types';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { AireLockTimeControl } from './AireLockTimeControl';

type Props = {
  payPeriodId: number;
  calendar: AirePayrollCalendarState;
  payPeriodStatus?: PayPeriodStatus;
  linkedRecord?: Pick<AirePayrollRecord, 'source_cutoff_at'> | null;
  onRefresh: () => Promise<void> | void;
  /** False when the caller already shows the lock time outside this card. */
  showLockTime?: boolean;
};

const stateLabels: Record<AirePayrollCalendarState['cutoff_state'], string> = {
  manual: 'Manual lock',
  unpublished: 'Not published',
  publishing: 'Publishing',
  publication_failed: 'Sync needs attention',
  schedule_changed: 'Update required',
  scheduled: 'Scheduled',
  upcoming: 'Scheduled',
  due: 'Waiting for hours to lock',
  cutoff_due: 'Waiting for hours to lock',
  finalized: 'Batch finalized',
  batch_verifying: 'Verifying batch',
  batch_verification_failed: 'Verification retrying',
  batch_rejected: 'Batch needs review',
  batch_verified: 'Batch verified',
};

function statusTone(state: AirePayrollCalendarState['cutoff_state']) {
  if (state === 'batch_verified') return 'success' as const;
  if (['publication_failed', 'batch_rejected'].includes(state)) return 'danger' as const;
  if (['schedule_changed', 'due', 'cutoff_due', 'finalized', 'batch_verification_failed'].includes(state)) return 'warning' as const;
  if (['publishing', 'batch_verifying', 'scheduled', 'upcoming'].includes(state)) return 'info' as const;
  return 'default' as const;
}

export function AirePayrollCalendarCard({ payPeriodId, calendar, payPeriodStatus, linkedRecord, onRefresh, showLockTime = true }: Props) {
  const { activeCompany, activeCompanyId } = useCompany();
  const [scopeCompanyId] = useState(activeCompanyId);
  const hasConfigurationAccess = useSelectedCompanyCapability('manage_client_configuration', scopeCompanyId);
  const canManageCalendar = hasConfigurationAccess && canWriteCompany(activeCompany, 'manage_client_configuration');
  const [busy, setBusy] = useState<'publish' | 'retry' | 'refresh' | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [now, setNow] = useState(() => new Date());
  const manualLock = calendar.lock_mode === 'manual';
  // Nothing was ever scheduled for this completed payroll and nothing can be now,
  // so its hours come from the linked record. Any publication keeps its real state.
  const historicalRecord = payPeriodStatus === 'committed' && Boolean(linkedRecord) && !calendar.finalized_batch;
  const recordedWithoutSchedule = historicalRecord && !calendar.publication && !calendar.can_publish;
  const distance = manualLock || recordedWithoutSchedule ? null : cutoffDistance(calendar.cutoff_at, now);
  const cutoffPassed = !manualLock && calendar.cutoff_at
    ? new Date(calendar.cutoff_at).getTime() <= now.getTime()
    : false;
  const batch = calendar.finalized_batch;
  const batchCopy = lockedBatchCopy(batch);

  useEffect(() => {
    const timer = window.setInterval(() => setNow(new Date()), 60_000);
    return () => window.clearInterval(timer);
  }, []);

  const run = async (action: 'publish' | 'retry' | 'refresh') => {
    if (action !== 'refresh' && !canManageCalendar) return;
    if (action === 'publish' && (!calendar.can_publish || cutoffPassed)) return;
    if (action === 'retry' && !calendar.can_retry) return;
    setBusy(action);
    setError(null);
    try {
      if (action === 'publish') await payPeriodsApi.publishAireCalendar(payPeriodId);
      if (action === 'refresh') await payPeriodsApi.refreshAireCalendar(payPeriodId);
      if (action === 'retry') await payPeriodsApi.retryAireCalendarDelivery(payPeriodId);
      await onRefresh();
    } catch (caught) {
      setError(caught instanceof Error ? caught.message : 'Could not update the time tracking payroll calendar');
    } finally {
      setBusy(null);
    }
  };

  const primaryAction = calendar.needs_revision ? 'Update time tracking schedule' : 'Publish cutoff to time tracking';
  const transitionInProgress = calendar.cutoff_state === 'publishing' || calendar.cutoff_state === 'batch_verifying';
  const scheduleSetupNeeded = [
    'pay_schedule_not_effective',
    'pay_schedule_confirmation_required',
    'cutoff_rule_invalid',
    'workweek_confirmation_required',
  ].includes(calendar.eligibility_code || '');

  if (calendar.connected_payroll?.enabled === false) return <Card><CardContent className="p-4">
    <p role="status" className="font-semibold">Connected payroll is paused</p>
    <p className="mt-2 text-sm">Calendar delivery and automatic locking are on hold. You can continue manual payroll.</p>
    <Button className="mt-3" disabled>Publish to time tracking</Button>
  </CardContent></Card>;

  return (
    <Card className="overflow-hidden border-primary-200 bg-white">
      <CardContent className="p-0">
        <div className="flex flex-col gap-4 border-b border-primary-100 px-4 py-4 lg:flex-row lg:items-start lg:justify-between">
          <div className="flex max-w-3xl items-start gap-4">
            <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-primary-100 text-primary-800">
              <CalendarClock className="h-5 w-5" aria-hidden="true" />
            </div>
            <div>
              <div className="flex flex-wrap items-center gap-2">
                <h3 className="font-display text-base font-bold text-neutral-950">Time tracking cutoff</h3>
                {recordedWithoutSchedule
                  ? <Badge variant="default">Recorded with payroll</Badge>
                  : <Badge variant={statusTone(calendar.cutoff_state)}>{stateLabels[calendar.cutoff_state]}</Badge>}
                {calendar.publication && <Badge variant="default">Schedule v{calendar.publication.schedule_version}</Badge>}
              </div>
              <p className="mt-2 text-sm leading-6 text-neutral-600">
                {recordedWithoutSchedule
                  ? 'No cutoff was scheduled; hours come from the linked time record. Held time stays separate.'
                  : <><span>{lockScheduleCopy(calendar, Boolean(batch) || calendar.cutoff_state === 'finalized')}</span>{manualLock && !batch ? '. Approved hours stay editable until you choose Lock.' : '. Held time stays separate.'}</>}
              </p>
            </div>
          </div>

          <div className="flex flex-wrap gap-2 lg:justify-end">
            <Button className="max-sm:min-h-[44px]" type="button" variant="outline" size="sm" onClick={() => void run('refresh')} disabled={busy !== null}>
              <RefreshCw className={`mr-2 h-4 w-4 ${busy === 'refresh' ? 'animate-spin' : ''}`} />
              Refresh
            </Button>
            {canManageCalendar && calendar.can_retry && (
              <Button className="max-sm:min-h-[44px]" type="button" variant="outline" size="sm" onClick={() => void run('retry')} disabled={busy !== null}>
                <RefreshCw className="mr-2 h-4 w-4" />
                {busy === 'retry' ? 'Retrying…' : 'Retry sync'}
              </Button>
            )}
            {canManageCalendar && !cutoffPassed && calendar.can_publish && calendar.needs_revision && (
              <Button className="max-sm:min-h-[44px]" type="button" size="sm" onClick={() => void run('publish')} disabled={busy !== null}>
                <Send className="mr-2 h-4 w-4" />
                {busy === 'publish' ? 'Publishing…' : primaryAction}
              </Button>
            )}
          </div>
        </div>

        {showLockTime && !recordedWithoutSchedule && (!batch || calendar.lock_reopen) && (
          <AireLockTimeControl payPeriodId={payPeriodId} calendar={calendar} companyId={scopeCompanyId} now={now} onChanged={onRefresh} />
        )}

        {!manualLock && !recordedWithoutSchedule && ['due', 'cutoff_due'].includes(calendar.cutoff_state) && <div role="status" className="border-t border-warning-200 bg-warning-50 px-4 py-4 text-sm text-warning-900">
          <p className="font-semibold">Cutoff reached — waiting for time tracking to lock the hours</p>
          {calendar.cutoff_at && <p className="mt-1">Waiting since {formatGuamDateTime(calendar.cutoff_at)} ({Math.max(0, Math.floor((now.getTime() - new Date(calendar.cutoff_at).getTime()) / 60000))} minutes).</p>}
          {calendar.publication?.next_delivery_attempt_at && <p className="mt-1">Next retry: {formatGuamDateTime(calendar.publication.next_delivery_attempt_at)}</p>}
          <p className="mt-1">Refresh to check for locked hours. If the connection needs attention, an authorized operator can retry it.</p>
        </div>}
        <details className="group"><summary className="cursor-pointer px-4 py-3 text-sm font-semibold text-primary-800">Cutoff and connection details</summary>
        <div className="grid divide-y divide-primary-100 sm:grid-cols-3 sm:divide-x sm:divide-y-0" aria-live="polite">
          <div className="px-6 py-4">
            <p className="text-xs font-semibold text-neutral-600">Cutoff</p>
            <p className="mt-2 font-semibold text-neutral-950">
              {recordedWithoutSchedule && linkedRecord?.source_cutoff_at
                ? formatGuamDateTime(linkedRecord.source_cutoff_at)
                : manualLock ? 'Manual Lock' : calendar.cutoff_at ? formatGuamDateTime(calendar.cutoff_at) : 'Not available'}
            </p>
            {distance && <p className="mt-2 text-xs text-neutral-500">{distance}</p>}
          </div>
          <div className="px-6 py-4">
            <p className="text-xs font-semibold text-neutral-600">Time tracking delivery</p>
            <p className="mt-2 font-semibold text-neutral-950">
              {recordedWithoutSchedule ? 'Not used for this payroll' : calendar.publication?.delivery_status === 'delivered'
                ? 'Schedule received'
                : calendar.publication?.delivery_status === 'failed'
                  // A reopen that can never be sent again is failed with no retry offered.
                  ? calendar.can_retry ? 'Retry required' : 'Stopped'
                  : calendar.publication ? 'Waiting for delivery' : 'Not sent'}
            </p>
            <p className="mt-2 text-xs text-neutral-500">{calendar.source_name}</p>
          </div>
          <div className="px-6 py-4">
            <p className="text-xs font-semibold text-neutral-600">Locked batch</p>
            <p className="mt-2 font-semibold text-neutral-950">{recordedWithoutSchedule ? 'Linked time record' : batchCopy.headline}</p>
            <p className="mt-2 text-xs text-neutral-500">{recordedWithoutSchedule ? 'This payroll\'s hours come from its linked record, not a scheduled batch.' : batchCopy.detail}</p>
          </div>
        </div>

        </details>

        {!calendar.eligible && calendar.eligibility_error && historicalRecord && (
          <div className="flex items-start gap-4 border-t border-neutral-200 bg-neutral-50 px-6 py-4 text-sm text-neutral-700" role="status">
            <Clock3 className="h-4 w-4 shrink-0" aria-hidden="true" />
            <div className="min-w-0 flex-1">
              <p className="font-semibold text-neutral-950">Time tracking scheduling does not apply to this completed payroll</p>
              <p className="mt-2 leading-6">{calendar.eligibility_error}</p>
            </div>
          </div>
        )}

        {!calendar.eligible && calendar.eligibility_error && !historicalRecord && (
          <div className="flex items-start gap-4 border-t border-warning-200 bg-warning-50 px-6 py-4 text-sm text-warning-950" role="status">
            <Clock3 className="h-4 w-4 shrink-0" aria-hidden="true" />
            <div className="min-w-0 flex-1">
              <p className="font-semibold">This run is not ready for time tracking scheduling</p>
              <p className="mt-2 leading-6 text-warning-800">{calendar.eligibility_error}</p>
              {scheduleSetupNeeded && (
                <Link
                  to="/pay-schedule-settings"
                  className="mt-3 inline-flex min-h-9 items-center gap-2 rounded-full border border-warning-300 bg-white px-4 py-2 text-xs font-semibold text-warning-950 transition-colors hover:bg-warning-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-warning-400 focus-visible:ring-offset-2"
                >
                  Open pay schedule and workweek
                  <ArrowRight className="h-3.5 w-3.5" aria-hidden="true" />
                </Link>
              )}
            </div>
          </div>
        )}

        {calendar.eligible && !cutoffPassed && calendar.cutoff_state === 'unpublished' && (
          <div className="flex flex-col gap-4 border-t border-primary-200 bg-primary-50/80 px-6 py-5 sm:flex-row sm:items-center sm:justify-between" role="status">
            <div className="max-w-3xl">
              <p className="font-semibold text-primary-950">Next: publish this {manualLock ? 'period' : 'cutoff'} to time tracking</p>
              <p className="mt-1 text-sm leading-6 text-primary-800">
                {manualLock ? 'This sends the period to time tracking. You can then choose Lock here when the approved hours are ready.' : `This sends the pay-period dates and cutoff to time tracking so it can lock time automatically at ${calendar.cutoff_at ? formatGuamDateTime(calendar.cutoff_at) : 'the scheduled cutoff'}.`} It does not lock hours now or run payroll.
              </p>
            </div>
            {canManageCalendar && calendar.can_publish ? (
              <Button type="button" size="sm" onClick={() => void run('publish')} disabled={busy !== null} className="max-sm:min-h-[44px] shrink-0">
                <Send className="mr-2 h-4 w-4" />
                {busy === 'publish' ? 'Publishing…' : 'Publish cutoff to time tracking'}
              </Button>
            ) : (
              <p className="shrink-0 text-xs font-semibold text-primary-800">An authorized operator can publish this cutoff.</p>
            )}
          </div>
        )}

        {(error || calendar.publication?.last_error || batch?.last_error) && (
          <div className="flex items-start gap-4 border-t border-danger-200 bg-danger-50 px-6 py-4 text-sm text-danger-800" role="alert">
            <AlertTriangle className="h-4 w-4 shrink-0" aria-hidden="true" />
            <div><p className="font-semibold">Time tracking connection needs attention</p><p className="mt-2 break-words leading-6 text-danger-800">{error || batch?.last_error || calendar.publication?.last_error}</p></div>
          </div>
        )}

        <div className="flex items-start gap-2 border-t border-primary-100 bg-white/70 px-6 py-4 text-xs leading-5 text-neutral-500">
          <ShieldCheck className="h-4 w-4 shrink-0 text-primary-700" aria-hidden="true" />
          <p>{transitionInProgress ? 'Cornerstone is waiting for the integration worker. The status updates automatically while this page is open.' : 'Scheduling and finalization do not import hours, calculate payroll, issue checks, or mark anyone paid.'}</p>
        </div>
      </CardContent>
    </Card>
  );
}
