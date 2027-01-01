import api, { type BlobDownload } from '@/services/api';
import type { Paged } from '@/services/tax-practice';

// Tax Practice day-to-day work (/api/v1/tax_practice): Operations Boards and
// the Daily Task Board (#977), Tax transmittals, Tax Practice settings and
// notifications (#978), and the Tax audit log (#981). Field names, routes and
// refusal codes match those controllers exactly. Dates are Guam (ChST)
// calendar days as YYYY-MM-DD.

const base = '/tax_practice';
type Meta = { page: number; per_page: number; total: number };
const paged = <T>(items: T[], meta: Meta): Paged<T> => ({ items, page: meta.page, perPage: meta.per_page, total: meta.total });

// ---------------------------------------------------------------------------
// Operations Boards (#977)

/** payroll exists only on migrated, read-only history; payroll runs stay on the Payroll Run Board. */
export type OperationCategory = 'payroll' | 'bookkeeping' | 'compliance' | 'general' | 'custom';
export type ActiveOperationCategory = Exclude<OperationCategory, 'payroll'>;
export type OperationRecurrence = 'weekly' | 'biweekly' | 'monthly' | 'quarterly' | 'annually' | 'custom';
export type OperationCycleStatus = 'active' | 'completed' | 'cancelled';
export type OperationTaskStatus = 'not_started' | 'in_progress' | 'blocked' | 'done';
export type DueOffsetUnit = 'days' | 'business_days';
export type DueOffsetFrom = 'period_start' | 'period_end';

export interface OperationTemplateTask {
  id: number;
  practice_operation_template_id: number;
  title: string;
  description: string | null;
  position: number;
  dependency_template_task_ids: number[];
  due_offset_value: number | null;
  due_offset_unit: DueOffsetUnit | null;
  due_offset_from: DueOffsetFrom | null;
  default_assignee_id: number | null;
  evidence_required: boolean;
  is_active: boolean;
  legacy_readonly: boolean;
}

export interface OperationTemplate {
  id: number;
  name: string;
  description: string | null;
  category: OperationCategory;
  recurrence_type: OperationRecurrence;
  recurrence_interval: number | null;
  auto_generate: boolean;
  is_active: boolean;
  legacy_readonly: boolean;
  created_by_id: number | null;
  created_at: string;
  updated_at: string;
  tasks?: OperationTemplateTask[];
}

export interface OperationTemplateInput {
  name?: string;
  description?: string | null;
  category?: ActiveOperationCategory;
  recurrence_type?: OperationRecurrence;
  recurrence_interval?: number | null;
  auto_generate?: boolean;
  is_active?: boolean;
}

export interface OperationTemplateTaskInput {
  title?: string;
  description?: string | null;
  position?: number;
  due_offset_value?: number | null;
  due_offset_unit?: DueOffsetUnit | null;
  due_offset_from?: DueOffsetFrom | null;
  default_assignee_id?: number | null;
  evidence_required?: boolean;
  is_active?: boolean;
  dependency_template_task_ids?: number[];
}

export interface OperationAssignment {
  id: number;
  tax_client_id: number;
  tax_client_name: string | null;
  practice_operation_template_id: number;
  cadence_type: OperationRecurrence | null;
  cadence_interval: number | null;
  cadence_anchor: string | null;
  excluded_template_task_ids: number[];
  active_from: string | null;
  active_until: string | null;
  is_active: boolean;
  auto_generate: boolean;
  legacy_readonly: boolean;
  created_at: string;
  updated_at: string;
}

export interface OperationAssignmentInput {
  tax_client_id?: number;
  practice_operation_template_id?: number;
  cadence_type?: OperationRecurrence | null;
  cadence_interval?: number | null;
  cadence_anchor?: string | null;
  active_from?: string | null;
  active_until?: string | null;
  is_active?: boolean;
  auto_generate?: boolean;
  excluded_template_task_ids?: number[];
}

export interface OperationTask {
  id: number;
  practice_operation_cycle_id: number;
  practice_operation_template_task_id: number | null;
  title: string;
  description: string | null;
  position: number;
  dependency_task_ids: number[];
  due_on: string | null;
  assigned_to_id: number | null;
  status: OperationTaskStatus;
  started_at: string | null;
  completed_at: string | null;
  completed_by_id: number | null;
  evidence_required: boolean;
  evidence_note: string | null;
  proof_url: string | null;
  notes: string | null;
  linked_time_entry_id: number | null;
  legacy_time_entry_id: string | number | null;
  legacy_readonly: boolean;
}

