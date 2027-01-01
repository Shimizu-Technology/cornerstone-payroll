// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { ComponentProps } from 'react';
import type { PayrollItem } from '@/types';
import { PayRunResultsView } from './PayRunResultsView';
import { PayRunEmployeeResults } from './PayRunEmployeeResults';

const review = vi.fn();
const props = {
  companyId: 1, currentPath: '/companies/1/pay-runs/2/work', isCalculated: false, isCommitted: true,
  payPeriod: { id: 2, status: 'committed', cycle: 'regular', can_issue_corrective_paycheck: true },
  employeeLookup: new Map(), payrollItems: [{ id: 4 }], sortPayrollItems: [{ id: 4, employee_id: 7, employee_name: 'Maya Manual', employment_type: 'hourly', hours_worked: 40, overtime_hours: 2, gross_pay: 1075, total_deductions: 100, net_pay: 975, check_number: '123' }],
  registerTotals: { hours: 42, gross: 1075, deductions: 100, net: 975 }, payrollItemDisplayedHours: () => 42,
  setReviewingItem: review, setEditingItem: vi.fn(), setCorrectingItem: vi.fn(), setReplacingItem: vi.fn(),
  filters: <input aria-label="Search employees" />, fullDetail: <table><thead><tr><th>FIT</th></tr></thead></table>,
} as unknown as ComponentProps<typeof PayRunResultsView>;
beforeEach(() => { localStorage.clear(); review.mockClear(); });
afterEach(cleanup);
const setup = (): ReturnType<typeof render> => render(<MemoryRouter><PayRunResultsView {...props} /></MemoryRouter>);
it('defaults to employee and net together, opens the existing review and retains guarded corrections', async (): Promise<void> => {
  const user = userEvent.setup(); setup();
  expect(screen.queryByRole('columnheader', { name: 'FIT' })).toBeNull();
  expect(screen.getByRole('columnheader', { name: 'Employee' })).toBeTruthy();
  const row = screen.getByRole('row', { name: /Maya Manual/ });
  expect(within(row).getByText('$975.00')).toBeTruthy();
  await user.click(within(row).getByRole('button', { name: 'Details: open payroll item' }));
  expect(review).toHaveBeenCalledWith(props.sortPayrollItems[0]);
  // Correct is on the row itself, not behind the menu, and a line above says to look for it.
  const correct = within(row).getByRole('button', { name: 'Correct Maya Manual’s pay' });
  expect(correct.closest('details')).toBeNull();
  await user.click(correct);
  expect(props.setCorrectingItem).toHaveBeenCalledWith(props.sortPayrollItems[0]);
  expect(screen.getByText(/Someone paid the wrong amount\? Find them here and choose/)).toBeTruthy();
  expect(within(row).getByText('Replace check').closest('details')).toBeTruthy();
});

