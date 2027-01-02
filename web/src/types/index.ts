// ========================================
// Cornerstone Payroll TypeScript Types
// Based on PRD.md schema definitions
// ========================================

// ----------------
// Company & Organization
// ----------------

export interface Company {
  id: number;
  name: string;
  address_line1: string;
  address_line2?: string;
  city: string;
  state: string;
  zip: string;
  phone?: string;
  created_at: string;
  updated_at: string;
}

export interface Department {
  id: number;
  company_id: number;
  name: string;
  active: boolean;
  created_at: string;
  updated_at: string;
}

// ----------------
// User & Auth
// ----------------

export type UserRole = 'super_admin' | 'org_admin' | 'admin' | 'manager' | 'employee' | 'portal_employee' | 'accountant' | 'client' | 'tax_only' | 'time_supervisor' | 'website_editor';
/** A client portal login's access: Client manager (full) or Client viewer (read-only). */
export type ClientAccessLevel = 'manager' | 'viewer';
export type TaxStaffRole = 'admin' | 'employee';

export interface ActiveTaxStaffAccessGrant {
  id: number;
  tax_role: TaxStaffRole;
  tax_user_id: number | null;
  status: 'active' | 'revoked';
  granted_at: string | null;
  updated_at?: string | null;
}

export interface TaxStaffAccessGrantRecord extends ActiveTaxStaffAccessGrant {
  organization_id: number;
  user_id: number;
  user_email?: string | null;
  user_name?: string | null;
  user_role?: UserRole | null;
  user_active?: boolean | null;
  granted_by_id: number | null;
  revoked_by_id: number | null;
  revoked_at: string | null;
  revocation_reason: string | null;
  metadata: Record<string, unknown>;
  created_at: string;
  updated_at: string;
}

export interface AssignedCompanySummary {
  id: number;
  name: string;
  test_workspace?: boolean;
  workspace_access_level?: 'operator' | 'reviewer' | 'workspace_admin' | null;
}

export interface User {
  id: number;
  workos_id?: string;
  email: string;
  name: string;
  role: UserRole;
  /** Set only for client logins. */
  client_access_level?: ClientAccessLevel | null;
  organization_id?: number;
  organization_name?: string;
  company_id?: number;
  active?: boolean;
  assigned_company_ids?: number[];
  assigned_companies?: AssignedCompanySummary[];
  invitation_status?: 'pending' | 'accepted';
  invitation_pending?: boolean;
  // What happened to the latest invite email; the send runs after the response.
  invite_email_status?: 'queued' | 'sent' | 'captured' | 'refused' | 'skipped' | 'failed' | null;
  invite_email_status_at?: string | null;
  can_recover_clerk_invitation?: boolean;
  /** The signed-in admin may reset this person's two-step sign-in. */
  can_reset_two_step?: boolean;
  invited_at?: string | null;
  invited_by_id?: number | null;
  invited_by_name?: string | null;
  last_login_at?: string | null;
  last_active_at?: string | null;
  platform_owner?: boolean;
  /** Set only for a practice-only client login. */
  practice_company_id?: number | null;
  practice_company_name?: string | null;
  practice_company_source_id?: number | null;
  /** Why the login's practice copy is closed (for example "archived"); null while it is open. */
  practice_copy_closed_reason?: string | null;
  /** Active Cornerstone Tax staff access grant, if any. */
  active_tax_staff_access_grant?: ActiveTaxStaffAccessGrant | null;
  created_at: string;
  updated_at: string;
}

// ----------------
// Employee
// ----------------

export type EmploymentType = 'hourly' | 'salary' | 'contractor';
export type PayFrequency = 'weekly' | 'biweekly' | 'semimonthly' | 'monthly';
export type FilingStatus = 'single' | 'married' | 'married_separate' | 'head_of_household';
export type EmployeeStatus = 'active' | 'inactive' | 'terminated';
export type EmployeeContactSource = 'client' | 'staff' | 'employee' | 'import';

export interface EmployeeContactDetailsStatus {
  needs_contact_details: boolean;
  missing_fields: string[];
  email_issue: 'placeholder' | 'placeholder_pattern' | 'shared_inbox' | 'shared_with_coworker' | null;
  shared_email_count?: number;
  has_pending_address_request?: boolean;
}

/** The contact-only record the Contact details page gets and stores. */
export const CONTACT_EMPLOYEE_FIELDS = [
  'id', 'company_id', 'first_name', 'middle_name', 'last_name', 'status',
  'email', 'phone', 'address_line1', 'address_line2', 'city', 'state', 'zip',
  'email_verified_at', 'phone_confirmed_by_employee_at', 'contact_source',
  'contact_revision', 'contact_details_status', 'updated_at',
] as const;
export type ContactEmployee = Pick<Employee, (typeof CONTACT_EMPLOYEE_FIELDS)[number]>;

export interface EmployeeContactConflictPayload {
  error: string;
  code: 'contact_revision_conflict';
  conflicting_fields: string[];
  contact_revision: string;
  current_values: Record<string, string | null>;
  data: ContactEmployee;
}

export interface EmployeeContactWarning {
  code: string;
  field: string;
  message: string;
  matching_employee_count?: number;
}

export interface EmployeeContactValidationPayload {
  same_person_confirmation_required?: boolean;
  warnings?: EmployeeContactWarning[];
}
export type PaymentDeliveryMethod = 'paper_check' | 'direct_deposit';
export type ContractorType = 'individual' | 'business';
export type ContractorPayType = 'hourly' | 'flat_fee';

export interface EmployeeWageRate {
  id?: number;
  employee_id?: number;
  label: string;
  rate: number;
  is_primary: boolean;
  active: boolean;
  created_at?: string;
  updated_at?: string;
}

export type CompensationVersionStatus = 'past' | 'current' | 'scheduled';

// One effective-dated version of an employee's pay rate (M3-4).
export interface EmployeePayRateChange {
  id: number;
  effective_on: string;
  ends_on: string | null;
  pay_rate: number | string;
  employment_type: EmploymentType;
  salary_type?: string | null;
  pay_frequency?: PayFrequency | null;
  contractor_pay_type?: ContractorPayType | null;
  reason: string;
  source: string;
  historical_correction: boolean;
  created_by_name?: string | null;
  status: CompensationVersionStatus;
}

// One effective-dated version of a labeled hourly rate (M3-4).
export interface EmployeeWageRateVersion {
  id: number;
  employee_wage_rate_id: number;
  effective_on: string;
  ends_on: string | null;
  label: string;
  rate: number | string | null;
  is_primary: boolean;
  active: boolean;
  reason: string;
  source: string;
  historical_correction: boolean;
  created_by_name?: string | null;
  status: CompensationVersionStatus;
}

export interface PayChangePayroll {
  id: number | null;
  start_date: string;
  end_date: string;
  pay_date: string | null;
  status: 'draft' | 'calculated' | 'scheduled' | 'open payroll';
  acknowledgement_key?: string;
  effective_on: string;
  rate?: string | number;
  rate_unit?: string;
  variable_salary?: boolean;
  recalculation_required?: boolean | null;
  saved_rate?: string | number | null;
  saved_rate_unit?: string | null;
}

export interface PayChangeEffectiveDates {
  next_uncommitted_period: string;
  today: string;
  locked_through: string | null;
  earliest_allowed?: string | null;
  current_rate?: string | number;
  current_rate_unit?: string;
  open_payrolls?: PayChangePayroll[];
  open_payroll_warnings?: PayChangePayroll[];
  next_payroll?: PayChangePayroll | null;
}

export interface EmployeeCompensationHistory {
  revision?: string;
  can_correct?: boolean;
  effective_dates: PayChangeEffectiveDates;
  pay_rate_changes: EmployeePayRateChange[];
  wage_rate_versions: EmployeeWageRateVersion[];
}

export interface CustomEarning {
  label: string;
  amount: number;
}

export interface CustomDeduction {
  label: string;
  amount: number;
}

export type PayrollAdjustmentTreatment =
  | 'taxable_addition'
  | 'non_taxable_addition'
  | 'pre_tax_deduction'
  | 'post_tax_deduction';

export type PayrollFieldKind = 'addition' | 'deduction' | 'employer_contribution';
export type PayrollFieldTaxTreatment = PayrollAdjustmentTreatment | 'employer_contribution';
export type PayrollFieldCategory = 'loan' | 'retirement' | 'insurance' | 'rent' | 'allotment' | 'reimbursement' | 'garnishment' | 'child_support' | 'phone' | 'benefit' | 'other';
export type PayrollFieldReportingGroup = '401k_pre_tax' | '401k_after_tax' | '401k_non_roth_after_tax' | 'retirement_other';
export type PayrollFieldAmountType = 'manual' | 'fixed' | 'percentage';

export interface PayrollFieldDefinition {
  id: number;
  company_id: number;
  owner_employee_id?: number | null;
  name: string;
  description?: string | null;
  kind: PayrollFieldKind;
  tax_treatment: PayrollFieldTaxTreatment;
  category: PayrollFieldCategory;
  reporting_group?: PayrollFieldReportingGroup | null;
  amount_type: PayrollFieldAmountType;
  default_amount?: number | null;
  default_percentage?: number | null;
  show_in_payroll_grid: boolean;
  active: boolean;
  sort_order: number;
  payee_name?: string | null;
  reference_number?: string | null;
  created_at?: string;
  updated_at?: string;
  assigned_employee_count?: number;
  active_assignment_count?: number;
}

export interface EmployeePayrollField {
  id: number;
  employee_id: number;
  payroll_field_definition_id: number;
  amount?: number | null;
  percentage?: number | null;
  active: boolean;
  start_date?: string | null;
  end_date?: string | null;
  notes?: string | null;
  employee_loan_id?: number | null;
  payroll_field: Pick<PayrollFieldDefinition, 'id' | 'owner_employee_id' | 'name' | 'kind' | 'tax_treatment' | 'category' | 'reporting_group' | 'amount_type' | 'default_amount' | 'default_percentage' | 'show_in_payroll_grid' | 'active' | 'payee_name' | 'reference_number' | 'assigned_employee_count' | 'active_assignment_count'>;
}

export interface PayPeriodPayrollFieldAssignment {
  employee_id: number;
  payroll_field_definition_id: number;
  amount_type: PayrollFieldAmountType;
  assigned_amount?: number | null;
  assigned_percentage?: number | null;
  default_amount?: number | null;
  default_percentage?: number | null;
  suggested_amount?: number | null;
  current_amount?: number | null;
  requested_amount?: number | null;
  current_source?: PayrollItemFieldEntry['source'] | null;
  current_active?: boolean | null;
  overridden: boolean;
  editable: boolean;
  skipped_reason?: string | null;
}

export type LoanDeductionSchedule = 'every_payday' | 'second_payday_of_month';
export type LoanScheduleSlotStatus = 'scheduled' | 'not_scheduled' | 'collect_only' | 'needs_review' | 'blocked';
export type LoanScheduleBlockedReason = 'already_recorded' | 'later_month_recorded' | 'missed_month' | 'duplicate_period';
export type LoanScheduleDecisionType = 'scheduled_payday' | 'not_scheduled_payday' | 'take_missed_month' | 'collect_carried_on_run';

export interface LoanCarriedOrigin {
  pay_date: string;
  amount: string | number;
}

export interface LoanScheduleMissedEntry {
  month: string;
  slot_pay_date: string;
  amount: string | number;
  covered: boolean;
  decision_id?: number | null;
}

export interface LoanScheduleWarning {
  code: 'carried_on_every_payday' | 'carried_not_eligible' | string;
  message: string;
}

export interface LoanScheduleMonthHistoryEntry {
  month: string;
  slot_pay_date: string;
  pay_period_id: number | null;
  scheduled: string | number;
  paid: string | number;
  waived: string | number;
  open: string | number;
}

export interface LoanScheduleLedgerEntry {
  id: number;
  entry_type: 'due' | 'payment' | 'payment_reversal' | 'waiver' | 'waiver_reversal' | string;
  amount: string | number;
  due_month: string | null;
  slot_pay_date: string | null;
  pay_period_id: number | null;
  pay_date: string | null;
  loan_transaction_id: number | null;
  reason: string | null;
  recorded_by: string | null;
  created_at: string;
}

export interface EmployeeLoanScheduleDetail {
  deduction_schedule: LoanDeductionSchedule;
  switch_on: boolean;
  carried_amount: string | number;
  carried_from: LoanCarriedOrigin[];
  next_scheduled_payday: string | null;
  warnings: LoanScheduleWarning[];
  months: LoanScheduleMonthHistoryEntry[];
  entries: LoanScheduleLedgerEntry[];
  can_manage?: boolean;
}

export interface LoanScheduleMonthPaydayRow {
  period_end: string;
  pay_on: string | null;
  status: string;
  pay_period_id?: number | null;
  candidates?: string[];
}

export interface LoanScheduleYearEndInfo {
  period_start: string;
  period_end: string;
  scheduled_on: string;
  proposed_on: string;
  closure: string;
  question: string;
}

export interface LoanScheduleCardLoanRef {
  employee_loan_id: number;
  employee_id: number;
  employee_name: string;
  loan_name: string;
}

export interface LoanScheduleMissedCardLoan extends LoanScheduleCardLoanRef {
  amount: string | number;
  covered: boolean;
  decision_id: number | null;
}

export type LoanScheduleRunCard =
  | {
      type: 'needs_review';
      blocking: boolean;
      answered_by_decision_id: number | null;
      reason: string | null;
      rows: LoanScheduleMonthPaydayRow[];
      question: string;
      message: string;
      actions: string[];
      uncreated_period_ends?: string[];
      create_first?: string;
      year_end?: LoanScheduleYearEndInfo;
    }
  | {
      type: 'already_recorded';
      blocking: boolean;
      loans: LoanScheduleCardLoanRef[];
      recorded_pay_period_id: number | null;
      recorded_pay_date: string | null;
      message: string;
      actions: string[];
    }
  | {
      type: 'later_month_recorded';
      blocking: boolean;
      loans: LoanScheduleCardLoanRef[];
      recorded_pay_period_id: number | null;
      recorded_pay_date: string | null;
      message: string;
      actions: string[];
    }
  | {
      type: 'missed_month';
      blocking: boolean;
      month: string;
      slot_pay_date: string;
      message: string;
      action_label: string;
      loans: LoanScheduleMissedCardLoan[];
      covers: Array<{ employee_loan_id: number; month: string }>;
      actions: string[];
    }
  | {
      type: 'duplicate_period';
      blocking: boolean;
      message: string;
      duplicates: Array<{ period_end: string; pay_period_ids: number[] }>;
    }
  | {
      type: 'calculation_error';
      blocking: boolean;
      message: string;
    };

export interface LoanScheduleDecisionRecord {
  id: number;
  pay_period_id?: number;
  decision: LoanScheduleDecisionType;
  covers: Array<{ employee_loan_id: number; month: string }>;
  reason: string;
  decided_by: string | null;
  created_at: string;
  revoked_at: string | null;
  revoked_by: string | null;
  revoke_reason: string | null;
  applied?: boolean;
}

export interface LoanScheduleRunLine {
  payroll_item_id: number;
  employee_id: number;
  employee_name: string;
  employee_loan_id: number;
  loan_name: string;
  slot_status: LoanScheduleSlotStatus;
  blocked_reason: LoanScheduleBlockedReason | null;
  scheduled_amount: string | number;
  missed: LoanScheduleMissedEntry[];
  missed_amount: string | number;
  carried_in: string | number;
  carried_from: LoanCarriedOrigin[];
  target: string | number;
  taken: string | number | null;
  calculated: boolean;
  stale: boolean;
}

export interface LoanScheduleRunBoard {
  enabled: boolean;
  pay_period_id: number;
  month: string;
  payday_run: boolean;
  editable: boolean;
  can_manage: boolean;
  slot: {
    status: LoanScheduleSlotStatus;
    basis: 'schedule' | 'staff_decision' | 'run_override';
    decision_id: number | null;
    blocked_reason: LoanScheduleBlockedReason | null;
    calendar_status: string | null;
    payday_position: number | null;
    reason: string | null;
    detail: Record<string, unknown>;
    rows: LoanScheduleMonthPaydayRow[];
  };
  cards: LoanScheduleRunCard[];
  collect: {
    available: boolean;
    active_decision_id: number | null;
    applied: boolean;
    carried: Array<{
      employee_loan_id: number;
      employee_name: string;
      loan_name: string;
      amount: string | number;
    }>;
  };
  correction_notice: string | null;
  decisions: LoanScheduleDecisionRecord[];
  lines: LoanScheduleRunLine[];
}

