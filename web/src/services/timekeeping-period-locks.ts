import type { SendPost } from '@/lib/useStepUpPost';
import api from '@/services/api';

/** Who made a lock or unlock: the Cornerstone firm, or the client company's own team. */
export type TimeLockActorKind = 'cornerstone' | 'your_team';

/**
 * A locked date range. Client managers get "Cornerstone" as `locked_by` / `unlocked_by` and no
 * reason for the firm's own entries; names and reasons only for their own team's. Staff get all.
 */
export interface TimekeepingPeriodLock {
  id: string;
  starts_on: string;
  ends_on: string;
  status: 'locked' | 'unlocked';
  lock_reason: string | null;
  locked_at: string;
  locked_by: string | null;
  locked_by_kind: TimeLockActorKind;
  unlock_reason: string | null;
  unlocked_at: string | null;
  unlocked_by: string | null;
  unlocked_by_kind: TimeLockActorKind | null;
}

export interface TimekeepingPeriodLocksWorkspace {
  timezone: string;
  can_lock: boolean;
  can_unlock: boolean;
  can_correct_locked_time: boolean;
  locks: TimekeepingPeriodLock[];
}

/**
 * Timekeeping period locks (p2.09): lock reviewed dates, audited unlock. Both changes need a fresh
 * sign-in check, so they're sent with `useStepUpPost`.
 */
const createTimekeepingPeriodLocksApi = (base: '/admin' | '/client') => ({
  list: () => api.get<TimekeepingPeriodLocksWorkspace>(`${base}/timekeeping_period_locks`),

  lock: (payload: { action_key: string; starts_on: string; ends_on: string; reason: string }, post: SendPost) =>
    post<{ lock: TimekeepingPeriodLock }>(`${base}/timekeeping_period_locks`, payload),

  unlock: (lockId: string, payload: { action_key: string; reason: string }, post: SendPost) =>
    post<{ lock: TimekeepingPeriodLock }>(`${base}/timekeeping_period_locks/${lockId}/unlock`, payload),
});

export const timekeepingPeriodLocksApi = createTimekeepingPeriodLocksApi('/admin');
export const clientTimekeepingPeriodLocksApi = createTimekeepingPeriodLocksApi('/client');
