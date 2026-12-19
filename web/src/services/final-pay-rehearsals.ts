import api, { type CompanyListItem } from '@/services/api';
import { canWriteCompany, isTestWorkspaceCompany } from '@/lib/company-write-access';

export type SeparationKind = 'discharge' | 'resignation';
export type FinalPayRehearsalStatus = 'calculated' | 'delivered' | 'disputed_open' | 'resolved';
export type FinalPayDeliveryMethod = 'paper_check' | 'direct_deposit' | 'hand_delivered_check';
export type FinalPayNoticeRecipient = 'worker' | 'director_of_labor';
export type FinalPayResolutionKind = 'paid_in_full' | 'determined_not_owed' | 'director_of_labor_ruling';

export interface SeparationPreviewDeadline {
  rule_key: string;
  citation: string;
  summary: string;
  deadline_on: string | null;
  deadline_at: string | null;
  basis: string;
  ruleset_version: string;
}

export interface SeparationPreview {
  employee: {
    id: number;
    name: string;
    status: string;
    hire_date: string | null;
    termination_date: string | null;
  };
  separation_kind: SeparationKind;
  effective_date: string;
  can_record_separation: boolean;
  earned_time: {
    through: string;
    day_count: number;
    hours: string;
    unpaid_day_count: number;
    after_separation_day_count: number;
    after_separation_dates: string[];
    note: string;
  };
  open_work: {
    open_shift_count: number;
    open_break_count: number;
  };
  pending_reviews: {
    shift_count: number;
    work_dates: string[];
  };
  access_revocation: {
    kiosk_credential: string;
    employee_app: string;
    note: string;
  };
  final_pay_deadline: SeparationPreviewDeadline;
  dispute_rule: {
    citation: string;
    summary: string;
  };
  rehearsal_only: true;
}

export interface FinalPayRehearsalDelivery {
  method: FinalPayDeliveryMethod;
  delivered_at: string;
  reference: string;
  proof_reference: string | null;
  on_time: boolean;
}

export interface FinalPayRehearsalNotice {
  recorded_at: string;
  reference: string;
}

export interface FinalPayRehearsalDispute {
  citation: string;
  opened_at: string;
  total_claimed_cents: number;
  conceded_amount_cents: number;
  conceded_unconditional: boolean;
  disputed_open_amount_cents: number;
  open_amount_status: 'open' | 'resolved';
  worker_notice: FinalPayRehearsalNotice | null;
  director_of_labor_notice: FinalPayRehearsalNotice | null;
  conceded_payment: FinalPayRehearsalDelivery | null;
  compliance: {
    missing: string[];
    conceded_paid_on_time: boolean | null;
    complete: boolean;
  };
  resolution: {
    kind: FinalPayResolutionKind;
    note: string;
    reference: string;
    resolved_at: string;
  } | null;
}

export interface FinalPayRehearsalEvent {
  id: number;
  event_type: string;
  occurred_at: string;
  actor_id: number | null;
  payload: Record<string, unknown>;
}

export interface FinalPayRehearsalCalculationEvidence {
  version?: number;
  employee?: { id: number; name: string };
  pay_period?: {
    id: number;
    start_date: string;
    end_date: string;
    pay_date: string;
    status: string;
    run_purpose: string;
  };
  item?: {
    id: number;
    gross_pay_cents: number;
    regular_hours: string;
    overtime_hours: string;
    pay_rate: string;
  };
  earned_through?: string;
  days?: Array<{
    work_date: string;
    regular_hours: string;
    overtime_hours: string;
    daily_time_record_id: number;
  }>;
  refused_post_separation_dates?: string[];
  deadline?: SeparationPreviewDeadline;
  notice?: {
    given_at: string;
    hours_before_separation: number;
    evidence_only: boolean;
  } | null;
  separation_kind?: SeparationKind;
}

