// @vitest-environment jsdom
import { cleanup, render, within } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { Layout } from './Layout';

const scope = vi.hoisted(() => ({
  role: 'admin' as string,
  demo: true,
  companyName: 'Harbor Bakery LLC',
  organizationName: 'Cornerstone Accounting',
  hasUnreadReleaseNotes: false,
  companies: undefined as Array<{ id: number; name: string; organization_id: number }> | undefined,
  canSwitchCompany: false,
  capabilities: [] as string[],
}));

vi.mock('@/hooks/useReleaseNotesUnread', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/hooks/useReleaseNotesUnread')>();
  return {
    ...actual,
    useReleaseNotesUnread: () => ({
      unreadCount: scope.hasUnreadReleaseNotes ? 1 : 0,
      hasUnread: scope.hasUnreadReleaseNotes,
      majorNote: null,
      dismissMajorNote: vi.fn(),
      refresh: vi.fn(),
    }),
  };
});

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompany: {
      id: 7,
      name: scope.companyName,
      active: true,
      demo: scope.demo,
      workspace_can_write: true,
      client_capabilities: scope.capabilities,
    },
    activeCompanyId: 7,
    activeOrganizationId: 1,
    activeOrganizationName: scope.organizationName,
    companies: scope.companies,
    canSwitchCompany: scope.canSwitchCompany,
  }),
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: { role: scope.role },
    isAdmin: scope.role === 'admin' || scope.role === 'org_admin' || scope.role === 'super_admin',
    isClientViewer: false,
    hasCapability: () => false,
  }),
}));

vi.mock('./Sidebar', () => ({ Sidebar: () => <nav /> }));
vi.mock('./CommandPalette', () => ({ CommandPalette: () => null }));

