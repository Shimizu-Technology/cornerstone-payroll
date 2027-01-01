import api from './api';
import { breakDisplayName } from '@/lib/timekeeping-break-names';
import { formatBoardDay, formatGuamTime, isoToGuamLocal, type AttendanceSummary } from './timekeeping-schedule';

export type TodayAttentionCategoryKey =
  | 'open_clocks'
  | 'pending_time_and_overtime'
  | 'missing_work_categories'
  | 'cutoff_problems'
  | 'leave'
  | 'locked_pins'
  | 'statement_requests';

export type TodayAttentionSeverity = 'critical' | 'warning' | 'info';

export interface TodayAttentionItem {
  category: TodayAttentionCategoryKey;
  title: string;
  count: number;
  severity: TodayAttentionSeverity;
  summary: string;
  review_path: string;
  review_label: string;
  details: Record<string, unknown>;
}

export interface WhosWorkingShiftRow {
  employee_id: number;
  full_name: string;
  shift_id: string;
  status: 'working' | 'on_break';
  clocked_in_at: string;
  elapsed_seconds: number;
  /** This and everything below marked optional is left out for a view-only row. */
  worked_seconds_so_far?: number;
  /** During an open unpaid lunch: worked time as of the lunch's start (display only). Null otherwise. */
  worked_seconds_before_break?: number | null;
  on_break_since?: string | null;
  break_elapsed_seconds?: number | null;
  break_type?: string | null;
  /** The company's name for the break, when it has one (W-B1). */
  break_type_label?: string | null;
  work_category_id?: string | null;
  work_category_name: string | null;
  site_name?: string | null;
  stale?: boolean;
  stale_reason?: string | null;
  attendance?: AttendanceSummary | null;
  /** Outside this person's review groups: they see who is in and whether they're on a break, nothing more. */
  view_only?: boolean;
  /** The viewer's own shift: nobody clocks themselves out from these pages. */
  own_record?: boolean;
  /** On a view-only row open too long: who can fix the clock-out. Empty when nobody reviews this person yet. */
  ask_names?: string[];
}

/** Scheduled and not clocked in. Only ever people in this person's own review groups. */
export interface WhosWorkingScheduledRow {
  employee_id: number;
  full_name: string;
  state: 'starting' | 'late' | 'missed' | 'upcoming';
  scheduled_shift: {
    id: string;
    work_date: string;
    starts_at: string;
    ends_at: string;
    duration_seconds: number;
  };
}

export interface WhosWorkingBoardData {
  company_id: number;
  timezone: string;
  as_of: string;
  work_date: string;
  review_groups_assigned?: boolean;
  /** A firm owner or admin: everyone clocked in is listed, whatever the review group. */
  whole_team?: boolean;
  /** The company's long-break limits in seconds, by break type. */
  long_break_limits?: Record<string, number>;
  /** The company asks workers whether they worked through lunch. */
  meal_relief_question?: boolean;
  working: WhosWorkingShiftRow[];
  scheduled_not_clocked_in: WhosWorkingScheduledRow[];
  summary: {
    total_clocked_in?: number;
    working_count: number;
    on_break_count: number;
    stale_count?: number;
    starting_count: number;
    late_count: number;
    missed_count: number;
    upcoming_count: number;
  };
}

export interface TimekeepingTodayPayload {
  company_id: number;
  scope: 'staff' | 'supervisor';
  timezone: string;
  as_of: string;
  work_date: string;
  review_groups_assigned: boolean;
  attention_count: number;
  attention_items: TodayAttentionItem[];
  categories: TodayAttentionItem[];
  whos_working: WhosWorkingBoardData;
}

export interface TimekeepingTodayApi {
  getToday: () => Promise<TimekeepingTodayPayload>;
  getWhosWorking: () => Promise<WhosWorkingBoardData>;
}

export const staffTimekeepingTodayApi: TimekeepingTodayApi = {
  getToday: () => api.get<TimekeepingTodayPayload>('/admin/timekeeping_today'),
  getWhosWorking: () => api.get<WhosWorkingBoardData>('/admin/timekeeping_today/whos_working'),
};

export const supervisorTimekeepingTodayApi: TimekeepingTodayApi = {
  getToday: () => api.get<TimekeepingTodayPayload>('/supervisor/today'),
  getWhosWorking: () => api.get<WhosWorkingBoardData>('/supervisor/whos_working'),
};

/** A client portal manager's live board: their own company only, every worker in it. */
export const getClientWhosWorking = (): Promise<WhosWorkingBoardData> =>
  api.get<WhosWorkingBoardData>('/client/timekeeping_team/whos_working');

/**
 * Who's clocked in at the firm's own company, for Tax Home. The same read and the same access check as the
 * review page's board: it refuses anyone who can't see that company there.
 */
export const getFirmWhosWorking = (companyId: number, signal?: AbortSignal): Promise<WhosWorkingBoardData> =>
  api.get<WhosWorkingBoardData>('/admin/timekeeping_today/whos_working', undefined, { companyId, signal });