export interface FinalPayRehearsal {
  id: number;
  employee_id: number;
  pay_period_id: number;
  status: FinalPayRehearsalStatus;
  separation_kind: SeparationKind;
  separated_on: string;
  last_worked_on: string | null;
  notice_given_at: string | null;
  rehearsal_only: true;
  disburses_money: false;
  deadline: {
    rule_key: string;
    citation: string;
    ruleset_version: string;
    deadline_on: string;
    deadline_at: string;
  };
  calculation: {
    earned_gross_cents: number;
    digest: string;
    evidence: FinalPayRehearsalCalculationEvidence;
  };
  delivery: FinalPayRehearsalDelivery | null;
  dispute?: FinalPayRehearsalDispute;
  events?: FinalPayRehearsalEvent[];
  created_at: string;
}

export interface CreateFinalPayRehearsalPayload {
  pay_period_id: number;
  separation_kind: SeparationKind;
  notice_given_at?: string;
}

export interface RecordFinalPayDeliveryPayload {
  method: FinalPayDeliveryMethod;
  delivered_at: string;
  reference: string;
  proof_reference?: string;
}

export interface OpenFinalPayDisputePayload {
  total_claimed_cents: number;
  conceded_amount_cents: number;
  unconditional: boolean;
  release_required: boolean;
}

export interface RecordFinalPayNoticePayload {
  recipient: FinalPayNoticeRecipient;
  recorded_at: string;
  reference: string;
}

export interface RecordConcededPaymentPayload {
  amount_cents: number;
  method: FinalPayDeliveryMethod;
  delivered_at: string;
  reference: string;
  unconditional: boolean;
  release_required: boolean;
  proof_reference?: string;
}

export interface ResolveFinalPayDisputePayload {
  resolution_kind: FinalPayResolutionKind;
  note: string;
  reference: string;
}

export interface CreateFinalPayRehearsalResponse {
  replayed: boolean;
  final_pay_rehearsal: FinalPayRehearsal;
}

export interface FinalPayRehearsalGateInput {
  company: CompanyListItem | null | undefined;
  userRole: string | null | undefined;
  hasClientAdminCapability: boolean;
  isClient: boolean;
  isImpersonated: boolean;
}

const DISALLOWED_ROLES = new Set(['time_supervisor', 'employee', 'client', 'tax_only']);

/**
 * Admin-only gate for the Separation Preview and Final-Pay Rehearsal UI, with
 * the phone clock on: a demo company, or an active real company whose
 * timekeeping.final_pay_rehearsal switch is on. Mirrors FinalPayRehearsalAccess
 * and Timekeeping::FinalPayRehearsal.enabled_for? on the backend.
 */
export function canAccessFinalPayRehearsal({
  company,
  userRole,
  hasClientAdminCapability,
  isClient,
  isImpersonated,
}: FinalPayRehearsalGateInput): boolean {
  if (!company) return false;
  if (isImpersonated || isClient) return false;
  if (!userRole || DISALLOWED_ROLES.has(userRole)) return false;
  if (!hasClientAdminCapability) return false;
  if (!canWriteCompany(company, 'manage_client_administration')) return false;
  if (isTestWorkspaceCompany(company) || company.payroll_environment !== 'live' || company.practice_portal === true) return false;
  if (company.phone_clock_on !== true) return false;
  // A legacy demo is flagged demo without final_pay_rehearsal_enabled, and stays blocked.
  if (company.demo === true) return company.final_pay_rehearsal_enabled === true;
  return company.demo === false && company.active === true && company.final_pay_rehearsal_on === true;
}

/**
 * Parse a non-negative dollar string (e.g. "1234.56", "$1,234.56", "800", "0.5")
 * into exact integer cents without floating-point rounding drift.
 * Rejects malformed thousands grouping like "12,34", "1,,00", or ",100".
 */
