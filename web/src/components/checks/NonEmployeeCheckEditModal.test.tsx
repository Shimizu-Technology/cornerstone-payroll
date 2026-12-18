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

  // A fictional unprinted vendor check, so nothing asks before saving.
  const vendor = { ...printedFit, id: 10, check_number: '3130', payable_to: 'Island Supply', check_type: 'vendor',
    auto_generated_type: undefined, printed_at: undefined, print_count: 0, check_status: 'unprinted', amount: 25 } as unknown as NonEmployeeCheck;
  const askAboutDuplicate = () => Object.assign(new Error('dup'), { status: 409, data: {
    code: 'possible_duplicate_payment', error: 'A Vendor check for $25.00 to Island Supply already exists (#3101).',
    existing: { id: 12, check_number: '3101', description: 'Vendor check', amount: '25.0', link: { path: '/checks-payments?payment=12', label: 'Open it' } },
    duplicate_token: 'question-1' } });

  it('drops a question about values changed while the save was pending, so it never authorizes the new amount', async () => {
    let refuse!: (reason: Error) => void;
    api.update.mockReturnValueOnce(new Promise((_resolve, reject) => { refuse = reject; }));
    const user = userEvent.setup();
    renderModal(vendor);
    const amount = screen.getByPlaceholderText('e.g., 256.78');
    await user.clear(amount);
    await user.type(amount, '30');
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));
    await waitFor(() => expect(api.update).toHaveBeenCalledTimes(1));

    await user.clear(amount);
    await user.type(amount, '50');
    refuse(askAboutDuplicate());

    expect(await screen.findByText(/The form changed while saving/)).toBeTruthy();
    expect(screen.queryByLabelText('Why save it anyway?')).toBeNull();
    api.update.mockRejectedValueOnce(askAboutDuplicate());
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));
    await waitFor(() => expect(api.update).toHaveBeenCalledTimes(2));
    expect(api.update.mock.calls[1][1]).toEqual(expect.objectContaining({ amount: 50 }));
    expect(api.update.mock.calls[1][3]).toEqual({});
  });

  it('asks before an edit that matches another payment, binds the answer to the matches shown, and asks again when they change', async () => {
    const newer = { id: 13, check_number: '3102', description: 'Vendor check', amount: '25.0', link: { path: '/checks-payments?payment=13', label: 'Open it' } };
    api.update.mockRejectedValueOnce(askAboutDuplicate());
    api.update.mockRejectedValueOnce(Object.assign(new Error('dup'), { status: 409, data: {
      code: 'possible_duplicate_payment', asked_again: true, duplicate_token: 'question-2',
      error: 'The possible duplicates changed since you answered. Nothing was saved. A Vendor check for $25.00 to Island Supply already exists (#3102). 1 more like it exists.',
      existing: newer, matches: [newer, { id: 12, check_number: '3101', description: 'Vendor check', amount: '25.0', link: { path: '/checks-payments?payment=12', label: 'Open it' } }] } }));
    const user = userEvent.setup();
    renderModal(vendor);
    const amount = screen.getByPlaceholderText('e.g., 256.78');
    await user.clear(amount);
    await user.type(amount, '25.5');
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));

    expect(await screen.findByText(/already exists \(#3101\)/)).toBeTruthy();
    expect(screen.getByText(/save these changes anyway and say why/)).toBeTruthy();
    await user.type(screen.getByLabelText('Why save it anyway?'), 'Separate amended check');
    await user.click(screen.getAllByRole('button', { name: 'Save anyway' }).at(-1)!);
    await waitFor(() => expect(api.update).toHaveBeenCalledTimes(2));
    expect(api.update.mock.calls[1][3]).toEqual(expect.objectContaining({
      duplicate_override_reason: 'Separate amended check', duplicate_override_token: 'question-1' }));

    expect(await screen.findByText(/The possible duplicates changed since you answered/)).toBeTruthy();
    await waitFor(() => expect((screen.getByLabelText('Why save it anyway?') as HTMLTextAreaElement).value).toBe(''));
  });

  it('clears the counter question and its confirmation when the next check number moved after confirming', async () => {
    api.update.mockRejectedValueOnce(Object.assign(new Error('ask'), { status: 409, data: {
      code: 'next_check_number_advance_confirmation_required', current_next_check_number: 3146, proposed_next_check_number: 3201 } }));
    api.update.mockRejectedValueOnce(Object.assign(new Error('moved'), { status: 409, data: {
      code: 'next_check_number_changed', current_next_check_number: 3150,
      error: "This client's next check number changed to 3150 before you confirmed. Your check numbers were not saved—review the updated list and save again." } }));
    const user = userEvent.setup();
    renderModal(vendor);
    const number = screen.getByRole('textbox', { name: 'Check Number' });
    await user.clear(number);
    await user.type(number, '3200');
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));
    await user.click(await screen.findByRole('button', { name: 'Confirm and save check numbers' }));
    await waitFor(() => expect(api.update).toHaveBeenCalledTimes(2));
    expect(api.update.mock.calls[1][3]).toEqual(expect.objectContaining({ expected_next_check_number: 3146 }));

    expect(await screen.findByText(/next check number changed to 3150/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Confirm and save check numbers' })).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Save Changes' }));
    await waitFor(() => expect(api.update).toHaveBeenCalledTimes(3));
    expect(api.update.mock.calls[2][3]).toEqual({});
  });
});