export interface OperationCycle {
  id: number;
  tax_client_id: number;
  tax_client_name: string | null;
  practice_operation_template_id: number;
  practice_client_operation_assignment_id: number | null;
  category: OperationCategory;
  cycle_label: string | null;
  period_start: string;
  period_end: string;
  period_key: string;
  due_on: string | null;
  status: OperationCycleStatus;
  generation_mode: 'auto' | 'manual' | 'legacy_import';
  generated_at: string | null;
  generated_by_id: number | null;
  legacy_readonly: boolean;
  tasks?: OperationTask[];
}

export interface OperationCycleFilters {
  status?: OperationCycleStatus;
  category?: OperationCategory;
  tax_client_id?: number;
  practice_operation_template_id?: number;
  practice_client_operation_assignment_id?: number;
  from?: string;
  to?: string;
  include_legacy?: boolean;
  page?: number;
  per_page?: number;
}

export interface OperationTaskFilters {
  /** "me", "unassigned" or a user ID; blank is the whole firm. */
  assignee?: string;
  /** A status, or "open" for anything not done. */
  status?: OperationTaskStatus | 'open';
  category?: OperationCategory;
  practice_operation_cycle_id?: number;
  tax_client_id?: number;
  due_from?: string;
  due_to?: string;
  page?: number;
  per_page?: number;
}

export interface OperationTaskChange { operation_task: OperationTask; cycle_status?: OperationCycleStatus }

// ---------------------------------------------------------------------------
// Daily Task Board (#977)

export type DailyTaskStatus =
  | 'not_started' | 'in_progress' | 'in_review' | 'pending_info' | 'ready_to_file' | 'ready_for_signature'
  | 'filed_with_drt' | 'filed_with_irs' | 'completed' | 'other';
export type DailyTaskPriority = 'low' | 'normal' | 'high' | 'urgent';

export interface DailyTaskStaffMember {
  id: number;
  name: string;
}

export interface DailyTask {
  id: number;
  task_date: string;
  title: string;
  description: string | null;
  priority: DailyTaskPriority;
  status: DailyTaskStatus;
  done: boolean;
  position: number;
  due_on: string | null;
  assigned_to_id: number | null;
  assigned_to_name?: string | null;
  reviewed_by_name?: string | null;
  created_by_id: number | null;
  completed_at: string | null;
  completed_by_id: number | null;
  tax_client_id: number | null;
  tax_client_name: string | null;
  practice_service_type_id: number | null;
  tax_return_id: number | null;
  copied_from_id: number | null;
  created_at: string;
  updated_at: string;
}

export interface DailyTaskInput {
  title?: string;
  description?: string | null;
  priority?: DailyTaskPriority;
  status?: DailyTaskStatus;
  due_on?: string | null;
  assigned_to_id?: number | null;
  tax_client_id?: number | null;
  practice_service_type_id?: number | null;
  tax_return_id?: number | null;
  task_date?: string;
}

export interface DailyTaskFilters {
  date?: string;
  scope?: 'mine' | 'firm';
  /** A status, "open" or "done". */
  status?: DailyTaskStatus | 'open' | 'done';
  priority?: DailyTaskPriority;
  tax_client_id?: number;
  tax_return_id?: number;
}

export interface DailyTaskBoard {
  daily_tasks: DailyTask[];
  staff_members?: DailyTaskStaffMember[];
  meta: { from: string; to: string; scope: 'mine' | 'firm'; today: string };
  statuses: DailyTaskStatus[];
  done_statuses: DailyTaskStatus[];
  priorities: DailyTaskPriority[];
}

export interface DailyTaskImportRow {
  row_number: number;
  status: 'valid' | 'invalid';
  title: string | null;
  task_status: DailyTaskStatus | string | null;
  priority: DailyTaskPriority | string | null;
  errors: string[];
}

export interface DailyTaskImportSummary {
  format: 'csv' | 'xlsx';
  task_date: string;
  total_rows: number;
  valid_rows: number;
  invalid_rows: number;
  ignored_columns: string[] | null;
  rows: DailyTaskImportRow[];
  dry_run: boolean;
  created_count?: number;
  created_ids?: number[];
}

