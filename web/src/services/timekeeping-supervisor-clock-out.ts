import api from './api';
import type { StaffAssistedPunchResult } from './timekeeping-schedule';
import { formatGuamInstant } from '@/lib/guam-instant';

export interface ClockOutRequest {
  employee_id: number;
  shift_id: string;
  action_key: string;
  /** When the worker actually stopped, as an ISO instant. */
  clocked_out_at: string;
  reason: string;
}

export type ClockOutResult = StaffAssistedPunchResult & { actor_name?: string };

/** Who may clock out a worker who forgot, and through which route. */
export type ClockOutApi = (payload: ClockOutRequest) => Promise<ClockOutResult>;

/**
 * A time supervisor clocks out a team member in their review groups (Phase 2). The server refuses
 * their own record, other review groups, locked periods and time a settled payroll already covers.
 */
export const supervisorClockOut: ClockOutApi = ({ shift_id, ...body }) =>
  api.post<ClockOutResult>(`/supervisor/timekeeping_reviews/shifts/${encodeURIComponent(shift_id)}/clock_out`, body);

/** The shift being clocked out, as the dialog shows it. */
export interface ClockOutTarget {
  employeeId: number;
  name: string;
  shiftId: string;
  clockedInAt: string;
}

/** One success line for a closed shift, shared by Today and Review shifts. */
export function clockOutSavedMessage(result: ClockOutResult, target: ClockOutTarget): string {
  const at = result.shift.clocked_out_at ? formatGuamInstant(result.shift.clocked_out_at) : 'the time you entered';
  return `Clocked ${target.name} out at ${at}. The shift goes to Review shifts, and ${target.name} can see who clocked them out and why.`;
}
