import api from '@/services/api';
import type { TaxClientPortalSummary, TaxPortalStatus } from '@/services/tax-portal-invites';
import type { DailyTask } from '@/services/tax-practice-work';

// Tax Practice staff APIs (/api/v1/tax_practice). Every request is checked on
// the server for an active Tax staff grant, a verified second factor and the
// org.tax_practice.workspace switch, and is refused for a support (View-As)
// session. Dates of birth and bank numbers come back masked; only
// revealSensitive returns them, and the server logs that read.

export type TaxStaffRoleName = 'admin' | 'employee';
export type TaxClientType = 'individual' | 'business';
export type TaxArchiveFilter = 'active' | 'archived' | 'all';
export type TaxFilingStatus =
  | 'single' | 'married_filing_jointly' | 'married_filing_separately' | 'head_of_household' | 'qualifying_surviving_spouse';
export type TaxImportMode = 'onboarding' | 'sample_onboarding' | 'live_migration';

export interface TaxPracticeContext {
  organization_id: number;
  organization_name: string;
  demo: boolean;
  user_id: number;
  grant_id: number;
  tax_role: TaxStaffRoleName;
  /** org.tax_practice.client_portal is on: Staff Portal Access shows only then (#990). */
  client_portal_active?: boolean;
  /** org.tax_practice.public_intake is on: Intake review shows only then (#991). */
  public_intake_active?: boolean;
}

export interface TaxClientSummary {
  id: number;
  client_type: TaxClientType;
  display_name: string;
  first_name: string | null;
  last_name: string | null;
  business_name: string | null;
  email: string | null;
  phone: string | null;
  filing_status: TaxFilingStatus | null;
  system_kind: 'internal' | null;
  internal: boolean;
  archived: boolean;
  archived_at: string | null;
  created_at: string;
  updated_at: string;
  /** The client's newest return (list only), worked out on the server. */
  latest_return?: TaxClientLatestReturn | null;
  /** Portal status (portal invites at scale); absent on older responses. */
  portal?: TaxClientPortalSummary | null;
  /** Only when asked for (with_open_return): the open return due first, with what it needs next. */
  open_return?: TaxReturnSummary | null;
  open_return_count?: number;
}

export interface TaxClientLatestReturn {
  id: number;
  tax_year: number;
  return_type: string;
  due_on: string | null;
  late: boolean;
  stage: { id: number; name: string; slug: string; color: string | null; is_terminal: boolean; portal_action_kind: string | null } | null;
}

export interface TaxClientContact {
  id: number;
  tax_client_id: number;
  first_name: string;
  last_name: string;
  email: string | null;
  phone: string | null;
  role: string | null;
  is_primary: boolean;
}

export interface TaxDependent {
  id: number;
  tax_client_id: number;
  name: string;
  relationship: string | null;
  months_lived_with_client: number | null;
  is_student: boolean;
  is_disabled: boolean;
  can_be_claimed_by_other: boolean;
  /** Always masked ("****-**-**") when set. */
  date_of_birth: string | null;
  has_date_of_birth: boolean;
}

export interface TaxServiceTypeReference {
  id: number;
  name: string;
  color: string | null;
  is_active: boolean;
}

export interface TaxClientDetail extends TaxClientSummary {
  /** Masked ("****-**-**") when set. */
  date_of_birth: string | null;
  has_date_of_birth: boolean;
  spouse_name: string | null;
  spouse_dob: string | null;
  has_spouse_dob: boolean;
  mailing_address: string | null;
  notification_preference: 'email' | 'none';
  has_tax_returns: boolean;
  is_new_client: boolean;
  has_prior_year_return: boolean;
  changes_from_prior_year: string | null;
  denied_eic_actc: boolean;
  denied_eic_actc_year: number | null;
  has_crypto_transactions: boolean;
  other_income: string | null;
  comments: string | null;
  wants_direct_deposit: boolean;
  bank_account_type: 'checking' | 'savings' | null;
  /** Last four digits only ("****1234"), or "****" for a short number. */
  bank_routing_number: string | null;
  bank_account_number: string | null;
  has_bank_details: boolean;
  legacy_source_id: string | null;
  contacts: TaxClientContact[];
  dependents: TaxDependent[];
  service_types: TaxServiceTypeReference[];
}

export interface TaxClientRevealed {
  id: number;
  date_of_birth: string | null;
  spouse_dob: string | null;
  bank_routing_number: string | null;
  bank_account_number: string | null;
  dependents: { id: number; date_of_birth: string | null }[];
}

/** Fields the client form sends. Bank numbers and dates are write-only: send them only when changed. */
export interface TaxClientInput {
  client_type?: TaxClientType;
  first_name?: string | null;
  last_name?: string | null;
  business_name?: string | null;
  email?: string | null;
  phone?: string | null;
  filing_status?: TaxFilingStatus | null;
  mailing_address?: string | null;
  notification_preference?: 'email' | 'none';
  spouse_name?: string | null;
  date_of_birth?: string | null;
  spouse_dob?: string | null;
  has_tax_returns?: boolean;
  is_new_client?: boolean;
  has_prior_year_return?: boolean;
  changes_from_prior_year?: string | null;
  denied_eic_actc?: boolean;
  denied_eic_actc_year?: number | null;
  has_crypto_transactions?: boolean;
  other_income?: string | null;
  comments?: string | null;
  bank_routing_number?: string | null;
  bank_account_number?: string | null;
  bank_account_type?: 'checking' | 'savings' | null;
  wants_direct_deposit?: boolean;
}

export interface TaxClientContactInput {
  first_name: string;
  last_name: string;
  email?: string | null;
  phone?: string | null;
  role?: string | null;
  is_primary?: boolean;
}

export interface TaxDependentInput {
  name: string;
  relationship?: string | null;
  date_of_birth?: string | null;
  months_lived_with_client?: number | null;
  is_student?: boolean;
  is_disabled?: boolean;
  can_be_claimed_by_other?: boolean;
}

export interface TaxServiceType {
  id: number;
  name: string;
  description: string | null;
  color: string | null;
  position: number | null;
  is_active: boolean;
  tasks: unknown[];
}

export interface TaxServiceTypeInput {
  name?: string;
  description?: string | null;
  color?: string | null;
  is_active?: boolean;
}

export interface TaxImportRow {
  row_number: number;
  status: 'valid' | 'invalid';
  display_name?: string;
  errors: string[];
}

export interface TaxImportSummary {
  import_mode: TaxImportMode;
  total_rows: number;
  valid_rows: number;
  invalid_rows: number;
  rows: TaxImportRow[];
  dry_run: boolean;
  created_count?: number;
  created_ids?: number[];
}

export type TaxConsentStatus = 'active' | 'expired' | 'revoked';
export type TaxConsentKind = 'use' | 'disclosure';
export type TaxConsentPurpose = 'payroll_entity_link' | 'advisory_cross_service' | 'third_party_disclosure' | 'portal_third_party_access';
export type TaxCopyDeliveryChannel = 'email' | 'portal' | 'in_person' | 'mail';

export interface TaxConsent {
  id: number;
  tax_client_id: number;
  tax_return_id: number | null;
  tax_year: number | null;
  consent_kind: TaxConsentKind;
  purpose_key: TaxConsentPurpose;
  recipient_name: string | null;
  disclosure_version?: string;
  disclosure_text_sha256?: string;
  signature_method: 'staff_offline' | 'portal_esign';
  signer_name: string;
  signature_evidence_document_id?: number | null;
  /** The signed paper stays in the firm's own file, with no scan here. */
  paper_on_file?: boolean;
  esign_metadata_recorded?: boolean;
  granted_at: string;
  expires_at: string;
  copy_delivered_at?: string;
  copy_delivery_channel?: TaxCopyDeliveryChannel;
  status: TaxConsentStatus;
  active: boolean;
  revoked_at: string | null;
  revoked_by_id?: number | null;
  revocation_reason: string | null;
  created_by_id?: number | null;
  created_at?: string;
}

