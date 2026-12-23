import api from '@/services/api';

/** A W-4 or W-9 the worker signed (or a paper W-9 uploaded), for their profile's Documents tab. */
export interface EmployeeSignedForm {
  form: 'w4' | 'w9';
  /** The review it went through; its masked copy opens the PDF. */
  review_id: number;
  status: string;
  /** How it came in, e.g. "Signed online through an emailed link". */
  channel: string;
  signed_at: string;
  applied_at: string | null;
  effective_on: string | null;
  /** Whether a signed PDF can be opened here (a paper W-9's scan is listed with the uploaded files instead). */
  pdf: boolean;
}

export const employeeSignedFormsApi = {
  list: (companyId: number, employeeId: number, signal?: AbortSignal) =>
    api.get<{ data: EmployeeSignedForm[] }>(`/admin/employees/${employeeId}/signed_forms`, undefined, { companyId, signal }),
};
