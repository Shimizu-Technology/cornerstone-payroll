// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor, within } from '@testing-library/react';
import type { ReactElement } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { webcrypto } from 'node:crypto';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { SubmissionForm } from './SubmissionForm';
import { loadAllEmployees, type ChangeRow, type PeriodDetail, type PickerEmployee, type SubmissionRevision } from '@/services/payrollSubmissions';

const mocks = vi.hoisted(() => ({ submit: vi.fn(), employees: vi.fn(), downloadTemplate: vi.fn(), checkHoursReport: vi.fn(), loans: vi.fn() }));
vi.mock('@/hooks/useClientViewOnly', () => ({ useClientViewOnly: () => false }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeOrganizationName: 'Tasa Bookkeeping' }) }));
vi.mock('@/services/payrollSubmissions', async original => ({
  ...await original<typeof import('@/services/payrollSubmissions')>(), clientPayrollSubmissionsApi: mocks,
}));

const hourly = (id: number, name: string, amount: string): PickerEmployee => ({ id, name, hourly: true, pay_now: { amount, unit: 'hourly', per: 'hour' } });
const people: PickerEmployee[] = [
  hourly(1, 'Avery Sample', '15.00'), hourly(2, 'Blake Sample', '16.00'),
  { id: 3, name: 'Casey Salary', hourly: false, pay_now: { amount: '50000.00', unit: 'salary', per: 'year' } },
  { id: 4, name: 'Owner Sample', hourly: false, variable_salary: true, pay_now: null },
];
const period = { ref: '9', start_date: '2026-12-14', end_date: '2026-12-27', submissions: [] } as unknown as PeriodDetail;
const sent = (changes: ChangeRow[]) => ({ id: 1, revision: 1, current: true, superseded: false, submitted_at: '2026-12-28T00:00:00Z', no_changes: false, workbook_choice: 'none', changes,
  documents: [{ role: 'revel_payroll', file_size: 1, file_name: 'revel.pdf', document: { id: 1 } }] }) as unknown as SubmissionRevision;

const render = (ui: ReactElement) => rtlRender(ui, { wrapper: FeedbackProvider });
beforeEach(() => {
  vi.stubGlobal('crypto', webcrypto); vi.clearAllMocks();
  mocks.employees.mockResolvedValue(people); mocks.loans.mockResolvedValue([]);
  mocks.submit.mockResolvedValue({ data: period, outcome: 'created' });
  mocks.checkHoursReport.mockResolvedValue({ data: { start_date: null, end_date: null, matches: null } });
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

const raisesList = () => screen.getByRole('list', { name: 'Raises' });
const line = (at: number) => within(within(raisesList()).getAllByRole('listitem')[at]);
const send = () => fireEvent.click(screen.getByRole('button', { name: /^Send (to Tasa|update)/ }));
const sentChanges = (): ChangeRow[] => JSON.parse(String((mocks.submit.mock.calls[0][1] as FormData).get('changes')));
const pick = (at: number, id: number, pay: string) => {
  fireEvent.change(line(at).getByLabelText('Person'), { target: { value: String(id) } });
  fireEvent.change(line(at).getByLabelText(/^New /), { target: { value: pay } });
};

async function openList() {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('Revel hours report (PDF)'), { target: { files: [new File(['%PDF'], 'revel.pdf', { type: 'application/pdf' })] } });
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByRole('button', { name: 'Add a raise' }));
  await waitFor(() => expect(line(0).getByRole('option', { name: 'Avery Sample' })).toBeTruthy());
}

it('sends several raises from one list, all starting the first day of the period unless one has its own date', async () => {
  await openList();
  expect(line(0).queryByRole('option', { name: 'Owner Sample' })).toBeNull();
  pick(0, 1, '$17.50');
  expect(line(0).getByText('$15.00 an hour')).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Add another person' }));
  expect(document.activeElement).toBe(line(1).getByLabelText('Person'));
  pick(1, 3, '52,000');
  expect(line(1).getByLabelText('New yearly pay ($)')).toBeTruthy();
  fireEvent.click(line(1).getByRole('button', { name: 'Different start date for Casey Salary' }));
  fireEvent.change(line(1).getByLabelText('Start date for Casey Salary'), { target: { value: '2026-12-21' } });
  // A line left empty isn't sent and doesn't stop the send.
  fireEvent.click(screen.getByRole('button', { name: 'Add another person' }));
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges()).toEqual([
    { kind: 'wage_change', employee_id: 1, new_wage: '17.50', wage_unit: 'hourly', wage_per: 'hour', effective_date: '2026-12-14' },
    { kind: 'wage_change', employee_id: 3, new_wage: '52000', wage_unit: 'salary', wage_per: 'year', effective_date: '2026-12-21' },
  ]);
});

it('moves everyone when the shared start date changes, except a person with their own date', async () => {
  await openList();
  pick(0, 1, '17');
  fireEvent.click(screen.getByRole('button', { name: 'Add another person' }));
  pick(1, 2, '18');
  fireEvent.click(line(1).getByRole('button', { name: 'Different start date for Blake Sample' }));
  fireEvent.change(line(1).getByLabelText('Start date for Blake Sample'), { target: { value: '2026-12-25' } });
  fireEvent.change(screen.getByLabelText('Raises start on'), { target: { value: '2026-12-20' } });
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges().map(row => row.effective_date)).toEqual(['2026-12-20', '2026-12-25']);
});

