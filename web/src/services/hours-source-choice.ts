export interface HoursSource {
  key: string;
  label: string;
}

export interface HoursSources {
  primary: HoursSource;
  secondary: HoursSource[];
  available_primary_keys: string[];
  portal_format: HoursSource | null;
}

export interface HoursSourceConflict {
  employee_id: number;
  employee_name: string;
  saved_source: string;
  incoming_source: string;
  saved_regular_hours: string | number;
  saved_overtime_hours: string | number;
  /** The hours this change would use, when the change knows them (Manual entry does). */
  incoming_regular_hours?: string | number;
  incoming_overtime_hours?: string | number;
  can_keep: boolean;
  keep_skips_row: boolean;
  can_replace: boolean;
  replacement_hold: string | null;
  token: string;
}

export type HoursSourceChoice = 'keep' | 'replace';
type Prompt = (conflict: HoursSourceConflict) => Promise<HoursSourceChoice | null>;

let prompt: Prompt | undefined;

export function registerHoursSourcePrompt(handler: Prompt) {
  prompt = handler;
  return () => { if (prompt === handler) prompt = undefined; };
}

export function requestHoursSourceChoice(conflict: HoursSourceConflict) {
  return prompt?.(conflict);
}
