// Contracts and parsers for GET /api/v1/employee/schedule.

export interface WorkerScheduleInfo {
  id: string;
  name: string;
  timezone: string;
  workdays: number[];
  startTimeMinutes: number;
  endTimeMinutes: number;
  crossesMidnight: boolean;
  earlyClockInMinutes: number;
  status: 'active' | 'archived';
}

export interface WorkerReviewGroupInfo {
  id: string;
  name: string;
  code: string | null;
  status: 'active' | 'archived';
}

export interface WorkerSiteChoice {
  id: string;
  name: string;
  code: string | null;
  timezone: string;
  status: 'active' | 'archived';
  isPrimary: boolean;
}

export interface WorkerWorkCategoryChoice {
  id: string;
  name: string;
  code: string | null;
  status: 'active' | 'archived';
}

export interface RecordedWorkChoice {
  id: string;
  shiftId: string | null;
  punchId: string | null;
  workerAssignmentId: string;
  assignmentVersion: number | null;
  siteId: string;
  siteName: string;
  siteStatus: string;
  workCategoryId: string;
  workCategoryName: string;
  workCategoryStatus: string;
  scheduleId: string | null;
  scheduleName: string | null;
  scheduleStatus: string | null;
  reviewGroupId: string | null;
  reviewGroupName: string | null;
  reviewGroupStatus: string | null;
  note: string | null;
  recordedAt: string;
  workDate: string;
  timezone: string;
}

export interface EvidencePagination {
  page: number;
  perPage: number;
  totalCount: number;
  totalPages: number;
  hasMore: boolean;
  nextPage: number | null;
  prevPage: number | null;
}

export type ScheduledShiftState = 'upcoming' | 'in_progress' | 'worked' | 'past';
export type ShiftAttendanceStatus = 'early' | 'on_time' | 'late' | 'unscheduled';

export interface WorkerScheduledShift {
  id: string;
  workDate: string;
  startsAt: string;
  endsAt: string;
  earlyClockInMinutes: number;
  earliestClockInAt: string;
  durationSeconds: number;
  crossesMidnight: boolean;
  state: ScheduledShiftState | null;
  attendanceStatus: ShiftAttendanceStatus | null;
}

/** Approved leave covering a day (#878). Availability only, no balance. */
export interface ScheduleDayLeave {
  id: string;
  leaveTypeLabel: string;
  partialDay: boolean;
  startsAt: string;
  endsAt: string;
}

export interface MyScheduleDay {
  date: string;
  shifts: WorkerScheduledShift[];
  approvedLeave: ScheduleDayLeave[];
}

export interface MyScheduleWeek {
  weekStart: string;
  weekEnd: string;
  previousWeekStart: string;
  nextWeekStart: string;
  today: string;
  days: MyScheduleDay[];
}

export type ScheduleWindowState = 'open' | 'too_early' | 'shift_ended' | 'unscheduled' | 'schedule_required';

export interface ClockScheduleWindow {
  state: ScheduleWindowState;
  message: string;
  flexibleHours: boolean;
  todayShifts: WorkerScheduledShift[];
  nextShift: WorkerScheduledShift | null;
  /** The shift a clock-in right now would count toward, when one is open. */
  matchedShift: WorkerScheduledShift | null;
}

export interface WorkerScheduleState {
  mySchedule: MyScheduleWeek | null;
  upcomingShifts: WorkerScheduledShift[];
  canSelectWork: boolean;
  assignmentVersion: number | null;
  assignedAt: string | null;
  schedule: WorkerScheduleInfo | null;
  reviewGroup: WorkerReviewGroupInfo | null;
  allowedSites: WorkerSiteChoice[];
  allowedWorkCategories: WorkerWorkCategoryChoice[];
  recordedChoices: RecordedWorkChoice[];
  recordedChoicesPagination: EvidencePagination;
}

function asRecord(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null;
}

function asId(value: unknown): string | null {
  if (typeof value === 'number' && Number.isSafeInteger(value) && value > 0) return String(value);
  if (typeof value === 'string' && /^[1-9]\d{0,18}$/.test(value.trim())) return value.trim();
  return null;
}

function asText(value: unknown): string | null {
  return typeof value === 'string' && value.trim() !== '' ? value.trim() : null;
}

function asStatus(value: unknown): 'active' | 'archived' {
  return value === 'archived' ? 'archived' : 'active';
}

function asPositiveInt(value: unknown): number | null {
  return typeof value === 'number' && Number.isInteger(value) && value > 0 ? value : null;
}

