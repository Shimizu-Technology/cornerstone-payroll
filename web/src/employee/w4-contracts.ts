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
  deductions_worksheet: W4Worksheet;
  tables: { title: string; rows: { range: string; values: (number | null)[] }[] }[];
}

export class W4ApiProblem extends Error {
  readonly code: string;

  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}
