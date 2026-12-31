// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PayrollItemEditModal } from './PayrollItemEditModal';
import type { PayrollItem } from '@/types';

const mocks = vi.hoisted(() => ({ create: vi.fn(), update: vi.fn(), recalculate: vi.fn() }));
vi.mock('@/services/api', () => ({ payrollItemsApi: mocks }));
afterEach(cleanup);
beforeEach(() => { mocks.create.mockReset(); mocks.update.mockReset(); mocks.recalculate.mockReset(); });

it('loads saved hours before autofocus and explicitly clears a request previously capped to zero', async () => {
  const user = userEvent.setup();
  const item = { id: 8, employee_id: 2, employee_name: 'Synthetic Employee', employment_type: 'hourly', pay_rate: 25,
    hours_worked: '80.0', overtime_hours: '0.0', gross_pay: 2000, net_pay: 1500,
    payroll_field_entries: [{ id: 9, label: 'Synthetic 401(k)', kind: 'deduction', tax_treatment: 'pre_tax_deduction', category: 'retirement', amount: 0, metadata: { uncapped_amount: '1070.0' }, source: 'manual', active: true, employee_paid: true }],
  } as unknown as PayrollItem;
  mocks.update.mockResolvedValue({ payroll_item: item });
  mocks.recalculate.mockResolvedValue({ payroll_item: item });
  render(<PayrollItemEditModal open onOpenChange={vi.fn()} payPeriodId={12} item={item} onSaved={vi.fn()} />);
  const dialog = await screen.findByRole('dialog');
  expect(dialog.querySelector('input')?.value).toBe('80');
  const amount = screen.getByRole('textbox', { name: 'Synthetic 401(k) requested amount' });
  expect((amount as HTMLInputElement).value).toBe('1070.00');
  await user.clear(amount);
  await user.type(amount, '0');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalled());
  expect(mocks.update.mock.calls[0][2]).toMatchObject({ hours_worked: 80, payroll_field_entries: [{ id: 9, amount: 0, replace_request: true }] });
});


const savedItem = {
  id: 2, employee_id: 2, employee_name: 'Synthetic Correction Employee', employment_type: 'hourly',
  pay_rate: 25, hours_worked: 4, gross_pay: 100, net_pay: 82.35,
  custom_deductions: [{ label: 'Mistaken standalone deduction', amount: 10 }],
  payroll_adjustments: [],
  payroll_field_entries: [],
} as unknown as PayrollItem;
function mountSaved(item = savedItem) {
  const onSaved = vi.fn();
  const onOpenChange = vi.fn();
  mocks.update.mockResolvedValue({ payroll_item: { ...item, custom_deductions: [], net_pay: 92.35 } });
  render(<PayrollItemEditModal open onOpenChange={onOpenChange} payPeriodId={3} item={item} onSaved={onSaved} />);
  return { onSaved, onOpenChange };
}

it('warns about a one-run pre-tax benefit and still permits saving it', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, payroll_adjustments: [
    { label: '401(k)', amount: 20, treatment: 'pre_tax_deduction', active: true },
  ] });
  expect(screen.queryByText(/Confirm this deduction’s tax treatment/)).toBeNull();

  const label = screen.getByPlaceholderText('Label (e.g. Uniform repayment)');
  await user.clear(label);
  await user.type(label, 'Health insurance');
  expect(screen.getByText(/Confirm this deduction’s tax treatment/)).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect(mocks.update.mock.calls[0][2].payroll_adjustments).toEqual([
    expect.objectContaining({ label: 'Health insurance', treatment: 'pre_tax_deduction' }),
  ]);
});

