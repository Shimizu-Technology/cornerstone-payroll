// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation, useNavigate, type NavigateFunction } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import {
  timekeepingStaffTimeHistoryApi as historyApi,
  type HistoryEntry,
  type HistoryImport,
  type HistoryItem,
  type HistoryWorkspace,
} from '@/services/timekeeping-staff-time-history';
import TimekeepingStaffTimeHistory from './TimekeepingStaffTimeHistory';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

const unmappedClient: HistoryItem = {
  id: '11', kind: 'unmapped_client', subject_key: 'client:77', status: 'open', source_entry_id: null,
  detail: { source_id: 77, entries: 2 }, allowed_dispositions: ['accept_as_is', 'exclude'], disposition: null,
  disposition_reason: null, disposed_by: null, disposed_at: null, updated_at: '2026-12-07T00:00:00Z',
};
const heldCorrection: HistoryItem = {
  id: '12', kind: 'unauthorized_correction', subject_key: 'entry:1:rev:1', status: 'open', source_entry_id: 1,
  detail: { revision: 1, prior_revision: 0, minutes: 180, prior_minutes: 150, reason: 'exported', revision_id: 9 },
  allowed_dispositions: ['accept_correction', 'keep_prior_revision'], disposition: null, disposition_reason: null,
  disposed_by: null, disposed_at: null, updated_at: '2026-12-07T00:00:00Z',
};

function importRow(overrides: Partial<HistoryImport> = {}): HistoryImport {
  return {
    id: '5', export_id: 'tax-hist-1', status: 'completed', range_start: '2026-01-01', range_end: '2026-11-30', chunk_count: 2,
    next_chunk: 2, expected: { entries: 6 }, received: { entries: 6 }, changes: {}, failed_attempts: 0, last_error_message: null,
    last_failed_at: null, started_at: '2026-12-07T00:00:00Z', completed_at: '2026-12-07T00:05:00Z', stopped_at: null, stop_reason: null, ...overrides,
  };
}

function workspace(overrides: Partial<HistoryWorkspace> = {}): HistoryWorkspace {
  return {
    imports: [importRow()],
    summary: {
      totals: { entries: 6, revisions: 7, held_revisions: 1, recorded_minutes: 840, allocations: 3, duration_only_entries: 1,
        unassigned_entries: 1, exports: 1, practice_references: 3 },
      review_states: [{ value: 'approved', entries: 3, minutes: 570 }, { value: 'denied', entries: 1, minutes: 45 }],
      entry_statuses: [], overtime_statuses: [],
      by_worker: [
        { tax_user_id: 502, email: 'former-staff@demo.example', role: 'client', entries: 1, minutes: 75, mapping: null },
        { tax_user_id: 501, email: 'ana@demo.example', role: 'employee', entries: 5, minutes: 765, mapping: { disposition: 'employee', employee_name: 'Ana Cruz' } },
      ],
      by_client: [],
      items: { by_status: { open: 2, resolved: 1 }, open_by_kind: {} },
    },
    items: [unmappedClient, heldCorrection],
    items_total: 2,
    dispositions: { accept_as_is: 'Accept as recorded', exclude: 'Leave out of reconciliation', accept_correction: 'Accept the correction', keep_prior_revision: 'Keep the earlier revision' },
    practice_link_available: true,
    ...overrides,
  };
}

const entry: HistoryEntry = {
  source_entry_id: 1,
  revisions: [
    { id: '8', revision: 0, acceptance: 'accepted', current: true, work_date: '2026-03-02', tax_user_id: 501, staff_role: 'employee', recorded_minutes: 150,
      approval_status: 'approved', overtime_status: null, entry_status: 'completed', entry_method: 'clock', client_source_id: 2, locked_at: null,
      allocations: [], correction: null, payload_checksum: 'a'.repeat(64), imported_at: '2026-12-07T00:00:00Z' },
    { id: '9', revision: 1, acceptance: 'held', current: false, work_date: '2026-03-02', tax_user_id: 501, staff_role: 'employee', recorded_minutes: 180,
      approval_status: 'approved', overtime_status: null, entry_status: 'completed', entry_method: 'clock', client_source_id: 2, locked_at: null,
      allocations: [], correction: null, payload_checksum: 'b'.repeat(64), imported_at: '2026-12-07T00:10:00Z' },
  ],
  practice_references: [
    { id: '3', kind: 'tax_return', source_ref_id: 700, client_source_id: null, label: '2025 1040 · Alpha Co', status: null,
      practice_path: '/admin/returns/700', practice_url: 'https://tax.example.com/admin/returns/700' },
  ],
  exports: [
    { public_id: 'exp-1', export_type: 'payroll_hours_pdf', tax_checksum: 'c'.repeat(64), state: 'active', protects_entries: true,
      generated_at: '2026-03-16T00:00:00Z', stale_at: null, stale_reason: null, start_date: '2026-03-01', end_date: '2026-03-15' },
  ],
  items: [heldCorrection],
};

