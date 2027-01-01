import { expect, test, type Page } from '@playwright/test';
import type { OrganizationModuleSwitch } from '../src/services/organization-module-switches';
import type { CapacitySummary, EntitlementConflicts, ManagedCompanyEntitlement, OrganizationEntitlement } from '../src/services/platform-entitlements';

// Journey J5 for Organization Package & Firm Defaults, against a mocked API.
// Fictional names only; no prices anywhere.
const organizationId = 1;
// Mid-morning on Dec 7 in Guam, so "today" and effective_on stay put whenever the suite runs.
const guamNow = new Date('2026-12-07T10:00:00+10:00');
const today = '2026-12-07';

const catalog = {
  modules: {
    version: 1,
    modules: [
      { key: 'org.firm_ops', scope: 'organization', label: 'Firm Operations', kind: 'addon', description: 'Invoicing, finance books, expenses and transmittals.', always_entitled: false, placeholder: false, requires: [], implies: ['org.website'], surfaces: [], switch_keys: ['org.firm_ops.enabled'] },
      { key: 'org.tax_practice', scope: 'organization', label: 'Tax Practice', kind: 'addon', description: 'The firm’s tax practice workspace.', always_entitled: false, placeholder: false, requires: [], implies: ['org.website'], surfaces: [], switch_keys: ['org.tax_staff_shared_login'] },
      { key: 'org.website', scope: 'organization', label: 'Website', kind: 'addon', description: 'The firm’s own website.', always_entitled: false, placeholder: false, requires: [], implies: [], surfaces: [], switch_keys: [] },
    ],
    switches: [],
  },
  plans: {
    version: 1, plans: [], default_plan_key: 'base', company_addons: [],
    organization_addons: [
      { key: 'org.firm_ops', label: 'Firm Operations' },
      { key: 'org.tax_practice', label: 'Tax Practice' },
      { key: 'org.website', label: 'Website' },
    ],
  },
  enforcement_modes: ['advisory', 'enforced'], payer_types: ['firm', 'client'], organization_limit_keys: [], company_limit_keys: [],
};
const emptyConflicts: EntitlementConflicts = {
  has_conflicts: false, has_blocking_conflicts: false, requires_confirmation: false, confirmation_flags_required: [],
  confirmation_payload: { organization_switch_ids: [], company_switch_ids: [], employee_app_activation_ids: [], client_portal_profile_ids: [] },
  organization_switches: [], company_switches: [], employee_app_activations: [], operating_profiles: [], firm_ops_usage: [], limit_conflicts: [],
};

const managed: ManagedCompanyEntitlement[] = [
  { id: 7, name: 'Example Client', active: true, live_payroll: true, demo: false, practice_copy: false, legacy: false, plan_key: 'portals_hr', addon_module_keys: ['company.website'], payer_type: 'client', enforcement_mode: 'enforced' },
  { id: 8, name: 'Harbor Bakery With A Rather Long Registered Business Name', active: true, live_payroll: true, demo: false, practice_copy: false, legacy: true, plan_key: null, addon_module_keys: [], payer_type: null, enforcement_mode: 'advisory' },
  { id: 9, name: 'Demo Diner', active: true, live_payroll: true, demo: true, practice_copy: false, legacy: false, plan_key: 'base', addon_module_keys: [], payer_type: 'firm', enforcement_mode: 'advisory' },
  { id: 10, name: 'Closed Cafe', active: false, live_payroll: true, demo: false, practice_copy: false, legacy: false, plan_key: 'base', addon_module_keys: ['company.register_import', 'company.certified_payroll'], payer_type: 'firm', enforcement_mode: 'advisory' },
  { id: 11, name: 'Reef Dive Shop', active: true, live_payroll: true, demo: false, practice_copy: false, legacy: false, plan_key: 'workforce_suite', addon_module_keys: [], payer_type: 'firm', enforcement_mode: 'enforced' },
];
const LIVE_CLIENTS = 3;

interface World {
  role?: 'super_admin' | 'org_admin';
  /** The client selected in the switcher; a demo one locks organization changes. */
  activeCompanyId?: number;
  staffCount: number;
  entitlement: Omit<OrganizationEntitlement, 'capacity' | 'companies' | 'organization_name' | 'implied_module_keys' | 'module_keys'>;
  switches: OrganizationModuleSwitch[];
  /** The managed companies the organization payload lists (defaults to managed). */
  companies?: ManagedCompanyEntitlement[];
  writes: Record<string, unknown>[];
  switchWrites: Record<string, unknown>[];
}

