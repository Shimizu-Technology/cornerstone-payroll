// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Employee } from '@/types';
import { EmployeeWorkspace } from './EmployeeWorkspace';

const apiMocks = vi.hoisted(() => ({
  get: vi.fn(),
  employeePayHistory: vi.fn(),
  batchPdf: vi.fn(),
  resolveConfigurationReviewItem: vi.fn(),
  recordActivities: vi.fn(),
  update: vi.fn(),
  listDocuments: vi.fn(),
  listRequirements: vi.fn(),
  appGet: vi.fn(async () => ({ data: { enabled: false, status: 'not_invited' } })),
}));
const companyState = vi.hoisted(() => ({ activeCompany: undefined as Record<string, unknown> | undefined }));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 22, role: 'manager' }, hasCapability: () => true }),
  useOptionalAuth: () => ({ hasCapability: () => true }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: 1, activeCompany: companyState.activeCompany }),
}));

vi.mock('@/services/api', () => ({
  default: { get: async () => undefined },
  apiClient: { get: apiMocks.appGet },
  employeesApi: {
    get: apiMocks.get,
    update: apiMocks.update,
    resolveConfigurationReviewItem: apiMocks.resolveConfigurationReviewItem,
  },
  reportsApi: { employeePayHistory: apiMocks.employeePayHistory },
  payStubsApi: { batchPdf: apiMocks.batchPdf },
  adminClientDocumentsApi: { list: apiMocks.listDocuments },
  adminEmployeeDocumentRequirementsApi: { list: apiMocks.listRequirements },
  recordActivitiesApi: { list: apiMocks.recordActivities },
  tippedOccupationsApi: { history: async () => ({ data: [], codes: {} }) },
}));

vi.mock('@/components/employees/EmployeeRetirementElectionPanel', () => ({
  EmployeeRetirementElectionPanel: () => null,
}));
vi.mock('@/components/employees/EmployeeRetirementYearPanel', () => ({ EmployeeRetirementYearPanel: () => null }));
vi.mock('@/components/employees/EmployeeNotesPanel', () => ({ EmployeeNotesPanel: () => null, EmployeeNotesLink: () => null }));
vi.mock('@/components/employees/EmployeeW4SummaryPanel', () => ({
  EmployeeW4SummaryPanel: ({ audience, employeeId }: { audience: string; employeeId: number }) => (
    <div data-testid="w4-summary-panel">{`${audience}:${employeeId}`}</div>
  ),
}));
vi.mock('@/components/documents/DocumentPreviewModal', () => ({ DocumentPreviewModal: () => null }));
vi.mock('@/components/employees/EmployeeTimeClockCard', () => ({
  EmployeeTimeClockCard: ({ employee: worker, enabled, canEdit, audience }: { employee: { id: number }; enabled: boolean; canEdit: boolean; audience?: string }) => (
    <div data-testid="staff-time-hub">{`${worker.id}:${audience ?? 'staff'}:enabled=${enabled}:edit=${canEdit}`}</div>
  ),
}));
vi.mock('@/components/employees/EmployeeFinalPayRehearsalPanel', () => ({
  EmployeeFinalPayRehearsalPanel: ({ employee: worker, companyId }: { employee: { id: number }; companyId: number }) => (
    <div data-testid="final-pay-rehearsal-slot">{`${companyId}:${worker.id}`}</div>
  ),
}));

vi.mock('@/components/documents/PdfPreview', () => ({
  PdfPreview: ({ artifact }: { artifact: { title: string } | null }) => artifact ? <div role="dialog">{artifact.title}</div> : null,
}));
// The signed forms card loads its own data and has its own tests.
vi.mock('@/components/employees/EmployeeSignedFormsCard', () => ({ EmployeeSignedFormsCard: () => null }));

