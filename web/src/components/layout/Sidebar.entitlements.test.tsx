// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { AuthEntitlements, StaffAuthEntitlements } from '@/services/platform-entitlements';
import { Sidebar } from './Sidebar';

const actor = vi.hoisted(() => ({
  role: 'admin',
  entitlements: undefined as unknown,
  selectedId: 7,
  organizationId: 1,
  viewAs: false,
  extraCapabilities: [] as string[],
  clientConfiguration: true,
  clientManagement: false,
}));
vi.mock('@/services/api', () => ({ apiClient: { getBlobWithParams: vi.fn() } }));
vi.mock('@/hooks/usePortalCounts', () => ({ usePortalCounts: () => null }));
vi.mock('@/hooks/useW2cCorrectionsAvailability', () => ({ useW2cCorrectionsAvailability: () => false }));
vi.mock('@/hooks/useAccountingHandoffAvailability', () => ({ useAccountingHandoffAvailability: () => false }));
vi.mock('@/support/grant', () => ({
  get supportToken() { return actor.viewAs ? 'a'.repeat(43) : null; },
}));
const staffCapabilities = ['payroll_operations', 'manage_employee_app_switch', 'view_client_profitability'];
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: {
    role: actor.role, organization_id: 1, name: 'Example person', email: 'person@example.test', client_access_level: 'manager',
    company_capabilities: { 7: ['manage_client_configuration', 'manage_client_administration'] },
  },
  entitlements: actor.entitlements,
  isAccountant: actor.role === 'accountant',
  signOut: vi.fn(),
  hasCapability: (capability: string) => actor.role !== 'client' && actor.role !== 'tax_only'
    && (staffCapabilities.includes(capability) || actor.extraCapabilities.includes(capability)),
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeCompanyId: actor.selectedId,
  activeOrganizationId: actor.organizationId,
  companies: [],
  activeCompany: { id: 7, active: true, demo: true, name: 'Example Client', employee_portal_enabled: true,
    client_capabilities: actor.clientConfiguration ? ['manage_client_configuration', 'manage_client_administration'] : ['manage_client_administration'] },
  canViewClientManagement: actor.clientManagement,
}) }));
vi.mock('./CompanySwitcher', () => ({ CompanySwitcher: () => null }));
vi.mock('./OrganizationSwitcher', () => ({ OrganizationSwitcher: () => null }));

const staff = (overrides: Partial<StaffAuthEntitlements> = {}): StaffAuthEntitlements => ({
  organization_id: 1,
  organization_modules: [],
  organization_enforcement_mode: 'advisory',
  organization_legacy: false,
  company_id: 7,
  company_plan: 'base',
  company_addons: [],
  company_modules: ['core.payroll'],
  company_legacy: false,
  payer_type: 'firm',
  enforcement_mode: 'advisory',
  limits_summary: {
    live_payroll_clients: { count: 0, limit: null, unlimited: true, over_limit: false },
    staff_seats: { count: 0, regular_limit: null, seasonal_limit: null, seasonal_seats_active_until: null, seasonal_boost_active: false, capacity: null, unlimited: true, over_limit: false },
    custom_domain_limit: null,
  },
  ...overrides,
});

function renderSidebar(entitlements: AuthEntitlements | null | undefined, path = '/app') {
  actor.entitlements = entitlements;
  const view = render(<MemoryRouter initialEntries={[path]}><Sidebar /></MemoryRouter>);
  // Open every folded group (This client's setup, Your firm…) so each link can be checked.
  for (const fold of screen.queryAllByRole('button', { expanded: false }).filter((button) => button.hasAttribute('data-nav-fold'))) {
    fireEvent.click(fold);
  }
  return view;
}
const link = (name: string) => screen.queryByRole('link', { name });

beforeEach(() => {
  actor.role = 'admin';
  actor.selectedId = 7;
  actor.organizationId = 1;
  actor.viewAs = false;
  actor.extraCapabilities = [];
  actor.clientConfiguration = true;
  actor.clientManagement = false;
});
afterEach(() => {
  cleanup();
  localStorage.clear();
});

