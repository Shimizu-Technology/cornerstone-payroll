// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';

import { NewClientPaydays } from './NewClientPaydays';

const mocks = vi.hoisted(() => ({ paydayPreview: vi.fn() }));
vi.mock('@/services/api', () => ({
  ApiError: class ApiError extends Error {
    data: unknown;
    constructor(message: string, data?: unknown) { super(message); this.data = data; }
  },
}));
vi.mock('@/services/newClient', () => ({ newClientApi: { paydayPreview: mocks.paydayPreview } }));

const unchecked = 'The payday bank calendar covers 2025–2045; 2046 isn’t supported. Check this pay date by hand.';
const payday = (pay_date: string, extra: Record<string, unknown> = {}) => ({
  period_start: '2045-12-31', period_end: '2045-12-31', pay_date, scheduled_on: pay_date, moved: false, needs_decision: false, reason: null, ...extra,
});

describe('NewClientPaydays preview', () => {
  afterEach(cleanup);

  it('shows the server’s reason for a year the holiday calendar doesn’t cover', async () => {
    mocks.paydayPreview.mockResolvedValue({ payday_preview: {
      summary: 'Every week, pay periods ending Wednesday, paid 5 days after the pay period ends.',
      first_period_start: '2045-12-25',
      paydays: [
        payday('2046-01-05', { calendar_unavailable: true, reason: unchecked }),
        payday('2046-01-12', { calendar_unavailable: true, reason: unchecked }),
        payday('2046-01-19', { calendar_unavailable: true, reason: unchecked }),
      ],
    } });

    render(<NewClientPaydays value={{ mode: 'now', frequency: 'weekly', first_pay_date: '2046-01-05', pay_date_offset_days: 5 }} onChange={() => {}} />);

    const shown = await screen.findByRole('region', { name: 'First three paydays' });
    expect(shown.textContent).toContain('Check this pay date by hand.');
    expect(screen.getAllByText(unchecked)).toHaveLength(3);
  });

  it('shows no reason for a payday that stays on its date', async () => {
    mocks.paydayPreview.mockResolvedValue({ payday_preview: {
      summary: 'Every week.', first_period_start: '2027-01-04',
      paydays: [payday('2027-01-15', { reason: 'Not shown' }), payday('2027-01-22'), payday('2027-01-29')],
    } });

    render(<NewClientPaydays value={{ mode: 'now', frequency: 'weekly', first_pay_date: '2027-01-15', pay_date_offset_days: 5 }} onChange={() => {}} />);

    await screen.findByRole('region', { name: 'First three paydays' });
    expect(screen.queryByText('Not shown')).toBeNull();
  });

  it('offers a retry when the preview request fails, and keeps what was typed', async () => {
    mocks.paydayPreview.mockReset();
    mocks.paydayPreview
      .mockRejectedValueOnce(new Error('Failed to fetch'))
      .mockResolvedValueOnce({ payday_preview: {
        summary: 'Every week.', first_period_start: '2027-01-04',
        paydays: [payday('2027-01-15'), payday('2027-01-22'), payday('2027-01-29')],
      } });
    render(<NewClientPaydays value={{ mode: 'now', frequency: 'weekly', first_pay_date: '2027-01-15', pay_date_offset_days: 5 }} onChange={() => {}} />);

    expect(await screen.findByText(/The paydays didn’t load/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Show the paydays again' }));
    expect(await screen.findByRole('region', { name: 'First three paydays' })).toBeTruthy();
    expect(mocks.paydayPreview).toHaveBeenCalledTimes(2);
    expect((screen.getByLabelText('First payday') as HTMLInputElement).value).toBe('2027-01-15');
  });

  it('shows the rules’ refusal as the reason, with no retry', async () => {
    const { ApiError } = await import('@/services/api');
    mocks.paydayPreview.mockReset();
    mocks.paydayPreview.mockRejectedValue(new (ApiError as unknown as new (message: string, data: unknown) => Error)(
      'For twice-a-month pay, a pay period ends on the 15th or the last day of the month.', { code: 'pay_schedule_invalid' },
    ));
    render(<NewClientPaydays value={{ mode: 'now', frequency: 'semimonthly', first_pay_date: '2027-01-22', pay_date_offset_days: 5 }} onChange={() => {}} />);

    expect(await screen.findByText(/a pay period ends on the 15th/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Show the paydays again' })).toBeNull();
  });

  it('ignores an answer that arrives as the choices change', async () => {
    let answer!: (value: unknown) => void;
    mocks.paydayPreview.mockReset();
    mocks.paydayPreview.mockReturnValueOnce(new Promise((resolve) => { answer = resolve; }));
    const onPreviewChange = vi.fn();
    const value = { mode: 'now' as const, frequency: 'weekly' as const, first_pay_date: '2027-01-15', pay_date_offset_days: 5 };
    const { rerender } = render(<NewClientPaydays value={value} onChange={() => {}} onPreviewChange={onPreviewChange} />);
    await waitFor(() => expect(mocks.paydayPreview).toHaveBeenCalledTimes(1));

    rerender(<NewClientPaydays value={{ ...value, mode: 'later' }} onChange={() => {}} onPreviewChange={onPreviewChange} />);
    await act(async () => { answer({ payday_preview: { summary: 'Every week.', first_period_start: '2027-01-04', paydays: [payday('2027-01-15')] } }); });
    expect(onPreviewChange).not.toHaveBeenCalledWith(expect.objectContaining({ status: 'ready' }));
    expect(onPreviewChange).toHaveBeenLastCalledWith({ status: 'idle' });
  });
});