/** A form the firm published, so a signed paper copy needs only its date and signer. The first per purpose is the one in use. */
export interface TaxConsentFirmForm {
  /** The firm's template, or 'builtin'. Two forms can carry the same version. */
  id: string;
  purpose_key: TaxConsentPurpose;
  version: string;
  title: string | null;
  expiry_days: number | null;
  in_use_from: string | null;
  in_use_until: string | null;
  builtin: boolean;
  /** Its wording, for comparing with the paper. Blanks are named in brackets. */
  body_text: string;
}

/**
 * A staff-entered (offline) consent: one kind per record. The wording comes from the firm's own form
 * (firm_form_id) or is given for any other form; the signed copy is a clean document or the firm's paper file.
 */
export interface TaxConsentInput {
  consent_kind: TaxConsentKind;
  purpose_key: TaxConsentPurpose;
  tax_year?: number | null;
  tax_return_id?: number | null;
  recipient_name?: string | null;
  firm_form_id?: string;
  /** Staff said which form was signed; needed when more than one was in use that day. */
  firm_form_chosen?: boolean;
  disclosure_version?: string;
  disclosure_text_sha256?: string;
  signer_name: string;
  signature_evidence_document_id?: number;
  paper_on_file?: boolean;
  granted_at: string;
  expires_at?: string | null;
  copy_delivered_at: string;
  copy_delivery_channel: TaxCopyDeliveryChannel;
}

export interface TaxPayrollLink {
  tax_client_id: number;
  linked: boolean;
  display_name?: string;
  company?: { id: number; name: string } | null;
  consent?: { id: number; purpose_key: string; consent_kind: string; granted_at: string; expires_at: string };
  returns?: { id: number; tax_year: number; return_type: string; form_type: string | null; jurisdiction: string; filed_at: string | null }[];
}

export type TaxReturnType = 'individual' | 'business' | 'amended' | 'prior_year' | 'extension' | 'notice' | 'other';
export type TaxJurisdiction = 'guam' | 'federal' | 'both' | 'other';
export type TaxPriority = 'normal' | 'high' | 'urgent';
export type TaxReturnFilingStatus = 'not_filed' | 'ready_to_file' | 'filed_drt' | 'filed_irs' | 'paper_filed' | 'accepted' | 'rejected';
export type TaxSignatureStatus = 'not_needed' | 'requested' | 'signed' | 'waived';
export type TaxOutcomeStatus = 'unknown' | 'refund' | 'tax_due' | 'no_balance';
export type TaxPaymentStatus = 'unpaid' | 'partially_paid' | 'paid' | 'waived';
export type TaxNoticeCategory = 'income_tax' | 'guam_grt' | 'other';
export type TaxPortalActionKind = 'none' | 'documents_needed' | 'ready_to_sign' | 'ready_for_pickup';

export interface TaxStageReference {
  id: number;
  name: string;
  slug?: string;
  color: string | null;
  is_terminal: boolean;
  portal_action_kind?: TaxPortalActionKind;
}

export interface TaxPersonReference { id: number | null; name: string }

/** One active Tax staff member from the firm directory, for preparer and reviewer pickers. */
export interface TaxStaffMember { id: number; name: string; tax_role: TaxPracticeContext['tax_role'] }

export type LetterAgency = 'guam_drt' | 'irs' | 'ssa' | 'other';
export type TaxLetterTab = 'to_answer' | 'mine' | 'answered';

export interface TaxLetter {
  kind: 'tax' | 'payroll';
  id: number;
  client_name: string;
  agency: string;
  number: string | null;
  subject: string;
  assigned_to_id: number | null;
  assignee_name: string | null;
  due_on: string | null;
  answered: boolean;
}

export interface TaxLetterPage {
  letters: TaxLetter[];
  counts: Record<TaxLetterTab, number>;
  meta: {
    today: string;
    after: string | null;
    can_open_payroll: boolean;
    can_log_payroll: boolean;
  };
}

export interface TaxLetterStartInput {
  agency: LetterAgency;
  subject: string;
  printed_on: string | null;
  no_answer_by: boolean;
}

export interface TaxNoticeRouting {
  letter?: {
    agency: string;
    subject: string;
    printed_on: string | null;
    received_on: string | null;
    number: string | null;
    answer_by: string | null;
  };
  handled_in_tax_practice: string[];
  payroll_agency_notice_forms: string[];
  payroll_destination: string;
  message: string;
  cross_reference_fields: string[];
}

/** One plain answer to "what happens next", worked out from the return's facts. */
export interface TaxReturnNextStep {
  key: string;
  waiting_on: 'us' | 'client' | 'done';
  /** Short, for a row in a list. */
  text: string;
  /** Longer, for the return's own page, when there is more to say. */
  detail: string | null;
}

export interface TaxReturnSummary {
  id: number;
  tax_client_id: number;
  client_display_name?: string;
  tax_year: number;
  return_type: TaxReturnType | string;
  form_type: string | null;
  jurisdiction: TaxJurisdiction | string;
  agency_name?: string | null;
  source?: string;
  priority?: TaxPriority;
  /** A calendar date (YYYY-MM-DD), due in Guam (ChST). */
  due_on: string | null;
  /** Past its due date and still to be filed. Worked out on the server, in Guam time. */
  late?: boolean;
  /** What this return needs next, for the signed-in person. */
  next_step?: TaxReturnNextStep;
  stage: TaxStageReference | null;
  assigned_to?: TaxPersonReference | null;
  reviewed_by?: TaxPersonReference | null;
  filing_status?: TaxReturnFilingStatus;
  filed_at: string | null;
  signature_status?: TaxSignatureStatus;
  tax_outcome_status?: TaxOutcomeStatus;
  tax_outcome_amount_cents?: number;
  payment_status?: TaxPaymentStatus;
  final_fee_cents?: number;
  balance_due_cents?: number;
  portal_visible?: boolean;
  documents_enabled?: boolean;
  notice_category?: TaxNoticeCategory | null;
  received_at?: string | null;
  completed_at?: string | null;
  created_at?: string;
  updated_at?: string;
  /** Only on Notice Responses. */
  notice_routing?: TaxNoticeRouting;
  notice_number?: string | null;
}

export interface TaxFeeLineItem { label: string; amount_cents: number; notes?: string | null }

export interface TaxIncomeSource {
  id: number;
  source_type: string | null;
  payer_name: string;
  notes: string | null;
  created_at: string;
  updated_at: string;
}

export type TaxClientEmailStatus = 'pending' | 'sent' | 'failed' | 'skipped';

/** One automatic client status email for a return. Never carries the client's address. */
export interface TaxClientEmail {
  id: number;
  status: TaxClientEmailStatus;
  subject: string;
  skip_reason: string | null;
  skip_label: string | null;
  failure_reason: string | null;
  attempts: number;
  stage_id: number | null;
  sent_to_portal: boolean | null;
  created_by_id: number | null;
  deliver_after: string | null;
  sent_at: string | null;
  skipped_at: string | null;
  created_at: string;
  test_capture?: boolean;
}

export interface TaxClientEmailState {
  client_emails: TaxClientEmail[];
  client_emails_off: boolean;
  client_wants_email: boolean;
  /** The client chose, in the portal, to hear only when there's something to do or the return is ready. */
  client_wants_action_emails_only?: boolean;
  client_has_email: boolean;
}

