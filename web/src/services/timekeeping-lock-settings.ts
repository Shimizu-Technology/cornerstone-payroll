import type { SendPost } from '@/lib/useStepUpPost';
import api from '@/services/api';

/** How the selected company uses the time cutoff, and who may lock its time (W-D). Organization admins only. */
export type TimeCutoffMode = 'off' | 'remind' | 'lock';

export interface TimeCutoffModeSettings {
  mode: TimeCutoffMode;
  modes: TimeCutoffMode[];
  /** False while "lock" only reminds: unapproved time still reaches the pay run. */
  lock_enforced: boolean;
  version: number;
  clock_on: boolean;
}

export type TimeLockPersonKind = 'staff' | 'client';

export interface TimeLockGrant {
  id: string;
  status: 'active' | 'expired' | 'revoked';
  /** False once the person is deactivated, unassigned or no longer a manager. */
  in_effect: boolean;
  kind: TimeLockPersonKind;
  user: { id: string; name: string; email: string };
  reason: string;
  granted_by: string;
  granted_at: string;
  expires_on: string | null;
  revoked_by: string | null;
  revoked_at: string | null;
  revocation_reason: string | null;
}

export interface TimeLockGrantsWorkspace {
  grants: TimeLockGrant[];
  candidates: { id: string; name: string; email: string; kind: TimeLockPersonKind }[];
}

/** Every change needs a fresh sign-in check: send it with `useStepUpPost`. */
export const timeLockSettingsApi = {
  mode: () => api.get<TimeCutoffModeSettings>('/admin/timekeeping_cutoff_mode'),
  changeMode: (payload: { mode: TimeCutoffMode; reason: string; expected_version: number }, post: SendPost) =>
    post<TimeCutoffModeSettings>('/admin/timekeeping_cutoff_mode', payload),
  grants: () => api.get<TimeLockGrantsWorkspace>('/admin/timekeeping_lock_grants'),
  grant: (payload: { user_id: string; reason: string; expires_on?: string }, post: SendPost) =>
    post<{ grant: TimeLockGrant }>('/admin/timekeeping_lock_grants', payload),
  revoke: (grantId: string, reason: string, post: SendPost) =>
    post<{ grant: TimeLockGrant }>(`/admin/timekeeping_lock_grants/${grantId}/revoke`, { reason }),
};