it('counts retained same-rate earning entries without claiming different pay rates or changing source hours on cancel', async () => {
  const user = userEvent.setup();
  const buckets = [
    { employee_wage_rate_id: 1, source_bucket_key: 'carry', label: 'Carryover Nov2', rate: 25, regular_hours: 4, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, active: true },
    { employee_wage_rate_id: 1, source_bucket_key: 'current', label: 'Current Nov16', rate: 25, regular_hours: 2, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, active: true },
  ];
  const original = JSON.stringify(buckets);
  const { onOpenChange } = mountSaved({ ...savedItem, hours_worked: 6, gross_pay: 150, net_pay: 138.52,
    custom_deductions: [], wage_rate_hours: buckets } as PayrollItem);
  expect(screen.getByText(/2 earning entries/)).toBeTruthy();
  expect(screen.queryByText(/2 pay rates/)).toBeNull();
  expect(screen.getAllByText('$25.00/hr')).toHaveLength(2);
  const retainedInputs = screen.getAllByRole('textbox').filter(input => ['4', '2'].includes((input as HTMLInputElement).value));
  expect(retainedInputs).toHaveLength(2);
  expect(retainedInputs.every(input => (input as HTMLInputElement).disabled)).toBe(true);
  await user.click(screen.getByRole('button', { name: 'Cancel' }));
  expect(onOpenChange).toHaveBeenCalledWith(false);
  expect(mocks.update).not.toHaveBeenCalled();
  expect(mocks.recalculate).not.toHaveBeenCalled();
  expect(JSON.stringify(buckets)).toBe(original);
});
it('displays the saved deduction and explicitly clears its last row before normal recalculation', async () => {
  const user = userEvent.setup();
  const { onSaved } = mountSaved();
  expect((screen.getByRole('textbox', { name: 'Mistaken standalone deduction amount' }) as HTMLInputElement).value).toBe('10.00');
  await user.click(screen.getByRole('button', { name: 'Remove Mistaken standalone deduction' }));
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect(mocks.update).toHaveBeenCalledWith(3, 2, expect.objectContaining({ custom_deductions: [], auto_calculate: true }),
    expect.objectContaining({ confirmHighHours: expect.any(Function) }));
  expect(mocks.recalculate).not.toHaveBeenCalled();
  expect(onSaved).toHaveBeenCalledWith(expect.objectContaining({ net_pay: 92.35, custom_deductions: [] }));
  expect(mocks.update.mock.calls[0][2]).not.toHaveProperty('payroll_adjustments');
  expect(mocks.update.mock.calls[0][2]).not.toHaveProperty('payroll_field_entries');
  expect(savedItem.custom_deductions).toEqual([{ label: 'Mistaken standalone deduction', amount: 10 }]);
});
it('edits only the requested deduction amount and retains other saved labels and amounts', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, custom_deductions: [...(savedItem.custom_deductions || []), { label: 'Other saved deduction', amount: 2 }] });
  const amount = screen.getByRole('textbox', { name: 'Mistaken standalone deduction amount' });
  await user.clear(amount);
  await user.type(amount, '5.25');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect(mocks.update.mock.calls[0][2].custom_deductions).toEqual([
    { label: 'Mistaken standalone deduction', amount: 5.25 }, { label: 'Other saved deduction', amount: 2 },
  ]);
});
it('omits untouched legacy deductions and recurring fields from the update', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, net_pay: 77.35,
    payroll_adjustments: [{ label: 'Recurring setup', amount: 3, treatment: 'post_tax_deduction', notes: 'Retained setup', active: true }],
    payroll_field_entries: [{ id: 9, label: 'Saved retirement', amount: 2, kind: 'deduction', tax_treatment: 'pre_tax_deduction', category: 'retirement', source: 'employee_default', active: true, employee_paid: true }],
  } as PayrollItem);
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect(mocks.update.mock.calls[0][2]).not.toHaveProperty('custom_deductions');
  expect(mocks.update.mock.calls[0][2]).not.toHaveProperty('payroll_adjustments');
  expect(mocks.update.mock.calls[0][2]).not.toHaveProperty('payroll_field_entries');
});
it('cancels an unsaved deduction removal without changing the original or calling the API', async () => {
  const user = userEvent.setup();
  const { onOpenChange } = mountSaved();
  await user.click(screen.getByRole('button', { name: 'Remove Mistaken standalone deduction' }));
  await user.click(screen.getByRole('button', { name: 'Cancel' }));
  expect(onOpenChange).toHaveBeenCalledWith(false);
  expect(mocks.update).not.toHaveBeenCalled();
  expect(mocks.recalculate).not.toHaveBeenCalled();
  expect(savedItem.custom_deductions?.[0].amount).toBe(10);
});
it('retains the removed-row intent after a failed save and retries the same explicit empty array', async () => {
  const user = userEvent.setup();
  const { onSaved, onOpenChange } = mountSaved();
  mocks.update.mockRejectedValueOnce(new Error('Calculation changed; review and try again.'));
  await user.click(screen.getByRole('button', { name: 'Remove Mistaken standalone deduction' }));
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect(await screen.findByRole('alert')).toHaveProperty('textContent', 'Calculation changed; review and try again.');
  expect(screen.queryByRole('textbox', { name: 'Mistaken standalone deduction amount' })).toBeNull();
  expect(onSaved).not.toHaveBeenCalled();
  expect(onOpenChange).not.toHaveBeenCalled();
  expect(mocks.recalculate).not.toHaveBeenCalled();
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect(mocks.update).toHaveBeenCalledTimes(2);
  for (const call of mocks.update.mock.calls) expect(call[2].custom_deductions).toEqual([]);
  expect(onSaved).toHaveBeenCalledTimes(1);
});
it('requires a positive deduction amount or an explicit removal instead of silently dropping zero', async () => {
  const user = userEvent.setup();
  mountSaved();
  const amount = screen.getByRole('textbox', { name: 'Mistaken standalone deduction amount' });
  await user.clear(amount);
  await user.type(amount, '0');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect(await screen.findByRole('alert')).toHaveProperty('textContent', 'Enter a positive amount for Mistaken standalone deduction, or remove that deduction.');
  expect(mocks.update).not.toHaveBeenCalled();
  expect(mocks.recalculate).not.toHaveBeenCalled();
});
it('does not introduce legacy deduction controls or payload for an item without saved deductions', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, custom_deductions: [] });
  expect(screen.queryByText('Saved one-time deductions')).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect(mocks.update.mock.calls[0][2]).not.toHaveProperty('custom_deductions');
});


