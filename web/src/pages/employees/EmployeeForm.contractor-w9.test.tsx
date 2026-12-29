// @vitest-environment jsdom
import type { ReactNode } from 'react';
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { EmployeeForm } from './EmployeeForm';

const mocks = vi.hoisted(() => ({
  getEmployee: vi.fn(),
  listNotes: vi.fn(),
  isClient: false,
  isSuperAdmin: false,
  role: 'accountant',
  capabilities: [] as string[],
  w9Digital: false,
  w9Uploads: true,
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: { company_id: 1, role: mocks.role, capabilities: mocks.capabilities },
    isClient: mocks.isClient,
    isSuperAdmin: mocks.isSuperAdmin,
    hasCapability: (capability: string) => mocks.capabilities.includes(capability),
  }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    refreshCompanies: vi.fn(),
    activeCompanyId: 1,
    activeCompany: { id: 1, pay_frequency: 'biweekly', client_capabilities: ['manage_client_configuration'], w9_digital_enabled: mocks.w9Digital, w9_signed_form_uploads_enabled: mocks.w9Uploads },
  }),
}));

vi.mock('@/hooks/useSelectedCompanyCapability', () => ({
  useSelectedCompanyCapability: () => true,
}));

vi.mock('@/hooks/useEmployeeIntakeSettings', () => ({
  useEmployeeIntakeSettings: () => ({ settings: { enabled: false }, loading: false }),
}));

vi.mock('@/components/layout/Header', () => ({ Header: ({ actions }: { actions: ReactNode }) => <header>{actions}</header> }));
vi.mock('@/components/employees/EmployeePayItemsPanel', () => ({ EmployeePayItemsPanel: () => null }));
vi.mock('@/components/employees/EmployeeDocumentsPanel', () => ({ EmployeeDocumentsPanel: () => null }));
vi.mock('@/components/employees/EmployeeClassificationTransitionDialog', () => ({
  EmployeeClassificationTransitionDialog: () => null,
}));
vi.mock('@/components/employees/EmployeeWorkProfilePanel', () => ({ EmployeeWorkProfilePanel: () => null }));
vi.mock('@/components/employees/ContractorW9Section', () => ({ ContractorW9Section: () => <section>W-9 section</section> }));

vi.mock('@/services/employee-notes-api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/employee-notes-api')>();
  return {
    ...actual,
    employeeNotesApi: {
      list: mocks.listNotes,
      create: vi.fn(),
      hide: vi.fn(),
      original: vi.fn(),
    },
  };
});

vi.mock('@/services/api', async (original) => ({
  ...await original<typeof import('@/services/api')>(),
  employeesApi: { get: mocks.getEmployee },
  clientEmployeesApi: { get: mocks.getEmployee },
  departmentsApi: { list: vi.fn().mockResolvedValue({ data: [] }) },
  clientDepartmentsApi: { list: vi.fn().mockResolvedValue({ data: [] }) },
  employeeWageRatesApi: { list: vi.fn().mockResolvedValue({ wage_rates: [] }) },
}));

const contractor = {
  id: 7,
  company_id: 1,
  first_name: 'Avery',
  last_name: 'Example',
  status: 'active' as const,
  employment_type: 'contractor' as const,
  contractor_type: 'individual' as const,
  w9_on_file: false,
  pay_rate: 650,
  hire_date: '2024-01-01',
  wage_rates: [],
  default_custom_earnings: [],
  default_payroll_adjustments: [],
};

function renderForm() {
  render(
    <MemoryRouter initialEntries={['/companies/1/employees/7/edit']}>
      <Routes>
        <Route path="/companies/:companyId/employees/:id/edit" element={<EmployeeForm />} />
      </Routes>
    </MemoryRouter>,
  );
}

describe('EmployeeForm contractor W-9 hints', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.isClient = false;
    mocks.isSuperAdmin = false;
    mocks.role = 'accountant';
    mocks.capabilities = [];
    mocks.w9Digital = true;
    mocks.w9Uploads = true;
    mocks.getEmployee.mockResolvedValue({ data: contractor });
    mocks.listNotes.mockResolvedValue({ data: [] });
    HTMLElement.prototype.scrollIntoView = vi.fn();
  });

  afterEach(cleanup);

  it('says where the business name and the W-9 received date go', async () => {
    renderForm();
    await screen.findByDisplayValue('Avery');
    expect(await screen.findByText('The business name and EIN boxes appear when you choose Business Entity.')).toBeTruthy();
    expect(screen.getByText(/To record the date a W-9 came in, upload the signed copy under “Digital Form W-9 & signed paper copies” below\./)).toBeTruthy();
  });

  it('does not point to a W-9 section that is not there', async () => {
    mocks.w9Digital = false;
    renderForm();
    await screen.findByDisplayValue('Avery');
    await screen.findByText('The business name and EIN boxes appear when you choose Business Entity.');
    expect(screen.queryByText(/To record the date a W-9 came in/)).toBeNull();
  });

  it.each([['switched off', false, null], ['closed for this worker', true, '2026-12-01T00:00:00Z']])('does not send anyone to an upload form that is %s', async (_why, uploads, closedAt) => {
    mocks.w9Uploads = uploads;
    mocks.getEmployee.mockResolvedValue({ data: { ...contractor, w9_intake_closed_at: closedAt } });
    renderForm();
    await screen.findByDisplayValue('Avery');
    await screen.findByText('The business name and EIN boxes appear when you choose Business Entity.');
    expect(screen.queryByText(/To record the date a W-9 came in/)).toBeNull();
  });
});
