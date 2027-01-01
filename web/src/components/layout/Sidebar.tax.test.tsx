// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { Sidebar } from './Sidebar';

const actor = vi.hoisted(() => ({ role: 'org_admin', taxStaff: false, workspaceOn: false, modules: [] as string[] }));

vi.mock('@/services/api', () => ({ apiClient: { getBlobWithParams: vi.fn() } }));
vi.mock('@/hooks/usePortalCounts', () => ({ usePortalCounts: () => null }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { role: actor.role, organization_id: 1, name: 'Example Admin', email: 'admin@example.test', tax_staff: actor.taxStaff, tax_workspace_active: actor.taxStaff && actor.workspaceOn, organization_modules: actor.modules },
  isAccountant: false, signOut: vi.fn(), hasCapability: () => true,
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeCompanyId: 7, companies: [], activeCompany: { id: 7, active: true, name: 'Example Client', client_capabilities: [] }, canViewClientManagement: true,
}) }));
vi.mock('./CompanySwitcher', () => ({ CompanySwitcher: () => null }));
vi.mock('./OrganizationSwitcher', () => ({ OrganizationSwitcher: () => null }));

beforeEach(() => {
  actor.role = 'org_admin';
  actor.taxStaff = false;
  actor.workspaceOn = false;
  actor.modules = [];
});
afterEach(cleanup);

describe('Tax Practice navigation', () => {
  it('adds nothing for a firm without Tax Practice', () => {
    render(<MemoryRouter><Sidebar /></MemoryRouter>);
    expect(screen.queryByRole('link', { name: /Tax Practice/ })).toBeNull();
  });

  it('shows setup to an organization admin whose plan includes Tax Practice, before anyone has access', () => {
    actor.modules = ['org.tax_practice'];
    render(<MemoryRouter><Sidebar /></MemoryRouter>);
    expect(screen.getByRole('link', { name: 'Tax Practice setup' }).getAttribute('href')).toBe('/settings/tax-practice');
    expect(screen.queryByRole('group', { name: 'Tax', exact: true })).toBeNull();
  });

  it('shows no Tax Practice link to granted staff while the workspace is off', () => {
    actor.taxStaff = true;
    render(<MemoryRouter><Sidebar /></MemoryRouter>);
    expect(screen.queryByRole('group', { name: 'Tax', exact: true })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Tax Practice setup' })).toBeNull();
  });

  it('opens Tax Practice for someone with Tax access once the workspace is on, without setup for a Payroll-only admin role', () => {
    actor.role = 'manager';
    actor.taxStaff = true;
    actor.workspaceOn = true;
    actor.modules = ['org.tax_practice'];
    render(<MemoryRouter><Sidebar /></MemoryRouter>);
    expect(screen.getByRole('link', { name: 'Home', exact: true }).getAttribute('href')).toBe('/tax');
    expect(screen.queryByRole('link', { name: 'Tax Practice setup' })).toBeNull();
  });
});
