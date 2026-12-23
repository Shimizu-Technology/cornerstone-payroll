import api from './api';

export interface KioskSiteSummary {
  id: string;
  name: string;
  code: string | null;
  timezone: string;
  status: 'active' | 'archived';
}

export type KioskIdentificationMode = 'pin_only' | 'worker_code_and_pin';
export type KioskBreakType = 'paid_rest' | 'unpaid_meal' | 'on_duty_meal';

// One offered break as the server resolves it (W-B): a company-defined type
// or a built-in ("built_in:<kind>"). Lunch only by default.
export interface KioskBreakOption {
  id: string;
  company_break_type_id: string | null;
  built_in_key: KioskBreakType | null;
  name: string;
  kind: KioskBreakType;
  paid: boolean;
  expected_minutes: number;
  minimum_unpaid_minutes: number | null;
}

export const DEFAULT_KIOSK_BREAK_TYPES: readonly KioskBreakType[] = ['unpaid_meal'];
// Configurable pairing and renewal lengths (p1.17); strictly no infinite option.
export type KioskPairingDurationDays = 30 | 90 | 180 | 365;
export type KioskPauseTrigger = 'hourly_device' | 'daily_device' | 'hourly_company' | 'daily_company' | 'repeat_pause' | 'manager_lock';
/** Most a Lock all reason can hold (the database check). */
export const KIOSK_LOCK_REASON_MAX = 1000;

/** The shortest PIN-only PIN a company may allow. */
export type KioskPinMinimum = 4 | 5 | 6;

export interface KioskSettings {
  identification_mode: KioskIdentificationMode;
  /** The shortest PIN-only PIN the company allows; PINs may be longer, up to pin_max. */
  pin_length?: number;
  pin_length_options?: number[];
  pin_max?: number;
  break_types: KioskBreakType[];
  pairing_duration_days?: KioskPairingDurationDays;
  configured?: boolean;
}

export interface KioskPausedLock {
  state: 'paused';
  scope: 'device' | 'company';
  // Null while a manager unlock is required.
  paused_until: string | null;
  retry_after_seconds: number;
  requires_manager: boolean;
  trigger?: KioskPauseTrigger;
}

export type KioskLockState =
  | { state: 'open' }
  | { state: 'delay'; retry_after_seconds: number }
  | KioskPausedLock;

/** A manager's Lock all in force: who, when and why (staff only; AP-2). */
export interface KioskManagerLock {
  locked_at: string;
  locked_by: string | null;
  reason: string | null;
}

export type KioskCompanyLock = KioskLockState & { pause_count_24h?: number; manager_lock?: KioskManagerLock };

export interface LockAllDevicesResponse {
  locked: boolean;
  already_locked: boolean;
  devices_count: number;
  lock_event_id: string;
  company_lock?: KioskCompanyLock;
}

export interface AdminKioskDevice {
  id: string;
  name: string;
  site_id: string;
  site_name: string | null;
  status: 'pending_pairing' | 'paired' | 'revoked';
  expired: boolean;
  pairing_expired: boolean;
  pairing_expires_at: string | null;
  paired_at: string | null;
  expires_at: string | null;
  last_seen_at: string | null;
  revoked_at: string | null;
  revocation_reason: string | null;
  pin_locked_until: string | null;
  // Issued under an earlier switch activation; its credentials no longer work.
  re_pair_required: boolean;
  active_session_present: boolean;
  // From the lockout rework (PR B1); absent on older servers and null for revoked devices.
  lock?: KioskLockState | null;
  pause_count_24h?: number | null;
  // Annual device-token rotation ceiling: paired_at + 1 year, the last day setup can run to.
  renew_limit_at?: string | null;
  // False once setup already runs to the 1-year ceiling (including 365-day setups once paired).
  renewable?: boolean;
}

export interface AdminKioskCredential {
  id: string;
  employee_id: string;
  worker_code: string;
  status: 'active' | 'disabled';
  configured_at: string;
  disabled_at: string | null;
  locked_until: string | null;
  // From PIN only (PR B2); absent on older servers.
  pin_assigned?: boolean;
  code_typable?: boolean;
  pin_self_set_pending?: boolean;
}

export type KioskWorkerAppStatus = 'active' | 'invited' | 'not_invited' | 'inactive';

export interface AdminKioskWorkerRow {
  employee_id: string;
  full_name: string;
  status: string;
  credential: AdminKioskCredential | null;
  assigned_sites: Array<{ id: string; name: string }>;
  // Read-only roster summary; absent on servers that predate it.
  employment_type?: 'hourly' | 'salary' | 'contractor';
  /** hourly, annual, per_period, variable (salary) or flat_fee (contractor). */
  pay_type?: string;
  pay_rate?: string | null;
  pay_frequency?: string | null;
  employee_app_status?: KioskWorkerAppStatus;
  review_group_name?: string | null;
  /** The worker's AIRE kiosk PIN is waiting to move to Payroll at their first time clock sign-in. */
  legacy_pin_waiting?: boolean;
}

