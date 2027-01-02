// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { BooksApi, BooksExportsResponse, ExportBatch, ExportableEntry } from '@/services/books';
import { QuickBooksExport } from './QuickBooksExport';

afterEach(cleanup);

function makeEntry(overrides: Partial<ExportableEntry> = {}): ExportableEntry {
  return {
    id: 10,
    pay_period_id: 100,
    pay_date: '2026-01-08',
    start_date: '2026-01-01',
    end_date: '2026-01-07',
    run_type: null,
    kind: 'payday',
    source_id: 100,
    date: '2026-01-08',
    debit_cents: 10_000,
    credit_cents: 10_000,
    signed_by: 'Sample Signer',
    signed_at: '2026-01-09T02:00:00Z',
    person: null,
    journal_number: null,
    export_status: 'not_exported',
    export_count: 0,
    latest_export: null,
    seen_token: `tok-${overrides.id ?? 10}`,
    ...overrides,
  };
}

function makeBatch(overrides: Partial<ExportBatch> = {}): ExportBatch {
  return {
    id: 50,
    edition: 'quickbooks_online',
    filename: 'quickbooks-online-journals-2026-01-08.csv',
    file_count: 1,
    row_count: 6,
    entry_count: 2,
    debit_cents: 30_000,
    credit_cents: 30_000,
    file_fingerprint: 'a'.repeat(64),
    file_fingerprints: [{ filename: 'quickbooks-online-journals-2026-01-08.csv', sha256: 'a'.repeat(64), rows: 6, journal_numbers: ['PR-0001', 'PR-0002'] }],
    downloaded_by: 'Sample Signer',
    downloaded_at: '2026-01-09T03:00:00Z',
    entries: [
      {
        id: 1, signed_entry_id: 10, pay_period_id: 100, pay_date: '2026-01-08', run_type: null, kind: 'payday', source_id: 100,
        date: '2026-01-08', person: null, withdrawn: false, journal_number: 'PR-0001', part_index: 1, row_count: 3,
        debit_cents: 10_000, credit_cents: 10_000, re_export: false, re_export_reason: null,
        import_status: 'downloaded', import_note: null, import_status_updated_by: null, import_status_updated_at: null, seen_token: 'tok-10', can_retry: false,
      },
      {
        id: 2, signed_entry_id: 11, pay_period_id: 101, pay_date: '2026-01-15', run_type: 'bonus', kind: 'payday', source_id: 101,
        date: '2026-01-15', person: null, withdrawn: false, journal_number: 'PR-0002', part_index: 1, row_count: 3,
        debit_cents: 20_000, credit_cents: 20_000, re_export: false, re_export_reason: null,
        import_status: 'downloaded', import_note: null, import_status_updated_by: null, import_status_updated_at: null, seen_token: 'tok-11', can_retry: false,
      },
    ],
    ...overrides,
  };
}

function makeApi(response: BooksExportsResponse) {
  const saveEdition = vi.fn(async (edition: BooksExportsResponse['edition']) => ({ edition }));
  const downloadExport = vi.fn(async () => ({
    blob: new Blob(['JournalNo,JournalDate\r\n'], { type: 'text/csv' }),
    filename: 'quickbooks-online-journals-2026-01-08.csv',
  }));
  const updateImportStatus = vi.fn(async () => ({ batch: response.batches[0] }));
  const exports = vi.fn(async () => response);
  const api = { exports, saveEdition, downloadExport, updateImportStatus } as unknown as BooksApi;
  return { api, exports, saveEdition, downloadExport, updateImportStatus };
}

