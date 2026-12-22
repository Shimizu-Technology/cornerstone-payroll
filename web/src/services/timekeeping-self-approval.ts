import type { SendPost } from '@/lib/useStepUpPost';
import api from '@/services/api';

/** "Approvers can approve their own time", turned on per named approver. Staff with Client management only. */
export interface SelfApprovalGrant {
  id: string;
  status: 'active' | 'revoked';
  /** False once the person no longer approves time here or no longer has an employee record here. */
  in_effect: boolean;
  user: { id: string; name: string; email: string };
  reason: string;
  granted_by: string;
  granted_at: string;
  revoked_by: string | null;
  revoked_at: string | null;
  revocation_reason: string | null;
}

export interface SelfApprovalWorkspace {
  /** True while at least one approver can approve their own time. */
  enabled: boolean;
  grants: SelfApprovalGrant[];
  /** Approvers here who also clock in here, and don't have it yet. Never the person looking. */
  candidates: { id: string; name: string; email: string }[];
}

/** Every change needs a fresh sign-in check: send it with `useStepUpPost`. */
export const selfApprovalApi = {
  workspace: () => api.get<SelfApprovalWorkspace>('/admin/timekeeping_self_approval_grants'),
  grant: (payload: { user_id: string; reason: string }, post: SendPost) =>
    post<{ grant: SelfApprovalGrant }>('/admin/timekeeping_self_approval_grants', payload),
  revoke: (grantId: string, reason: string, post: SendPost) =>
    post<{ grant: SelfApprovalGrant }>(`/admin/timekeeping_self_approval_grants/${grantId}/revoke`, { reason }),
};
