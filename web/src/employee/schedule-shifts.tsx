import type { ReactElement } from 'react';
import { CalendarDays, ChevronLeft, ChevronRight } from 'lucide-react';
import type { ClockScheduleWindow, MyScheduleWeek, ShiftAttendanceStatus, WorkerScheduledShift } from './schedule-contracts';
import { Card, Chip, EmpButton, FormMessage, Placeholder } from './ui';
import { useIsContractor } from './contexts';

const TIME_ZONE = 'Pacific/Guam';

function clockTime(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  return new Intl.DateTimeFormat('en-US', { timeZone: TIME_ZONE, hour: 'numeric', minute: '2-digit' }).format(date);
}

// Schedule dates are Guam calendar dates; format them as plain dates so the
// phone's own time zone never moves a shift to another day.
function dayLabel(date: string, options: Intl.DateTimeFormatOptions = { weekday: 'short', month: 'short', day: 'numeric' }): string {
  const parsed = new Date(`${date}T00:00:00Z`);
  if (Number.isNaN(parsed.getTime())) return date;
  return new Intl.DateTimeFormat('en-US', { ...options, timeZone: 'UTC' }).format(parsed);
}

function hoursLabel(seconds: number): string {
  const hours = seconds / 3600;
  return `${Number.isInteger(hours) ? hours : hours.toFixed(1)} h`;
}

const ATTENDANCE_TEXT: Record<ShiftAttendanceStatus, string> = {
  early: 'Clocked in early',
  on_time: 'On time',
  late: 'Clocked in late',
  unscheduled: 'Worked',
};

function ShiftStatus({ shift }: { shift: WorkerScheduledShift }): ReactElement | null {
  if (shift.attendanceStatus) {
    return <Chip tone={shift.attendanceStatus === 'late' ? 'warn' : 'good'}>{ATTENDANCE_TEXT[shift.attendanceStatus]}</Chip>;
  }
  if (shift.state === 'in_progress') return <Chip tone="brand">Now</Chip>;
  if (shift.state === 'past') return <Chip tone="neutral">No clock-in recorded</Chip>;
  return null;
}

function ShiftLine({ shift, showDay }: { shift: WorkerScheduledShift; showDay: boolean }): ReactElement {
  return (
    <li className="flex min-h-11 flex-wrap items-center justify-between gap-2 py-2 text-sm">
      <span className="min-w-0">
        {showDay && <span className="block font-semibold">{dayLabel(shift.workDate, { weekday: 'long', month: 'short', day: 'numeric' })}</span>}
        <span className={showDay ? 'block' : 'block font-semibold'}>
          {clockTime(shift.startsAt)} – {clockTime(shift.endsAt)}
          {shift.crossesMidnight ? ' (next day)' : ''}
        </span>
        <span className="emp-muted block text-xs">
          {hoursLabel(shift.durationSeconds)} · clock in from {clockTime(shift.earliestClockInAt)}
        </span>
      </span>
      <ShiftStatus shift={shift} />
    </li>
  );
}

export function UpcomingShiftsCard({ shifts }: { shifts: WorkerScheduledShift[] }): ReactElement {
  const contractor = useIsContractor();
  return (
    <Card title="My upcoming shifts">
      {shifts.length > 0 ? (
        <ul className="divide-y divide-neutral-200">
          {shifts.map((shift) => <ShiftLine key={shift.id} shift={shift} showDay />)}
        </ul>
      ) : (
        <Placeholder icon={CalendarDays} title="No upcoming shifts">
          <p>{contractor ? 'When the company schedules you, your shifts show here.' : 'When your manager schedules you, your shifts show here.'}</p>
        </Placeholder>
      )}
    </Card>
  );
}

/** The next shift when it falls after the week on screen and that week has none left to work. */
// eslint-disable-next-line react-refresh/only-export-components
export function nextShiftAfter(week: MyScheduleWeek, upcoming: WorkerScheduledShift[]): WorkerScheduledShift | null {
  const showingThisWeek = week.today >= week.weekStart && week.today <= week.weekEnd;
  const next = upcoming[0];
  return showingThisWeek && next && next.workDate > week.weekEnd ? next : null;
}

export function NextShiftLine({ shift }: { shift: WorkerScheduledShift }): ReactElement {
  return (
    <FormMessage tone="info">
      <span className="font-semibold">Next shift:</span>{` ${dayLabel(shift.workDate, { weekday: 'long', month: 'short', day: 'numeric' })}, ${clockTime(shift.startsAt)} – ${clockTime(shift.endsAt)}`}
    </FormMessage>
  );
}

/**
 * One Guam week. While another week loads, this one stays on screen with an
 * inline note, and the arrows keep focus (aria-disabled, not disabled). A
 * failed week load keeps the arrows and offers a way back to this week.
 */
