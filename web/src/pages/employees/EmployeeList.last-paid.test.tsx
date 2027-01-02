// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { EmployeeList } from './EmployeeList';

const api = vi.hoisted(() => ({ staff: vi.fn(), client: vi.fn() }));
const auth = vi.hoisted(() => ({ value: {} as Record<string, unknown> }));
const company = vi.hoisted(() => ({ value: {} as Record<string, unknown> }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth.value }));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: 7, activeOrganizationName: 'Tasa Bookkeeping', activeCompany: company.value }),
}));
vi.mock('@/services/api', () => {
  const departments = { list: async () => ({ data: [] }) };
  return {
    default: {}, apiClient: { get: async () => ({ data: [], meta: { total_count: 0 } }) },
    employeesApi: { list: api.staff }, clientEmployeesApi: { list: api.client }, departmentsApi: departments, clientDepartmentsApi: departments,
  };
});
vi.mock('@/services/onboarding-requests', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/onboarding-requests')>()),
  loadOnboardingPermissions: vi.fn(async () => null),
}));
vi.mock('@/components/employees/EmployeeIntakeSettingsPanel', () => ({ EmployeeIntakeSettingsPanel: () => null }));
vi.mock('@/components/employees/EmployeeOrganizationPanel', () => ({ EmployeeOrganizationPanel: () => null }));
vi.mock('@/components/employees/EmployeeBulkImportModal', () => ({ EmployeeBulkImportModal: () => null }));

const person = (id: number, firstName: string, lastPaidOn: string | null) => ({
  id, first_name: firstName, last_name: 'Example', employment_type: 'hourly', pay_rate: 20, status: 'active',
  payment_delivery_method: 'paper_check', last_paid_on: lastPaidOn,
});
const paid = person(2, 'Ana', '2026-12-31');
const quiet = person(3, 'Ben', '2026-10-01');
const never = person(4, 'Cy', null);

async function list(params: { not_paid_recently?: boolean; search?: string }) {
  const data = params.search ? [] : params.not_paid_recently ? [quiet, never] : [paid, quiet, never];
  return { data, meta: { current_page: 1, total_pages: 1, total_count: data.length, per_page: 500, not_paid_recently_count: 2 } };
}

function Address() {
  const location = useLocation();
  return <output aria-label="Address">{location.pathname}{location.search}{location.hash}</output>;
}
const address = () => screen.getByLabelText('Address').textContent ?? '';

function open(search = '') {
  return render(<MemoryRouter initialEntries={[`/companies/7/employees${search}`]}><EmployeeList /><Address /></MemoryRouter>);
}

function asStaff(capabilities = ['manage_client_configuration']) {
  auth.value = { user: { id: 1, company_id: 7, role: 'admin' }, isLoading: false, isClient: false, isClientViewer: false, hasCapability: () => false };
  company.value = { id: 7, active: true, payroll_environment: 'live', client_capabilities: capabilities };
}
function asClient(mode: string, viewer = false) {
  auth.value = { user: { id: 1, company_id: 7, role: 'client' }, isLoading: false, isClient: true, isClientViewer: viewer, hasCapability: () => false };
  company.value = { id: 7, active: true, payroll_environment: 'live', client_capabilities: [], employee_lifecycle_mode: mode };
}

