import { useCallback, useEffect, useRef, useState } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { ApiError } from '@/services/api';
import {
  ATTENDANCE_LABELS,
  formatBoardDay,
  formatGuamTime,
  formatHours,
  formatShiftRange,
  guamLocalToIso,
  isoToGuamLocal,
  timekeepingScheduleApi,
  type AttendanceSummary,
  type RecoverySource,
  type RefusedClockIn,
  type TeamActivity,
  type WhosWorking,
} from '@/services/timekeeping-schedule';

const REFRESH_MS = 30_000;

const NOT_CLOCKED_IN_LABELS = { late: 'Not clocked in', missed: 'Missed', upcoming: 'Upcoming' } as const;
const REFUSAL_LABELS = { clock_in_too_early: 'Too early', scheduled_shift_ended: 'After shift' } as const;

function errorCode(err: unknown): string | null {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return null;
  const code = (err.data as Record<string, unknown>).code;
  return typeof code === 'string' ? code : null;
}

function accessMessage(err: unknown, fallback: string): string {
  const code = errorCode(err);
  if (code === 'reviewer_scope_required') return 'You are not assigned to a timekeeping review group for this company, so team activity is hidden.';
  if (code === 'review_unauthorized') return 'You are not authorized to view team timekeeping activity for this company.';
  return err instanceof Error ? err.message : fallback;
}

function AttendanceBadge({ attendance }: { attendance: AttendanceSummary | null }) {
  if (!attendance) return null;
  if (attendance.status === 'unscheduled') {
    return attendance.unscheduled_review_required
      ? <Badge variant="warning">Unscheduled – needs review</Badge>
      : <Badge variant="outline">Unscheduled – flexible hours</Badge>;
  }
  return <Badge variant={attendance.status === 'late' ? 'danger' : 'success'}>{ATTENDANCE_LABELS[attendance.status]}</Badge>;
}

function newActionKey(): string {
  return `staff-${globalThis.crypto?.randomUUID?.() ?? `${Date.now()}-${Math.random().toString(36).slice(2)}`}`;
}

interface RecordTarget {
  employeeId: number;
  name: string;
  refusal: RefusedClockIn | null;
}