it('disables saved deduction edits and removal during the existing save request', async () => {
  const user = userEvent.setup();
  const { onSaved } = mountSaved();
  let resolveUpdate!: (value: { payroll_item: PayrollItem }) => void;
  mocks.update.mockImplementation(() => new Promise(resolve => { resolveUpdate = resolve; }));
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect((screen.getByRole('textbox', { name: 'Mistaken standalone deduction amount' }) as HTMLInputElement).disabled).toBe(true);
  const remove = screen.getByRole('button', { name: 'Remove Mistaken standalone deduction' });
  expect((remove as HTMLButtonElement).disabled).toBe(true);
  await user.click(remove);
  expect(mocks.update).toHaveBeenCalledTimes(1);
  expect(mocks.update.mock.calls[0][2]).not.toHaveProperty('custom_deductions');
  resolveUpdate({ payroll_item: savedItem });
  await waitFor(() => expect(onSaved).toHaveBeenCalledTimes(1));
});


it('associates distinct tax labels while preserving zero, signed FIT and the retained final override', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, additional_withholding: 25, additional_withholding_override: 25,
    withholding_tax_adjustment: 5, withholding_tax_override: 40, custom_deductions: [] } as PayrollItem);
  const extra = screen.getByRole('textbox', { name: 'Additional Guam income tax (W-4 4c)' });
  const adjustment = screen.getByRole('textbox', { name: 'Guam income tax adjustment' });
  const final = screen.getByRole('textbox', { name: 'Final Guam income tax override' });
  for (const label of ['Additional Guam income tax (W-4 4c)', 'Guam income tax adjustment', 'Final Guam income tax override']) {
    await user.click(screen.getByText(label, { selector: 'label', exact: true }));
    expect(document.activeElement).toBe(screen.getByRole('textbox', { name: label }));
  }
  expect((extra as HTMLInputElement).value).toBe('25.00');
  expect((final as HTMLInputElement).value).toBe('40.00');
  await user.clear(extra);
  await user.type(extra, '0');
  await user.clear(adjustment);
  await user.type(adjustment, '-12.34');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
  expect(mocks.update.mock.calls[0][2]).toMatchObject({
    additional_withholding_override: 0, withholding_tax_adjustment: -12.34, withholding_tax_override: 40,
  });
});

it('keeps untouched blank tax overrides as employee/default calculation rather than explicit zero', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, additional_withholding: 25, custom_deductions: [] } as PayrollItem);
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
  expect(mocks.update.mock.calls[0][2]).toMatchObject({
    additional_withholding_override: null, withholding_tax_adjustment: null, withholding_tax_override: null,
  });
});

