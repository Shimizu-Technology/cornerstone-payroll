// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { SavedPaymentPicker, type SavedPaymentPickerProps } from './SavedPaymentPicker';

const mocks = vi.hoisted(() => ({ templates: vi.fn(), payees: vi.fn(), prefill: vi.fn() }));
vi.mock('@/services/check-payees', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/check-payees')>()),
  checkPaymentTemplatesApi: { list: mocks.templates, prefill: mocks.prefill },
  checkPayeesApi: { list: mocks.payees },
}));

// Fictional client data only.
const template = (id: number, name: string, payeeId: number, payeeName: string, extra: Record<string, unknown> = {}) => ({
  id, name, check_payee_id: payeeId, payee_name: payeeName, payee_active: true, check_type: 'grt', payment_period_type: 'month',
  memo_pattern: 'GRT {Month} {Year}', memo_example: 'GRT November 2026', default_description: null,
  active: true, deactivated_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
});
const payee = (id: number, name: string, extra: Record<string, unknown> = {}) => ({
  id, name, default_check_type: null, active: true, deactivated_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
});
const prefill = (overrides: Record<string, unknown> = {}) => ({
  check_payment_template_id: 1, check_payee_id: 10, payable_to: 'Treasurer of Guam', check_type: 'grt',
  payment_period_type: 'month', tax_year: 2026, tax_month: 11, tax_quarter: null,
  memo: 'GRT November 2026', description: null, period_defaulted: true, ...overrides,
});

beforeEach(() => {
  vi.clearAllMocks();
  mocks.templates.mockResolvedValue({
    check_payment_templates: [
      template(1, 'Monthly GRT', 10, 'Treasurer of Guam'),
      template(2, 'Retired template', 10, 'Treasurer of Guam', { active: false }),
      template(3, 'Template on a retired payee', 12, 'Old Vendor', { payee_active: false }),
    ],
    memo_placeholders: [], can_manage: true,
  });
  mocks.payees.mockResolvedValue({
    check_payees: [
      payee(10, 'Treasurer of Guam', { default_check_type: 'grt' }),
      payee(11, 'Island Power Co', { default_check_type: 'vendor' }),
      payee(12, 'Old Vendor', { active: false }),
    ],
    can_manage: true,
  });
  mocks.prefill.mockResolvedValue({ prefill: prefill() });
});
afterEach(cleanup);

function renderPicker(props: Partial<SavedPaymentPickerProps> = {}) {
  const onPick = vi.fn();
  const onClear = vi.fn();
  const view = render(
    <MemoryRouter>
      <SavedPaymentPicker companyId={7} applied={null} onPick={onPick} onClear={onClear} {...props} />
    </MemoryRouter>,
  );
  return { onPick, onClear, ...view };
}

const field = () => screen.getByRole('combobox', { name: 'Start from a saved payee or template' });
const optionNames = () => screen.getAllByRole('option').map((option) => option.textContent);