/** Scheduled people who should be in by now, so "upcoming" later-today shifts don't count. */
export function notInYetCount(data: WhosWorkingBoardData): number {
  return data.scheduled_not_clocked_in.filter((row) => row.state !== 'upcoming').length;
}

/**
 * How long an open break had run when the answer was made: the server's count, or worked out from
 * the break's start and the answer's time when the count is missing. Null when there is no open break.
 */
export function breakSecondsAsOf(
  row: { break_elapsed_seconds?: number | null; on_break_since?: string | null },
  asOf: string,
): number | null {
  if (row.break_elapsed_seconds != null && Number.isFinite(row.break_elapsed_seconds)) return row.break_elapsed_seconds;
  if (!row.on_break_since) return null;
  const seconds = (Date.parse(asOf) - Date.parse(row.on_break_since)) / 1000;
  return Number.isFinite(seconds) ? Math.max(0, seconds) : null;
}

export function formatElapsedDuration(seconds: number | null | undefined): string {
  if (seconds == null || !Number.isFinite(seconds)) return '0m';
  const safe = Math.max(0, Math.floor(seconds));
  const totalMinutes = Math.floor(safe / 60);
  if (totalMinutes < 1) return '< 1m';
  const hours = Math.floor(totalMinutes / 60);
  const minutes = totalMinutes % 60;
  if (hours === 0) return `${minutes}m`;
  if (minutes === 0) return `${hours}h`;
  return `${hours}h ${minutes}m`;
}

export function getProjectedOvertimeHours(item: TodayAttentionItem): number | null {
  if (item.category !== 'pending_time_and_overtime') return null;
  const raw = item.details?.projected_overtime_hours;
  if (typeof raw !== 'number' || !Number.isFinite(raw) || raw < 0) return null;
  return raw;
}

export function formatProjectedOvertimeHours(hours: number): string {
  const normalized = Number(hours.toFixed(2));
  return `${normalized}h`;
}

/**
 * A break's name on Today: the company's configured name when there is one, else the built-in word
 * the worker's Phone and Kiosk use (WG-Fix-2).
 */
export function formatBreakLabel(breakType: string | null, configuredName?: string | null): string {
  return breakDisplayName(breakType, configuredName, 'Break');
}

/** Show the day only when the start was before the board's current Guam day. */
export function formatWorkingSince(startedAt: string, asOf: string): string {
  const startDay = isoToGuamLocal(startedAt).slice(0, 10);
  const boardDay = isoToGuamLocal(asOf).slice(0, 10);
  const time = formatGuamTime(startedAt);
  if (startDay >= boardDay) return time;

  // Date-only ISO strings parse as UTC, so this compares calendar days without a browser time zone.
  const daysAgo = (Date.parse(boardDay) - Date.parse(startDay)) / 86_400_000;
  return daysAgo === 1 ? `yesterday ${time}` : `${formatBoardDay(startDay)}, ${time}`;
}

/** The server's rule for a shift open too long (12 hours): it was probably never clocked out. */
export function isForgottenClockOut(row: { stale_reason?: string | null }): boolean {
  return row.stale_reason === 'overdue_auto_close';
}

/** "Started yesterday at 1:00 PM": always names the day, so a long shift can't read as this morning's. */
export function formatShiftStarted(startedAt: string, asOf: string): string {
  const startDay = isoToGuamLocal(startedAt).slice(0, 10);
  const boardDay = isoToGuamLocal(asOf).slice(0, 10);
  const daysAgo = Math.round((Date.parse(boardDay) - Date.parse(startDay)) / 86_400_000);
  const day = daysAgo <= 0 ? 'today' : daysAgo === 1 ? 'yesterday' : formatBoardDay(startDay);
  return `Started ${day} at ${formatGuamTime(startedAt)}.`;
}

/** Who to ask, for someone who can see the shift but may not clock this person out. Null when they may. */
export function whoCanFixClockOut(row: Pick<WhosWorkingShiftRow, 'view_only' | 'own_record' | 'ask_names'>): string | null {
  if (row.own_record) return 'This is your own shift. Ask another manager to fix it.';
  if (!row.view_only) return null;
  const names = row.ask_names ?? [];
  if (names.length === 0) return 'Nobody approves their time yet, so nobody can fix this here.';
  const list = names.length === 1 ? names[0] : `${names.slice(0, -1).join(', ')} or ${names[names.length - 1]}`;
  return `Ask ${list} to fix it.`;
}

export function formatStaleReason(reason: string | null): string {
  switch (reason) {
    case 'overdue_auto_close':
      return 'May have forgotten to clock out';
    case 'approaching_auto_close':
      return 'Automatic clock-out due soon';
    case 'schedule':
      return 'Still clocked in past scheduled end';
    case 'long_unscheduled':
      return 'Long shift with no set schedule';
    case 'elapsed':
      return 'Clocked in for a long time';
    default:
      return 'Check clock-out time';
  }
}
