import api from '@/services/api';

export type TimekeepingAttestationExceptionType = 'meal_waiver' | 'split_shift_emergency';

export interface TimekeepingExceptionAttestationRequest {
  action_key: string;
  exception_type: TimekeepingAttestationExceptionType;
  reason: string;
  evidence_summary: string;
  work_date?: string | null;
  related_shift_id?: string | null;
}

export interface TimekeepingExceptionAttestationResponse {
  action: 'attest_exception';
  action_key: string;
  saved: boolean;
  status: string;
  timezone: string;
  exception: Record<string, unknown>;
  shift: Record<string, unknown>;
}

/**
 * Narrow Phase 1 operator path for recording independently supported employer
 * attestation of worker-reported meal waivers and completed >14h split-shift
 * emergency pairs. Uses normal staff authentication and X-Company-Id scoping.
 */
export const timekeepingAttestationApi = {
  attest: (
    companyId: number,
    shiftId: string | number,
    payload: TimekeepingExceptionAttestationRequest,
  ) => {
    const body: Record<string, unknown> = {
      action_key: payload.action_key,
      exception_type: payload.exception_type,
      reason: payload.reason.trim(),
      evidence_summary: payload.evidence_summary.trim(),
    };
    if (payload.work_date) body.work_date = payload.work_date;
    if (payload.related_shift_id) body.related_shift_id = String(payload.related_shift_id);

    return api.post<TimekeepingExceptionAttestationResponse>(
      `/admin/timekeeping/shifts/${encodeURIComponent(String(shiftId))}/exceptions/attest`,
      body,
      { companyId },
    );
  },
};
