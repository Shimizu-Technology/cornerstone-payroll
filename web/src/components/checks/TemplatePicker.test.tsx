// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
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
  active: true, deactivated_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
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
    expect(mocks.prefill).toHaveBeenCalledWith(1, {});
    expect(await screen.findByText(/Memo “November 2026 GRT”/)).toBeTruthy();
    expect(screen.getByText(/Set to the last full month/)).toBeTruthy();
    expect((screen.getByLabelText('Month') as HTMLSelectElement).value).toBe('11');
  });

  it('asks again when the period changes so the memo follows it', async () => {
    const onPrefill = vi.fn();
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '1' } });
    await screen.findByLabelText('Month');
    mocks.prefill.mockResolvedValueOnce({ prefill: prefill({ tax_month: 10, memo: 'October 2026 GRT', period_defaulted: false }) });
    fireEvent.change(screen.getByLabelText('Month'), { target: { value: '10' } });
    await waitFor(() => expect(mocks.prefill).toHaveBeenLastCalledWith(1, { tax_year: 2026, tax_month: 10 }));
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
    render(<TemplatePicker onPrefill={onPrefill} />);
    await waitFor(() => expect(picker().disabled).toBe(false));
    fireEvent.change(picker(), { target: { value: '2' } });
    await waitFor(() => expect(onPrefill).toHaveBeenCalledTimes(1));
    fireEvent.change(picker(), { target: { value: '' } });
    expect(onPrefill).toHaveBeenLastCalledWith(null);
  });
});