/** What moving a return to a stage would email the client. */
export interface TaxClientEmailPreview {
  will_email: boolean;
  subject: string | null;
  skip_reason: string | null;
  skip_label: string | null;
  hold_minutes: number | null;
}

export interface TaxWorkflowEvent {
  id: number;
  event_type: string;
  description: string | null;
  old_value: string | null;
  new_value: string | null;
  metadata: Record<string, unknown> | null;
  actor_type: string | null;
  actor_user_id: number | null;
  actor_name: string | null;
  occurred_at: string;
}

export interface TaxReturnReview {
  expected_updated_at: string;
  approved_by: string | null;
  approved_at: string | null;
  before_rule: boolean;
  in_review: boolean;
  sent_back_note?: string | null;
  can_approve?: boolean;
  can_send_back: boolean;
  requires_reason?: boolean;
  is_own_work?: boolean;
  signature_needed_to_move?: boolean;
  next_stage: { id: number; name: string; notify_client: boolean } | null;
}

/** How to reach the return's client. */
export interface TaxReturnClientContact {
  /** A person's first name, or the business's name. */
  short_name: string;
  phone: string | null;
  email: string | null;
  mailing_address: string | null;
}

export interface TaxReturnDetail extends TaxReturnSummary {
  edit_fields?: Record<string, string | number | null>;
  /** Missing only from a server that doesn't send it yet. */
  client?: TaxReturnClientContact;
  review?: TaxReturnReview;
  drt_confirmation: string | null;
  irs_confirmation: string | null;
  signature_requested_at: string | null;
  signed_at: string | null;
  tax_outcome_notes: string | null;
  base_fee_cents: number;
  fee_line_items: TaxFeeLineItem[];
  fee_line_items_total_cents: number;
  gross_fee_cents: number;
  discount_amount_cents: number;
  discount_reason: string | null;
  amount_paid_cents: number;
  credit_cents: number;
  paid_at: string | null;
  payment_notes: string | null;
  /** Present once the Invoice Center link (#976) is deployed. */
  linked_invoice_id?: number | null;
  /** What the client owes, the linked invoice included. Read it with billOf. */
  bill?: TaxReturnBill;
  /** Whether the client sees "Your bill" on this return in the client portal. */
  bill_shared?: boolean;
  bill_due_on?: string | null;
  bill_delivery?: TaxBillDelivery;
  notes: string | null;
  notice_number: string | null;
  notice_received_on: string | null;
  payroll_notice_reference: string | null;
  related_tax_return_id: number | null;
  income_sources: TaxIncomeSource[];
  events: TaxWorkflowEvent[];
  /** Live (not deleted) documents on the return, in any scan state. */
  document_count?: number | null;
  /** Names everything above as it was sent, so an open page can ask whether any of it changed. */
  version?: string;
  /** Changes with every paper: one added, checked, asked for or taken away. */
  papers_version?: string;
  /** Changes with every email to the client about this return: one put in line, sent, stopped or failed. */
  client_emails_version?: string;
  /** An email to the client is waiting to go. */
  client_email_waiting?: boolean;
}

export interface TaxBillPreview {
  method: 'portal' | 'pdf' | 'print';
  skip_reason: string | null;
  skip_label: string | null;
  show_return: boolean;
  balance_cents: number;
  test_capture: boolean;
  recipient_email: string | null;
  confirmation_digest: string;
  /** Whether Tax settings say how clients pay. */
  payment_instructions_set?: boolean;
}

export type TaxBillConfirmation = Omit<TaxBillPreview, 'recipient_email' | 'skip_label' | 'payment_instructions_set'>;

export interface TaxBillDelivery {
  portal_shown: boolean;
  /** How a bill sent now would reach the client. */
  next_method?: TaxBillPreview['method'];
  test_capture?: boolean;
  billed_directly?: boolean;
  blocked_by_invoice?: boolean;
  invoice_message?: string | null;
  last: {
    id: number;
    method: TaxBillPreview['method'];
    status: 'pending' | 'sent' | 'captured' | 'failed' | 'skipped' | 'printed';
    at: string;
    deliver_after: string | null;
    skip_label: string | null;
    changed: boolean;
    test_capture?: boolean;
  } | null;
}

type TaxBillSave = Pick<TaxReturnDetail, 'bill' | 'bill_due_on' | 'bill_shared' | 'portal_visible' | 'bill_delivery'> & {
  pdf_base64?: string;
};

/**
 * What the client owes. An issued linked invoice is the bill, with its own amounts; a draft isn't yet, so the
 * return's own amounts are; a voided one bills nothing, and the amounts are the return's own to bill again.
 */
export interface TaxReturnBill {
  source: 'return' | 'invoice' | 'voided_invoice';
  fee_cents: number;
  paid_cents: number;
  /** What credit notes on the invoice took off. */
  credit_cents: number;
  /** Money the client paid beyond the bill. */
  overpaid_cents: number;
  balance_cents: number;
  due_on: string | null;
}

/** Editable return fields. The stage changes only through moveReturn. */
export interface TaxReturnInput {
  tax_year?: number;
  return_type?: TaxReturnType;
  form_type?: string | null;
  jurisdiction?: TaxJurisdiction;
  priority?: TaxPriority;
  due_on?: string | null;
  assigned_to_id?: number | null;
  reviewed_by_id?: number | null;
  filing_status?: TaxReturnFilingStatus;
  /** When it was filed. Without it the server uses now for a filed status. */
  filed_at?: string | null;
  drt_confirmation?: string | null;
  irs_confirmation?: string | null;
  signature_status?: TaxSignatureStatus;
  /** The day the taxpayer signed, never after today. Without it the server uses now. */
  signed_at?: string;
  tax_outcome_status?: TaxOutcomeStatus;
  tax_outcome_amount_cents?: number;
  tax_outcome_notes?: string | null;
  base_fee_cents?: number;
  fee_line_items?: TaxFeeLineItem[];
  discount_amount_cents?: number;
  discount_reason?: string | null;
  amount_paid_cents?: number;
  payment_status?: TaxPaymentStatus;
  payment_notes?: string | null;
  bill_shared?: boolean;
  bill_due_on?: string | null;
  portal_visible?: boolean;
  documents_enabled?: boolean;
  notes?: string | null;
  notice_category?: TaxNoticeCategory | null;
  notice_number?: string | null;
  notice_received_on?: string | null;
  payroll_notice_reference?: string | null;
  related_tax_return_id?: number | null;
}

export interface TaxReturnCreateInput extends TaxReturnInput {
  tax_client_id: number;
  tax_year: number;
  return_type: TaxReturnType;
  tax_workflow_stage_id?: number | null;
}

/** A return, whoever it's for and the papers to ask for, saved together or not at all. */
export interface TaxReturnStartInput {
  /** The same key on a retry answers with what the first try saved. */
  request_key: string;
  /** A client the firm has, or `client` for someone new. */
  tax_client_id?: number;
  client?: TaxClientInput;
  /** Clients with the same name, phone or business that staff have seen and said are someone else. */
  confirmed_client_ids?: number[];
  tax_return: Omit<TaxReturnCreateInput, 'tax_client_id'>;
  requests?: TaxDocumentAsk[];
  letter?: TaxLetterStartInput;
}

export interface TaxReturnStarted {
  return: TaxReturnSummary;
  client: TaxClientSummary;
  document_requests: TaxDocumentRequest[];
  client_email: TaxClientEmail | null;
  /** This request was already saved by an earlier try. */
  repeated: boolean;
}

