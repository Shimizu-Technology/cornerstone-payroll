import type { SendPost } from '@/lib/useStepUpPost';
import api from '@/services/api';

/** p3.06 (#879): the active native timekeeping cutoff for staff, client managers and time supervisors. */
export type CutoffStage = '48h' | '24h' | '4h' | 'locked';
export type CutoffAction = 'lock_now' | 'change' | 'reset';

export interface CutoffNotice {
  notice_id: string;
  stage: CutoffStage;
  cutoff_at: string;
  time_zone: string;
  period: { start_date: string; end_date: string };
  acknowledged: boolean;
}

export interface CutoffHistoryItem {
  /** Staff only. */
  id?: number;
  action: CutoffAction;
  cutoff_at: string;
  previous_cutoff_at: string;
  /** Who made the change: the Cornerstone firm or the client company's own team. */
  actor_kind?: 'cornerstone' | 'your_team';
  /** Staff see both always; client managers only for their own team's changes. */
  reason?: string;
  actor_name?: string;
  created_at: string;
}

export interface ActiveCutoff {
  period: { id: number; start_date: string; end_date: string; pay_date: string };
  cutoff_at: string;
  policy_cutoff_at: string | null;
  source: 'policy' | 'override';
  state: 'scheduled' | 'locked';
  stage: CutoffStage | 'none';
  notice_version: number;
  time_zone: string;
  pending_approval_count: number;
  /** Whose shifts the count covers: the whole company, or the viewer's review groups. */
  pending_approval_scope: 'company' | 'review_groups';
  /** Operators only. */
  window?: { earliest_at: string; latest_at: string; lock_now_available_at: string };
  history?: CutoffHistoryItem[];
  can_lock_now?: boolean;
  can_change?: boolean;
  can_reset?: boolean;
  unavailable_reason?: string | null;
}

export interface CutoffWorkspace {
  enabled: boolean;
  can_manage: boolean;
  cutoff: ActiveCutoff | null;
  notice: CutoffNotice | null;
}

export type CutoffBase = '/admin' | '/client' | '/supervisor';

export function createTimekeepingCutoffApi(base: CutoffBase) {
  return {
    get: () => api.get<CutoffWorkspace>(`${base}/timekeeping_cutoff`),
    acknowledge: (notice: Pick<CutoffNotice, 'notice_id' | 'stage'>) =>
      api.post<{ notice: CutoffNotice }>(`${base}/timekeeping_cutoff/acknowledge`, {
        notice_id: notice.notice_id,
        stage: notice.stage,
      }),
    /** Needs a fresh sign-in check: send it with `useStepUpPost`. */
    change: (payload: {
      pay_period_id: number;
      lock_action: CutoffAction;
      cutoff_at?: string;
      reason: string;
      request_id: string;
      expected_notice_version: number;
    }, post: SendPost) => post<CutoffWorkspace>(`${base}/timekeeping_cutoff/changes`, payload),
  };
}

export type TimekeepingCutoffApi = ReturnType<typeof createTimekeepingCutoffApi>;
export const staffCutoffApi = createTimekeepingCutoffApi('/admin');
export const clientCutoffApi = createTimekeepingCutoffApi('/client');
export const supervisorCutoffApi = createTimekeepingCutoffApi('/supervisor');

export function newCutoffRequestId(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  const hex = (length: number) => Array.from({ length }, () => Math.floor(Math.random() * 16).toString(16)).join('');
  return `${hex(8)}-${hex(4)}-4${hex(3)}-a${hex(3)}-${hex(12)}`;
}

/** "Thu, Dec 17, 5:00 PM" in the cutoff's own time zone. */
export function formatCutoffTime(iso: string, timeZone: string): string {
  return new Intl.DateTimeFormat('en-US', {
    timeZone, weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit',
  }).format(new Date(iso));
}

const NAMED_ZONES: Record<string, string> = {
  'Pacific/Guam': 'Guam time (ChST)',
  'Pacific/Saipan': 'Saipan time (ChST)',
};

/**
 * A time zone people can read: "Guam time (ChST)", never the raw "Pacific/Guam" code. Given the
 * time being shown, it names the zone as it is at that moment ("Eastern Daylight Time" on March 15,
 * even if read in winter); with no time, it uses the zone's generic name ("Eastern Time").
 */
