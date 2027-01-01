// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { TemplatePicker } from './TemplatePicker';

const mocks = vi.hoisted(() => ({ list: vi.fn(), prefill: vi.fn() }));
vi.mock('@/services/check-payees', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/check-payees')>()),
  checkPaymentTemplatesApi: { list: mocks.list, prefill: mocks.prefill },
}));

const template = (id: number, name: string, payeeId: number, payeeName: string, kind = 'month', extra: Record<string, unknown> = {}) => ({
  id, name, check_payee_id: payeeId, payee_name: payeeName, payee_active: true, check_type: 'grt', payment_period_type: kind,
  memo_pattern: '{Month} {Year} GRT', memo_example: 'November 2026 GRT', default_description: 'Gross receipts tax',
  active: true, deactivated_at: null, lock_version: 0, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
});

const prefill = (overrides: Record<string, unknown> = {}) => ({
  check_payment_template_id: 1, check_payee_id: 1, payable_to: 'Treasurer of Guam', check_type: 'grt',
  payment_period_type: 'month', tax_year: 2026, tax_month: 11, tax_quarter: null,
  memo: 'November 2026 GRT', description: 'Gross receipts tax', period_defaulted: true, ...overrides,
});

beforeEach(() => {
  vi.clearAllMocks();
  mocks.list.mockResolvedValue({
    check_payment_templates: [
      template(1, 'GRT monthly', 1, 'Treasurer of Guam'),
      template(2, 'Power bill', 2, 'Island Power Co', 'none', { check_type: 'vendor', memo_pattern: null, memo_example: null }),
      template(3, 'Old template', 1, 'Treasurer of Guam', 'month', { active: false }),
    ],
    memo_placeholders: ['{Month}', '{Quarter}', '{Year}'],
    can_manage: false,
  });
  mocks.prefill.mockResolvedValue({ prefill: prefill() });
});
afterEach(cleanup);

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => { resolve = done; });
  return { promise, resolve };
}

const picker = () => screen.getByLabelText('Start from a template') as HTMLSelectElement;

