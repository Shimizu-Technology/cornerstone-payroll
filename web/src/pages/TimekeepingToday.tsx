import { useCallback, useEffect, useRef, useState } from 'react';
import { Link } from 'react-router';
import { ArrowRight, CheckCircle2, RefreshCw } from 'lucide-react';
import { WhosWorkingBoard } from '@/components/timekeeping/WhosWorkingBoard';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { subscribeTimekeepingLiveChange } from '@/lib/timekeeping-live-refresh';
import { ApiError } from '@/services/api';
import { formatGuamTime } from '@/services/timekeeping-schedule';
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
}

export default function TimekeepingToday({
  audience = 'staff',
  todayApi = audience === 'supervisor' ? supervisorTimekeepingTodayApi : staffTimekeepingTodayApi,
  pollIntervalMs = TODAY_REFRESH_MS,
  attentionRefreshMinIntervalMs = TODAY_ATTENTION_REFRESH_MIN_MS,
}: TimekeepingTodayProps = {}) {
  const [data, setData] = useState<TimekeepingTodayPayload | null>(null);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [whosWorkingRefreshing, setWhosWorkingRefreshing] = useState(false);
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
      setWhosWorkingRefreshing(false);
      lastFullRefreshAtRef.current = Date.now();
      setData(next);
      setSwitchedOff(false);
      setAttentionError('');
      setWhosWorkingError('');
    } catch (err) {
      if (seq !== todaySeqRef.current) return;
      if (isModuleSwitchedOff(err)) {
        whosWorkingSeqRef.current += 1;
        setWhosWorkingRefreshing(false);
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
    setWhosWorkingRefreshing(true);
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
    } finally {
      if (seq === whosWorkingSeqRef.current) {
        setWhosWorkingRefreshing(false);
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

  return (
    <div className={audience === 'staff' ? 'space-y-6 p-6' : 'space-y-6'}>
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h1 className="text-2xl font-semibold text-neutral-950">Today &amp; Who&apos;s Working</h1>
          <p className="mt-1 text-sm text-neutral-600">
            Items needing attention in your authorized scope and live clock status as of {formatGuamTime(data.as_of)} (Guam time).
          </p>
        </div>
        <Button
          type="button"
          variant="outline"
          size="sm"
          className="min-h-11 sm:min-h-9"
          disabled={refreshing}
          onClick={() => void load(true)}
        >
          <RefreshCw className={`mr-1.5 h-4 w-4 ${refreshing ? 'animate-spin' : ''}`} aria-hidden="true" />
          {refreshing ? 'Refreshing…' : 'Refresh'}
        </Button>
      </div>

      {attentionError && <Alert tone="error">{attentionError}</Alert>}

      {!data.review_groups_assigned && (
        <Alert tone="info">
          You are not assigned to a timekeeping review group for this company yet. Team shift queues and Who&apos;s Working appear once a review group is assigned.
        </Alert>
      )}

      <Card>
        <CardHeader>
          <div className="flex flex-wrap items-center justify-between gap-2">
            <CardTitle>Today attention</CardTitle>
            <Badge variant={data.attention_items.length > 0 ? 'warning' : 'success'}>
              {data.attention_items.length === 0
                ? 'All clear'
                : `${data.attention_items.length} ${data.attention_items.length === 1 ? 'area' : 'areas'} need attention`}
            </Badge>
          </div>
        </CardHeader>
        <CardContent className="space-y-4">
          {data.attention_items.length === 0 ? (
            <div className="flex items-center gap-2 rounded-lg border border-neutral-200 bg-neutral-50 px-4 py-3 text-sm text-neutral-700">
              <CheckCircle2 className="h-4 w-4 shrink-0 text-emerald-600" aria-hidden="true" />
              <span>Nothing needs your attention right now across your authorized queues.</span>
            </div>
          ) : (
            <ul className="divide-y divide-neutral-200" aria-label="Today attention items">
              {data.attention_items.map((item) => {
                const badge = SEVERITY_BADGE[item.severity];
                const projectedOtHours = getProjectedOvertimeHours(item);
                return (
                  <li
                    key={item.category}
                    className="flex flex-wrap items-center justify-between gap-3 py-3 text-sm"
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
                            className="rounded-full bg-amber-50 px-2 py-0.5 text-xs font-semibold tabular-nums text-amber-900 ring-1 ring-inset ring-amber-200"
                            data-testid="today-projected-overtime-hours"
                          >
                            {formatProjectedOvertimeHours(projectedOtHours)} projected OT
                          </span>
                        )}
                      </div>
                      <p className="text-neutral-600">{item.summary}</p>
                    </div>
                    <Link
                      to={item.review_path}
                      className="inline-flex min-h-11 items-center gap-1.5 rounded-lg border border-neutral-300 bg-white px-3 py-2 text-sm font-medium text-neutral-800 transition-colors hover:bg-neutral-50 sm:min-h-9"
                    >
                      <span>{item.review_label}</span>
                      <ArrowRight className="h-4 w-4" aria-hidden="true" />
                    </Link>
                  </li>
                );
              })}
            </ul>
          )}

          {data.categories.length > 0 && (
            <div className="border-t border-neutral-200 pt-4">
              <h2 className="mb-2 text-xs font-semibold uppercase tracking-wide text-neutral-500">
                Checked areas in your scope
              </h2>
              <div className="grid grid-cols-1 gap-2 sm:grid-cols-2 lg:grid-cols-3">
                {data.categories.map((cat) => {
                  const catProjectedOtHours = getProjectedOvertimeHours(cat);
                  return (
                    <Link
                      key={cat.category}
                      to={cat.review_path}
                      className="flex items-center justify-between gap-2 rounded-lg border border-neutral-200 px-3 py-2 text-sm transition-colors hover:bg-neutral-50"
                    >
                      <span className="min-w-0 font-medium text-neutral-800">{cat.title}</span>
                      <span className="flex shrink-0 items-center gap-1.5">
                        {catProjectedOtHours !== null && catProjectedOtHours > 0 && (
                          <span className="rounded-full bg-amber-50 px-2 py-0.5 text-xs font-semibold tabular-nums text-amber-900 ring-1 ring-inset ring-amber-200">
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
            </div>
          )}
        </CardContent>
      </Card>

      {whosWorkingError && <Alert tone="error">{whosWorkingError}</Alert>}

      <WhosWorkingBoard
        data={data.whos_working}
        refreshing={whosWorkingRefreshing || refreshing}
        onRefresh={() => void refreshWhosWorking()}
      />
    </div>
  );
}