/** AIRE kiosk PINs carried over for the move to Payroll: counts only. */
export interface KioskLegacyPinsSummary {
  /** Whether Payroll has AIRE's lookup key; without it the stored PINs can't sign in. */
  key_configured: boolean;
  /** PINs that can still sign in: stored, not expired, and the key is set. */
  waiting_count: number;
  /** Every stored AIRE PIN, including expired ones. */
  stored_count: number;
  expires_at: string | null;
  /** Workers whose AIRE PIN was refused because a Payroll worker uses it too, and who still need a Payroll PIN. */
  conflict_employee_ids?: Array<number | string>;
}

/** What "Give PINs" would do right now, worked out by the server so the Workers list counts the same way. */
export interface KioskBulkPinsPreview {
  /** Eligible workers whose credential has no PIN of its own, or a duplicate one. */
  repair_count: number;
  /** Eligible workers with no credential yet who would get one now. */
  create_count: number;
  /** Eligible workers with no credential who can't get one because PIN only is full. */
  skipped_for_limit_count: number;
  /** Eligible workers whose valid PIN a rotation would change. */
  rotate_count: number;
  /** Slips a rotation would print. */
  rotate_slip_count: number;
}

export interface TimekeepingKiosksWorkspace {
  company_id: number;
  module_open: boolean;
  /** Company-scoped employee-surface `/kiosk` URL, when configured. */
  kiosk_url?: string | null;
  sites: KioskSiteSummary[];
  devices: AdminKioskDevice[];
  workers: AdminKioskWorkerRow[];
  // Kiosk spec 8.8. Each is optional so the page still works against a
  // server that predates PRs B1, B2 and B4b.
  settings?: KioskSettings;
  pin_only_limit?: number;
  pin_only_warning_at?: number;
  active_credential_count?: number;
  bulk_pins?: KioskBulkPinsPreview;
  company_lock?: KioskCompanyLock | null;
  unsaved_open_count?: number;
  legacy_pins?: KioskLegacyPinsSummary;
  /** PIN-only PINs shorter than the company minimum, or carried over from AIRE, that staff should replace. */
  pin_rotation_count?: number;
}

export interface CreateKioskDeviceResponse {
  device: AdminKioskDevice;
  pairing_code: string;
  pairing_expires_at: string;
}

export interface UpdateKioskSettingsResponse {
  settings: KioskSettings;
  pin_only_limit?: number;
  active_credential_count?: number;
}

// Raw PINs live only in React state for the slip and are never stored.
export interface KioskPinSlip {
  employee_id: string;
  full_name: string;
  worker_code: string | null;
  credential_id?: string;
  pin: string;
}

export type KioskPinMode = 'generate' | 'custom' | 'worker_self_set';
export interface AssignWorkerPinResponse {
  pin: string | null;
  mode?: KioskPinMode;
  credential: AdminKioskCredential & { pin_self_set_pending?: boolean };
}

export type CheckWorkerPinResponse =
  | { available: true }
  | { available: false; code: string; error: string };

export interface AssignAllPinsResponse {
  pins: KioskPinSlip[];
  assigned_count: number;
  /** Workers who had no credential and got one; absent on older servers. */
  created_count?: number;
  /** PIN only workers left without a PIN because the company is at the limit. */
  skipped_for_limit_count?: number;
  /** Workers new to time tracking left without a PIN because earlier payroll can't start time tracking yet. */
  skipped_for_unsealed_payroll_count?: number;
}

export type KioskUnsavedActionKind = 'clock_in' | 'clock_out' | 'break_start' | 'break_end' | 'break_end_clock_out';
export type KioskUnsavedState = 'open' | 'handled';

export interface KioskUnsavedActionHandled {
  by: string | { id?: string | number; name?: string | null; display_name?: string | null } | null;
  at: string;
  note: string | null;
}

export interface KioskUnsavedAction {
  id: string;
  worker: { employee_id: string; display_name: string };
  action_kind: KioskUnsavedActionKind;
  // The countdown time (commit_due_at).
  at: string;
  outcome: 'unresolved' | 'dropped' | 'refused' | null;
  outcome_reason: string | null;
  site: { id: string; name: string } | null;
  tablet: { id: string; name: string } | null;
  worker_told_at: string | null;
  leaving_reported_at: string | null;
  handled: KioskUnsavedActionHandled | null;
}

export interface KioskUnsavedActionsPage {
  unsaved_actions: KioskUnsavedAction[];
  next_cursor: string | null;
}

// Worker controls are shared by the employee and kiosk pages and can be
// invoked outside a page provider. Keep those calls in the signed-in portal.
const workerBase = (base: '/admin' | '/client') => api.isClientPortal ? '/client' : base;