export interface NamedLoanOption {
  employee_id: number;
  loan_id: number;
  name: string;
  tracking_mode: LoanTrackingMode;
  current_balance: number | null;
  scheduled_amount: number;
  eligible: boolean;
  unavailable_reason?: string | null;
  current_amount: number;
  mode: 'default' | 'override';
  requested_amount?: number | null;
  deduction_schedule?: LoanDeductionSchedule;
  slot_status?: LoanScheduleSlotStatus | null;
  blocked_reason?: LoanScheduleBlockedReason | null;
  line_scheduled_amount?: number | null;
  carried_amount?: number | null;
  carried_from?: LoanCarriedOrigin[];
  missed?: LoanScheduleMissedEntry[];
  missed_amount?: number | null;
  target?: number;
  taken?: number | null;
  short?: number | null;
  next_scheduled_payday?: string | null;
}

export interface PayPeriodPayrollFieldInputs {
  estimate_only_assignments?: Array<PayPeriodPayrollFieldAssignment & { tax_treatment: string }>;
  named_loan_options?: NamedLoanOption[];
  fields: PayrollFieldDefinition[];
  assignments: PayPeriodPayrollFieldAssignment[];
  retained_manual_entries?: Array<{ employee_id: number; field_id: number | null; label: string; requested_amount: number; applied_amount: number; source: 'manual' | 'import' }>;
}

export interface PayrollItemFieldEntry {
  id?: number;
  payroll_item_id?: number;
  payroll_field_definition_id?: number | null;
  label: string;
  kind: PayrollFieldKind;
  tax_treatment: PayrollFieldTaxTreatment;
  category: PayrollFieldCategory;
  reporting_group?: PayrollFieldReportingGroup | null;
  amount: number;
  source?: 'employee_default' | 'manual' | 'import' | 'system';
  employee_paid?: boolean;
  employer_paid?: boolean;
  active?: boolean;
  notes?: string | null;
  metadata?: Record<string, unknown>;
  replace_request?: boolean;
}

export interface PayrollAdjustment {
  payroll_item_id?: number;
  position?: number;
  label: string;
  amount: number;
  treatment: PayrollAdjustmentTreatment;
  notes?: string;
  active?: boolean;
  source?: 'employee_default' | 'manual' | 'legacy_snapshot';
  kind?: 'addition' | 'deduction';
  employee_paid?: boolean;
  employer_paid?: boolean;
}

/** What the person's page gets from the server (Client::EmployeesController#people_requests_context). */
export interface PeopleRequestsContext {
  available: boolean;
  own_record: boolean;
  today: string;
  employee_lifecycle_mode?: string;
  waiting_request?: PeopleWaitingRequest | null;
  /** Set when the person has other rates besides the main one a raise changes. */
  main_rate?: { label: string; other_rates: number } | null;
  /** A W-9 intake or a new hire still waiting or turned down: no leaving or return. */
  not_started?: boolean;
}

export interface PeopleWaitingRequest {
  id: number;
  kind: 'raise' | 'termination' | 'rehire' | 'address' | 'new_hire' | 'update';
  from_employee_app: boolean;
  requested_by_name: string;
  created_at: string;
  requested_effective_on?: string | null;
}

export interface Employee {
  /** Pre-engagement contractor waiting on a W-9 (onboarding slice 2); sent only while true. */
  w9_intake_pending?: boolean;
  w9_intake_closed_at?: string | null;
  readiness_gate_enforced?: boolean;
  readiness?: import('@/services/clientEmployeeLifecycle').EmployeeReadiness;
  lifecycle_edit_context?: import('@/services/clientEmployeeLifecycle').LifecycleEditContext | null;
  /** Piece 2b: approval-first managers ask the firm for a raise, a leaving or a return. */
  people_requests?: PeopleRequestsContext | null;
  intake_readiness?: import('@/services/employee-intake-api').EmployeeIntakeReadiness;
  id: number;
  company_id: number;
  department_id?: number;
  department?: { id: number; name: string };
  user_id?: number;
  first_name: string;
  middle_name?: string;
  name_suffix?: string;
  last_name: string;
  job_title?: string;
  email?: string;
  phone?: string;
  /** No answer carries a full number; staff ask for it with employeesApi.revealTaxId. */
  ssn_last_four?: string | null;
  contractor_ein_last_four?: string | null;
  date_of_birth?: string;
  hire_date?: string | null;
  termination_date?: string;
  /** A client-added new hire: waiting for the firm, or not approved. Null for anyone else. */
  new_hire_approval_state?: 'waiting' | 'not_approved' | null;
  /** Show only: the last day worked recorded with the current separation. */
  last_worked_on?: string | null;
  /** Their latest pay date that counts; null when never paid. Left out of lists that don't ask for it. */
  last_paid_on?: string | null;
  current_work_profile?: EmployeeWorkProfile | null;
  guam_minimum_wages?: [effectiveOn: string, amount: string | number][];
  wage_check_work_profiles?: Pick<EmployeeWorkProfile, 'effective_on' | 'ends_on' | 'overtime_status' | 'salary_covers_weekly_hours'>[];
  status_history?: EmployeeStatusEvent[];
  open_pay_runs?: { action: 'remove' | 'check'; id: number; status: string; start_date: string; end_date: string }[];
  employment_type: EmploymentType;
  tax_classification?: 'w2' | '1099';
  previous_employee_id?: number | null;
  classification_history?: {
    previous_employee?: EmployeeLinkSummary | null;
    next_employee?: EmployeeLinkSummary | null;
  };
  salary_type?: 'annual' | 'per_period' | 'variable';
  pay_rate: number;
  pay_frequency: PayFrequency;
  payment_delivery_method?: PaymentDeliveryMethod | null;
  filing_status: FilingStatus;
  allowances: number;
  additional_withholding: number;
  w4_dependent_credit: number;
  w4_step2_multiple_jobs: boolean;
  w4_step4a_other_income: number;
  w4_step4b_deductions: number;
  w4_form_version: number;
  w4_signed_on?: string | null;
  w4_source_reference?: string | null;
  w4_effective_on?: string | null;
  current_w4_election?: EmployeeW4Election | null;
  upcoming_w4_election?: EmployeeW4Election | null;
  /** A W-4 the worker sent that staff haven't applied yet. */
  pending_w4_review?: { id: number; received_on: string } | null;
  w4_elections?: EmployeeW4Election[];
  w4_digital_enabled?: boolean;
  w4_assisted_signing_enabled?: boolean;
  signed_form_uploads_enabled?: boolean;
  w4_signed_form_uploads_enabled?: boolean;
  w4_editions?: Array<{
    year: number;
    available_on: string;
    exempt_renewal_deadline: string;
    step3_child_amount: number;
    source_url: string;
  }>;
  compensation_history?: EmployeeCompensationHistory;
  compensation_effective_dates?: PayChangeEffectiveDates;
  current_retirement_election?: EmployeeRetirementElection | null;
  upcoming_retirement_election?: EmployeeRetirementElection | null;
  retirement_elections?: EmployeeRetirementElection[];
  retirement_rate: number;
  roth_retirement_rate: number;
  employer_retirement_match_rate?: number;
  employer_roth_match_rate?: number;
  status: EmployeeStatus;
  portal_pending_approval?: boolean;
  configuration_source?: 'quickbooks_history' | null;
  configuration_review_status?: 'complete' | 'needs_review';
  configuration_review_items?: Array<{ code: string; message: string; fields: string[]; requires_certification_evidence?: boolean }>;
  document_readiness?: {
    total: number;
    required: number;
    satisfied: number;
    ready_for_payroll: boolean;
    missing?: string[];
  };
  configuration_review_resolutions?: Array<{
    id: number;
    item_code: string;
    item_message: string;
    item_fields: string[];
    resolution_note: string;
    source_reference?: string | null;
    effective_on?: string | null;
    reviewed_by_name: string;
    reviewed_by_email: string;
    reviewed_by_role: string;
    reviewed_at: string;
    created_at: string;
  }>;
  // Contractor-specific fields
  business_name?: string;
  contractor_type?: ContractorType;
  contractor_pay_type?: ContractorPayType;
  w9_on_file?: boolean;
  address_line1?: string;
  address_line2?: string;
  city?: string;
  state?: string;
  zip?: string;
  email_verified_at?: string | null;
  phone_confirmed_by_employee_at?: string | null;
  contact_source?: EmployeeContactSource | null;
  contact_revision?: string;
  contact_details_status?: EmployeeContactDetailsStatus;
  delivery_consents?: EmployeeDeliveryConsentsSummary;
  wage_rates?: EmployeeWageRate[];
  default_custom_earnings?: CustomEarning[];
  default_payroll_adjustments?: PayrollAdjustment[];
  employee_payroll_fields?: EmployeePayrollField[];
  created_at: string;
  updated_at: string;
}

export interface EmployeeDeliveryConsentItem {
  kind: 'pay_statements' | 'w2gu';
  status: 'not_consented' | 'consented' | 'withdrawn';
  /** The employee's answer: a withdrawal counts as keep paper. Older responses may omit it. */
  answer?: EmployeeDeliveryAnswer;
  paper_chosen_at?: string | null;
  disclosure_version: string | null;
  disclosure_status: 'draft' | 'approved' | null;
  given_at: string | null;
  withdrawn_at: string | null;
  method: string | null;
  electronic_only_ready: boolean;
  paper_continues: boolean;
}

export type EmployeeDeliveryAnswer = 'paperless' | 'keep_paper' | 'not_answered';

export interface EmployeeDeliveryAnswerCounts {
  paperless: number;
  keep_paper: number;
  not_answered: number;
  total: number;
}

export interface EmployeeDeliveryConsentsSummary {
  feature_enabled: boolean;
  paper_delivery_continues: boolean;
  items: EmployeeDeliveryConsentItem[];
  /** How the company's active employees answered, per kind; null while the feature is off. */
  company_counts?: Partial<Record<EmployeeDeliveryConsentItem['kind'], EmployeeDeliveryAnswerCounts>> | null;
}

export type EmployeeW4ElectionSource =
  | 'client_direct'
  | 'default_withholding'
  | 'staff'
  | 'client_approved'
  | 'employee_creation'
  | 'legacy_profile'
  | 'quickbooks_history'
  | 'paper'
  | 'employee_esigned'
  | 'agency_lock_in'
  | 'agency_release'
  | 'system_exempt_lapse';

export interface EmployeeW4Election {
  id: number;
  employee_id: number;
  company_id: number;
  effective_on: string;
  filing_status: FilingStatus;
  allowances: number;
  additional_withholding: number;
  w4_dependent_credit: number;
  w4_step2_multiple_jobs: boolean;
  w4_step4a_other_income: number;
  w4_step4b_deductions: number;
  w4_form_version: number;
  w4_signed_on?: string | null;
  w4_source_reference?: string | null;
  received_on?: string | null;
  receipt_method?: string | null;
  withholding_exempt?: boolean;
  exempt_tax_year?: number | null;
  nonresident_alien?: boolean;
  source: EmployeeW4ElectionSource;
  reason?: string;
  created_by_name?: string | null;
  created_at: string;
}

export type RetirementContributionType = 'percentage' | 'fixed';
export type RetirementEligibleCompensation = 'gross_wages' | 'gross_excluding_tips' | 'base_pay';
export type RetirementLimitPriority = 'proportional' | 'traditional_first' | 'roth_first';
export type RetirementMatchMode = 'none' | 'compensation_percentage' | 'employee_deferral_percentage';

export interface EmployeeRetirementElection {
  id: number;
  employee_id: number;
  company_id: number;
  effective_on: string;
  plan_name: string;
  plan_type?: 'standard_401k';
  limitation_year_type?: 'calendar' | 'non_calendar' | 'short';
  roth_available?: boolean;
  employer_roth_available?: boolean;
  plan_source_reference?: string;
  regular_plan_deferral_limit?: number | null;
  related_plan_review_required?: boolean;
  eligible: boolean;
  participating: boolean;
  traditional_contribution_type: RetirementContributionType;
  traditional_rate: number;
  traditional_amount: number;
  roth_contribution_type: RetirementContributionType;
  roth_rate: number;
  roth_amount: number;
  eligible_compensation: RetirementEligibleCompensation;
  catch_up_enabled: boolean;
  limit_priority: RetirementLimitPriority;
  plan_annual_employee_limit?: number | null;
  employer_match_mode: RetirementMatchMode;
  employer_match_rate: number;
  employer_match_deferral_cap_rate?: number | null;
  employer_match_period_cap?: number | null;
  employer_match_annual_cap?: number | null;
  employer_match_ytd_before_system: number;
  employer_match_destination: 'traditional' | 'roth';
  true_up_policy: 'none' | 'year_to_date';
  source: 'staff' | 'employee_creation' | 'quickbooks_history';
  reason: string;
  created_by_name?: string | null;
  created_at: string;
}

export type EmployeeRetirementElectionInput = Omit<EmployeeRetirementElection,
  'id' | 'employee_id' | 'company_id' | 'source' | 'created_by_name' | 'created_at'>;

export interface AnnualRetirementLimit {
  id: number;
  tax_year: number;
  elective_deferral_limit: number;
  catch_up_limit: number;
  enhanced_catch_up_limit: number;
  roth_catch_up_wage_threshold: number;
  annual_additions_limit: number;
  compensation_limit: number;
  source_name: string;
  source_url: string;
}
export type AnnualRetirementLimitInput = Omit<AnnualRetirementLimit, 'id'> & { reason: string };

export type HistoricalRetirementReportingGroup = '401k_pre_tax' | '401k_after_tax' | '401k_non_roth_after_tax';
export interface HistoricalRetirementClassificationSource {
  source_bucket: 'pretax_deduction_breakdown' | 'after_tax_deduction_breakdown';
  source_label: string;
  amount: string;
}
export interface HistoricalRetirementSource {
  tax_year: number;
  balance_digest: string;
  historical_balance_id: number;
  classifications: HistoricalRetirementClassificationSource[];
}
export interface HistoricalRetirementReview {
  balance_digest?: string;
  classifications?: (HistoricalRetirementClassificationSource & { reporting_group: HistoricalRetirementReportingGroup })[];
}

export interface EmployeeRetirementYearInput {
  id: number;
  tax_year: number;
  prior_year_wage_status: 'unknown' | 'verified' | 'no_prior_employer_wages';
  prior_year_fica_wages: number | null;
  prior_year_wage_source: string;
  external_traditional_deferrals: number;
  external_roth_deferrals: number;
  eligible_compensation_before_system: number;
  employer_additions_before_system: number;
  non_roth_after_tax_before_system: number;
  opening_balances_verified: boolean;
  historical_retirement_review?: HistoricalRetirementReview;
  source_reference: string;
  reason: string;
  created_at?: string;
  created_by_name?: string | null;
}
export type EmployeeRetirementYearInputDraft = Omit<EmployeeRetirementYearInput, 'id' | 'created_at' | 'created_by_name'>;

export type EmployeeOvertimeStatus = 'exempt' | 'nonexempt' | 'needs_review';
export type EmployeeTimekeepingMode = 'imported' | 'manual' | 'schedule_with_exceptions';

export interface EmployeeWorkProfile {
  id: number;
  employee_id: number;
  company_id: number;
  effective_on: string;
  ends_on?: string | null;
  pay_basis: EmploymentType;
  overtime_status: EmployeeOvertimeStatus;
  mixed_rate_pay_basis?: 'weighted_average_778_115' | null;
  exemption_category?: string | null;
  exemption_reason?: string | null;
  standard_weekly_hours?: number | null;
  salary_covers_weekly_hours?: number | null;
  salary_coverage_reason?: string | null;
  daily_schedule: Record<string, number>;
  timekeeping_mode: EmployeeTimekeepingMode;
  source: 'operator_confirmed' | 'production_migration' | 'imported' | 'legacy_system_default';
  confirmation_status: 'confirmed' | 'needs_confirmation';
  confirmed_at?: string | null;
  confirmed_by_name?: string | null;
  notes?: string | null;
}