const employee = {
  id: 2,
  company_id: 1,
  first_name: 'Mo',
  last_name: 'Owner',
  employment_type: 'salary',
  salary_type: 'variable',
  pay_rate: 0,
  pay_frequency: 'biweekly',
  filing_status: 'married',
  allowances: 0,
  additional_withholding: 0,
  w4_dependent_credit: 0,
  w4_step2_multiple_jobs: false,
  w4_step4a_other_income: 0,
  w4_step4b_deductions: 0,
  w4_form_version: 2025,
  retirement_rate: 0,
  roth_retirement_rate: 0,
  status: 'active',
  configuration_source: 'quickbooks_history',
  configuration_review_status: 'needs_review',
  configuration_review_items: [{
    code: 'certify_variable_salary_pay',
    message: 'Confirm how this variable salary is determined for each pay period.',
    fields: ['salary_type', 'pay_rate'],
    requires_certification_evidence: true,
  }],
  configuration_review_resolutions: [],
  created_at: '2026-09-01T00:00:00Z',
  updated_at: '2026-09-01T00:00:00Z',
} as Employee;

describe('EmployeeWorkspace imported setup certification', () => {
  afterEach(cleanup);

  beforeEach(() => {
    vi.clearAllMocks();
    companyState.activeCompany = undefined;
    apiMocks.get.mockResolvedValue({ data: employee });
    apiMocks.employeePayHistory.mockResolvedValue({ report: { history: [], summary: {} } });
    apiMocks.resolveConfigurationReviewItem.mockResolvedValue({
      data: {
        ...employee,
        configuration_review_status: 'complete',
        configuration_review_items: [],
      },
    });
    apiMocks.recordActivities.mockResolvedValue({
      data: [],
      meta: { current_page: 1, per_page: 20, total_count: 0, total_pages: 0 },
    });
  });

  it.each([['2026-12-31', 'Last paid Dec 31, 2026'], ['2999-01-04', 'Payday Jan 4, 2999'], [null, 'Not paid yet']])('shows when they were last paid beside their status (%s)', async (lastPaidOn, words) => {
    apiMocks.get.mockResolvedValue({ data: { ...employee, last_paid_on: lastPaidOn } });
    render(<MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
      <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
    </MemoryRouter>);
    expect(within(await screen.findByRole('region', { name: 'Employee identity' })).getByText(words)).toBeTruthy();
  });

  it('requires authoritative source evidence and sends it with the certification', async () => {
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/pay-setup']}>
        <Routes>
          <Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} />
        </Routes>
      </MemoryRouter>,
    );

    const button = await screen.findByRole('button', { name: 'Record certification' });
    expect(button.hasAttribute('disabled')).toBe(true);

    fireEvent.change(screen.getByLabelText('Source document or record'), {
      target: { value: 'Signed owner compensation instruction dated 09/01/2026' },
    });
    fireEvent.change(screen.getByLabelText('Effective date'), { target: { value: '2026-09-01' } });
    fireEvent.change(screen.getByLabelText('What was verified or corrected?'), {
      target: { value: 'Confirmed that Mo supplies a separate approved amount for every regular payroll.' },
    });
    fireEvent.click(button);

    await waitFor(() => expect(apiMocks.resolveConfigurationReviewItem).toHaveBeenCalledWith(2, {
      code: 'certify_variable_salary_pay',
      resolution_note: 'Confirmed that Mo supplies a separate approved amount for every regular payroll.',
      source_reference: 'Signed owner compensation instruction dated 09/01/2026',
      effective_on: '2026-09-01',
      acknowledgement: 'MARK SETUP ITEM REVIEWED',
    }));
    expect(await screen.findByText('Setup review item documented.')).toBeTruthy();
  });

  it('puts the time clock hub on the overview next to the pay and employee app cards', async () => {
    companyState.activeCompany = { id: 1, client_capabilities: ['manage_client_administration'] };
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview#time-clock']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
    expect((await screen.findByTestId('staff-time-hub')).textContent).toBe('2:staff:enabled=true:edit=true');
    expect(screen.getByTestId('final-pay-rehearsal-slot').textContent).toBe('1:2');
  });

  it('does not mount EmployeeFinalPayRehearsalPanel when employee route IDs do not match', async () => {
    companyState.activeCompany = { id: 1, client_capabilities: ['manage_client_administration'] };
    // Mismatched employee.id
    apiMocks.get.mockResolvedValueOnce({ data: { ...employee, id: 99, company_id: 1 } });
    const first = render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
    await screen.findByTestId('staff-time-hub');
    expect(screen.queryByTestId('final-pay-rehearsal-slot')).toBeNull();
    first.unmount();

    // Mismatched employee.company_id
    apiMocks.get.mockResolvedValueOnce({ data: { ...employee, id: 2, company_id: 99 } });
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
    await screen.findByTestId('staff-time-hub');
    expect(screen.queryByTestId('final-pay-rehearsal-slot')).toBeNull();
  });

  it('shows the filing status payroll uses with a hint when a sent W-4 is not applied yet', async () => {
    const single = { id: 31, filing_status: 'single', effective_on: '2026-01-01' };
    apiMocks.get.mockResolvedValue({ data: {
      ...employee, filing_status: 'single', current_w4_election: single,
      pending_w4_review: { id: 41, received_on: '2026-12-20' },
    } });
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
    const hint = await screen.findByTestId('tax-filing-pending-w4');
    expect(hint.textContent).toContain('W-4 received');
    expect(hint.textContent).toContain('not yet applied');
    expect(within(hint).getByRole('link', { name: 'Review the W-4' }).getAttribute('href')).toBe('/companies/1/employees/w4-reviews/41');
    expect(screen.getByText('Tax filing').parentElement?.textContent).toContain('Single');
  });

  it('says when an applied W-4 changes the filing status later, and shows no hint otherwise', async () => {
    apiMocks.get.mockResolvedValue({ data: {
      ...employee, filing_status: 'married',
      current_w4_election: { id: 31, filing_status: 'single', effective_on: '2026-01-01' },
      upcoming_w4_election: { id: 32, filing_status: 'married', effective_on: '2027-01-01' },
    } });
    const { unmount } = render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
    expect((await screen.findByTestId('tax-filing-upcoming-w4')).textContent).toMatch(/^Changes to Married Filing Jointly on /);
    expect(screen.queryByTestId('tax-filing-pending-w4')).toBeNull();
    unmount();

    apiMocks.get.mockResolvedValue({ data: { ...employee, current_w4_election: { id: 33, filing_status: 'married', effective_on: '2026-01-01' } } });
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
    expect(await screen.findByText('Tax filing')).toBeTruthy();
    expect(screen.queryByTestId('tax-filing-pending-w4')).toBeNull();
    expect(screen.queryByTestId('tax-filing-upcoming-w4')).toBeNull();
  });

  it('shows direct deposit and its external transfer limitation on the overview', async () => {
    apiMocks.get.mockResolvedValue({ data: { ...employee, payment_delivery_method: 'direct_deposit' } });
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );

    expect(await screen.findByText(/Cornerstone prepares an earnings stub; the bank transfer is handled and confirmed outside the app/)).toBeTruthy();
    expect(screen.getAllByText('Direct deposit').length).toBeGreaterThan(0);
  });

  it.each([
    { tab: 'overview', capabilities: ['manage_client_configuration'], canReview: true, canWrite: true },
    { tab: 'pay-setup', capabilities: [], canReview: false, canWrite: true },
    { tab: 'overview', capabilities: ['manage_client_configuration'], canReview: false, canWrite: false },
  ])('opens the staff Documents tab from $tab with the assigned permissions ($capabilities, writable: $canWrite)', async ({ tab, capabilities, canReview, canWrite }) => {
    const readiness = { total: 1, required: 1, satisfied: 0, ready_for_payroll: false, missing: ['Signed withholding election'] };
    companyState.activeCompany = { id: 1, workspace_can_write: canWrite, client_capabilities: capabilities };
    apiMocks.get.mockResolvedValue({ data: { ...employee, document_readiness: readiness } });
    apiMocks.listDocuments.mockResolvedValue({ data: [{
      id: 50, title: 'Harbor Finch internal form', file_name: 'harbor-finch.txt', category: 'employee_onboarding',
      file_size: 20, visible_to_client: false, uploaded_by_name: 'Harbor Finch Demo Staff',
      created_at: '2026-11-21T02:00:00Z', scan_status: 'pending',
    }] });
    apiMocks.listRequirements.mockResolvedValue({ readiness, data: [{
      id: 17, status: 'missing', label: 'Signed withholding election', required_for_payroll: true,
    }] });
    render(
      <MemoryRouter initialEntries={[`/companies/1/employees/2/${tab}?return_to=%2Fcompanies%2F1%2Femployees%3Fpage%3D2`]}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );

    const card = await screen.findByRole('region', { name: 'Documents needed for payroll' });
    expect(within(card).getByText(/Signed withholding election/)).toBeTruthy();
    const link = within(card).getByRole('link', { name: 'Open documents' });
    expect(link.getAttribute('href')).toBe('/companies/1/employees/2/documents?return_to=%2Fcompanies%2F1%2Femployees%3Fpage%3D2');
    fireEvent.click(link);

    const files = await screen.findByRole('region', { name: 'Saved documents' });
    expect(await within(files).findByText('Harbor Finch internal form')).toBeTruthy();
    expect(within(files).getByText(/Harbor Finch Demo Staff.*Staff only/)).toBeTruthy();
    expect(within(files).getByText('Safety check in progress')).toBeTruthy();
    expect(within(files).getByRole<HTMLButtonElement>('button', { name: 'Download' }).disabled).toBe(true);
    expect(screen.getByRole('link', { name: 'Documents' }).getAttribute('aria-current')).toBe('page');
    expect(Boolean(screen.queryByLabelText('Visible in client portal'))).toBe(canWrite);
    expect(Boolean(screen.queryByRole('option', { name: 'Verified' }))).toBe(canReview);
    expect(Boolean(screen.queryByRole('option', { name: /^Received — review needed$/ }))).toBe(canWrite);
    expect(apiMocks.listDocuments).toHaveBeenCalledWith({ employee_id: 2 });
  });

  it('shows no documents card once the new hire is payroll ready', async () => {
    apiMocks.get.mockResolvedValue({ data: { ...employee, document_readiness: { total: 2, required: 2, satisfied: 2, ready_for_payroll: true, missing: [] } } });
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );

    await screen.findByText('Employment context');
    expect(screen.queryByRole('region', { name: 'Documents needed for payroll' })).toBeNull();
    expect(screen.getByRole('link', { name: 'Documents' })).toBeTruthy();
  });

  it('identifies an unreviewed payment method as a paper check default', async () => {
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );

    expect(await screen.findByText(/No one has chosen a payment method yet/)).toBeTruthy();
    expect(screen.getAllByText('Paper check (default)').length).toBeGreaterThan(0);
    expect(screen.getByText('Set each pay period')).toBeTruthy();
  });

  it('shows direct deposit in pay history instead of an unassigned check', async () => {
    apiMocks.employeePayHistory.mockResolvedValue({ report: {
      summary: {},
      history: [{
        key: 'native:4', record_type: 'native', payroll_item_id: 4, pay_period_id: 5,
        pay_date: '2026-09-19', period_description: 'September payroll',
        source: { system: 'cornerstone', label: 'Cornerstone', locked: true },
        gross_pay: 900, total_deductions: 100, net_pay: 800,
        payment_delivery_method: 'direct_deposit', payment_method_label: 'Direct deposit', check_number: null,
      }],
    } });
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/pay-history']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );

    expect(await screen.findByRole('columnheader', { name: 'Payment' })).toBeTruthy();
    expect(screen.getByRole('cell', { name: /Direct deposit/ })).toBeTruthy();
    const phoneCard = screen.getByRole('group', { name: 'Pay history for Sep 19, 2026' });
    expect(within(phoneCard).getByText('Direct deposit')).toBeTruthy();
    expect(within(phoneCard).getByText('$800.00')).toBeTruthy();
    expect(screen.queryByText('Not assigned')).toBeNull();
    expect(screen.getAllByRole('button', { name: 'View stub for Sep 19, 2026' })[0]).toBeTruthy();
  });

  it('keeps an unconfirmed bank payment open with a way to confirm it, and drops the link once confirmed', async () => {
    const deposit = {
      record_type: 'native', pay_period_id: 5,
      source: { system: 'cornerstone', label: 'Cornerstone', locked: true },
      gross_pay: 900, total_deductions: 100, net_pay: 800,
      payment_delivery_method: 'direct_deposit', check_number: null,
    };
    apiMocks.employeePayHistory.mockResolvedValue({ report: { summary: {}, history: [
      { ...deposit, key: 'native:4', payroll_item_id: 4, pay_date: '2026-09-19', period_description: 'September payroll',
        payment_evidence: { status: 'unissued', label: 'Transfer not confirmed', effective_on: null } },
      { ...deposit, key: 'native:6', payroll_item_id: 6, pay_period_id: 7, pay_date: '2026-08-19', period_description: 'August payroll',
        payment_evidence: { status: 'issued', label: 'Transfer confirmed', effective_on: '2026-08-19' } },
    ] } });
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/pay-history']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );

    const phoneCard = await screen.findByRole('group', { name: 'Pay history for Sep 19, 2026' });
    expect(within(phoneCard).getByText(/Bank payment not confirmed yet/)).toBeTruthy();
    const links = screen.getAllByRole('link', { name: 'Confirm bank payment for Sep 19, 2026' });
    expect(links).toHaveLength(2);
    for (const link of links) expect(link.getAttribute('href')).toContain('/pay-runs/5/checks');
    expect(screen.queryByText(/handled outside the app/)).toBeNull();
    expect(within(screen.getByRole('group', { name: 'Pay history for Aug 19, 2026' })).getByText('Transfer confirmed')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Confirm bank payment for Aug 19, 2026' })).toBeNull();
  });

  it('offers Lost check on a paper paycheck written in Payroll, and never on imported, voided or view-only rows', async () => {
    const paper = {
      record_type: 'native', pay_period_id: 5,
      source: { system: 'cornerstone', label: 'Cornerstone', locked: true },
      gross_pay: 900, total_deductions: 100, net_pay: 800,
      payment_delivery_method: 'paper_check', payment_method_label: 'Paper check', check_number: '30000',
    };
    const history = [
      { ...paper, key: 'native:4', payroll_item_id: 4, pay_date: '2026-12-31', period_description: 'December payroll',
        payment_evidence: { status: 'issued', label: 'Check delivered', effective_on: '2026-12-31' } },
      { ...paper, key: 'native:6', payroll_item_id: 6, pay_period_id: 7, check_number: '29900', pay_date: '2026-12-15', period_description: 'Voided payroll',
        payment_evidence: { status: 'voided', label: 'Voided', effective_on: null } },
      { ...paper, key: 'imported:9', record_type: 'imported', payroll_item_id: null, pay_period_id: null, historical_pay_period_id: 9,
        check_number: '1500', pay_date: '2026-11-30', period_description: 'Imported payroll',
        source: { system: 'quickbooks_online', label: 'QuickBooks', locked: true } },
    ];
    apiMocks.employeePayHistory.mockResolvedValue({ report: { summary: {}, history } });
    const view = render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/pay-history']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );

    const links = await screen.findAllByRole('link', { name: 'Lost check #30000 from Dec 31, 2026' });
    expect(links).toHaveLength(2);
    for (const link of links) {
      const destination = new URL(link.getAttribute('href')!, 'https://payroll.example');
      expect(destination.pathname).toBe('/companies/1/pay-runs/5/checks');
      expect(destination.searchParams.get('check')).toBe('4');
      expect(destination.searchParams.get('lost')).toBe('1');
      expect(destination.searchParams.get('return_to')).toBe('/companies/1/employees/2/pay-history');
    }
    expect(screen.queryByRole('link', { name: /Lost check #29900/ })).toBeNull();
    expect(screen.queryByRole('link', { name: /Lost check #1500/ })).toBeNull();
    view.unmount();

    companyState.activeCompany = { id: 1, workspace_can_write: false };
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/pay-history']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
    expect(await screen.findAllByText('Check #30000')).toHaveLength(2);
    expect(screen.queryByRole('link', { name: /Lost check/ })).toBeNull();
  });

  it('keeps a zero-net loan statement discoverable with an accurate payment label on phone and desktop', async () => {
    apiMocks.employeePayHistory.mockResolvedValue({ report: {
      summary: {},
      history: [{
        key: 'native:4', record_type: 'native', payroll_item_id: 4, pay_period_id: 5,
        pay_date: '2026-10-08', period_description: 'October payroll',
        source: { system: 'cornerstone', label: 'Cornerstone', locked: true },
        hours_worked: 21.37, gross_pay: 197.67, total_deductions: 197.67, net_pay: 0,
        payment_delivery_method: 'paper_check', payment_method_label: '$0 net · earnings statement only', check_number: null,
      }],
    } });
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/pay-history']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
    expect(await screen.findByRole('cell', { name: '$0 net · earnings statement only' })).toBeTruthy();
    const phoneCard = screen.getByRole('group', { name: 'Pay history for Oct 8, 2026' });
    expect(within(phoneCard).getByText('$0 net · earnings statement only')).toBeTruthy();
    expect(screen.getAllByRole('button', { name: 'View stub for Oct 8, 2026' })).toHaveLength(2);
    expect(screen.queryByText('Paper check · not assigned')).toBeNull();
  });

  it('changes year and source filters without losing the selected employee or return context', async () => {
    const native = {
      key: 'native:4', record_type: 'native', payroll_item_id: 4, pay_period_id: 5,
      pay_date: '2026-09-19', period_description: 'Current native payroll',
      source: { system: 'cornerstone', label: 'Cornerstone', locked: true },
      gross_pay: 900, total_deductions: 100, net_pay: 800, check_number: '30000',
    };
    apiMocks.employeePayHistory.mockResolvedValue({ report: { summary: {}, history: [
      native,
      { ...native, key: 'native:6', payroll_item_id: 6, pay_period_id: 7,
        pay_date: '2025-09-19', period_description: 'Prior native payroll' },
      { ...native, key: 'imported:9', record_type: 'imported', payroll_item_id: null,
        pay_period_id: null, historical_pay_period_id: 9, pay_date: '2025-08-19',
        period_description: 'Prior imported payroll', basis_label: 'As imported',
        source: { system: 'quickbooks_online', label: 'QuickBooks', locked: true } },
    ] } });
    const returnTo = '/companies/1/pay-runs/5/work';
    render(<MemoryRouter initialEntries={[`/companies/1/employees/2/pay-history?history_year=2026&history_source=cornerstone&return_to=${encodeURIComponent(returnTo)}`]}>
      <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
    </MemoryRouter>);

    const year = await screen.findByRole('combobox', { name: 'Year' });
    const source = screen.getByRole('combobox', { name: 'Source' });
    expect(year).toHaveProperty('value', '2026');
    expect(source).toHaveProperty('value', 'cornerstone');
    expect(screen.getByRole('group', { name: 'Pay history for Sep 19, 2026' })).toBeTruthy();
    fireEvent.change(year, { target: { value: '2025' } });
    expect(screen.getByRole('group', { name: 'Pay history for Sep 19, 2025' })).toBeTruthy();
    expect(screen.queryByRole('group', { name: 'Pay history for Sep 19, 2026' })).toBeNull();
    expect(source).toHaveProperty('value', 'cornerstone');
    fireEvent.change(source, { target: { value: 'quickbooks' } });
    expect(screen.getByRole('group', { name: 'Pay history for Aug 19, 2025' })).toBeTruthy();
    expect(screen.queryByRole('group', { name: 'Pay history for Sep 19, 2025' })).toBeNull();
    // The imported row says it is as imported, on phone and desktop.
    expect(screen.getAllByText('As imported')).toHaveLength(2);
    expect(year).toHaveProperty('value', '2025');
    const href = screen.getByRole('link', { name: 'Overview' }).getAttribute('href')!;
    const destination = new URL(href, 'https://payroll.example');
    expect(destination.pathname).toBe('/companies/1/employees/2/overview');
    expect(destination.searchParams.get('history_year')).toBe('2025');
    expect(destination.searchParams.get('history_source')).toBe('quickbooks');
    expect(destination.searchParams.get('return_to')).toBe(returnTo);
  });

  it('previews a Cornerstone stub from history and offers no stub for imported history', async () => {
    apiMocks.batchPdf.mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'paystub.pdf' });
    apiMocks.employeePayHistory.mockResolvedValue({ report: { summary: {}, history: [
      {
        key: 'native:4', record_type: 'native', payroll_item_id: 4, pay_period_id: 5,
        pay_date: '2026-09-19', period_description: 'September payroll',
        source: { system: 'cornerstone', label: 'Cornerstone', locked: true },
        gross_pay: 900, total_deductions: 100, net_pay: 800, check_number: null,
      },
      {
        key: 'imported:9', record_type: 'imported', payroll_item_id: null, pay_period_id: null,
        historical_pay_period_id: 9, pay_date: '2025-09-19', period_description: 'Imported payroll',
        source: { system: 'quickbooks_online', label: 'QuickBooks', locked: true },
        gross_pay: 900, total_deductions: 100, net_pay: 800, check_number: null,
      },
    ] } });
    render(<MemoryRouter initialEntries={['/companies/1/employees/2/pay-history']}>
      <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
    </MemoryRouter>);

    fireEvent.click((await screen.findAllByRole('button', { name: 'View stub for Sep 19, 2026' }))[0]);
    await waitFor(() => expect(apiMocks.batchPdf).toHaveBeenCalledWith(5, [4]));
    expect(await screen.findByRole('dialog')).toHaveProperty('textContent', 'Pay stub · Sep 19, 2026');
    expect(screen.queryByRole('button', { name: 'View stub for Sep 19, 2025' })).toBeNull();
  });

  it('combines complete record activity with employment and classification context', async () => {
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/activity']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );

    expect(await screen.findByText('Complete activity history')).toBeTruthy();
    expect(screen.getByText('Employment milestones')).toBeTruthy();
    expect(screen.getByText('Classification history')).toBeTruthy();
    await waitFor(() => expect(apiMocks.recordActivities).toHaveBeenCalledWith('employees', 2, { page: 1, per_page: 20 }, 1));
  });
  it('retains retirement year alongside source-hour filters between employee sections', async () => {
    render(<MemoryRouter initialEntries={['/companies/1/employees/2/pay-setup?retirement_year=2027&hours_source=8&hours_start=2026-09-01&history_year=2026']}><Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes></MemoryRouter>);
    await screen.findByRole('button', { name: 'Record certification' });
    for (const name of ['Hours & payroll', 'Pay setup']) {
      const href = screen.getByRole('link', { name }).getAttribute('href');
      expect(href).toContain('retirement_year=2027');
      expect(href).toContain('hours_source=8');
      expect(href).toContain('hours_start=2026-09-01');
      expect(href).toContain('history_year=2026');
    }
  });

});

describe('EmployeeWorkspace Contact card', () => {
  const withContact = {
    ...employee, email: 'mo.old@example.net', phone: '+16715550100', city: 'Hagatna', state: 'GU', zip: '96910', contact_revision: 'rev-1',
    intake_readiness: { profile_incomplete: true, missing_fields: ['address_line1'] },
  } as unknown as Employee;

  function renderOverview() {
    return render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
  }

  beforeEach(() => {
    vi.clearAllMocks();
    companyState.activeCompany = undefined;
    apiMocks.get.mockResolvedValue({ data: withContact });
    apiMocks.employeePayHistory.mockResolvedValue({ report: { history: [], summary: {} } });
  });
  afterEach(cleanup);

  it('links directly to the missing W-9 checkbox for a contractor', async () => {
    apiMocks.get.mockResolvedValue({ data: { ...withContact, employment_type: 'contractor', w9_on_file: false } });
    renderOverview();
    expect(await screen.findByText('W-9 not on file')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Go to W-9 on file' }).getAttribute('href'))
      .toMatch(/\/companies\/1\/employees\/2\/edit.*#employee-w9-on-file$/);
  });

  it('opens the card from Edit contact details, and an address and email save refreshes intake and the app panel', async () => {
    renderOverview();
    fireEvent.click(await screen.findByRole('button', { name: 'Edit contact details' }));
    expect(document.activeElement).toBe(screen.getByLabelText('Email for Mo Owner'));
    expect(screen.getByText('Profile incomplete')).toBeTruthy();
    const panelReads = apiMocks.appGet.mock.calls.length;

    const saved = { ...withContact, email: 'mo.new@example.net', address_line1: '1 Example St', contact_revision: 'rev-2' };
    apiMocks.update.mockResolvedValueOnce({ data: saved, contact_warnings: [] });
    apiMocks.get.mockResolvedValue({ data: { ...saved, intake_readiness: { profile_incomplete: false, missing_fields: [] } } });
    fireEvent.change(screen.getByLabelText('Email for Mo Owner'), { target: { value: 'mo.new@example.net' } });
    fireEvent.change(screen.getByLabelText('Street address for Mo Owner'), { target: { value: '1 Example St' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save Mo Owner' }));

    await waitFor(() => expect(apiMocks.update).toHaveBeenCalledWith(2, expect.objectContaining({
      email: 'mo.new@example.net', address_line1: '1 Example St', row_revision: 'rev-1', response_view: 'contact',
    }), 1));
    expect(await screen.findByText('mo.new@example.net')).toBeTruthy();
    await waitFor(() => expect(screen.queryByText('Profile incomplete')).toBeNull());
    await waitFor(() => expect(apiMocks.appGet.mock.calls.length).toBeGreaterThan(panelReads));
  });

  it('uses contractor wording for a 1099 contractor and shows the Employee app card, like an employee', async () => {
    apiMocks.get.mockResolvedValue({ data: {
      ...withContact, employment_type: 'contractor', tax_classification: '1099', configuration_review_items: [],
      contact_details_status: { needs_contact_details: false, missing_fields: [], email_issue: 'shared_with_coworker' },
    } });
    renderOverview();
    expect(await screen.findByRole('link', { name: 'Edit contractor' })).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Edit employee' })).toBeNull();
    expect(screen.getByText('Another worker at this company uses this email.')).toBeTruthy();
    expect(screen.queryByText(/Another employee/)).toBeNull();
    // Contractors get the employee app too (Dec 22 2026).
    expect(await screen.findByText('Employee app')).toBeTruthy();
  });

  it('keeps the employee wording and the Employee app card for a W-2 employee', async () => {
    renderOverview();
    expect(await screen.findByRole('link', { name: 'Edit employee' })).toBeTruthy();
    expect(await screen.findByText('Employee app')).toBeTruthy();
  });

  it('shows contact read-only and hides Edit contact details in a read-only workspace', async () => {
    companyState.activeCompany = { id: 1, workspace_can_write: false };
    renderOverview();
    expect(await screen.findByText('mo.old@example.net')).toBeTruthy();
    await screen.findByText(/employee app isn't turned on/);
    expect(screen.queryByRole('button', { name: 'Edit contact details' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Edit contact details' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Edit contact for Mo Owner' })).toBeNull();
  });

  it('shows the W-4 summary panel on Pay setup only when w4_summary_enabled is true', async () => {
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/pay-setup']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
    expect(await screen.findByRole('heading', { name: 'W-4 election history' })).toBeTruthy();
    expect(screen.queryByTestId('w4-summary-panel')).toBeNull();
    cleanup();

    companyState.activeCompany = { id: 1, w4_summary_enabled: true };
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/pay-setup']}>
        <Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<EmployeeWorkspace />} /></Routes>
      </MemoryRouter>,
    );
    expect((await screen.findByTestId('w4-summary-panel')).textContent).toBe('admin:2');
    expect(screen.queryByRole('heading', { name: 'W-4 election history' })).toBeNull();
  });
});
