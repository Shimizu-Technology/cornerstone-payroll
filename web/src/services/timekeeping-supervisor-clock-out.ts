import api from './api';
import { clientTimekeepingScheduleApi, timekeepingScheduleApi, type StaffAssistedPunchResult } from './timekeeping-schedule';
import { isForgottenClockOut, type WhosWorkingBoardData, type WhosWorkingShiftRow } from './timekeeping-today';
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

/**
 * The clock-out each kind of reviewer already has: staff and client managers record it the way the
 * Who's working page does. The server decides who may, and refuses their own record.
 */
export function clockOutFor(audience: 'staff' | 'supervisor' | 'client'): ClockOutApi {
  if (audience === 'supervisor') return supervisorClockOut;
  const scheduleApi = audience === 'client' ? clientTimekeepingScheduleApi : timekeepingScheduleApi;
  return (payload) => scheduleApi.staffClockOut(payload);
}

/** The company's break rules the clock-out follows (from Who's working). */
export interface ClockOutBreakRules {
  /** Seconds past which a break is "long" and stays paid until a reviewer checks it, by break type. */
  longBreakLimits: Record<string, number>;
  /** The company asks workers whether they worked through lunch: an unanswered lunch stays paid. */
  mealReliefQuestion: boolean;
}

/** The shift being clocked out, as the dialog shows it. */
export interface ClockOutTarget {
  employeeId: number;
  name: string;
  shiftId: string;
  clockedInAt: string;
  /** A break still open: it ends at the clock-out. */
  openBreak?: { type: string; label?: string | null; startedAt: string } | null;
  /** Open too long, so "now" is surely not when they stopped: the time starts empty. */
  forgotten?: boolean;
  /** Missing when the page couldn't load them: the note then gives the rule in general words. */
  breakRules?: ClockOutBreakRules | null;
}

/** The dialog's target for a row on Who's working. */
export function clockOutTargetFrom(row: WhosWorkingShiftRow, board: WhosWorkingBoardData): ClockOutTarget {
  return {
    employeeId: row.employee_id, name: row.full_name, shiftId: row.shift_id, clockedInAt: row.clocked_in_at,
    openBreak: row.on_break_since && row.break_type ? { type: row.break_type, label: row.break_type_label, startedAt: row.on_break_since } : null,
    breakRules: breakRulesFrom(board),
    forgotten: isForgottenClockOut(row),
  };
}

/** The rules as Who's working reports them, or null when it didn't. */
export function breakRulesFrom(board: { long_break_limits?: Record<string, number>; meal_relief_question?: boolean } | null | undefined): ClockOutBreakRules | null {
  if (!board?.long_break_limits) return null;
  return { longBreakLimits: board.long_break_limits, mealReliefQuestion: board.meal_relief_question === true };
}

const DEFAULT_BREAK_NAMES: Record<string, string> = { unpaid_meal: 'lunch', paid_rest: 'short break', on_duty_meal: 'on-duty meal' };

/** Whole minutes; a length is rounded up, so one just past its limit never reads as the limit. */
function minutesWords(seconds: number, round: (value: number) => number = Math.floor): string {
  const minutes = round(seconds / 60);
  // Non-breaking spaces keep a number with its unit on a narrow phone.
  if (minutes < 60) return `${minutes}\u00a0min`;
  const hours = Math.floor(minutes / 60);
  return minutes % 60 === 0 ? `${hours}\u00a0h` : `${hours}\u00a0h ${minutes % 60}\u00a0min`;
}

/**
 * What happens to a break still open when the shift is clocked out at clockedOutAt, by the same rules
 * as the worker's own clock-out: a lunch is unpaid at any length, a short break is paid, and a break
 * over the company's limit stays paid until a reviewer checks it. Null when no break is open.
 */
export function openBreakNote(target: ClockOutTarget, clockedOutAt: string | null): string | null {
  const open = target.openBreak;
  if (!open) return null;
  const name = open.label?.trim() ? open.label.trim().toLowerCase() : (DEFAULT_BREAK_NAMES[open.type] ?? 'break');
  const opening = `Their ${name} wasn’t ended. It ends at the same time`;
  const meal = open.type === 'unpaid_meal';
  const rules = target.breakRules;
  if (!rules) {
    return meal
      ? `${opening}. It isn’t paid, unless it runs past the company’s long-break limit or the company asks workers whether they worked through lunch: then it stays paid.`
      : `${opening} and is paid.`;
  }
  const limit = rules.longBreakLimits[open.type];
  const end = clockedOutAt ? Date.parse(clockedOutAt) : Number.NaN;
  const seconds = Number.isFinite(end) ? Math.max(0, (end - Date.parse(open.startedAt)) / 1000) : null;
  if (limit !== undefined && seconds !== null && seconds > limit) {
    return `${opening}. At ${minutesWords(seconds, Math.ceil)} it’s over the company’s ${minutesWords(limit)} limit, so it stays paid until a reviewer checks it in Review shifts.`;
  }
  if (meal) {
    return rules.mealReliefQuestion
      ? `${opening} and stays paid: this company asks workers whether they worked through lunch, and nobody has answered.`
      : `${opening} and isn’t paid.`;
  }
  return `${opening} and is paid.`;
}

/** One success line for a closed shift, shared by Today and Review shifts. */
export function clockOutSavedMessage(result: ClockOutResult, target: ClockOutTarget): string {
  const at = result.shift.clocked_out_at ? formatGuamInstant(result.shift.clocked_out_at) : 'the time you entered';
  return `Clocked ${target.name} out at ${at}. The shift goes to Review shifts, and ${target.name} can see who clocked them out and why.`;
}