const withImplied = (keys: string[]) => (keys.some((key) => key === 'org.firm_ops' || key === 'org.tax_practice') && !keys.includes('org.website') ? [...keys, 'org.website'] : keys);

/** PlatformEntitlements::Capacity.summary on Guam today. */
function capacityOf(world: World, entitlement = world.entitlement): CapacitySummary {
  const { limits } = entitlement;
  const until = entitlement.seasonal_seats_active_until;
  const boost = Boolean(until && until >= today);
  const seasonal = limits.seasonal_seat_limit ?? 0;
  const capacity = limits.staff_seat_limit === null ? null : limits.staff_seat_limit + (boost ? seasonal : 0);
  return {
    live_payroll_clients: { count: LIVE_CLIENTS, limit: limits.client_limit, unlimited: limits.client_limit === null, over_limit: limits.client_limit !== null && LIVE_CLIENTS > limits.client_limit },
    staff_seats: {
      count: world.staffCount, regular_limit: limits.staff_seat_limit, seasonal_limit: seasonal, seasonal_seats_active_until: until,
      seasonal_boost_active: boost, capacity, unlimited: capacity === null, over_limit: capacity !== null && world.staffCount > capacity,
    },
    custom_domain_limit: 1,
  };
}
function presented(world: World, entitlement = world.entitlement) {
  const module_keys = withImplied(entitlement.enabled_module_keys);
  return { ...entitlement, module_keys, implied_module_keys: module_keys.filter((key) => !entitlement.enabled_module_keys.includes(key)), capacity: capacityOf(world, entitlement) };
}

function orgSwitch(key: OrganizationModuleSwitch['key'], overrides: Partial<OrganizationModuleSwitch> = {}): OrganizationModuleSwitch {
  const firmOps = key === 'org.firm_ops.enabled';
  return {
    key, label: firmOps ? 'Firm Operations' : 'Tax staff shared login', on: false, open_switch_id: null, expected_id: null, latest_id: null,
    turned_on_at: null, turned_on_by: null, owning_module: firmOps ? 'org.firm_ops' : 'org.tax_practice', entitled: true, permitted: true,
    enforcement_mode: 'advisory', second_factor_required: !firmOps, checks: {},
    readiness_checks: [
      { key: 'organization_active', label: 'Organization is active', status: 'passed', detail: 'Organization is active.' },
      ...(firmOps ? [{ key: 'default_finance_book', label: 'Default organization finance book exists', status: 'passed' as const, detail: 'Default organization finance book is ready.' }] : []),
    ],
    ready: true, activation_blocker: null, history: [], ...overrides,
  };
}

/** Recomputes each switch's plan state as OrganizationModuleSwitchService.status_for does. */
function switchesFor(world: World) {
  const modules = withImplied(world.entitlement.enabled_module_keys);
  const advisory = world.entitlement.enforcement_mode === 'advisory';
  return {
    organization_id: organizationId, organization_name: 'Example Firm', enforcement_mode: world.entitlement.enforcement_mode,
    module_switches: world.switches.map((item) => {
      const entitled = modules.includes(item.owning_module);
      return { ...item, entitled, permitted: advisory || entitled, enforcement_mode: world.entitlement.enforcement_mode };
    }),
  };
}

function organizationConflicts(world: World, proposed: World['entitlement']): EntitlementConflicts {
  const modules = withImplied(proposed.enabled_module_keys);
  const organization_switches = world.switches.filter((item) => item.on && !modules.includes(item.owning_module)).map((item) => ({
    id: item.open_switch_id, key: item.key, label: item.label, owning_module: item.owning_module, turned_on_at: item.turned_on_at, blocking: true,
  }));
  const limit_conflicts: EntitlementConflicts['limit_conflicts'] = [];
  const clientLimit = proposed.limits.client_limit;
  if (clientLimit !== null && LIVE_CLIENTS > clientLimit) {
    const previous = world.entitlement.limits.client_limit;
    limit_conflicts.push({ limit_key: 'client_limit', current_count: LIVE_CLIENTS, proposed_limit: clientLimit,
      requires_confirmation: previous === null || clientLimit < previous, message: 'over' });
  }
  const seats = capacityOf(world, proposed).staff_seats;
  if (seats.capacity !== null && world.staffCount > seats.capacity) {
    limit_conflicts.push({ limit_key: 'staff_seat_limit', current_count: world.staffCount, proposed_limit: seats.capacity, requires_confirmation: false, message: 'over' });
  }
  const flags = [...(organization_switches.length ? ['confirm_downgrade'] : []), ...(limit_conflicts.some((item) => item.requires_confirmation) ? ['confirm_limit_below_current'] : [])];
  return {
    ...emptyConflicts, has_conflicts: organization_switches.length + limit_conflicts.length > 0, has_blocking_conflicts: organization_switches.length > 0,
    requires_confirmation: flags.length > 0, confirmation_flags_required: flags,
    confirmation_payload: { ...emptyConflicts.confirmation_payload, organization_switch_ids: organization_switches.map((item) => item.id!).sort() },
    organization_switches, limit_conflicts,
  };
}

