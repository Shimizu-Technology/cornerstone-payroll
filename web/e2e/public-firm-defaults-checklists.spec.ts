import { expect, test, type Locator, type Page } from '@playwright/test';
import { openPart } from './helpers/operating-profile';
import { retestBaseline, retestShot, retestViewport, retestWidths } from './helpers/retest-small-3-evidence';
import type { CustomItemTemplate, RunChecklistItem } from '../src/services/closeout-checklists';

// Journey J4 (firm defaults, provenance, Reset to inherited, key-merged
// close-out checklists, pay-run completion and void history) against a mocked
// API. Fictional names only; no prices anywhere.
const organizationId = 1;
// Mid-morning on Dec 7 in Guam, so "today" stays put whenever the suite runs.
const guamNow = new Date('2026-12-07T10:00:00+10:00');
const today = '2026-12-07';
const nextDraft = '2026-12-14';

type Value = string | number | boolean;
const PLATFORM: Record<string, Value> = {
  'tips.default': 'paid_in_check', 'overtime.mode': 'weekly_split', 'workweek.alignment': 'aligned',
  'client_portal.sensitive_documents_visible': false, 'employee_portal.former_access_years': 2,
};
const LABELS: Record<string, string> = {
  'tips.default': 'Default tip treatment', 'overtime.mode': 'Overtime calculation mode', 'workweek.alignment': 'Workweek alignment policy',
  'client_portal.sensitive_documents_visible': 'Sensitive documents visible to client users',
  'employee_portal.former_access_years': 'Former employee portal access window (years)',
};
const PAIR = ['overtime.mode', 'workweek.alignment'];
const PAY_CALC = ['tips.default', ...PAIR];
const optionOf = (key: string) => (PAIR.includes(key) ? 'overtime.mode+workweek.alignment' : key);
const coupled = (keys: string[]) => [...new Set(keys.flatMap((key) => (PAIR.includes(key) ? PAIR : [key])))];
const PAIR_ERROR = 'Warn if offset requires Source reports (29 CFR 778.104). Set Overtime calculation mode to Source reports, or set Workweek alignment policy to Aligned.';

const companies = [
  { id: 7, name: 'Example Client A', demo: false },
  { id: 8, name: 'Example Client B', demo: false },
  { id: 10, name: 'Harbor Bakery', demo: false },
  { id: 9, name: 'Demo Diner', demo: true },
];

interface FirmVersion { id: number; version: number; effective_on: string; ends_on: string | null; options: Record<string, Value>; reason: string }
/** The settings a profile version holds. */
interface ProfileState { legacyPinned: boolean; explicit: Record<string, Value>; pinned: Record<string, Value> }
/** Today's version, plus a version scheduled for a later draft pay period (kept apart, as payroll does). */
interface Profile extends ProfileState { clientPortal: boolean; lock: number; version: number; scheduled?: ProfileState & { effectiveOn: string; version: number } }

const stateOn = (profile: Profile, on: string): ProfileState => (profile.scheduled && on >= profile.scheduled.effectiveOn ? profile.scheduled : profile);
interface Override { item_key: string; enabled: boolean; label: string | null; category: string | null; auto_check_signal: string | null; proof_required: boolean | null; position: number }
interface World {
  role: 'org_admin' | 'super_admin';
  checklistOff?: boolean;
  activeCompanyId: number;
  firm: FirmVersion[];
  templates: CustomItemTemplate[];
  coreStepDefaults: Record<string, unknown>;
  profiles: Record<number, Profile>;
  overrides: Record<number, Override[]>;
  /** Saves of each company's checklist, standing in for its revision fingerprint. */
  checklistSaves: Record<number, number>;
  runs: Record<number, { companyId: number; voided: boolean; editable: boolean; items: RunChecklistItem[] }>;
  writes: { path: string; body: Record<string, unknown> }[];
}

const checklistRevision = (world: World, companyId: number) => (world.checklistSaves[companyId] ?? 0).toString(16).padStart(64, '0');
const firmNow = (world: World, on = today) => [...world.firm].reverse().find((row) => row.effective_on <= on && (!row.ends_on || row.ends_on >= on));

function firmPayload(world: World, saved?: FirmVersion) {
  const effective = firmNow(world);
  const serialize = (row: FirmVersion) => ({ ...row, superseded_at: null, lock_version: 0, changed_by_id: 2, created_at: null });
  const setting = (key: string, type: string, allowed: unknown) => ({ key, label: LABELS[key], type, allowed, platform_default: PLATFORM[key] });
  return {
    organization_id: organizationId, organization_name: 'Example Firm', as_of: today, current_version: world.firm.length ? Math.max(...world.firm.map((row) => row.version)) : null,
    effective: effective ? serialize(effective) : null, scheduled: world.firm.filter((row) => row.effective_on > today).map(serialize),
    history: [...world.firm].reverse().map(serialize), inheriting_company_count: Object.values(world.profiles).filter((profile) => !profile.legacyPinned).length,
    catalog: { version: 1, provenance_labels: [], options: [
      { key: 'tips.default', keys: ['tips.default'], owning_module: 'core.payroll', pay_calc: true, validation: '', help_text: 'How imported tips default for clients that inherit it.',
        settings: [setting('tips.default', 'enum', ['paid_in_check', 'already_paid_out'])] },
      { key: 'overtime.mode+workweek.alignment', keys: PAIR, owning_module: 'core.payroll', pay_calc: true, validation: '', help_text: 'How overtime is determined.',
        settings: [setting('overtime.mode', 'enum', ['source_reports', 'weekly_split', 'total_as_regular_warn_over_80', 'daily_records']), setting('workweek.alignment', 'enum', ['aligned', 'warn_if_offset'])] },
      { key: 'client_portal.sensitive_documents_visible', keys: ['client_portal.sensitive_documents_visible'], owning_module: 'company.portals_and_hr', pay_calc: false, validation: '',
        help_text: 'Whether client portal users can see sensitive documents. Applies once a client’s portal is on.', settings: [setting('client_portal.sensitive_documents_visible', 'boolean', [true, false])] },
      { key: 'employee_portal.former_access_years', keys: ['employee_portal.former_access_years'], owning_module: 'company.portals_and_hr', pay_calc: false, validation: '',
        help_text: 'How many years former employees keep employee app access.', settings: [setting('employee_portal.former_access_years', 'integer', { min: 1, max: 10 })] },
    ] },
    ...(saved ? { saved: serialize(saved) } : {}),
  };
}

/** What a company resolves for each setting, and the layer it comes from (PlatformConfigResolver, simplified). */
function layered(world: World, companyId: number, on = today) {
  const profile = stateOn(world.profiles[companyId], on);
  const firm = firmNow(world, on);
  return {
    legacy_pinned: profile.legacyPinned, intake_format: null,
    firm_default: firm ? { version: firm.version, effective_on: firm.effective_on, options: firm.options } : null,
    settings: Object.keys(PLATFORM).map((key) => {
      const inherited = firm?.options[key] ?? PLATFORM[key];
      const explicit = !profile.legacyPinned && key in profile.explicit;
      const value = profile.legacyPinned ? profile.pinned[key] : explicit ? profile.explicit[key] : inherited;
      const [provenance, provenance_key] = profile.legacyPinned ? ['Pinned to client', 'legacy_pinned'] : explicit ? ['Client override', 'client']
        : firm && key in firm.options ? ['Firm default', 'firm'] : ['Platform default', 'platform'];
      return { key, label: LABELS[key], option_key: optionOf(key), owning_module: 'core.payroll', pay_calc: PAY_CALC.includes(key), value, provenance, provenance_key,
        explicit_override: explicit, inherits: !profile.legacyPinned && !explicit, firm_default_value: firm?.options[key] ?? null, inherited_value: inherited };
    }),
  };
}

