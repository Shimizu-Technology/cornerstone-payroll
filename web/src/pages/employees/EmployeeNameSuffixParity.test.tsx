// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ClientEmployeeOverview } from './ClientEmployeeOverview';
import { EmployeeList } from './EmployeeList';

const apiMocks = vi.hoisted(() => ({
  get: vi.fn(),
  update: vi.fn(),
  appGet: vi.fn(),
  appPost: vi.fn(),
  refresh: vi.fn(),
  listDocuments: vi.fn(),
  listRequirements: vi.fn(),
  listEmployees: vi.fn(),
  listDepartments: vi.fn(),
}));

const authState = vi.hoisted(() => ({
  isClient: true,
  isClientViewer: false,
  user: { id: 41, company_id: 1, role: 'client' },
}));

const companyState = vi.hoisted(() => ({
  activeCompany: {
    id: 1,
    active: true,
    test_workspace: true,
    practice_portal: true,
    workspace_can_write: false,
  } as Record<string, unknown>,
}));

vi.mock('@/services/api', () => ({
  default: { get: async () => undefined },
  apiClient: { get: apiMocks.appGet, post: apiMocks.appPost },
  employeesApi: { list: apiMocks.listEmployees },
  clientEmployeesApi: { get: apiMocks.get, update: apiMocks.update, list: apiMocks.listEmployees },
  departmentsApi: { list: apiMocks.listDepartments },
  clientDepartmentsApi: { list: apiMocks.listDepartments },
  clientPayStubsApi: { history: async () => ({ pay_stubs: [] }) },
  clientDocumentsApi: { list: apiMocks.listDocuments },
  clientEmployeeDocumentRequirementsApi: { list: apiMocks.listRequirements },
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: 1,
    activeCompany: companyState.activeCompany,
    refreshCompanies: apiMocks.refresh,
  }),
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => authState,
  useOptionalAuth: () => authState,
}));

vi.mock('@/components/documents/DocumentPreviewModal', () => ({ DocumentPreviewModal: () => null }));
vi.mock('@/components/employees/EmployeeW4SummaryPanel', () => ({ EmployeeW4SummaryPanel: () => null }));
vi.mock('@/components/employees/EmployeeIntakeSettingsPanel', () => ({ EmployeeIntakeSettingsPanel: () => null }));
vi.mock('@/components/employees/EmployeeOrganizationPanel', () => ({ EmployeeOrganizationPanel: () => null }));
vi.mock('@/components/employees/EmployeeBulkImportModal', () => ({ EmployeeBulkImportModal: () => null }));

// Synthetic fixture matching Parity::FixtureBuilder's :hourly_overtime employee,
// including legal_name as it will appear once the backend API exposes it.
const mateoWithSuffix = {
  id: 101,
  company_id: 1,
  first_name: 'Mateo',
  middle_name: 'A',
  last_name: 'Cruz',
  name_suffix: 'JR',
  legal_name: 'Mateo A Cruz Jr.',
  status: 'active',
  employment_type: 'hourly',
  pay_rate: 25,
  pay_frequency: 'biweekly',
  email: 'mateo.cruz@parity.example.test',
  payment_delivery_method: 'paper_check',
  department_id: 3,
  department: { id: 3, name: 'Operations' },
};

function renderClientOverview() {
  return render(
    <MemoryRouter initialEntries={['/companies/1/employees/101/overview']}>
      <FeedbackProvider>
        <Routes>
          <Route path="/companies/:companyId/employees/:id/:tab?" element={<ClientEmployeeOverview />} />
        </Routes>
      </FeedbackProvider>
    </MemoryRouter>,
  );
}

function renderEmployeeList(isClient: boolean) {
  authState.isClient = isClient;
  return render(
    <MemoryRouter initialEntries={['/companies/1/employees']}>
      <Routes>
        <Route path="/companies/:companyId/employees" element={<EmployeeList />} />
      </Routes>
    </MemoryRouter>,
  );
}

describe('NEW-1 rendered employee name suffix parity', () => {
  beforeEach(() => {
    authState.isClient = true;
    authState.isClientViewer = false;
    apiMocks.refresh.mockResolvedValue(undefined);
    apiMocks.appGet.mockResolvedValue({ data: { enabled: false, status: 'not_invited' } });
    apiMocks.get.mockResolvedValue({ data: mateoWithSuffix });
    apiMocks.listDepartments.mockResolvedValue({ data: [{ id: 3, name: 'Operations', employee_count: 1 }] });
    apiMocks.listEmployees.mockResolvedValue({
      data: [mateoWithSuffix],
      meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 500 },
    });
  });

  afterEach(() => {
    cleanup();
    vi.clearAllMocks();
  });

  it('mounts ClientEmployeeOverview and EmployeeList for the suffixed parity fixture', async () => {
    renderClientOverview();
    expect(await screen.findByRole('heading', { level: 1 })).toBeTruthy();
    expect(screen.getByText('Hourly · Operations')).toBeTruthy();
    cleanup();

    renderEmployeeList(false);
    expect((await screen.findAllByText('mateo.cruz@parity.example.test')).length).toBeGreaterThan(0);
  });

  // Flip condition for NEW-1 (client overview): only turns green (causing it.fails
  // to fail and notify the developer) once ClientEmployeeOverview actually renders
  // "Mateo A Cruz Jr." in the DOM heading instead of "Mateo Cruz".
  it.fails('renders legal_name with suffix in ClientEmployeeOverview heading', async () => {
    renderClientOverview();
    const heading = await screen.findByRole('heading', { level: 1 });
    expect(heading.textContent?.trim()).toBe('Mateo A Cruz Jr.');
  });

  // Flip condition for NEW-1 (staff/client directory): only flips once EmployeeList
  // actually renders "Mateo A Cruz Jr." in every displayed employee row/card button.
  it.fails('renders legal_name with suffix in EmployeeList rows for staff and client views', async () => {
    for (const isClient of [false, true]) {
      renderEmployeeList(isClient);
      await screen.findAllByText('mateo.cruz@parity.example.test');
      const nameButtons = screen.getAllByRole('button', { name: /Mateo/i });
      expect(nameButtons.length).toBeGreaterThan(0);
      for (const button of nameButtons) {
        expect(button.textContent?.trim()).toBe('Mateo A Cruz Jr.');
      }
      cleanup();
    }
  });
});
