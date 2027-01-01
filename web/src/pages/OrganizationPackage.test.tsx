// @vitest-environment jsdom
import { ClerkInstanceContext } from '@clerk/shared/react';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ContextType } from 'react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest';
import { ApiError } from '@/services/api';
import {
  organizationModuleSwitchesApi,
  type OrganizationModuleSwitch, type OrganizationModuleSwitchStatus,
} from '@/services/organization-module-switches';
import {
  platformEntitlementsApi,
  type EntitlementConflicts, type EntitlementDryRun, type OrganizationEntitlement, type OrganizationEntitlementView, type PlatformCatalog,
} from '@/services/platform-entitlements';
import { OrganizationPackage } from './OrganizationPackage';

vi.mock('@/services/platform-entitlements', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/platform-entitlements')>(),
  platformEntitlementsApi: {
    catalog: vi.fn(), company: vi.fn(), previewCompany: vi.fn(), sendCompanyWithToken: vi.fn(),
    organization: vi.fn(), previewOrganization: vi.fn(), sendOrganizationWithToken: vi.fn(),
  },
}));
vi.mock('@/services/organization-module-switches', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/organization-module-switches')>(),
  organizationModuleSwitchesApi: { get: vi.fn(), update: vi.fn(), sendWithToken: vi.fn() },
}));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, contextValue }: { title: string; contextValue?: string }) => <><h1>{title}</h1><p>{contextValue}</p></>,
}));
const clock = vi.hoisted(() => ({ today: '2026-12-07' }));
vi.mock('@/lib/payrollBusinessDate', () => ({ guamBusinessDate: () => clock.today }));

const actor = vi.hoisted(() => ({
  role: 'super_admin',
  userId: 1,
  viewAs: false,
  activeOrganizationId: 1 as number | null,
  companyLoading: false,
  activeCompany: { id: 7, name: 'Example Client', organization_id: 1, active: true, payroll_environment: 'live' } as Record<string, unknown>,
  companies: [] as Record<string, unknown>[],
  switchCompany: vi.fn(),
  refreshUser: vi.fn(),
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  loading: actor.companyLoading,
  activeOrganizationId: actor.activeOrganizationId,
  activeOrganizationName: actor.activeOrganizationId === 1 ? 'Example Firm' : 'Second Firm',
  organizations: [{ id: 1, name: 'Example Firm' }, { id: 2, name: 'Second Firm' }],
  activeCompany: actor.activeCompany,
  activeCompanyId: actor.activeCompany.id,
  companies: actor.companies,
  switchCompany: actor.switchCompany,
}) }));
vi.mock('@/support/grant', () => ({ get supportToken() { return actor.viewAs ? 'a'.repeat(43) : null; } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { id: actor.userId, role: actor.role, organization_id: 1, organization_name: 'Example Firm' },
  entitlements: undefined,
  isSuperAdmin: actor.role === 'super_admin',
  hasCapability: () => true,
  refreshUser: actor.refreshUser,
}) }));

// The real Clerk step-up hook against a stubbed Clerk instance (as in CompanyPackage.test.tsx).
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
      { key: 'org.firm_ops', scope: 'organization', label: 'Firm Operations', kind: 'addon', description: 'Invoicing, finance books and expenses.', always_entitled: false, placeholder: false, requires: [], implies: ['org.website'], surfaces: [], switch_keys: ['org.firm_ops.enabled'] },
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

const capacity = (overrides: { clients?: Partial<OrganizationEntitlement['capacity']['live_payroll_clients']>; seats?: Partial<OrganizationEntitlement['capacity']['staff_seats']> } = {}) => ({
  live_payroll_clients: { count: 3, limit: 5, unlimited: false, over_limit: false, ...overrides.clients },
  staff_seats: {
    count: 4, regular_limit: 5, seasonal_limit: 0, seasonal_seats_active_until: null, seasonal_boost_active: false,
    capacity: 5, unlimited: false, over_limit: false, ...overrides.seats,
  },
  custom_domain_limit: 1,
});

const firm: OrganizationEntitlement = {
  organization_id: 1, organization_name: 'Example Firm', legacy: false, version: 3, effective_on: '2026-12-01',
  enforcement_mode: 'advisory', enabled_module_keys: ['org.firm_ops'], module_keys: ['org.firm_ops', 'org.website'],
  implied_module_keys: ['org.website'],
  limits: { client_limit: 5, staff_seat_limit: 5, seasonal_seat_limit: 0, custom_domain_limit: 1 },
  seasonal_seats_active_until: null,
  capacity: capacity(),
  companies: [
    { id: 7, name: 'Example Client', active: true, live_payroll: true, demo: false, practice_copy: false, legacy: false, plan_key: 'portals_hr', addon_module_keys: ['company.website'], payer_type: 'client', enforcement_mode: 'enforced' },
    { id: 8, name: 'Harbor Bakery', active: true, live_payroll: true, demo: false, practice_copy: false, legacy: true, plan_key: null, addon_module_keys: [], payer_type: null, enforcement_mode: 'advisory' },
    { id: 9, name: 'Demo Diner', active: true, live_payroll: true, demo: true, practice_copy: false, legacy: false, plan_key: 'base', addon_module_keys: [], payer_type: 'firm', enforcement_mode: 'advisory' },
    { id: 10, name: 'Closed Cafe', active: false, live_payroll: true, demo: false, practice_copy: false, legacy: false, plan_key: 'base', addon_module_keys: [], payer_type: 'firm', enforcement_mode: 'advisory' },
  ],
};
const view = (entitlement: OrganizationEntitlement): OrganizationEntitlementView => {
  const copy: Partial<OrganizationEntitlement> = { ...entitlement };
  delete copy.organization_name;
  delete copy.companies;
  return copy as OrganizationEntitlementView;
};

const noConflicts: EntitlementConflicts = {
  has_conflicts: false, has_blocking_conflicts: false, requires_confirmation: false, confirmation_flags_required: [],
  confirmation_payload: { organization_switch_ids: [], company_switch_ids: [], employee_app_activation_ids: [], client_portal_profile_ids: [] },
  organization_switches: [], company_switches: [], employee_app_activations: [], operating_profiles: [], firm_ops_usage: [], limit_conflicts: [],
};
const dryRun = (proposed: OrganizationEntitlementView, conflicts = noConflicts): EntitlementDryRun<OrganizationEntitlementView> => ({
  dry_run: true, can_apply: !conflicts.requires_confirmation, requires_confirmation: conflicts.requires_confirmation,
  confirmation_flags_required: conflicts.confirmation_flags_required, confirmation_payload: conflicts.confirmation_payload,
  current: view(firm), proposed, conflicts,
});
const reverification = () => Response.json({
  clerk_error: { type: 'forbidden', reason: 'reverification-error', metadata: { reverification: { level: 'second_factor', afterMinutes: 10 } } },
}, { status: 403 });

function orgSwitch(key: OrganizationModuleSwitch['key'], overrides: Partial<OrganizationModuleSwitch> = {}): OrganizationModuleSwitch {
  return {
    key, label: key === 'org.firm_ops.enabled' ? 'Firm Operations' : 'Tax staff shared login', on: false, open_switch_id: null, expected_id: null,
    latest_id: null, turned_on_at: null, turned_on_by: null, owning_module: key === 'org.firm_ops.enabled' ? 'org.firm_ops' : 'org.tax_practice',
    entitled: true, permitted: true, enforcement_mode: 'advisory', second_factor_required: key === 'org.tax_staff_shared_login', checks: {},
    readiness_checks: [{ key: 'organization_active', label: 'Organization is active', status: 'passed', detail: 'Organization is active.' }],
    ready: true, activation_blocker: null, history: [], ...overrides,
  };
}
const switchStatus = (switches: OrganizationModuleSwitch[]): OrganizationModuleSwitchStatus => ({
  organization_id: 1, organization_name: 'Example Firm', enforcement_mode: 'advisory', module_switches: switches,
});

