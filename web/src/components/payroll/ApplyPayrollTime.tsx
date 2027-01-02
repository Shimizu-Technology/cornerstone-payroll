import { useEffect, useRef, useState } from 'react';
import { CheckCircle2, CircleAlert, Clock3, Download } from 'lucide-react';
import { ApiError } from '@/services/api';
import { notifyPayrollSourceFreshness } from '@/lib/payroll-source-freshness-event';
import {
  nativeTimePayApi,
  newNativeTimePayKey,
  type NativeTimePayAvailability,
  type NativeTimePayBlocker,
  type NativeTimePayOutcome,
} from '@/services/native-time-pay';

interface ApplyPayrollTimeProps {
  payPeriodId: number;
  manifestDigest: string | null;
  pendingDayCount: number;
  heldDayCount: number;
  hasStagedChanges?: boolean;
  // The preview above is loading or refreshing; its digest is not final yet.
  previewBusy?: boolean;
  // Why the old clock's hours aren't ready, when this payroll needs them for overtime.
  oldClockMessage?: string | null;
  // Told when an apply starts and when it, and the reload after it, finish.
  onApplyingChange?: (applying: boolean) => void;
  onApplied?: () => void | Promise<unknown>;
}

type Feedback =
  | { tone: 'success'; text: string }
  | { tone: 'error'; text: string; blockers: NativeTimePayBlocker[] };

const OUTCOME_LABELS: Record<NativeTimePayOutcome, string> = {
  applied: 'Applied',
  unchanged: 'No change',
  kept_saved_hours: 'Kept saved hours',
  skipped_excluded: 'Left out of this run',
  skipped_not_on_final_run: 'Not on this final payroll',
  removed: 'Hours removed',
};

function formatDate(iso: string): string {
  const [year, month, day] = iso.split('-').map(Number);
  return new Date(Date.UTC(year, month - 1, day)).toLocaleDateString('en-US', {
    month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC',
  });
}

function formatAppliedAt(iso: string): string {
  return new Date(iso).toLocaleString('en-US', {
    month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZone: 'Pacific/Guam',
  });
}

function blockersFrom(error: ApiError): NativeTimePayBlocker[] {
  const details = (error.data as { details?: { blockers?: NativeTimePayBlocker[] } } | undefined)?.details;
  return Array.isArray(details?.blockers) ? details.blockers : [];
}

function disabledReason(
  availability: NativeTimePayAvailability | null,
  manifestDigest: string | null,
  pendingDayCount: number,
  heldDayCount: number,
  hasStagedChanges: boolean,
  previewBusy: boolean,
  oldClockMessage: string | null,
): string | null {
  if (!availability) return null;
  if (!availability.enabled) return availability.message ?? 'Payroll time cannot be applied to this payroll.';
  if (previewBusy) return 'Refreshing the Payroll time preview. Apply once it finishes.';
  if (hasStagedChanges) return 'Calculate or discard your unsaved worksheet changes before applying Payroll time.';
  if (!manifestDigest) return 'Load the Payroll time preview first.';
  if (oldClockMessage) return oldClockMessage;
  if (pendingDayCount > 0) return 'Some approved days are not on the worksheet yet. Select Refresh preview first.';
  if (heldDayCount > 0) return 'Some time is not approved yet. Approve or correct it in Time review first.';
  return null;
}

