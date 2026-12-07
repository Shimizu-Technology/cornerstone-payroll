// Contracts for GET /api/v1/employee/work_lines and its writes (p2.03):
// Log my day and splitting a completed clock session.

import {
  parseCatalog, parseRules, parseSavedLine,
  type SavedWorkLine, type WorkChoiceCatalog, type WorkRules,
} from '@/lib/work-lines';

export interface SavedWorkLog {
  id: string;
  kind: 'shift_split' | 'day_log';
  shiftId: string | null;
  workDate: string;
  totalMinutes: number;
  reviewStatus: 'not_required' | 'pending' | 'approved';
  corrected: boolean;
  lines: SavedWorkLine[];
}

export interface WorkSession {
  shiftId: string;
  workDate: string;
  clockedInAt: string;
  clockedOutAt: string | null;
  workedMinutes: number;
  splittable: boolean;
  /** What the session was started under, if anything. */
  startedUnder: {
    clientId: string; clientName: string; clientStatus: string | null;
    categoryId: string | null; categoryName: string | null; categoryStatus: string | null;
    taskId: string | null; taskName: string | null; taskStatus: string | null;
  } | null;
  workLog: SavedWorkLog | null;
}

export interface WorkLinesState {
  enabled: boolean;
  localDate: string;
  earliestWorkDate: string;
  latestWorkDate: string;
  maxLines: number;
  rules: WorkRules | null;
  catalog: WorkChoiceCatalog | null;
  recentClientIds: string[];
  recentDescriptions: string[];
  sessions: WorkSession[];
  dayLogs: SavedWorkLog[];
}

const ISO_DATE = /^\d{4}-\d{2}-\d{2}$/;
const ID = /^[1-9]\d{0,18}$/;

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

export function parseWorkLog(value: unknown): SavedWorkLog | null {
  const row = record(value);
  if (!row || typeof row.id !== 'string' || !ID.test(row.id) || typeof row.work_date !== 'string' || !ISO_DATE.test(row.work_date)) return null;
  if (row.kind !== 'shift_split' && row.kind !== 'day_log') return null;
  if (typeof row.total_minutes !== 'number') return null;
  const status = row.review_status === 'pending' || row.review_status === 'approved' ? row.review_status : 'not_required';
  return {
    id: row.id,
    kind: row.kind,
    shiftId: typeof row.shift_id === 'string' ? row.shift_id : null,
    workDate: row.work_date,
    totalMinutes: row.total_minutes,
    reviewStatus: status,
    corrected: row.corrected === true,
    lines: (Array.isArray(row.lines) ? row.lines : []).map(parseSavedLine).filter((line): line is SavedWorkLine => line !== null),
  };
}

function parseSession(value: unknown): WorkSession | null {
  const row = record(value);
  if (!row || typeof row.shift_id !== 'string' || !ID.test(row.shift_id) || typeof row.work_date !== 'string' || !ISO_DATE.test(row.work_date)) return null;
  if (typeof row.worked_minutes !== 'number' || typeof row.clocked_in_at !== 'string') return null;
  const choice = record(row.practice_choice);
  return {
    shiftId: row.shift_id,
    workDate: row.work_date,
    clockedInAt: row.clocked_in_at,
    clockedOutAt: typeof row.clocked_out_at === 'string' ? row.clocked_out_at : null,
    workedMinutes: row.worked_minutes,
    splittable: row.splittable === true,
    startedUnder: choice && typeof choice.client_id === 'string' && typeof choice.client_name === 'string' ? {
      clientId: choice.client_id,
      clientName: choice.client_name,
      clientStatus: typeof choice.client_status === 'string' ? choice.client_status : null,
      categoryId: typeof choice.category_id === 'string' ? choice.category_id : null,
      categoryName: typeof choice.category_name === 'string' ? choice.category_name : null,
      categoryStatus: typeof choice.category_status === 'string' ? choice.category_status : null,
      taskId: typeof choice.task_id === 'string' ? choice.task_id : null,
      taskName: typeof choice.task_name === 'string' ? choice.task_name : null,
      taskStatus: typeof choice.task_status === 'string' ? choice.task_status : null,
    } : null,
    workLog: parseWorkLog(row.work_log),
  };
}

export function parseWorkLinesState(value: unknown): WorkLinesState | null {
  const data = record(value);
  const limits = record(data?.limits);
  if (!data || !limits || typeof data.local_date !== 'string') return null;
  const { earliest_work_date: earliest, latest_work_date: latest } = limits;
  if (typeof earliest !== 'string' || !ISO_DATE.test(earliest) || typeof latest !== 'string' || !ISO_DATE.test(latest)) return null;
  const suggestions = record(data.suggestions);
  const recentClients = Array.isArray(suggestions?.recent_clients) ? suggestions.recent_clients : [];
  const recentDescriptions = Array.isArray(suggestions?.recent_descriptions) ? suggestions.recent_descriptions : [];
  return {
    enabled: data.enabled === true,
    localDate: data.local_date,
    earliestWorkDate: earliest,
    latestWorkDate: latest,
    maxLines: typeof limits.max_lines === 'number' ? limits.max_lines : 30,
    rules: parseRules(data.rules),
    catalog: parseCatalog(data.choices),
    recentClientIds: recentClients.flatMap((item) => {
      const row = record(item);
      return row && typeof row.id === 'string' && ID.test(row.id) ? [row.id] : [];
    }),
    recentDescriptions: recentDescriptions.filter((item): item is string => typeof item === 'string' && item.trim() !== ''),
    sessions: (Array.isArray(data.sessions) ? data.sessions : []).map(parseSession).filter((row): row is WorkSession => row !== null),
    dayLogs: (Array.isArray(data.day_logs) ? data.day_logs : []).map(parseWorkLog).filter((row): row is SavedWorkLog => row !== null),
  };
}

/** The lines a refused save names, with what each still needs (work_details_required). */
export interface LineProblem {
  line: number;
  missing: string[];
}

export function parseLineProblems(details: Record<string, unknown> | null): LineProblem[] {
  const lines = Array.isArray(details?.lines) ? details.lines : [];
  return lines.flatMap((item) => {
    const row = record(item);
    return row && typeof row.line === 'number' && Array.isArray(row.missing)
      ? [{ line: row.line, missing: row.missing.filter((entry): entry is string => typeof entry === 'string') }] : [];
  });
}