// ---------------------------------------------------------------------------
// Tax transmittals, settings and notifications (#978)

export type TransmittalStatus = 'draft' | 'sent' | 'acknowledged';
export type TransmittalItemKind = 'document' | 'tax_form' | 'check' | 'payment' | 'other';

export interface TransmittalItem {
  kind: TransmittalItemKind;
  title: string;
  description?: string | null;
  quantity?: number;
  amount_cents?: number;
}

export interface TransmittalSummary {
  id: number;
  transmittal_number: string;
  status: TransmittalStatus;
  tax_client_id: number;
  client_display_name: string;
  tax_return_id: number | null;
  tax_return: { id: number; tax_year: number; return_type: string; form_type: string | null } | null;
  transmittal_date: string;
  item_count: number;
  items_total_cents: number;
  recipient_name: string | null;
  sent_at: string | null;
  acknowledged_at: string | null;
  created_by: { id: number | null; name: string } | null;
  editable: boolean;
  created_at: string;
  updated_at: string;
}

export interface TransmittalDetail extends TransmittalSummary {
  items: TransmittalItem[];
  notes: string | null;
  recipient_email: string | null;
}

export interface TransmittalInput {
  tax_client_id?: number;
  tax_return_id?: number | null;
  transmittal_date?: string;
  notes?: string | null;
  recipient_name?: string | null;
  recipient_email?: string | null;
  items?: TransmittalItem[];
}

export interface TransmittalFilters {
  q?: string;
  /** "open" lists drafts and sent transmittals (everything not yet acknowledged). */
  status?: TransmittalStatus | 'open';
  tax_client_id?: number;
  tax_return_id?: number;
  page?: number;
  per_page?: number;
}

export type HostingRegionPolicy = 'us_only' | 'us_preferred_interim_apac' | 'custom';
export type InfectedFilePolicy = 'delete_immediately' | 'quarantine_incident_hold';

export interface TaxComplianceRegionComponent {
  env_var: string;
  actual: string | null;
  expected: string | null;
  classification: 'us' | 'non_us' | 'unset';
  matches_expected: boolean | null;
}

export interface TaxComplianceRuntimeRegions {
  policy: HostingRegionPolicy;
  demo_exempt: boolean;
  status: 'compliant' | 'mismatch' | 'exempt_demo';
  passed: boolean;
  mismatches: string[];
  components: {
    storage: TaxComplianceRegionComponent;
    backup: TaxComplianceRegionComponent;
    scan: TaxComplianceRegionComponent;
    database: TaxComplianceRegionComponent;
    compute: TaxComplianceRegionComponent;
  };
}

export type TaxSelfApprovalPolicy = 'nobody' | 'admins_with_reason' | 'anyone_with_reason';

export interface TaxPracticeSettings {
  self_approval_policy?: TaxSelfApprovalPolicy;
  transmittal_prefix: string;
  firm_name: string | null;
  firm_address: string | null;
  firm_phone: string | null;
  /** Office hours, shown with the phone in client emails when there's no portal link. */
  firm_hours: string | null;
  firm_email: string | null;
  pdf_footer_text: string | null;
  transmittal_instructions: string | null;
  /** How clients pay, shown with "Your bill" in the client portal. */
  payment_instructions: string | null;
  default_tax_year: number | null;
  notify_on_transmittal_sent: boolean;
  notify_on_transmittal_acknowledged: boolean;
  hosting_region_policy?: HostingRegionPolicy;
  expected_storage_region?: string;
  expected_backup_region?: string;
  expected_scan_region?: string;
  expected_database_region?: string;
  default_consent_expiry_days?: number;
  return_retention_years?: number;
  archive_retention_years?: number;
  consent_retention_years?: number;
  audit_log_retention_years?: number;
  intake_unconverted_retention_days?: number;
  intake_rejected_retention_days?: number;
  public_intake_abandon_hours?: number;
  backup_object_lock_days?: number;
  infected_file_policy?: InfectedFilePolicy;
  contractor_notice_version?: string | null;
  contractor_notice_acknowledged_at?: string | null;
  runtime_regions?: TaxComplianceRuntimeRegions;
  firm_display_name: string | null;
  saved: boolean;
  number_format: string;
  updated_at: string | null;
}

export interface FrontDeskCode {
  code: string;
  expires_at: string;
}

