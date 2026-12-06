// Contracts and parsers for GET /api/v1/employee/workspaces and the time-only
// contributor routes (p2.01). Each destination checks its own permission on
// every request: these shapes only decide which menu entries to show.

export interface TimeOnlyGrant {
  id: string;
  companyName: string;
  demo: boolean;
}

export interface WorkspaceDestinations {
  /** True when this login has an employee link it can open from here. */
  employeeApp: boolean;
  staffConsoleUrl: string | null;
  timeOnlyGrants: TimeOnlyGrant[];
}

export interface TimeOnlyEntry {
  id: string;
  workDate: string;
  minutes: number;
  description: string;
  submittedAt: string;
}

export interface TimeOnlyState {
  grant: TimeOnlyGrant;
  earliestWorkDate: string;
  latestWorkDate: string;
  maxMinutes: number;
  entries: TimeOnlyEntry[];
}

export const NO_DESTINATIONS: WorkspaceDestinations = { employeeApp: false, staffConsoleUrl: null, timeOnlyGrants: [] };

const ID = /^[1-9]\d{0,18}$/;
const ISO_DATE = /^\d{4}-\d{2}-\d{2}$/;

function record(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

/** Only an https link (or http on localhost in development) becomes a menu entry. */
function safeUrl(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  try {
    const url = new URL(value);
    const local = url.hostname === 'localhost' || url.hostname === '127.0.0.1';
    return url.protocol === 'https:' || (local && url.protocol === 'http:') ? url.toString().replace(/\/$/, '') : null;
  } catch {
    return null;
  }
}

function parseGrant(value: unknown): TimeOnlyGrant | null {
  const row = record(value);
  if (!row || typeof row.id !== 'string' || !ID.test(row.id) || typeof row.company_name !== 'string') return null;
  return { id: row.id, companyName: row.company_name, demo: row.demo === true };
}

export function parseWorkspaces(value: unknown): WorkspaceDestinations {
  const data = record(value);
  if (!data) return NO_DESTINATIONS;
  const grants = Array.isArray(data.time_only_grants) ? data.time_only_grants : [];
  return {
    employeeApp: data.employee_app === true,
    staffConsoleUrl: safeUrl(data.staff_console_url),
    timeOnlyGrants: grants.map(parseGrant).filter((grant): grant is TimeOnlyGrant => grant !== null),
  };
}

function parseEntry(value: unknown): TimeOnlyEntry | null {
  const row = record(value);
  if (!row || typeof row.id !== 'string' || typeof row.work_date !== 'string' || !ISO_DATE.test(row.work_date)) return null;
  if (typeof row.minutes !== 'number' || !Number.isInteger(row.minutes) || typeof row.description !== 'string') return null;
  return {
    id: row.id,
    workDate: row.work_date,
    minutes: row.minutes,
    description: row.description,
    submittedAt: typeof row.submitted_at === 'string' ? row.submitted_at : '',
  };
}

export function parseTimeOnlyState(value: unknown): TimeOnlyState | null {
  const data = record(value);
  const grant = parseGrant(data?.grant);
  const limits = record(data?.limits);
  if (!data || !grant || !limits) return null;
  const { earliest_work_date: earliest, latest_work_date: latest, max_minutes: maxMinutes } = limits;
  if (typeof earliest !== 'string' || !ISO_DATE.test(earliest) || typeof latest !== 'string' || !ISO_DATE.test(latest)) return null;
  if (typeof maxMinutes !== 'number') return null;
  const entries = Array.isArray(data.entries) ? data.entries : [];
  return {
    grant,
    earliestWorkDate: earliest,
    latestWorkDate: latest,
    maxMinutes,
    entries: entries.map(parseEntry).filter((entry): entry is TimeOnlyEntry => entry !== null),
  };
}

export function parseTimeOnlyEntryResult(value: unknown): TimeOnlyEntry | null {
  return parseEntry(record(value)?.entry);
}