it.each([
  { baseSalary: true, regular: 0, source: null, expected: 'Salary' },
  { baseSalary: undefined, regular: 0, source: null, expected: 'Salary' },
  { baseSalary: false, regular: 0, source: null, expected: '—' },
  { baseSalary: true, regular: 0, source: 'schedule' as const, expected: '0.00' },
  { baseSalary: false, regular: 0, source: 'schedule' as const, expected: '0.00' },
  { baseSalary: true, regular: 8, source: null, expected: '8.00' },
])('preserves salary hours meaning on desktop and phone ($baseSalary / $regular / $source)', ({ baseSalary, regular, source, expected }): void => {
  const item: PayrollItem = { ...props.sortPayrollItems[0], employment_type: 'salary', hours_worked: regular, overtime_hours: 0, timekeeping_source: source };
  render(<MemoryRouter><PayRunResultsView {...props} payPeriod={{ ...props.payPeriod, ...(baseSalary === undefined ? {} : { includes_base_salary: baseSalary }) }} sortPayrollItems={[item]} payrollItemDisplayedHours={() => regular} /></MemoryRouter>);
  const row = screen.getByRole('row', { name: /Maya Manual/ });
  const desktopHours = within(row).getAllByRole('cell')[1];
  const phone = screen.getByRole('region', { name: 'Payroll result for Maya Manual' });
  const phoneHours = within(phone).getByText('Hours').nextElementSibling!;
  expect(desktopHours.textContent).toBe(expected);
  expect(phoneHours.textContent).toBe(expected);
  expect(screen.getByRole('row', { name: /Totals \(1\)/ }).textContent).toContain('42.00');
  if (expected === 'Salary') for (const cell of [desktopHours, phoneHours]) {
    const label = within(cell as HTMLElement).getByText('Salary');
    expect(label.className).toContain('text-neutral-600');
    expect(label.className).not.toContain('warning');
  }
});
it('reveals full tax columns using the keyboard and persists the preference', async (): Promise<void> => {
  const user = userEvent.setup(); const view = setup();
  const toggle = screen.getByRole('checkbox', { name: 'Show tax detail' }); toggle.focus();
  await user.keyboard(' ');
  expect(screen.getByRole('columnheader', { name: 'FIT' })).toBeTruthy();
  view.unmount(); setup();
  expect((screen.getByRole('checkbox', { name: 'Show tax detail' }) as HTMLInputElement).checked).toBe(true);
  expect(screen.getByRole('columnheader', { name: 'FIT' })).toBeTruthy();
});
it('retains every combined flag and the contractor correction guards', (): void => {
  const item: PayrollItem = { ...props.sortPayrollItems[0], voided: true, correction_pay_basis_hold: { reason: 'Fixture source hold' }, withholding_tax_override: 0, employment_type: 'contractor', wage_rate_hours: [{ employee_wage_rate_id: 1, label: 'Base', rate: 25, regular_hours: 1, overtime_hours: 0, holiday_hours: 0, pto_hours: 0 }, { employee_wage_rate_id: 2, label: 'Other', rate: 30, regular_hours: 2, overtime_hours: 0, holiday_hours: 0, pto_hours: 0 }] };
  render(<MemoryRouter><PayRunResultsView {...props} sortPayrollItems={[item]} /></MemoryRouter>);
  const row = screen.getByRole('row', { name: /Maya Manual/ });
  for (const label of ['Voided', 'Pay setup held', 'Guam income tax override', '1099', 'Multiple rates']) expect(row.textContent).toContain(label);
  expect(within(row).queryByText('Correct', { exact: true })).toBeNull();
  expect(within(row).queryByText('Replace check', { exact: true })).toBeNull();
});

it.each([
  { employmentType: 'hourly', regular: 16, overtime: 2, displayed: 18, split: true },
  { employmentType: 'hourly', regular: 16, overtime: 2, displayed: 20, split: false },
  { employmentType: 'salary', regular: 16, overtime: 0, displayed: 0, split: false },
  { employmentType: 'salary', regular: 16, overtime: 0, displayed: 16, split: false },
  { employmentType: 'salary', regular: 80, overtime: 5, displayed: 85, split: true },
  { employmentType: 'contractor', regular: 16, overtime: 0, displayed: 0, split: false },
  { employmentType: 'contractor', regular: 0, overtime: 0, displayed: 0, split: false },
  { employmentType: 'contractor', regular: 74.6, overtime: 1.2, displayed: 75.8, split: false },
])('keeps desktop and phone hours consistent for $employmentType ($regular + $overtime → $displayed)', ({ employmentType, regular, overtime, displayed, split }): void => {
  const item: PayrollItem = { ...props.sortPayrollItems[0], employment_type: employmentType as PayrollItem['employment_type'],
    contractor_pay_type: employmentType === 'contractor' ? displayed ? 'hourly' : 'flat_fee' : undefined,
    hours_worked: regular, overtime_hours: overtime };
  render(<MemoryRouter><PayRunResultsView {...props} sortPayrollItems={[item]} payrollItemDisplayedHours={() => displayed} /></MemoryRouter>);
  const row = screen.getByRole('row', { name: /Maya Manual/ });
  const desktopHours = within(row).getAllByRole('cell')[1];
  const phone = screen.getByRole('region', { name: 'Payroll result for Maya Manual' });
  const phoneHours = within(phone).getByText('Hours').nextElementSibling!;
  const expectedSplit = `${regular.toFixed(2)} reg + ${overtime.toFixed(2)} OT`;
  for (const hours of [desktopHours, phoneHours]) {
    expect(hours.textContent).toContain(item.contractor_pay_type === 'flat_fee' ? '—' : displayed.toFixed(2));
    expect(within(hours as HTMLElement).queryByText(expectedSplit) !== null).toBe(split);
  }
  // Display rules must not change the saved register totals.
  expect(screen.getByRole('row', { name: /Totals \(1\)/ }).textContent).toContain('42.00');
});

