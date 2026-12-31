// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor, type RenderOptions } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { ExpectedEntriesPanel } from './ExpectedEntriesPanel';
import type { PayPeriod } from '@/types';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });
const mocks = vi.hoisted(() => ({ post: vi.fn(), delete: vi.fn(), addUsualPay: vi.fn() }));
vi.mock('@/services/api', () => ({ default: mocks, payPeriodsApi: { addUsualPay: mocks.addUsualPay } }));
afterEach(() => { cleanup(); vi.clearAllMocks(); });
const period = { id: 1, status: 'draft', expected_entries: { fields: [
  { id: 4, label: 'Manual hours', employee_id: 7, employee_wage_rate_id: 2, wage_rate: '20', kind: 'extra_hours', required: true, allow_none: true, status: 'missing', value: '0' },
], missing_regulars: [{ employee_id: 8, label: 'Regular Worker', resolved: false }], outstanding: ['Manual hours', 'Regular Worker'] } } as PayPeriod;
it('passes a draft panel value to the worksheet calculator without a partial payroll API call or reload', async () => {
  const calculate = vi.fn().mockResolvedValue(undefined);
  const saved = vi.fn();
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={period} disabled={false} onRestore={vi.fn().mockResolvedValue(undefined)} onCalculate={calculate} onSaved={saved} onEnterPay={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('Hours: Manual hours'), { target: { value: '16' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save and calculate' }));
  await waitFor(() => expect(calculate).toHaveBeenCalledWith(period.expected_entries!.fields[0], 16));
  expect(mocks.post).not.toHaveBeenCalled();
  expect(saved).not.toHaveBeenCalled();
});
it('records notes and reuses roster entry for missing regulars', async () => {
  mocks.post.mockResolvedValue({});
  const enter = vi.fn();
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={period} disabled={false} onRestore={vi.fn().mockResolvedValue(undefined)} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={enter} />);
  fireEvent.click(screen.getByRole('button', { name: 'Enter pay: Regular Worker' }));
  expect(enter).toHaveBeenCalledWith(8);
  fireEvent.change(screen.getByLabelText('Note for Manual hours (optional)'), { target: { value: 'Away' } });
  fireEvent.click(screen.getByRole('button', { name: 'None this period' }));
  await waitFor(() => expect(mocks.post).toHaveBeenCalledWith('/admin/pay_periods/1/entry_resolutions', { employee_id: 7, payroll_standing_change_id: 4, note: 'Away' }));
});
it.each(['availability_error', 'inline_save_error'] as const)('blocks unsafe inline writes and explains %s', key => {
  const data = { ...period, expected_entries: { ...period.expected_entries!, fields: [{ ...period.expected_entries!.fields[0], [key]: 'Fix saved setup' }] } };
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={data} disabled={false} onRestore={vi.fn().mockResolvedValue(undefined)} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  expect(screen.getByRole('alert').textContent).toContain('Fix saved setup');
  expect((screen.getByRole('button', { name: 'Save and calculate' }) as HTMLButtonElement).disabled).toBe(true);
});
it('restores excluded fields and regulars while retaining the original reasons', async () => {
  const data = { ...period, expected_entries: { fields: [{ ...period.expected_entries!.fields[0], status: 'excluded' as const, note: 'No work scheduled' }], missing_regulars: [{ employee_id: 8, label: 'Regular Worker', resolved: true, excluded: true, note: 'Client no pay' }], outstanding: [] } };
  const restore = vi.fn().mockResolvedValue({ employee_id: 7, employee_name: 'Manual Worker', restored: [], not_restored: [] });
  const view = render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={data} disabled={false} onRestore={restore} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  expect(screen.getByText(/Excluded this period/)).toBeTruthy();
  expect(screen.getByText('No work scheduled')).toBeTruthy();
  expect(screen.getByText('Client no pay')).toBeTruthy();
  const actions = screen.getAllByRole('button', { name: 'Add back to this run' });
  fireEvent.click(actions[0]);
  await waitFor(() => expect(restore).toHaveBeenCalledWith(7));
  // The controller hands back the result; the panel shows and announces it.
  view.rerender(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={data} disabled={false} onRestore={restore} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()}
    addBackNotice={{ source: 'expected_entries', result: { employee_id: 7, employee_name: 'Manual Worker', restored: [], not_restored: [] }, hoursEntered: false }} />);
  expect(screen.getAllByText("Manual Worker is back. Hours aren't brought back. Enter hours or import again.")).toHaveLength(2);
  await waitFor(() => expect(actions[1]).toHaveProperty('disabled', false));
  fireEvent.click(actions[1]);
  await waitFor(() => expect(restore).toHaveBeenCalledWith(8));
  expect(screen.queryByRole('button', { name: /Undo/ })).toBeNull();
});

it('keeps restore failures visible and permits retry before entering hours', async () => {
  const excluded = { ...period, expected_entries: { ...period.expected_entries!, fields: [{ ...period.expected_entries!.fields[0], status: 'excluded' as const }], missing_regulars: [] } };
  const restore = vi.fn().mockRejectedValueOnce(new Error('Review employment status')).mockResolvedValue(undefined);
  const props = { payPeriod: excluded, disabled: false, onRestore: restore, onCalculate: vi.fn().mockResolvedValue(undefined), onSaved: vi.fn(), onEnterPay: vi.fn() };
  const view = render(<ExpectedEntriesPanel onUnapprove={vi.fn()} {...props} />);
  fireEvent.click(screen.getByRole('button', { name: 'Add back to this run' }));
  await waitFor(() => expect(screen.getByRole('alert').textContent).toContain('Review employment status'));
  fireEvent.click(screen.getByRole('button', { name: 'Add back to this run' }));
  await waitFor(() => expect(restore).toHaveBeenCalledTimes(2));
  view.rerender(<ExpectedEntriesPanel onUnapprove={vi.fn()} {...props} payPeriod={{ ...excluded, expected_entries: { ...excluded.expected_entries, fields: [{ ...excluded.expected_entries.fields[0], status: 'missing' }] } }} />);
  fireEvent.change(screen.getByLabelText('Hours: Manual hours'), { target: { value: '16' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save and calculate' }));
  await waitFor(() => expect(props.onCalculate).toHaveBeenCalledWith(expect.objectContaining({ employee_id: 7 }), 16));
});
it.each(['committed'] as const)('hides expected-entry actions for %s runs', status => {
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={{ ...period, status }} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  expect(screen.queryByRole('region', { name: 'Expected entries' })).toBeNull();
});

it('offers amount-free resolutions and undo on approved runs while pay entry requires unapproval', async () => {
  mocks.post.mockResolvedValue({}); mocks.delete.mockResolvedValue({});
  const saved = vi.fn().mockResolvedValue(undefined), unapprove = vi.fn();
  const props = { disabled: false, onSaved: saved, onUnapprove: unapprove, onEnterPay: vi.fn(), onCalculate: vi.fn(), onRestore: vi.fn() };
  const view = render(<ExpectedEntriesPanel {...props} payPeriod={{ ...period, status: 'approved' }} />);
  expect(screen.getByText('To enter pay, unapprove first.')).toBeTruthy();
  expect(screen.queryByRole('spinbutton')).toBeNull();
  expect(screen.queryByRole('button', { name: 'Save and calculate' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Enter pay: Regular Worker' })).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'None this period' }));
  await waitFor(() => expect(mocks.post).toHaveBeenCalledWith('/admin/pay_periods/1/entry_resolutions', expect.objectContaining({ payroll_standing_change_id: 4 })));
  await waitFor(() => expect(screen.getByRole('button', { name: /Not paid this time/ })).toHaveProperty('disabled', false));
  fireEvent.click(screen.getByRole('button', { name: /Not paid this time/ }));
  await waitFor(() => expect(mocks.post).toHaveBeenCalledWith('/admin/pay_periods/1/entry_resolutions', expect.objectContaining({ employee_id: 8 })));
  await waitFor(() => expect(saved).toHaveBeenCalledTimes(2));
  view.rerender(<ExpectedEntriesPanel {...props} payPeriod={{ ...period, status: 'approved', expected_entries: { fields: [{ ...period.expected_entries!.fields[0], status: 'none' }], missing_regulars: [{ employee_id: 8, label: 'Regular Worker', resolved: true }], outstanding: [] } }} />);
  fireEvent.click(screen.getByRole('button', { name: 'Undo none for Manual hours' }));
  await waitFor(() => expect(mocks.delete).toHaveBeenCalledWith('/admin/pay_periods/1/entry_resolutions', { data: expect.objectContaining({ payroll_standing_change_id: 4 }) }));
  await waitFor(() => expect(screen.getByRole('button', { name: 'Undo not paid for Regular Worker' })).toHaveProperty('disabled', false));
  fireEvent.click(screen.getByRole('button', { name: 'Undo not paid for Regular Worker' }));
  await waitFor(() => expect(mocks.delete).toHaveBeenCalledWith('/admin/pay_periods/1/entry_resolutions', { data: expect.objectContaining({ employee_id: 8 }) }));
  await waitFor(() => expect(saved).toHaveBeenCalledTimes(4));
  expect(screen.queryByRole('button', { name: 'Unapprove to enter pay' })).toBeNull();
  view.rerender(<ExpectedEntriesPanel {...props} payPeriod={{ ...period, status: 'approved' }} />);
  fireEvent.click(screen.getByRole('button', { name: 'Unapprove to enter pay' }));
  expect(unapprove).toHaveBeenCalledOnce();
});

it('does not prompt for unapproval when approved fields are filled and no entries are outstanding', () => {
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} disabled={false} payPeriod={{ ...period, status: 'approved', expected_entries: { fields: [{ ...period.expected_entries!.fields[0], status: 'filled', value: '16' }], missing_regulars: [], outstanding: [] } }} />);
  expect(screen.getByText('All expected entries are resolved.')).toBeTruthy();
  expect(screen.queryByText('To enter pay, unapprove first.')).toBeNull();
  expect(screen.queryByRole('button', { name: 'Unapprove to enter pay' })).toBeNull();
});

it('shows busy calculation feedback, preserves the entered value after failure, and permits retry', async () => {
  let fail!: (error: Error) => void;
  const calculate = vi.fn().mockImplementationOnce(() => new Promise((_, reject) => { fail = reject; })).mockResolvedValue(undefined);
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={period} disabled={false} onRestore={vi.fn()} onCalculate={calculate} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('Hours: Manual hours'), { target: { value: '16' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save and calculate' }));
  const busy = screen.getByRole('button', { name: 'Saving and calculating…' });
  expect(busy).toHaveProperty('disabled', true);
  expect(busy.getAttribute('aria-busy')).toBe('true');
  expect(screen.getByRole('status').getAttribute('aria-live')).toBe('polite');
  expect(screen.getByRole('status').lastElementChild?.textContent).toContain('Saving and calculating payroll…');
  fireEvent.click(busy);
  expect(calculate).toHaveBeenCalledOnce();
  fail(new Error('Synthetic calculation failed'));
  await waitFor(() => expect(screen.getByRole('alert').textContent).toContain('Synthetic calculation failed'));
  expect(screen.getByLabelText('Hours: Manual hours')).toHaveProperty('value', '16');
  fireEvent.click(screen.getByRole('button', { name: 'Save and calculate' }));
  await waitFor(() => expect(calculate).toHaveBeenCalledTimes(2));
});

it('shows add-back feedback only on the selected employee while all other writes wait', async () => {
  const excluded = { ...period, expected_entries: { ...period.expected_entries!, fields: [{ ...period.expected_entries!.fields[0], status: 'excluded' as const }] } };
  const restore = vi.fn().mockReturnValue(new Promise(() => {}));
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={excluded} disabled={false} onRestore={restore} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Add back to this run' }));
  expect(screen.getByRole('button', { name: 'Adding back…' }).getAttribute('aria-busy')).toBe('true');
  expect(screen.getByRole('button', { name: /Not paid this time/ })).toHaveProperty('disabled', true);
  expect(screen.getByRole('status').lastElementChild?.textContent).toBe('Adding employee back to this run…');
});

it('shows a saved add-back in the worker row, announces a fresh one, and keeps the live region mounted', async () => {
  const excluded = { ...period, expected_entries: { ...period.expected_entries!, fields: [{ ...period.expected_entries!.fields[0], status: 'excluded' as const }], missing_regulars: [] } };
  const result = { employee_id: 7, employee_name: 'Avery Monroe', import_id: 3,
    restored: [{ key: 'loan', kind: 'loan' as const, label: 'Loan', amount: '150.0' }],
    not_restored: [{ key: 'tips', kind: 'tips' as const, label: 'Tips', amount: '20.0', enter_by_hand: true, reason: 'The import was replaced by newer files. Enter them under Hours → Tips & Deductions.' }] };
  const props = { onUnapprove: vi.fn(), disabled: false, onRestore: vi.fn().mockResolvedValue(result), onCalculate: vi.fn(), onSaved: vi.fn(), onEnterPay: vi.fn() };
  const view = render(<ExpectedEntriesPanel {...props} payPeriod={excluded} />);
  const live = screen.getByTestId('add-back-announcement');
  expect(live.getAttribute('aria-live')).toBe('polite');
  expect(live.textContent).toBe('');
  fireEvent.click(screen.getByRole('button', { name: 'Add back to this run' }));
  await waitFor(() => expect(props.onRestore).toHaveBeenCalledWith(7));
  // After the reload: the server lists the add-back, which survives a page refresh.
  const reloaded = { ...excluded, expected_entries: { ...excluded.expected_entries, fields: [{ ...excluded.expected_entries.fields[0], status: 'missing' as const }],
    added_back: [{ ...result, hours_entered: false }] } };
  view.rerender(<ExpectedEntriesPanel {...props} payPeriod={reloaded} addBackNotice={{ source: 'expected_entries', result, hoursEntered: false }} />);
  expect(screen.getByTestId('add-back-announcement')).toBe(live);
  expect(live.textContent).toBe("Avery Monroe is back. Restored from the import: Loan $150.00. Hours aren't brought back. Enter hours, then calculate.");
  const row = screen.getByLabelText('Hours: Manual hours').closest('div.border-t');
  expect(row?.textContent).toContain('Restored from the import: Loan $150.00.');
  expect(row?.textContent).toContain('Tips $20.00: The import was replaced by newer files. Enter them under Hours → Tips & Deductions.');
  // Hours saved; the tips still need entering, so the notice stays with the new next step.
  view.rerender(<ExpectedEntriesPanel {...props} payPeriod={{ ...reloaded, expected_entries: { ...reloaded.expected_entries, fields: [{ ...reloaded.expected_entries.fields[0], status: 'filled' as const, value: '40' }],
    added_back: [{ ...result, hours_entered: true }] } }} />);
  expect(screen.getByText('Avery Monroe is back. Restored from the import: Loan $150.00. Hours are entered.')).toBeTruthy();
});

it('shows the add-back result when the reload after it failed', () => {
  const excluded = { ...period, expected_entries: { ...period.expected_entries!, fields: [{ ...period.expected_entries!.fields[0], status: 'excluded' as const }], missing_regulars: [] } };
  const result = { employee_id: 7, employee_name: 'Avery Monroe', restored: [],
    not_restored: [{ key: 'loan', kind: 'loan' as const, label: 'Loan', amount: '150.0', enter_by_hand: true, reason: 'The import was replaced by newer files. Apply the current import review, or enter it by hand. Enter it under Hours → Tips & Deductions.' }] };
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={excluded} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()}
    addBackNotice={{ source: 'expected_entries', result, hoursEntered: false }} />);
  expect(screen.getByRole('listitem').textContent).toBe('Loan $150.00: The import was replaced by newer files. Apply the current import review, or enter it by hand. Enter it under Hours → Tips & Deductions.');
});

it('offers an honest no-hours answer for a usually-paid worker added back with import amounts', async () => {
  mocks.post.mockResolvedValue({}); mocks.delete.mockResolvedValue({});
  const awaiting = { ...period, expected_entries: { fields: [], missing_regulars: [{ employee_id: 8, label: 'Regular Worker', resolved: false, awaiting_hours: true }], outstanding: ['Regular Worker'] } };
  const props = { onUnapprove: vi.fn(), disabled: false, onRestore: vi.fn(), onCalculate: vi.fn(), onSaved: vi.fn().mockResolvedValue(undefined), onEnterPay: vi.fn() };
  const view = render(<ExpectedEntriesPanel {...props} payPeriod={awaiting} />);
  expect(screen.queryByRole('button', { name: /Not paid this time/ })).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'No hours this period' }));
  await waitFor(() => expect(mocks.post).toHaveBeenCalledWith('/admin/pay_periods/1/entry_resolutions', { employee_id: 8, payroll_standing_change_id: undefined, note: '' }));
  view.rerender(<ExpectedEntriesPanel {...props} payPeriod={{ ...awaiting, expected_entries: { ...awaiting.expected_entries, missing_regulars: [{ ...awaiting.expected_entries.missing_regulars[0], resolved: true }], outstanding: [] } }} />);
  expect(screen.getByText('Regular Worker · No hours this period')).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Undo no hours for Regular Worker' })).toBeTruthy();
});

const imported = { id: 1, status: 'calculated', client_files: { period_id: 3, revision: 1, submission_id: 5, submitted_at: '2027-01-11T01:00:00Z', status: 'imported', blocks_calculation: false },
  expected_entries: { fields: [], missing_regulars: [
    { employee_id: 21, label: 'Grace Steady', resolved: false, salaried: true, usual_pay: true },
    { employee_id: 22, label: 'Mia Variable', resolved: false, salaried: true, usual_pay: false },
  ], outstanding: ['Grace Steady', 'Mia Variable'], people: { in_run: 23, expected: 25 } } } as unknown as PayPeriod;

it('says who is missing from the files at the top, and adds usual pay only where offered', async () => {
  mocks.addUsualPay.mockResolvedValue({ pay_period: imported, results: { success: [], skipped: [], errors: [] } });
  const saved = vi.fn().mockResolvedValue(undefined);
  const enter = vi.fn();
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={imported} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={saved} onEnterPay={enter} />);
  const headline = screen.getByTestId('people-in-run');
  expect(headline.textContent).toContain('23 of 25 people are in this payroll.');
  expect(headline.textContent).toContain('Not in the files: Grace Steady (salaried), Mia Variable (salaried).');
  // Said before the click: it recalculates the run and keeps what's entered.
  expect(screen.getByText('Add their usual pay recalculates this payroll. Everyone’s entered hours and rates stay as they are.')).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Add their usual pay: Mia Variable' })).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Enter pay: Mia Variable' }));
  expect(enter).toHaveBeenCalledWith(22);
  expect(screen.getByRole('button', { name: 'Not paid this time: Grace Steady' })).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Add their usual pay: Grace Steady' }));
  await waitFor(() => expect(mocks.addUsualPay).toHaveBeenCalledWith(1, [21]));
  await waitFor(() => expect(saved).toHaveBeenCalled());
  expect(await screen.findByText("Added Grace Steady's usual pay and recalculated.")).toBeTruthy();
});

