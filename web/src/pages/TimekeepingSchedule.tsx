import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { ApiError } from '@/services/api';
import { parseTimeToMinutes } from '@/services/timekeeping-assignments';
import {
  formatBoardDay,
  formatHours,
  formatMinutesOfDay,
  formatShiftRange,
  timekeepingScheduleApi,
  type BoardShift,
  type ScheduleBoard,
} from '@/services/timekeeping-schedule';

function errorCode(err: unknown): string | null {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return null;
  const code = (err.data as Record<string, unknown>).code;
  return typeof code === 'string' ? code : null;
}

interface ClearShiftTarget {
  shift: BoardShift;
  workerName: string;
}

export default function TimekeepingSchedule() {
  const [board, setBoard] = useState<ScheduleBoard | null>(null);
  const [weekStart, setWeekStart] = useState<string | undefined>(undefined);
  const [loading, setLoading] = useState(true);
  const [switchedOff, setSwitchedOff] = useState(false);
  const [error, setError] = useState('');
  const [feedback, setFeedback] = useState('');
  const [saving, setSaving] = useState(false);

  const [presetName, setPresetName] = useState('');
  const [presetStart, setPresetStart] = useState('09:00');
  const [presetEnd, setPresetEnd] = useState('17:00');
  const [presetCrossesMidnight, setPresetCrossesMidnight] = useState(false);
  const [presetEarly, setPresetEarly] = useState('5');

  const [bulkPresetId, setBulkPresetId] = useState('');
  const [bulkWorkers, setBulkWorkers] = useState<number[]>([]);
  const [bulkDays, setBulkDays] = useState<string[]>([]);

  const [clearShiftTarget, setClearShiftTarget] = useState<ClearShiftTarget | null>(null);
  const [clearShiftReason, setClearShiftReason] = useState('');
  const [clearWeekOpen, setClearWeekOpen] = useState(false);
  const [clearWeekReason, setClearWeekReason] = useState('');
  const clearWeekButtonRef = useRef<HTMLButtonElement>(null);
  const requestSeqRef = useRef(0);

  const loadBoard = useCallback(async (target?: string) => {
    const seq = ++requestSeqRef.current;
    setLoading(true);
    setError('');
    try {
      const data = await timekeepingScheduleApi.getBoard(target);
      if (seq !== requestSeqRef.current) return;
      setBoard(data);
      setSwitchedOff(false);
      setBulkDays((prev) => prev.filter((day) => data.days.includes(day)));
    } catch (err) {
      if (seq !== requestSeqRef.current) return;
      if (err instanceof ApiError && err.status === 404) {
        setSwitchedOff(true);
      } else {
        setError(err instanceof Error ? err.message : 'Failed to load the weekly schedule.');
      }
    } finally {
      if (seq === requestSeqRef.current) setLoading(false);
    }
  }, []);

  useEffect(() => {
    void loadBoard(weekStart);
  }, [loadBoard, weekStart]);

  async function runAction(action: () => Promise<string>) {
    setSaving(true);
    setError('');
    setFeedback('');
    try {
      const message = await action();
      setFeedback(message);
      await loadBoard(weekStart);
      return true;
    } catch (err) {
      if (errorCode(err) === 'clear_week_changed') {
        await loadBoard(weekStart);
      }
      setError(err instanceof Error ? err.message : 'Action failed.');
      return false;
    } finally {
      setSaving(false);
    }
  }

  if (loading && !board) {
    return <div className="p-6 text-sm text-neutral-600">Loading the weekly schedule…</div>;
  }

  if (switchedOff) {
    return (
      <div className="p-6">
        <Alert tone="warning">Phone clock is switched off for this company. Turn on the demo Phone clock module switch to schedule shifts.</Alert>
      </div>
    );
  }

  if (!board) {
    return (
      <div className="p-6">
        <Alert tone="error">{error || 'Unable to load the weekly schedule.'}</Alert>
      </div>
    );
  }

  const activePresets = board.presets.filter((preset) => preset.status === 'active');
  const presetStartMinutes = parseTimeToMinutes(presetStart);
  const presetEndMinutes = parseTimeToMinutes(presetEnd);
  const presetEarlyMinutes = /^\d{1,3}$/.test(presetEarly) ? Number(presetEarly) : null;
  const presetValid = presetName.trim() !== ''
    && presetStartMinutes !== null
    && presetEndMinutes !== null
    && presetEarlyMinutes !== null
    && presetEarlyMinutes <= 120
    && (presetCrossesMidnight ? presetEndMinutes !== presetStartMinutes : presetEndMinutes > presetStartMinutes);
  const bulkValid = bulkPresetId !== '' && bulkWorkers.length > 0 && bulkDays.length > 0;
  const allShifts = board.workers.flatMap((worker) => worker.shifts);
  const clearableCount = allShifts.filter((shift) => !shift.worked).length;
  const keptCount = allShifts.length - clearableCount;

  function toggle<T>(list: T[], value: T): T[] {
    return list.includes(value) ? list.filter((item) => item !== value) : [...list, value];
  }

  return (
    <div className="space-y-6 p-6">
      <div>
        <h1 className="text-2xl font-semibold">Weekly schedule</h1>
        <p className="mt-1 text-sm text-neutral-600">
          Schedule shifts by Guam calendar week. Workers can clock in from the shift&apos;s early window until it ends; shifts with recorded work are never cleared.
        </p>
      </div>

      {error && <Alert tone="error">{error}</Alert>}
      {feedback && <Alert tone="success">{feedback}</Alert>}

      <div className="grid gap-4 lg:grid-cols-2">
        <Card>
          <CardHeader><CardTitle>Shift presets</CardTitle></CardHeader>
          <CardContent className="space-y-3">
            <form
              className="grid gap-3 sm:grid-cols-2"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                if (!presetValid || presetStartMinutes === null || presetEndMinutes === null || presetEarlyMinutes === null) return;
                void runAction(async () => {
                  await timekeepingScheduleApi.createPreset({
                    name: presetName.trim(),
                    start_time_minutes: presetStartMinutes,
                    end_time_minutes: presetEndMinutes,
                    crosses_midnight: presetCrossesMidnight,
                    early_clock_in_minutes: presetEarlyMinutes,
                  });
                  setPresetName('');
                  return 'Preset added.';
                });
              }}
            >
              <label className="block text-sm sm:col-span-2">
                <span className="mb-1 block font-medium">Preset name</span>
                <Input value={presetName} onChange={(e) => setPresetName(e.target.value)} placeholder="Day shift" />
              </label>
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Starts</span>
                <Input type="time" value={presetStart} onChange={(e) => setPresetStart(e.target.value)} />
              </label>
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Ends</span>
                <Input type="time" value={presetEnd} onChange={(e) => setPresetEnd(e.target.value)} />
              </label>
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Early clock-in window (minutes)</span>
                <Input inputMode="numeric" value={presetEarly} onChange={(e) => setPresetEarly(e.target.value)} />
              </label>
              <label className="flex min-h-11 items-center gap-2 self-end text-sm">
                <input type="checkbox" className="h-4 w-4" checked={presetCrossesMidnight} onChange={(e) => setPresetCrossesMidnight(e.target.checked)} />
                Ends after midnight
              </label>
              <div className="sm:col-span-2">
                <Button type="submit" disabled={!presetValid || saving}>Add preset</Button>
              </div>
            </form>
            <ul className="divide-y text-sm">
              {board.presets.length === 0 && <li className="py-2 text-neutral-600">No presets yet.</li>}
              {board.presets.map((preset) => (
                <li key={preset.id} className="flex flex-wrap items-center justify-between gap-2 py-2">
                  <span>
                    <span className="font-medium">{preset.name}</span>{' '}
                    <span className="text-neutral-600">
                      {formatMinutesOfDay(preset.start_time_minutes)} – {formatMinutesOfDay(preset.end_time_minutes)} · clock in from {preset.early_clock_in_minutes} min before
                    </span>
                  </span>
                  {preset.status === 'active' ? (
                    <Button
                      variant="outline"
                      size="sm"
                      disabled={saving}
                      onClick={() => void runAction(async () => {
                        await timekeepingScheduleApi.archivePreset(preset.id);
                        return `Archived ${preset.name}.`;
                      })}
                    >
                      Archive
                    </Button>
                  ) : (
                    <Badge variant="outline">Archived</Badge>
                  )}
                </li>
              ))}
            </ul>
          </CardContent>
        </Card>

        <Card>
          <CardHeader><CardTitle>Schedule from a preset</CardTitle></CardHeader>
          <CardContent>
            <form
              className="space-y-3"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                if (!bulkValid) return;
                const count = bulkWorkers.length * bulkDays.length;
                void runAction(async () => {
                  await timekeepingScheduleApi.createShifts({
                    preset_id: Number(bulkPresetId),
                    employee_ids: bulkWorkers,
                    work_dates: [...bulkDays].sort(),
                  });
                  setBulkWorkers([]);
                  setBulkDays([]);
                  return `Scheduled ${count} ${count === 1 ? 'shift' : 'shifts'}.`;
                });
              }}
            >
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Preset</span>
                <select className="min-h-11 w-full rounded border px-3 py-2 text-sm" value={bulkPresetId} onChange={(e) => setBulkPresetId(e.target.value)}>
                  <option value="">Choose a preset</option>
                  {activePresets.map((preset) => (
                    <option key={preset.id} value={preset.id}>
                      {preset.name} ({formatMinutesOfDay(preset.start_time_minutes)} – {formatMinutesOfDay(preset.end_time_minutes)})
                    </option>
                  ))}
                </select>
              </label>
              <fieldset>
                <legend className="mb-1 text-sm font-medium">Days this week</legend>
                <div className="flex flex-wrap gap-2">
                  {board.days.map((day) => (
                    <label key={day} className="inline-flex min-h-11 items-center gap-2 rounded border px-3 text-sm">
                      <input type="checkbox" className="h-4 w-4" checked={bulkDays.includes(day)} onChange={() => setBulkDays((prev) => toggle(prev, day))} />
                      {formatBoardDay(day)}
                    </label>
                  ))}
                </div>
              </fieldset>
              <fieldset>
                <legend className="mb-1 text-sm font-medium">Workers</legend>
                <div className="max-h-48 space-y-1 overflow-y-auto rounded border p-2">
                  {board.workers.map((worker) => (
                    <label key={worker.employee_id} className="flex min-h-11 items-center gap-2 text-sm">
                      <input
                        type="checkbox"
                        className="h-4 w-4"
                        checked={bulkWorkers.includes(worker.employee_id)}
                        onChange={() => setBulkWorkers((prev) => toggle(prev, worker.employee_id))}
                      />
                      {worker.full_name}
                    </label>
                  ))}
                </div>
              </fieldset>
              <Button type="submit" disabled={!bulkValid || saving}>
                Schedule {bulkWorkers.length * bulkDays.length || ''} {bulkWorkers.length * bulkDays.length === 1 ? 'shift' : 'shifts'}
              </Button>
            </form>
          </CardContent>
        </Card>
      </div>

      <Card>
        <CardHeader>
          <div className="flex flex-wrap items-center justify-between gap-3">
            <CardTitle>
              Week of {formatBoardDay(board.week_start)} – {formatBoardDay(board.week_end)}
            </CardTitle>
            <div className="flex flex-wrap gap-2">
              <Button variant="outline" size="sm" onClick={() => setWeekStart(board.previous_week_start)}>Previous week</Button>
              <Button variant="outline" size="sm" onClick={() => setWeekStart(undefined)}>This week</Button>
              <Button variant="outline" size="sm" onClick={() => setWeekStart(board.next_week_start)}>Next week</Button>
              <Button
                ref={clearWeekButtonRef}
                variant="outline"
                size="sm"
                disabled={allShifts.length === 0 || saving}
                onClick={() => {
                  setClearWeekReason('');
                  setClearWeekOpen(true);
                }}
              >
                Clear week
              </Button>
            </div>
          </div>
          <p className="text-sm text-neutral-600">
            {board.summary.scheduled_count} {board.summary.scheduled_count === 1 ? 'shift' : 'shifts'} · {formatHours(board.summary.scheduled_seconds)} scheduled · {board.summary.worked_count} with recorded work
          </p>
        </CardHeader>
        <CardContent>
          <div className="overflow-x-auto">
            <table className="w-full min-w-[56rem] border-collapse text-sm">
              <caption className="sr-only">Scheduled shifts by worker and day</caption>
              <thead>
                <tr className="border-b text-left text-neutral-600">
                  <th scope="col" className="py-2 pr-3">Worker</th>
                  {board.days.map((day) => (
                    <th key={day} scope="col" className={`py-2 pr-3 ${day === board.today ? 'text-neutral-900' : ''}`}>
                      {formatBoardDay(day)}{day === board.today ? ' (today)' : ''}
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {board.workers.map((worker) => (
                  <tr key={worker.employee_id} className="border-b align-top">
                    <th scope="row" className="py-2 pr-3 text-left font-medium">
                      {worker.full_name}
                      {worker.flexible_hours && <span className="block text-xs font-normal text-neutral-600">Flexible hours</span>}
                    </th>
                    {board.days.map((day) => {
                      const shifts = worker.shifts.filter((shift) => shift.work_date === day);
                      return (
                        <td key={day} className="py-2 pr-3">
                          {shifts.length === 0 && <span className="text-neutral-400" aria-label="No shift">—</span>}
                          <ul className="space-y-2">
                            {shifts.map((shift) => (
                              <li key={shift.id} className="rounded border p-2">
                                <span className="block font-medium">{formatShiftRange(shift.starts_at, shift.ends_at)}</span>
                                {shift.preset_name && <span className="block text-xs text-neutral-600">{shift.preset_name}</span>}
                                {shift.worked ? (
                                  <Badge variant="success">Worked</Badge>
                                ) : (
                                  <button
                                    type="button"
                                    className="mt-1 min-h-11 text-xs font-medium text-red-700 underline underline-offset-2"
                                    onClick={() => {
                                      setClearShiftReason('');
                                      setClearShiftTarget({ shift, workerName: worker.full_name });
                                    }}
                                  >
                                    Clear shift
                                  </button>
                                )}
                              </li>
                            ))}
                          </ul>
                        </td>
                      );
                    })}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </CardContent>
      </Card>

      <Dialog open={clearShiftTarget !== null} onOpenChange={(open) => { if (!open && !saving) setClearShiftTarget(null); }}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>Clear this shift?</DialogTitle>
            <DialogDescription>
              {clearShiftTarget && `${clearShiftTarget.workerName}, ${formatBoardDay(clearShiftTarget.shift.work_date)}, ${formatShiftRange(clearShiftTarget.shift.starts_at, clearShiftTarget.shift.ends_at)}. The shift stays in the history with your reason.`}
            </DialogDescription>
          </DialogHeader>
          <label className="block text-sm">
            <span className="mb-1 block font-medium">Reason</span>
            <Input value={clearShiftReason} onChange={(e) => setClearShiftReason(e.target.value)} maxLength={500} />
          </label>
          <DialogFooter>
            <Button variant="outline" disabled={saving} onClick={() => setClearShiftTarget(null)}>Keep shift</Button>
            <Button
              disabled={saving || clearShiftReason.trim() === '' || clearShiftTarget === null}
              onClick={() => {
                const target = clearShiftTarget;
                if (!target) return;
                void runAction(async () => {
                  await timekeepingScheduleApi.clearShift(target.shift.id, clearShiftReason.trim());
                  return `Cleared ${target.workerName}'s shift.`;
                }).then((ok) => { if (ok) setClearShiftTarget(null); });
              }}
            >
              Clear shift
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={clearWeekOpen} onOpenChange={(open) => { if (!saving) setClearWeekOpen(open); }} returnFocusRef={clearWeekButtonRef}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>Clear the week of {formatBoardDay(board.week_start)}?</DialogTitle>
            <DialogDescription>
              {clearableCount} {clearableCount === 1 ? 'shift' : 'shifts'} without recorded work will be cleared.
              {keptCount > 0 && ` ${keptCount} ${keptCount === 1 ? 'shift has' : 'shifts have'} recorded work and will stay.`}
              {' '}Cleared shifts stay in the history with your reason.
            </DialogDescription>
          </DialogHeader>
          <label className="block text-sm">
            <span className="mb-1 block font-medium">Reason</span>
            <Input value={clearWeekReason} onChange={(e) => setClearWeekReason(e.target.value)} placeholder="Test week" maxLength={500} />
          </label>
          <DialogFooter>
            <Button variant="outline" disabled={saving} onClick={() => setClearWeekOpen(false)}>Keep the week</Button>
            <Button
              disabled={saving || clearWeekReason.trim() === '' || clearableCount === 0}
              onClick={() => {
                void runAction(async () => {
                  const result = await timekeepingScheduleApi.clearWeek({
                    week_start: board.week_start,
                    reason: clearWeekReason.trim(),
                    expected_count: clearableCount,
                  });
                  const kept = result.kept_worked_count > 0 ? ` Kept ${result.kept_worked_count} with recorded work.` : '';
                  return `Cleared ${result.cleared_count} ${result.cleared_count === 1 ? 'shift' : 'shifts'}.${kept}`;
                }).then(() => setClearWeekOpen(false));
              }}
            >
              Clear {clearableCount} {clearableCount === 1 ? 'shift' : 'shifts'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
