import api, { ApiError } from '@/services/api';
import type { NonEmployeeCheckType } from '@/types';

// Saved payees and payment templates for standalone payments (Checks &
// payments Phase D). Listing, prefilling and "Add new" payee need payroll
// operations; everything else needs client check settings, which the list
// responses report as `can_manage`.

export type TemplatePeriodKind = 'none' | 'month' | 'quarter' | 'year';

export interface CheckPayee {
  id: number;
  name: string;
  default_check_type: NonEmployeeCheckType | null;
  active: boolean;
  deactivated_at: string | null;
  lock_version: number;
  created_at: string;
  updated_at: string;
  /** Only on list responses (and 409 stale_object responses). */
  active_template_count?: number;
}

export interface CheckPaymentTemplate {
  id: number;
  name: string;
  check_payee_id: number;
  payee_name: string;
  payee_active: boolean;
  check_type: NonEmployeeCheckType;
  payment_period_type: TemplatePeriodKind;
  memo_pattern: string | null;
  /** The memo for the period a new payment would default to today. */
  memo_example: string | null;
  default_description: string | null;
  active: boolean;
  deactivated_at: string | null;
  lock_version: number;
  created_at: string;
  updated_at: string;
}

export interface CheckPaymentPrefill {
  check_payment_template_id: number;
  check_payee_id: number;
  payable_to: string;
  check_type: NonEmployeeCheckType;
  payment_period_type: TemplatePeriodKind;
  tax_year: number | null;
  tax_month: number | null;
  tax_quarter: number | null;
  memo: string | null;
  description: string | null;
  /** True when no period was given and the server chose the last full one. */
  period_defaulted: boolean;
}

export interface CheckPayeeInput {
  name?: string;
  default_check_type?: NonEmployeeCheckType | '' | null;
  lock_version?: number;
}

export interface CheckPaymentTemplateInput {
  name?: string;
  check_payee_id?: number;
  check_type?: NonEmployeeCheckType;
  payment_period_type?: TemplatePeriodKind;
  memo_pattern?: string;
  default_description?: string;
  lock_version?: number;
}

export interface PrefillPeriod {
  tax_year?: number;
  tax_month?: number;
  tax_quarter?: number;
}

const PAYEES = '/admin/check_payees';
const TEMPLATES = '/admin/check_payment_templates';

export const checkPayeesApi = {
  /** `companyId` pins the request to one client, for a form that must not read another's list. */
  list: (options: { includeInactive?: boolean; q?: string; signal?: AbortSignal; companyId?: number } = {}) =>
    api.get<{ check_payees: CheckPayee[]; can_manage: boolean }>(
      PAYEES,
      { include_inactive: options.includeInactive ? 'true' : undefined, q: options.q?.trim() || undefined },
      { signal: options.signal, ...(options.companyId ? { companyId: options.companyId } : {}) },
    ),
  /** "Add new". Naming an active saved payee again returns it with `existing: true`. */
  create: (input: CheckPayeeInput) =>
    api.post<{ check_payee: CheckPayee; existing: boolean }>(PAYEES, { check_payee: input }),
  update: (id: number, input: CheckPayeeInput & { lock_version: number }) =>
    api.patch<{ check_payee: CheckPayee }>(`${PAYEES}/${id}`, { check_payee: input }),
  deactivate: (id: number, lockVersion: number) =>
    api.post<{ check_payee: CheckPayee }>(`${PAYEES}/${id}/deactivate`, { lock_version: lockVersion }),
  reactivate: (id: number, lockVersion: number) =>
    api.post<{ check_payee: CheckPayee }>(`${PAYEES}/${id}/reactivate`, { lock_version: lockVersion }),
};