describe('QuickBooksExport', () => {
  it('remembers edition switching, shows Desktop account warning, and sums selected totals from integer cents', async () => {
    const { api, saveEdition, downloadExport } = makeApi({
      edition: 'quickbooks_online',
      can_export: true,
      signed_entries: [
        makeEntry({ id: 10, debit_cents: 10_000, credit_cents: 10_000 }),
        makeEntry({ id: 11, pay_period_id: 101, pay_date: '2026-01-15', date: '2026-01-15', run_type: 'bonus', debit_cents: 25_050, credit_cents: 25_050 }),
      ],
      batches: [],
    });

    vi.stubGlobal('URL', { createObjectURL: vi.fn(() => 'blob:test'), revokeObjectURL: vi.fn() });
    render(<QuickBooksExport api={api} support={false} readOnly={false} />);

    await screen.findByText(/Jan 8, 2026 payday/);
    expect(screen.getByRole('radio', { name: 'QuickBooks Online (CSV)' }).getAttribute('aria-checked')).toBe('true');

    fireEvent.click(screen.getByRole('radio', { name: 'QuickBooks Desktop (IIF)' }));
    await waitFor(() => expect(saveEdition).toHaveBeenCalledWith('quickbooks_desktop'));
    expect(screen.getByText(/IIF can create new accounts/)).toBeTruthy();

    const checkboxes = screen.getAllByRole('checkbox');
    fireEvent.click(checkboxes[0]);
    fireEvent.click(checkboxes[1]);
    expect(screen.getByText('2 entries selected')).toBeTruthy();
    expect(screen.getByText('Debits $350.50 · Credits $350.50')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: /Download QuickBooks Desktop file/ }));
    await waitFor(() => expect(downloadExport).toHaveBeenCalledWith({
      edition: 'quickbooks_desktop',
      entries: [
        { signed_entry_id: 10, seen_token: 'tok-10' },
        { signed_entry_id: 11, seen_token: 'tok-11' },
      ],
    }));
  });

  it('requires deliberate per-entry confirmation to re-export an entry already in a file', async () => {
    const { api, downloadExport } = makeApi({
      edition: 'quickbooks_online',
      can_export: true,
      signed_entries: [
        makeEntry({
          id: 10, journal_number: 'PR-0001', export_status: 'downloaded', export_count: 1,
          latest_export: {
            batch_id: 50, edition: 'quickbooks_online', by: 'Sample Signer', at: '2026-01-09T03:00:00Z',
            import_status: 'downloaded', import_note: null, import_status_updated_by: null, import_status_updated_at: null, re_export: false,
          },
        }),
      ],
      batches: [],
    });

    vi.stubGlobal('URL', { createObjectURL: vi.fn(() => 'blob:test'), revokeObjectURL: vi.fn() });
    render(<QuickBooksExport api={api} support={false} readOnly={false} />);

    await screen.findByText(/All signed \(1\)/);
    fireEvent.click(screen.getByRole('button', { name: /All signed/ }));
    fireEvent.click(screen.getByRole('checkbox'));

    const downloadBtn = screen.getByRole('button', { name: /Download QuickBooks Online file/ }) as HTMLButtonElement;
    expect(downloadBtn.disabled).toBe(true);
    expect(screen.getByText(/same journal number so QuickBooks Online can warn about a repeat/)).toBeTruthy();

    fireEvent.click(screen.getByLabelText(/Yes, include Jan 8, 2026 payday \(PR-0001\) again/));
    expect(downloadBtn.disabled).toBe(false);

    fireEvent.click(downloadBtn);
    await waitFor(() => expect(downloadExport).toHaveBeenCalledWith({
      edition: 'quickbooks_online',
      entries: [{
        signed_entry_id: 10,
        seen_token: 'tok-10',
        confirmed: true,
      }],
    }));
  });

  it('records partial import refusals by entry and retries only the refused ones', async () => {
    const batch = makeBatch();
    const { api, updateImportStatus, downloadExport } = makeApi({
      edition: 'quickbooks_online',
      can_export: true,
      signed_entries: [],
      batches: [batch],
    });

    render(<QuickBooksExport api={api} support={false} readOnly={false} />);
    await screen.findByText(batch.filename);

    fireEvent.click(screen.getByRole('button', { name: 'QuickBooks refused some' }));
    const dialog = screen.getByRole('dialog', { name: 'QuickBooks import results' });
    fireEvent.click(within(dialog).getAllByLabelText('Imported')[0]);
    fireEvent.click(within(dialog).getAllByLabelText('QuickBooks refused')[1]);
    fireEvent.change(within(dialog).getByLabelText(/What QuickBooks said/), { target: { value: 'Missing account' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save results' }));

    await waitFor(() => expect(updateImportStatus).toHaveBeenCalledWith(50, [
      { signed_entry_id: 10, status: 'imported', note: undefined },
      { signed_entry_id: 11, status: 'refused', note: 'Missing account' },
    ], { changeRefused: true }));

    // Now render with batch entry 2 marked refused and retryable.
    cleanup();
    const retryBatch = makeBatch({
      entries: [
        { ...batch.entries[0], import_status: 'imported' },
        { ...batch.entries[1], import_status: 'refused', import_note: 'Missing account', can_retry: true },
      ],
    });
    const retryApi = makeApi({ edition: 'quickbooks_online', can_export: true, signed_entries: [], batches: [retryBatch] });
    vi.stubGlobal('URL', { createObjectURL: vi.fn(() => 'blob:test'), revokeObjectURL: vi.fn() });
    render(<QuickBooksExport api={retryApi.api} support={false} readOnly={false} />);
    await screen.findByText(retryBatch.filename);

    fireEvent.click(screen.getByRole('button', { name: 'Retry 1 refused entry' }));
    await waitFor(() => expect(retryApi.downloadExport).toHaveBeenCalledWith({
      edition: 'quickbooks_online',
      entries: [{ signed_entry_id: 11, seen_token: 'tok-11' }],
      retry_batch_id: 50,
    }));
    expect(downloadExport).not.toHaveBeenCalled();
  });

  describe('review fixes: never twice, never missing', () => {
    it('only marks waiting entries on I imported this in a mixed batch and hides it when none are waiting', async () => {
      const mixedBatch = makeBatch({
        entries: [
          { ...makeBatch().entries[0], import_status: 'downloaded' },
          { ...makeBatch().entries[1], import_status: 'refused', import_note: 'Account missing', can_retry: true },
        ],
      });
      const { api, updateImportStatus } = makeApi({
        edition: 'quickbooks_online',
        can_export: true,
        signed_entries: [],
        batches: [mixedBatch],
      });

      render(<QuickBooksExport api={api} support={false} readOnly={false} />);
      await screen.findByText(mixedBatch.filename);

      fireEvent.click(screen.getByRole('button', { name: 'I imported this' }));
      await waitFor(() => expect(updateImportStatus).toHaveBeenCalledWith(50, [], { markWaitingImported: true }));

      // When no waiting entries remain (one imported, one refused), I imported this is not shown.
      cleanup();
      const noWaitingBatch = makeBatch({
        entries: [
          { ...makeBatch().entries[0], import_status: 'imported' },
          { ...makeBatch().entries[1], import_status: 'refused', import_note: 'Account missing', can_retry: true },
        ],
      });
      const noWaitingApi = makeApi({ edition: 'quickbooks_online', can_export: true, signed_entries: [], batches: [noWaitingBatch] });
      render(<QuickBooksExport api={noWaitingApi.api} support={false} readOnly={false} />);
      await screen.findByText(noWaitingBatch.filename);
      expect(screen.queryByRole('button', { name: 'I imported this' })).toBeNull();
    });

    it('opens the results dialog with nothing chosen by default, offers Not imported yet, and shows account-name refusal steps', async () => {
      const batch = makeBatch();
      const { api, updateImportStatus } = makeApi({
        edition: 'quickbooks_online',
        can_export: true,
        signed_entries: [],
        batches: [batch],
      });

      render(<QuickBooksExport api={api} support={false} readOnly={false} />);
      await screen.findByText(batch.filename);

      fireEvent.click(screen.getByRole('button', { name: 'QuickBooks refused some' }));
      const dialog = screen.getByRole('dialog', { name: 'QuickBooks import results' });
      const radios = within(dialog).getAllByRole('radio') as HTMLInputElement[];
      expect(radios.every((radio) => !radio.checked)).toBe(true);
      expect(within(dialog).getAllByLabelText('Not imported yet')).toHaveLength(2);

      const saveBtn = within(dialog).getByRole('button', { name: 'Save results' }) as HTMLButtonElement;
      expect(saveBtn.disabled).toBe(true);

      fireEvent.click(within(dialog).getAllByLabelText('QuickBooks refused')[1]);
      expect(within(dialog).getByText(/fix it in Accounts \(and use the same new name in QuickBooks\), then withdraw and sign again/i)).toBeTruthy();
      expect(saveBtn.disabled).toBe(false);

      fireEvent.click(saveBtn);
      await waitFor(() => expect(updateImportStatus).toHaveBeenCalledWith(
        50,
        [{ signed_entry_id: 11, status: 'refused', note: undefined }],
        { changeRefused: true },
      ));
    });

    it('requires per-entry confirmation for repeats and re-signed revisions, naming old journal numbers, and blocks payroll_changed and Desktop multi-AR/AP entries before download', async () => {
      const { api, downloadExport } = makeApi({
        edition: 'quickbooks_online',
        can_export: true,
        signed_entries: [
          makeEntry({
            id: 10,
            prior_revision_exports: [{ signed_entry_id: 5, journal_number: 'PR-0001', import_status: 'imported', by: 'Sample Signer', at: '2026-01-08T01:00:00Z' }],
          } as Partial<ExportableEntry>),
          makeEntry({
            id: 11,
            pay_period_id: 101,
            pay_date: '2026-01-15',
            date: '2026-01-15',
            payroll_changed: true,
          } as Partial<ExportableEntry>),
          makeEntry({
            id: 12,
            pay_period_id: 102,
            pay_date: '2026-01-22',
            date: '2026-01-22',
            desktop_blockers: ['Jan 22, 2026 payday uses more than one Accounts Receivable or Accounts Payable account (Accounts Receivable, Accounts Payable).'],
            missing_name_warnings: ['No payee name is saved for Garnishment (Garnishments payable), so the Name column is blank.'],
          } as Partial<ExportableEntry>),
        ],
        batches: [],
      });

      vi.stubGlobal('URL', { createObjectURL: vi.fn(() => 'blob:test'), revokeObjectURL: vi.fn() });
      render(<QuickBooksExport api={api} support={false} readOnly={false} />);
      await screen.findByText(/Jan 8, 2026 payday/);

      // Online steps include duplicate warning setting and Name column requirement.
      expect(screen.getAllByText(/Warn if duplicate journal number is used/).length).toBeGreaterThan(0);
      expect(screen.getAllByText(/Name column/).length).toBeGreaterThan(0);

      // Payroll changed entry is disabled and names the payday.
      const entryCheckboxes = screen.getAllByRole('checkbox') as HTMLInputElement[];
      expect(entryCheckboxes[1].disabled).toBe(true);
      expect(screen.getAllByText(/Payroll changed after this was signed.*Jan 15, 2026 payday/i).length).toBeGreaterThan(0);

      // Missing Name warning is shown before download.
      expect(screen.getByText(/No payee name is saved for Garnishment/)).toBeTruthy();

      // Re-signed entry names old journal PR-0001 and requires its own checkbox confirmation.
      fireEvent.click(entryCheckboxes[0]);
      expect(screen.getAllByText(/PR-0001/).length).toBeGreaterThan(0);
      expect(screen.getAllByText(/Delete or reverse PR-0001 in QuickBooks first/i).length).toBeGreaterThan(0);
      const downloadBtn = screen.getByRole('button', { name: /Download QuickBooks Online file/ }) as HTMLButtonElement;
      expect(downloadBtn.disabled).toBe(true);

      fireEvent.click(screen.getByLabelText(/Yes, include Jan 8, 2026 payday.*PR-0001/));
      expect(downloadBtn.disabled).toBe(false);
      fireEvent.click(downloadBtn);
      await waitFor(() => expect(downloadExport).toHaveBeenCalledWith({
        edition: 'quickbooks_online',
        entries: [{
          signed_entry_id: 10,
          seen_token: 'tok-10',
          confirmed: true,
        }],
      }));

      // Switching to Desktop shows Desktop button/warning wording and blocks multi-AR/AP before download.
      fireEvent.click(screen.getByRole('radio', { name: 'QuickBooks Desktop (IIF)' }));
      expect(screen.getAllByText(/Import IIF/).length).toBeGreaterThan(0);
      expect(screen.getByText(/Import it for me\. I['’]ll fix it later\./)).toBeTruthy();
      expect(screen.queryByText(/so QuickBooks can spot a repeat/i)).toBeNull();
      expect(screen.getByText(/Can’t go in a QuickBooks Desktop file:.*Accounts Receivable, Accounts Payable/)).toBeTruthy();
    });

    it('loads older batches with Show older and labels withdrawn entries in Recent downloads', async () => {
      const newerBatch = makeBatch({
        id: 51,
        filename: 'newer.csv',
        entries: [{ ...makeBatch().entries[0], withdrawn: true }],
      });
      const olderBatch = makeBatch({ id: 50, filename: 'older.csv' });
      const exportsFn = vi.fn(async (_signal: AbortSignal, cursor?: { beforeBatchId?: number; beforeEntryId?: number }) => (
        cursor?.beforeBatchId
          ? { edition: 'quickbooks_online' as const, can_export: true, signed_entries: [], batches: [olderBatch], has_more_batches: false }
          : { edition: 'quickbooks_online' as const, can_export: true, signed_entries: [], batches: [newerBatch], has_more_batches: true }
      ));
      const api = { exports: exportsFn } as unknown as BooksApi;

      render(<QuickBooksExport api={api} support={false} readOnly={false} />);
      await screen.findByText('newer.csv');
      expect(screen.getByText(/Withdrawn/)).toBeTruthy();

      fireEvent.click(screen.getByRole('button', { name: 'Show older' }));
      await screen.findByText('older.csv');
      expect(exportsFn).toHaveBeenLastCalledWith(expect.any(AbortSignal), { beforeBatchId: 51 });
      expect(screen.queryByRole('button', { name: 'Show older' })).toBeNull();
    });

    it('rolls back edition to the last saved value on failure, caps selection at 50 entries, and renders save errors inside the open results dialog', async () => {
      const manyEntries = Array.from({ length: 51 }, (_, idx) => makeEntry({
        id: idx + 1,
        pay_period_id: 200 + idx,
        pay_date: '2026-01-08',
        date: '2026-01-08',
      }));
      const batch = makeBatch();
      const saveEdition = vi.fn()
        .mockResolvedValueOnce({ edition: 'quickbooks_desktop' })
        .mockRejectedValueOnce(new Error('Network offline'));
      const updateImportStatus = vi.fn().mockRejectedValueOnce(new Error('Save failed on server'));
      const api = {
        exports: vi.fn(async () => ({
          edition: 'quickbooks_online' as const,
          can_export: true,
          max_entries_per_export: 50,
          signed_entries: manyEntries,
          batches: [batch],
        })),
        saveEdition,
        downloadExport: vi.fn(),
        updateImportStatus,
      } as unknown as BooksApi;

      render(<QuickBooksExport api={api} support={false} readOnly={false} />);
      await screen.findByText('Select shown');

      // Edition switch Online -> Desktop succeeds, then Desktop -> Online fails and rolls back to Desktop (allowing retry).
      fireEvent.click(screen.getByRole('radio', { name: 'QuickBooks Desktop (IIF)' }));
      await waitFor(() => expect(saveEdition).toHaveBeenCalledWith('quickbooks_desktop'));
      expect(screen.getByRole('radio', { name: 'QuickBooks Desktop (IIF)' }).getAttribute('aria-checked')).toBe('true');

      fireEvent.click(screen.getByRole('radio', { name: 'QuickBooks Online (CSV)' }));
      await waitFor(() => expect(screen.getByText('Network offline')).toBeTruthy());
      expect(screen.getByRole('radio', { name: 'QuickBooks Desktop (IIF)' }).getAttribute('aria-checked')).toBe('true');

      // Select shown caps selection at 50 entries and shows explanation.
      fireEvent.click(screen.getByRole('button', { name: 'Select shown' }));
      expect(screen.getByText(/50 entries selected/)).toBeTruthy();
      expect(screen.getByText(/Selected the first 50 entries/)).toBeTruthy();
      const checkboxes = screen.getAllByRole('checkbox') as HTMLInputElement[];
      expect(checkboxes.filter((cb) => cb.checked)).toHaveLength(50);
      expect(checkboxes[50].disabled).toBe(true);

      // Failed updateImportStatus renders alert inside the open dialog while keeping selections.
      fireEvent.click(screen.getByRole('button', { name: 'QuickBooks refused some' }));
      const dialog = screen.getByRole('dialog', { name: 'QuickBooks import results' });
      fireEvent.click(within(dialog).getAllByLabelText('QuickBooks refused')[0]);
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save results' }));

      await waitFor(() => expect(within(dialog).getByRole('alert').textContent).toContain('Save failed on server'));
      expect((within(dialog).getAllByLabelText('QuickBooks refused')[0] as HTMLInputElement).checked).toBe(true);
    });

    it('sends shown state on repeat confirmations, unticks stale confirmations on 409, lists Names to set up in QuickBooks first, labels not_sent, uses refused prior-revision wording, shows Online account blockers, and shows setup advice once', async () => {
      const apiErr = Object.assign(new Error('Jan 8, 2026 payday (PR-0002) was downloaded by Second Signer since you opened this page.'), {
        status: 409,
        data: { code: 'stale_confirmation', entries: [10], error: 'Jan 8, 2026 payday (PR-0002) was downloaded by Second Signer since you opened this page.' },
      });
      const downloadExport = vi.fn().mockRejectedValueOnce(apiErr);
      const notSentBatch = makeBatch({
        id: 60,
        filename: 'aborted.csv',
        entries: [{
          ...makeBatch().entries[0],
          pay_date: '2026-01-01',
          import_status: 'not_sent' as unknown as 'downloaded',
          import_note: 'No file was sent: payroll changed.',
        }],
      });
      const { api } = makeApi({
        edition: 'quickbooks_online',
        can_export: true,
        signed_entries: [
          makeEntry({
            id: 10,
            prior_revision_exports: [{ signed_entry_id: 5, journal_number: 'PR-0001', import_status: 'refused', by: 'Sample Signer', at: '2026-01-08T01:00:00Z' }],
            quickbooks_names: ['Sample Repairs', 'Jose Cruz'],
          } as Partial<ExportableEntry>),
          makeEntry({
            id: 12,
            pay_period_id: 102,
            pay_date: '2026-01-22',
            date: '2026-01-22',
            online_blockers: ['Jan 22, 2026 payday: Account name "+Payroll:Wages" starts with a character that is not safe. Fix it in Accounts (and use the same new name in QuickBooks), then withdraw and sign again.'],
          } as Partial<ExportableEntry>),
        ],
        batches: [notSentBatch],
      });
      (api as unknown as { downloadExport: typeof downloadExport }).downloadExport = downloadExport;

      render(<QuickBooksExport api={api} support={false} readOnly={false} />);
      await screen.findByText('aborted.csv');

      // Setup advice appears once (not duplicated between edition card and steps).
      expect(screen.getAllByText(/Warn if duplicate journal number is used/)).toHaveLength(1);

      // Online account blocker disables entry 12 before download.
      const checkboxes = screen.getAllByRole('checkbox') as HTMLInputElement[];
      expect(checkboxes[1].disabled).toBe(true);
      expect(screen.getByText(/\+Payroll:Wages/)).toBeTruthy();

      // Earlier refused version does NOT tell them to delete or reverse it.
      expect(screen.getByText(/marked refused.*shouldn.?t be in QuickBooks/i)).toBeTruthy();
      expect(screen.queryByText(/Delete or reverse PR-0001/i)).toBeNull();

      // Ticking entry 10 reveals "Names to set up in QuickBooks first" with exact file names.
      fireEvent.click(checkboxes[0]);
      expect(screen.getByText('Names to set up in QuickBooks first')).toBeTruthy();
      expect(screen.getByText('Sample Repairs')).toBeTruthy();
      expect(screen.getByText('Jose Cruz')).toBeTruthy();

      // Confirm entry 10 and attempt download -> sends saved seen_token, then 409 stale_confirmation unticks it.
      fireEvent.click(screen.getByLabelText(/Yes, include Jan 8, 2026 payday.*PR-0001/));
      fireEvent.click(screen.getByRole('button', { name: /Download QuickBooks Online file/ }));
      await waitFor(() => expect(downloadExport).toHaveBeenCalledWith({
        edition: 'quickbooks_online',
        entries: [{
          signed_entry_id: 10,
          seen_token: 'tok-10',
          confirmed: true,
        }],
      }));
      await waitFor(() => expect((screen.getAllByRole('checkbox')[0] as HTMLInputElement).checked).toBe(false));

      // Aborted batch displays "No file was sent" and hides import-status action buttons.
      expect(screen.getByText(/· No file was sent$/)).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'I imported this' })).toBeNull();
      expect(screen.queryByRole('button', { name: 'QuickBooks refused some' })).toBeNull();
    });

    it('saves seen_token at tick time, unticks and explains changes after reload from I imported this or failed download, supports Not sent on waiting batch with Started by heading, and notes person renames once', async () => {
      const entry10V1 = makeEntry({ id: 10, seen_token: 'tok-10-v1' } as Partial<ExportableEntry>);
      const entry10V2 = makeEntry({
        id: 10, journal_number: 'PR-0001', export_status: 'downloaded', export_count: 1,
        seen_token: 'tok-10-v2',
        latest_export: {
          batch_id: 77, edition: 'quickbooks_online', by: 'Second Signer', at: '2026-01-09T04:00:00Z',
          import_status: 'downloaded', import_note: null, import_status_updated_by: null, import_status_updated_at: null, re_export: false,
        },
      } as Partial<ExportableEntry>);
      const entry11V1 = makeEntry({
        id: 11, pay_period_id: 101, pay_date: '2026-01-15', date: '2026-01-15',
        seen_token: 'tok-11-v1',
        prior_revision_exports: [{
          signed_entry_id: 5, journal_number: 'PR-0001', import_status: 'downloaded', all_refused: false,
          by: 'Sample Signer', at: '2026-01-08T01:00:00Z',
        } as unknown as NonNullable<ExportableEntry['prior_revision_exports']>[number]],
      } as Partial<ExportableEntry>);
      const entry11V2 = makeEntry({
        id: 11, pay_period_id: 101, pay_date: '2026-01-15', date: '2026-01-15',
        seen_token: 'tok-11-v2',
        prior_revision_exports: [{
          signed_entry_id: 5, journal_number: 'PR-0001', import_status: 'imported', all_refused: false,
          by: 'Sample Signer', at: '2026-01-08T01:00:00Z',
        } as unknown as NonNullable<ExportableEntry['prior_revision_exports']>[number]],
      } as Partial<ExportableEntry>);

      const waitingBatch = makeBatch({
        id: 61,
        filename: 'waiting.csv',
        entries: [{ ...makeBatch().entries[0], pay_date: '2026-01-01', date: '2026-01-01', import_status: 'downloaded', seen_token: 'tok-b61' } as unknown as ExportBatch['entries'][number]],
      });
      const notSentBatch = makeBatch({
        id: 62,
        filename: 'started-only.csv',
        entries: [{ ...makeBatch().entries[0], pay_date: '2026-01-02', date: '2026-01-02', import_status: 'not_sent' as unknown as 'downloaded' }],
      });

      const exportsFn = vi.fn()
        .mockResolvedValueOnce({
          edition: 'quickbooks_online' as const, can_export: true,
          signed_entries: [entry10V1, entry11V1], batches: [waitingBatch, notSentBatch],
        })
        .mockResolvedValueOnce({
          edition: 'quickbooks_online' as const, can_export: true,
          signed_entries: [entry10V2, entry11V1], batches: [waitingBatch, notSentBatch],
        })
        .mockResolvedValueOnce({
          edition: 'quickbooks_online' as const, can_export: true,
          signed_entries: [entry10V2, entry11V2], batches: [waitingBatch, notSentBatch],
        })
        .mockResolvedValue({
          edition: 'quickbooks_online' as const, can_export: true,
          signed_entries: [entry10V2, entry11V2], batches: [notSentBatch],
        });
      const updateImportStatus = vi.fn(async () => ({ batch: waitingBatch }));
      const downloadExport = vi.fn().mockRejectedValueOnce(new Error('Other payday failed'));
      const api = { exports: exportsFn, updateImportStatus, downloadExport, saveEdition: vi.fn() } as unknown as BooksApi;

      render(<QuickBooksExport api={api} support={false} readOnly={false} />);
      await screen.findByText('waiting.csv');

      // Mentions duplicate-name IDs and renaming once on the page.
      expect(screen.getAllByText(/If two people or businesses share a name, the one added first keeps it and the other gets an ID after it \(like #12 or #P12\)\. Renaming either one can change both names in later files, so check the names below before you import\./i)).toHaveLength(1);

      // Not-sent batch uses "Started" (not "Downloaded"); waiting batch offers "I never got this file" with confirmation dialog.
      expect(screen.getByText(/Started .* by Sample Signer/)).toBeTruthy();

      // Tick entry 10, then click "I imported this" on waitingBatch -> reload updates entry 10's token -> entry 10 is unticked and explained.
      const checkboxes = screen.getAllByRole('checkbox') as HTMLInputElement[];
      fireEvent.click(checkboxes[0]);
      expect(checkboxes[0].checked).toBe(true);

      fireEvent.click(screen.getByRole('button', { name: 'I imported this' }));
      await waitFor(() => expect(screen.getByText(/This changed since you ticked it:.*Jan 8, 2026 payday/i)).toBeTruthy());
      expect((screen.getByRole('button', { name: /Download QuickBooks Online file/ }) as HTMLButtonElement).disabled).toBe(true);

      // Tick entry 11 (and confirm), then a failed download triggers reload where entry 11's earlier version became imported -> unticked and explained!
      const afterCheckboxes = screen.getAllByRole('checkbox') as HTMLInputElement[];
      fireEvent.click(afterCheckboxes[0]);
      fireEvent.click(screen.getByLabelText(/Yes, include Jan 15, 2026 payday/));
      fireEvent.click(screen.getByRole('button', { name: /Download QuickBooks Online file/ }));
      await waitFor(() => expect(screen.getByText(/This changed since you ticked it:.*Jan 15, 2026 payday/i)).toBeTruthy());

      // Clicking "I never got this file" opens a confirm dialog with the required warning text before calling the API.
      fireEvent.click(screen.getByRole('button', { name: 'I never got this file' }));
      const confirmDialog = screen.getByRole('dialog', { name: /I never got this file/i });
      expect(within(confirmDialog).getByText(/Only choose this if the file never reached you\. If it is in your Downloads folder, or someone brought it into QuickBooks, don[’']t choose this\./)).toBeTruthy();
      expect(updateImportStatus).not.toHaveBeenCalledWith(61, [], { markNeverArrived: true });
      fireEvent.click(within(confirmDialog).getByRole('button', { name: 'I never got this file' }));
      await waitFor(() => expect(updateImportStatus).toHaveBeenCalledWith(61, [], { markNeverArrived: true }));
    });

    it('treats never_arrived as an earlier download with repeat tick, allows correcting it only to imported or refused, and says Tick it again when an older-page tick is dropped on reload', async () => {
      const neverArrivedEntry = makeEntry({
        id: 20,
        journal_number: 'PR-0001',
        export_status: 'never_arrived' as unknown as ExportableEntry['export_status'],
        export_count: 1,
        seen_token: 'tok-20',
        latest_export: {
          batch_id: 70, edition: 'quickbooks_online', by: 'Sample Signer', at: '2026-01-09T03:00:00Z',
          import_status: 'never_arrived' as unknown as 'downloaded', import_note: null,
          import_status_updated_by: 'Second Signer', import_status_updated_at: '2026-01-09T04:00:00Z', re_export: false,
        },
      });
      const olderEntry = makeEntry({ id: 21, pay_period_id: 121, pay_date: '2026-01-01', date: '2026-01-01', seen_token: 'tok-21' });
      const neverArrivedBatch = makeBatch({
        id: 70,
        filename: 'missing-file.csv',
        entries: [{
          ...makeBatch().entries[0],
          signed_entry_id: 20,
          import_status: 'never_arrived' as unknown as 'downloaded',
          import_status_updated_by: 'Second Signer',
          import_status_updated_at: '2026-01-09T04:00:00Z',
          can_retry: false,
        }],
      });

      const exportsFn = vi.fn(async (_signal: AbortSignal, cursor?: { beforeBatchId?: number; beforeEntryId?: number }) => (
        cursor?.beforeEntryId
          ? { edition: 'quickbooks_online' as const, can_export: true, signed_entries: [olderEntry], has_more_entries: false, batches: [] }
          : {
              edition: 'quickbooks_online' as const, can_export: true,
              signed_entries: [neverArrivedEntry], has_more_entries: true, batches: [neverArrivedBatch],
            }
      ));
      const updateImportStatus = vi.fn(async () => ({ batch: neverArrivedBatch }));
      const api = { exports: exportsFn, updateImportStatus, downloadExport: vi.fn(), saveEdition: vi.fn() } as unknown as BooksApi;

      render(<QuickBooksExport api={api} support={false} readOnly={false} />);
      await screen.findByText('missing-file.csv');

      // never_arrived entry shows the exact warning and requires repeat confirmation when ticked.
      expect(screen.getAllByText(/A file was started by Sample Signer on .*Second Signer said it never arrived/i).length).toBeGreaterThan(0);
      fireEvent.click(screen.getAllByRole('checkbox')[0]);
      const downloadBtn = screen.getByRole('button', { name: /Download QuickBooks Online file/ }) as HTMLButtonElement;
      expect(downloadBtn.disabled).toBe(true);

      // Correcting a never_arrived batch from Recent downloads offers ONLY Imported and QuickBooks refused (not Not imported yet).
      fireEvent.click(screen.getByRole('button', { name: /Correct result|QuickBooks refused some/i }));
      const dialog = screen.getByRole('dialog', { name: 'QuickBooks import results' });
      expect(within(dialog).getByLabelText('Imported')).toBeTruthy();
      expect(within(dialog).getByLabelText('QuickBooks refused')).toBeTruthy();
      expect(within(dialog).queryByLabelText('Not imported yet')).toBeNull();
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));

      // Load older entry, tick it, then reload via saving a status -> dropped older-page tick says "Tick it again: this page was refreshed".
      fireEvent.click(screen.getByRole('button', { name: 'Show older entries' }));
      await screen.findByText(/Jan 1, 2026 payday/);
      const boxes = screen.getAllByRole('checkbox') as HTMLInputElement[];
      fireEvent.click(boxes[1]);
      fireEvent.click(screen.getByRole('button', { name: /Correct result|QuickBooks refused some/i }));
      const dialog2 = screen.getByRole('dialog', { name: 'QuickBooks import results' });
      fireEvent.click(within(dialog2).getByLabelText('Imported'));
      fireEvent.click(within(dialog2).getByRole('button', { name: 'Save results' }));

      await waitFor(() => expect(screen.getByText(/Tick it again: this page was refreshed/i)).toBeTruthy());
      expect(screen.queryByText(/no longer available/i)).toBeNull();
    });

    it('never says ready to retry when retry is blocked and names an earlier unmarked download on the row and tick', async () => {
      const unmarkedEntry = makeEntry({
        id: 30,
        journal_number: 'PR-0001',
        export_status: 'downloaded',
        export_count: 2,
        seen_token: 'tok-30',
        latest_export: {
          batch_id: 80, edition: 'quickbooks_online', by: 'Sample Signer', at: '2026-01-09T03:00:00Z',
          import_status: 'downloaded', import_note: null,
          import_status_updated_by: null, import_status_updated_at: null, re_export: false,
        },
      });
      const refusedWithPriorEntry = makeEntry({
        id: 31,
        pay_period_id: 131,
        pay_date: '2026-01-15',
        date: '2026-01-15',
        journal_number: 'PR-0002',
        export_status: 'refused',
        export_count: 1,
        seen_token: 'tok-31',
        prior_revision_exports: [{
          signed_entry_id: 29, journal_number: 'PR-0001', import_status: 'downloaded',
          all_refused: false, by: 'Sample Signer', at: '2026-01-09T03:00:00Z',
        }],
      });
      const blockedBatch = makeBatch({
        id: 81,
        filename: 'second-try.csv',
        entries: [{
          ...makeBatch().entries[0],
          signed_entry_id: 31,
          journal_number: 'PR-0002',
          import_status: 'downloaded',
          can_retry: false,
        }],
      });
      const savedBlockedBatch = makeBatch({
        id: 81,
        filename: 'second-try.csv',
        entries: [{
          ...makeBatch().entries[0],
          signed_entry_id: 31,
          journal_number: 'PR-0002',
          import_status: 'refused',
          can_retry: false,
        }],
      });

      const exportsFn = vi.fn(async () => ({
        edition: 'quickbooks_online' as const,
        can_export: true,
        signed_entries: [unmarkedEntry, refusedWithPriorEntry],
        batches: [blockedBatch],
      }));
      const updateImportStatus = vi.fn(async () => ({ batch: savedBlockedBatch }));
      const api = { exports: exportsFn, updateImportStatus, downloadExport: vi.fn(), saveEdition: vi.fn() } as unknown as BooksApi;

      render(<QuickBooksExport api={api} support={false} readOnly={false} />);
      await screen.findByText('second-try.csv');

      // Row for refused entry whose earlier version was never marked must NOT say "ready to retry".
      expect(screen.queryByText(/ready to retry/i)).toBeNull();

      // Switch to All signed, tick the unmarked entry -> row and tick both name the unmarked earlier download.
      fireEvent.click(screen.getByRole('button', { name: /All signed/ }));
      expect(screen.getByText(/Downloaded .* by Sample Signer.*never marked/i)).toBeTruthy();
      fireEvent.click(screen.getAllByRole('checkbox')[0]);
      expect(screen.getByLabelText(/Yes, include Jan 8, 2026 payday \(PR-0001\) again.*Sample Signer.*never marked/i)).toBeTruthy();

      // Save a refusal where can_retry is false -> save notice must NOT say "ready to retry".
      fireEvent.click(screen.getByRole('button', { name: 'QuickBooks refused some' }));
      const dialog = screen.getByRole('dialog', { name: 'QuickBooks import results' });
      fireEvent.click(within(dialog).getByLabelText('QuickBooks refused'));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save results' }));

      await waitFor(() => expect(screen.getByText(/Saved import results: 1 entry marked refused\./i)).toBeTruthy());
      expect(screen.queryByText(/ready to retry/i)).toBeNull();
    });
  });
});
