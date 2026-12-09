// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { DailyTask, DailyTaskBoard } from '@/services/tax-practice-work';
import { TaxDailyTasks } from './TaxDailyTasks';

const mocks = vi.hoisted(() => ({
  api: {
    listDailyTasks: vi.fn(), createDailyTask: vi.fn(), updateDailyTask: vi.fn(), deleteDailyTask: vi.fn(), reorderDailyTasks: vi.fn(),
    bulkCreateDailyTasks: vi.fn(), copyDailyTasks: vi.fn(), previewDailyTaskImport: vi.fn(), runDailyTaskImport: vi.fn(),
  },
  practice: { listClients: vi.fn(), listClientReturns: vi.fn() },
}));
vi.mock('@/services/tax-practice-work', () => ({ taxWorkApi: mocks.api }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.practice }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee' as const };

const task = (overrides: Partial<DailyTask>): DailyTask => ({
  id: 1, task_date: '2026-12-08', title: 'Call example client about W-2', description: null, priority: 'high', status: 'not_started', done: false,
  position: 0, due_on: '2026-12-09', assigned_to_id: 3, created_by_id: 3, completed_at: null, completed_by_id: null, tax_client_id: 12,
  tax_client_name: 'Example Trading LLC', practice_service_type_id: null, tax_return_id: 72, copied_from_id: null,
  created_at: '2026-12-08T00:00:00Z', updated_at: '2026-12-08T00:00:00Z', ...overrides,
});

const board = (tasks: DailyTask[], date = '2026-12-08'): DailyTaskBoard => ({
  daily_tasks: tasks, meta: { from: date, to: date, scope: 'mine', today: '2026-12-08' }, statuses: [], done_statuses: [], priorities: [],
});

function Where() {
  return <p data-testid="where">{useLocation().search}</p>;
}

function renderBoard(path = '/tax/daily-tasks?date=2026-12-08') {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={context}>
        <TaxDailyTasks />
        <Where />
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(new Date('2026-12-08T02:00:00Z')); // 2026-12-08 12:00 Guam (ChST)
  vi.resetAllMocks();
  sessionStorage.clear();
  mocks.practice.listClients.mockResolvedValue({ items: [], page: 1, perPage: 8, total: 0 });
  mocks.practice.listClientReturns.mockResolvedValue({ returns: [], meta: { total: 0 } });
  mocks.api.listDailyTasks.mockResolvedValue(board([task({}), task({ id: 2, title: 'Review sample return', priority: 'normal', tax_client_id: null, tax_client_name: null, tax_return_id: null })]));
});
afterEach(() => {
  cleanup();
  vi.useRealTimers();
});