it('shows why usual pay could not be added and keeps the person missing', async () => {
  mocks.addUsualPay.mockResolvedValue({ pay_period: imported, results: { success: [], skipped: [], errors: [{ employee_id: 21, name: 'Grace Steady', error: 'W-4 is missing' }] } });
  const saved = vi.fn().mockResolvedValue(undefined);
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={imported} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={saved} onEnterPay={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Add their usual pay: Grace Steady' }));
  expect(await screen.findByText('Grace Steady: W-4 is missing')).toBeTruthy();
  // The rest of the run was recalculated, so the page reloads before the error shows.
  expect(saved).toHaveBeenCalled();
  expect(screen.getByText(/Grace Steady \(salaried\) · Missing/)).toBeTruthy();
});

it('says so when a second tab or click already added them', async () => {
  mocks.addUsualPay.mockRejectedValue(new Error('Grace Steady is already in this payroll. Reload to see their pay.'));
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={imported} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Add their usual pay: Grace Steady' }));
  expect(await screen.findByText('Grace Steady is already in this payroll. Reload to see their pay.')).toBeTruthy();
});

it('does not explain the recalculation on an approved payroll, where the button is not offered', () => {
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={{ ...imported, status: 'approved' }} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  expect(screen.queryByText('Add their usual pay recalculates this payroll. Everyone’s entered hours and rates stay as they are.')).toBeNull();
});

it('says why usual pay is not offered, and names who is owed an entry or has no hours or pay', () => {
  const partial = { ...imported, expected_entries: { ...imported.expected_entries!,
    people: { in_run: 21, expected: 25, owed: ['Morgan Owner · Pay this period'], no_hours_or_pay: ['Pat Idle'] },
    missing_regulars: [{ employee_id: 21, label: 'Grace Steady', resolved: false, salaried: true, usual_pay: false, pay_note: 'Started Dec 25. Enter the amount for the days worked.' }] } } as PayPeriod;
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={partial} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  const headline = screen.getByTestId('people-in-run').textContent;
  expect(headline).toContain('21 of 25 people are in this payroll.');
  expect(headline).toContain('Still to enter: Morgan Owner · Pay this period.');
  expect(headline).toContain('In the run with no hours or pay: Pat Idle.');
  expect(screen.getByText('Started Dec 25. Enter the amount for the days worked.')).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Add their usual pay: Grace Steady' })).toBeNull();
  expect(screen.queryByText('Add their usual pay recalculates this payroll. Everyone’s entered hours and rates stay as they are.')).toBeNull();
  expect(screen.getByRole('button', { name: 'Enter pay: Grace Steady' })).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Not paid this time: Grace Steady' })).toBeTruthy();
});

it('offers only "Not paid this time" for someone this payroll cannot pay', () => {
  const note = 'Starts Jan 20, after these dates. Choose "Not paid this time".';
  const away = { ...imported, expected_entries: { ...imported.expected_entries!,
    missing_regulars: [{ employee_id: 21, label: 'Grace Steady', resolved: false, salaried: true, usual_pay: false, can_enter_pay: false, pay_note: note }] } } as PayPeriod;
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={away} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  expect(screen.getByText(note)).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Enter pay: Grace Steady' })).toBeNull();
  expect(screen.getByRole('button', { name: 'Not paid this time: Grace Steady' })).toBeTruthy();
});

it('says "Not in this payroll yet" and hides the headline once everyone is answered', () => {
  const manual = { ...imported, client_files: null };
  const view = render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={manual} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  expect(screen.getByTestId('people-in-run').textContent).toContain('Not in this payroll yet: Grace Steady (salaried)');
  const answered = { ...manual, expected_entries: { ...manual.expected_entries!, outstanding: [], people: { in_run: 23, expected: 23 },
    missing_regulars: manual.expected_entries!.missing_regulars.map(row => ({ ...row, resolved: true, usual_pay: false })) } };
  view.rerender(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={answered} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  expect(screen.queryByTestId('people-in-run')).toBeNull();
});

it('says the payroll is waiting for the client, and takes None only with a reason', async () => {
  mocks.post.mockResolvedValue({});
  const entries = period.expected_entries!;
  const data = { ...period, expected_entries: { ...entries, fields: [{ ...entries.fields[0], required: false, waiting_label: "Waiting for Avery Sample's hours" }], missing_regulars: [], outstanding: ["Waiting for Avery Sample's hours"] } } as PayPeriod;
  render(<ExpectedEntriesPanel onUnapprove={vi.fn()} payPeriod={data} disabled={false} onRestore={vi.fn()} onCalculate={vi.fn()} onSaved={vi.fn()} onEnterPay={vi.fn()} />);
  expect(screen.getByText("Resolve these entries before approval: Waiting for Avery Sample's hours")).toBeTruthy();
  expect(screen.getByText("Manual hours · Waiting for Avery Sample's hours (optional)")).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'None this period' }));
  expect(screen.getByRole('alert').textContent).toContain('Write why there’s none');
  expect(mocks.post).not.toHaveBeenCalled();
  fireEvent.change(screen.getByLabelText('Why there’s none for Manual hours'), { target: { value: 'Did not work' } });
  fireEvent.click(screen.getByRole('button', { name: 'None this period' }));
  await waitFor(() => expect(mocks.post).toHaveBeenCalledWith('/admin/pay_periods/1/entry_resolutions', { employee_id: 7, payroll_standing_change_id: 4, note: 'Did not work' }));
});
