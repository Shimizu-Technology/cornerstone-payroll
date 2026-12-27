import { useCallback, useEffect, useRef, useState } from 'react';
import { Link, useLocation } from 'react-router';
import { ArrowRight, CheckCircle2, RefreshCw } from 'lucide-react';
import { WhosWorkingBoard } from '@/components/timekeeping/WhosWorkingBoard';
import { ClockOutDialog } from '@/components/timekeeping/ClockOutDialog';
import { ActionFeedback, useFeedbackState } from '@/components/ui/action-feedback';
import { breakRulesFrom, clockOutSavedMessage, supervisorClockOut, type ClockOutApi, type ClockOutTarget } from '@/services/timekeeping-supervisor-clock-out';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button, ButtonLink } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { subscribeTimekeepingLiveChange } from '@/lib/timekeeping-live-refresh';
import { ApiError } from '@/services/api';
import {
  formatProjectedOvertimeHours,
  getProjectedOvertimeHours,
  staffTimekeepingTodayApi,
  supervisorTimekeepingTodayApi,
  type TimekeepingTodayApi,
  type TimekeepingTodayPayload,
  type TodayAttentionSeverity,
} from '@/services/timekeeping-today';

export const TODAY_REFRESH_MS = 15_000;
export const TODAY_ATTENTION_REFRESH_MIN_MS = 60_000;

const SEVERITY_BADGE: Record<TodayAttentionSeverity, { label: string; variant: 'danger' | 'warning' | 'info' }> = {
  critical: { label: 'Urgent', variant: 'danger' },
  warning: { label: 'Needs review', variant: 'warning' },
  info: { label: 'Active', variant: 'info' },
};

function errorCode(err: unknown): string | null {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return null;
  const code = (err.data as Record<string, unknown>).code;
  return typeof code === 'string' ? code : null;
}

function isModuleSwitchedOff(err: unknown): boolean {
  return err instanceof ApiError && err.status === 404 && errorCode(err) === 'module_switched_off';
}

function accessMessage(err: unknown): string {
  const code = errorCode(err);
  if (code === 'today_unauthorized' || code === 'review_unauthorized') {
    return 'You are not authorized to view Today attention for this company.';
  }
  return err instanceof Error ? err.message : 'Unable to load Today attention.';
}

interface TimekeepingTodayProps {
  audience?: 'staff' | 'supervisor';
  todayApi?: TimekeepingTodayApi;
  pollIntervalMs?: number;
  attentionRefreshMinIntervalMs?: number;
  /** Lets this reviewer clock out someone who forgot, from their name on Who's working. Supervisors get it. */
  clockOut?: ClockOutApi;
}

