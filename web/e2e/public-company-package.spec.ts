import { expect, test, type Page } from '@playwright/test';
import type { CompanyModule } from '../src/services/module-switches';
import type { CompanyEntitlement, EntitlementConflicts, PlanKey } from '../src/services/platform-entitlements';

// Journeys J1-J3 for Company package and Company modules, against a mocked API.
// Fictional names only; no prices anywhere.
const companyId = 1;
const at = '2026-12-01T18:00:00Z';
// Mid-morning on Dec 7 in Guam, so "today" and effective_on stay put whenever the suite runs.
const guamNow = new Date('2026-12-07T10:00:00+10:00');
const supportToken = 'p'.repeat(43);
const profile = {
  as_of: '2026-12-07', client_name: 'Example Client', lock_version: 0,
  available_effective_dates: [], effective: { effective_on: '2026-12-07', options: {}, persisted: false },
  history: [], catalog: [], editable_keys: [], locked_keys: [], offering_presets: {}, connected_source_active: false,
};
const catalog = {
  modules: {
    version: 1,
    modules: [
      { key: 'core.payroll', scope: 'company', label: 'Core Payroll', kind: 'base', description: 'Payroll engine, taxes, checks and filings.', always_entitled: true, placeholder: false, requires: [], implies: [], surfaces: [], switch_keys: [] },
      { key: 'company.portals_and_hr', scope: 'company', label: 'Portals & HR', kind: 'tier', description: 'Client Portal, Employee App, and HR and onboarding tools.', always_entitled: false, placeholder: false, requires: [], implies: [], surfaces: [], switch_keys: ['hr.checklists', 'hr.policies'] },
      { key: 'company.timekeeping', scope: 'company', label: 'Timekeeping', kind: 'tier', description: 'Phone clock, kiosk, schedules, leave, and shift review.', always_entitled: false, placeholder: false, requires: ['company.portals_and_hr'], implies: [], surfaces: [], switch_keys: [] },
      { key: 'company.register_import', scope: 'company', label: 'Register Import', kind: 'addon', description: 'Import payroll registers from another provider.', always_entitled: false, placeholder: false, requires: [], implies: [], surfaces: [], switch_keys: [] },
      { key: 'company.certified_payroll', scope: 'company', label: 'Certified Payroll', kind: 'addon', description: 'Prevailing-wage projects, wage determinations, weekly certified payroll reports (WH-347), and Guam government contract rules.', always_entitled: false, placeholder: false, requires: [], implies: [], surfaces: [], switch_keys: ['payroll.certified_payroll'] },
      { key: 'company.website', scope: 'company', label: 'Website', kind: 'addon', description: "A client employer's own website.", always_entitled: false, placeholder: false, requires: [], implies: [], surfaces: [], switch_keys: [] },
    ],
    switches: [],
  },
  plans: {
    version: 1,
    plans: [
      { key: 'base', label: 'Base', module_keys: ['core.payroll'] },
      { key: 'portals_hr', label: 'Portals & HR', module_keys: ['core.payroll', 'company.portals_and_hr'] },
      { key: 'workforce_suite', label: 'Workforce Suite', module_keys: ['core.payroll', 'company.portals_and_hr', 'company.timekeeping'] },
    ],
    default_plan_key: 'base',
    company_addons: [
      { key: 'company.register_import', label: 'Register Import' },
      { key: 'company.certified_payroll', label: 'Certified Payroll' },
      { key: 'company.website', label: 'Website' },
    ],
    organization_addons: [],
  },
  enforcement_modes: ['advisory', 'enforced'], payer_types: ['firm', 'client'], organization_limit_keys: [], company_limit_keys: [],
};
const planModules: Record<PlanKey, string[]> = {
  base: ['core.payroll'],
  portals_hr: ['core.payroll', 'company.portals_and_hr'],
  workforce_suite: ['core.payroll', 'company.portals_and_hr', 'company.timekeeping'],
};
const emptyConflicts: EntitlementConflicts = {
  has_conflicts: false, has_blocking_conflicts: false, requires_confirmation: false, confirmation_flags_required: [],
  confirmation_payload: { organization_switch_ids: [], company_switch_ids: [], employee_app_activation_ids: [], client_portal_profile_ids: [] },
  organization_switches: [], company_switches: [], employee_app_activations: [], operating_profiles: [], firm_ops_usage: [], limit_conflicts: [],
};