export interface EmployeeWorkProfileInput {
  effective_on: string;
  pay_basis: EmploymentType;
  overtime_status: EmployeeOvertimeStatus;
  mixed_rate_pay_basis?: EmployeeWorkProfile['mixed_rate_pay_basis'];
  exemption_category?: string;
  exemption_reason?: string;
  standard_weekly_hours?: number;
  salary_covers_weekly_hours?: number;
  salary_coverage_reason?: string;
  daily_schedule: Record<string, number>;
  timekeeping_mode: EmployeeTimekeepingMode;
  source?: EmployeeWorkProfile['source'];
  notes?: string;
}

export interface EmployeeStatusEvent {
  id: number;
  event_type: 'terminated' | 'reactivated' | 'deactivated';
  previous_status: EmployeeStatus;
  resulting_status: EmployeeStatus;
  effective_date: string;
  last_worked_on?: string | null;
  reason_category?: string | null;
  internal_notes?: string | null;
  actor_name?: string | null;
  created_at: string;
}

export interface DailyTimeRecord {
  id: number;
  employee_id: number;
  employee_work_profile_id?: number | null;
  work_date: string;
  workweek_started_on: string;
  scheduled_hours: number;
  actual_worked_hours?: number | null;
  pto_hours: number;
  holiday_hours: number;
  source: 'schedule' | 'import' | 'manual' | 'correction_reference' | 'production_backfill';
  ledger_key: 'authoritative' | 'parallel' | 'test' | 'historical';
  revision: number;
  exception_reason?: string | null;
  override_reason?: string | null;
  created_at: string;
}

export interface DailyTimeRecordInput {
  work_date?: string;
  scheduled_hours: number;
  actual_worked_hours?: number | null;
  pto_hours: number;
  holiday_hours: number;
  exception_reason?: string;
  override_reason?: string;
}

export interface EmployeeTerminationInput {
  effective_date: string;
  last_worked_on?: string;
  reason_category?: 'voluntary' | 'involuntary' | 'layoff' | 'reduction_in_force' | 'end_of_contract' | 'retirement' | 'leave_of_absence' | 'seasonal' | 'no_hours_scheduled' | 'other';
  internal_notes?: string;
}

export interface EmployeeReactivationInput {
  effective_date: string;
  internal_notes?: string;
}

export interface EmployeeLinkSummary {
  id: number;
  name: string;
  employment_type: EmploymentType;
  tax_classification: 'w2' | '1099';
  status: EmployeeStatus;
  hire_date?: string | null;
  termination_date?: string | null;
}

export interface EmployeeClassificationTransition {
  employment_type: EmploymentType;
  effective_date: string;
  reason: string;
  pay_rate: number;
  pay_frequency: PayFrequency;
  salary_type?: 'annual' | 'per_period' | 'variable';
  filing_status?: FilingStatus;
  ssn?: string;
  ssn_confirmation?: string;
  contractor_type?: ContractorType;
  contractor_pay_type?: ContractorPayType;
  business_name?: string;
  contractor_ein?: string;
}

export interface EmployeeFormData {
  w4_election_received?: boolean;
  first_name: string;
  middle_name?: string;
  name_suffix?: string;
  last_name: string;
  job_title?: string;
  email?: string;
  phone?: string;
  confirm_same_person_email?: boolean;
  row_revision?: string;
  baseline_values?: Record<string, string | null | undefined>;
  /** "contact" asks the admin API for a contact-only record. */
  response_view?: 'contact';
  ssn?: string;
  ssn_confirmation?: string;
  date_of_birth?: string;
  hire_date: string;
  employment_type: EmploymentType;
  salary_type?: 'annual' | 'per_period' | 'variable';
  pay_rate: number;
  pay_frequency: PayFrequency;
  payment_delivery_method: PaymentDeliveryMethod | null;
  filing_status: FilingStatus;
  allowances: number;
  additional_withholding: number;
  w4_dependent_credit: number;
  w4_step2_multiple_jobs: boolean;
  w4_step4a_other_income: number;
  w4_step4b_deductions: number;
  w4_form_version: number;
  w4_signed_on?: string | null;
  w4_source_reference?: string | null;
  w4_effective_on?: string | null;
  w4_change_reason?: string;
  w4_paper_entry?: boolean;
  w4_paper_receipt?: Partial<import('@/services/w4-paper-entry').W4PaperEntryPayload>;
  received_on?: string | null;
  withholding_exempt?: boolean;
  exempt_tax_year?: number | null;
  nonresident_alien?: boolean;
  w4_original_holder?: string;
  w4_original_location?: string;
  w4_corrects_election_id?: number | null;
  // Pay changes (M3-4): when they take effect, why, and whether they knowingly
  // correct history for payroll that is already approved or committed.
  compensation_effective_on?: string;
  compensation_acknowledged_payroll_ids?: (number | string)[];
  compensation_change_reason?: string;
  compensation_historical_correction?: boolean;
  compensation_revision?: string;
  compensation_wage_rate_edits?: Array<Partial<Pick<EmployeeWageRate, 'id' | 'label' | 'rate' | 'is_primary' | 'active'>> & { remove?: boolean }>;
  retirement_rate: number;
  roth_retirement_rate: number;
  employer_retirement_match_rate?: number;
  employer_roth_match_rate?: number;
  department_id?: number;
  // Contractor-specific fields
  business_name?: string;
  contractor_ein?: string;
  /** Staff only: clears the saved EIN. A blank contractor_ein never does. */
  remove_contractor_ein?: boolean;
  contractor_type?: ContractorType;
  contractor_pay_type?: ContractorPayType;
  w9_on_file?: boolean;
  address_line1?: string;
  address_line2?: string;
  /** Address for SSA filing: replaces the stored line in the W-2 e-file only. */
  ssa_address_line1?: string;
  ssa_address_line2?: string;
  city?: string;
  state?: string;
  zip?: string;
  wage_rates?: EmployeeWageRate[];
  default_custom_earnings?: CustomEarning[];
  default_payroll_adjustments?: PayrollAdjustment[];
}

// ----------------
// Pay Period
// ----------------

export type PayPeriodStatus = 'draft' | 'calculated' | 'approved' | 'committed' | 'retired_history';
export type PayrollWageWarning = {
  key: string;
  code: 'late_payday' | 'minimum_wage' | 'minimum_wage_unchecked' | 'supplemental_standalone' | 'certified_contact_missing' | 'certified_conformance_pending' | 'certified_report_deadline' | 'retirement_limit_addition';
  message: string;
  review: { reason: string; owner: string; reviewed_at: string } | null;
  /** One person's paycheck the warning is about (retirement_limit_addition). */
  employee_id?: number;
  payroll_item_id?: number;
};

export type PayRunPurpose = 'regular' | 'off_cycle_tips' | 'bonus' | 'commission' | 'correction' | 'final' | 'adjustment';

export type SupplementalWithholdingMethod = 'flat_rate' | 'aggregate';

// Issue #1057: how a bonus, commission, back-pay or off-cycle tips run withholds income tax.
export interface PayPeriodSupplementalWithholding {
  run_purpose: PayRunPurpose;
  method_choice: boolean;
  resolution: {
    method: SupplementalWithholdingMethod;
    source: string;
    source_label: string;
    since?: string | null;
    reason?: string | null;
    set_by?: string | null;
    set_at?: string | null;
  };
  flat_rate?: string | null;
  editable: boolean;
  guam_confirmation: { confirmed: boolean; message: string };
}

export interface PayrollItemSupplementalWithholding {
  method_used: 'flat_rate' | 'aggregate' | 'tips_combined' | 'standalone' | 'exempt' | 'regular_combined' | 'mandatory_only' | 'zero_wages';
  requested_method: string;
  warning?: string | null;
  withholding: string;
  mandatory_withholding: string;
  lines: string[];
  correction_entry?: boolean;
}

// CPR-71: Payroll correction lifecycle
export type CorrectionStatus = 'voided' | 'correction';

export interface PayPeriodCorrectionEvent {
  id: number;
  action_type: 'void_initiated' | 'correction_run_created' | 'correction_run_committed' | 'correction_run_deleted';
  pay_period_id: number;
  resulting_pay_period_id?: number | null;
  actor_id?: number | null;
  actor_name?: string | null;
  reason: string;
  financial_snapshot: {
    gross_pay?: number;
    net_pay?: number;
    employee_count?: number;
    total_withholding?: number;
    total_social_security?: number;
    total_medicare?: number;
    total_employer_ss?: number;
    total_employer_medicare?: number;
  };
  metadata?: Record<string, unknown>;
  created_at: string;
}

export interface PayDateCorrection {
  id: number;
  old_pay_date?: string | null;
  new_pay_date?: string | null;
  reason?: string | null;
  payroll_items_updated?: number | null;
  non_employee_checks_updated?: number | null;
  corrected_at: string;
  corrected_by_name?: string | null;
}

export interface SourceAccountingReceiptState {
  verification_error?: string | null;
  id: number;
  event_id: string;
  status: 'pending' | 'error' | 'confirmed';
  queued_at: string | null;
  confirmed_at: string | null;
  error: string | null;
  can_retry: boolean;
}

export type TimeTrackingExclusionCategory = 'needs_action' | 'not_paid_by_decision' | 'next_payroll' | 'payment_evidence_pending';
export type TimeTrackingExclusionCounts = Partial<Record<TimeTrackingExclusionCategory, number>>;

export interface AirePayrollRecord {
  id: number;
  source_name: string;
  source_active: boolean;
  external_batch_id: string;
  external_batch_checksum: string;
  contract_version: string;
  source_cutoff_at: string;
  applied_at?: string | null;
  reconciled_at?: string | null;
  reconciliation_note?: string | null;
  reconciliation_exceptions?: Array<{
    employee_name: string;
    aire_regular_hours: string;
    cornerstone_regular_hours: string;
    aire_overtime_hours: string;
    cornerstone_overtime_hours: string;
    total_difference_hours: string;
  }>;
  correction_dispositions?: Array<{
    verification_status?: 'verified' | 'needs_review';
    verification_error?: string | null;
    id: number;
    source_user_id: string;
    source_time_entry_id: string;
    line_key: string;
    total_hours: number;
    regular_hours: number;
    overtime_hours: number;
    original_pay_period_id: number;
    original_payroll_item_id: number;
    corrective_pay_period_id: number;
    corrective_payroll_item_id: number;
    accounting_only: true;
    source_receipt?: SourceAccountingReceiptState | null;
  }>;
  payable_line_status?: {
    line_count: number;
    total_hours: number;
    regular_hours: number;
    overtime_hours: number;
    in_payroll: AirePayableLineStatusBucket;
    payment_pending: AirePayableLineStatusBucket;
    paid: AirePayableLineStatusBucket;
    needs_attention: AirePayableLineStatusBucket;
    /** Lines from runs added before line-level payment receipts existed; payment is on that run's checks. */
    recorded_before_line_tracking?: AirePayableLineStatusBucket;
    accounting_corrections?: AirePayableLineStatusBucket;
    held: {
      entry_count: number;
      total_hours: number;
      by_category?: Partial<Record<TimeTrackingExclusionCategory, { entry_count: number; total_hours: number }>>;
      actionable_entry_count?: number;
    };
    synchronization: {
      pending_event_count: number;
      failed_event_count: number;
      last_confirmed_at?: string | null;
    };
  };
  source_processing_status?: string | null;
  source_processing_synced_at?: string | null;
}

export interface AirePayableLineStatusBucket {
  line_count: number;
  total_hours: number;
  regular_hours: number;
  overtime_hours: number;
}

export type AirePayrollCutoffState =
  | 'manual'
  | 'unpublished'
  | 'publishing'
  | 'publication_failed'
  | 'schedule_changed'
  | 'scheduled'
  | 'upcoming'
  | 'due'
  | 'cutoff_due'
  | 'finalized'
  | 'batch_verifying'
  | 'batch_verification_failed'
  | 'batch_rejected'
  | 'batch_verified';

export interface AireCutoffOverride {
  override_id: string;
  action: 'lock_now' | 'change' | 'reset' | 'reopen';
  reason: string;
  set_at: string;
  set_by_name: string | null;
  requested_via: 'cornerstone_payroll' | 'aire_services';
  previous_cutoff_at: string;
  cutoff_at?: string;
}

/** State-only availability; the operator's permission is checked separately. */
export interface AireCutoffControl {
  available: boolean;
  lock_now_available: boolean;
  reset_available: boolean;
  earliest_at: string;
  latest_at: string;
  lock_now_available_at: string;
  unavailable_reason: string | null;
}

/** One reopen of a lock time tracking already finalized. pending: AIRE hasn't confirmed it yet. */
export interface AireLockReopenEntry {
  override_id: string;
  state: 'applied' | 'pending' | 'refused' | 'blocked';
  reason: string;
  set_by_name: string | null;
  set_at: string;
  cutoff_at: string;
  previous_cutoff_at: string;
  superseded_payroll_batch_id: string | null;
  /** Why AIRE refused this reopen; set only when state is refused. */
  refused_message?: string | null;
  /** Why a reopen that may have reached AIRE will never be sent again; set only when state is blocked. */
  blocked_message?: string | null;
}

export interface AireLockReopen {
  available: boolean;
  unavailable_reason: string | null;
  /** Time tracking has locked this period and Payroll verified the hours. */
  locked: boolean;
  payroll_batch_id: string | null;
  earliest_at: string;
  latest_at: string;
  used: number;
  max: number;
  refused_message: string | null;
  /** Newest first. */
  history: AireLockReopenEntry[];
}

/** A newer lock time Cornerstone published that AIRE hasn't applied: still on its way, or refused. */
export interface AireCutoffDelivery {
  /** expired: it was first delivered after its time had passed, so AIRE couldn't apply it. */
  state: 'pending' | 'rejected' | 'expired';
  schedule_version: number;
  cutoff_at: string;
  cutoff_source: 'policy' | 'override';
  action: 'lock_now' | 'change' | null;
  error: string | null;
  last_delivery_attempt_at: string | null;
}

/** Who changed the lock AIRE is running on. */
export interface AireAppliedCutoffOverride {
  action: 'lock_now' | 'change' | 'reopen';
  reason: string;
  set_by_name: string | null;
  requested_via: 'cornerstone_payroll' | 'aire_services' | null;
  policy_cutoff_at: string | null;
}

export interface AirePayrollCalendarState {
  /** The lock time AIRE has confirmed. Until a newer change is confirmed, this is the one in effect. */
  applied_cutoff_at?: string | null;
  applied_cutoff_override?: AireAppliedCutoffOverride | null;
  cutoff_delivery?: AireCutoffDelivery | null;
  cutoff_source?: 'policy' | 'override';
  policy_cutoff_at?: string | null;
  cutoff_override?: AireCutoffOverride | null;
  cutoff_history?: AireCutoffOverride[];
  cutoff_control?: AireCutoffControl;
  lock_reopen?: AireLockReopen;
  connected_payroll?: { mode: 'enabled' | 'paused'; enabled: boolean; message: string | null };
  enabled: boolean;
  source_id: number;
  source_name: string;
  source_capabilities?: string[];
  eligible: boolean;
  eligibility_error?: string | null;
  eligibility_code?:
    | 'unsupported_run'
    | 'pay_schedule_not_effective'
    | 'pay_schedule_confirmation_required'
    | 'cutoff_rule_invalid'
    | 'workweek_confirmation_required'
    | 'period_dates_invalid'
    | 'pay_date_invalid'
    | 'cutoff_passed'
    | null;
  external_pay_period_id?: string | null;
  cutoff_at?: string | null;
  lock_mode?: 'manual' | 'scheduled';
  cutoff_enforcement_starts_on?: string | null;
  next_scheduled_cutoff_at?: string | null;
  next_scheduled_cutoff_status?: 'available' | 'unavailable';
  next_scheduled_cutoff_refreshed_at?: string | null;
  cutoff_state: AirePayrollCutoffState;
  needs_revision: boolean;
  can_publish: boolean;
  can_retry: boolean;
  publication?: {
    id: number;
    schedule_version: number;
    publication_id: string;
    delivery_status: 'pending' | 'failed' | 'delivered';
    delivery_attempts: number;
    delivered_at?: string | null;
    last_delivery_attempt_at?: string | null;
    next_delivery_attempt_at?: string | null;
    last_response_status?: number | null;
    last_error?: string | null;
    source_state?: Record<string, unknown>;
  } | null;
  finalized_batch?: {
    event_id: string;
    verification_status: 'pending' | 'failed' | 'rejected' | 'verified';
    verification_attempts: number;
    occurred_at: string;
    verified_at?: string | null;
    last_error?: string | null;
    payroll_batch_id: string;
    payroll_batch_checksum: string;
    finalized_at?: string | null;
    summary?: Record<string, number>;
    issues?: Record<string, number>;
  } | null;
}

