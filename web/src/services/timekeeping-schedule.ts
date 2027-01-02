import api from '@/services/api';
import type { TimekeepingShortLunch } from '@/lib/short-lunch';

export type AttendanceStatus = 'early' | 'on_time' | 'late' | 'unscheduled';

export interface SchedulePreset {
  id: number;
  name: string;
  start_time_minutes: number;
  end_time_minutes: number;
  crosses_midnight: boolean;
  early_clock_in_minutes: number;
  status: 'active' | 'archived';
  archived_at: string | null;
}

export interface BoardShift {
  id: number;
  employee_id: number;
  work_date: string;
  starts_at: string;
  ends_at: string;
  early_clock_in_minutes: number;
  preset_id: number | null;
  preset_name: string | null;
  status: 'scheduled' | 'cleared';
  worked: boolean;
  cleared_at: string | null;
  clear_reason: string | null;
}

export interface BoardLeave {
  id: number;
  status: 'pending' | 'approved';
  leave_type: string;
  leave_type_label: string;
  start_date: string;
  end_date: string;
  partial_day: boolean;
  starts_at: string;
  ends_at: string;
}

export interface BoardWorker {
  employee_id: number;
  full_name: string;
  status: string;
  flexible_hours: boolean;
  shifts: BoardShift[];
  leave?: BoardLeave[];
}

export interface SuggestedPreset {
  name: string;
  start_time_minutes: number;
  end_time_minutes: number;
  crosses_midnight: boolean;
}

export interface ScheduleBoard {
  company_id: number;
  timezone: string;
  week_start: string;
  week_end: string;
  previous_week_start: string;
  next_week_start: string;
  today: string;
  workweek_starts_on_weekday: number;
  days: string[];
  presets: SchedulePreset[];
  suggested_presets?: SuggestedPreset[];
  workers: BoardWorker[];
  summary: {
    scheduled_count: number;
    scheduled_seconds: number;
    worked_count: number;
    clearable_shift_ids?: number[];
  };
}

export interface ScheduledShiftSummary {
  id: string;
  work_date: string;
  starts_at: string;
  ends_at: string;
  early_clock_in_minutes: number;
  earliest_clock_in_at: string;
  duration_seconds: number;
  crosses_midnight: boolean;
}

export interface AttendanceSummary {
  status: AttendanceStatus;
  capture_channel: 'phone' | 'staff_assisted' | 'worker_recovery';
  flexible_hours: boolean;
  unscheduled_review_required: boolean;
  scheduled_shift_id: string | null;
  scheduled_starts_at: string | null;
  scheduled_ends_at: string | null;
  early_clock_in_minutes: number | null;
  minutes_from_scheduled_start: number | null;
}

export interface WorkingRow {
  employee_id: number;
  full_name: string;
  shift_id: string;
  status: 'working' | 'on_break';
  clocked_in_at: string;
  elapsed_seconds?: number;
  /** The worked and break times are left out for a view-only row. */
  worked_seconds_so_far?: number;
  /** During an open unpaid lunch: worked time as of the lunch's start (display only). Null otherwise. */
  worked_seconds_before_break?: number | null;
  on_break_since?: string | null;
  break_elapsed_seconds?: number | null;
  break_type?: string | null;
  /** The company's name for the break, when it has one (W-B1). */
  break_type_label?: string | null;
  /** The current category, after any mid-shift switch (p3.02). */
  work_category_id?: string | null;
  work_category_name: string | null;
  /** What the worker's assignment lets them switch to. */
  allowed_work_categories?: { id: string; name: string }[];
  site_name?: string | null;
  stale?: boolean;
  stale_reason?: string | null;
  attendance?: AttendanceSummary | null;
  /** Outside this person's review groups: they see who is in and whether they're on a break, nothing more. */
  view_only?: boolean;
  /** The viewer's own shift: nobody clocks themselves out from these pages. */
  own_record?: boolean;
  /** On a view-only row open too long: who can fix the clock-out. */
  ask_names?: string[];
}

/** Scheduled and not clocked in. Only ever people in this person's own review groups. */
export interface NotClockedInRow {
  employee_id: number;
  full_name: string;
  state: 'starting' | 'late' | 'missed' | 'upcoming';
  scheduled_shift: ScheduledShiftSummary;
}

