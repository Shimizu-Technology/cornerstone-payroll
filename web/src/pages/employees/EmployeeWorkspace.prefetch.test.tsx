// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useNavigate } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Employee } from '@/types';
import { EmployeeWorkspace } from './EmployeeWorkspace';

const mocks = vi.hoisted(() => ({
  get: vi.fn(),
  employeePayHistory: vi.fn(),
  prefetch: vi.fn(),
  settle: vi.fn(),
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 22, role: 'manager' }, hasCapability: () => true }),
  useOptionalAuth: () => ({ hasCapability: () => true }),
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 1, activeCompany: undefined }) }));
vi.mock('@/services/api', () => ({
  default: { get: async () => undefined },
  apiClient: { get: async () => ({ data: { enabled: false, status: 'not_invited' } }) },
  employeesApi: { get: mocks.get },
  reportsApi: { employeePayHistory: mocks.employeePayHistory },
  adminClientDocumentsApi: { list: async () => ({ data: [], meta: {} }) },
  adminEmployeeDocumentRequirementsApi: { list: async () => ({ data: [] }) },
  recordActivitiesApi: { list: async () => ({ data: [], meta: { current_page: 1, per_page: 20, total_count: 0, total_pages: 0 } }) },
  tippedOccupationsApi: { history: async () => ({ data: [], codes: {} }) },
}));
vi.mock('./prefetchEmployeeOverview', () => ({ prefetchEmployeeOverview: mocks.prefetch, settleEmployeeOverviewPrefetch: mocks.settle }));
vi.mock('@/components/employees/EmployeeNotesPanel', () => ({ EmployeeNotesPanel: () => null, EmployeeNotesLink: () => null }));
vi.mock('@/components/employees/EmployeeRetirementElectionPanel', () => ({ EmployeeRetirementElectionPanel: () => null }));
vi.mock('@/components/employees/EmployeeRetirementYearPanel', () => ({ EmployeeRetirementYearPanel: () => null }));
vi.mock('@/components/employees/EmployeeW4SummaryPanel', () => ({ EmployeeW4SummaryPanel: () => null }));

const employee = { id: 2, company_id: 1, first_name: 'Mo', last_name: 'Owner', employment_type: 'hourly', status: 'active' } as Employee;

function GoTo({ path }: { path: string }) {
  const navigate = useNavigate();
  return <button type="button" onClick={() => navigate(path)}>go</button>;
}

function renderAt(path: string) {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <GoTo path="/companies/1/employees/2/pay-history" />
      <Routes><Route path="/companies/:companyId/employees/:id/:tab?" element={<EmployeeWorkspace />} /></Routes>
    </MemoryRouter>,
  );
}

describe('EmployeeWorkspace Overview prefetch', () => {
  afterEach(cleanup);
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.employeePayHistory.mockResolvedValue({ report: { history: [], summary: {} } });
  });

  it('starts the Overview reads with the employee and settles them with the loaded employee', async () => {
    mocks.get.mockResolvedValue({ data: employee });
    renderAt('/companies/1/employees/2/overview');
    await waitFor(() => expect(mocks.settle).toHaveBeenCalledTimes(1));
    expect(mocks.prefetch).toHaveBeenCalledWith(1, 2, expect.any(Boolean));
    expect(mocks.settle).toHaveBeenCalledWith(1, 2, employee);
  });

  it('starts nothing on another tab', async () => {
    mocks.get.mockResolvedValue({ data: employee });
    renderAt('/companies/1/employees/2/pay-setup');
    await waitFor(() => expect(mocks.get).toHaveBeenCalled());
    expect(mocks.prefetch).not.toHaveBeenCalled();
  });

  it('drops every Overview read when the user leaves Overview before the employee answers', async () => {
    let answer: (value: { data: Employee }) => void = () => {};
    mocks.get.mockReturnValue(new Promise((resolve) => { answer = resolve; }));
    const view = renderAt('/companies/1/employees/2/overview');
    await waitFor(() => expect(mocks.prefetch).toHaveBeenCalledTimes(1));
    fireEvent.click(view.getByRole('button', { name: 'go' }));
    await act(async () => { answer({ data: employee }); });
    await waitFor(() => expect(mocks.settle).toHaveBeenCalled());
    expect(mocks.settle).toHaveBeenCalledWith(1, 2, null);
  });

  it('drops every Overview read when the employee fails to load', async () => {
    mocks.get.mockRejectedValue(new Error('Not found'));
    renderAt('/companies/1/employees/2/overview');
    await waitFor(() => expect(mocks.settle).toHaveBeenCalledWith(1, 2, null));
  });
});
