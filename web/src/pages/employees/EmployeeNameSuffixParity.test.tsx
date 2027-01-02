// @vitest-environment jsdom

import { cleanup, render, screen, within } from '@testing-library/react';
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
  authState.user = { id: 41, company_id: 1, role: isClient ? 'client' : 'admin' };
  return render(
    <MemoryRouter initialEntries={['/companies/1/employees']}>
      <Routes>
        <Route path="/companies/:companyId/employees" element={<EmployeeList />} />
      </Routes>
    </MemoryRouter>,
  );
}

type DirectoryLayout = 'mobile' | 'desktop';

// Locate the employee name button structurally from the employee's email row
// (inside <tbody><tr>) on a desktop, or from its id on the phone row, rather than by
// matching /Mateo/i, so a dropped or placeholder button label is never skipped.
async function findDirectoryNameButton(layout: DirectoryLayout): Promise<HTMLButtonElement> {
  const emailMatches = await screen.findAllByText(mateoWithSuffix.email);
  if (layout === 'mobile') {
    const buttons = document.querySelectorAll<HTMLButtonElement>(`button[data-open-employee="${mateoWithSuffix.id}"]`);
    expect(buttons).toHaveLength(1);
    return buttons[0];
  }
  const matchingEmails = emailMatches.filter((el) => el.closest('tbody tr') !== null);
  expect(matchingEmails).toHaveLength(1);

  const nameContainer = matchingEmails[0].parentElement;
  expect(nameContainer).not.toBeNull();

  return within(nameContainer!).getByRole('button') as HTMLButtonElement;
}

const DIRECTORY_CASES: ReadonlyArray<{ role: 'staff' | 'client'; isClient: boolean; layout: DirectoryLayout }> = [
  { role: 'staff', isClient: false, layout: 'mobile' },
  { role: 'staff', isClient: false, layout: 'desktop' },
  { role: 'client', isClient: true, layout: 'mobile' },
  { role: 'client', isClient: true, layout: 'desktop' },
];

describe('NEW-1 rendered employee name suffix parity', () => {
  beforeEach(() => {
    authState.isClient = true;
    authState.isClientViewer = false;
    authState.user = { id: 41, company_id: 1, role: 'client' };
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

  // Independent render assertions (normal passing tests): any render error,
  // missing row/layout, or corrupted button label fails loudly instead of being
  // swallowed by an expected failure below.
  it('renders ClientEmployeeOverview without errors and shows Mateo Cruz in the heading', async () => {
    renderClientOverview();
    const heading = await screen.findByRole('heading', { level: 1 });
    expect(screen.queryByRole('alert')).toBeNull();
    expect(heading.textContent?.trim()).toMatch(/^Mateo\b.*\bCruz\b/);
    expect(screen.getByText('Hourly · Operations')).toBeTruthy();
  });

  for (const { role, isClient, layout } of DIRECTORY_CASES) {
    it(`renders the ${role} EmployeeList ${layout} row without errors and shows Mateo Cruz`, async () => {
      renderEmployeeList(isClient);
      const nameButton = await findDirectoryNameButton(layout);
      expect(screen.queryByRole('alert')).toBeNull();
      expect(nameButton.textContent?.trim()).toMatch(/^Mateo\b.*\bCruz\b/);
    });
  }

  // Flip condition for NEW-1 (client overview): limited to the known missing
  // middle initial / suffix mismatch on the rendered heading.
  it.fails('renders legal_name with suffix in ClientEmployeeOverview heading', async () => {
    renderClientOverview();
    const heading = await screen.findByRole('heading', { level: 1 });
    expect(heading.textContent?.trim()).toBe('Mateo A Cruz Jr.');
  });

  // Flip conditions for NEW-1 (staff/client directory, mobile/desktop): each
  // role and layout is checked independently via structural row lookup.
  for (const { role, isClient, layout } of DIRECTORY_CASES) {
    it.fails(`renders legal_name with suffix in ${role} EmployeeList ${layout} row`, async () => {
      renderEmployeeList(isClient);
      const nameButton = await findDirectoryNameButton(layout);
      expect(nameButton.textContent?.trim()).toBe('Mateo A Cruz Jr.');
    });
  }
});
