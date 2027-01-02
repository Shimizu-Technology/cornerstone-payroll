// What the employee app reads from and sends to /api/v1/employee/w9
// (EmployeePortal::W9Controller) for a W-9 signed in the app (piece 3b).
// Parsers drop what they can't use and never throw, like contracts.ts.
//
// The tax number is never kept here: it goes to the server in the body of
// check_tin, preview and sign, and lives only in the form's own state while
// it is open. Answers name a rule, never the number.

import type { EmployeeContextInfo, W9RequestInfo } from './contracts';

export type W9TaxClassification =
  | 'individual_sole_proprietor' | 'c_corporation' | 's_corporation' | 'partnership' | 'trust_estate' | 'llc' | 'other';

export type W9TinType = 'ssn' | 'itin' | 'ein' | 'applied_for';

/** The entries of Form W-9 lines 1 to 7, without the number. Safe to keep in session memory. */
export interface W9Answers {
  line1_name: string;
  line2_business_name: string;
  line3a_tax_classification: W9TaxClassification | '';
  line3a_llc_tax_code: 'C' | 'S' | 'P' | '';
  line3a_other_description: string;
  line3b_foreign_partners: boolean;
  line4_exempt_payee_code: string;
  line4_fatca_exemption_code: string;
  line5_address: string;
  line6_city: string;
  line6_state: string;
  line6_zip: string;
  line7_account_numbers: string;
  tin_type: W9TinType | '';
  backup_withholding_item2_struck: boolean;
  us_person_certified: boolean | null;
}

export const EMPTY_W9_ANSWERS: W9Answers = {
  line1_name: '', line2_business_name: '', line3a_tax_classification: '', line3a_llc_tax_code: '',
  line3a_other_description: '', line3b_foreign_partners: false, line4_exempt_payee_code: '', line4_fatca_exemption_code: '',
  line5_address: '', line6_city: '', line6_state: 'GU', line6_zip: '', line7_account_numbers: '', tin_type: '',
  backup_withholding_item2_struck: false, us_person_certified: null,
};

/** The official labels of Form W-9 (Rev. March 2024) line 3a, in its order. */
export const W9_CLASSIFICATIONS: readonly { value: W9TaxClassification; label: string }[] = [
  { value: 'individual_sole_proprietor', label: 'Individual/sole proprietor' },
  { value: 'c_corporation', label: 'C corporation' },
  { value: 's_corporation', label: 'S corporation' },
  { value: 'partnership', label: 'Partnership' },
  { value: 'trust_estate', label: 'Trust/estate' },
  { value: 'llc', label: 'Limited liability company (LLC)' },
  { value: 'other', label: 'Other' },
];

/** Which kinds of number line 3a allows, as W9Digital.allowed_tin_types answers (the server checks it again). */
export function w9TinTypesFor(classification: W9Answers['line3a_tax_classification']): W9TinType[] {
  return classification === 'individual_sole_proprietor' ? ['ssn', 'itin', 'ein', 'applied_for'] : ['ein', 'applied_for'];
}

/** Line 3b applies only to these (W9Digital.line3b_applicable?). */
export function w9Line3bApplies(answers: Pick<W9Answers, 'line3a_tax_classification' | 'line3a_llc_tax_code'>): boolean {
  return answers.line3a_tax_classification === 'partnership' || answers.line3a_tax_classification === 'trust_estate'
    || (answers.line3a_tax_classification === 'llc' && answers.line3a_llc_tax_code === 'P');
}

export function w9IsBusiness(classification: W9Answers['line3a_tax_classification']): boolean {
  return classification !== '' && classification !== 'individual_sole_proprietor';
}

/** Refusals of a Social Security number that is really an ITIN (W9TinCheck): one tap changes its kind. */
export const W9_LOOKS_LIKE_ITIN: readonly string[] = ['w9_ssn_area_nine', 'w9_ssn_looks_like_itin'];

function nameWords(name: string): string[] {
  return name.normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase().split(/[^\p{L}\p{N}]+/u)
    .filter((word) => word.length > 1 && word !== 'jr' && word !== 'sr');
}

/**
 * Whether a typed name is far enough from the one on their record to ask about.
 * Two names in common is the same person, whatever the order, accents, initials or suffix:
 * "Mia Sample" and "Sample, Mia R." match; "Mia" alone, or a business name, doesn't.
 */
export function w9NameDiffers(typed: string, onRecord: string | null): boolean {
  const record = new Set(nameWords(onRecord ?? ''));
  if (!record.size || !typed.trim()) return false;
  const shared = new Set(nameWords(typed).filter((word) => record.has(word)));
  return shared.size < Math.min(2, record.size);
}

/** The body the server reads (W9Controller#w9_entry_params), with the number added only when sending. */
export function w9Entries(answers: W9Answers, tin: string): Record<string, unknown> {
  return {
    line1_name: answers.line1_name,
    line2_business_name: answers.line2_business_name,
    line3a_tax_classification: answers.line3a_tax_classification,
    line3a_llc_tax_code: answers.line3a_tax_classification === 'llc' ? answers.line3a_llc_tax_code : '',
    line3a_other_description: answers.line3a_tax_classification === 'other' ? answers.line3a_other_description : '',
    line3b_foreign_partners: w9Line3bApplies(answers) && answers.line3b_foreign_partners,
    line4_exempt_payee_code: answers.line4_exempt_payee_code,
    line4_fatca_exemption_code: answers.line4_fatca_exemption_code,
    line5_address: answers.line5_address,
    line6_city: answers.line6_city,
    line6_state: answers.line6_state,
    line6_zip: answers.line6_zip,
    line7_account_numbers: answers.line7_account_numbers,
    tin_type: answers.tin_type,
    tin: answers.tin_type === 'applied_for' ? '' : tin,
    backup_withholding_item2_struck: answers.backup_withholding_item2_struck,
    us_person_certified: answers.us_person_certified,
  };
}