export const checkPaymentTemplatesApi = {
  list: (options: { includeInactive?: boolean; signal?: AbortSignal; companyId?: number } = {}) =>
    api.get<{ check_payment_templates: CheckPaymentTemplate[]; memo_placeholders: string[]; can_manage: boolean }>(
      TEMPLATES,
      { include_inactive: options.includeInactive ? 'true' : undefined },
      { signal: options.signal, ...(options.companyId ? { companyId: options.companyId } : {}) },
    ),
  create: (input: CheckPaymentTemplateInput) =>
    api.post<{ check_payment_template: CheckPaymentTemplate }>(TEMPLATES, { check_payment_template: input }),
  update: (id: number, input: CheckPaymentTemplateInput & { lock_version: number }) =>
    api.patch<{ check_payment_template: CheckPaymentTemplate }>(`${TEMPLATES}/${id}`, { check_payment_template: input }),
  deactivate: (id: number, lockVersion: number) =>
    api.post<{ check_payment_template: CheckPaymentTemplate }>(`${TEMPLATES}/${id}/deactivate`, { lock_version: lockVersion }),
  reactivate: (id: number, lockVersion: number) =>
    api.post<{ check_payment_template: CheckPaymentTemplate }>(`${TEMPLATES}/${id}/reactivate`, { lock_version: lockVersion }),
  /** Reads only: creates no payment and reserves no check number. */
  prefill: (id: number, period: PrefillPeriod = {}, options: { signal?: AbortSignal; companyId?: number } = {}) =>
    api.get<{ prefill: CheckPaymentPrefill }>(`${TEMPLATES}/${id}/prefill`, {
      tax_year: period.tax_year,
      tax_month: period.tax_month,
      tax_quarter: period.tax_quarter,
    }, { signal: options.signal, ...(options.companyId ? { companyId: options.companyId } : {}) }),
};

export const ORGANIZATION_CHANGED_MESSAGE =
  'This client moved to another organization while you were saving. Nothing was saved. Refresh, then try again.';

export interface SavedPayeeError {
  /** One plain sentence for the form or row. */
  message: string;
  /** The server refused because the client or record changed under the request: refresh and retry. */
  needsRefresh: boolean;
  /** 422 validation messages, one per line. */
  validation: string[];
  /** Server error code when provided (e.g. 'organization_changed', 'stale_object'). */
  code?: string;
}

/** The latest saved payee carried by a 409 stale_object answer, or null for any other error. */
export function stalePayeeFromError(error: unknown): CheckPayee | null {
  if (!(error instanceof ApiError) || error.status !== 409) return null;
  const data = error.data as { code?: unknown; check_payee?: CheckPayee } | undefined;
  if (data?.code !== 'stale_object') return null;
  return data.check_payee && typeof data.check_payee.id === 'number' ? data.check_payee : null;
}

/** The latest saved template carried by a 409 stale_object answer, or null for any other error. */
export function staleTemplateFromError(error: unknown): CheckPaymentTemplate | null {
  if (!(error instanceof ApiError) || error.status !== 409) return null;
  const data = error.data as { code?: unknown; check_payment_template?: CheckPaymentTemplate } | undefined;
  if (data?.code !== 'stale_object') return null;
  return data.check_payment_template && typeof data.check_payment_template.id === 'number' ? data.check_payment_template : null;
}

function stringList(value: unknown): string[] {
  if (Array.isArray(value)) return value.filter((item): item is string => typeof item === 'string' && item.trim() !== '');
  return typeof value === 'string' && value.trim() ? [value] : [];
}

/** Turns a refused payee or template request into a message the form can show inline. */
export function savedPayeeError(error: unknown, fallback = 'That could not be saved. Try again.'): SavedPayeeError {
  if (error instanceof ApiError) {
    const data = (error.data && typeof error.data === 'object' ? error.data : {}) as Record<string, unknown>;
    const code = typeof data.code === 'string' ? data.code : undefined;
    if (error.status === 409) {
      if (code === 'stale_object') {
        const message = typeof data.error === 'string' && data.error.trim()
          ? data.error
          : 'Someone else changed this record since you opened it. Nothing was saved. Refresh, then try again.';
        return { message, needsRefresh: true, validation: [], code };
      }
      return { message: ORGANIZATION_CHANGED_MESSAGE, needsRefresh: true, validation: [], code: code ?? 'organization_changed' };
    }
    if (error.status === 422) {
      const validation = [...stringList(data.errors), ...stringList(data.error)];
      if (code === 'lock_version_required') {
        return {
          message: validation.length ? validation.join(' ') : 'Refresh and try again: this request is missing the record’s current version.',
          needsRefresh: true,
          validation: [],
          code,
        };
      }
      return {
        message: validation.length ? validation.join(' ') : 'Some values could not be accepted. Check the form and try again.',
        needsRefresh: false,
        validation,
        ...(code ? { code } : {}),
      };
    }
    if (error.status === 404) {
      return { message: 'This saved record is no longer here. Refresh the list.', needsRefresh: true, validation: [], ...(code ? { code } : {}) };
    }
    return { message: error.message || fallback, needsRefresh: false, validation: [], ...(code ? { code } : {}) };
  }
  return { message: error instanceof Error && error.message ? error.message : fallback, needsRefresh: false, validation: [] };
}