it('flags a new hire whose documents still block approval', (): void => {
  render(<MemoryRouter><PayRunResultsView {...props} payPeriod={{ ...props.payPeriod, status: 'calculated', new_hire_document_gaps: [{ employee_id: 7, employee_name: 'Maya Manual', missing: ['Identity and work authorization', 'Signed withholding election'] }] }} /></MemoryRouter>);
  const documentsHref = '/companies/1/employees/7/documents?return_to=%2Fcompanies%2F1%2Fpay-runs%2F2%2Fwork';
  const name = '2 documents needed for Maya Manual: open documents';
  expect(within(screen.getByRole('row', { name: /Maya Manual/ })).getByRole('link', { name }).getAttribute('href')).toBe(documentsHref);
  expect(within(screen.getByRole('region', { name: 'Payroll result for Maya Manual' })).getByRole('link', { name }).getAttribute('href')).toBe(documentsHref);
});

it.each(['hourly', 'multi-rate', 'contractor', 'salary'] as const)('shows holiday and PTO on both layouts for %s', kind => {
  const item: PayrollItem = { ...props.sortPayrollItems[0], employment_type: kind === 'multi-rate' ? 'hourly' : kind,
    contractor_pay_type: kind === 'contractor' ? 'hourly' : undefined,
    hours_worked: kind === 'salary' ? 0 : 80, overtime_hours: kind === 'salary' ? 0 : 6, holiday_hours: 84, pto_hours: 4 };
  if (kind === 'multi-rate') item.wage_rate_hours = [
    { employee_wage_rate_id: 2, label: 'Counter', rate: 15, regular_hours: 40, overtime_hours: 6, holiday_hours: 84, pto_hours: 0 },
    { employee_wage_rate_id: 3, label: 'Kitchen', rate: 20, regular_hours: 40, overtime_hours: 0, holiday_hours: 0, pto_hours: 4 },
  ];
  const displayed = kind === 'salary' ? 88 : 174;
  render(<MemoryRouter><PayRunResultsView {...props} sortPayrollItems={[item]} payrollItemDisplayedHours={() => displayed} /></MemoryRouter>);
  const desktop = within(screen.getByRole('row', { name: /Maya Manual/ })).getAllByRole('cell')[1];
  const phone = within(screen.getByRole('region', { name: 'Payroll result for Maya Manual' })).getByText('Hours').nextElementSibling!;
  for (const cell of [desktop, phone]) {
    expect(cell.textContent).toContain(displayed.toFixed(2));
    expect(cell.textContent).toContain('+84 holiday');
    expect(cell.textContent).toContain('+4 PTO');
  }
});

const employeeResultsProps = {
  ...props, isDraft: false, departmentFilter: 'all', departmentOptions: [], employeeTypeFilter: 'all',
  employmentGroupKey: (value: string) => value, employmentGroupLabel: () => 'Employees', employmentGroupTone: () => ({ row: '', text: '' }),
  payrollItemNameParts: () => ({ firstName: 'Maya', lastName: 'Manual' }),
  registerPayrollFieldTotals: new Map(), resultsSortBy: 'employee', resultsSortDirection: 'asc',
  searchTerm: '', visiblePayrollFields: [],
} as unknown as ComponentProps<typeof PayRunEmployeeResults>;

it('shows a dash without leave in summary and both tax-detail layouts for flat fees', async () => {
  const user = userEvent.setup();
  const item: PayrollItem = { ...props.sortPayrollItems[0], employment_type: 'contractor', holiday_hours: 8, pto_hours: 4 };
  const employeeLookup = new Map([[item.employee_id, { contractor_pay_type: 'flat_fee' as const }]]);
  render(<MemoryRouter><PayRunEmployeeResults {...employeeResultsProps}
    employeeLookup={employeeLookup as typeof employeeResultsProps.employeeLookup}
    payrollItems={[item]} sortPayrollItems={[item]} payrollItemDisplayedHours={() => 0} /></MemoryRouter>);
  const phoneHours = () => within(screen.getByRole('region', { name: 'Payroll result for Maya Manual' })).getByText('Hours').nextElementSibling!;

  expect(phoneHours().textContent).toBe('—');
  expect(within(screen.getByRole('row', { name: /Maya Manual/ })).getAllByRole('cell')[1].textContent).toBe('—');
  await user.click(screen.getByRole('checkbox', { name: 'Show tax detail' }));

  expect(phoneHours().textContent).toBe('—');
  expect(within(screen.getByRole('row', { name: /Manual Maya/ })).getAllByRole('cell')[2].textContent).toBe('—');
});