function optionsOf(state: ProfileState) {
  const options: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(state.legacyPinned ? state.pinned : state.explicit)) {
    const [group, leaf] = key.split('.');
    options[group] = { ...(options[group] as object), [leaf]: value };
  }
  return options;
}

function profilePayload(world: World, companyId: number, on = today) {
  const profile = world.profiles[companyId];
  const name = companies.find((company) => company.id === companyId)!.name;
  const row = (state: ProfileState, number: number, effectiveOn: string) => ({ id: 100 + number, effective_on: effectiveOn, ends_on: null, version: number, options: optionsOf(state),
    offering: 'payroll_service', hours_source: 'manual', intake_adapter: null, client_portal_enabled: profile.clientPortal, employee_portal_enabled: false, persisted: true, reason: null,
    legacy_pinned: state.legacyPinned, explicit_override_keys: state.legacyPinned ? [] : Object.keys(state.explicit) });
  const version = row(profile, profile.version, '2026-11-01');
  const scheduled = profile.scheduled ? row(profile.scheduled, profile.scheduled.version, profile.scheduled.effectiveOn) : null;
  const entry = (id: string, label: string, section: string, type: string, def: Value, allowed: unknown, extra: object = {}) => ({
    id, label, section, storage: id.includes('.') ? 'option' : 'column', type, default: def, allowed, what: `${label}.`, example: 'Example.', effect: 'Effect.', requires: [], ...extra,
  });
  const catalog = [
    entry('client_portal_enabled', 'Client portal enabled', 'client_portal', 'boolean', false, [true, false]),
    entry('tips.default', LABELS['tips.default'], 'intake', 'enum', 'paid_in_check', ['paid_in_check', 'already_paid_out']),
    entry('overtime.mode', LABELS['overtime.mode'], 'intake', 'enum', 'weekly_split', ['source_reports', 'weekly_split', 'total_as_regular_warn_over_80', 'daily_records']),
    entry('workweek.alignment', LABELS['workweek.alignment'], 'intake', 'enum', 'aligned', ['aligned', 'warn_if_offset']),
    entry('client_portal.sensitive_documents_visible', LABELS['client_portal.sensitive_documents_visible'], 'client_portal', 'boolean', false, [true, false]),
    entry('employee_portal_enabled', 'Employee portal enabled', 'employee_portal', 'boolean', false, [true, false], { locked_until_milestone: 6 }),
    entry('employee_portal.former_access_years', LABELS['employee_portal.former_access_years'], 'employee_portal', 'integer', 2, { min: 1, max: 10 }),
  ];
  return {
    as_of: on, client_name: name, lock_version: profile.lock, available_effective_dates: [nextDraft, '2026-12-28'],
    effective: scheduled && on >= scheduled.effective_on ? scheduled : version, history: scheduled ? [scheduled, version] : [version], scheduled_row: scheduled, catalog,
    editable_keys: catalog.map((field) => field.id).filter((id) => id !== 'employee_portal_enabled'), locked_keys: ['employee_portal_enabled'],
    offering_presets: {}, connected_source_active: false, layered_settings: layered(world, companyId, on),
    // Like the API: the scheduled version as it resolves from its start, while it is still ahead.
    scheduled_layered_settings: scheduled && scheduled.effective_on > on ? layered(world, companyId, scheduled.effective_on) : null,
  };
}

function companyChecklist(world: World, companyId: number) {
  const overrides = world.overrides[companyId] ?? [];
  const byKey = new Map(overrides.map((row) => [row.item_key, row]));
  const firm = world.templates.map((template, index) => {
    const row = byKey.get(template.item_key);
    return {
      item_key: template.item_key, source: row ? 'firm_override' : 'firm_default', label: row?.label ?? template.label, category: row?.category ?? template.category,
      enabled: row ? row.enabled : template.default_enabled, auto_check_signal: row?.auto_check_signal ?? template.auto_check_signal,
      proof_required: row?.proof_required ?? template.proof_required, due_offset_days_from_payday: null, default_assignee_id: null, default_assignee: null,
      position: index, override_id: row ? 1 : null, firm_template: template,
    };
  });
  const own = overrides.filter((row) => row.item_key.startsWith('company_')).map((row) => ({
    item_key: row.item_key, source: 'company_custom', label: row.label, category: row.category, enabled: row.enabled, auto_check_signal: row.auto_check_signal ?? 'none',
    proof_required: row.proof_required === true, due_offset_days_from_payday: null, default_assignee_id: null, default_assignee: null,
    position: world.templates.length + row.position, override_id: 2, firm_template: null,
  }));
  return {
    company_id: companyId, company_name: companies.find((company) => company.id === companyId)!.name, organization_id: organizationId,
    revision: checklistRevision(world, companyId), generation: { active: true },
    items: [...firm, ...own], firm_templates: world.templates, core_steps: [], catalog: CHECKLIST_CATALOG,
  };
}

const CHECKLIST_CATALOG = {
  auto_check_signals: ['none', 'eftps_recorded', 'guam_withholding_recorded'],
  categories: ['tax_remittance', 'benefits_remittance', 'garnishment_remittance', 'filing', 'client_communication', 'other'],
  due_offset_range: [-7, 14], company_item_key_prefix: 'company_',
};
const PLATFORM_STEPS = {
  prep_tax_checks: { enabled: true, due_offset_days_from_payday: 0, proof_required: false },
  drop_tax_checks: { enabled: true, due_offset_days_from_payday: 1, proof_required: true },
  prep_payroll_checks: { enabled: true, due_offset_days_from_payday: 0, proof_required: false },
  deliver_payroll_checks: { enabled: true, due_offset_days_from_payday: 0, proof_required: true },
};
function organizationChecklist(world: World) {
  return {
    organization_id: organizationId, organization_name: 'Example Firm', generation: { firm_ops_permitted: true, firm_ops_switch_on: !world.checklistOff, active: !world.checklistOff },
    core_step_defaults: world.coreStepDefaults,
    resolved_core_steps: Object.entries(PLATFORM_STEPS).map(([step_key, settings]) => ({ step_key, ...settings, ...(world.coreStepDefaults[step_key] as object) })),
    platform_core_step_defaults: PLATFORM_STEPS, custom_item_templates: world.templates, updated_at: `2026-12-0${Math.min(world.writes.length, 7) || 1}T00:00:00Z`,
    updated_by_name: 'Example Org Admin', catalog: { ...CHECKLIST_CATALOG, core_step_keys: Object.keys(PLATFORM_STEPS) },
  };
}

const runItem = (overrides: Partial<RunChecklistItem>): RunChecklistItem => ({
  id: 1, item_key: 'confirm_eftps_deposit', label: 'Confirm EFTPS deposit', category: 'tax_remittance', status: 'pending', assignee: null, due_on: '2026-12-12',
  proof_required: true, proof_notes: null, completed_at: null, completed_by_id: null, completed_by_name: null, auto_check_signal: 'eftps_recorded', editable: true,
  signal_status: 'not_met', signal_hint: 'No EFTPS payment to the United States Treasury is recorded for this pay run yet.', ...overrides,
});