export interface WhosWorking {
  break_types?: StaffAssistedBreakType[];
  rest_break_minutes?: number;
  // Ask "I did no work" after lunch (W-B); off by default.
  meal_relief_question?: boolean;
  // The offered breaks: company types or built-ins (W-B).
  break_options?: StaffAssistedBreakOption[];
  company_id: number;
  timezone: string;
  as_of: string;
  work_date: string;
  review_groups_assigned?: boolean;
  /** A firm owner or admin: everyone clocked in is listed, whatever the review group. */
  whole_team?: boolean;
  working: WorkingRow[];
  scheduled_not_clocked_in: NotClockedInRow[];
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

export interface ActivityWorker {
  employee_id: number;
  full_name: string;
  scheduled_seconds: number;
  scheduled_count: number;
  worked_seconds: number;
  shift_count: number;
  early_count: number;
  on_time_count: number;
  late_count: number;
  unscheduled_count: number;
  review_flag_count: number;
  /** This week's unpaid lunches under 20 minutes (a note only). */
  short_lunches?: TimekeepingShortLunch[];
  currently: 'off' | 'working' | 'on_break';
}

export interface RefusedClockIn {
  clock_action_id: string;
  employee_id: number;
  full_name: string | null;
  attempted_at: string;
  code: 'clock_in_too_early' | 'scheduled_shift_ended' | 'schedule_required';
  message: string;
  scheduled_shift: ScheduledShiftSummary | null;
  work_recorded: boolean;
}

export type StaffAssistedBreakType = 'paid_rest' | 'unpaid_meal' | 'on_duty_meal';

export interface StaffAssistedBreakOption {
  id: string;
  company_break_type_id: string | null;
  built_in_key: StaffAssistedBreakType | null;
  name: string;
  kind: StaffAssistedBreakType;
  paid: boolean;
  expected_minutes: number;
}

export interface WorkerWorkSiteChoice {
  id: string;
  name: string;
  is_primary?: boolean;
}

export interface WorkerWorkCategoryChoice {
  id: string;
  name: string;
}

export interface WorkerWorkChoiceSnapshot {
  assignment_version: number;
  effective_from: string;
  effective_to: string | null;
  allowed_sites: WorkerWorkSiteChoice[];
  allowed_work_categories: WorkerWorkCategoryChoice[];
}

export interface WorkerWorkChoices {
  assignment_version: number | null;
  allowed_sites: WorkerWorkSiteChoice[];
  allowed_work_categories: WorkerWorkCategoryChoice[];
  history?: WorkerWorkChoiceSnapshot[];
}

export interface RecordableWorker {
  employee_id: number;
  full_name: string;
  work_choices?: WorkerWorkChoices;
}

export interface TeamActivity {
  break_types?: StaffAssistedBreakType[];
  rest_break_minutes?: number;
  // Ask "I did no work" after lunch (W-B); off by default.
  meal_relief_question?: boolean;
  // The offered breaks: company types or built-ins (W-B).
  break_options?: StaffAssistedBreakOption[];
  company_id: number;
  timezone: string;
  week_start: string;
  week_end: string;
  previous_week_start: string;
  next_week_start: string;
  workers: ActivityWorker[];
  recordable_workers?: RecordableWorker[];
  refused_clock_ins: RefusedClockIn[];
  summary: {
    worker_count: number;
    scheduled_seconds: number;
    worked_seconds: number;
    late_count: number;
    review_flag_count: number;
    refused_clock_in_count: number;
    refused_clock_ins_truncated: boolean;
  };
}

export type RecoverySource = 'outage' | 'missed_punch' | 'device_offline';

export interface StaffAssistedBreakInput {
  break_type: StaffAssistedBreakType;
  started_at: string;
  ended_at: string;
  fully_relieved?: boolean;
}

export interface StaffAssistedEntryPayload {
  employee_id: number;
  action_key: string;
  clocked_in_at: string;
  clocked_out_at: string;
  reason: string;
  recovery_source: RecoverySource;
  refused_clock_action_id?: string;
  site_id?: string;
  work_category_id?: string;
  assignment_version?: number;
  breaks?: StaffAssistedBreakInput[];
}

export interface StaffAssistedEntryResult {
  saved: boolean;
  employee_id: number;
  shift: { id: string; clocked_in_at: string; clocked_out_at: string; worked_seconds: number };
  attendance: AttendanceSummary | null;
}

/** A reviewer clocks a worker in or out with a reason (p2.09). */
export interface StaffAssistedPunchResult {
  action: 'staff_assisted_clock_in' | 'staff_assisted_clock_out';
  saved: boolean;
  employee_id: number;
  reason: string;
  corrected?: boolean;
  shift: { id: string; status: string; clocked_in_at: string; clocked_out_at: string | null; worked_seconds: number | null };
}

/** A reviewer records a work category switch the worker missed (p3.02). */
export interface StaffAssistedCategorySwitchResult {
  action: 'staff_assisted_switch_work_category';
  saved: boolean;
  employee_id: number;
  actor_name: string;
  switch: { id: string; to_work_category_name: string; switched_at: string; reason: string | null };
}

export interface StaffAssistedBreakRecord {
  id: string;
  break_type: StaffAssistedBreakType;
  status: 'active' | 'completed';
  started_at: string;
  ended_at: string | null;
  duration_seconds: number | null;
  fully_relieved: boolean | null;
  paid: boolean;
  qualifying_unpaid_meal: boolean;
}

/** A reviewer starts or ends a live break on a worker's active shift. */
export interface StaffAssistedBreakResult {
  action: 'staff_assisted_break_start' | 'staff_assisted_break_end';
  action_key: string;
  saved: boolean;
  employee_id: number;
  reason: string;
  actor_name: string;
  break: StaffAssistedBreakRecord;
  shift: { id: string; status: string; clocked_in_at: string; clocked_out_at: string | null; worked_seconds: number | null };
}

export interface PresetInput {
  name: string;
  start_time_minutes: number;
  end_time_minutes: number;
  crosses_midnight: boolean;
  early_clock_in_minutes: number;
}

export interface ScheduleConflict {
  employee_id: number;
  full_name: string;
  work_date: string;
  existing_scheduled_shift_id?: number;
  leave_request_id?: number;
}

export type CopyIssueReason = 'existing_shift' | 'approved_leave' | 'employee_terminated';

export interface CopyIssue {
  source_scheduled_shift_id: number;
  employee_id: number;
  full_name: string;
  work_date: string;
  reason: CopyIssueReason;
}

export const COPY_ISSUE_LABELS: Record<CopyIssueReason, string> = {
  existing_shift: 'already has a shift then',
  approved_leave: 'has approved leave',
  employee_terminated: 'is no longer employed',
};

export interface ShiftTemplateInput {
  preset_id?: number;
  start_time_minutes?: number;
  end_time_minutes?: number;
  crosses_midnight?: boolean;
  early_clock_in_minutes?: number;
}

const createTimekeepingScheduleApi = (base: '/admin' | '/client') => ({
  getBoard: (weekStart?: string) =>
    api.get<ScheduleBoard>(`${base}/timekeeping_schedule_board`, weekStart ? { week_start: weekStart } : undefined),
  createPreset: (payload: PresetInput) => api.post<{ preset: SchedulePreset }>(`${base}/timekeeping_schedule_board/presets`, payload),
  updatePreset: (id: number, payload: Partial<PresetInput>) =>
    api.patch<{ preset: SchedulePreset }>(`${base}/timekeeping_schedule_board/presets/${id}`, payload),
  archivePreset: (id: number) =>
    api.post<{ preset: SchedulePreset }>(`${base}/timekeeping_schedule_board/presets/${id}/archive`, {}),
  createShifts: (payload: { preset_id: number; employee_ids: number[]; work_dates: string[] }) =>
    api.post<{ scheduled_shifts: BoardShift[] }>(`${base}/timekeeping_schedule_board/shifts`, payload),
  clearShift: (id: number, reason: string) =>
    api.post<{ scheduled_shift: BoardShift }>(`${base}/timekeeping_schedule_board/shifts/${id}/clear`, { reason }),
  clearWeek: (payload: {
    week_start: string;
    reason: string;
    expected_count: number;
    expected_clearable_shift_ids: number[];
    employee_id?: number;
    work_date?: string;
  }) =>
    api.post<{ cleared_count: number; kept_worked_count: number }>(`${base}/timekeeping_schedule_board/clear_week`, payload),
  addSuggestedPresets: () =>
    api.post<{ presets: SchedulePreset[]; skipped_names: string[] }>(`${base}/timekeeping_schedule_board/presets/suggested`, {}),
  copyWeek: (payload: { source_week_start: string; target_week_start: string; expected_count: number; skip_conflicts?: boolean }) =>
    api.post<{ target_week_start: string; created_count: number; skipped: CopyIssue[]; scheduled_shifts: BoardShift[] }>(
      `${base}/timekeeping_schedule_board/copy_week`,
      payload,
    ),
  replaceShift: (id: number, payload: ShiftTemplateInput & { reason: string }) =>
    api.post<{ cleared_scheduled_shift: BoardShift; scheduled_shift: BoardShift }>(`${base}/timekeeping_schedule_board/shifts/${id}/replace`, payload),
  getWhosWorking: () => api.get<WhosWorking>(`${base}/timekeeping_team/whos_working`),
  getActivity: (weekStart?: string) =>
    api.get<TeamActivity>(`${base}/timekeeping_team/activity`, weekStart ? { week_start: weekStart } : undefined),
  createStaffAssistedEntry: (payload: StaffAssistedEntryPayload) =>
    api.post<StaffAssistedEntryResult>(`${base}/timekeeping_team/staff_assisted_entries`, payload),
  staffClockIn: (payload: { employee_id: number; action_key: string; clocked_in_at: string; reason: string }) =>
    api.post<StaffAssistedPunchResult>(`${base}/timekeeping_team/staff_assisted_clock_ins`, payload),
  staffClockOut: (payload: { employee_id: number; shift_id: string; action_key: string; clocked_out_at: string; reason: string }) =>
    api.post<StaffAssistedPunchResult>(`${base}/timekeeping_team/staff_assisted_clock_outs`, payload),
  staffStartBreak: (payload: {
    employee_id: number;
    shift_id: string;
    action_key: string;
    break_type: StaffAssistedBreakType;
    /** The chosen company break type (W-B); omitted for a built-in break. */
    company_break_type_id?: string;
    started_at?: string;
    reason: string;
    notes?: string;
  }) => api.post<StaffAssistedBreakResult>(`${base}/timekeeping_team/staff_assisted_break_starts`, payload),
  staffEndBreak: (payload: {
    employee_id: number;
    shift_id: string;
    action_key: string;
    ended_at?: string;
    reason: string;
    fully_relieved?: boolean;
  }) => api.post<StaffAssistedBreakResult>(`${base}/timekeeping_team/staff_assisted_break_ends`, payload),
  /** Where clock rules are available (p3.02): staff under /admin, client portal managers under /client (AP-5). */
  staffSwitchCategory: (payload: {
    employee_id: number; shift_id: string; action_key: string; work_category_id: string; switched_at: string; reason: string;
  }) => api.post<StaffAssistedCategorySwitchResult>(`${base}/timekeeping_team/staff_assisted_category_switches`, payload),
});

export const timekeepingScheduleApi = createTimekeepingScheduleApi('/admin');
export const clientTimekeepingScheduleApi = createTimekeepingScheduleApi('/client');

const GUAM_FORMAT = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', hour: 'numeric', minute: '2-digit' });
const GUAM_DAY_FORMAT = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', weekday: 'short', month: 'short', day: 'numeric' });

export function formatGuamTime(iso: string): string {
  return GUAM_FORMAT.format(new Date(iso));
}

export function formatShiftRange(startsAt: string, endsAt: string): string {
  return `${formatGuamTime(startsAt)} – ${formatGuamTime(endsAt)}`;
}

// Dates on the board are Guam calendar dates (YYYY-MM-DD); format them as
// plain dates so the viewer's own time zone never shifts the day.
export function formatBoardDay(date: string): string {
  return GUAM_DAY_FORMAT.format(new Date(`${date}T00:00:00Z`));
}

export function formatHours(seconds: number): string {
  const hours = seconds / 3600;
  return `${hours.toFixed(hours % 1 === 0 ? 0 : 1)} h`;
}

export function formatMinutesOfDay(minutes: number): string {
  const h24 = Math.floor(minutes / 60) % 24;
  const mins = minutes % 60;
  const suffix = h24 >= 12 ? 'PM' : 'AM';
  const h12 = h24 % 12 === 0 ? 12 : h24 % 12;
  return `${h12}:${String(mins).padStart(2, '0')} ${suffix}`;
}

export const ATTENDANCE_LABELS: Record<AttendanceStatus, string> = {
  early: 'Early',
  on_time: 'On time',
  late: 'Late',
  unscheduled: 'Not on the schedule',
};

// A datetime-local value entered in Guam time, as an ISO instant with +10:00.
export function guamLocalToIso(value: string): string | null {
  return /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$/.test(value) ? `${value}:00+10:00` : null;
}

export function isoToGuamLocal(iso: string): string {
  const shifted = new Date(new Date(iso).getTime() + 10 * 3600 * 1000);
  return shifted.toISOString().slice(0, 16);
}