async function mockApi(page: Page, world: World) {
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
    let status = 200;
    const role = world.role ?? 'super_admin';
    const activeCompanyId = world.activeCompanyId ?? 7;
    if (path.endsWith('/auth/me')) {
      const platform = role === 'super_admin';
      body = {
        user: {
          id: 2, email: 'staff@example.test', name: platform ? 'Example Platform Admin' : 'Example Org Admin', role, organization_id: organizationId,
          organization_name: 'Example Firm', company_id: activeCompanyId, company_name: managed.find((item) => item.id === activeCompanyId)!.name,
          assigned_company_ids: managed.map((item) => item.id),
          capabilities: ['payroll_operations', 'manage_organization', 'manage_organization_modules', 'manage_client_administration', 'manage_client_configuration', ...(platform ? ['manage_platform'] : [])],
          company_capabilities: {},
        },
        entitlements: {
          organization_id: organizationId, organization_modules: withImplied(world.entitlement.enabled_module_keys),
          organization_enforcement_mode: world.entitlement.enforcement_mode, organization_legacy: false,
          company_id: activeCompanyId, company_plan: 'portals_hr', company_addons: [], company_modules: ['core.payroll', 'company.portals_and_hr'],
          company_legacy: false, payer_type: 'client', enforcement_mode: 'enforced', limits_summary: capacityOf(world),
        },
      };
    } else if (path.endsWith('/companies')) {
      body = {
        companies: managed.filter((item) => item.active).map((item) => ({
          id: item.id, name: item.name, pay_frequency: 'biweekly', active: true, payroll_environment: 'live', demo: item.demo,
          organization_id: organizationId, organization_name: 'Example Firm',
        })),
        current_company_id: activeCompanyId, can_switch_company: true, can_manage_clients: true,
      };
    } else if (path.endsWith('/admin/platform/catalog')) {
      body = catalog;
    } else if (path.endsWith(`/admin/organizations/${organizationId}/entitlements`)) {
      if (request.method() === 'PATCH') {
        const input = request.postDataJSON() as Record<string, unknown>;
        expect(input.effective_on).toBe(today);
        const current = world.entitlement;
        // Like Updater#build_organization_record: a field left out keeps its current value; limits merge.
        const proposed = {
          ...current, version: (current.version ?? 0) + 1, effective_on: today,
          enabled_module_keys: (input.enabled_module_keys ?? current.enabled_module_keys) as string[],
          enforcement_mode: (input.enforcement_mode ?? current.enforcement_mode) as 'advisory' | 'enforced',
          limits: { ...current.limits, ...(input.limits as Record<string, number | null> | undefined) },
          seasonal_seats_active_until: ('seasonal_seats_active_until' in input ? input.seasonal_seats_active_until : current.seasonal_seats_active_until) as string | null,
        };
        const conflicts = organizationConflicts(world, proposed);
        if (input.dry_run) {
          body = { dry_run: true, can_apply: !conflicts.requires_confirmation, requires_confirmation: conflicts.requires_confirmation,
            confirmation_flags_required: conflicts.confirmation_flags_required, confirmation_payload: conflicts.confirmation_payload,
            current: presented(world), proposed: presented(world, proposed), conflicts };
        } else {
          world.writes.push(input);
          const needsLimit = conflicts.limit_conflicts.some((item) => item.requires_confirmation) && input.confirm_limit_below_current !== true;
          const needsDowngrade = conflicts.has_blocking_conflicts && JSON.stringify(input.confirm_downgrade) !== JSON.stringify(conflicts.confirmation_payload);
          if (needsDowngrade || needsLimit) {
            status = 409;
            body = { error: 'Confirm first.', code: needsDowngrade ? 'entitlement_conflicts' : 'client_limit_below_current', conflicts };
          } else {
            world.switches = world.switches.map((item) => conflicts.organization_switches.some((conflict) => conflict.key === item.key)
              ? { ...item, on: false, open_switch_id: null, expected_id: null, history: [{ id: item.latest_id!, on: false, at: guamNow.toISOString(), by: 'Example Platform Admin', reason: `plan_revoked: ${input.reason}` }, ...item.history] }
              : item);
            world.entitlement = proposed;
            body = { ...presented(world), organization_name: 'Example Firm', companies: world.companies ?? managed, conflicts };
          }
        }
      } else {
        body = { ...presented(world), organization_name: 'Example Firm', companies: world.companies ?? managed };
      }
    } else if (path.includes(`/admin/organizations/${organizationId}/module_switches`)) {
      if (request.method() === 'PATCH') {
        const key = decodeURIComponent(path.split('/').pop()!);
        const input = request.postDataJSON() as { on: boolean; expected_id: number | null; reason?: string };
        world.switchWrites.push({ key, ...input });
        if (activeCompanyId === 9) {
          status = 403;
          body = { error: 'A practice company (test workspace) is selected, so this option is turned off.', code: 'contained_company_restricted' };
        } else {
          const id = 60 + world.switchWrites.length;
          world.switches = world.switches.map((item) => {
            if (item.key !== key) return item;
            const at = guamNow.toISOString();
            return input.on
              ? { ...item, on: true, open_switch_id: id, expected_id: id, latest_id: id, turned_on_at: at, turned_on_by: 'Example Org Admin', history: [{ id, on: true, at, by: 'Example Org Admin' }, ...item.history] }
              : { ...item, on: false, open_switch_id: null, expected_id: null, turned_on_at: null, turned_on_by: null, history: [{ id: item.latest_id!, on: false, at, by: 'Example Org Admin', reason: input.reason }, ...item.history] };
          });
          body = switchesFor(world);
        }
      } else {
        body = switchesFor(world);
      }
    } else if (path.endsWith(`/admin/organizations/${organizationId}/config_defaults`)) {
      body = {
        organization_id: organizationId, organization_name: 'Example Firm', as_of: today, current_version: null, effective: null,
        scheduled: [], history: [], catalog: { version: 1, options: [], provenance_labels: [] }, inheriting_company_count: 0,
      };
    } else if (path.endsWith('/admin/companies/8/entitlements')) {
      body = {
        company_id: 8, company_name: managed[1].name, organization_id: organizationId, legacy: true, practice_copy: false, demo: false, version: null,
        effective_on: null, plan_key: null, plan_label: null, addon_module_keys: [], payer_type: null, enforcement_mode: 'advisory',
        organization_enforcement_mode: 'advisory', limits: {}, module_keys: ['core.payroll'], organization_module_keys: [],
      };
    }
    await route.fulfill({ status, json: body });
  });
}