it.each([
  { employment_type: 'hourly', name: 'Regular' },
  { employment_type: 'salary', name: 'Salary Override (per period)' },
  { employment_type: 'contractor', name: 'Payment Amount Override' },
])('associates the $employment_type branch label without saving on cancel', async ({ employment_type, name }) => {
  const user = userEvent.setup();
  const { onOpenChange } = mountSaved({ ...savedItem, employment_type, custom_deductions: [] } as PayrollItem);
  const field = screen.getByRole('textbox', { name });
  await user.click(screen.getByText(name, { selector: 'label', exact: true }));
  expect(document.activeElement).toBe(field);
  expect(screen.getByLabelText('Check Date')).toHaveProperty('type', 'date');
  expect(screen.getByRole('textbox', { name: 'Check Memo' })).toBeTruthy();
  expect(screen.getByRole('spinbutton', { name: 'Qualified Overtime Premium' })).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Cancel' }));
  expect(onOpenChange).toHaveBeenCalledWith(false);
  expect(mocks.update).not.toHaveBeenCalled();
  expect(mocks.recalculate).not.toHaveBeenCalled();
});

it('names repeated earning fields by row and retains imported-hour disabled behavior', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, custom_deductions: [], wage_rate_hours: [
    { employee_wage_rate_id: 1, source_bucket_key: 'carry', label: 'Carryover', rate: 25, regular_hours: 4, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, active: true },
    { employee_wage_rate_id: 1, source_bucket_key: 'current', label: 'Current', rate: 25, regular_hours: 2, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, active: true },
  ] } as PayrollItem);
  const carry = screen.getByRole('textbox', { name: 'Carryover Regular' }) as HTMLInputElement;
  const current = screen.getByRole('textbox', { name: 'Current Regular' }) as HTMLInputElement;
  expect(carry.disabled).toBe(true);
  expect(current.disabled).toBe(true);
  expect([carry.value, current.value]).toEqual(['4', '2']);
  expect(carry.id).not.toBe(current.id);
  await user.click(screen.getAllByText('Holiday', { selector: 'label', exact: true })[1]);
  expect(document.activeElement).toBe(screen.getByRole('textbox', { name: 'Current Holiday' }));
  await user.click(screen.getByRole('button', { name: 'Cancel' }));
  expect(mocks.update).not.toHaveBeenCalled();
});

it('associates repeated adjustment amounts separately and edits only the chosen amount', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, custom_deductions: [], payroll_adjustments: [
    { label: 'Uniform', amount: 3, treatment: 'post_tax_deduction', notes: '', active: true },
    { label: 'Uniform', amount: 2, treatment: 'post_tax_deduction', notes: '', active: true },
  ] } as PayrollItem);
  const first = screen.getByRole('textbox', { name: 'Payroll adjustment 1 amount' }) as HTMLInputElement;
  const second = screen.getByRole('textbox', { name: 'Payroll adjustment 2 amount' }) as HTMLInputElement;
  expect(first.id).not.toBe(second.id);
  expect(screen.getByLabelText('Payroll adjustment 2 amount', { exact: true })).toBe(second);
  await user.clear(second);
  await user.type(second, '4.50');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
  expect(mocks.update.mock.calls[0][2].payroll_adjustments).toEqual([
    { label: 'Uniform', amount: 3, treatment: 'post_tax_deduction', notes: '', active: true },
    { label: 'Uniform', amount: 4.5, treatment: 'post_tax_deduction', notes: '', active: true },
  ]);
});

// The label-association repair is a separate slice. Use existing visible
// placeholders here so these regressions reproduce on the held parent itself.
it.each([
  { field: 'additional_withholding_override', employment_type: 'hourly', placeholder: '25.00' },
  { field: 'withholding_tax_adjustment', employment_type: 'hourly', placeholder: '0.00' },
  { field: 'withholding_tax_override', employment_type: 'hourly', placeholder: 'Auto-calculated' },
  { field: 'salary_override', employment_type: 'salary', placeholder: 'Leave blank for default' },
  { field: 'salary_override', employment_type: 'contractor', placeholder: 'Default: $25.00/period' },
])('keeps a visited blank $employment_type $field optional instead of sending zero', async ({ field, employment_type, placeholder }) => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, employment_type, additional_withholding: 25, custom_deductions: [] } as PayrollItem);
  const input = screen.getByPlaceholderText(placeholder) as HTMLInputElement;
  expect(input.value).toBe('');
  await user.click(input);
  await user.tab();
  expect(input.value).toBe('');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
  expect(mocks.update.mock.calls[0][2][field]).toBeNull();
});

