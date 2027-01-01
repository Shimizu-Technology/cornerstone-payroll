// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { EmployeeApiError, type EmployeeApi } from './api';
import { EmployeeSessionContext, type EmployeeSessionValue } from './contexts';
import { WorkLinesScreen } from './work-lines';
import type { SavedWorkLog, WorkLinesState } from './work-lines-contracts';
import { forgetWorkLineDrafts, readWorkLineDrafts } from './workLineDrafts';

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  vi.restoreAllMocks();
});

function makeState(overrides: Partial<WorkLinesState> = {}): WorkLinesState {
  return {
    enabled: true,
    localDate: '2026-12-07',
    earliestWorkDate: '2026-11-06',
    latestWorkDate: '2026-12-07',
    maxLines: 30,
    rules: { requiredFrom: null, taskRequired: false },
    catalog: {
      clients: [
        { id: '1', name: 'Internal – Cornerstone', internal: true },
        { id: '2', name: 'Alpha Co', internal: false },
        { id: '3', name: 'Gamma Co', internal: false },
      ],
      categories: [
        { id: '10', name: 'Bookkeeping', internal: false, hasActiveTasks: true },
        { id: '11', name: 'Meetings with Dafne', internal: true, hasActiveTasks: false },
      ],
      tasks: [{ id: '20', categoryId: '10', name: 'Bank reconciliation' }],
    },
    recentClientIds: ['3'],
    recentDescriptions: ['November bank rec', 'Team sync'],
    sessions: [],
    dayLogs: [],
    ...overrides,
  };
}

function savedLog(overrides: Partial<SavedWorkLog> = {}): SavedWorkLog {
  return { id: '900', kind: 'day_log', shiftId: null, workDate: '2026-12-07', totalMinutes: 90, reviewStatus: 'pending', corrected: false, lines: [], ...overrides };
}

function makeApi(state: WorkLinesState, extra: Partial<EmployeeApi> = {}): EmployeeApi {
  return {
    workLines: vi.fn().mockResolvedValue(state),
    submitDayLog: vi.fn().mockResolvedValue({ workLog: savedLog(), replayed: false }),
    splitSession: vi.fn(),
    ...extra,
  } as unknown as EmployeeApi;
}

function makeSession(api: EmployeeApi, workerType?: '1099'): EmployeeSessionValue {
  return {
    api,
    state: {
      status: 'ready',
      link: { id: '1', companyName: 'Cornerstone Demo', subdomainSlug: 'cornerstone-demo', demo: true, status: 'active', formerAccessUntil: null, latestPayDate: null },
      links: [],
      info: {
        firstName: 'Ana', status: 'active', formerAccessUntil: null, nextPayday: null, w2Delivery: null, demo: true, workerType,
        features: { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: true, withholding: false, w4Drafts: false, phoneClock: true },
      },
    },
    isFormer: false,
    isViewOnly: false,
    readOnly: false,
    memory: new Map<string, unknown>(),
    retry: vi.fn(),
    chooseLink: vi.fn(),
    reportError: vi.fn(),
  } as EmployeeSessionValue;
}

function renderScreen(api: EmployeeApi, path = '/clock/work', workerType?: '1099') {
  return render(
    <EmployeeSessionContext.Provider value={makeSession(api, workerType)}>
      <MemoryRouter initialEntries={[path]}>
        <Routes><Route path="/clock/work" element={<WorkLinesScreen />} /></Routes>
      </MemoryRouter>
    </EmployeeSessionContext.Provider>,
  );
}

function lineFields(index: number) {
  const line = screen.getAllByTestId('work-line')[index];
  const scoped = within(line);
  return {
    line,
    hours: scoped.getByLabelText('Hours'),
    minutes: scoped.getByLabelText('Minutes'),
    client: scoped.getByLabelText(/^Client/),
    category: scoped.getByLabelText(/^Category/),
    task: scoped.getByLabelText('Task'),
    period: scoped.getByLabelText('Service period'),
    comments: scoped.getByLabelText('Comments (optional)'),
    problem: scoped.getByTestId('work-line-problem'),
  };
}