const createTimekeepingKiosksApi = (base: '/admin' | '/client') => ({
  getWorkspace: () => api.get<TimekeepingKiosksWorkspace>(`${base}/timekeeping_kiosks`),

  createDevice: (payload: { site_id: string; name: string }) =>
    api.post<CreateKioskDeviceResponse>(`${base}/timekeeping_kiosks`, payload),

  revokeDevice: (deviceId: string, reason?: string, options?: { pendingOnly?: boolean }) =>
    api.post<{ device: AdminKioskDevice }>(`${base}/timekeeping_kiosks/${deviceId}/revoke`, {
      ...(reason ? { reason } : {}),
      ...(options?.pendingOnly ? { pending_only: true } : {}),
    }),

  configureWorkerCredential: (employeeId: string, payload: { worker_code: string; pin: string }) =>
    api.put<{ credential: AdminKioskCredential }>(`${workerBase(base)}/timekeeping_kiosks/workers/${employeeId}/credential`, payload),

  disableWorkerCredential: (employeeId: string) =>
    api.post<{ credential: AdminKioskCredential }>(`${workerBase(base)}/timekeeping_kiosks/workers/${employeeId}/credential/disable`, {}),

  updateSettings: (payload: {
    identification_mode?: KioskIdentificationMode;
    break_types?: KioskBreakType[];
    pairing_duration_days?: KioskPairingDurationDays;
    pin_length?: KioskPinMinimum;
  }) =>
    api.put<UpdateKioskSettingsResponse>(`${base}/timekeeping_kiosks/settings`, payload),

  assignWorkerPin: (employeeId: string, payload: { mode?: KioskPinMode; pin?: string; worker_code?: string } = {}) =>
    api.post<AssignWorkerPinResponse>(`${workerBase(base)}/timekeeping_kiosks/workers/${employeeId}/pin`, payload),

  // Whether a typed PIN can go to this worker (PIN only). The save checks again.
  checkWorkerPin: (employeeId: string, pin: string) =>
    api.post<CheckWorkerPinResponse>(`${workerBase(base)}/timekeeping_kiosks/workers/${employeeId}/pin/check`, { pin }),

  // By default only workers with a missing or duplicate PIN get one; rotating
  // every valid PIN needs confirm "ROTATE <n>".
  assignAllWorkerPins: (payload: { rotate_valid: true; confirm: string } | Record<string, never> = {}) =>
    api.post<AssignAllPinsResponse>(`${workerBase(base)}/timekeeping_kiosks/workers/pins/assign_all`, payload),

  unlockDevice: (deviceId: string) =>
    api.post<{ device: AdminKioskDevice }>(`${base}/timekeeping_kiosks/${deviceId}/unlock`, {}),

  unlockAllDevices: () =>
    api.post<{ unlocked: boolean; devices_count: number }>(`${base}/timekeeping_kiosks/unlock_all`, {}),

  // A manager lock on every time clock; the reason is required and recorded (AP-2).
  lockAllDevices: (reason: string) =>
    api.post<LockAllDevicesResponse>(`${base}/timekeeping_kiosks/lock_all`, { reason }),

  unlockWorkerCredential: (employeeId: string) =>
    api.post<{ credential: AdminKioskCredential }>(`${workerBase(base)}/timekeeping_kiosks/workers/${employeeId}/credential/unlock`, {}),

  renewDevice: (deviceId: string) =>
    api.post<{ device: AdminKioskDevice; extended?: boolean }>(`${base}/timekeeping_kiosks/${deviceId}/renew`, {}),

  changeDeviceSite: (deviceId: string, siteId: string) =>
    api.patch<{ device: AdminKioskDevice }>(`${base}/timekeeping_kiosks/devices/${deviceId}/site`, {
      site_id: siteId,
    }),

  listUnsavedActions: (params: { state: KioskUnsavedState; cursor?: string | null }) =>
    api.get<KioskUnsavedActionsPage>(`${base}/timekeeping_kiosks/unsaved_actions`, {
      state: params.state,
      cursor: params.cursor || undefined,
    }),

  handleUnsavedAction: (id: string, note?: string) =>
    api.post<{ unsaved_action?: KioskUnsavedAction }>(
      `${base}/timekeeping_kiosks/unsaved_actions/${id}/handle`,
      note ? { note } : {},
    ),
});

export const timekeepingKiosksApi = {
  ...createTimekeepingKiosksApi('/admin'),
  // Staff only: deletes every AIRE PIN copy for the company. The client API has no such call.
  expireLegacyPins: () =>
    api.post<{ deleted_count: number; legacy_pins: KioskLegacyPinsSummary }>('/admin/timekeeping_kiosks/legacy_pins/expire', {}),
};
export const clientTimekeepingKiosksApi = createTimekeepingKiosksApi('/client');