function parseSchedule(raw: unknown): WorkerScheduleInfo | null {
  const row = asRecord(raw);
  if (!row) return null;
  const id = asId(row.id);
  const name = asText(row.name);
  const timezone = asText(row.timezone) ?? 'Pacific/Guam';
  const workdays = Array.isArray(row.workdays)
    ? row.workdays.filter((d): d is number => typeof d === 'number' && Number.isInteger(d) && d >= 0 && d <= 6)
    : [];
  if (!id || !name || typeof row.start_time_minutes !== 'number' || typeof row.end_time_minutes !== 'number') {
    return null;
  }
  return {
    id,
    name,
    timezone,
    workdays,
    startTimeMinutes: row.start_time_minutes,
    endTimeMinutes: row.end_time_minutes,
    crossesMidnight: row.crosses_midnight === true,
    earlyClockInMinutes: typeof row.early_clock_in_minutes === 'number' ? row.early_clock_in_minutes : 5,
    status: asStatus(row.status),
  };
}

function parseReviewGroup(raw: unknown): WorkerReviewGroupInfo | null {
  const row = asRecord(raw);
  if (!row) return null;
  const id = asId(row.id);
  const name = asText(row.name);
  if (!id || !name) return null;
  return {
    id,
    name,
    code: asText(row.code),
    status: asStatus(row.status),
  };
}

function parseSite(raw: unknown): WorkerSiteChoice | null {
  const row = asRecord(raw);
  if (!row) return null;
  const id = asId(row.id);
  const name = asText(row.name);
  if (!id || !name) return null;
  return {
    id,
    name,
    code: asText(row.code),
    timezone: asText(row.timezone) ?? 'Pacific/Guam',
    status: asStatus(row.status),
    isPrimary: row.is_primary === true,
  };
}

function parseCategory(raw: unknown): WorkerWorkCategoryChoice | null {
  const row = asRecord(raw);
  if (!row) return null;
  const id = asId(row.id);
  const name = asText(row.name);
  if (!id || !name) return null;
  return {
    id,
    name,
    code: asText(row.code),
    status: asStatus(row.status),
  };
}

function parseRecordedChoice(raw: unknown): RecordedWorkChoice | null {
  const row = asRecord(raw);
  if (!row) return null;
  const id = asId(row.id);
  const workerAssignmentId = asId(row.worker_assignment_id);
  const siteId = asId(row.site_id);
  const siteName = asText(row.site_name);
  const workCategoryId = asId(row.work_category_id);
  const workCategoryName = asText(row.work_category_name);
  const recordedAt = asText(row.recorded_at);
  const workDate = asText(row.work_date);
  if (!id || !workerAssignmentId || !siteId || !siteName || !workCategoryId || !workCategoryName || !recordedAt || !workDate) {
    return null;
  }
  return {
    id,
    shiftId: asId(row.shift_id),
    punchId: asId(row.punch_id),
    workerAssignmentId,
    assignmentVersion: asPositiveInt(row.assignment_version),
    siteId,
    siteName,
    siteStatus: asText(row.site_status) ?? 'archived',
    workCategoryId,
    workCategoryName,
    workCategoryStatus: asText(row.work_category_status) ?? 'archived',
    scheduleId: asId(row.schedule_id),
    scheduleName: asText(row.schedule_name),
    scheduleStatus: asText(row.schedule_status),
    reviewGroupId: asId(row.review_group_id),
    reviewGroupName: asText(row.review_group_name),
    reviewGroupStatus: asText(row.review_group_status),
    note: asText(row.note),
    recordedAt,
    workDate,
    timezone: asText(row.timezone) ?? 'Pacific/Guam',
  };
}

function parsePagination(raw: unknown, itemCount: number): EvidencePagination {
  const row = asRecord(raw);
  const page = asPositiveInt(row?.page) ?? 1;
  const perPage = asPositiveInt(row?.per_page) ?? 50;
  const totalCount = typeof row?.total_count === 'number' && Number.isInteger(row.total_count) && row.total_count >= 0
    ? row.total_count
    : itemCount;
  const totalPages = asPositiveInt(row?.total_pages) ?? Math.max(1, Math.ceil(totalCount / perPage));
  const hasMore = row?.has_more === true || page < totalPages;
  return {
    page,
    perPage,
    totalCount,
    totalPages,
    hasMore,
    nextPage: asPositiveInt(row?.next_page) ?? (hasMore ? page + 1 : null),
    prevPage: asPositiveInt(row?.prev_page) ?? (page > 1 ? page - 1 : null),
  };
}

const ISO_DATE = /^\d{4}-\d{2}-\d{2}$/;

function asDate(value: unknown): string | null {
  return typeof value === 'string' && ISO_DATE.test(value) ? value : null;
}

function asInstant(value: unknown): string | null {
  return typeof value === 'string' && !Number.isNaN(Date.parse(value)) ? value : null;
}

function asNonNegativeInt(value: unknown): number | null {
  return typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : null;
}

