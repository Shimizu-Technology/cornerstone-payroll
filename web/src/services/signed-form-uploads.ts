import api from '@/services/api';
import type { W4SummaryAudience } from '@/services/w4-summary';

export type SignedFormKind = 'w4' | 'i9' | 'w9';

export interface SignedFormUpload {
  id: number;
  form_kind: SignedFormKind;
  employee_id: number;
  employee_w4_election_id: number | null;
  employee_change_request_id?: number | null;
  employee_i9_record_id: number | null;
  replaces_upload_id: number | null;
  replaced_by_upload_id: number | null;
  received_on: string;
  form_year: number | null;
  legibility_confirmed_at: string;
  original_filename: string;
  content_type: string;
  byte_size: number;
  sha256: string;
  scan_status: string;
  notes: string | null;
  uploaded_by_name: string | null;
  election_effective_on: string | null;
  election_source: string | null;
  linked_to_legacy_source: boolean;
  can_download: boolean;
  retention_guidance: string;
  created_at: string;
}

export interface SignedFormUploadListMeta {
  can_upload: boolean;
  can_download: boolean;
  paper_retention_notice: string;
}

export interface SignedFormUploadListResponse {
  data: SignedFormUpload[];
  meta: SignedFormUploadListMeta;
}

export interface UploadSignedW4Params {
  employeeId: number;
  audience: W4SummaryAudience;
  companyId: number;
  file: File;
  receivedOn: string;
  legibilityConfirmed: boolean;
  employeeW4ElectionId?: number;
  employeeChangeRequestId?: number;
  replacesUploadId?: number | null;
  formYear?: number | null;
  notes?: string;
}

export const SIGNED_FORM_MAX_FILE_BYTES = 10 * 1024 * 1024;
export const SIGNED_FORM_ALLOWED_EXTENSIONS = ['pdf', 'png', 'jpg', 'jpeg', 'webp'] as const;
export const SIGNED_FORM_ACCEPT = '.pdf,.png,.jpg,.jpeg,.webp,application/pdf,image/png,image/jpeg,image/webp';

export function validateSignedFormFileClientSide(file: File | null): string | null {
  if (!file) return 'Choose a PDF, PNG, JPEG, or WebP file to upload.';
  const extension = file.name.split('.').pop()?.toLowerCase() ?? '';
  if (!SIGNED_FORM_ALLOWED_EXTENSIONS.includes(extension as (typeof SIGNED_FORM_ALLOWED_EXTENSIONS)[number])) {
    return 'File must be a PDF, PNG, JPEG, or WebP scan.';
  }
  if (file.size <= 0) return 'Selected file is empty.';
  if (file.size > SIGNED_FORM_MAX_FILE_BYTES) return 'File must be 10 MB or smaller.';
  return null;
}

export function formatFileSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(2)} MB`;
}

export const signedFormUploadsApi = {
  list: ({
    employeeId,
    audience,
    companyId,
    formKind = 'w4',
    signal,
  }: {
    employeeId: number;
    audience: W4SummaryAudience;
    companyId: number;
    formKind?: SignedFormKind;
    signal?: AbortSignal;
  }) => {
    const prefix = audience === 'client' ? '/client' : '/admin';
    return api.get<SignedFormUploadListResponse>(
      `${prefix}/employees/${employeeId}/signed_form_uploads`,
      { form_kind: formKind },
      { companyId, signal },
    );
  },

  uploadW4: ({
    employeeId,
    audience,
    companyId,
    file,
    receivedOn,
    legibilityConfirmed,
    employeeW4ElectionId,
    employeeChangeRequestId,
    replacesUploadId,
    formYear,
    notes,
  }: UploadSignedW4Params) => {
    const prefix = audience === 'client' ? '/client' : '/admin';
    const formData = new FormData();
    formData.append('form_kind', 'w4');
    formData.append('file', file);
    formData.append('received_on', receivedOn);
    formData.append('legibility_confirmed', legibilityConfirmed ? 'true' : 'false');
    if (employeeW4ElectionId) formData.append('employee_w4_election_id', String(employeeW4ElectionId));
    if (employeeChangeRequestId) formData.append('employee_change_request_id', String(employeeChangeRequestId));
    if (replacesUploadId) {
      formData.append('replaces_upload_id', String(replacesUploadId));
    }
    if (formYear) {
      formData.append('form_year', String(formYear));
    }
    if (notes && notes.trim()) {
      formData.append('notes', notes.trim());
    }

    return api.postForm<{ data: SignedFormUpload }>(
      `${prefix}/employees/${employeeId}/signed_form_uploads`,
      formData,
      { companyId },
    );
  },

  download: ({
    employeeId,
    uploadId,
    audience,
    companyId,
  }: {
    employeeId: number;
    uploadId: number;
    audience: W4SummaryAudience;
    companyId: number;
  }) => {
    const prefix = audience === 'client' ? '/client' : '/admin';
    return api.getBlobWithParams(
      `${prefix}/employees/${employeeId}/signed_form_uploads/${uploadId}/download`,
      undefined,
      { companyId },
    );
  },
};
