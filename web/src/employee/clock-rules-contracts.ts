// Contracts and parsers for the clock rules, hours alerts and work category
// switches on GET /api/v1/employee/clock and POST /employee/clock/category_switches (p3.02).

export interface ClockRulesInfo {
  /** A company window that replaces each scheduled shift's own; null keeps the shift's. */
  earlyClockInMinutes: number | null;
  scheduleRequired: boolean;
}

export interface HoursAlertThreshold {
  thresholdMinutes: number;
  workedSeconds: number;
  exceeded: boolean;
}

export interface ClockHoursAlerts {
  workDate: string;
  workweekStartedOn: string;
  workweekEndsOn: string;
  daily: HoursAlertThreshold | null;
  weekly: HoursAlertThreshold | null;
  triggered: boolean;
}

export interface WorkCategorySegment {
  workCategoryId: string | null;
  workCategoryName: string;
  startedAt: string;
  endedAt: string | null;
  workedSeconds: number;
}

export interface WorkCategorySwitchEntry {
  id: string;
  fromWorkCategoryName: string;
  toWorkCategoryId: string;
  toWorkCategoryName: string;
  switchedAt: string;
  captureChannel: 'phone' | 'manual_recovery';
  actorName: string | null;
  reason: string | null;
}

export interface ClockWorkCategory {
  current: { id: string; name: string } | null;
  switches: WorkCategorySwitchEntry[];
  segments: WorkCategorySegment[];
}

export interface ClockCategorySwitchResult {
  entry: WorkCategorySwitchEntry;
  workCategory: ClockWorkCategory;
}

function asRecord(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : null;
}

function asText(value: unknown): string | null {
  return typeof value === 'string' && value.trim() !== '' ? value : null;
}

function asCount(value: unknown): number | null {
  return typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : null;
}

const ISO_DATE = /^\d{4}-\d{2}-\d{2}$/;

function asDate(value: unknown): string | null {
  const text = asText(value);
  return text && ISO_DATE.test(text) ? text : null;
}

export function parseClockRules(raw: unknown): ClockRulesInfo {
  const row = asRecord(raw);
  return {
    earlyClockInMinutes: asCount(row?.early_clock_in_minutes),
    scheduleRequired: row?.schedule_required === true,
  };
}

function parseThreshold(raw: unknown): HoursAlertThreshold | null {
  const row = asRecord(raw);
  if (!row) return null;
  const thresholdMinutes = asCount(row.threshold_minutes);
  const workedSeconds = asCount(row.worked_seconds);
  if (thresholdMinutes === null || workedSeconds === null) return null;
  return { thresholdMinutes, workedSeconds, exceeded: row.exceeded === true };
}

export function parseHoursAlerts(raw: unknown): ClockHoursAlerts | null {
  const row = asRecord(raw);
  if (!row) return null;
  const workDate = asDate(row.work_date);
  const workweekStartedOn = asDate(row.workweek_started_on);
  const workweekEndsOn = asDate(row.workweek_ends_on);
  if (!workDate || !workweekStartedOn || !workweekEndsOn) return null;
  const daily = parseThreshold(row.daily);
  const weekly = parseThreshold(row.weekly);
  if (!daily && !weekly) return null;
  return {
    workDate,
    workweekStartedOn,
    workweekEndsOn,
    daily,
    weekly,
    triggered: Boolean(daily?.exceeded || weekly?.exceeded),
  };
}

function parseSegment(raw: unknown): WorkCategorySegment | null {
  const row = asRecord(raw);
  if (!row) return null;
  const workCategoryName = asText(row.work_category_name);
  const startedAt = asText(row.started_at);
  const workedSeconds = asCount(row.worked_seconds);
  if (!workCategoryName || !startedAt || workedSeconds === null) return null;
  return {
    workCategoryId: asText(row.work_category_id),
    workCategoryName,
    startedAt,
    endedAt: asText(row.ended_at),
    workedSeconds,
  };
}

export function parseSwitchEntry(raw: unknown): WorkCategorySwitchEntry | null {
  const row = asRecord(raw);
  if (!row) return null;
  const id = asText(row.id);
  const toWorkCategoryId = asText(row.to_work_category_id);
  const toWorkCategoryName = asText(row.to_work_category_name);
  const switchedAt = asText(row.switched_at);
  const captureChannel = row.capture_channel === 'manual_recovery' ? 'manual_recovery' : row.capture_channel === 'phone' ? 'phone' : null;
  if (!id || !toWorkCategoryId || !toWorkCategoryName || !switchedAt || !captureChannel) return null;
  return {
    id,
    fromWorkCategoryName: asText(row.from_work_category_name) ?? 'No work category',
    toWorkCategoryId,
    toWorkCategoryName,
    switchedAt,
    captureChannel,
    actorName: asText(row.actor_name),
    reason: asText(row.reason),
  };
}

export function parseWorkCategory(raw: unknown): ClockWorkCategory | null {
  const row = asRecord(raw);
  if (!row) return null;
  const current = asRecord(row.current_work_category);
  const currentId = asText(current?.id);
  const currentName = asText(current?.name);
  return {
    current: currentId && currentName ? { id: currentId, name: currentName } : null,
    switches: Array.isArray(row.switches) ? row.switches.flatMap((item) => parseSwitchEntry(item) ?? []) : [],
    segments: Array.isArray(row.segments) ? row.segments.flatMap((item) => parseSegment(item) ?? []) : [],
  };
}

export function parseClockCategorySwitchResult(raw: unknown): ClockCategorySwitchResult | null {
  const row = asRecord(raw);
  if (!row || row.action !== 'switch_work_category') return null;
  const entry = parseSwitchEntry(row.switch);
  const workCategory = parseWorkCategory(row.work_category);
  return entry && workCategory ? { entry, workCategory } : null;
}

/** "8 h" or "7.5 h": hours from minutes or seconds, to at most two decimals. */
export function hoursLabel(seconds: number): string {
  const hours = Math.round((seconds / 3600) * 100) / 100;
  return `${hours.toLocaleString('en-US', { maximumFractionDigits: 2 })} h`;
}