export type TaxPracticeSettingsInput = Partial<Omit<TaxPracticeSettings, 'firm_display_name' | 'saved' | 'number_format' | 'updated_at' | 'runtime_regions'>>;

export type TaxComplianceTemplateKey =
  | 'payroll_entity_link'
  | 'advisory_cross_service'
  | 'third_party_disclosure'
  | 'portal_third_party_access'
  | 'public_intake_notice'
  | 'auxiliary_contractor_notice';

export type TaxComplianceTemplateStatus = 'draft' | 'active' | 'superseded';

export interface TaxComplianceTemplate {
  id: number | null;
  source: 'organization' | 'builtin_default';
  template_key: TaxComplianceTemplateKey;
  consent_kind: 'use' | 'disclosure' | null;
  version: string;
  status: TaxComplianceTemplateStatus;
  title: string;
  body_text: string;
  body_sha256: string;
  default_expiry_days: number | null;
  change_note: string | null;
  supersedes_id: number | null;
  effective_at: string | null;
  superseded_at: string | null;
  created_by_id: number | null;
  published_by_id: number | null;
  created_at: string | null;
  updated_at: string | null;
}

export interface TaxComplianceTemplateInput {
  template_key?: TaxComplianceTemplateKey;
  version?: string;
  title?: string;
  body_text?: string;
  default_expiry_days?: number | null;
  change_note?: string | null;
}

export interface TaxComplianceTemplatesResponse {
  effective_templates: TaxComplianceTemplate[];
  templates: TaxComplianceTemplate[];
  template_keys: TaxComplianceTemplateKey[];
}

export type PracticeNotificationKind =
  | 'general' | 'transmittal_sent' | 'transmittal_acknowledged' | 'return_update' | 'document_request' | 'reminder';
export type PracticeNotificationChannel = 'email' | 'in_app' | 'manual';
export type PracticeNotificationStatus = 'pending' | 'sent' | 'failed' | 'read' | 'dismissed' | 'skipped';

export interface PracticeNotification {
  id: number;
  tax_client_id: number | null;
  tax_return_id: number | null;
  tax_transmittal_id: number | null;
  kind: PracticeNotificationKind;
  channel: PracticeNotificationChannel;
  status: PracticeNotificationStatus;
  recipient_email: string | null;
  subject: string;
  body_preview: string | null;
  metadata: Record<string, unknown> | null;
  failure_reason: string | null;
  created_by_id: number | null;
  sent_at: string | null;
  read_at: string | null;
  dismissed_at: string | null;
  created_at: string;
  updated_at: string;
}

export interface PracticeNotificationInput {
  kind?: PracticeNotificationKind;
  channel?: PracticeNotificationChannel;
  status?: PracticeNotificationStatus;
  recipient_email?: string | null;
  subject?: string;
  body_preview?: string | null;
  tax_client_id?: number | null;
}

export interface PracticeNotificationFilters {
  status?: PracticeNotificationStatus;
  channel?: PracticeNotificationChannel;
  kind?: PracticeNotificationKind;
  page?: number;
  per_page?: number;
}

// ---------------------------------------------------------------------------
// Tax audit log (#981), Tax admins only

export type TaxAuditCategory = 'read' | 'download' | 'upload' | 'export' | 'mutation' | 'security' | 'system_scope';
export type TaxAuditOutcome = 'success' | 'denied' | 'error';

export interface TaxAuditEntry {
  id: number;
  occurred_at: string;
  occurred_at_chst: string;
  event_category: TaxAuditCategory;
  action: string;
  outcome: TaxAuditOutcome;
  http_status: number | null;
  actor_type: string;
  actor_user_id: number | null;
  actor_name: string | null;
  resource_type: string | null;
  resource_id: string | null;
  tax_client_id: number | null;
  tax_client_name: string | null;
  reason: string | null;
  request_id: string | null;
  ip_address: string | null;
  user_agent: string | null;
  metadata: Record<string, unknown>;
}

export interface TaxAuditFilters {
  event_category?: TaxAuditCategory;
  outcome?: TaxAuditOutcome;
  action_prefix?: string;
  actor_user_id?: number;
  tax_client_id?: number;
  resource_type?: string;
  /** Guam (ChST) calendar days, both inclusive. */
  from?: string;
  to?: string;
}

export interface TaxAuditPage {
  entries: TaxAuditEntry[];
  nextCursor: string | null;
  hasMore: boolean;
}