interface World {
  /** Who /auth/me says is signed in; a client in a support view (View-As) when viewAs is set. */
  role?: 'super_admin' | 'org_admin' | 'client';
  viewAs?: boolean;
  entitlement: CompanyEntitlement;
  modules: CompanyModule[];
  /** Turned on behind the admin's back between preview and save (J3). */
  driftOnSave?: CompanyModule;
  writes: Record<string, unknown>[];
}

function companyEntitlement(plan: PlanKey | null, enforcement: 'advisory' | 'enforced', version: number | null): CompanyEntitlement {
  return {
    company_id: companyId, company_name: 'Example Client', organization_id: 1, legacy: plan === null, practice_copy: false, demo: false,
    version, effective_on: plan ? '2026-12-01' : null, plan_key: plan, plan_label: plan && catalog.plans.plans.find((item) => item.key === plan)!.label,
    addon_module_keys: [], payer_type: plan ? 'firm' : null, enforcement_mode: enforcement, organization_enforcement_mode: 'advisory',
    limits: {}, module_keys: planModules[plan ?? 'base'], organization_module_keys: [],
  };
}

function hrModule(key: string, label: string, overrides: Partial<CompanyModule> = {}): CompanyModule {
  return {
    key, label, on: false, latest_id: null, parent_label: null, parent_on: true, required_checks: {}, activation_blocker: null,
    missed_notifications: 0, history: [], owning_module: 'company.portals_and_hr', also_entitled_by: [], entitled: true,
    enforcement_mode: 'enforced', enforcement_scope: 'company', advisory: false, combined_status: 'entitled_ready', ...overrides,
  };
}

/** Recomputes each switch's plan state as PlatformEntitlements::CompanyView#switch_status does. */
function withPlanState(world: World): CompanyModule[] {
  const { entitlement } = world;
  return world.modules.map((item) => {
    const entitled = entitlement.module_keys.includes(item.owning_module!);
    const advisory = entitlement.enforcement_mode === 'advisory';
    const combined = item.on ? 'active' : !advisory && !entitled ? 'not_in_plan' : item.activation_blocker ? 'entitled_off_readiness_pending' : 'entitled_ready';
    return { ...item, entitled, advisory, enforcement_mode: entitlement.enforcement_mode, combined_status: combined };
  });
}

function conflictsFor(world: World, proposed: string[]): EntitlementConflicts {
  if (proposed.includes('company.portals_and_hr')) return emptyConflicts;
  const open = world.modules.filter((item) => item.on);
  if (!open.length) return emptyConflicts;
  const company_switches = open.map((item) => ({
    id: item.latest_id!, company_id: companyId, company_name: 'Example Client', key: item.key, label: item.label,
    owning_module: 'company.portals_and_hr', also_entitled_by: [], blocking: true,
  }));
  const operating_profiles = [{
    id: 61, company_id: companyId, company_name: 'Example Client', version: 2, effective_on: '2026-11-01', ends_on: null,
    client_portal_enabled: true, employee_portal_enabled: false, employee_app_switch_keys: [], module_key: 'company.portals_and_hr', blocking: true,
  }];
  return {
    ...emptyConflicts, has_conflicts: true, has_blocking_conflicts: true, requires_confirmation: true, confirmation_flags_required: ['confirm_downgrade'],
    confirmation_payload: { ...emptyConflicts.confirmation_payload, company_switch_ids: company_switches.map((item) => item.id).sort(), client_portal_profile_ids: [61] },
    company_switches, operating_profiles,
  };
}

