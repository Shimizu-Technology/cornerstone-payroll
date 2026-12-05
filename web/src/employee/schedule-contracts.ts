// Contracts and parsers for GET /api/v1/employee/schedule and POST /api/v1/employee/schedule/selections.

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
  workerAssignmentId: string;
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

export interface WorkerScheduleState {
  canSelectWork: boolean;
  assignmentVersion: number | null;
  assignedAt: string | null;
  schedule: WorkerScheduleInfo | null;
  reviewGroup: WorkerReviewGroupInfo | null;
  allowedSites: WorkerSiteChoice[];
  allowedWorkCategories: WorkerWorkCategoryChoice[];
  recordedChoices: RecordedWorkChoice[];
}

export interface RecordWorkChoiceResult {
  selection: RecordedWorkChoice;
  scheduleState: WorkerScheduleState;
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
    workerAssignmentId,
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

export function parseWorkerScheduleState(data: unknown): WorkerScheduleState | null {
  const row = asRecord(data);
  if (!row) return null;
  return {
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
    recordedChoices: Array.isArray(row.recorded_choices)
      ? row.recorded_choices.map(parseRecordedChoice).filter((r): r is RecordedWorkChoice => r !== null)
      : [],
  };
}

export function parseRecordWorkChoiceResult(data: unknown): RecordWorkChoiceResult | null {
  const row = asRecord(data);
  if (!row) return null;
  const selection = parseRecordedChoice(row.selection);
  const scheduleState = parseWorkerScheduleState(row.schedule_state);
  if (!selection || !scheduleState) return null;
  return { selection, scheduleState };
}
