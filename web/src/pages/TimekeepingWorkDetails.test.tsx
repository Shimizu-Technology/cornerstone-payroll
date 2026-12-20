// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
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
  employee: { id: '7', name: 'Ana Cruz' }, entry_source: 'phone', self_review_blocked: false, worked_minutes: 180, total_minutes: 180, version: 0,
  review_status: null, issues: ['missing_details'],
  lines: [{ position: 1, minutes: 180, client: null, category: null, task: null, period_type: null, period_start: null, description: null,
    missing: ['client', 'category'], implicit: true }],
};

const dayItem: WorkDetailItem = {
  key: 'day_log:900', kind: 'day_log', shift_id: null, work_log_id: '900', work_date: '2026-12-07',
  employee: { id: '7', name: 'Ana Cruz' }, entry_source: 'day_log', self_review_blocked: false, worked_minutes: null, total_minutes: 60, version: 1,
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
    unassigned_truncated: false,
    pending_day_logs: [dayItem],
    pending_truncated: false,
    ...overrides,
  };
}

describe('TimekeepingWorkDetails', () => {
  it("tells a client company plainly work details aren't used there, instead of pointing to practice choices", async () => {
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace({ enabled: false, practice_company: false }));
    render(<TimekeepingWorkDetails />);

    expect(await screen.findByText(/only used by the organization's practice company/)).toBeTruthy();
    expect(screen.queryByText(/Refresh them on Client & task choices/)).toBeNull();
  });

  it('tells a live company with no practice company chosen where to choose one, and never a demo or client company', async () => {
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(
      workspace({ enabled: false, practice_company: false, practice_company_unset: true }),
    );
    render(<TimekeepingWorkDetails />);

    expect(await screen.findByText(/No practice company is chosen for this organization yet/)).toBeTruthy();
    expect(screen.queryByText(/Refresh them on Client & task choices/)).toBeNull();
  });

  it('still points the practice company to its client choices when they have not been refreshed', async () => {
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace({ enabled: false, practice_company: true }));
    render(<TimekeepingWorkDetails />);

    expect(await screen.findByText(/Refresh them on Client & task choices first/)).toBeTruthy();
  });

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

  it('asks for the export confirmation when the server says the time is in a saved export, then saves with it and the same action key', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace());
    const correctShift = vi.spyOn(timekeepingWorkDetailsApi, 'correctShift')
      .mockRejectedValueOnce(new ApiError('This time is in a saved export.', 422, undefined, {
        code: 'export_acknowledgement_required', error: 'This time is in a saved export. Confirm that you are correcting exported time, with your reason.',
        covered_export_count: 1,
      }))
      .mockResolvedValue({ work_log: { id: '950', version: 1, review_status: 'not_required', total_minutes: 180 } });
    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-shift:501');
    await user.click(within(row).getByRole('button', { name: 'Correct' }));
    const form = within(row).getByRole('form', { name: 'Correct Ana Cruz on 2026-12-07' });
    expect(within(form).queryByRole('checkbox')).toBeNull();
    const line = within(form).getByTestId('correction-line');
    await user.selectOptions(within(line).getByLabelText('Client'), '2');
    await user.selectOptions(within(line).getByLabelText('Category'), '10');
    await user.selectOptions(within(line).getByLabelText('Task'), '20');
    await user.type(within(form).getByLabelText('Reason for the correction'), 'Worker confirmed Alpha');
    await user.click(within(form).getByRole('button', { name: 'Save correction' }));

    await waitFor(() => expect(correctShift).toHaveBeenCalledTimes(1));
    expect(correctShift.mock.calls[0][1]).not.toHaveProperty('export_acknowledged');
    expect(await within(form).findByText(/Tick the box below, then save again/)).toBeTruthy();
    const confirm = within(form).getByLabelText(/I understand this time is in a saved export/);
    await user.click(within(form).getByRole('button', { name: 'Save correction' }));
    expect(within(form).getByText('Confirm that you are correcting time in a saved export.')).toBeTruthy();
    expect(correctShift).toHaveBeenCalledTimes(1);

    await user.click(confirm);
    await user.click(within(form).getByRole('button', { name: 'Save correction' }));
    await waitFor(() => expect(correctShift).toHaveBeenCalledTimes(2));
    expect(correctShift.mock.calls[1][1]).toMatchObject({ export_acknowledged: true, reason: 'Worker confirmed Alpha' });
    expect(correctShift.mock.calls[1][1].action_key).toBe(correctShift.mock.calls[0][1].action_key);
    expect(await screen.findByText("Corrected Ana Cruz's time for Mon, Dec 7, 2026.")).toBeTruthy();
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

  it('keeps Add line and Remove line from submitting the correction form', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace());
    const correctShift = vi.spyOn(timekeepingWorkDetailsApi, 'correctShift');
    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-shift:501');
    await user.click(within(row).getByRole('button', { name: 'Correct' }));
    const form = within(row).getByRole('form', { name: 'Correct Ana Cruz on 2026-12-07' });

    expect(within(form).getByRole('button', { name: 'Add line' }).getAttribute('type')).toBe('button');
    await user.click(within(form).getByRole('button', { name: 'Add line' }));
    expect(within(form).getAllByTestId('correction-line')).toHaveLength(2);
    expect(within(form).getByRole('button', { name: 'Remove line 2' }).getAttribute('type')).toBe('button');
    // Nothing was submitted: no "needs a reason" error, no save.
    expect(within(form).queryByText('Enter a reason for the correction.')).toBeNull();

    await user.click(within(form).getByRole('button', { name: 'Remove line 2' }));
    expect(within(form).getAllByTestId('correction-line')).toHaveLength(1);
    expect(within(form).queryByText('Enter a reason for the correction.')).toBeNull();
    expect(correctShift).not.toHaveBeenCalled();
  });

  it('shows the dates the list covers and loads another range', async () => {
    const user = userEvent.setup();
    const getWorkspace = vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace({ window: { from: '2026-12-07', to: '2026-12-07' } }));
    // Let the first load finish, effects included, before touching the form, as a person would. RangeCard copies the
    // loaded window into its fields from an effect; picked before that effect ran, a date snapped back to the window
    // and Show range sent the old dates (the CI flake on PR #1445).
    await act(async () => { render(<TimekeepingWorkDetails />); });
    const form = screen.getByRole('form', { name: 'Date range' });
    const from = within(form).getByLabelText('From');
    expect(from).toHaveProperty('value', '2026-12-07');

    // A date picker sets the whole value at once; the form reads it on submit.
    fireEvent.change(from, { target: { value: '2026-11-01' } });
    expect(from).toHaveProperty('value', '2026-11-01');
    await user.click(within(form).getByRole('button', { name: 'Show range' }));
    // Show range asks for the dates synchronously on submit, so no polling is needed.
    expect(getWorkspace).toHaveBeenLastCalledWith({ from: '2026-11-01', to: '2026-12-07' });
    expect(await screen.findByRole('button', { name: 'Refresh' })).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Use the default range' }));
    expect(getWorkspace).toHaveBeenLastCalledWith({});
    expect(await screen.findByRole('button', { name: 'Refresh' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Use the default range' })).toBeNull();
    expect(getWorkspace).toHaveBeenCalledTimes(3);
  });

  it('says when the list is cut or starts after the required date, and never claims nothing is missing then', async () => {
    const getWorkspace = vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace');
    getWorkspace.mockResolvedValue(workspace({ unassigned: [], window: { from: '2026-12-07', to: '2026-12-07' }, unassigned_truncated: true,
      rules: { required_from: '2026-12-01', task_required: false, version: 1 } }));
    const first = render(<TimekeepingWorkDetails />);
    expect(await screen.findByText(/This list starts Mon, Dec 7, 2026, after the required-from date of Tue, Dec 1, 2026/)).toBeTruthy();
    expect(screen.getByText('No time missing details in this date range.')).toBeTruthy();
    expect(screen.queryByText(/is missing details/)).toBeNull();
    first.unmount();

    getWorkspace.mockResolvedValue(workspace({ unassigned: [shiftItem], window: { from: '2026-12-01', to: '2026-12-07' }, unassigned_truncated: true,
      rules: { required_from: '2026-12-01', task_required: false, version: 1 } }));
    const second = render(<TimekeepingWorkDetails />);
    expect(await screen.findByText(/the list stops at the oldest 1 items/)).toBeTruthy();
    second.unmount();

    getWorkspace.mockResolvedValue(workspace({ unassigned: [], window: { from: '2026-12-01', to: '2026-12-07' },
      rules: { required_from: '2026-12-01', task_required: false, version: 1 }, pending_truncated: true }));
    render(<TimekeepingWorkDetails />);
    expect(await screen.findByText('No time from Tue, Dec 1, 2026 on is missing details.')).toBeTruthy();
    expect(screen.getByText(/Some day logs aren't shown/)).toBeTruthy();
  });

  it('keeps an archived choice a line already holds, labelled, while another line is fixed', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace({
      choices: { ...choices, clients: [choices.clients[0]] },
      pending_day_logs: [{
        ...dayItem, total_minutes: 60, issues: ['missing_details'],
        lines: [
          { ...dayItem.lines[0], minutes: 30, client: { id: '2', name: 'Alpha Co', status: 'archived', internal: false }, task: null },
          { position: 2, minutes: 30, client: null, category: null, task: null, period_type: null, period_start: null, description: null, missing: ['client', 'category'] },
        ],
      }],
      rules: { required_from: '2026-12-01', task_required: false, version: 1 },
    }));
    const correctDayLog = vi.spyOn(timekeepingWorkDetailsApi, 'correctDayLog').mockResolvedValue({
      work_log: { id: '900', version: 2, review_status: 'pending', total_minutes: 60 },
    });
    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-day_log:900');
    await user.click(within(row).getByRole('button', { name: 'Correct' }));

    const [first, second] = within(row).getAllByTestId('correction-line');
    expect(within(first).getByLabelText('Client')).toHaveProperty('value', '2');
    expect(within(first).getByRole('option', { name: 'Alpha Co (archived)' })).toBeTruthy();
    expect(within(first).getByLabelText('Category')).toHaveProperty('value', '10');
    await user.selectOptions(within(second).getByLabelText('Client'), '1');
    await user.selectOptions(within(second).getByLabelText('Category'), '11');
    await user.type(within(row).getByLabelText('Reason for the correction'), 'Line 2 was internal');
    await user.click(within(row).getByRole('button', { name: 'Save correction' }));

    await waitFor(() => expect(correctDayLog).toHaveBeenCalledTimes(1));
    expect(correctDayLog.mock.calls[0][1].lines).toMatchObject([
      { minutes: 30, client_id: '2', category_id: '10' }, { minutes: 30, client_id: '1', category_id: '11' },
    ]);
  });

  it('clears the category and task when the client is cleared', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace());
    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-shift:501');
    await user.click(within(row).getByRole('button', { name: 'Correct' }));
    const line = within(row).getByTestId('correction-line');
    await user.selectOptions(within(line).getByLabelText('Client'), '2');
    await user.selectOptions(within(line).getByLabelText('Category'), '10');
    await user.selectOptions(within(line).getByLabelText('Task'), '20');

    await user.selectOptions(within(line).getByLabelText('Client'), '');
    expect(within(line).getByLabelText('Category')).toHaveProperty('value', '');
    expect(within(line).getByLabelText('Task')).toHaveProperty('value', '');
  });

  it('keeps a saved service period outside the usual dropdown range selected', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace({
      pending_day_logs: [{ ...dayItem, lines: [{ ...dayItem.lines[0], period_type: 'month', period_start: '2024-12-01' }] }],
    }));
    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-day_log:900');
    await user.click(within(row).getByRole('button', { name: 'Correct' }));
    const period = within(row).getByLabelText('Service period') as HTMLSelectElement;
    expect(period.value).toBe('month:2024-12-01');
    expect(within(period).getByRole('option', { name: 'December 2024' })).toBeTruthy();
  });

  it('reloads after a stale save so the next one goes through, and keeps a reload error in view', async () => {
    const user = userEvent.setup();
    const getWorkspace = vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace')
      .mockResolvedValueOnce(workspace())
      .mockResolvedValueOnce(workspace({ pending_day_logs: [{ ...dayItem, version: 2 }] }))
      .mockRejectedValueOnce(new Error('Network down'));
    const approve = vi.spyOn(timekeepingWorkDetailsApi, 'approveDayLog')
      .mockRejectedValueOnce(new ApiError('Conflict', 409, undefined, { code: 'work_log_changed', error: 'Someone changed this work after you opened it.' }))
      .mockResolvedValueOnce({ work_log: { id: '900', version: 3, review_status: 'approved', total_minutes: 60 } });
    render(<TimekeepingWorkDetails />);
    let row = await screen.findByTestId('work-detail-day_log:900');
    await user.click(within(row).getByRole('button', { name: 'Approve' }));

    expect(await within(row).findByText(/Someone changed this work after you opened it\. We refreshed the list/)).toBeTruthy();
    await waitFor(() => expect(getWorkspace).toHaveBeenCalledTimes(2));
    row = await screen.findByTestId('work-detail-day_log:900');
    await user.click(within(row).getByRole('button', { name: 'Approve' }));
    await waitFor(() => expect(approve).toHaveBeenLastCalledWith('900', { expected_version: 2 }));

    // The reload after that save fails: the page keeps its data and says so.
    expect(await screen.findByText('Network down')).toBeTruthy();
    expect(screen.getByTestId('work-detail-day_log:900')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Refresh' })).toBeTruthy();
  });

  it('says a locked period is locked, without reloading as if the version were stale', async () => {
    const user = userEvent.setup();
    const getWorkspace = vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace());
    const approve = vi.spyOn(timekeepingWorkDetailsApi, 'approveDayLog')
      .mockRejectedValueOnce(new ApiError('Conflict', 409, undefined, { code: 'period_locked', error: 'This time is in a locked period.' }));
    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-day_log:900');
    await user.click(within(row).getByRole('button', { name: 'Approve' }));

    expect(await within(row).findByText(/This time is in a locked period\. Someone allowed to lock time for this company can unlock the period in Shift review/)).toBeTruthy();
    expect(within(row).queryByText(/We refreshed the list/)).toBeNull();
    expect(approve).toHaveBeenCalledTimes(1);
    expect(getWorkspace).toHaveBeenCalledTimes(1);
  });

  it('explains in words why Approve is off, and leaves a reviewer\'s own time to someone else', async () => {
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace({
      pending_day_logs: [
        { ...dayItem, key: 'day_log:901', work_log_id: '901', issues: ['missing_details'], lines: [{ ...dayItem.lines[0], task: null, missing: ['task'] }] },
        { ...dayItem, key: 'day_log:902', work_log_id: '902', self_review_blocked: true },
      ],
    }));
    render(<TimekeepingWorkDetails />);
    const missing = await screen.findByTestId('work-detail-day_log:901');
    expect(within(missing).getByRole('button', { name: 'Approve' })).toHaveProperty('disabled', true);
    expect(within(missing).getByText('Correct the missing details first, then approve.')).toBeTruthy();

    const own = screen.getByTestId('work-detail-day_log:902');
    expect(within(own).getByRole('button', { name: 'Approve' })).toHaveProperty('disabled', true);
    expect(within(own).getByRole('button', { name: 'Correct' })).toHaveProperty('disabled', true);
    expect(within(own).getByText('This is your own time, so someone else has to approve it.')).toBeTruthy();
  });

  it('shows no empty badge row for a line that misses nothing', async () => {
    vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace').mockResolvedValue(workspace());
    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-day_log:900');
    expect(row.querySelector('li span.mt-1')).toBeNull();
    expect(within(screen.getByTestId('work-detail-shift:501')).getByText('Needs client').closest('span.mt-1')).not.toBeNull();
  });

  it('resets CorrectionForm to the freshly loaded server lines after a 409 version bump while keeping the conflict notice', async () => {
    const user = userEvent.setup();
    const updatedDayItem: WorkDetailItem = {
      ...dayItem,
      version: 2,
      lines: [{
        ...dayItem.lines[0],
        client: { id: '1', name: 'Internal – Cornerstone', status: 'active', internal: true },
        category: { id: '11', name: 'Meetings with Dafne', status: 'active' },
        task: null,
        description: 'Updated by reviewer 2',
      }],
    };
    const getWorkspace = vi.spyOn(timekeepingWorkDetailsApi, 'getWorkspace')
      .mockResolvedValueOnce(workspace())
      .mockResolvedValueOnce(workspace({ pending_day_logs: [updatedDayItem] }))
      .mockResolvedValueOnce(workspace({ pending_day_logs: [updatedDayItem] }));
    const correctDayLog = vi.spyOn(timekeepingWorkDetailsApi, 'correctDayLog')
      .mockRejectedValueOnce(new ApiError('Conflict', 409, undefined, { code: 'work_log_changed', error: 'Someone changed this work after you opened it.' }));

    render(<TimekeepingWorkDetails />);
    const row = await screen.findByTestId('work-detail-day_log:900');
    await user.click(within(row).getByRole('button', { name: 'Correct' }));

    const line = within(row).getByTestId('correction-line');
    const commentsInput = within(line).getByLabelText('Comments');
    await user.clear(commentsInput);
    await user.type(commentsInput, 'Stale reviewer 1 edit');
    await user.type(within(row).getByLabelText('Reason for the correction'), 'Reviewer 1 reason');
    await user.click(within(row).getByRole('button', { name: 'Save correction' }));

    await waitFor(() => expect(correctDayLog).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(getWorkspace).toHaveBeenCalledTimes(2));

    // Version bumped 1 -> 2: CorrectionForm remounted with freshly loaded server lines and kept the 409 notice visible.
    expect(await within(row).findByText(/Someone changed this work after you opened it\. We refreshed the list/)).toBeTruthy();
    const reloadedLine = within(row).getByTestId('correction-line');
    expect(within(reloadedLine).getByLabelText('Comments')).toHaveProperty('value', 'Updated by reviewer 2');
    expect(within(reloadedLine).getByLabelText('Client')).toHaveProperty('value', '1');
    expect(within(reloadedLine).getByLabelText('Category')).toHaveProperty('value', '11');
    expect(within(row).getByLabelText('Reason for the correction')).toHaveProperty('value', '');

    // Refreshing when item.version has NOT changed keeps local edits untouched.
    await user.clear(within(reloadedLine).getByLabelText('Comments'));
    await user.type(within(reloadedLine).getByLabelText('Comments'), 'Draft kept across same-version refresh');
    await user.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(getWorkspace).toHaveBeenCalledTimes(3));
    expect(within(within(row).getByTestId('correction-line')).getByLabelText('Comments')).toHaveProperty('value', 'Draft kept across same-version refresh');
  });
});
