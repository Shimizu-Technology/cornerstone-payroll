// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { Layout } from './Layout';

const listW2cMock = vi.hoisted(() => vi.fn());
const state = vi.hoisted(() => ({
  activeCompanyId: 7 as number | null,
}));

vi.mock('@/services/w2c-corrections', () => ({
  w2cCorrectionsApi: { list: listW2cMock },
}));
vi.mock('@/services/api', () => ({ apiClient: { getBlobWithParams: vi.fn() } }));
vi.mock('@/hooks/usePortalCounts', () => ({ usePortalCounts: () => null }));
vi.mock('@/hooks/useActivityHeartbeat', () => ({ useActivityHeartbeat: () => undefined }));
vi.mock('@/support/grant', () => ({ supportToken: null }));
vi.mock('./CompanySwitcher', () => ({ CompanySwitcher: () => null }));
vi.mock('./OrganizationSwitcher', () => ({ OrganizationSwitcher: () => null }));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: {
      id: 1,
      role: 'org_admin',
      organization_id: 1,
      name: 'Payroll Admin',
      email: 'admin@example.test',
      company_capabilities: {
        7: ['manage_client_configuration', 'manage_client_administration'],
        8: ['manage_client_configuration', 'manage_client_administration'],
      },
    },
    isAdmin: true,
    isSuperAdmin: false,
    isAccountant: false,
    isClient: false,
    isClientViewer: false,
    signOut: vi.fn(),
    hasCapability: (capability: string) => capability === 'payroll_operations',
  }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => {
    const companies = [
      { id: 7, name: 'Harbor Bakery LLC', active: true, organization_id: 1, workspace_can_write: true },
      { id: 8, name: 'Pacific Cafe', active: true, organization_id: 1, workspace_can_write: true },
    ];
    const activeCompany = companies.find((company) => company.id === state.activeCompanyId) ?? null;
    return {
      companies,
      activeCompany,
      activeCompanyId: state.activeCompanyId,
      activeOrganizationId: 1,
      activeOrganizationName: 'Cornerstone Accounting',
      canViewClientManagement: true,
      canSwitchCompany: true,
      switchCompany: vi.fn(),
    };
  },
}));

function renderLayout() {
  return (
    <MemoryRouter initialEntries={['/app']}>
      <Routes>
        <Route element={<Layout />}>
          <Route path="*" element={<div>Dashboard body</div>} />
        </Route>
      </Routes>
    </MemoryRouter>
  );
}

beforeEach(() => {
  state.activeCompanyId = 7;
  listW2cMock.mockReset();
  Element.prototype.scrollIntoView = vi.fn();
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('Layout W-2c availability deduplication', () => {
  it('fetches W-2c availability once per client and shares it across desktop sidebar, mobile drawer, and ⌘K', async () => {
    listW2cMock.mockImplementation(async (companyId: number) => ({
      batches: [],
      meta: {
        switch_on: companyId === 7,
        practice_copy: false,
        writable: true,
        batch_count: 0,
        guam_today: '2026-12-08',
      },
    }));

    const user = userEvent.setup();
    const view = render(renderLayout());

    // Initial load: both Sidebar and mounted-while-closed CommandPalette share Layout's single fetch.
    await waitFor(() => {
      expect(screen.getByRole('link', { name: 'W-2c Corrections' })).toBeTruthy();
    });
    expect(listW2cMock).toHaveBeenCalledTimes(1);
    expect(listW2cMock).toHaveBeenLastCalledWith(7, expect.any(AbortSignal));

    // Opening ⌘K does not trigger another fetch, and shows W-2c Corrections from the shared result.
    fireEvent.keyDown(document, { key: 'k', code: 'KeyK', metaKey: true });
    const dialog = await screen.findByRole('dialog', { name: 'Command palette' });
    const input = within(dialog).getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');
    await user.type(input, 'W-2c Corrections');
    expect(within(dialog).getByRole('button', { name: /^W-2c Corrections/ })).toBeTruthy();
    expect(listW2cMock).toHaveBeenCalledTimes(1);

    // Close ⌘K and open mobile navigation drawer: still only 1 request for company 7.
    await user.keyboard('{Escape}');
    await user.click(screen.getByRole('button', { name: 'Open navigation' }));
    expect(await screen.findByRole('dialog', { name: 'Navigation' })).toBeTruthy();
    expect(listW2cMock).toHaveBeenCalledTimes(1);
    await user.keyboard('{Escape}');

    // Switching client triggers exactly one new request for company 8, and hides W-2c Corrections.
    state.activeCompanyId = 8;
    view.rerender(renderLayout());
    await waitFor(() => {
      expect(listW2cMock).toHaveBeenCalledTimes(2);
    });
    expect(listW2cMock).toHaveBeenLastCalledWith(8, expect.any(AbortSignal));
    await waitFor(() => {
      expect(screen.queryByRole('link', { name: 'W-2c Corrections' })).toBeNull();
    });
  });
});