function Location() {
  const location = useLocation();
  return <output data-testid="location">{location.pathname + location.search}</output>;
}
function tree(path = '/settings/organization-package?tab=package') {
  return (
    <ClerkInstanceContext.Provider value={{ value: clerk }}>
      <MemoryRouter initialEntries={[path]}>
        <Routes>
          <Route path="/settings/organization-package" element={<><OrganizationPackage /><Location /></>} />
          <Route path="/companies/:companyId/package" element={<Location />} />
        </Routes>
      </MemoryRouter>
    </ClerkInstanceContext.Provider>
  );
}
function renderPage(path = '/settings/organization-package?tab=package') {
  const view = render(tree(path));
  // The router keeps its own history; rerendering only feeds the page new auth and company context.
  return { ...view, refresh: () => view.rerender(tree(path)) };
}
const location = () => screen.getByTestId('location').textContent;
const entitlementsApi = vi.mocked(platformEntitlementsApi);
const switchesApi = vi.mocked(organizationModuleSwitchesApi);

beforeEach(() => {
  vi.resetAllMocks();
  window.sessionStorage.clear();
  actor.role = 'super_admin';
  actor.userId = 1;
  actor.viewAs = false;
  actor.activeOrganizationId = 1;
  actor.companyLoading = false;
  clock.today = '2026-12-07';
  actor.activeCompany = { id: 7, name: 'Example Client', organization_id: 1, active: true, payroll_environment: 'live' };
  actor.companies = [actor.activeCompany];
  actor.refreshUser.mockResolvedValue(undefined);
  getToken.mockResolvedValue('session-token');
  entitlementsApi.catalog.mockResolvedValue(catalog);
  entitlementsApi.organization.mockResolvedValue(firm);
  switchesApi.get.mockResolvedValue(switchStatus([orgSwitch('org.firm_ops.enabled'), orgSwitch('org.tax_staff_shared_login')]));
});
afterEach(cleanup);

describe('Organization package overview', () => {
  it('shows firm modules with implied Website, the mode, capacity, and managed companies, read only for org admins and with zero prices', async () => {
    actor.role = 'org_admin';
    const page = renderPage();
    expect(await screen.findByRole('heading', { name: 'Your plan' })).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'Firm plan & defaults', level: 1 })).toBeTruthy();
    const modules = within(screen.getByRole('region', { name: 'Firm features' }));
    expect(within(modules.getByText('Firm Operations').closest('li')!).getByText('Included')).toBeTruthy();
    expect(within(modules.getByText('Website').closest('li')!).getByText('Included with Firm Operations')).toBeTruthy();
    expect(within(modules.getByText('Tax Practice').closest('li')!).getByText('Not in your plan, still works')).toBeTruthy();
    expect(screen.getAllByRole('definition')[0].textContent).toBe('Nothing is blocked');
    expect(screen.getByText('Started')).toBeTruthy();

    const clients = within(screen.getByRole('region', { name: 'Clients' }));
    expect(clients.getByRole('meter', { name: 'Clients' }).getAttribute('aria-valuetext')).toBe('3 of 5');
    expect(clients.getByText('Demo, practice and inactive clients aren’t counted.')).toBeTruthy();
    const seats = within(screen.getByRole('region', { name: 'Staff' }));
    expect(seats.getByRole('meter').getAttribute('aria-valuetext')).toBe('4 of 5');
    expect(seats.getByText('Extra seats for a busy season: none')).toBeTruthy();

    const table = screen.getByRole('table');
    expect(within(table).getAllByRole('row')).toHaveLength(5);
    const link = within(table).getByRole('link', { name: 'Example Client' });
    expect(link.getAttribute('href')).toBe(`/companies/7/package?return_to=${encodeURIComponent('/settings/organization-package?tab=package')}`);
    const harbor = within(table).getByRole('rowheader', { name: 'Harbor Bakery' }).closest('tr')!;
    expect(within(harbor).getByText('No plan yet')).toBeTruthy();
    expect(within(within(table).getByRole('rowheader', { name: 'Example Client' }).closest('tr')!).getByText('Client pays')).toBeTruthy();
    expect(within(within(table).getByRole('rowheader', { name: 'Demo Diner' }).closest('tr')!).getByText('Demo')).toBeTruthy();

    expect(screen.queryByRole('button', { name: 'Change package' })).toBeNull();
    expect(screen.getByText(/To change your plan, email/)).toBeTruthy();
    expect(page.container.textContent).not.toMatch(/\$\s?\d|USD|per month|per seat|price:/i);
    expect(entitlementsApi.organization).toHaveBeenCalledWith(1, expect.anything());
  });

  it('labels an active seasonal boost with its Guam (ChST) end date', async () => {
    entitlementsApi.organization.mockResolvedValue({ ...firm, capacity: capacity({ seats: { count: 6, seasonal_limit: 3, seasonal_seats_active_until: '2027-04-30', seasonal_boost_active: true, capacity: 8 } }) });
    renderPage();
    const seats = within(await screen.findByRole('region', { name: 'Staff' }));
    expect(seats.getByText('Extra seats for a busy season: +3')).toBeTruthy();
    expect(seats.getByText('Through Apr 30, 2027')).toBeTruthy();
    expect(seats.getByRole('meter').getAttribute('aria-valuetext')).toBe('6 of 8');
    expect(screen.queryByText(/extra seats for your busy season ended/)).toBeNull();
  });

  it('warns after a seasonal window ends while active staff exceed the regular seats', async () => {
    entitlementsApi.organization.mockResolvedValue({
      ...firm, enforcement_mode: 'enforced',
      capacity: capacity({ seats: { count: 7, seasonal_limit: 3, seasonal_seats_active_until: '2026-11-30', seasonal_boost_active: false, capacity: 5, over_limit: true } }),
    });
    renderPage();
    expect(await screen.findByText('The extra seats for your busy season ended on Nov 30, 2026.')).toBeTruthy();
    expect(screen.getByText(/7 staff are above the regular limit of 5\. Everyone keeps their access, but no one new can be added/)).toBeTruthy();
    expect(screen.getByText('Ended Nov 30, 2026')).toBeTruthy();
    expect(screen.getByText('Over limit')).toBeTruthy();
  });

  it('badges every company the Inactive chip counts, including an inactive demo or practice copy', async () => {
    entitlementsApi.organization.mockResolvedValue({ ...firm, companies: [...firm.companies,
      { id: 11, name: 'Retired Demo', active: false, live_payroll: false, demo: true, practice_copy: false, legacy: false, plan_key: 'base', addon_module_keys: [], payer_type: 'firm', enforcement_mode: 'advisory' },
      { id: 12, name: 'Old Practice', active: false, live_payroll: false, demo: false, practice_copy: true, legacy: false, plan_key: null, addon_module_keys: [], payer_type: null, enforcement_mode: 'advisory' },
    ] });
    renderPage('/settings/organization-package?tab=package&show=inactive');
    const table = await screen.findByRole('table');
    const chip = screen.getByRole('button', { name: /Inactive/ });
    expect(chip.textContent).toBe('Inactive3');
    const rows = within(table).getAllByRole('rowheader').map((cell) => cell.closest('tr')!);
    expect(rows).toHaveLength(3);
    for (const row of rows) expect(within(row).getByText('Inactive')).toBeTruthy();
    const badges = (name: string) => within(within(table).getByRole('rowheader', { name }).closest('tr')!).getAllByText(/^(Demo|Practice copy|Inactive)$/).map((badge) => badge.textContent);
    expect(badges('Retired Demo')).toEqual(['Demo', 'Inactive']);
    expect(badges('Old Practice')).toEqual(['Practice copy', 'Inactive']);
  });

  it('keeps search and filter in the URL, and shows an empty state that says how to recover', async () => {
    const user = userEvent.setup();
    // The filters read the address bar, which a memory router doesn't move.
    window.history.replaceState(null, '', '/settings/organization-package?tab=package');
    onTestFinished(() => window.history.replaceState(null, '', '/'));
    renderPage('/settings/organization-package?tab=package&show=live');
    const table = await screen.findByRole('table');
    // Live payroll counts only active, live, non-demo, non-practice companies.
    expect(within(table).getAllByRole('rowheader').map((cell) => cell.textContent)).toEqual(['Example Client', 'Harbor Bakery']);
    expect(screen.getByRole('button', { name: /Your clients/ }).getAttribute('aria-pressed')).toBe('true');

    await user.click(screen.getByRole('button', { name: /No plan yet/ }));
    expect(location()).toBe('/settings/organization-package?tab=package&show=no_plan');
    expect(within(screen.getByRole('table')).getAllByRole('rowheader').map((cell) => cell.textContent)).toEqual(['Harbor Bakery']);

    await user.click(screen.getByRole('button', { name: /^All\d/ }));
    await user.type(screen.getByRole('searchbox', { name: 'Search clients' }), 'zzz');
    await waitFor(() => expect(location()).toBe('/settings/organization-package?tab=package&q=zzz'));
    expect(screen.getByText('No clients match. Clear the search or choose All.')).toBeTruthy();
    expect(screen.getByText('Showing 0 of 4 clients')).toBeTruthy();
  });

  it('returns the managed company link with the current filters as its way back', async () => {
    const user = userEvent.setup();
    renderPage('/settings/organization-package?tab=package&show=live&q=harbor');
    await user.click(await screen.findByRole('link', { name: 'Harbor Bakery' }));
    expect(location()).toBe(`/companies/8/package?return_to=${encodeURIComponent('/settings/organization-package?tab=package&show=live&q=harbor')}`);
  });

  it('explains a refused load without a retry, and offers a retry for anything else', async () => {
    entitlementsApi.organization.mockRejectedValueOnce(new ApiError('Forbidden', 403));
    renderPage();
    expect(await screen.findByText(/package isn’t available to your login/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull();
    cleanup();

    entitlementsApi.organization.mockRejectedValueOnce(new Error('offline')).mockResolvedValueOnce(firm);
    renderPage();
    expect(await screen.findByText(/could not be loaded/)).toBeTruthy();
    await userEvent.setup().click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('heading', { name: 'Your plan' })).toBeTruthy();
  });
});

