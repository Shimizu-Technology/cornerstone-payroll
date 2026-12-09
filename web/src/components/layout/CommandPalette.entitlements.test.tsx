// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { CommandPalette } from './CommandPalette';

const actor = vi.hoisted(() => ({ role: 'admin', entitlements: undefined as unknown, organizationId: 1, capabilities: [] as string[], clientConfiguration: true }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: (capability: string) => capability !== 'manage_client_configuration' || actor.clientConfiguration }));
vi.mock('@/support/grant', () => ({ supportToken: null }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { role: actor.role, client_access_level: 'manager' },
  isAdmin: actor.role === 'admin', isSuperAdmin: false, isAccountant: actor.role === 'accountant', isClient: actor.role === 'client',
  entitlements: actor.entitlements,
  hasCapability: (capability: string) => actor.role !== 'client' && (capability === 'manage_employee_app_switch' || actor.capabilities.includes(capability)),
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  companies: [], activeCompany: { id: 7 }, activeCompanyId: 7, activeOrganizationId: actor.organizationId, canViewClientManagement: actor.role !== 'client', canSwitchCompany: false, switchCompany: vi.fn(),
}) }));

const staff = (overrides: Record<string, unknown> = {}) => ({
  organization_id: 1, organization_modules: [], organization_enforcement_mode: 'advisory', organization_legacy: false,
  company_id: 7, company_plan: 'base', company_addons: [], company_modules: ['core.payroll'], company_legacy: false,
  payer_type: 'firm', enforcement_mode: 'advisory', limits_summary: {}, ...overrides,
});
/** Searches the open menu for a label and reports whether that command is offered. */
async function offers(label: string): Promise<boolean> {
  const input = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');
  const user = userEvent.setup();
  await user.clear(input);
  await user.type(input, label);
  return screen.queryByRole('button', { name: new RegExp(`^${label}`) }) !== null;
}
function renderPalette(entitlements: unknown) {
  actor.entitlements = entitlements;
  render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
}

beforeEach(() => {
  actor.role = 'admin';
  actor.organizationId = 1;
  actor.capabilities = [];
  actor.clientConfiguration = true;
  Element.prototype.scrollIntoView = vi.fn();
});
afterEach(cleanup);

// Typing-heavy searches; leave room on a busy runner.
describe('Command menu entitlement adaptation', { timeout: 15_000 }, () => {
  it('offers Company package to staff and keeps every module shortcut while plans are advisory', async () => {
    renderPalette(staff());
    expect(await offers('Company package')).toBe(true);
    expect(await offers('Employee app switch')).toBe(true);
    expect(await offers('Invoice Center')).toBe(true);
    expect(await offers('Transmittal Builder')).toBe(true);
  });

  it('drops Employee App shortcuts on an enforced plan without Portals & HR', async () => {
    renderPalette(staff({ enforcement_mode: 'enforced' }));
    expect(await offers('Employee app switch')).toBe(false);
    expect(await offers('Employee app branding')).toBe(false);
    expect(await offers('Employee app rollout')).toBe(false);
    expect(await offers('Company package')).toBe(true);
  });

  it('drops Firm Operations shortcuts only for the organization the summary describes', async () => {
    renderPalette(staff({ organization_enforcement_mode: 'enforced' }));
    expect(await offers('Invoice Center')).toBe(false);
    expect(await offers('Transmittal Builder')).toBe(false);
    cleanup();
    actor.organizationId = 2;
    renderPalette(staff({ organization_enforcement_mode: 'enforced' }));
    expect(await offers('Invoice Center')).toBe(true);
  });

  it('finds Organization package by the page title words, only for those who manage organization modules', async () => {
    actor.capabilities = ['manage_organization_modules'];
    renderPalette(staff());
    const input = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');
    await userEvent.setup().type(input, 'firm defaults');
    expect(screen.getByRole('button', { name: /^Organization package/ })).toBeTruthy();
    cleanup();
    actor.capabilities = [];
    renderPalette(staff());
    await userEvent.setup().type(screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...'), 'firm defaults');
    expect(screen.queryByRole('button', { name: /^Organization package/ })).toBeNull();
  });

  it('offers the client close-out checklist to a delegated accountant by the client’s Client management grant', async () => {
    // An accountant with no global admin or configuration capability: the grant is this client's (delegated client_management).
    actor.role = 'accountant';
    renderPalette(staff());
    const input = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');
    await userEvent.setup().type(input, 'close-out checklist');
    expect(screen.getByRole('button', { name: /^Close-out checklist/ })).toBeTruthy();
    cleanup();
    actor.clientConfiguration = false;
    renderPalette(staff());
    await userEvent.setup().type(screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...'), 'close-out checklist');
    expect(screen.queryByRole('button', { name: /^Close-out checklist/ })).toBeNull();
  });

  it('finds Firm defaults and Firm close-out checklists for those who manage organization modules', async () => {
    actor.capabilities = ['manage_organization_modules'];
    renderPalette(staff());
    const user = userEvent.setup();
    const input = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');
    await user.type(input, 'Firm defaults');
    // The page named Firm defaults comes first, ahead of Organization package (which mentions firm defaults).
    const ranked = screen.getAllByRole('button', { name: /^(Firm defaults|Organization package)/ });
    expect(ranked.map((button) => button.textContent?.startsWith('Firm defaults') ? 'Firm defaults' : 'Organization package'))
      .toEqual(['Firm defaults', 'Organization package']);
    await user.clear(input);
    await user.type(input, 'firm configuration defaults');
    expect(screen.getByRole('button', { name: /^Firm defaults/ })).toBeTruthy();
    await user.clear(input);
    await user.type(input, 'close-out checklists');
    expect(screen.getByRole('button', { name: /^Firm close-out checklists/ })).toBeTruthy();
  });

  it('never offers Company package to a client login', async () => {
    actor.role = 'client';
    renderPalette({ company_modules: ['core.payroll'], enforcement_mode: 'enforced' });
    expect(await offers('Company package')).toBe(false);
  });
});