export function dollarsToCents(raw: string): number | null {
  const cleaned = raw.trim().replace(/^\$/, '');
  if (!/^(?:\d+|\d{1,3}(?:,\d{3})+)(?:\.\d{1,2})?$/.test(cleaned)) return null;
  const normalized = cleaned.replaceAll(',', '');
  const [whole, fraction = ''] = normalized.split('.');
  const centsBig = BigInt(whole) * 100n + BigInt(fraction.padEnd(2, '0'));
  if (centsBig > BigInt(Number.MAX_SAFE_INTEGER)) return null;
  return Number(centsBig);
}

function splitIntegerCents(cents: number): { negative: boolean; whole: string; remainder: string } {
  const safeCents = Number.isFinite(cents) ? Math.trunc(cents) : 0;
  const big = BigInt(safeCents);
  const negative = big < 0n;
  const abs = negative ? -big : big;
  const whole = (abs / 100n).toString();
  const remainder = (abs % 100n).toString().padStart(2, '0');
  return { negative, whole, remainder };
}

/**
 * Format an integer cent amount as exact USD currency without float division.
 */
export function formatIntegerCents(cents: number): string {
  const { negative, whole, remainder } = splitIntegerCents(cents);
  const groupedWhole = whole.replace(/\B(?=(\d{3})+(?!\d))/g, ',');
  return `${negative ? '-' : ''}$${groupedWhole}.${remainder}`;
}

/**
 * Format an integer cent amount as an exact decimal form value without float division.
 */
export function integerCentsToDecimalInput(cents: number): string {
  const { negative, whole, remainder } = splitIntegerCents(cents);
  return `${negative ? '-' : ''}${whole}.${remainder}`;
}

/**
 * Parse a strict base-10 positive safe integer ID (rejects "1e2", "12abc", "0", etc.).
 */
export function parsePositiveSafeIntegerId(raw: string): number | null {
  const trimmed = raw.trim();
  if (!/^\d+$/.test(trimmed)) return null;
  const parsed = Number(trimmed);
  if (!Number.isSafeInteger(parsed) || parsed < 1) return null;
  return parsed;
}

/**
 * Convert a datetime-local value (YYYY-MM-DDTHH:MM) into an ISO-8601 timestamp
 * in Guam business time (+10:00), matching Cornerstone's server clock.
 */
export function guamDateTimeWithOffset(value: string): string {
  const trimmed = value.trim();
  if (!trimmed) return '';
  if (/(?:[zZ]|[+-]\d{2}:\d{2})$/.test(trimmed)) return trimmed;
  return trimmed.length === 16 ? `${trimmed}:00+10:00` : `${trimmed}+10:00`;
}

function rehearsalBasePath(employeeId: number): string {
  return `/admin/employees/${employeeId}/final_pay_rehearsals`;
}