function oneOf<T extends string>(value: unknown, options: readonly T[]): T | null {
  return typeof value === 'string' && (options as readonly string[]).includes(value) ? value as T : null;
}

export function parseScheduledShift(raw: unknown): WorkerScheduledShift | null {
  const row = asRecord(raw);
  if (!row) return null;
  const id = asId(row.id);
  const workDate = asDate(row.work_date);
  const startsAt = asInstant(row.starts_at);
  const endsAt = asInstant(row.ends_at);
  const earliestClockInAt = asInstant(row.earliest_clock_in_at);
  if (!id || !workDate || !startsAt || !endsAt || !earliestClockInAt) return null;
  return {
    id,
    workDate,
    startsAt,
    endsAt,
    earlyClockInMinutes: asNonNegativeInt(row.early_clock_in_minutes) ?? 0,
    earliestClockInAt,
    durationSeconds: asNonNegativeInt(row.duration_seconds) ?? 0,
    crossesMidnight: row.crosses_midnight === true,
    state: oneOf(row.state, ['upcoming', 'in_progress', 'worked', 'past'] as const),
    attendanceStatus: oneOf(row.attendance_status, ['early', 'on_time', 'late', 'unscheduled'] as const),
  };
}

function parseShiftList(raw: unknown): WorkerScheduledShift[] {
  return Array.isArray(raw) ? raw.map(parseScheduledShift).filter((s): s is WorkerScheduledShift => s !== null) : [];
}

function parseDayLeave(raw: unknown): ScheduleDayLeave[] {
  if (!Array.isArray(raw)) return [];
  return raw.flatMap((item): ScheduleDayLeave[] => {
    const row = asRecord(item);
    const id = asId(row?.id);
    const startsAt = asText(row?.starts_at);
    const endsAt = asText(row?.ends_at);
    if (!row || !id || !startsAt || !endsAt) return [];
    return [{ id, leaveTypeLabel: asText(row.leave_type_label) ?? 'Leave', partialDay: row.partial_day === true, startsAt, endsAt }];
  });
}

function parseMySchedule(raw: unknown): MyScheduleWeek | null {
  const row = asRecord(raw);
  if (!row) return null;
  const weekStart = asDate(row.week_start);
  const weekEnd = asDate(row.week_end);
  const previousWeekStart = asDate(row.previous_week_start);
  const nextWeekStart = asDate(row.next_week_start);
  const today = asDate(row.today);
  if (!weekStart || !weekEnd || !previousWeekStart || !nextWeekStart || !today || !Array.isArray(row.days)) return null;
  const days = row.days.flatMap((item): MyScheduleDay[] => {
    const day = asRecord(item);
    const date = asDate(day?.date);
    return day && date ? [{ date, shifts: parseShiftList(day.shifts), approvedLeave: parseDayLeave(day.approved_leave) }] : [];
  });
  return { weekStart, weekEnd, previousWeekStart, nextWeekStart, today, days };
}

export function parseScheduleWindow(raw: unknown): ClockScheduleWindow | null {
  const row = asRecord(raw);
  if (!row) return null;
  const state = oneOf(row.state, ['open', 'too_early', 'shift_ended', 'unscheduled', 'schedule_required'] as const);
  const message = asText(row.message);
  if (!state || !message) return null;
  return {
    state,
    message,
    flexibleHours: row.flexible_hours === true,
    todayShifts: parseShiftList(row.today_shifts),
    nextShift: parseScheduledShift(row.next_shift),
    matchedShift: parseScheduledShift(row.matched_shift),
  };
}

export function parseWorkerScheduleState(data: unknown): WorkerScheduleState | null {
  const row = asRecord(data);
  if (!row) return null;
  const recordedChoices = Array.isArray(row.recorded_choices)
    ? row.recorded_choices.map(parseRecordedChoice).filter((r): r is RecordedWorkChoice => r !== null)
    : [];
  return {
    mySchedule: parseMySchedule(row.my_schedule),
    upcomingShifts: parseShiftList(row.upcoming_shifts),
    canSelectWork: row.can_select_work === true,
    assignmentVersion: typeof row.assignment_version === 'number' ? row.assignment_version : null,
    assignedAt: asText(row.assigned_at),
    schedule: parseSchedule(row.schedule),
    reviewGroup: parseReviewGroup(row.review_group),
    allowedSites: Array.isArray(row.allowed_sites)
      ? row.allowed_sites.map(parseSite).filter((s): s is WorkerSiteChoice => s !== null)
      : [],
    allowedWorkCategories: Array.isArray(row.allowed_work_categories)
      ? row.allowed_work_categories.map(parseCategory).filter((c): c is WorkerWorkCategoryChoice => c !== null)
      : [],
    recordedChoices,
    recordedChoicesPagination: parsePagination(row.recorded_choices_pagination, recordedChoices.length),
  };
}
