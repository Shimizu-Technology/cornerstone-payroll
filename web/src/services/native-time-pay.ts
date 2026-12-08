import api from '@/services/api';

export type NativeTimePayOutcome =
  | 'applied'
  | 'unchanged'
  | 'kept_saved_hours'
  | 'skipped_excluded'
  | 'skipped_not_on_final_run'
  | 'removed';

export interface NativeTimePayLine {
  employee_id: number;
  employee_name: string;
  outcome: NativeTimePayOutcome;
  regular_hours?: string;
  overtime_hours?: string;
  pay_rate?: string;
  previous_source?: string | null;
  day_count: number;
}

export interface NativeTimePayApplication {
  id: number;
  manifest_digest: string;
  source_digest: string;
  employee_count: number;
  day_count: number;
  applied_at: string;
  applied_by_name: string | null;
  lines: NativeTimePayLine[];
}

export interface NativeTimePayAvailability {
  enabled: boolean;
  reason?: string | null;
  message?: string | null;
  authorization?: { id: number; starts_on: string; ends_on: string | null };
  latest_application?: NativeTimePayApplication | null;
}

export interface NativeTimePayBlocker {
  employee_id: number | null;
  employee_name: string | null;
  code: string;
  message: string;
}

export interface NativeTimePayApplyResponse {
  replayed: boolean;
  application: NativeTimePayApplication;
  native_time_pay: NativeTimePayAvailability;
}

export function newNativeTimePayKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `payroll-time-${crypto.randomUUID()}`;
  }
  return `payroll-time-${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

export const nativeTimePayApi = {
  async getAvailability(payPeriodId: number, signal?: AbortSignal): Promise<NativeTimePayAvailability> {
    const response = await api.get<{ native_time_pay: NativeTimePayAvailability }>(
      `/admin/pay_periods/${payPeriodId}/native_time_pay`,
      undefined,
      { signal }
    );
    return response.native_time_pay;
  },

  async apply(payPeriodId: number, expectedManifestDigest: string, idempotencyKey: string): Promise<NativeTimePayApplyResponse> {
    return api.post<NativeTimePayApplyResponse>(`/admin/pay_periods/${payPeriodId}/native_time_pay`, {
      idempotency_key: idempotencyKey,
      expected_manifest_digest: expectedManifestDigest,
    });
  },
};