/** A client the firm already has with the name, phone or business of a new one (409 tax_client_exists). */
export interface TaxClientMatch {
  id: number;
  name: string;
  client_type: TaxClientType;
  business_name: string | null;
  phone: string | null;
  archived: boolean;
}

/** Facts a move can save with it, all or nothing: the signature, and that it was filed. */
export type TaxReturnMoveFacts = Pick<
  TaxReturnInput, 'signature_status' | 'signed_at' | 'filing_status' | 'drt_confirmation' | 'irs_confirmation'
> & { filed_at?: string };

/** What the person was looking at. A save that would undo somebody else's change since is refused (409 return_changed). */
export type TaxReturnSeen = { stage_id: number | null } & Pick<
  TaxReturnDetail, 'signature_status' | 'signed_at' | 'filing_status' | 'filed_at' | 'drt_confirmation' | 'irs_confirmation'
>;

/**
 * Whether a move emails the client; `emailChoice` in lib/tax-client-email gives it. realSkipReason: with skipClientEmail,
 * record why the email couldn't have gone anyway before "staff chose not to".
 */
export interface TaxMoveEmailChoice { skipClientEmail?: boolean; realSkipReason?: boolean }
type TaxReturnMoveOptions = TaxMoveEmailChoice & { facts?: TaxReturnMoveFacts; expected?: TaxReturnSeen };
const skipEmail = ({ skipClientEmail, realSkipReason }: TaxMoveEmailChoice) => ({
  ...(skipClientEmail ? { skip_client_email: true } : {}), ...(realSkipReason ? { real_skip_reason: true } : {}),
});

/** A card the open page reads again by itself; the audit log says so. */
const again = (refresh?: boolean) => (refresh ? { refresh: true } : undefined);

export type TaxReturnState = 'open' | 'finished' | 'all';

/** Every filter runs on the server, so totals stay right at any size. */
export interface TaxReturnFilters {
  q?: string;
  tax_year?: number;
  return_type?: string;
  jurisdiction?: string;
  priority?: string;
  tax_workflow_stage_id?: number;
  /** A person's ID, or 'none' for nobody yet. */
  assigned_to_id?: number | 'none';
  /** A person's ID, or 'none' for nobody yet. */
  reviewed_by_id?: number | 'none';
  payment_status?: string;
  tax_client_id?: number;
  state?: TaxReturnState;
  due?: 'late' | 'week' | 'three_weeks' | 'month';
  balance?: 'unpaid';
  quick?: 'in_review' | 'ready_for_pickup';
  review?: 'me';
  page?: number;
  per_page?: number;
  /** Also count what each chip above the list would open. */
  counts?: boolean;
  /** The page read its list again by itself; the audit log says so. */
  refresh?: boolean;
}

/** How many returns each chip above the Returns list opens. */
export interface TaxReturnChipCounts {
  open: number;
  late: number;
  due_thirty_days: number;
  mine: number;
  to_review: number;
  nobody: number;
  unpaid: number;
  finished: number;
  by_stage: { stage_id: number | null; count: number }[];
}

export interface TaxReturnPage extends Paged<TaxReturnSummary> { counts?: TaxReturnChipCounts }

/** A return as the Board shows it. */
export interface TaxBoardCard extends TaxReturnSummary {
  /** The client just sent a paper and nobody has touched the return since. */
  new_paper: boolean;
  /** Whole days in its stage, in Guam; null when nobody recorded when it got there. */
  days_in_stage: number | null;
}

/** One of the firm's open stages and the first returns in it. stage_id null: returns with no status yet. */
export interface TaxBoardLane {
  stage_id: number | null;
  name: string | null;
  color: string | null;
  is_active: boolean;
  /** Every return in it that the filters find, not only the ones sent. */
  total: number;
  /** How many of them wait on the signed-in person, to do or to review. */
  waiting_on_me: number;
  returns: TaxBoardCard[];
}

export interface TaxReturnsBoardData { lanes: TaxBoardLane[]; perLane: number; maxPerLane: number; total: number; counts?: TaxReturnChipCounts }

export interface TaxReturnsBoardOptions {
  /** How many returns to send of a lane someone asked more of; the key is a stage ID or 'none'. */
  show?: Record<string, number>;
  /** Only this lane. */
  lane?: string;
  /** The return just moved: it comes first in its lane. */
  first?: number;
  refresh?: boolean;
}

/** Why a return or letter is someone's next one (TaxReturns::NextUp). */
export type TaxNextUpReason = 'letter' | 'new_paper' | 'late' | 'review' | 'own';

export interface TaxNextUpItem {
  reason: TaxNextUpReason;
  /** The client just sent a paper and nobody has touched the return since. */
  new_paper: boolean;
  return: TaxReturnSummary;
}

export interface TaxHomeCounts {
  total: number;
  open: number;
  late: number;
  mine: number;
  waiting_for_my_review: number;
  due_soon: number;
  /** Still to be filed and due from today through the next 30 days. */
  due_thirty_days?: number;
  /** Open, with nobody assigned. */
  nobody: number;
  unpaid: number;
}

/** One of the firm's own active stages for signing, filing or pickup, and how many open returns are in it. */
export interface TaxHomeStage { stage_id: number; name: string; kind: 'sign' | 'file' | 'pickup'; count: number }

export interface TaxHomeData {
  /** Today in Guam (YYYY-MM-DD). */
  today: string;
  counts: TaxHomeCounts;
  stages: TaxHomeStage[];
  /** total: everything that waits on this person. skipped: how many of those were put off in this visit. */
  next_up: { total: number; skipped: number; items: TaxNextUpItem[] };
  tasks: DailyTask[];
  /** How many tasks this person has today. More than tasks has when they don't all fit. */
  task_total?: number;
}

export type TaxBulkAction = 'assign_preparer' | 'assign_reviewer' | 'move_stage' | 'set_due_date' | 'set_priority' | 'request_signature';

export interface TaxBulkResult {
  id: number;
  outcome: 'changed' | 'unchanged' | 'failed';
  code?: string;
  message?: string;
}

export interface TaxBulkRun {
  token?: string;
  status: 'queued' | 'running' | 'done' | 'failed';
  bulk_action: TaxBulkAction;
  total: number;
  processed: number;
  changed: number;
  unchanged: number;
  failed: number;
  results: TaxBulkResult[];
  /** Once a run ends: the selected returns that didn't change or weren't reached. */
  remaining_ids?: number[];
  error?: string;
}

export type TaxBulkSelection =
  | { ids: number[] }
  | { filters: Omit<TaxReturnFilters, 'page' | 'per_page'>; expected_total: number };

export interface TaxWorkflowStage {
  id: number;
  name: string;
  slug: string;
  description: string | null;
  color: string | null;
  position: number;
  notify_client: boolean;
  is_active: boolean;
  requires_review_before_entry?: boolean;
  requires_signature_before_entry: boolean;
  requests_signature_on_entry: boolean;
  is_terminal: boolean;
  portal_action_kind: TaxPortalActionKind;
  platform_default_key: string | null;
  /** Being in it means waiting for review. Only in lists of all the firm's stages. */
  is_review_stage?: boolean;
}

export interface TaxWorkflowStageInput {
  name?: string;
  /** Where a new stage goes; existing stages move with reorderWorkflowStages. */
  position?: number;
  slug?: string;
  description?: string | null;
  color?: string | null;
  notify_client?: boolean;
  requires_review_before_entry?: boolean;
  requires_signature_before_entry?: boolean;
  requests_signature_on_entry?: boolean;
  is_terminal?: boolean;
  portal_action_kind?: TaxPortalActionKind;
}

