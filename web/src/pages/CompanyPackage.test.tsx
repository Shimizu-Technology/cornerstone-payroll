// @vitest-environment jsdom
import { ClerkInstanceContext } from '@clerk/shared/react';
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ContextType } from 'react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError, MFA_REQUIRED_EVENT } from '@/services/api';
import {
  platformEntitlementsApi,
  type CompanyEntitlement, type EntitlementConflicts, type EntitlementDryRun, type PlatformCatalog, type StaffAuthEntitlements,
} from '@/services/platform-entitlements';
import { CompanyPackage } from './CompanyPackage';

vi.mock('@/services/platform-entitlements', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/platform-entitlements')>(),
  platformEntitlementsApi: {
    catalog: vi.fn(), company: vi.fn(), previewCompany: vi.fn(), sendCompanyWithToken: vi.fn(),
    organization: vi.fn(), previewOrganization: vi.fn(), sendOrganizationWithToken: vi.fn(),
  },
}));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <h1>{title}</h1> }));
vi.mock('@/lib/payrollBusinessDate', () => ({ guamBusinessDate: () => '2026-12-07' }));

const actor = vi.hoisted(() => ({
  clientCapabilities: [] as string[],
  role: 'super_admin',
  capabilities: ['payroll_operations', 'manage_client_administration', 'manage_platform'],
  entitlements: undefined as unknown,
  viewAs: false,
  refreshUser: vi.fn(),
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  loading: false,
  activeCompanyId: 7,
  activeCompany: { id: 7, name: 'Example Client', client_capabilities: actor.clientCapabilities },
}) }));
vi.mock('@/support/grant', () => ({ get supportToken() { return actor.viewAs ? 'a'.repeat(43) : null; } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { id: 1, role: actor.role, company_id: 7, company_name: 'Example Client' },
  entitlements: actor.entitlements,
  isSuperAdmin: actor.role === 'super_admin',
  hasCapability: (capability: string) => actor.capabilities.includes(capability),
  refreshUser: actor.refreshUser,
}) }));

// The real Clerk step-up hook against a stubbed Clerk instance (as in CompanyModules.test.tsx).
const { getToken } = vi.hoisted(() => ({ getToken: vi.fn() }));
vi.mock('@clerk/react', async (importOriginal) => ({
  ...await importOriginal<typeof import('@clerk/react')>(),
  useAuth: () => ({ getToken }),
}));
vi.mock('@/lib/useOptionalStepUpRequest', async () => ({
  useOptionalStepUpRequest: (await import('@/lib/useStepUpRequest')).useStepUpRequest,
}));
type Clerk = NonNullable<ContextType<typeof ClerkInstanceContext>>['value'];
const openReverification = vi.fn<Clerk['__internal_openReverification']>();
const clerk = { __internal_openReverification: openReverification, session: { reload: () => Promise.resolve() } } as unknown as Clerk;

