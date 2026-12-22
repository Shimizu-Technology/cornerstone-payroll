import api from './api';

/** One active kiosk worker the viewer may help (#877). Never carries a PIN. */
export interface KioskPinHelpWorker {
  employee_id: string;
  full_name: string;
  worker_code: string;
  locked_until: string | null;
  pin_self_set_pending?: boolean;
  /** A 1099 contractor: no employee app, so no "Let them set it in the app". Older servers omit it. */
  contractor?: boolean;
}

/** Time clock pauses after too many wrong PINs. Counts only, never a site or device name. */
export interface KioskPauses {
  company_paused: boolean;
  paused_device_count: number;
  /** A pause that stays until a Payroll administrator unlocks it. */
  requires_manager: boolean;
  /** A manager locked every time clock (Lock all, AP-2): not a wrong-PIN pause. */
  manager_locked?: boolean;
}

export interface KioskPinHelp {
  /** "company" for staff; "review_groups" for a time supervisor. */
  scope: 'company' | 'review_groups';
  review_groups_assigned: boolean;
  module_open: boolean;
  /** False while the phone clock is paused (switched off for a pause, not a lockout). */
  can_reset: boolean;
  /** "pin_only": the time clock assigns PINs and workers type just a PIN. */
  identification_mode: 'pin_only' | 'worker_code_and_pin';
  locked_count: number;
  kiosk_pauses: KioskPauses;
  workers: KioskPinHelpWorker[];
}

export interface KioskPinResetResult {
  /** Shown once. Never stored or sent again. */
  pin: string | null;
  mode?: 'generate' | 'custom' | 'worker_self_set';
  worker: KioskPinHelpWorker;
}

export type KioskPinHelpApi = ReturnType<typeof createKioskPinHelpApi>;

/** Staff use `/admin/timekeeping_kiosk_pins`; a time supervisor uses `/supervisor/kiosk_pins`. */
export function createKioskPinHelpApi(base: string) {
  return {
    getHelp: () => api.get<KioskPinHelp>(base),
    unlock: (employeeId: string) =>
      api.post<{ worker: KioskPinHelpWorker }>(`${base}/workers/${encodeURIComponent(employeeId)}/unlock`, {}),
    reset: (employeeId: string, payload: { mode?: 'generate' | 'custom' | 'worker_self_set'; pin?: string } = {}) =>
      api.post<KioskPinResetResult>(`${base}/workers/${encodeURIComponent(employeeId)}/reset`, payload),
  };
}

export const staffKioskPinHelpApi = createKioskPinHelpApi('/admin/timekeeping_kiosk_pins');
export const supervisorKioskPinHelpApi = createKioskPinHelpApi('/supervisor/kiosk_pins');
export const clientKioskPinHelpApi = createKioskPinHelpApi('/client/timekeeping_kiosk_pins');
