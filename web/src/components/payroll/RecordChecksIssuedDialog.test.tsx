// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { RecordChecksIssuedDialog } from './RecordChecksIssuedDialog';

const apiMocks = vi.hoisted(() => ({ markAllDelivered: vi.fn(), issueReview: vi.fn() }));
vi.mock('@/services/api', () => ({ checksApi: apiMocks }));
// A fixed business date in the checks' year, so the calendar never makes
// these checks "released in another year". Cross-year cases pass their dates.
vi.mock('@/lib/payrollBusinessDate', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/lib/payrollBusinessDate')>();
  return { ...actual, guamBusinessDate: (date?: Date) => (date ? actual.guamBusinessDate(date) : '2026-03-20') };
});


const checks = [
  { id: 7, check_number: '4101', employee_name: 'Ada Trainer', net_pay: 800 },
  { id: 10, check_number: '4102', employee_name: 'Ben Cruz', net_pay: 700 },
];

const reviewRows = [
  { payroll_item_id: 7, check_number: '4101', net_pay: '800.0', payee: 'Ada Trainer Jr.', payee_address: '12 Marine Corps Dr, Hagatna, GU 96910', check_date: '2026-03-19', fingerprint: 'f-7' },
  { payroll_item_id: 10, check_number: '4102', net_pay: '700.0', payee: 'Ben Cruz', payee_address: null, check_date: '2026-03-19', fingerprint: 'f-10' },
];

function refusal(message: string, code: string): Error {
  return Object.assign(new Error(message), { data: { error: message, code } });
}

function renderDialog(props: Partial<React.ComponentProps<typeof RecordChecksIssuedDialog>> = {}) {
  return render(<RecordChecksIssuedDialog payPeriodId={9} checks={checks} onClose={vi.fn()} onComplete={vi.fn()} {...props} />);
}

