// Pure helpers for the staff W-2c / W-3c workspace. Money math uses integer
// cents parsed from 2-decimal strings so previews match the API exactly.

export type W2cAgency = 'ssa' | 'drt';
export type W2cStatus = 'draft' | 'reviewed' | 'ready_to_file' | 'filed' | 'voided';
export type W2cFurnishingMethod = 'pending' | 'paper_handed' | 'paper_mailed' | 'portal';
export type W2cDrtSiblingStatus = 'not_started' | 'prepared' | 'submitted' | 'accepted' | 'rejected';
export type W2cDrtSiblingChannel = 'guamtax_upload' | 'paper_drt' | 'in_person_drt';
export type W2cSsaChannel = 'efw2c_upload' | 'bso_direct_entry' | 'paper_ssa' | 'not_applicable_guam_only';

export const NAME_FIELDS = ['first_name', 'middle_name', 'last_name', 'suffix'] as const;
export const MONEY_FIELDS = [
  'wages_tips_other_comp',
  'guam_income_tax_withheld',
  'social_security_wages',
  'social_security_tax_withheld',
  'medicare_wages_tips',
  'medicare_tax_withheld',
  'social_security_tips',
  'nonqualified_plans',
] as const;
export const BOX13_FIELDS = ['statutory_employee', 'retirement_plan', 'third_party_sick_pay'] as const;

export type W2cNameField = (typeof NAME_FIELDS)[number];
export type W2cMoneyField = (typeof MONEY_FIELDS)[number];
export type W2cBox13Field = (typeof BOX13_FIELDS)[number];

export interface W2cValues {
  first_name: string;
  middle_name: string;
  last_name: string;
  suffix: string;
  wages_tips_other_comp: string;
  guam_income_tax_withheld: string;
  social_security_wages: string;
  social_security_tax_withheld: string;
  medicare_wages_tips: string;
  medicare_tax_withheld: string;
  social_security_tips: string;
  nonqualified_plans: string;
  box12: Record<string, string>;
  box13: Record<W2cBox13Field, boolean>;
  box14b: string[];
}

export const FIELD_LABELS: Record<W2cNameField | W2cMoneyField | 'box12' | 'box13' | 'box14b' | 'ssn', string> = {
  first_name: 'First name',
  middle_name: 'Middle name',
  last_name: 'Last name',
  suffix: 'Suffix',
  wages_tips_other_comp: 'Box 1 Wages, tips, other compensation',
  guam_income_tax_withheld: 'Box 2 Guam income tax withheld',
  social_security_wages: 'Box 3 Social security wages',
  social_security_tax_withheld: 'Box 4 Social security tax withheld',
  medicare_wages_tips: 'Box 5 Medicare wages and tips',
  medicare_tax_withheld: 'Box 6 Medicare tax withheld',
  social_security_tips: 'Box 7 Social security tips',
  nonqualified_plans: 'Box 11 Nonqualified plans',
  box12: 'Box 12 codes',
  box13: 'Box 13 checkboxes',
  box14b: 'Box 14b occupation codes',
  ssn: 'SSN',
};

export const BOX13_LABELS: Record<W2cBox13Field, string> = {
  statutory_employee: 'Statutory employee',
  retirement_plan: 'Retirement plan',
  third_party_sick_pay: 'Third-party sick pay',
};

export const STATUS_LABELS: Record<W2cStatus, string> = {
  draft: 'Draft',
  reviewed: 'Reviewed',
  ready_to_file: 'Ready to file',
  filed: 'Filed',
  voided: 'Voided',
};

export const AGENCY_LABELS: Record<W2cAgency, string> = {
  ssa: 'SSA',
  drt: 'Guam DRT',
};