export function timeZoneLabel(timeZone: string, at?: string | Date): string {
  const named = NAMED_ZONES[timeZone];
  if (named) return named;
  const when = at === undefined ? null : new Date(at);
  const instant = when && !Number.isNaN(when.getTime()) ? when : null;
  const zoneName = (style: 'long' | 'longGeneric', date: Date): string | undefined => {
    try {
      return new Intl.DateTimeFormat('en-US', { timeZone, timeZoneName: style })
        .formatToParts(date)
        .find((item) => item.type === 'timeZoneName')?.value;
    } catch {
      return undefined;
    }
  };
  const name = instant ? zoneName('long', instant) : zoneName('longGeneric', new Date());
  if (name) return name;
  // An unknown zone falls through to a readable form of its code.
  const city = timeZone.split('/').pop() ?? timeZone;
  return `${city.replace(/_/g, ' ')} time`;
}

/** "Dec 1–15" (or "Dec 16–Jan 1" across months). */
export function formatCutoffPeriod(period: { start_date: string; end_date: string }): string {
  const parse = (value: string) => new Date(`${value}T00:00:00Z`);
  const month = (date: Date) => date.toLocaleString('en-US', { month: 'short', timeZone: 'UTC' });
  const start = parse(period.start_date);
  const end = parse(period.end_date);
  const tail = month(start) === month(end) ? `${end.getUTCDate()}` : `${month(end)} ${end.getUTCDate()}`;
  return `${month(start)} ${start.getUTCDate()}–${tail}`;
}

interface WallTime { year: number; month: number; day: number; hour: number; minute: number; second: number }

function wallTimeAt(ms: number, timeZone: string): WallTime {
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone, hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit',
  }).formatToParts(new Date(ms));
  const get = (type: Intl.DateTimeFormatPartTypes) => Number(parts.find((part) => part.type === type)?.value);
  return { year: get('year'), month: get('month'), day: get('day'), hour: get('hour'), minute: get('minute'), second: get('second') };
}

const pad = (value: number) => String(value).padStart(2, '0');

/** The zone's UTC offset in minutes at an instant (DST included). */
function zoneOffsetMinutes(ms: number, timeZone: string): number {
  const wall = wallTimeAt(ms, timeZone);
  const asUtc = Date.UTC(wall.year, wall.month - 1, wall.day, wall.hour, wall.minute, wall.second);
  return Math.round((asUtc - Math.floor(ms / 1000) * 1000) / 60000);
}

/** "2026-12-18T09:00" for a datetime-local input: the instant's wall clock in the cutoff's zone. */
export function toZonedLocalInput(iso: string, timeZone: string): string {
  const wall = wallTimeAt(new Date(iso).getTime(), timeZone);
  return `${wall.year}-${pad(wall.month)}-${pad(wall.day)}T${pad(wall.hour)}:${pad(wall.minute)}`;
}

/**
 * "2026-12-18T09:00" read as that wall time in the zone, as an ISO string with the zone's own offset
 * for that date ("...+10:00"; "...+00:00" for UTC), so a move across a DST change keeps the time the
 * person chose. null when the wall time does not exist in the zone (the spring-forward gap).
 */
export function zonedLocalToIso(local: string, timeZone: string): string | null {
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})/.exec(local);
  if (!match) return null;
  const [year, month, day, hour, minute] = match.slice(1).map(Number);
  const wallAsUtc = Date.UTC(year, month - 1, day, hour, minute);
  let offset = zoneOffsetMinutes(wallAsUtc, timeZone);
  let instant = wallAsUtc - offset * 60_000;
  const settled = zoneOffsetMinutes(instant, timeZone);
  if (settled !== offset) {
    offset = settled;
    instant = wallAsUtc - offset * 60_000;
  }
  const check = wallTimeAt(instant, timeZone);
  if (check.year !== year || check.month !== month || check.day !== day || check.hour !== hour || check.minute !== minute) return null;

  const sign = offset < 0 ? '-' : '+';
  const abs = Math.abs(offset);
  return `${match[1]}-${match[2]}-${match[3]}T${match[4]}:${match[5]}:00${sign}${pad(Math.floor(abs / 60))}:${pad(abs % 60)}`;
}