// Applies the reviewed Payroll time preview to this payable run (p2.11).
// Rendered only for a company with dated authorization to pay Payroll time.
export function ApplyPayrollTime({
  payPeriodId,
  manifestDigest,
  pendingDayCount,
  heldDayCount,
  hasStagedChanges = false,
  previewBusy = false,
  oldClockMessage = null,
  onApplyingChange,
  onApplied,
}: ApplyPayrollTimeProps) {
  const [availability, setAvailability] = useState<NativeTimePayAvailability | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [applying, setApplying] = useState(false);
  const [feedback, setFeedback] = useState<Feedback | null>(null);
  const inFlight = useRef(false);
  // Latest pay period and the newest status request; older answers are dropped.
  const activePayPeriod = useRef(payPeriodId);
  const statusRequest = useRef(0);

  useEffect(() => {
    activePayPeriod.current = payPeriodId;
    const requestId = ++statusRequest.current;
    const controller = new AbortController();
    setAvailability(null);
    setFeedback(null);
    setLoadError(null);
    nativeTimePayApi.getAvailability(payPeriodId, controller.signal).then(
      (status) => {
        if (requestId === statusRequest.current) setAvailability(status);
      },
      (err: unknown) => {
        if (controller.signal.aborted || requestId !== statusRequest.current) return;
        setLoadError(err instanceof Error ? err.message : 'Unable to load Payroll time status.');
      },
    );
    return () => controller.abort();
  }, [payPeriodId]);

  const blockedBy = disabledReason(availability, manifestDigest, pendingDayCount, heldDayCount, hasStagedChanges, previewBusy, oldClockMessage);
  const canApply = !applying && availability?.enabled === true && blockedBy === null && manifestDigest !== null;

  const handleApply = async () => {
    if (!canApply || !manifestDigest || inFlight.current) return;
    const appliedPeriod = payPeriodId;
    const isCurrent = () => activePayPeriod.current === appliedPeriod;
    inFlight.current = true;
    setApplying(true);
    onApplyingChange?.(true);
    setFeedback(null);
    try {
      const response = await nativeTimePayApi.apply(appliedPeriod, manifestDigest, newNativeTimePayKey());
      if (!isCurrent()) return;
      statusRequest.current += 1;
      setAvailability(response.native_time_pay);
      const { employee_count: workers, day_count: days } = response.application;
      let text: string;
      if (response.replayed) {
        text = 'Payroll time was already applied. Nothing changed.';
      } else if (workers === 0) {
        text = 'Payroll time was recorded, but no worker has approved time to pay on this payroll. Check Time review for approved days.';
      } else {
        text = `Payroll time applied for ${workers} ${workers === 1 ? 'worker' : 'workers'} (${days} ${days === 1 ? 'day' : 'days'}). Calculate payroll before approval.`;
      }
      setFeedback({ tone: 'success', text });
      notifyPayrollSourceFreshness();
      await onApplied?.();
    } catch (err) {
      if (!isCurrent()) return;
      const error = err instanceof ApiError ? err : null;
      setFeedback({
        tone: 'error',
        text: err instanceof Error ? err.message : 'Payroll time was not applied.',
        blockers: error ? blockersFrom(error) : [],
      });
    } finally {
      inFlight.current = false;
      setApplying(false);
      onApplyingChange?.(false);
    }
  };

  const latest = availability?.latest_application ?? null;
  const authorization = availability?.authorization;

  return (
    <section className="border-b border-indigo-200/80 bg-white/70 p-4" aria-label="Apply Payroll time">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0 space-y-1">
          <h4 className="text-sm font-semibold text-neutral-900">Apply Payroll time to this payroll</h4>
          <p className="min-h-[2.25rem] text-xs text-neutral-600">
            {authorization
              ? `Payroll time is authorized to pay from ${formatDate(authorization.starts_on)}${authorization.ends_on ? ` to ${formatDate(authorization.ends_on)}` : ''}. Applying writes the approved hours above to the worksheet. Other hours sources stay available.`
              : 'Checking whether Payroll time can pay this payroll...'}
          </p>
        </div>
        <div className="flex shrink-0 flex-nowrap items-center gap-2">
          <button
            type="button"
            onClick={() => void handleApply()}
            disabled={!canApply}
            aria-busy={applying}
            className="inline-flex min-h-11 w-44 shrink-0 sm:min-h-10 sm:pointer-coarse:min-h-11 items-center justify-center gap-1.5 whitespace-nowrap rounded-lg bg-indigo-700 px-3 py-1.5 text-xs font-semibold text-white transition-colors hover:bg-indigo-800 disabled:cursor-not-allowed disabled:opacity-50"
          >
            {applying ? <Clock3 className="h-3.5 w-3.5" aria-hidden="true" /> : <Download className="h-3.5 w-3.5" aria-hidden="true" />}
            Apply Payroll time
          </button>
        </div>
      </div>

      <div className="mt-3 max-h-56 min-h-[2.75rem] overflow-y-auto" role="status" aria-live="polite" data-testid="apply-payroll-time-feedback">
        {loadError && (
          <p className="flex items-start gap-1.5 text-xs text-danger-800">
            <CircleAlert className="mt-0.5 h-3.5 w-3.5 shrink-0" aria-hidden="true" />
            {loadError}
          </p>
        )}
        {!loadError && applying && <p className="text-xs text-neutral-600">Applying Payroll time...</p>}
        {!loadError && !applying && feedback?.tone === 'success' && (
          <p className="flex items-start gap-1.5 text-xs text-success-800">
            <CheckCircle2 className="mt-0.5 h-3.5 w-3.5 shrink-0" aria-hidden="true" />
            {feedback.text}
          </p>
        )}
        {!loadError && !applying && feedback?.tone === 'error' && (
          <div className="rounded-lg border border-danger-200 bg-danger-50 p-2.5 text-xs text-danger-800">
            <p className="flex items-start gap-1.5 font-medium">
              <CircleAlert className="mt-0.5 h-3.5 w-3.5 shrink-0" aria-hidden="true" />
              {feedback.text}
            </p>
            {feedback.blockers.length > 0 && (
              <ul className="mt-1.5 list-disc space-y-0.5 pl-6">
                {feedback.blockers.map((blocker, index) => (
                  <li key={`${blocker.employee_id ?? 'run'}-${blocker.code}-${index}`}>{blocker.message}</li>
                ))}
              </ul>
            )}
          </div>
        )}
        {!loadError && !applying && !feedback && blockedBy && (
          <p className="text-xs text-warning-900">{blockedBy}</p>
        )}
      </div>

      {latest && (
        <div className="mt-2 rounded-lg border border-neutral-200 bg-white p-3" data-testid="payroll-time-evidence">
          <p className="text-xs text-neutral-700">
            <strong>Last applied</strong> {formatAppliedAt(latest.applied_at)}
            {latest.applied_by_name ? ` by ${latest.applied_by_name}` : ''}
            {' · '}Manifest{' '}
            <code className="rounded bg-neutral-100 px-1 py-0.5 font-mono text-[11px]">{latest.manifest_digest.slice(0, 12)}</code>
            {' · '}
            {latest.employee_count} {latest.employee_count === 1 ? 'worker' : 'workers'}, {latest.day_count} {latest.day_count === 1 ? 'day' : 'days'}
          </p>
          {manifestDigest && manifestDigest !== latest.manifest_digest && (
            <p className="mt-1 text-xs text-warning-900">
              The preview has changed since Payroll time was last applied. Review it and apply again to update the worksheet.
            </p>
          )}
          <ul className="mt-2 divide-y divide-neutral-100 text-xs">
            {latest.lines.map((line) => (
              <li key={line.employee_id} className="flex flex-nowrap items-center justify-between gap-3 py-1">
                <span className="min-w-0 truncate text-neutral-900">{line.employee_name}</span>
                <span className="shrink-0 tabular-nums text-neutral-600">
                  {OUTCOME_LABELS[line.outcome] ?? line.outcome}
                  {(line.outcome === 'applied' || line.outcome === 'unchanged') &&
                    ` · ${Number(line.regular_hours ?? 0).toFixed(2)}h regular · ${Number(line.overtime_hours ?? 0).toFixed(2)}h OT`}
                </span>
              </li>
            ))}
          </ul>
        </div>
      )}
    </section>
  );
}
