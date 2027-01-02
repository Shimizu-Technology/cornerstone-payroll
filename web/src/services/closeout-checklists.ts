import api from '@/services/api';

// Pay-period close-out checklists (CloseoutChecklists): the firm's defaults
// for the four core fulfillment steps and its custom item templates, each
// company's changes and own items (merged by item key), and the items each
// committed pay run gets.

export type CoreStepKey = 'prep_tax_checks' | 'drop_tax_checks' | 'prep_payroll_checks' | 'deliver_payroll_checks';
export type ChecklistCategory = 'tax_remittance' | 'benefits_remittance' | 'garnishment_remittance' | 'filing' | 'client_communication' | 'other';
export type AutoCheckSignal = 'none' | 'eftps_recorded' | 'guam_withholding_recorded';

export interface CoreStepSettings {
  enabled: boolean;
  due_offset_days_from_payday: number;
  proof_required: boolean;
}

export interface CustomItemTemplate {
  item_key: string;
  label: string;
  category: ChecklistCategory;
  default_enabled: boolean;
  /** A read-only hint shown on the pay run; it never completes the item. */
  auto_check_signal: AutoCheckSignal;
  proof_required: boolean;
}

export interface ChecklistCatalog {
  core_step_keys?: CoreStepKey[];
  auto_check_signals: AutoCheckSignal[];
  categories: ChecklistCategory[];
  due_offset_range: [number, number];
  company_item_key_prefix: string;
}

export interface ChecklistGeneration {
  firm_ops_permitted?: boolean;
  firm_ops_switch_on?: boolean;
  /** New committed pay runs get the checklist. */
  active: boolean;
}

export interface OrganizationChecklistDefaults {
  organization_id: number;
  organization_name: string;
  generation: Required<ChecklistGeneration>;
  /** Only the steps and settings the firm changed; the rest follow the platform. */
  core_step_defaults: Partial<Record<CoreStepKey, Partial<CoreStepSettings>>>;
  resolved_core_steps: Array<CoreStepSettings & { step_key: CoreStepKey }>;
  platform_core_step_defaults: Record<CoreStepKey, CoreStepSettings>;
  custom_item_templates: CustomItemTemplate[];
  updated_at: string | null;
  updated_by_name: string | null;
  catalog: ChecklistCatalog;
}

export type ChecklistItemSource = 'firm_default' | 'firm_override' | 'company_custom';

export interface CompanyChecklistItem {
  item_key: string;
  source: ChecklistItemSource;
  label: string;
  category: ChecklistCategory | string;
  enabled: boolean;
  auto_check_signal: AutoCheckSignal | string;
  proof_required: boolean;
  due_offset_days_from_payday: number | null;
  default_assignee_id: number | null;
  default_assignee: { id: number; name: string | null } | null;
  position: number;
  override_id: number | null;
  firm_template: CustomItemTemplate | null;
}

export interface CompanyChecklist {
  company_id: number;
  company_name: string;
  organization_id: number;
  /** Fingerprint of the company's saved changes; send it back as expected_revision so a stale save is refused. */
  revision: string;
  generation: ChecklistGeneration;
  items: CompanyChecklistItem[];
  firm_templates: CustomItemTemplate[];
  core_steps: Array<Record<string, unknown>>;
  catalog: ChecklistCatalog;
}

/** One entry in a company PATCH: firm keys change an inherited item, company_ keys are the company's own. */
export interface CompanyChecklistItemInput {
  item_key: string;
  enabled?: boolean;
  label?: string | null;
  category?: string | null;
  auto_check_signal?: string | null;
  proof_required?: boolean | null;
  due_offset_days_from_payday?: number | null;
  default_assignee_id?: number | null;
  position?: number;
}

export type RunItemStatus = 'pending' | 'completed' | 'cancelled';

export interface RunChecklistItem {
  id: number;
  item_key: string;
  label: string;
  category: string;
  status: RunItemStatus;
  assignee: { id: number; name: string } | null;
  due_on: string | null;
  proof_required: boolean;
  proof_notes: string | null;
  completed_at: string | null;
  completed_by_id: number | null;
  completed_by_name: string | null;
  auto_check_signal: string | null;
  /** The run is committed and not voided, and the item wasn't cancelled. */
  editable: boolean;
  signal_status: 'not_applicable' | 'met' | 'not_met';
  signal_hint: string | null;
}

export interface RunChecklist {
  pay_period_id: number;
  editable: boolean;
  items: RunChecklistItem[];
}

export const CORE_STEP_LABELS: Record<CoreStepKey, string> = {
  prep_tax_checks: 'Prepare tax checks',
  drop_tax_checks: 'Drop off tax checks',
  prep_payroll_checks: 'Prepare payroll checks',
  deliver_payroll_checks: 'Deliver payroll checks',
};

