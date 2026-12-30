// Contracts for GET /api/v1/employee/clock/entry_changes and its writes (AP-6):
// withdrawing your own pending logged entry and asking for a change to a pending shift.

export type EntryChangeStatus = 'withdrawn' | 'pending' | 'approved' | 'rejected' | 'cancelled';

export interface EntryChangeRequest {
  id: string;
  shiftId: string;
  kind: 'withdrawal' | 'change';
  status: EntryChangeStatus;
  reason: string;
  /** The Guam day the shift started when this was asked; a later edit can move the shift. Null when it wasn't sent. */
  originalDay: string | null;
  requestedClockedInAt: string | null;
  requestedClockedOutAt: string | null;
  requestedUnpaidBreakSeconds: number | null;
  requestedAt: string;
  decidedAt: string | null;
  decisionReason: string | null;
}

export interface ShiftEntryChanges {
  shiftId: string;
  canWithdraw: boolean;
  withdrawBlockedReason: string | null;
  canRequestChange: boolean;
  changeBlockedReason: string | null;
  /** The times as they count now (the latest reviewer correction, or as recorded). */
  effective: { clockedInAt: string; clockedOutAt: string; unpaidBreakSeconds: number };
  changeRequest: EntryChangeRequest | null;
}

export interface WithdrawnEntry {
  shiftId: string;
  clockedInAt: string;
  clockedOutAt: string;
  clockInWorkDate: string;
  workedSeconds: number | null;
  timezone: string;
  withdrawnAt: string;
  reason: string | null;
}

export interface EntryChangesState {
  shifts: Record<string, ShiftEntryChanges>;
  withdrawnEntries: WithdrawnEntry[];
}

const ID = /^[1-9]\d{0,18}$/;
const STATUSES = new Set<EntryChangeStatus>(['withdrawn', 'pending', 'approved', 'rejected', 'cancelled']);

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

function str(value: unknown): string | null {
  return typeof value === 'string' && value !== '' ? value : null;
}

function num(value: unknown): number | null {
  return typeof value === 'number' && Number.isFinite(value) ? value : null;
}

export function parseEntryChangeRequest(value: unknown): EntryChangeRequest | null {
  const row = record(value);
  if (!row || typeof row.id !== 'string' || !ID.test(row.id) || typeof row.shift_id !== 'string' || !ID.test(row.shift_id)) return null;
  if (row.kind !== 'withdrawal' && row.kind !== 'change') return null;
  if (!STATUSES.has(row.status as EntryChangeStatus)) return null;
  const requestedAt = str(row.requested_at);
  if (!requestedAt || typeof row.reason !== 'string') return null;
  return {
    id: row.id,
    shiftId: row.shift_id,
    kind: row.kind,
    status: row.status as EntryChangeStatus,
    reason: row.reason,
    originalDay: str(record(row.original)?.clock_in_work_date),
    requestedClockedInAt: str(row.requested_clocked_in_at),
    requestedClockedOutAt: str(row.requested_clocked_out_at),
    requestedUnpaidBreakSeconds: num(row.requested_unpaid_break_seconds),
    requestedAt,
    decidedAt: str(row.decided_at),
    decisionReason: str(row.decision_reason),
  };
}

function parseShift(value: unknown): ShiftEntryChanges | null {
  const row = record(value);
  const effective = record(row?.effective);
  if (!row || typeof row.shift_id !== 'string' || !ID.test(row.shift_id) || !effective) return null;
  const inAt = str(effective.clocked_in_at);
  const outAt = str(effective.clocked_out_at);
  if (!inAt || !outAt) return null;
  return {
    shiftId: row.shift_id,
    canWithdraw: row.can_withdraw === true,
    withdrawBlockedReason: str(row.withdraw_blocked_reason),
    canRequestChange: row.can_request_change === true,
    changeBlockedReason: str(row.change_blocked_reason),
    effective: { clockedInAt: inAt, clockedOutAt: outAt, unpaidBreakSeconds: num(effective.unpaid_break_seconds) ?? 0 },
    changeRequest: row.change_request == null ? null : parseEntryChangeRequest(row.change_request),
  };
}

function parseWithdrawn(value: unknown): WithdrawnEntry | null {
  const row = record(value);
  if (!row || typeof row.shift_id !== 'string' || !ID.test(row.shift_id)) return null;
  const inAt = str(row.clocked_in_at);
  const outAt = str(row.clocked_out_at);
  const withdrawnAt = str(row.withdrawn_at);
  const workDate = str(row.clock_in_work_date);
  if (!inAt || !outAt || !withdrawnAt || !workDate) return null;
  return {
    shiftId: row.shift_id,
    clockedInAt: inAt,
    clockedOutAt: outAt,
    clockInWorkDate: workDate,
    workedSeconds: num(row.worked_seconds),
    timezone: str(row.timezone) ?? 'Pacific/Guam',
    withdrawnAt,
    reason: str(row.reason),
  };
}

export function parseEntryChanges(value: unknown): EntryChangesState | null {
  const body = record(value);
  if (!body || !Array.isArray(body.shifts) || !Array.isArray(body.withdrawn_entries)) return null;
  const shifts: Record<string, ShiftEntryChanges> = {};
  for (const item of body.shifts) {
    const parsed = parseShift(item);
    if (parsed) shifts[parsed.shiftId] = parsed;
  }
  return {
    shifts,
    withdrawnEntries: body.withdrawn_entries.map(parseWithdrawn).filter((row): row is WithdrawnEntry => row !== null),
  };
}

const GUAM_OFFSET_MS = 10 * 3600 * 1000;

/** Guam has no daylight saving time, so its wall clock is always UTC+10. */
export function guamParts(iso: string): { date: string; time: string } {
  const shifted = new Date(new Date(iso).getTime() + GUAM_OFFSET_MS).toISOString();
  return { date: shifted.slice(0, 10), time: shifted.slice(11, 16) };
}

export function guamIso(date: string, time: string): string | null {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date) || !/^\d{2}:\d{2}$/.test(time)) return null;
  return `${date}T${time}:00+10:00`;
}

export function changeRequestChip(request: EntryChangeRequest): { label: string; tone: 'good' | 'warn' | 'bad' | 'neutral' } {
  switch (request.status) {
    case 'pending': return { label: 'Sent for approval', tone: 'warn' };
    case 'approved': return { label: 'Change approved', tone: 'good' };
    case 'rejected': return { label: 'Change not approved', tone: 'bad' };
    case 'cancelled': return { label: 'Change cancelled', tone: 'neutral' };
    default: return { label: 'Withdrawn', tone: 'neutral' };
  }
}

/**
 * Whole minutes of an unpaid break, rounded down the way the shift history
 * shows it (31m 40s reads as 31m), so Request change starts from the number
 * the worker already sees.
 */
export function unpaidBreakWholeMinutes(seconds: number): number {
  return Math.max(0, Math.floor(seconds / 60));
}
