// Contracts and parsers for /api/v1/employee/leave_requests (#878). A leave
// request records availability only; there is no balance in these shapes.

export type WorkerLeaveStatus = 'pending' | 'approved' | 'declined' | 'cancelled';

export interface WorkerLeaveType {
  key: string;
  label: string;
  requiresDescription: boolean;
}

export interface WorkerLeaveEvent {
  version: number;
  eventType: string;
  label: string;
  toStatus: WorkerLeaveStatus;
  actorLabel: string | null;
  reason: string | null;
  clearedShiftCount: number;
  at: string;
}

export interface WorkerLeaveRequest {
  id: string;
  version: number;
  leaveType: string;
  leaveTypeLabel: string;
  otherDescription: string | null;
  note: string | null;
  startDate: string;
  endDate: string;
  partialDay: boolean;
  startsAt: string;
  endsAt: string;
  dayCount: number;
  status: WorkerLeaveStatus;
  statusLabel: string;
  decisionReason: string | null;
  decidedAt: string | null;
  decidedByName: string | null;
  submittedAt: string;
  canCancel: boolean;
  canUndoCancel: boolean;
  undoCancelUntil: string | null;
  history: WorkerLeaveEvent[];
}

export interface WorkerLeaveState {
  leaveTypes: WorkerLeaveType[];
  today: string;
  maxSpanDays: number;
  cancellationUndoMinutes: number;
  requests: WorkerLeaveRequest[];
}

export interface LeaveRequestInput {
  leaveType: string;
  otherDescription: string;
  note: string;
  startDate: string;
  endDate: string;
  partialDay: boolean;
  startTimeMinutes: number;
  endTimeMinutes: number;
}

const STATUSES: readonly WorkerLeaveStatus[] = ['pending', 'approved', 'declined', 'cancelled'];
const DATE = /^\d{4}-\d{2}-\d{2}$/;

function asRecord(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : null;
}

function asText(value: unknown): string | null {
  return typeof value === 'string' && value.trim() !== '' ? value : null;
}

function asId(value: unknown): string | null {
  if (typeof value === 'number' && Number.isSafeInteger(value) && value > 0) return String(value);
  if (typeof value === 'string' && /^[1-9]\d{0,18}$/.test(value.trim())) return value.trim();
  return null;
}

function asCount(value: unknown): number | null {
  return typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : null;
}

function asDate(value: unknown): string | null {
  return typeof value === 'string' && DATE.test(value) ? value : null;
}

function asStatus(value: unknown): WorkerLeaveStatus | null {
  return typeof value === 'string' && (STATUSES as readonly string[]).includes(value) ? (value as WorkerLeaveStatus) : null;
}

function parseEvent(raw: unknown): WorkerLeaveEvent | null {
  const row = asRecord(raw);
  const version = asCount(row?.version);
  const toStatus = asStatus(row?.to_status);
  const at = asText(row?.at);
  if (!row || version === null || !toStatus || !at) return null;
  return {
    version,
    eventType: asText(row.event_type) ?? '',
    label: asText(row.label) ?? '',
    toStatus,
    actorLabel: asText(row.actor_label),
    reason: asText(row.reason),
    clearedShiftCount: asCount(row.cleared_shift_count) ?? 0,
    at,
  };
}

export function parseWorkerLeaveRequest(raw: unknown): WorkerLeaveRequest | null {
  const row = asRecord(raw);
  if (!row) return null;
  const id = asId(row.id);
  const version = asCount(row.version);
  const status = asStatus(row.status);
  const startDate = asDate(row.start_date);
  const endDate = asDate(row.end_date);
  const startsAt = asText(row.starts_at);
  const endsAt = asText(row.ends_at);
  if (!id || version === null || !status || !startDate || !endDate || !startsAt || !endsAt) return null;
  return {
    id,
    version,
    leaveType: asText(row.leave_type) ?? '',
    leaveTypeLabel: asText(row.leave_type_label) ?? '',
    otherDescription: asText(row.other_description),
    note: asText(row.note),
    startDate,
    endDate,
    partialDay: row.partial_day === true,
    startsAt,
    endsAt,
    dayCount: asCount(row.day_count) ?? 1,
    status,
    statusLabel: asText(row.status_label) ?? status,
    decisionReason: asText(row.decision_reason),
    decidedAt: asText(row.decided_at),
    decidedByName: asText(row.decided_by_name),
    submittedAt: asText(row.submitted_at) ?? '',
    canCancel: row.can_cancel === true,
    canUndoCancel: row.can_undo_cancel === true,
    undoCancelUntil: asText(row.undo_cancel_until),
    history: Array.isArray(row.history) ? row.history.flatMap((item) => {
      const event = parseEvent(item);
      return event ? [event] : [];
    }) : [],
  };
}

export function parseWorkerLeaveState(raw: unknown): WorkerLeaveState | null {
  const row = asRecord(raw);
  const today = asDate(row?.today);
  if (!row || !today || !Array.isArray(row.requests)) return null;
  const limits = asRecord(row.limits);
  return {
    today,
    maxSpanDays: asCount(limits?.max_span_days) ?? 31,
    cancellationUndoMinutes: asCount(limits?.cancellation_undo_minutes) ?? 15,
    leaveTypes: Array.isArray(row.leave_types) ? row.leave_types.flatMap((item) => {
      const type = asRecord(item);
      const key = asText(type?.key);
      const label = asText(type?.label);
      return type && key && label ? [{ key, label, requiresDescription: type.requires_description === true }] : [];
    }) : [],
    requests: row.requests.flatMap((item) => {
      const request = parseWorkerLeaveRequest(item);
      return request ? [request] : [];
    }),
  };
}
