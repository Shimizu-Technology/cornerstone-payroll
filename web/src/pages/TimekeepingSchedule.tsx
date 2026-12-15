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
  COPY_ISSUE_LABELS,
  formatBoardDay,
  formatHours,
  formatMinutesOfDay,
  formatShiftRange,
  timekeepingScheduleApi,
  clientTimekeepingScheduleApi,
  type BoardLeave,
  type BoardShift,
  type CopyIssue,
  type ScheduleBoard,
  type ScheduleConflict,
  type SchedulePreset,
} from '@/services/timekeeping-schedule';

const SMALL_BUTTON = 'min-h-11 sm:min-h-9';
const SELECT_CLASS = 'min-h-11 w-full rounded border px-3 py-2 text-base sm:text-sm';

function errorCode(err: unknown): string | null {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return null;
  const code = (err.data as Record<string, unknown>).code;
  return typeof code === 'string' ? code : null;
}

function errorMessage(err: unknown, fallback: string): string {
  return err instanceof Error ? err.message : fallback;
}

function scheduleConflicts(err: unknown): ScheduleConflict[] {
  const code = errorCode(err);
  if ((code !== 'scheduled_shift_overlap' && code !== 'approved_leave_conflict') || !(err instanceof ApiError)) return [];
  const raw = (err.data as Record<string, unknown>).conflicts;
  return Array.isArray(raw) ? raw.filter((row): row is ScheduleConflict => !!row && typeof row === 'object' && 'full_name' in row && 'work_date' in row) : [];
}

function copyIssues(err: unknown): { issues: CopyIssue[]; copyable: number } {
  if (errorCode(err) !== 'copy_week_conflicts' || !(err instanceof ApiError)) return { issues: [], copyable: 0 };
  const data = err.data as Record<string, unknown>;
  const raw = Array.isArray(data.conflicts) ? data.conflicts : [];
  const issues = raw.filter((row): row is CopyIssue => !!row && typeof row === 'object' && 'reason' in row && 'work_date' in row);
  return { issues, copyable: typeof data.copyable_count === 'number' ? data.copyable_count : 0 };
}

function leaveOnDay(leave: BoardLeave[], day: string): BoardLeave[] {
  return leave.filter((item) => item.start_date <= day && item.end_date >= day);
}

function addDays(date: string, days: number): string {
  const value = new Date(`${date}T00:00:00Z`);
  value.setUTCDate(value.getUTCDate() + days);
  return value.toISOString().slice(0, 10);
}

// Wall-clock minutes and calendar date of an instant in the board's time zone.
function zonedClock(iso: string, timeZone: string): { minutes: number; date: string } | null {
  const instant = new Date(iso);
  if (Number.isNaN(instant.getTime())) return null;
  try {
    const parts = new Intl.DateTimeFormat('en-CA', {
      timeZone, year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
    }).formatToParts(instant);
    const part = (type: string) => parts.find((item) => item.type === type)?.value ?? '';
    return { minutes: Number(part('hour')) * 60 + Number(part('minute')), date: `${part('year')}-${part('month')}-${part('day')}` };
  } catch {
    return null;
  }
}

function minutesToTime(minutes: number): string {
  return `${String(Math.floor(minutes / 60)).padStart(2, '0')}:${String(minutes % 60).padStart(2, '0')}`;
}

interface ClearShiftTarget {
  shift: BoardShift;
  workerName: string;
}

type CopyTarget = 'next' | 'after_next';

type ActionResult = { ok: true } | { ok: false; error: unknown };