it('continues sending explicit zero overrides and a signed Guam income tax adjustment when those values are entered', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, additional_withholding: 25, custom_deductions: [] } as PayrollItem);
  const extra = screen.getByPlaceholderText('25.00') as HTMLInputElement;
  const adjustment = screen.getByPlaceholderText('0.00') as HTMLInputElement;
  const final = screen.getByPlaceholderText('Auto-calculated') as HTMLInputElement;
  await user.type(extra, '0');
  await user.type(adjustment, '-12.34');
  await user.type(final, '0');
  await user.tab();
  expect(extra.value).toBe('0.00');
  expect(adjustment.value).toBe('-12.34');
  expect(final.value).toBe('0.00');
  await user.type(screen.getByLabelText('Reason for changing Guam income tax override'), 'Correct fixture withholding');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
  expect(mocks.update.mock.calls[0][2]).toMatchObject({
    additional_withholding_override: 0, withholding_tax_adjustment: -12.34, withholding_tax_override: 0,
  });
});

it('clears saved tax overrides back to null and keeps the saved cleared fields blank when reopened and visited', async () => {
  const user = userEvent.setup();
  const item = { ...savedItem, additional_withholding: 25, custom_deductions: [],
    additional_withholding_override: 20, withholding_tax_adjustment: -5, withholding_tax_override: 40 } as PayrollItem;
  const cleared = { ...item, additional_withholding_override: null, withholding_tax_adjustment: null, withholding_tax_override: null } as unknown as PayrollItem;
  const onSaved = vi.fn();
  const onOpenChange = vi.fn();
  mocks.update.mockResolvedValue({ payroll_item: cleared });
  mocks.recalculate.mockResolvedValue({ payroll_item: cleared });
  const view = render(<PayrollItemEditModal open onOpenChange={onOpenChange} payPeriodId={3} item={item} onSaved={onSaved} />);
  for (const placeholder of ['25.00', '0.00', 'Auto-calculated']) {
    const input = screen.getByPlaceholderText(placeholder) as HTMLInputElement;
    await user.clear(input);
    await user.tab();
    expect(input.value).toBe('');
  }
  await user.type(screen.getByLabelText('Reason for changing Guam income tax override'), 'Correct fixture withholding');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(onSaved).toHaveBeenCalledWith(cleared));
  expect(mocks.update.mock.calls[0][2]).toMatchObject({
    additional_withholding_override: null, withholding_tax_adjustment: null, withholding_tax_override: null,
  });
  expect(onOpenChange).toHaveBeenCalledWith(false);
  view.rerender(<PayrollItemEditModal open={false} onOpenChange={onOpenChange} payPeriodId={3} item={cleared} onSaved={onSaved} />);
  view.rerender(<PayrollItemEditModal open onOpenChange={onOpenChange} payPeriodId={3} item={cleared} onSaved={onSaved} />);
  for (const placeholder of ['25.00', '0.00', 'Auto-calculated']) {
    const input = screen.getByPlaceholderText(placeholder) as HTMLInputElement;
    expect(input.value).toBe('');
    await user.click(input);
    await user.tab();
    expect(input.value).toBe('');
  }
  await user.click(screen.getByRole('button', { name: 'Cancel' }));
  expect(mocks.update).toHaveBeenCalledTimes(1);
});

it('retains the existing zero-on-clear behavior for ordinary numeric hours', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, custom_deductions: [] });
  const input = screen.getByText('Regular', { selector: 'label', exact: true }).parentElement?.querySelector('input') as HTMLInputElement;
  expect(input.value).toBe('4');
  await user.clear(input);
  await user.tab();
  expect(input.value).toBe('0');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
  expect(mocks.update.mock.calls[0][2].hours_worked).toBe(0);
});