export default function TimekeepingTeam() {
  const [working, setWorking] = useState<WhosWorking | null>(null);
  const [activity, setActivity] = useState<TeamActivity | null>(null);
  const [weekStart, setWeekStart] = useState<string | undefined>(undefined);
  const [loading, setLoading] = useState(true);
  const [switchedOff, setSwitchedOff] = useState(false);
  const [error, setError] = useState('');
  const [feedback, setFeedback] = useState('');

  const [recordTarget, setRecordTarget] = useState<RecordTarget | null>(null);
  const [recordStart, setRecordStart] = useState('');
  const [recordEnd, setRecordEnd] = useState('');
  const [recordSource, setRecordSource] = useState<RecoverySource>('missed_punch');
  const [recordReason, setRecordReason] = useState('');
  const [recordError, setRecordError] = useState('');
  const [recordSaving, setRecordSaving] = useState(false);
  const actionKeyRef = useRef('');
  const seqRef = useRef(0);

  const load = useCallback(async (targetWeek?: string, quiet = false) => {
    const seq = ++seqRef.current;
    if (!quiet) setLoading(true);
    try {
      const [who, week] = await Promise.all([
        timekeepingScheduleApi.getWhosWorking(),
        timekeepingScheduleApi.getActivity(targetWeek),
      ]);
      if (seq !== seqRef.current) return;
      setWorking(who);
      setActivity(week);
      setSwitchedOff(false);
      setError('');
    } catch (err) {
      if (seq !== seqRef.current) return;
      if (err instanceof ApiError && err.status === 404) {
        setSwitchedOff(true);
      } else {
        setError(accessMessage(err, 'Failed to load team activity.'));
      }
    } finally {
      if (seq === seqRef.current) setLoading(false);
    }
  }, []);

  useEffect(() => {
    void load(weekStart);
    const timer = window.setInterval(() => {
      if (document.visibilityState === 'visible') void load(weekStart, true);
    }, REFRESH_MS);
    return () => window.clearInterval(timer);
  }, [load, weekStart]);

  function openRecord(target: RecordTarget) {
    actionKeyRef.current = newActionKey();
    const start = target.refusal ? isoToGuamLocal(target.refusal.attempted_at) : '';
    setRecordStart(start);
    setRecordEnd('');
    setRecordSource('missed_punch');
    setRecordReason('');
    setRecordError('');
    setRecordTarget(target);
  }

  async function submitRecord() {
    if (!recordTarget) return;
    const clockedInAt = guamLocalToIso(recordStart);
    const clockedOutAt = guamLocalToIso(recordEnd);
    if (!clockedInAt || !clockedOutAt) {
      setRecordError('Enter both the start and end time.');
      return;
    }
    setRecordSaving(true);
    setRecordError('');
    try {
      const result = await timekeepingScheduleApi.createStaffAssistedEntry({
        employee_id: recordTarget.employeeId,
        action_key: actionKeyRef.current,
        clocked_in_at: clockedInAt,
        clocked_out_at: clockedOutAt,
        reason: recordReason.trim(),
        recovery_source: recordSource,
        refused_clock_action_id: recordTarget.refusal?.clock_action_id,
      });
      const review = result.attendance?.unscheduled_review_required ? ' It is flagged as unscheduled work for review.' : '';
      setFeedback(`Recorded ${formatHours(result.shift.worked_seconds)} for ${recordTarget.name}. It goes to shift review.${review}`);
      setRecordTarget(null);
      await load(weekStart, true);
    } catch (err) {
      setRecordError(err instanceof Error ? err.message : 'Could not record the time.');
    } finally {
      setRecordSaving(false);
    }
  }

  if (loading && !working) {
    return <div className="p-6 text-sm text-neutral-600">Loading team activity…</div>;
  }

  if (switchedOff) {
    return (
      <div className="p-6">
        <Alert tone="warning">Phone clock is switched off for this company.</Alert>
      </div>
    );
  }

  if (!working || !activity) {
    return (
      <div className="p-6">
        <Alert tone="error">{error || 'Unable to load team activity.'}</Alert>
      </div>
    );
  }

  return (
    <div className="space-y-6 p-6">
      <div>
        <h1 className="text-2xl font-semibold">Who&apos;s working & team activity</h1>
        <p className="mt-1 text-sm text-neutral-600">
          Workers in your review groups. Who&apos;s working refreshes every 30 seconds. Times are Guam time.
        </p>
      </div>

      {error && <Alert tone="error">{error}</Alert>}
      {feedback && <Alert tone="success">{feedback}</Alert>}

      <Card>
        <CardHeader>
          <div className="flex flex-wrap items-center justify-between gap-3">
            <CardTitle>Who&apos;s working</CardTitle>
            <Button variant="outline" size="sm" onClick={() => void load(weekStart, true)}>Refresh</Button>
          </div>
          <p className="text-sm text-neutral-600" aria-live="polite">
            As of {formatGuamTime(working.as_of)} · {working.summary.working_count} working · {working.summary.on_break_count} on break · {working.summary.late_count} not clocked in
          </p>
        </CardHeader>
        <CardContent className="space-y-4">
          {working.working.length === 0 ? (
            <p className="text-sm text-neutral-600">Nobody is clocked in.</p>
          ) : (
            <ul className="divide-y">
              {working.working.map((row) => (
                <li key={row.shift_id} className="flex flex-wrap items-center justify-between gap-2 py-2 text-sm">
                  <span>
                    <span className="font-medium">{row.full_name}</span>{' '}
                    <span className="text-neutral-600">
                      since {formatGuamTime(row.clocked_in_at)} · {formatHours(row.worked_seconds_so_far)}
                      {row.on_break_since && ` · on break since ${formatGuamTime(row.on_break_since)}`}
                      {row.work_category_name && ` · ${row.work_category_name}`}
                    </span>
                  </span>
                  <span className="flex flex-wrap gap-2">
                    <Badge variant={row.status === 'on_break' ? 'info' : 'success'}>{row.status === 'on_break' ? 'On break' : 'Working'}</Badge>
                    <AttendanceBadge attendance={row.attendance} />
                  </span>
                </li>
              ))}
            </ul>
          )}

          {working.scheduled_not_clocked_in.length > 0 && (
            <div>
              <h2 className="mb-1 text-sm font-semibold">Scheduled today, not clocked in</h2>
              <ul className="divide-y">
                {working.scheduled_not_clocked_in.map((row) => (
                  <li key={row.scheduled_shift.id} className="flex flex-wrap items-center justify-between gap-2 py-2 text-sm">
                    <span>
                      <span className="font-medium">{row.full_name}</span>{' '}
                      <span className="text-neutral-600">{formatShiftRange(row.scheduled_shift.starts_at, row.scheduled_shift.ends_at)}</span>
                    </span>
                    <Badge variant={row.state === 'upcoming' ? 'outline' : 'warning'}>{NOT_CLOCKED_IN_LABELS[row.state]}</Badge>
                  </li>
                ))}
              </ul>
            </div>
          )}
        </CardContent>
      </Card>

      <Card>
        <CardHeader>
          <div className="flex flex-wrap items-center justify-between gap-3">
            <CardTitle>Team activity, week of {formatBoardDay(activity.week_start)}</CardTitle>
            <div className="flex flex-wrap gap-2">
              <Button variant="outline" size="sm" onClick={() => setWeekStart(activity.previous_week_start)}>Previous week</Button>
              <Button variant="outline" size="sm" onClick={() => setWeekStart(undefined)}>This week</Button>
              <Button variant="outline" size="sm" onClick={() => setWeekStart(activity.next_week_start)}>Next week</Button>
            </div>
          </div>
          <p className="text-sm text-neutral-600">
            {formatHours(activity.summary.worked_seconds)} worked of {formatHours(activity.summary.scheduled_seconds)} scheduled · {activity.summary.late_count} late · {activity.summary.review_flag_count} unscheduled for review
          </p>
        </CardHeader>
        <CardContent>
          {activity.workers.length === 0 ? (
            <p className="text-sm text-neutral-600">No scheduled or worked time this week.</p>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full min-w-[48rem] border-collapse text-sm">
                <caption className="sr-only">Hours and attendance by worker for the week</caption>
                <thead>
                  <tr className="border-b text-left text-neutral-600">
                    <th scope="col" className="py-2 pr-3">Worker</th>
                    <th scope="col" className="py-2 pr-3">Scheduled</th>
                    <th scope="col" className="py-2 pr-3">Worked</th>
                    <th scope="col" className="py-2 pr-3">Early / on time / late</th>
                    <th scope="col" className="py-2 pr-3">Unscheduled</th>
                    <th scope="col" className="py-2 pr-3">Now</th>
                    <th scope="col" className="py-2 pr-3"><span className="sr-only">Actions</span></th>
                  </tr>
                </thead>
                <tbody>
                  {activity.workers.map((row) => (
                    <tr key={row.employee_id} className="border-b">
                      <th scope="row" className="py-2 pr-3 text-left font-medium">{row.full_name}</th>
                      <td className="py-2 pr-3">{formatHours(row.scheduled_seconds)}</td>
                      <td className="py-2 pr-3">{formatHours(row.worked_seconds)}</td>
                      <td className="py-2 pr-3">{row.early_count} / {row.on_time_count} / {row.late_count}</td>
                      <td className="py-2 pr-3">
                        {row.unscheduled_count}
                        {row.review_flag_count > 0 && <span className="text-amber-800"> ({row.review_flag_count} for review)</span>}
                      </td>
                      <td className="py-2 pr-3">{row.currently === 'off' ? 'Off' : row.currently === 'on_break' ? 'On break' : 'Working'}</td>
                      <td className="py-2 pr-3 text-right">
                        <Button variant="outline" size="sm" onClick={() => openRecord({ employeeId: row.employee_id, name: row.full_name, refusal: null })}>
                          Record work
                        </Button>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </CardContent>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle>Refused clock-ins this week</CardTitle>
          <p className="text-sm text-neutral-600">
            When the clock refuses a punch, record the time the worker actually worked. Each entry keeps your name and reason and goes to shift review.
          </p>
        </CardHeader>
        <CardContent>
          {activity.refused_clock_ins.length === 0 ? (
            <p className="text-sm text-neutral-600">No refused clock-ins this week.</p>
          ) : (
            <ul className="divide-y">
              {activity.refused_clock_ins.map((refusal) => (
                <li key={refusal.clock_action_id} className="flex flex-wrap items-center justify-between gap-2 py-2 text-sm">
                  <span>
                    <span className="font-medium">{refusal.full_name}</span>{' '}
                    <Badge variant="outline">{REFUSAL_LABELS[refusal.code]}</Badge>{' '}
                    <span className="text-neutral-600">{formatBoardDay(isoToGuamLocal(refusal.attempted_at).slice(0, 10))}, {formatGuamTime(refusal.attempted_at)}</span>
                    <span className="block text-neutral-600">{refusal.message}</span>
                  </span>
                  {refusal.work_recorded ? (
                    <Badge variant="success">Work recorded</Badge>
                  ) : (
                    <Button
                      variant="outline"
                      size="sm"
                      onClick={() => openRecord({ employeeId: refusal.employee_id, name: refusal.full_name ?? 'Worker', refusal })}
                    >
                      Record work
                    </Button>
                  )}
                </li>
              ))}
            </ul>
          )}
        </CardContent>
      </Card>

      <Dialog open={recordTarget !== null} onOpenChange={(open) => { if (!open && !recordSaving) setRecordTarget(null); }}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>Record work for {recordTarget?.name}</DialogTitle>
            <DialogDescription>
              Enter the time worked in Guam time. The entry is saved under your name with your reason and goes to shift review.
            </DialogDescription>
          </DialogHeader>
          <form
            className="space-y-3"
            onSubmit={(e) => {
              e.preventDefault();
              void submitRecord();
            }}
          >
            {recordError && <Alert tone="error">{recordError}</Alert>}
            <div className="grid gap-3 sm:grid-cols-2">
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Started</span>
                <Input type="datetime-local" value={recordStart} onChange={(e) => setRecordStart(e.target.value)} required />
              </label>
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Stopped</span>
                <Input type="datetime-local" value={recordEnd} onChange={(e) => setRecordEnd(e.target.value)} required />
              </label>
            </div>
            <label className="block text-sm">
              <span className="mb-1 block font-medium">Why the clock could not record it</span>
              <select className="min-h-11 w-full rounded border px-3 py-2 text-sm" value={recordSource} onChange={(e) => setRecordSource(e.target.value as RecoverySource)}>
                <option value="missed_punch">Clock refused or punch missed</option>
                <option value="outage">Outage</option>
                <option value="device_offline">Device offline</option>
              </select>
            </label>
            <label className="block text-sm">
              <span className="mb-1 block font-medium">Reason</span>
              <Input value={recordReason} onChange={(e) => setRecordReason(e.target.value)} maxLength={1000} required />
            </label>
            <DialogFooter>
              <Button type="button" variant="outline" disabled={recordSaving} onClick={() => setRecordTarget(null)}>Cancel</Button>
              <Button type="submit" disabled={recordSaving || recordReason.trim() === '' || !recordStart || !recordEnd}>Record work</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </div>
  );
}