beforeEach(() => {
  scope.role = 'admin';
  scope.demo = true;
  scope.companyName = 'Harbor Bakery LLC';
  scope.organizationName = 'Cornerstone Accounting';
  scope.hasUnreadReleaseNotes = false;
  scope.companies = undefined;
  scope.canSwitchCompany = false;
  scope.capabilities = [];
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

function renderAt(path: string) {
  const { container } = render(
    <MemoryRouter initialEntries={[path]}>
      <Routes>
        <Route element={<Layout />}>
          <Route path="*" element={<div>Page content</div>} />
        </Route>
      </Routes>
    </MemoryRouter>,
  );
  const topBar = container.querySelector('[data-app-top-bar]') as HTMLElement;
  expect(topBar).toBeTruthy();
  return topBar;
}

describe('Behavior fix 2: Phone header shows active client name only on client-scoped pages', () => {
  it.each([
    '/app/client-inbox',
    '/year-end',
    '/app/agency-notices',
    '/reports/client-profitability',
    '/settings/organization-package',
    '/settings/organization-package?tab=firm-defaults',
    '/settings/organization-package?tab=checklists',
    '/settings/activity',
    '/settings/clients',
    '/settings/organizations',
    '/settings/tax-config',
    '/settings/users',
    '/settings/demo-access',
    '/settings/release-notes',
    '/settings/audit-logs',
    '/tools/finance',
    '/tools/finance/agent-access',
    '/tools/invoices',
    '/tools/invoices/assistant',
    '/tools/expenses',
    '/app/notifications',
    '/app/account-security',
    '/app/whats-new',
  ])('hides the active client name on non-client route %s', (path) => {
    const topBar = renderAt(path);
    expect(within(topBar).queryByText(scope.companyName)).toBeNull();
    expect(within(topBar).queryByText('Demo')).toBeNull();
  });

  it.each([
    '/app',
    '/companies/7/employees',
    '/companies/7/pay-runs',
    '/reports',
    '/checks-payments',
    '/settings/client-messages',
    '/settings/client-documents',
    '/settings/payroll-submissions',
    '/settings/client-change-requests',
    '/settings/audit-logs?company_id=7',
    '/companies/7/verifications',
  ])('shows the active client name on client-scoped route %s', (path) => {
    const topBar = renderAt(path);
    expect(within(topBar).getByText(scope.companyName)).toBeTruthy();
    expect(within(topBar).getByText('Demo')).toBeTruthy();
  });

  it('shows the active client name on /settings/audit-logs for accountants', () => {
    scope.role = 'accountant';
    const topBar = renderAt('/settings/audit-logs');
    expect(within(topBar).getByText(scope.companyName)).toBeTruthy();
  });

  it.each([
    '/companies/7/pay-runs/42/work',
    '/companies/7/year-end',
    '/some-unregistered-route',
  ])('falls back to showing the active client name for route without a menu entry: %s', (path) => {
    const topBar = renderAt(path);
    expect(within(topBar).getByText(scope.companyName)).toBeTruthy();
  });

  it('shows the organization name instead of the client name on firm books pages', () => {
    const topBar = renderAt('/tools/finance');
    expect(within(topBar).getByText(scope.organizationName)).toBeTruthy();
    expect(within(topBar).queryByText(scope.companyName)).toBeNull();
    expect(within(topBar).queryByText('Demo')).toBeNull();
  });
});

describe('Phone header says what the page acts on, and offers Find', () => {
  it.each([
    { path: '/app/client-inbox', scopeLabel: 'All clients', page: 'Inbox' },
    { path: '/year-end', scopeLabel: 'All clients', page: 'Year-end filing' },
    { path: '/settings/organization-package?tab=checklists', scopeLabel: 'All clients', page: 'Payday checklist (all clients)' },
    { path: '/settings/organization-package?tab=firm-defaults', scopeLabel: 'All clients', page: 'Firm plan & defaults' },
    { path: '/reports/overrides', scopeLabel: 'All clients', page: 'Rules skipped, and who allowed it' },
    { path: '/check-settings', scopeLabel: 'Your printer', page: 'Check printing setup' },
    { path: '/app/aire-account-connection', scopeLabel: 'Just you', page: 'My time-clock login' },
    { path: '/app/time-account-connection', scopeLabel: 'Just you', page: 'My time-clock login' },
    { path: '/app/account-security', scopeLabel: 'Just you', page: 'Account & security' },
    { path: '/settings/organizations', scopeLabel: 'Platform', page: 'Organizations' },
  ])('shows "$scopeLabel" and the page name on $path', ({ path, scopeLabel, page }) => {
    const scopeBlock = within(renderAt(path)).getByTestId('phone-header-scope');
    expect(scopeBlock.textContent).toBe(`${scopeLabel}${page}`);
  });

  it('names the client on Check printing setup for someone who types its bank details there', () => {
    scope.capabilities = ['manage_client_check_settings'];
    const scopeBlock = within(renderAt('/check-settings')).getByTestId('phone-header-scope');
    expect(scopeBlock.textContent).toContain('Check printing setup');
    expect(scopeBlock.textContent).toContain('Harbor Bakery LLC');
    expect(scopeBlock.textContent).not.toContain('Your printer');
  });

  it('says All clients and the page name on the client list', () => {
    const scopeBlock = within(renderAt('/settings/clients')).getByTestId('phone-header-scope');
    expect(scopeBlock.textContent).toBe('All clientsClient list');
  });

  it('shows "Working on" and the client on client pages', () => {
    const scopeBlock = within(renderAt('/companies/7/pay-runs')).getByTestId('phone-header-scope');
    expect(scopeBlock.textContent).toContain('Working on');
    expect(scopeBlock.textContent).toContain(scope.companyName);
  });

  it('keeps Updates to verify a client page even though a firm-wide shortcut opens it too', () => {
    const scopeBlock = within(renderAt('/companies/7/verifications')).getByTestId('phone-header-scope');
    expect(scopeBlock.textContent).toContain('Working on');
    expect(scopeBlock.textContent).not.toContain('All clients');
  });

  it('offers client switching only among the active organization’s clients, naming duplicates by number', () => {
    scope.canSwitchCompany = true;
    scope.companies = [
      { id: 7, name: scope.companyName, organization_id: 1 },
      { id: 9, name: 'Second Client', organization_id: 2 },
    ];
    scope.role = 'accountant';
    const onlyOne = within(renderAt('/companies/7/pay-runs')).getByTestId('phone-header-scope');
    expect((onlyOne as HTMLButtonElement).disabled).toBe(true);
    expect(onlyOne.textContent).not.toContain('Client #');
    cleanup();

    scope.companies = [
      { id: 7, name: scope.companyName, organization_id: 1 },
      { id: 8, name: scope.companyName, organization_id: 1 },
    ];
    const duplicate = within(renderAt('/companies/7/pay-runs')).getByTestId('phone-header-scope');
    expect((duplicate as HTMLButtonElement).disabled).toBe(false);
    expect(duplicate.textContent).toContain(`${scope.companyName} · Client #7`);
    expect(duplicate.getAttribute('aria-label')).toBe(`Working on ${scope.companyName} · Client #7. Switch client`);
  });

  it('lets an admin open the client picker to add another client', () => {
    scope.role = 'admin';
    scope.canSwitchCompany = false;
    const scopeButton = within(renderAt('/companies/7/pay-runs')).getByTestId('phone-header-scope');
    expect((scopeButton as HTMLButtonElement).disabled).toBe(false);
    expect(scopeButton.getAttribute('aria-label')).toContain('Switch client');
  });

  it('puts a Find button in the phone top bar', () => {
    const topBar = renderAt('/app');
    expect(within(topBar).getByRole('button', { name: 'Find a page or client' }).textContent).toBe('Find');
  });
});

describe('Phone navigation unread indicator', () => {
  it('shows an unread dot on the mobile menu button when staff or clients have unread release notes', () => {
    scope.hasUnreadReleaseNotes = false;
    const cleanBar = renderAt('/app');
    expect(within(cleanBar).queryByTestId('mobile-nav-unread-dot')).toBeNull();
    expect(within(cleanBar).getByRole('button', { name: 'Open navigation' })).toBeTruthy();
    cleanup();

    scope.role = 'admin';
    scope.hasUnreadReleaseNotes = true;
    const staffBar = renderAt('/app');
    expect(within(staffBar).getByTestId('mobile-nav-unread-dot')).toBeTruthy();
    expect(within(staffBar).getByRole('button', { name: 'Open navigation (unread updates)' })).toBeTruthy();
    cleanup();

    scope.role = 'client';
    scope.hasUnreadReleaseNotes = true;
    const clientBar = renderAt('/app');
    expect(within(clientBar).getByTestId('mobile-nav-unread-dot')).toBeTruthy();
    cleanup();

    scope.role = 'employee';
    scope.hasUnreadReleaseNotes = true;
    const employeeBar = renderAt('/app');
    expect(within(employeeBar).queryByTestId('mobile-nav-unread-dot')).toBeNull();
  });
});
