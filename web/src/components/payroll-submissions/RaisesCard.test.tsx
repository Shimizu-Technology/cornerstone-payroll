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

const send = () => fireEvent.click(screen.getByRole('button', { name: /^Send (to Tasa|update)/ }));
const sentChanges = (): ChangeRow[] => JSON.parse(String((mocks.submit.mock.calls[0][1] as FormData).get('changes')));
const everyone = () => screen.getByRole('list', { name: 'Everyone’s pay' });
const payBox = (name: string): HTMLInputElement => within(everyone()).getByLabelText(new RegExp(`^New .*for ${name} \\(\\$\\)$`));
const personRow = (name: string) => within(payBox(name).closest('li')!);
const type = (name: string, pay: string) => fireEvent.change(payBox(name), { target: { value: pay } });
const done = () => fireEvent.click(screen.getByRole('button', { name: 'Done with raises' }));
const raise = (name: string) => within(screen.getByRole('listitem', { name: `Raise for ${name}` }));

async function openList() {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('Revel hours report (PDF)'), { target: { files: [new File(['%PDF'], 'revel.pdf', { type: 'application/pdf' })] } });
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  fireEvent.click(screen.getByRole('button', { name: 'Add raises' }));
  await waitFor(() => expect(payBox('Avery Sample')).toBeTruthy());
}

it('lists everyone once, first name first, with what they’re paid now and an empty box', async () => {
  mocks.employees.mockResolvedValue([...people].reverse());
  await openList();
  expect(within(everyone()).getAllByRole('textbox').map(box => box.getAttribute('aria-label'))).toEqual([
    'New hourly pay for Avery Sample ($)', 'New hourly pay for Blake Sample ($)', 'New yearly pay for Casey Salary ($)',
  ]);
  expect(within(everyone()).getAllByRole('textbox').every(box => (box as HTMLInputElement).value === '')).toBe(true);
  expect(personRow('Casey Salary').getByText('$50,000.00 a year')).toBeTruthy();
  expect(screen.getByText(/pay you give us each payday isn’t listed/)).toBeTruthy();
});

it('sends several raises typed down the list, all starting the first day of the period unless one has its own date', async () => {
  await openList();
  type('Avery Sample', '$17.50');
  type('Casey Salary', '52,000');
  done();
  expect(screen.getAllByRole('listitem', { name: /^Raise for/ })).toHaveLength(2);
  expect(raise('Avery Sample').getByText('$17.50 an hour')).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Different start date for Casey Salary' }));
  fireEvent.change(screen.getByLabelText('Start date for Casey Salary'), { target: { value: '2026-12-21' } });
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges()).toEqual([
    { kind: 'wage_change', employee_id: 1, new_wage: '17.50', wage_unit: 'hourly', wage_per: 'hour', effective_date: '2026-12-14' },
    { kind: 'wage_change', employee_id: 3, new_wage: '52000', wage_unit: 'salary', wage_per: 'year', effective_date: '2026-12-21' },
  ]);
});

it('goes from one pay box to the next with Enter, never sending the form, and ends on Done', async () => {
  await openList();
  expect(document.activeElement).toBe(screen.getByRole('searchbox', { name: 'Search people' }));
  fireEvent.keyDown(document.activeElement!, { key: 'Enter' });
  expect(document.activeElement).toBe(payBox('Avery Sample'));
  expect(fireEvent.keyDown(payBox('Avery Sample'), { key: 'Enter' })).toBe(false);
  expect(document.activeElement).toBe(payBox('Blake Sample'));
  fireEvent.keyDown(payBox('Blake Sample'), { key: 'Enter' });
  fireEvent.keyDown(payBox('Casey Salary'), { key: 'Enter' });
  expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Done with raises' }));
  // Nothing else to stop on between the boxes, so Tab does the same.
  expect(everyone().querySelectorAll('button, a, select')).toHaveLength(0);
});

it('narrows the list by name, keeps a raise the search hides, and says it’s there', async () => {
  await openList();
  type('Avery Sample', '17');
  const search = screen.getByRole('searchbox', { name: 'Search people' });
  fireEvent.change(search, { target: { value: 'sample bl' } });
  expect(within(everyone()).getAllByRole('textbox')).toHaveLength(1);
  expect(screen.getByText('1 raise (1 not shown by this search)')).toBeTruthy();
  type('Blake Sample', '18');
  fireEvent.keyDown(payBox('Blake Sample'), { key: 'Enter' });
  expect(document.activeElement).toBe(search);
  fireEvent.change(search, { target: { value: 'zz' } });
  expect(screen.getByText('No one named “zz”.')).toBeTruthy();
  done();
  expect(raise('Avery Sample').getByText('$17.00 an hour')).toBeTruthy();
  expect(raise('Blake Sample').getByText('$18.00 an hour')).toBeTruthy();
});