async function mockApi(page: Page, world: World) {
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
    let status = 200;
    const role = world.role ?? 'super_admin';
    if (path.endsWith('/auth/view_as')) {
      body = { name: 'Example Client Manager', company_id: companyId, expires_at: new Date(guamNow.getTime() + 25 * 60_000).toISOString(), employee_url: null };
    } else if (path.endsWith('/auth/me') && role === 'client') {
      // A client (and a support view of one) gets module keys only: no plan, payer or limits.
      body = {
        user: {
          id: 3, email: 'client@example.test', name: 'Example Client Manager', role: 'client', client_access_level: 'manager',
          organization_id: 1, company_id: companyId, company_name: 'Example Client', assigned_company_ids: [companyId],
          capabilities: [], company_capabilities: {},
        },
        entitlements: { company_modules: world.entitlement.module_keys, enforcement_mode: world.entitlement.enforcement_mode },
      };
    } else if (path.endsWith('/auth/me')) {
      const { entitlement } = world;
      const platform = role === 'super_admin';
      body = {
        user: {
          id: 2, email: 'staff@example.test', name: platform ? 'Example Platform Admin' : 'Example Org Admin', role, organization_id: 1, company_id: companyId,
          company_name: 'Example Client', assigned_company_ids: [companyId],
          capabilities: ['payroll_operations', 'manage_organization', 'manage_client_administration', 'manage_client_configuration', ...(platform ? ['manage_platform'] : [])],
          company_capabilities: { [companyId]: ['manage_client_configuration', 'manage_client_administration'] },
        },
        entitlements: {
          organization_id: 1, organization_modules: [], organization_enforcement_mode: 'advisory', organization_legacy: true,
          company_id: companyId, company_plan: entitlement.plan_key, company_addons: entitlement.addon_module_keys,
          company_modules: entitlement.module_keys, company_legacy: entitlement.legacy, payer_type: entitlement.payer_type,
          enforcement_mode: entitlement.enforcement_mode,
          limits_summary: {
            live_payroll_clients: { count: 1, limit: null, unlimited: true, over_limit: false },
            staff_seats: { count: 1, regular_limit: null, seasonal_limit: null, seasonal_seats_active_until: null, seasonal_boost_active: false, capacity: null, unlimited: true, over_limit: false },
            custom_domain_limit: null,
          },
        },
      };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, name: 'Example Client', pay_frequency: 'biweekly', active: true, payroll_environment: 'live', organization_id: 1 }],
        current_company_id: companyId, can_switch_company: false };
    } else if (path.endsWith('/admin/platform/catalog')) {
      body = catalog;
    } else if (path.endsWith(`/admin/companies/${companyId}/entitlements`)) {
      if (request.method() === 'PATCH') {
        const input = request.postDataJSON() as Record<string, unknown>;
        expect(request.headers()['x-company-id']).toBe(String(companyId));
        expect(input.effective_on).toBe('2026-12-07');
        // Like Updater#build_company_record: a field left out keeps its current value.
        const current = world.entitlement;
        const plan = (input.plan_key ?? current.plan_key ?? 'base') as PlanKey;
        const proposed = { ...current, legacy: false, version: (current.version ?? 0) + 1, effective_on: '2026-12-07',
          plan_key: plan, plan_label: catalog.plans.plans.find((item) => item.key === plan)!.label,
          addon_module_keys: (input.addon_module_keys ?? current.addon_module_keys) as string[],
          payer_type: (input.payer_type ?? current.payer_type ?? 'firm') as 'firm' | 'client',
          enforcement_mode: (input.enforcement_mode ?? current.enforcement_mode) as 'advisory' | 'enforced', module_keys: planModules[plan] };
        if (input.dry_run) {
          const conflicts = conflictsFor(world, proposed.module_keys);
          body = { dry_run: true, can_apply: !conflicts.has_blocking_conflicts, requires_confirmation: conflicts.requires_confirmation,
            confirmation_flags_required: conflicts.confirmation_flags_required, confirmation_payload: conflicts.confirmation_payload,
            current: world.entitlement, proposed, conflicts };
        } else {
          world.writes.push(input);
          if (world.driftOnSave) {
            world.modules = world.modules.map((item) => item.key === world.driftOnSave!.key ? world.driftOnSave! : item);
            world.driftOnSave = undefined;
          }
          const conflicts = conflictsFor(world, proposed.module_keys);
          const confirm = input.confirm_downgrade as EntitlementConflicts['confirmation_payload'] | undefined;
          if (conflicts.has_blocking_conflicts && JSON.stringify(confirm) !== JSON.stringify(conflicts.confirmation_payload)) {
            status = 409;
            body = { error: 'Active switches changed since preview.', code: confirm ? 'downgrade_confirmation_stale' : 'entitlement_conflicts',
              requires_confirmation: true, confirmation_flags_required: ['confirm_downgrade'], confirmation_payload: conflicts.confirmation_payload, conflicts };
          } else {
            world.entitlement = proposed;
            world.modules = world.modules.map((item) => item.on && !proposed.module_keys.includes(item.owning_module!)
              ? { ...item, on: false, history: [{ id: item.latest_id!, on: false, at: guamNow.toISOString(), by: 'Example Platform Admin', reason: `plan_revoked: ${input.reason}` }, ...item.history] }
              : item);
            const cascade = {
              revoked_organization_switch_ids: [], revoked_company_switch_ids: conflicts.confirmation_payload.company_switch_ids,
              revoked_employee_app_activation_ids: [], updated_profile_ids: conflicts.confirmation_payload.client_portal_profile_ids,
              cleared_tax_staff_shared_login_flag: false,
            };
            body = { ...proposed, conflicts, ...(conflicts.has_blocking_conflicts ? { cascade } : {}) };
          }
        }
      } else {
        body = world.entitlement;
      }
    } else if (path.endsWith('/operating_profile')) {
      body = profile;
    } else if (path.endsWith('/module_switches')) {
      if (request.method() === 'PATCH') {
        const input = request.postDataJSON() as { key: string; on: boolean; reason?: string };
        world.modules = world.modules.map((item) => item.key === input.key
          ? { ...item, on: input.on, latest_id: 70, history: [{ id: 70, on: input.on, at, by: 'Example Platform Admin', reason: input.reason }, ...item.history] }
          : item);
      }
      body = { guam_today: '2026-12-07', practice_copy: false, modules: withPlanState(world) };
    }
    await route.fulfill({ status, json: body });
  });
}

