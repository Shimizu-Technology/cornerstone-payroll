import type {
  CertifiedPayrollProjectStatus,
  CertifiedReportRecord,
  ConformanceStatus,
  ContractorRole,
  ExcessCashFringeOtTreatment,
  SubmissionChannel,
  WdChangeReason,
  WdConstructionType,
  WeightedOtFloorMode,
} from '@/services/certified-payroll';

export const projectStatusLabels: Record<CertifiedPayrollProjectStatus, string> = {
  active: 'Active',
  completed: 'Completed',
  archived: 'Archived',
};

export const projectStatusVariants: Record<CertifiedPayrollProjectStatus, 'success' | 'info' | 'outline'> = {
  active: 'success',
  completed: 'info',
  archived: 'outline',
};

export const contractorRoleLabels: Record<ContractorRole, string> = {
  prime: 'Prime contractor',
  subcontractor: 'Subcontractor',
};

export const weightedOtFloorLabels: Record<WeightedOtFloorMode, string> = {
  per_classification_wd_floor: 'Never below each trade’s wage-determination rate (recommended)',
  weekly_weighted_only: 'Weekly weighted average only',
};

export const excessCashLabels: Record<ExcessCashFringeOtTreatment, string> = {
  include_full_cash_rate: 'Pay overtime on the full cash rate (recommended)',
  exclude_up_to_wd_fringe: 'Leave out cash paid in lieu of fringes, up to the wage-determination fringe',
};

export const submissionChannelLabels: Record<SubmissionChannel, string> = {
  wh347_pdf: 'WH-347 PDF',
  lcptracker_csv: 'LCPtracker file',
  emars_csv: 'eMars file',
  custom_csv: 'Custom CSV',
  both_pdf_and_portal: 'WH-347 PDF and portal file',
  govguam_invoice_certification: 'GovGuam invoice certification',
};

export function boolLabel(value: boolean): string {
  return value ? 'Yes' : 'No';
}

export const wdChangeReasonLabels: Record<WdChangeReason, string> = {
  initial_award: 'Initial award',
  option_exercise: 'Option exercised',
  annual_anniversary: 'Annual anniversary',
  renewal: 'Renewal',
  scope_modification: 'Scope modification',
  conformance: 'Conformance',
};

export const wdConstructionTypeLabels: Record<WdConstructionType, string> = {
  building: 'Building',
  heavy: 'Heavy',
  highway: 'Highway',
  residential: 'Residential',
  multi: 'Multi-type',
  service_procurement: 'Service procurement',
};

export const conformanceStatusLabels: Record<ConformanceStatus, string> = {
  none: 'Not conformed',
  pending_dol: 'Pending DOL (SF-1444)',
  approved: 'Approved by DOL',
  denied: 'Denied by DOL',
};

/** "$11.45" from a plain decimal string. */
export function dollars(value: string | null | undefined): string {
  return value ? `$${value}` : '—';
}

export function fileSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function toTenThousandths(value: string): number {
  const [whole, fraction = ''] = value.split('.');
  return Number(whole) * 10_000 + Number(fraction.padEnd(4, '0').slice(0, 4));
}

/** Basic plus fringe as a plain decimal string with at least cents, without floating-point drift. */
export function addRates(basic: string, fringe: string): string {
  const total = toTenThousandths(basic) + toTenThousandths(fringe);
  return (total / 10_000).toFixed(4).replace(/(\.\d\d)00$/, '$1').replace(/(\.\d\d\d)0$/, '$1');
}

/** "Jun 7, 2026" from an ISO date (YYYY-MM-DD), without a time-zone shift. */
export function shortDate(iso: string): string {
  const [year, month, day] = iso.split('-').map(Number);
  return new Date(year, month - 1, day).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric' });
}

/**
 * The name the server gives a report's WH-347 PDF (CertifiedPayroll::Wh347Pdf#filename), for when the response
 * carries none: WH-347_<code>_Payroll_<n>[_RevN]_week_ending_<date>_<DRAFT|SUPERSEDED>.pdf. Every report is unsigned
 * until signing arrives (CP-1.7), so it is marked DRAFT unless a later revision superseded it.
 */
export function wh347Filename(
  report: Pick<CertifiedReportRecord, 'project_code' | 'payroll_sequence_number' | 'revision_number' | 'week_ending_on' | 'status'>,
): string {
  const code = report.project_code.normalize('NFKD').replace(/[\u0300-\u036f]/g, '').replace(/[^A-Za-z0-9-]+/g, '_')
    .replace(/^[_-]+|[_-]+$/g, '').slice(0, 40) || 'Project';
  const revision = report.revision_number > 0 ? `_Rev${report.revision_number}` : '';
  const mark = report.status === 'superseded' ? 'SUPERSEDED' : 'DRAFT';
  return `WH-347_${code}_Payroll_${report.payroll_sequence_number}${revision}_week_ending_${report.week_ending_on}_${mark}.pdf`;
}

/** A bare modification number reads "Mod 3"; one that already names itself ("Rev 27") is shown as it is. */
export function modificationLabel(number: string): string {
  return /^\d+$/.test(number) ? `Mod ${number}` : number;
}

const WORKER_ID_ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
const MASKED_PREFIX = 'XXX-XX-';
export const COMPLETE_WORKER_ID = new RegExp(`^(?:XXX-XX-\\d{4}|W-[${WORKER_ID_ALPHABET}]{8})$`);

/**
 * What the worker ID field may hold: "XXX-XX-" and up to four digits, or "W-" and up to eight worker ID characters.
 * Typed or pasted digits beyond four are never kept, so a full SSN never sits in this page's state: pasting
 * 123-45-6789 keeps only XXX-XX-6789.
 */
export function constrainWorkerId(raw: string): string {
  const value = raw.toUpperCase();
  // A lone "W" stays as it is, so Backspace from "W-" can clear the field.
  if (value === 'W') return value;
  if (value.startsWith('W')) {
    return `W-${[...value.slice(1).replace(/^-/, '')].filter((char) => WORKER_ID_ALPHABET.includes(char)).join('').slice(0, 8)}`;
  }
  // Still typing the prefix itself.
  if (MASKED_PREFIX.startsWith(value)) return value;
  if (value.startsWith(MASKED_PREFIX)) return MASKED_PREFIX + value.slice(MASKED_PREFIX.length).replace(/\D/g, '').slice(0, 4);
  const digits = value.replace(/\D/g, '');
  return digits ? MASKED_PREFIX + digits.slice(-4) : '';
}
