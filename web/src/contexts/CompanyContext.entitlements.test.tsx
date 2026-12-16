// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { CompanyProvider, useCompany } from './CompanyContext';

const mocks = vi.hoisted(() => ({
  refreshEntitlements: vi.fn<() => Promise<boolean | undefined>>(async () => true),
  entitlements: undefined as unknown,
  entitlementsCompanyId: undefined as number | null | undefined,
  userCompanyId: undefined as number | null | undefined,
  getActiveCompanyId: vi.fn<() => number | null>(() => 1),
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  isAuthenticated: true, isLoading: false, user: { id: 1, organization_id: 1, role: 'super_admin', company_id: mocks.userCompanyId },
  entitlements: mocks.entitlements, entitlementsCompanyId: mocks.entitlementsCompanyId,
  refreshEntitlements: mocks.refreshEntitlements,
}) }));
vi.mock('@/lib/analytics', () => ({ analytics: { companySwitch: vi.fn() } }));
vi.mock('@/services/api', () => ({ companiesApi: {
  getActiveCompanyId: mocks.getActiveCompanyId, clearActiveCompanyId: vi.fn(), switchCompany: vi.fn(),
  list: vi.fn(async () => ({
    companies: [
      { id: 1, organization_id: 1, name: 'First', payroll_environment: 'production' },
      { id: 2, organization_id: 1, name: 'Second', payroll_environment: 'production' },
      { id: 3, organization_id: 2, name: 'Other firm', payroll_environment: 'production' },
    ],
    current_company_id: 1, can_manage_clients: true, can_switch_company: true,
  })),
} }));

const staffSummary = (companyId: number) => ({
  organization_id: 1, organization_modules: [], organization_enforcement_mode: 'advisory', organization_legacy: false,
  company_id: companyId, company_plan: 'base', company_addons: [], company_modules: ['core.payroll'], company_legacy: false,
  payer_type: 'firm', enforcement_mode: 'enforced', limits_summary: {},
});

function Host() {
  const { activeCompanyId, loading, switchCompany, switchOrganization } = useCompany();
  if (loading) return <p>Loading</p>;
  return <>
    <span data-testid="scope">{activeCompanyId}</span>
    <button onClick={() => switchCompany(2)}>Change client</button>
    <button onClick={() => switchOrganization(2)}>Change organization</button>
  </>;
}
async function setup() {
  render(<RouterProvider router={createMemoryRouter([{ path: '*', element: <CompanyProvider><Host /></CompanyProvider> }], { initialEntries: ['/work'] })} />);
  await waitFor(() => expect(screen.getByTestId('scope').textContent).toBe('1'));
}

beforeEach(() => {
  mocks.refreshEntitlements.mockReset();
  mocks.refreshEntitlements.mockResolvedValue(true);
  mocks.entitlements = staffSummary(1);
  mocks.entitlementsCompanyId = 1;
  mocks.userCompanyId = undefined;
  mocks.getActiveCompanyId.mockReturnValue(1);
});
afterEach(cleanup);

it('keeps the first /auth/me answer when it already describes the selected client', async () => {
  await setup();
  expect(mocks.refreshEntitlements).not.toHaveBeenCalled();
});

it('keeps the first /auth/me answer for its client when it carries no summary (client portal)', async () => {
  mocks.entitlements = null;
  mocks.entitlementsCompanyId = null;
  mocks.userCompanyId = 1;
  await setup();
  await act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
  expect(mocks.refreshEntitlements).not.toHaveBeenCalled();
});

it('re-reads /auth/me when the first answer described no client', async () => {
  mocks.entitlements = null;
  mocks.entitlementsCompanyId = null;
  mocks.userCompanyId = null;
  await setup();
  await waitFor(() => expect(mocks.refreshEntitlements).toHaveBeenCalledExactlyOnceWith(1));
});

it('re-reads /auth/me entitlements for the newly selected client', async () => {
  await setup();
  fireEvent.click(screen.getByRole('button', { name: 'Change client' }));
  await waitFor(() => expect(screen.getByTestId('scope').textContent).toBe('2'));
  expect(mocks.refreshEntitlements).toHaveBeenCalledExactlyOnceWith(2);
});

it('re-reads /auth/me entitlements after switching organizations', async () => {
  await setup();
  fireEvent.click(screen.getByRole('button', { name: 'Change organization' }));
  await waitFor(() => expect(screen.getByTestId('scope').textContent).toBe('3'));
  expect(mocks.refreshEntitlements).toHaveBeenCalledExactlyOnceWith(3);
});

it('refreshes on load when the first summary describes another client', async () => {
  mocks.entitlements = staffSummary(9);
  await setup();
  await waitFor(() => expect(mocks.refreshEntitlements).toHaveBeenCalledExactlyOnceWith(1));
});

it('retries a failed entitlement refresh when the window regains focus or connectivity', async () => {
  mocks.refreshEntitlements.mockResolvedValueOnce(false).mockResolvedValueOnce(true);
  await setup();
  fireEvent.click(screen.getByRole('button', { name: 'Change client' }));
  await waitFor(() => expect(mocks.refreshEntitlements).toHaveBeenCalledTimes(1));
  expect(mocks.refreshEntitlements).toHaveBeenLastCalledWith(2);

  // Allow the failed refresh promise and state update to settle before connectivity returns.
  await act(async () => {
    await Promise.resolve();
  });
  await act(async () => {
    window.dispatchEvent(new Event('online'));
  });
  await waitFor(() => expect(mocks.refreshEntitlements).toHaveBeenCalledTimes(2));
  expect(mocks.refreshEntitlements).toHaveBeenLastCalledWith(2);
});
