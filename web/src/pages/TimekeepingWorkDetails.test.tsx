// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { timekeepingWorkDetailsApi, type WorkDetailItem, type WorkDetailsWorkspace } from '@/services/timekeeping-work-details';
import TimekeepingWorkDetails from './TimekeepingWorkDetails';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

const choices = {
  clients: [{ id: '1', name: 'Internal – Cornerstone', internal: true }, { id: '2', name: 'Alpha Co', internal: false }],
  categories: [
    { id: '10', name: 'Bookkeeping', internal: false, has_active_tasks: true },
    { id: '11', name: 'Meetings with Dafne', internal: true, has_active_tasks: false },
  ],
  tasks: [{ id: '20', category_id: '10', name: 'Bank reconciliation' }],
};

const shiftItem: WorkDetailItem = {
  key: 'shift:501', kind: 'shift', shift_id: '501', work_log_id: null, work_date: '2026-12-07',
  employee: { id: '7', name: 'Ana Cruz' }, entry_source: 'phone', worked_minutes: 180, total_minutes: 180, version: 0,
  review_status: null, issues: ['missing_details'],
  lines: [{ position: 1, minutes: 180, client: null, category: null, task: null, period_type: null, period_start: null, description: null,
    missing: ['client', 'category'], implicit: true }],
};

const dayItem: WorkDetailItem = {
  key: 'day_log:900', kind: 'day_log', shift_id: null, work_log_id: '900', work_date: '2026-12-07',
  employee: { id: '7', name: 'Ana Cruz' }, entry_source: 'day_log', worked_minutes: null, total_minutes: 60, version: 1,
  review_status: 'pending', issues: [],
  lines: [{ position: 1, minutes: 60, client: { id: '2', name: 'Alpha Co', status: 'active', internal: false },
    category: { id: '10', name: 'Bookkeeping', status: 'active' }, task: { id: '20', name: 'Bank reconciliation', status: 'active' },
    period_type: 'quarter', period_start: '2026-10-01', description: 'Q4 review', missing: [] }],
};

function workspace(overrides: Partial<WorkDetailsWorkspace> = {}): WorkDetailsWorkspace {
  return {
    enabled: true,
    rules: { required_from: '2026-12-07', task_required: true, version: 1 },
    window: { from: '2026-10-06', to: '2026-12-07' },
    reviewer_scope: true,
    choices,
    unassigned: [shiftItem],
    pending_day_logs: [dayItem],
    ...overrides,
  };
}

describe('TimekeepingWorkDetails', () => {
  it('lists time missing details from the required date, with the service period and source of each', async () => {
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace());
    render(<TimekeepingWorkDetails />);

    const unassigned = await screen.findByRole('list', { name: 'Unassigned time' });
    const row = within(unassigned).getByTestId('work-detail-shift:501');
    expect(within(row).getByText('Ana Cruz · Mon, Dec 7, 2026')).toBeTruthy();
    expect(within(row).getByText(/Clock session · 3 h/)).toBeTruthy();
    expect(within(row).getByText('Needs client')).toBeTruthy();
    expect(within(row).getByText('Needs category')).toBeTruthy();
    const pending = screen.getByRole('list', { name: 'Day logs to review' });
    expect(within(pending).getByText(/4th Quarter 2026/)).toBeTruthy();
    expect(screen.getByLabelText('Required from')).toHaveProperty('value', '2026-12-07');
  });

  it('corrects an unassigned session with a reason, keeping its worked time', async () => {
    const user = userEvent.setup();
    const getWorkspace = vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace')
      .mockResolvedValueOnce(workspace())
      .mockResolvedValueOnce(workspace({ unassigned: [] }));
    const correctShift = vi.spyOn(timekeepingWorkDetailsApi, 'correctShift').mockResolvedValue({
      work_log: { id: '950', version: 1, review_status: 'not_required', total_minutes: 180 },
    });
    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-shift:501');
    await user.click(within(row).getByRole('button', { name: 'Correct' }));

    const form = within(row).getByRole('form', { name: 'Correct Ana Cruz on 2026-12-07' });
    expect(within(form).getByTestId('correction-remaining').textContent).toBe('All 3 h allocated');
    await user.click(within(form).getByRole('button', { name: 'Save correction' }));
    expect(within(form).getByText('Enter a reason for the correction.')).toBeTruthy();
    expect(correctShift).not.toHaveBeenCalled();

    const line = within(form).getByTestId('correction-line');
    await user.selectOptions(within(line).getByLabelText('Client'), '2');
    await user.selectOptions(within(line).getByLabelText('Category'), '10');
    await user.type(within(form).getByLabelText('Reason for the correction'), 'Worker confirmed Alpha');
    await user.click(within(form).getByRole('button', { name: 'Save correction' }));
    expect(within(line).getByText('Needs a task.')).toBeTruthy();
    expect(correctShift).not.toHaveBeenCalled();

    await user.selectOptions(within(line).getByLabelText('Task'), '20');
    await user.click(within(form).getByRole('button', { name: 'Save correction' }));
    await waitFor(() => expect(correctShift).toHaveBeenCalledTimes(1));
    const [shiftId, body] = correctShift.mock.calls[0];
    expect(shiftId).toBe('501');
    expect(body).toMatchObject({
      expected_version: 0, reason: 'Worker confirmed Alpha',
      lines: [{ minutes: 180, client_id: '2', category_id: '10', task_id: '20' }],
    });
    expect(body.action_key).toMatch(/^wd_/);
    expect(await screen.findByText("Corrected Ana Cruz's time for Mon, Dec 7, 2026.")).toBeTruthy();
    expect(getWorkspace).toHaveBeenCalledTimes(2);
  });

  it('approves a complete day log and saves the required-details rule with its version', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace());
    const approve = vi.spyOn(timekeepingWorkDetailsApi, 'approveDayLog').mockResolvedValue({
      work_log: { id: '900', version: 2, review_status: 'approved', total_minutes: 60 },
    });
    const update = vi.spyOn(timekeepingWorkDetailsApi, 'updateSettings').mockResolvedValue({
      rules: { required_from: null, task_required: false, version: 2 },
    });
    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-day_log:900');
    await user.click(within(row).getByRole('button', { name: 'Approve' }));
    await waitFor(() => expect(approve).toHaveBeenCalledWith('900', { expected_version: 1 }));

    await user.clear(screen.getByLabelText('Required from'));
    await user.click(screen.getByLabelText('Also require a task when the category has tasks'));
    await user.click(screen.getByRole('button', { name: 'Save required details' }));
    await waitFor(() => expect(update).toHaveBeenCalledWith({ required_from: null, task_required: false, expected_version: 1 }));
  });

  it('keeps approval off while a day log misses details', async () => {
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace({
      pending_day_logs: [{ ...dayItem, issues: ['missing_details'], lines: [{ ...dayItem.lines[0], task: null, missing: ['task'] }] }],
    }));
    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-day_log:900');
    expect(within(row).getByRole('button', { name: 'Approve' })).toHaveProperty('disabled', true);
    expect(within(row).getByText('Needs task')).toBeTruthy();
  });

  it('says nothing is required while the rule is off', async () => {
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace({
      rules: { required_from: null, task_required: false, version: 0 }, unassigned: [], pending_day_logs: [],
    }));
    render(<TimekeepingWorkDetails />);
    expect(await screen.findByText('Nothing is required yet. Set a Required from date to find time that misses details.')).toBeTruthy();
  });
});
