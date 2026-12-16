import api from '@/services/api';

export interface TimekeepingPeriodLock {
  id: string;
  starts_on: string;
  ends_on: string;
  status: 'locked' | 'unlocked';
  lock_reason: string;
  locked_at: string;
  locked_by: string | null;
  unlock_reason: string | null;
  unlocked_at: string | null;
  unlocked_by: string | null;
}

export interface TimekeepingPeriodLocksWorkspace {
  timezone: string;
  can_lock: boolean;
  can_unlock: boolean;
  can_correct_locked_time: boolean;
  locks: TimekeepingPeriodLock[];
}

/** Timekeeping period locks (p2.09): lock reviewed dates, audited unlock. */
const createTimekeepingPeriodLocksApi = (base: '/admin' | '/client') => ({
  list: () => api.get<TimekeepingPeriodLocksWorkspace>(`${base}/timekeeping_period_locks`),

  lock: (payload: { action_key: string; starts_on: string; ends_on: string; reason: string }) =>
    api.post<{ lock: TimekeepingPeriodLock }>(`${base}/timekeeping_period_locks`, payload),

  unlock: (lockId: string, payload: { action_key: string; reason: string }) =>
    api.post<{ lock: TimekeepingPeriodLock }>(`${base}/timekeeping_period_locks/${lockId}/unlock`, payload),
});

export const timekeepingPeriodLocksApi = createTimekeepingPeriodLocksApi('/admin');
export const clientTimekeepingPeriodLocksApi = createTimekeepingPeriodLocksApi('/client');
