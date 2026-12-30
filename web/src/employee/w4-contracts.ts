export type W4Entries = Record<string, string | boolean | null>;

export function w4AmountInCents(value = ''): number | null {
  return /^\d{1,8}(?:\.\d{1,2})?$/.test(value) ? Math.round(Number(value) * 100) : null;
}

export interface W4SignatureReceipt {
  id: string;
  year: number;
  received_on: string;
}

export interface W4Receipt extends W4SignatureReceipt {
  expected_pay_date: string | null;
  apply_by_pay_date: string | null;
  due_on: string;
}

export interface W4History {
  can_sign: boolean;
  has_draft: boolean;
  paper_copies: boolean;
  locked_by_tax_agency?: boolean;
  election: (W4Entries & { effective_on: string; default_withholding: boolean }) | null;
  signatures: W4SignatureHistory[];
}

export interface W4SignatureHistory extends W4SignatureReceipt {
  status: 'pending' | 'applied' | 'superseded' | 'invalid';
  rejection_reason: string | null;
}

export interface W4PaperCopy {
  id: string;
  received_on: string;
  form_year: number | null;
  content_type: string;
  replaced_by_upload_id: string | null;
}

export const W4_STEPS = ['identity', 'filing', 'jobs', 'credits', 'adjustments', 'exempt', 'review'] as const;
export type W4Step = typeof W4_STEPS[number];

export interface W4Review {
  entries: W4Entries;
  ssn_last4: string;
  payload_sha256: string;
}

export interface W4Draft {
  id: string;
  year: number;
  entries: W4Entries;
  steps: W4Step[];
  ssn_verified: boolean;
  preview?: W4Review;
  review?: W4Review;
}

export interface W4Confirmation {
  review: W4Review;
  ceremony: { id: string; text: string; digest: string };
  legal_name: string;
}

export interface W4DraftState {
  legal_name: string;
  ssn_on_file: boolean;
  suggested_entries: W4Entries;
  editions: { year: number; source_url: string; text: W4Copy }[];
  draft: W4Draft | null;
}

export interface W4Worksheet {
  title: string;
  instructions: string[];
  lines: { line: string; text: string; input: boolean }[];
}

export interface W4Copy {
  filing: { options: Record<string, string>; caution: string; tip: string; skip: string };
  jobs: { intro: string; a: string; b: string; c: string; end: string };
  credits: Record<string, string>;
  adjustments: Record<string, string>;
  exempt: string;
  instructions: string[];
  privacy: string[];
  jobs_worksheet: W4Worksheet;
  /** Step 3 Credits Worksheet, first printed on the 2027 form (pages 5–6). */
  credits_worksheet?: W4Worksheet;
  deductions_worksheet: W4Worksheet;
  tables: { title: string; rows: { range: string; values: (number | null)[] }[] }[];
}

export interface W4ReferenceSection { id: string; label: string }

/** Where each part of the IRS form sits, so "page N" in the official text opens the matching reference. */
export interface W4PageLayout {
  links: Record<string, string>;
  instructions: W4ReferenceSection;
  jobs: W4ReferenceSection;
  credits?: W4ReferenceSection;
  deductions: W4ReferenceSection;
  tables: W4ReferenceSection;
}

const PAGE_LAYOUT_2026: W4PageLayout = {
  links: { 'page 2': 'w4-irs-page-2', 'page 3': 'w4-irs-page-3', 'page 4': 'w4-irs-page-4', 'page 5': 'w4-irs-page-5' },
  instructions: { id: 'w4-irs-page-2', label: 'Form W-4 instructions (page 2)' },
  jobs: { id: 'w4-irs-page-3', label: 'Multiple Jobs Worksheet (page 3)' },
  deductions: { id: 'w4-irs-page-4', label: 'Deductions Worksheet and privacy notice (page 4)' },
  tables: { id: 'w4-irs-page-5', label: 'Multiple Jobs Worksheet tables (page 5)' },
};

// 2027: page 2 is blank, the instructions run pages 3–4, and the new Step 3
// Credits Worksheet takes pages 5–6.
const PAGE_LAYOUT_2027: W4PageLayout = {
  links: {
    'pages 3 and 4': 'w4-irs-page-3', 'page 3': 'w4-irs-page-3', 'page 4': 'w4-irs-page-4',
    'pages 5 and 6': 'w4-irs-page-5', 'page 7': 'w4-irs-page-7', 'page 8': 'w4-irs-page-8',
  },
  instructions: { id: 'w4-irs-page-3', label: 'Form W-4 instructions (pages 3 and 4)' },
  jobs: { id: 'w4-irs-page-4', label: 'Multiple Jobs Worksheet (page 4)' },
  credits: { id: 'w4-irs-page-5', label: 'Credits Worksheet (pages 5 and 6)' },
  deductions: { id: 'w4-irs-page-7', label: 'Deductions Worksheet and privacy notice (page 7)' },
  tables: { id: 'w4-irs-page-8', label: 'Multiple Jobs Worksheet tables (page 8)' },
};

export function w4PageLayout(year: number | undefined): W4PageLayout {
  return year !== undefined && year >= 2027 ? PAGE_LAYOUT_2027 : PAGE_LAYOUT_2026;
}

/**
 * Who Step 2 is for, in one plain line above the official text. Only what the
 * form's own Step 2 says; for a nonresident alien, only what Notice 1392 says
 * (their own jobs, never a spouse's).
 */
export function w4Step2WhoFor(nra: boolean): string {
  return nra
    ? 'Step 2 is only for people who have more than one job at the same time. If this is your only job, don’t check the box.'
    : 'Step 2 is only for people who have more than one job at the same time, or who are married filing jointly and their spouse also works. If that isn’t you, leave it blank and go on.';
}

/** Step 3's title on the form: "Claim Dependent and Other Credits" through 2026, "Credits" from 2027. */
export function w4CreditsHeading(year: number | undefined): string {
  return year !== undefined && year >= 2027 ? 'Step 3 · Credits' : 'Step 3 · Claim dependent and other credits';
}

export class W4ApiProblem extends Error {
  readonly code: string;

  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}