export const CATEGORY_LABELS: Record<ChecklistCategory, string> = {
  tax_remittance: 'Tax remittance',
  benefits_remittance: 'Benefits remittance',
  garnishment_remittance: 'Garnishment remittance',
  filing: 'Filing',
  client_communication: 'Client communication',
  other: 'Other',
};

export const SIGNAL_LABELS: Record<AutoCheckSignal, string> = {
  none: 'Nothing',
  eftps_recorded: 'EFTPS deposit recorded',
  guam_withholding_recorded: 'Guam withholding payment recorded',
};

export const CHECKLIST_LABEL_MAX_LENGTH = 120;
export const MAX_FIRM_TEMPLATES = 50;
export const COMPANY_ITEM_KEY_PREFIX = 'company_';

export const categoryLabel = (value: string) => CATEGORY_LABELS[value as ChecklistCategory] ?? value.replaceAll('_', ' ');
/** When a step is due, counted from payday. */
export function dueFromPaydayLabel(days: number): string {
  if (days === 0) return 'On payday';
  const count = Math.abs(days);
  return `${count} ${count === 1 ? 'day' : 'days'} ${days < 0 ? 'before' : 'after'} payday`;
}
export const signalLabel = (value: string | null | undefined) => SIGNAL_LABELS[(value ?? 'none') as AutoCheckSignal] ?? String(value);

/**
 * A stable item key from a name, unique among the taken keys: lowercase
 * letters, digits and underscores, starting with a letter, at most 64
 * characters. Company items carry the company_ prefix so a firm item added
 * later can never share a key with one.
 */
export function itemKeyFor(label: string, taken: Iterable<string>, prefix = ''): string {
  const used = new Set(taken);
  const slug = label.normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '') || 'item';
  // The whole key starts with a letter; a prefix already does.
  let base = `${prefix}${prefix || /^[a-z]/.test(slug) ? slug : `item_${slug}`}`.slice(0, 56).replace(/_+$/, '');
  // A firm key may never look like a company one.
  if (!prefix && base.startsWith(COMPANY_ITEM_KEY_PREFIX)) base = `firm_${base}`.slice(0, 56);
  let key = base;
  for (let suffix = 2; used.has(key); suffix += 1) key = `${base}_${suffix}`;
  return key;
}

/**
 * A key for a brand-new firm item: the name's slug plus a short random suffix. A firm item archived
 * earlier keeps its key in companies' saved changes, so a new item with the same name must never reuse
 * it and silently pick those changes up. Fits the API's format: [a-z][a-z0-9_]{0,63}.
 */
export function newFirmItemKey(label: string, taken: Iterable<string>): string {
  const used = new Set(taken);
  const base = itemKeyFor(label, []).slice(0, 50).replace(/_+$/, '');
  for (;;) {
    const bytes = new Uint8Array(6);
    crypto.getRandomValues(bytes);
    const suffix = Array.from(bytes, (byte) => (byte % 36).toString(36)).join('');
    const key = `${base}_${suffix}`;
    if (!used.has(key)) return key;
  }
}

const organizationPath = (organizationId: number) => `/admin/organizations/${organizationId}/checklist_defaults`;
const companyPath = (companyId: number) => `/admin/companies/${companyId}/checklist_items`;
const runPath = (payPeriodId: number) => `/admin/pay_periods/${payPeriodId}/custom_checklist_items`;

export const closeoutChecklistsApi = {
  getOrganization: (organizationId: number, signal?: AbortSignal) =>
    api.get<OrganizationChecklistDefaults>(organizationPath(organizationId), undefined, { signal }),
  updateOrganization: (organizationId: number, change: {
    core_step_defaults?: OrganizationChecklistDefaults['core_step_defaults'];
    custom_item_templates?: CustomItemTemplate[];
  }) => api.patch<OrganizationChecklistDefaults>(organizationPath(organizationId), change,
    { headers: { 'X-Organization-Id': String(organizationId) } }),
  /** The company in the URL is also the X-Company-Id, so the API never sees a stale selection. */
  getCompany: (companyId: number, signal?: AbortSignal) =>
    api.get<CompanyChecklist>(companyPath(companyId), undefined, { companyId, signal }),
  /** With expectedRevision, a save made after someone else's answers 409 stale_closeout_checklist_revision and changes nothing. */
  updateCompany: (companyId: number, items: CompanyChecklistItemInput[], expectedRevision?: string) =>
    api.patch<CompanyChecklist>(companyPath(companyId),
      expectedRevision === undefined ? { items } : { items, expected_revision: expectedRevision }, { companyId }),
  getRun: (companyId: number, payPeriodId: number, signal?: AbortSignal) =>
    api.get<RunChecklist>(runPath(payPeriodId), undefined, { companyId, signal }),
  updateRunItem: (companyId: number, payPeriodId: number, itemId: number, change: { status: 'pending' | 'completed'; proof_notes?: string | null }) =>
    api.patch<{ item: RunChecklistItem }>(`${runPath(payPeriodId)}/${itemId}`, change, { companyId }),
};