describe('Organization package tabs', () => {
  it('keeps the active tab in the URL, moves with arrow keys, and starts each tab clean', async () => {
    const user = userEvent.setup();
    renderPage('/settings/organization-package?tab=package&q=harbor');
    await screen.findByRole('table');
    await user.click(screen.getByRole('tab', { name: 'Firm features' }));
    expect(location()).toBe('/settings/organization-package?tab=switches');
    expect(await screen.findByRole('heading', { name: 'Firm Operations' })).toBeTruthy();
    fireEvent.keyDown(screen.getByRole('tab', { name: 'Firm features' }), { key: 'ArrowRight' });
    expect(location()).toBe('/settings/organization-package?tab=package');
    expect(document.activeElement).toBe(screen.getByRole('tab', { name: 'Your plan' }));
  });

  it('opens on the defaults a firm admin can change, with the plan last', async () => {
    renderPage('/settings/organization-package');
    expect((await screen.findByRole('tab', { name: 'Firm defaults' })).getAttribute('aria-selected')).toBe('true');
    expect(screen.getAllByRole('tab').map((tab) => tab.textContent)).toEqual(
      ['Firm defaults', 'Payday checklist (all clients)', 'Who clients call', 'Firm features', 'Your plan']);
  });

  it('still opens the plan from a link saved before, when it was the first tab', async () => {
    renderPage('/settings/organization-package?show=live');
    await screen.findByRole('table');
    expect(screen.getByRole('tab', { name: 'Your plan' }).getAttribute('aria-selected')).toBe('true');
    expect(location()).toBe('/settings/organization-package?show=live&tab=package');
  });

  it('shows each client as a card on a phone, with nothing off to the side', async () => {
    vi.stubGlobal('matchMedia', (query: string) => ({ matches: query === '(max-width: 639px)', addEventListener: vi.fn(), removeEventListener: vi.fn() }));
    try {
      renderPage();
      const card = (await screen.findByRole('link', { name: 'Example Client' })).closest('li')!;
      expect(card.textContent).toContain('Portals & HR plan · Client pays');
      expect(screen.queryByRole('table')).toBeNull();
      expect(screen.getByRole('link', { name: 'Harbor Bakery' }).closest('li')!.textContent).toContain('No plan yet');
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it('opens the tab named in the URL and ignores an unknown one', async () => {
    renderPage('/settings/organization-package?tab=switches');
    expect((await screen.findByRole('tab', { name: 'Firm features' })).getAttribute('aria-selected')).toBe('true');
    cleanup();
    renderPage('/settings/organization-package?tab=nope');
    expect((await screen.findByRole('tab', { name: 'Firm defaults' })).getAttribute('aria-selected')).toBe('true');
  });
});

describe('Organization package changes by a platform admin', () => {
  it('sends only the changed limit, confirms a client limit below today’s count, checks the second factor, and saves', async () => {
    const user = userEvent.setup();
    const limitConflicts: EntitlementConflicts = {
      ...noConflicts, has_conflicts: true, requires_confirmation: true, confirmation_flags_required: ['confirm_limit_below_current'],
      limit_conflicts: [{ limit_key: 'client_limit', current_count: 3, proposed_limit: 2, requires_confirmation: true, message: 'Organization has 3 ...' }],
    };
    entitlementsApi.previewOrganization.mockResolvedValue(dryRun({ ...view(firm), limits: { ...firm.limits, client_limit: 2 } }, limitConflicts));
    getToken.mockResolvedValueOnce('session-token').mockResolvedValueOnce('verified-token');
    openReverification.mockImplementation((props) => props?.afterVerification?.({}));
    const saved = { ...firm, version: 4, effective_on: '2026-12-07', limits: { ...firm.limits, client_limit: 2 }, capacity: capacity({ clients: { limit: 2, over_limit: true } }) };
    entitlementsApi.sendOrganizationWithToken
      .mockResolvedValueOnce(reverification())
      .mockResolvedValueOnce(Response.json({ ...saved, conflicts: limitConflicts }));

    renderPage();
    await user.click(await screen.findByRole('button', { name: 'Change package' }));
    expect(location()).toBe('/settings/organization-package?tab=package&view=change');
    const form = within(screen.getByRole('form', { name: 'Change organization package' }));
    expect(form.getByText('Effective date · Guam (ChST)')).toBeTruthy();
    expect(form.getByText(/Today, Mon, Dec 7, 2026/)).toBeTruthy();
    await user.clear(form.getByLabelText('Client limit'));
    await user.type(form.getByLabelText('Client limit'), '2');
    expect(await form.findByText(/3 live payroll clients are more than the new limit of 2/)).toBeTruthy();
    expect(entitlementsApi.previewOrganization).toHaveBeenLastCalledWith(1, { effective_on: '2026-12-07', limits: { client_limit: 2 } });
    expect((form.getByRole('button', { name: 'Save package' }) as HTMLButtonElement).disabled).toBe(true);
    await user.type(form.getByLabelText('Reason for this change'), 'Firm downsized');
    await user.click(form.getByRole('button', { name: 'Save package' }));

    const dialog = within(await screen.findByRole('dialog'));
    expect(dialog.getByRole('heading', { name: 'Confirm a lower client limit for Example Firm?' })).toBeTruthy();
    await user.click(dialog.getByLabelText(/no more clients can be added or reactivated/));
    await user.click(dialog.getByRole('button', { name: 'Confirm and save' }));

    expect(await screen.findByText('Organization package saved. Nothing was turned on or off.')).toBeTruthy();
    expect(openReverification).toHaveBeenCalledTimes(1);
    expect(entitlementsApi.sendOrganizationWithToken).toHaveBeenLastCalledWith('verified-token', 1, {
      effective_on: '2026-12-07', limits: { client_limit: 2 }, reason: 'Firm downsized', confirm_limit_below_current: true,
    });
    await waitFor(() => expect(location()).toBe('/settings/organization-package?tab=package'));
    expect(within(screen.getByRole('region', { name: 'Clients' })).getByText('Over limit')).toBeTruthy();
    expect(actor.refreshUser).toHaveBeenCalled();
    expect(window.sessionStorage.getItem('organization-package-draft:1:1')).toBeNull();
  });

  it('lists the organization switch a module revocation turns off and sends the typed confirmation', async () => {
    const user = userEvent.setup();
    const revoke: EntitlementConflicts = {
      ...noConflicts, has_conflicts: true, has_blocking_conflicts: true, requires_confirmation: true, confirmation_flags_required: ['confirm_downgrade'],
      confirmation_payload: { ...noConflicts.confirmation_payload, organization_switch_ids: [31] },
      organization_switches: [{ id: 31, key: 'org.firm_ops.enabled', label: 'Firm Operations', owning_module: 'org.firm_ops', turned_on_at: '2026-12-01T00:00:00Z', blocking: true }],
      firm_ops_usage: [{ surface: 'open_invoices', count: 2, module_key: 'org.firm_ops', enforced: false, blocking: false, message: '2 draft or open invoices' }],
    };
    entitlementsApi.previewOrganization.mockResolvedValue(dryRun({ ...view(firm), enabled_module_keys: [], module_keys: [] }, revoke));
    getToken.mockResolvedValue('verified-token');
    entitlementsApi.sendOrganizationWithToken.mockResolvedValue(Response.json({ ...firm, enabled_module_keys: [], module_keys: [], conflicts: revoke, cascade: {} }));

    renderPage('/settings/organization-package?tab=package&view=change');
    const form = within(await screen.findByRole('form', { name: 'Change organization package' }));
    await user.click(form.getByRole('checkbox', { name: /^Firm Operations/ }));
    expect(await form.findByText(/Removes Firm Operations, Website\./)).toBeTruthy();
    expect(form.getByText(/Saving turns off 1 item in use/)).toBeTruthy();
    expect(form.getByText('2 draft or open invoices')).toBeTruthy();
    await user.type(form.getByLabelText('Reason for this change'), 'Firm stopped invoicing');
    await user.click(form.getByRole('button', { name: 'Save package' }));

    const dialog = within(await screen.findByRole('dialog'));
    expect(dialog.getByRole('heading', { name: 'Turn off 1 item for Example Firm?' })).toBeTruthy();
    expect(dialog.getByRole('region', { name: /Organization switches/ }).textContent).toContain('Firm Operations');
    expect((dialog.getByRole('button', { name: 'Turn off 1 and save' }) as HTMLButtonElement).disabled).toBe(true);
    await user.click(dialog.getByLabelText(/I understand these 1 item turns off/));
    await user.click(dialog.getByRole('button', { name: 'Turn off 1 and save' }));
    expect(await screen.findByText('Organization package saved. 1 item was turned off; their records are kept.')).toBeTruthy();
    expect(entitlementsApi.sendOrganizationWithToken).toHaveBeenCalledWith('verified-token', 1, {
      effective_on: '2026-12-07', enabled_module_keys: [], reason: 'Firm stopped invoicing',
      confirm_downgrade: { organization_switch_ids: [31], company_switch_ids: [], employee_app_activation_ids: [], client_portal_profile_ids: [] },
    });
  });

  it('sets a seasonal seat boost with its Guam end date and enforcement in one change', async () => {
    const user = userEvent.setup();
    entitlementsApi.previewOrganization.mockImplementation(async (_id, changes) => dryRun({
      ...view(firm), limits: { ...firm.limits, ...changes.limits },
      capacity: capacity({ seats: { seasonal_limit: 3, seasonal_seats_active_until: '2027-04-15', seasonal_boost_active: true, capacity: 8 } }),
    }));
    getToken.mockResolvedValue('verified-token');
    entitlementsApi.sendOrganizationWithToken.mockResolvedValue(Response.json({ ...firm, conflicts: noConflicts }));

    renderPage('/settings/organization-package?tab=package&view=change');
    const form = within(await screen.findByRole('form', { name: 'Change organization package' }));
    await user.clear(form.getByLabelText('Extra seasonal seats'));
    await user.type(form.getByLabelText('Extra seasonal seats'), '3');
    fireEvent.change(form.getByLabelText('Seasonal seats last through · Guam (ChST)'), { target: { value: '2027-04-15' } });
    expect(form.getByText('The extra seats count through the end of Apr 15, 2027 on Guam’s calendar.')).toBeTruthy();
    await user.click(form.getByRole('radio', { name: /Enforced/ }));
    expect(await form.findByText(/Staff seat capacity after saving: 8 \(includes 3 seasonal\)/)).toBeTruthy();
    await user.type(form.getByLabelText('Reason for this change'), 'Tax season');
    await user.click(form.getByRole('button', { name: 'Save package' }));
    expect(await screen.findByText('Organization package saved. Nothing was turned on or off.')).toBeTruthy();
    expect(entitlementsApi.sendOrganizationWithToken).toHaveBeenCalledWith('verified-token', 1, {
      effective_on: '2026-12-07', enforcement_mode: 'enforced', limits: { seasonal_seat_limit: 3 },
      seasonal_seats_active_until: '2027-04-15', reason: 'Tax season',
    });
  });

  it('flags an invalid limit in place, skips the preview, and allows No limit', async () => {
    const user = userEvent.setup();
    entitlementsApi.previewOrganization.mockResolvedValue(dryRun({ ...view(firm), limits: { ...firm.limits, staff_seat_limit: null } }));
    renderPage('/settings/organization-package?tab=package&view=change');
    const form = within(await screen.findByRole('form', { name: 'Change organization package' }));
    await user.clear(form.getByLabelText('Regular staff seats'));
    await user.type(form.getByLabelText('Regular staff seats'), '0');
    expect(form.getByText('Enter 1 or more, or choose No limit.')).toBeTruthy();
    expect(form.getByText('Fix the highlighted limits to see what this changes.')).toBeTruthy();
    await new Promise((resolve) => setTimeout(resolve, 400));
    expect(entitlementsApi.previewOrganization).not.toHaveBeenCalled();
    const noLimit = form.getAllByRole('checkbox', { name: 'No limit' })[1];
    await user.click(noLimit);
    expect((form.getByLabelText('Regular staff seats') as HTMLInputElement).disabled).toBe(true);
    await waitFor(() => expect(entitlementsApi.previewOrganization).toHaveBeenCalledWith(1, { effective_on: '2026-12-07', limits: { staff_seat_limit: null } }));
  });

  it('keeps a draft across reloads for the same login and organization only', async () => {
    const user = userEvent.setup();
    entitlementsApi.previewOrganization.mockResolvedValue(dryRun(view(firm)));
    renderPage('/settings/organization-package?tab=package&view=change');
    const form = within(await screen.findByRole('form', { name: 'Change organization package' }));
    await user.type(form.getByLabelText('Reason for this change'), 'Draft note');
    expect(JSON.parse(window.sessionStorage.getItem('organization-package-draft:1:1')!).reason).toBe('Draft note');
    cleanup();

    renderPage('/settings/organization-package?tab=package&view=change');
    expect(await screen.findByText('We kept your unsaved changes from before.')).toBeTruthy();
    expect((screen.getByLabelText('Reason for this change') as HTMLTextAreaElement).value).toBe('Draft note');
    cleanup();

    actor.userId = 2;
    renderPage('/settings/organization-package?tab=package&view=change');
    await screen.findByRole('form', { name: 'Change organization package' });
    expect(screen.queryByText('We kept your unsaved changes from before.')).toBeNull();
    expect((screen.getByLabelText('Reason for this change') as HTMLTextAreaElement).value).toBe('');
  });

  it('explains a refused save in plain English and keeps the form', async () => {
    const user = userEvent.setup();
    entitlementsApi.previewOrganization.mockResolvedValue(dryRun({ ...view(firm), enforcement_mode: 'enforced' }));
    getToken.mockResolvedValue('verified-token');
    entitlementsApi.sendOrganizationWithToken.mockResolvedValue(Response.json({ error: 'Rate limited' }, { status: 429 }));
    renderPage('/settings/organization-package?tab=package&view=change');
    const form = within(await screen.findByRole('form', { name: 'Change organization package' }));
    await user.click(form.getByRole('radio', { name: /Enforced/ }));
    await user.type(form.getByLabelText('Reason for this change'), 'Enforce now');
    await user.click(form.getByRole('button', { name: 'Save package' }));
    expect(await screen.findByText('Too many tries in a short time, so nothing was saved. Wait a minute, then try again.')).toBeTruthy();
    expect(screen.getByRole('form', { name: 'Change organization package' })).toBeTruthy();
  });
});

describe('Organization switches', () => {
  it('shows readiness, plan and on/off state, and keeps an unready or out-of-package switch from turning on', async () => {
    actor.role = 'org_admin';
    switchesApi.get.mockResolvedValue(switchStatus([
      orgSwitch('org.firm_ops.enabled', {
        ready: false, readiness_checks: [
          { key: 'organization_active', label: 'Organization is active', status: 'passed', detail: 'Organization is active.' },
          { key: 'default_finance_book', label: 'Default organization finance book exists', status: 'failed', detail: 'Organization must have an active default finance book before turning on Firm Operations.' },
        ],
      }),
      orgSwitch('org.tax_staff_shared_login', { entitled: false, permitted: false, enforcement_mode: 'enforced' }),
    ]));
    renderPage('/settings/organization-package?tab=switches');
    const firmOps = within((await screen.findByRole('region', { name: 'Firm Operations' })));
    expect(firmOps.getByText('Off · checks pending')).toBeTruthy();
    expect(firmOps.getByText(/must have an active default finance book/)).toBeTruthy();
    expect(firmOps.queryByRole('button', { name: /Turn on/ })).toBeNull();
    const tax = within(screen.getByRole('region', { name: 'Tax staff shared login' }));
    expect(tax.getByText('Not in package')).toBeTruthy();
    expect(tax.getByText(/It needs Tax Practice/)).toBeTruthy();
    expect(tax.queryByRole('button', { name: /Turn on/ })).toBeNull();
    expect(switchesApi.get).toHaveBeenCalledWith(1, expect.anything());
  });

  it('turns Firm Operations on with the current switch ID, then off with a required reason', async () => {
    const user = userEvent.setup();
    actor.role = 'org_admin';
    const on = orgSwitch('org.firm_ops.enabled', { on: true, open_switch_id: 41, expected_id: 41, latest_id: 41, turned_on_at: '2026-12-07T01:00:00Z', turned_on_by: 'Example Org Admin', history: [{ id: 41, on: true, at: '2026-12-07T01:00:00Z', by: 'Example Org Admin' }] });
    switchesApi.update
      .mockResolvedValueOnce(switchStatus([on, orgSwitch('org.tax_staff_shared_login')]))
      .mockResolvedValueOnce(switchStatus([orgSwitch('org.firm_ops.enabled', { latest_id: 41, history: [{ id: 41, on: false, at: '2026-12-07T02:00:00Z', by: 'Example Org Admin', reason: 'Pausing close-out' }] }), orgSwitch('org.tax_staff_shared_login')]));
    renderPage('/settings/organization-package?tab=switches');
    const card = () => within(screen.getByRole('region', { name: 'Firm Operations' }));
    await screen.findByRole('region', { name: 'Firm Operations' });
    expect(card().getByText('Ready to turn on')).toBeTruthy();
    await user.click(card().getByRole('button', { name: 'Turn on Firm Operations' }));
    const turnOnForm = within(card().getByRole('form', { name: 'Turn on Firm Operations' }));
    await user.click(turnOnForm.getByRole('button', { name: 'Turn on Firm Operations' }));
    expect(await screen.findByText('Firm Operations turned on.')).toBeTruthy();
    expect(switchesApi.update).toHaveBeenCalledWith(1, 'org.firm_ops.enabled', { on: true, expected_id: null, checks: {} });
    expect(card().getByText(/On since Dec 7, 2026.*11:00.*Example Org Admin/)).toBeTruthy();

    await user.click(card().getByRole('button', { name: 'Turn off Firm Operations' }));
    const offForm = within(card().getByRole('form', { name: 'Turn off Firm Operations' }));
    expect(offForm.getByText(/New pay runs stop getting the firm’s close-out checklist/)).toBeTruthy();
    expect((offForm.getByRole('button', { name: 'Turn off Firm Operations' }) as HTMLButtonElement).disabled).toBe(true);
    await user.type(offForm.getByLabelText('Reason for turning off'), 'Pausing close-out');
    await user.click(offForm.getByRole('button', { name: 'Turn off Firm Operations' }));
    expect(await screen.findByText('Firm Operations turned off.')).toBeTruthy();
    expect(switchesApi.update).toHaveBeenLastCalledWith(1, 'org.firm_ops.enabled', { on: false, expected_id: 41, reason: 'Pausing close-out' });
    await user.click(card().getByText('Change history'));
    expect(card().getByText('Pausing close-out')).toBeTruthy();
  });

  it('turns the tax staff shared login on only after a fresh second factor', async () => {
    const user = userEvent.setup();
    getToken.mockResolvedValueOnce('session-token').mockResolvedValueOnce('verified-token');
    openReverification.mockImplementation((props) => props?.afterVerification?.({}));
    switchesApi.sendWithToken
      .mockResolvedValueOnce(reverification())
      .mockResolvedValueOnce(Response.json(switchStatus([orgSwitch('org.firm_ops.enabled'), orgSwitch('org.tax_staff_shared_login', { on: true, open_switch_id: 52, expected_id: 52 })])));
    renderPage('/settings/organization-package?tab=switches');
    const card = within(await screen.findByRole('region', { name: 'Tax staff shared login' }));
    expect(card.getByText('Sign-in check to turn on')).toBeTruthy();
    await user.click(card.getByRole('button', { name: 'Turn on Tax staff shared login' }));
    const form = within(card.getByRole('form', { name: 'Turn on Tax staff shared login' }));
    expect(form.getByText(/confirm it’s you with your second sign-in step/)).toBeTruthy();
    await user.type(form.getByLabelText('Note (optional)'), 'Tax season staff');
    await user.click(form.getByRole('button', { name: 'Turn on Tax staff shared login' }));
    expect(await screen.findByText('Tax staff shared login turned on.')).toBeTruthy();
    expect(openReverification).toHaveBeenCalledTimes(1);
    expect(switchesApi.sendWithToken).toHaveBeenLastCalledWith('verified-token', 1, 'org.tax_staff_shared_login',
      { on: true, expected_id: null, checks: {}, reason: 'Tax season staff' });
    expect(switchesApi.update).not.toHaveBeenCalled();
  });

  it('explains a stale switch and offers a reload instead of a blind retry', async () => {
    const user = userEvent.setup();
    switchesApi.update.mockRejectedValue(new ApiError('This organization module switch changed.', 409, undefined, { error: 'changed', code: 'switch_conflict' }));
    renderPage('/settings/organization-package?tab=switches');
    const card = within(await screen.findByRole('region', { name: 'Firm Operations' }));
    await user.click(card.getByRole('button', { name: 'Turn on Firm Operations' }));
    await user.click(within(card.getByRole('form')).getByRole('button', { name: 'Turn on Firm Operations' }));
    expect(await card.findByText(/Firm Operations changed since this page loaded, so nothing was saved/)).toBeTruthy();
    await user.click(card.getByRole('button', { name: 'Reload switches' }));
    await waitFor(() => expect(switchesApi.get).toHaveBeenCalledTimes(2));
  });

  it('explains a refused readiness check from the server', async () => {
    const user = userEvent.setup();
    switchesApi.update.mockRejectedValue(new ApiError('x', 422, undefined, {
      error: 'Organization must have an active default finance book before turning on Firm Operations.', code: 'organization_module_not_ready', failing_checks: [],
    }));
    renderPage('/settings/organization-package?tab=switches');
    const card = within(await screen.findByRole('region', { name: 'Firm Operations' }));
    await user.click(card.getByRole('button', { name: 'Turn on Firm Operations' }));
    await user.click(within(card.getByRole('form')).getByRole('button', { name: 'Turn on Firm Operations' }));
    expect(await card.findByText('Organization must have an active default finance book before turning on Firm Operations. Nothing was changed.')).toBeTruthy();
  });
});

describe('Organization package locked states', () => {
  it('tells a plain admin why switches are unavailable without asking the API, and keeps the package read only', async () => {
    actor.role = 'admin';
    renderPage('/settings/organization-package?tab=switches');
    expect(await screen.findByText(/only organization admins and platform administrators can see and change them/)).toBeTruthy();
    expect(switchesApi.get).not.toHaveBeenCalled();
    await userEvent.setup().click(screen.getByRole('tab', { name: 'Your plan' }));
    expect(await screen.findByRole('heading', { name: 'Your plan' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Change package' })).toBeNull();
  });

  it('explains a support view (View-As), even for a client login, without showing or fetching organization settings', async () => {
    actor.viewAs = true;
    actor.role = 'client';
    renderPage('/settings/organization-package?view=change&tab=switches');
    expect(screen.getByText('Organization settings aren’t available in a support view.')).toBeTruthy();
    expect(screen.getByText(/End the support view from the banner/)).toBeTruthy();
    expect(screen.queryByRole('tablist')).toBeNull();
    expect(screen.queryByRole('form')).toBeNull();
    expect(screen.queryByText(/isn’t part of an organization/)).toBeNull();
    await act(async () => { await Promise.resolve(); });
    expect(entitlementsApi.organization).not.toHaveBeenCalled();
    expect(switchesApi.get).not.toHaveBeenCalled();
  });

  it('turns organization changes off while a demo or practice client is selected, with a switch to a live client', async () => {
    const user = userEvent.setup();
    actor.activeCompany = { id: 9, name: 'Demo Diner', organization_id: 1, active: true, payroll_environment: 'live', demo: true };
    actor.companies = [actor.activeCompany, { id: 7, name: 'Example Client', organization_id: 1, active: true, payroll_environment: 'live' }];
    renderPage('/settings/organization-package?tab=package&view=change');
    expect(screen.getByText('Demo Diner is a demo or practice company, so organization changes are turned off.')).toBeTruthy();
    expect(await screen.findByRole('heading', { name: 'Your plan' })).toBeTruthy();
    expect(screen.queryByRole('form', { name: 'Change organization package' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Change package' })).toBeNull();
    await user.click(screen.getByRole('tab', { name: 'Firm features' }));
    await screen.findByRole('region', { name: 'Firm Operations' });
    expect(screen.queryByRole('button', { name: /Turn on/ })).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Switch to Example Client' }));
    expect(actor.switchCompany).toHaveBeenCalledWith(7);
  });

  it('follows the selected organization for a platform admin and never carries a draft across', async () => {
    actor.activeOrganizationId = 2;
    actor.activeCompany = { id: 20, name: 'Second Client', organization_id: 2, active: true, payroll_environment: 'live' };
    // Same package signature as organization 2's, so only the organization in the key keeps it out.
    const base = JSON.stringify([firm.version, [...firm.enabled_module_keys].sort(), firm.enforcement_mode, firm.limits, firm.seasonal_seats_active_until]);
    window.sessionStorage.setItem('organization-package-draft:1:1', JSON.stringify({
      base, reason: 'Other org draft',
      draft: { enabled_module_keys: [], enforcement_mode: 'enforced', client_limit: '9', staff_seat_limit: '5', seasonal_seat_limit: '0', seasonal_seats_active_until: '' },
    }));
    entitlementsApi.organization.mockResolvedValue({ ...firm, organization_id: 2, organization_name: 'Second Firm', companies: [] });
    renderPage('/settings/organization-package?tab=package&view=change');
    await screen.findByRole('form', { name: 'Change organization package' });
    expect(entitlementsApi.organization).toHaveBeenCalledWith(2, expect.anything());
    expect(screen.getByText('Second Firm')).toBeTruthy();
    expect((screen.getByLabelText('Reason for this change') as HTMLTextAreaElement).value).toBe('');
    expect(screen.queryByText('We kept your unsaved changes from before.')).toBeNull();
    expect((screen.getByLabelText('Client limit') as HTMLInputElement).value).toBe('5');
  });

  it('waits for the client list before choosing an organization or deciding on a lock', async () => {
    actor.companyLoading = true;
    actor.activeOrganizationId = null;
    renderPage('/settings/organization-package?tab=package&view=change');
    expect(screen.getByText('Loading organization workspace')).toBeTruthy();
    expect(screen.queryByRole('tablist')).toBeNull();
    await act(async () => { await Promise.resolve(); });
    expect(entitlementsApi.organization).not.toHaveBeenCalled();
    expect(entitlementsApi.catalog).not.toHaveBeenCalled();
  });
});

describe('Organization package R1 follow-ups', () => {
  it('leaves lock-conflict retry once the form is edited, so Save previews and sends the new values', async () => {
    const user = userEvent.setup();
    entitlementsApi.previewOrganization.mockImplementation(async (_id, changes) => dryRun({ ...view(firm), limits: { ...firm.limits, ...changes.limits } }));
    getToken.mockResolvedValue('verified-token');
    entitlementsApi.sendOrganizationWithToken
      .mockResolvedValueOnce(Response.json({ code: 'entitlement_lock_conflict', error: 'busy' }, { status: 409 }))
      .mockResolvedValueOnce(Response.json({ ...firm, limits: { ...firm.limits, client_limit: 7 }, conflicts: noConflicts }));
    renderPage('/settings/organization-package?tab=package&view=change');
    const form = within(await screen.findByRole('form', { name: 'Change organization package' }));
    await user.clear(form.getByLabelText('Client limit'));
    await user.type(form.getByLabelText('Client limit'), '6');
    await user.type(form.getByLabelText('Reason for this change'), 'Growth');
    await user.click(form.getByRole('button', { name: 'Save package' }));
    expect(await form.findByText(/Someone else is changing this account right now/)).toBeTruthy();
    expect(form.getByRole('button', { name: 'Try again' })).toBeTruthy();

    await user.clear(form.getByLabelText('Client limit'));
    await user.type(form.getByLabelText('Client limit'), '7');
    expect(form.queryByRole('button', { name: 'Try again' })).toBeNull();
    expect(form.queryByText(/Someone else is changing this account right now/)).toBeNull();
    await waitFor(() => expect(entitlementsApi.previewOrganization).toHaveBeenLastCalledWith(1, { effective_on: '2026-12-07', limits: { client_limit: 7 } }));
    await user.click(form.getByRole('button', { name: 'Save package' }));
    expect(await screen.findByText('Organization package saved. Nothing was turned on or off.')).toBeTruthy();
    expect(entitlementsApi.sendOrganizationWithToken).toHaveBeenLastCalledWith('verified-token', 1, { effective_on: '2026-12-07', limits: { client_limit: 7 }, reason: 'Growth' });
  });

  it('assigns a legacy organization its first package with every setting', async () => {
    const user = userEvent.setup();
    const legacy: OrganizationEntitlement = { ...firm, legacy: true, version: null, effective_on: null, enabled_module_keys: [], module_keys: [], implied_module_keys: [],
      limits: { client_limit: 10, staff_seat_limit: null, seasonal_seat_limit: 0, custom_domain_limit: null } };
    entitlementsApi.organization.mockResolvedValue(legacy);
    entitlementsApi.previewOrganization.mockResolvedValue(dryRun(view(legacy)));
    getToken.mockResolvedValue('verified-token');
    entitlementsApi.sendOrganizationWithToken.mockResolvedValue(Response.json({ ...legacy, legacy: false, version: 1, conflicts: noConflicts }));
    renderPage();
    expect(await screen.findByText(/Your firm’s plan isn’t set up yet, so everything below works\. If a client limit is set, it still applies\./)).toBeTruthy();
    expect(screen.getByText('No plan set yet')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Change package' }));
    const form = within(screen.getByRole('form', { name: 'Change organization package' }));
    await user.type(form.getByLabelText('Reason for this change'), 'First package');
    await user.click(form.getByRole('button', { name: 'Save package' }));
    expect(await screen.findByText('Organization package saved. Nothing was turned on or off.')).toBeTruthy();
    expect(entitlementsApi.sendOrganizationWithToken).toHaveBeenCalledWith('verified-token', 1, {
      effective_on: '2026-12-07', enabled_module_keys: [], enforcement_mode: 'advisory',
      limits: { client_limit: 10, staff_seat_limit: null, seasonal_seat_limit: 0 }, seasonal_seats_active_until: null, reason: 'First package',
    });
  });

  it('counts a seasonal boost through its last Guam day, and ignores a leftover date on a zero boost', async () => {
    entitlementsApi.organization.mockResolvedValue({ ...firm,
      limits: { ...firm.limits, seasonal_seat_limit: 2 }, seasonal_seats_active_until: '2026-12-07',
      capacity: capacity({ seats: { count: 6, seasonal_limit: 2, seasonal_seats_active_until: '2026-12-07', seasonal_boost_active: true, capacity: 7 } }) });
    renderPage('/settings/organization-package?tab=package');
    expect(await screen.findByText('Through Dec 7, 2026')).toBeTruthy();
    expect(screen.queryByText(/extra seats for your busy season ended/)).toBeNull();
    cleanup();

    entitlementsApi.organization.mockResolvedValue({ ...firm,
      capacity: capacity({ seats: { count: 7, seasonal_limit: 0, seasonal_seats_active_until: '2026-11-30', seasonal_boost_active: false, capacity: 5, over_limit: true } }) });
    renderPage('/settings/organization-package?tab=package');
    expect(await screen.findByText('Extra seats for a busy season: none')).toBeTruthy();
    expect(screen.queryByText(/extra seats for your busy season ended/)).toBeNull();
    cleanup();

    entitlementsApi.previewOrganization.mockResolvedValue(dryRun(view(firm)));
    renderPage('/settings/organization-package?tab=package&view=change');
    const form = within(await screen.findByRole('form', { name: 'Change organization package' }));
    fireEvent.change(form.getByLabelText('Seasonal seats last through · Guam (ChST)'), { target: { value: '2026-12-07' } });
    expect(form.getByText('The extra seats count through the end of Dec 7, 2026 on Guam’s calendar.')).toBeTruthy();
    fireEvent.change(form.getByLabelText('Seasonal seats last through · Guam (ChST)'), { target: { value: '2026-12-06' } });
    expect(form.getByText('Dec 6, 2026 has passed, so the extra seats no longer count.')).toBeTruthy();
  });

  it.each([
    [new ApiError('Unauthorized', 401), 'Your sign-in has ended. Sign in again to see the organization switches.', false],
    [new ApiError('Forbidden', 403), 'Firm features aren’t available to your login. An organization admin or platform administrator can review them.', false],
    [new ApiError('This test workspace is still being prepared. Try again after its verified copy is ready.', 409), 'This test workspace is still being prepared. Try again after its verified copy is ready.', true],
    [new ApiError('Too many', 429), 'Too many tries in a short time. Wait a minute, then try again.', true],
  ])('explains a refused switches load (%s)', async (problem, message, retry) => {
    switchesApi.get.mockRejectedValue(problem);
    renderPage('/settings/organization-package?tab=switches');
    expect(await screen.findByText(message)).toBeTruthy();
    expect(Boolean(screen.queryByRole('button', { name: 'Try again' }))).toBe(retry);
  });

  it.each([
    [403, { code: 'module_not_entitled', error: 'x' }, 'Firm Operations isn’t in the organization’s package, so it can’t be turned on. A platform administrator can add it.'],
    [403, { code: 'contained_company_restricted', error: 'x' }, 'A demo or practice company is selected, so organization changes are turned off. Switch to a live client, then try again.'],
    [403, { code: 'view_as_forbidden', error: 'x' }, 'Support views can’t change organization switches. Nothing was changed.'],
    [403, { code: 'mfa_enrollment_required', error: 'Set up two-step sign-in on your own account before turning on Firm Operations.' }, 'Set up two-step sign-in on your own account before turning on Firm Operations. Nothing was changed.'],
    [429, { error: 'Rate limited' }, 'Too many tries in a short time, so nothing was saved. Wait a minute, then try again.'],
    [503, { code: 'write_maintenance', error: 'Payroll is briefly paused for maintenance.' }, 'Payroll is briefly paused for maintenance. Nothing was saved. Try again in a few minutes.'],
  ])('explains a refused switch change (%s %o)', async (status, body, message) => {
    const user = userEvent.setup();
    switchesApi.update.mockRejectedValue(new ApiError(String(body.error), status, undefined, body));
    renderPage('/settings/organization-package?tab=switches');
    const card = within(await screen.findByRole('region', { name: 'Firm Operations' }));
    await user.click(card.getByRole('button', { name: 'Turn on Firm Operations' }));
    await user.click(within(card.getByRole('form')).getByRole('button', { name: 'Turn on Firm Operations' }));
    expect(await card.findByText(message)).toBeTruthy();
  });
});

describe('Organization package CodeRabbit follow-ups', () => {
  it('keeps meter values within their bounds and leaves out a maximum when there is no limit', async () => {
    entitlementsApi.organization.mockResolvedValue({ ...firm, capacity: capacity({
      clients: { count: 3, limit: 2, over_limit: true },
      seats: { regular_limit: null, capacity: null, unlimited: true },
    }) });
    renderPage();
    const clients = await screen.findByRole('meter', { name: 'Clients' });
    expect(clients.getAttribute('aria-valuenow')).toBe('2');
    expect(clients.getAttribute('aria-valuemax')).toBe('2');
    expect(clients.getAttribute('aria-valuetext')).toBe('3 of 2');
    const seats = screen.getByRole('meter', { name: 'Staff' });
    expect(seats.getAttribute('aria-valuemax')).toBeNull();
    expect(seats.getAttribute('aria-valuenow')).toBe('4');
    expect(seats.getAttribute('aria-valuetext')).toBe('4, no limit');
  });

  it('says the client limit still applies while the package is advisory', async () => {
    renderPage();
    expect(await screen.findByText(/Features outside your plan still work.*once you reach it, no more clients can be added or turned back on/)).toBeTruthy();
  });

  it('forgets a discarded limit, so No limit off brings back the saved number', async () => {
    const user = userEvent.setup();
    entitlementsApi.previewOrganization.mockResolvedValue(dryRun(view(firm)));
    const base = JSON.stringify([firm.version, [...firm.enabled_module_keys].sort(), firm.enforcement_mode, firm.limits, firm.seasonal_seats_active_until]);
    window.sessionStorage.setItem('organization-package-draft:1:1', JSON.stringify({ base, reason: '', draft: {
      enabled_module_keys: ['org.firm_ops'], enforcement_mode: 'advisory', client_limit: '20', staff_seat_limit: '5', seasonal_seat_limit: '0', seasonal_seats_active_until: '',
    } }));
    renderPage('/settings/organization-package?tab=package&view=change');
    const form = within(await screen.findByRole('form', { name: 'Change organization package' }));
    expect((form.getByLabelText('Client limit') as HTMLInputElement).value).toBe('20');
    await user.click(form.getByRole('button', { name: 'Discard them' }));
    expect((form.getByLabelText('Client limit') as HTMLInputElement).value).toBe('5');
    const noLimit = form.getAllByRole('checkbox', { name: 'No limit' })[0];
    await user.click(noLimit);
    await user.click(noLimit);
    expect((form.getByLabelText('Client limit') as HTMLInputElement).value).toBe('5');
  });

  it('sends the new Guam day when a form left open crosses midnight', async () => {
    const user = userEvent.setup();
    entitlementsApi.previewOrganization.mockImplementation(async (_id, changes) => dryRun({ ...view(firm), limits: { ...firm.limits, ...changes.limits } }));
    getToken.mockResolvedValue('verified-token');
    entitlementsApi.sendOrganizationWithToken.mockResolvedValue(Response.json({ ...firm, conflicts: noConflicts }));
    renderPage('/settings/organization-package?tab=package&view=change');
    const form = within(await screen.findByRole('form', { name: 'Change organization package' }));
    await user.clear(form.getByLabelText('Client limit'));
    await user.type(form.getByLabelText('Client limit'), '6');
    await waitFor(() => expect(entitlementsApi.previewOrganization).toHaveBeenLastCalledWith(1, { effective_on: '2026-12-07', limits: { client_limit: 6 } }));
    await user.type(form.getByLabelText('Reason for this change'), 'After midnight');
    // Guam midnight passes with nothing re-rendering the form; Save itself must notice.
    clock.today = '2026-12-08';
    await user.click(form.getByRole('button', { name: 'Save package' }));
    expect(await screen.findByText('Organization package saved. Nothing was turned on or off.')).toBeTruthy();
    expect(entitlementsApi.previewOrganization).toHaveBeenCalledWith(1, { effective_on: '2026-12-08', limits: { client_limit: 6 } });
    expect(entitlementsApi.sendOrganizationWithToken).toHaveBeenLastCalledWith('verified-token', 1, { effective_on: '2026-12-08', limits: { client_limit: 6 }, reason: 'After midnight' });
  });

  it('keeps Discard them unavailable while a save is in flight', async () => {
    const user = userEvent.setup();
    entitlementsApi.previewOrganization.mockResolvedValue(dryRun({ ...view(firm), enforcement_mode: 'enforced' }));
    getToken.mockResolvedValue('verified-token');
    entitlementsApi.sendOrganizationWithToken.mockReturnValue(new Promise<Response>(() => undefined));
    window.sessionStorage.setItem('organization-package-draft:1:1', JSON.stringify({
      base: JSON.stringify([firm.version, [...firm.enabled_module_keys].sort(), firm.enforcement_mode, firm.limits, firm.seasonal_seats_active_until]),
      reason: 'Enforce now',
      draft: { enabled_module_keys: ['org.firm_ops'], enforcement_mode: 'enforced', client_limit: '5', staff_seat_limit: '5', seasonal_seat_limit: '0', seasonal_seats_active_until: '' },
    }));
    renderPage('/settings/organization-package?tab=package&view=change');
    const form = within(await screen.findByRole('form', { name: 'Change organization package' }));
    expect((form.getByRole('button', { name: 'Discard them' }) as HTMLButtonElement).disabled).toBe(false);
    await user.click(form.getByRole('button', { name: 'Save package' }));
    await waitFor(() => expect(entitlementsApi.sendOrganizationWithToken).toHaveBeenCalled());
    expect((form.getByRole('button', { name: 'Discard them' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('names the open switch toggle Cancel, and closes the form when a demo client takes management away', async () => {
    const user = userEvent.setup();
    actor.role = 'org_admin';
    const page = renderPage('/settings/organization-package?tab=switches');
    const card = within(await screen.findByRole('region', { name: 'Firm Operations' }));
    await user.click(card.getByRole('button', { name: 'Turn on Firm Operations' }));
    const cancel = card.getByRole('button', { name: 'Cancel turning on Firm Operations' });
    expect(cancel.textContent).toBe('Cancel');
    expect(card.getByRole('form', { name: 'Turn on Firm Operations' })).toBeTruthy();

    actor.activeCompany = { id: 9, name: 'Demo Diner', organization_id: 1, active: true, payroll_environment: 'live', demo: true };
    actor.companies = [actor.activeCompany, { id: 7, name: 'Example Client', organization_id: 1, active: true, payroll_environment: 'live' }];
    page.refresh();
    expect(screen.getByText('Demo Diner is a demo or practice company, so organization changes are turned off.')).toBeTruthy();
    const after = within(screen.getByRole('region', { name: 'Firm Operations' }));
    expect(after.queryByRole('form')).toBeNull();
    expect(after.queryByRole('button', { name: /Turn on|Cancel/ })).toBeNull();
  });

  it('keeps the search and filter when the open tab is clicked or End is pressed on it', async () => {
    const user = userEvent.setup();
    renderPage('/settings/organization-package?tab=package&show=live&q=harbor');
    await screen.findByRole('table');
    await user.click(screen.getByRole('tab', { name: 'Your plan' }));
    expect(location()).toBe('/settings/organization-package?tab=package&show=live&q=harbor');
    fireEvent.keyDown(screen.getByRole('tab', { name: 'Your plan' }), { key: 'End' });
    expect(location()).toBe('/settings/organization-package?tab=package&show=live&q=harbor');
    expect((screen.getByRole('searchbox', { name: 'Search clients' }) as HTMLInputElement).value).toBe('harbor');
  });

  it('clears the company search and filter when the organization changes under the page', async () => {
    const page = renderPage('/settings/organization-package?tab=package&show=live&q=harbor');
    await screen.findByRole('table');
    expect(location()).toBe('/settings/organization-package?tab=package&show=live&q=harbor');
    entitlementsApi.organization.mockResolvedValue({ ...firm, organization_id: 2, organization_name: 'Second Firm' });
    actor.activeOrganizationId = 2;
    actor.activeCompany = { id: 20, name: 'Second Client', organization_id: 2, active: true, payroll_environment: 'live' };
    page.refresh();
    await waitFor(() => expect(location()).toBe('/settings/organization-package?tab=package'));
    await waitFor(() => expect(entitlementsApi.organization).toHaveBeenLastCalledWith(2, expect.anything()));
    expect((await screen.findByRole('searchbox', { name: 'Search clients' }) as HTMLInputElement).value).toBe('');
    expect(screen.getByText('Showing 4 of 4 clients')).toBeTruthy();
  });
});