export const TARGET_OPTIONS: { value: string; label: string; agencies: W2cAgency[] }[] = [
  { value: 'ssa,drt', label: 'SSA and Guam DRT', agencies: ['ssa', 'drt'] },
  { value: 'ssa', label: 'SSA only', agencies: ['ssa'] },
  { value: 'drt', label: 'Guam DRT only', agencies: ['drt'] },
];

export const FURNISHING_LABELS: Record<W2cFurnishingMethod, string> = {
  pending: 'Not furnished yet',
  paper_handed: 'Paper copy handed to employee',
  paper_mailed: 'Paper copy mailed',
  portal: 'Delivered through the employee portal',
};

export const DRT_SIBLING_STATUS_LABELS: Record<W2cDrtSiblingStatus, string> = {
  not_started: 'Not started',
  prepared: 'Prepared',
  submitted: 'Submitted',
  accepted: 'Accepted',
  rejected: 'Rejected',
};

export const DRT_SIBLING_CHANNEL_LABELS: Record<W2cDrtSiblingChannel, string> = {
  guamtax_upload: 'GuamTax upload',
  paper_drt: 'Paper to Guam DRT',
  in_person_drt: 'In person at Guam DRT',
};

export const SSA_CHANNEL_LABELS: Record<W2cSsaChannel, string> = {
  efw2c_upload: 'EFW2C Upload (1,024-byte SSA file)',
  bso_direct_entry: 'BSO Direct Entry (W-2c Online, up to 25 forms)',
  paper_ssa: 'Paper SSA (Form W-2c / W-3c)',
  not_applicable_guam_only: 'Not applicable (Guam DRT only)',
};

export function emptyValues(): W2cValues {
  return {
    first_name: '',
    middle_name: '',
    last_name: '',
    suffix: '',
    wages_tips_other_comp: '0.00',
    guam_income_tax_withheld: '0.00',
    social_security_wages: '0.00',
    social_security_tax_withheld: '0.00',
    medicare_wages_tips: '0.00',
    medicare_tax_withheld: '0.00',
    social_security_tips: '0.00',
    nonqualified_plans: '0.00',
    box12: {},
    box13: { statutory_employee: false, retirement_plan: false, third_party_sick_pay: false },
    box14b: [],
  };
}