export interface AirePayrollCockpitMapping {
  status: 'mapped' | 'unmapped' | 'inactive' | 'not_required';
  employee_id?: number;
  employee_name?: string;
  suggestions?: Array<{
    employee_id: number;
    employee_name: string;
    email?: string | null;
    basis: 'same_email_and_name' | 'same_email' | 'same_name';
  }>;
}

export interface AirePayrollEmployeeOption {
  employee_id: number;
  employee_name: string;
  email?: string | null;
  employment_type: string;
}

export interface AirePayrollCockpitEmployee {
  id: string;
  payroll_integration_id?: string | null;
  first_name?: string;
  last_name?: string;
  full_name: string;
  email?: string;
  active: boolean;
  role?: string;
  time_tracking_enabled?: boolean;
  approval_groups?: Array<{ key: string; label: string }>;
  time_categories?: Array<{ id: string; key?: string | null; name: string }>;
  cornerstone: AirePayrollCockpitMapping;
}

export interface AirePayrollCockpitPeriod {
  external_pay_period_id: string;
  start_date: string;
  end_date: string;
  pay_date: string;
  cutoff_at: string;
  time_zone: string;
  cutoff_days_before: number;
  version: number;
  schedule_version: number;
  publication_id: string;
  status: 'scheduled' | 'failed' | 'finalized';
  lock_mode?: 'manual' | 'scheduled';
  cutoff_enforcement_starts_on?: string;
  next_scheduled_cutoff_at?: string | null;
  cutoff_state: 'manual' | 'upcoming' | 'due' | 'attention_required' | 'finalized';
  payroll_batch_id?: string;
  finalized_at?: string;
  finalization_attempts?: number;
  last_finalization_error?: string;
  /** The earlier reopened period this one waits for before it can lock. */
  waiting_on_reopen?: { external_pay_period_id: string; start_date: string; end_date: string; message: string } | null;
}

export interface AirePayrollReadiness {
  total_entries: number;
  total_hours: number;
  eligible_entries: number;
  eligible_hours: number;
  held_entries?: number;
  held_hours?: number;
  payment_attested_pending_evidence_entries?: number;
  payment_attested_pending_evidence_hours?: number;
  pending_approvals: number;
  denied_entries: number;
  missing_punches: number;
  pending_overtime: number;
  missing_categories?: number;
  lifecycle_counts: Record<string, number>;
}

export interface AirePayrollTimeEntry {
  id: string;
  created_at?: string;
  version: number;
  work_date: string;
  start_time?: string | null;
  end_time?: string | null;
  clock_in_at?: string | null;
  clock_out_at?: string | null;
  hours: number;
  break_minutes: number;
  breaks?: Array<{ id: string; start_time: string; end_time?: string | null; duration_minutes?: number; active: boolean }>;
  category?: { id: string; key?: string | null; name: string } | null;
  available_time_categories?: Array<{ id: string; key?: string | null; name: string }>;
  capture: { entry_method?: string | null; clock_source?: string | null; ordinary: boolean; admin_override: boolean };
  state: {
    status: string;
    missing_punch: boolean;
    approval_status: string;
    overtime_status: string;
    payable_now: boolean;
    payroll_disposition?: string | null;
    payroll_exclusion_reasons?: string[];
    included_hours?: number;
  };
  // auto_approved: AIRE's "Auto-approve ordinary shifts" approved it at clock-out; no person did.
  approval?: { actor?: { payroll_integration_id?: string; name: string } | null; auto_approved?: boolean; occurred_at?: string | null; note?: string | null };
  overtime_approval?: { actor?: { payroll_integration_id?: string; name: string } | null; occurred_at?: string | null; note?: string | null };
  employee: {
    id?: string | null;
    payroll_integration_id?: string | null;
    name?: string | null;
    cornerstone: AirePayrollCockpitMapping;
  };
  description?: string | null;
  lifecycle?: {
    status: string;
    label: string;
    payment_method?: string;
    payment_reference?: string;
    occurred_at?: string;
    settlements?: Array<Record<string, unknown>>;
  } | null;
}

export interface AirePayrollCarryover {
  source_time_entry_id: string;
  display_name: string;
  original_work_date: string;
  exclusion_reason: string;
  held_total_hours: number;
  current_total_hours?: number | null;
  status: string;
  latest_excluded_batch_id: string;
}

export interface AirePayrollBatch {
  id: string;
  checksum: string;
  schema_version: string;
  finalized_at?: string;
  summary?: Record<string, number>;
  issues?: Record<string, number>;
  processing?: Record<string, unknown> | null;
}

export interface AirePayrollCockpitOverview {
  payroll_period: AirePayrollCockpitPeriod;
  readiness: AirePayrollReadiness;
  finalized_batch?: AirePayrollBatch | null;
  processing_history: Array<{
    event_id: string;
    status: string;
    occurred_at: string;
    external_system?: string;
    external_pay_period_id?: string;
  }>;
  entry_processing_history?: Array<{
    event_id: string;
    status: string;
    occurred_at: string;
    external_system?: string;
    external_payroll_item_id?: string;
    source_time_entry_id: string;
    source_line_key?: string;
    // AIRE serializes exact decimal hours as a string.
    total_hours?: string;
    payment_method?: string;
    payment_reference?: string;
  }>;
  carryovers: Record<string, number>;
  employees: AirePayrollCockpitEmployee[];
  employee_pagination: AirePayrollPagination;
  payroll_employee_options: AirePayrollEmployeeOption[];
  command_access: {
    can_read: boolean;
    can_command: boolean;
    can_manage_mappings: boolean;
    can_manage_manual_allocations?: boolean;
    delegation_configured: boolean;
    account_link_configured?: boolean;
    legacy_delegation_configured?: boolean;
  };
  routing_options: AirePayrollRoutingOption[];
}

export interface AirePayrollManualReviewAdjustment {
  source_time_entry_id: string;
  source_kind: 'current' | 'carryover' | 'correction';
  source_time_entry_version?: number;
  original_work_date: string;
  category?: { id?: string | number; key?: string | null; name?: string | null } | null;
  total_hours: number;
  regular_hours: number;
  overtime_hours: number;
}

export interface AirePayrollManualReviewEmployee {
  source_user_id: string;
  source_user_uuid?: string | null;
  display_name: string;
  email?: string | null;
  total_hours: number;
  regular_hours: number;
  overtime_hours: number;
  adjustments: AirePayrollManualReviewAdjustment[];
  cornerstone: AirePayrollCockpitMapping;
}

export interface AirePayrollManualReviewExclusion {
  source_time_entry_id: string;
  source_user_id: string;
  source_user_uuid?: string | null;
  display_name: string;
  original_work_date: string;
  category?: { id?: string | number; key?: string | null; name?: string | null } | null;
  reason: string;
  exclusion_category?: TimeTrackingExclusionCategory;
  held_total_hours: number;
  held_regular_hours?: number;
  held_overtime_hours?: number;
  cornerstone: AirePayrollCockpitMapping;
}

export interface AirePayrollManualReview {
  start_date: string;
  end_date: string;
  generated_at: string;
  source_available?: boolean;
  source_error?: string;
  command_access?: { can_manage_manual_allocations: boolean; delegation_configured?: boolean };
  payment_attestations?: Array<{
    id: number; source_time_entry_id: string; source_user_uuid: string; hours: number;
    original_work_date: string; status: string; attested_at: string; source_changed: boolean;
    evidence_needed: string;
  }>;
  cornerstone_manual_allocations?: AireManualAllocation[];
  historical_classification_reviews?: Array<{
    id: number; employee_name: string; source_entry_count: number; check_number: string;
    source_regular_hours: number; source_overtime_hours: number;
    payroll_regular_hours: number; payroll_overtime_hours: number;
    gross_wage_difference: number; status: string; note: string;
  }>;
  employees: AirePayrollManualReviewEmployee[];
  exclusions: AirePayrollManualReviewExclusion[];
  issues: {
    missing_category_count: number;
    negative_adjustment_count: number;
    pending_approval_count: number;
    denied_approval_count: number;
    open_clock_count: number;
    pending_overtime_count: number;
    denied_overtime_count: number;
  } | null;
  summary: {
    employee_count: number;
    adjustment_count: number;
    total_hours: number;
    regular_hours: number;
    overtime_hours: number;
    current_count: number;
    carryover_count: number;
    correction_count: number;
    exclusion_count: number;
  } | null;
}

export interface AireManualAllocation {
  id: number;
  pay_period_id?: number;
  payroll_item_id?: number;
  employee_id?: number;
  employee_name: string;
  source_user_uuid?: string;
  source_time_entry_id: string;
  source_time_entry_version?: number;
  original_work_date: string;
  regular_hours: number;
  overtime_hours: number;
  status: string;
  payment_cancellation_pending?: boolean;
  payment_issue_pending?: boolean;
  payment_resolution_pending?: boolean;
  source_payment_attestation_id?: string;
  payroll_item_check_status?: string;
  payment_method?: string;
  remote_allocation_id?: string;
  last_sync_error?: string;
  last_synced_at?: string;
  payment_evidence?: {
    reference: string;
    effective_on: string;
    provenance: 'aire_issued_receipt';
  };
}

export interface AireManualAllocationInput {
  payroll_item_id: number;
  source_time_entry_id: string;
  source_time_entry_version: number;
  source_user_uuid: string;
  original_work_date: string;
  regular_hours: string;
  overtime_hours: string;
  note: string;
}

export interface AirePayrollRoutingOption {
  external_pay_period_id: string;
  pay_period_id: number;
  start_date: string;
  end_date: string;
  pay_date: string;
}

export interface AirePayrollPagination {
  current_page: number;
  per_page: number;
  total_count: number;
  total_pages: number;
  truncated: boolean;
}

export interface AirePayrollTimeEntriesResponse {
  payroll_period: AirePayrollCockpitPeriod;
  time_entries: AirePayrollTimeEntry[];
  pagination: AirePayrollPagination;
}

export interface AirePayrollLeaveException {
  id: string;
  employee: { payroll_integration_id?: string; name: string; cornerstone: AirePayrollCockpitMapping };
  leave_type: string;
  start_date: string;
  end_date: string;
  total_days: number;
  status: string;
  reason?: string | null;
  created_at: string;
}

export interface AirePayrollExceptionsResponse {
  payroll_period: AirePayrollCockpitPeriod;
  time_exceptions: AirePayrollTimeEntry[];
  time_exception_pagination: AirePayrollPagination;
  leave_exceptions: AirePayrollLeaveException[];
  leave_exception_pagination: AirePayrollPagination;
  carryovers: {
    items?: AirePayrollCarryover[];
    summary?: Record<string, number>;
    truncated?: boolean;
  };
}

export interface AirePayrollSettlementCaseEvent {
  event_id: string;
  event_type: string;
  from_status?: string | null;
  to_status?: string | null;
  occurred_at: string;
  actor?: { payroll_integration_id?: string; name: string } | null;
  metadata?: Record<string, unknown>;
}

export interface AirePayrollSettlementCase {
  id: string;
  version: number;
  source_time_entry_version: number;
  status: 'open' | 'scheduled' | 'in_payroll' | 'settled' | 'not_payable' | 'superseded';
  source_time_entry_id: string;
  employee: {
    payroll_integration_id?: string | null;
    name: string;
    email?: string | null;
    cornerstone: AirePayrollCockpitMapping;
  };
  time: {
    original_work_date: string;
    held_total_hours: number;
    current_total_hours?: number | null;
    category?: { id: string; key: string; name: string } | null;
    approval_status?: string | null;
    entry_status?: string | null;
  };
  origin: {
    reason: string;
    payroll_batch_id: string;
    payroll_period_id?: string | null;
    excluded_at: string;
  };
  routing: {
    destination_kind: 'unassigned' | 'regular' | 'supplemental' | 'not_payable';
    target_external_pay_period_id?: string | null;
    target_pay_date?: string | null;
    owner_role: string;
    assigned_to?: { payroll_integration_id?: string; name: string } | null;
    action_due_on: string;
    note?: string | null;
  };
  included_payroll_batch_id?: string | null;
  processing?: {
    status: string;
    occurred_at: string;
    external_pay_period_id?: string;
    external_payroll_item_id?: string;
    payment_method?: string;
    payment_reference?: string;
  } | null;
  events: AirePayrollSettlementCaseEvent[];
}

export interface AirePayrollSettlementCasesResponse {
  settlement_cases: AirePayrollSettlementCase[];
  pagination: AirePayrollPagination;
  summary: {
    open: number;
    scheduled: number;
    in_payroll: number;
    settled: number;
    attention_due: number;
  };
}

export interface AirePayrollCommandResponse {
  time_entry?: AirePayrollTimeEntry;
  settlement_case?: AirePayrollSettlementCase;
  payroll_period?: AirePayrollCockpitPeriod;
  result?: { status: string; payroll_batch_id?: string };
  command?: { replayed?: boolean };
  command_result?: Record<string, unknown>;
}

/** A new hire whose required documents must be verified before approval. */
export interface NewHireDocumentGap {
  employee_id: number;
  employee_name: string;
  missing: string[];
}

export interface ExpectedEntries {
  fields: { id: number; employee_id: number; employee_wage_rate_id: number | null; wage_rate?: string; wage_rate_label?: string; saved_wage_rate_hours?: PayrollItemWageRateHours[]; label: string; help_text?: string; kind: 'owner_pay' | 'extra_hours'; required: boolean; allow_none: boolean; availability_error?: string; inline_save_error?: string; source_revision?: number; status: 'filled' | 'missing' | 'none' | 'excluded'; value: string; note?: string; /** The client said they'd send this later: "Waiting for Avery Sample's hours". */ waiting_label?: string | null }[];
  /** salaried: paid a salary on the period's end date. usual_pay: "Add their usual pay" is offered (fixed salary, nothing blocking). can_enter_pay: false when they weren't on payroll for these dates. */
  missing_regulars: { employee_id: number; label: string; resolved: boolean; excluded?: boolean; awaiting_hours?: boolean; note?: string; salaried?: boolean; usual_pay?: boolean; can_enter_pay?: boolean; pay_note?: string | null }[];
  outstanding: string[];
  /** "23 of 25 people are in this payroll": people with hours or pay, against them plus everyone still missing or owed an entry. */
  people?: { in_run: number; expected: number; owed?: string[]; no_hours_or_pay?: string[] } | null;
  /** Recent add-backs and what came back, kept until hours are in and nothing is left to enter. */
  added_back?: (AddBackResult & { hours_entered: boolean; no_hours?: boolean })[];
}

export interface AddBackAmount { key?: string; kind: 'loan' | 'scheduled_loan' | 'tips' | 'bonus' | 'component' | 'period_pay'; label: string; amount: string }

/** What came back from the import when staff added someone back to a run. */
export interface AddBackResult {
  employee_id: number;
  employee_name: string;
  import_id?: number;
  restored: AddBackAmount[];
  /** enter_by_hand: the reason asks staff to enter the amount themselves. */
  not_restored: (AddBackAmount & { reason: string; enter_by_hand?: boolean })[];
}

export interface ReadinessExcludedEmployee {
  employee_id: number;
  name: string;
  employment_type?: string;
  reason: string;
  missing_keys: string[];
  missing_labels?: string[];
  status?: string;
}

export interface StaleCalculationEmployee {
  payroll_item_id: number;
  employee_id: number;
  name: string;
  reason: string;
}

export interface UnverifiedEmployeeChange {
  id: number;
  updated_at: string;
  employee_id: number;
  employee_name: string;
  event_kind: string;
  status: 'pending_verification' | 'returned_to_client' | string;
  effective_on?: string | null;
  summary: string;
}