describe('Employee list last paid', () => {
  beforeEach(() => { api.staff.mockImplementation(list); api.client.mockImplementation(list); });
  afterEach(() => { cleanup(); vi.clearAllMocks(); });

  it.each([['staff', () => asStaff()], ['client', () => asClient('approval_first')]])('shows when each person was last paid on the %s list', async (who, sign) => {
    sign();
    open();
    // Once on the phone card, once in the table.
    expect(await screen.findByText('Last paid Dec 31, 2026')).toBeTruthy();
    expect(screen.getAllByText('Dec 31, 2026')).toHaveLength(1);
    expect(screen.getAllByText('Not paid yet')).toHaveLength(2);
    expect(api[who as 'staff' | 'client']).toHaveBeenLastCalledWith(expect.objectContaining({ include_last_paid: true }));
    expect(screen.queryByText('These people may have left')).toBeNull();
  });

  it.each([['staff', () => asStaff()], ['client', () => asClient('approval_first')], ['view-only client', () => asClient('approval_first', true)]])('says Payday for a day that hasn’t come yet on the %s list', async (_, sign) => {
    sign();
    const ahead = { data: [person(5, 'Dee', '2999-01-04')], meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 500, not_paid_recently_count: 0 } };
    api.staff.mockResolvedValue(ahead);
    api.client.mockResolvedValue(ahead);
    open();
    const cell = await screen.findByText('Jan 4, 2999');
    expect(screen.getByText('Payday Jan 4, 2999', { selector: 'p' })).toBeTruthy();
    expect(cell.parentElement!.textContent).toBe('Payday Jan 4, 2999');
  });

  it('filters to people not paid in 60 days with the count, and back, one chip at a time', async () => {
    asStaff();
    open('?status=terminated&page=2');
    const chips = await screen.findByRole('group', { name: 'People to show' });
    const chip = await within(chips).findByRole('button', { name: /^Not paid in 60 days ?2$/ });
    expect(chip.getAttribute('aria-pressed')).toBe('false');
    fireEvent.click(chip);

    expect(await screen.findByText('These people may have left')).toBeTruthy();
    expect(chip.getAttribute('aria-pressed')).toBe('true');
    expect(within(chips).getByRole('button', { name: 'Workers' }).getAttribute('aria-pressed')).toBe('false');
    expect(address()).toBe('/companies/7/employees?not_paid_recently=true');
    expect((screen.getByLabelText('Employee status') as HTMLSelectElement).value).toBe('active');
    expect(api.staff).toHaveBeenLastCalledWith(expect.objectContaining({ not_paid_recently: true, page: 1 }));

    fireEvent.change(screen.getByLabelText('Employee status'), { target: { value: 'terminated' } });
    await waitFor(() => expect(address()).toBe('/companies/7/employees?status=terminated'));
    fireEvent.click(chip);
    fireEvent.click(within(chips).getByRole('button', { name: 'Workers' }));
    await waitFor(() => expect(address()).toBe('/companies/7/employees'));
    await waitFor(() => expect(screen.queryByText('These people may have left')).toBeNull());
  });

  it('opens a person where staff end employment, and returns to the filtered list', async () => {
    asStaff();
    open('?not_paid_recently=true');
    expect((await screen.findByText(/If someone left, open them and choose/)).textContent).toContain('Terminate');
    fireEvent.click(screen.getAllByRole('button', { name: 'Ben Example' })[0]);
    expect(address()).toBe(`/companies/7/employees/3/edit?return_to=${encodeURIComponent('/companies/7/employees?not_paid_recently=true')}#employee-status`);
  });

  it('tells staff who cannot end employment who can, and opens the person’s page', async () => {
    asStaff([]);
    open('?not_paid_recently=true');
    expect((await screen.findByText(/Your login can’t end someone’s employment/)).textContent).toContain('a manager or admin can');
    fireEvent.click(screen.getAllByRole('button', { name: 'Ben Example' })[0]);
    expect(address()).toContain('/companies/7/employees/3/overview');
  });

  it.each([
    ['client_managed', false, 'choose Terminate'],
    ['approval_first', false, 'choose Someone left. Tasa Bookkeeping takes them off payroll'],
    ['client_managed', true, 'a manager at your company can end their employment'],
    ['approval_first', true, 'a manager at your company can tell Tasa Bookkeeping'],
  ])('gives a client the step their page has (%s, view only: %s)', async (mode, viewer, words) => {
    asClient(mode, viewer);
    open('?not_paid_recently=true');
    const help = (await screen.findByText('These people may have left')).closest('[role="status"]');
    expect(help?.textContent).toContain(words);
    fireEvent.click(screen.getAllByRole('button', { name: 'Ben Example' })[0]);
    expect(address()).toContain('/companies/7/employees/3/overview');
  });

  it('says there is no one to check when the list is empty, unless another filter narrowed it', async () => {
    asClient('approval_first');
    api.client.mockResolvedValue({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 500, not_paid_recently_count: 0 } });
    open('?not_paid_recently=true');
    expect(await screen.findByText('No one to check')).toBeTruthy();
    expect(screen.queryByText('These people may have left')).toBeNull();
    cleanup();
    open('?not_paid_recently=true&search=zed');
    expect(await screen.findByText('Try adjusting your filters.')).toBeTruthy();
    expect(screen.queryByText('No one to check')).toBeNull();
  });

  it('sorts by last paid', async () => {
    asStaff();
    open();
    fireEvent.click(await screen.findByRole('button', { name: 'Last paid' }));
    await waitFor(() => expect(api.staff).toHaveBeenLastCalledWith(expect.objectContaining({ sort_by: 'last_paid', sort_direction: 'asc' })));
  });
});
