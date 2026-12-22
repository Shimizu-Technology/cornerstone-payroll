import type { Breadcrumb, BrowserOptions, ErrorEvent, EventHint } from '@sentry/react';
import {
  currentSurface,
  isAssistedW4Path,
  isSupportSession,
  type AnalyticsSurface,
} from '@/lib/analytics';

export interface SentryEnv {
  VITE_SENTRY_DSN?: string;
  VITE_APP_SURFACE?: string;
  VITE_DEPLOYMENT_ENV?: string;
  MODE?: string;
}

export interface SentryGateOptions {
  env?: SentryEnv;
  hostname?: string;
  pathname?: string;
  hasSupportToken?: boolean;
}

export interface SentryHookOptions {
  getPathname?: () => string;
  hasSupportToken?: boolean;
}

const REDACTED = '[REDACTED]';

// Keep these text patterns and REDACTION_ORDER identical to
// api/lib/sensitive_text_patterns.rb; an RSpec example compares the sources,
// flags and order. Both sides' tests read
// api/spec/fixtures/files/sentry_redaction_vectors.json.
//
// Emails and secrets (auth schemes, key/value secrets even when cut off before
// the closing quote, JWTs, vendor-prefixed keys) run first. Hex runs of 32+
// characters cover Tax Client Portal invite tokens and SHA-256 digests;
// base64url runs of 32+ mixing upper case, lower case and digits cover urlsafe
// tokens, except CamelCase class names. Document file names (any letters, up
// to four words before them) keep only their extension. Digit lookarounds catch
// prefixed, dotted and URL-encoded SSNs, EINs, 4-4-4 grouped account numbers
// (all-year runs excepted), phone numbers and 8+ digit runs. Every pattern
// stays linear on long inputs.
const BCRYPT_HASH_PATTERN =
  /\$2[aby]\$\d{2}\$[./A-Za-z0-9]{53}[^\s"'`,;)\]}>]*/g;
const EMAIL_PATTERN =
  /(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/g;
const AUTH_SCHEME_PATTERN =
  /\b(?:Bearer|Basic|Token)\s+[A-Za-z0-9_\-.~+/=]{8,}/gi;
const KEY_VALUE_SECRET_PATTERN =
  /["']?\b(?:api[_-]?key|access[_-]?key|secret(?:[_-]?key)?|password|passwd|pwd|token|auth(?:orization)?|cookie|session[_-]?id|ssn|ein|tin|routing(?:[_-]?number)?|account(?:[_-]?number)?)["']?\s*[:=]\s*(?!\[REDACTED)(?:"(?:\\.|[^"\\])*"?|'(?:\\.|[^'\\])*'?|[^\s"',;}\]]+)/gi;
const JWT_PATTERN =
  /(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/g;
const TOKEN_PREFIX_PATTERN =
  /\b(?:(?:sk|pk|re|whsec|ghp|gho|ghu|ghs|ghr|xox[baprs]|sess|inv|user)_[A-Za-z0-9_-]{6,}|(?:AKIA|ASIA)[A-Z0-9]{12,})\b/g;
const HEX_TOKEN_PATTERN =
  /(?<![0-9A-Za-z])(?:0x)?[0-9A-Fa-f]{32,}(?![0-9A-Za-z])/g;
const BASE64URL_TOKEN_PATTERN =
  /(?<![A-Za-z0-9_-])(?=[A-Za-z0-9_-]*\d)(?=[A-Za-z0-9_-]*[a-z])(?=[A-Za-z0-9_-]*[A-Z])[A-Za-z0-9_-]{32,}(?![A-Za-z0-9_-])/g;
const DOCUMENT_FILENAME_PATTERN =
  /(?<![\p{L}\p{N}._()-])(?:(?!(?:for|of|from|to|in|on|at|by|the|a|an|and|or|with|file|named|upload|uploaded|uploading|failed|scan|scanning|could|not|document|attachment|is|was)\s)[\p{L}\p{N}._()-]+ ){0,4}[\p{L}\p{N}._()-]+\.(pdf|jpe?g|png|gif|heic|heif|tiff?|webp|bmp|docx?|xlsx?|csv|txt|rtf|zip|qbo|qfx|ofx)(?![\p{L}\p{N}])/giu;
const URL_ENCODED_SSN_PATTERN =
  /(?<!\d)\d{3}(?:%20|%2D|%2E|\+)\d{2}(?:%20|%2D|%2E|\+)\d{4}(?!\d)/gi;
const SSN_PATTERN =
  /(?<!\d)(?:\d{3}[-\s]?\d{2}[-\s]?\d{4}|\d{3}\.\d{2}\.\d{4})(?!\d)/g;
const EIN_PATTERN =
  /(?<!\d)\d{2}[-\s]?\d{7}(?!\d)/g;
const GROUPED_ACCOUNT_PATTERN =
  /(?<!\d)\d{4}(?:[-\s]\d{4}){2,}(?!\d)/g;
const PHONE_PATTERN =
  /(?:\+?1[-.\s]?)?(?:\(\d{3}\)[-.\s]?|\b\d{3}[-.\s])\d{3}[-.\s]\d{4}\b/g;
const LONG_DIGIT_PATTERN =
  /(?<!\d)\d{8,}(?!\d)/g;
const DOCUMENT_EXTENSION_PATTERN =
  /\.(?:pdf|jpe?g|png|gif|heic|heif|tiff?|webp|bmp|docx?|xlsx?|csv|txt|rtf|zip|qbo|qfx|ofx)(?![\p{L}\p{N}])/iu;
const YEAR_RUN_PATTERN =
  /^(?:19|20)\d{2}(?:[-\s](?:19|20)\d{2})*$/;

// Tax Practice and Tax Client Portal fields (#983-#985). Keep identical to
// CornerstoneSentry::TAX_SENSITIVE_KEYS in api/config/initializers/sentry.rb.
export const TAX_SENSITIVE_KEYS = [
  'filename',
  'file_name',
  'client_display_name',
  'dependents',
  'income_sources',
  'other_income',
  'balance_due',
  'balance_due_cents',
  'filing_status',
  'irs_confirmation',
  'drt_confirmation',
  'notice_number',
  'checksum_sha256',
  'disclosure_text_sha256',
  'digest',
  'q',
  'search',
  'comments',
] as const;

// Normalized snake_case exact keys aligned with api/config/initializers/filter_parameter_logging.rb
// plus common frontend PII/compensation/banking/auth fields.
const SENSITIVE_EXACT_KEYS = new Set([
  'override_reason',
  'client_approval_disable_reason',
  'invite_nonce',
  'code',
  'state',
  'upload',
  'tin_fingerprint',
  'tin_encrypted',
  'review_notes',
  'w4_original_location',
  'w4_entries',
  'typed_name',
  'launch_grant',
  'file',
  'files',
  'note',
  'notes',
  'before_values',
  'after_values',
  'delta_values',
  'baseline_adjustments',
  'suffix',
  'values',
  'reason',
  'confirmation',
  'hidden_reason',
  'cc',
  'bcc',
  'recipients',
  'reply_to',
  'pin',
  'pin_confirmation',
  'tin',
  'contractor_ein',
  'ein',
  'company_ein',
  'employer_ein',
  'fein',
  'tax_id',
  'employer_identification_number',
  'phone',
  'mobile_phone',
  'work_phone',
  'home_phone',
  'contact_phone',
  'main_phone',
  'address',
  'address_line1',
  'address_line2',
  'street',
  'street_address',
  'mailing_address',
  'company_address',
  'company_address_line1',
  'company_address_line2',
  'company_city',
  'company_state',
  'company_zip',
  'city',
  'zip',
  'zip_code',
  'postal_code',
  'name',
  'first_name',
  'middle_name',
  'last_name',
  'name_suffix',
  'full_name',
  'legal_name',
  'preferred_name',
  'line1_name',
  'line2_business_name',
  'line5_address',
  'line6_city',
  'line6_zip',
  'line7_account_numbers',
  'signer_title',
  'employee_name',
  'employee_search',
  'payee_name',
  'contact_name',
  'filing_contact_name',
  'username',
  'date_of_birth',
  'birth_date',
  'birthdate',
  'dob',
  'pay_rate',
  'rate',
  'hourly_rate',
  'salary',
  'base_salary',
  'annual_salary',
  'salary_override',
  'salary_overrides',
  'gross_pay',
  'adjusted_gross',
  'net_pay',
  'regular_pay',
  'overtime_pay',
  'holiday_pay',
  'pto_pay',
  'sick_pay',
  'bonus',
  'bonuses',
  'commission',
  'tips',
  'tip_amount',
  'reported_tips',
  'tips_paid_out',
  'service_charge_wages',
  'non_taxable_pay',
  'qualified_overtime_compensation',
  'reimbursement',
  'amount',
  'deduction_amount',
  'original_amount',
  'default_amount',
  'default_percentage',
  'payment_amount',
  'loan_payment',
  'loan_payments',
  'loan_deduction',
  'loan_deductions',
  'named_loan_payments',
  'current_balance',
  'amount_applied',
  'additional_withholding',
  'additional_withholding_override',
  'withholding',
  'withholding_tax_adjustment',
  'withholding_tax_override',
  'income_tax_withholding_on_wages',
  'tax_withholding_30_percent',
  'corporate_estimated_tax',
  'income_tax_withholding_1099',
  'total_guam_withholding',
  'total_taxes_dollars',
  'total_taxes_cents',
  'pretax_deductions',
  'after_tax_deductions',
  'employee_taxes',
  'federal_income_tax',
  'social_security_tax',
  'medicare_tax',
  'employer_taxes',
  'employer_contributions',
  'total_payroll_cost',
  'line5a_ss_wages',
  'line5a_ss_combined_tax',
  'line5b_ss_tips',
  'line5b_ss_tips_combined_tax',
  'line5c_medicare_wages',
  'line5c_medicare_combined_tax',
  'line5d_add_medicare_wages',
  'line5d_add_medicare_tax',
  'line5e_total_ss_medicare',
  'line6_total_taxes_before_adj',
  'line7_adj_fractions_cents',
  'line10_total_taxes_after_adj',
  'line12_total_after_credits',
  'starting_balance',
  'opening_balance',
  'loan_amount',
  'wages',
  'ytd_gross',
  'ytd_net',
  'tax_amount',
  'allowances',
  'w4_dependent_credit',
  'w4_step4a_other_income',
  'w4_step4b_deductions',
  'w4_change_reason',
  'w4_source_reference',
  'original_filename',
  'storage_key',
  'retirement_rate',
  'roth_retirement_rate',
  'employer_retirement_match_rate',
  'employer_roth_match_rate',
  'traditional_rate',
  'traditional_amount',
  'roth_rate',
  'roth_amount',
  'eligible_compensation',
  'employer_match_rate',
  'employer_match_deferral_cap_rate',
  'employer_match_period_cap',
  'employer_match_annual_cap',
  'employer_match_ytd_before_system',
  'prior_year_fica_wages',
  'external_traditional_deferrals',
  'external_roth_deferrals',
  'eligible_compensation_before_system',
  'employer_additions_before_system',
  'non_roth_after_tax_before_system',
  'percentage',
  'relationship',
  'emergency_contact',
  'emergency_contacts',
  'emergency_contact_name',
  'emergency_contact_phone',
  'emergency_contact_relationship',
  'routing',
  'routing_number',
  'account',
  'account_number',
  'bank_account',
  'bank_name',
  'bank_address',
  'iban',
  'compliance',
  'correction_reason',
  'reason_summary',
  'reference_or_note',
  'proof_reference',
  'confirmation_number',
  'provider_label',
  'attestation_note',
  'void_reason',
  'form_8508_waiver',
  'exception_proof_reference',
  'drt_sibling_tracking',
  'ssa_external_original_reference',
  'drt_external_original_reference',
  'line_values',
  'verified_applied_deltas',
  'irs_disposition_metadata',
  'part4_explanation',
  'amended_schedule_b',
  'part2_certifications',
  'cawr_w2_certification',
  'line_43_protective_claim_explanation',
  'unpaid_assessment_reference',
  'prior_claim_reference',
  'irs_impermissible_notice_reference',
  'distinct_overpayment_note',
  'statute_extension_authority',
  'external_original_reference',
  'qualifying_postmark_proof',
  'tracking_or_receipt_reference',
  'underpayment_payment_reference',
  'lookback_eligible_payment_total',
  'statute_extension_recoverable_cap',
  'irs_disposition_reference',
  'disposition_reference',
  'mef_submission_id',
  'reject_codes',
  'mef_rejection',
  'authorization',
  'cookie',
  'cookies',
  'set_cookie',
  'ip_address',
  'location',
  'latitude',
  'longitude',
  'accuracy_meters',
  ...TAX_SENSITIVE_KEYS,
]);

const SENSITIVE_KEY_SEGMENTS = new Set([
  'name',
  'address',
  'phone',
  'dob',
  'pin',
  'tin',
  'ein',
  'fein',
  'ssn',
  'otp',
  'cvv',
  'cvc',
  'rate',
  'amount',
  'routing',
  'account',
  'accounts',
  'password',
  'passwd',
  'secret',
  'token',
  'cookie',
  'cookies',
  'authorization',
  'street',
  'city',
  'zip',
  'postal',
  'salary',
  'wages',
  'bonus',
  'bonuses',
  'commission',
  'tips',
  'reimbursement',
  'withholding',
  'deduction',
  'deductions',
  'note',
  'notes',
  'iban',
]);

const SENSITIVE_KEY_SUBSTRING_PATTERN =
  /(?:passw|email|secret|token|ticket|crypt|salt|certificate|ssn|cvv|cvc|birth|iban|fein|withholding|salary|wages|gross_pay|net_pay|pay_rate|bank_name|bank_account|routing_number|account_number)/;

const BREADCRUMB_URL_KEYS = new Set(['url', 'path', 'from', 'to']);
const BREADCRUMB_DROPPED_KEYS = new Set([
  'headers',
  'request_headers',
  'response_headers',
  'body',
  'request_body',
  'response_body',
  'cookies',
]);

const API_ERROR_NAMES = new Set(['ApiError', 'KioskApiError']);

export function normalizeKey(key: string): string {
  return key
    .trim()
    .replace(/([a-z0-9])([A-Z])/g, '$1_$2')
    .replace(/([A-Z]+)([A-Z][a-z])/g, '$1_$2')
    .replace(/[-\s.]+/g, '_')
    .replace(/_+/g, '_')
    .replace(/^_|_$/g, '')
    .toLowerCase();
}

export function isSensitiveKey(rawKey: string): boolean {
  const normalized = normalizeKey(rawKey);
  if (!normalized) return false;
  if (SENSITIVE_EXACT_KEYS.has(normalized)) return true;
  if (normalized.endsWith('_key')) return true;
  if (SENSITIVE_KEY_SUBSTRING_PATTERN.test(normalized)) return true;
  return normalized.split('_').some((segment) => SENSITIVE_KEY_SEGMENTS.has(segment));
}

export function isLocalHostname(hostname: string): boolean {
  const normalized = hostname.trim().toLowerCase().replace(/\.$/, '');
  return (
    normalized === 'localhost' ||
    normalized === '127.0.0.1' ||
    normalized === '::1' ||
    normalized === '[::1]' ||
    normalized.endsWith('.localhost')
  );
}

function currentPathname(options: SentryHookOptions = {}): string {
  if (options.getPathname) return options.getPathname();
  return typeof window !== 'undefined' ? window.location?.pathname ?? '' : '';
}

function isBlockedRuntimeContext(options: SentryHookOptions = {}): boolean {
  if (isSupportSession(options.hasSupportToken)) return true;
  return isAssistedW4Path(currentPathname(options));
}

function isAssistedW4Url(rawUrl: unknown): boolean {
  if (typeof rawUrl !== 'string' || !rawUrl.trim()) return false;
  return isAssistedW4Path(rawUrl.replace(/^https?:\/\/[^/]+/i, ''));
}

export function shouldEnableSentry(options: SentryGateOptions = {}): boolean {
  const env = options.env ?? (import.meta.env as SentryEnv);
  const dsn = env.VITE_SENTRY_DSN?.trim();
  const mode = env.MODE ?? '';
  const deploymentEnv = env.VITE_DEPLOYMENT_ENV?.trim();
  const hostname =
    options.hostname ?? (typeof window !== 'undefined' ? window.location?.hostname ?? '' : '');
  const pathname =
    options.pathname ?? (typeof window !== 'undefined' ? window.location?.pathname ?? '' : '');

  if (!dsn) return false;
  if (mode === 'test') return false;
  if (deploymentEnv === 'local') return false;
  if (isSupportSession(options.hasSupportToken)) return false;
  if (!hostname.trim() || isLocalHostname(hostname)) return false;
  if (isAssistedW4Path(pathname)) return false;

  return true;
}

// CamelCase class names (EmployeeW4AssistedSessionsController) are letters and
// digits only, with long lower-case runs (averaging 4+ letters); random tokens
// aren't.
export function isIdentifierLike(match: string): boolean {
  if (/[^A-Za-z0-9]/.test(match)) return false;
  const runs = match.match(/[a-z]+/g) ?? [];
  return runs.length > 0 && runs.reduce((sum, run) => sum + run.length, 0) >= 4 * runs.length;
}

export const REDACTION_ORDER = [
  ['BCRYPT_HASH_PATTERN', BCRYPT_HASH_PATTERN],
  ['EMAIL_PATTERN', EMAIL_PATTERN],
  ['AUTH_SCHEME_PATTERN', AUTH_SCHEME_PATTERN],
  ['KEY_VALUE_SECRET_PATTERN', KEY_VALUE_SECRET_PATTERN],
  ['JWT_PATTERN', JWT_PATTERN],
  ['TOKEN_PREFIX_PATTERN', TOKEN_PREFIX_PATTERN],
  ['HEX_TOKEN_PATTERN', HEX_TOKEN_PATTERN],
  ['BASE64URL_TOKEN_PATTERN', BASE64URL_TOKEN_PATTERN],
  ['DOCUMENT_FILENAME_PATTERN', DOCUMENT_FILENAME_PATTERN],
  ['URL_ENCODED_SSN_PATTERN', URL_ENCODED_SSN_PATTERN],
  ['SSN_PATTERN', SSN_PATTERN],
  ['EIN_PATTERN', EIN_PATTERN],
  ['GROUPED_ACCOUNT_PATTERN', GROUPED_ACCOUNT_PATTERN],
  ['PHONE_PATTERN', PHONE_PATTERN],
  ['LONG_DIGIT_PATTERN', LONG_DIGIT_PATTERN],
] as const;


// Applies one shared pattern. A few keep part of their match: CamelCase class
// names, a run of years, and a document's extension.
function applyPattern(text: string, name: string, pattern: RegExp): string {
  switch (name) {
    case 'BASE64URL_TOKEN_PATTERN':
      return text.replace(pattern, (match) => (isIdentifierLike(match) ? match : REDACTED));
    case 'DOCUMENT_FILENAME_PATTERN':
      return DOCUMENT_EXTENSION_PATTERN.test(text) ? text.replace(pattern, `${REDACTED}.$1`) : text;
    case 'GROUPED_ACCOUNT_PATTERN':
      return text.replace(pattern, (match) => (YEAR_RUN_PATTERN.test(match) ? match : REDACTED));
    default:
      return text.replace(pattern, REDACTED);
  }
}

export function redactSensitiveText(value: string): string {
  return REDACTION_ORDER.reduce((text, [name, pattern]) => applyPattern(text, name, pattern), value);
}

export function stripUrlQuery(rawUrl: string): string {
  const withoutQuery = rawUrl.split(/[?#]/, 1)[0] ?? '';
  return redactSensitiveText(withoutQuery);
}

/**
 * Keeps the path and query keys; every query value becomes [REDACTED] and the
 * fragment (which can carry an invite #token=) is dropped.
 */
export function redactUrlQuery(rawUrl: string): string {
  const withoutFragment = rawUrl.split('#', 1)[0] ?? '';
  const queryStart = withoutFragment.indexOf('?');
  if (queryStart === -1) return redactSensitiveText(withoutFragment);

  const path = redactSensitiveText(withoutFragment.slice(0, queryStart));
  const query = withoutFragment.slice(queryStart + 1);
  if (!query) return path;

  const redactedQuery = query
    .split('&')
    .map((pair) => {
      const separator = pair.indexOf('=');
      return separator === -1 ? REDACTED : `${redactSensitiveText(pair.slice(0, separator))}=${REDACTED}`;
    })
    .join('&');
  return `${path}?${redactedQuery}`;
}

const TRACE_CONTEXT_ID_PATTERNS: Record<string, RegExp> = {
  trace_id: /^[0-9a-f]{32}$/,
  span_id: /^[0-9a-f]{16}$/,
  parent_span_id: /^[0-9a-f]{16}$/,
};

// Trace and span IDs are opaque hex that the token pattern would otherwise
// redact; keep well-formed ones so Sentry can still link events.
function restoreTraceIds(scrubbed: unknown, original: unknown): unknown {
  if (!scrubbed || typeof scrubbed !== 'object' || !original || typeof original !== 'object') {
    return scrubbed;
  }
  const originalTrace = (original as Record<string, unknown>).trace;
  const scrubbedTrace = (scrubbed as Record<string, unknown>).trace;
  if (!originalTrace || typeof originalTrace !== 'object' || !scrubbedTrace || typeof scrubbedTrace !== 'object') {
    return scrubbed;
  }
  for (const [key, pattern] of Object.entries(TRACE_CONTEXT_ID_PATTERNS)) {
    const value = (originalTrace as Record<string, unknown>)[key];
    if (typeof value === 'string' && pattern.test(value)) {
      (scrubbedTrace as Record<string, unknown>)[key] = value;
    }
  }
  return scrubbed;
}

function scrubUnknown(value: unknown, depth = 0, ancestors = new Set<object>()): unknown {
  if (depth > 8) return REDACTED;
  if (typeof value === 'string') return redactSensitiveText(value);
  if (Array.isArray(value)) {
    if (ancestors.has(value)) return REDACTED;
    ancestors.add(value);
    try {
      return value.map((item) => scrubUnknown(item, depth + 1, ancestors));
    } finally {
      ancestors.delete(value);
    }
  }
  if (value && typeof value === 'object') {
    if (ancestors.has(value)) return REDACTED;
    ancestors.add(value);
    try {
      const out: Record<string, unknown> = {};
      for (const [key, entry] of Object.entries(value as Record<string, unknown>)) {
        if (isSensitiveKey(key)) {
          out[key] = REDACTED;
        } else {
          out[key] = scrubUnknown(entry, depth + 1, ancestors);
        }
      }
      return out;
    } finally {
      ancestors.delete(value);
    }
  }
  return value;
}

interface ApiErrorDescriptor {
  name: string;
  status: number | null;
  message: string;
}

function asApiErrorDescriptor(value: unknown): ApiErrorDescriptor | null {
  if (!value || typeof value !== 'object') return null;
  const candidate = value as { name?: unknown; status?: unknown; message?: unknown };
  if (typeof candidate.name !== 'string' || !API_ERROR_NAMES.has(candidate.name)) {
    return null;
  }
  const status =
    typeof candidate.status === 'number' && Number.isFinite(candidate.status)
      ? candidate.status
      : null;
  const message = typeof candidate.message === 'string' ? candidate.message : '';
  return { name: candidate.name, status, message };
}

function extractApiErrors(originalException: unknown): ApiErrorDescriptor[] {
  const found: ApiErrorDescriptor[] = [];
  const seen = new Set<object>();
  let current: unknown = originalException;

  while (current && typeof current === 'object' && !seen.has(current)) {
    seen.add(current);
    const descriptor = asApiErrorDescriptor(current);
    if (descriptor) found.push(descriptor);
    current = (current as { cause?: unknown }).cause;
  }

  return found;
}

function formatApiErrorLabel(name: string, status: number | null): string {
  return status !== null ? `${name} ${status}` : name;
}

function scrubSerializedApiError(
  serialized: unknown,
  fallbackLabel: string,
  depth = 0,
): unknown {
  if (depth > 4 || !serialized || typeof serialized !== 'object' || Array.isArray(serialized)) {
    return serialized;
  }
  const record = serialized as Record<string, unknown>;
  const out: Record<string, unknown> = { ...record };
  const status =
    typeof record.status === 'number' && Number.isFinite(record.status) ? record.status : null;
  const name = typeof record.name === 'string' && API_ERROR_NAMES.has(record.name) ? record.name : null;
  const label = name ? formatApiErrorLabel(name, status) : fallbackLabel;

  if (typeof out.message === 'string') {
    out.message = label;
  }
  if ('details' in out) {
    out.details = REDACTED;
  }
  if ('data' in out) {
    out.data = REDACTED;
  }
  if (out.cause && typeof out.cause === 'object') {
    out.cause = scrubSerializedApiError(out.cause, fallbackLabel, depth + 1);
  }
  return out;
}

export function createBeforeBreadcrumb(
  options: SentryHookOptions = {},
): (breadcrumb: Breadcrumb) => Breadcrumb | null {
  return (breadcrumb) => {
    try {
      if (!breadcrumb) return null;
      if (isBlockedRuntimeContext(options)) return null;
      if (breadcrumb.category === 'console' || breadcrumb.category?.startsWith('ui.')) {
        return null;
      }

      const next: Breadcrumb = { ...breadcrumb };
      if (typeof next.message === 'string') {
        next.message = redactSensitiveText(next.message);
      }

      if (next.data && typeof next.data === 'object') {
        const cleanedData: Record<string, unknown> = {};
        for (const [key, value] of Object.entries(next.data)) {
          if (BREADCRUMB_DROPPED_KEYS.has(key.toLowerCase())) continue;
          if (BREADCRUMB_URL_KEYS.has(key) && typeof value === 'string') {
            if (isAssistedW4Url(value)) return null;
            cleanedData[key] = redactUrlQuery(value);
          } else if (isSensitiveKey(key)) {
            cleanedData[key] = REDACTED;
          } else {
            cleanedData[key] = scrubUnknown(value);
          }
        }
        next.data = cleanedData;
      }

      return next;
    } catch {
      return null;
    }
  };
}

export function createBeforeSend(
  options: SentryHookOptions & { surface?: AnalyticsSurface } = {},
): (event: ErrorEvent, hint?: EventHint) => ErrorEvent | null {
  const beforeBreadcrumb = createBeforeBreadcrumb({
    getPathname: options.getPathname,
    hasSupportToken: options.hasSupportToken,
  });

  return (event, hint) => {
    try {
      if (!event) return null;
      if (isBlockedRuntimeContext(options)) return null;
      if (isAssistedW4Url(event.request?.url)) return null;

      const apiErrors = extractApiErrors(hint?.originalException);
      const topApiError = asApiErrorDescriptor(hint?.originalException);
      const primaryApiError = topApiError ?? apiErrors[0] ?? null;

      const surface = options.surface ?? currentSurface();
      const scrubbedTags: Record<string, string | number | boolean | null | undefined> = {};
      if (event.tags && typeof event.tags === 'object') {
        for (const [key, val] of Object.entries(event.tags)) {
          if (isSensitiveKey(key)) {
            scrubbedTags[key] = REDACTED;
          } else if (typeof val === 'string') {
            scrubbedTags[key] = redactSensitiveText(val);
          } else {
            scrubbedTags[key] = val as string | number | boolean | null | undefined;
          }
        }
      }
      scrubbedTags.surface = surface;

      const next: ErrorEvent = {
        ...event,
        tags: scrubbedTags,
      };

      // Never send personal identifiers or IP addresses in event.user.
      if (next.user) {
        const opaqueUser: Record<string, unknown> = {};
        if (next.user.id !== undefined) opaqueUser.id = scrubUnknown(next.user.id);
        if ('role' in next.user && next.user.role !== undefined) {
          opaqueUser.role = scrubUnknown(next.user.role);
        }
        if (Object.keys(opaqueUser).length > 0) {
          next.user = opaqueUser;
        } else {
          delete next.user;
        }
      }

      if (typeof next.transaction === 'string') {
        next.transaction = stripUrlQuery(next.transaction);
      }

      if (Array.isArray(next.fingerprint)) {
        next.fingerprint = next.fingerprint.map((item) =>
          typeof item === 'string' ? redactSensitiveText(item) : String(scrubUnknown(item)),
        );
      }

      if (typeof next.message === 'string') {
        next.message = topApiError
          ? formatApiErrorLabel(topApiError.name, topApiError.status)
          : redactSensitiveText(next.message);
      }

      if (next.logentry) {
        next.logentry = {
          ...next.logentry,
          ...(typeof next.logentry.message === 'string'
            ? {
                message: topApiError
                  ? formatApiErrorLabel(topApiError.name, topApiError.status)
                  : redactSensitiveText(next.logentry.message),
              }
            : {}),
          ...(Array.isArray(next.logentry.params)
            ? { params: scrubUnknown(next.logentry.params) as unknown[] }
            : {}),
        };
      }

      if (next.exception?.values) {
        next.exception = {
          ...next.exception,
          values: next.exception.values.map((item) => {
            const isApiType = typeof item.type === 'string' && API_ERROR_NAMES.has(item.type);
            if (isApiType) {
              const matched =
                apiErrors.find((err) => err.name === item.type && err.message === item.value) ??
                apiErrors.find((err) => err.name === item.type) ??
                primaryApiError;
              return {
                ...item,
                value: formatApiErrorLabel(matched?.name ?? item.type ?? 'ApiError', matched?.status ?? null),
              };
            }
            if (topApiError && typeof item.value === 'string' && item.value === topApiError.message) {
              return {
                ...item,
                value: formatApiErrorLabel(topApiError.name, topApiError.status),
              };
            }
            return {
              ...item,
              ...(typeof item.value === 'string' ? { value: redactSensitiveText(item.value) } : {}),
            };
          }),
        };
      }

      if (next.request) {
        const cleanedRequest: NonNullable<ErrorEvent['request']> = {};
        if (typeof next.request.url === 'string') {
          cleanedRequest.url = redactUrlQuery(next.request.url);
        }
        if (typeof next.request.method === 'string') {
          cleanedRequest.method = next.request.method;
        }
        next.request = cleanedRequest;
      }

      if (next.extra) {
        const scrubbedExtra = scrubUnknown(next.extra) as Record<string, unknown>;
        if (primaryApiError && '__serialized__' in scrubbedExtra) {
          scrubbedExtra.__serialized__ = scrubSerializedApiError(
            scrubbedExtra.__serialized__,
            formatApiErrorLabel(primaryApiError.name, primaryApiError.status),
          );
        }
        next.extra = scrubbedExtra as ErrorEvent['extra'];
      }

      if (next.contexts) {
        next.contexts = restoreTraceIds(scrubUnknown(next.contexts), next.contexts) as ErrorEvent['contexts'];
      }

      if (Array.isArray(next.breadcrumbs)) {
        next.breadcrumbs = next.breadcrumbs
          .map((crumb) => beforeBreadcrumb(crumb))
          .filter((crumb): crumb is Breadcrumb => crumb !== null);
      }

      return next;
    } catch {
      return null;
    }
  };
}

// The SDK (./sentry-sdk) loads only when Sentry is enabled; nothing here imports it statically.
export type SentrySdk = typeof import('./sentry-sdk');

export function buildSentryConfig(
  options: SentryHookOptions & {
    env?: SentryEnv;
    surface?: AnalyticsSurface;
    /** The loaded SDK, for the DOM-free breadcrumbs integration. */
    sdk?: Pick<SentrySdk, 'breadcrumbsIntegration'>;
  } = {},
): BrowserOptions {
  const env = options.env ?? (import.meta.env as SentryEnv);
  const surface = options.surface ?? currentSurface(env);
  const dsn = env.VITE_SENTRY_DSN?.trim();
  const environment = env.VITE_DEPLOYMENT_ENV?.trim() || env.MODE?.trim() || 'production';

  return {
    dsn,
    environment,
    // In @sentry/react v11, `dataCollection` replaces `sendDefaultPii` and defaults
    // categories to true; explicitly disable every data collection category.
    dataCollection: {
      userInfo: false,
      cookies: false,
      httpHeaders: { request: false, response: false },
      httpBodies: [],
      urlQueryParams: false,
      graphQL: { document: false, variables: false },
      genAI: { inputs: false, outputs: false },
      mcp: { inputs: false, outputs: false },
      databaseQueryData: false,
      queues: false,
      stackFrameVariables: false,
    },
    tracesSampleRate: 0,
    replaysSessionSampleRate: 0,
    replaysOnErrorSampleRate: 0,
    tracePropagationTargets: [],
    sendClientReports: false,
    initialScope: {
      tags: { surface },
    },
    integrations: (defaults) =>
      defaults
        .filter(
          (integration) =>
            integration.name !== 'Console' &&
            integration.name !== 'Breadcrumbs' &&
            integration.name !== 'Replay',
        )
        .concat(options.sdk ? [options.sdk.breadcrumbsIntegration({ dom: false })] : []),
    beforeSend: createBeforeSend({
      surface,
      getPathname: options.getPathname,
      hasSupportToken: options.hasSupportToken,
    }),
    beforeBreadcrumb: createBeforeBreadcrumb({
      getPathname: options.getPathname,
      hasSupportToken: options.hasSupportToken,
    }),
    beforeSendLog: () => null,
  };
}

let initialized = false;
let sdk: SentrySdk | null = null;
// Errors reported while the SDK is still loading, sent once it has (a few at most).
let pending: Array<(loaded: SentrySdk) => void> | null = null;
const MAX_PENDING_REPORTS = 20;

function sendSafely(loaded: SentrySdk, send: (loaded: SentrySdk) => void): void {
  try {
    send(loaded);
  } catch {
    // Reporting must never break the page, or stop the next report.
  }
}

function report(send: (loaded: SentrySdk) => void): void {
  // Same rule as beforeSend: nothing from a support view or assisted W-4 signing, not even queued.
  if (isBlockedRuntimeContext()) return;
  if (sdk) sendSafely(sdk, send);
  else if (pending && pending.length < MAX_PENDING_REPORTS) pending.push(send);
}

/** Hands a loaded SDK to the reporters below; initSentry does this once the SDK loads. */
export function attachSentrySdk(loaded: SentrySdk | null): void {
  sdk = loaded;
  const queued = pending ?? [];
  pending = null;
  if (loaded) for (const send of queued) sendSafely(loaded, send);
}

/**
 * Drops reports still waiting for the SDK. Called when the signed-in person
 * changes or signs out in this tab, so nothing from one session is sent after it.
 */
export function clearPendingSentryReports(): void {
  if (pending) pending.length = 0;
}

/**
 * Reports an error to Sentry. Until Sentry has loaded, and always when no DSN
 * is configured, this does nothing (an error reported while it loads is sent
 * once it has). Scrubbing is the SDK's beforeSend, so it applies either way.
 */
export function captureException(error: unknown, hint?: Parameters<SentrySdk['captureException']>[1]): void {
  report((loaded) => { loaded.captureException(error, hint); });
}

/** What an error boundary reports: the error with React's component stack as its cause, as Sentry's own boundary does. */
export function captureBoundaryError(error: unknown, componentStack: string, handled: boolean): void {
  report((loaded) => {
    loaded.captureReactException(error, { componentStack }, { mechanism: { handled, type: 'auto.function.react.error_boundary' } });
  });
}

export function initSentry(
  options: SentryGateOptions & {
    surface?: AnalyticsSurface;
    client?: Pick<SentrySdk, 'init'>;
  } = {},
): boolean {
  const isCustomCall = Boolean(
    options.client ||
      options.env ||
      options.hostname !== undefined ||
      options.pathname !== undefined ||
      options.hasSupportToken !== undefined,
  );

  if (!isCustomCall && initialized) {
    return true;
  }

  if (!shouldEnableSentry(options)) {
    return false;
  }

  const configFor = (loaded?: Pick<SentrySdk, 'breadcrumbsIntegration'>) => buildSentryConfig({
    env: options.env,
    surface: options.surface,
    hasSupportToken: options.hasSupportToken,
    sdk: loaded,
  });
  if (options.client) {
    options.client.init(configFor());
  } else {
    // Only now, with a DSN and outside local hosts and support views, does the SDK download.
    pending = pending ?? [];
    // A failed download, or an init that throws, leaves Sentry off and drops the queue.
    void import('./sentry-sdk').then((loaded) => {
      loaded.init(configFor(loaded));
      attachSentrySdk(loaded);
    }).catch(() => {
      pending = null;
    });
  }

  if (!isCustomCall) {
    initialized = true;
  }
  return true;
}