export interface PayRunWorksheetDraftPayloadEntry {
  hours?: { regular?: number; overtime?: number; wage_rates?: PayrollItemWageRateHours[] };
  salary_override?: number;
  bonus?: number;
  tips?: { amount: number; pool: string };
  tips_paid_out?: number;
  loan_deduction?: number;
  named_loan_payments?: Record<string, { mode: 'default' | 'override'; amount?: number | null }>;
  payroll_field_inputs?: Record<string, { mode: 'default' | 'override'; amount?: number | null; replace_request?: boolean }>;
}

export interface PayRunWorksheetDraftPayload {
  employees: Record<string, PayRunWorksheetDraftPayloadEntry>;
  additional_employee_ids: number[];
}

export interface PayRunWorksheetDraft {
  payload: PayRunWorksheetDraftPayload;
  lock_version: number;
  pending: boolean;
  updated_by_name: string | null;
  updated_at: string | null;
  base_calculation_fingerprint: string | null;
}

export interface PayRunWorksheetDraftState {
  worksheet_revision: number;
  worksheet_draft_enabled: boolean;
  worksheet_draft: PayRunWorksheetDraft | null;
}

/** PayrollRunTotals on the server. Money is a string with two decimals. */
export interface ClientPayrollTotals {
  paycheck_count: number;
  gross_pay: string;
  non_taxable_pay: string;
  employee_taxes: string;
  other_employee_deductions: string;
  loan_repayments: string;
  tips_paid_out: string;
  net_pay: string;
  check_count: number;
  check_disbursement_total: string;
  direct_deposit_count: number;
  direct_deposit_disbursement_total: string;
  non_disbursed_adjustment: string;
  employer_taxes: string;
  employer_contributions: string;
  total_payroll_cost: string;
  no_pay_count: number;
  reported_tips: string;
  tips_in_checks: string;
}

export interface PayPeriod {
  // The schedule's nominal payday and why the payday rule moved it, when
  // staff created or edited the period after the rule existed.
  scheduled_pay_date?: string | null;
  pay_date_shift_reason?: string | null;
  // B-06 saved worksheet draft; absent from list payloads.
  worksheet_revision?: number;
  worksheet_draft_enabled?: boolean;
  worksheet_draft?: PayRunWorksheetDraft | null;
  hours_sources?: import('@/services/hours-source-choice').HoursSources | null;
  native_hours_preview_available?: boolean;
  native_time_pay_available?: boolean;
  rollback_review_required?: boolean;
  rollback_review_id?: string | null;
  can_retry_payroll_job?: boolean;
  admin_rollback?: boolean;
  check_number_summary?: { next_check_number: number; last_used_check_number: number | null; can_change: boolean; reused_check_numbers?: ReusedCheckNumber[] } | null;
  ineligible_workers?: { resolution?: string; employee_id: number; reason: string; status: string; effective_date: string | null }[];
  expected_entries?: ExpectedEntries;
  new_hire_document_gaps?: NewHireDocumentGap[];
  readiness_excluded_employees?: ReadinessExcludedEmployee[];
  stale_calculation_employees?: StaleCalculationEmployee[];
  pay_changes_after_period?: (PayrollRateChange & { employee_id: number; employee_name: string })[];
  unverified_employee_changes?: UnverifiedEmployeeChange[];
  client_files?: { period_id: number; revision: number; submission_id: number; submitted_at: string; status: string; blocks_calculation: boolean } | null;
  /** People whose raise is on the client's files and still waits for a yes or no. Empty once committed. */
  client_raises_waiting?: { employee_id: number; period_id: number }[];
  prior_provider_history_available?: boolean;
  /** Initial roster defaults; explicit operator selections remain authoritative. */
  default_employee_ids?: number[];
  id: number;
  company_id?: number;
  start_date: string;
  end_date: string;
  pay_date: string;
  status: PayPeriodStatus;
  parallel_run?: boolean;
  test_workspace_role?: 'baseline' | 'practice' | null;
  test_workspace_source_pay_period_id?: number | null;
  promotion_source_pay_period_id?: number | null;
  promotion_payment_disposition?: 'record_only' | 'process_in_cornerstone' | null;
  promoted_payment_prepared_at?: string | null;
  promoted_payment_prepared_by_id?: number | null;
  training_baseline_locked?: boolean;
  run_purpose: PayRunPurpose;
  late_hours_origin_pay_period_id?: number | null;
  includes_base_salary: boolean;
  includes_recurring_items: boolean;
  run_purpose_source?: 'operator_selected' | 'system_correction' | 'production_migration' | 'legacy_system_default';
  company_pay_schedule_id?: number | null;
  company_workweek_id?: number | null;
  compliance_warnings?: string[];
  wage_warnings?: PayrollWageWarning[] | null;
  supplemental_withholding?: PayPeriodSupplementalWithholding | null;
  compensation_warnings?: string[];
  annual_fica_review_note?: string | null;
  annual_fica_review_path?: string | null;
  annual_fica_review?: {
    employee_count: number;
    entries: { employee_name: string; note: string }[];
  } | null;
  confirmed_workweek_adoption?: {
    available: boolean;
    workweek?: {
      id: number;
      starts_on_weekday: number;
      starts_at_minutes: number;
      timezone: string;
      effective_on: string;
      confirmed_at?: string | null;
    } | null;
  };
  excluded_employee_ids?: number[];
  excluded_employees?: { employee_id: number; name: string; reason: string | null }[];
  notes?: string;
  period_description?: string;
  payroll_intake_source_types?: string[];
  payroll_intake_adapters?: import('@/services/api').PayrollIntakeDescriptor[];
  intake_stale_at?: string | null;
  intake_stale_reason?: string | null;
  intake_stale_session_id?: number | null;
  client_file_link_error?: string | null;
  /** lock_version: bumped on every change to the request, including a replaced file; finalize sends it back. */
  outstanding_file_requests?: { id: number; title: string; status: string; status_label: string; lock_version?: number }[];
  client_payroll_approval_required?: boolean;
  can_record_client_approval?: boolean;
  can_override_client_approval?: boolean;
  payroll_review?: PayrollReviewPackage | null;
  can_decide_payroll_review?: boolean;
  /** Shared, but the firm must act before the client's approval is accepted (no Approve). */
  waiting_on_firm?: boolean;
  can_take_back_change_request?: boolean;
  payroll_review_history?: PayrollReviewPackage[];
  /** Client pay period page: the run's totals from the server (the commit receipt's numbers). */
  totals?: ClientPayrollTotals | null;
  /** Client pay period page: a finished payroll offers its official payroll register. */
  can_download_payroll?: boolean;
  last_preview_download?: { revision: number; downloaded_at: string } | null;
  time_tracking?: {
    connected_payroll?: { mode: 'enabled' | 'paused'; enabled: boolean; message: string | null };
    active_source_types: string[];
    active_source_capabilities?: string[];
    aire_calendar?: AirePayrollCalendarState | null;
    linked_aire_records: AirePayrollRecord[];
    linked_source_records?: AirePayrollRecord[];
  };
  created_by_id?: number;
  approved_by_id?: number;
  calculated_at?: string | null;
  calculated_by_id?: number | null;
  approved_at?: string | null;
  unapproved_at?: string | null;
  unapproved_by_id?: number | null;
  committed_by_id?: number | null;
  committed_at?: string;
  processed_at?: string | null;
  processed_by_name?: string | null;
  created_at?: string;
  updated_at?: string;
  lifecycle?: {
    created?: PayPeriodLifecycleEvent;
    calculated?: PayPeriodLifecycleEvent;
    approved?: PayPeriodLifecycleEvent;
    unapproved?: PayPeriodLifecycleEvent;
    committed?: PayPeriodLifecycleEvent;
  };
  pay_date_corrections?: PayDateCorrection[];
  // CPR-71: correction lifecycle fields
  source_correction_required?: boolean;
  correction_status?: CorrectionStatus | null;
  voided_at?: string | null;
  voided_by_id?: number | null;
  voided_by_name?: string | null;
  void_reason?: string | null;
  source_pay_period_id?: number | null;
  superseded_by_id?: number | null;
  can_void?: boolean;
  can_create_correction_run?: boolean;
  can_delete_draft_correction_run?: boolean;
  // Per-employee corrective paycheck (off-cycle supplemental period)
  cycle?: 'regular' | 'supplemental';
  corrects_pay_period_id?: number | null;
  can_issue_corrective_paycheck?: boolean;
  supplemental_pay_periods_count?: number;
  // Computed/included
  employee_count?: number;
  payroll_items_count?: number;
  total_gross?: number;
  total_net?: number;
  // Nested payroll items (when requested)
  payroll_items?: PayrollItem[];
}

export interface PayrollReviewPackage {
  id: number;
  revision: number;
  schema_version: string;
  calculation_checksum: string;
  checksum_short: string;
  status: 'pending' | 'approved' | 'superseded' | 'changes_requested';
  published_at?: string | null;
  superseded_at?: string | null;
  supersession_reason?: string | null;
  changes_requested_at?: string | null;
  changes_requested_by_name?: string | null;
  change_request_note?: string | null;
  /** The client asked and nobody took it back (PayrollReviewPackage#change_request_open?). */
  change_request_open?: boolean;
  change_request_withdrawn_at?: string | null;
  change_request_withdrawn_by_name?: string | null;
  source_manifest?: Record<string, unknown>;
  generated_at: string;
  generated_by_name?: string | null;
  approved_at?: string | null;
  approved_by_id?: number | null;
  approved_by_name?: string | null;
  approval_recorded_by_name?: string | null;
  approval_method?: 'client_portal' | 'email_attestation' | 'cornerstone_override' | null;
  override_reason?: string | null;
  self_override?: boolean;
  approval_notes?: string | null;
  approval_evidence_reference?: string | null;
  acknowledgement: string;
  notification_queued?: boolean | null;
  notification_status?: 'queued' | 'sent' | 'not_sent' | null;
}

export type PayrollReviewApproval = Pick<PayrollReviewPackage, 'status' | 'published_at' | 'approval_method' | 'change_request_open'>;

export type PayrollLiabilityReconciliationStatus =
  | 'not_applicable'
  | 'legacy_unposted'
  | 'posted'
  | 'attention_required'
  | 'reversed';

export interface PayrollLiabilityEntry {
  id: number;
  payroll_item_id?: number | null;
  employee_id?: number | null;
  component_key: string;
  category: string;
  authority: string;
  amount: number;
  pay_component_tax_rule_id?: number | null;
  metadata: Record<string, unknown>;
}

export interface PayrollLiabilityPosting {
  id: number;
  posting_type: 'commit' | 'historical_backfill' | 'replacement' | 'reversal';
  source_posting_id?: number | null;
  liability_date: string;
  posted_at: string;
  posted_by_id?: number | null;
  posted_by_name?: string | null;
  reason?: string | null;
  idempotency_key: string;
  metadata: Record<string, unknown>;
  net_amount: number;
  entries: PayrollLiabilityEntry[];
}

export interface PayrollLiabilityUnclassifiedComponent {
  payroll_item_id: number;
  employee_id: number;
  source: 'custom_deduction' | 'payroll_adjustment';
  label: string;
  amount: number;
  reason: string;
}

export interface PayrollLiabilityReconciliation {
  status: PayrollLiabilityReconciliationStatus;
  pay_period_id: number;
  company_id: number;
  liability_date: string;
  net_liability: number;
  totals_by_category: Record<string, number>;
  totals_by_authority: Record<string, number>;
  postings: PayrollLiabilityPosting[];
  unclassified_components: PayrollLiabilityUnclassifiedComponent[];
  payment_tracking_status: 'tracked_in_liability_center';
  historical_backfill_required: boolean;
}

export interface PayPeriodLifecycleEvent {
  timestamp?: string | null;
  actor_name?: string | null;
  // How many times it happened; timestamp and actor describe the latest.
  count?: number;
}

export interface PayPeriodComparisonMetric {
  current: number;
  previous: number;
  delta: number;
  percent_delta: number | null;
}

export interface PayPeriodComparisonPeriodSummary {
  id: number;
  start_date: string;
  end_date: string;
  pay_date: string;
  status: PayPeriodStatus;
  period_description?: string | null;
}

export interface PayPeriodComparisonEmployeeSnapshot {
  gross_pay: number;
  net_pay: number;
  fit: number;
  social_security: number;
  medicare: number;
  total_deductions: number;
  reported_tips: number;
  tips_paid_out: number;
  loan_deduction: number;
  loan_payment: number;
  hours_worked: number;
  salary_override: number;
}

export interface PayPeriodComparisonFlag {
  key: string;
  message: string;
  severity: 'ok' | 'review' | 'warning';
}

export interface PayPeriodComparisonEmployeeChange {
  employee_id: number;
  employee_name: string;
  department_name?: string | null;
  employment_type?: EmploymentType | string | null;
  salary_type?: 'annual' | 'per_period' | 'variable' | null;
  change_type: 'new' | 'missing' | 'changed';
  flags: PayPeriodComparisonFlag[];
  current: PayPeriodComparisonEmployeeSnapshot | null;
  previous: PayPeriodComparisonEmployeeSnapshot | null;
  deltas: Record<string, PayPeriodComparisonMetric>;
}

export interface PayPeriodComparisonResponse {
  comparison_kind: 'previous_period' | 'training_benchmark' | 'selected_employees';
  current_pay_period: PayPeriodComparisonPeriodSummary;
  previous_pay_period: PayPeriodComparisonPeriodSummary | null;
  summary: Record<string, PayPeriodComparisonMetric>;
  employee_changes: PayPeriodComparisonEmployeeChange[];
  review_flags: {
    status: 'ok' | 'review' | 'warning';
    warning_count: number;
    review_count: number;
    message: string;
  };
  benchmark: {
    mode: 'immutable_snapshot' | 'live_legacy';
    immutable: boolean;
    captured_at?: string;
    source_status?: 'calculated' | 'approved' | 'committed';
    sha256?: string;
  } | null;
}

// ----------------
// Payroll Item (one per employee per pay period)
// ----------------

export type PayrollRateChange = {
  effective_on: string;
  old_rate: string | number | null;
  old_rate_unit?: string;
  label?: string;
} & (
  | { variable_salary: true; rate: null }
  | { variable_salary?: false; rate: string | number; rate_unit?: string }
);

export interface PayrollRateExplanation {
  period_end: string;
  applied_rate: string | number;
  updated_rate?: string | number | null;
  updated_rate_unit?: string | null;
  updated_variable_salary?: boolean;
  rate_unit?: string;
  basis: 'period_end' | 'saved' | 'multiple';
  recalculation_required: boolean;
  next_change?: PayrollRateChange | null;
}

export type ReusedCheckNumber = { payroll_item_id: number; check_number: string };

