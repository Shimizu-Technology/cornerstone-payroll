import api from '@/services/api';

/** A company's scheduled clocking rules and hours alert thresholds (p3.02). Every rule is off until saved. */
export interface TimekeepingClockRules {
  /** A company window that replaces each scheduled shift's own; null keeps each shift's window. */
  early_clock_in_minutes: number | null;
  schedule_required: boolean;
  /** Null: no alert. */
  daily_alert_minutes: number | null;
  weekly_alert_minutes: number | null;
  /** Off by default. Only completed ordinary shifts within auto_approve_max_minutes auto-approve. */
  auto_approve_ordinary_shifts: boolean;
  auto_approve_max_minutes: number | null;
  /** Minutes either side of a scheduled end that still auto-approve; null means 0. */
  auto_approve_clock_out_grace_minutes?: number | null;
  lock_version: number;
  saved: boolean;
  updated_at: string | null;
  updated_by_name: string | null;
  limits: {
    max_early_clock_in_minutes: number;
    max_daily_alert_minutes: number;
    max_weekly_alert_minutes: number;
    max_auto_approve_minutes?: number;
    default_auto_approve_minutes?: number;
    max_clock_out_grace_minutes?: number;
  };
}

export interface TimekeepingClockRulesInput {
  early_clock_in_minutes: number | null;
  schedule_required: boolean;
  daily_alert_minutes: number | null;
  weekly_alert_minutes: number | null;
  auto_approve_ordinary_shifts: boolean;
  auto_approve_max_minutes: number | null;
  auto_approve_clock_out_grace_minutes: number | null;
  /** The version the editor loaded, so a second editor's save is refused instead of overwritten. */
  expected_lock_version: number;
}

export const timekeepingClockRulesApi = {
  get: () => api.get<TimekeepingClockRules>('/admin/timekeeping_clock_rules'),
  update: (input: TimekeepingClockRulesInput) => api.put<TimekeepingClockRules>('/admin/timekeeping_clock_rules', input),
};
