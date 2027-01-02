// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, type RenderOptions, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { FirmScheduleDates } from '@/services/api';
import { FirmDeadlineOverrideForm, FirmScheduleDatesList } from './FirmSchedule';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

const dates: FirmScheduleDates = {
  files_due_on: '2026-12-14', approval_due_on: '2026-12-16', pay_date: '2026-12-18',
  files_due_overridden: true, approval_due_overridden: false, warnings: [],
};

afterEach(cleanup);

describe('FirmScheduleDatesList', () => {
  it('shows Files due, Approve by and Pay date apart from tax deposit dates', () => {
    render(<FirmScheduleDatesList dates={dates} />);
    expect(screen.getByText('Files due')).toBeTruthy();
    expect(screen.getByText('Approve by')).toBeTruthy();
    expect(screen.getByText('Pay date')).toBeTruthy();
    expect(screen.getByText('Set for this period')).toBeTruthy();
    expect(screen.getByText(/separate from IRS and Guam statutory tax deposit due dates/)).toBeTruthy();
  });

  it('has a one-line form for period lists and preserves calendar warnings', () => {
    render(<FirmScheduleDatesList dates={{ ...dates, warnings: ['Guam holidays for 2028 aren’t loaded yet.'] }} compact />);
    expect(screen.getByText(/Firm schedule: Files due Dec 14, 2026 · Approve by Dec 16, 2026 · Pay date Dec 18, 2026/)).toBeTruthy();
    expect(screen.getByText('Guam holidays for 2028 aren’t loaded yet.')).toBeTruthy();
  });
});

describe('FirmDeadlineOverrideForm', () => {
  it('saves overrides without changing the button and reports the result below it', async () => {
    let finish: () => void = () => {};
    const onSave = vi.fn(() => new Promise<void>(resolve => { finish = resolve; }));
    render(<FirmDeadlineOverrideForm dates={dates} minDate="2026-12-12" onSave={onSave} />);
    const button = screen.getByRole('button', { name: 'Save firm dates' });
    expect((screen.getByLabelText('Files due (this period)') as HTMLInputElement).value).toBe('2026-12-14');
    expect((screen.getByLabelText('Approve by (this period)') as HTMLInputElement).value).toBe('');
    expect(screen.getByLabelText('Files due (this period)').getAttribute('max')).toBe('2026-12-18');

    fireEvent.change(screen.getByLabelText('Approve by (this period)'), { target: { value: '2026-12-17' } });
    await userEvent.setup().click(button);
    expect(onSave).toHaveBeenCalledWith({ files_due_on: '2026-12-14', approval_due_on: '2026-12-17' });
    expect(button.textContent).toBe('Save firm dates');
    finish();
    expect(await screen.findByText('Firm dates saved for this period.')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Save firm dates' })).toBe(button);
  });

  it('refuses Approve by before Files due and clears the error on edit', async () => {
    const onSave = vi.fn(async () => {});
    render(<FirmDeadlineOverrideForm dates={dates} minDate="2026-12-12" onSave={onSave} />);
    fireEvent.change(screen.getByLabelText('Approve by (this period)'), { target: { value: '2026-12-13' } });
    await userEvent.setup().click(screen.getByRole('button', { name: 'Save firm dates' }));
    expect(screen.getByRole('alert').textContent).toBe('Approve by can’t be before files are due.');
    expect(onSave).not.toHaveBeenCalled();

    fireEvent.change(screen.getByLabelText('Approve by (this period)'), { target: { value: '2026-12-16' } });
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('counts changed dates as unsaved until they save, and again after a failed save', async () => {
    const onSave = vi.fn().mockRejectedValueOnce(new Error('Those dates did not save. Try again.')).mockResolvedValue(undefined);
    const onUnsavedChange = vi.fn();
    render(<FirmDeadlineOverrideForm dates={dates} minDate="2026-12-12" onSave={onSave} onUnsavedChange={onUnsavedChange} />);
    expect(onUnsavedChange).toHaveBeenLastCalledWith(false);
    fireEvent.change(screen.getByLabelText('Approve by (this period)'), { target: { value: '2026-12-17' } });
    expect(onUnsavedChange).toHaveBeenLastCalledWith(true);
    fireEvent.change(screen.getByLabelText('Approve by (this period)'), { target: { value: '' } });
    expect(onUnsavedChange).toHaveBeenLastCalledWith(false);

    fireEvent.change(screen.getByLabelText('Approve by (this period)'), { target: { value: '2026-12-17' } });
    const user = userEvent.setup();
    await user.click(screen.getByRole('button', { name: 'Save firm dates' }));
    expect(await screen.findByText('Those dates did not save. Try again.')).toBeTruthy();
    await waitFor(() => expect(onUnsavedChange).toHaveBeenLastCalledWith(true));

    await user.click(screen.getByRole('button', { name: 'Save firm dates' }));
    expect(await screen.findByText('Firm dates saved for this period.')).toBeTruthy();
    await waitFor(() => expect(onUnsavedChange).toHaveBeenLastCalledWith(false));
  });
});