it('keeps removal confirmation cancellable and announces saving while blocking repeated submissions', async () => {
  const user = userEvent.setup();
  mountSaved();
  await user.click(screen.getByRole('button', { name: 'Remove from Payroll' }));
  expect(screen.getByRole('button', { name: 'Yes, Remove' }).className).toContain('min-h-11');
  expect(screen.getByRole('button', { name: 'No' }).className).toContain('min-h-11');
  await user.click(screen.getByRole('button', { name: 'No' }));
  expect(screen.queryByRole('button', { name: 'Yes, Remove' })).toBeNull();
  mocks.update.mockReturnValue(new Promise(() => {}));
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  const save = screen.getByRole('button', { name: 'Saving and recalculating…' });
  expect(save).toHaveProperty('disabled', true);
  expect(save.getAttribute('aria-busy')).toBe('true');
  expect(screen.getByRole('status').lastElementChild?.textContent).toBe('Saving and recalculating payroll…');
  expect(screen.getByRole('button', { name: 'Cancel' })).toHaveProperty('disabled', true);
});

it("refuses a changed check date outside the pay date's tax year, which W-2GU and year-to-date totals use", async () => {
  const user = userEvent.setup();
  mocks.update.mockResolvedValue({ payroll_item: savedItem });
  mocks.recalculate.mockResolvedValue({ payroll_item: savedItem });
  const onSaved = vi.fn();
  render(<PayrollItemEditModal open onOpenChange={vi.fn()} payPeriodId={3} payDate="2026-12-31" item={savedItem} onSaved={onSaved} />);
  const checkDate = await screen.findByLabelText('Check Date');
  expect(checkDate.getAttribute('min')).toBe('2026-01-01');
  expect(checkDate.getAttribute('max')).toBe('2026-12-31');

  await user.type(checkDate, '2027-01-02');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect(await screen.findByText(/Check date must be in 2026, the year of this payroll's pay date/)).toBeTruthy();
  expect(mocks.update).not.toHaveBeenCalled();

  await user.clear(checkDate);
  await user.type(checkDate, '2026-12-30');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(onSaved).toHaveBeenCalled());
  expect(mocks.update.mock.calls[0][2]).toMatchObject({ check_date: '2026-12-30' });
});

it('keeps an unset check date unset when only hours change, though the pay run shows the printed date', async () => {
  const user = userEvent.setup();
  // As the pay run serializes it: no override, the run's pay date as the printed date.
  const item = { ...savedItem, custom_deductions: [], check_date: null, effective_check_date: '2026-12-31' } as unknown as PayrollItem;
  mountSaved(item);
  const hours = (await screen.findByRole('dialog')).querySelector('input') as HTMLInputElement;
  await user.clear(hours);
  await user.type(hours, '5');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalled());
  expect(mocks.update.mock.calls[0][2]).toMatchObject({ hours_worked: 5, check_date: null });
});

it('refuses hours no paycheck could hold, before saving anything', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, hours_worked: 80, custom_deductions: [] } as PayrollItem);
  await user.click(screen.getByRole('textbox', { name: 'Regular' }));
  await user.keyboard('9080');
  // Said beside the hours at once, not only after Save.
  expect(screen.getByRole('alert').textContent).toContain('9,080 hours is too many for one paycheck');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  expect((await screen.findAllByText(/9,080 hours is too many for one paycheck/)).length).toBeGreaterThan(0);
  expect(mocks.update).not.toHaveBeenCalled();
});

it('allows the hours a month-long payroll can hold', async () => {
  const user = userEvent.setup();
  const monthly = { ...savedItem, hours_worked: 80, custom_deductions: [] } as PayrollItem;
  mocks.update.mockResolvedValue({ payroll_item: monthly });
  mocks.recalculate.mockResolvedValue({ payroll_item: monthly });
  render(<PayrollItemEditModal open onOpenChange={vi.fn()} payPeriodId={3} startDate="2026-12-01" endDate="2026-12-31" item={monthly} onSaved={vi.fn()} />);
  await user.click(screen.getByRole('textbox', { name: 'Regular' }));
  await user.keyboard('400');
  expect(screen.queryByRole('alert')).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update.mock.calls[0]?.[2]).toMatchObject({ hours_worked: 400 }));
});