describe('SavedPaymentPicker', () => {
  it('lists only active templates and payees, pinned to the current client', async () => {
    const user = userEvent.setup();
    renderPicker();
    await waitFor(() => expect(mocks.payees).toHaveBeenCalled());
    expect(mocks.templates).toHaveBeenCalledWith({ companyId: 7 });
    expect(mocks.payees).toHaveBeenCalledWith({ companyId: 7 });
    await user.click(field());

    const list = await screen.findByRole('listbox');
    expect(within(list).getByRole('group', { name: 'Templates' })).toBeTruthy();
    expect(within(list).getByRole('group', { name: 'Saved payees' })).toBeTruthy();
    const names = optionNames();
    expect(names).toHaveLength(3);
    expect(names[0]).toContain('Monthly GRT');
    expect(names[0]).toContain('Memo “GRT November 2026”');
    expect(names.join(' ')).not.toContain('Retired template');
    expect(names.join(' ')).not.toContain('Old Vendor');
  });

  it('calls a Treasury payment what the rest of the page calls it', async () => {
    mocks.templates.mockResolvedValue({ check_payment_templates: [
      template(4, 'Payroll deposit', 13, 'United States Treasury', { check_type: 'tax_deposit', payment_period_type: 'none', memo_example: null }),
    ], memo_placeholders: [], can_manage: true });
    mocks.payees.mockResolvedValue({ check_payees: [
      payee(13, 'United States Treasury', { default_check_type: 'tax_deposit' }), payee(10, 'Treasurer of Guam', { default_check_type: 'tax_deposit' }),
    ], can_manage: true });
    const user = userEvent.setup();
    renderPicker();
    await user.click(field());
    await screen.findByRole('option', { name: /Payroll deposit/ });
    expect(optionNames()).toEqual([
      'Payroll depositUnited States Treasury · Federal payroll tax payment',
      'Treasurer of GuamPayee · Income tax payment', 'United States TreasuryPayee · Federal payroll tax payment',
    ]);
  });

  it('searches templates by name or payee, and payees by name', async () => {
    const user = userEvent.setup();
    renderPicker();
    await user.type(field(), 'power');
    await waitFor(() => expect(optionNames()).toHaveLength(1));
    expect(optionNames()[0]).toContain('Island Power Co');

    await user.clear(field());
    await user.type(field(), 'treasurer');
    await waitFor(() => expect(optionNames()).toHaveLength(2));

    await user.clear(field());
    await user.type(field(), 'zzz');
    expect(await screen.findByText('Nothing saved matches “zzz”.')).toBeTruthy();
  });

  it('picks with the keyboard: arrows move, Enter picks a payee', async () => {
    const user = userEvent.setup();
    const { onPick } = renderPicker();
    await waitFor(() => expect(mocks.payees).toHaveBeenCalled());
    field().focus();
    await waitFor(() => expect(screen.getAllByRole('option')).toHaveLength(3));
    // Templates first, then payees by name: Monthly GRT, Island Power Co, Treasurer of Guam.
    await user.keyboard('{ArrowDown}{ArrowDown}{ArrowUp}');
    expect(field().getAttribute('aria-activedescendant')).toBe(screen.getAllByRole('option')[1].id);
    expect(screen.getAllByRole('option')[1].getAttribute('aria-selected')).toBe('true');
    await user.keyboard('{Enter}');
    expect(onPick).toHaveBeenCalledWith({ kind: 'payee', payee: expect.objectContaining({ id: 11, name: 'Island Power Co' }) });
    expect(screen.queryByRole('listbox')).toBeNull();
  });

  it('asks the server to fill in a template, then hands the fields to the form', async () => {
    const user = userEvent.setup();
    const { onPick } = renderPicker();
    await user.click(field());
    await user.click(await screen.findByRole('option', { name: /Monthly GRT/ }));
    await waitFor(() => expect(onPick).toHaveBeenCalledTimes(1));
    expect(mocks.prefill).toHaveBeenCalledWith(1, {}, expect.objectContaining({ companyId: 7 }));
    expect(onPick.mock.calls[0][0]).toMatchObject({ kind: 'template', template: { id: 1 }, prefill: { memo: 'GRT November 2026' } });
  });

  it('fills in nothing when the template now belongs to another payee', async () => {
    mocks.prefill.mockResolvedValue({ prefill: prefill({ check_payee_id: 99, payable_to: 'Someone Else' }) });
    const user = userEvent.setup();
    const { onPick } = renderPicker();
    await user.click(field());
    await user.click(await screen.findByRole('option', { name: /Monthly GRT/ }));
    expect(await screen.findByText(/This template changed since the list loaded/)).toBeTruthy();
    expect(onPick).not.toHaveBeenCalled();
    expect(screen.getByRole('button', { name: 'Refresh list' })).toBeTruthy();
  });

  it('fills in nothing when the template was edited since the list loaded', async () => {
    mocks.prefill.mockResolvedValue({ prefill: prefill({ memo: 'BPT November 2026' }) });
    const user = userEvent.setup();
    const { onPick } = renderPicker();
    await user.click(field());
    await user.click(await screen.findByRole('option', { name: /Monthly GRT/ }));
    expect(await screen.findByText(/This template changed since the list loaded/)).toBeTruthy();
    expect(onPick).not.toHaveBeenCalled();

    mocks.prefill.mockResolvedValue({ prefill: prefill({ payment_period_type: 'quarter', tax_month: null, tax_quarter: 4 }) });
    await user.click(field());
    await user.click(await screen.findByRole('option', { name: /Monthly GRT/ }));
    await waitFor(() => expect(mocks.prefill).toHaveBeenCalledTimes(2));
    expect(onPick).not.toHaveBeenCalled();
  });

  it('keeps the highlighted option when the form re-renders with the same pick', async () => {
    const user = userEvent.setup();
    const props = { applied: { kind: 'payee' as const, id: 11, label: 'Island Power Co' } };
    const { rerender, onPick, onClear } = renderPicker(props);
    await waitFor(() => expect(mocks.payees).toHaveBeenCalled());
    await user.click(field());
    await waitFor(() => expect(screen.getAllByRole('option')).toHaveLength(3));
    expect(screen.getAllByRole('option')[1].getAttribute('aria-selected')).toBe('true');
    await user.keyboard('{ArrowDown}');
    // A new object for the same pick, as a parent re-render passes.
    rerender(
      <MemoryRouter>
        <SavedPaymentPicker companyId={7} applied={{ kind: 'payee', id: 11, label: 'Island Power Co' }} onPick={onPick} onClear={onClear} />
      </MemoryRouter>,
    );
    expect(screen.getAllByRole('option')[2].getAttribute('aria-selected')).toBe('true');
  });

  it('drops a template still loading once the form is held for saving', async () => {
    let resolve!: (value: unknown) => void;
    mocks.prefill.mockReturnValue(new Promise((done) => { resolve = done; }));
    const user = userEvent.setup();
    const { onPick, onClear, rerender } = renderPicker();
    await user.click(field());
    await user.click(await screen.findByRole('option', { name: /Monthly GRT/ }));
    expect(await screen.findByText('Filling in from “Monthly GRT”…')).toBeTruthy();
    expect(document.activeElement).toBe(field());
    rerender(
      <MemoryRouter>
        <SavedPaymentPicker companyId={7} applied={null} onPick={onPick} onClear={onClear} disabled />
      </MemoryRouter>,
    );
    resolve({ prefill: prefill() });
    await new Promise((done) => setTimeout(done, 0));
    expect(onPick).not.toHaveBeenCalled();
    expect(screen.queryByText('Filling in from “Monthly GRT”…')).toBeNull();
    // The dropped template's name doesn't stay in the field.
    expect((field() as HTMLInputElement).value).toBe('');
  });

  it('lets browser shortcuts through while a template loads, and holds Enter', async () => {
    mocks.prefill.mockReturnValue(new Promise(() => {}));
    const user = userEvent.setup();
    renderPicker();
    await user.click(field());
    await user.click(await screen.findByRole('option', { name: /Monthly GRT/ }));
    expect(await screen.findByText('Filling in from “Monthly GRT”…')).toBeTruthy();
    expect(fireEvent.keyDown(field(), { key: 'r', metaKey: true })).toBe(true);
    expect(fireEvent.keyDown(field(), { key: 'Escape' })).toBe(true);
    expect(fireEvent.keyDown(field(), { key: 'Enter' })).toBe(false);
  });

  it('says nothing was filled in when the server refuses the template', async () => {
    mocks.prefill.mockRejectedValue(new ApiError('Unprocessable', 422, undefined, { errors: ["This template's saved payee is deactivated"] }));
    const user = userEvent.setup();
    const { onPick } = renderPicker();
    await user.click(field());
    await user.click(await screen.findByRole('option', { name: /Monthly GRT/ }));
    expect(await screen.findByText("Nothing was filled in. This template's saved payee is deactivated")).toBeTruthy();
    expect(onPick).not.toHaveBeenCalled();
  });

  it('drops a template answer when the form closes while it loads', async () => {
    let resolve!: (value: unknown) => void;
    mocks.prefill.mockReturnValue(new Promise((done) => { resolve = done; }));
    const user = userEvent.setup();
    const { onPick, rerender } = renderPicker({ applied: { kind: 'payee', id: 11, label: 'Island Power Co' } });
    await user.click(field());
    await user.clear(field());
    await user.click(await screen.findByRole('option', { name: /Monthly GRT/ }));
    expect(await screen.findByText('Filling in from “Monthly GRT”…')).toBeTruthy();
    // While it loads the field is held; unmounting (the form closing) aborts it.
    rerender(<MemoryRouter><div /></MemoryRouter>);
    resolve({ prefill: prefill() });
    await new Promise((done) => setTimeout(done, 0));
    expect(onPick).not.toHaveBeenCalled();
  });

  it('shows the pick with a Clear button that asks the form to clear', async () => {
    const user = userEvent.setup();
    const { onClear } = renderPicker({ applied: { kind: 'template', id: 1, label: 'Monthly GRT' }, note: 'Filled in Payable to.' });
    expect((field() as HTMLInputElement).value).toBe('Monthly GRT');
    expect(screen.getByRole('status').textContent).toBe('Filled in Payable to.');
    await user.click(screen.getByRole('button', { name: 'Clear Monthly GRT' }));
    expect(onClear).toHaveBeenCalledTimes(1);
  });

  it('keeps the pick shown after a search is abandoned with Escape', async () => {
    const user = userEvent.setup();
    renderPicker({ applied: { kind: 'payee', id: 11, label: 'Island Power Co' } });
    await user.clear(field());
    await user.type(field(), 'tre');
    await user.keyboard('{Escape}');
    expect((field() as HTMLInputElement).value).toBe('Island Power Co');
    expect(screen.queryByRole('listbox')).toBeNull();
  });

  it('points to the saved payees page when nothing is saved yet', async () => {
    mocks.templates.mockResolvedValue({ check_payment_templates: [], memo_placeholders: [], can_manage: true });
    mocks.payees.mockResolvedValue({ check_payees: [], can_manage: true });
    renderPicker();
    expect(await screen.findByRole('link', { name: 'Saved payees & templates' })).toBeTruthy();
  });

  it('reports a list that could not load, with Try again', async () => {
    mocks.payees.mockRejectedValueOnce(new ApiError('Forbidden', 403));
    const user = userEvent.setup();
    renderPicker();
    expect(await screen.findByRole('button', { name: 'Try again' })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull());
    expect(mocks.payees).toHaveBeenCalledTimes(2);
  });

  it('holds the field while the form is saving', () => {
    renderPicker({ disabled: true, applied: { kind: 'payee', id: 11, label: 'Island Power Co' } });
    expect((field() as HTMLInputElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'Clear Island Power Co' }) as HTMLButtonElement).disabled).toBe(true);
  });
});
