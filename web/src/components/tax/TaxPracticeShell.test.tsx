// @vitest-environment jsdom

import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { TaxAdminRoute, TaxPracticeShell } from './TaxPracticeShell';

const mocks = vi.hoisted(() => ({
  context: vi.fn(),
  user: { id: 3, role: 'org_admin', organization_name: 'Example Firm', tax_staff: true, tax_workspace_active: true, tax_staff_entrance_url: null as string | null },
  refreshUser: vi.fn(),
  support: null as string | null,
  leaveSupportView: vi.fn(),
  signOut: vi.fn(),
}));

vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: { context: mocks.context } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: mocks.user, signOut: mocks.signOut, refreshUser: mocks.refreshUser }) }));
vi.mock('@/support/grant', () => ({
  get supportToken() { return mocks.support; },
  leaveSupportView: mocks.leaveSupportView,
}));

const granted = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' };

function Where() {
  const location = useLocation();
  return <p data-testid="where">{location.pathname}</p>;
}

function renderShell(path = '/tax/clients') {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <Routes>
        <Route path="/tax" element={<TaxPracticeShell />}>
          <Route path="clients" element={<p>Client list</p>} />
          <Route path="import" element={<TaxAdminRoute><p>Import page</p></TaxAdminRoute>} />
        </Route>
        <Route path="*" element={<Where />} />
      </Routes>
    </MemoryRouter>,
  );
}

const refusal = (code: string, status = 403) => new ApiError('Refused', status, undefined, { code });

beforeEach(() => {
  vi.resetAllMocks();
  mocks.support = null;
  mocks.user = { id: 3, role: 'org_admin', organization_name: 'Example Firm', tax_staff: true, tax_workspace_active: true, tax_staff_entrance_url: null };
  mocks.refreshUser.mockResolvedValue(undefined);
  mocks.context.mockResolvedValue(granted);
});
afterEach(cleanup);

describe('Tax Practice shell access', () => {
  it('opens the workspace with its own navigation once the server confirms access', async () => {
    renderShell();
    expect(await screen.findByText('Client list')).toBeTruthy();
    const nav = screen.getByRole('navigation', { name: 'Tax Practice' });
    expect(nav.textContent).toContain('Clients');
    expect(nav.textContent).toContain('Import clients');
    expect(nav.textContent).toContain('Returns and notices');
    expect(nav.textContent).toContain('Workflow stages');
    for (const tab of ['Daily tasks', 'Operations', 'Transmittals', 'Settings', 'Audit log']) expect(nav.textContent).toContain(tab);
    expect(screen.getByText('Demo')).toBeTruthy();
    expect(screen.getByRole('link', { name: /Payroll/ }).getAttribute('href')).toBe('/app');
  });

  it('hides admin tabs from Tax staff and explains admin-only pages instead of showing them', async () => {
    mocks.context.mockResolvedValue({ ...granted, tax_role: 'employee' });
    renderShell('/tax/import');
    expect(await screen.findByRole('heading', { name: 'This page is for Tax admins' })).toBeTruthy();
    expect(screen.queryByText('Import page')).toBeNull();
    const nav = screen.getByRole('navigation', { name: 'Tax Practice' });
    expect(nav.textContent).not.toContain('Import clients');
    expect(nav.textContent).not.toContain('Audit log');
    expect(nav.textContent).not.toContain('Settings');
    for (const tab of ['Daily tasks', 'Operations', 'Transmittals']) expect(nav.textContent).toContain(tab);
    expect(screen.getByRole('link', { name: /Back to Tax clients/ }).getAttribute('href')).toBe('/tax/clients');
  });

  it('explains a missing grant to an ungranted organization admin without asking Tax, and checks again on request', async () => {
    mocks.user = { ...mocks.user, tax_staff: false, tax_workspace_active: false };
    renderShell();
    expect(await screen.findByRole('heading', { name: 'You don’t have Tax Practice access yet' })).toBeTruthy();
    expect(screen.getByText(/admins included. Give yourself access in Tax Practice setup/)).toBeTruthy();
    expect(screen.getByRole('link', { name: /Open Tax Practice setup/ }).getAttribute('href')).toBe('/settings/tax-practice');
    expect(screen.queryByText('Client list')).toBeNull();
    expect(screen.queryByRole('navigation', { name: 'Tax Practice' })).toBeNull();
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

  it('sends client portal logins back to their own workspace without asking Tax', async () => {
    mocks.user = { ...mocks.user, role: 'client', tax_staff: false };
    renderShell();
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/app'));
    expect(mocks.context).not.toHaveBeenCalled();
  });
});