const catalog: PlatformCatalog = {
  modules: {
    version: 1,
    modules: [
      { key: 'core.payroll', scope: 'company', label: 'Core Payroll', kind: 'base', description: 'Payroll engine and filings.', always_entitled: true, placeholder: false, requires: [], implies: [], surfaces: [], switch_keys: [] },
      { key: 'company.portals_and_hr', scope: 'company', label: 'Portals & HR', kind: 'tier', description: 'Client Portal, Employee App, and HR tools.', always_entitled: false, placeholder: false, requires: [], implies: [], surfaces: [], switch_keys: ['hr.checklists'] },
      { key: 'company.timekeeping', scope: 'company', label: 'Timekeeping', kind: 'tier', description: 'Phone clock and kiosk.', always_entitled: false, placeholder: false, requires: [], implies: [], surfaces: [], switch_keys: [] },
      { key: 'company.certified_payroll', scope: 'company', label: 'Certified Payroll', kind: 'addon', description: 'Prevailing-wage projects and weekly certified payroll reports.', always_entitled: false, placeholder: false, requires: [], implies: [], surfaces: [], switch_keys: ['payroll.certified_payroll'] },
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
  enforcement_modes: ['advisory', 'enforced'],
  payer_types: ['firm', 'client'],
  organization_limit_keys: [],
  company_limit_keys: [],
};

const legacy: CompanyEntitlement = {
  company_id: 7, company_name: 'Example Client', organization_id: 1, legacy: true, practice_copy: false, demo: false,
  version: null, effective_on: null, plan_key: null, plan_label: null, addon_module_keys: [], payer_type: null,
  enforcement_mode: 'advisory', organization_enforcement_mode: 'advisory', limits: {}, module_keys: ['core.payroll'], organization_module_keys: [],
};
const portals: CompanyEntitlement = {
  ...legacy, legacy: false, version: 2, effective_on: '2026-12-01', plan_key: 'portals_hr', plan_label: 'Portals & HR',
  payer_type: 'client', enforcement_mode: 'enforced', module_keys: ['core.payroll', 'company.portals_and_hr'],
};
const base: CompanyEntitlement = { ...portals, version: 3, plan_key: 'base', plan_label: 'Base', module_keys: ['core.payroll'] };

const noConflicts: EntitlementConflicts = {
  has_conflicts: false, has_blocking_conflicts: false, requires_confirmation: false, confirmation_flags_required: [],
  confirmation_payload: { organization_switch_ids: [], company_switch_ids: [], employee_app_activation_ids: [], client_portal_profile_ids: [] },
  organization_switches: [], company_switches: [], employee_app_activations: [], operating_profiles: [], firm_ops_usage: [], limit_conflicts: [],
};
const downgradeConflicts: EntitlementConflicts = {
  ...noConflicts, has_conflicts: true, has_blocking_conflicts: true, requires_confirmation: true, confirmation_flags_required: ['confirm_downgrade'],
  confirmation_payload: { organization_switch_ids: [], company_switch_ids: [41], employee_app_activation_ids: [51], client_portal_profile_ids: [61] },
  company_switches: [{ id: 41, company_id: 7, company_name: 'Example Client', key: 'hr.checklists', label: 'Staff checklists', owning_module: 'company.portals_and_hr', also_entitled_by: [], blocking: true }],
  employee_app_activations: [{ id: 51, company_id: 7, company_name: 'Example Client', part: 'employee_portal.features.stubs', activated_at: '2026-11-20T00:00:00Z', module_key: 'company.portals_and_hr', blocking: true }],
  operating_profiles: [{ id: 61, company_id: 7, company_name: 'Example Client', version: 3, effective_on: '2026-11-01', ends_on: null, client_portal_enabled: true, employee_portal_enabled: true, employee_app_switch_keys: [], module_key: 'company.portals_and_hr', blocking: true }],
};
const refreshedConflicts: EntitlementConflicts = {
  ...downgradeConflicts,
  confirmation_payload: { ...downgradeConflicts.confirmation_payload, company_switch_ids: [41, 42] },
  company_switches: [...downgradeConflicts.company_switches, { id: 42, company_id: 7, company_name: 'Example Client', key: 'hr.policies', label: 'Policies', owning_module: 'company.portals_and_hr', also_entitled_by: [], blocking: true }],
};
const dryRun = (current: CompanyEntitlement, proposed: CompanyEntitlement, conflicts = noConflicts): EntitlementDryRun<CompanyEntitlement> => ({
  dry_run: true, can_apply: !conflicts.has_blocking_conflicts, requires_confirmation: conflicts.requires_confirmation,
  confirmation_flags_required: conflicts.confirmation_flags_required, confirmation_payload: conflicts.confirmation_payload,
  current, proposed, conflicts,
});
const reverification = () => Response.json({
  clerk_error: { type: 'forbidden', reason: 'reverification-error', metadata: { reverification: { level: 'second_factor', afterMinutes: 10 } } },
}, { status: 403 });

function Location() {
  const location = useLocation();
  return <output data-testid="location">{location.pathname + location.search}</output>;
}
function renderPackage(path = '/companies/7/package') {
  return render(
    <ClerkInstanceContext.Provider value={{ value: clerk }}>
      <MemoryRouter initialEntries={[path]}>
        <Routes><Route path="/companies/:companyId/package" element={<><CompanyPackage /><Location /></>} /></Routes>
      </MemoryRouter>
    </ClerkInstanceContext.Provider>,
  );
}
const api = vi.mocked(platformEntitlementsApi);

beforeEach(() => {
  vi.resetAllMocks();
  window.sessionStorage.clear();
  actor.role = 'super_admin';
  actor.capabilities = ['payroll_operations', 'manage_client_administration', 'manage_platform'];
  actor.entitlements = undefined;
  actor.viewAs = false;
  actor.clientCapabilities = [];
  actor.refreshUser.mockResolvedValue(undefined);
  getToken.mockResolvedValue('session-token');
  api.catalog.mockResolvedValue(catalog);
});
afterEach(cleanup);

describe('CompanyPackage read-only views', () => {
  it('shows a legacy client as plan not assigned and advisory, read only for org admins, with zero prices', async () => {
    actor.role = 'org_admin';
    api.company.mockResolvedValue(legacy);
    const view = renderPackage();
    expect(await screen.findByText('Legacy / plan not assigned (advisory)')).toBeTruthy();
    expect(screen.getByText('Advisory')).toBeTruthy();
    expect(screen.getByText(/doesn’t have a plan yet\. Nothing is limited/)).toBeTruthy();
    expect(screen.queryByRole('tab')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Change package' })).toBeNull();
    expect(screen.getByText(/Only a platform administrator can change/)).toBeTruthy();
    expect(screen.getByRole('link', { name: /Open company modules/ }).getAttribute('href')).toBe('/companies/7/operating-profile#company-modules');
    expect(view.container.textContent).not.toMatch(/\$|USD|per month|\/mo\b|price/i);
  });

  it('shows accountants the package from /auth/me without calling the entitlements API', async () => {
    actor.role = 'accountant';
    actor.capabilities = ['payroll_operations'];
    actor.entitlements = {
      organization_id: 1, organization_modules: [], organization_enforcement_mode: 'advisory', organization_legacy: false,
      company_id: 7, company_plan: 'portals_hr', company_addons: ['company.website'], company_modules: ['core.payroll', 'company.portals_and_hr', 'company.website'],
      company_legacy: false, payer_type: 'client', enforcement_mode: 'enforced',
      limits_summary: {} as StaffAuthEntitlements['limits_summary'],
    } satisfies StaffAuthEntitlements;
    renderPackage();
    expect(await screen.findByText('Client pays')).toBeTruthy();
    expect(screen.getAllByText('Portals & HR').length).toBeGreaterThan(0);
    expect(screen.getByText('Enforced')).toBeTruthy();
    expect(screen.getAllByText('Website').length).toBeGreaterThan(0);
    expect(api.company).not.toHaveBeenCalled();
    expect(screen.queryByRole('button', { name: 'Change package' })).toBeNull();
  });

  it('keeps a super admin in a support view (View-As) read only', async () => {
    actor.viewAs = true;
    api.company.mockResolvedValue(portals);
    renderPackage('/companies/7/package?tab=change');
    expect(await screen.findByText('Client pays')).toBeTruthy();
    expect(screen.queryByRole('tab')).toBeNull();
    expect(screen.queryByRole('form', { name: 'Change package' })).toBeNull();
    expect(screen.getByText(/support view, so this page is read only/)).toBeTruthy();
  });

  it('reads the API for an accountant granted client management for this client', async () => {
    actor.role = 'accountant';
    actor.capabilities = ['payroll_operations'];
    actor.clientCapabilities = ['manage_client_administration'];
    api.company.mockResolvedValue(portals);
    renderPackage();
    expect(await screen.findByText('Client pays')).toBeTruthy();
    expect(api.company).toHaveBeenCalledWith(7, expect.anything());
    expect(screen.queryByRole('button', { name: 'Change package' })).toBeNull();
  });

  it('shows a practice copy from /auth/me as having no package, without offering an assignment', async () => {
    actor.role = 'accountant';
    actor.capabilities = ['payroll_operations'];
    actor.entitlements = {
      organization_id: 1, organization_modules: [], organization_enforcement_mode: 'advisory', organization_legacy: false,
      company_id: 7, company_plan: null, company_addons: [], company_modules: [], company_legacy: false, payer_type: null,
      enforcement_mode: 'advisory', limits_summary: {} as StaffAuthEntitlements['limits_summary'],
    } satisfies StaffAuthEntitlements;
    renderPackage();
    expect(await screen.findByText('Practice copy · no package')).toBeTruthy();
    expect(screen.getByText(/Practice copies don’t have a package/)).toBeTruthy();
    expect(screen.queryByText(/can assign one/)).toBeNull();
  });

  it('offers the way back to Organization package, filters and all, and ignores any other return path', async () => {
    api.company.mockResolvedValue(portals);
    renderPackage(`/companies/7/package?return_to=${encodeURIComponent('/settings/organization-package?show=live&q=harbor')}`);
    const back = await screen.findByRole('link', { name: /Back to organization package/ });
    expect(back.getAttribute('href')).toBe('/settings/organization-package?show=live&q=harbor');
    cleanup();
    renderPackage(`/companies/7/package?return_to=${encodeURIComponent('https://example.test/settings/organization-package')}`);
    expect(await screen.findByText('Client pays')).toBeTruthy();
    expect(screen.queryByRole('link', { name: /Back to organization package/ })).toBeNull();
  });

  it('shows the server’s explanation when the package is temporarily unavailable', async () => {
    api.company.mockRejectedValue(new ApiError('This test workspace is still being prepared. Try again after its verified copy is ready.', 409));
    renderPackage();
    expect(await screen.findByText(/still being prepared/)).toBeTruthy();
  });

  it('explains a refused load in plain English with a retry', async () => {
    api.company.mockRejectedValueOnce(new Error('boom')).mockResolvedValueOnce(portals);
    renderPackage();
    expect(await screen.findByText('The company package could not be loaded.')).toBeTruthy();
    await userEvent.setup().click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('Client pays')).toBeTruthy();
  });
});

describe('CompanyPackage changes by a platform admin', () => {
  it('assigns a legacy client a plan safely: dry-run preview, Guam (ChST) date, fresh second factor, then save', async () => {
    const user = userEvent.setup();
    api.company.mockResolvedValue(legacy);
    api.previewCompany.mockImplementation(async (_id, changes) => dryRun(legacy, { ...legacy, legacy: false, plan_key: changes.plan_key ?? 'base', module_keys: changes.plan_key === 'portals_hr' ? ['core.payroll', 'company.portals_and_hr'] : ['core.payroll'] }));
    getToken.mockResolvedValueOnce('session-token').mockResolvedValueOnce('verified-token');
    openReverification.mockImplementation((props) => props?.afterVerification?.({}));
    api.sendCompanyWithToken
      .mockResolvedValueOnce(reverification())
      .mockResolvedValueOnce(Response.json({ ...portals, enforcement_mode: 'advisory', payer_type: 'firm', conflicts: noConflicts }));

    renderPackage();
    await user.click(await screen.findByRole('button', { name: 'Change package' }));
    expect(screen.getByTestId('location').textContent).toBe('/companies/7/package?tab=change');
    const form = within(screen.getByRole('form', { name: 'Change package' }));
    // Opening a legacy client is not an edit: no draft is kept until something changes.
    expect(window.sessionStorage.getItem('company-package-draft:7')).toBeNull();
    expect((form.getByRole('radio', { name: /^Base/ }) as HTMLInputElement).checked).toBe(true);
    expect((form.getByRole('radio', { name: /Firm pays/ }) as HTMLInputElement).checked).toBe(true);
    expect((form.getByRole('radio', { name: /Advisory/ }) as HTMLInputElement).checked).toBe(true);
    expect(form.getByText('Effective date · Guam (ChST)')).toBeTruthy();
    expect(form.getByText(/Today, Mon, Dec 7, 2026|Today, .*Dec 7, 2026/)).toBeTruthy();

    await user.click(form.getByRole('radio', { name: /^Portals & HR/ }));
    expect(await form.findByText(/Adds Portals & HR\./)).toBeTruthy();
    expect(form.getByText('Nothing in use is turned off.')).toBeTruthy();
    expect(form.getByText(/Adding a module doesn’t turn anything on/)).toBeTruthy();
    await user.type(form.getByLabelText('Reason for this change'), 'Client signed up for portals');
    await user.click(form.getByRole('button', { name: 'Save package' }));

    expect(await screen.findByText('Package saved. Nothing was turned on or off.')).toBeTruthy();
    expect(openReverification).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ level: 'second_factor' }));
    const write = { plan_key: 'portals_hr', addon_module_keys: [], payer_type: 'firm', enforcement_mode: 'advisory', effective_on: '2026-12-07', reason: 'Client signed up for portals' };
    expect(api.sendCompanyWithToken.mock.calls).toEqual([['session-token', 7, write], ['verified-token', 7, write]]);
    await waitFor(() => expect(screen.getByTestId('location').textContent).toBe('/companies/7/package'));
    expect(actor.refreshUser).toHaveBeenCalled();
    expect(window.sessionStorage.getItem('company-package-draft:7')).toBeNull();
  });

  it('confirms a downgrade across all four surfaces, refreshes a stale list, and saves the confirmed payload', async () => {
    const user = userEvent.setup();
    api.company.mockResolvedValue(portals);
    api.previewCompany
      .mockResolvedValueOnce(dryRun(portals, base, downgradeConflicts))
      .mockResolvedValue(dryRun(portals, base, refreshedConflicts));
    api.sendCompanyWithToken
      .mockResolvedValueOnce(Response.json({ code: 'downgrade_confirmation_stale', error: 'stale', conflicts: refreshedConflicts }, { status: 409 }))
      .mockResolvedValueOnce(Response.json({ ...base, conflicts: noConflicts, cascade: {
        revoked_organization_switch_ids: [], revoked_company_switch_ids: [41, 42], revoked_employee_app_activation_ids: [51],
        updated_profile_ids: [61], cleared_tax_staff_shared_login_flag: false,
      } }));

    renderPackage('/companies/7/package?tab=change');
    const form = within(await screen.findByRole('form', { name: 'Change package' }));
    await user.click(form.getByRole('radio', { name: /^Base/ }));
    expect(await form.findByText(/Saving turns off 3 items in use/)).toBeTruthy();
    await user.type(form.getByLabelText('Reason for this change'), 'Client moved to payroll only');
    await user.click(form.getByRole('button', { name: 'Save package' }));

    const dialog = within(await screen.findByRole('dialog'));
    expect(dialog.getByRole('heading', { name: 'Turn off 3 items for Example Client?' })).toBeTruthy();
    expect(dialog.getByText('Portals & HR to Base', { exact: false })).toBeTruthy();
    expect(dialog.getByRole('region', { name: /Company modules/ })).toBeTruthy();
    expect(dialog.getByRole('region', { name: /Employee App/ })).toBeTruthy();
    expect(dialog.getByRole('region', { name: /Client and Employee Portal/ })).toBeTruthy();
    expect(dialog.getByText('Staff checklists')).toBeTruthy();
    expect(dialog.getByText('Pay stubs')).toBeTruthy();
    expect(dialog.getByText('Client portal, Employee portal')).toBeTruthy();
    expect(dialog.getByText('Nothing is deleted.')).toBeTruthy();
    const confirm = dialog.getByRole('button', { name: 'Turn off 3 and save' }) as HTMLButtonElement;
    expect(confirm.disabled).toBe(true);
    expect((dialog.getByLabelText('Reason for this change') as HTMLTextAreaElement).value).toBe('Client moved to payroll only');
    await user.click(dialog.getByLabelText(/I understand these 3 items turn off/));
    await user.click(confirm);

    // The list changed after the preview: the refreshed list replaces it and needs confirming again.
    expect(await dialog.findByText('Policies')).toBeTruthy();
    expect(dialog.getByText(/Something turned on or off since you reviewed this change/)).toBeTruthy();
    expect(dialog.getByRole('heading', { name: 'Turn off 4 items for Example Client?' })).toBeTruthy();
    expect((dialog.getByRole('button', { name: 'Turn off 4 and save' }) as HTMLButtonElement).disabled).toBe(true);
    await user.click(dialog.getByLabelText(/I understand these 4 items turn off/));
    await user.click(dialog.getByRole('button', { name: 'Turn off 4 and save' }));

    expect(await screen.findByText('Package saved. 4 items were turned off; their records are kept.')).toBeTruthy();
    const confirmedWrite = api.sendCompanyWithToken.mock.calls.map((call) => call[2].confirm_downgrade);
    expect(confirmedWrite).toEqual([downgradeConflicts.confirmation_payload, refreshedConflicts.confirmation_payload]);
    expect(api.previewCompany).toHaveBeenCalledTimes(2);
  });

  it('offers a retry after a lock conflict and resends the same confirmed change', async () => {
    const user = userEvent.setup();
    api.company.mockResolvedValue(portals);
    api.previewCompany.mockResolvedValue(dryRun(portals, { ...portals, payer_type: 'firm' }));
    api.sendCompanyWithToken
      .mockResolvedValueOnce(Response.json({ code: 'entitlement_lock_conflict', error: 'Concurrent' }, { status: 409 }))
      .mockResolvedValueOnce(Response.json({ ...portals, payer_type: 'firm', conflicts: noConflicts }));
    renderPackage('/companies/7/package?tab=change');
    const form = within(await screen.findByRole('form', { name: 'Change package' }));
    await user.click(form.getByRole('radio', { name: /Firm pays/ }));
    await form.findByText('Nothing in use is turned off.');
    await user.type(form.getByLabelText('Reason for this change'), 'Firm covers this client');
    await user.click(form.getByRole('button', { name: 'Save package' }));
    expect(await form.findByText(/Someone else is changing this account right now/)).toBeTruthy();
    await user.type(form.getByLabelText('Reason for this change'), ' from January');
    await user.click(form.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('Package saved. Nothing was turned on or off.')).toBeTruthy();
    // Only what changed goes out, so a concurrent enforcement change isn't overwritten; the retry uses the edited reason.
    expect(api.sendCompanyWithToken.mock.calls.map((call) => call[2])).toEqual([
      { payer_type: 'firm', effective_on: '2026-12-07', reason: 'Firm covers this client' },
      { payer_type: 'firm', effective_on: '2026-12-07', reason: 'Firm covers this client from January' },
    ]);
    expect(api.previewCompany).toHaveBeenCalledWith(7, { payer_type: 'firm', effective_on: '2026-12-07' });
  });

  it('reports a cancelled sign-in check without saving', async () => {
    const user = userEvent.setup();
    api.company.mockResolvedValue(portals);
    api.previewCompany.mockResolvedValue(dryRun(portals, { ...portals, enforcement_mode: 'advisory' }));
    openReverification.mockImplementation((props) => props?.afterVerificationCancelled?.());
    api.sendCompanyWithToken.mockResolvedValue(reverification());
    renderPackage('/companies/7/package?tab=change');
    const form = within(await screen.findByRole('form', { name: 'Change package' }));
    await user.click(form.getByRole('radio', { name: /Advisory/ }));
    await form.findByText('Nothing in use is turned off.');
    await user.type(form.getByLabelText('Reason for this change'), 'Pause enforcement');
    await user.click(form.getByRole('button', { name: 'Save package' }));
    expect(await form.findByText('Sign-in check cancelled. Nothing was changed.')).toBeTruthy();
  });

  it('explains two-step enrollment in place without starting the app-wide sign-in flow', async () => {
    const user = userEvent.setup();
    const onMfa = vi.fn();
    window.addEventListener(MFA_REQUIRED_EVENT, onMfa);
    api.company.mockResolvedValue(portals);
    api.previewCompany.mockResolvedValue(dryRun(portals, { ...portals, enforcement_mode: 'advisory' }));
    api.sendCompanyWithToken.mockResolvedValue(Response.json({
      error: 'Set up two-step sign-in on your own account before changing platform entitlements.', code: 'mfa_enrollment_required',
    }, { status: 403 }));
    try {
      renderPackage('/companies/7/package?tab=change');
      const form = within(await screen.findByRole('form', { name: 'Change package' }));
      await user.click(form.getByRole('radio', { name: /Advisory/ }));
      await user.type(form.getByLabelText('Reason for this change'), 'Pause enforcement');
      await user.click(form.getByRole('button', { name: 'Save package' }));
      expect(await form.findByText('Set up two-step sign-in on your own account before changing platform entitlements.')).toBeTruthy();
      expect(onMfa).not.toHaveBeenCalled();
      expect(openReverification).not.toHaveBeenCalled();
    } finally {
      window.removeEventListener(MFA_REQUIRED_EVENT, onMfa);
    }
  });

  it('saves when Save is pressed right after an edit, before the live preview would have run', async () => {
    const user = userEvent.setup();
    api.company.mockResolvedValue(portals);
    api.previewCompany.mockResolvedValue(dryRun(portals, { ...portals, plan_key: 'workforce_suite' }));
    api.sendCompanyWithToken.mockResolvedValue(Response.json({ ...portals, plan_key: 'workforce_suite', conflicts: noConflicts }));
    renderPackage('/companies/7/package?tab=change');
    const form = within(await screen.findByRole('form', { name: 'Change package' }));
    // The catalog's placeholder flag drives the add-on card; Certified Payroll is a real add-on.
    expect(form.getByRole('checkbox', { name: 'Certified Payroll' })).toBeTruthy();
    expect(form.queryByText('Reserved. No features use it yet.')).toBeNull();
    await user.type(form.getByLabelText('Reason for this change'), 'Adding timekeeping');
    await user.click(form.getByRole('radio', { name: /^Workforce Suite/ }));
    await user.click(form.getByRole('button', { name: 'Save package' }));
    expect(await screen.findByText('Package saved. Nothing was turned on or off.')).toBeTruthy();
    await new Promise((resolve) => setTimeout(resolve, 400));
    expect(api.previewCompany).toHaveBeenCalledTimes(1);
    expect(api.sendCompanyWithToken.mock.calls[0][2]).toEqual({ plan_key: 'workforce_suite', effective_on: '2026-12-07', reason: 'Adding timekeeping' });
  });

  it('names only what changes in the confirmation, never "Portals & HR to Portals & HR"', async () => {
    const user = userEvent.setup();
    api.company.mockResolvedValue(portals);
    api.previewCompany.mockResolvedValue(dryRun(portals, portals, downgradeConflicts));
    renderPackage('/companies/7/package?tab=change');
    const form = within(await screen.findByRole('form', { name: 'Change package' }));
    await user.click(form.getByRole('checkbox', { name: /Website/ }));
    await user.click(form.getByRole('radio', { name: /Firm pays/ }));
    await user.type(form.getByLabelText('Reason for this change'), 'Add the website');
    await user.click(form.getByRole('button', { name: 'Save package' }));
    const dialog = within(await screen.findByRole('dialog'));
    expect(dialog.getByText(/Add-ons change; Client pays to firm pays\./)).toBeTruthy();
    expect(dialog.queryByText(/Portals & HR to Portals & HR/)).toBeNull();
  });

  it('moves between tabs with the arrow keys', async () => {
    const user = userEvent.setup();
    api.company.mockResolvedValue(portals);
    renderPackage();
    const overview = await screen.findByRole('tab', { name: 'Overview' });
    expect(overview.getAttribute('tabindex')).toBe('0');
    overview.focus();
    await user.keyboard('{ArrowRight}');
    await waitFor(() => expect(screen.getByTestId('location').textContent).toBe('/companies/7/package?tab=change'));
    expect(document.activeElement).toBe(screen.getByRole('tab', { name: 'Change package' }));
    await user.keyboard('{ArrowLeft}');
    await waitFor(() => expect(screen.getByTestId('location').textContent).toBe('/companies/7/package'));
  });

  it('keeps the selected tab and the unsaved draft across a reload until discarded', async () => {
    const user = userEvent.setup();
    api.company.mockResolvedValue(portals);
    api.previewCompany.mockResolvedValue(dryRun(portals, { ...portals, plan_key: 'workforce_suite' }));
    const first = renderPackage('/companies/7/package?tab=change');
    let form = within(await screen.findByRole('form', { name: 'Change package' }));
    await user.click(form.getByRole('radio', { name: /^Workforce Suite/ }));
    await user.type(form.getByLabelText('Reason for this change'), 'Adding timekeeping');
    first.unmount();

    renderPackage('/companies/7/package?tab=change');
    form = within(await screen.findByRole('form', { name: 'Change package' }));
    expect(form.getByText('We kept your unsaved changes from before.')).toBeTruthy();
    expect((form.getByRole('radio', { name: /^Workforce Suite/ }) as HTMLInputElement).checked).toBe(true);
    expect((form.getByLabelText('Reason for this change') as HTMLTextAreaElement).value).toBe('Adding timekeeping');
    await user.click(form.getByRole('button', { name: 'Discard them' }));
    expect((form.getByRole('radio', { name: /^Portals & HR/ }) as HTMLInputElement).checked).toBe(true);
    await waitFor(() => expect(window.sessionStorage.getItem('company-package-draft:7')).toBeNull());
  });
});