it('compares split hours with the split hours already saved, so they can always be lowered', async () => {
  const user = userEvent.setup();
  const entry = (label: string) => ({ employee_wage_rate_id: 1, label, rate: 25, regular_hours: 180, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, active: true });
  mountSaved({ ...savedItem, hours_worked: 340, custom_deductions: [], wage_rate_hours: [entry('One'), entry('Two')] } as unknown as PayrollItem);
  await user.click(screen.getByRole('textbox', { name: 'One Regular' }));
  await user.keyboard('170');
  expect(screen.queryByRole('alert')).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalled());
});

it.each([
  { add: true, action: 'Save', autoCalculate: undefined },
  { add: true, action: 'Save & Recalculate', autoCalculate: true },
  { add: false, action: 'Save', autoCalculate: undefined },
  { add: false, action: 'Save & Recalculate', autoCalculate: true },
])('asks before paying newly typed high hours ($add, $action)', async ({ add, action, autoCalculate }) => {
  const user = userEvent.setup();
  const draft = { ...savedItem, hours_worked: 80, overtime_hours: 6, id: add ? undefined : savedItem.id };
  const onSaved = vi.fn();
  const save = add ? mocks.create : mocks.update;
  let finishCancel!: () => void;
  const cancelPending = new Promise<void>(resolve => { finishCancel = resolve; });
  save.mockImplementation(async (...args) => {
    const { confirmHighHours } = args.at(-1);
    if (!await confirmHighHours({ employeeId: 2, name: draft.employee_name, message: '170 hours in 14 days is more than 12 hours a day.' })) {
      await cancelPending;
      throw Object.assign(new Error('Canceled'), { data: { code: 'high_hours_canceled' } });
    }
    return { payroll_item: { ...draft, id: 2, holiday_hours: 84 } };
  });
  render(<PayrollItemEditModal open onOpenChange={vi.fn()} payPeriodId={3} item={draft}
    startDate="2026-12-14" endDate="2026-12-27" onSaved={onSaved} />);
  const holiday = screen.getByRole('textbox', { name: /Holiday/i });
  const editWindow = holiday.closest('[role=dialog]')!;
  await user.type(holiday, '84');
  await user.click(screen.getByRole('button', { name: action }));
  expect(await screen.findByText('170 hours in 14 days is more than 12 hours a day.')).toBeTruthy();
  expect(onSaved).not.toHaveBeenCalled();
  await user.click(screen.getByRole('button', { name: 'Go back and fix' }));
  try {
    await waitFor(() => expect(editWindow.contains(document.activeElement)).toBe(true));
    expect((holiday as HTMLInputElement).value).toBe('84');
  } finally {
    finishCancel();
  }
  await waitFor(() => expect((screen.getByRole('button', { name: action }) as HTMLButtonElement).disabled).toBe(false));
  await user.click(screen.getByRole('button', { name: action }));
  await user.dblClick(await screen.findByRole('button', { name: 'These hours are right' }));
  expect(onSaved).toHaveBeenCalledOnce();
  expect(save).toHaveBeenCalledTimes(2);
  expect(save.mock.calls[1][add ? 1 : 2].holiday_hours).toBe(84);
  expect(save.mock.calls[1][add ? 1 : 2].auto_calculate).toBe(autoCalculate);
  expect(mocks.recalculate).not.toHaveBeenCalled();
});

it('edits a paycheck’s only saved job on its own row, where its PTO is paid from', async () => {
  const user = userEvent.setup();
  mountSaved({ ...savedItem, pto_hours: 8, custom_deductions: [],
    wage_rate_hours: [{ employee_wage_rate_id: 1, label: 'Server', rate: 20, regular_hours: 4, overtime_hours: 0, holiday_hours: 0, pto_hours: 8, is_primary: true, active: true }] } as PayrollItem);
  const pto = screen.getByRole('textbox', { name: 'Server PTO' });
  await user.clear(pto);
  await user.type(pto, '0');
  await user.click(screen.getByRole('button', { name: 'Save & Recalculate' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalled());
  expect(mocks.update.mock.calls[0][2]).toMatchObject({ pto_hours: 0, wage_rate_hours: [{ employee_wage_rate_id: 1, regular_hours: 4, pto_hours: 0 }] });
});
