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
        import_status: 'downloaded', import_note: null, import_status_updated_by: null, import_status_updated_at: null, can_retry: false,
      },
      {
        id: 2, signed_entry_id: 11, pay_period_id: 101, pay_date: '2026-01-15', run_type: 'bonus', kind: 'payday', source_id: 101,
        date: '2026-01-15', person: null, withdrawn: false, journal_number: 'PR-0002', part_index: 1, row_count: 3,
        debit_cents: 20_000, credit_cents: 20_000, re_export: false, re_export_reason: null,
        import_status: 'downloaded', import_note: null, import_status_updated_by: null, import_status_updated_at: null, can_retry: false,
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
      signed_entry_ids: [10, 11],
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
      signed_entry_ids: [10],
      confirmed_repeats: [{
        signed_entry_id: 10,
        latest_batch_id: 50,
        export_status: 'downloaded',
        prior_journal_numbers: [],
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
      signed_entry_ids: [11],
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
        signed_entry_ids: [10],
        confirmed_repeats: [{
          signed_entry_id: 10,
          latest_batch_id: null,
          export_status: 'not_exported',
          prior_journal_numbers: ['PR-0001'],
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

      // Confirm entry 10 and attempt download -> sends shown state, then 409 stale_confirmation unticks it.
      fireEvent.click(screen.getByLabelText(/Yes, include Jan 8, 2026 payday.*PR-0001/));
      fireEvent.click(screen.getByRole('button', { name: /Download QuickBooks Online file/ }));
      await waitFor(() => expect(downloadExport).toHaveBeenCalledWith({
        edition: 'quickbooks_online',
        signed_entry_ids: [10],
        confirmed_repeats: [{
          signed_entry_id: 10,
          latest_batch_id: null,
          export_status: 'not_exported',
          prior_journal_numbers: ['PR-0001'],
        }],
      }));
      await waitFor(() => expect((screen.getAllByRole('checkbox')[0] as HTMLInputElement).checked).toBe(false));

      // Aborted batch displays "No file was sent" and hides import-status action buttons.
      expect(screen.getByText(/· No file was sent$/)).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'I imported this' })).toBeNull();
      expect(screen.queryByRole('button', { name: 'QuickBooks refused some' })).toBeNull();
    });
  });
});