it('stops a half-typed raise the search or Done put out of sight, and opens on it', async () => {
  await openList();
  type('Avery Sample', '17..');
  fireEvent.change(screen.getByRole('searchbox', { name: 'Search people' }), { target: { value: 'Blake' } });
  send();
  const wrong = 'Type Avery Sample’s new pay as a number, like 16.50.';
  await waitFor(() => expect(document.activeElement).toBe(payBox('Avery Sample')));
  expect(personRow('Avery Sample').getByRole('alert').textContent).toBe(wrong);
  expect(mocks.submit).not.toHaveBeenCalled();

  // Folded, the same thing is said beside the person before anything is sent.
  done();
  expect(raise('Avery Sample').getByText('“17..”')).toBeTruthy();
  expect(raise('Avery Sample').getByText(wrong)).toBeTruthy();
  send();
  await waitFor(() => expect(document.activeElement).toBe(payBox('Avery Sample')));
  expect(mocks.submit).not.toHaveBeenCalled();
});

it('takes an emptied box as no raise, and gives each raise Change and Remove once folded', async () => {
  await openList();
  type('Avery Sample', '17'); type('Blake Sample', '18'); type('Blake Sample', '');
  done();
  expect(screen.queryByRole('listitem', { name: 'Raise for Blake Sample' })).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Change the raise for Avery Sample' }));
  expect(document.activeElement).toBe(payBox('Avery Sample'));
  type('Avery Sample', '19'); type('Casey Salary', '51000');
  done();
  fireEvent.click(screen.getByRole('button', { name: 'Remove the raise for Casey Salary' }));
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges()).toEqual([expect.objectContaining({ employee_id: 1, new_wage: '19' })]);
});

it('moves everyone when the shared start date changes, except a person with their own date', async () => {
  await openList();
  type('Avery Sample', '17'); type('Blake Sample', '18');
  done();
  fireEvent.click(screen.getByRole('button', { name: 'Different start date for Blake Sample' }));
  fireEvent.change(screen.getByLabelText('Start date for Blake Sample'), { target: { value: '2026-12-25' } });
  fireEvent.change(screen.getByLabelText('Raises start on'), { target: { value: '2026-12-20' } });
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges().map(row => row.effective_date)).toEqual(['2026-12-20', '2026-12-25']);
});

it('refuses the same pay beside the person', async () => {
  await openList();
  type('Avery Sample', '15');
  send();
  expect(personRow('Avery Sample').getByRole('alert').textContent).toBe('That’s what Avery Sample is paid now. Type the new pay, or leave the box empty for no raise.');
  expect(mocks.submit).not.toHaveBeenCalled();
});

it('shows a person sent twice on two lines, and won’t send both', async () => {
  const twice = ['17.00', '18.00'].map((new_wage): ChangeRow => ({ kind: 'wage_change', employee_id: 1, employee_name: 'Avery Sample', new_wage, wage_unit: 'hourly', wage_per: 'hour', effective_date: '2026-12-14' }));
  render(<SubmissionForm period={period} current={sent(twice)} onSent={vi.fn()} />);
  await waitFor(() => expect(screen.getAllByRole('listitem', { name: 'Raise for Avery Sample' })).toHaveLength(2));
  send();
  const alert = await within(everyone()).findByRole('alert');
  expect(alert.textContent).toContain('is on the raises list twice');
  expect(mocks.submit).not.toHaveBeenCalled();
  fireEvent.click(within(alert.closest('li')!).getByRole('button', { name: 'Remove the raise for Avery Sample' }));
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
});

it('warns about a lower amount on the person’s own line and still sends it', async () => {
  await openList();
  type('Avery Sample', '12');
  expect(personRow('Avery Sample').getByText(/less than now/)).toBeTruthy();
  done();
  expect(raise('Avery Sample').getByRole('status').textContent).toContain('less than Avery Sample is paid now');
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
});

it('puts a server refusal beside the person it is about, past the entries sent before it', async () => {
  mocks.submit.mockRejectedValueOnce({ message: 'Check', data: { details: { 'changes.2': ['Blake Sample is already set to change.'] } } });
  await openList();
  type('Avery Sample', '17'); type('Blake Sample', '18');
  done();
  send();
  await waitFor(() => expect(personRow('Blake Sample').getByRole('alert').textContent).toBe('Blake Sample is already set to change.'));
  expect(personRow('Avery Sample').queryByRole('alert')).toBeNull();
  await waitFor(() => expect(document.activeElement).toBe(payBox('Blake Sample')));
});

