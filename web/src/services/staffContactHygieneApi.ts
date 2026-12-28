import api from './api';

export interface SharedEmailReportEntry {
  email: string;
  total_count: number;
  active_count: number;
  inactive_count: number;
  companies_count: number;
  organization_total_count: number;
  reasons: string[];
  classification: 'placeholder' | 'shared_inbox' | 'shared';
  clearable: boolean;
  // Employees on certified payroll that must still be kept (29 CFR 5.5(a)(3)); a bulk clear leaves their email.
  retained_count?: number;
  marked_placeholder: boolean;
  unmarkable?: boolean;
}

export interface SharedEmailCompanySummary {
  company_id: number;
  company_name: string;
  total_flagged_records: number;
  active_flagged_records: number;
  emails: SharedEmailReportEntry[];
}

export interface SharedEmailReportResponse {
  summary: {
    companies_affected: number;
    distinct_flagged_emails: number;
    total_employee_records: number;
    active_employee_records: number;
  };
  can_manage_placeholders?: boolean;
  /** False when the selected company is a test workspace. */
  can_clear?: boolean;
  marked_placeholders?: string[];
  /** Every marked address, even one no employee uses any more. */
  placeholder_marks?: PlaceholderMark[];
  companies: SharedEmailCompanySummary[];
}

export interface PlaceholderMark {
  email: string;
  /** False for an address set in server configuration, which staff can't unmark here. */
  unmarkable: boolean;
}

export interface ClearSharedEmailResponse {
  data: {
    company_id: number;
    company_name: string;
    email: string;
    cleared_count: number;
    active_cleared_count: number;
    inactive_cleared_count: number;
    // Employees left out because certified payroll must keep their record (29 CFR 5.5(a)(3)).
    retained_employee_ids?: number[];
    // Kept employees whose links emailed to the shared inbox were closed by this request.
    retained_access_closed_employee_ids?: number[];
  };
  message: string;
}

export interface PlaceholderEmailMutationResponse {
  data: {
    email: string;
    reason?: string | null;
    marked: boolean;
    changed: boolean;
  };
  message: string;
}

export const staffContactHygieneApi = {
  // Sent as the selected company, which sets the report's scope on the server.
  sharedEmails: (selectedCompanyId?: number) =>
    api.get<SharedEmailReportResponse>('/admin/employee_contact_hygiene/shared_emails', undefined, { companyId: selectedCompanyId }),
  markPlaceholderEmail: (data: { email: string; reason?: string }) =>
    api.post<PlaceholderEmailMutationResponse>('/admin/employee_contact_hygiene/placeholder_emails', data),
  unmarkPlaceholderEmail: (data: { email: string }) =>
    api.delete<PlaceholderEmailMutationResponse>('/admin/employee_contact_hygiene/placeholder_emails', { data }),
  // Sent as the selected company, which the server requires to be the live
  // clear target, so a test workspace can't clear its live source.
  // close_links_only: change no email; the API answers 409 if any record could be cleared now.
  clearSharedEmails: (data: { company_id: number; email: string; close_links_only?: boolean }, selectedCompanyId: number) =>
    api.post<ClearSharedEmailResponse>('/admin/employee_contact_hygiene/clear_shared_emails', data, { companyId: selectedCompanyId }),
};
