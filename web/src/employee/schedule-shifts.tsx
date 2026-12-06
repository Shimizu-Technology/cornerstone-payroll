import type { ReactElement } from 'react';
import { CalendarDays, ChevronLeft, ChevronRight } from 'lucide-react';
import type { ClockScheduleWindow, MyScheduleWeek, ShiftAttendanceStatus, WorkerScheduledShift } from './schedule-contracts';
import { Card, Chip, EmpButton, FormMessage, Placeholder } from './ui';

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
  if (shift.state === 'past') return <Chip tone="neutral">Not clocked</Chip>;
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
  return (
    <Card title="My upcoming shifts">
      {shifts.length > 0 ? (
        <ul className="divide-y divide-[var(--border)]">
          {shifts.map((shift) => <ShiftLine key={shift.id} shift={shift} showDay />)}
        </ul>
      ) : (
        <Placeholder icon={CalendarDays} title="No upcoming shifts">
          <p>When your manager schedules you, your shifts show here.</p>
        </Placeholder>
      )}
    </Card>
  );
}

export function MyScheduleCard({
  week,
  onWeekChange,
  loading,
}: {
  week: MyScheduleWeek;
  onWeekChange: (weekStart: string) => void;
  loading: boolean;
}): ReactElement {
  const total = week.days.reduce((sum, day) => sum + day.shifts.reduce((inner, shift) => inner + shift.durationSeconds, 0), 0);
  return (
    <Card title="My schedule">
      <div className="mb-2 flex items-center justify-between gap-2">
        <EmpButton variant="quiet" aria-label="Previous week" disabled={loading} onClick={() => onWeekChange(week.previousWeekStart)}>
          <ChevronLeft aria-hidden="true" className="size-5" />
        </EmpButton>
        <p className="text-center text-sm font-semibold" aria-live="polite">
          {dayLabel(week.weekStart, { month: 'short', day: 'numeric' })} – {dayLabel(week.weekEnd, { month: 'short', day: 'numeric' })}
          <span className="emp-muted block text-xs font-normal">{hoursLabel(total)} scheduled</span>
        </p>
        <EmpButton variant="quiet" aria-label="Next week" disabled={loading} onClick={() => onWeekChange(week.nextWeekStart)}>
          <ChevronRight aria-hidden="true" className="size-5" />
        </EmpButton>
      </div>
      <ul className="divide-y divide-[var(--border)]">
        {week.days.map((day) => (
          <li key={day.date} className="py-2">
            <p className="text-sm font-semibold">
              {dayLabel(day.date)}
              {day.date === week.today && <span className="emp-muted font-normal"> · Today</span>}
            </p>
            {day.shifts.length > 0 ? (
              <ul>
                {day.shifts.map((shift) => <ShiftLine key={shift.id} shift={shift} showDay={false} />)}
              </ul>
            ) : (
              <p className="emp-muted text-sm">Off</p>
            )}
          </li>
        ))}
      </ul>
    </Card>
  );
}

/** What a clock-in right now would do, from the clock status's schedule window. */
export function ScheduleWindowNote({ window }: { window: ClockScheduleWindow }): ReactElement {
  const shift = window.todayShifts.find((item) => item.id === window.nextShift?.id) ?? window.nextShift;
  return (
    <FormMessage tone="info">
      <span className="block font-semibold">
        {shift ? `Next shift: ${dayLabel(shift.workDate)}, ${clockTime(shift.startsAt)} – ${clockTime(shift.endsAt)}` : 'No shift scheduled today'}
      </span>
      <span className="block">{window.message}</span>
    </FormMessage>
  );
}