export default function TimekeepingToday({
  audience = 'staff',
  todayApi = audience === 'supervisor' ? supervisorTimekeepingTodayApi : staffTimekeepingTodayApi,
  pollIntervalMs = TODAY_REFRESH_MS,
  attentionRefreshMinIntervalMs = TODAY_ATTENTION_REFRESH_MIN_MS,
  clockOut = audience === 'supervisor' ? supervisorClockOut : undefined,
}: TimekeepingTodayProps = {}) {
  const [clockOutTarget, setClockOutTarget] = useState<ClockOutTarget | null>(null);
  const [clockOutFeedback, setClockOutFeedback, clockOutAttempt] = useFeedbackState('');
  const clockOutReturnRef = useRef<HTMLElement | null>(null);
  const { hash, key: locationKey } = useLocation();
  const [data, setData] = useState<TimekeepingTodayPayload | null>(null);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [switchedOff, setSwitchedOff] = useState(false);
  const [attentionError, setAttentionError] = useState('');
  const [whosWorkingError, setWhosWorkingError] = useState('');
  const todaySeqRef = useRef(0);
  const whosWorkingSeqRef = useRef(0);
  const lastFullRefreshAtRef = useRef(0);

  const load = useCallback(async (quiet = false) => {
    const seq = ++todaySeqRef.current;
    if (quiet) {
      setRefreshing(true);
    } else {
      setLoading(true);
    }
    try {
      const next = await todayApi.getToday();
      if (seq !== todaySeqRef.current) return;
      whosWorkingSeqRef.current += 1;
      lastFullRefreshAtRef.current = Date.now();
      setData(next);
      setSwitchedOff(false);
      setAttentionError('');
      setWhosWorkingError('');
    } catch (err) {
      if (seq !== todaySeqRef.current) return;
      if (isModuleSwitchedOff(err)) {
        whosWorkingSeqRef.current += 1;
        setSwitchedOff(true);
        setData(null);
        setAttentionError('');
        setWhosWorkingError('');
      } else {
        setSwitchedOff(false);
        if (!quiet) {
          setData(null);
          setWhosWorkingError('');
        }
        setAttentionError(accessMessage(err));
      }
    } finally {
      if (seq === todaySeqRef.current) {
        setLoading(false);
        setRefreshing(false);
      }
    }
  }, [todayApi]);

  const refreshWhosWorking = useCallback(async () => {
    const seq = ++whosWorkingSeqRef.current;
    try {
      const nextWhosWorking = await todayApi.getWhosWorking();
      if (seq !== whosWorkingSeqRef.current) return;
      setData((prev) => (prev ? { ...prev, whos_working: nextWhosWorking } : prev));
      setSwitchedOff(false);
      setWhosWorkingError('');
    } catch (err) {
      if (seq !== whosWorkingSeqRef.current) return;
      if (isModuleSwitchedOff(err)) {
        setSwitchedOff(true);
        setData(null);
        setAttentionError('');
        setWhosWorkingError('');
      } else {
        setSwitchedOff(false);
        setWhosWorkingError(accessMessage(err));
      }
    }
  }, [todayApi]);

  useEffect(() => {
    void load(false);

    const timer = window.setInterval(() => {
      if (document.visibilityState === 'visible') {
        void refreshWhosWorking();
      }
    }, pollIntervalMs);

    const onVisibilityChange = () => {
      if (document.visibilityState === 'visible') {
        if (Date.now() - lastFullRefreshAtRef.current >= attentionRefreshMinIntervalMs) {
          void load(true);
        } else {
          void refreshWhosWorking();
        }
      }
    };
    document.addEventListener('visibilitychange', onVisibilityChange);
    const unsubscribeLive = subscribeTimekeepingLiveChange(() => {
      void refreshWhosWorking();
    });

    return () => {
      window.clearInterval(timer);
      document.removeEventListener('visibilitychange', onVisibilityChange);
      unsubscribeLive();
    };
  }, [attentionRefreshMinIntervalMs, load, pollIntervalMs, refreshWhosWorking]);

  // "View Who's Working" links to this page's own board (#whos-working); bring it into view.
  const loaded = data !== null;
  useEffect(() => {
    if (!loaded || hash !== '#whos-working') return;
    document.getElementById('whos-working')?.scrollIntoView?.({ block: 'start' });
  }, [hash, loaded, locationKey]);

  if (loading && !data) {
    return (
      <div className={audience === 'staff' ? 'p-6 text-sm text-neutral-600' : 'text-sm text-neutral-600'} role="status">
        Loading Today attention and Who&apos;s Working…
      </div>
    );
  }

  if (switchedOff) {
    return (
      <div className={audience === 'staff' ? 'p-6' : ''}>
        <Alert tone="warning">Phone clock is switched off for this company.</Alert>
      </div>
    );
  }

  if (!data) {
    return (
      <div className={audience === 'staff' ? 'p-6' : ''}>
        <Alert tone="error">{attentionError || whosWorkingError || 'Unable to load Today attention.'}</Alert>
      </div>
    );
  }

  // People simply being clocked in is the board's news, not a problem: an "info" row stays in Checked areas.
  const needsAttention = data.attention_items.filter((item) => item.severity !== 'info');

  return (
    <div className={audience === 'staff' ? 'space-y-6 p-4 sm:p-6' : 'space-y-6'}>
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0">
          <h1 className="text-2xl font-semibold text-neutral-950">Today &amp; Who&apos;s Working</h1>
          <p className="mt-1 text-sm text-neutral-600">Who&apos;s in right now, then what needs you.</p>
        </div>
        <Button
          type="button"
          variant="outline"
          className="shrink-0"
          disabled={refreshing}
          onClick={() => void load(true)}
        >
          <RefreshCw className={`mr-1.5 h-4 w-4 ${refreshing ? 'animate-spin motion-reduce:animate-none' : ''}`} aria-hidden="true" />
          Refresh
        </Button>
      </div>

      {!data.review_groups_assigned && (
        <Alert tone="info">
          You are not assigned to a timekeeping review group for this company yet. Team shift queues and Who&apos;s Working appear once a review group is assigned.
        </Alert>
      )}

      <WhosWorkingBoard
        data={data.whos_working}
        staleNote={whosWorkingError && <p role="status" className="mt-1 text-sm text-warning-800">{whosWorkingError}</p>}
        onClockOut={clockOut ? (row) => {
          clockOutReturnRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
          setClockOutFeedback('');
          setClockOutTarget({
            employeeId: row.employee_id, name: row.full_name, shiftId: row.shift_id, clockedInAt: row.clocked_in_at,
            openBreak: row.on_break_since && row.break_type ? { type: row.break_type, label: row.break_type_label, startedAt: row.on_break_since } : null,
            breakRules: breakRulesFrom(data.whos_working),
          });
        } : undefined}
      />
      {clockOut && (
        <>
          <ActionFeedback tone="success" message={clockOutFeedback} retryKey={clockOutAttempt} withdrawOnClear />
          <ClockOutDialog
            target={clockOutTarget}
            clockOut={clockOut}
            returnFocusRef={clockOutReturnRef}
            onClose={() => setClockOutTarget(null)}
            onDone={(result, target) => {
              setClockOutTarget(null);
              setClockOutFeedback(clockOutSavedMessage(result, target));
              void load(true);
            }}
          />
        </>
      )}

      {attentionError && <Alert tone="error">{attentionError}</Alert>}

      <Card data-testid="today-attention">
        <CardHeader>
          <div className="flex flex-wrap items-center justify-between gap-2">
            <CardTitle as="h2">Needs your attention</CardTitle>
            <Badge variant={needsAttention.length > 0 ? 'warning' : 'success'}>
              {needsAttention.length === 0
                ? 'All clear'
                : `${needsAttention.length} ${needsAttention.length === 1 ? 'area' : 'areas'}`}
            </Badge>
          </div>
        </CardHeader>
        <CardContent>
          {needsAttention.length === 0 ? (
            <div className="flex items-center gap-2 rounded-lg border border-neutral-200 bg-neutral-50 px-4 py-3 text-sm text-neutral-700">
              <CheckCircle2 className="h-4 w-4 shrink-0 text-success-600" aria-hidden="true" />
              <span>Nothing needs your attention right now.</span>
            </div>
          ) : (
            <ul className="divide-y divide-neutral-200" aria-label="Today attention items">
              {needsAttention.map((item) => {
                const badge = SEVERITY_BADGE[item.severity];
                const projectedOtHours = getProjectedOvertimeHours(item);
                return (
                  <li
                    key={item.category}
                    className="flex flex-col gap-3 py-3 text-sm first:pt-0 last:pb-0 sm:flex-row sm:items-center sm:justify-between"
                  >
                    <div className="min-w-0 space-y-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="font-semibold text-neutral-950">{item.title}</span>
                        <Badge variant={badge.variant}>{badge.label}</Badge>
                        <span className="rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-semibold tabular-nums text-neutral-800">
                          {item.count}
                        </span>
                        {projectedOtHours !== null && projectedOtHours > 0 && (
                          <span
                            className="rounded-full bg-warning-50 px-2 py-0.5 text-xs font-semibold tabular-nums text-warning-900 ring-1 ring-inset ring-warning-200"
                            data-testid="today-projected-overtime-hours"
                          >
                            {formatProjectedOvertimeHours(projectedOtHours)} projected OT
                          </span>
                        )}
                      </div>
                      <p className="text-neutral-600">{item.summary}</p>
                    </div>
                    {/* One width for every row, so the buttons line up whatever their label says. */}
                    <ButtonLink
                      to={item.review_path}
                      variant="outline"
                      className="w-full shrink-0 sm:w-52"
                      data-testid="today-attention-action"
                    >
                      <span>{item.review_label}</span>
                      <ArrowRight className="ml-1.5 h-4 w-4 shrink-0" aria-hidden="true" />
                    </ButtonLink>
                  </li>
                );
              })}
            </ul>
          )}
        </CardContent>
      </Card>

      {data.categories.length > 0 && (
        <section aria-labelledby="today-checked-areas">
          <h2 id="today-checked-areas" className="mb-2 text-sm font-semibold text-neutral-900">Checked areas</h2>
          <div className="grid grid-cols-1 gap-2 sm:grid-cols-2 lg:grid-cols-3">
            {data.categories.map((cat) => {
              const catProjectedOtHours = getProjectedOvertimeHours(cat);
              return (
                <Link
                  key={cat.category}
                  to={cat.review_path}
                  data-testid="today-area-tile"
                  className="flex min-h-12 items-center justify-between gap-2 rounded-xl border border-neutral-200 bg-white px-3.5 py-2 text-sm transition-colors hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2"
                >
                  <span className="min-w-0 font-medium text-neutral-800">{cat.title}</span>
                  <span className="flex shrink-0 items-center gap-1.5">
                    {catProjectedOtHours !== null && catProjectedOtHours > 0 && (
                      <span className="rounded-full bg-warning-50 px-2 py-0.5 text-xs font-semibold tabular-nums text-warning-900 ring-1 ring-inset ring-warning-200">
                        {formatProjectedOvertimeHours(catProjectedOtHours)} OT
                      </span>
                    )}
                    <span className="rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-semibold tabular-nums text-neutral-700">
                      {cat.count}
                    </span>
                  </span>
                </Link>
              );
            })}
          </div>
        </section>
      )}
    </div>
  );
}
