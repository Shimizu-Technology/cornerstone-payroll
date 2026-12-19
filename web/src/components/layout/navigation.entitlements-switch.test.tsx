// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { AuthProvider, useAuth } from '@/contexts/AuthContext';
import { CompanyProvider, useCompany } from '@/contexts/CompanyContext';
import { Sidebar } from './Sidebar';
import { CommandPalette } from './CommandPalette';

const mocks = vi.hoisted(() => ({
  me: vi.fn(),
  listCompanies: vi.fn(),
  storedCompanyId: 1 as number | null,
}));

vi.mock('@/services/api', () => ({
  authApi: { me: mocks.me, logout: vi.fn() },
  apiClient: { getBlobWithParams: vi.fn() },
  companiesApi: {
    list: mocks.listCompanies,
    getActiveCompanyId: () => mocks.storedCompanyId,
    switchCompany: (companyId: number) => {
      mocks.storedCompanyId = companyId;
    },
    clearActiveCompanyId: () => {
      mocks.storedCompanyId = null;
    },
  },
  setAuthToken: vi.fn(),
  setAuthTokenProvider: vi.fn(),
  ApiError: class extends Error { status = 500; },
}));
vi.mock('@/lib/analytics', () => ({ analytics: { companySwitch: vi.fn() } }));
vi.mock('@/hooks/usePortalCounts', () => ({ usePortalCounts: () => null }));
vi.mock('@/hooks/useW2cCorrectionsAvailability', () => ({ useW2cCorrectionsAvailability: () => false }));
vi.mock('@/hooks/useAccountingHandoffAvailability', () => ({ useAccountingHandoffAvailability: () => false }));
vi.mock('@/support/grant', () => ({ supportToken: null }));
vi.mock('./CompanySwitcher', () => ({ CompanySwitcher: () => null }));
vi.mock('./OrganizationSwitcher', () => ({ OrganizationSwitcher: () => null }));

const clientUser = (companyId: number) => ({
  id: 42,
  email: 'client@example.test',
  name: 'Client Manager',
  role: 'client',
  client_access_level: 'manager' as const,
  organization_id: 1,
  company_id: companyId,
  company_name: companyId === 1 ? 'Base Co' : 'Portals Co',
  assigned_company_ids: [1, 2],
  capabilities: [],
  company_capabilities: {},
});

const enforcedBase = { company_modules: ['core.payroll'], enforcement_mode: 'enforced' as const };
const enforcedPortals = {
  company_modules: ['core.payroll', 'company.portals_and_hr'],
  enforcement_mode: 'enforced' as const,
};

function SwitchHarness({ paletteOpen = false }: { paletteOpen?: boolean }) {
  const { entitlementsRefreshing } = useAuth();
  const { activeCompanyId, loading, switchCompany } = useCompany();
  if (loading) return <p>Loading companies</p>;
  return (
    <>
      <output data-testid="active-company">{activeCompanyId ?? 'none'}</output>
      <output data-testid="entitlements-refreshing">{String(Boolean(entitlementsRefreshing))}</output>
      <button type="button" onClick={() => switchCompany(1)}>Switch to Base Co</button>
      <button type="button" onClick={() => switchCompany(2)}>Switch to Portals Co</button>
      <Sidebar />
      <CommandPalette open={paletteOpen} onOpenChange={vi.fn()} />
    </>
  );
}

