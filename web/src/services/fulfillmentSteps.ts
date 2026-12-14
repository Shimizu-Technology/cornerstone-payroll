import api from '@/services/api';

// C-03 post-commit fulfillment steps (payroll.firm_ops). Every call names the
// pay run's company explicitly, so the Run Board drawer can act on any client
// without switching the active company.

export type FulfillmentStepKey = 'prep_tax_checks' | 'drop_tax_checks' | 'prep_payroll_checks' | 'deliver_payroll_checks';
export type FulfillmentStepStatus = 'not_started' | 'in_progress' | 'blocked' | 'done' | 'not_applicable' | 'cancelled';
export type FulfillmentSettableStatus = 'not_started' | 'in_progress' | 'blocked' | 'done';
export type FulfillmentEventType = 'generated' | 'assigned' | 'status_changed' | 'proof_attached' | 'proof_replaced' | 'completed' | 'reopened' | 'cancelled';

/** A person is named only when they belong to the client's current organization. */
export type FulfillmentPerson = { id: number; name: string | null };

export type FulfillmentProofDocument = {
  id: number;
  title: string;
  file_name: string;
  archived: boolean;
  scan_status: 'not_scanned' | 'pending' | 'clean' | 'infected' | 'error';
  /** False while the file's safety check hasn't passed. */
  available: boolean;
  download_path: string;
};

export type FulfillmentStepEvent = {
  id: number;
  event_type: FulfillmentEventType;
  from_status: FulfillmentStepStatus | null;
  to_status: FulfillmentStepStatus | null;
  note: string | null;
  occurred_at: string;
  actor: FulfillmentPerson | null;
  document: FulfillmentProofDocument | null;
};

export type FulfillmentStep = {
  id: number;
  step_key: FulfillmentStepKey;
  label: string;
  position: number;
  status: FulfillmentStepStatus;
  assigned_to: FulfillmentPerson | null;
  due_on: string | null;
  overdue: boolean;
  calendar_warning: string | null;
  proof_required: boolean;
  proof_note: string | null;
  proof_document: FulfillmentProofDocument | null;
  blocker_reason: string | null;
  started_at: string | null;
  completed_at: string | null;
  completed_by: FulfillmentPerson | null;
  lock_version: number;
  editable: boolean;
  prerequisite: { step_key: FulfillmentStepKey; label: string; satisfied: boolean } | null;
  /** Label of the dependent step that keeps this one from being reopened. */
  reopen_blocked_by: string | null;
  events: FulfillmentStepEvent[];
};

export type SignalStatus = 'not_applicable' | 'met' | 'not_met';

export type FulfillmentCustomItem = {
  id: number;
  item_key: string;
  label: string;
  category: string;
  status: 'pending' | 'completed' | 'cancelled';
  assignee: FulfillmentPerson | null;
  due_on: string | null;
  proof_required: boolean;
  proof_notes: string | null;
  completed_at: string | null;
  completed_by_id: number | null;
  completed_by_name: string | null;
  auto_check_signal: string;
  editable: boolean;
  signal_status: SignalStatus;
  signal_hint: string | null;
};

export type FulfillmentProgress = {
  done: number;
  applicable: number;
  label: string;
  complete: boolean;
  open_step_count: number;
  open_item_count: number;
};

export type FulfillmentLiveSignals = {
  tax_checks: {
    count: number;
    printed_count: number;
    paid_count: number;
    items: Array<{
      id: number;
      check_type: string;
      fit_deposit: boolean;
      payable_to: string;
      amount: string;
      check_number: string | null;
      status: 'paid' | 'printed' | 'prepared' | 'not_printed';
      printed_at: string | null;
      paid_at: string | null;
    }>;
    link: string;
  };
  form_500: { status: string | null; payment_date: string | null; receipt_attached: boolean; link: string };
  payroll_checks: {
    paper_count: number;
    printed_count: number;
    delivered_count: number;
    wage_delivery_attested_on: string | null;
    print_runs: Array<{ id: number; status: string; selected_count: number; generated_at: string }>;
    link: string;
  };
  auto_checks: Array<{ signal: string; label: string; signal_status: SignalStatus; signal_hint: string | null }>;
};

export type FulfillmentView = {
  pay_period_id: number;
  company_id: number;
  firm_ops_enabled: boolean;
  editable: boolean;
  can_initialize: boolean;
  run: { status: string; voided: boolean; start_date: string | null; end_date: string | null; pay_date: string | null; committed_at: string | null };
  progress: FulfillmentProgress;
  steps: FulfillmentStep[];
  custom_items: FulfillmentCustomItem[];
  custom_items_editable: boolean;
  live_signals: FulfillmentLiveSignals;
  eligible_assignees: Array<{ id: number; name: string }>;
};