async function expectNoHorizontalOverflow(page: Page) {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}
async function expectNoPrices(page: Page) {
  expect(await page.locator('body').innerText()).not.toMatch(/\$\s?\d|USD|per month|per seat/i);
}
const moduleRow = (page: Page, label: string) => page.locator('li').filter({ has: page.getByRole('heading', { name: label, exact: true }) });

test.describe('Company package journeys', () => {
  test.use({ timezoneId: 'Pacific/Guam' });
  test.beforeEach(async ({ page }) => {
    await page.clock.setFixedTime(guamNow);
  });

  test('J1: a legacy client reads as advisory and gets a plan assigned safely', async ({ page }) => {
    const world: World = { entitlement: companyEntitlement(null, 'advisory', null), modules: [hrModule('hr.checklists', 'Staff checklists')], writes: [] };
    await mockApi(page, world);
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto(`/companies/${companyId}/package`);

    await expect(page.getByRole('heading', { name: 'Client plan & features', level: 1 })).toBeVisible();
    await expect(page.getByText('Legacy / plan not assigned (advisory)')).toBeVisible();
    await expect(page.getByText('Advisory', { exact: true })).toBeVisible();
    await expect(page.getByText(/doesn’t have a plan yet\. Nothing is limited/)).toBeVisible();
    await expect(page.getByRole('navigation').getByRole('link', { name: 'Client plan & features' })).toBeVisible();

    await page.getByRole('button', { name: 'Change package' }).click();
    await expect(page).toHaveURL(/tab=change/);
    await expect(page.getByRole('radio', { name: /^Base/ })).toBeChecked();
    await expect(page.getByRole('radio', { name: /Advisory/ })).toBeChecked();
    await expect(page.getByText('Effective date · Guam (ChST)')).toBeVisible();
    await expect(page.getByText('Nothing in use is turned off.')).toBeVisible();
    await page.getByLabel('Reason for this change').fill('Assign the base plan');

    // The draft survives a full reload.
    await page.reload();
    await expect(page.getByText('We kept your unsaved changes from before.')).toBeVisible();
    await expect(page.getByLabel('Reason for this change')).toHaveValue('Assign the base plan');

    await page.getByRole('button', { name: 'Save package' }).click();
    await expect(page.getByText('Package saved. Nothing was turned on or off.')).toBeVisible();
    expect(world.writes).toEqual([{ plan_key: 'base', addon_module_keys: [], payer_type: 'firm', enforcement_mode: 'advisory', effective_on: '2026-12-07', reason: 'Assign the base plan' }]);
    await expect(page.getByRole('definition').getByText('Base', { exact: true })).toBeVisible();
    await expect(page.getByRole('definition').getByText('Firm pays', { exact: true })).toBeVisible();
    await expect(page).not.toHaveURL(/tab=change/);
  });

  test('J2: enforced Base refuses Portals & HR modules until the plan is upgraded, then readiness turns them on', async ({ page }) => {
    const world: World = {
      entitlement: companyEntitlement('base', 'enforced', 4),
      modules: [
        hrModule('hr.checklists', 'Staff checklists'),
        hrModule('hr.policies', 'Policies', { activation_blocker: 'Add at least one active policy first.' }),
      ],
      writes: [],
    };
    await mockApi(page, world);
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto(`/companies/${companyId}/operating-profile#company-modules`);

    const checklists = moduleRow(page, 'Staff checklists');
    await expect(checklists.getByText('Not in plan', { exact: true })).toBeVisible();
    await expect(checklists.getByText(/can’t be turned on\. It needs Portals & HR/)).toBeVisible();
    await expect(checklists.getByRole('button', { name: /Turn on/ })).toHaveCount(0);
    await expect(page.getByRole('navigation').getByRole('link', { name: 'Turn employee app on or off' })).toHaveCount(0);

    await checklists.getByRole('link', { name: 'See company package' }).click();
    await expect(page).toHaveURL(new RegExp(`/companies/${companyId}/package$`));
    await page.getByRole('button', { name: 'Change package' }).click();
    await page.getByRole('radio', { name: /^Portals & HR/ }).check();
    await expect(page.getByText(/Adds Portals & HR\./)).toBeVisible();
    await expect(page.getByText(/Adding a module doesn’t turn anything on/)).toBeVisible();
    await page.getByLabel('Reason for this change').fill('Client added portals');
    await page.getByRole('button', { name: 'Save package' }).click();
    await expect(page.getByText('Package saved. Nothing was turned on or off.')).toBeVisible();

    await page.getByRole('link', { name: /Open company modules/ }).click();
    // The upgrade made them allowed; it turned nothing on.
    await expect(checklists.getByText('Ready to turn on')).toBeVisible();
    const policies = moduleRow(page, 'Policies');
    await expect(policies.getByText('Off · checks pending')).toBeVisible();
    await expect(policies.getByText('Add at least one active policy first.')).toBeVisible();
    await expect(policies.getByRole('button', { name: /Turn on/ })).toHaveCount(0);

    await checklists.getByRole('button', { name: 'Turn on Staff checklists' }).click();
    await page.getByRole('button', { name: 'Confirm turn on' }).click();
    await expect(page.getByText('Staff checklists turned on.')).toBeVisible();
    await expect(checklists.getByText('On', { exact: true }).first()).toBeVisible();
  });

  test('J3: a downgrade lists what turns off, refreshes a stale list, and keeps records', async ({ page }) => {
    const world: World = {
      entitlement: companyEntitlement('portals_hr', 'enforced', 5),
      modules: [
        hrModule('hr.checklists', 'Staff checklists', { on: true, latest_id: 41, history: [{ id: 41, on: true, at, by: 'Example Platform Admin', reason: 'Started onboarding checklists' }] }),
        hrModule('hr.policies', 'Policies'),
      ],
      driftOnSave: hrModule('hr.policies', 'Policies', { on: true, latest_id: 42, history: [{ id: 42, on: true, at, by: 'Another Admin' }] }),
      writes: [],
    };
    await mockApi(page, world);
    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto(`/companies/${companyId}/package?tab=change`);

    await page.getByRole('radio', { name: /^Base/ }).check();
    await expect(page.getByText(/Saving turns off 2 items in use/)).toBeVisible();
    await page.getByLabel('Reason for this change').fill('Client moved to payroll only');
    await page.getByRole('button', { name: 'Save package' }).click();

    const dialog = page.getByRole('dialog');
    await expect(dialog.getByRole('heading', { name: 'Turn off 2 items for Example Client?' })).toBeVisible();
    await expect(dialog.getByRole('region', { name: /Company modules/ })).toContainText('Staff checklists');
    await expect(dialog.getByRole('region', { name: /Client and Employee Portal/ })).toContainText('Client portal');
    await expect(dialog.getByText('Nothing is deleted.')).toBeVisible();
    await expectNoHorizontalOverflow(page);
    await dialog.getByLabel(/I understand these 2 items turn off/).check();
    await dialog.getByRole('button', { name: 'Turn off 2 and save' }).click();

    await expect(dialog.getByText(/Something turned on or off since you reviewed this change/)).toBeVisible();
    await expect(dialog.getByRole('heading', { name: 'Turn off 3 items for Example Client?' })).toBeVisible();
    await expect(dialog.getByRole('region', { name: /Company modules/ })).toContainText('Policies');
    await expect(dialog.getByRole('button', { name: 'Turn off 3 and save' })).toBeDisabled();
    await dialog.getByLabel(/I understand these 3 items turn off/).check();
    await dialog.getByRole('button', { name: 'Turn off 3 and save' }).click();

    await expect(page.getByText('Package saved. 3 items were turned off; their records are kept.')).toBeVisible();
    expect(world.writes.map((write) => write.confirm_downgrade)).toEqual([
      { organization_switch_ids: [], company_switch_ids: [41], employee_app_activation_ids: [], client_portal_profile_ids: [61] },
      { organization_switch_ids: [], company_switch_ids: [41, 42], employee_app_activation_ids: [], client_portal_profile_ids: [61] },
    ]);

    await page.getByRole('link', { name: /Open company modules/ }).click();
    const checklists = moduleRow(page, 'Staff checklists');
    await expect(checklists.getByText('Not in plan', { exact: true })).toBeVisible();
    await checklists.getByText('Change history').click();
    // Both entries: the earlier turn-on and the package change that turned it off, in plain English.
    await expect(checklists.getByText('Started onboarding checklists')).toBeVisible();
    await expect(checklists.getByText('Turned off by a package change: Client moved to payroll only')).toBeVisible();
    await expect(checklists.getByText(/plan_revoked/)).toHaveCount(0);
  });

  test('an org admin reads the package (Client pays) without any way to change it', async ({ page }) => {
    const world: World = { role: 'org_admin', entitlement: { ...companyEntitlement('portals_hr', 'enforced', 3), payer_type: 'client' }, modules: [], writes: [] };
    await mockApi(page, world);
    await page.goto(`/companies/${companyId}/package?tab=change`);
    await expect(page.getByRole('definition').getByText('Client pays', { exact: true })).toBeVisible();
    await expect(page.getByRole('definition').getByText('Portals & HR', { exact: true })).toBeVisible();
    await expect(page.getByRole('tab')).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Change package' })).toHaveCount(0);
    await expect(page.getByText(/Only a platform administrator can change/)).toBeVisible();
    expect(world.writes).toEqual([]);
  });

  test('a client login, and a support view (View-As) of one, never sees the package or commercial terms', async ({ page }) => {
    const world: World = { role: 'client', entitlement: { ...companyEntitlement('base', 'enforced', 3), payer_type: 'client' }, modules: [], writes: [] };
    await mockApi(page, world);
    for (const viewAs of [false, true]) {
      // The support handoff is read when the app loads, so start from a fresh document.
      if (viewAs) await page.goto('about:blank');
      await page.goto(viewAs ? `/app#support-view=${supportToken}` : '/app');
      if (viewAs) await expect(page.getByRole('region', { name: 'View only' })).toContainText('Viewing as Example Client Manager');
      await expect(page.getByText('Client portal', { exact: true }).first()).toBeVisible();
      await expect(page.getByRole('link', { name: 'Client plan & features' })).toHaveCount(0);
      await expect(page.getByText(/Firm pays|Client pays|Workforce Suite|Plan enforcement/)).toHaveCount(0);
      // The route itself is staff only.
      await page.goto(`/companies/${companyId}/package`);
      await expect(page).not.toHaveURL(/\/package/);
      await expect(page.getByRole('heading', { name: 'Client plan & features' })).toHaveCount(0);
    }
  });

  for (const width of [390, 1280]) {
    test(`Company package and modules fit ${width}px with no horizontal overflow`, async ({ page }) => {
      const world: World = { entitlement: companyEntitlement('workforce_suite', 'enforced', 2), modules: [
        hrModule('hr.checklists', 'Staff checklists', { on: true, latest_id: 41, history: [{ id: 41, on: true, at, by: 'Example Platform Admin' }] }),
        hrModule('hr.policies', 'Policies', { activation_blocker: 'Add at least one active policy first.' }),
      ], writes: [] };
      world.entitlement.addon_module_keys = ['company.register_import', 'company.certified_payroll', 'company.website'];
      await mockApi(page, world);
      await page.setViewportSize({ width, height: 900 });
      await page.goto(`/companies/${companyId}/package`);
      await expect(page.getByText('Workforce Suite', { exact: true }).first()).toBeVisible();
      await expect(page.getByRole('definition').getByText('Firm pays', { exact: true })).toBeVisible();
      await expectNoHorizontalOverflow(page);
      await expectNoPrices(page);
      await page.getByRole('tab', { name: 'Change package' }).click();
      await expect(page.getByRole('radio', { name: /^Workforce Suite/ })).toBeChecked();
      await expectNoHorizontalOverflow(page);
      await expectNoPrices(page);
      await page.goto(`/companies/${companyId}/operating-profile#company-modules`);
      await expect(moduleRow(page, 'Policies').getByText('Off · checks pending')).toBeVisible();
      await expectNoHorizontalOverflow(page);
      await expectNoPrices(page);
    });
  }
});