export default function TimekeepingSchedule({ audience = 'staff' }: { audience?: 'staff' | 'client' }) {
  const workspaceApi = audience === 'client' ? clientTimekeepingScheduleApi : timekeepingScheduleApi;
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
  const [editingPreset, setEditingPreset] = useState<SchedulePreset | null>(null);
  const [presetError, setPresetError] = useState('');
  const [archiveTarget, setArchiveTarget] = useState<SchedulePreset | null>(null);
  const [archiveError, setArchiveError] = useState('');

  const [bulkPresetId, setBulkPresetId] = useState('');
  const [bulkWorkers, setBulkWorkers] = useState<number[]>([]);
  const [bulkDays, setBulkDays] = useState<string[]>([]);
  const [bulkError, setBulkError] = useState('');
  const [bulkConflicts, setBulkConflicts] = useState<ScheduleConflict[]>([]);

  const [clearShiftTarget, setClearShiftTarget] = useState<ClearShiftTarget | null>(null);
  const [clearShiftReason, setClearShiftReason] = useState('');
  const [clearShiftError, setClearShiftError] = useState('');
  const [clearWeekOpen, setClearWeekOpen] = useState(false);
  const [clearWeekReason, setClearWeekReason] = useState('');
  const [clearWeekError, setClearWeekError] = useState('');
  const [clearWeekDay, setClearWeekDay] = useState('');
  const [suggestError, setSuggestError] = useState('');

  const [copyOpen, setCopyOpen] = useState(false);
  const [copyTarget, setCopyTarget] = useState<CopyTarget>('next');
  const [copyError, setCopyError] = useState('');
  const [copyConflicts, setCopyConflicts] = useState<{ issues: CopyIssue[]; copyable: number } | null>(null);

  const [editTarget, setEditTarget] = useState<ClearShiftTarget | null>(null);
  const [editPresetId, setEditPresetId] = useState('');
  const [editStart, setEditStart] = useState('09:00');
  const [editEnd, setEditEnd] = useState('17:00');
  const [editCrossesMidnight, setEditCrossesMidnight] = useState(false);
  const [editReason, setEditReason] = useState('');
  const [editError, setEditError] = useState('');
  const requestSeqRef = useRef(0);
  // Where focus goes when a dialog closes: the opener, or the status banner
  // after a save removes or disables the opener.
  const returnFocusRef = useRef<HTMLElement | null>(null);
  const statusRef = useRef<HTMLDivElement>(null);

  const loadBoard = useCallback(async (target?: string) => {
    const seq = ++requestSeqRef.current;
    setLoading(true);
    setError('');
    try {
      const data = await workspaceApi.getBoard(target);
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
  }, [workspaceApi]);

  useEffect(() => {
    void loadBoard(weekStart);
  }, [loadBoard, weekStart]);

  // Runs a board write. Errors go back to the caller so each form or dialog
  // shows them next to the control that failed.
  async function runAction(action: () => Promise<string>): Promise<ActionResult> {
    setSaving(true);
    setError('');
    setFeedback('');
    try {
      const message = await action();
      setFeedback(message);
      await loadBoard(weekStart);
      return { ok: true };
    } catch (err) {
      if (errorCode(err) === 'clear_week_changed' || errorCode(err) === 'copy_week_changed') {
        await loadBoard(weekStart);
      }
      return { ok: false, error: err };
    } finally {
      setSaving(false);
    }
  }

  function rememberOpener() {
    returnFocusRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
  }

  function resetPresetForm() {
    setEditingPreset(null);
    setPresetName('');
    setPresetStart('09:00');
    setPresetEnd('17:00');
    setPresetCrossesMidnight(false);
    setPresetEarly('5');
    setPresetError('');
  }

  function startEditPreset(preset: SchedulePreset) {
    setEditingPreset(preset);
    setPresetName(preset.name);
    setPresetStart(minutesToTime(preset.start_time_minutes));
    setPresetEnd(minutesToTime(preset.end_time_minutes));
    setPresetCrossesMidnight(preset.crosses_midnight);
    setPresetEarly(String(preset.early_clock_in_minutes));
    setPresetError('');
  }

  if (loading && !board) {
    return <div className="p-6 text-sm text-neutral-600">Loading the weekly schedule…</div>;
  }

  if (switchedOff) {
    return (
      <div className="p-6">
        <Alert tone="warning">{audience === 'client' ? 'Time tracking is paused for this company.' : "Time tracking isn't turned on for this company yet. Ask an administrator to turn on the Phone clock to schedule shifts."}</Alert>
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
    // An overnight shift ends the next day, earlier on the clock than it starts.
    && (presetCrossesMidnight ? presetEndMinutes < presetStartMinutes : presetEndMinutes > presetStartMinutes);
  const presetHint = presetName.trim() === ''
    ? 'Name the preset to save it.'
    : presetStartMinutes !== null && presetEndMinutes !== null && !presetValid
      ? (presetCrossesMidnight
        ? 'A shift that ends after midnight must end earlier on the clock than it starts.'
        : 'The end time must be after the start time, or check Ends after midnight.')
      : !presetValid ? 'Enter a start, an end and an early window of 0–120 minutes.' : '';
  const bulkValid = bulkPresetId !== '' && bulkWorkers.length > 0 && bulkDays.length > 0;
  const bulkHint = activePresets.length === 0
    ? 'Add a preset first.'
    : bulkPresetId === '' ? 'Choose a preset.' : bulkDays.length === 0 ? 'Choose at least one day.' : bulkWorkers.length === 0 ? 'Choose at least one worker.' : '';
  const allShifts = board.workers.flatMap((worker) => worker.shifts);
  const clearScope = clearWeekDay === '' ? allShifts : allShifts.filter((shift) => shift.work_date === clearWeekDay);
  const clearScopeIds = new Set(clearScope.map((shift) => shift.id));
  const clearableShiftIds = (board.summary.clearable_shift_ids ?? allShifts.filter((shift) => !shift.worked).map((shift) => shift.id))
    .filter((id) => clearScopeIds.has(id))
    .sort((a, b) => a - b);
  const clearableCount = clearableShiftIds.length;
  const keptCount = clearScope.length - clearableCount;
  const activeNames = new Set(activePresets.map((preset) => preset.name.trim().toLowerCase()));
  const missingSuggested = (board.suggested_presets ?? []).filter((preset) => !activeNames.has(preset.name.toLowerCase()));
  const copyTargetStart = copyTarget === 'next' ? board.next_week_start : addDays(board.next_week_start, 7);
  const editStartMinutes = parseTimeToMinutes(editStart);
  const editEndMinutes = parseTimeToMinutes(editEnd);
  const editTimesValid = editStartMinutes !== null && editEndMinutes !== null
    && (editCrossesMidnight ? editEndMinutes < editStartMinutes : editEndMinutes > editStartMinutes);
  const editValid = editReason.trim() !== '' && (editPresetId !== '' || editTimesValid);

  function openEdit(shift: BoardShift, workerName: string) {
    rememberOpener();
    setEditTarget({ shift, workerName });
    setEditPresetId(shift.preset_id && activePresets.some((preset) => preset.id === shift.preset_id) ? String(shift.preset_id) : '');
    // Start the custom times from the shift being changed, in the board's time zone.
    const start = zonedClock(shift.starts_at, board?.timezone ?? 'Pacific/Guam');
    const end = zonedClock(shift.ends_at, board?.timezone ?? 'Pacific/Guam');
    setEditStart(start ? minutesToTime(start.minutes) : '09:00');
    setEditEnd(end ? minutesToTime(end.minutes) : '17:00');
    setEditCrossesMidnight(start && end ? end.date > start.date : false);
    setEditReason('');
    setEditError('');
  }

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
      <div ref={statusRef} tabIndex={-1} className="outline-none">
        {feedback && <Alert tone="success">{feedback}</Alert>}
      </div>

      <div className="grid gap-4 lg:grid-cols-2">
        <Card>
          <CardHeader><CardTitle>Shift presets</CardTitle></CardHeader>
          <CardContent className="space-y-3">
            <form
              className="grid gap-3 sm:grid-cols-2"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                if (!presetValid || presetStartMinutes === null || presetEndMinutes === null || presetEarlyMinutes === null) return;
                const input = {
                  name: presetName.trim(),
                  start_time_minutes: presetStartMinutes,
                  end_time_minutes: presetEndMinutes,
                  crosses_midnight: presetCrossesMidnight,
                  early_clock_in_minutes: presetEarlyMinutes,
                };
                const editing = editingPreset;
                setPresetError('');
                void runAction(async () => {
                  if (editing) {
                    await workspaceApi.updatePreset(editing.id, input);
                    return `Saved ${input.name}. Shifts already scheduled keep their times.`;
                  }
                  await workspaceApi.createPreset(input);
                  return 'Preset added.';
                }).then((result) => {
                  if (result.ok) resetPresetForm();
                  else setPresetError(errorMessage(result.error, 'Could not save the preset.'));
                });
              }}
            >
              {editingPreset && (
                <p className="text-sm font-medium sm:col-span-2" role="status">Editing {editingPreset.name}</p>
              )}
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
              <div className="space-y-2 sm:col-span-2">
                {presetError && <Alert tone="error">{presetError}</Alert>}
                <div className="flex flex-wrap items-center gap-2">
                  <Button type="submit" disabled={!presetValid || saving}>{editingPreset ? 'Save preset' : 'Add preset'}</Button>
                  {editingPreset && <Button type="button" variant="outline" disabled={saving} onClick={resetPresetForm}>Cancel edit</Button>}
                </div>
                {presetHint && <p className="text-xs text-neutral-600">{presetHint}</p>}
              </div>
            </form>
            {missingSuggested.length > 0 && (
              <div className="space-y-2 rounded border border-dashed p-3 text-sm">
                <p className="text-neutral-700">
                  Quick start: add {missingSuggested.map((preset) => `${preset.name} (${formatMinutesOfDay(preset.start_time_minutes)} – ${formatMinutesOfDay(preset.end_time_minutes)})`).join(', ')}.
                  You can edit or archive them later.
                </p>
                <Button
                  type="button"
                  variant="outline"
                  size="sm"
                  className={SMALL_BUTTON}
                  disabled={saving}
                  onClick={() => {
                    setSuggestError('');
                    void runAction(async () => {
                      const result = await workspaceApi.addSuggestedPresets();
                      return result.presets.length === 0
                        ? 'Those presets already exist.'
                        : `Added ${result.presets.map((preset) => preset.name).join(', ')}.`;
                    }).then((result) => {
                      if (!result.ok) setSuggestError(errorMessage(result.error, 'Could not add the suggested presets.'));
                    });
                  }}
                >
                  Add {missingSuggested.map((preset) => preset.name).join(', ')}
                </Button>
                {suggestError && <Alert tone="error">{suggestError}</Alert>}
              </div>
            )}
            <ul className="divide-y text-sm">
              {board.presets.length === 0 && <li className="py-2 text-neutral-600">No presets yet. Add one above to start scheduling.</li>}
              {board.presets.map((preset) => (
                <li key={preset.id} className="flex flex-wrap items-center justify-between gap-2 py-2">
                  <span>
                    <span className="font-medium">{preset.name}</span>{' '}
                    <span className="text-neutral-600">
                      {formatMinutesOfDay(preset.start_time_minutes)} – {formatMinutesOfDay(preset.end_time_minutes)}
                      {preset.crosses_midnight ? ' (next day)' : ''} · clock in from {preset.early_clock_in_minutes} min before
                    </span>
                  </span>
                  {preset.status === 'active' ? (
                    <span className="flex gap-2">
                      <Button
                        variant="outline"
                        size="sm"
                        className={SMALL_BUTTON}
                        disabled={saving}
                        aria-label={`Edit ${preset.name}`}
                        onClick={() => startEditPreset(preset)}
                      >
                        Edit
                      </Button>
                      <Button
                        variant="outline"
                        size="sm"
                        className={SMALL_BUTTON}
                        disabled={saving}
                        aria-label={`Archive ${preset.name}`}
                        onClick={() => {
                          rememberOpener();
                          setArchiveError('');
                          setArchiveTarget(preset);
                        }}
                      >
                        Archive
                      </Button>
                    </span>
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
                setBulkError('');
                setBulkConflicts([]);
                void runAction(async () => {
                  await workspaceApi.createShifts({
                    preset_id: Number(bulkPresetId),
                    employee_ids: bulkWorkers,
                    work_dates: [...bulkDays].sort(),
                  });
                  setBulkWorkers([]);
                  setBulkDays([]);
                  return `Scheduled ${count} ${count === 1 ? 'shift' : 'shifts'}.`;
                }).then((result) => {
                  if (result.ok) return;
                  setBulkError(errorMessage(result.error, 'Could not schedule those shifts.'));
                  setBulkConflicts(scheduleConflicts(result.error));
                });
              }}
            >
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Preset</span>
                <select className={SELECT_CLASS} value={bulkPresetId} onChange={(e) => setBulkPresetId(e.target.value)}>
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
                  {board.workers.length === 0 && <p className="py-2 text-sm text-neutral-600">No active workers in this company yet.</p>}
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
              <div className="space-y-2" aria-live="polite">
                <Button type="submit" disabled={!bulkValid || saving}>
                  Schedule {bulkWorkers.length * bulkDays.length || ''} {bulkWorkers.length * bulkDays.length === 1 ? 'shift' : 'shifts'}
                </Button>
                {bulkHint && <p className="text-xs text-neutral-600">{bulkHint}</p>}
                {bulkError && (
                  <Alert tone="error">
                    {bulkError}
                    {bulkConflicts.length > 0 && (
                      <ul className="mt-1 list-disc pl-5">
                        {bulkConflicts.map((conflict) => (
                          <li key={`${conflict.employee_id}-${conflict.work_date}`}>
                            {conflict.full_name}, {formatBoardDay(conflict.work_date)}
                          </li>
                        ))}
                      </ul>
                    )}
                  </Alert>
                )}
              </div>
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
              <Button variant="outline" size="sm" className={SMALL_BUTTON} onClick={() => setWeekStart(board.previous_week_start)}>Previous week</Button>
              <Button variant="outline" size="sm" className={SMALL_BUTTON} onClick={() => setWeekStart(undefined)}>This week</Button>
              <Button variant="outline" size="sm" className={SMALL_BUTTON} onClick={() => setWeekStart(board.next_week_start)}>Next week</Button>
              <Button
                variant="outline"
                size="sm"
                className={SMALL_BUTTON}
                disabled={allShifts.length === 0 || saving}
                onClick={() => {
                  rememberOpener();
                  setCopyTarget('next');
                  setCopyError('');
                  setCopyConflicts(null);
                  setCopyOpen(true);
                }}
              >
                Copy week
              </Button>
              <Button
                variant="outline"
                size="sm"
                className={SMALL_BUTTON}
                disabled={allShifts.length === 0 || saving}
                onClick={() => {
                  rememberOpener();
                  setClearWeekReason('');
                  setClearWeekError('');
                  setClearWeekDay('');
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
                  <th scope="col" className="sticky left-0 z-10 bg-white py-2 pr-3 dark:bg-neutral-950">Worker</th>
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
                    <th scope="row" className="sticky left-0 z-10 bg-white py-2 pr-3 text-left font-medium dark:bg-neutral-950">
                      {worker.full_name}
                      {worker.flexible_hours && <span className="block text-xs font-normal text-neutral-600">Flexible hours</span>}
                    </th>
                    {board.days.map((day) => {
                      const shifts = worker.shifts.filter((shift) => shift.work_date === day);
                      const leave = leaveOnDay(worker.leave ?? [], day);
                      return (
                        <td key={day} className="py-2 pr-3">
                          {leave.map((item) => (
                            <span
                              key={item.id}
                              className={`mb-1 block rounded px-2 py-1 text-xs font-medium ${item.status === 'approved' ? 'bg-amber-100 text-amber-900' : 'border border-dashed border-neutral-400 text-neutral-700'}`}
                            >
                              {item.status === 'approved' ? 'On leave' : 'Leave requested'} · {item.leave_type_label}
                              {item.partial_day && ` · ${formatShiftRange(item.starts_at, item.ends_at)}`}
                            </span>
                          ))}
                          {shifts.length === 0 && leave.length === 0 && <span className="text-neutral-400" aria-label="No shift">—</span>}
                          <ul className="space-y-2">
                            {shifts.map((shift) => (
                              <li key={shift.id} className="rounded border p-2">
                                <span className="block font-medium">{formatShiftRange(shift.starts_at, shift.ends_at)}</span>
                                {shift.preset_name && <span className="block text-xs text-neutral-600">{shift.preset_name}</span>}
                                {shift.worked ? (
                                  <Badge variant="success">Worked</Badge>
                                ) : (
                                  <span className="mt-1 flex gap-3">
                                    <button
                                      type="button"
                                      className="min-h-11 text-xs font-medium text-primary-700 underline underline-offset-2"
                                      aria-label={`Change ${worker.full_name}'s shift on ${formatBoardDay(shift.work_date)}`}
                                      onClick={() => openEdit(shift, worker.full_name)}
                                    >
                                      Change
                                    </button>
                                    <button
                                      type="button"
                                      className="min-h-11 text-xs font-medium text-red-700 underline underline-offset-2"
                                      onClick={() => {
                                        rememberOpener();
                                        setClearShiftReason('');
                                        setClearShiftError('');
                                        setClearShiftTarget({ shift, workerName: worker.full_name });
                                      }}
                                    >
                                      Clear shift
                                    </button>
                                  </span>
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

      <Dialog open={clearShiftTarget !== null} onOpenChange={(open) => { if (!open && !saving) setClearShiftTarget(null); }} returnFocusRef={returnFocusRef}>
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
          {clearShiftError && <Alert tone="error">{clearShiftError}</Alert>}
          <DialogFooter>
            <Button variant="outline" disabled={saving} onClick={() => setClearShiftTarget(null)}>Keep shift</Button>
            <Button
              disabled={saving || clearShiftReason.trim() === '' || clearShiftTarget === null}
              onClick={() => {
                const target = clearShiftTarget;
                if (!target) return;
                setClearShiftError('');
                void runAction(async () => {
                  await workspaceApi.clearShift(target.shift.id, clearShiftReason.trim());
                  return `Cleared ${target.workerName}'s shift.`;
                }).then((result) => {
                  if (result.ok) {
                    // The Clear shift button is gone now; land on the status banner.
                    returnFocusRef.current = statusRef.current;
                    setClearShiftTarget(null);
                  } else {
                    setClearShiftError(errorMessage(result.error, 'Could not clear the shift.'));
                  }
                });
              }}
            >
              Clear shift
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={clearWeekOpen} onOpenChange={(open) => { if (!saving) setClearWeekOpen(open); }} returnFocusRef={returnFocusRef}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>{clearWeekDay === '' ? `Clear the week of ${formatBoardDay(board.week_start)}?` : `Clear ${formatBoardDay(clearWeekDay)}?`}</DialogTitle>
            <DialogDescription>
              {clearableCount} {clearableCount === 1 ? 'shift' : 'shifts'} without recorded work will be cleared.
              {keptCount > 0 && ` ${keptCount} ${keptCount === 1 ? 'shift has' : 'shifts have'} recorded work and will stay.`}
              {' '}Cleared shifts stay in the history with your reason.
            </DialogDescription>
          </DialogHeader>
          <label className="block text-sm">
            <span className="mb-1 block font-medium">Days</span>
            <select className={SELECT_CLASS} value={clearWeekDay} onChange={(e) => setClearWeekDay(e.target.value)}>
              <option value="">The whole week</option>
              {board.days.map((day) => <option key={day} value={day}>{formatBoardDay(day)} only</option>)}
            </select>
          </label>
          <label className="block text-sm">
            <span className="mb-1 block font-medium">Reason</span>
            <Input value={clearWeekReason} onChange={(e) => setClearWeekReason(e.target.value)} placeholder="Test week" maxLength={500} />
          </label>
          {clearWeekError && <Alert tone="error">{clearWeekError}</Alert>}
          <DialogFooter>
            <Button variant="outline" disabled={saving} onClick={() => setClearWeekOpen(false)}>Keep the week</Button>
            <Button
              disabled={saving || clearWeekReason.trim() === '' || clearableCount === 0}
              onClick={() => {
                setClearWeekError('');
                void runAction(async () => {
                  const result = await workspaceApi.clearWeek({
                    week_start: board.week_start,
                    reason: clearWeekReason.trim(),
                    expected_count: clearableCount,
                    expected_clearable_shift_ids: clearableShiftIds,
                    ...(clearWeekDay ? { work_date: clearWeekDay } : {}),
                  });
                  const kept = result.kept_worked_count > 0 ? ` Kept ${result.kept_worked_count} with recorded work.` : '';
                  return `Cleared ${result.cleared_count} ${result.cleared_count === 1 ? 'shift' : 'shifts'}.${kept}`;
                }).then((result) => {
                  // Close only on success; on an error the dialog and the typed reason stay.
                  if (result.ok) {
                    returnFocusRef.current = statusRef.current;
                    setClearWeekOpen(false);
                  } else {
                    setClearWeekError(errorMessage(result.error, 'Could not clear the week.'));
                  }
                });
              }}
            >
              Clear {clearableCount} {clearableCount === 1 ? 'shift' : 'shifts'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={copyOpen} onOpenChange={(open) => { if (!saving) setCopyOpen(open); }} returnFocusRef={returnFocusRef}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>Copy the week of {formatBoardDay(board.week_start)}</DialogTitle>
            <DialogDescription>
              {allShifts.length} {allShifts.length === 1 ? 'shift' : 'shifts'} will be copied to the same weekdays and times. Nothing already scheduled changes.
            </DialogDescription>
          </DialogHeader>
          <fieldset className="space-y-1 text-sm">
            <legend className="mb-1 font-medium">Copy into</legend>
            {(['next', 'after_next'] as const).map((option) => (
              <label key={option} className="flex min-h-11 items-center gap-2">
                <input
                  type="radio"
                  name="copy-target"
                  className="h-4 w-4"
                  checked={copyTarget === option}
                  onChange={() => { setCopyTarget(option); setCopyConflicts(null); setCopyError(''); }}
                />
                Week of {formatBoardDay(option === 'next' ? board.next_week_start : addDays(board.next_week_start, 7))}
              </label>
            ))}
          </fieldset>
          {copyError && (
            <Alert tone="error">
              {copyError}
              {copyConflicts && copyConflicts.issues.length > 0 && (
                <ul className="mt-1 list-disc pl-5">
                  {copyConflicts.issues.map((issue) => (
                    <li key={issue.source_scheduled_shift_id}>
                      {issue.full_name}, {formatBoardDay(issue.work_date)}: {COPY_ISSUE_LABELS[issue.reason] ?? issue.reason}
                    </li>
                  ))}
                </ul>
              )}
            </Alert>
          )}
          <DialogFooter>
            <Button variant="outline" disabled={saving} onClick={() => setCopyOpen(false)}>Cancel</Button>
            <Button
              disabled={saving || allShifts.length === 0 || (copyConflicts !== null && copyConflicts.copyable === 0)}
              onClick={() => {
                const skip = copyConflicts !== null && copyConflicts.issues.length > 0;
                setCopyError('');
                void runAction(async () => {
                  const result = await workspaceApi.copyWeek({
                    source_week_start: board.week_start,
                    target_week_start: copyTargetStart,
                    expected_count: allShifts.length,
                    ...(skip ? { skip_conflicts: true } : {}),
                  });
                  const skipped = result.skipped.length > 0 ? ` Skipped ${result.skipped.length} that conflicted.` : '';
                  return `Copied ${result.created_count} ${result.created_count === 1 ? 'shift' : 'shifts'} into the week of ${formatBoardDay(result.target_week_start)}.${skipped}`;
                }).then((result) => {
                  if (result.ok) {
                    returnFocusRef.current = statusRef.current;
                    setCopyOpen(false);
                    setCopyConflicts(null);
                  } else {
                    setCopyError(errorMessage(result.error, 'Could not copy the week.'));
                    const found = copyIssues(result.error);
                    setCopyConflicts(found.issues.length > 0 ? found : null);
                  }
                });
              }}
            >
              {copyConflicts && copyConflicts.issues.length > 0
                ? `Copy ${copyConflicts.copyable}, skip ${copyConflicts.issues.length}`
                : `Copy ${allShifts.length} ${allShifts.length === 1 ? 'shift' : 'shifts'}`}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={editTarget !== null} onOpenChange={(open) => { if (!open && !saving) setEditTarget(null); }} returnFocusRef={returnFocusRef}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>Change this shift</DialogTitle>
            <DialogDescription>
              {editTarget && `${editTarget.workerName}, ${formatBoardDay(editTarget.shift.work_date)}, now ${formatShiftRange(editTarget.shift.starts_at, editTarget.shift.ends_at)}. The old shift is cleared with your reason and a new one is scheduled.`}
            </DialogDescription>
          </DialogHeader>
          <label className="block text-sm">
            <span className="mb-1 block font-medium">New times</span>
            <select className={SELECT_CLASS} value={editPresetId} onChange={(e) => setEditPresetId(e.target.value)}>
              <option value="">Custom times</option>
              {activePresets.map((preset) => (
                <option key={preset.id} value={preset.id}>
                  {preset.name} ({formatMinutesOfDay(preset.start_time_minutes)} – {formatMinutesOfDay(preset.end_time_minutes)})
                </option>
              ))}
            </select>
          </label>
          {editPresetId === '' && (
            <div className="grid gap-3 sm:grid-cols-2">
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Starts</span>
                <Input type="time" value={editStart} onChange={(e) => setEditStart(e.target.value)} />
              </label>
              <label className="block text-sm">
                <span className="mb-1 block font-medium">Ends</span>
                <Input type="time" value={editEnd} onChange={(e) => setEditEnd(e.target.value)} />
              </label>
              <label className="flex min-h-11 items-center gap-2 text-sm sm:col-span-2">
                <input type="checkbox" className="h-4 w-4" checked={editCrossesMidnight} onChange={(e) => setEditCrossesMidnight(e.target.checked)} />
                Ends after midnight
              </label>
            </div>
          )}
          <label className="block text-sm">
            <span className="mb-1 block font-medium">Reason</span>
            <Input value={editReason} onChange={(e) => setEditReason(e.target.value)} placeholder="Swapped with closing" maxLength={500} />
          </label>
          {editError && <Alert tone="error">{editError}</Alert>}
          <DialogFooter>
            <Button variant="outline" disabled={saving} onClick={() => setEditTarget(null)}>Keep shift</Button>
            <Button
              disabled={saving || !editValid || editTarget === null}
              onClick={() => {
                const target = editTarget;
                if (!target) return;
                const template = editPresetId !== ''
                  ? { preset_id: Number(editPresetId) }
                  : {
                    start_time_minutes: editStartMinutes ?? 0,
                    end_time_minutes: editEndMinutes ?? 0,
                    crosses_midnight: editCrossesMidnight,
                    early_clock_in_minutes: target.shift.early_clock_in_minutes,
                  };
                setEditError('');
                void runAction(async () => {
                  await workspaceApi.replaceShift(target.shift.id, { ...template, reason: editReason.trim() });
                  return `Changed ${target.workerName}'s shift on ${formatBoardDay(target.shift.work_date)}.`;
                }).then((result) => {
                  if (result.ok) {
                    returnFocusRef.current = statusRef.current;
                    setEditTarget(null);
                  } else {
                    setEditError(errorMessage(result.error, 'Could not change the shift.'));
                  }
                });
              }}
            >
              Save change
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={archiveTarget !== null} onOpenChange={(open) => { if (!open && !saving) setArchiveTarget(null); }} returnFocusRef={returnFocusRef}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>Archive {archiveTarget?.name}?</DialogTitle>
            <DialogDescription>
              It can no longer be used for new shifts. Shifts already scheduled from it stay as they are.
            </DialogDescription>
          </DialogHeader>
          {archiveError && <Alert tone="error">{archiveError}</Alert>}
          <DialogFooter>
            <Button variant="outline" disabled={saving} onClick={() => setArchiveTarget(null)}>Keep preset</Button>
            <Button
              disabled={saving || archiveTarget === null}
              onClick={() => {
                const target = archiveTarget;
                if (!target) return;
                setArchiveError('');
                void runAction(async () => {
                  await workspaceApi.archivePreset(target.id);
                  return `Archived ${target.name}.`;
                }).then((result) => {
                  if (result.ok) {
                    returnFocusRef.current = statusRef.current;
                    if (editingPreset?.id === target.id) resetPresetForm();
                    setArchiveTarget(null);
                  } else {
                    setArchiveError(errorMessage(result.error, 'Could not archive the preset.'));
                  }
                });
              }}
            >
              Archive preset
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
