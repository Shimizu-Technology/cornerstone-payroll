// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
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
}));
vi.mock('@/services/api', () => ({ apiClient: { getBlobWithParams: vi.fn() } }));
vi.mock('@/hooks/usePortalCounts', () => ({ usePortalCounts: () => null }));
vi.mock('@/hooks/useW2cCorrectionsAvailability', () => ({ useW2cCorrectionsAvailability: () => false }));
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
  hasCapability: (capability: string) => actor.role !== 'client' && actor.role !== 'tax_only' && staffCapabilities.includes(capability),
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeCompanyId: actor.selectedId,
  activeOrganizationId: actor.organizationId,
  companies: [],
  activeCompany: { id: 7, active: true, demo: true, name: 'Example Client', client_capabilities: ['manage_client_configuration', 'manage_client_administration'] },
  canViewClientManagement: false,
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

function renderSidebar(entitlements: AuthEntitlements | null | undefined) {
  actor.entitlements = entitlements;
  return render(<MemoryRouter><Sidebar /></MemoryRouter>);
}
const link = (name: string) => screen.queryByRole('link', { name });

beforeEach(() => {
  actor.role = 'admin';
  actor.selectedId = 7;
  actor.organizationId = 1;
  actor.viewAs = false;
});
afterEach(cleanup);

describe('Sidebar entitlement adaptation', () => {
  it('shows Company package to staff with the selected client, linked to that client', () => {
    renderSidebar(staff());
    expect(link('Company package')?.getAttribute('href')).toBe('/companies/7/package');
  });

  it('keeps every module link while plans are advisory, including legacy clients', () => {
    renderSidebar(staff({ company_plan: null, company_legacy: true, company_modules: ['core.payroll'] }));
    expect(link('Employee app switch')).toBeTruthy();
    expect(link('Site kiosks')).toBeTruthy();
    expect(link('Roles & access')?.getAttribute('href')).toBe('/companies/7/timekeeping-roles-access');
    expect(link('Hours exports')?.getAttribute('href')).toBe('/companies/7/timekeeping-workforce-exports');
    expect(link('Timekeeping activity')?.getAttribute('href')).toBe('/companies/7/timekeeping-activity-history');
    expect(link('Invoice Center')).toBeTruthy();
    expect(link('Transmittal Builder')).toBeTruthy();
  });

  it('hides Portals & HR and Timekeeping links when an enforced Base plan lacks them', () => {
    renderSidebar(staff({ enforcement_mode: 'enforced' }));
    expect(link('Employee app switch')).toBeNull();
    expect(link('Employee app branding & help')).toBeNull();
    expect(link('Site kiosks')).toBeNull();
    expect(link('Shift review & corrections')).toBeNull();
    expect(link('Roles & access')).toBeNull();
    expect(link('Hours exports')).toBeNull();
    expect(link('Timekeeping activity')).toBeNull();
    expect(link('Company package')).toBeTruthy();
  });

  it('shows Portals & HR links but not Timekeeping on an enforced Portals & HR plan', () => {
    renderSidebar(staff({ enforcement_mode: 'enforced', company_plan: 'portals_hr', company_modules: ['core.payroll', 'company.portals_and_hr'] }));
    expect(link('Employee app switch')).toBeTruthy();
    expect(link('Site kiosks')).toBeNull();
  });

  it('keeps Roles & access off the client portal', () => {
    actor.role = 'client';
    renderSidebar(staff());
    expect(link('Roles & access')).toBeNull();
    expect(link('Hours exports')).toBeNull();
    expect(link('Timekeeping activity')).toBeNull();
  });

  it('hides Firm Operations tools only when the organization plan is enforced without them', () => {
    const view = renderSidebar(staff({ organization_enforcement_mode: 'enforced', organization_modules: [] }));
    for (const name of ['Invoice Center', 'Finance Overview', 'Bills & Purchases', 'Transmittal Builder', 'Client Profitability']) expect(link(name)).toBeNull();
    expect(link('Timecard OCR')).toBeTruthy();
    view.unmount();
    renderSidebar(staff({ organization_enforcement_mode: 'enforced', organization_modules: ['org.firm_ops', 'org.website'] }));
    expect(link('Invoice Center')).toBeTruthy();
  });

  it('shows Client Profitability when Firm Operations is allowed and the role can see it', () => {
    renderSidebar(staff({ organization_enforcement_mode: 'enforced', organization_modules: ['org.firm_ops'] }));
    expect(link('Client Profitability')).toBeTruthy();
  });

  it('never hides Firm Operations tools from another organization’s summary after switching organizations', () => {
    actor.organizationId = 2;
    renderSidebar(staff({ organization_id: 1, organization_enforcement_mode: 'enforced', organization_modules: [] }));
    expect(link('Invoice Center')).toBeTruthy();
    expect(link('Transmittal Builder')).toBeTruthy();
  });

  it('never hides company links from a summary that describes a different client', () => {
    actor.selectedId = 9;
    renderSidebar(staff({ enforcement_mode: 'enforced' }));
    expect(link('Employee app switch')).toBeTruthy();
  });

  it('shows nothing commercial and no package link to tax_only logins', () => {
    actor.role = 'tax_only';
    renderSidebar({ organization_modules: ['org.tax_practice'] });
    expect(link('Company package')).toBeNull();
    expect(screen.queryByText(/Base|Portals & HR|Workforce Suite|Firm pays|Client pays/)).toBeNull();
  });

  it('shows no package link or commercial terms to client logins', () => {
    actor.role = 'client';
    renderSidebar({ company_modules: ['core.payroll'], enforcement_mode: 'enforced' });
    expect(link('Company package')).toBeNull();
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
    expect(link('Company package')).toBeNull();
    expect(link('Invoice Center')).toBeNull();
  });

  it('keeps the existing navigation when /auth/me has no entitlements yet', () => {
    renderSidebar(undefined);
    expect(link('Company package')).toBeNull();
    expect(link('Employee app switch')).toBeTruthy();
    expect(link('Invoice Center')).toBeTruthy();
  });
});