describe('Log my day', () => {
  it('hides the day form and tabs when the company has no clients to choose from', async () => {
    const base = makeState();
    renderScreen(makeApi({ ...base, catalog: { ...base.catalog!, clients: [] } }));

    expect(await screen.findByText('Nothing to add here yet')).toBeTruthy();
    expect(screen.getByText(/Your employer doesn't ask for hours by client right now\. Clock in and out on Time clock as usual\./)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Go to Time clock' }).getAttribute('href')).toBe('/clock');
    expect(screen.queryByRole('tab', { name: 'Log my day' })).toBeNull();
    expect(screen.queryByRole('form', { name: 'Log my day' })).toBeNull();
  });

  it('offers recent clients first and the last 90 days of comments', async () => {
    renderScreen(makeApi(makeState()));
    await screen.findByRole('form', { name: 'Log my day' });

    const client = lineFields(0).client;
    const recent = within(client).getByRole('group', { name: 'Recent clients' });
    expect(within(recent).getAllByRole('option').map((option) => option.textContent)).toEqual(['Gamma Co']);
    expect(within(client).getByRole('group', { name: 'All clients' })).toBeTruthy();
    const datalist = document.getElementById(lineFields(0).comments.getAttribute('list') ?? '');
    expect(Array.from(datalist?.querySelectorAll('option') ?? []).map((option) => option.getAttribute('value'))).toEqual(['November bank rec', 'Team sync']);
  });

  it('submits duration-only lines with month, quarter and year service periods', async () => {
    const user = userEvent.setup();
    const api = makeApi(makeState());
    renderScreen(api);
    await screen.findByRole('form', { name: 'Log my day' });

    let fields = lineFields(0);
    await user.type(fields.hours, '1');
    await user.type(fields.minutes, '30');
    await user.selectOptions(fields.client, '2');
    await user.selectOptions(fields.category, '10');
    await user.selectOptions(fields.task, '20');
    await user.selectOptions(fields.period, 'month:2026-11-01');
    await user.type(fields.comments, 'November bank rec');

    await user.click(screen.getByRole('button', { name: 'Add line' }));
    fields = lineFields(1);
    await user.type(fields.minutes, '45');
    await user.selectOptions(fields.client, '2');
    await user.selectOptions(fields.category, '10');
    await user.selectOptions(fields.period, 'quarter:2026-10-01');

    await user.click(screen.getByRole('button', { name: 'Add line' }));
    fields = lineFields(2);
    await user.type(fields.minutes, '30');
    await user.selectOptions(fields.client, '1');
    await user.selectOptions(fields.category, '11');
    await user.selectOptions(fields.period, 'year:2026-01-01');

    expect(screen.getByTestId('day-summary').textContent).toBe('Total 2 h 45 min');
    await user.click(screen.getByRole('button', { name: 'Submit for review' }));

    await waitFor(() => expect(api.submitDayLog).toHaveBeenCalledTimes(1));
    const [linkId, actionKey, body] = vi.mocked(api.submitDayLog).mock.calls[0];
    expect(linkId).toBe('1');
    expect(actionKey).toMatch(/^day_/);
    expect(body).toEqual({
      workDate: '2026-12-07',
      lines: [
        { minutes: 90, client_id: '2', category_id: '10', task_id: '20', period_type: 'month', period_start: '2026-11-01', description: 'November bank rec' },
        { minutes: 45, client_id: '2', category_id: '10', task_id: null, period_type: 'quarter', period_start: '2026-10-01', description: null },
        { minutes: 30, client_id: '1', category_id: '11', task_id: null, period_type: 'year', period_start: '2026-01-01', description: null },
      ],
    });
    expect(await screen.findByText(/Submitted 1 h 30 min for Mon, Dec 7/)).toBeTruthy();
  });

  it('keeps an unsubmitted day after a refresh, then submits the restored lines once', async () => {
    const user = userEvent.setup();
    const api = makeApi(makeState());
    const first = renderScreen(api);
    await screen.findByRole('form', { name: 'Log my day' });
    const fields = lineFields(0);
    await user.type(fields.hours, '2');
    await user.selectOptions(fields.client, '2');
    await user.selectOptions(fields.period, 'year:2026-01-01');
    await user.type(fields.comments, 'Year-end planning');
    first.unmount();

    // A reload: a fresh screen reads the tab's saved draft.
    renderScreen(api);
    await screen.findByRole('form', { name: 'Log my day' });
    expect(screen.getByText("We kept the lines you hadn't submitted yet.")).toBeTruthy();
    const restored = lineFields(0);
    expect(restored.hours).toHaveProperty('value', '2');
    expect(restored.client).toHaveProperty('value', '2');
    expect(restored.period).toHaveProperty('value', 'year:2026-01-01');
    expect(restored.comments).toHaveProperty('value', 'Year-end planning');

    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    await waitFor(() => expect(api.submitDayLog).toHaveBeenCalledTimes(1));
    expect(vi.mocked(api.submitDayLog).mock.calls[0][2].lines[0]).toMatchObject({ minutes: 120, client_id: '2', period_type: 'year', description: 'Year-end planning' });
    await waitFor(() => expect(readWorkLineDrafts('1').day).toBeNull());
  });

  it('reuses the action key when a lost response is retried, and sign-out forgets the draft', async () => {
    const user = userEvent.setup();
    const submitDayLog = vi.fn()
      .mockRejectedValueOnce(new EmployeeApiError('network'))
      .mockResolvedValueOnce({ workLog: savedLog(), replayed: true });
    renderScreen(makeApi(makeState(), { submitDayLog }));
    await screen.findByRole('form', { name: 'Log my day' });
    await user.type(lineFields(0).minutes, '20');

    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    expect(await screen.findByText(/couldn't reach the server/)).toBeTruthy();
    expect(readWorkLineDrafts('1').day?.actionKey).toBe(submitDayLog.mock.calls[0][1]);
    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    await waitFor(() => expect(submitDayLog).toHaveBeenCalledTimes(2));
    expect(submitDayLog.mock.calls[1][1]).toBe(submitDayLog.mock.calls[0][1]);

    sessionStorage.setItem('emp-work-lines-draft:7', JSON.stringify({ day: { workDate: '2026-12-07', lines: [{ key: 'a', minutes: '5' }] }, splits: {} }));
    forgetWorkLineDrafts();
    expect(readWorkLineDrafts('7').day).toBeNull();
  });

  it('locks an unconfirmed day-log save on uncertain failure so edits cannot mint a duplicate key, and allows check or explicit discard', async () => {
    const user = userEvent.setup();
    const submitDayLog = vi.fn()
      .mockRejectedValueOnce(new EmployeeApiError('server', 500))
      .mockResolvedValueOnce({ workLog: savedLog(), replayed: true })
      .mockRejectedValueOnce(new EmployeeApiError('offline'))
      .mockResolvedValueOnce({ workLog: savedLog({ id: '902', totalMinutes: 45 }), replayed: false });
    const workLines = vi.fn().mockResolvedValue(makeState());
    renderScreen(makeApi(makeState(), { submitDayLog, workLines }));
    await screen.findByRole('form', { name: 'Log my day' });

    await user.type(lineFields(0).minutes, '20');
    await user.type(lineFields(0).comments, 'Original comment');
    await user.click(screen.getByRole('button', { name: 'Submit for review' }));

    expect(await screen.findByTestId('day-unconfirmed-actions')).toBeTruthy();
    const firstKey = submitDayLog.mock.calls[0][1];
    expect(readWorkLineDrafts('1').day).toMatchObject({ actionKey: firstKey, unconfirmed: true });
    // Inputs are locked so typing cannot silently discard the action key and mint a duplicate submission.
    expect(lineFields(0).comments).toHaveProperty('disabled', true);
    expect(lineFields(0).minutes).toHaveProperty('disabled', true);
    expect(screen.getByLabelText('Work date')).toHaveProperty('disabled', true);

    // Checking submitted days reloads from the server while preserving the unconfirmed key & payload.
    await user.click(screen.getByRole('button', { name: 'Check submitted days' }));
    await waitFor(() => expect(workLines).toHaveBeenCalledTimes(2));
    expect(await screen.findByTestId('day-unconfirmed-actions')).toBeTruthy();
    expect(readWorkLineDrafts('1').day).toMatchObject({ actionKey: firstKey, unconfirmed: true });

    // Retrying sends the exact same action key and payload.
    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    await waitFor(() => expect(submitDayLog).toHaveBeenCalledTimes(2));
    expect(submitDayLog.mock.calls[1][1]).toBe(firstKey);
    expect(submitDayLog.mock.calls[1][2]).toEqual(submitDayLog.mock.calls[0][2]);
    await waitFor(() => expect(screen.queryByTestId('day-unconfirmed-actions')).toBeNull());

    // After another uncertain failure, explicitly discarding unlocks the form and mints a fresh key on the next entry.
    await user.type(lineFields(0).minutes, '30');
    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    expect(await screen.findByTestId('day-unconfirmed-actions')).toBeTruthy();
    const discardedKey = submitDayLog.mock.calls[2][1];
    await user.click(screen.getByRole('button', { name: 'Discard & start a new entry' }));
    expect(screen.queryByTestId('day-unconfirmed-actions')).toBeNull();
    expect(readWorkLineDrafts('1').day).toBeNull();
    expect(lineFields(0).minutes).toHaveProperty('disabled', false);

    await user.type(lineFields(0).minutes, '45');
    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    await waitFor(() => expect(submitDayLog).toHaveBeenCalledTimes(4));
    expect(submitDayLog.mock.calls[3][1]).not.toBe(discardedKey);
    expect(submitDayLog.mock.calls[3][2].lines[0]).toMatchObject({ minutes: 45 });
  });
});

describe('required details on both sides of the cutover', () => {
  const rules = { requiredFrom: '2026-12-07', taskRequired: true };

  it('blocks a line without a client and category from the required date, and allows it the day before', async () => {
    const user = userEvent.setup();
    const api = makeApi(makeState({ rules }));
    renderScreen(api);
    await screen.findByRole('form', { name: 'Log my day' });
    expect(screen.getByText(/every line needs a client and a category, and a task when the category has tasks/)).toBeTruthy();
    await user.type(lineFields(0).minutes, '30');

    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    expect(lineFields(0).problem.textContent).toBe('Needs a client and a category.');
    expect(api.submitDayLog).not.toHaveBeenCalled();

    const date = screen.getByLabelText('Work date');
    await user.clear(date);
    await user.type(date, '2026-12-06');
    expect(lineFields(0).problem.textContent).toBe('');
    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    await waitFor(() => expect(api.submitDayLog).toHaveBeenCalledTimes(1));
    expect(vi.mocked(api.submitDayLog).mock.calls[0][2]).toMatchObject({ workDate: '2026-12-06', lines: [{ minutes: 30, client_id: null }] });
  });

  it('needs a task only for a category with active tasks', async () => {
    const user = userEvent.setup();
    const api = makeApi(makeState({ rules }));
    renderScreen(api);
    await screen.findByRole('form', { name: 'Log my day' });
    let fields = lineFields(0);
    await user.type(fields.minutes, '30');
    await user.selectOptions(fields.client, '2');
    await user.selectOptions(fields.category, '10');
    await user.click(screen.getByRole('button', { name: 'Add line' }));
    fields = lineFields(1);
    await user.type(fields.minutes, '15');
    await user.selectOptions(fields.client, '1');
    await user.selectOptions(fields.category, '11');
    expect(fields.task).toHaveProperty('disabled', true);

    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    expect(lineFields(0).problem.textContent).toBe('Needs a task.');
    expect(lineFields(1).problem.textContent).toBe('');
    expect(api.submitDayLog).not.toHaveBeenCalled();

    await user.selectOptions(lineFields(0).task, '20');
    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    await waitFor(() => expect(api.submitDayLog).toHaveBeenCalledTimes(1));
  });

  it('marks the line the server refused when the rule changed since the screen loaded', async () => {
    const user = userEvent.setup();
    const error = new EmployeeApiError('work_details_required', 422, null, null, {
      code: 'work_details_required', lines: [{ line: 2, missing: ['client', 'category'] }], required_from: '2026-12-07',
    });
    renderScreen(makeApi(makeState(), { submitDayLog: vi.fn().mockRejectedValue(error) }));
    await screen.findByRole('form', { name: 'Log my day' });
    await user.type(lineFields(0).minutes, '30');
    await user.click(screen.getByRole('button', { name: 'Add line' }));
    await user.type(lineFields(1).minutes, '10');

    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    expect(await screen.findByText('Some lines need more details. Fix the lines marked below.')).toBeTruthy();
    expect(lineFields(1).problem.textContent).toBe('Needs a client and a category.');
    expect(lineFields(0).problem.textContent).toBe('');
    // Definitive 422 rejection never locks the form into unconfirmed confirmation mode.
    expect(screen.queryByTestId('day-unconfirmed-actions')).toBeNull();
    expect(lineFields(1).client).toHaveProperty('disabled', false);
    expect(readWorkLineDrafts('1').day?.unconfirmed).toBeUndefined();
  });

  it('shows feedback without moving the tapped button or the lines (UI-07)', async () => {
    const user = userEvent.setup();
    renderScreen(makeApi(makeState({ rules })));
    const form = await screen.findByRole('form', { name: 'Log my day' });
    await user.type(lineFields(0).minutes, '30');
    const submit = screen.getByRole('button', { name: 'Submit for review' });
    const problemSlot = lineFields(0).problem;
    const messageSlot = form.querySelector('.emp-work-message-slot');
    const before = Array.from(form.querySelectorAll('*')).indexOf(submit);
    expect(problemSlot.textContent).toBe('');
    expect(messageSlot?.childElementCount).toBe(0);

    await user.click(submit);

    // The same reserved slots now hold the feedback; nothing was inserted ahead of the button.
    expect(lineFields(0).problem).toBe(problemSlot);
    expect(problemSlot.textContent).toBe('Needs a client and a category.');
    expect(Array.from(form.querySelectorAll('*')).indexOf(submit)).toBe(before);
    expect(form.querySelector('.emp-work-message-slot')).toBe(messageSlot);
    expect(within(messageSlot as HTMLElement).getByRole('alert').textContent).toBe('Fix the lines marked above, then submit.');
  });
});

describe('Split a session', () => {
  const session = {
    shiftId: '501', workDate: '2026-12-07', clockedInAt: '2026-12-07T08:00:00+10:00', clockedOutAt: '2026-12-07T12:00:00+10:00',
    workedMinutes: 240, splittable: true, workLog: null,
    startedUnder: {
      clientId: '2', clientName: 'Alpha Co', clientStatus: 'active', categoryId: '10', categoryName: 'Bookkeeping', categoryStatus: 'active',
      taskId: null, taskName: null, taskStatus: null,
    },
  };

  it('starts from the clock-in choice, makes the lines add up to the session, and saves the split', async () => {
    const user = userEvent.setup();
    const splitSession = vi.fn().mockResolvedValue({
      workLog: savedLog({ id: '901', kind: 'shift_split', shiftId: '501', totalMinutes: 240, reviewStatus: 'not_required' }), replayed: false,
    });
    renderScreen(makeApi(makeState({ sessions: [session] }), { splitSession }), '/clock/work?tab=split');
    expect(await screen.findByText(/240|4 h worked/)).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Split' }));

    let first = lineFields(0);
    expect(first.hours).toHaveProperty('value', '4');
    expect(first.client).toHaveProperty('value', '2');
    expect(first.category).toHaveProperty('value', '10');
    expect(screen.getByTestId('split-501-summary').textContent).toBe('All 4 h allocated');

    await user.clear(first.hours);
    await user.type(first.hours, '3');
    expect(screen.getByTestId('split-501-summary').textContent).toBe('1 h left to allocate of 4 h');
    await user.click(screen.getByRole('button', { name: 'Split across another client' }));
    const second = lineFields(1);
    expect(second.hours).toHaveProperty('value', '1');
    await user.selectOptions(second.client, '1');
    await user.selectOptions(second.category, '11');
    await user.selectOptions(second.period, 'month:2026-11-01');
    first = lineFields(0);
    await user.selectOptions(first.task, '20');

    await user.click(screen.getByRole('button', { name: 'Save split' }));
    await waitFor(() => expect(splitSession).toHaveBeenCalledTimes(1));
    expect(splitSession.mock.calls[0][2]).toEqual({
      shiftId: '501',
      lines: [
        { minutes: 180, client_id: '2', category_id: '10', task_id: '20', period_type: null, period_start: null, description: null },
        { minutes: 60, client_id: '1', category_id: '11', task_id: null, period_type: 'month', period_start: '2026-11-01', description: null },
      ],
    });
    expect(await screen.findByText('Saved the split for Mon, Dec 7.')).toBeTruthy();
    expect(screen.getByText('Split')).toBeTruthy();
  });

  it('refuses a split that leaves time over, and keeps the open session and lines after a refresh', async () => {
    const user = userEvent.setup();
    const api = makeApi(makeState({ sessions: [session] }));
    const first = renderScreen(api, '/clock/work?tab=split&shift=501');
    await screen.findByTestId('split-501-editor');
    await user.clear(lineFields(0).hours);
    await user.type(lineFields(0).hours, '2');
    await user.click(screen.getByRole('button', { name: 'Save split' }));
    expect(await screen.findByText("The lines must add up to the session's time.")).toBeTruthy();
    expect(api.splitSession).not.toHaveBeenCalled();
    first.unmount();

    renderScreen(api, '/clock/work?tab=split&shift=501');
    await screen.findByTestId('split-501-editor');
    expect(lineFields(0).hours).toHaveProperty('value', '2');
    expect(screen.getByText("We kept the split you hadn't saved yet.")).toBeTruthy();
  });

  it('preserves a concurrent split draft when an in-flight day submission resolves, and vice versa', async () => {
    const user = userEvent.setup();
    let resolveDay!: (value: { workLog: SavedWorkLog; replayed: boolean }) => void;
    let resolveSplit!: (value: { workLog: SavedWorkLog; replayed: boolean }) => void;
    const submitDayLog = vi.fn().mockImplementation(
      () => new Promise<{ workLog: SavedWorkLog; replayed: boolean }>((resolve) => { resolveDay = resolve; }),
    );
    const splitSession = vi.fn().mockImplementation(
      () => new Promise<{ workLog: SavedWorkLog; replayed: boolean }>((resolve) => { resolveSplit = resolve; }),
    );
    renderScreen(makeApi(makeState({ sessions: [session] }), { submitDayLog, splitSession }));
    await screen.findByRole('form', { name: 'Log my day' });

    // 1) Start a day submission, switch to Split while it is in flight, and edit a split draft.
    await user.type(lineFields(0).minutes, '30');
    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    await waitFor(() => expect(submitDayLog).toHaveBeenCalledTimes(1));

    await user.click(screen.getByRole('tab', { name: 'Split a shift' }));
    await user.click(await screen.findByRole('button', { name: 'Split' }));
    await user.clear(lineFields(0).hours);
    await user.type(lineFields(0).hours, '2');
    expect(readWorkLineDrafts('1').splits['501']?.lines[0]?.hours).toBe('2');

    // Day POST finishes: clears only the day draft, leaving the concurrent split draft untouched.
    resolveDay({ workLog: savedLog({ id: '910', totalMinutes: 30 }), replayed: false });
    await waitFor(() => expect(readWorkLineDrafts('1').day).toBeNull());
    expect(readWorkLineDrafts('1').splits['501']?.lines[0]?.hours).toBe('2');
    expect(lineFields(0).hours).toHaveProperty('value', '2');

    // 2) Now fix the split back to 4 h, start saving the split, switch to Log my day while in flight, and type a day draft.
    await user.clear(lineFields(0).hours);
    await user.type(lineFields(0).hours, '4');
    await user.click(screen.getByRole('button', { name: 'Save split' }));
    await waitFor(() => expect(splitSession).toHaveBeenCalledTimes(1));

    await user.click(screen.getByRole('tab', { name: 'Log my day' }));
    await screen.findByRole('form', { name: 'Log my day' });
    await user.type(lineFields(0).minutes, '45');
    await user.type(lineFields(0).comments, 'Concurrent day draft');
    expect(readWorkLineDrafts('1').day?.lines[0]?.description).toBe('Concurrent day draft');

    // Split POST finishes: removes only the split draft, preserving the concurrent day draft.
    resolveSplit({
      workLog: savedLog({ id: '911', kind: 'shift_split', shiftId: '501', totalMinutes: 240, reviewStatus: 'not_required' }),
      replayed: false,
    });
    await waitFor(() => expect(readWorkLineDrafts('1').splits['501']).toBeUndefined());
    expect(readWorkLineDrafts('1').day?.lines[0]).toMatchObject({ minutes: '45', description: 'Concurrent day draft' });
    expect(lineFields(0).comments).toHaveProperty('value', 'Concurrent day draft');
  });
});

describe('choices that are no longer on offer', () => {
  const startedUnder = {
    clientId: '2', clientName: 'Alpha Co', clientStatus: 'archived', categoryId: '10', categoryName: 'Bookkeeping', categoryStatus: 'active',
    taskId: '20', taskName: 'Bank reconciliation', taskStatus: 'active',
  };
  const archivedSession = {
    shiftId: '502', workDate: '2026-12-07', clockedInAt: '2026-12-07T08:00:00+10:00', clockedOutAt: '2026-12-07T12:00:00+10:00',
    workedMinutes: 240, splittable: true, workLog: null, startedUnder,
  };

  function draftOf(lines: Array<Record<string, string>>) {
    return JSON.stringify({ day: { workDate: '2026-12-07', actionKey: null, lines }, splits: {} });
  }

  it('starts a split without a clock-in client Tax has archived, and the category and task that hung off it', async () => {
    renderScreen(makeApi(makeState({ sessions: [archivedSession] })), '/clock/work?tab=split&shift=502');
    await screen.findByTestId('split-502-editor');

    const first = lineFields(0);
    expect(first.hours).toHaveProperty('value', '4');
    expect(first.client).toHaveProperty('value', '');
    expect(first.category).toHaveProperty('value', '');
    expect(first.task).toHaveProperty('value', '');
  });

  it('drops restored picks the catalog no longer offers, with whatever hung off them', async () => {
    sessionStorage.setItem('emp-work-lines-draft:1', draftOf([
      { key: 'gone', hours: '1', minutes: '', clientId: '99', categoryId: '10', taskId: '20', period: '', description: 'Kept text' },
      { key: 'kept', hours: '', minutes: '30', clientId: '2', categoryId: '10', taskId: '20', period: '', description: '' },
    ]));
    renderScreen(makeApi(makeState()));
    await screen.findByRole('form', { name: 'Log my day' });

    expect(lineFields(0).client).toHaveProperty('value', '');
    expect(lineFields(0).category).toHaveProperty('value', '');
    expect(lineFields(0).task).toHaveProperty('value', '');
    expect(lineFields(0).comments).toHaveProperty('value', 'Kept text');
    expect(lineFields(1).client).toHaveProperty('value', '2');
    expect(lineFields(1).task).toHaveProperty('value', '20');
  });

  it('clears the category and task when the client is cleared', async () => {
    const user = userEvent.setup();
    renderScreen(makeApi(makeState()));
    await screen.findByRole('form', { name: 'Log my day' });
    const fields = lineFields(0);
    await user.selectOptions(fields.client, '2');
    await user.selectOptions(fields.category, '10');
    await user.selectOptions(fields.task, '20');

    await user.selectOptions(fields.client, '');
    expect(lineFields(0).category).toHaveProperty('value', '');
    expect(lineFields(0).task).toHaveProperty('value', '');
  });

  it('keeps a saved service period outside the usual range chosen', async () => {
    sessionStorage.setItem('emp-work-lines-draft:1', draftOf([
      { key: 'old', hours: '1', minutes: '', clientId: '', categoryId: '', taskId: '', period: 'month:2024-12-01', description: '' },
    ]));
    renderScreen(makeApi(makeState()));
    await screen.findByRole('form', { name: 'Log my day' });

    const period = lineFields(0).period as HTMLSelectElement;
    expect(period.value).toBe('month:2024-12-01');
    expect(within(period).getByRole('option', { name: 'December 2024' })).toBeTruthy();
  });
});

describe('a screen that holds still (UI-07)', () => {
  it('keeps Line 1 and the Submit button in place when Submit is tapped on an untouched form', async () => {
    const user = userEvent.setup();
    renderScreen(makeApi(makeState()));
    const form = await screen.findByRole('form', { name: 'Log my day' });
    const firstLine = screen.getAllByTestId('work-line')[0];
    const submit = screen.getByRole('button', { name: 'Submit for review' });
    const position = Array.from(form.querySelectorAll('*')).indexOf(submit);

    await user.click(submit);

    // Same DOM node: the line wasn't remounted under a new key, so focus and typing survive.
    expect(screen.getAllByTestId('work-line')[0]).toBe(firstLine);
    expect(Array.from(form.querySelectorAll('*')).indexOf(submit)).toBe(position);
  });

  it('reserves the Work date problem, so a blank or out-of-range date moves nothing', async () => {
    const user = userEvent.setup();
    renderScreen(makeApi(makeState()));
    const form = await screen.findByRole('form', { name: 'Log my day' });
    const slot = screen.getByTestId('day-date-problem');
    const submit = screen.getByRole('button', { name: 'Submit for review' });
    const position = Array.from(form.querySelectorAll('*')).indexOf(submit);
    expect(slot.className).toContain('emp-work-line-problem');
    expect(slot.textContent).toBe('');

    const date = screen.getByLabelText('Work date');
    await user.clear(date);
    await user.type(date, '2026-10-01');
    await user.click(submit);

    expect(screen.getByTestId('day-date-problem')).toBe(slot);
    expect(slot.textContent).toBe('Choose a date from Fri, Nov 6 to Mon, Dec 7.');
    expect(date.getAttribute('aria-describedby')).toBe(slot.id);
    expect(Array.from(form.querySelectorAll('*')).indexOf(submit)).toBe(position);
  });

  it('keeps the restored-draft notice in a reserved slot, so its going away moves nothing', async () => {
    const user = userEvent.setup();
    sessionStorage.setItem('emp-work-lines-draft:1', JSON.stringify({
      day: { workDate: '2026-12-07', actionKey: null, lines: [{ key: 'a', hours: '1', minutes: '', clientId: '', categoryId: '', taskId: '', period: '', description: '' }] },
      splits: {},
    }));
    const api = makeApi(makeState());
    renderScreen(api);
    const form = await screen.findByRole('form', { name: 'Log my day' });
    const slot = screen.getByTestId('day-restored-slot');
    expect(form.contains(slot)).toBe(true);
    // The slot, not the notice, holds the height (CSS min-height), so the notice leaving moves nothing.
    expect(slot.className).toContain('emp-work-message-slot');
    expect(within(slot).getByText("We kept the lines you hadn't submitted yet.")).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    await waitFor(() => expect(api.submitDayLog).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(within(screen.getByTestId('day-restored-slot')).queryByText(/We kept the lines/)).toBeNull());
    expect(screen.getByTestId('day-restored-slot')).toBe(slot);
    expect(form.contains(slot)).toBe(true);
  });
});

// Review 2, point 7: a 1099 contractor has no manager or employer there.
describe('a contractor\'s work lines', () => {
  it('says the company, not your manager or employer, in a refusal, a correction and a missing client list', async () => {
    const user = userEvent.setup();
    const submitDayLog = vi.fn().mockRejectedValueOnce(new EmployeeApiError('work_lines_unavailable', 409));
    const corrected = savedLog({ id: '903', reviewStatus: 'not_required', corrected: true });
    renderScreen(makeApi(makeState({ dayLogs: [corrected] }), { submitDayLog }), '/clock/work', '1099');
    await screen.findByRole('form', { name: 'Log my day' });
    expect(screen.getByText('Corrected by the company')).toBeTruthy();
    await user.type(lineFields(0).minutes, '20');
    await user.click(screen.getByRole('button', { name: 'Submit for review' }));
    expect(await screen.findByText("Work lines aren't available for the company right now. Your lines are still here.")).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/your manager|your employer/i);
    cleanup();

    renderScreen(makeApi(makeState({ catalog: null as unknown as WorkLinesState['catalog'] })), '/clock/work', '1099');
    expect(await screen.findByText(/The company doesn't ask for hours by client right now/)).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/your manager|your employer/i);
  });

  it('keeps the employee words for an employee', async () => {
    renderScreen(makeApi(makeState({ dayLogs: [savedLog({ id: '903', reviewStatus: 'not_required', corrected: true })] })));
    expect(await screen.findByText('Corrected by your manager')).toBeTruthy();
  });
});
