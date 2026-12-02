// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { EmployeeList } from './EmployeeList';

const mocks = vi.hoisted(() => ({
  hasCapability: vi.fn(),
  employeesList: vi.fn(),
  departmentsList: vi.fn(),
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: { id: 1, company_id: 7, role: 'accountant' },
    isClient: false,
    isClientViewer: false,
    hasCapability: mocks.hasCapability,
  }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: 7,
    activeCompany: { id: 7, name: 'Harbor Synthetic Co', w4_digital_enabled: true, payroll_environment: 'live' },
  }),
}));

vi.mock('@/services/api', () => ({
  employeesApi: { list: mocks.employeesList },
  clientEmployeesApi: { list: mocks.employeesList },
  departmentsApi: { list: mocks.departmentsList },
  clientDepartmentsApi: { list: mocks.departmentsList },
}));

vi.mock('@/components/employees/EmployeeIntakeSettingsPanel', () => ({
  EmployeeIntakeSettingsPanel: () => null,
}));

vi.mock('@/components/employees/EmployeeBulkImportModal', () => ({
  EmployeeBulkImportModal: () => null,
}));

describe('EmployeeList Exempt W-4 Renewals button gating', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.employeesList.mockResolvedValue({
      data: [],
      meta: { current_page: 1, total_pages: 1, total_count: 0 },
    });
    mocks.departmentsList.mockResolvedValue({ data: [] });
  });
  afterEach(cleanup);

  it('shows Exempt W-4 Renewals only when the staff user has payroll_operations capability', async () => {
    mocks.hasCapability.mockImplementation((cap: string) => cap === 'payroll_operations');
    render(
      <MemoryRouter>
        <EmployeeList />
      </MemoryRouter>,
    );
    await waitFor(() => expect(mocks.employeesList).toHaveBeenCalled());
    expect(screen.getByRole('button', { name: /Exempt W-4 Renewals/i })).toBeTruthy();

    cleanup();
    mocks.hasCapability.mockReturnValue(false);
    render(
      <MemoryRouter>
        <EmployeeList />
      </MemoryRouter>,
    );
    await waitFor(() => expect(mocks.employeesList).toHaveBeenCalledTimes(2));
    expect(screen.queryByRole('button', { name: /Exempt W-4 Renewals/i })).toBeNull();
  });
});
