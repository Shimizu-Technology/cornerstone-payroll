import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import api from '@/services/api';
import type { EmployeeW4Election, FilingStatus } from '@/types';

export type W4OriginalHolder = 'client_office' | 'cornerstone_file';

export interface StaffPaperW4Value {
  active: boolean;
  received_on: string;
  w4_signed_on: string;
  w4_form_version: number;
  withholding_exempt: boolean;
  exempt_tax_year: number | null;
  nonresident_alien: boolean;
  filing_status: FilingStatus;
  w4_step2_multiple_jobs: boolean;
  w4_dependent_credit: string;
  w4_step4a_other_income: string;
  w4_step4b_deductions: string;
  additional_withholding: string;
  w4_original_holder: W4OriginalHolder | '';
  w4_original_location: string;
  w4_effective_on: string;
  w4_change_reason: string;
  w4_corrects_election_id: number | null;
  /** Someone picked the edition; stop following the current Guam year's default. UI only, never sent. */
  w4_edition_chosen: boolean;
}

export const DEFAULT_W4_EDITIONS: W4EditionOption[] = [
  {
    year: 2026,
    available_on: '2026-01-01',
    exempt_renewal_deadline: '2027-02-16',
    step3_child_amount: 2200,
    source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf',
  },
];

export function parseStrictNonNegativeCurrency(raw: string): number | null {
  const trimmed = raw.trim();
  if (trimmed === '') return 0;

  const withoutSymbol = trimmed.startsWith('$') ? trimmed.slice(1).trim() : trimmed;
  if (!/^(?:\d+|\d{1,3}(?:,\d{3})+)(?:\.\d{1,2})?$/.test(withoutSymbol)) {
    return null;
  }

  const parsed = Number(withoutSymbol.replaceAll(',', ''));
  if (!Number.isFinite(parsed) || parsed < 0) {
    return null;
  }

  return Math.round((parsed + Number.EPSILON) * 100) / 100;
}

/**
 * The edition a new paper W-4 starts on: the current Guam business year's edition once it
 * is offered. From the IRS paper release until January 1 the next year's edition is
 * selectable but the current year's stays the default.
 */
export function defaultW4EditionYear(
  editions: W4EditionOption[] | undefined,
  today: string = guamBusinessDate(),
): number {
  const list = editions?.length ? editions : DEFAULT_W4_EDITIONS;
  const currentYear = Number(today.slice(0, 4));
  const current = list.find((edition) => edition.year === currentYear);
  if (current) return current.year;
  const earlier = list.filter((edition) => edition.year < currentYear);
  return (earlier[earlier.length - 1] ?? list[0]).year;
}

export function initialStaffPaperW4Value(editions?: W4EditionOption[]): StaffPaperW4Value {
  const receivedOn = guamBusinessDate();
  const defaultYear = defaultW4EditionYear(editions, receivedOn);
  return {
    active: false,
    received_on: receivedOn,
    w4_signed_on: '',
    w4_form_version: defaultYear,
    withholding_exempt: false,
    exempt_tax_year: null,
    nonresident_alien: false,
    filing_status: 'single',
    w4_step2_multiple_jobs: false,
    w4_dependent_credit: '0',
    w4_step4a_other_income: '0',
    w4_step4b_deductions: '0',
    additional_withholding: '0',
    w4_original_holder: '',
    w4_original_location: '',
    w4_effective_on: '',
    w4_change_reason: '',
    w4_corrects_election_id: null,
    w4_edition_chosen: false,
  };
}

export interface W4EditionOption {
  year: number;
  available_on: string;
  exempt_renewal_deadline: string;
  step3_child_amount: number;
  source_url: string;
}

export interface W4TimingRun {
  id: number | null;
  start_date: string | null;
  end_date: string | null;
  pay_date: string;
  status: string;
  run_purpose: string;
  predicted: boolean;
}

export interface W4TimingTarget {
  pay_date: string | null;
  effective_on: string;
  recalculation_needed: boolean;
  all_open_drafts: boolean;
  runs: W4TimingRun[];
  must_pay_on_or_before?: string;
}

export interface W4TimingConflict {
  due_on: string;
  closed_runs: W4TimingRun[];
  message: string;
}

export interface W4TimingResponse {
  first_w4: boolean;
  fixed_effective_on: boolean;
  predictable: boolean;
  prospective_correction?: boolean;
  received_on: string;
  signed_on: string;
  due_on: string;
  apply_by: W4TimingTarget | null;
  default_effective_on: string | null;
  targets: W4TimingTarget[];
  conflict: W4TimingConflict | null;
  editions: W4EditionOption[];
  original_holders: Array<{ value: W4OriginalHolder; label: string }>;
}

