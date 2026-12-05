export const WHITESPACE_PATTERN = /[\t\n\v\f\r \u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF]+/g;
export const INCOME_TAX_OR_GRT_PATTERN = /(?<![\p{L}\p{Nd}_])(1040|1120(?:[- ]?s)?|1065|grt)(?![\p{L}\p{Nd}_])/iu;
export const PAYROLL_WITHHOLDING_PATTERN = /(?<![\p{L}\p{Nd}_])(withholding|w-?1|w-?2(?:gu|c)?|941(?:-?x)?|form ?500|swica|fica)(?![\p{L}\p{Nd}_])/iu;

export const AGENCY_NOTICE_SCOPE_CUE =
  'Log employer payroll notices here: IRS 941/940/FTD, SSA W-2/CAWR, Guam DRT W-1/Form 500/W-2GU/SWICA, Guam DOL. '
  + 'Individual, business income-tax, and GRT notices stay in Cornerstone Tax under Notice Response. '
  + 'Do not double-log single-scope notices; if one agency letter covers both payroll and income tax, log the payroll '
  + 'portion here and the income-tax portion in Cornerstone Tax, cross-referencing the notice number in both.';

export const AGENCY_NOTICE_ROUTING_WARNING =
  'This looks like an individual, business income-tax, or GRT notice. Single-scope income-tax and GRT notices stay in '
  + 'Cornerstone Tax under Notice Response. If one agency letter covers both payroll and income tax, you can still save '
  + 'the payroll portion here and cross-reference the notice number in Cornerstone Tax.';

export const EASTERN_TIME_CUTOFF_MESSAGE =
  'U.S. Eastern Time cutoff applies — verify ChST deadline 14–15h ahead.';

export function hasPayrollTaxRoutingWarning(noticeCode: string, title: string): boolean {
  const combined = `${noticeCode ?? ''} ${title ?? ''}`.replace(WHITESPACE_PATTERN, ' ');
  return INCOME_TAX_OR_GRT_PATTERN.test(combined) && !PAYROLL_WITHHOLDING_PATTERN.test(combined);
}

export type AgencyNoticeAgency = 'irs' | 'ssa' | 'guam_drt' | 'guam_dol' | 'other';
export type AgencyNoticeStatus = 'open' | 'in_progress' | 'response_sent' | 'resolved' | 'closed_no_action';
export type AgencyNoticeDisposition =
  | 'resolved_no_balance'
  | 'amended_filing_submitted'
  | 'payment_submitted'
  | 'penalty_abated'
  | 'routed_to_tax'
  | 'duplicate_or_no_action'
  | 'other';
export type AgencyNoticeDocumentRole =
  | 'notice_copy'
  | 'response_packet'
  | 'agency_receipt'
  | 'supporting_evidence';

export const AGENCY_OPTIONS: ReadonlyArray<{ value: AgencyNoticeAgency; label: string; easternCutoff: boolean }> = [
  { value: 'irs', label: 'IRS', easternCutoff: true },
  { value: 'ssa', label: 'SSA', easternCutoff: true },
  { value: 'guam_drt', label: 'Guam DRT', easternCutoff: false },
  { value: 'guam_dol', label: 'Guam DOL', easternCutoff: false },
  { value: 'other', label: 'Other agency', easternCutoff: false },
];

export const STATUS_OPTIONS: ReadonlyArray<{ value: AgencyNoticeStatus; label: string }> = [
  { value: 'open', label: 'Open' },
  { value: 'in_progress', label: 'In progress' },
  { value: 'response_sent', label: 'Response sent' },
  { value: 'resolved', label: 'Resolved' },
  { value: 'closed_no_action', label: 'Closed — no action' },
];

export const DISPOSITION_OPTIONS: ReadonlyArray<{ value: AgencyNoticeDisposition; label: string }> = [
  { value: 'resolved_no_balance', label: 'Resolved — no balance due' },
  { value: 'amended_filing_submitted', label: 'Amended filing submitted' },
  { value: 'payment_submitted', label: 'Payment submitted' },
  { value: 'penalty_abated', label: 'Penalty abated' },
  { value: 'routed_to_tax', label: 'Routed to Cornerstone Tax' },
  { value: 'duplicate_or_no_action', label: 'Duplicate / no action required' },
  { value: 'other', label: 'Other' },
];

export const DOCUMENT_ROLE_OPTIONS: ReadonlyArray<{ value: AgencyNoticeDocumentRole; label: string }> = [
  { value: 'notice_copy', label: 'Notice copy' },
  { value: 'response_packet', label: 'Response packet' },
  { value: 'agency_receipt', label: 'Agency receipt' },
  { value: 'supporting_evidence', label: 'Supporting evidence' },
];

export const STATUS_LABELS: Record<AgencyNoticeStatus, string> = {
  open: 'Open',
  in_progress: 'In progress',
  response_sent: 'Response sent',
  resolved: 'Resolved',
  closed_no_action: 'Closed (no action)',
};

export const DISPOSITION_LABELS: Record<AgencyNoticeDisposition, string> = {
  resolved_no_balance: 'Resolved — no balance due',
  amended_filing_submitted: 'Amended filing submitted',
  payment_submitted: 'Payment submitted',
  penalty_abated: 'Penalty abated',
  routed_to_tax: 'Routed to Cornerstone Tax',
  duplicate_or_no_action: 'Duplicate / no action',
  other: 'Other',
};

export const DOCUMENT_ROLE_LABELS: Record<AgencyNoticeDocumentRole, string> = {
  notice_copy: 'Notice copy',
  response_packet: 'Response packet',
  agency_receipt: 'Agency receipt',
  supporting_evidence: 'Supporting evidence',
};

export const EVENT_TYPE_LABELS: Record<string, string> = {
  created: 'Notice logged',
  assigned: 'Owner updated',
  note_added: 'Note added',
  document_attached: 'Proof document attached',
  document_unlinked: 'Document unlinked (retained in proof history)',
  status_changed: 'Status changed',
  response_recorded: 'Response recorded',
  resolved: 'Notice resolved / closed',
  reopened: 'Notice reopened',
};

export function isClosedStatus(status: AgencyNoticeStatus): boolean {
  return status === 'resolved' || status === 'closed_no_action';
}