describe('TemplatePicker', () => {
  it('offers active templates grouped by payee and prefills the default period', async () => {
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    const groups = Array.from(picker().querySelectorAll('optgroup')).map((group) => [group.label, Array.from(group.children).map((option) => option.textContent)]);
    expect(groups).toEqual([['Island Power Co', ['Power bill']], ['Treasurer of Guam', ['GRT monthly']]]);

    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect(onPrefill).toHaveBeenCalledWith(expect.objectContaining({ payable_to: 'Treasurer of Guam', memo: 'November 2026 GRT' })));
    expect(mocks.prefill).toHaveBeenCalledWith(1, {}, expect.anything());
    expect(await screen.findByText(/Memo “November 2026 GRT”/)).toBeTruthy();
    expect(screen.getByText(/Set to the last full month/)).toBeTruthy();
    expect((screen.getByLabelText('Month') as HTMLSelectElement).value).toBe('11');
  });

  it('calls a Treasury payment what the rest of the page calls it', async () => {
    mocks.prefill.mockResolvedValue({ prefill: prefill({ payable_to: 'Treasurer of Guam', check_type: 'tax_deposit' }) });
    render(<TemplatePicker onPrefill={vi.fn()} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    expect(await screen.findByText(/^Income tax payment to Treasurer of Guam/)).toBeTruthy();
    cleanup();

    mocks.list.mockResolvedValue({ check_payment_templates: [template(5, 'Payroll deposit', 5, 'United States Treasury')], memo_placeholders: [], can_manage: false });
    mocks.prefill.mockResolvedValue({ prefill: prefill({ check_payment_template_id: 5, check_payee_id: 5, payable_to: 'United States Treasury', check_type: 'tax_deposit' }) });
    render(<TemplatePicker onPrefill={vi.fn()} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '5' } });
    expect(await screen.findByText(/^Federal payroll tax payment to United States Treasury/)).toBeTruthy();
  });

  it('asks again when the period changes so the memo follows it', async () => {
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await screen.findByLabelText('Month');
    mocks.prefill.mockResolvedValueOnce({ prefill: prefill({ tax_month: 10, memo: 'October 2026 GRT', period_defaulted: false }) });
    fireEvent.change(screen.getByLabelText('Month'), { target: { value: '10' } });
    await waitFor(() => expect(mocks.prefill).toHaveBeenLastCalledWith(1, { tax_year: 2026, tax_month: 10 }, expect.anything()));
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ memo: 'October 2026 GRT' })));
    expect(screen.queryByText(/Set to the last full month/)).toBeNull();
  });

  it('only offers the chosen payee’s templates', async () => {
    render(<TemplatePicker onPrefill={vi.fn()} payeeId={2} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    expect(Array.from(picker().options).map((option) => option.textContent)).toEqual(['No template', 'Power bill']);
  });

  it('says so when a payee has no templates', async () => {
    render(<TemplatePicker onPrefill={vi.fn()} payeeId={99} />);
    expect(await screen.findByText('No templates for this payee yet.')).toBeTruthy();
  });

  it('shows a refused prefill inline and offers a refresh', async () => {
    const onPrefill = vi.fn();
    mocks.prefill.mockRejectedValueOnce(new ApiError('refused', 422, undefined, { errors: ['This template is deactivated'] }));
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    expect((await screen.findByRole('alert')).textContent).toContain('This template is deactivated');
    expect(onPrefill).not.toHaveBeenCalled();
  });

  it('clears the prefill when "No template" is chosen', async () => {
    const onPrefill = vi.fn();
    mocks.prefill.mockResolvedValueOnce({ prefill: prefill({
      check_payment_template_id: 2, check_payee_id: 2, payable_to: 'Island Power Co', check_type: 'vendor',
      payment_period_type: 'none', tax_year: null, tax_month: null, memo: null, period_defaulted: false,
    }) });
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '2' } });
    await waitFor(() => expect(onPrefill).toHaveBeenCalledTimes(1));
    fireEvent.change(picker(), { target: { value: '' } });
    expect(onPrefill).toHaveBeenLastCalledWith(null);
  });

  it('drops a pending prefill when the payee changes to one the template is not for', async () => {
    const onPrefill = vi.fn();
    const pending = deferred<{ prefill: ReturnType<typeof prefill> }>();
    mocks.prefill.mockReturnValueOnce(pending.promise);
    const view = render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect(mocks.prefill).toHaveBeenCalledTimes(1));
    expect((mocks.prefill.mock.calls[0][2] as { signal: AbortSignal }).signal).toBeInstanceOf(AbortSignal);

    view.rerender(<TemplatePicker onPrefill={onPrefill} payeeId={2} />);
    await waitFor(() => expect(picker().value).toBe(''));
    expect((mocks.prefill.mock.calls[0][2] as { signal: AbortSignal }).signal.aborted).toBe(true);
    await act(async () => { pending.resolve({ prefill: prefill() }); await pending.promise; });
    expect(onPrefill).not.toHaveBeenCalledWith(expect.objectContaining({ payable_to: 'Treasurer of Guam' }));
    expect(screen.queryByText(/Memo “November 2026 GRT”/)).toBeNull();
  });

  it('clears a delivered prefill when the template no longer fits the new payee', async () => {
    const onPrefill = vi.fn();
    const view = render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ payable_to: 'Treasurer of Guam' })));
    view.rerender(<TemplatePicker onPrefill={onPrefill} payeeId={2} />);
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(null));
    // The new payee's own template fills in for that payee.
    mocks.prefill.mockResolvedValueOnce({ prefill: prefill({
      check_payment_template_id: 2, check_payee_id: 2, payable_to: 'Island Power Co', check_type: 'vendor',
      payment_period_type: 'none', tax_year: null, tax_month: null, memo: null, period_defaulted: false,
    }) });
    fireEvent.change(picker(), { target: { value: '2' } });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ check_payee_id: 2, payable_to: 'Island Power Co' })));
  });

  it('refuses a prefill for a different payee than the one chosen', async () => {
    const onPrefill = vi.fn();
    // The template moved to payee 1 after the list loaded; the response says so.
    mocks.prefill.mockResolvedValueOnce({ prefill: prefill({ check_payment_template_id: 2, check_payee_id: 1, payable_to: 'Treasurer of Guam' }) });
    render(<TemplatePicker onPrefill={onPrefill} payeeId={2} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '2' } });
    expect((await screen.findByRole('alert')).textContent).toContain('This template is now for a different payee');
    expect(onPrefill).not.toHaveBeenCalledWith(expect.objectContaining({ payable_to: 'Treasurer of Guam' }));
    expect(screen.getByRole('button', { name: 'Refresh templates' })).toBeTruthy();
  });

  it('with no payee filter, refuses a prefill for another payee than the one the template is listed under', async () => {
    const onPrefill = vi.fn();
    // "GRT monthly" is listed under Treasurer of Guam; the response says Island Power Co.
    mocks.prefill.mockResolvedValueOnce({ prefill: prefill({ check_payment_template_id: 1, check_payee_id: 2, payable_to: 'Island Power Co' }) });
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    expect((await screen.findByRole('alert')).textContent).toContain('This template is now for a different payee');
    expect(onPrefill).not.toHaveBeenCalledWith(expect.objectContaining({ payable_to: 'Island Power Co' }));
    expect(screen.queryByText(/Memo “November 2026 GRT”/)).toBeNull();
    expect(screen.getByRole('button', { name: 'Refresh templates' })).toBeTruthy();
  });

  it('with no payee filter, clears a delivered prefill when a later response moves the template to another payee', async () => {
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ check_payee_id: 1 })));
    mocks.prefill.mockResolvedValueOnce({ prefill: prefill({ check_payee_id: 2, payable_to: 'Island Power Co', tax_month: 10, memo: 'October 2026 GRT' }) });
    fireEvent.change(screen.getByLabelText('Month'), { target: { value: '10' } });
    await screen.findByRole('alert');
    expect(onPrefill).toHaveBeenLastCalledWith(null);
    expect(onPrefill).not.toHaveBeenCalledWith(expect.objectContaining({ payable_to: 'Island Power Co' }));
  });

  it('clears a delivered prefill when a later response is for a different payee', async () => {
    const onPrefill = vi.fn();
    mocks.prefill.mockResolvedValueOnce({ prefill: prefill({ check_payment_template_id: 2, check_payee_id: 2, payable_to: 'Island Power Co', payment_period_type: 'none' }) });
    render(<TemplatePicker onPrefill={onPrefill} payeeId={2} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '2' } });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ payable_to: 'Island Power Co' })));
    mocks.prefill.mockResolvedValueOnce({ prefill: prefill({ check_payment_template_id: 2, check_payee_id: 1 }) });
    fireEvent.change(picker(), { target: { value: '' } });
    fireEvent.change(picker(), { target: { value: '2' } });
    await screen.findByRole('alert');
    expect(onPrefill).toHaveBeenLastCalledWith(null);
  });

  it('never delivers a response that resolves after the picker unmounts', async () => {
    const onPrefill = vi.fn();
    const pending = deferred<{ prefill: ReturnType<typeof prefill> }>();
    mocks.prefill.mockReturnValueOnce(pending.promise);
    const view = render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect(mocks.prefill).toHaveBeenCalledTimes(1));
    view.unmount();
    await act(async () => { pending.resolve({ prefill: prefill() }); await pending.promise; });
    expect(onPrefill).not.toHaveBeenCalled();
  });

  it('shows no month or quarter as chosen until one is', async () => {
    const pending = deferred<{ prefill: ReturnType<typeof prefill> }>();
    mocks.prefill.mockReturnValueOnce(pending.promise);
    mocks.list.mockResolvedValueOnce({
      check_payment_templates: [template(1, 'GRT monthly', 1, 'Treasurer of Guam'), template(4, 'Estimated tax', 1, 'Treasurer of Guam', 'quarter')],
      memo_placeholders: [], can_manage: false,
    });
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    // The slow first prefill hasn't set a month; typing the year first must not show January as chosen.
    fireEvent.change(screen.getByLabelText('Year'), { target: { value: '2026' } });
    const month = screen.getByLabelText('Month') as HTMLSelectElement;
    expect(month.value).toBe('');
    expect(month.selectedOptions[0].textContent).toBe('Choose a month');
    expect(mocks.prefill).toHaveBeenCalledTimes(1);
    expect(screen.getByText('Enter the month and a 4-digit year to fill in the memo.')).toBeTruthy();

    mocks.prefill.mockReturnValueOnce(new Promise(() => {}));
    fireEvent.change(picker(), { target: { value: '4' } });
    const quarter = screen.getByLabelText('Quarter') as HTMLSelectElement;
    expect(quarter.value).toBe('');
    expect(quarter.selectedOptions[0].textContent).toBe('Choose a quarter');
  });

  it('clears the previous prefill while the year is incomplete', async () => {
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ memo: 'November 2026 GRT' })));
    fireEvent.change(screen.getByLabelText('Year'), { target: { value: '20' } });
    expect(onPrefill).toHaveBeenLastCalledWith(null);
    expect(mocks.prefill).toHaveBeenCalledTimes(1);
    expect(screen.getByText('Enter the month and a 4-digit year to fill in the memo.')).toBeTruthy();
    // The month stays offered so the year can be finished.
    expect(screen.getByLabelText('Month')).toBeTruthy();
  });

  it('treats a cleared year as incomplete instead of restoring the previous one', async () => {
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ memo: 'November 2026 GRT' })));
    const year = screen.getByLabelText('Year') as HTMLInputElement;
    fireEvent.focus(year);
    fireEvent.change(year, { target: { value: '' } });
    expect(onPrefill).toHaveBeenLastCalledWith(null);
    fireEvent.blur(year);
    await act(async () => { await Promise.resolve(); });
    expect(year.value).toBe('');
    expect(mocks.prefill).toHaveBeenCalledTimes(1);
    expect(onPrefill).toHaveBeenLastCalledWith(null);
    expect(screen.getByText('Enter the month and a 4-digit year to fill in the memo.')).toBeTruthy();
    expect(screen.queryByText(/Memo “November 2026 GRT”/)).toBeNull();
  });

  it('clears the caller’s prefill as soon as the month changes, before the new memo arrives', async () => {
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ memo: 'November 2026 GRT' })));
    const october = deferred<{ prefill: ReturnType<typeof prefill> }>();
    mocks.prefill.mockReturnValueOnce(october.promise);
    fireEvent.change(screen.getByLabelText('Month'), { target: { value: '10' } });
    expect(onPrefill).toHaveBeenLastCalledWith(null);
    await act(async () => { october.resolve({ prefill: prefill({ tax_month: 10, memo: 'October 2026 GRT', period_defaulted: false }) }); await october.promise; });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ memo: 'October 2026 GRT' })));
  });

  it('never lets an older response overwrite a year typed after it', async () => {
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await screen.findByLabelText('Month');
    await waitFor(() => expect(onPrefill).toHaveBeenCalledTimes(1));
    const october = deferred<{ prefill: ReturnType<typeof prefill> }>();
    mocks.prefill.mockReturnValueOnce(october.promise);
    fireEvent.change(screen.getByLabelText('Month'), { target: { value: '10' } });
    await waitFor(() => expect(mocks.prefill).toHaveBeenCalledTimes(2));
    fireEvent.change(screen.getByLabelText('Year'), { target: { value: '2' } });
    await act(async () => { october.resolve({ prefill: prefill({ tax_month: 10, memo: 'October 2026 GRT', period_defaulted: false }) }); await october.promise; });
    expect((screen.getByLabelText('Year') as HTMLInputElement).value).toBe('2');
    expect(onPrefill).not.toHaveBeenCalledWith(expect.objectContaining({ memo: 'October 2026 GRT' }));
    expect(onPrefill).toHaveBeenLastCalledWith(null);
  });

  it('clears the caller’s prefill when switching to a template that is refused', async () => {
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ payable_to: 'Treasurer of Guam' })));
    mocks.prefill.mockRejectedValueOnce(new ApiError('refused', 422, undefined, { errors: ['This template is deactivated'] }));
    fireEvent.change(picker(), { target: { value: '2' } });
    expect((await screen.findByRole('alert')).textContent).toContain('This template is deactivated');
    expect(onPrefill).toHaveBeenLastCalledWith(null);
  });

  it('clears the refusal when "Refresh templates" reloads the list', async () => {
    const onPrefill = vi.fn();
    mocks.prefill.mockRejectedValueOnce(new ApiError('conflict', 409, undefined, {
      error: 'This company\'s organization changed while your request was being processed. Refresh and retry.',
      code: 'organization_changed',
    }));
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await screen.findByRole('button', { name: 'Refresh templates' });
    fireEvent.click(screen.getByRole('button', { name: 'Refresh templates' }));
    await waitFor(() => expect(mocks.list).toHaveBeenCalledTimes(2));
    expect(screen.queryByRole('alert')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Refresh templates' })).toBeNull();
    expect(picker().value).toBe('');
  });

  it('fills in a focused, untouched Year when the prefill arrives, and leaving it changes nothing', async () => {
    const pending = deferred<{ prefill: ReturnType<typeof prefill> }>();
    mocks.prefill.mockReturnValueOnce(pending.promise);
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    const year = screen.getByLabelText('Year') as HTMLInputElement;
    fireEvent.focus(year);
    expect(year.value).toBe('');
    await act(async () => { pending.resolve({ prefill: prefill() }); await pending.promise; });
    expect(year.value).toBe('2026');
    expect((screen.getByLabelText('Month') as HTMLSelectElement).value).toBe('11');
    expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ memo: 'November 2026 GRT' }));

    fireEvent.blur(year);
    await act(async () => { await Promise.resolve(); });
    expect(year.value).toBe('2026');
    expect(mocks.prefill).toHaveBeenCalledTimes(1);
    expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ memo: 'November 2026 GRT' }));
    expect(screen.getByText(/Memo “November 2026 GRT”/)).toBeTruthy();
  });

  it('keeps a year the user typed when a later prefill arrives, and follows the server again for a new template', async () => {
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ memo: 'November 2026 GRT' })));
    const year = screen.getByLabelText('Year') as HTMLInputElement;
    fireEvent.focus(year);
    mocks.prefill.mockResolvedValueOnce({ prefill: prefill({ tax_year: 2025, memo: 'November 2025 GRT', period_defaulted: false }) });
    fireEvent.change(year, { target: { value: '2025' } });
    await waitFor(() => expect(onPrefill).toHaveBeenLastCalledWith(expect.objectContaining({ memo: 'November 2025 GRT' })));
    expect(mocks.prefill).toHaveBeenLastCalledWith(1, { tax_year: 2025, tax_month: 11 }, expect.anything());
    expect(year.value).toBe('2025');
    fireEvent.blur(year);

    fireEvent.change(picker(), { target: { value: '' } });
    fireEvent.change(picker(), { target: { value: '1' } });
    await waitFor(() => expect((screen.getByLabelText('Year') as HTMLInputElement).value).toBe('2026'));
  });
});