describe('Sidebar entitlement adaptation', () => {
  it('shows Company package to staff with the selected client, linked to that client', () => {
    renderSidebar(staff());
    expect(link('Client plan & features')?.getAttribute('href')).toBe('/companies/7/package');
  });

  it('keeps every module link while plans are advisory, including legacy clients', () => {
    renderSidebar(staff({ company_plan: null, company_legacy: true, company_modules: ['core.payroll'] }));
    expect(link('Turn employee app on or off')).toBeTruthy();
    expect(link('Time-clock kiosks')).toBeTruthy();
    expect(link('Timekeeping access')?.getAttribute('href')).toBe('/companies/7/timekeeping-roles-access');
    expect(link('Hours exports')?.getAttribute('href')).toBe('/companies/7/timekeeping-review?tab=report');
    expect(link('Timekeeping activity')?.getAttribute('href')).toBe('/companies/7/timekeeping-activity-history');
    expect(link('Invoices')).toBeTruthy();
    expect(link('Payroll summaries for clients')).toBeTruthy();
  });

  it('hides Portals & HR and Timekeeping links when an enforced Base plan lacks them', () => {
    renderSidebar(staff({ enforcement_mode: 'enforced' }));
    expect(link('Turn employee app on or off')).toBeNull();
    expect(link('Employee app branding & help')).toBeNull();
    expect(link('Time-clock kiosks')).toBeNull();
    expect(link('Review shifts')).toBeNull();
    expect(link('Timekeeping access')).toBeNull();
    expect(link('Hours exports')).toBeNull();
    expect(link('Timekeeping activity')).toBeNull();
    expect(link('Client plan & features')).toBeTruthy();
  });

  it('shows Portals & HR links but not Timekeeping on an enforced Portals & HR plan', () => {
    renderSidebar(staff({ enforcement_mode: 'enforced', company_plan: 'portals_hr', company_modules: ['core.payroll', 'company.portals_and_hr'] }));
    expect(link('Turn employee app on or off')).toBeTruthy();
    expect(link('Time-clock kiosks')).toBeNull();
  });

  it('keeps Roles & access off the client portal', () => {
    actor.role = 'client';
    renderSidebar(staff());
    expect(link('Timekeeping access')).toBeNull();
    expect(link('Hours exports')).toBeNull();
    expect(link('Timekeeping activity')).toBeNull();
  });

  it('hides Firm Operations tools only when the organization plan is enforced without them', () => {
    const view = renderSidebar(staff({ organization_enforcement_mode: 'enforced', organization_modules: [] }));
    for (const name of ['Invoices', 'Finances overview', 'Bills & purchases', 'Payroll summaries for clients', 'Client profitability']) expect(link(name)).toBeNull();
    expect(link('Scan timecards')).toBeTruthy();
    view.unmount();
    renderSidebar(staff({ organization_enforcement_mode: 'enforced', organization_modules: ['org.firm_ops', 'org.website'] }));
    expect(link('Invoices')).toBeTruthy();
  });

  it('shows Client Profitability when Firm Operations is allowed and the role can see it', () => {
    renderSidebar(staff({ organization_enforcement_mode: 'enforced', organization_modules: ['org.firm_ops'] }));
    expect(link('Client profitability')).toBeTruthy();
  });

  it('never hides Firm Operations tools from another organization’s summary after switching organizations', () => {
    actor.organizationId = 2;
    renderSidebar(staff({ organization_id: 1, organization_enforcement_mode: 'enforced', organization_modules: [] }));
    expect(link('Invoices')).toBeTruthy();
    expect(link('Payroll summaries for clients')).toBeTruthy();
  });

  it('never hides company links from a summary that describes a different client', () => {
    actor.selectedId = 9;
    renderSidebar(staff({ enforcement_mode: 'enforced' }));
    expect(link('Turn employee app on or off')).toBeTruthy();
  });

  it('shows nothing commercial and no package link to tax_only logins', () => {
    actor.role = 'tax_only';
    renderSidebar({ organization_modules: ['org.tax_practice'] });
    expect(link('Client plan & features')).toBeNull();
    expect(screen.queryByText(/Base|Portals & HR|Workforce Suite|Firm pays|Client pays/)).toBeNull();
  });

  it('shows no package link or commercial terms to client logins', () => {
    actor.role = 'client';
    renderSidebar({ company_modules: ['core.payroll'], enforcement_mode: 'enforced' });
    expect(link('Client plan & features')).toBeNull();
    expect(screen.queryByText(/Base|Workforce Suite|Firm pays|Client pays|Enforced|Advisory/)).toBeNull();
  });

  it('hides Employee app branding from a client manager on an enforced plan without Portals & HR', () => {
    actor.role = 'client';
    const view = renderSidebar({ company_modules: ['core.payroll'], enforcement_mode: 'enforced' });
    expect(link('Employee app branding & help')).toBeNull();
    view.unmount();
    renderSidebar({ company_modules: ['core.payroll', 'company.portals_and_hr'], enforcement_mode: 'enforced' });
    expect(link('Employee app branding & help')).toBeTruthy();
  });

  it('keeps Employee app branding for a client manager while the plan is advisory', () => {
    actor.role = 'client';
    renderSidebar({ company_modules: ['core.payroll'], enforcement_mode: 'advisory' });
    expect(link('Employee app branding & help')).toBeTruthy();
  });

  it('describes the viewed client in a support view (View-As), never the staff member behind it', () => {
    actor.role = 'client';
    actor.viewAs = true;
    renderSidebar({ company_modules: ['core.payroll', 'company.portals_and_hr'], enforcement_mode: 'enforced' });
    expect(screen.getByText('Client portal')).toBeTruthy();
    expect(link('Client plan & features')).toBeNull();
    expect(link('Invoices')).toBeNull();
  });

  it('links the selected client’s Close-out checklist under Settings only with its Client configuration grant', () => {
    const view = renderSidebar(staff());
    expect(link('Payday checklist (this client)')?.getAttribute('href')).toBe('/companies/7/closeout-checklist');
    view.unmount();
    actor.clientConfiguration = false;
    renderSidebar(staff());
    expect(link('Payday checklist (this client)')).toBeNull();
  });

  it('never shows a client login the Close-out checklist', () => {
    actor.role = 'client';
    renderSidebar({ company_modules: ['core.payroll'], enforcement_mode: 'advisory' });
    expect(link('Payday checklist (this client)')).toBeNull();
  });

  it('lists Firm plan & defaults and Payday checklist (all clients) under Your firm for those who manage organization modules', () => {
    actor.clientManagement = true;
    const view = renderSidebar(staff());
    for (const name of ['Firm plan & defaults', 'Firm defaults', 'Payday checklist (all clients)']) expect(link(name)).toBeNull();
    view.unmount();
    actor.extraCapabilities = ['manage_organization_modules'];
    renderSidebar(staff());
    const firm = screen.getByRole('group', { name: 'Your firm (all clients)' });
    expect(within(firm).getByRole('link', { name: 'Firm plan & defaults' }).getAttribute('href')).toBe('/settings/organization-package');
    expect(within(firm).getByRole('link', { name: 'Payday checklist (all clients)' }).getAttribute('href')).toBe('/settings/organization-package?tab=checklists');
    // Firm defaults is a tab of Firm plan & defaults: found in ⌘K, not a separate sidebar link.
    expect(link('Firm defaults')).toBeNull();
  });

  it('marks only the entry for the open Organization Package tab as current', () => {
    actor.clientManagement = true;
    actor.extraCapabilities = ['manage_organization_modules'];
    const current = (): string[] => ['Firm plan & defaults', 'Payday checklist (all clients)'].filter((name) => link(name)?.getAttribute('aria-current') === 'page');
    let view = renderSidebar(staff(), '/settings/organization-package?tab=firm-defaults');
    expect(current()).toEqual(['Firm plan & defaults']);
    view.unmount();
    view = renderSidebar(staff(), '/settings/organization-package?tab=checklists');
    expect(current()).toEqual(['Payday checklist (all clients)']);
    view.unmount();
    // Organization switches has no entry of its own, so Firm plan & defaults stays current.
    renderSidebar(staff(), '/settings/organization-package?tab=switches');
    expect(current()).toEqual(['Firm plan & defaults']);
  });

  it('keeps the existing navigation when /auth/me has no entitlements yet', () => {
    renderSidebar(undefined);
    expect(link('Client plan & features')).toBeNull();
    expect(link('Turn employee app on or off')).toBeTruthy();
    expect(link('Invoices')).toBeTruthy();
  });
});