export const finalPayRehearsalsApi = {
  async previewSeparation(
    employeeId: number,
    params: { effective_date: string; separation_kind: SeparationKind },
    companyId?: number,
    signal?: AbortSignal,
  ): Promise<SeparationPreview> {
    const response = await api.get<{ separation_preview: SeparationPreview }>(
      `/admin/employees/${employeeId}/separation_preview`,
      {
        effective_date: params.effective_date,
        separation_kind: params.separation_kind,
      },
      { companyId, signal },
    );
    return response.separation_preview;
  },

  async list(employeeId: number, companyId?: number, signal?: AbortSignal): Promise<FinalPayRehearsal[]> {
    const response = await api.get<{ final_pay_rehearsals: FinalPayRehearsal[] }>(
      rehearsalBasePath(employeeId),
      undefined,
      { companyId, signal },
    );
    return response.final_pay_rehearsals;
  },

  async get(employeeId: number, rehearsalId: number, companyId?: number, signal?: AbortSignal): Promise<FinalPayRehearsal> {
    const response = await api.get<{ final_pay_rehearsal: FinalPayRehearsal }>(
      `${rehearsalBasePath(employeeId)}/${rehearsalId}`,
      undefined,
      { companyId, signal },
    );
    return response.final_pay_rehearsal;
  },

  async create(
    employeeId: number,
    payload: CreateFinalPayRehearsalPayload,
    companyId?: number,
  ): Promise<CreateFinalPayRehearsalResponse> {
    const body: Record<string, unknown> = {
      pay_period_id: payload.pay_period_id,
      separation_kind: payload.separation_kind,
    };
    if (payload.separation_kind === 'resignation' && payload.notice_given_at?.trim()) {
      body.notice_given_at = payload.notice_given_at.trim();
    }
    return api.post<CreateFinalPayRehearsalResponse>(rehearsalBasePath(employeeId), body, { companyId });
  },

  async recordDelivery(
    employeeId: number,
    rehearsalId: number,
    payload: RecordFinalPayDeliveryPayload,
    companyId?: number,
  ): Promise<FinalPayRehearsal> {
    const body: Record<string, unknown> = {
      method: payload.method,
      delivered_at: payload.delivered_at,
      reference: payload.reference.trim(),
    };
    const proof = payload.proof_reference?.trim();
    if (proof) body.proof_reference = proof;
    const response = await api.post<{ final_pay_rehearsal: FinalPayRehearsal }>(
      `${rehearsalBasePath(employeeId)}/${rehearsalId}/delivery`,
      body,
      { companyId },
    );
    return response.final_pay_rehearsal;
  },

  async openDispute(
    employeeId: number,
    rehearsalId: number,
    payload: OpenFinalPayDisputePayload,
    companyId?: number,
  ): Promise<FinalPayRehearsal> {
    const response = await api.post<{ final_pay_rehearsal: FinalPayRehearsal }>(
      `${rehearsalBasePath(employeeId)}/${rehearsalId}/dispute`,
      {
        total_claimed_cents: payload.total_claimed_cents,
        conceded_amount_cents: payload.conceded_amount_cents,
        // Always send strict JSON booleans (never null/undefined).
        unconditional: payload.unconditional === true,
        release_required: payload.release_required === true,
      },
      { companyId },
    );
    return response.final_pay_rehearsal;
  },

  async recordNotice(
    employeeId: number,
    rehearsalId: number,
    payload: RecordFinalPayNoticePayload,
    companyId?: number,
  ): Promise<FinalPayRehearsal> {
    const response = await api.post<{ final_pay_rehearsal: FinalPayRehearsal }>(
      `${rehearsalBasePath(employeeId)}/${rehearsalId}/notices`,
      {
        recipient: payload.recipient,
        recorded_at: payload.recorded_at,
        reference: payload.reference.trim(),
      },
      { companyId },
    );
    return response.final_pay_rehearsal;
  },

  async recordConcededPayment(
    employeeId: number,
    rehearsalId: number,
    payload: RecordConcededPaymentPayload,
    companyId?: number,
  ): Promise<FinalPayRehearsal> {
    const body: Record<string, unknown> = {
      amount_cents: payload.amount_cents,
      method: payload.method,
      delivered_at: payload.delivered_at,
      reference: payload.reference.trim(),
      // Always send strict JSON booleans (never null/undefined).
      unconditional: payload.unconditional === true,
      release_required: payload.release_required === true,
    };
    const proof = payload.proof_reference?.trim();
    if (proof) body.proof_reference = proof;
    const response = await api.post<{ final_pay_rehearsal: FinalPayRehearsal }>(
      `${rehearsalBasePath(employeeId)}/${rehearsalId}/conceded_payment`,
      body,
      { companyId },
    );
    return response.final_pay_rehearsal;
  },

  async resolveDispute(
    employeeId: number,
    rehearsalId: number,
    payload: ResolveFinalPayDisputePayload,
    companyId?: number,
  ): Promise<FinalPayRehearsal> {
    const response = await api.post<{ final_pay_rehearsal: FinalPayRehearsal }>(
      `${rehearsalBasePath(employeeId)}/${rehearsalId}/resolution`,
      {
        resolution_kind: payload.resolution_kind,
        note: payload.note.trim(),
        reference: payload.reference.trim(),
      },
      { companyId },
    );
    return response.final_pay_rehearsal;
  },
};
