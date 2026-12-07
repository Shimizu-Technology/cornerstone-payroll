import { ApiError } from '@/services/api';
import type { TaxClientType, TaxFilingStatus, TaxImportMode } from '@/services/tax-practice';

export const TAX_HOME_PATH = '/tax/clients';
export const taxClientPath = (id: number, tab?: string) => `/tax/clients/${id}${tab ? `/${tab}` : ''}`;
export const TAX_SETUP_PATH = '/settings/tax-practice';
/**
 * Every Tax Practice sessionStorage key starts with "tax-practice:" (sign-out
 * clears them all) and names the user and organization, so another sign-in
 * or organization on the same computer never sees them.
 */
export interface TaxStorageScope { user_id: number; organization_id: number }

const storageKey = (scope: TaxStorageScope, name: string) => `tax-practice:${scope.user_id}:${scope.organization_id}:${name}`;

/** Where "All clients" returns, so a client page goes back to the same search and filters (UX-05). */
export const clientListReturnKey = (scope: TaxStorageScope) => storageKey(scope, 'client-list-search');

/** The unsaved new-client draft. It never holds a date of birth or bank number. */
export const newClientDraftKey = (scope: TaxStorageScope) => storageKey(scope, 'new-client-draft');

export function clientListReturnPath(scope: TaxStorageScope): string {
  try {
    const search = globalThis.sessionStorage?.getItem(clientListReturnKey(scope));
    return `${TAX_HOME_PATH}${search ?? ''}`;
  } catch {
    return TAX_HOME_PATH;
  }
}
export const taxSetupPath = (organizationId?: number | null) =>
  organizationId ? `${TAX_SETUP_PATH}?organization=${organizationId}` : TAX_SETUP_PATH;

export const CLIENT_TYPE_LABELS: Record<TaxClientType, string> = { individual: 'Individual', business: 'Business' };

export const FILING_STATUS_LABELS: Record<TaxFilingStatus, string> = {
  single: 'Single',
  married_filing_jointly: 'Married filing jointly',
  married_filing_separately: 'Married filing separately',
  head_of_household: 'Head of household',
  qualifying_surviving_spouse: 'Qualifying surviving spouse',
};

export const IMPORT_MODE_LABELS: Record<TaxImportMode, { label: string; detail: string }> = {
  onboarding: { label: 'Add my client list', detail: 'Your practice’s own clients. The usual choice.' },
  sample_onboarding: { label: 'Sample or practice list', detail: 'Made-up clients for training or a demo.' },
  live_migration: {
    label: 'Move clients from another system',
    detail: 'Real client records moved from another tax system. Not allowed in a demo organization.',
  },
};

export const RETURN_TYPE_LABELS: Record<string, string> = {
  individual: 'Individual', business: 'Business', amended: 'Amended', prior_year: 'Prior year',
  extension: 'Extension', notice: 'Notice response', other: 'Other',
};

export const JURISDICTION_LABELS: Record<string, string> = {
  guam: 'Guam (DRT)', federal: 'Federal (IRS)', both: 'Guam and federal', other: 'Other agency',
};

/** Columns the importer accepts, in template order. */
export const IMPORT_TEMPLATE_COLUMNS = [
  'client_type', 'first_name', 'last_name', 'business_name', 'email', 'phone', 'mailing_address', 'filing_status',
  'notification_preference', 'spouse_name', 'has_tax_returns', 'is_new_client', 'has_prior_year_return',
  'has_crypto_transactions', 'denied_eic_actc', 'denied_eic_actc_year', 'changes_from_prior_year', 'other_income', 'comments',
];

/** A template with one fictional example row per client type. */
export function importTemplateCsv(): string {
  const rows = [
    IMPORT_TEMPLATE_COLUMNS,
    ['individual', 'Sample', 'Taxpayer', '', 'sample.taxpayer@example.com', '671-555-0100', '123 Example Street', 'single', 'email', '', 'yes', 'yes', 'no', 'no', 'no', '', '', '', ''],
    ['business', '', '', 'Example Trading LLC', 'office@example.com', '671-555-0101', 'PO Box 100', '', 'email', '', 'yes', 'yes', 'no', 'no', 'no', '', '', '', ''],
  ];
  return rows.map((row) => row.join(',')).join('\n') + '\n';
}

export function errorCode(error: unknown): string | undefined {
  if (!(error instanceof ApiError)) return undefined;
  const data = error.data;
  return data && typeof data === 'object' && typeof (data as { code?: unknown }).code === 'string'
    ? (data as { code: string }).code
    : undefined;
}