export interface W4PaperEntryPayload {
  filing_status: FilingStatus;
  w4_step2_multiple_jobs: boolean;
  w4_dependent_credit: number;
  w4_step4a_other_income: number;
  w4_step4b_deductions: number;
  additional_withholding: number;
  w4_form_version: number;
  w4_signed_on: string;
  received_on: string;
  w4_effective_on: string;
  withholding_exempt: boolean;
  exempt_tax_year: number | null;
  nonresident_alien: boolean;
  w4_original_holder: W4OriginalHolder;
  w4_original_location: string;
  w4_change_reason?: string;
  w4_corrects_election_id?: number | null;
}

export type W4ExemptRenewalRowStatus = 'overdue' | 'renewal_required' | 'lapsed' | 'renewed';

export interface W4ExemptRenewalRow {
  employee_id: number;
  employee_name: string;
  employee_status: string;
  department_name: string | null;
  exempt_election_id: number;
  exempt_tax_year: number;
  w4_form_version: number;
  effective_on: string;
  w4_signed_on: string | null;
  received_on: string | null;
  renewal_due_on: string;
  lapse_effective_on: string;
  days_until_deadline: number;
  renewal_status: W4ExemptRenewalRowStatus;
  replacement_election_id: number | null;
  replacement_effective_on: string | null;
  upcoming_replacement_effective_on: string | null;
}

export interface W4ExemptRenewalListResponse {
  as_of: string;
  tax_year: number | null;
  company: {
    id: number;
    name: string;
  };
  editions: Array<{
    year: number;
    exempt_renewal_deadline: string;
    lapse_effective_on: string;
  }>;
  counts: {
    total: number;
    overdue: number;
    renewal_required: number;
    lapsed: number;
    renewed: number;
  };
  employees: W4ExemptRenewalRow[];
}

export const w4PaperEntryApi = {
  timing: ({
    companyId,
    audience = 'admin',
    employeeId,
    receivedOn,
    signedOn,
    formYear,
    hireDate,
    withholdingExempt,
    exemptTaxYear,
    correctsElectionId,
    signal,
  }: {
    companyId: number;
    audience?: 'admin' | 'client';
    employeeId?: number;
    receivedOn: string;
    signedOn?: string | null;
    formYear?: number | null;
    hireDate?: string | null;
    withholdingExempt?: boolean;
    exemptTaxYear?: number | null;
    correctsElectionId?: number | null;
    signal?: AbortSignal;
  }) => {
    const path = employeeId
      ? `/${audience}/employees/${employeeId}/w4_paper_entry/timing`
      : `/${audience}/w4_paper_entry/timing`;
    return api.get<{ data: W4TimingResponse }>(
      path,
      {
        received_on: receivedOn,
        signed_on: signedOn || undefined,
        form_year: formYear || undefined,
        hire_date: hireDate || undefined,
        withholding_exempt: withholdingExempt ? 'true' : undefined,
        exempt_tax_year: exemptTaxYear || undefined,
        corrects_election_id: correctsElectionId || undefined,
      },
      { companyId, signal },
    );
  },

  create: (companyId: number, employeeId: number, payload: W4PaperEntryPayload) =>
    api.post<{ data: EmployeeW4Election }>(
      `/admin/employees/${employeeId}/w4_paper_entry`,
      { w4_paper_entry: payload },
      { companyId },
    ),
};

export type ClientW4ExemptRenewal = Pick<W4ExemptRenewalRow, 'employee_id' | 'employee_name' | 'renewal_due_on' | 'renewal_status'>;

export const w4ExemptRenewalsApi = {
  clientList: (companyId: number, signal: AbortSignal) =>
    api.get<{ data: { employees: ClientW4ExemptRenewal[] } }>('/client/w4_exempt_renewals', undefined, { companyId, signal }),

  list: ({
    companyId,
    taxYear,
    asOf,
    signal,
  }: {
    companyId: number;
    taxYear?: number;
    asOf?: string;
    signal?: AbortSignal;
  }) =>
    api.get<{ data: W4ExemptRenewalListResponse }>(
      '/admin/w4_exempt_renewals',
      {
        tax_year: taxYear || undefined,
        as_of: asOf || undefined,
      },
      { companyId, signal },
    ),
};
