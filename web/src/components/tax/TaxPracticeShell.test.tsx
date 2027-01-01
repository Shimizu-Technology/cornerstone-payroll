// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useState } from 'react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { TaxAdminRoute, TaxPracticeShell } from './TaxPracticeShell';
import { useTaxPractice } from './TaxPracticeContext';

const mocks = vi.hoisted(() => ({
  context: vi.fn(),
  user: {
    id: 3, name: 'Avery Demo', role: 'org_admin', organization_id: 1, organization_name: 'Example Firm', tax_staff: true, tax_workspace_active: true,
    tax_staff_entrance_url: null as string | null, employee_app_url: null as string | null, time_entry_url: null as string | null,
  },
  // Without a CompanyProvider (tax-only logins) useCompany answers its defaults.
  company: { activeOrganizationId: null as number | null, activeOrganizationName: null as string | null, loading: true },
  refreshUser: vi.fn(),
  support: null as string | null,
  leaveSupportView: vi.fn(),
  signOut: vi.fn(),
  captureException: vi.fn(),
}));

vi.mock('@/lib/sentry', () => ({ captureException: mocks.captureException }));

vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: { context: mocks.context } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: mocks.user, signOut: mocks.signOut, refreshUser: mocks.refreshUser, hasCapability: () => false }), useOptionalAuth: () => null }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ companies: [], organizations: [], activeCompany: null, activeCompanyId: null, ...mocks.company }) }));
vi.mock('@/support/grant', () => ({
  get supportToken() { return mocks.support; },
  leaveSupportView: mocks.leaveSupportView,
}));

const granted = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' };

function Where() {
  const location = useLocation();
  return <p data-testid="where">{location.pathname}</p>;
}

function OrganizationPage() {
  const { organization_name: organizationName } = useTaxPractice();
  const [clicks, setClicks] = useState(0);
  return <button type="button" onClick={() => setClicks((value) => value + 1)}>{`${organizationName} page, ${clicks} clicks`}</button>;
}

function BrokenPage(): never {
  throw new Error('Broken page');
}

function shellTree(path = '/tax/clients') {
  return (
    <MemoryRouter initialEntries={[path]}>
      <Routes>
        <Route path="/tax" element={<TaxPracticeShell />}>
          <Route index element={<p>Tax home</p>} />
          <Route path="clients" element={<p>Client list</p>} />
          <Route path="returns" element={<OrganizationPage />} />
          <Route path="stages" element={<p>Stages page</p>} />
          <Route path="broken" element={<BrokenPage />} />
          <Route path="settings" element={<TaxAdminRoute><p>Settings page</p></TaxAdminRoute>} />
          <Route path="import" element={<TaxAdminRoute><p>Import page</p></TaxAdminRoute>} />
        </Route>
        <Route path="*" element={<Where />} />
      </Routes>
    </MemoryRouter>
  );
}

function renderShell(path = '/tax/clients') {
  return render(shellTree(path));
}

const refusal = (code: string, status = 403) => new ApiError('Refused', status, undefined, { code });

beforeEach(() => {
  localStorage.removeItem('sidebar-open-groups:3');
  vi.resetAllMocks();
  mocks.support = null;
  mocks.user = {
    id: 3, name: 'Avery Demo', role: 'org_admin', organization_id: 1, organization_name: 'Example Firm', tax_staff: true, tax_workspace_active: true,
    tax_staff_entrance_url: null, employee_app_url: null, time_entry_url: null,
  };
  mocks.company = { activeOrganizationId: null, activeOrganizationName: null, loading: true };
  mocks.refreshUser.mockResolvedValue(undefined);
  mocks.context.mockResolvedValue(granted);
});
afterEach(cleanup);