it('only shows nonzero leave in a phone tax-detail rate breakdown with string hours', () => {
  localStorage.setItem('payroll.results.tax-detail', 'true');
  const rate = { label: 'Counter', rate: 15, regular_hours: 40, overtime_hours: 2,
    source_bucket_key: 'captured', holiday_hours: '0.00', pto_hours: '4.00' } as unknown as NonNullable<PayrollItem['wage_rate_hours']>[number];
  const item: PayrollItem = { ...props.sortPayrollItems[0], wage_rate_hours: [rate] };
  render(<MemoryRouter><PayRunEmployeeResults {...employeeResultsProps} payrollItems={[item]} sortPayrollItems={[item]} /></MemoryRouter>);
  expect(within(screen.getByRole('region', { name: 'Payroll result for Maya Manual' })).getByText('Counter · $15.00/hr · 40 REG / 2 OT +4 PTO')).toBeTruthy();
});

const limitCutItem = (): PayrollItem => ({ ...props.sortPayrollItems[0], retirement_rule_snapshot: { remaining_after: '0.0', yearly_limit_cut: ['traditional'], requested: { traditional: '1000.0', roth: '0.0' }, applied: { traditional: '500.0', roth: '0.0' } } });

it('flags a contribution the yearly limit cut in the summary before approval, and not after commit', () => {
  const item = limitCutItem();
  const { unmount } = render(<MemoryRouter><PayRunResultsView {...props} isCommitted={false} isCalculated payPeriod={{ ...props.payPeriod, status: 'calculated' }} sortPayrollItems={[item]} /></MemoryRouter>);
  expect(within(screen.getByRole('region', { name: 'Payroll result for Maya Manual' })).getByText(/401\(k\) cut to \$500\.00 by the yearly limit/)).toBeTruthy();
  unmount();

  render(<MemoryRouter><PayRunResultsView {...props} sortPayrollItems={[item]} /></MemoryRouter>);
  expect(screen.queryByText(/by the yearly limit/)).toBeNull();
});

it('shows a contribution the yearly limit cut in tax detail before approval, and not after commit', () => {
  localStorage.setItem('payroll.results.tax-detail', 'true');
  const item = limitCutItem();
  const { unmount } = render(<MemoryRouter><PayRunEmployeeResults {...employeeResultsProps} isCommitted={false} payrollItems={[item]} sortPayrollItems={[item]} /></MemoryRouter>);
  expect(within(screen.getByRole('region', { name: 'Payroll result for Maya Manual' })).getByText('401(k) cut to $500.00 by the yearly limit (asked $1,000.00)')).toBeTruthy();
  expect(within(screen.getByRole('row', { name: /Maya Manual/ })).getByText('401(k) cut to $500.00 by the yearly limit')).toBeTruthy();
  unmount();

  render(<MemoryRouter><PayRunEmployeeResults {...employeeResultsProps} payrollItems={[item]} sortPayrollItems={[item]} /></MemoryRouter>);
  expect(screen.queryByText(/by the yearly limit/)).toBeNull();
});

it.each([
  ['voided', { voided: true }],
  ['reversed', { payroll_included: false }],
] as const)('offers no Correct for a %s paycheck in the summary or in tax detail', (_label, state) => {
  const item: PayrollItem = { ...props.sortPayrollItems[0], ...state };
  const { unmount } = render(<MemoryRouter><PayRunResultsView {...props} sortPayrollItems={[item]} /></MemoryRouter>);
  expect(within(screen.getByRole('row', { name: /Maya Manual/ })).queryByText('Correct', { exact: true })).toBeNull();
  expect(screen.queryByText(/Someone paid the wrong amount/)).toBeNull();
  unmount();

  localStorage.setItem('payroll.results.tax-detail', 'true');
  render(<MemoryRouter><PayRunEmployeeResults {...employeeResultsProps} payrollItems={[item]} sortPayrollItems={[item]} /></MemoryRouter>);
  expect(screen.queryByRole('button', { name: /^Correct/ })).toBeNull();
  expect(within(screen.getByRole('region', { name: 'Payroll result for Maya Manual' })).queryByText('Correct', { exact: true })).toBeNull();
});