it('keeps someone no longer on the employee list by name, to send as it was or take off', async () => {
  const gone: ChangeRow = { kind: 'wage_change', employee_id: 77, employee_name: 'Robin Gone', new_wage: '18.00', wage_unit: 'hourly', wage_per: 'hour', effective_date: '2026-12-14' };
  render(<SubmissionForm period={period} current={sent([gone])} onSent={vi.fn()} />);
  await waitFor(() => expect(raise('Robin Gone').getByText('$18.00 an hour')).toBeTruthy());
  fireEvent.click(screen.getByRole('button', { name: 'Change the raise for Robin Gone' }));
  expect(personRow('Robin Gone').getByText(/Not on the employee list now/)).toBeTruthy();
  done();
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges()).toEqual([expect.objectContaining({ employee_id: 77, new_wage: '18.00' })]);
});

it('sends an earlier raise again as it was, even once that is what they are paid', async () => {
  const raised: ChangeRow = { kind: 'wage_change', employee_id: 1, employee_name: 'Avery Sample', label: 'Raise', new_wage: '15.00', wage_unit: 'hourly' };
  render(<SubmissionForm period={period} current={sent([raised])} onSent={vi.fn()} />);
  await waitFor(() => expect(raise('Avery Sample').getByText('$15.00 an hour')).toBeTruthy());
  expect(screen.getByLabelText('Raises start on')).toHaveProperty('value', '2026-12-14');
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges()).toEqual([{ kind: 'wage_change', employee_id: 1, new_wage: '15.00', wage_unit: 'hourly' }]);
});

const yearly: ChangeRow = { kind: 'wage_change', employee_id: 5, employee_name: 'Jordan Sample', label: 'Raise', new_wage: '50000.00', wage_unit: 'salary', wage_per: 'year', effective_date: '2026-12-14' };
const nowPerPayday: PickerEmployee = { id: 5, name: 'Jordan Sample', hourly: false, pay_now: { amount: '1900.00', unit: 'salary', per: 'payday' } };
const otherBasis = 'This raise is a yearly amount, and Jordan Sample is now paid a set amount each payday. To change it, remove this raise, then type the new pay.';

it('never turns a yearly amount into one each payday when it is edited', async () => {
  mocks.employees.mockResolvedValue([...people, nowPerPayday]);
  render(<SubmissionForm period={period} current={sent([yearly])} onSent={vi.fn()} />);
  await waitFor(() => expect(raise('Jordan Sample').getByRole('status').textContent).toBe(otherBasis));
  fireEvent.click(screen.getByRole('button', { name: 'Change the raise for Jordan Sample' }));
  expect(personRow('Jordan Sample').getByText('$1,900.00 each payday')).toBeTruthy();
  type('Jordan Sample', '51000');
  expect(payBox('Jordan Sample').getAttribute('aria-label')).toBe('New yearly pay for Jordan Sample ($)');
  expect(personRow('Jordan Sample').getByRole('status').textContent).toBe(otherBasis);
  send();
  expect(personRow('Jordan Sample').getByRole('alert').textContent).toBe(otherBasis);
  expect(mocks.submit).not.toHaveBeenCalled();

  // Removed and typed again, the new pay is for a payday.
  fireEvent.click(personRow('Jordan Sample').getByRole('button', { name: 'Remove the raise for Jordan Sample' }));
  expect(payBox('Jordan Sample')).toHaveProperty('value', '');
  type('Jordan Sample', '2000');
  expect(payBox('Jordan Sample').getAttribute('aria-label')).toBe('New pay each payday for Jordan Sample ($)');
  expect(personRow('Jordan Sample').queryByRole('status')).toBeNull();
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges()).toEqual([{ kind: 'wage_change', employee_id: 5, new_wage: '2000', wage_unit: 'salary', wage_per: 'payday', effective_date: '2026-12-14' }]);
});

it('starts a raise over when its amount for another pay basis is emptied', async () => {
  mocks.employees.mockResolvedValue([...people, nowPerPayday]);
  render(<SubmissionForm period={period} current={sent([yearly])} onSent={vi.fn()} />);
  await waitFor(() => expect(raise('Jordan Sample').getByRole('status')).toBeTruthy());
  fireEvent.click(screen.getByRole('button', { name: 'Change the raise for Jordan Sample' }));
  type('Jordan Sample', '');
  expect(payBox('Jordan Sample').getAttribute('aria-label')).toBe('New pay each payday for Jordan Sample ($)');
});

it('still sends a raise nobody touched as it was, for staff to look at', async () => {
  mocks.employees.mockResolvedValue([...people, nowPerPayday]);
  render(<SubmissionForm period={period} current={sent([yearly])} onSent={vi.fn()} />);
  await waitFor(() => expect(raise('Jordan Sample').getByRole('status').textContent).toBe(otherBasis));
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(sentChanges()).toEqual([expect.objectContaining({ employee_id: 5, new_wage: '50000.00', wage_unit: 'salary', wage_per: 'year' })]);
});

it('will not drop a filled-in raise when the answer is No', async () => {
  await openList();
  type('Avery Sample', '17');
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  send();
  expect(document.querySelector('[data-field-error]')?.textContent).toContain('there’s a raise on the list');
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