describe('Tax Practice shell access', () => {
  it('shows the five Tax pages and opens the other pages in the same menu', async () => {
    renderShell();
    expect(await screen.findByText('Client list')).toBeTruthy();
    const nav = screen.getByRole('navigation', { name: 'Main menu' });
    const tax = within(nav).getByRole('group', { name: 'Tax' });
    expect(within(tax).getAllByRole('link').map((link) => link.textContent)).toEqual([
      'Home', 'Returns', 'Clients', 'Letters', 'Daily tasks',
    ]);
    const more = within(nav).getByRole('button', { name: /^More/ });
    expect(more.getAttribute('aria-expanded')).toBe('false');
    await userEvent.click(more);
    expect(more.getAttribute('aria-expanded')).toBe('true');
    const links = within(within(nav).getByRole('group', { name: 'More' })).getAllByRole('link');
    expect(links.map((link) => link.textContent)).toEqual([
      'Recurring work', 'Transmittals', 'Practice settings', 'Workflow stages', 'Service types', 'Import clients', 'Audit log',
    ]);
    expect(screen.getAllByText('Demo').length).toBeGreaterThan(0);
    expect(screen.getByRole('link', { name: 'Go to payroll home' }).getAttribute('href')).toBe('/app');
  });

  it('shows Intake review only while online tax intake is on (#991)', async () => {
    renderShell('/tax/settings');
    await screen.findByText('Settings page');
    expect(screen.queryByRole('link', { name: 'Intake review' })).toBeNull();
    cleanup();

    mocks.context.mockResolvedValue({ ...granted, tax_role: 'employee', public_intake_active: true });
    renderShell('/tax/settings');
    await screen.findByRole('group', { name: 'Tax' });
    await userEvent.click(screen.getByRole('button', { name: /^More/ }));
    expect(screen.getByRole('link', { name: 'Intake review' }).getAttribute('href')).toBe('/tax/intake');
  });

  it('shows who is signed in with a plain role, for admins and for tax_only staff', async () => {
    renderShell();
    expect(await screen.findByText('Client list')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Open account menu' }).textContent).toContain('Avery DemoTax admin');
    cleanup();

    mocks.user = { ...mocks.user, name: 'Morgan Demo', role: 'tax_only' };
    mocks.context.mockResolvedValue({ ...granted, tax_role: 'employee' });
    renderShell();
    expect(await screen.findByText('Client list')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Open account menu' }).textContent).toContain('Morgan DemoTax staff');
    expect(screen.queryByRole('link', { name: 'Go to payroll home' })).toBeNull();
  });

  it('offers Log my time only when the account has a time link, and never an unsafe one', async () => {
    renderShell();
    expect(await screen.findByText('Client list')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Open account menu' }));
    expect(screen.queryByRole('link', { name: 'Log my time' })).toBeNull();
    cleanup();

    for (const unsafeUrl of ['javascript:alert(1)', '//evil.example.test/clock', 'data:text/html,<script>alert(1)</script>', 'relative/path']) {
      mocks.user = { ...mocks.user, time_entry_url: unsafeUrl };
      renderShell();
      expect(await screen.findByText('Client list')).toBeTruthy();
      await userEvent.click(screen.getByRole('button', { name: 'Open account menu' }));
      expect(screen.queryByRole('link', { name: 'Log my time' })).toBeNull();
      cleanup();
    }

    mocks.user = { ...mocks.user, role: 'tax_only', time_entry_url: 'https://time.example.test/clock' };
    renderShell();
    expect(await screen.findByText('Client list')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Open account menu' }));
    expect(screen.getByRole('link', { name: 'Log my time' }).getAttribute('href')).toBe('https://time.example.test/clock');
  });

  it.each([
    { role: 'org_admin', timeUrl: 'https://time.example.test/clock', appUrl: null, label: /Time for costing/ },
    { role: 'tax_only', timeUrl: null, appUrl: 'https://time.example.test/clock', label: /My employee app/ },
    { role: 'org_admin', timeUrl: 'https://time.example.test/clock', appUrl: 'https://time.example.test/clock', label: /Time for costing/ },
    { role: 'org_admin', timeUrl: 'https://time.example.test/clock/', appUrl: 'https://time.example.test/clock', label: /Time for costing/ },
  ])('offers each time destination once for $role', async ({ role, timeUrl, appUrl, label }) => {
    mocks.user = { ...mocks.user, role, time_entry_url: timeUrl, employee_app_url: appUrl };
    renderShell();
    expect(await screen.findByText('Client list')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Open account menu' }));
    const accountLinks = within(screen.getByTestId('account-menu')).getAllByRole('link');
    const clockLinks = accountLinks.filter((link) => link.getAttribute('href')?.replace(/\/$/, '') === 'https://time.example.test/clock');
    expect(clockLinks).toHaveLength(1);
    expect(clockLinks[0].textContent).toMatch(label);
  });

  it('explains an unavailable Tax workspace to Tax-only staff in terms of Tax', async () => {
    mocks.user = { ...mocks.user, role: 'tax_only' };
    mocks.context.mockRejectedValue(refusal('tax_isolation_unavailable', 503));
    const { container } = renderShell();
    expect(await screen.findByRole('heading', { name: 'Tax Practice is briefly unavailable' })).toBeTruthy();
    expect(container.textContent).not.toMatch(/payroll/i);
  });

  it('hides Settings from Tax staff and explains admin-only pages instead of showing them', async () => {
    mocks.context.mockResolvedValue({ ...granted, tax_role: 'employee' });
    renderShell('/tax/import');
    expect(await screen.findByRole('heading', { name: 'This page is for Tax admins' })).toBeTruthy();
    expect(screen.queryByText('Import page')).toBeNull();
    const nav = screen.getByRole('navigation', { name: 'Main menu' });
    await userEvent.click(within(nav).getByRole('button', { name: /^More/ }));
    const more = within(nav).getByRole('group', { name: 'More' });
    expect(within(more).getAllByRole('link').map((link) => link.textContent)).toEqual(['Recurring work', 'Transmittals']);
    expect(screen.getByRole('link', { name: /Back to Tax Home/ }).getAttribute('href')).toBe('/tax');
  });

  it('explains a missing grant to an ungranted organization admin without asking Tax, and checks again on request', async () => {
    mocks.user = { ...mocks.user, tax_staff: false, tax_workspace_active: false };
    renderShell();
    expect(await screen.findByRole('heading', { name: 'You don’t have Tax Practice access yet' })).toBeTruthy();
    expect(screen.getByText(/admins included. Give yourself access in Tax Practice setup/)).toBeTruthy();
    expect(screen.getByRole('link', { name: /Open Tax Practice setup/ }).getAttribute('href')).toBe('/settings/tax-practice');
    expect(screen.queryByText('Client list')).toBeNull();
    expect(screen.queryByRole('group', { name: 'Tax' })).toBeNull();
    expect(mocks.context).not.toHaveBeenCalled();
    await userEvent.click(screen.getByRole('button', { name: /Check again/ }));
    expect(mocks.refreshUser).toHaveBeenCalledWith({ skipTokenCache: true });
    expect(mocks.context).not.toHaveBeenCalled();
  });

  it('explains a switched-off workspace from the account alone, with no refused Tax request', async () => {
    mocks.user = { ...mocks.user, tax_workspace_active: false };
    renderShell();
    expect(await screen.findByRole('heading', { name: 'Tax Practice isn’t turned on for your organization' })).toBeTruthy();
    expect(screen.getByRole('link', { name: /Open Tax Practice setup/ })).toBeTruthy();
    expect(screen.getByRole('button', { name: /Check again/ })).toBeTruthy();
    expect(mocks.context).not.toHaveBeenCalled();
  });

  it('gives a Tax-only login a sign-out and the current tax staff site when the server says the workspace is off', async () => {
    mocks.user = { ...mocks.user, role: 'tax_only', tax_staff_entrance_url: 'https://tax.example.test/staff' };
    mocks.context.mockRejectedValue(refusal('tax_workspace_off'));
    renderShell();
    expect(await screen.findByRole('heading', { name: 'Tax Practice isn’t turned on for your organization' })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'the current tax staff site' }).getAttribute('href')).toBe('https://tax.example.test/staff');
    expect(screen.getAllByRole('button', { name: 'Sign out' }).length).toBeGreaterThan(0);
    expect(screen.queryByRole('link', { name: /Back to Payroll/ })).toBeNull();
    expect(screen.queryByRole('link', { name: /Open Tax Practice setup/ })).toBeNull();
  });

  it('never asks the server from a support view and explains why', async () => {
    mocks.support = 'grant-token';
    renderShell();
    expect(await screen.findByRole('heading', { name: 'Support views can’t open Tax Practice' })).toBeTruthy();
    expect(mocks.context).not.toHaveBeenCalled();
    await userEvent.click(screen.getByRole('button', { name: 'Leave support view' }));
    expect(mocks.leaveSupportView).toHaveBeenCalledWith('/app');
  });

  it('explains a refused View-As session the server reports', async () => {
    mocks.context.mockRejectedValue(refusal('tax_view_as_prohibited'));
    renderShell();
    expect(await screen.findByRole('heading', { name: 'Support views can’t open Tax Practice' })).toBeTruthy();
  });

  it('lets someone retry when Tax isolation is briefly unavailable', async () => {
    mocks.context.mockRejectedValueOnce(refusal('tax_isolation_unavailable', 503));
    renderShell();
    expect(await screen.findByRole('heading', { name: 'Tax Practice is briefly unavailable' })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: /Try again/ }));
    expect(await screen.findByText('Client list')).toBeTruthy();
    expect(mocks.context).toHaveBeenCalledTimes(2);
  });

  it('keeps the sidebar when a page fails to draw and clears the problem on another page', async () => {
    const consoleError = vi.spyOn(console, 'error').mockImplementation(() => undefined);
    mocks.captureException.mockClear();
    try {
      renderShell('/tax/broken');
      expect(await screen.findByRole('heading', { name: 'This page ran into a problem. Nothing was lost.' })).toBeTruthy();
      expect(mocks.captureException).toHaveBeenCalledWith(expect.any(Error));
      const nav = screen.getByRole('navigation', { name: 'Main menu' });
      expect(nav.textContent).toContain('Clients');
      expect(screen.getByRole('link', { name: 'Go to payroll home' })).toBeTruthy();

      await userEvent.click(screen.getByRole('link', { name: 'Clients' }));
      expect(await screen.findByText('Client list')).toBeTruthy();
      expect(screen.queryByRole('heading', { name: 'This page ran into a problem. Nothing was lost.' })).toBeNull();
    } finally {
      consoleError.mockRestore();
    }
  });

  it('sends client portal logins back to their own workspace without asking Tax', async () => {
    mocks.user = { ...mocks.user, role: 'client', tax_staff: false };
    renderShell();
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/app'));
    expect(mocks.context).not.toHaveBeenCalled();
  });
});

describe('Tax Practice shell for a platform admin viewing another organization', () => {
  const demoOrg = { activeOrganizationId: 3, activeOrganizationName: 'Tax Practice Demo', loading: false };
  const demoContext = { ...granted, organization_id: 3, organization_name: 'Tax Practice Demo' };

  beforeEach(() => {
    // Home organization #1 has Tax Practice off and no grant there.
    mocks.user = { ...mocks.user, role: 'super_admin', tax_staff: false, tax_workspace_active: false };
  });

  it('asks the server for the active organization and opens its workspace', async () => {
    mocks.company = demoOrg;
    mocks.context.mockResolvedValue(demoContext);
    renderShell();
    expect(await screen.findByText('Client list')).toBeTruthy();
    expect(mocks.context).toHaveBeenCalledTimes(1);
    expect(screen.getAllByText('Tax Practice Demo').length).toBeGreaterThan(0);
    expect(screen.queryByText('Example Firm')).toBeNull();
  });

  it.each([
    ['tax_grant_required', 'You don’t have Tax Practice access yet'],
    ['tax_workspace_off', 'Tax Practice isn’t turned on for your organization'],
  ])('shows the active organization’s own %s refusal under its name, and checks the server again', async (code, heading) => {
    mocks.company = demoOrg;
    mocks.context.mockRejectedValue(refusal(code));
    renderShell();
    expect(await screen.findByRole('heading', { name: heading })).toBeTruthy();
    expect(screen.getAllByText('Tax Practice Demo').length).toBeGreaterThan(0);
    expect(screen.queryByText('Example Firm')).toBeNull();
    expect(screen.getByRole('link', { name: /Open Tax Practice setup/ })).toBeTruthy();
    expect(mocks.context).toHaveBeenCalledTimes(1);

    mocks.context.mockResolvedValue(demoContext);
    await userEvent.click(screen.getByRole('button', { name: /Check again/ }));
    expect(mocks.refreshUser).toHaveBeenCalledWith({ skipTokenCache: true });
    expect(await screen.findByText('Client list')).toBeTruthy();
    expect(mocks.context).toHaveBeenCalledTimes(2);
  });

  it('waits for the organization list before asking Tax, then asks for the restored organization', async () => {
    // While loading, the active organization falls back to the home organization.
    mocks.company = { activeOrganizationId: 1, activeOrganizationName: 'Example Firm', loading: true };
    mocks.context.mockResolvedValue(demoContext);
    const { rerender } = renderShell();
    expect(screen.getByText('Checking your Tax Practice access')).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'You don’t have Tax Practice access yet' })).toBeNull();
    expect(mocks.context).not.toHaveBeenCalled();

    mocks.company = demoOrg;
    rerender(shellTree());
    expect(await screen.findByText('Client list')).toBeTruthy();
    expect(mocks.context).toHaveBeenCalledTimes(1);
  });

  it('drops the last organization’s answer and asks again when the active organization changes', async () => {
    mocks.company = demoOrg;
    mocks.context.mockRejectedValue(refusal('tax_workspace_off'));
    const { rerender } = renderShell();
    expect(await screen.findByRole('heading', { name: 'Tax Practice isn’t turned on for your organization' })).toBeTruthy();

    mocks.company = { activeOrganizationId: 4, activeOrganizationName: 'Other Demo Firm', loading: false };
    mocks.context.mockResolvedValue({ ...granted, organization_id: 4, organization_name: 'Other Demo Firm' });
    rerender(shellTree());
    expect(await screen.findByText('Client list')).toBeTruthy();
    expect(screen.getAllByText('Other Demo Firm').length).toBeGreaterThan(0);
    expect(mocks.context).toHaveBeenCalledTimes(2);
  });

  it('still refuses a support view locally with no Tax request', async () => {
    mocks.support = 'grant-token';
    mocks.company = demoOrg;
    renderShell();
    expect(await screen.findByRole('heading', { name: 'Support views can’t open Tax Practice' })).toBeTruthy();
    expect(mocks.context).not.toHaveBeenCalled();
  });

  it('keeps the local refusal, with no Tax request, on the home organization', async () => {
    mocks.company = { activeOrganizationId: 1, activeOrganizationName: 'Example Firm', loading: false };
    renderShell();
    expect(await screen.findByRole('heading', { name: 'You don’t have Tax Practice access yet' })).toBeTruthy();
    expect(screen.getAllByText('Example Firm').length).toBeGreaterThan(0);
    await userEvent.click(screen.getByRole('button', { name: /Check again/ }));
    expect(mocks.refreshUser).toHaveBeenCalledWith({ skipTokenCache: true });
    expect(mocks.context).not.toHaveBeenCalled();

    cleanup();
    mocks.user = { ...mocks.user, tax_staff: true };
    renderShell();
    expect(await screen.findByRole('heading', { name: 'Tax Practice isn’t turned on for your organization' })).toBeTruthy();
    expect(mocks.context).not.toHaveBeenCalled();
  });

  it('never applies the active organization to a Tax-only login, which has no organization list', async () => {
    mocks.user = { ...mocks.user, role: 'tax_only', tax_staff: true, tax_workspace_active: false };
    renderShell();
    expect(await screen.findByRole('heading', { name: 'Tax Practice isn’t turned on for your organization' })).toBeTruthy();
    expect(mocks.context).not.toHaveBeenCalled();
    cleanup();

    mocks.user = { ...mocks.user, tax_workspace_active: true };
    renderShell();
    expect(await screen.findByText('Client list')).toBeTruthy();
    expect(mocks.context).toHaveBeenCalledTimes(1);
  });

  it('remounts the workspace for the new organization and ignores a late answer for the last one', async () => {
    const otherOrg = { activeOrganizationId: 4, activeOrganizationName: 'Other Demo Firm', loading: false };
    const otherContext = { ...granted, organization_id: 4, organization_name: 'Other Demo Firm' };
    mocks.company = demoOrg;
    mocks.context.mockResolvedValue(demoContext);
    const { rerender } = render(shellTree('/tax/returns'));
    await userEvent.click(await screen.findByRole('button', { name: 'Tax Practice Demo page, 0 clicks' }));
    expect(screen.getByRole('button', { name: 'Tax Practice Demo page, 1 clicks' })).toBeTruthy();

    // Switching to #4 starts that page over, with nothing left from #3.
    mocks.company = otherOrg;
    mocks.context.mockResolvedValue(otherContext);
    rerender(shellTree('/tax/returns'));
    expect(await screen.findByRole('button', { name: 'Other Demo Firm page, 0 clicks' })).toBeTruthy();
    expect(screen.queryByText(/Tax Practice Demo/)).toBeNull();
    cleanup();

    // #3's answer arrives after the switch to #4: it is aborted and never shown.
    let answerDemo: (value: typeof demoContext) => void = () => undefined;
    mocks.context.mockReset();
    mocks.context.mockImplementationOnce(() => new Promise((resolve) => { answerDemo = resolve; }));
    mocks.context.mockResolvedValueOnce(otherContext);
    mocks.company = demoOrg;
    const late = render(shellTree('/tax/returns'));
    await waitFor(() => expect(mocks.context).toHaveBeenCalledTimes(1));
    const demoSignal = mocks.context.mock.calls[0][0] as AbortSignal;

    mocks.company = otherOrg;
    late.rerender(shellTree('/tax/returns'));
    expect(await screen.findByRole('button', { name: 'Other Demo Firm page, 0 clicks' })).toBeTruthy();
    expect(demoSignal.aborted).toBe(true);
    answerDemo(demoContext);
    await new Promise((resolve) => { setTimeout(resolve, 0); });
    expect(screen.getByRole('button', { name: 'Other Demo Firm page, 0 clicks' })).toBeTruthy();
    expect(screen.queryByText(/Tax Practice Demo/)).toBeNull();
    expect(mocks.context).toHaveBeenCalledTimes(2);
  });
});