function baseWorld(overrides: Partial<World> = {}): World {
  return {
    staffCount: 4,
    entitlement: {
      organization_id: organizationId, legacy: false, version: 3, effective_on: '2026-12-01', enforcement_mode: 'advisory',
      enabled_module_keys: ['org.firm_ops'], limits: { client_limit: 5, staff_seat_limit: 5, seasonal_seat_limit: 0, custom_domain_limit: 1 },
      seasonal_seats_active_until: null,
    },
    switches: [orgSwitch('org.firm_ops.enabled'), orgSwitch('org.tax_staff_shared_login', { entitled: false, permitted: true })],
    writes: [], switchWrites: [],
    ...overrides,
  };
}

async function expectNoHorizontalOverflow(page: Page) {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}
async function expectNoPrices(page: Page) {
  expect(await page.locator('body').innerText()).not.toMatch(/\$\s?\d|USD|per month|per seat/i);
}

test.describe('Organization package journeys (J5)', () => {
  test.use({ timezoneId: 'Pacific/Guam' });
  test.beforeEach(async ({ page }) => {
    await page.clock.setFixedTime(guamNow);
  });

  test('a platform admin reviews capacity and companies, then makes two same-day edits: a lower client limit and a seasonal boost', async ({ page }) => {
    const world = baseWorld();
    await mockApi(page, world);
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto('/app');
    await page.getByRole('navigation').getByRole('button', { name: /^Your firm \(all clients\)/ }).click();
    await page.getByRole('navigation').getByRole('link', { name: 'Firm plan & defaults' }).click();
    await expect(page.getByRole('heading', { name: 'Firm plan & defaults', level: 1 })).toBeVisible();
    // The page opens on the settings a firm can change; the plan is one tab along.
    await page.getByRole('tab', { name: 'Your plan' }).click();
    const modules = page.getByRole('region', { name: 'Firm features' });
    await expect(modules.getByText('Included with Firm Operations')).toBeVisible();
    await expect(page.getByRole('meter', { name: 'Clients' })).toHaveAttribute('aria-valuetext', '3 of 5');
    await expect(page.getByText('Demo, practice and inactive clients aren’t counted.')).toBeVisible();

    // Filters survive reload and Back, and each company opens its own package with a way back.
    await page.getByRole('button', { name: /Your clients/ }).click();
    await page.getByRole('searchbox', { name: 'Search clients' }).fill('harbor');
    await expect(page).toHaveURL(/show=live/);
    await expect(page).toHaveURL(/q=harbor/);
    await page.reload();
    await expect(page.getByRole('searchbox', { name: 'Search clients' })).toHaveValue('harbor');
    await expect(page.getByRole('rowheader')).toHaveCount(1);
    await page.getByRole('link', { name: /Harbor Bakery/ }).click();
    await expect(page).toHaveURL(/\/companies\/8\/package\?return_to=/);
    await page.getByRole('link', { name: 'Back to organization package' }).click();
    await expect(page).toHaveURL(/\/settings\/organization-package\?tab=package&show=live&q=harbor$/);
    await expect(page.getByRole('rowheader')).toHaveCount(1);
    await page.goBack();
    await page.goBack();
    await expect(page.getByRole('searchbox', { name: 'Search clients' })).toHaveValue('harbor');

    // Edit 1: a client limit below today's live clients needs its own confirmation.
    await page.getByRole('button', { name: 'Change package' }).click();
    await expect(page).toHaveURL(/view=change/);
    await expect(page.getByText('Effective date · Guam (ChST)')).toBeVisible();
    await page.getByLabel('Client limit', { exact: true }).fill('2');
    await expect(page.getByText(/3 live payroll clients are more than the new limit of 2/)).toBeVisible();
    await page.getByLabel('Reason for this change').fill('Firm downsized');
    await page.getByRole('button', { name: 'Save package' }).click();
    const dialog = page.getByRole('dialog');
    await expect(dialog.getByRole('heading', { name: 'Confirm a lower client limit for Example Firm?' })).toBeVisible();
    await dialog.getByLabel(/no more clients can be added or reactivated/).check();
    await dialog.getByRole('button', { name: 'Confirm and save' }).click();
    await expect(page.getByText('Organization package saved. Nothing was turned on or off.')).toBeVisible();
    await expect(page.getByRole('meter', { name: 'Clients' })).toHaveAttribute('aria-valuetext', '3 of 2');

    // Edit 2, the same day: a seasonal seat boost through a Guam calendar date.
    await page.getByRole('button', { name: 'Change package' }).click();
    await page.getByLabel('Extra seasonal seats').fill('3');
    await page.getByLabel('Seasonal seats last through · Guam (ChST)').fill('2027-04-30');
    await expect(page.getByText(/Staff seat capacity after saving: 8 \(includes 3 seasonal\)/)).toBeVisible();
    await page.getByLabel('Reason for this change').fill('Tax season staffing');
    await page.getByRole('button', { name: 'Save package' }).click();
    await expect(page.getByText('Organization package saved. Nothing was turned on or off.')).toBeVisible();
    await expect(page.getByText('Through Apr 30, 2027')).toBeVisible();
    await expect(page.getByRole('meter', { name: 'Staff' })).toHaveAttribute('aria-valuetext', '4 of 8');

    expect(world.writes).toEqual([
      // The preview asked for the confirmation first, so the first write already carries it.
      { effective_on: today, limits: { client_limit: 2 }, reason: 'Firm downsized', confirm_limit_below_current: true },
      { effective_on: today, limits: { seasonal_seat_limit: 3 }, seasonal_seats_active_until: '2027-04-30', reason: 'Tax season staffing' },
    ]);
    expect(world.entitlement.version).toBe(5);
  });

  test('an org admin turns organization switches on and off, with readiness and a required off-reason, and the tab survives reload', async ({ page }) => {
    const world = baseWorld({ role: 'org_admin' });
    await mockApi(page, world);
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto('/settings/organization-package?tab=package');
    await expect(page.getByRole('button', { name: 'Change package' })).toHaveCount(0);
    await expect(page.getByText(/To change your plan, email/)).toBeVisible();
    await page.getByRole('tab', { name: 'Firm features' }).click();
    await expect(page).toHaveURL(/tab=switches/);
    await page.reload();
    await expect(page.getByRole('tab', { name: 'Firm features' })).toHaveAttribute('aria-selected', 'true');

    const firmOps = page.getByRole('region', { name: 'Firm Operations' });
    await expect(firmOps.getByText('Ready to turn on')).toBeVisible();
    await expect(firmOps.getByText('Default organization finance book exists')).toBeVisible();
    const toggle = firmOps.getByRole('button', { name: 'Turn on Firm Operations' });
    const before = await toggle.boundingBox();
    await toggle.click();
    await firmOps.getByRole('form').getByRole('button', { name: 'Turn on Firm Operations' }).click();
    await expect(page.getByText('Firm Operations turned on.')).toBeVisible();
    await expect(firmOps.getByText('On', { exact: true }).first()).toBeVisible();
    // The toggle stays exactly where it was when it flips (UI-07).
    expect(await firmOps.getByRole('button', { name: 'Turn off Firm Operations' }).boundingBox()).toEqual(before);

    const tax = page.getByRole('region', { name: 'Tax staff shared login' });
    await expect(tax.getByText(/can still be turned on because the package is advisory/)).toBeVisible();
    await tax.getByRole('button', { name: 'Turn on Tax staff shared login' }).click();
    await tax.getByRole('form').getByRole('button', { name: 'Turn on Tax staff shared login' }).click();
    await expect(page.getByText('Tax staff shared login turned on.')).toBeVisible();

    await firmOps.getByRole('button', { name: 'Turn off Firm Operations' }).click();
    const submit = firmOps.getByRole('form').getByRole('button', { name: 'Turn off Firm Operations' });
    await expect(submit).toBeDisabled();
    await firmOps.getByLabel('Reason for turning off').fill('Pausing close-out for the holidays');
    await submit.click();
    await expect(page.getByText('Firm Operations turned off.')).toBeVisible();
    await firmOps.getByText('Change history').click();
    await expect(firmOps.getByText('Pausing close-out for the holidays')).toBeVisible();

    expect(world.switchWrites).toEqual([
      { key: 'org.firm_ops.enabled', on: true, expected_id: null, checks: {} },
      { key: 'org.tax_staff_shared_login', on: true, expected_id: null, checks: {} },
      { key: 'org.firm_ops.enabled', on: false, expected_id: 61, reason: 'Pausing close-out for the holidays' },
    ]);
  });

  test('revoking Firm Operations lists the switch it turns off and confirms it before saving', async ({ page }) => {
    const world = baseWorld({ switches: [orgSwitch('org.firm_ops.enabled', { on: true, open_switch_id: 41, expected_id: 41, latest_id: 41, turned_on_at: '2026-12-01T00:00:00Z' }), orgSwitch('org.tax_staff_shared_login', { entitled: false })] });
    await mockApi(page, world);
    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto('/settings/organization-package?tab=package&view=change');
    await page.getByRole('checkbox', { name: /^Firm Operations/ }).uncheck();
    await expect(page.getByText(/Saving turns off 1 item in use/)).toBeVisible();
    await page.getByLabel('Reason for this change').fill('Firm stopped invoicing');
    await page.getByRole('button', { name: 'Save package' }).click();
    const dialog = page.getByRole('dialog');
    await expect(dialog.getByRole('heading', { name: 'Turn off 1 item for Example Firm?' })).toBeVisible();
    await expect(dialog.getByRole('region', { name: /Organization switches/ })).toContainText('Firm Operations');
    await expectNoHorizontalOverflow(page);
    await dialog.getByLabel(/I understand these 1 item turns off/).check();
    await dialog.getByRole('button', { name: 'Turn off 1 and save' }).click();
    await expect(page.getByText('Organization package saved. 1 item was turned off; their records are kept.')).toBeVisible();
    expect(world.writes.at(-1)).toEqual({
      effective_on: today, enabled_module_keys: [], reason: 'Firm stopped invoicing',
      confirm_downgrade: { organization_switch_ids: [41], company_switch_ids: [], employee_app_activation_ids: [], client_portal_profile_ids: [] },
    });
    await page.getByRole('tab', { name: 'Firm features' }).click();
    const firmOps = page.getByRole('region', { name: 'Firm Operations' });
    await firmOps.getByText('Change history').click();
    await expect(firmOps.getByText('Turned off by a package change: Firm stopped invoicing')).toBeVisible();
    await expect(firmOps.getByText(/plan_revoked/)).toHaveCount(0);
  });

  test('after a seasonal window ends, staff above the regular seats get a clear banner', async ({ page }) => {
    const world = baseWorld({ staffCount: 7 });
    world.entitlement = { ...world.entitlement, enforcement_mode: 'enforced', limits: { ...world.entitlement.limits, seasonal_seat_limit: 3 }, seasonal_seats_active_until: '2026-11-30' };
    await mockApi(page, world);
    await page.goto('/settings/organization-package?tab=package');
    await expect(page.getByText('The extra seats for your busy season ended on Nov 30, 2026.')).toBeVisible();
    await expect(page.getByText(/7 staff are above the regular limit of 5/)).toBeVisible();
    await expect(page.getByText('Ended Nov 30, 2026')).toBeVisible();
  });

  test('a demo client selected locks organization changes and offers a switch to a live client', async ({ page }) => {
    const world = baseWorld({ activeCompanyId: 9 });
    await mockApi(page, world);
    await page.goto('/settings/organization-package?tab=package&view=change');
    await expect(page.getByText('Demo Diner is a demo or practice company, so organization changes are turned off.')).toBeVisible();
    await expect(page.getByRole('button', { name: 'Switch to Example Client' })).toBeVisible();
    await expect(page.getByRole('heading', { name: 'Your plan', exact: true })).toBeVisible();
    await expect(page.getByRole('form', { name: 'Change organization package' })).toHaveCount(0);
    await page.getByRole('tab', { name: 'Firm features' }).click();
    await expect(page.getByRole('region', { name: 'Firm Operations' })).toBeVisible();
    await expect(page.getByRole('button', { name: /Turn on/ })).toHaveCount(0);
    expect(world.writes).toEqual([]);
    expect(world.switchWrites).toEqual([]);
  });

  test('managed companies keep the corner over the header over the company column while scrolling both ways', async ({ page }) => {
    const companies = Array.from({ length: 40 }, (_, index) => ({
      ...managed[0], id: 100 + index, name: `Example Client ${String(index + 1).padStart(2, '0')}`,
      addon_module_keys: ['company.website', 'company.register_import', 'company.certified_payroll'],
    }));
    await mockApi(page, baseWorld({ companies }));
    // Phones show cards, so this is the narrowest screen that shows the table.
    await page.setViewportSize({ width: 660, height: 844 });
    await page.goto('/settings/organization-package?tab=package');
    const table = page.getByRole('table');
    await expect(table).toBeVisible();
    await table.evaluate((element) => element.parentElement!.scrollIntoView({ block: 'start' }));

    const result = await table.evaluate((element) => {
      const box = element.parentElement!;
      const corner = element.querySelector('thead th:first-child') as HTMLElement;
      const header = element.querySelectorAll('thead th')[1] as HTMLElement;
      const rowHeader = element.querySelector('tbody th[scope="row"]') as HTMLElement;
      const style = (cell: HTMLElement) => getComputedStyle(cell);
      const before = {
        scrollsDown: box.scrollHeight > box.clientHeight, scrollsAcross: box.scrollWidth > box.clientWidth,
        zIndex: [style(corner).zIndex, style(header).zIndex, style(rowHeader).zIndex],
        backgrounds: [style(corner).backgroundColor, style(header).backgroundColor],
        positions: [style(corner).position, style(header).position, style(rowHeader).position],
      };
      box.scrollTop = 300;
      box.scrollLeft = 300;
      const cornerRect = corner.getBoundingClientRect();
      const boxRect = box.getBoundingClientRect();
      const hit = (x: number, y: number) => document.elementFromPoint(x, y)?.closest('th, td');
      const cornerHit = hit(cornerRect.left + cornerRect.width / 2, cornerRect.top + cornerRect.height / 2);
      const headerHit = hit(cornerRect.right + 20, cornerRect.top + cornerRect.height / 2);
      const columnHit = hit(cornerRect.left + cornerRect.width / 2, cornerRect.bottom + 30);
      return {
        ...before,
        cornerPinned: Math.abs(cornerRect.top - boxRect.top) < 2 && Math.abs(cornerRect.left - boxRect.left) < 2,
        cornerHit: cornerHit === corner,
        headerHit: headerHit?.parentElement?.parentElement?.tagName,
        columnHit: columnHit?.tagName === 'TH' && columnHit.getAttribute('scope') === 'row',
      };
    });
    expect(result.scrollsDown).toBe(true);
    expect(result.scrollsAcross).toBe(true);
    expect(result.positions).toEqual(['sticky', 'sticky', 'sticky']);
    expect(result.zIndex).toEqual(['30', '20', '10']);
    for (const background of result.backgrounds) expect(background).not.toBe('rgba(0, 0, 0, 0)');
    expect(result.cornerPinned).toBe(true);
    expect(result.cornerHit).toBe(true);
    expect(result.headerHit).toBe('THEAD');
    expect(result.columnHit).toBe(true);
    // Each company name is a 44px tap target, in a pinned column wide enough that names don't wrap letter by letter.
    const link = (await table.getByRole('link', { name: 'Example Client 01' }).boundingBox())!;
    const column = (await table.locator('tbody th[scope="row"]').first().boundingBox())!;
    console.log(`Managed companies at 660px: link ${link.height}px tall, company column ${column.width}px wide`);
    expect(link.height).toBeGreaterThanOrEqual(44);
    expect(column.width).toBeGreaterThanOrEqual(140);
    await expectNoHorizontalOverflow(page);
  });

  test('a support view (View-As) of a client reaches the page and gets an explanation, not a silent redirect', async ({ page }) => {
    const calls: string[] = [];
    await page.route('**/api/v1/**', async (route) => {
      const path = new URL(route.request().url()).pathname;
      calls.push(path);
      let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
      if (path.endsWith('/auth/view_as')) {
        body = { name: 'Example Client Manager', company_id: 7, expires_at: new Date(guamNow.getTime() + 25 * 60_000).toISOString(), employee_url: null };
      } else if (path.endsWith('/auth/me')) {
        body = {
          user: { id: 3, email: 'client@example.test', name: 'Example Client Manager', role: 'client', client_access_level: 'manager',
            organization_id: organizationId, company_id: 7, company_name: 'Example Client', assigned_company_ids: [7], capabilities: [], company_capabilities: {} },
          entitlements: { company_modules: ['core.payroll'], enforcement_mode: 'advisory' },
        };
      } else if (path.endsWith('/companies')) {
        body = { companies: [{ id: 7, name: 'Example Client', pay_frequency: 'biweekly', active: true, payroll_environment: 'live', organization_id: organizationId }],
          current_company_id: 7, can_switch_company: false };
      }
      await route.fulfill({ json: body });
    });
    await page.goto(`/app#support-view=${'p'.repeat(43)}`);
    await expect(page.getByRole('region', { name: 'View only' })).toContainText('Viewing as Example Client Manager');
    await page.goto('/settings/organization-package');
    await expect(page).toHaveURL(/\/settings\/organization-package$/);
    await expect(page.getByText('Organization settings aren’t available in a support view.')).toBeVisible();
    await expect(page.getByRole('tablist', { name: 'Organization settings' })).toHaveCount(0);
    expect(calls.some((path) => path.includes('/admin/organizations/'))).toBe(false);
    await expectNoHorizontalOverflow(page);
  });

  for (const [width, height] of [[390, 844], [1280, 800]] as const) {
    test(`Organization package fits ${width}px with no outer horizontal overflow and no prices`, async ({ page }) => {
      const world = baseWorld();
      await mockApi(page, world);
      await page.setViewportSize({ width, height });
      await page.goto('/settings/organization-package?tab=package');
      if (width === 390) {
        // One card per client: the name opens its plan, and nothing needs sideways scrolling.
        await expect(page.getByRole('table')).toHaveCount(0);
        const card = page.getByRole('listitem').filter({ has: page.getByRole('link', { name: /Harbor Bakery/ }) });
        await expect(card).toBeVisible();
        const box = (await card.boundingBox())!;
        expect(box.x).toBeGreaterThanOrEqual(0);
        expect(box.x + box.width).toBeLessThanOrEqual(width);
      } else await expect(page.getByRole('table')).toBeVisible();
      await expectNoHorizontalOverflow(page);
      await expectNoPrices(page);
      // The company column stays put while the table scrolls sideways inside its own box (UI-03).
      if (width !== 390) {
        const firstCell = page.getByRole('rowheader', { name: 'Example Client' });
        const left = (await firstCell.boundingBox())!.x;
        await page.getByRole('table').evaluate((table) => { table.parentElement!.scrollLeft = 400; });
        expect((await firstCell.boundingBox())!.x).toBeCloseTo(left, 0);
      }
      await page.getByRole('button', { name: 'Change package' }).click();
      await expect(page.getByRole('form', { name: 'Change organization package' })).toBeVisible();
      await expectNoHorizontalOverflow(page);
      await expectNoPrices(page);
      await page.getByRole('tab', { name: 'Firm features' }).click();
      await expect(page.getByRole('region', { name: 'Firm Operations' })).toBeVisible();
      await expectNoHorizontalOverflow(page);
      await expectNoPrices(page);
    });
  }
});