export type FulfillmentStepChanges = {
  status?: FulfillmentSettableStatus;
  assigned_to_id?: number | null;
  blocker_reason?: string | null;
  proof_note?: string | null;
};

export type LinkableProofDocument = { id: number; title: string; file_name: string; category: string; created_at: string };

export type FulfillmentStepDefault = {
  step_key: FulfillmentStepKey;
  label: string;
  enabled: boolean;
  due_offset_days_from_payday: number;
  proof_required: boolean;
  default_assignee_id: number | null;
  default_assignee: { id: number; name: string | null; eligible: boolean } | null;
  source?: string;
};

export type FulfillmentStepDefaultsResponse = {
  company_id: number;
  firm_ops_enabled: boolean;
  steps: FulfillmentStepDefault[];
  eligible_assignees: Array<{ id: number; name: string }>;
  catalog: { step_keys: FulfillmentStepKey[]; due_offset_range: [number, number] };
};

export type FulfillmentStepDefaultUpdate =
  | { step_key: FulfillmentStepKey; inherit: true }
  | {
    step_key: FulfillmentStepKey;
    enabled?: boolean;
    due_offset_days_from_payday?: number;
    proof_required?: boolean;
    default_assignee_id?: number | null;
  };

const base = (payPeriodId: number) => `/admin/pay_periods/${payPeriodId}/fulfillment_steps`;

export const fulfillmentStepsApi = {
  get(companyId: number, payPeriodId: number, signal?: AbortSignal): Promise<FulfillmentView> {
    return api.get<FulfillmentView>(base(payPeriodId), undefined, { companyId, signal });
  },

  initialize(companyId: number, payPeriodId: number): Promise<unknown> {
    return api.post(`${base(payPeriodId)}/initialize`, undefined, { companyId });
  },

  update(companyId: number, payPeriodId: number, step: Pick<FulfillmentStep, 'id' | 'lock_version'>, changes: FulfillmentStepChanges): Promise<FulfillmentView> {
    return api.patch<FulfillmentView>(`${base(payPeriodId)}/${step.id}`, { expected_lock_version: step.lock_version, ...changes }, { companyId });
  },

  uploadProof(companyId: number, payPeriodId: number, step: Pick<FulfillmentStep, 'id' | 'lock_version'>, file: File): Promise<FulfillmentView> {
    const form = new FormData();
    form.append('expected_lock_version', String(step.lock_version));
    form.append('file', file);
    return api.postForm<FulfillmentView>(`${base(payPeriodId)}/${step.id}/proof`, form, { companyId });
  },

  linkProof(companyId: number, payPeriodId: number, step: Pick<FulfillmentStep, 'id' | 'lock_version'>, clientDocumentId: number): Promise<FulfillmentView> {
    return api.post<FulfillmentView>(`${base(payPeriodId)}/${step.id}/proof`, {
      expected_lock_version: step.lock_version,
      client_document_id: clientDocumentId,
    }, { companyId });
  },

  linkableDocuments(companyId: number, payPeriodId: number, search?: string): Promise<{ data: LinkableProofDocument[] }> {
    return api.get<{ data: LinkableProofDocument[] }>(`${base(payPeriodId)}/linkable_documents`, search ? { search } : undefined, { companyId });
  },

  downloadProof(companyId: number, document: Pick<FulfillmentProofDocument, 'download_path'>) {
    return api.getBlobWithParams(document.download_path, undefined, { companyId });
  },

  updateCustomItem(companyId: number, payPeriodId: number, itemId: number, changes: { status: 'pending' | 'completed'; proof_notes?: string | null }) {
    return api.patch<{ item: FulfillmentCustomItem }>(`/admin/pay_periods/${payPeriodId}/custom_checklist_items/${itemId}`, changes, { companyId });
  },

  defaults(companyId?: number): Promise<FulfillmentStepDefaultsResponse> {
    return api.get<FulfillmentStepDefaultsResponse>('/admin/fulfillment_step_defaults', undefined, companyId === undefined ? {} : { companyId });
  },

  updateDefaults(steps: FulfillmentStepDefaultUpdate[], companyId?: number): Promise<FulfillmentStepDefaultsResponse> {
    return api.put<FulfillmentStepDefaultsResponse>('/admin/fulfillment_step_defaults', { steps }, companyId === undefined ? {} : { companyId });
  },
};
