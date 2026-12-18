// @vitest-environment jsdom

import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { NonEmployeeCheck } from '@/types';
import { NonEmployeeCheckEditModal } from './NonEmployeeCheckEditModal';

const api = vi.hoisted(() => ({ update: vi.fn(), nextCheckNumber: vi.fn() }));
vi.mock('@/services/api', () => ({ nonEmployeeChecksApi: api }));

// A fictional printed FIT deposit check.
const printedFit: NonEmployeeCheck = {
  id: 9, pay_period_id: 4, company_id: 7, check_number: '3120', payable_to: 'Treasurer of Guam', amount: 200,
  check_type: 'tax_deposit', auto_generated_type: 'fit_deposit', payment_period_type: 'pay_period', payment_method: 'check',
  line_items: [], print_count: 1, printed_at: '2026-12-01T00:00:00Z', voided: false, check_status: 'printed',
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
} as NonEmployeeCheck;

const renderModal = (check: NonEmployeeCheck) =>
  render(<MemoryRouter><NonEmployeeCheckEditModal check={check} onClose={vi.fn()} onSaved={vi.fn()} /></MemoryRouter>);

describe('NonEmployeeCheckEditModal', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    vi.stubGlobal('confirm', vi.fn(() => true));
    api.update.mockResolvedValue({ non_employee_check: printedFit });
    api.nextCheckNumber.mockResolvedValue({ suggested_check_number: '3147', next_check_number: 3146 });
  });
  afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

  it('asks in place, not with a browser prompt, before saving a printed FIT deposit amount', async () => {
    const user = userEvent.setup();
    renderModal(printedFit);

    const amount = screen.getByPlaceholderText('e.g., 256.78');
    await user.clear(amount);
    await user.type(amount, '210');
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));

    expect(window.confirm).not.toHaveBeenCalled();
    expect(api.update).not.toHaveBeenCalled();
    expect(screen.getByText(/changing the amount of the auto-generated FIT deposit/)).toBeTruthy();
    expect(screen.getByText(/already been marked printed/)).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Go back' }));
    expect(api.update).not.toHaveBeenCalled();

    await user.click(screen.getByRole('button', { name: 'Save Changes' }));
    await user.click(screen.getByRole('button', { name: 'Save anyway' }));
    await waitFor(() => expect(api.update).toHaveBeenCalledOnce());
  });

  it('locks a printed check’s number', () => {
    renderModal(printedFit);

    const number = screen.getByRole('textbox', { name: 'Check Number' }) as HTMLInputElement;
    expect(number.disabled).toBe(true);
    expect(screen.getByText(/printed, so its number can’t change/)).toBeTruthy();
  });

  it('offers the next number to a draft without filling it in', async () => {
    const user = userEvent.setup();
    renderModal({ ...printedFit, check_number: null, printed_at: undefined, print_count: 0, check_status: 'pending', auto_generated_type: undefined } as unknown as NonEmployeeCheck);

    await user.click(await screen.findByRole('button', { name: 'Use #3147' }));
    expect((screen.getByRole('textbox', { name: 'Check Number' }) as HTMLInputElement).value).toBe('3147');
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));
    await waitFor(() => expect(api.update).toHaveBeenCalledWith(9, expect.objectContaining({ check_number: '3147' }), undefined, { suggested_check_number: '3147' }));
  });
});