export interface PayrollItem {
  hours_source_label?: string | null;
  /** Regular and overtime hours came from certified hours; they change on the certified hours grid or after Reset. */
  certified_hours?: boolean;
  /** The worker has certified hours entered on this run (detail view only). */
  certified_hours_entered?: boolean;
  pay_stub_available?: boolean;
  draft_earning_sources?: {
    custom_earnings?: string | null;
    payroll_adjustments?: string | null;
    payroll_adjustments_overridden?: boolean;
  };
  payroll_included?: boolean;
  named_loan_payments?: Record<string, number>;
  id: number;
  pay_period_id?: number;
  employee_id: number;
  employee_first_name?: string | null;
  employee_last_name?: string | null;
  employee_name?: string;
  employment_type: EmploymentType;
  salary_type?: 'annual' | 'per_period' | 'variable' | null;
  contractor_pay_type?: ContractorPayType | null;
  pay_rate: number;
  pay_rate_explanation?: PayrollRateExplanation | null;
  // Hours (for hourly employees)
  hours_worked?: number;
  scheduled_hours?: number;
  overtime_hours?: number;
  holiday_hours?: number;
  pto_hours?: number;
  total_hours?: number;
  timekeeping_source?: 'schedule' | 'import' | 'manual' | 'correction_reference' | 'production_backfill' | null;
  correction_pay_basis_hold?: { reason: string } | null;
  timekeeping_context_snapshot?: Record<string, unknown>;
  // Additional earnings
  reported_tips?: number;
  tips_paid_out?: number;
  cash_tips_reported?: number | null;
  service_charge_wages?: number | null;
  qualified_overtime_compensation?: number | null;
  bonus?: number;
  bonus_source?: 'manual' | 'mosa_revel' | null;
  imported_bonus?: number | null;
  salary_override?: number | null;
  period_pay_evidence?: {
    amount: string;
    employee_id?: number;
    employee_name?: string;
    scope?: string;
    effective_pay_date?: string;
    source: string;
    source_type: string;
    notes?: string | null;
  } | null;
  non_taxable_pay?: number;
  non_taxable_additions_total?: number | string;
  // Calculated pay
  gross_pay?: number;
  net_pay?: number;
  employer_social_security_tax?: number;
  employer_medicare_tax?: number;
  // Tax withholdings
  withholding_tax?: number; // Guam Territorial Income Tax (same as federal)
  social_security_tax?: number;
  medicare_tax?: number;
  additional_medicare_tax?: number | null;
  fit_taxable_wages?: number | null;
  social_security_taxable_wages?: number | null;
  social_security_taxable_tips?: number | null;
  medicare_taxable_wages?: number | null;
  additional_medicare_taxable_wages?: number | null;
  annual_tax_config_id?: number | null;
  tax_rule_snapshot?: Record<string, unknown>;
  retirement_rule_snapshot?: Record<string, unknown>;
  state_withheld?: number | null;
  additional_withholding?: number;
  additional_withholding_override?: number | null;
  withholding_tax_adjustment?: number | null;
  withholding_tax_override?: number | null;
  supplemental_withholding?: PayrollItemSupplementalWithholding | null;
  // Deductions
  retirement_payment?: number;
  roth_retirement_payment?: number;
  loan_payment?: number;
  insurance_payment?: number;
  other_deductions?: number;
  details_error?: string;
  total_deductions?: number;
  custom_deductions?: CustomDeduction[];
  custom_deductions_total?: number;
  payroll_adjustments?: PayrollAdjustment[];
  payroll_field_entries?: PayrollItemFieldEntry[];
  payroll_adjustment_totals?: {
    taxable_additions: number;
    non_taxable_additions: number;
    pre_tax_deductions: number;
    post_tax_deductions: number;
  };
  // Import fields (MoSa)
  tips?: number;
  loan_deduction?: number;
  requested_loan_deduction?: number;
  tip_pool?: 'boh' | 'foh' | 'mixed' | null;
  import_source?: string | null;
  time_tracking_provenance?: {
    source: 'aire_services';
    entry_count: number;
    allocation_count: number;
    total_hours: number;
    carryover_hours: number;
    original_work_dates: string[];
  } | null;
  // Custom/flexible deductions
  custom_columns_data?: Record<string, number>;
  // YTD as the paycheck's statement prints it
  ytd_gross?: number;
  /** Detail only: an earlier paycheck's place in YTD still needs a recorded decision. */
  ytd_review?: { required: boolean; message: string };
  ytd_net?: number;
  ytd_withholding_tax?: number;
  ytd_social_security_tax?: number;
  ytd_medicare_tax?: number;
  ytd_retirement?: number;
  // Custom earnings (e.g., Chief Stipend, Asst Chief Stipend)
  custom_earnings?: { label: string; amount: number }[];
  custom_earnings_total?: number;
  department_id?: number | null;
  department_name?: string | null;
  // Check info
  // CPR-66: Check printing lifecycle
  check_number?: string | null;
  payment_delivery_method?: PaymentDeliveryMethod | null;
  employee_payment_delivery_method?: PaymentDeliveryMethod | null;
  effective_payment_delivery_method?: PaymentDeliveryMethod;
  payment_method_change?: PaymentMethodChangeEligibility;
  earnings_statement_eligible?: boolean;
  payment_confirmation?: DirectDepositItem['payment_confirmation'];
  check_date?: string | null;
  /** The date the check and its stub print: check_date, else the run's pay date. */
  effective_check_date?: string | null;
  /** Client pay period page: how this person is paid this time ("none" when net pay is $0). */
  payment_method?: 'paper_check' | 'direct_deposit' | 'none' | 'correction';
  /** Client pay lines: a paper check that was voided, or replaced by a new check. */
  check_state?: 'voided' | 'replaced' | null;
  /** Client pay period page: tips already paid in cash, and the part paid in this check. */
  tips_paid_in_cash?: number | string;
  tips_in_check?: number | string;
  /** Client pay period page: income tax, Social Security and Medicare taken out, added up by the server. */
  taxes_total?: number | string;
  /** Client pay period page: retirement taken out (traditional and Roth), added up by the server. */
  retirement_total?: number | string;
  check_memo?: string | null;
  check_printed_at?: string | null;
  check_prepared_at?: string | null;
  check_print_count?: number;
  check_status?: 'unprinted' | 'prepared' | 'printed' | 'delivered' | 'voided' | null;
  voided?: boolean;
  voided_at?: string | null;
  void_reason?: string | null;
  reprint_of_check_number?: string | null;
  events?: CheckEvent[];
  // Per-employee corrective paycheck linkage
  correction_for_payroll_item_id?: number | null;
  correction_reason?: string | null;
  created_at?: string;
  updated_at?: string;
  // Included relations
  employee?: Employee;
  wage_rate_hours?: PayrollItemWageRateHours[];
  /** The client's approved paid time off on this paycheck, with the jobs whose worked hours would pay time off again. */
  client_paid_time_off?: { hours: string; jobs: { employee_wage_rate_id: number | null; label: string }[] } | null;
}

// ----------------
// Corrective paycheck (off-cycle supplemental period)
// ----------------

export interface CorrectivePaycheckInputs {
  pay_rate?: number;
  hours_worked?: number;
  overtime_hours?: number;
  holiday_hours?: number;
  pto_hours?: number;
  bonus?: number;
  reported_tips?: number;
  tips_paid_out?: number;
  tip_pool?: 'boh' | 'foh' | 'mixed' | null;
  additional_withholding?: number;
  additional_withholding_override?: number | null;
  withholding_tax_adjustment?: number | null;
  custom_earnings?: { label: string; amount: number }[];
  custom_deductions?: CustomDeduction[];
  custom_columns_data?: Record<string, number>;
  non_taxable_pay?: number;
  /** New amounts for the original paycheck's own saved extra-pay lines, by key. */
  pay_lines?: CorrectivePayLineInput[];
}

export interface CorrectivePayLineInput {
  key: string;
  amount: string;
}

/** A taxable or non-taxable addition the original paycheck saved as its own line. */
export interface CorrectivePayLine {
  key: string;
  label: string;
  kind: 'taxable_addition' | 'non_taxable_addition';
  source: 'payroll_adjustment' | 'payroll_field';
  recorded: number;
  corrected: number;
  /** Two saved lines the app can't tell apart; refused if changed. */
  ambiguous?: boolean;
  /** A percentage of pay: it moves with pay and can't be set here. */
  follows_pay?: boolean;
  /** The line's saved note, to tell two lines with the same name apart. */
  note?: string | null;
  /** Where the line came from, in the payroll register's words ("recurring field", "pay-period adjustment"). */
  origin?: string;
}

/** The corrected paycheck's quarter, when the app shows its Form 941 as filed. */
export interface Form941AmendmentNeeded {
  quarter: string;
  path: string;
}

/** The original payroll's Guam income tax, every active correction counted. */
export interface CorrectionIncomeTaxFigures {
  /** The client makes Guam income tax deposit checks automatically. */
  auto_income_tax_deposits?: boolean;
  /** Guam income tax deposit checks on record for the payroll and its corrections; null when the app made none. */
  income_tax_checks_on_record?: number | null;
  /** Guam income tax withheld for the payroll once this correction is in. */
  income_tax_after_correction?: number | null;
  /** On record minus after: positive when the checks are now too high. */
  income_tax_deposit_difference?: number | null;
}

export interface CorrectivePaycheckSnapshot {
  gross_pay: number;
  withholding_tax: number;
  social_security_tax: number;
  medicare_tax: number;
  employer_social_security_tax: number;
  employer_medicare_tax: number;
  additional_withholding: number;
  retirement_payment: number;
  roth_retirement_payment: number;
  employer_retirement_match: number;
  employer_roth_retirement_match: number;
  total_additions: number;
  total_deductions: number;
  net_pay: number;
  hours_worked: number;
  overtime_hours: number;
  holiday_hours: number;
  pto_hours: number;
  bonus: number;
  reported_tips: number;
  tips_paid_out: number;
  pay_rate: number;
  custom_earnings: { label: string; amount: number }[];
  custom_deductions: CustomDeduction[];
  custom_columns_data: Record<string, number>;
}

export interface CorrectivePaycheckPreview {
  original: CorrectivePaycheckSnapshot;
  recorded?: CorrectivePaycheckSnapshot;
  corrected: CorrectivePaycheckSnapshot;
  deltas: Record<string, number>;
  meta: {
    original_pay_period_id: number;
    original_payroll_item_id: number;
    employee_id: number;
    employee_name: string;
    active_corrective_count?: number;
    earlier_pay_cut_note?: string | null;
    legacy_unposted_employer_component?: Array<{
      payroll_item_id: number;
      component_key: string;
      label: string;
      amount: string;
      reason: string;
      source_posting_ids: number[];
    }>;
    legacy_employer_posting_compatibility?: Array<{
      payroll_item_id: number;
      source_posting_ids: number[];
      evidence_digest: string;
      legacy_insurance_classification: string;
    }>;
    review_digest?: string;
    will_generate_check: boolean;
    is_zero_change: boolean;
    pay_lines?: CorrectivePayLine[];
    /** Guam income tax (table and extra) this correction adds or takes back. */
    income_tax_change?: number;
    /** Set when this correction lowers taxable wages in a quarter whose Form 941 the app shows as filed. */
    form_941_amendment?: Form941AmendmentNeeded | null;
    /** The Guam income tax check issuing this correction makes, counted in the figures; null when none. */
    income_tax_new_check?: number | null;
  } & CorrectionIncomeTaxFigures;
}

// ---------------------------------------------------------------------------
// Replace check (uncashed) — single-check void+reissue or in-place edit when
// the original physical check has not been distributed or has been returned.
// Distinct from CorrectivePaycheck (which cuts a separate supplemental check
// for the delta when the original is already cashed).
// ---------------------------------------------------------------------------
export interface ReplaceCheckSnapshot {
  hours_worked: number;
  overtime_hours: number;
  pay_rate: number;
  bonus: number;
  tips_paid_out: number;
  gross_pay: number;
  withholding_tax: number;
  social_security_tax: number;
  medicare_tax: number;
  net_pay: number;
}

export type ReplaceCheckMode = 'in_place' | 'void_and_reissue';

export interface ReplaceCheckPreview {
  original: ReplaceCheckSnapshot;
  corrected: ReplaceCheckSnapshot;
  mode: ReplaceCheckMode;
  meta: {
    payroll_item_id: number;
    employee_id: number;
    employee_name: string;
    will_assign_new_check_number: boolean;
    original_check_number: string | null;
    is_zero_change: boolean;
  };
}

export interface ReplaceCheckResult {
  payroll_item: {
    id: number;
    check_number: string | null;
    replaced_check_number: string | null;
    voided: boolean;
    gross_pay: number;
    net_pay: number;
    events: Array<{
      id: number;
      event_type: string;
      check_number: string;
      reason: string | null;
      created_at: string;
    }>;
  };
}

export interface SupplementalPayPeriodSummary {
  id: number;
  pay_date: string;
  committed_at: string | null;
  status: PayPeriodStatus;
  cycle: 'supplemental';
  notes: string | null;
  payroll_items: Array<{
    id: number;
    employee_id: number;
    employee_name: string;
    correction_for_payroll_item_id: number | null;
    correction_reason: string | null;
    gross_pay: number;
    withholding_tax: number;
    social_security_tax: number;
    medicare_tax: number;
    net_pay: number;
    check_number: string | null;
    check_status: 'unprinted' | 'printed' | 'delivered' | 'voided' | null;
  }>;
  totals: {
    gross_delta: number;
    fit_delta: number;
    ss_delta: number;
    med_delta: number;
    net_delta: number;
  };
}

export interface PayrollItemWageRateHours {
  source_bucket_key?: string;
  source_lines?: Array<{
    source_time_entry_id: string;
    line_key: string;
    source_time_entry_version?: number;
    source_kind: string;
    original_work_date: string;
    total_hours: number;
    regular_hours: number;
    overtime_hours: number;
  }>;
  employee_wage_rate_id?: number;
  label: string;
  rate: number;
  regular_hours: number;
  overtime_hours: number;
  holiday_hours: number;
  pto_hours: number;
  is_primary?: boolean;
  active?: boolean;
}

// ----------------
// Time Entry
// ----------------

export interface TimeEntry {
  id: number;
  employee_id: number;
  pay_period_id: number;
  date: string;
  regular_hours: number;
  overtime_hours: number;
  holiday_hours: number;
  pto_hours: number;
  notes?: string;
  created_at: string;
  updated_at: string;
}

// ----------------
// Deductions
// ----------------

export type DeductionCategory = 'pre_tax' | 'post_tax';

export interface DeductionType {
  id: number;
  company_id: number;
  name: string;
  category: DeductionCategory;
  default_amount: number;
  is_percentage: boolean;
  created_at: string;
  updated_at: string;
}

export interface EmployeeDeduction {
  id: number;
  employee_id: number;
  deduction_type_id: number;
  amount: number;
  is_percentage: boolean;
  deduction_type?: DeductionType;
}

// ----------------
// Tax Tables
// ----------------

export interface TaxBracket {
  min_income: number;
  max_income: number;
  base_tax: number;
  rate: number;
  threshold: number;
}

export interface TaxTable {
  id: number;
  tax_year: number;
  filing_status: FilingStatus;
  pay_frequency: PayFrequency;
  bracket_data: TaxBracket[];
  ss_rate: number;
  ss_wage_base: number;
  medicare_rate: number;
  additional_medicare_rate: number;
  additional_medicare_threshold: number;
  created_at: string;
  updated_at: string;
}

// ----------------
// API Response Types
// ----------------

export interface PaginationMeta {
  current_page: number;
  total_pages: number;
  total_count: number;
  per_page: number;
  needs_contact_details_count?: number;
  /** Employees page only: how many active people weren't paid in 60 days. */
  not_paid_recently_count?: number;
}

export interface PaginatedResponse<T> {
  data: T[];
  meta: PaginationMeta;
}

export interface ApiError {
  error: string;
  details?: Record<string, string[]>;
}

// ----------------
// Check Printing (CPR-66)
// ----------------

export interface CheckEvent {
  id: number;
  event_type: 'assigned' | 'prepared' | 'printed' | 'delivered' | 'voided' | 'reprinted' | 'batch_downloaded' | 'replaced' | 'renumbered' | 'number_released';
  check_number: string | null;
  reason: string | null;
  user_id: number | null;
  user_name?: string | null;
  ip_address: string | null;
  effective_on: string;
  evidence_type: 'hand_delivery' | 'mail' | 'courier' | 'other' | null;
  evidence_reference: string | null;
  details: Record<string, unknown>;
  created_at: string;
}

export interface PaymentCancellationSync {
  status: 'pending' | 'error' | 'acknowledged';
  pending_count: number;
  acknowledged_count: number;
  oldest_pending_at: string | null;
  errors: string[];
  hours_reserved: boolean;
}

export type BankStopPaymentAnswer = 'requested' | 'destroyed_or_never_left';

export interface CheckNumberRelease {
  number: string;
  reused_path: string | null;
}

export type CheckNumberReleaseReview =
  | { unavailable_reason: string }
  | {
    token: string;
    saved_files: Array<{ id: number; at: string; status: string }>;
    print_history: Array<{ id: string; at: string; who: string; purpose: 'view' | 'print' | 'save' | null }>;
  };

export interface CheckItem {
  number_release_review?: CheckNumberReleaseReview;
  number_release?: CheckNumberRelease;
  check_exposure_recorded?: boolean;
  payroll_included?: boolean;
  payroll_reversed_at?: string | null;
  source_payment_blocker?: string | null;
  // W-F: the code of the pay run's time hold behind source_payment_blocker, or null.
  source_payment_hold_code?: string | null;
  payment_cancellation_sync?: PaymentCancellationSync | null;
  id: number;
  pay_period_id: number;
  employee_id: number;
  employee_name: string;
  aire_linked?: boolean;
  department_id?: number | null;
  department_name?: string | null;
  check_number: string | null;
  net_pay: number;
  gross_pay: number;
  check_status: 'unprinted' | 'prepared' | 'printed' | 'delivered' | 'voided' | null;
  reconciliation_status: 'unprepared' | 'prepared' | 'issued' | 'cleared' | 'replacement_required' | 'voided';
  check_printed_at: string | null;
  check_prepared_at: string | null;
  check_print_count: number;
  voided: boolean;
  voided_at: string | null;
  void_reason: string | null;
  reprint_of_check_number: string | null;
  events: CheckEvent[];
}