/** Parses a non-negative dollar string with at most 2 decimals into integer cents. */
export function parseCents(value: string): number | null {
  const raw = value.trim().replace(/^\$/, '');
  if (raw === '') return 0;
  // Commas only between thousands, matching the API ("100,00" is refused).
  if (!/^(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?$/.test(raw)) return null;
  const text = raw.replace(/,/g, '');
  const match = /^(\d+)(?:\.(\d{1,2}))?$/.exec(text);
  if (!match) return null;
  const cents = Number(match[1]) * 100 + Number((match[2] ?? '').padEnd(2, '0'));
  return Number.isSafeInteger(cents) ? cents : null;
}

export function formatCents(cents: number, { signed = false } = {}): string {
  const negative = cents < 0;
  const abs = Math.abs(cents);
  const whole = Math.floor(abs / 100).toLocaleString('en-US');
  const text = `$${whole}.${String(abs % 100).padStart(2, '0')}`;
  if (negative) return `-${text}`;
  return signed && cents > 0 ? `+${text}` : text;
}

export function formatMoney(value: string | undefined, options: { signed?: boolean } = {}): string {
  const negative = (value ?? '').trim().startsWith('-');
  const cents = parseCents((value ?? '0').replace(/^-/, ''));
  if (cents === null) return value ?? '';
  return formatCents(negative ? -cents : cents, options);
}

export interface W2cDeltaRow {
  key: string;
  label: string;
  before: string;
  after: string;
  difference: string | null;
  invalid?: boolean;
}

function sameList(left: string[], right: string[]): boolean {
  const sortedRight = [...right].sort();
  return left.length === right.length && [...left].sort().every((value, index) => value === sortedRight[index]);
}

/** Live Previously Reported / Correct / Difference rows for changed fields only. */
export function deltaRows(before: W2cValues, after: W2cValues): W2cDeltaRow[] {
  const rows: W2cDeltaRow[] = [];
  NAME_FIELDS.forEach((field) => {
    if (before[field].trim() !== after[field].trim()) {
      rows.push({ key: field, label: FIELD_LABELS[field], before: before[field] || '(blank)', after: after[field] || '(blank)', difference: null });
    }
  });
  MONEY_FIELDS.forEach((field) => {
    const left = parseCents(before[field]);
    const right = parseCents(after[field]);
    if (left === null || right === null) {
      rows.push({ key: field, label: FIELD_LABELS[field], before: before[field], after: after[field], difference: null, invalid: true });
    } else if (left !== right) {
      rows.push({ key: field, label: FIELD_LABELS[field], before: formatCents(left), after: formatCents(right), difference: formatCents(right - left, { signed: true }) });
    }
  });
  const codes = Array.from(new Set([...Object.keys(before.box12), ...Object.keys(after.box12)])).sort();
  codes.forEach((code) => {
    const left = parseCents(before.box12[code] ?? '0');
    const right = parseCents(after.box12[code] ?? '0');
    if (left === null || right === null) {
      rows.push({ key: `box12:${code}`, label: `Box 12 code ${code}`, before: before.box12[code] ?? '', after: after.box12[code] ?? '', difference: null, invalid: true });
    } else if (left !== right) {
      rows.push({ key: `box12:${code}`, label: `Box 12 code ${code}`, before: formatCents(left), after: formatCents(right), difference: formatCents(right - left, { signed: true }) });
    }
  });
  BOX13_FIELDS.forEach((field) => {
    if (before.box13[field] !== after.box13[field]) {
      rows.push({
        key: `box13:${field}`,
        label: `Box 13 ${BOX13_LABELS[field].toLowerCase()}`,
        before: before.box13[field] ? 'Checked' : 'Not checked',
        after: after.box13[field] ? 'Checked' : 'Not checked',
        difference: null,
      });
    }
  });
  if (!sameList(before.box14b, after.box14b)) {
    rows.push({ key: 'box14b', label: FIELD_LABELS.box14b, before: before.box14b.join(', ') || 'None', after: after.box14b.join(', ') || 'None', difference: null });
  }
  return rows;
}

/** Normalized Box 12 codes entered more than once, checked before zero rows are dropped. */
export function duplicateBox12Codes(codes: string[]): string[] {
  const seen = new Set<string>();
  const duplicates = new Set<string>();
  codes.map((code) => code.trim().toUpperCase()).filter(Boolean).forEach((code) => {
    if (seen.has(code)) duplicates.add(code);
    seen.add(code);
  });
  return Array.from(duplicates).sort();
}

export function isValidSsnInput(value: string): boolean {
  return /^\d{9}$/.test(value.replace(/[\s-]/g, ''));
}

/** Hides SSN-shaped digits in text the W-2c workspace did not validate (proof file names, filing confirmation numbers). */
export function redactSsnText(value: string | null | undefined): string {
  return (value ?? '').replace(/(?<!\d)(?:\d{3}[-\s]\d{2}[-\s]\d{4}|\d{9})(?!\d)/g, '[REDACTED]');
}

export function fieldLabel(field: string): string {
  return (FIELD_LABELS as Record<string, string>)[field] ?? field.replace(/_/g, ' ');
}

/** Box 12 entries as a sorted editable list. */
export function box12Entries(box12: Record<string, string>): { code: string; amount: string }[] {
  return Object.keys(box12).sort().map((code) => ({ code, amount: box12[code] }));
}

export function box12FromEntries(entries: { code: string; amount: string }[]): Record<string, string> {
  return entries.reduce<Record<string, string>>((acc, entry) => {
    const code = entry.code.trim().toUpperCase();
    if (code) acc[code] = entry.amount.trim();
    return acc;
  }, {});
}