function baseWorld(overrides: Partial<World> = {}): World {
  return {
    role: 'org_admin', activeCompanyId: 7,
    firm: [{ id: 41, version: 1, effective_on: '2026-12-01', ends_on: null, options: { 'tips.default': 'paid_in_check' }, reason: 'First firm defaults' }],
    templates: [], coreStepDefaults: {},
    profiles: {
      7: { legacyPinned: false, explicit: {}, pinned: {}, clientPortal: true, lock: 2, version: 2 },
      // Already-effective client override, so Reset to inherited applies today.
      8: { legacyPinned: false, explicit: { 'client_portal.sensitive_documents_visible': true }, pinned: {}, clientPortal: false, lock: 5, version: 3 },
      10: { legacyPinned: true, explicit: {}, pinned: { ...PLATFORM, 'tips.default': 'already_paid_out' }, clientPortal: false, lock: 1, version: 1 },
      9: { legacyPinned: false, explicit: {}, pinned: {}, clientPortal: false, lock: 1, version: 1 },
    },
    overrides: {},
    checklistSaves: {},
    runs: {
      55: { companyId: 8, voided: false, editable: true, items: [
        runItem({}),
        runItem({ id: 2, item_key: 'company_401_k_remittance', label: '401(k) remittance', category: 'benefits_remittance', proof_required: false, auto_check_signal: 'none', signal_status: 'not_applicable', signal_hint: null, due_on: null }),
      ] },
      56: { companyId: 8, voided: true, editable: false, items: [
        runItem({ id: 3, status: 'completed', editable: false, proof_notes: 'EFTPS 27019876', completed_by_name: 'Example Operator', completed_at: '2026-11-28T01:00:00Z' }),
        runItem({ id: 4, item_key: 'company_401_k_remittance', label: '401(k) remittance', category: 'benefits_remittance', status: 'cancelled', editable: false, proof_required: false, auto_check_signal: 'none', signal_status: 'not_applicable', signal_hint: null }),
      ] },
    },
    writes: [],
    ...overrides,
  };
}

async function mockApi(page: Page, world: World) {
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^.*\/api\/v1/, '');
    const method = request.method();
    const input = (method === 'PATCH' ? request.postDataJSON() : {}) as Record<string, unknown>;
    if (method === 'PATCH') world.writes.push({ path, body: input });
    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
    let status = 200;
    const active = companies.find((company) => company.id === world.activeCompanyId)!;
    let match: RegExpMatchArray | null;

    if (path.endsWith('/comparison') || path.endsWith('/module_switches') || path.endsWith('/entitlements')) {
      status = 404; body = { error: 'Not in this fixture' };
    } else if (path.endsWith('/cable_ticket')) {
      status = 403; body = { error: 'Live updates unavailable in this fixture' };
    } else if (path === '/auth/me') {
      body = {
        user: {
          id: 2, email: 'org-admin@example.test', name: 'Example Org Admin', role: world.role, organization_id: organizationId, organization_name: 'Example Firm',
          company_id: active.id, company_name: active.name, assigned_company_ids: companies.map((company) => company.id),
          capabilities: ['payroll_operations', 'manage_organization', 'manage_organization_modules', 'manage_client_administration', 'manage_client_configuration'],
          company_capabilities: {},
        },
        entitlements: { organization_id: organizationId, organization_modules: ['org.firm_ops'], organization_enforcement_mode: 'advisory', organization_legacy: false,
          company_id: active.id, company_plan: 'portals_hr', company_addons: [], company_modules: ['core.payroll', 'company.portals_and_hr'], company_legacy: false,
          payer_type: 'client', enforcement_mode: 'advisory' },
      };
    } else if (path === '/companies') {
      body = {
        companies: companies.map((company) => ({ id: company.id, name: company.name, pay_frequency: 'biweekly', active: true, payroll_environment: 'live', demo: company.demo,
          organization_id: organizationId, organization_name: 'Example Firm', client_capabilities: ['manage_client_configuration', 'manage_client_administration'] })),
        current_company_id: world.activeCompanyId, can_switch_company: true, can_manage_clients: true,
      };
    } else if (path === '/admin/portal_notification_recipients') {
      body = { data: {
        company_id: active.id, eligible_users: [], ineligible_listed_users: [], extra_emails: [],
        recipient_count: 0, max_extra_emails: 4, unnotified_event_count: 0, email_delivery_enabled: false,
      } };
    } else if (path === '/admin/companies/7') {
      body = { company: { ...companies[0], active: true, pay_frequency: 'biweekly', payroll_intake_source_types: [],
        payroll_file_format_options: [
          { key: 'spike_email', label: 'Staff email file', portal_submittable: false },
          { key: 'cornerstone_workbook', label: 'Cornerstone payroll workbook', portal_submittable: true },
        ] } };
    } else if ((match = path.match(/^\/companies\/(\d+)\/switch$/))) {
      world.activeCompanyId = Number(match[1]);
      body = { company: companies.find((company) => company.id === world.activeCompanyId) };
    } else if (path === `/admin/organizations/${organizationId}/config_defaults`) {
      if (method === 'PATCH') {
        const options = input.options as Record<string, Value>;
        const effectiveOn = input.effective_on as string;
        const current = firmNow(world, effectiveOn);
        if (options['workweek.alignment'] === 'warn_if_offset' && options['overtime.mode'] !== 'source_reports') {
          status = 422; body = { error: PAIR_ERROR };
        } else if (input.expected_version !== Math.max(...world.firm.map((row) => row.version))) {
          status = 409; body = { error: 'The firm defaults changed. Reload them before saving.', code: 'config_defaults_conflict' };
        } else if (options['tips.default'] !== current?.options['tips.default'] && effectiveOn <= '2026-12-13') {
          status = 422;
          body = { error: 'Example Client B has a committed pay period ending 2026-12-13 that inherits this setting. Choose an effective date on or after 2026-12-14.',
            code: 'pay_period_immutable', blocking_company_id: 8, blocking_company_name: 'Example Client B', blocking_pay_period_id: 55, earliest_safe_effective_on: '2026-12-14' };
        } else {
          // Like UpdateService#write!: later versions are superseded, the one running over the date ends the day before.
          const latest = Math.max(...world.firm.map((row) => row.version));
          const dayBefore = new Date(Date.parse(`${effectiveOn}T00:00:00Z`) - 86_400_000).toISOString().slice(0, 10);
          world.firm = world.firm.filter((row) => row.effective_on < effectiveOn)
            .map((row) => (!row.ends_on || row.ends_on >= effectiveOn ? { ...row, ends_on: dayBefore } : row));
          const saved = { id: 41 + latest, version: latest + 1, effective_on: effectiveOn, ends_on: null, options, reason: input.reason as string };
          world.firm.push(saved);
          body = firmPayload(world, saved);
        }
      } else body = firmPayload(world);
    } else if (path === `/admin/organizations/${organizationId}/checklist_defaults`) {
      if (method === 'PATCH') {
        if (input.custom_item_templates) world.templates = input.custom_item_templates as CustomItemTemplate[];
        if (input.core_step_defaults) world.coreStepDefaults = input.core_step_defaults as Record<string, unknown>;
      }
      body = organizationChecklist(world);
    } else if ((match = path.match(/^\/admin\/companies\/(\d+)\/operating_profile$/))) {
      const companyId = Number(match[1]);
      const profile = world.profiles[companyId];
      if (method === 'PATCH') {
        const resetKeys = input.adopt_firm_defaults ? Object.keys(PLATFORM) : coupled((input.reset_override_keys as string[] | undefined) ?? []);
        const changes = (input.changes ?? {}) as Record<string, Value>;
        const before = layered(world, companyId).settings;
        const moves = resetKeys.some((key) => PAY_CALC.includes(key) && JSON.stringify(before.find((row) => row.key === key)!.value) !== JSON.stringify(before.find((row) => row.key === key)!.inherited_value));
        if (resetKeys.length && input.effective_on === today && moves) {
          status = 422; body = { error: `This would change pay settings payroll already uses from today. Choose the start of the next draft pay period (${nextDraft}).` };
        } else {
          // A change dated after today becomes a scheduled version; today's version keeps resolving as before.
          const effectiveOn = input.effective_on as string;
          const base = stateOn(profile, effectiveOn);
          const next: ProfileState = { legacyPinned: base.legacyPinned, explicit: { ...base.explicit }, pinned: { ...base.pinned } };
          const resolvedBefore = layered(world, companyId, effectiveOn).settings;
          if (resetKeys.length && next.legacyPinned) {
            const resolved = Object.fromEntries(resolvedBefore.map((row) => [row.key, row.value]));
            next.legacyPinned = false;
            next.explicit = Object.fromEntries(Object.keys(PLATFORM).filter((key) => !resetKeys.includes(key)).map((key) => [key, resolved[key]]));
          }
          for (const key of resetKeys) delete next.explicit[key];
          for (const key of coupled(Object.keys(changes).filter((key) => key in PLATFORM))) {
            if (next.legacyPinned) next.pinned[key] = changes[key] ?? next.pinned[key];
            else next.explicit[key] = changes[key] ?? resolvedBefore.find((row) => row.key === key)!.value;
          }
          profile.lock += 1;
          const number = Math.max(profile.version, profile.scheduled?.version ?? 0) + 1;
          if (effectiveOn > today) profile.scheduled = { ...next, effectiveOn, version: number };
          else Object.assign(profile, next, { version: number });
          const payload = profilePayload(world, companyId);
          body = { ...payload, saved: effectiveOn > today ? payload.scheduled_row : payload.effective };
        }
      } else body = profilePayload(world, companyId, new URL(request.url()).searchParams.get('on') ?? today);
    } else if ((match = path.match(/^\/admin\/companies\/(\d+)\/checklist_items$/))) {
      const companyId = Number(match[1]);
      const current = checklistRevision(world, companyId);
      if (method === 'PATCH' && 'expected_revision' in input && input.expected_revision !== current) {
        status = 409;
        body = { code: 'stale_closeout_checklist_revision', current_revision: current,
          error: "This client's closeout checklist was changed by someone else. Refresh to review the latest settings before saving." };
      } else {
        if (method === 'PATCH') {
          world.overrides[companyId] = (input.items as Override[]).map((item, index) => ({ position: index, ...item }));
          world.checklistSaves[companyId] = (world.checklistSaves[companyId] ?? 0) + 1;
        }
        body = companyChecklist(world, companyId);
      }
    } else if ((match = path.match(/^\/admin\/pay_periods\/(\d+)\/custom_checklist_items(?:\/(\d+))?$/))) {
      const run = world.runs[Number(match[1])];
      if (method === 'PATCH') {
        const item = run.items.find((entry) => entry.id === Number(match![2]))!;
        if (input.status === 'completed') Object.assign(item, { status: 'completed', proof_notes: input.proof_notes ?? item.proof_notes, completed_by_name: 'Example Org Admin', completed_at: guamNow.toISOString() });
        else Object.assign(item, { status: 'pending', completed_by_name: null, completed_at: null });
        body = { item };
      } else body = { pay_period_id: Number(match[1]), editable: run.editable, items: run.items };
    } else if ((match = path.match(/^\/admin\/pay_periods\/(\d+)$/))) {
      const id = Number(match[1]);
      body = { pay_period: { id, company_id: world.runs[id].companyId, start_date: '2026-11-30', end_date: '2026-12-13', pay_date: '2026-12-11', status: 'committed',
        correction_status: world.runs[id].voided ? 'voided' : null, cycle: 'regular', run_purpose: 'regular', payroll_items: [] } };
    } else if (path.endsWith('/checks')) body = { checks: [], meta: { total: 0 } };
    else if (path.endsWith('/non_employee_checks')) body = { non_employee_checks: [] };
    else if (path.endsWith('/supplemental_pay_periods')) body = { supplemental_pay_periods: [] };
    else if (path.endsWith('/timecards')) body = [];
    else if (path.endsWith('/payroll_field_inputs')) body = { payroll_field_inputs: { fields: [], assignments: [] } };
    await route.fulfill({ status, json: body });
  });
}

