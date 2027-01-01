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
const escapeRegExp = (value: string): string => value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
/** Searches the open menu (by today's name or the old one) and reports whether the command with that label is offered. */
async function offers(query: string, label = query): Promise<boolean> {
  const input = screen.getByRole('textbox', { name: actor.role === 'client' ? 'Find a page' : 'Find a page or client' });
  const user = userEvent.setup();
  await user.clear(input);
  await user.type(input, query);
  return screen.queryByRole('button', { name: new RegExp(`^${escapeRegExp(label)}`) }) !== null;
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
  it('offers Client plan & features to staff and keeps every module shortcut while plans are advisory', async () => {
    renderPalette(staff());
    expect(await offers('Client plan & features')).toBe(true);
    // Old names still find the renamed pages, and say what they used to be called.
    expect(await offers('Company package', 'Client plan & features')).toBe(true);
    expect(screen.getByText(/Used to be called “Company package”/)).toBeTruthy();
    expect(await offers('Employee app switch', 'Turn employee app on or off')).toBe(true);
    expect(await offers('Invoice Center', 'Invoices')).toBe(true);
    expect(await offers('Transmittal Builder', 'Payroll summaries for clients')).toBe(true);
  });

  it('drops Employee App shortcuts on an enforced plan without Portals & HR', async () => {
    renderPalette(staff({ enforcement_mode: 'enforced' }));
    expect(await offers('Employee app switch', 'Turn employee app on or off')).toBe(false);
    expect(await offers('Employee app branding')).toBe(false);
    expect(await offers('Employee app rollout', 'Employee app')).toBe(false);
    expect(await offers('Company package', 'Client plan & features')).toBe(true);
  });

  it('drops Firm Operations shortcuts only for the organization the summary describes', async () => {
    renderPalette(staff({ organization_enforcement_mode: 'enforced' }));
    expect(await offers('Invoice Center', 'Invoices')).toBe(false);
    expect(await offers('Transmittal Builder', 'Payroll summaries for clients')).toBe(false);
    cleanup();
    actor.organizationId = 2;
    renderPalette(staff({ organization_enforcement_mode: 'enforced' }));
    expect(await offers('Invoice Center', 'Invoices')).toBe(true);
  });

  it('finds Firm plan & defaults (was Organization package) by the page title words, only for those who manage organization modules', async () => {
    actor.capabilities = ['manage_organization_modules'];
    renderPalette(staff());
    const input = screen.getByRole('textbox', { name: 'Find a page or client' });
    await userEvent.setup().type(input, 'firm defaults');
    expect(screen.getByRole('button', { name: /^Firm plan & defaults/ })).toBeTruthy();
    cleanup();
    actor.capabilities = [];
    renderPalette(staff());
    await userEvent.setup().type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'firm defaults');
    expect(screen.queryByRole('button', { name: /^Firm plan & defaults/ })).toBeNull();
  });

  it('offers the client pay-run checklist (was Close-out checklist) to a delegated accountant by the client’s Client management grant', async () => {
    // An accountant with no global admin or configuration capability: the grant is this client's (delegated client_management).
    actor.role = 'accountant';
    renderPalette(staff());
    const input = screen.getByRole('textbox', { name: 'Find a page or client' });
    await userEvent.setup().type(input, 'close-out checklist');
    expect(screen.getByRole('button', { name: /^Payday checklist \(this client\)/ })).toBeTruthy();
    cleanup();
    actor.clientConfiguration = false;
    renderPalette(staff());
    await userEvent.setup().type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'close-out checklist');
    expect(screen.queryByRole('button', { name: /^Payday checklist \(this client\)/ })).toBeNull();
  });

  it('finds Firm defaults (search only) and Payday checklist (all clients) for those who manage organization modules', async () => {
    actor.capabilities = ['manage_organization_modules'];
    renderPalette(staff());
    const user = userEvent.setup();
    const input = screen.getByRole('textbox', { name: 'Find a page or client' });
    await user.type(input, 'Firm defaults');
    // The tab named Firm defaults comes first, ahead of Firm plan & defaults (the page that holds it).
    const ranked = screen.getAllByRole('button', { name: /^(Firm defaults|Firm plan & defaults)/ });
    expect(ranked.map((button) => button.textContent?.startsWith('Firm defaults') ? 'Firm defaults' : 'Firm plan & defaults'))
      .toEqual(['Firm defaults', 'Firm plan & defaults']);
    await user.clear(input);
    await user.type(input, 'firm configuration defaults');
    expect(screen.getByRole('button', { name: /^Firm defaults/ })).toBeTruthy();
    await user.clear(input);
    await user.type(input, 'close-out checklists');
    expect(screen.getByRole('button', { name: /^Payday checklist \(all clients\)/ })).toBeTruthy();
  });

  it('never offers Client plan & features to a client login', async () => {
    actor.role = 'client';
    renderPalette({ company_modules: ['core.payroll'], enforcement_mode: 'enforced' });
    expect(await offers('Company package', 'Client plan & features')).toBe(false);
  });
});
