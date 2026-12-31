// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { loadOnboardingPermissions, NO_ONBOARDING_PERMISSIONS } from '@/services/onboarding-requests';
import { EmployeeList } from './EmployeeList';

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 1, company_id: 7, role: 'client' }, isClient: true, isClientViewer: false, hasCapability: () => false }),
}));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: 7,
    activeCompany: { id: 7, name: 'Harbor Synthetic Co', w9_digital_enabled: false, payroll_environment: 'live' },
  }),
}));
vi.mock('@/services/api', () => {
  const list = async () => ({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  return {
    default: {}, employeesApi: { list }, clientEmployeesApi: { list }, departmentsApi: { list }, clientDepartmentsApi: { list },
  };
});
vi.mock('@/services/onboarding-requests', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/onboarding-requests')>()),
  loadOnboardingPermissions: vi.fn(),
}));
vi.mock('@/components/employees/EmployeeIntakeSettingsPanel', () => ({ EmployeeIntakeSettingsPanel: () => null }));
vi.mock('@/components/employees/EmployeeBulkImportModal', () => ({ EmployeeBulkImportModal: () => null }));

afterEach(cleanup);

it('offers W-9-first contractors from the onboarding permissions alone, with digital W-9 off', async () => {
  vi.mocked(loadOnboardingPermissions).mockResolvedValueOnce({ ...NO_ONBOARDING_PERMISSIONS, add_contractor: true });
  render(<MemoryRouter><EmployeeList /></MemoryRouter>);
  expect(await screen.findByRole('button', { name: 'Add contractor (W-9 first)' })).toBeTruthy();
  expect(screen.getByRole('button', { name: 'W-9 requested' })).toBeTruthy();

  cleanup();
  vi.mocked(loadOnboardingPermissions).mockResolvedValueOnce(null);
  render(<MemoryRouter><EmployeeList /></MemoryRouter>);
  await waitFor(() => expect(loadOnboardingPermissions).toHaveBeenCalledTimes(2));
  expect(screen.queryByRole('button', { name: 'W-9 requested' })).toBeNull();
});
