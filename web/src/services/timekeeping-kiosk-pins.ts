import api from './api';

/** One active kiosk worker the viewer may help (#877). Never carries a PIN. */
export interface KioskPinHelpWorker {
  employee_id: string;
  full_name: string;
  worker_code: string;
  locked_until: string | null;
}

export interface KioskPinHelp {
  /** "company" for staff; "review_groups" for a time supervisor. */
  scope: 'company' | 'review_groups';
  review_groups_assigned: boolean;
  module_open: boolean;
  /** False while the phone clock is paused, or when the time clock gives out PINs. */
  can_reset: boolean;
  locked_count: number;
  workers: KioskPinHelpWorker[];
}

export interface KioskPinResetResult {
  /** Shown once. Never stored or sent again. */
  pin: string;
  worker: KioskPinHelpWorker;
}

export type KioskPinHelpApi = ReturnType<typeof createKioskPinHelpApi>;

/** Staff use `/admin/timekeeping_kiosk_pins`; a time supervisor uses `/supervisor/kiosk_pins`. */
export function createKioskPinHelpApi(base: string) {
  return {
    getHelp: () => api.get<KioskPinHelp>(base),
    unlock: (employeeId: string) =>
      api.post<{ worker: KioskPinHelpWorker }>(`${base}/workers/${encodeURIComponent(employeeId)}/unlock`, {}),
    reset: (employeeId: string) =>
      api.post<KioskPinResetResult>(`${base}/workers/${encodeURIComponent(employeeId)}/reset`, {}),
  };
}

export const staffKioskPinHelpApi = createKioskPinHelpApi('/admin/timekeeping_kiosk_pins');
export const supervisorKioskPinHelpApi = createKioskPinHelpApi('/supervisor/kiosk_pins');