describe('Daily Task Board', () => {
  it('labels the board date as Guam (ChST), links clients and returns, and asks for my open tasks', async () => {
    renderBoard();
    expect(await screen.findByText('Board date · Guam (ChST)')).toBeTruthy();
    expect(screen.getByRole('heading', { name: /Tuesday, Dec 8, 2026/ })).toBeTruthy();
    const list = screen.getByRole('list', { name: 'Daily tasks' });
    expect(within(list).getByRole('link', { name: 'Example Trading LLC' }).getAttribute('href')).toBe('/tax/clients/12');
    expect(within(list).getByRole('link', { name: 'Open return' }).getAttribute('href')).toBe('/tax/returns/72');
    expect(mocks.api.listDailyTasks).toHaveBeenCalledWith(expect.objectContaining({ date: '2026-12-08', scope: 'mine', status: 'open' }), expect.anything());
  });

  it('ignores a slow answer for the previous date once the date changes', async () => {
    let resolveOld: (value: DailyTaskBoard) => void = () => undefined;
    mocks.api.listDailyTasks
      .mockImplementationOnce(() => new Promise((resolve) => { resolveOld = resolve; }))
      .mockResolvedValueOnce(board([task({ id: 9, title: 'Next-day task', task_date: '2026-12-09' })], '2026-12-09'));
    renderBoard();
    fireEvent.click(screen.getByRole('button', { name: 'Next day' }));
    expect(await screen.findAllByText('Next-day task')).toBeTruthy();
    await act(async () => {
      resolveOld(board([task({ id: 99, title: 'Stale task' })]));
      await Promise.resolve();
    });
    expect(screen.queryByText('Stale task')).toBeNull();
    expect(screen.getByTestId('where').textContent).toContain('date=2026-12-09');
  });

  it('keeps a reorder answered after the date changed off the new date, and locks row actions while the date loads', async () => {
    let finishReorder: (value: DailyTask[]) => void = () => undefined;
    let finishNextDay: (value: DailyTaskBoard) => void = () => undefined;
    mocks.api.reorderDailyTasks.mockImplementationOnce(() => new Promise((resolve) => { finishReorder = resolve; }));
    renderBoard('/tax/daily-tasks?date=2026-12-08&scope=firm&status=all');
    const list = await screen.findByRole('list', { name: 'Daily tasks' });
    await userEvent.click(within(list).getByRole('button', { name: 'Move Review sample return up' }));
    expect(mocks.api.reorderDailyTasks).toHaveBeenCalledWith('2026-12-08', [2, 1]);

    mocks.api.listDailyTasks.mockImplementationOnce(() => new Promise((resolve) => { finishNextDay = resolve; }));
    fireEvent.click(screen.getByRole('button', { name: 'Next day' }));
    await waitFor(() => expect(mocks.api.listDailyTasks).toHaveBeenLastCalledWith(expect.objectContaining({ date: '2026-12-09' }), expect.anything()));
    // The previous date's rows stay visible while the next one loads, but can't be acted on.
    for (const name of ['Move Call example client about W-2 down', 'Edit Review sample return', 'Delete Review sample return']) {
      expect((within(list).getByRole('button', { name }) as HTMLButtonElement).disabled).toBe(true);
    }
    expect((within(list).getByLabelText('Status of Review sample return') as HTMLSelectElement).disabled).toBe(true);

    finishNextDay(board([task({ id: 9, title: 'Next-day task', task_date: '2026-12-09' })], '2026-12-09'));
    expect(await screen.findAllByText('Next-day task')).toBeTruthy();
    await act(async () => {
      finishReorder([task({ id: 2, title: 'Review sample return' }), task({})]);
      await Promise.resolve();
    });
    expect(screen.queryAllByText('Review sample return')).toHaveLength(0);
    expect(screen.getAllByText('Next-day task').length).toBeGreaterThan(0);
  });

  it('restores the saved filters on arrival without loading or saving over them with the default board first', async () => {
    sessionStorage.setItem('tax-practice:3:1:daily-board-search', '?scope=firm&status=done');
    renderBoard('/tax/daily-tasks');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('?scope=firm&status=done'));
    await waitFor(() => expect(mocks.api.listDailyTasks).toHaveBeenCalled());
    expect(mocks.api.listDailyTasks).toHaveBeenCalledTimes(1);
    expect(mocks.api.listDailyTasks).toHaveBeenCalledWith(expect.objectContaining({ scope: 'firm', status: 'done' }), expect.anything());
    expect(sessionStorage.getItem('tax-practice:3:1:daily-board-search')).toBe('?scope=firm&status=done');
  });

  it('copies selected tasks to the next day and says how many were already there', async () => {
    mocks.api.copyDailyTasks.mockResolvedValue({ daily_tasks: [], created_count: 1, skipped_ids: [2] });
    renderBoard();
    const list = await screen.findByRole('list', { name: 'Daily tasks' });
    await userEvent.click(within(list).getByRole('checkbox', { name: 'Select Call example client about W-2' }));
    await userEvent.click(within(list).getByRole('checkbox', { name: 'Select Review sample return' }));
    await userEvent.click(screen.getByRole('button', { name: 'Copy to another date' }));
    const dialog = screen.getByRole('dialog', { name: 'Copy 2 tasks to another date' });
    expect((within(dialog).getByLabelText('Copy to (Guam, ChST)') as HTMLInputElement).value).toBe('2026-12-09');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Copy tasks' }));
    await waitFor(() => expect(mocks.api.copyDailyTasks).toHaveBeenCalledWith([1, 2], '2026-12-09'));
    expect(await screen.findByText('Copied 1 task to Dec 9, 2026; 1 was already there.')).toBeTruthy();
  });

  it('keeps a new task’s draft on its own date only', async () => {
    renderBoard();
    await userEvent.click(await screen.findByRole('button', { name: 'Add a task' }));
    const dialog = screen.getByRole('dialog', { name: 'Add a task' });
    await userEvent.type(within(dialog).getByLabelText('Task'), 'Draft for the 8th');
    expect(sessionStorage.getItem('tax-practice:3:1:daily-task-draft:2026-12-08')).toContain('Draft for the 8th');
    expect(sessionStorage.getItem('tax-practice:3:1:daily-task-draft:2026-12-09')).toBeNull();
  });

  it('never carries an unsaved edit from one task into the next one opened', async () => {
    renderBoard();
    const list = await screen.findByRole('list', { name: 'Daily tasks' });
    await userEvent.click(within(list).getByRole('button', { name: 'Edit Call example client about W-2' }));
    const first = screen.getByRole('dialog', { name: 'Edit Call example client about W-2' });
    await userEvent.clear(within(first).getByLabelText('Task'));
    await userEvent.type(within(first).getByLabelText('Task'), 'Unsaved change');
    await userEvent.click(within(first).getByRole('button', { name: 'Cancel' }));
    await userEvent.click(within(list).getByRole('button', { name: 'Edit Review sample return' }));
    const second = await screen.findByRole('dialog', { name: 'Edit Review sample return' });
    expect((within(second).getByLabelText('Task') as HTMLInputElement).value).toBe('Review sample return');
    expect(mocks.api.updateDailyTask).not.toHaveBeenCalled();
  });

  it('previews a spreadsheet, explains formula and row problems, and imports the good rows only when asked', async () => {
    mocks.api.previewDailyTaskImport.mockResolvedValue({
      format: 'csv', task_date: '2026-12-08', total_rows: 2, valid_rows: 1, invalid_rows: 1, ignored_columns: ['color'], dry_run: true,
      rows: [
        { row_number: 2, status: 'valid', title: 'Call example client', task_status: 'not_started', priority: 'normal', errors: [] },
        { row_number: 3, status: 'invalid', title: '=SUM(A1)', task_status: null, priority: null, errors: ['Formulas aren\'t imported; paste the values instead'] },
      ],
    });
    mocks.api.runDailyTaskImport.mockResolvedValue({ created_count: 1 });
    renderBoard();
    await userEvent.click(await screen.findByRole('button', { name: 'Import spreadsheet' }));
    const dialog = screen.getByRole('dialog', { name: 'Import tasks from a spreadsheet' });
    const file = new File(['title\nCall example client\n=SUM(A1)\n'], 'tasks.csv', { type: 'text/csv' });
    await userEvent.upload(within(dialog).getByLabelText('Spreadsheet'), file);
    await userEvent.click(within(dialog).getByRole('button', { name: 'Check file' }));
    expect(await within(dialog).findByText('2 rows: 1 ready, 1 with problems.')).toBeTruthy();
    expect(within(dialog).getByText('Formulas aren\'t imported; paste the values instead.')).toBeTruthy();
    expect(within(dialog).getByText(/These columns aren’t used and will be ignored: color/)).toBeTruthy();
    const importButton = within(dialog).getByRole('button', { name: 'Import 2 tasks' }) as HTMLButtonElement;
    expect(importButton.disabled).toBe(true);
    await userEvent.click(within(dialog).getByRole('checkbox', { name: /Skip the 1 row with problems/ }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Import 1 task' }));
    await waitFor(() => expect(mocks.api.runDailyTaskImport).toHaveBeenCalledWith(file, '2026-12-08', true));
    expect(await screen.findByText('Imported 1 task.')).toBeTruthy();
  });

  it('refuses an oversized or unsupported file before sending it, and explains a refused workbook', async () => {
    mocks.api.previewDailyTaskImport.mockRejectedValue(new ApiError('Refused', 422, undefined, { code: 'file_macros_refused' }));
    renderBoard();
    await userEvent.click(await screen.findByRole('button', { name: 'Import spreadsheet' }));
    const dialog = screen.getByRole('dialog', { name: 'Import tasks from a spreadsheet' });
    const input = within(dialog).getByLabelText('Spreadsheet');
    fireEvent.change(input, { target: { files: [new File(['x'.repeat(1024 * 1024 + 1)], 'big.csv', { type: 'text/csv' })] } });
    expect(within(dialog).getByText(/CSV files can be up to 1 MB/)).toBeTruthy();
    fireEvent.change(input, { target: { files: [new File(['x'], 'old.xls')] } });
    expect(within(dialog).getByText(/Choose a CSV or Excel \(\.xlsx\) file/)).toBeTruthy();
    fireEvent.change(input, { target: { files: [new File(['PK'], 'macro.xlsx')] } });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Check file' }));
    expect(await within(dialog).findByText(/Workbooks with macros are refused for safety/)).toBeTruthy();
    expect(mocks.api.previewDailyTaskImport).toHaveBeenCalledTimes(1);
  });

  it('says the board isn’t available yet when the server doesn’t have it', async () => {
    mocks.api.listDailyTasks.mockRejectedValue(new ApiError('Not Found', 404, undefined, {}));
    renderBoard();
    expect(await screen.findByRole('heading', { name: 'The Daily Task Board isn’t available yet' })).toBeTruthy();
  });
});