function LocationProbe() {
  const location = useLocation();
  return <output data-testid="location">{location.search}</output>;
}

function renderPage(initial = '/companies/7/timekeeping-staff-time-history') {
  return render(
    <MemoryRouter initialEntries={[initial]}>
      <Routes>
        <Route path="/companies/:id/timekeeping-staff-time-history" element={<><TimekeepingStaffTimeHistory /><LocationProbe /></>} />
      </Routes>
    </MemoryRouter>,
  );
}

function exportFile(chunkCount = 3): File {
  const manifest = { export_id: 'tax-hist-2', chunk_count: chunkCount };
  const chunks = Array.from({ length: chunkCount }, (_, index) => ({ export_id: 'tax-hist-2', index, entries: [] }));
  const file = new File([JSON.stringify({ manifest, chunks })], 'export.json', { type: 'application/json' });
  return file;
}

describe('TimekeepingStaffTimeHistory', () => {
  it('shows what was imported, which staff are linked, and what still needs a decision', async () => {
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace());
    renderPage();

    expect(await screen.findByRole('heading', { name: 'Tax time history' })).toBeTruthy();
    expect(screen.getByText(/Nothing here is approved, billed or paid/)).toBeTruthy();
    expect(screen.getByText('14.00')).toBeTruthy();
    expect(screen.getByText(/approved: 3 entries, 9.50 h · denied: 1 entries, 0.75 h/)).toBeTruthy();
    expect(screen.getByText('Ana Cruz')).toBeTruthy();
    expect(screen.getByText('Not linked')).toBeTruthy();
    expect(screen.getByText("Client isn't in Payroll's copy of Tax's clients")).toBeTruthy();
    expect(screen.getByText('Tax id 77 · used on 2 entries')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Needs a decision (2)', pressed: true })).toBeTruthy();
    expect(screen.getByRole('group', { name: 'Show' }).hasAttribute('data-scroll-row')).toBe(true);
  });

  it('records a decision with a reason without moving the Save button', async () => {
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace());
    const dispose = vi.spyOn(historyApi, 'disposeItem').mockRejectedValueOnce(new Error('Someone already settled this item. Reload to see their decision.'))
      .mockResolvedValueOnce({ item: { ...unmappedClient, status: 'resolved', disposition: 'exclude', disposition_reason: 'Closed client', disposed_by: 'Leon', disposed_at: '2026-12-07T01:00:00Z' } });
    renderPage();

    const row = (await screen.findByText("Client isn't in Payroll's copy of Tax's clients")).closest('li')!;
    const save = within(row).getByRole('button', { name: 'Save' }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);
    await userEvent.selectOptions(within(row).getByLabelText('Decision'), 'exclude');
    await userEvent.type(within(row).getByLabelText('Why'), 'Closed client');
    const errorSlot = row.querySelector('p.min-h-5')!;
    await userEvent.click(save);

    expect(await within(row).findByRole('alert')).toBeTruthy();
    // The error fills a slot that was already there; the button stays put.
    expect(row.querySelector('p.min-h-5')).toBe(errorSlot);
    expect(within(row).getByRole('button', { name: 'Save' })).toBe(save);

    await userEvent.click(save);
    expect(dispose).toHaveBeenLastCalledWith('11', 'exclude', 'Closed client');
    expect(await screen.findByText(/Leave out of reconciliation · “Closed client” · Leon/)).toBeTruthy();
  });

  it('opens an entry from its item, shows every revision and the practice record in Tax, and returns to the items', async () => {
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace());
    const getEntry = vi.spyOn(historyApi, 'getEntry').mockResolvedValue(entry);
    renderPage();

    await userEvent.click(await screen.findByRole('button', { name: 'Open Tax entry 1' }));
    expect(screen.getByTestId('location').textContent).toBe('?entry=1');
    expect(getEntry).toHaveBeenCalledWith(1);

    expect(await screen.findByRole('heading', { name: 'Tax entry 1' })).toBeTruthy();
    expect(screen.getByText('Counts now')).toBeTruthy();
    expect(screen.getByText('Held')).toBeTruthy();
    const link = screen.getByRole('link', { name: /2025 1040 · Alpha Co/ });
    expect(link.getAttribute('href')).toBe('https://tax.example.com/admin/returns/700');
    expect(link.getAttribute('target')).toBe('_blank');
    expect(screen.getByText(/payroll hours pdf · 2026-03-01 to 2026-03-15 · active/)).toBeTruthy();
    expect(screen.getByText('Questions about this entry')).toBeTruthy();

    await userEvent.click(screen.getByRole('button', { name: 'Back to items' }));
    expect(screen.getByTestId('location').textContent).toBe('');
    expect(await screen.findByText("Client isn't in Payroll's copy of Tax's clients")).toBeTruthy();
  });

  it('keeps the item filter in the address so it survives a reload', async () => {
    const get = vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace());
    renderPage('/companies/7/timekeeping-staff-time-history?status=resolved');

    expect(await screen.findByRole('button', { name: 'Decided (1)', pressed: true })).toBeTruthy();
    expect(get).toHaveBeenCalledWith('resolved');
    await userEvent.click(screen.getByRole('button', { name: 'All' }));
    await waitFor(() => expect(get).toHaveBeenLastCalledWith('all'));
    expect(screen.getByTestId('location').textContent).toBe('?status=all');
  });

  it('imports an export chunk by chunk and resumes from where the server says it stopped', async () => {
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace({ imports: [importRow({ id: '6', export_id: 'tax-hist-2', status: 'in_progress', chunk_count: 3, next_chunk: 1, last_error_message: 'The chunk stopped before it finished.' })] }));
    vi.spyOn(historyApi, 'startImport').mockResolvedValue({ import: importRow({ id: '6', export_id: 'tax-hist-2', status: 'in_progress', chunk_count: 3, next_chunk: 1 }) });
    const apply = vi.spyOn(historyApi, 'applyChunk')
      .mockResolvedValueOnce({ import: importRow({ id: '6', export_id: 'tax-hist-2', status: 'in_progress', chunk_count: 3, next_chunk: 2 }), applied: true, completed: false })
      .mockResolvedValueOnce({ import: importRow({ id: '6', export_id: 'tax-hist-2', chunk_count: 3, next_chunk: 3 }), applied: true, completed: true });
    const { container } = renderPage();

    expect(await screen.findByText(/Export tax-hist-2 stopped at chunk 2 of 3/)).toBeTruthy();
    const button = screen.getByRole('button', { name: 'Choose export file' });
    expect(button.className).toContain('w-44');
    await userEvent.upload(container.querySelector('input[type="file"]') as HTMLInputElement, exportFile());

    await waitFor(() => expect(screen.getByText('Export tax-hist-2 imported: 3 of 3 chunks.')).toBeTruthy());
    expect(apply.mock.calls.map(([id, index]) => [id, index])).toEqual([['6', 1], ['6', 2]]);
  });

  it('says where an import stopped and how to resume when a chunk fails', async () => {
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace({ imports: [] }));
    vi.spyOn(historyApi, 'startImport').mockResolvedValue({ import: importRow({ id: '7', export_id: 'tax-hist-2', status: 'in_progress', chunk_count: 3, next_chunk: 0 }) });
    vi.spyOn(historyApi, 'applyChunk')
      .mockResolvedValueOnce({ import: importRow({ id: '7', export_id: 'tax-hist-2', status: 'in_progress', chunk_count: 3, next_chunk: 1 }), applied: true, completed: false })
      .mockRejectedValueOnce(new ApiError('Network down', 503));
    const { container } = renderPage();

    await screen.findByRole('heading', { name: 'Tax time history' });
    await userEvent.upload(container.querySelector('input[type="file"]') as HTMLInputElement, exportFile());

    expect(await screen.findByText('Network down')).toBeTruthy();
    expect(screen.getByText(/Stopped at chunk 2 of 3\. Choose the same file again to resume from there; nothing is imported twice\./)).toBeTruthy();
  });

  it('offers to stop an unfinished export, with a reason, before importing a different one', async () => {
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace({ imports: [] }));
    const start = vi.spyOn(historyApi, 'startImport')
      .mockRejectedValueOnce(new ApiError('Export tax-hist-1 hasn\'t finished importing.', 409, undefined, { code: 'import_in_progress', details: { import_id: 5, export_id: 'tax-hist-1' } }))
      .mockResolvedValueOnce({ import: importRow({ id: '8', export_id: 'tax-hist-2', status: 'in_progress', chunk_count: 1, next_chunk: 0 }) });
    vi.spyOn(historyApi, 'applyChunk').mockResolvedValue({ import: importRow({ id: '8', export_id: 'tax-hist-2', chunk_count: 1, next_chunk: 1 }), applied: true, completed: true });
    const stop = vi.spyOn(historyApi, 'stopImport').mockResolvedValue({ import: importRow({ status: 'stopped' }) });
    const { container } = renderPage();

    await screen.findByRole('heading', { name: 'Tax time history' });
    await userEvent.upload(container.querySelector('input[type="file"]') as HTMLInputElement, exportFile(1));

    expect(await screen.findByText(/Export tax-hist-1 hasn't finished/)).toBeTruthy();
    const stopButton = screen.getByRole('button', { name: 'Stop it and import this file' }) as HTMLButtonElement;
    expect(stopButton.disabled).toBe(true);
    await userEvent.type(screen.getByLabelText('Why stop it'), 'Tax regenerated a damaged export');
    await userEvent.click(stopButton);

    expect(stop).toHaveBeenCalledWith('5', 'Tax regenerated a damaged export');
    await waitFor(() => expect(screen.getByText('Export tax-hist-2 imported: 1 of 1 chunks.')).toBeTruthy());
    expect(start).toHaveBeenCalledTimes(2);
  });

  it('explains when the page is only for the practice company', async () => {
    vi.spyOn(historyApi, 'getWorkspace').mockRejectedValue(new ApiError('Not found', 404, undefined, { code: 'practice_company_only' }));
    renderPage();

    expect(await screen.findByText("Tax time history is only available to the organization's practice company.")).toBeTruthy();
  });

  it('puts what appears after a tap below the controls that were tapped', async () => {
    vi.spyOn(historyApi, 'getWorkspace')
      .mockResolvedValueOnce(workspace({ imports: [] }))
      .mockResolvedValue(workspace({ imports: [importRow({ id: '9', export_id: 'tax-hist-2', status: 'in_progress', chunk_count: 3, next_chunk: 1, last_error_message: 'The chunk stopped before it finished.' })] }));
    vi.spyOn(historyApi, 'startImport').mockResolvedValue({ import: importRow({ id: '9', export_id: 'tax-hist-2', status: 'in_progress', chunk_count: 3, next_chunk: 0 }) });
    vi.spyOn(historyApi, 'applyChunk').mockRejectedValue(new ApiError('Network down', 503));
    const { container } = renderPage();

    await screen.findByRole('heading', { name: 'Tax time history' });
    const choose = screen.getByRole('button', { name: 'Choose export file' });
    await userEvent.upload(container.querySelector('input[type="file"]') as HTMLInputElement, exportFile());

    const stoppedAlert = await screen.findByText(/Export tax-hist-2 stopped at chunk 2 of 3/);
    expect(screen.getByRole('button', { name: 'Choose export file' })).toBe(choose);
    expect(await screen.findByText('Network down')).toBeTruthy();
    // Both messages follow the button in the page, so neither pushes it down.
    expect(choose.compareDocumentPosition(stoppedAlert) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(choose.compareDocumentPosition(screen.getByText('Network down')) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it('shows a refused stop in a slot under the button that was already there', async () => {
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace({ imports: [] }));
    vi.spyOn(historyApi, 'startImport')
      .mockRejectedValueOnce(new ApiError("Export tax-hist-1 hasn't finished importing.", 409, undefined, { code: 'import_in_progress', details: { import_id: 5, export_id: 'tax-hist-1' } }));
    vi.spyOn(historyApi, 'stopImport').mockRejectedValue(new ApiError('Only an unfinished import can be stopped.', 409, undefined, { code: 'import_not_in_progress' }));
    const { container } = renderPage();

    await screen.findByRole('heading', { name: 'Tax time history' });
    await userEvent.upload(container.querySelector('input[type="file"]') as HTMLInputElement, exportFile(1));
    const stopButton = await screen.findByRole('button', { name: 'Stop it and import this file' });
    const slot = stopButton.parentElement!.querySelector('p.min-h-5')!;
    expect(slot.textContent).toBe('');
    await userEvent.type(screen.getByLabelText('Why stop it'), 'Wrong file');
    await userEvent.click(stopButton);

    await waitFor(() => expect(slot.textContent).toBe('Only an unfinished import can be stopped.'));
    expect(screen.getByRole('button', { name: 'Stop it and import this file' })).toBe(stopButton);
    expect(stopButton.parentElement!.querySelector('p.min-h-5')).toBe(slot);
    expect(slot.getAttribute('aria-live')).toBe('polite');
  });

  it('explains a stopped export instead of trying its chunks, and only offers to resume after a failure that can pass', async () => {
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace({ imports: [] }));
    vi.spyOn(historyApi, 'startImport')
      .mockResolvedValueOnce({ import: importRow({ id: '5', export_id: 'tax-hist-2', status: 'stopped', chunk_count: 3, next_chunk: 1, stop_reason: 'Damaged export' }) })
      .mockResolvedValueOnce({ import: importRow({ id: '6', export_id: 'tax-hist-2', status: 'in_progress', chunk_count: 3, next_chunk: 0 }) });
    const apply = vi.spyOn(historyApi, 'applyChunk')
      .mockRejectedValue(new ApiError("Chunk 1 doesn't match the export's checksum.", 422, undefined, { code: 'chunk_checksum_mismatch' }));
    const { container } = renderPage();
    await screen.findByRole('heading', { name: 'Tax time history' });
    const input = () => container.querySelector('input[type="file"]') as HTMLInputElement;

    await userEvent.upload(input(), exportFile());
    expect(await screen.findByText(/Export tax-hist-2 was stopped \(Damaged export\) and can't be resumed/)).toBeTruthy();
    expect(apply).not.toHaveBeenCalled();
    expect(screen.queryByText(/Choose the same file again to resume/)).toBeNull();

    await userEvent.upload(input(), exportFile());
    expect(await screen.findByText("Chunk 1 doesn't match the export's checksum.")).toBeTruthy();
    expect(screen.queryByText(/Choose the same file again to resume/)).toBeNull();
  });

  it('reloads the list with the other person\'s decision when an item was already settled', async () => {
    const settled: HistoryItem = { ...unmappedClient, status: 'resolved', disposition: 'exclude', disposition_reason: 'Closed client', disposed_by: 'Dafne', disposed_at: '2026-12-07T01:00:00Z' };
    const get = vi.spyOn(historyApi, 'getWorkspace')
      .mockResolvedValueOnce(workspace())
      .mockResolvedValue(workspace({ items: [settled, heldCorrection] }));
    vi.spyOn(historyApi, 'disposeItem').mockRejectedValue(new ApiError('Someone already settled this item.', 409, undefined, { code: 'item_not_open' }));
    renderPage();

    const row = (await screen.findByText("Client isn't in Payroll's copy of Tax's clients")).closest('li')!;
    await userEvent.type(within(row).getByLabelText('Why'), 'Closed client');
    await userEvent.click(within(row).getByRole('button', { name: 'Save' }));

    expect(await screen.findByText(/Leave out of reconciliation · “Closed client” · Dafne/)).toBeTruthy();
    expect(screen.getByText(/Someone else already decided that item/)).toBeTruthy();
    expect(get).toHaveBeenCalledTimes(2);
  });

  it('keeps the newest filter\'s list when an older request answers last', async () => {
    const resolve: Array<(value: HistoryWorkspace) => void> = [];
    const get = vi.spyOn(historyApi, 'getWorkspace').mockImplementation((status) =>
      status === 'open' ? Promise.resolve(workspace()) : new Promise<HistoryWorkspace>((done) => resolve.push(done)));
    renderPage();
    await screen.findByRole('heading', { name: 'Tax time history' });

    await userEvent.click(screen.getByRole('button', { name: /^Decided/ }));
    await userEvent.click(screen.getByRole('button', { name: 'All' }));
    await waitFor(() => expect(get).toHaveBeenLastCalledWith('all'));
    resolve[1](workspace({ items: [heldCorrection], items_total: 1 }));
    await screen.findByText('Change to locked or exported time without an authorized correction');
    resolve[0](workspace({ items: [unmappedClient], items_total: 1 }));

    await waitFor(() => expect(screen.getByTestId('location').textContent).toBe('?status=all'));
    await new Promise((done) => setTimeout(done, 20));
    expect(screen.queryByText("Client isn't in Payroll's copy of Tax's clients")).toBeNull();
    expect(screen.getByText('Change to locked or exported time without an authorized correction')).toBeTruthy();
  });

  it('shows the entry that was asked for, not an earlier one that answers late', async () => {
    const second: HistoryEntry = { ...entry, source_entry_id: 2, revisions: [{ ...entry.revisions[0], id: '20', recorded_minutes: 90 }], practice_references: [], exports: [], items: [] };
    const secondItem: HistoryItem = { ...heldCorrection, id: '13', source_entry_id: 2 };
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace({ items: [heldCorrection, secondItem] }));
    let finishFirst: (value: HistoryEntry) => void = () => undefined;
    vi.spyOn(historyApi, 'getEntry').mockImplementation((id) => (id === 1 ? new Promise<HistoryEntry>((done) => { finishFirst = done; }) : Promise.resolve(second)));
    renderPage('/companies/7/timekeeping-staff-time-history?entry=1');

    expect(await screen.findByRole('heading', { name: 'Tax entry 1' })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Back to items' }));
    await userEvent.click((await screen.findAllByRole('button', { name: 'Open Tax entry 2' }))[0]);
    expect(await screen.findByRole('heading', { name: 'Tax entry 2' })).toBeTruthy();
    await screen.findByText(/1\.50 h/);

    finishFirst(entry);
    await new Promise((done) => setTimeout(done, 20));
    expect(screen.getByRole('heading', { name: 'Tax entry 2' })).toBeTruthy();
    expect(screen.queryByText(/2\.50 h/)).toBeNull();
  });

  it('opens a practice record only through a safe https link, in a new tab that keeps the page private', async () => {
    const unsafe: HistoryEntry = {
      ...entry,
      practice_references: [
        { ...entry.practice_references[0], id: '3', practice_url: 'https://tax.example.com/admin/returns/700' },
        { id: '4', kind: 'operation_task', source_ref_id: 5, client_source_id: 2, label: 'Operations task 5', status: null, practice_path: '/admin/clients/2', practice_url: 'javascript:alert(1)' },
      ],
    };
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(workspace());
    vi.spyOn(historyApi, 'getEntry').mockResolvedValue(unsafe);
    renderPage('/companies/7/timekeeping-staff-time-history?entry=1');

    const link = await screen.findByRole('link', { name: /2025 1040 · Alpha Co/ });
    expect(link.getAttribute('rel')).toBe('noopener noreferrer');
    expect(screen.queryByRole('link', { name: /Operations task 5/ })).toBeNull();
    expect(screen.getByText(/Operations task 5/).textContent).toContain('/admin/clients/2');
  });

  it('hides bulk accept when no open unassigned_time items exist, and bulk accepts open unassigned_time items with a reason', async () => {
    const unassignedItem: HistoryItem = {
      id: '21', kind: 'unassigned_time', subject_key: 'entry:50', status: 'open', source_entry_id: 50,
      detail: { work_date: '2026-03-04', minutes: 90, tax_user_id: 501 }, allowed_dispositions: ['accept_as_is', 'exclude'],
      disposition: null, disposition_reason: null, disposed_by: null, disposed_at: null, updated_at: '2026-12-07T00:00:00Z',
    };
    // First render with zero open unassigned_time items: button must not appear.
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValueOnce(workspace());
    const first = renderPage();
    await screen.findByRole('heading', { name: 'Tax time history' });
    expect(screen.queryByRole('button', { name: /Time with no client/ })).toBeNull();
    first.unmount();

    // Render with 3 open unassigned_time items alongside other open kinds.
    const withUnassigned = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 5, resolved: 1 }, open_by_kind: { unassigned_time: 3, unmapped_client: 1, unauthorized_correction: 1 } },
      },
      items: [unassignedItem, unmappedClient, heldCorrection],
      items_total: 5,
    });
    const afterBulk = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 2, resolved: 4 }, open_by_kind: { unmapped_client: 1, unauthorized_correction: 1 } },
      },
      items: [unmappedClient, heldCorrection],
      items_total: 2,
    });
    vi.spyOn(historyApi, 'getWorkspace').mockResolvedValue(withUnassigned);
    let resolveBulk: ((value: {
      resolved_count: number;
      disposition: 'accept_as_is';
      kind: 'unassigned_time';
      item_ids_sha256: string;
      workspace: HistoryWorkspace;
    }) => void) | undefined;
    const bulkSpy = vi.spyOn(historyApi, 'bulkAcceptUnassigned').mockImplementation(
      () => new Promise((done) => { resolveBulk = done; }),
    );
    renderPage();

    const trigger = await screen.findByRole('button', { name: "Accept all 3 'Time with no client' items as recorded" });
    expect(trigger.className).toContain('min-h-[44px]');
    await userEvent.click(trigger);

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(/Other reconciliation items stay open/)).toBeTruthy();
    const confirmButton = within(dialog).getByRole('button', { name: 'Accept 3 items as recorded' }) as HTMLButtonElement;
    expect(confirmButton.disabled).toBe(true);
    expect(confirmButton.className).toContain('min-h-[44px]');

    await userEvent.type(within(dialog).getByLabelText('Why'), 'Legacy internal admin entries before client tracking');
    expect(confirmButton.disabled).toBe(false);
    await userEvent.click(confirmButton);

    expect(bulkSpy).toHaveBeenCalledWith(3, 'Legacy internal admin entries before client tracking', 'open');
    expect(confirmButton.disabled).toBe(true);
    expect(within(dialog).getByText('Accepting…')).toBeTruthy();

    resolveBulk!({
      resolved_count: 3,
      disposition: 'accept_as_is',
      kind: 'unassigned_time',
      item_ids_sha256: 'a'.repeat(64),
      workspace: afterBulk,
    });

    expect(await screen.findByText("Accepted 3 'Time with no client' items as recorded.")).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Time with no client/ })).toBeNull();
    expect(screen.getByText("Client isn't in Payroll's copy of Tax's clients")).toBeTruthy();
  });

  it('prompts the operator to reload when the open unassigned_time count changed before saving', async () => {
    const initial = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 4 }, open_by_kind: { unassigned_time: 4 } },
      },
    });
    const refreshed = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 2 }, open_by_kind: { unassigned_time: 2 } },
      },
    });
    const getSpy = vi.spyOn(historyApi, 'getWorkspace')
      .mockResolvedValueOnce(initial)
      .mockResolvedValueOnce(refreshed);
    vi.spyOn(historyApi, 'bulkAcceptUnassigned').mockRejectedValueOnce(
      new ApiError('Count changed', 409, undefined, { code: 'unassigned_count_changed', details: { expected_count: 4, actual_count: 2 } }),
    );
    renderPage();

    await userEvent.click(await screen.findByRole('button', { name: "Accept all 4 'Time with no client' items as recorded" }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Why'), 'Legacy internal entries');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Accept 4 items as recorded' }));

    const alert = await within(dialog).findByRole('alert');
    expect(alert.textContent).toContain('now 2');
    expect(alert.textContent).toContain('Reload the list');
    expect((within(dialog).getByRole('button', { name: 'Accept 4 items as recorded' }) as HTMLButtonElement).disabled).toBe(true);

    await userEvent.click(within(dialog).getByRole('button', { name: 'Reload list' }));
    await waitFor(() => expect(getSpy).toHaveBeenCalledTimes(2));
    expect(await within(dialog).findByRole('button', { name: 'Accept 2 items as recorded' })).toBeTruthy();
  });

  it('keeps bulk confirmation disabled and surfaces the error when reloading after unassigned_count_changed fails', async () => {
    const initial = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 4 }, open_by_kind: { unassigned_time: 4 } },
      },
    });
    const refreshed = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 3 }, open_by_kind: { unassigned_time: 3 } },
      },
    });
    const getSpy = vi.spyOn(historyApi, 'getWorkspace')
      .mockResolvedValueOnce(initial)
      .mockRejectedValueOnce(new ApiError('Temporary server outage', 503))
      .mockResolvedValueOnce(refreshed);
    vi.spyOn(historyApi, 'bulkAcceptUnassigned').mockRejectedValueOnce(
      new ApiError('Count changed', 409, undefined, { code: 'unassigned_count_changed', details: { expected_count: 4, actual_count: 3 } }),
    );
    renderPage();

    await userEvent.click(await screen.findByRole('button', { name: "Accept all 4 'Time with no client' items as recorded" }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Why'), 'Legacy internal entries');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Accept 4 items as recorded' }));

    expect(await within(dialog).findByRole('alert')).toBeTruthy();

    // First reload fails: confirm stays disabled and the reload error is surfaced inside the dialog.
    await userEvent.click(within(dialog).getByRole('button', { name: 'Reload list' }));
    await waitFor(() => expect(getSpy).toHaveBeenCalledTimes(2));
    expect((await within(dialog).findByRole('alert')).textContent).toContain('Temporary server outage');
    expect((within(dialog).getByRole('button', { name: 'Accept 4 items as recorded' }) as HTMLButtonElement).disabled).toBe(true);
    expect(within(dialog).getByRole('button', { name: 'Reload list' })).toBeTruthy();

    // Second reload succeeds: count updates and confirm is re-enabled.
    await userEvent.click(within(dialog).getByRole('button', { name: 'Reload list' }));
    await waitFor(() => expect(getSpy).toHaveBeenCalledTimes(3));
    const updatedConfirm = (await within(dialog).findByRole('button', { name: 'Accept 3 items as recorded' })) as HTMLButtonElement;
    expect(updatedConfirm.disabled).toBe(false);
    expect(within(dialog).queryByRole('button', { name: 'Reload list' })).toBeNull();
  });

  it('keeps bulk confirmation disabled across Cancel and reopen after unassigned_count_changed and a failed reload until a reload succeeds', async () => {
    const initial = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 4 }, open_by_kind: { unassigned_time: 4 } },
      },
    });
    const refreshed = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 2 }, open_by_kind: { unassigned_time: 2 } },
      },
    });
    const getSpy = vi.spyOn(historyApi, 'getWorkspace')
      .mockResolvedValueOnce(initial)
      .mockRejectedValueOnce(new ApiError('Temporary server outage', 503))
      .mockResolvedValueOnce(refreshed);
    vi.spyOn(historyApi, 'bulkAcceptUnassigned').mockRejectedValueOnce(
      new ApiError('Count changed', 409, undefined, { code: 'unassigned_count_changed', details: { expected_count: 4, actual_count: 2 } }),
    );
    renderPage();

    const trigger = await screen.findByRole('button', { name: "Accept all 4 'Time with no client' items as recorded" });
    await userEvent.click(trigger);
    let dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Why'), 'Legacy internal entries');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Accept 4 items as recorded' }));

    expect(await within(dialog).findByRole('alert')).toBeTruthy();

    // Reload fails.
    await userEvent.click(within(dialog).getByRole('button', { name: 'Reload list' }));
    await waitFor(() => expect(getSpy).toHaveBeenCalledTimes(2));
    expect((await within(dialog).findByRole('alert')).textContent).toContain('Temporary server outage');

    // Cancel closes the dialog; reopening it must keep confirm disabled and still show "Reload list".
    await userEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

    await userEvent.click(screen.getByRole('button', { name: "Accept all 4 'Time with no client' items as recorded" }));
    dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Why'), 'Legacy internal entries');
    expect((within(dialog).getByRole('button', { name: 'Accept 4 items as recorded' }) as HTMLButtonElement).disabled).toBe(true);
    expect(within(dialog).getByRole('button', { name: 'Reload list' })).toBeTruthy();
    expect((within(dialog).getByRole('alert')).textContent).toContain('Temporary server outage');

    // A fresh reload succeeds, clearing the stale lock and updating the count.
    await userEvent.click(within(dialog).getByRole('button', { name: 'Reload list' }));
    await waitFor(() => expect(getSpy).toHaveBeenCalledTimes(3));
    const updatedConfirm = (await within(dialog).findByRole('button', { name: 'Accept 2 items as recorded' })) as HTMLButtonElement;
    expect(updatedConfirm.disabled).toBe(false);
    expect(within(dialog).queryByRole('button', { name: 'Reload list' })).toBeNull();
  });

  it('reloads the active filter instead of installing the earlier filter workspace when navigation changes filter mid-submit', async () => {
    const resolvedUnassigned: HistoryItem = {
      id: '31', kind: 'unassigned_time', subject_key: 'entry:90', status: 'resolved', source_entry_id: 90,
      detail: { work_date: '2026-03-08', minutes: 120, tax_user_id: 501 }, allowed_dispositions: ['accept_as_is', 'exclude'],
      disposition: 'accept_as_is', disposition_reason: 'Legacy internal entries', disposed_by: 'Leon',
      disposed_at: '2026-12-08T00:00:00Z', updated_at: '2026-12-08T00:00:00Z',
    };
    const openWorkspace = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 3, resolved: 0 }, open_by_kind: { unassigned_time: 2, unmapped_client: 1 } },
      },
      items: [unmappedClient],
      items_total: 3,
    });
    const resolvedWorkspace = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 1, resolved: 2 }, open_by_kind: { unmapped_client: 1 } },
      },
      items: [resolvedUnassigned],
      items_total: 2,
    });
    const staleOpenResponseWorkspace = workspace({
      summary: {
        ...workspace().summary,
        items: { by_status: { open: 1, resolved: 2 }, open_by_kind: { unmapped_client: 1 } },
      },
      items: [heldCorrection],
      items_total: 1,
    });

    const getSpy = vi.spyOn(historyApi, 'getWorkspace').mockImplementation((status) => (
      Promise.resolve(status === 'resolved' ? resolvedWorkspace : openWorkspace)
    ));
    let resolveBulk: ((value: {
      resolved_count: number;
      disposition: 'accept_as_is';
      kind: 'unassigned_time';
      item_ids_sha256: string;
      workspace: HistoryWorkspace;
    }) => void) | undefined;
    vi.spyOn(historyApi, 'bulkAcceptUnassigned').mockImplementation(
      () => new Promise((done) => { resolveBulk = done; }),
    );

    let navigateTo: NavigateFunction | undefined;
    function NavigatorCapture() {
      navigateTo = useNavigate();
      return null;
    }

    render(
      <MemoryRouter initialEntries={['/companies/7/timekeeping-staff-time-history']}>
        <Routes>
          <Route path="/companies/:id/timekeeping-staff-time-history" element={<><TimekeepingStaffTimeHistory /><LocationProbe /><NavigatorCapture /></>} />
        </Routes>
      </MemoryRouter>,
    );

    await userEvent.click(await screen.findByRole('button', { name: "Accept all 2 'Time with no client' items as recorded" }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Why'), 'Legacy internal entries');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Accept 2 items as recorded' }));

    // Simulate browser Back/Forward changing the filter to ?status=resolved while bulk accept is still pending.
    await act(async () => {
      navigateTo!('/companies/7/timekeeping-staff-time-history?status=resolved');
    });
    await waitFor(() => expect(getSpy).toHaveBeenLastCalledWith('resolved'));
    const callsBeforeResolve = getSpy.mock.calls.length;

    // Resolve the earlier 'open' bulk submit; it must reload 'resolved' instead of installing staleOpenResponseWorkspace.
    await act(async () => {
      resolveBulk!({
        resolved_count: 2,
        disposition: 'accept_as_is',
        kind: 'unassigned_time',
        item_ids_sha256: 'b'.repeat(64),
        workspace: staleOpenResponseWorkspace,
      });
    });

    await waitFor(() => expect(getSpy.mock.calls.length).toBeGreaterThan(callsBeforeResolve));
    expect(getSpy.mock.calls.at(-1)).toEqual(['resolved']);
    expect(await screen.findByText(/Accept as recorded · “Legacy internal entries” · Leon/)).toBeTruthy();
    expect(screen.queryByText('Change to locked or exported time without an authorized correction')).toBeNull();
  });
});