/** Field validation messages the Tax API returns with a 422, joined into one sentence. */
export function validationMessage(error: unknown, fallback: string): string {
  if (!(error instanceof ApiError)) return fallback;
  const data = error.data;
  const errors = data && typeof data === 'object' ? (data as { errors?: unknown }).errors : undefined;
  if (Array.isArray(errors) && errors.length > 0) return `${errors.map(String).join('. ')}.`.replace(/\.\.$/, '.');
  return error.message || fallback;
}

export type TaxAccessState =
  | 'support_view' | 'grant_required' | 'workspace_off' | 'second_factor' | 'sign_in_again'
  | 'organization' | 'unavailable' | 'admin_required' | 'signed_out' | 'error';

export interface TaxAccessProblem {
  state: TaxAccessState;
  title: string;
  detail: string;
  /** Whether trying again could help. */
  retry: boolean;
}

/** Why the Tax Practice workspace refused this session, and what to do next, in plain English. */
export function taxAccessProblem(error: unknown): TaxAccessProblem {
  const code = errorCode(error);
  const status = error instanceof ApiError ? error.status : 0;
  switch (code) {
    case 'tax_view_as_prohibited':
      return supportViewProblem;
    case 'tax_grant_required':
      return {
        state: 'grant_required',
        title: 'You don’t have Tax Practice access yet',
        detail: 'Every Tax Practice user needs their own Tax access, even organization and platform admins. Ask an organization admin to give you Tax access in Tax Practice setup.',
        retry: false,
      };
    case 'tax_workspace_off':
      return {
        state: 'workspace_off',
        title: 'Tax Practice isn’t turned on for your organization',
        detail: 'Your Tax access is ready, but the Tax Practice workspace is switched off. An organization admin can turn it on in Tax Practice setup once every readiness check passes.',
        retry: false,
      };
    case 'mfa_required':
    case 'mfa_enrollment_required':
      return {
        state: 'second_factor',
        title: 'Tax Practice needs two-step sign-in',
        detail: code === 'mfa_enrollment_required'
          ? 'Set up two-step sign-in on your account, then sign in again to open Tax Practice.'
          : 'Sign out and sign in again with your second step to open Tax Practice.',
        retry: false,
      };
    case 'sign_in_again':
    case 'session_revoked':
      return {
        state: 'sign_in_again',
        title: 'Sign in again to open Tax Practice',
        detail: 'This sign-in started before a change to your account, so it can’t open Tax Practice. Sign out, then sign in again.',
        retry: false,
      };
    case 'organization_forbidden':
      return {
        state: 'organization',
        title: 'This organization isn’t available',
        detail: 'Tax Practice can only open your own organization while it’s active. Ask an organization admin if this looks wrong.',
        retry: false,
      };
    case 'tax_isolation_unavailable':
      return {
        state: 'unavailable',
        title: 'Tax Practice is briefly unavailable',
        detail: 'Tax records are protected separately from payroll, and that protection couldn’t be confirmed just now. Nothing is lost. Try again in a few minutes.',
        retry: true,
      };
    case 'tax_admin_required':
      return {
        state: 'admin_required',
        title: 'This page is for Tax admins',
        detail: 'Your Tax access is for staff work. Ask a Tax admin for help, or go back to Tax clients.',
        retry: false,
      };
    default:
      break;
  }
  if (status === 401) {
    return { state: 'signed_out', title: 'Your sign-in has ended', detail: 'Sign in again to open Tax Practice.', retry: false };
  }
  if (status === 503) {
    return {
      state: 'unavailable', title: 'Tax Practice is briefly unavailable',
      detail: 'Nothing is lost. Try again in a few minutes.', retry: true,
    };
  }
  return {
    state: 'error', title: 'Tax Practice couldn’t load',
    detail: 'Check your connection and try again.', retry: true,
  };
}

/** The same explanation for a refusal the web already knows from /auth/me, without asking the Tax API. */
export function localTaxAccessProblem(code: 'tax_grant_required' | 'tax_workspace_off'): TaxAccessProblem {
  return taxAccessProblem(new ApiError('', 403, undefined, { code }));
}

export const supportViewProblem: TaxAccessProblem = {
  state: 'support_view',
  title: 'Support views can’t open Tax Practice',
  detail: 'Tax records are protected by federal tax privacy rules, so nobody can open them while viewing as another person. Leave the support view and sign in as yourself to use Tax Practice.',
  retry: false,
};

/** "****-**-**" stays masked; any other value is a date to show. */
export function maskedOr(value: string | null | undefined, empty = 'Not on file'): string {
  return value ? value : empty;
}