export type TaxDocumentCategory =
  | 'w2' | '1099_int' | '1099_div' | '1099' | 'id' | 'prior_return' | 'draft_return' | 'final_return' | 'tax_notice' | 'organizer' | 'supporting_statement' | 'other';
export type TaxScanStatus = 'not_scanned' | 'pending' | 'clean' | 'infected' | 'error';

export interface TaxDocument {
  id: number;
  tax_return_id: number;
  tax_client_id: number;
  category: TaxDocumentCategory;
  filename: string;
  content_type: string;
  byte_size: number;
  checksum_sha256: string;
  description: string | null;
  client_visible: boolean;
  scan_status: TaxScanStatus;
  scanned_at: string | null;
  downloadable: boolean;
  upload_source: string;
  uploaded_by: TaxPersonReference | null;
  created_at: string;
  updated_at: string;
}

export type TaxDocumentRequestStatus = 'needed' | 'received' | 'cancelled';

/** A named document asked of the client on a return. */
export interface TaxDocumentRequest {
  id: number;
  label: string;
  category: TaxDocumentCategory;
  note: string | null;
  needed_by: string | null;
  status: TaxDocumentRequestStatus;
  /** Goes up each time something already in (or cancelled) is asked for again. */
  ask_round: number;
  asked_at: string;
  asked_by: TaxPersonReference | null;
  ask_again_reason: string | null;
  received_at: string | null;
  received_via: 'portal' | 'staff_file' | 'paper' | null;
  received_by: TaxPersonReference | null;
  document: { id: number; filename: string; scan_status: TaxScanStatus } | null;
  /** Why a file the client sent put this back to needed; on a cancelled one, why it was closed (the same name was already asked for again). */
  file_problem: 'infected' | 'error' | null;
  cancelled_at: string | null;
  cancelled_by: TaxPersonReference | null;
}

export interface TaxDocumentRequestState {
  document_requests: TaxDocumentRequest[];
  /** Whether asking now emails the client, or why not. */
  email: TaxClientEmailPreview;
  /** Whether the client can see and answer these in the portal. */
  portal: {
    portal_on: boolean; return_shown: boolean; uploads_on: boolean; client_has_login: boolean;
    /** Whether the return, once shown, brings a bill with it. */
    shows_bill?: boolean;
  };
}

export interface TaxDocumentAsk {
  label: string;
  category: TaxDocumentCategory;
  note?: string;
  needed_by?: string;
}

/** What staff were looking at; the server refuses a change to a request that has moved on since (409). */
type SeenRequest = Pick<TaxDocumentRequest, 'id' | 'status' | 'ask_round'>;

export interface TaxDocumentPage { documents: TaxDocument[]; nextAfterId: number | null }

export interface TaxInvoiceLink {
  tax_return_id: number;
  linked: boolean;
  invoice_id?: number;
  invoice_number?: string;
  status?: string;
  /** Decimal strings in dollars, as Invoice Center stores them. */
  total?: string;
  amount_paid?: string;
  balance_due?: string;
  paid?: boolean;
  invoice_recipient_id?: number;
  recipient_tax_practice_origin?: boolean;
  finance_book_id?: number;
  sent?: boolean;
  due_date?: string | null;
}

export type TaxPaymentMethod = 'cash' | 'check' | 'card' | 'other';

export interface TaxReturnPayment {
  id: number;
  amount_cents: number;
  received_on: string;
  payment_method: TaxPaymentMethod;
  reference: string | null;
  note: string | null;
  recorded_by: string | null;
  recorded_at: string;
  removed_at: string | null;
  removed_by: string | null;
  removal_reason: string | null;
}

/** What's been paid on a return. With a linked invoice, payments are recorded on the invoice instead. */
export interface TaxReturnPayments {
  payments: TaxReturnPayment[];
  /** Paid before payments were listed one by one, including amounts from the old Tax app. */
  paid_before_cents: number;
  recorded_cents: number;
  amount_paid_cents: number;
  final_fee_cents: number | null;
  balance_due_cents: number;
  credit_cents: number;
  payment_status: TaxPaymentStatus;
  payment_notes: string | null;
  recorded_on: 'return' | 'invoice';
  bill?: TaxReturnBill;
  /** Whether Tax settings say how clients pay. */
  payment_instructions_set: boolean;
}

/** The payment as it was saved, which on a resend may not be what the form says. */
export type TaxReturnPaymentRecorded = TaxReturnPayments & { payment: TaxReturnPayment } & Partial<{
  /** Only when the payment was sent with `close`: whether the return moved to the finished stage. */
  closed: boolean;
  stage: TaxReturnSummary['stage'];
  previous_stage_id: number | null;
  client_email: TaxClientEmail | null;
}>;

export interface TaxReturnPaymentInput {
  amount_cents: number;
  received_on: string;
  payment_method: TaxPaymentMethod;
  reference?: string | null;
  note?: string | null;
  /** The same key on a retry records the payment once. */
  request_key: string;
}

/** A tax bill in Invoice Center: only for people with firm billing and Tax access. */
export interface TaxBill {
  invoice_id: number;
  invoice_number: string | null;
  finance_book_id: number;
  finance_book_name: string | null;
  recipient_name: string | null;
  status: string;
  sent: boolean;
  invoice_date: string | null;
  due_date: string | null;
  /** Decimal strings in dollars, as Invoice Center stores them. */
  total: string;
  amount_paid: string;
  balance_due: string;
  tax_return: {
    id: number; tax_client_id: number; client_name: string; tax_year: number; return_type: TaxReturnType; form_type: string | null;
    bill_shared: boolean; portal_visible: boolean;
  } | null;
}

export interface TaxInvoiceLinkInput {
  finance_book_id?: number;
  invoice_recipient_id?: number;
  invoice_date?: string;
  due_date?: string;
}

export interface Paged<T> { items: T[]; page: number; perPage: number; total: number }

const base = '/tax_practice';
const clientPath = (id: number) => `${base}/clients/${id}`;
const returnPath = (id: number) => `${base}/returns/${id}`;