async function expectNoHorizontalOverflow(page: Page) {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}
/** Fully inside the viewport, and a 44px tap target. */
async function expectTappableInView(page: Page, target: Locator) {
  await expect(target).toBeVisible();
  // A dialog opens from 98% scale; measure once it has settled.
  await target.evaluate((element) => Promise.all((element.closest('.dialog-panel')?.getAnimations() ?? []).map((animation) => animation.finished)).then(() => undefined));
  const box = (await target.boundingBox())!;
  const viewport = page.viewportSize()!;
  expect(box.x).toBeGreaterThanOrEqual(0);
  expect(box.y).toBeGreaterThanOrEqual(0);
  expect(box.x + box.width).toBeLessThanOrEqual(viewport.width);
  expect(box.y + box.height).toBeLessThanOrEqual(viewport.height);
  expect(box.height).toBeGreaterThanOrEqual(44);
}
/** The five firm settings tabs stay on one line that scrolls by itself, with the open tab in view; on a phone each is a 44px target and a repeat tap moves nothing (UI-07). */
async function expectTabsInView(page: Page, width: number) {
  const tablist = page.getByRole('tablist', { name: 'Organization settings' });
  const tabs = await tablist.getByRole('tab').all();
  expect(tabs).toHaveLength(5);
  const boxes = await Promise.all(tabs.map(async (tab) => (await tab.boundingBox())!));
  expect(new Set(boxes.map((box) => Math.round(box.y))).size).toBe(1);
  if (width < 640) for (const box of boxes) expect(box.height).toBeGreaterThanOrEqual(44);
  else expect(boxes.at(-1)!.x + boxes.at(-1)!.width).toBeLessThanOrEqual(width);
  const selected = tablist.getByRole('tab', { selected: true });
  const before = (await selected.boundingBox())!;
  expect(before.x).toBeGreaterThanOrEqual(0);
  expect(before.x + before.width).toBeLessThanOrEqual(width);
  await selected.click();
  expect(await selected.boundingBox()).toEqual(before);
}
/** How this client runs is a list of closed parts: each opens below its title, one at a time, and a link lands on it. */
async function expectParts(page: Page, width: number) {
  const toggles = page.locator('[data-section-toggle]');
  await expect(page.getByRole('button', { name: 'Firm defaults', exact: true })).toBeVisible();
  // What each part says when closed loads with it, so measure once those lines and the fonts are in.
  await page.waitForLoadState('networkidle');
  await page.evaluate(() => document.fonts.ready.then(() => undefined));
  const ids = await toggles.evaluateAll((buttons) => buttons.map((button) => (button as HTMLElement).dataset.sectionToggle!));
  expect(ids.length).toBeGreaterThan(3);
  for (const id of ids) {
    const toggle = page.locator(`[data-section-toggle="${id}"]`);
    await toggle.scrollIntoViewIfNeeded();
    const before = (await toggle.boundingBox())!;
    expect(before.x + before.width).toBeLessThanOrEqual(width);
    expect(before.height).toBeGreaterThanOrEqual(44);
    await toggle.click();
    await expect(page.locator('[data-section-toggle][aria-expanded="true"]')).toHaveCount(1);
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');
    // The part pressed stays under the pointer, even when the one above it closes.
    expect((await toggle.boundingBox())!.y).toBeCloseTo(before.y, 0);
    await expectNoHorizontalOverflow(page);
  }
  if (width < 1024) return;
  // On desktop the page header is sticky: a jump lands each section's heading below it, not under it.
  const address = page.url().split('#')[0];
  // The first, the last and one in between stand for the rest; each is a fresh page load.
  for (const id of [ids[0], ids[Math.floor(ids.length / 2)], ids.at(-1)!]) {
    await page.goto('about:blank');
    await page.goto(`${address}#${id}`);
    const heading = page.locator(`[id="${id}"]`).locator('h3').first();
    await expect(heading.getByRole('button')).toHaveAttribute('aria-expanded', 'true');
    // Smooth scrolling: measure once the heading stops moving.
    await heading.evaluate((element) => new Promise<void>((resolve) => {
      let last = Number.NaN;
      let still = 0;
      const tick = () => {
        const top = element.getBoundingClientRect().top;
        still = top === last ? still + 1 : 0;
        last = top;
        if (still >= 5) resolve(); else requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
    }));
    const result = await heading.evaluate((element) => {
      const sticky = document.querySelector('h1')!.closest<HTMLElement>('.lg\\:sticky')!;
      const rect = element.getBoundingClientRect();
      const hit = document.elementFromPoint(rect.left + 8, rect.top + rect.height / 2);
      return { top: rect.top, stickyBottom: sticky.getBoundingClientRect().bottom, hitsHeading: element.contains(hit) };
    });
    console.log(`jump ${id}: heading top ${result.top}px, sticky header bottom ${result.stickyBottom}px`);
    expect(result.top).toBeGreaterThanOrEqual(result.stickyBottom + 8);
    expect(result.hitsHeading).toBe(true);
  }
}
async function expectNoPrices(page: Page) {
  expect(await page.locator('body').innerText()).not.toMatch(/\$\s?\d|USD|per month|per seat/i);
}
/**
 * The corner over the header over the first column, each opaque and sticky (UI-03). A table wider than its box
 * must really scroll sideways: scrollLeft moves, an ordinary cell shifts, and the first column stays put. A table
 * that fits only needs the sticky stacking.
 */
async function expectStickyTable(table: Locator) {
  const result = await table.evaluate((element) => {
    const corner = element.querySelector('thead th:first-child') as HTMLElement;
    const header = element.querySelectorAll('thead th')[1] as HTMLElement;
    const rowHeader = element.querySelector('tbody th[scope="row"]') as HTMLElement;
    const cell = element.querySelector('tbody td:last-child') as HTMLElement;
    const style = (node: HTMLElement) => getComputedStyle(node);
    const box = element.parentElement!;
    const scrollsAcross = box.scrollWidth > box.clientWidth;
    const before = { pinned: rowHeader.getBoundingClientRect().left, cell: cell.getBoundingClientRect().left };
    box.scrollLeft = 400;
    const scrolled = box.scrollLeft;
    const after = { pinned: rowHeader.getBoundingClientRect().left, cell: cell.getBoundingClientRect().left };
    box.scrollLeft = 0;
    return {
      positions: [style(corner).position, style(header).position, style(rowHeader).position],
      zIndex: [style(corner).zIndex, style(header).zIndex, style(rowHeader).zIndex],
      backgrounds: [style(corner).backgroundColor, style(header).backgroundColor, style(rowHeader).backgroundColor],
      scrollsAcross, scrolled, cellShift: before.cell - after.cell, pinnedShift: Math.abs(before.pinned - after.pinned),
    };
  });
  expect(result.positions).toEqual(['sticky', 'sticky', 'sticky']);
  expect(result.zIndex).toEqual(['30', '20', '10']);
  for (const background of result.backgrounds) expect(background).not.toBe('rgba(0, 0, 0, 0)');
  if (result.scrollsAcross) {
    expect(result.scrolled).toBeGreaterThan(0);
    expect(result.cellShift).toBeGreaterThan(0);
    expect(result.pinnedShift).toBeLessThan(1);
  } else {
    expect(result.scrolled).toBe(0);
  }
  return result;
}

const OVERTIME_QUESTION = 'How is overtime worked out?';
const DOCUMENTS_QUESTION = 'Can client users see documents marked sensitive?';

test.describe('Firm defaults, provenance and close-out checklists (J4)', () => {
  test.use({ timezoneId: 'Pacific/Guam' });
  test.beforeEach(async ({ page }) => {
    await page.clock.setFixedTime(guamNow);
  });

  test('an org admin sets firm defaults with §778.104 and overlap guidance; the tab survives reload and Back', async ({ page }) => {
    const world = baseWorld();
    await mockApi(page, world);
    await page.setViewportSize({ width: 1280, height: 800 });
    await page.goto('/settings/organization-package?tab=firm-defaults');
    await expect(page.getByRole('tab', { name: 'Firm defaults' })).toHaveAttribute('aria-selected', 'true');
    const form = page.getByRole('form', { name: 'Change firm defaults' });
    await expect(form.getByLabel('Effective date · Guam (ChST)')).toHaveValue(today);

    // A portal preference saves for today.
    const years = form.getByRole('region', { name: 'How long can former employees still sign in?' });
    await years.getByLabel('Choose for your firm').check();
    await years.getByRole('spinbutton').fill('5');
    // 29 CFR §778.104: Warn if offset needs Source reports, caught before submit.
    const overtime = form.getByRole('region', { name: OVERTIME_QUESTION });
    await overtime.getByLabel('Choose for your firm').check();
    await expect(overtime.getByText(/Overtime is counted one week at a time/)).toBeVisible();
    await overtime.getByRole('combobox', { name: 'Workweek alignment policy' }).selectOption('warn_if_offset');
    await expect(overtime.getByRole('alert')).toContainText('Warn if offset only works with Source reports overtime');
    await form.getByLabel('Reason for this change').fill('Firm access policy');
    await expect(form.getByRole('button', { name: 'Save firm defaults' })).toBeDisabled();
    await overtime.getByRole('button', { name: 'Use Aligned workweeks' }).click();
    await overtime.getByLabel('Choose for your firm').uncheck();
    await form.getByRole('button', { name: 'Save firm defaults' }).click();
    await expect(page.getByText(/Firm defaults saved, in effect today \(Dec 7, 2026 · Guam \(ChST\)\)/)).toBeVisible();
    expect(world.writes.at(-1)!.body).toEqual({ effective_on: today, options: { 'tips.default': 'paid_in_check', 'employee_portal.former_access_years': 5 }, reason: 'Firm access policy', expected_version: 1 });

    // A tip default overlapping Example Client B's committed period gets the blocking client and the earliest safe date.
    await form.getByRole('combobox', { name: 'Default tip treatment' }).selectOption('already_paid_out');
    await form.getByLabel('Reason for this change').fill('New tip policy');
    await form.getByRole('button', { name: 'Save firm defaults' }).click();
    const overlap = form.getByRole('alert');
    await expect(overlap).toContainText('Client in the way: Example Client B');
    await expect(overlap).toContainText('Earliest date that works: Dec 14, 2026 · Guam (ChST)');
    await overlap.getByRole('button', { name: 'Use Dec 14, 2026 as the effective date' }).click();
    await expect(form.getByLabel('Effective date · Guam (ChST)')).toHaveValue('2026-12-14');
    await form.getByRole('button', { name: 'Save firm defaults' }).click();
    await expect(page.getByText(/scheduled to start Dec 14, 2026 · Guam \(ChST\)/)).toBeVisible();
    await expect(page.getByText(/starts Dec 14, 2026 · Guam \(ChST\) · New tip policy/)).toBeVisible();

    // Reload, then another tab and Back, keep the tab.
    await page.reload();
    await expect(page.getByRole('tab', { name: 'Firm defaults' })).toHaveAttribute('aria-selected', 'true');
    await page.getByRole('tab', { name: 'Payday checklist (all clients)' }).click();
    await expect(page).toHaveURL(/tab=checklists/);
    await page.goBack();
    await expect(page.getByRole('tab', { name: 'Firm defaults' })).toHaveAttribute('aria-selected', 'true');
    await page.goForward();
    await expect(page.getByRole('tab', { name: 'Payday checklist (all clients)' })).toHaveAttribute('aria-selected', 'true');
    await expectNoPrices(page);
  });

  test('provenance, a dormant portal preference, Reset to inherited and Adopt firm defaults on company operating profiles', async ({ page }) => {
    const world = baseWorld();
    world.firm[0].options = { 'tips.default': 'paid_in_check', 'employee_portal.former_access_years': 5 };
    await mockApi(page, world);
    await page.setViewportSize({ width: 1280, height: 800 });

    // Client A inherits the firm's access window.
    await page.goto('/companies/7/operating-profile');
    await openPart(page, 'Employee app', { edit: true });
    const yearsA = page.getByRole('spinbutton', { name: 'Former employee portal access window (years)' });
    await expect(yearsA).toHaveValue('5');
    const metaA = page.locator('[data-setting-meta="employee_portal.former_access_years"]');
    await expect(metaA.getByText('Source: Firm default', { exact: true })).toBeVisible();
    await openPart(page, 'Firm defaults');
    await expect(page.locator('#profile-firm-defaults').getByRole('link', { name: 'Firm defaults', exact: true })).toHaveAttribute('href', '/settings/organization-package?tab=firm-defaults');

    // Client B's own sensitive-documents value is already in effect: Reset to inherited changes no pay, so it applies today.
    await page.goto('/companies/8/operating-profile');
    await openPart(page, 'Client portal', { edit: true });
    const sensitiveB = page.locator('[data-setting-meta="client_portal.sensitive_documents_visible"]');
    await expect(sensitiveB.getByText('Source: Client’s own setting', { exact: true })).toBeVisible();
    await sensitiveB.getByRole('button', { name: 'Reset Sensitive documents visible to client users to inherited' }).click();
    const dialog = page.getByRole('dialog', { name: 'Reset Sensitive documents visible to client users to inherited?' });
    await expect(dialog.getByLabel('Effective date · Guam (ChST)')).toHaveValue(today);
    await dialog.getByLabel('Reason for this change').fill('Follow the platform again');
    await dialog.getByRole('button', { name: 'Reset to inherited' }).click();
    await expect(page.getByText(/reset to inherited, in effect today\. Sensitive documents visible to client users: Hidden from client users \(Standard setting\)/)).toBeVisible();
    await expect(sensitiveB.getByText('Source: Standard setting', { exact: true })).toBeVisible();
    expect(world.writes.at(-1)!.body).toEqual({ effective_on: today, reason: 'Follow the platform again', lock_version: 5, reset_override_keys: ['client_portal.sensitive_documents_visible'] });

    // Then Client B overrides its access window while its employee app is still off, from the next draft period.
    const employeeApp = await openPart(page, 'Employee app', { edit: true });
    const yearsB = page.getByRole('spinbutton', { name: 'Former employee portal access window (years)' });
    await expect(yearsB).toHaveValue('5');
    await expect(page.getByText('The employee app is off. You can still set this now; it takes effect once the employee app is turned on.')).toBeVisible();
    await yearsB.fill('3');
    await expect(page.getByText('Saving makes this a client override; it then stays put when the firm default changes.')).toBeVisible();
    await employeeApp.getByLabel('Starts on').selectOption(nextDraft);
    await employeeApp.getByLabel('Reason for change').fill('Client keeps a shorter window');
    await employeeApp.getByRole('button', { name: 'Save changes' }).click();
    await expect(page.getByText('Saved. Starts Dec 14, 2026.')).toBeVisible();
    expect(world.writes.at(-1)!.body).toMatchObject({ effective_on: nextDraft, changes: { 'employee_portal.former_access_years': 3 } });
    // The Dec 14 version is scheduled and being edited, so its own override shows; payroll keeps the firm's 5 years until then.
    const metaB = page.locator('[data-setting-meta="employee_portal.former_access_years"]');
    await expect(employeeApp.getByText(/A change is already set to start Dec 14, 2026/)).toBeVisible();
    await employeeApp.getByRole('button', { name: /^Edit / }).click();
    await expect(metaB.getByText('Source: Client’s own setting', { exact: true })).toBeVisible();
    await expect(metaB.getByText('Inherited value: 5 years.')).toBeVisible();
    await expect(yearsB).toHaveValue('3');
    expect(world.profiles[8].explicit).toEqual({});
    expect(world.profiles[8].scheduled).toMatchObject({ effectiveOn: nextDraft, explicit: { 'employee_portal.former_access_years': 3 } });

    // A legacy-pinned client adopts the firm defaults; its tip value moves, so it starts at the next draft period.
    await page.goto('/companies/10/operating-profile');
    await openPart(page, 'Firm defaults');
    await expect(page.getByText(/This client is kept at its earlier settings/)).toBeVisible();
    await openPart(page, 'Payroll files you import', { edit: true });
    await expect(page.getByText('Source: Kept its earlier setting', { exact: true }).filter({ visible: true }).first()).toBeVisible();
    await openPart(page, 'Firm defaults');
    await page.getByRole('button', { name: 'Adopt firm defaults' }).click();
    const adopt = page.getByRole('dialog', { name: 'Adopt firm defaults for Harbor Bakery?' });
    await expect(adopt.getByLabel('Effective date · Guam (ChST)')).toHaveValue(nextDraft);
    await expect(adopt.getByText(/This changes how pay is calculated/)).toBeVisible();
    await adopt.getByLabel('Reason for this change').fill('Move to firm defaults');
    await adopt.getByRole('button', { name: 'Adopt firm defaults' }).click();
    await expect(page.getByText(/Firm defaults adopted, starting Dec 14, 2026 \(the start of a draft pay period, Guam ChST\)/)).toBeVisible();
    expect(world.writes.at(-1)!.body).toEqual({ effective_on: nextDraft, reason: 'Move to firm defaults', lock_version: 1, adopt_firm_defaults: true });
    await expectNoPrices(page);
  });

  test('firm checklist items merge into a company checklist without shadowing, then a pay run completes, reopens and keeps void history', async ({ page }) => {
    const world = baseWorld();
    await mockApi(page, world);
    await page.setViewportSize({ width: 1280, height: 800 });

    // The firm adds "Confirm EFTPS deposit".
    await page.goto('/settings/organization-package?tab=checklists');
    const add = page.getByRole('group', { name: 'Add a firm item' });
    await add.getByLabel('Item name').fill('Confirm EFTPS deposit');
    // No category is picked for a new item; the person chooses one.
    await expect(add.getByRole('button', { name: 'Add item' })).toBeDisabled();
    await add.getByLabel('Category').selectOption('tax_remittance');
    await add.getByLabel('Show from records').selectOption('eftps_recorded');
    await add.getByLabel('Proof required').check();
    await add.getByRole('button', { name: 'Add item' }).click();
    await page.getByRole('button', { name: 'Save checklist defaults' }).click();
    await expect(page.getByText(/Payday checklist saved/)).toBeVisible();
    // A new firm item gets a fresh key, so it never picks up an archived item's client changes.
    expect(world.templates.map((template) => template.item_key)).toEqual([expect.stringMatching(/^confirm_eftps_deposit_[a-z0-9]{6}$/)]);

    // Client B inherits it and adds its own item.
    await page.goto('/companies/8/closeout-checklist');
    const table = page.getByRole('table');
    await expect(table.getByRole('row', { name: /Confirm EFTPS deposit/ }).getByText('Your firm', { exact: true })).toBeVisible();
    await expect(page.getByRole('main').getByRole('link', { name: 'Payday checklist for all clients', exact: true })).toHaveAttribute('href', '/settings/organization-package?tab=checklists');
    const own = page.getByRole('group', { name: 'Add a client item' });
    await own.getByLabel('Item name').fill('401(k) remittance');
    await own.getByLabel('Category').selectOption('benefits_remittance');
    await own.getByRole('button', { name: 'Add item' }).click();
    await page.getByRole('button', { name: 'Save checklist' }).click();
    await expect(page.getByText(/Payday checklist saved/)).toBeVisible();
    expect(world.writes.at(-1)!.body).toEqual({ items: [expect.objectContaining({ item_key: 'company_401_k_remittance', label: '401(k) remittance' })],
      expected_revision: '0'.repeat(64) });

    // A firm item added later still reaches Client B next to its own item.
    world.templates = [...world.templates, { item_key: 'file_guam_w_1', label: 'File Guam W-1', category: 'filing', default_enabled: true, auto_check_signal: 'guam_withholding_recorded', proof_required: false }];
    await page.reload();
    await expect(table.getByRole('row', { name: /File Guam W-1/ }).getByText('Your firm', { exact: true })).toBeVisible();
    await expect(table.getByRole('row', { name: /401\(k\) remittance/ }).getByText('This client only')).toBeVisible();
    await expectStickyTable(table);

    // The committed pay run: complete with proof, then reopen.
    await page.goto('/companies/8/pay-runs/55/work');
    const checklist = page.locator('#closeout-checklist');
    // The pay-run workspace loads its processing tools lazily; the first open can be slow on a cold dev server.
    await expect(checklist.getByText('0 of 2 done')).toBeVisible({ timeout: 30_000 });
    const eftps = checklist.getByRole('listitem', { name: 'Confirm EFTPS deposit' });
    await expect(eftps.getByText(/No EFTPS payment to the United States Treasury is recorded/)).toBeVisible();
    // The toggle stays where it was inside its row when it flips to Cancel (UI-07).
    const inRow = (button: Locator) => button.evaluate((element) => {
      const row = element.closest('li')!.getBoundingClientRect();
      const box = element.getBoundingClientRect();
      return { x: box.left - row.left, y: box.top - row.top, width: box.width, height: box.height };
    });
    const markDone = eftps.getByRole('button', { name: 'Mark Confirm EFTPS deposit done' });
    const before = await inRow(markDone);
    await markDone.click();
    expect(await inRow(eftps.getByRole('button', { name: 'Cancel marking Confirm EFTPS deposit done' }))).toEqual(before);
    await expect(eftps.getByRole('button', { name: 'Confirm done' })).toBeDisabled();
    await eftps.getByLabel('Proof notes (required)').fill('EFTPS 27012345');
    await eftps.getByRole('button', { name: 'Confirm done' }).click();
    await expect(checklist.getByText('1 of 2 done')).toBeVisible();
    await expect(eftps.getByText('EFTPS 27012345')).toBeVisible();
    await eftps.getByRole('button', { name: 'Reopen Confirm EFTPS deposit' }).click();
    await expect(checklist.getByText('0 of 2 done')).toBeVisible();

    // The voided run keeps its completed item and shows the cancelled one, read only.
    await page.goto('/companies/8/pay-runs/56/work');
    const voided = page.locator('#closeout-checklist');
    await expect(voided.getByText(/This pay run was voided, so its checklist is read only/)).toBeVisible({ timeout: 30_000 });
    await expect(voided.getByText('1 of 1 done · 1 cancelled')).toBeVisible();
    await expect(voided.getByText(/Cancelled when the pay run was voided or reopened/)).toBeVisible();
    await expect(voided.getByRole('button', { name: /Mark|Reopen/ })).toHaveCount(0);
  });

  test('a demo client selected keeps firm defaults and checklist defaults read only', async ({ page }) => {
    const world = baseWorld({ activeCompanyId: 9 });
    await mockApi(page, world);
    await page.goto('/settings/organization-package?tab=firm-defaults');
    await expect(page.getByText('Demo Diner is a demo or practice company, so organization changes are turned off.')).toBeVisible({ timeout: 15_000 });
    await expect(page.getByRole('list', { name: 'Used now' })).toBeVisible();
    await expect(page.getByRole('form', { name: 'Change firm defaults' })).toHaveCount(0);
    await page.getByRole('tab', { name: 'Payday checklist (all clients)' }).click();
    await expect(page.getByText('To change these defaults, switch to a live client first.')).toBeVisible();
    await expect(page.getByRole('button', { name: 'Save checklist defaults' })).toHaveCount(0);
    expect(world.writes).toEqual([]);
  });

  for (const [width, height] of [[390, 844], [1280, 800]] as const) {
    test(`firm defaults, checklists and the company checklist fit ${width}px with sticky tables and no prices`, async ({ page }) => {
      const world = baseWorld({ templates: [
        { item_key: 'confirm_eftps_deposit', label: 'Confirm EFTPS deposit', category: 'tax_remittance', default_enabled: true, auto_check_signal: 'eftps_recorded', proof_required: true },
        { item_key: 'file_guam_w_1', label: 'File Guam W-1', category: 'filing', default_enabled: true, auto_check_signal: 'guam_withholding_recorded', proof_required: false },
      ] });
      await mockApi(page, world);
      await page.setViewportSize({ width, height });
      await page.goto('/settings/organization-package?tab=firm-defaults');
      await expect(page.getByRole('form', { name: 'Change firm defaults' })).toBeVisible();
      await expectTabsInView(page, width);
      await expectNoHorizontalOverflow(page);
      await expectNoPrices(page);
      // Ticking a box never moves the box itself: its choices open below it (UI-07).
      const documents = page.getByRole('region', { name: DOCUMENTS_QUESTION }).getByLabel('Choose for your firm');
      // Measured inside the form: the app scrolls its main column, not the window.
      const top = () => documents.evaluate((element) => element.getBoundingClientRect().top - element.closest('form')!.getBoundingClientRect().top);
      // Web fonts change text wrapping, so measure once they are in.
      await page.evaluate(() => document.fonts.ready.then(() => undefined));
      const at = await top();
      await documents.check();
      expect(await top()).toBeCloseTo(at, 0);

      await page.getByRole('tab', { name: 'Payday checklist (all clients)' }).click();
      await expect(page.getByRole('table')).toHaveCount(2);
      const [core, items] = await page.getByRole('table').all();
      await expectStickyTable(core);
      await expectStickyTable(items);
      // The Due choice stays wide enough to read, however narrow the table's box.
      expect((await core.getByRole('combobox', { name: /^Due days from payday for/ }).first().boundingBox())!.width).toBeGreaterThan(150);
      await expectNoHorizontalOverflow(page);

      await page.goto('/companies/7/closeout-checklist');
      await expect(page.getByRole('table').getByRole('row', { name: /File Guam W-1/ })).toBeVisible();
      const company = await expectStickyTable(page.getByRole('table'));
      // Seven columns never fit a phone, so the pinned-column check really ran there.
      if (width === 390) expect(company.scrollsAcross).toBe(true);
      await expectNoHorizontalOverflow(page);
      await expectNoPrices(page);

      // Someone else saves this client's checklist first: nothing is overwritten, and Refresh shows theirs.
      const theirs: Override = { item_key: 'file_guam_w_1', enabled: false, label: null, category: null, auto_check_signal: null, proof_required: null, position: 0 };
      world.overrides[7] = [theirs];
      world.checklistSaves[7] = 1;
      await page.getByRole('table').getByRole('checkbox', { name: 'Include Confirm EFTPS deposit on pay runs' }).uncheck();
      await page.getByRole('button', { name: 'Save checklist' }).click();
      const conflict = page.getByRole('alert').filter({ hasText: 'Someone else changed this client’s payday checklist' });
      await expect(conflict).toBeVisible();
      expect(world.overrides[7]).toEqual([theirs]);
      await expect(page.getByRole('button', { name: 'Save checklist' })).toBeDisabled();
      await conflict.scrollIntoViewIfNeeded();
      // A 44px target on a phone; desktop buttons are 40px for a mouse.
      if (width === 390) await expectTappableInView(page, conflict.getByRole('button', { name: 'Refresh checklist' }));
      else await expect(conflict.getByRole('button', { name: 'Refresh checklist' })).toBeInViewport({ ratio: 1 });
      await expectNoHorizontalOverflow(page);
      await conflict.getByRole('button', { name: 'Refresh checklist' }).click();
      await expect(page.getByRole('table').getByRole('checkbox', { name: 'Include File Guam W-1 on pay runs' })).not.toBeChecked();
      await expect(conflict).toHaveCount(0);

      // Adopt firm defaults: Cancel and the action stay on screen; only the dialog body scrolls.
      await page.goto('/companies/10/operating-profile');
      await expectParts(page, width);
      await openPart(page, 'Firm defaults');
      await page.getByRole('button', { name: 'Adopt firm defaults' }).click();
      const adopt = page.getByRole('dialog', { name: 'Adopt firm defaults for Harbor Bakery?' });
      for (const name of ['Cancel', 'Adopt firm defaults']) await expectTappableInView(page, adopt.getByRole('button', { name, exact: true }));
      // Centered: the same gap on each side.
      const panel = (await adopt.boundingBox())!;
      const gaps = { left: panel.x, right: width - panel.x - panel.width };
      console.log(`Adopt dialog at ${width}px: ${panel.width}px wide, left gap ${gaps.left}px, right gap ${gaps.right}px`);
      expect(Math.abs(gaps.left - gaps.right)).toBeLessThanOrEqual(2);
      await adopt.getByRole('button', { name: 'Cancel' }).click();
      await expectNoHorizontalOverflow(page);

      await page.goto('/companies/8/pay-runs/55/work');
      // The pay-run workspace loads its processing tools lazily; the first open can be slow on a cold dev server.
      await expect(page.locator('#closeout-checklist')).toBeVisible({ timeout: 30_000 });
      await expectNoHorizontalOverflow(page);
    });
  }
});


for (const width of retestWidths) {
  test(`retest 3: the file sending link focuses the upload control at ${width}px`, async ({ page }) => {
    await mockApi(page, baseWorld());
    await retestViewport(page, width);
    await page.goto('/companies/7/operating-profile');
    const link = page.getByRole('link', { name: 'Turn on in Payroll file formats' });
    await link.focus();
    await page.keyboard.press('Enter');
    await expect(page).toHaveURL(/edit=7#payroll-file-formats/);
    const option = page.getByRole('checkbox', { name: 'Cornerstone payroll workbook' });
    await expect(option).toBeVisible();
    await page.evaluate(() => document.fonts.ready);
    if (!retestBaseline) {
      await expect(option).toBeFocused();
      await expect(option).toBeInViewport({ ratio: 1 });
      const legend = page.getByRole('group', { name: 'Payroll file formats' }).locator('legend');
      await expect.poll(() => legend.evaluate(element => {
        const sticky = document.querySelector(innerWidth < 1024 ? '[data-app-top-bar]' : '[data-page-header]');
        return element.getBoundingClientRect().top - (sticky?.getBoundingClientRect().bottom ?? 0);
      })).toBeGreaterThan(0);
      await expect(legend).toBeInViewport({ ratio: 1 });
    }
    const evidence = process.env.RETEST_SMALL_3_EVIDENCE;
    if (evidence) await page.screenshot({ path: `${evidence}/${retestBaseline ? 'before' : 'after'}-${width}-file-format-focus.png` });
    if (!retestBaseline) {
      await page.keyboard.press('Space');
      await expect(option).toBeChecked();
      await expect(option).toBeFocused();
    }
  });

  test(`retest 3: search and settings use Payday checklist at ${width}px`, async ({ page }) => {
    await mockApi(page, baseWorld({ checklistOff: true }));
    await retestViewport(page, width);
    await page.goto('/settings/organization-package');
    await expect(page.getByRole('tab', { name: 'Firm defaults' })).toBeVisible();
    await page.keyboard.press('Control+k');
    const search = page.getByRole('textbox', { name: 'Find a page or client' });
    await expect(search).toBeFocused();
    await search.pressSequentially('payday checklist');
    const name = 'Payday checklist (all clients)';
    const result = page.getByRole('button', { name: /Payday checklist \(all clients\)/ });
    await result.focus();
    await page.keyboard.press('Enter');
    await expect(page).toHaveURL(/tab=checklists/);
    const tab = page.getByRole('tab', { name: retestBaseline ? 'Close-out checklists' : name });
    await expect(tab).toHaveAttribute('aria-selected', 'true');
    if (!retestBaseline) {
      await expect(page.getByRole('heading', { level: 1, name })).toBeVisible();
      await expect(page.getByText(/show up on pay runs you commit after you save/)).toBeVisible();
    }
    await retestShot(page, page.getByText(retestBaseline ? /once the Firm Operations switch is on/ : /Turn on Firm Operations to add this checklist/), 'payday-checklist', width);
  });
}