describe('RecordChecksIssuedDialog', () => {
  beforeEach(() => {
    apiMocks.markAllDelivered.mockReset().mockResolvedValue({ data: { payroll_items: [] }, meta: { recorded_count: 2, already_delivered_count: 0 } });
    apiMocks.issueReview.mockReset().mockResolvedValue({ data: { checks: reviewRows } });
  });
  afterEach(cleanup);

  it('shows each check as it will be recorded and sends back what it showed', async () => {
    const user = userEvent.setup();
    renderDialog();

    const list = await screen.findByRole('list', { name: 'Checks to record' });
    expect(apiMocks.issueReview).toHaveBeenCalledWith(9, [7, 10]);
    expect(within(list).getByText('Ada Trainer Jr.')).toBeTruthy();
    expect(within(list).getByText('12 Marine Corps Dr, Hagatna, GU 96910')).toBeTruthy();
    expect(within(list).getByText('No mailing address on file')).toBeTruthy();
    expect(within(list).getAllByText('Check date: Mar 19, 2026')).toHaveLength(2);

    await user.click(screen.getByRole('checkbox', { name: /I confirm these 2 checks/ }));
    await user.click(screen.getByRole('button', { name: 'Record 2 as issued' }));

    await waitFor(() => expect(apiMocks.markAllDelivered).toHaveBeenCalledWith(9, expect.objectContaining({
      checks: [
        { payroll_item_id: 7, check_number: '4101', net_pay: '800.0', fingerprint: 'f-7' },
        { payroll_item_id: 10, check_number: '4102', net_pay: '700.0', fingerprint: 'f-10' },
      ],
      year_change_confirmed: false,
    })));
  });

  it("can't record until the checks to review have loaded, and offers Try again when they don't", async () => {
    const user = userEvent.setup();
    apiMocks.issueReview.mockRejectedValueOnce(new Error('Network down')).mockResolvedValue({ data: { checks: reviewRows } });
    renderDialog();

    expect((await screen.findByRole('alert')).textContent).toContain("Couldn't load the checks to review.");
    expect((screen.getByRole('checkbox', { name: /I confirm these 2 checks/ }) as HTMLInputElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'Record 2 as issued' }) as HTMLButtonElement).disabled).toBe(true);

    await user.click(screen.getByRole('button', { name: 'Try again' }));
    await screen.findByRole('list', { name: 'Checks to record' });
    await user.click(screen.getByRole('checkbox', { name: /I confirm these 2 checks/ }));
    expect((screen.getByRole('button', { name: 'Record 2 as issued' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('asks for a confirmation when December checks are released in January', async () => {
    const user = userEvent.setup();
    renderDialog({ payDate: '2025-12-31' });
    await screen.findByRole('list', { name: 'Checks to record' });

    const date = screen.getByLabelText('Issue date');
    await user.clear(date);
    await user.type(date, '2026-01-05');
    await user.click(screen.getByRole('checkbox', { name: /I confirm these 2 checks/ }));
    const save = screen.getByRole('button', { name: 'Record 2 as issued' }) as HTMLButtonElement;
    expect(screen.getByText('This check is dated 2025 but was released in 2026. Confirm the date is right.')).toBeTruthy();
    expect(save.disabled).toBe(true);

    await user.click(screen.getByRole('checkbox', { name: 'Confirm the issue year' }));
    await user.click(save);
    await waitFor(() => expect(apiMocks.markAllDelivered).toHaveBeenCalledWith(9, expect.objectContaining({
      delivered_on: '2026-01-05', year_change_confirmed: true,
    })));
  });

  it("uses the reviewed check date when the pay date wasn't passed in", async () => {
    const user = userEvent.setup();
    apiMocks.issueReview.mockResolvedValue({ data: { checks: reviewRows.map((row) => ({ ...row, check_date: '2025-12-31' })) } });
    renderDialog();
    await screen.findByRole('list', { name: 'Checks to record' });

    const date = screen.getByLabelText('Issue date');
    await user.clear(date);
    await user.type(date, '2026-01-05');
    expect(screen.getByRole('checkbox', { name: 'Confirm the issue year' })).toBeTruthy();
  });

  it('shows the server year question when the dates were not known here', async () => {
    const user = userEvent.setup();
    apiMocks.issueReview.mockResolvedValue({ data: { checks: reviewRows.map((row) => ({ ...row, check_date: null })) } });
    apiMocks.markAllDelivered.mockRejectedValueOnce(refusal('This check is dated 2025 but was released in 2026. Confirm the date is right.', 'issue_year_confirmation_required'));
    renderDialog();
    await screen.findByRole('list', { name: 'Checks to record' });

    await user.click(screen.getByRole('checkbox', { name: /I confirm these 2 checks/ }));
    await user.click(screen.getByRole('button', { name: 'Record 2 as issued' }));

    expect(await screen.findByRole('checkbox', { name: 'Confirm the issue year' })).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Record 2 as issued' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('shows what changed when the server refuses, loads the review again and asks for the confirmation again', async () => {
    const user = userEvent.setup();
    const message = 'A check changed since you opened this (its number, amount, payee or address, or it was reissued). Review and try again.';
    const onStale = vi.fn().mockResolvedValue(undefined);
    apiMocks.markAllDelivered.mockRejectedValueOnce(refusal(message, 'check_changed'));
    apiMocks.issueReview
      .mockResolvedValueOnce({ data: { checks: reviewRows } })
      .mockResolvedValue({ data: { checks: [reviewRows[0], { ...reviewRows[1], payee_address: '88 New Mailing Rd, Tamuning, GU 96913', fingerprint: 'f-10b' }] } });
    renderDialog({ onStale });
    await screen.findByRole('list', { name: 'Checks to record' });
    await user.type(screen.getByLabelText('Reference (optional)'), 'Front desk log 9');

    await user.click(screen.getByRole('checkbox', { name: /I confirm these 2 checks/ }));
    await user.click(screen.getByRole('button', { name: 'Record 2 as issued' }));

    expect(await screen.findByText('88 New Mailing Rd, Tamuning, GU 96913')).toBeTruthy();
    const notice = screen.getByRole('alert');
    expect(within(notice).getByText('Nothing was recorded. A check changed since you opened this:')).toBeTruthy();
    expect(within(within(notice).getByRole('list', { name: 'What changed' })).getAllByRole('listitem').map((item) => item.textContent)).toEqual([
      'Check #4102 (Ben Cruz): the mailing address is now 88 New Mailing Rd, Tamuning, GU 96913.',
    ]);
    expect(onStale).toHaveBeenCalledExactlyOnceWith(message);
    expect((screen.getByRole('checkbox', { name: /I confirm these 2 checks/ }) as HTMLInputElement).checked).toBe(false);
    expect((screen.getByLabelText('Reference (optional)') as HTMLInputElement).value).toBe('Front desk log 9');
  });

  it('drops a review answer that arrives after a newer one', async () => {
    let resolveFirst!: (value: unknown) => void;
    apiMocks.issueReview
      .mockReturnValueOnce(new Promise((resolve) => { resolveFirst = resolve; }))
      .mockResolvedValue({ data: { checks: reviewRows } });
    const view = renderDialog();
    view.rerender(<RecordChecksIssuedDialog payPeriodId={9} checks={[checks[0]]} onClose={vi.fn()} onComplete={vi.fn()} />);
    await screen.findByRole('list', { name: 'Checks to record' });

    await act(async () => { resolveFirst({ data: { checks: [{ ...reviewRows[0], payee: 'Stale Payee' }] } }); });
    expect(screen.queryByText('Stale Payee')).toBeNull();
  });

  it('asks again when the date or method changes after confirming, but not when the note does', async () => {
    const user = userEvent.setup();
    renderDialog();
    await screen.findByRole('list', { name: 'Checks to record' });
    const box = screen.getByRole('checkbox', { name: /I confirm these 2 checks/ }) as HTMLInputElement;
    const save = screen.getByRole('button', { name: 'Record 2 as issued' }) as HTMLButtonElement;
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
    await waitFor(() => expect(apiMocks.markAllDelivered).toHaveBeenCalledWith(9, expect.objectContaining({
      delivered_on: '2026-03-21', delivery_method: 'courier', attestation: true, note: 'Front desk', evidence_reference: 'Log 9',
    })));
  });

  it('keeps the confirmation and details after a denied save', async () => {
    const user = userEvent.setup();
    apiMocks.markAllDelivered.mockRejectedValueOnce(new Error('Workspace access expired.'));
    renderDialog();
    await screen.findByRole('list', { name: 'Checks to record' });
    await user.selectOptions(screen.getByLabelText(/How (it was|they were) issued/), 'courier');
    const box = screen.getByRole('checkbox', { name: /I confirm these 2 checks/ }) as HTMLInputElement;
    await user.click(box);
    await user.click(screen.getByRole('button', { name: 'Record 2 as issued' }));

    expect((await screen.findByRole('alert')).textContent).toBe('Workspace access expired.');
    expect(box.checked).toBe(true);
    expect((screen.getByLabelText(/How (it was|they were) issued/) as HTMLSelectElement).value).toBe('courier');
    expect(screen.queryByText('You changed the date or method. Confirm again.')).toBeNull();
  });

  it('locks the details while a save is running, so they match what is being recorded', async () => {
    const user = userEvent.setup();
    let refuse!: (error: Error) => void;
    apiMocks.markAllDelivered.mockReturnValueOnce(new Promise((_resolve, reject) => { refuse = reject; }));
    renderDialog({ payDate: '2025-12-31' });
    await screen.findByRole('list', { name: 'Checks to record' });
    const box = screen.getByRole('checkbox', { name: /I confirm these 2 checks/ }) as HTMLInputElement;
    const fields = [box, screen.getByRole('checkbox', { name: 'Confirm the issue year' }), screen.getByLabelText('Issue date'),
      screen.getByLabelText(/How (it was|they were) issued/), screen.getByLabelText('Reference (optional)'), screen.getByLabelText('Note (optional)')] as HTMLInputElement[];
    await user.click(box);
    await user.click(fields[1]);
    await user.click(screen.getByRole('button', { name: 'Record 2 as issued' }));

    expect(fields.map((field) => field.disabled)).toEqual(fields.map(() => true));
    await act(async () => { refuse(new Error('Workspace access expired.')); });
    expect(fields.map((field) => field.disabled)).toEqual(fields.map(() => false));
    expect(box.checked).toBe(true);
  });
});
