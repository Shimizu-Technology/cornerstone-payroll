import api from '@/services/api';
import type {
  AgencyNoticeAgency,
  AgencyNoticeDisposition,
  AgencyNoticeDocumentRole,
  AgencyNoticeStatus,
} from '@/lib/agency-notice-routing';

export interface AgencyNoticeCompanyOption {
  id: number;
  name: string;
  is_demo: boolean;
  module_enabled?: boolean;
}

export interface AgencyNoticeAssigneeOption {
  id: number;
  name: string;
  email?: string;
  role: string;
}

export interface AgencyNoticeFilingRecordSummary {
  id: number;
  filing_type: string;
  display_name: string;
  agency: string;
  agency_label: string | null;
  tax_year: number;
  quarter: number | null;
  filing_kind: string;
  sequence_number: number;
  status: string;
  confirmation_number: string;
  submitted_at: string | null;
}

export interface AgencyNoticeW2cBatchSummary {
  id: number;
  tax_year: number;
  sequence_number: number;
  target_agencies: string[];
  status: string;
  status_label?: string;
  label: string;
}

export interface AgencyNoticeForm941xSummary {
  id: number;
  tax_year: number;
  quarter: number;
  sequence_number: number;
  process_type: string;
  amendment_track: string;
  status: string;
  irs_disposition: string;
  label: string;
}

export interface AgencyNoticeLinkableAmendments {
  w2c_batches: AgencyNoticeW2cBatchSummary[];
  form_941x_corrections: AgencyNoticeForm941xSummary[];
}

export interface AgencyNoticeActiveDocument {
  id: number;
  client_document_id: number;
  role: AgencyNoticeDocumentRole;
  title: string;
  file_name: string;
  content_type: string;
  file_size: number;
  category: string;
  visible_to_client: boolean;
  evidence_retained: boolean;
  scan_status: string;
  attached_by_id: number;
  attached_by_name: string | null;
  attached_at: string;
}

export interface AgencyNoticeProofHistoryDocument {
  client_document_id: number;
  title: string;
  file_name: string;
  content_type: string;
  file_size: number;
  category: string;
  visible_to_client: boolean;
  evidence_retained: boolean;
  scan_status: string;
  role: AgencyNoticeDocumentRole | string;
  active: boolean;
  first_attached_at: string;
  last_unlinked_at: string | null;
}

export interface AgencyNoticeEvent {
  id: number;
  event_type: string;
  actor_id: number;
  actor_name: string | null;
  client_document_id: number | null;
  document_file_name: string | null;
  document_title: string | null;
  from_status: string | null;
  to_status: string | null;
  note: string | null;
  metadata: Record<string, unknown>;
  occurred_at: string;
  created_at: string;
}

export interface AgencyNoticeSummary {
  id: number;
  company_id: number;
  company_name: string;
  is_demo: boolean;
  module_enabled: boolean;
  agency: AgencyNoticeAgency;
  agency_label: string;
  notice_code: string;
  title: string;
  tax_year: number | null;
  quarter: number | null;
  notice_date: string;
  received_on: string;
  response_due_on: string | null;
  overdue: boolean;
  due_soon: boolean;
  eastern_time_cutoff_warning: boolean;
  eastern_time_cutoff_message: string | null;
  routing_warning: boolean;
  routing_warning_message: string | null;
  status: AgencyNoticeStatus;
  disposition: AgencyNoticeDisposition | null;
  resolution_summary: string | null;
  receipt_reference: string | null;
  assigned_to_id: number | null;
  assigned_to_name: string | null;
  created_by_id: number;
  created_by_name: string | null;
  resolved_by_id: number | null;
  resolved_by_name: string | null;
  resolved_at: string | null;
  linked_filing_record_id: number | null;
  linked_w2c_batch_id: number | null;
  linked_w2c_batch?: AgencyNoticeW2cBatchSummary | null;
  linked_form_941x_id: number | null;
  linked_form_941x?: AgencyNoticeForm941xSummary | null;
  active_document_count: number;
  proof_document_count: number;
  lock_version: number;
  created_at: string;
  updated_at: string;
}

export interface AgencyNoticeDetail extends AgencyNoticeSummary {
  linked_filing_record: AgencyNoticeFilingRecordSummary | null;
  documents: AgencyNoticeActiveDocument[];
  proof_history_documents: AgencyNoticeProofHistoryDocument[];
  events: AgencyNoticeEvent[];
}

export interface AgencyNoticeQueueSummary {
  overdue_count: number;
  due_soon_count: number;
  open_count: number;
  demo_open_count: number;
}

export interface AgencyNoticeQueueResponse {
  data: AgencyNoticeSummary[];
  summary: AgencyNoticeQueueSummary;
  meta: {
    total_count: number;
    page: number;
    per_page: number;
    total_pages?: number;
    as_of_chst: string;
    timezone: string;
    scope_cue: string;
    eastern_time_cutoff_message: string;
    eligible_companies: AgencyNoticeCompanyOption[];
    filter_companies: AgencyNoticeCompanyOption[];
    filter_assignees: AgencyNoticeAssigneeOption[];
  };
}

export interface AgencyNoticePickerMeta {
  total_count: number;
  page: number;
  per_page: number;
  total_pages: number;
}

export interface AgencyNoticePickerOptions {
  search?: string;
  page?: number;
  per_page?: number;
}

export interface LinkableClientDocumentOption {
  id: number;
  title: string;
  file_name: string;
  category: string;
  visible_to_client: boolean;
  evidence_retained: boolean;
  created_at: string;
}