export const taxPracticeApi = {
  context: (signal?: AbortSignal) => api.get<TaxPracticeContext>(`${base}/context`, undefined, { signal }),
  listStaffMembers: async (signal?: AbortSignal): Promise<TaxStaffMember[]> =>
    (await api.get<{ staff_members: TaxStaffMember[] }>(`${base}/staff_members`, undefined, { signal })).staff_members,

  listClients: async (
    params: { q?: string; client_type?: TaxClientType; archived?: TaxArchiveFilter; page?: number; per_page?: number; portal_status?: TaxPortalStatus; with_open_return?: boolean },
    signal?: AbortSignal,
  ): Promise<Paged<TaxClientSummary>> => {
    const response = await api.get<{ clients: TaxClientSummary[]; meta: { page: number; per_page: number; total: number } }>(
      `${base}/clients`, { q: params.q || undefined, client_type: params.client_type, archived: params.archived, page: params.page, per_page: params.per_page, portal_status: params.portal_status,
        with_open_return: params.with_open_return },
      { signal });
    return { items: response.clients, page: response.meta.page, perPage: response.meta.per_page, total: response.meta.total };
  },
  getClient: (id: number, signal?: AbortSignal) =>
    api.get<{ client: TaxClientDetail }>(clientPath(id), undefined, { signal }).then((response) => response.client),
  createClient: (input: TaxClientInput) =>
    api.post<{ client: TaxClientDetail }>(`${base}/clients`, { client: input }).then((response) => response.client),
  updateClient: (id: number, input: TaxClientInput) =>
    api.patch<{ client: TaxClientDetail }>(clientPath(id), { client: input }).then((response) => response.client),
  archiveClient: (id: number) => api.post<{ client: TaxClientSummary }>(`${clientPath(id)}/archive`).then((response) => response.client),
  unarchiveClient: (id: number) => api.post<{ client: TaxClientSummary }>(`${clientPath(id)}/unarchive`).then((response) => response.client),
  revealSensitive: (id: number) =>
    api.post<{ client: TaxClientRevealed }>(`${clientPath(id)}/reveal_sensitive`).then((response) => response.client),

  createContact: (clientId: number, input: TaxClientContactInput) =>
    api.post<{ contact: TaxClientContact }>(`${clientPath(clientId)}/contacts`, { contact: input }).then((response) => response.contact),
  updateContact: (clientId: number, id: number, input: Partial<TaxClientContactInput>) =>
    api.patch<{ contact: TaxClientContact }>(`${clientPath(clientId)}/contacts/${id}`, { contact: input }).then((response) => response.contact),
  deleteContact: (clientId: number, id: number) => api.delete<void>(`${clientPath(clientId)}/contacts/${id}`),

  createDependent: (clientId: number, input: TaxDependentInput) =>
    api.post<{ dependent: TaxDependent }>(`${clientPath(clientId)}/dependents`, { dependent: input }).then((response) => response.dependent),
  updateDependent: (clientId: number, id: number, input: Partial<TaxDependentInput>) =>
    api.patch<{ dependent: TaxDependent }>(`${clientPath(clientId)}/dependents/${id}`, { dependent: input }).then((response) => response.dependent),
  deleteDependent: (clientId: number, id: number) => api.delete<void>(`${clientPath(clientId)}/dependents/${id}`),

  assignServiceType: (clientId: number, serviceTypeId: number) =>
    api.post<{ service_type: TaxServiceTypeReference }>(`${clientPath(clientId)}/service_types`, { practice_service_type_id: serviceTypeId })
      .then((response) => response.service_type),
  removeServiceType: (clientId: number, serviceTypeId: number) =>
    api.delete<void>(`${clientPath(clientId)}/service_types/${serviceTypeId}`),

  /** The practice's service catalog (Tax admins only). */
  listServiceTypes: (signal?: AbortSignal) =>
    api.get<{ service_types: TaxServiceType[] }>(`${base}/service_types`, undefined, { signal }).then((response) => response.service_types),
  createServiceType: (input: TaxServiceTypeInput) =>
    api.post<{ service_type: TaxServiceType }>(`${base}/service_types`, { service_type: input }).then((response) => response.service_type),
  updateServiceType: (id: number, input: TaxServiceTypeInput) =>
    api.patch<{ service_type: TaxServiceType }>(`${base}/service_types/${id}`, { service_type: input }).then((response) => response.service_type),

  /** The CSV dry run: checks every row and creates nothing (Tax admins only). */
  previewImport: (file: File, mode: TaxImportMode) => {
    const form = new FormData();
    form.append('file', file);
    form.append('import_mode', mode);
    return api.postForm<TaxImportSummary>(`${base}/client_imports/preview`, form);
  },
  runImport: (file: File, mode: TaxImportMode, skipInvalidRows: boolean) => {
    const form = new FormData();
    form.append('file', file);
    form.append('import_mode', mode);
    form.append('skip_invalid_rows', String(skipInvalidRows));
    return api.postForm<TaxImportSummary>(`${base}/client_imports`, form);
  },

  listConsents: (clientId: number, signal?: AbortSignal) =>
    api.get<{ consents: TaxConsent[] }>(`${clientPath(clientId)}/consents`, { per_page: 100 }, { signal })
      .then((response) => response.consents),
  /** The client's consents with the firm's own published forms, for recording a signed paper one. */
  listConsentsWithForms: (clientId: number, signal?: AbortSignal) =>
    api.get<{ consents: TaxConsent[]; firm_forms?: TaxConsentFirmForm[] }>(`${clientPath(clientId)}/consents`, { per_page: 100 }, { signal })
      .then((response) => ({ consents: response.consents, firmForms: response.firm_forms ?? [] })),
  getPayrollLink: (clientId: number, signal?: AbortSignal) =>
    api.get<{ payroll_link: TaxPayrollLink }>(`${clientPath(clientId)}/payroll_link`, undefined, { signal })
      .then((response) => response.payroll_link),
  linkPayrollCompany: (clientId: number, companyId: number) =>
    api.put<{ payroll_link: TaxPayrollLink }>(`${clientPath(clientId)}/payroll_link`, { company_id: companyId })
      .then((response) => response.payroll_link),
  unlinkPayrollCompany: (clientId: number) =>
    api.delete<{ payroll_link: TaxPayrollLink }>(`${clientPath(clientId)}/payroll_link`).then((response) => response.payroll_link),

  getConsent: (clientId: number, id: number, signal?: AbortSignal) =>
    api.get<{ consent: TaxConsent }>(`${clientPath(clientId)}/consents/${id}`, undefined, { signal }).then((response) => response.consent),
  createConsent: (clientId: number, input: TaxConsentInput) =>
    api.post<{ consent: TaxConsent }>(`${clientPath(clientId)}/consents`, { consent: { ...input, signature_method: 'staff_offline' } })
      .then((response) => response.consent),
  revokeConsent: (clientId: number, id: number, reason?: string) =>
    api.post<{ consent: TaxConsent }>(`${clientPath(clientId)}/consents/${id}/revoke`, reason ? { reason } : undefined)
      .then((response) => response.consent),

  listClientReturns: (clientId: number, signal?: AbortSignal) =>
    api.get<{ returns: TaxReturnSummary[]; meta: { total: number } }>(`${base}/returns`, { tax_client_id: clientId, per_page: 100 }, { signal }),

  listLetters: (filters: { tab: TaxLetterTab; q?: string; client?: string; after?: string }, signal?: AbortSignal) =>
    api.get<TaxLetterPage>(`${base}/letters`, filters, { signal }),

  listReturns: async (filters: TaxReturnFilters, signal?: AbortSignal): Promise<TaxReturnPage> => {
    const response = await api.get<{ returns: TaxReturnSummary[]; meta: { page: number; per_page: number; total: number; counts?: TaxReturnChipCounts } }>(
      `${base}/returns`, { ...filters, q: filters.q || undefined }, { signal });
    return { items: response.returns, page: response.meta.page, perPage: response.meta.per_page, total: response.meta.total, counts: response.meta.counts };
  },
  /** The open returns the same filters find, in one lane per stage. */
  getReturnsBoard: async (
    filters: Omit<TaxReturnFilters, 'page' | 'per_page' | 'counts' | 'refresh' | 'state'>,
    { show = {}, lane, first, refresh }: TaxReturnsBoardOptions = {}, signal?: AbortSignal,
  ): Promise<TaxReturnsBoardData> => {
    const sizes = Object.entries(show).map(([key, size]) => `${key}:${size}`).join(',');
    const { lanes, meta } = await api.get<{ lanes: TaxBoardLane[]; meta: { per_lane: number; max_per_lane: number; total: number; counts?: TaxReturnChipCounts } }>(
      `${base}/returns/board`, { ...filters, q: filters.q || undefined, show: sizes || undefined, lane, first, refresh: refresh || undefined }, { signal });
    return { lanes, perLane: meta.per_lane, maxPerLane: meta.max_per_lane, total: meta.total, counts: meta.counts };
  },
  /** Tax Home in one read. skip: returns put off for now. refresh: the page read itself again. */
  getHome: ({ skip = [], refresh = false }: { skip?: number[]; refresh?: boolean } = {}, signal?: AbortSignal) =>
    api.get<TaxHomeData>(`${base}/home`, { skip: skip.length > 0 ? skip.join(',') : undefined, refresh: refresh || undefined }, { signal }),
  /** One change to many returns. Up to 100 finish now; more come back queued with a token to check. */
  bulkUpdateReturns: (action: TaxBulkAction, value: string | number | null, selection: TaxBulkSelection) =>
    api.post<{ run: TaxBulkRun }>(`${base}/returns/bulk`, { bulk_action: action, value, ...selection })
      .then((response) => response.run),
  getBulkRun: (token: string, signal?: AbortSignal) =>
    api.get<{ run: TaxBulkRun }>(`${base}/returns/bulk/${encodeURIComponent(token)}`, undefined, { signal })
      .then((response) => response.run),
  getReturn: (id: number, signal?: AbortSignal) =>
    api.get<{ return: TaxReturnDetail }>(returnPath(id), undefined, { signal }).then((response) => response.return),
  /** An open page asking by itself: the return if anything on it changed since `version`, otherwise nothing. */
  refreshReturn: (id: number, version: string, signal?: AbortSignal) =>
    api.get<{ return?: TaxReturnDetail; unchanged?: boolean }>(returnPath(id), { refresh: true, known_version: version }, { signal })
      .then((response) => response.return),
  previewBill: (id: number, signal?: AbortSignal) =>
    api.get<{ preview: TaxBillPreview }>(`${returnPath(id)}/bill`, undefined, { signal }).then((response) => response.preview),
  sendBill: (id: number, dueOn: string | null, key: string, preview: TaxBillConfirmation) =>
    api.post<TaxBillSave>(`${returnPath(id)}/bill`, {
      due_on: dueOn, request_key: key, method: preview.method, skip_reason: preview.skip_reason,
      show_return: preview.show_return, balance_cents: preview.balance_cents, test_capture: preview.test_capture,
      confirmation_digest: preview.confirmation_digest,
    }),
  billPdf: (id: number, purpose: 'preview' | 'print') =>
    api.getBlobWithParams(`${returnPath(id)}/bill/pdf`, { purpose }),
  createReturn: (input: TaxReturnCreateInput) =>
    api.post<{ return: TaxReturnDetail }>(`${base}/returns`, { tax_return: input }).then((response) => response.return),
  /** Someone new or a client we have, their return, its fee and the papers to ask for, in one save. */
  startReturn: (input: TaxReturnStartInput): Promise<TaxReturnStarted> => api.post<TaxReturnStarted>(`${base}/returns/start`, input),
  updateReturn: (id: number, input: TaxReturnInput, letterEdit?: {
    expected_fields: Record<string, string | number | null>;
    letter?: Partial<Pick<TaxLetterStartInput, 'subject' | 'printed_on'>> & { agency?: string };
  } | { expected: TaxReturnSeen }) =>
    api.patch<{ return: TaxReturnDetail }>(returnPath(id), { tax_return: input, ...letterEdit }).then((response) => response.return),
  /**
   * Moves a return and says what was recorded about the client's email, if the stage sends one. Facts are saved with
   * the move, or neither is. Refused (422 signature_required_before_filing) until a required signature is signed or waived.
   */
  moveReturn: (id: number, stageId: number, options: TaxReturnMoveOptions = {}) =>
    api.post<{ return: TaxReturnDetail; previous_stage_id: number | null; client_email?: TaxClientEmail | null }>(
      `${returnPath(id)}/transition`,
      { tax_workflow_stage_id: stageId, ...(options.facts ? { tax_return: options.facts } : {}), ...skipEmail(options),
        ...(options.expected ? { expected: options.expected } : {}) },
    ),
  approveReturn: (id: number, input: {
    expected_updated_at: string; expected_next_stage_id: number | null; review_reason?: string;
  }, email: TaxMoveEmailChoice) =>
    api.post<{ return: TaxReturnDetail; message?: string | null; client_email?: TaxClientEmail | null }>(`${returnPath(id)}/approve`, { ...input, ...skipEmail(email) }),
  sendReturnBack: (id: number, input: { expected_updated_at: string; send_back_note: string }) =>
    api.post<{ return: TaxReturnDetail }>(`${returnPath(id)}/send_back`, input).then((response) => response.return),
  listClientEmails: (returnId: number, signal?: AbortSignal, refresh?: boolean) =>
    api.get<TaxClientEmailState>(`${returnPath(returnId)}/client_emails`, again(refresh), { signal }),
  previewClientEmail: (returnId: number, stageId: number, signal?: AbortSignal) =>
    api.get<{ preview: TaxClientEmailPreview }>(`${returnPath(returnId)}/client_emails/preview`, { tax_workflow_stage_id: stageId }, { signal })
      .then((response) => response?.preview ?? null),
  skipClientEmail: (returnId: number, emailId: number) =>
    api.post<{ email: TaxClientEmail }>(`${returnPath(returnId)}/client_emails/${emailId}/skip`, {}).then((response) => response.email),
  setClientEmailsOff: (returnId: number, off: boolean) =>
    api.patch<TaxClientEmailState>(`${returnPath(returnId)}/client_emails/settings`, { client_emails_off: off }),
  listReturnEvents: (id: number, signal?: AbortSignal, refresh?: boolean) =>
    api.get<{ events: TaxWorkflowEvent[] }>(`${returnPath(id)}/events`, again(refresh), { signal }).then((response) => response.events),

  listIncomeSources: (returnId: number, signal?: AbortSignal) =>
    api.get<{ income_sources: TaxIncomeSource[] }>(`${returnPath(returnId)}/income_sources`, undefined, { signal })
      .then((response) => response.income_sources),
  createIncomeSource: (returnId: number, input: { source_type: string | null; payer_name: string; notes?: string | null }) =>
    api.post<{ income_source: TaxIncomeSource }>(`${returnPath(returnId)}/income_sources`, { income_source: input })
      .then((response) => response.income_source),
  updateIncomeSource: (returnId: number, id: number, input: { source_type?: string | null; payer_name?: string; notes?: string | null }) =>
    api.patch<{ income_source: TaxIncomeSource }>(`${returnPath(returnId)}/income_sources/${id}`, { income_source: input })
      .then((response) => response.income_source),
  deleteIncomeSource: (returnId: number, id: number) => api.delete<void>(`${returnPath(returnId)}/income_sources/${id}`),

  /** Every stage, active or not, in order. Any Tax staff member may read them; only Tax admins change them. */
  listWorkflowStages: (signal?: AbortSignal) =>
    api.get<{ workflow_stages: TaxWorkflowStage[] }>(`${base}/workflow_stages`, undefined, { signal })
      .then((response) => response.workflow_stages),
  createWorkflowStage: (input: TaxWorkflowStageInput) =>
    api.post<{ workflow_stage: TaxWorkflowStage }>(`${base}/workflow_stages`, { workflow_stage: input })
      .then((response) => response.workflow_stage),
  updateWorkflowStage: (id: number, input: TaxWorkflowStageInput) =>
    api.patch<{ workflow_stage: TaxWorkflowStage }>(`${base}/workflow_stages/${id}`, { workflow_stage: input })
      .then((response) => response.workflow_stage),
  activateWorkflowStage: (id: number) =>
    api.post<{ workflow_stage: TaxWorkflowStage }>(`${base}/workflow_stages/${id}/activate`).then((response) => response.workflow_stage),
  deactivateWorkflowStage: (id: number) =>
    api.post<{ workflow_stage: TaxWorkflowStage }>(`${base}/workflow_stages/${id}/deactivate`).then((response) => response.workflow_stage),
  seedDefaultWorkflowStages: () =>
    api.post<{ seeded_count: number; workflow_stages: TaxWorkflowStage[] }>(`${base}/workflow_stages/seed_defaults`),
  /** stageIds lists every one of the organization's stages, in the new order. */
  reorderWorkflowStages: (stageIds: number[]) =>
    api.post<{ workflow_stages: TaxWorkflowStage[] }>(`${base}/workflow_stages/reorder`, { stage_ids: stageIds })
      .then((response) => response.workflow_stages),

  listDocumentRequests: (returnId: number, signal?: AbortSignal, refresh?: boolean) =>
    api.get<TaxDocumentRequestState>(`${returnPath(returnId)}/document_requests`, again(refresh), { signal }),
  askForDocuments: (returnId: number, requests: TaxDocumentAsk[]) =>
    api.post<TaxDocumentRequestState>(`${returnPath(returnId)}/document_requests`, { requests }),
  receiveDocumentRequest: (returnId: number, seen: SeenRequest, how: { document_id: number } | { on_paper: true }) =>
    api.post<TaxDocumentRequestState>(`${returnPath(returnId)}/document_requests/${seen.id}/receive`, { status: seen.status, ask_round: seen.ask_round, ...how }),
  cancelDocumentRequest: (returnId: number, seen: SeenRequest) =>
    api.post<TaxDocumentRequestState>(`${returnPath(returnId)}/document_requests/${seen.id}/cancel`, { status: seen.status, ask_round: seen.ask_round }),
  askAgainForDocument: (returnId: number, seen: SeenRequest, input: { reason?: string; needed_by: string | null }) =>
    api.post<TaxDocumentRequestState>(`${returnPath(returnId)}/document_requests/${seen.id}/ask_again`, { status: seen.status, ask_round: seen.ask_round, ...input }),
  listDocuments: async (returnId: number, params: { after_id?: number; category?: TaxDocumentCategory; per_page?: number; refresh?: boolean } = {}, signal?: AbortSignal): Promise<TaxDocumentPage> => {
    const response = await api.get<{ documents: TaxDocument[]; meta: { per_page: number; next_after_id: number | null } }>(
      `${returnPath(returnId)}/documents`, params, { signal });
    return { documents: response.documents, nextAfterId: response.meta.next_after_id };
  },
  uploadDocument: (returnId: number, file: File, input: { category: TaxDocumentCategory; description?: string; client_visible: boolean }) => {
    const form = new FormData();
    form.append('file', file);
    form.append('category', input.category);
    if (input.description) form.append('description', input.description);
    form.append('client_visible', String(input.client_visible));
    return api.postForm<{ document: TaxDocument }>(`${returnPath(returnId)}/documents`, form).then((response) => response.document);
  },
  updateDocument: (returnId: number, id: number, input: { category?: TaxDocumentCategory; description?: string | null; client_visible?: boolean }) =>
    api.patch<{ document: TaxDocument }>(`${returnPath(returnId)}/documents/${id}`, { document: input }).then((response) => response.document),
  /** A short-lived signed link to a clean file; refused (409 tax_document_not_clean) for any other scan status. */
  documentDownloadUrl: (returnId: number, id: number, disposition: 'attachment' | 'inline' = 'attachment') =>
    api.post<{ url: string; disposition: string; expires_in: number; expires_at: string }>(
      `${returnPath(returnId)}/documents/${id}/download_url`, { disposition }),
  /**
   * The return's Preparer packet: one PDF (cover page, then its clean documents in a standard order) for the
   * preparer's tax software. Refused (422 tax_preparer_packet_empty or tax_preparer_packet_too_large) with a message to show.
   */
  downloadPreparerPacket: (returnId: number) =>
    api.getBlobWithParams(`${returnPath(returnId)}/documents/preparer_packet`),
  /** Re-queues a document whose malware scan ended in error (never infected/clean, never marks clean). */
  rescanDocument: (returnId: number, id: number) =>
    api.post<{ document: TaxDocument }>(`${returnPath(returnId)}/documents/${id}/rescan`).then((response) => response.document),
  deleteDocument: (returnId: number, id: number) =>
    api.delete<{ document: TaxDocument & { deleted: true }; storage_purged: boolean; asked_for_again?: { id: number; label: string }[] }>(`${returnPath(returnId)}/documents/${id}`),

  /** Payments received for a return, newest first, with what was paid before they were listed. */
  listPayments: (returnId: number, signal?: AbortSignal, refresh?: boolean) =>
    api.get<TaxReturnPayments>(`${returnPath(returnId)}/payments`, again(refresh), { signal }),
  /**
   * Records a payment. With `close`, the return also moves to the finished stage, or neither is saved. Refused when
   * what's owed is no longer `expectedBalanceCents`: somebody else may have just taken the money.
   */
  recordPayment: (returnId: number, payment: TaxReturnPaymentInput, options: TaxMoveEmailChoice & { close?: boolean; expectedBalanceCents?: number } = {}) =>
    api.post<TaxReturnPaymentRecorded>(`${returnPath(returnId)}/payments`, {
      payment, ...(options.close ? { close: true } : {}), ...skipEmail(options),
      ...(options.expectedBalanceCents === undefined ? {} : { expected_balance_cents: options.expectedBalanceCents }),
    }),
  /** Takes a payment entered by mistake out of the total. It stays in the list with the reason. */
  removePayment: (returnId: number, id: number, reason: string) =>
    api.post<TaxReturnPayments>(`${returnPath(returnId)}/payments/${id}/remove`, { reason }),
  /** Corrects "Paid before". Refused if the amount changed since it was loaded. */
  correctPaidBefore: (returnId: number, paidBeforeCents: number, expectedCents: number) =>
    api.patch<TaxReturnPayments>(`${returnPath(returnId)}/payments/paid_before`, { paid_before_cents: paidBeforeCents, expected_cents: expectedCents }),

  /** Every tax bill in Invoice Center: only with org.firm_ops, firm billing authorization and Tax access. */
  listBills: (signal?: AbortSignal) => api.get<{ bills: TaxBill[]; truncated: boolean }>(`${base}/bills`, undefined, { signal }),

  /** The return's Invoice Center invoice (#976): only with org.firm_ops and firm billing authorization. */
  getInvoiceLink: (returnId: number, financeBookId?: number, signal?: AbortSignal) =>
    api.get<{ invoice_link: TaxInvoiceLink }>(`${returnPath(returnId)}/invoice_link`, { finance_book_id: financeBookId }, { signal })
      .then((response) => response.invoice_link),
  createInvoiceLink: (returnId: number, input: TaxInvoiceLinkInput) =>
    api.post<{ invoice_link: TaxInvoiceLink }>(`${returnPath(returnId)}/invoice_link`, input).then((response) => response.invoice_link),
  /** The one-click payment sync: copies the invoice's payments onto the return. */
  syncInvoicePayment: (returnId: number, financeBookId?: number) =>
    api.post<{ return: TaxReturnSummary & { amount_paid_cents: number; paid_at: string | null }; invoice_link: TaxInvoiceLink }>(
      `${returnPath(returnId)}/invoice_link/sync_payment`, financeBookId ? { finance_book_id: financeBookId } : undefined),
  unlinkInvoice: (returnId: number, financeBookId?: number) =>
    api.delete<{ invoice_link: TaxInvoiceLink }>(`${returnPath(returnId)}/invoice_link${financeBookId ? `?finance_book_id=${financeBookId}` : ''}`)
      .then((response) => response.invoice_link),
};