it('refuses the same person twice, no amount and the same pay beside each person', async () => {
  await openList();
  pick(0, 1, '15');
  fireEvent.click(screen.getByRole('button', { name: 'Add another person' }));
  pick(1, 2, '');
  fireEvent.click(screen.getByRole('button', { name: 'Add another person' }));
  pick(2, 1, '18');
  send();
  expect(line(0).getByRole('alert').textContent).toContain('That’s what Avery Sample is paid now');
  expect(line(1).getByRole('alert').textContent).toContain('Enter Blake Sample’s new pay as a number');
  expect(line(2).getByRole('alert').textContent).toContain('already on the raises list');
  expect(mocks.submit).not.toHaveBeenCalled();
});

it('warns about a lower amount and still sends it', async () => {
  await openList();
  pick(0, 1, '12');
  expect(line(0).getByRole('status').textContent).toContain('less than Avery Sample is paid now');
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
});

it('puts a server refusal beside the person it is about, past the entries sent before it', async () => {
  mocks.submit.mockRejectedValueOnce({ message: 'Check', data: { details: { 'changes.2': ['Blake Sample is already set to change.'] } } });
  await openList();
  pick(0, 1, '17');
  fireEvent.click(screen.getByRole('button', { name: 'Add another person' }));
  pick(1, 2, '18');
  send();
  await waitFor(() => expect(line(1).getByRole('alert').textContent).toBe('Blake Sample is already set to change.'));
  expect(line(0).queryByRole('alert')).toBeNull();
});

it('sends an earlier raise again as it was, even once that is what they are paid', async () => {
  const raise: ChangeRow = { kind: 'wage_change', employee_id: 1, employee_name: 'Avery Sample', label: 'Raise', new_wage: '15.00', wage_unit: 'hourly' };
  render(<SubmissionForm period={period} current={sent([raise])} onSent={vi.fn()} />);
  await waitFor(() => expect(line(0).getByText('$15.00 an hour')).toBeTruthy());
  expect(screen.getByLabelText('Raises start on')).toHaveProperty('value', '2026-12-14');
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges()).toEqual([{ kind: 'wage_change', employee_id: 1, new_wage: '15.00', wage_unit: 'hourly' }]);
});

const yearly: ChangeRow = { kind: 'wage_change', employee_id: 5, employee_name: 'Jordan Sample', label: 'Raise', new_wage: '50000.00', wage_unit: 'salary', wage_per: 'year', effective_date: '2026-12-14' };
const nowPerPayday: PickerEmployee = { id: 5, name: 'Jordan Sample', hourly: false, pay_now: { amount: '1900.00', unit: 'salary', per: 'payday' } };
const otherBasis = 'This raise is a yearly amount, and Jordan Sample is now paid a set amount each payday. To change it, remove this line and add Jordan Sample again with the new pay.';

it('never turns a yearly amount into one each payday when it is edited', async () => {
  mocks.employees.mockResolvedValue([...people, nowPerPayday]);
  render(<SubmissionForm period={period} current={sent([yearly])} onSent={vi.fn()} />);
  await waitFor(() => expect(line(0).getByText('$1,900.00 each payday')).toBeTruthy());
  fireEvent.change(line(0).getByLabelText('New yearly pay ($)'), { target: { value: '51000' } });
  expect(line(0).getByLabelText(/^New /).closest('div')?.textContent).toContain('New yearly pay ($)');
  expect(line(0).getByRole('status').textContent).toBe(otherBasis);
  send();
  expect(line(0).getByRole('alert').textContent).toBe(otherBasis);
  expect(mocks.submit).not.toHaveBeenCalled();

  // Choosing somebody else and coming back doesn't keep the amount either.
  fireEvent.change(line(0).getByLabelText('Person'), { target: { value: '1' } });
  expect(line(0).getByLabelText('New hourly pay ($)')).toHaveProperty('value', '');

  // Taken off and added again, the new pay is entered for a payday.
  fireEvent.click(line(0).getByRole('button', { name: /^Remove the raise/ }));
  fireEvent.click(screen.getByRole('button', { name: 'Add a raise' }));
  pick(0, 5, '2000');
  expect(line(0).getByLabelText('New pay each payday ($)')).toBeTruthy();
  expect(line(0).queryByRole('status')).toBeNull();
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges()).toEqual([{ kind: 'wage_change', employee_id: 5, new_wage: '2000', wage_unit: 'salary', wage_per: 'payday', effective_date: '2026-12-14' }]);
});

it('still sends a raise nobody touched as it was, for staff to look at', async () => {
  mocks.employees.mockResolvedValue([...people, nowPerPayday]);
  render(<SubmissionForm period={period} current={sent([yearly])} onSent={vi.fn()} />);
  await waitFor(() => expect(line(0).getByRole('status').textContent).toBe(otherBasis));
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges()).toEqual([expect.objectContaining({ employee_id: 5, new_wage: '50000.00', wage_unit: 'salary', wage_per: 'year' })]);
});

it('will not drop a filled-in raise when the answer is No', async () => {
  await openList();
  pick(0, 1, '17');
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  send();
  expect(document.querySelector('[data-field-error]')?.textContent).toContain('the raises list has someone on it');
  expect(mocks.submit).not.toHaveBeenCalled();
});

it('keeps "no pay shown" apart from "pay set each payday"', async () => {
  const page = { data: [
    { id: 1, first_name: 'Avery', last_name: 'Sample' },
    { id: 4, first_name: 'Owner', last_name: 'Sample', raise_pay_now: null },
  ], meta: { total_pages: 1 } } as unknown as Awaited<ReturnType<Parameters<typeof loadAllEmployees>[0]>>;
  const [avery, owner] = await loadAllEmployees(() => Promise.resolve(page));
  expect('pay_now' in avery).toBe(false);
  expect(owner.pay_now).toBeNull();
});
