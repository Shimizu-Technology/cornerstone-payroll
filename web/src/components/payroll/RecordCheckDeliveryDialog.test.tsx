// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CheckItem } from '@/types';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { RecordCheckDeliveryDialog } from './RecordCheckDeliveryDialog';

const apiMocks = vi.hoisted(() => ({ markDelivered: vi.fn(), issueReview: vi.fn() }));
const reviewed = { payroll_item_id: 44, check_number: '9001', net_pay: '750.0', payee: 'Sarah Shimizu', payee_address: '1 Route 4, Hagatna, GU 96910', check_date: '2026-03-19', fingerprint: 'f-44' };

vi.mock('@/services/api', () => ({ checksApi: apiMocks }));
// A fixed business date in the checks' year, so the calendar never makes
// these checks "released in another year". Cross-year cases pass their dates.
vi.mock('@/lib/payrollBusinessDate', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/lib/payrollBusinessDate')>();
  return { ...actual, guamBusinessDate: (date?: Date) => (date ? actual.guamBusinessDate(date) : '2026-03-20') };
});


describe('RecordCheckDeliveryDialog', () => {
  beforeEach(() => {
    apiMocks.markDelivered.mockReset().mockResolvedValue({ data: {}, meta: {} });
    apiMocks.issueReview.mockReset().mockResolvedValue({ data: { checks: [reviewed] } });
  });
  afterEach(cleanup);

  it('requires an attestation and submits explicit issuance evidence', async () => {
    const user = userEvent.setup();
    const onComplete = vi.fn().mockResolvedValue(undefined);
    const item = { id: 44, pay_period_id: 9, check_number: '9001', employee_name: 'Sarah Shimizu', net_pay: 750 } as CheckItem;
    render(<RecordCheckDeliveryDialog item={item} onClose={vi.fn()} onComplete={onComplete} />);
    expect(await screen.findByText('1 Route 4, Hagatna, GU 96910')).toBeTruthy();
    expect(apiMocks.issueReview).toHaveBeenCalledWith(9, [44]);

    expect(screen.getByText(/released to the business or employee/)).toBeTruthy();
    expect(screen.getByText(/later distribution does not change this issue date/)).toBeTruthy();
    expect(screen.getByText(/Any linked time tracking hours will be marked as paid/i)).toBeTruthy();
    const save = screen.getByRole('button', { name: 'Record Issued' }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);
    await user.selectOptions(screen.getByLabelText('How it was issued'), 'mail');
    await user.type(screen.getByLabelText('Reference (optional)'), 'USPS receipt 123');
    await user.click(screen.getByRole('checkbox', { name: /I confirm this check was released/ }));
    expect(save.disabled).toBe(false);
    await user.click(save);

    await waitFor(() => expect(apiMocks.markDelivered).toHaveBeenCalledWith(44, expect.objectContaining({
      delivery_method: 'mail',
      attestation: true,
      expected_check_number: '9001',
      expected_net_pay: '750.0',
      expected_fingerprint: 'f-44',
      year_change_confirmed: false,
      evidence_reference: 'USPS receipt 123',
    })));
    expect(onComplete).toHaveBeenCalledOnce();
  });

  it('uses the Guam business date at the UTC day boundary', () => {
    expect(guamBusinessDate(new Date('2026-08-31T16:30:00Z'))).toBe('2026-09-01');
  });

  it('asks for a confirmation when a check dated one year is released in the next', async () => {
    const user = userEvent.setup();
    const item = { id: 44, pay_period_id: 9, check_number: '9001', employee_name: 'Sarah Shimizu', net_pay: 750 } as CheckItem;
    render(<RecordCheckDeliveryDialog item={item} payDate="2025-12-31" onClose={vi.fn()} onComplete={vi.fn().mockResolvedValue(undefined)} />);
    await screen.findByRole('list', { name: 'Checks to record' });

    const date = screen.getByLabelText('Issue date');
    await user.clear(date);
    await user.type(date, '2026-01-05');
    await user.click(screen.getByRole('checkbox', { name: /I confirm this check was released/ }));
    const save = screen.getByRole('button', { name: 'Record Issued' }) as HTMLButtonElement;
    expect(screen.getByText('This check is dated 2025 but was released in 2026. Confirm the date is right.')).toBeTruthy();
    expect(save.disabled).toBe(true);
    await user.click(screen.getByRole('checkbox', { name: 'Confirm the issue year' }));
    await user.click(save);

    await waitFor(() => expect(apiMocks.markDelivered).toHaveBeenCalledWith(44, expect.objectContaining({
      delivered_on: '2026-01-05', year_change_confirmed: true, expected_check_number: '9001', expected_net_pay: '750.0', expected_fingerprint: 'f-44',
    })));
  });

  it('says nothing was recorded, shows what changed and asks again when the check changed since it was shown', async () => {
    const user = userEvent.setup();
    const message = 'A check changed since you opened this (its number, amount, payee or address, or it was reissued). Review and try again.';
    const onStale = vi.fn();
    apiMocks.markDelivered.mockRejectedValueOnce(Object.assign(new Error(message), { data: { error: message, code: 'check_changed' } }));
    apiMocks.issueReview.mockResolvedValueOnce({ data: { checks: [reviewed] } })
      .mockResolvedValue({ data: { checks: [{ ...reviewed, check_number: '9002', payee: 'Sarah K. Shimizu', fingerprint: 'f-44b' }] } });
    const item = { id: 44, pay_period_id: 9, check_number: '9001', employee_name: 'Sarah Shimizu', net_pay: 750 } as CheckItem;
    render(<RecordCheckDeliveryDialog item={item} onClose={vi.fn()} onComplete={vi.fn().mockResolvedValue(undefined)} onStale={onStale} />);
    await screen.findByRole('list', { name: 'Checks to record' });
    expect(screen.getByText('Check date: Mar 19, 2026')).toBeTruthy();

    await user.click(screen.getByRole('checkbox', { name: /I confirm this check was released/ }));
    await user.click(screen.getByRole('button', { name: 'Record Issued' }));

    const notice = await screen.findByRole('alert');
    expect(within(notice).getByText('Nothing was recorded. A check changed since you opened this:')).toBeTruthy();
    expect(within(notice).getByText('Check #9001 (Sarah Shimizu): its number is now #9002; the payee is now Sarah K. Shimizu.')).toBeTruthy();
    expect(screen.getByText(/^Check #9002 for Sarah K\. Shimizu\./)).toBeTruthy();
    expect((screen.getByRole('checkbox', { name: /I confirm this check was released/ }) as HTMLInputElement).checked).toBe(false);
    expect(onStale).toHaveBeenCalledExactlyOnceWith(message);
  });

  it("can't be confirmed while the check loads again", async () => {
    const user = userEvent.setup();
    const message = 'A check changed since you opened this (its number, amount, payee or address, or it was reissued). Review and try again.';
    let finishReload!: (value: unknown) => void;
    apiMocks.markDelivered.mockRejectedValueOnce(Object.assign(new Error(message), { data: { error: message, code: 'check_changed' } }));
    apiMocks.issueReview.mockResolvedValueOnce({ data: { checks: [reviewed] } })
      .mockReturnValueOnce(new Promise((resolve) => { finishReload = resolve; }));
    const item = { id: 44, pay_period_id: 9, check_number: '9001', employee_name: 'Sarah Shimizu', net_pay: 750 } as CheckItem;
    render(<RecordCheckDeliveryDialog item={item} onClose={vi.fn()} onComplete={vi.fn().mockResolvedValue(undefined)} />);
    await screen.findByRole('list', { name: 'Checks to record' });
    await user.click(screen.getByRole('checkbox', { name: /I confirm this check was released/ }));
    await user.click(screen.getByRole('button', { name: 'Record Issued' }));

    await screen.findByText('Loading the checks to review…');
    const confirm = screen.getByRole('checkbox', { name: /I confirm this check was released/ }) as HTMLInputElement;
    expect(confirm.disabled).toBe(true);
    expect(confirm.checked).toBe(false);
    await act(async () => { finishReload({ data: { checks: [{ ...reviewed, fingerprint: 'f-44b' }] } }); });
    expect(await screen.findByText('Check #9001 (Sarah Shimizu): the check itself changed (reissued, or its stub changed).')).toBeTruthy();
    expect((screen.getByRole('checkbox', { name: /I confirm this check was released/ }) as HTMLInputElement).checked).toBe(false);
  });

  it('drops a year confirmation ticked while no check is loaded, even when the same check comes back', async () => {
    const user = userEvent.setup();
    apiMocks.markDelivered.mockRejectedValueOnce(Object.assign(new Error('A check changed.'), { data: { error: 'A check changed.', code: 'check_changed' } }));
    apiMocks.issueReview.mockResolvedValueOnce({ data: { checks: [reviewed] } }).mockRejectedValueOnce(new Error('Network down'));
    const item = { id: 44, pay_period_id: 9, check_number: '9001', employee_name: 'Sarah Shimizu', net_pay: 750 } as CheckItem;
    render(<RecordCheckDeliveryDialog item={item} payDate="2025-12-31" onClose={vi.fn()} onComplete={vi.fn()} />);
    await screen.findByRole('list', { name: 'Checks to record' });
    const year = screen.getByRole('checkbox', { name: 'Confirm the issue year' }) as HTMLInputElement;
    await user.click(screen.getByRole('checkbox', { name: /I confirm this check was released/ }));
    await user.click(year);
    await user.click(screen.getByRole('button', { name: 'Record Issued' }));

    const retry = await screen.findByRole('button', { name: 'Try again' });
    await waitFor(() => expect(year.disabled).toBe(false));
    await user.click(year);
    expect(year.checked).toBe(true);
    await user.click(retry);
    await screen.findByRole('list', { name: 'Checks to record' });
    expect(year.checked).toBe(false);
  });

  it('asks again when the date or method changes after confirming, but not when the note does', async () => {
    const user = userEvent.setup();
    const item = { id: 44, pay_period_id: 9, check_number: '9001', employee_name: 'Sarah Shimizu', net_pay: 750 } as CheckItem;
    render(<RecordCheckDeliveryDialog item={item} onClose={vi.fn()} onComplete={vi.fn().mockResolvedValue(undefined)} />);
    await screen.findByRole('list', { name: 'Checks to record' });
    const box = screen.getByRole('checkbox', { name: /I confirm this check was released/ }) as HTMLInputElement;
    const save = screen.getByRole('button', { name: 'Record Issued' }) as HTMLButtonElement;
    const askedAgain = () => screen.queryByText('You changed the date or method. Confirm again.');

    // Filling in the details first asks for nothing extra.
    await user.selectOptions(screen.getByLabelText(/How (it was|they were) issued/), 'mail');
    expect(askedAgain()).toBeNull();

    await user.click(box);
    await user.type(screen.getByLabelText('Note (optional)'), 'Front desk');
    await user.type(screen.getByLabelText('Reference (optional)'), 'Log 9');
    expect(box.checked).toBe(true);
    expect(askedAgain()).toBeNull();

    await user.selectOptions(screen.getByLabelText(/How (it was|they were) issued/), 'courier');
    expect(box.checked).toBe(false);
    expect(save.disabled).toBe(true);
    expect(askedAgain()).toBeTruthy();
    expect(box.getAttribute('aria-describedby')).toBe(askedAgain()!.id);

    await user.click(box);
    expect(askedAgain()).toBeNull();
    fireEvent.change(screen.getByLabelText('Issue date'), { target: { value: '2026-03-21' } });
    expect(box.checked).toBe(false);
    expect(askedAgain()).toBeTruthy();

    await user.click(box);
    await user.click(save);
    await waitFor(() => expect(apiMocks.markDelivered).toHaveBeenCalledWith(44, expect.objectContaining({
      delivered_on: '2026-03-21', delivery_method: 'courier', attestation: true, note: 'Front desk', evidence_reference: 'Log 9',
    })));
  });

  it('keeps the confirmation and details after a denied save', async () => {
    const user = userEvent.setup();
    apiMocks.markDelivered.mockRejectedValueOnce(new Error('Workspace access expired.'));
    const item = { id: 44, pay_period_id: 9, check_number: '9001', employee_name: 'Sarah Shimizu', net_pay: 750 } as CheckItem;
    render(<RecordCheckDeliveryDialog item={item} onClose={vi.fn()} onComplete={vi.fn().mockResolvedValue(undefined)} />);
    await screen.findByRole('list', { name: 'Checks to record' });
    await user.selectOptions(screen.getByLabelText(/How (it was|they were) issued/), 'courier');
    const box = screen.getByRole('checkbox', { name: /I confirm this check was released/ }) as HTMLInputElement;
    await user.click(box);
    await user.click(screen.getByRole('button', { name: 'Record Issued' }));

    expect((await screen.findByRole('alert')).textContent).toBe('Workspace access expired.');
    expect(box.checked).toBe(true);
    expect((screen.getByLabelText(/How (it was|they were) issued/) as HTMLSelectElement).value).toBe('courier');
    expect(screen.queryByText('You changed the date or method. Confirm again.')).toBeNull();
  });

  it('locks the details while a save is running, so they match what is being recorded', async () => {
    const user = userEvent.setup();
    let refuse!: (error: Error) => void;
    apiMocks.markDelivered.mockReturnValueOnce(new Promise((_resolve, reject) => { refuse = reject; }));
    const item = { id: 44, pay_period_id: 9, check_number: '9001', employee_name: 'Sarah Shimizu', net_pay: 750 } as CheckItem;
    render(<RecordCheckDeliveryDialog item={item} payDate="2025-12-31" onClose={vi.fn()} onComplete={vi.fn()} />);
    await screen.findByRole('list', { name: 'Checks to record' });
    const box = screen.getByRole('checkbox', { name: /I confirm this check was released/ }) as HTMLInputElement;
    const fields = [box, screen.getByRole('checkbox', { name: 'Confirm the issue year' }), screen.getByLabelText('Issue date'),
      screen.getByLabelText(/How (it was|they were) issued/), screen.getByLabelText('Reference (optional)'), screen.getByLabelText('Note (optional)')] as HTMLInputElement[];
    await user.click(box);
    await user.click(fields[1]);
    await user.click(screen.getByRole('button', { name: 'Record Issued' }));

    expect(fields.map((field) => field.disabled)).toEqual(fields.map(() => true));
    await act(async () => { refuse(new Error('Workspace access expired.')); });
    expect(fields.map((field) => field.disabled)).toEqual(fields.map(() => false));
    expect(box.checked).toBe(true);
  });
});