/** A query string's values with blanks left out, so the server never sees an empty filter. */
function query(params: object): Record<string, string | number | boolean | undefined> {
  const result: Record<string, string | number | boolean | undefined> = {};
  Object.entries(params).forEach(([key, value]) => {
    if (value !== undefined && value !== null && value !== '') result[key] = value as string | number | boolean;
  });
  return result;
}

export const taxWorkApi = {
  // Operations Boards
  listOperationTemplates: (params: { category?: OperationCategory; active?: boolean } = {}, signal?: AbortSignal) =>
    api.get<{ operation_templates: OperationTemplate[]; active_categories: ActiveOperationCategory[]; recurrences: OperationRecurrence[] }>(
      `${base}/operation_templates`, query(params), { signal }),
  getOperationTemplate: (id: number, signal?: AbortSignal) =>
    api.get<{ operation_template: OperationTemplate }>(`${base}/operation_templates/${id}`, undefined, { signal })
      .then((response) => response.operation_template),
  createOperationTemplate: (input: OperationTemplateInput) =>
    api.post<{ operation_template: OperationTemplate }>(`${base}/operation_templates`, { operation_template: input })
      .then((response) => response.operation_template),
  updateOperationTemplate: (id: number, input: OperationTemplateInput) =>
    api.patch<{ operation_template: OperationTemplate }>(`${base}/operation_templates/${id}`, { operation_template: input })
      .then((response) => response.operation_template),
  createTemplateTask: (templateId: number, input: OperationTemplateTaskInput) =>
    api.post<{ template_task: OperationTemplateTask }>(`${base}/operation_templates/${templateId}/tasks`, { template_task: input })
      .then((response) => response.template_task),
  updateTemplateTask: (templateId: number, id: number, input: OperationTemplateTaskInput) =>
    api.patch<{ template_task: OperationTemplateTask }>(`${base}/operation_templates/${templateId}/tasks/${id}`, { template_task: input })
      .then((response) => response.template_task),
  deleteTemplateTask: (templateId: number, id: number) => api.delete<void>(`${base}/operation_templates/${templateId}/tasks/${id}`),
  reorderTemplateTasks: (templateId: number, taskIds: number[]) =>
    api.post<{ template_tasks: OperationTemplateTask[] }>(`${base}/operation_templates/${templateId}/tasks/reorder`, { task_ids: taskIds })
      .then((response) => response.template_tasks),

  listOperationAssignments: async (
    params: { tax_client_id?: number; practice_operation_template_id?: number; active?: boolean; page?: number; per_page?: number } = {},
    signal?: AbortSignal,
  ): Promise<Paged<OperationAssignment>> => {
    const response = await api.get<{ operation_assignments: OperationAssignment[]; meta: Meta }>(
      `${base}/operation_assignments`, query(params), { signal });
    return paged(response.operation_assignments, response.meta);
  },
  createOperationAssignment: (input: OperationAssignmentInput) =>
    api.post<{ operation_assignment: OperationAssignment }>(`${base}/operation_assignments`, { operation_assignment: input })
      .then((response) => response.operation_assignment),
  updateOperationAssignment: (id: number, input: OperationAssignmentInput) =>
    api.patch<{ operation_assignment: OperationAssignment }>(`${base}/operation_assignments/${id}`, { operation_assignment: input })
      .then((response) => response.operation_assignment),
  deleteOperationAssignment: (id: number) => api.delete<void>(`${base}/operation_assignments/${id}`),

  listOperationCycles: async (filters: OperationCycleFilters = {}, signal?: AbortSignal): Promise<Paged<OperationCycle>> => {
    const response = await api.get<{ operation_cycles: OperationCycle[]; meta: Meta }>(`${base}/operation_cycles`, query(filters), { signal });
    return paged(response.operation_cycles, response.meta);
  },
  getOperationCycle: (id: number, signal?: AbortSignal) =>
    api.get<{ operation_cycle: OperationCycle }>(`${base}/operation_cycles/${id}`, undefined, { signal }).then((response) => response.operation_cycle),
  /** Idempotent: the period's existing cycle comes back (created: false) rather than a duplicate. */
  generateOperationCycle: (assignmentId: number, date?: string) =>
    api.post<{ operation_cycle: OperationCycle; created: boolean }>(`${base}/operation_cycles`,
      query({ practice_client_operation_assignment_id: assignmentId, date })),

  listOperationTasks: async (filters: OperationTaskFilters = {}, signal?: AbortSignal): Promise<Paged<OperationTask>> => {
    const response = await api.get<{ operation_tasks: OperationTask[]; meta: Meta }>(`${base}/operation_tasks`, query(filters), { signal });
    return paged(response.operation_tasks, response.meta);
  },
  /** Moves between not_started, in_progress and blocked, or changes the assignee, due date or notes. */
  updateOperationTask: (id: number, input: { assigned_to_id?: number | null; due_on?: string | null; notes?: string | null; status?: Exclude<OperationTaskStatus, 'done'> }) =>
    api.patch<OperationTaskChange>(`${base}/operation_tasks/${id}`, { operation_task: input }),
  completeOperationTask: (id: number, proof: { evidence_note?: string | null; proof_url?: string | null } = {}) =>
    api.post<OperationTaskChange>(`${base}/operation_tasks/${id}/complete`, { operation_task: query(proof) }),
  reopenOperationTask: (id: number) => api.post<OperationTaskChange>(`${base}/operation_tasks/${id}/reopen`),

  // Daily Task Board
  listDailyTasks: (filters: DailyTaskFilters, signal?: AbortSignal) =>
    api.get<DailyTaskBoard>(`${base}/daily_tasks`, query(filters), { signal }),
  createDailyTask: (input: DailyTaskInput) =>
    api.post<{ daily_task: DailyTask }>(`${base}/daily_tasks`, { daily_task: input }).then((response) => response.daily_task),
  updateDailyTask: (id: number, input: DailyTaskInput) =>
    api.patch<{ daily_task: DailyTask }>(`${base}/daily_tasks/${id}`, { daily_task: input }).then((response) => response.daily_task),
  deleteDailyTask: (id: number) => api.delete<void>(`${base}/daily_tasks/${id}`),
  /** taskIds lists every task on the date exactly once, in the new order. */
  reorderDailyTasks: (taskDate: string, taskIds: number[]) =>
    api.post<{ daily_tasks: DailyTask[] }>(`${base}/daily_tasks/reorder`, { task_date: taskDate, task_ids: taskIds })
      .then((response) => response.daily_tasks),
  bulkCreateDailyTasks: (taskDate: string, tasks: DailyTaskInput[]) =>
    api.post<{ daily_tasks: DailyTask[]; created_count: number }>(`${base}/daily_tasks/bulk_create`, { task_date: taskDate, tasks }),
  copyDailyTasks: (taskIds: number[], targetDate: string) =>
    api.post<{ daily_tasks: DailyTask[]; created_count: number; skipped_ids: number[] }>(`${base}/daily_tasks/copy_to_date`,
      { task_ids: taskIds, target_date: targetDate }),
  previewDailyTaskImport: (file: File, taskDate: string) => {
    const form = new FormData();
    form.append('file', file);
    form.append('task_date', taskDate);
    return api.postForm<DailyTaskImportSummary>(`${base}/daily_task_imports/preview`, form);
  },
  runDailyTaskImport: (file: File, taskDate: string, skipInvalidRows: boolean) => {
    const form = new FormData();
    form.append('file', file);
    form.append('task_date', taskDate);
    form.append('skip_invalid_rows', String(skipInvalidRows));
    return api.postForm<DailyTaskImportSummary>(`${base}/daily_task_imports`, form);
  },

  // Transmittals
  listTransmittals: async (filters: TransmittalFilters = {}, signal?: AbortSignal): Promise<Paged<TransmittalSummary>> => {
    const response = await api.get<{ transmittals: TransmittalSummary[]; meta: Meta }>(`${base}/transmittals`, query(filters), { signal });
    return paged(response.transmittals, response.meta);
  },
  getTransmittal: (id: number, signal?: AbortSignal) =>
    api.get<{ transmittal: TransmittalDetail }>(`${base}/transmittals/${id}`, undefined, { signal }).then((response) => response.transmittal),
  createTransmittal: (input: TransmittalInput) =>
    api.post<{ transmittal: TransmittalDetail }>(`${base}/transmittals`, { transmittal: input }).then((response) => response.transmittal),
  updateTransmittal: (id: number, input: Omit<TransmittalInput, 'tax_client_id'>) =>
    api.patch<{ transmittal: TransmittalDetail }>(`${base}/transmittals/${id}`, { transmittal: input }).then((response) => response.transmittal),
  deleteTransmittal: (id: number) => api.delete<void>(`${base}/transmittals/${id}`),
  transitionTransmittal: (id: number, status: Exclude<TransmittalStatus, 'draft'>) =>
    api.post<{ transmittal: TransmittalDetail; previous_status: TransmittalStatus }>(`${base}/transmittals/${id}/transition`, { status }),
  /** The PDF as a Blob, so no signed or token-bearing URL ever reaches the page. */
  downloadTransmittalPdf: (id: number): Promise<BlobDownload> => api.getBlobWithParams(`${base}/transmittals/${id}/pdf`),

  // Settings and notifications (Tax admins only)
  getSettings: (signal?: AbortSignal) =>
    api.get<{ settings: TaxPracticeSettings }>(`${base}/settings`, undefined, { signal }).then((response) => response.settings),
  updateSettings: (input: TaxPracticeSettingsInput) =>
    api.patch<{ settings: TaxPracticeSettings }>(`${base}/settings`, { settings: input }).then((response) => response.settings),
  /** A new front-desk tablet code (#1531). Shown once; the server keeps no copy. */
  createFrontDeskCode: () =>
    api.post<{ front_desk_code: FrontDeskCode }>(`${base}/settings/front_desk_code`, {}).then((response) => response.front_desk_code),
  listComplianceTemplates: (templateKey?: TaxComplianceTemplateKey, signal?: AbortSignal) =>
    api.get<TaxComplianceTemplatesResponse>(`${base}/compliance_templates`, query({ template_key: templateKey }), { signal }),
  createComplianceTemplate: (input: TaxComplianceTemplateInput, publish = false) =>
    api.post<{ compliance_template: TaxComplianceTemplate }>(`${base}/compliance_templates`, { compliance_template: input, publish })
      .then((response) => response.compliance_template),
  updateComplianceTemplate: (id: number, input: Omit<TaxComplianceTemplateInput, 'template_key'>) =>
    api.patch<{ compliance_template: TaxComplianceTemplate }>(`${base}/compliance_templates/${id}`, { compliance_template: input })
      .then((response) => response.compliance_template),
  publishComplianceTemplate: (id: number, changeNote?: string) =>
    api.post<{ compliance_template: TaxComplianceTemplate }>(`${base}/compliance_templates/${id}/publish`, query({ change_note: changeNote }))
      .then((response) => response.compliance_template),
  deleteComplianceTemplate: (id: number) => api.delete<void>(`${base}/compliance_templates/${id}`),
  listNotifications: async (filters: PracticeNotificationFilters = {}, signal?: AbortSignal): Promise<Paged<PracticeNotification>> => {
    const response = await api.get<{ notifications: PracticeNotification[]; meta: Meta }>(`${base}/notifications`, query(filters), { signal });
    return paged(response.notifications, response.meta);
  },
  createNotification: (input: PracticeNotificationInput) =>
    api.post<{ notification: PracticeNotification }>(`${base}/notifications`, { notification: input }).then((response) => response.notification),
  markNotificationRead: (id: number) =>
    api.post<{ notification: PracticeNotification }>(`${base}/notifications/${id}/mark_read`).then((response) => response.notification),
  dismissNotification: (id: number) =>
    api.post<{ notification: PracticeNotification }>(`${base}/notifications/${id}/dismiss`).then((response) => response.notification),

  // Tax audit log (Tax admins only)
  listAuditLogs: async (filters: TaxAuditFilters, cursor?: string | null, signal?: AbortSignal): Promise<TaxAuditPage> => {
    const response = await api.get<{ audit_logs: TaxAuditEntry[]; meta: { per_page: number; has_more: boolean; next_cursor: string | null } }>(
      `${base}/audit_logs`, query({ ...filters, cursor: cursor ?? undefined, per_page: 50 }), { signal });
    return { entries: response.audit_logs, nextCursor: response.meta.next_cursor, hasMore: response.meta.has_more };
  },
  /** The export as a Blob; the server records it before sending and withholds it (503) if it can't. */
  exportAuditLogs: (filters: TaxAuditFilters, format: 'csv' | 'json'): Promise<BlobDownload> =>
    api.getBlobWithParams(`${base}/audit_logs/export`, query({ ...filters, export_format: format })),
};