export interface AgencyNoticeFilters {
  company_id?: string;
  agency?: string;
  assigned_to_id?: string;
  status?: string;
  search?: string;
  page?: number;
  per_page?: number;
}

export interface CreateAgencyNoticeInput {
  company_id: number;
  agency: AgencyNoticeAgency;
  notice_code: string;
  title: string;
  tax_year?: number | null;
  quarter?: number | null;
  notice_date: string;
  received_on: string;
  response_due_on?: string | null;
  assigned_to_id?: number | null;
  linked_filing_record_id?: number | null;
  linked_w2c_batch_id?: number | null;
  linked_form_941x_id?: number | null;
  receipt_reference?: string | null;
  note?: string | null;
}

export interface UpdateAgencyNoticeInput {
  status?: AgencyNoticeStatus;
  assigned_to_id?: number | null;
  response_due_on?: string | null;
  disposition?: AgencyNoticeDisposition | null;
  resolution_summary?: string | null;
  receipt_reference?: string | null;
  linked_filing_record_id?: number | null;
  linked_w2c_batch_id?: number | null;
  linked_form_941x_id?: number | null;
  lock_version: number;
  note?: string | null;
}

export const agencyNoticesApi = {
  list(filters: AgencyNoticeFilters = {}, signal?: AbortSignal) {
    const params: Record<string, string | number | boolean | undefined> = {};
    if (filters.company_id) params.company_id = filters.company_id;
    if (filters.agency) params.agency = filters.agency;
    if (filters.assigned_to_id) params.assigned_to_id = filters.assigned_to_id;
    if (filters.status && filters.status !== 'all') params.status = filters.status;
    if (filters.search?.trim()) params.search = filters.search.trim();
    if (filters.page) params.page = filters.page;
    if (filters.per_page) params.per_page = filters.per_page;
    return api.get<AgencyNoticeQueueResponse>('/admin/agency_notices', params, { companyId: null, signal });
  },

  show(id: number, signal?: AbortSignal) {
    return api.get<{ data: AgencyNoticeDetail }>(`/admin/agency_notices/${id}`, undefined, { companyId: null, signal });
  },

  create(input: CreateAgencyNoticeInput) {
    return api.post<{ data: AgencyNoticeDetail }>('/admin/agency_notices', input, { companyId: null });
  },

  update(id: number, input: UpdateAgencyNoticeInput) {
    return api.patch<{ data: AgencyNoticeDetail }>(`/admin/agency_notices/${id}`, input, { companyId: null });
  },

  addNote(id: number, note: string) {
    return api.post<{ data: AgencyNoticeDetail }>(`/admin/agency_notices/${id}/notes`, { note }, { companyId: null });
  },

  uploadDocument(id: number, file: File, options: { title?: string; role: AgencyNoticeDocumentRole; notes?: string }) {
    const formData = new FormData();
    formData.append('file', file);
    if (options.title?.trim()) formData.append('title', options.title.trim());
    formData.append('role', options.role);
    if (options.notes?.trim()) formData.append('notes', options.notes.trim());
    return api.postForm<{ data: AgencyNoticeDetail }>(`/admin/agency_notices/${id}/documents`, formData, { companyId: null });
  },

  linkDocument(id: number, clientDocumentId: number, role: AgencyNoticeDocumentRole) {
    return api.post<{ data: AgencyNoticeDetail }>(
      `/admin/agency_notices/${id}/documents`,
      { client_document_id: clientDocumentId, role },
      { companyId: null },
    );
  },

  unlinkDocument(id: number, documentId: number, note?: string) {
    return api.delete<{ data: AgencyNoticeDetail }>(`/admin/agency_notices/${id}/documents/${documentId}`, {
      companyId: null,
      data: note?.trim() ? { note: note.trim() } : undefined,
    });
  },

  downloadDocument(id: number, documentId: number) {
    return api.getBlobWithParams(`/admin/agency_notices/${id}/documents/${documentId}/download`, undefined, {
      companyId: null,
    });
  },

  assignees(companyId: number, signal?: AbortSignal) {
    return api.get<{ data: AgencyNoticeAssigneeOption[] }>(
      '/admin/agency_notices/assignees',
      { company_id: companyId },
      { companyId: null, signal },
    );
  },

  linkableDocuments(companyId: number, options: AgencyNoticePickerOptions = {}, signal?: AbortSignal) {
    const params: Record<string, string | number | boolean | undefined> = { company_id: companyId };
    if (options.search?.trim()) params.search = options.search.trim();
    if (options.page) params.page = options.page;
    if (options.per_page) params.per_page = options.per_page;
    return api.get<{ data: LinkableClientDocumentOption[]; meta?: AgencyNoticePickerMeta }>(
      '/admin/agency_notices/linkable_documents',
      params,
      { companyId: null, signal },
    );
  },

  filingRecords(companyId: number, options: AgencyNoticePickerOptions = {}, signal?: AbortSignal) {
    const params: Record<string, string | number | boolean | undefined> = { company_id: companyId };
    if (options.search?.trim()) params.search = options.search.trim();
    if (options.page) params.page = options.page;
    if (options.per_page) params.per_page = options.per_page;
    return api.get<{ data: AgencyNoticeFilingRecordSummary[]; meta?: AgencyNoticePickerMeta }>(
      '/admin/agency_notices/filing_records',
      params,
      { companyId: null, signal },
    );
  },

  linkableAmendments(companyId: number, signal?: AbortSignal) {
    return api.get<{ data: AgencyNoticeLinkableAmendments }>(
      '/admin/agency_notices/linkable_amendments',
      { company_id: companyId },
      { companyId: null, signal },
    );
  },
};