export interface W9Ceremony {
  id: string;
  certificationText: string;
  programNotice: string;
}

// GET /employee/w9
export interface W9FormInfo {
  companyName: string;
  /** The full name on this contractor's record. */
  nameOnRecord: string | null;
  canSign: boolean;
  formLabel: string;
  officialFormUrl: string;
  ceremony: W9Ceremony | null;
}

// POST /employee/w9/preview
export interface W9Preview {
  payloadSha256: string;
  previewToken: string;
  maskedTin: string | null;
  ceremony: W9Ceremony;
  /** What the server will sign, as it read it (canonical_payload without fingerprints). */
  entries: Record<string, unknown>;
}

// POST /employee/w9/sign
export interface W9Receipt {
  receivedOn: string;
  maskedTin: string | null;
  appliedFor: boolean;
  item2Struck: boolean;
  /** The server sent the receipt email (not skipped, captured or failed). */
  receiptEmailed: boolean;
}

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

function text(value: unknown): string | null {
  return typeof value === 'string' && value.trim() !== '' ? value : null;
}

const IRS_PDF = /^https:\/\/www\.irs\.gov\/pub\/irs-pdf\/[a-z0-9]+\.pdf$/;

/** The official blank Form W-9 at irs.gov (W9FormEdition 2024-03). */
export const BLANK_W9_URL = 'https://www.irs.gov/pub/irs-pdf/fw9.pdf';

function parseCeremony(value: unknown): W9Ceremony | null {
  const body = record(value);
  const id = body?.id;
  const certificationText = text(body?.certification_text);
  const programNotice = text(body?.program_notice);
  if ((typeof id !== 'number' && typeof id !== 'string') || !certificationText || !programNotice) return null;
  return { id: String(id), certificationText, programNotice };
}

export function parseW9Form(data: unknown): W9FormInfo | null {
  const body = record(record(data)?.data);
  if (!body) return null;
  const url = text(body.official_form_url);
  return {
    companyName: text(body.company_name) ?? '',
    nameOnRecord: text(body.name_on_record),
    canSign: body.can_sign === true,
    formLabel: text(body.form_label) ?? 'Form W-9',
    officialFormUrl: url && IRS_PDF.test(url) ? url : BLANK_W9_URL,
    ceremony: parseCeremony(body.ceremony),
  };
}

export function parseW9Preview(data: unknown): W9Preview | null {
  const body = record(record(data)?.data);
  const ceremony = parseCeremony(body?.ceremony);
  const payloadSha256 = text(body?.payload_sha256);
  const previewToken = text(body?.preview_token);
  if (!body || !ceremony || !payloadSha256 || !previewToken) return null;
  return { payloadSha256, previewToken, maskedTin: text(body.masked_tin), ceremony, entries: record(body.canonical_payload) ?? {} };
}

export function parseW9Receipt(data: unknown): W9Receipt | null {
  const body = record(record(data)?.data);
  const receivedOn = text(body?.received_on);
  if (!body || !receivedOn || !/^\d{4}-\d{2}-\d{2}$/.test(receivedOn)) return null;
  return {
    receivedOn, maskedTin: text(body.masked_tin), appliedFor: body.applied_for === true,
    item2Struck: body.backup_withholding_item2_struck === true,
    receiptEmailed: body.receipt_emailed === true,
  };
}

/** Which step holds the field a refusal names, so the person fixes it there. */
export type W9Step = 'about' | 'address' | 'number' | 'certify' | 'sign';

export function w9StepForField(field: string | null): W9Step | null {
  if (!field) return null;
  if (field === 'tin' || field === 'tin_type') return 'number';
  if (/^line[5-7]/.test(field)) return 'address';
  if (/^line[1-4]/.test(field)) return 'about';
  if (field === 'us_person_certified' || field === 'backup_withholding_item2_struck') return 'certify';
  if (field === 'typed_name' || field === 'signer_title') return 'sign';
  return null;
}

/**
 * A W-9 refusal the person can act on, from the API's own words (W9Controller):
 * a field's plain reason, a review that went stale, or Form W-8 guidance.
 */
export class W9ApiProblem extends Error {
  readonly code: string | null;
  readonly field: string | null;
  readonly status: number;

  constructor(status: number, code: string | null, message: string, field: string | null = null) {
    super(message);
    this.name = 'W9ApiProblem';
    this.status = status;
    this.code = code;
    this.field = field;
  }
}

export function w9ProblemFrom(status: number, body: unknown): W9ApiProblem | null {
  const data = record(body);
  const message = text(data?.error) ?? text(data?.message);
  if (!data || !message) return null;
  const details = record(data.details);
  const field = details ? Object.keys(details)[0] ?? null : null;
  return new W9ApiProblem(status, typeof data.code === 'string' ? data.code : null, message, field === 'base' ? null : field);
}

// ---------- Where the app keeps what it knows about the W-9 ----------

export const W9_FORM_PATH = '/taxes/w9';

/**
 * Session memory: the newest W-9 a context read gave. Signing in the app puts
 * the signed W-9 here, and the next context read replaces it (approved, or a
 * new request).
 */
export function w9RequestKey(linkId: string): string {
  return `${linkId}:w9-request`;
}

/** The newest W-9 the context gave: the one a later screen read, or the session's first. */
export function w9StoredRequest(memory: Map<string, unknown>, linkId: string, info: EmployeeContextInfo): W9RequestInfo | undefined {
  const key = w9RequestKey(linkId);
  return memory.has(key) ? (memory.get(key) as W9RequestInfo | undefined) : info.w9Request;
}