export interface PaymentMethodChangeEligibility {
  eligible: boolean;
  mode: 'simple' | 'retire_check' | 'blocked';
  reason: string | null;
  target_method: PaymentDeliveryMethod;
  requires_unpaid_confirmation: boolean;
  requires_check_cancellation: boolean;
  original_check_number: string | null;
}

export interface EarningsStatementItem {
  payment_cancellation_sync?: PaymentCancellationSync | null;
  id: number;
  employee_id: number;
  employee_name: string;
  gross_pay: number;
  total_deductions: number;
  net_pay: number;
  payment_delivery_method: PaymentDeliveryMethod;
  statement_only: boolean;
}

export interface CheckListMeta {
  earnings_statement_count?: number;
  /** Sent only while the payment hold rule is on. */
  hold_rule?: 'on';
  /** This payroll's own payment hold, sent only while the rule is on. A voided check carries none, but reissuing it makes a new one. */
  payment_hold_code?: string;
  statement_only_count?: number;
  total: number;
  direct_deposit_count: number;
  printed: number;
  prepared: number;
  delivered: number;
  unprinted: number;
  voided: number;
  check_stock_type: CheckStockType;
}

export interface DirectDepositItem {
  source_payment_blocker?: string | null;
  // W-F: the code of the pay run's time hold behind source_payment_blocker, or null.
  source_payment_hold_code?: string | null;
  payment_cancellation_sync?: PaymentCancellationSync | null;
  id: number; employee_id: number; employee_name: string; net_pay: number;
  payment_confirmation?: { settled_on: string; bank_reference: string; confirmed_at: string } | null;
}

export interface CheckListResponse {
  earnings_statement_items?: EarningsStatementItem[];
  checks: CheckItem[];
  direct_deposit_items: DirectDepositItem[];
  meta: CheckListMeta;
}

export type CheckPrintSourceType = 'payroll_item' | 'non_employee_check';

export interface CheckPrintQueueItem {
  key: string;
  source_type: CheckPrintSourceType;
  source_id: number;
  check_number: string;
  payee: string;
  amount: number;
  kind: 'employee' | 'non_employee';
  kind_label: string;
  status: 'unprinted' | 'prepared' | 'printed' | 'delivered' | 'paid' | 'voided' | 'pending';
  print_count: number;
  printed_at: string | null;
  prepared_at: string | null;
  eligible: boolean;
  disabled_reason: string | null;
  // W-F: the code of the pay run's time hold behind disabled_reason, or null.
  hold_code?: string | null;
  /** A standalone check's saved version, sent back with a check-number save. */
  version?: string;
}

export interface CheckPrintQueueResponse {
  items: CheckPrintQueueItem[];
  meta: {
    total: number;
    eligible: number;
    unprinted: number;
    prepared: number;
    printed: number;
    voided: number;
    check_stock_type: CheckStockType;
    /** The client's next automatic check number; saving a number at or past it moves it forward, once confirmed. */
    next_check_number: number;
    slot_count: number;
    printer_profile: {
      id: number;
      name: string;
      check_stock_type: CheckStockType;
      lock_version: number;
      updated_at: string;
    } | null;
    /** Sent only while the payment hold rule is on. */
    hold_rule?: 'on';
  };
}

export interface CheckPrintRun {
  id: number;
  pay_period_id: number;
  status: 'generated' | 'prepared' | 'confirmed';
  check_stock_type: CheckStockType;
  printer_profile_id: number | null;
  printer_profile_name: string | null;
  printer_profile_lock_version: number | null;
  calibration_digest: string | null;
  starting_slot: number;
  selected_count: number;
  manifest: Array<{
    key: string;
    source_type: CheckPrintSourceType;
    source_id: number;
    check_number: string;
    payee: string;
    amount: string;
  }>;
  filename: string;
  sha256: string;
  byte_size: number;
  generated_at: string;
  confirmed_at: string | null;
  created_by_id: number | null;
  created_by_name: string | null;
  confirmed_by_id: number | null;
  confirmed_by_name: string | null;
  confirmation_state: 'legacy' | 'prepared' | 'confirmed' | 'outdated';
  confirmation_issue: string | null;
}

export type CheckPrintGenerationStatus = 'queued' | 'processing' | 'ready' | 'failed';
export type CheckPrintGenerationPhase =
  | 'queued'
  | 'validating'
  | 'rendering'
  | 'assembling'
  | 'uploading'
  | 'verifying'
  | 'ready'
  | 'failed';

export interface CheckPrintGeneration {
  id: number;
  pay_period_id: number;
  status: CheckPrintGenerationStatus;
  phase: CheckPrintGenerationPhase;
  completed_items: number;
  total_items: number;
  error_code: string | null;
  error_message: string | null;
  check_print_run_id: number | null;
  created_at: string;
  started_at: string | null;
  completed_at: string | null;
  failed_at: string | null;
}

export type CheckStockType = 'bottom_check' | 'top_check' | 'first_hawaiian_4up';

export interface CheckSettings {
  next_check_number: number;
  check_stock_type: CheckStockType;
  check_offset_x: number;
  check_offset_y: number;
  bank_name: string | null;
  bank_address: string | null;
  check_memo_template: string | null;
  auto_create_fit_check: boolean;
  check_layout_config: Record<string, unknown>;
  active_printer_profile_id: number | null;
  active_printer_profile_name: string | null;
  active_printer_profile_lock_version: number | null;
  /** Where the next check number came from: the highest number in use and the last recorded change. */
  next_check_number_source?: NextCheckNumberSource;
}

export interface NextCheckNumberSource {
  highest_used_check_number: string | null;
  /** The number the next check number must stay above: issued, used or retired (voided, reissued, replaced). */
  highest_blocked_check_number?: string | null;
  highest_used_description: string | null;
  highest_used_link: { path: string; label: string } | null;
  last_change: {
    at: string;
    /** Only for staff who may read audit history. */
    by?: string | null;
    before: number | null;
    after: number | null;
    how: 'set_in_check_printing_setup' | 'confirmed_while_saving_a_check';
    /** Only for staff who may read audit history. */
    reason?: string | null;
  } | null;
}

/** Confirms that saving check numbers may move the next check number from expected to confirmed. */
export interface NextCheckNumberAdvanceConfirmation {
  confirm_next_check_number_advance: true;
  expected_next_check_number: number;
  confirmed_next_check_number: number;
}

export type CheckRegisterSourceType = 'payroll_item' | 'non_employee_check';
export type CheckPaymentStatus = 'unprepared' | 'prepared' | 'issued' | 'cleared' | 'replacement_required' | 'voided'
  // A paid catch-up check with no number: in the register, never reconcilable.
  | 'not_reconcilable';

export interface CheckReconciliationEvent {
  id: number;
  event_type: 'cleared' | 'clearing_reversed' | 'replacement_required';
  effective_on: string;
  evidence_type: 'bank_statement' | 'bank_portal' | 'accountant_review' | 'payee_confirmation' | 'other' | null;
  evidence_reference: string | null;
  reason: string | null;
  recorded_by: string;
  created_at: string;
}

export interface CheckRegisterRow {
  number_release?: CheckNumberRelease;
  source_type: CheckRegisterSourceType;
  source_id: number;
  /** The payment's type for an other payment (GRT, vendor, ...); null for a paycheck. */
  check_type?: NonEmployeeCheckType | null;
  pay_period_id: number | null;
  committed_payroll?: boolean;
  check_number: string | null;
  previous_check_numbers: string[];
  payee: string;
  amount: string;
  register_date: string;
  status: CheckPaymentStatus;
  reconciliation_status: 'reconciled' | 'outstanding' | 'action_required' | 'not_reconcilable';
  /** Planned until the check is issued; printed once printed but not yet issued. */
  issue_state: 'planned' | 'printed' | 'issued';
  issue_state_on: string | null;
  issued_on: string | null;
  issued_by: string | null;
  issuance_method: string | null;
  issuance_reference: string | null;
  /** Recorded as paid through Catch up past payments, never printed here. */
  issued_outside_app?: boolean;
  /** An unprepared paycheck whose number was printed or saved for printing before, so paper may exist. */
  check_exposure_recorded?: boolean;
  /** This check's payroll is on a payment hold, so it can't print or be handed out. Sent only while the hold rule is on. */
  payment_hold_code?: string;
  latest_reconciliation_event: CheckReconciliationEvent | null;
}

export interface CheckRegister {
  from: string;
  to: string;
  rows: CheckRegisterRow[];
  summary: {
    count: number;
    amount: string;
    /** Every check except voided ones: the total the page shows. */
    active_amount?: string;
    voided_count?: number;
    reconciled_count: number;
    outstanding_count: number;
    action_required_count: number;
    by_status: Record<CheckPaymentStatus, { count: number; amount: string }>;
  };
  /** Present when a page was asked for: the summary still covers every matching row. */
  pagination?: ListPagination;
}

/** One page of a server-paged list; total_count covers every match of its filters. */
export interface ListPagination {
  page: number;
  per_page: number;
  total_count: number;
  total_pages: number;
  next_page: number | null;
}

export interface CheckLayoutPageMetadata {
  width: number;
  height: number;
  section_height?: number;
  check_section_bottom?: number;
  stub1_section_bottom?: number;
  stub2_section_bottom?: number;
  slot_count?: number;
  slot_height?: number;
  slot_pitch?: number;
  slot_pitch_adjustment?: number;
  preview_slot_bottom?: number;
  offset_x_points: number;
  offset_y_points: number;
}

export interface CheckLayoutResponse {
  check_stock_type: CheckStockType;
  check_offset_x: number;
  check_offset_y: number;
  default_layout_config: Record<string, unknown>;
  resolved_layout_config: Record<string, unknown>;
  page: CheckLayoutPageMetadata;
}

// ----------------
// W-2GU Report (CPR-68)
// ----------------

export type PayrollFilingType = 'form_941' | 'guam_withholding' | 'swica' | 'w2_gu' | 'form_1099';

export interface PayrollFilingSourceCoverage {
  native_pay_period_count: number;
  historical_pay_period_count: number;
  has_native_payroll: boolean;
  has_historical_payroll: boolean;
  mixed_sources: boolean;
  latest_historical_lock_at: string | null;
  historical_scope: 'locked_regular_pay_periods';
  period_basis: 'pay_date';
}

export interface PayrollFilingResponsibilityDecision {
  id: number;
  filing_type: PayrollFilingType;
  tax_year: number;
  quarter: number | null;
  responsible_party: 'external_provider' | 'cornerstone' | 'client' | 'no_filing';
  imported_payroll_inclusion: 'included' | 'excluded';
  source_cutoff_date: string | null;
  prior_provider_through?: string | null;
  reviewed_at: string | null;
  reviewed_by: {
    id: number | null;
    name: string;
    email: string;
    role: string;
  };
  notes: string | null;
  updated_at: string | null;
}

export interface PayrollFilingBlocker {
  code: string;
  severity: 'blocking';
  message: string;
  filing_type?: PayrollFilingType;
}

export interface PayrollFilingGate {
  filing_type: PayrollFilingType;
  scope: 'quarterly' | 'annual';
  tax_year: number;
  quarter: number | null;
  source_coverage: PayrollFilingSourceCoverage;
  responsibility_required: boolean;
  decision_recorded: boolean;
  responsibility: PayrollFilingResponsibilityDecision | null;
  status: 'responsibility_not_required' | 'responsibility_required' | 'external_provider_responsible' | 'client_responsible' | 'no_filing' | 'historical_payroll_excluded' | 'review_stale' | 'cornerstone_responsible';
  blockers: PayrollFilingBlocker[];
  capabilities: {
    can_review_draft: boolean;
    can_export_draft: boolean;
    can_mark_filing_ready: boolean;
    can_export_filing_ready: boolean;
  };
}

export interface PayrollFilingGateGroup {
  scope: 'quarterly' | 'annual';
  tax_year: number;
  quarter: number | null;
  source_coverage: PayrollFilingSourceCoverage;
  filings: Partial<Record<PayrollFilingType, PayrollFilingGate>>;
  blockers: PayrollFilingBlocker[];
  capabilities: {
    can_review_draft: boolean;
    can_export_draft: boolean;
    all_filing_ready_exports_allowed: boolean;
  };
}

export interface PayrollFilingResponsibilityResponse {
  data: PayrollFilingGate | PayrollFilingGateGroup;
  permissions: {
    can_view: boolean;
    can_record: boolean;
  };
}

export interface PayrollFilingResponsibilityUpdateResponse {
  data: PayrollFilingResponsibilityDecision[];
  filing_gate: PayrollFilingGateGroup;
  permissions: {
    can_view: boolean;
    can_record: boolean;
  };
}

export interface W2GuEmployeeRow {
  employee_id: number;
  employee_name: string;
  employee_ssn_last4: string | null;
  employee_address: string | null;
  box1_wages_tips_other_comp: number;
  box2_federal_income_tax_withheld: number;
  box3_social_security_wages: number;
  box4_social_security_tax_withheld: number;
  box5_medicare_wages_tips: number;
  box6_medicare_tax_withheld: number;
  box7_social_security_tips: number;
  reported_tips_total: number;
  box7_limited_by_wage_base: boolean;
  has_missing_ssn: boolean;
  has_missing_address: boolean;
}

export interface FilingEmployeeCompleteness {
  missing_ssn_count: number;
  missing_address_count: number;
  message: string | null;
  employees: {
    employee_id: number;
    name: string;
    missing_fields: ('ssn' | 'address')[];
    edit_path: string;
  }[];
}

export interface W2GuReport {
  employee_completeness?: FilingEmployeeCompleteness;
  filing_readiness?: W2GuFilingReadiness | null;
  meta: {
    report_type: string;
    company_id: number;
    company_name: string;
    year: number;
    generated_at: string;
    employee_count: number;
    caveats: string[];
  };
  employer: {
    name: string;
    ein: string | null;
    address: string | null;
  };
  totals: {
    box1_wages_tips_other_comp: number;
    box2_federal_income_tax_withheld: number;
    box3_social_security_wages: number;
    box4_social_security_tax_withheld: number;
    box5_medicare_wages_tips: number;
    box6_medicare_tax_withheld: number;
    box7_social_security_tips: number;
    reported_tips_total: number;
  };
  compliance_issues: string[];
  employees: W2GuEmployeeRow[];
  filing_gate: PayrollFilingGateGroup;
}

export interface W2GuReportResponse {
  report: W2GuReport;
}

export interface W2GuPreflightFinding {
  severity: 'blocking' | 'warning';
  code: string;
  message: string;
  employee_id?: number | null;
}

export interface W2GuPreflightResult {
  employee_completeness?: FilingEmployeeCompleteness;
  year: number;
  company_id: number;
  company_name: string;
  run_at: string;
  blocking_count: number;
  warning_count: number;
  findings: W2GuPreflightFinding[];
}

export interface W2GuFilingReadiness {
  year: number;
  status: 'draft' | 'preflight_passed' | 'filing_ready' | 'stale';
  stale?: boolean;
  preflight_current?: boolean;
  preflight_fingerprint?: string | null;
  ready_fingerprint?: string | null;
  attestation_history?: { source_fingerprint: string | null; marked_ready_at: string; marked_ready_by_id: number | null; notes: string | null; legacy?: boolean }[];
  blocking_count: number;
  warning_count: number;
  preflight_run_at?: string | null;
  marked_ready_at?: string | null;
  marked_ready_by_id?: number | null;
  notes?: string | null;
  findings?: W2GuPreflightFinding[];
  findings_source?: 'persisted' | 'revalidation';
}

export interface W2GuPreflightResponse {
  preflight: W2GuPreflightResult;
  filing: W2GuFilingReadiness;
  filing_gate: PayrollFilingGateGroup;
}

export interface W2GuRevalidationResult {
  year: number;
  company_id: number;
  company_name: string;
  run_at: string;
  blocking_count: number;
  warning_count: number;
  findings: W2GuPreflightFinding[];
  findings_source: 'revalidation';
}

