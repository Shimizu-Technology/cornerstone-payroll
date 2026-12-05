import api from './api';

export interface KioskSiteSummary {
  id: string;
  name: string;
  code: string | null;
  timezone: string;
  status: 'active' | 'archived';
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
}

export interface AdminKioskCredential {
  id: string;
  employee_id: string;
  worker_code: string;
  status: 'active' | 'disabled';
  configured_at: string;
  disabled_at: string | null;
  locked_until: string | null;
}

export interface AdminKioskWorkerRow {
  employee_id: string;
  full_name: string;
  status: string;
  credential: AdminKioskCredential | null;
  assigned_sites: Array<{ id: string; name: string }>;
}

export interface TimekeepingKiosksWorkspace {
  company_id: number;
  module_open: boolean;
  sites: KioskSiteSummary[];
  devices: AdminKioskDevice[];
  workers: AdminKioskWorkerRow[];
}

export interface CreateKioskDeviceResponse {
  device: AdminKioskDevice;
  pairing_code: string;
  pairing_expires_at: string;
}

export const timekeepingKiosksApi = {
  getWorkspace: () => api.get<TimekeepingKiosksWorkspace>('/admin/timekeeping_kiosks'),

  createDevice: (payload: { site_id: string; name: string }) =>
    api.post<CreateKioskDeviceResponse>('/admin/timekeeping_kiosks', payload),

  revokeDevice: (deviceId: string, reason?: string) =>
    api.post<{ device: AdminKioskDevice }>(`/admin/timekeeping_kiosks/${deviceId}/revoke`, reason ? { reason } : {}),

  configureWorkerCredential: (employeeId: string, payload: { worker_code: string; pin: string }) =>
    api.put<{ credential: AdminKioskCredential }>(`/admin/timekeeping_kiosks/workers/${employeeId}/credential`, payload),

  disableWorkerCredential: (employeeId: string) =>
    api.post<{ credential: AdminKioskCredential }>(`/admin/timekeeping_kiosks/workers/${employeeId}/credential/disable`, {}),
};