export function MyScheduleCard({
  week,
  onWeekChange,
  loading,
  loadFailed = false,
  onRetry,
}: {
  week: MyScheduleWeek;
  onWeekChange: (weekStart: string | undefined) => void;
  loading: boolean;
  loadFailed?: boolean;
  onRetry?: () => void;
}): ReactElement {
  const total = week.days.reduce((sum, day) => sum + day.shifts.reduce((inner, shift) => inner + shift.durationSeconds, 0), 0);
  const showingThisWeek = week.today >= week.weekStart && week.today <= week.weekEnd;
  const go = (target: string | undefined) => {
    if (!loading) onWeekChange(target);
  };
  return (
    <Card title="Your week">
      <div className="mb-2 flex items-center justify-between gap-2">
        <EmpButton variant="quiet" aria-label="Previous week" aria-disabled={loading || undefined} onClick={() => go(week.previousWeekStart)}>
          <ChevronLeft aria-hidden="true" className="size-5" />
        </EmpButton>
        <p className="text-center text-sm font-semibold">
          {dayLabel(week.weekStart, { month: 'short', day: 'numeric' })} – {dayLabel(week.weekEnd, { month: 'short', day: 'numeric' })}
          <span className="emp-muted block text-xs font-normal">{hoursLabel(total)} scheduled</span>
        </p>
        <EmpButton variant="quiet" aria-label="Next week" aria-disabled={loading || undefined} onClick={() => go(week.nextWeekStart)}>
          <ChevronRight aria-hidden="true" className="size-5" />
        </EmpButton>
      </div>
      <p className="emp-muted min-h-5 text-center text-xs" role="status">{loading ? 'Loading that week…' : ''}</p>
      {loadFailed && (
        <div className="mb-2 space-y-2">
          <FormMessage tone="bad">We couldn&apos;t load that week. This is still the week shown above.</FormMessage>
          <div className="flex flex-wrap gap-2">
            {onRetry && <EmpButton variant="secondary" onClick={onRetry}>Try again</EmpButton>}
            {!showingThisWeek && <EmpButton variant="quiet" onClick={() => go(undefined)}>Back to this week</EmpButton>}
          </div>
        </div>
      )}
      {!loadFailed && !showingThisWeek && (
        <div className="mb-2 flex justify-center">
          <EmpButton variant="quiet" onClick={() => go(undefined)}>Back to this week</EmpButton>
        </div>
      )}
      <ul className="divide-y divide-neutral-200">
        {week.days.map((day) => (
          <li key={day.date} className="py-2">
            <p className="text-sm font-semibold">
              {dayLabel(day.date)}
              {day.date === week.today && <span className="emp-muted font-normal"> · Today</span>}
            </p>
            {day.approvedLeave.map((leave) => (
              <p key={leave.id} className="mt-1">
                <Chip tone="warn">
                  Approved leave · {leave.leaveTypeLabel}
                  {leave.partialDay ? ` · ${clockTime(leave.startsAt)} – ${clockTime(leave.endsAt)}` : ''}
                </Chip>
              </p>
            ))}
            {day.shifts.length > 0 ? (
              <ul>
                {day.shifts.map((shift) => <ShiftLine key={shift.id} shift={shift} showDay={false} />)}
              </ul>
            ) : (
              day.approvedLeave.length === 0 && <p className="emp-muted text-sm">Off</p>
            )}
          </li>
        ))}
      </ul>
    </Card>
  );
}

function windowHeading(window: ClockScheduleWindow): string {
  const range = (shift: WorkerScheduledShift) => `${clockTime(shift.startsAt)} – ${clockTime(shift.endsAt)}`;
  // A shift open right now (including last night's overnight shift) comes first.
  if (window.matchedShift) return `Your shift: ${range(window.matchedShift)}`;
  if (window.nextShift) return `Next shift: ${dayLabel(window.nextShift.workDate)}, ${range(window.nextShift)}`;
  const lastToday = window.todayShifts[window.todayShifts.length - 1];
  if (lastToday) return `Today's shift: ${range(lastToday)}`;
  return 'No shift scheduled today';
}

/** What a clock-in right now would do, from the clock status's schedule window. */
export function ScheduleWindowNote({ window }: { window: ClockScheduleWindow }): ReactElement {
  return (
    <FormMessage tone="info">
      <span className="block font-semibold">{windowHeading(window)}</span>
      {/* "Your shift runs 11:30 AM to 8:00 PM." repeats the heading. */}
      {!(window.matchedShift && window.message.startsWith('Your shift runs ')) && <span className="block">{window.message}</span>}
    </FormMessage>
  );
}
