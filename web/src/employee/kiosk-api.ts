import { API_BASE_URL } from './config';

export interface KioskDeviceInfo {
  id: string;
  name: string;
  company_name: string;
  site_id: string;
  site_name: string;
  timezone: string;
  paired_at: string | null;
  expires_at: string | null;
}

export interface KioskPairResponse {
  device_token: string;
  device: KioskDeviceInfo;
}

export interface KioskStatusResponse {
  device: KioskDeviceInfo;
  timezone: string;
  server_now: string;
  local_date: string;
}

export interface KioskWorkCategoryOption {
  id: string;
  name: string;
  code: string | null;
}

export interface KioskShiftSummary {
  id: string;
  status: 'working' | 'on_break' | 'completed';
  timezone: string;
  clocked_in_at: string;
  clocked_out_at: string | null;
  clock_in_work_date: string;
  clock_out_work_date: string | null;
  workweek_started_on: string;
  crosses_midnight: boolean;
  worked_seconds: number | null;
}

export interface KioskSessionResponse {
  session_token: string;
  expires_at: string;
  ttl_seconds: number;
  timezone: string;
  server_now: string;
  local_date: string;
  site: {
    id: string;
    name: string;
    timezone: string;
  };
  worker: {
    display_name: string;
    status: 'clocked_out' | 'working' | 'on_break';
    active_shift: KioskShiftSummary | null;
    assignment_version: number;
    allowed_work_categories: KioskWorkCategoryOption[];
  };
}

export interface KioskClockActionResponse {
  action: 'clock_in' | 'clock_out';
  action_key: string;
  saved: boolean;
  status: 'working' | 'on_break' | 'completed';
  timezone: string;
  site: { id: string; name: string };
  punch: {
    id: string;
    punch_type: 'clock_in' | 'clock_out';
    capture_channel: string;
    occurred_at: string;
    work_date: string;
    timezone: string;
  };
  shift: KioskShiftSummary;
}

export class KioskApiError extends Error {
  status: number;
  code: string;
  retryAfterSeconds?: number;

  constructor(message: string, status: number, code: string, retryAfterSeconds?: number) {
    super(message);
    this.name = 'KioskApiError';
    this.status = status;
    this.code = code;
    this.retryAfterSeconds = retryAfterSeconds;
  }
}

export const KIOSK_DEVICE_TOKEN_STORAGE_KEY = 'cornerstone_kiosk_device_token';

export function isDeviceRevokedOrExpiredCode(code: string): boolean {
  return code === 'kiosk_device_unauthorized' || code === 'kiosk_device_expired' || code === 'module_switched_off';
}

export function isSessionInvalidCode(code: string): boolean {
  return code === 'kiosk_session_unauthorized' || code === 'kiosk_session_expired';
}

async function kioskRequest<T>(
  path: string,
  options: {
    method: 'GET' | 'POST';
    deviceToken?: string;
    sessionToken?: string;
    idempotencyKey?: string;
    body?: Record<string, unknown>;
    baseUrl?: string;
  },
): Promise<T> {
  const base = (options.baseUrl ?? API_BASE_URL).replace(/\/+$/, '');
  const headers: Record<string, string> = {
    Accept: 'application/json',
  };
  if (options.body) {
    headers['Content-Type'] = 'application/json';
  }
  if (options.deviceToken) {
    headers['X-Kiosk-Device-Token'] = options.deviceToken;
  }
  if (options.sessionToken) {
    headers['X-Kiosk-Session-Token'] = options.sessionToken;
  }
  if (options.idempotencyKey) {
    headers['Idempotency-Key'] = options.idempotencyKey;
  }

  const response = await fetch(`${base}/api/v1/kiosk${path}`, {
    method: options.method,
    headers,
    body: options.body ? JSON.stringify(options.body) : undefined,
    credentials: 'omit',
    cache: 'no-store',
  });

  const payload = await response.json().catch(() => ({})) as Record<string, unknown>;
  if (!response.ok) {
    const code = typeof payload.code === 'string' ? payload.code : 'kiosk_error';
    const message = typeof payload.error === 'string' ? payload.error : 'Kiosk request failed.';
    const retryAfter = typeof payload.retry_after_seconds === 'number'
      ? payload.retry_after_seconds
      : undefined;
    throw new KioskApiError(message, response.status, code, retryAfter);
  }

  return payload as T;
}

export function generateKioskActionKey(prefix: 'kiosk-in' | 'kiosk-out'): string {
  const random = typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
    ? crypto.randomUUID()
    : `${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
  return `${prefix}-${random}`;
}

export const kioskApi = {
  pair: (pairingCode: string, baseUrl?: string) =>
    kioskRequest<KioskPairResponse>('/pair', {
      method: 'POST',
      body: { pairing_code: pairingCode },
      baseUrl,
    }),

  status: (deviceToken: string, baseUrl?: string) =>
    kioskRequest<KioskStatusResponse>('/status', {
      method: 'GET',
      deviceToken,
      baseUrl,
    }),

  startSession: (deviceToken: string, workerCode: string, pin: string, baseUrl?: string) =>
    kioskRequest<KioskSessionResponse>('/sessions', {
      method: 'POST',
      deviceToken,
      body: { worker_code: workerCode, pin },
      baseUrl,
    }),

  endSession: (deviceToken: string, sessionToken: string, baseUrl?: string) =>
    kioskRequest<{ ended: boolean }>('/sessions/end', {
      method: 'POST',
      deviceToken,
      sessionToken,
      baseUrl,
    }),

  clockIn: (
    deviceToken: string,
    sessionToken: string,
    params: { actionKey: string; workCategoryId?: string | null; assignmentVersion?: number },
    baseUrl?: string,
  ) =>
    kioskRequest<KioskClockActionResponse>('/clock/in', {
      method: 'POST',
      deviceToken,
      sessionToken,
      idempotencyKey: params.actionKey,
      body: {
        action_key: params.actionKey,
        ...(params.workCategoryId
          ? { work_category_id: params.workCategoryId, assignment_version: params.assignmentVersion }
          : {}),
      },
      baseUrl,
    }),

  clockOut: (
    deviceToken: string,
    sessionToken: string,
    params: { actionKey: string; shiftId?: string | null },
    baseUrl?: string,
  ) =>
    kioskRequest<KioskClockActionResponse>('/clock/out', {
      method: 'POST',
      deviceToken,
      sessionToken,
      idempotencyKey: params.actionKey,
      body: {
        action_key: params.actionKey,
        ...(params.shiftId ? { shift_id: params.shiftId } : {}),
      },
      baseUrl,
    }),
};