export interface W2GuFilingReadinessResponse {
  employee_completeness?: FilingEmployeeCompleteness;
  filing: W2GuFilingReadiness | null;
  filing_gate: PayrollFilingGateGroup;
}

export interface W2GuMarkReadyResponse {
  filing: W2GuFilingReadiness;
  revalidation?: W2GuRevalidationResult;
  filing_gate: PayrollFilingGateGroup;
}


// ----------------
// Employee Loans
// ----------------

export type LoanStatus = 'active' | 'paid_off' | 'suspended' | 'stopped';
export type LoanPayoffUndoStatus = 'active' | 'suspended';
export type LoanTrackingMode = 'balance_tracked' | 'recurring_no_balance';

export interface LoanRecalculationPayroll {
  id: number;
  company_id: number;
  start_date: string;
  end_date: string;
  status: 'calculated' | 'approved';
}

export interface EmployeeLoan {
  id: number;
  employee_id: number;
  employee_name: string;
  name: string;
  tracking_mode: LoanTrackingMode;
  original_amount?: number | null;
  opening_balance?: number | null;
  current_balance?: number | null;
  balance_as_of?: string | null;
  balance_source?: 'new_loan' | 'quickbooks' | 'statement' | 'employee_confirmation' | 'other_verified' | null;
  principal_amount_known: boolean;
  created_by_name?: string | null;
  payment_amount?: number;
  first_deduction_date?: string;
  scheduled?: boolean;
  schedule_active?: boolean;
  effective_first_deduction_date?: string;
  last_deduction_date?: string;
  start_date?: string;
  paid_off_date?: string;
  payoff_undo?:
    | {
      allowed: true;
      kind: 'marked_paid_off' | 'recorded_payment';
      payoff_date: string;
      balance_to_restore: string;
      carry_to_restore: string;
      version: string;
    }
    | { allowed: false; reason: string };
  stopped_at?: string;
  stopped_by_name?: string | null;
  status: LoanStatus;
  deduction_type_id?: number;
  deduction_schedule?: LoanDeductionSchedule;
  carried_amount?: string | number;
  notes?: string;
  created_at: string;
  updated_at: string;
  transactions?: LoanTransaction[];
}

export interface LoanTransaction {
  id: number;
  transaction_type: 'payment' | 'addition' | 'adjustment';
  amount: number;
  balance_before?: number | null;
  balance_after?: number | null;
  transaction_date: string;
  notes?: string;
  source: 'opening_balance' | 'payroll' | 'manual';
  recorded_by_name?: string | null;
  pay_period_id?: number;
  reverses_transaction_id?: number | null;
  created_at: string;
}

export interface LoanSchedule {
  kind: 'employee_deduction' | 'payroll_field' | 'recurring_adjustment';
  source_fingerprint?: string;
  id: number;
  employee_id: number;
  employee_name: string;
  label: string;
  amount?: number | null;
  percentage?: number | null;
  amount_type: 'fixed' | 'percentage' | 'manual';
  deduction_type_id?: number | null;
  tracked: boolean;
}

// ----------------
// Non-Employee Checks
// ----------------

export type NonEmployeeCheckType =
  | 'contractor'
  | 'tax_deposit'
  | 'grt'
  | 'estimated_tax'
  | 'w1_balance'
  | 'swica'
  | 'child_support'
  | 'garnishment'
  | 'vendor'
  | 'reimbursement'
  | 'other';

export type PaymentPeriodType = 'none' | 'pay_period' | 'month' | 'quarter' | 'year';
export type OutgoingPaymentMethod = 'check' | 'ach' | 'eftps' | 'wire' | 'card' | 'cash' | 'other';

export type PaymentReleaseReason = 'bookkeeping_reallocation' | 'payment_returned';

export interface NonEmployeeCheck {
  check_exposure_recorded?: boolean;
  remittance_settlement_id?: number;
  confirm_destroyed_or_unsent?: boolean;
  supersession?: { payroll_item_id: number; payroll_check_number: string; reason: string; linked_at: string } | null;
  id: number;
  pay_period_id: number | null;
  company_id: number;
  check_number?: string | null;
  payable_to: string;
  amount: number;
  check_type: NonEmployeeCheckType;
  auto_generated_type?: string | null;
  memo?: string;
  description?: string;
  reference_number?: string;
  payment_period_type: PaymentPeriodType;
  tax_year?: number | null;
  tax_quarter?: number | null;
  tax_month?: number | null;
  due_date?: string | null;
  payment_date?: string | null;
  effective_payment_date?: string | null;
  confirmation_number?: string | null;
  payment_method: OutgoingPaymentMethod;
  paid_at?: string | null;
  // Recorded through the paper-check catch-up: previews as a HISTORICAL RECORD.
  caught_up?: boolean;
  // The active catch-up. Its confirmed_by says who confirmed the payment;
  // paid_by is then the staff member who recorded it.
  catch_up?: { id: number; confirmed_by: 'client' | 'staff' } | null;
  // A catch-up recorded it, even one reversed since: the server keeps the
  // payment for that history, so it can be voided but not deleted.
  catch_up_history?: boolean;
  paid_by_id?: number | null;
  paid_by_name?: string | null;
  liability_payment?: boolean;
  liability_allocated_amount?: number;
  line_items: NonEmployeeCheckLineItem[];
  print_count: number;
  printed_at?: string;
  prepared_at?: string | null;
  voided: boolean;
  void_reason?: string;
  voided_at?: string;
  check_status: string;
  /** The page's one status vocabulary, worked out on the server. */
  list_status?: PaymentListStatus;
  /** Recorded through the catch-up without a print record. */
  issued_outside_app?: boolean;
  /** The pay run this payment came from. */
  pay_period?: { id: number; start_date: string; end_date: string; pay_date: string } | null;
  /** Who marked it printed, where the audit log has it. */
  printed_by_name?: string | null;
  /** Who paid, only when recorded proof establishes it. */
  payer?: { kind: string; label: string; name: string } | null;
  edit_count?: number;
  created_by_id?: number;
  created_by_name?: string | null;
  created_at: string;
  updated_at: string;
  /** The saved version (updated_at to the microsecond) sent back with what the page reviewed. */
  version: string;
}

/**
 * What a page shows for a standalone check it acts on: the number and the
 * saved version. Print, check PDFs, vouchers, Mark Printed, Confirm Paid and
 * edits send it back, and the server refuses (409 check_changed) if either
 * moved since. Kept here, not in components/checks/checkChanged.ts, so the
 * API client doesn't pull a checks component into the employee app.
 */
export type ReviewedCheck = Pick<NonEmployeeCheck, 'id' | 'check_number' | 'version'>;

export type PaymentListStatus =
  | 'draft' | 'prepared' | 'printed' | 'paid' | 'cleared' | 'replacement_needed' | 'superseded' | 'voided';

/** A payments list page: the count and total cover the whole filtered set. */
export interface PaymentListSummary {
  count: number;
  active_count: number;
  active_amount: number;
}

export type PayrollLiabilityObligationStatus =
  | 'unpaid'
  | 'partially_prepared'
  | 'prepared'
  | 'partially_paid'
  | 'paid'
  | 'overdue'
  | 'credit';

export interface PayrollLiabilityCenterObligation {
  key: string;
  pay_period_id: number;
  authority: string;
  liability_date: string;
  period_start: string;
  period_end: string;
  pay_date: string;
  due_date?: string | null;
  firm_date_from_draft_drt?: boolean;
  calculated_amount: number;
  prepared_amount: number;
  paid_amount: number;
  outstanding_amount: number;
  unreserved_amount: number;
  status: PayrollLiabilityObligationStatus;
  entry_ids: number[];
  categories: Array<{ category: string; amount: number; outstanding_amount?: number; unreserved_amount?: number }>;
  /** Payments prepared or paid against it (not voided). */
  payments?: Array<{
    id: number; payable_to: string; check_number?: string | null; payment_method: OutgoingPaymentMethod;
    payment_date?: string | null; paid_at?: string | null;
    /** The Payments tab's status word for it. */
    status: PaymentListStatus; amount: number;
  }>;
}

export interface PayrollLiabilityCenterPayment {
  id: number;
  payable_to: string;
  amount: number;
  payment_method: OutgoingPaymentMethod;
  payment_date?: string | null;
  confirmation_number?: string | null;
  check_number?: string | null;
  status: string;
  printed_at?: string | null;
  prepared_at?: string | null;
  paid_at?: string | null;
  paid_by_name?: string | null;
  created_by_name?: string | null;
  voided: boolean;
  void_reason?: string | null;
  allocated_amount: number;
  has_remittance_proof?: boolean;
}

export interface PayrollLiabilityCenter {
  company_id: number;
  as_of: string;
  /** False skips GET /admin/payroll_liability_center/estimates; true enables it and surfaces real 404s; omitted falls back for older APIs during web-first deploys. */
  remittance_estimates_enabled?: boolean;
  /** False skips GET /admin/remittance_recording; true enables it (or withdraw-only proof) and surfaces real 404s; omitted falls back for older APIs during web-first deploys. */
  remittance_recording_enabled?: boolean;
  totals: {
    calculated_amount: number;
    prepared_amount: number;
    paid_amount: number;
    outstanding_amount: number;
    unreserved_amount: number;
    overdue_count: number;
  };
  obligations: PayrollLiabilityCenterObligation[];
  payments: PayrollLiabilityCenterPayment[];
}

export interface NonEmployeeCheckLineItem {
  id?: number;
  description: string;
  reference_number?: string | null;
  service_period?: string | null;
  amount: number;
  position: number;
}

export interface NonEmployeeCheckEdit {
  id: number;
  edited_by_id?: number | null;
  edited_by_name?: string | null;
  before: Record<string, string | number | null>;
  after: Record<string, string | number | null>;
  changed_fields: string[];
  reason?: string | null;
  created_at: string;
}

// ----------------
// Dashboard Stats
// ----------------

export interface DashboardStats {
  total_employees: number;
  active_employees: number;
  current_pay_period?: PayPeriod;
  last_payroll_total?: number;
  ytd_payroll_total: number;
  pending_approvals: number;
}

export interface ReportedPaymentResolution {
  id: number;
  source_payment_attestation_id: string;
  payroll_item_id: number;
  pay_period_id: number;
  employee_name: string;
  original_work_date: string;
  regular_hours: number;
  overtime_hours: number;
  status: 'pending' | 'matched';
  allocation_status: string;
  payment_method: string;
  payment_reference: string;
  payment_effective_on: string;
  note: string;
  original_report?: { reason?: string; attested_at: string; hours: number };
  last_sync_error: string | null;
  can_retry: boolean;
  hours_reserved: boolean;
}

export interface AirePaymentEvidenceHold {
  id: string;
  version: number;
  source_time_entry_id: string;
  source_user_uuid: string;
  source_time_entry_version: number;
  employee_name: string;
  work_date: string;
  hours: number;
  status: string;
  reason: string;
  source_changed: boolean;
  resolution_context?: { available: boolean; reason: string | null; regular_hours: string | null; overtime_hours: string | null; total_hours: string | null; weekly_context_fingerprint: string | null };
  payment_options?: Array<{ payroll_item_id: number; pay_period_id: number; pay_date: string; gross_pay: number; net_pay: number; regular_hours: number; overtime_hours: number; payment_recorded_at: string; regular_hours_available: number; overtime_hours_available: number; payment_method: string; payment_reference: string; payment_effective_on: string }>;
  resolved_manual_allocation_id?: string;
  resolved_issued_event_id?: string;
  resolved_at?: string;
}

export interface AirePaymentEvidenceReview {
  candidates: Array<{
    source_time_entry_id: string;
    source_time_entry_version: number;
    source_user_uuid: string;
    employee_name: string;
    original_work_date: string;
    total_hours: number;
  }>;
  payment_attestations: AirePaymentEvidenceHold[];
  source_available?: boolean;
  source_error?: string;
  resolution_access?: boolean;
  payment_resolutions?: ReportedPaymentResolution[];
}

// p2.10: whether a pay run's native time still matches what was approved or committed.
export type PayrollSourceFreshnessState =
  | 'not_applicable'
  | 'awaiting_approval'
  | 'awaiting_client_approval'
  | 'fresh'
  | 'covered'
  | 'stale'
  | 'unsealed'
  // A committed run whose time an Organization Admin confirmed, unchanged since (W-F).
  | 'confirmed';

// One worker with time clock hours on a committed run's dates (W-F confirm screen).
export interface PayrollTimeConfirmationWorker {
  employee_id: number;
  employee_name: string | null;
  work_dates: string[];
  clocked_hours: string;
  // Shift count by review status, such as { needs_review: 2, approved: 1 }.
  shift_statuses: Record<string, number>;
  on_this_payroll: boolean;
  paid_hours: string;
  entry_count: number;
}

export interface PayrollTimeConfirmation {
  confirmed_at: string;
  confirmed_by_name: string | null;
  reason: string;
  worker_decisions: { employee_id: number; decision: 'already_paid' | 'still_owed'; employee_name: string | null }[];
}

export interface PayrollSourceChange {
  key: string;
  kind: 'shift' | 'break' | 'correction' | 'review' | 'daily_record' | 'exception' | 'workweek';
  label: string;
  change: 'added' | 'changed' | 'removed';
  employee_id: number | null;
  employee_name: string | null;
  work_date: string | null;
}

// A payroll that pays a late-correction plan: a later regular payroll, or a
// corrective paycheck issued for this run.
export interface PayrollLateCorrectionTarget {
  id: number;
  paying_path: 'next_regular_payroll' | 'corrective_paycheck';
  start_date: string | null;
  end_date: string | null;
  pay_date: string | null;
  status: string;
  committed: boolean;
  voided: boolean;
}

export interface PayrollLateCorrectionDisposition {
  id: number;
  paying_path: 'next_regular_payroll' | 'corrective_paycheck';
  paying_path_label: string;
  deliver_by: string;
  reason: string;
  approved_by_name: string | null;
  approved_at: string;
  target_pay_period_id: number | null;
  target_pay_period?: PayrollLateCorrectionTarget | null;
  delivered: boolean;
  overdue?: boolean;
  superseded?: boolean;
  changes: PayrollSourceChange[];
}

export interface PayrollCorrectionAwaitingDelivery {
  source: 'native_late_correction' | 'connected_time_tracking';
  id: number;
  disposition_id?: number;
  label: string;
  paying_path?: PayrollLateCorrectionDisposition['paying_path'];
  paying_path_label?: string;
  deliver_by?: string;
  overdue?: boolean;
  target_pay_period?: PayrollLateCorrectionTarget | null;
  change_count?: number;
  status?: 'pending' | 'error' | 'confirmed' | string;
  employee_names: string[];
}

export interface PayrollSourceFreshness {
  applies: boolean;
  state: PayrollSourceFreshnessState;
  code?: string | null;
  message?: string;
  stage?: 'staff_approval' | 'client_approval' | 'commit' | 'release_confirmation';
  stage_label?: string;
  commit_allowed?: boolean;
  release_allowed?: boolean;
  disposition_allowed?: boolean;
  // W-F: which hold rule setting decided this payload. Absent from older APIs.
  hold_rule?: 'off' | 'shadow' | 'on';
  // W-F: an Organization Admin can say which of this run's time was already paid.
  confirm_allowed?: boolean;
  original_payday_passed?: boolean;
  confirmation_workers?: PayrollTimeConfirmationWorker[];
  confirmation?: PayrollTimeConfirmation | null;
  sealed_at?: string | null;
  sealed_by_name?: string | null;
  sealed_watermark_at?: string | null;
  current_watermark_at?: string | null;
  spanning_started_on?: string;
  spanning_ended_on?: string;
  material_ended_on?: string;
  expected_source_digest?: string;
  today?: string;
  latest_deliver_by?: string;
  paying_paths?: { key: PayrollLateCorrectionDisposition['paying_path']; label: string }[];
  eligible_target_pay_periods?: PayrollLateCorrectionTarget[];
  changes?: PayrollSourceChange[];
  dispositions?: PayrollLateCorrectionDisposition[];
  accepted_corrections_awaiting_delivery?: PayrollCorrectionAwaitingDelivery[];
  awaiting_delivery_count?: number;
}
