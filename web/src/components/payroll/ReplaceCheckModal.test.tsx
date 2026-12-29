// @vitest-environment jsdom
import { act, cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ReplaceCheckModal } from './ReplaceCheckModal';
import type { PayPeriod, PayrollItem } from '@/types';

const mocks = vi.hoisted(() => ({ replaceCheckPreview: vi.fn(), replaceCheck: vi.fn() }));
vi.mock('@/services/api', () => ({ checksApi: mocks }));
afterEach(cleanup);
beforeEach(() => { mocks.replaceCheckPreview.mockReset(); mocks.replaceCheck.mockReset(); });

it.each([{ rates: [25] }, { rates: [25, 25] }, { rates: [10, 25] }])('describes saved earning entries for captured rates $rates without claiming multiple rates', async ({ rates }) => {
  const user = userEvent.setup();
  const buckets = rates.map((rate, index) => ({ employee_wage_rate_id: 1, source_bucket_key: `entry-${index}`,
    label: `Saved earning ${index + 1}`, rate, regular_hours: index === 0 ? 4 : 2, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, active: true }));
  const original = JSON.stringify(buckets);
  const gross = buckets.reduce((sum, bucket) => sum + bucket.rate * bucket.regular_hours, 0);
  const item = { id: 8, employee_id: 2, employee_name: 'Synthetic Employee', employment_type: 'hourly', pay_rate: 25,
    hours_worked: buckets.reduce((sum, bucket) => sum + bucket.regular_hours, 0), overtime_hours: 0,
    gross_pay: gross, net_pay: ({ 100: 92.35, 150: 138.52, 90: 83.11 } as Record<number, number>)[gross],
    check_number: '1001', wage_rate_hours: buckets } as PayrollItem;
  const onOpenChange = vi.fn();
  render(<ReplaceCheckModal open onOpenChange={onOpenChange} payPeriod={{ id: 12, status: 'committed' } as PayPeriod} payrollItem={item} onReplaced={vi.fn()} />);
  expect(screen.getByText(/Gross is recalculated using each entry's saved rate/)).toBeTruthy();
  expect(screen.queryByText(/paid at multiple rates/)).toBeNull();
  for (const bucket of buckets) expect(screen.getByText(bucket.label)).toBeTruthy();
  expect(screen.getAllByText(/\$\d+\.00\/hr/)).toHaveLength(buckets.length);
  await user.click(screen.getByRole('button', { name: 'Cancel' }));
  expect(onOpenChange).toHaveBeenCalledWith(false);
  expect(mocks.replaceCheckPreview).not.toHaveBeenCalled();
  expect(mocks.replaceCheck).not.toHaveBeenCalled();
  expect(JSON.stringify(buckets)).toBe(original);
});

it('refuses hours the period does not have, and asks for no preview', async () => {
  const user = userEvent.setup();
  const item = { id: 9, employee_id: 2, employee_name: 'Synthetic Employee', employment_type: 'hourly', pay_rate: 15,
    hours_worked: 80, overtime_hours: 0, gross_pay: 1200, net_pay: 1000, check_number: '1002' } as PayrollItem;
  render(<ReplaceCheckModal open onOpenChange={vi.fn()} payPeriod={{ id: 12, status: 'committed', start_date: '2026-12-14', end_date: '2026-12-27' } as PayPeriod} payrollItem={item} onReplaced={vi.fn()} />);
  await user.click(screen.getByDisplayValue('80'));
  await user.keyboard('9080');
  expect(screen.getByRole('alert').textContent).toContain('9,080 hours is too many for one paycheck');
  await new Promise(resolve => { setTimeout(resolve, 500); });
  expect(mocks.replaceCheckPreview).not.toHaveBeenCalled();
});

it('adds hours up across earning entries, and still lets a tip be fixed on a paycheck that already has many hours', async () => {
  const user = userEvent.setup();
  const entry = (label: string, regular_hours: number) => ({ employee_wage_rate_id: 1, source_bucket_key: label, label, rate: 15, regular_hours, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, active: true });
  const item = { id: 10, employee_id: 2, employee_name: 'Synthetic Employee', employment_type: 'hourly', pay_rate: 15,
    hours_worked: 340, overtime_hours: 0, gross_pay: 5100, net_pay: 4000, reported_tips: 11, check_number: '1003',
    wage_rate_hours: [entry('One', 170), entry('Two', 169)] } as PayrollItem;
  mocks.replaceCheckPreview.mockRejectedValue(new Error('No preview in this test'));
  render(<ReplaceCheckModal open onOpenChange={vi.fn()} payPeriod={{ id: 12, status: 'committed', start_date: '2026-12-14', end_date: '2026-12-27' } as PayPeriod} payrollItem={item} onReplaced={vi.fn()} />);
  expect(screen.queryByRole('alert')).toBeNull();
  await user.click(screen.getByDisplayValue('11'));
  await user.keyboard('12');
  await vi.waitFor(() => expect(mocks.replaceCheckPreview).toHaveBeenCalledOnce());
  await user.click(screen.getByDisplayValue('169'));
  await user.keyboard('172');
  expect(screen.getByText(/342 hours is too many for one paycheck/)).toBeTruthy();
  await new Promise(resolve => { setTimeout(resolve, 500); });
  expect(mocks.replaceCheckPreview).toHaveBeenCalledOnce();
});

it('never shows or submits a preview made for earlier inputs, even one that answers late', async () => {
  const user = userEvent.setup();
  const item = { id: 11, employee_id: 2, employee_name: 'Synthetic Employee', employment_type: 'hourly', pay_rate: 15,
    hours_worked: 80, overtime_hours: 0, gross_pay: 1200, net_pay: 1000, check_number: '1004' } as PayrollItem;
  const result = (net_pay: number) => ({ mode: 'replace', original: { gross_pay: 1200, net_pay: 1000 }, corrected: { gross_pay: net_pay, net_pay }, deltas: {}, meta: { is_zero_change: false } });
  const answers: ((value: unknown) => void)[] = [];
  mocks.replaceCheckPreview.mockImplementation(() => new Promise(resolve => { answers.push(resolve); }));
  mocks.replaceCheck.mockResolvedValue({});
  const modal = (payrollItem: PayrollItem) => <ReplaceCheckModal open onOpenChange={vi.fn()} payPeriod={{ id: 12, status: 'committed', start_date: '2026-12-14', end_date: '2026-12-27' } as PayPeriod} payrollItem={payrollItem} onReplaced={vi.fn()} />;
  const { rerender } = render(modal(item));
  await user.type(screen.getByPlaceholderText(/./), 'Hours were entered wrong');
  const submit = screen.getAllByRole('button').at(-1) as HTMLButtonElement;
  const hours = screen.getByDisplayValue('80');
  await user.click(hours);
  await user.keyboard('90');
  await vi.waitFor(() => expect(answers).toHaveLength(1));
  expect(submit.disabled).toBe(true);

  // The hours change while the first preview is still on its way, then it answers.
  await user.clear(hours);
  await user.type(hours, '100');
  await act(async () => { answers[0](result(1111)); });
  expect(document.body.textContent).not.toContain('1,111.00');
  expect(submit.disabled).toBe(true);
  await vi.waitFor(() => expect(mocks.replaceCheckPreview.mock.calls.at(-1)![1]).toEqual({ corrected_inputs: expect.objectContaining({ hours_worked: 100 }) }));
  await act(async () => { answers.at(-1)!(result(1222)); });
  await vi.waitFor(() => expect(submit.disabled).toBe(false));
  expect(document.body.textContent).toContain('1,222.00');

  // A preview already on screen goes away with the next change, before the new one is asked for.
  await user.click(screen.getByDisplayValue('15'));
  await user.keyboard('16');
  expect(screen.queryByRole('alert')).toBeNull();
  expect(document.body.textContent).not.toContain('1,222.00');
  expect(submit.disabled).toBe(true);
  await vi.waitFor(() => expect(mocks.replaceCheckPreview.mock.calls.at(-1)![1]).toEqual({ corrected_inputs: expect.objectContaining({ pay_rate: 16 }) }));
  await act(async () => { answers.at(-1)!(result(1333)); });
  await vi.waitFor(() => expect(submit.disabled).toBe(false));

  // The same paycheck again, unchanged, keeps it; its check printed meanwhile, and it goes.
  const asked = answers.length;
  rerender(modal({ ...item }));
  expect(submit.disabled).toBe(false);
  rerender(modal({ ...item, check_printed_at: '2026-12-27T10:00:00Z' }));
  expect(document.body.textContent).not.toContain('1,333.00');
  expect(submit.disabled).toBe(true);
  await vi.waitFor(() => expect(answers.length).toBeGreaterThan(asked));
  expect(mocks.replaceCheck).not.toHaveBeenCalled();
});

it('says it is the wrong tool for a lost check with the right amount, and links to Lost check', async () => {
  const onOpenChange = vi.fn();
  const item = { id: 11, employee_id: 2, employee_name: 'Synthetic Employee', employment_type: 'hourly', pay_rate: 15,
    hours_worked: 40, overtime_hours: 0, gross_pay: 600, net_pay: 500, check_number: '1003' } as PayrollItem;
  render(<ReplaceCheckModal open onOpenChange={onOpenChange} payPeriod={{ id: 12, company_id: 7, status: 'committed' } as PayPeriod} payrollItem={item} onReplaced={vi.fn()} />);

  const note = screen.getByRole('note');
  expect(note.textContent).toContain('This is for changing the amount.');
  expect(note.textContent).toContain('This is the wrong tool');
  const link = screen.getByRole('link', { name: 'Lost check' });
  expect(link.getAttribute('href')).toBe('/companies/7/pay-runs/12/checks?check=11&lost=1');
  await userEvent.setup().click(link);
  expect(onOpenChange).toHaveBeenCalledWith(false);
});

it('names the Paychecks tab when it has no company to link to', () => {
  const item = { id: 11, employee_id: 2, employee_name: 'Synthetic Employee', employment_type: 'hourly', pay_rate: 15,
    hours_worked: 40, overtime_hours: 0, gross_pay: 600, net_pay: 500, check_number: '1003' } as PayrollItem;
  render(<ReplaceCheckModal open onOpenChange={vi.fn()} payPeriod={{ id: 12, status: 'committed' } as PayPeriod} payrollItem={item} onReplaced={vi.fn()} />);
  expect(screen.getByRole('note').textContent).toContain("Lost check on the pay run's Paychecks tab");
});

it('opens with focus on the first value, not on the Lost check link above it', async () => {
  const item = { id: 11, employee_id: 2, employee_name: 'Synthetic Employee', employment_type: 'hourly', pay_rate: 15,
    hours_worked: 40, overtime_hours: 0, gross_pay: 600, net_pay: 500, check_number: '1003' } as PayrollItem;
  render(<ReplaceCheckModal open onOpenChange={vi.fn()} payPeriod={{ id: 12, company_id: 7, status: 'committed' } as PayPeriod} payrollItem={item} onReplaced={vi.fn()} />);
  await vi.waitFor(() => expect(document.activeElement).toBe(screen.getByDisplayValue('40')));
});

it('asks before replacing a check with high hours and keeps the inputs on Go back', async () => {
  const user = userEvent.setup();
  const item = { id: 9, employee_id: 2, employee_name: 'Synthetic Employee', employment_type: 'hourly', pay_rate: 15,
    hours_worked: 80, overtime_hours: 6, gross_pay: 1200, net_pay: 1000, check_number: '1002' } as PayrollItem;
  const onReplaced = vi.fn();
  mocks.replaceCheckPreview.mockResolvedValue({ mode: 'in_place', original: { gross_pay: 1200, net_pay: 1000 },
    corrected: { gross_pay: 2550, net_pay: 2200, holiday_hours: 84 }, meta: { is_zero_change: false } });
  mocks.replaceCheck.mockImplementation(async (_id, _data, confirmHighHours) => {
    if (!await confirmHighHours({ employeeId: 2, name: 'Synthetic Employee', message: '170 hours in 14 days is more than 12 hours a day.' })) {
      throw Object.assign(new Error('Canceled'), { data: { code: 'high_hours_canceled' } });
    }
    return { payroll_item: item };
  });
  render(<ReplaceCheckModal open onOpenChange={vi.fn()} payPeriod={{ id: 12, status: 'committed', start_date: '2026-12-14', end_date: '2026-12-27' } as PayPeriod} payrollItem={item} onReplaced={onReplaced} />);
  const holiday = screen.getByLabelText(/Holiday/i);
  await user.type(holiday, '84');
  await user.type(screen.getByPlaceholderText(/./), 'Returned uncashed with wrong hours');
  const submit = screen.getAllByRole('button').at(-1) as HTMLButtonElement;
  await vi.waitFor(() => expect(submit.disabled).toBe(false));
  await user.click(submit);
  expect(await screen.findByText('170 hours in 14 days is more than 12 hours a day.')).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Go back and fix' }));
  expect((holiday as HTMLInputElement).value).toBe('84');
  expect(onReplaced).not.toHaveBeenCalled();
  await user.click(submit);
  await user.click(await screen.findByRole('button', { name: 'These hours are right' }));
  expect(onReplaced).toHaveBeenCalledOnce();
});