function renderHarness(paletteOpen = false) {
  return render(
    <MemoryRouter>
      <AuthProvider>
        <CompanyProvider>
          <SwitchHarness paletteOpen={paletteOpen} />
        </CompanyProvider>
      </AuthProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  mocks.me.mockReset();
  mocks.listCompanies.mockReset();
  mocks.storedCompanyId = 1;
  Element.prototype.scrollIntoView = vi.fn();
  mocks.listCompanies.mockResolvedValue({
    companies: [
      { id: 1, organization_id: 1, name: 'Base Co', active: true, payroll_environment: 'production', employee_portal_enabled: true },
      { id: 2, organization_id: 1, name: 'Portals Co', active: true, payroll_environment: 'production', employee_portal_enabled: true },
    ],
    current_company_id: 1,
    can_manage_clients: false,
    can_view_client_management: false,
    can_switch_company: true,
  });
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('Limited entitlement summary tagging across client switches and failed refreshes', () => {
  it('switches without Portals & HR → with Portals & HR without hiding links while pending, then applies the new summary', async () => {
    mocks.me.mockResolvedValueOnce({ user: clientUser(1), entitlements: enforcedBase });
    renderHarness();

    await waitFor(() => expect(screen.getByTestId('active-company').textContent).toBe('1'));
    expect(screen.queryByRole('link', { name: 'Employee app' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Employee app status' })).toBeNull();

    let resolveSwitch: (value: unknown) => void = () => undefined;
    mocks.me.mockReturnValueOnce(new Promise((resolve) => { resolveSwitch = resolve; }));

    fireEvent.click(screen.getByRole('button', { name: 'Switch to Portals Co' }));

    // While /auth/me for company 2 is pending, company 1's summary does not apply — links show as unknown.
    await waitFor(() => expect(screen.getByTestId('active-company').textContent).toBe('2'));
    expect(screen.getByRole('link', { name: 'Employee app' }).getAttribute('href')).toBe('/companies/2/employee-app/rollout');
    expect(screen.getByRole('link', { name: 'Employee app status' }).getAttribute('href')).toBe('/companies/2/employee-app/status');

    await act(async () => {
      resolveSwitch({ user: clientUser(2), entitlements: enforcedPortals });
    });
    expect(screen.getByRole('link', { name: 'Employee app' }).getAttribute('href')).toBe('/companies/2/employee-app/rollout');
    expect(screen.getByRole('link', { name: 'Employee app status' }).getAttribute('href')).toBe('/companies/2/employee-app/status');
  });

  it('switches with Portals & HR → without Portals & HR and hides Employee app links in Sidebar and ⌘K once the matching summary lands', async () => {
    mocks.storedCompanyId = 2;
    mocks.me.mockResolvedValueOnce({ user: clientUser(2), entitlements: enforcedPortals });
    const user = userEvent.setup();
    renderHarness(true);

    await waitFor(() => expect(screen.getByTestId('active-company').textContent).toBe('2'));
    expect(screen.getByRole('link', { name: 'Employee app' }).getAttribute('href')).toBe('/companies/2/employee-app/rollout');

    let resolveSwitch: (value: unknown) => void = () => undefined;
    mocks.me.mockReturnValueOnce(new Promise((resolve) => { resolveSwitch = resolve; }));

    fireEvent.click(screen.getByRole('button', { name: 'Switch to Base Co' }));
    await waitFor(() => expect(screen.getByTestId('active-company').textContent).toBe('1'));
    // Still pending -> unknown -> links stay visible until company 1's enforced summary confirms they are absent.
    expect(screen.getByRole('link', { name: 'Employee app' }).getAttribute('href')).toBe('/companies/1/employee-app/rollout');

    await act(async () => {
      resolveSwitch({ user: clientUser(1), entitlements: enforcedBase });
    });

    await waitFor(() => expect(screen.queryByRole('link', { name: 'Employee app' })).toBeNull());
    expect(screen.queryByRole('link', { name: 'Employee app status' })).toBeNull();

    const dialog = screen.getByRole('dialog', { name: 'Find a page or client' });
    const input = within(dialog).getByRole('textbox', { name: 'Find a page or client' });
    await user.type(input, 'Employee app');
    expect(within(dialog).queryByRole('button', { name: /Employee app/i })).toBeNull();
  });

  it('treats a failed refresh after switching from Base → Portals as unknown instead of hiding links, and retries on online', async () => {
    mocks.me.mockResolvedValueOnce({ user: clientUser(1), entitlements: enforcedBase });
    renderHarness();

    await waitFor(() => expect(screen.getByTestId('active-company').textContent).toBe('1'));
    expect(screen.queryByRole('link', { name: 'Employee app' })).toBeNull();

    mocks.me.mockRejectedValueOnce(new Error('offline'));
    fireEvent.click(screen.getByRole('button', { name: 'Switch to Portals Co' }));

    await waitFor(() => expect(mocks.me).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.getByTestId('entitlements-refreshing').textContent).toBe('false'));
    // Let CompanyContext's failed-refresh handler attach the online/focus retry listener.
    await act(async () => {
      await Promise.resolve();
    });
    // Mismatched company 1 summary is NOT applied to company 2, so links are not wrongly stuck hidden.
    expect(screen.getByRole('link', { name: 'Employee app' }).getAttribute('href')).toBe('/companies/2/employee-app/rollout');
    expect(screen.getByRole('link', { name: 'Employee app status' }).getAttribute('href')).toBe('/companies/2/employee-app/status');

    // Coming back online retries the failed refresh for company 2.
    mocks.me.mockResolvedValueOnce({ user: clientUser(2), entitlements: enforcedPortals });
    await act(async () => {
      window.dispatchEvent(new Event('online'));
    });
    await waitFor(() => expect(mocks.me).toHaveBeenCalledTimes(3));
    expect(mocks.me).toHaveBeenLastCalledWith(undefined, 2);
    expect(screen.getByRole('link', { name: 'Employee app' }).getAttribute('href')).toBe('/companies/2/employee-app/rollout');
  });

  it('treats a failed refresh after switching from Portals → Base as unknown, then hides links once a focus retry succeeds', async () => {
    mocks.storedCompanyId = 2;
    mocks.me.mockResolvedValueOnce({ user: clientUser(2), entitlements: enforcedPortals });
    renderHarness();

    await waitFor(() => expect(screen.getByTestId('active-company').textContent).toBe('2'));
    expect(screen.getByRole('link', { name: 'Employee app' })).toBeTruthy();

    mocks.me.mockRejectedValueOnce(new Error('offline'));
    fireEvent.click(screen.getByRole('button', { name: 'Switch to Base Co' }));

    await waitFor(() => expect(mocks.me).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.getByTestId('entitlements-refreshing').textContent).toBe('false'));
    await act(async () => {
      await Promise.resolve();
    });
    // Refresh failed -> unknown -> links stay visible until a matching enforced summary confirms otherwise.
    expect(screen.getByRole('link', { name: 'Employee app' }).getAttribute('href')).toBe('/companies/1/employee-app/rollout');

    // Window focus retries the failed refresh and hides the links once company 1's enforced Base summary arrives.
    mocks.me.mockResolvedValueOnce({ user: clientUser(1), entitlements: enforcedBase });
    await act(async () => {
      window.dispatchEvent(new Event('focus'));
    });
    await waitFor(() => expect(mocks.me).toHaveBeenCalledTimes(3));
    expect(mocks.me).toHaveBeenLastCalledWith(undefined, 1);
    await waitFor(() => expect(screen.queryByRole('link', { name: 'Employee app' })).toBeNull());
    expect(screen.queryByRole('link', { name: 'Employee app status' })).toBeNull();
  });
});
