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

/** A payload of another shape is a load failure, never a page crash. */
function workspaceOrThrow(body: unknown): SelfApprovalWorkspace {
  const value = body as Partial<SelfApprovalWorkspace> | null;
  if (!value || typeof value.enabled !== 'boolean' || !Array.isArray(value.grants) || !Array.isArray(value.candidates)) {
    throw new Error('The self-approval setting came back in an unexpected shape.');
  }
  return value as SelfApprovalWorkspace;
}

/** Every change needs a fresh sign-in check: send it with `useStepUpPost`. */
export const selfApprovalApi = {
  workspace: async () => workspaceOrThrow(await api.get<unknown>('/admin/timekeeping_self_approval_grants')),
  grant: (payload: { user_id: string; reason: string }, post: SendPost) =>
    post<{ grant: SelfApprovalGrant }>('/admin/timekeeping_self_approval_grants', payload),
  revoke: (grantId: string, reason: string, post: SendPost) =>
    post<{ grant: SelfApprovalGrant }>(`/admin/timekeeping_self_approval_grants/${grantId}/revoke`, { reason }),
};
