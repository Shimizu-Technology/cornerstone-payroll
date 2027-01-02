import { expect, test, type Page, type Route } from '@playwright/test';
import type { BooksExportsResponse, ExportBatch, ExportEntryRequest, ExportableEntry, PaydayDetail, QuickBooksEdition, StaffImportOutcome } from '../src/services/books';
import recorded from './fixtures/accounting-entries.json' with { type: 'json' };

const books = '/admin/books';
const company = {
  id: recorded.company_id,
  organization_id: recorded.organization_id,
  name: recorded.company_name,
  organization_name: 'Sample Ledger Firm',
  active: true,
  demo: true,
  pay_frequency: 'weekly',
  accounting_entries_available: true,
};

const json = (route: Route, body: unknown, status = 200) => route.fulfill({ status, json: body });

const sampleCsv = [
  'JournalNo,JournalDate,AccountName,Description,Debits,Credits,Name',
  'PR-0001,01/08/2026,Payroll:Wages,Regular wages — 01/08/2026 payday,100.00,,',
  'PR-0001,01/08/2026,Guam withholding,Guam income tax withheld — 01/08/2026 payday,,20.00,',
  'PR-0001,01/08/2026,Payroll checking,Take-home pay — 01/08/2026 payday,,80.00,',
  '',
].join('\r\n');

const sampleIif = [
  '!TRNS\tTRNSTYPE\tDATE\tACCNT\tNAME\tAMOUNT\tDOCNUM\tMEMO',
  '!SPL\tTRNSTYPE\tDATE\tACCNT\tNAME\tAMOUNT\tDOCNUM\tMEMO',
  '!ENDTRNS',
  'TRNS\tGENERAL JOURNAL\t01/15/2026\tPayroll:Wages\t\t200.00\tPR-0002\tBonus wages - 01/15/2026 bonus',
  'SPL\tGENERAL JOURNAL\t01/15/2026\tPayroll checking\t\t-200.00\tPR-0002\tTake-home pay - 01/15/2026 bonus',
  'ENDTRNS',
  '',
].join('\r\n');

function initialEntries(): ExportableEntry[] {
  return [
    {
      id: 701, pay_period_id: recorded.signed.detail.pay_period_id, pay_date: '2026-01-08', start_date: '2026-01-01', end_date: '2026-01-07',
      run_type: null, kind: 'payday', source_id: recorded.signed.detail.pay_period_id, date: '2026-01-08',
      debit_cents: 10_000, credit_cents: 10_000, signed_by: recorded.actor_name, signed_at: '2026-01-09T01:00:00Z',
      person: null, journal_number: null, export_status: 'not_exported', export_count: 0, latest_export: null, seen_token: 'tok-701-v1',
      payroll_changed: false, prior_revision_exports: [], quickbooks_names: ['Sample Repairs'], missing_name_warnings: [], online_blockers: [], desktop_blockers: [],
    },
    {
      id: 702, pay_period_id: recorded.signed.detail.pay_period_id + 1, pay_date: '2026-01-15', start_date: '2026-01-08', end_date: '2026-01-14',
      run_type: 'bonus', kind: 'payday', source_id: recorded.signed.detail.pay_period_id + 1, date: '2026-01-15',
      debit_cents: 20_000, credit_cents: 20_000, signed_by: recorded.actor_name, signed_at: '2026-01-16T01:00:00Z',
      person: null, journal_number: null, export_status: 'not_exported', export_count: 0, latest_export: null, seen_token: 'tok-702-v1',
      payroll_changed: false, prior_revision_exports: [], quickbooks_names: ['Sample Repairs'], missing_name_warnings: [], online_blockers: [], desktop_blockers: [],
    },
  ];
}

async function mockExportFlow(page: Page, options: {
  detailExportStatus?: 'imported' | 'downloaded';
  extraEntries?: ExportableEntry[];
  olderBatches?: ExportBatch[];
} = {}) {
  let edition: QuickBooksEdition = 'quickbooks_online';
  let nextBatchId = 900;
  const entries = [...initialEntries(), ...(options.extraEntries ?? [])];
  const batches: ExportBatch[] = [];
  const olderBatches = options.olderBatches ?? [];
  const downloads: { edition: QuickBooksEdition; entries: ExportEntryRequest[]; retry_batch_id?: number }[] = [];
  let withdrawAcknowledged = false;

  const baseDetail = structuredClone(recorded.void.detail) as unknown as PaydayDetail;
  if (options.detailExportStatus && baseDetail.entries[0]?.signed) {
    baseDetail.entries[0].signed.journal_number = 'PR-0001';
    baseDetail.entries[0].signed.export_status = options.detailExportStatus;
    baseDetail.entries[0].signed.export_count = 1;
    baseDetail.summaries[0].journal_number = 'PR-0001';
    baseDetail.summaries[0].export_status = options.detailExportStatus;
  }

  await page.route('**/api/v1/**', async (route) => {
    const req = route.request();
    const url = new URL(req.url());
    const path = url.pathname.replace(/^.*\/api\/v1/, '');

    if (path === '/auth/me') {
      return json(route, {
        user: {
          id: recorded.actor_id, name: recorded.actor_name, email: 'books-staff@example.test', role: 'accountant',
          organization_id: company.organization_id, company_id: company.id,
          capabilities: ['payroll_operations'], assigned_company_ids: [company.id],
        },
      });
    }
    if (path === '/companies') {
      return json(route, {
        companies: [company], current_company_id: company.id, can_switch_company: false, can_manage_clients: false,
      });
    }
    if (!path.startsWith(books)) return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });

    if (path === `${books}/entries`) return json(route, recorded.list);
    if (path === `${books}/entries/unsigned`) return json(route, { entries: [] });
    if (path === `${books}/accounts`) return json(route, recorded.accounts);
    if (path === `${books}/choices`) return json(route, recorded.choices);

    if (path === `${books}/exports` && req.method() === 'GET') {
      if (url.searchParams.get('before_batch_id')) {
        return json(route, { batches: olderBatches, has_more_batches: false });
      }
      const payload: BooksExportsResponse = {
        edition, can_export: true, max_entries_per_export: 50,
        signed_entries: entries, batches, has_more_batches: olderBatches.length > 0,
      };
      return json(route, payload);
    }

    if (path === `${books}/exports/settings` && req.method() === 'PATCH') {
      edition = req.postDataJSON().edition;
      return json(route, { edition });
    }

    if (path === `${books}/exports` && req.method() === 'POST') {
      const body = req.postDataJSON() as { edition: QuickBooksEdition; entries: ExportEntryRequest[]; retry_batch_id?: number };
      downloads.push(body);
      edition = body.edition;
      const requestedIds = body.entries.map((e) => e.signed_entry_id);
      const picked = entries.filter((item) => requestedIds.includes(item.id));
      const batchId = ++nextBatchId;
      const isIif = edition === 'quickbooks_desktop';
      const filename = isIif ? 'quickbooks-desktop-journals-2026-01-15.iif' : 'quickbooks-online-journals-2026-01-15.csv';
      const isRepeat = Boolean(body.retry_batch_id || body.entries.some((e) => e.confirmed));
      const batchEntries = picked.map((item, idx) => {
        const journalNo = item.journal_number ?? (item.id === 701 ? 'PR-0001' : item.id === 702 ? 'PR-0002' : 'PR-0003');
        item.journal_number = journalNo;
        item.export_status = 'downloaded';
        item.export_count += 1;
        item.seen_token = `tok-${item.id}-b${batchId}`;
        item.latest_export = {
          batch_id: batchId, edition, by: recorded.actor_name, at: '2026-01-16T02:00:00Z',
          import_status: 'downloaded', import_note: null, import_status_updated_by: null, import_status_updated_at: null,
          re_export: isRepeat,
        };
        return {
          id: batchId * 10 + idx, signed_entry_id: item.id, pay_period_id: item.pay_period_id, pay_date: item.pay_date,
          run_type: item.run_type, kind: item.kind, source_id: item.source_id, date: item.date, person: item.person,
          withdrawn: false, journal_number: journalNo, part_index: 1, row_count: 3, debit_cents: item.debit_cents,
          credit_cents: item.credit_cents, re_export: isRepeat,
          re_export_reason: body.retry_batch_id ? 'retry_refused' : null,
          import_status: 'downloaded' as const, import_note: null, import_status_updated_by: null, import_status_updated_at: null,
          seen_token: item.seen_token,
          can_retry: false,
        };
      });
      if (body.retry_batch_id) {
        const prev = batches.find((b) => b.id === body.retry_batch_id);
        prev?.entries.forEach((entry) => {
          if (requestedIds.includes(entry.signed_entry_id)) entry.can_retry = false;
        });
      }
      batches.unshift({
        id: batchId, edition, filename, file_count: 1, row_count: batchEntries.length * 3, entry_count: batchEntries.length,
        debit_cents: picked.reduce((s, e) => s + e.debit_cents, 0),
        credit_cents: picked.reduce((s, e) => s + e.credit_cents, 0),
        file_fingerprint: 'b'.repeat(64),
        file_fingerprints: [{ filename, sha256: 'b'.repeat(64), rows: batchEntries.length * 3, journal_numbers: batchEntries.map((e) => e.journal_number) }],
        downloaded_by: recorded.actor_name, downloaded_at: '2026-01-16T02:00:00Z',
        entries: batchEntries,
      });
      return route.fulfill({
        status: 200,
        headers: {
          'Access-Control-Allow-Origin': '*',
          'Access-Control-Expose-Headers': 'Content-Disposition',
          'Content-Type': isIif ? 'text/plain; charset=us-ascii' : 'text/csv; charset=utf-8',
          'Content-Disposition': `attachment; filename="${filename}"`,
        },
        body: isIif ? sampleIif : sampleCsv,
      });
    }

    const statusMatch = /\/exports\/(\d+)\/import_status$/.exec(path);
    if (statusMatch && req.method() === 'POST') {
      const batchId = Number(statusMatch[1]);
      const batch = [...batches, ...olderBatches].find((b) => b.id === batchId)!;
      const body = req.postDataJSON();
      if (body.mark_never_arrived) {
        for (const row of batch.entries) {
          if (row.import_status === 'downloaded') {
            row.import_status = 'never_arrived';
            row.import_note = null;
            row.import_status_updated_by = 'Second Signer';
            row.import_status_updated_at = '2026-01-16T03:00:00Z';
            row.can_retry = false;
            const item = entries.find((e) => e.id === row.signed_entry_id);
            if (item) {
              item.export_status = 'never_arrived';
              item.seen_token = `tok-${item.id}-na-${batchId}`;
              if (item.latest_export) {
                item.latest_export.import_status = 'never_arrived';
                item.latest_export.import_status_updated_by = 'Second Signer';
                item.latest_export.import_status_updated_at = '2026-01-16T03:00:00Z';
              }
            }
          }
        }
        return json(route, { batch });
      }
      if (body.mark_waiting_imported) {
        for (const row of batch.entries) {
          if (row.import_status === 'downloaded') {
            row.import_status = 'imported';
            row.import_note = null;
            row.can_retry = false;
            const item = entries.find((e) => e.id === row.signed_entry_id);
            if (item) item.export_status = 'imported';
          }
        }
        return json(route, { batch });
      }
      const updates = body.entries as { signed_entry_id: number; status: StaffImportOutcome; note?: string }[];
      for (const update of updates) {
        const row = batch.entries.find((e) => e.signed_entry_id === update.signed_entry_id)!;
        row.import_status = update.status;
        row.import_note = update.status === 'refused' ? (update.note ?? null) : null;
        row.can_retry = update.status === 'refused';
        const item = entries.find((e) => e.id === update.signed_entry_id);
        if (item) {
          item.export_status = update.status;
          if (item.latest_export) {
            item.latest_export.import_status = update.status;
            item.latest_export.import_note = row.import_note;
          }
        }
      }
      return json(route, { batch });
    }

    if (/\/signed_entries\/\d+\/withdraw$/.exec(path)) {
      const body = req.postDataJSON();
      withdrawAcknowledged = Boolean(body.acknowledge_exported || body.acknowledge_imported);
      return json(route, { signed: baseDetail.entries[0].signed });
    }

    if (url.searchParams.get('summary') === 'true') return json(route, recorded.void.status);
    return json(route, baseDetail);
  });

  return { downloads, getWithdrawAcknowledged: () => withdrawAcknowledged };
}

test.use({ launchOptions: { args: ['--mute-audio'] } });

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 850 }]) {
  test.describe(`Books QuickBooks file at ${viewport.width}px`, () => {
    test.use({ viewport });

    test('downloads Online CSV, handles mixed-batch refusal without touching refused entries, and retries in Desktop with accurate steps and no sideways page scroll', async ({ page }) => {
      const { downloads } = await mockExportFlow(page);
      await page.goto('/accounting-entries?view=export');

      await expect(page.getByRole('heading', { name: 'QuickBooks edition' })).toBeVisible();
      await expect(page.getByRole('radio', { name: 'QuickBooks Online (CSV)' })).toHaveAttribute('aria-checked', 'true');
      await expect(page.getByText(/Warn if duplicate journal number is used/).first()).toBeVisible();
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);

      // Filter chips stay on one horizontal row.
      const chips = page.getByRole('group', { name: 'Filter signed entries' }).getByRole('button');
      const tops = await chips.evaluateAll((els) => els.map((el) => Math.round(el.getBoundingClientRect().top)));
      expect(new Set(tops).size).toBe(1);

      // Select both entries, check totals and Names to set up in QuickBooks first, download QBO CSV.
      await page.getByRole('button', { name: 'Select shown' }).click();
      await expect(page.getByText('2 entries selected')).toBeVisible();
      await expect(page.getByText('Names to set up in QuickBooks first')).toBeVisible();
      await expect(page.getByText('Sample Repairs')).toBeVisible();
      await expect(page.getByText('Debits $300.00 · Credits $300.00')).toBeVisible();
      await page.getByRole('button', { name: /Download QuickBooks Online file/ }).click();
      await expect(page.getByText(/Downloaded quickbooks-online-journals-2026-01-15\.csv/)).toBeVisible();
      expect(downloads[0]).toEqual({
        edition: 'quickbooks_online',
        entries: [
          { signed_entry_id: 701, seen_token: 'tok-701-v1' },
          { signed_entry_id: 702, seen_token: 'tok-702-v1' },
        ],
      });

      // Mark ONLY the second entry refused in the results dialog (nothing chosen by default, first stays waiting).
      await page.getByRole('button', { name: 'QuickBooks refused some' }).click();
      const dialog = page.getByRole('dialog', { name: 'QuickBooks import results' });
      await expect(dialog.getByRole('button', { name: 'Save results' })).toBeDisabled();
      await dialog.getByLabel('QuickBooks refused').nth(1).check();
      await dialog.getByLabel(/What QuickBooks said/).fill('Account missing');
      await expect(dialog.getByText(/fix it in Accounts \(and use the same new name in QuickBooks\), then withdraw and sign again/i)).toBeVisible();
      await dialog.getByRole('button', { name: 'Save results' }).click();
      await expect(page.getByText(/1 entry marked refused and ready to retry/)).toBeVisible();

      // Now "I imported this" marks ONLY the waiting first entry and leaves the refused second entry refused; then hides itself.
      await page.getByRole('button', { name: 'I imported this' }).click();
      await expect(page.getByText(/Refused entries were left refused/)).toBeVisible();
      await expect(page.getByRole('button', { name: 'I imported this' })).toHaveCount(0);

      // Switch to Desktop: check accurate Desktop instructions and retry ONLY the refused entry.
      await page.getByRole('radio', { name: 'QuickBooks Desktop (IIF)' }).click();
      await expect(page.getByText(/Import IIF/).first()).toBeVisible();
      await expect(page.getByText(/Import it for me\. I['’]ll fix it later\./)).toBeVisible();

      await page.getByRole('button', { name: 'Retry 1 refused entry' }).click();
      await expect(page.getByText(/Downloaded quickbooks-desktop-journals-2026-01-15\.iif/)).toBeVisible();
      expect(downloads[1]).toEqual({
        edition: 'quickbooks_desktop',
        entries: [{ signed_entry_id: 702, seen_token: 'tok-702-b901' }],
        retry_batch_id: 901,
      });
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
    });

    test('surfaces prior-revision confirmation, payroll-changed blocking, older downloads, and withdrawn badges without sideways scroll', async ({ page }) => {
      const olderBatch: ExportBatch = {
        id: 800,
        edition: 'quickbooks_online',
        filename: 'older-payroll.csv',
        file_count: 1,
        row_count: 3,
        entry_count: 1,
        debit_cents: 10_000,
        credit_cents: 10_000,
        file_fingerprint: 'c'.repeat(64),
        file_fingerprints: [{ filename: 'older-payroll.csv', sha256: 'c'.repeat(64), rows: 3, journal_numbers: ['PR-0001'] }],
        downloaded_by: recorded.actor_name,
        downloaded_at: '2026-01-05T02:00:00Z',
        entries: [{
          id: 8001, signed_entry_id: 699, pay_period_id: 1, pay_date: '2026-01-01', run_type: null, kind: 'payday', source_id: 1,
          date: '2026-01-01', person: null, withdrawn: true, journal_number: 'PR-0001', part_index: 1, row_count: 3,
          debit_cents: 10_000, credit_cents: 10_000, re_export: false, re_export_reason: null,
          import_status: 'downloaded', import_note: null, import_status_updated_by: null, import_status_updated_at: null, can_retry: false,
        }],
      };
      const { downloads } = await mockExportFlow(page, {
        extraEntries: [
          {
            id: 703, pay_period_id: 503, pay_date: '2026-01-22', start_date: '2026-01-15', end_date: '2026-01-21',
            run_type: null, kind: 'payday', source_id: 503, date: '2026-01-22',
            debit_cents: 15_000, credit_cents: 15_000, signed_by: recorded.actor_name, signed_at: '2026-01-23T01:00:00Z',
            person: null, journal_number: null, export_status: 'not_exported', export_count: 0, latest_export: null, seen_token: 'tok-703-v1',
            payroll_changed: false,
            prior_revision_exports: [{ signed_entry_id: 699, journal_number: 'PR-0001', import_status: 'downloaded', all_refused: false, by: recorded.actor_name, at: '2026-01-22T01:00:00Z' }],
            missing_name_warnings: [], desktop_blockers: [],
          },
          {
            id: 704, pay_period_id: 504, pay_date: '2026-01-29', start_date: '2026-01-22', end_date: '2026-01-28',
            run_type: null, kind: 'payday', source_id: 504, date: '2026-01-29',
            debit_cents: 12_000, credit_cents: 12_000, signed_by: recorded.actor_name, signed_at: '2026-01-30T01:00:00Z',
            person: null, journal_number: null, export_status: 'not_exported', export_count: 0, latest_export: null, seen_token: 'tok-704-v1',
            payroll_changed: true, prior_revision_exports: [], missing_name_warnings: [], desktop_blockers: [],
          },
        ],
        olderBatches: [olderBatch],
      });

      await page.goto('/accounting-entries?view=export');
      await expect(page.getByText(/Payroll changed after signing for Jan 29, 2026 payday/)).toBeVisible();
      const checkboxes = page.getByRole('checkbox');
      await expect(checkboxes.nth(3)).toBeDisabled();

      // Re-signed entry 703 names PR-0001 and requires its own confirmation checkbox.
      await checkboxes.nth(2).check();
      await expect(page.getByText(/never marked.*PR-0001/i).first()).toBeVisible();
      const downloadBtn = page.getByRole('button', { name: /Download QuickBooks Online file/ });
      await expect(downloadBtn).toBeDisabled();
      await page.getByLabel(/Yes, include Jan 22, 2026 payday.*PR-0001/).check();
      await expect(downloadBtn).toBeEnabled();
      await downloadBtn.click();
      expect(downloads[0]).toEqual({
        edition: 'quickbooks_online',
        entries: [{
          signed_entry_id: 703,
          seen_token: 'tok-703-v1',
          confirmed: true,
        }],
      });

      // Show older reveals older download and displays the Withdrawn label.
      await page.getByRole('button', { name: 'Show older' }).click();
      await expect(page.getByText('older-payroll.csv')).toBeVisible();
      await expect(page.getByText(/Withdrawn/)).toBeVisible();
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
    });

    test('warns differently when withdrawing an unmarked downloaded entry vs a marked imported entry', async ({ page }) => {
      const { getWithdrawAcknowledged } = await mockExportFlow(page, { detailExportStatus: 'downloaded' });
      await page.goto('/accounting-entries');
      await page.getByRole('button', { name: /Signed/ }).first().click();

      await page.getByRole('button', { name: 'Withdraw signature' }).first().click();
      const dialog = page.getByRole('dialog', { name: 'Withdraw this signature?' });
      await expect(dialog.getByText(/Journal PR-0001 was downloaded in a QuickBooks file and nobody has said whether it was imported/)).toBeVisible();
      await expect(dialog.getByRole('button', { name: 'Withdraw signature' })).toBeDisabled();

      await dialog.getByLabel('Reason for withdrawing').fill('Wrong account');
      await expect(dialog.getByRole('button', { name: 'Withdraw signature' })).toBeDisabled();
      await dialog.getByLabel(/I checked whether journal PR-0001 was imported/).check();
      await expect(dialog.getByRole('button', { name: 'Withdraw signature' })).toBeEnabled();
      await dialog.getByRole('button', { name: 'Withdraw signature' }).click();

      await expect(page.getByText(/Signature withdrawn/)).toBeVisible();
      expect(getWithdrawAcknowledged()).toBe(true);
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
    });

    test('confirms "I never got this file", keeps the download counted with repeat tick, and corrects it without returning to waiting', async ({ page }) => {
      await mockExportFlow(page);
      await page.goto('/accounting-entries?view=export');

      // Download the first entry so a waiting batch appears under Recent downloads.
      await page.getByRole('checkbox').first().check();
      await page.getByRole('button', { name: /Download QuickBooks Online file/ }).click();
      await expect(page.getByText(/Downloaded quickbooks-online-journals-2026-01-15\.csv/)).toBeVisible();

      // Click "I never got this file" -> confirm dialog shows exact warning text.
      await page.getByRole('button', { name: 'I never got this file' }).click();
      const confirmDialog = page.getByRole('dialog', { name: 'I never got this file' });
      await expect(confirmDialog.getByText(/Only choose this if the file never reached you\. If it is in your Downloads folder, or someone brought it into QuickBooks, don[’']t choose this\./)).toBeVisible();
      await confirmDialog.getByRole('button', { name: 'I never got this file' }).click();

      // Entry remains counted as an earlier download and requires repeat confirmation when ticked.
      await expect(page.getByText(/A file was started by .*Second Signer said it never arrived\. Check QuickBooks before you download again\./).first()).toBeVisible();
      await page.getByRole('checkbox').first().check();
      await expect(page.getByRole('button', { name: /Download QuickBooks Online file/ })).toBeDisabled();
      await expect(page.getByLabel(/Yes, include Jan 8, 2026 payday \(PR-0001\) again/)).toBeVisible();

      // Correcting from Recent downloads offers only Imported and QuickBooks refused (no Not imported yet).
      await page.getByRole('button', { name: 'Correct result' }).click();
      const resultsDialog = page.getByRole('dialog', { name: 'QuickBooks import results' });
      await expect(resultsDialog.getByLabel('Imported')).toBeVisible();
      await expect(resultsDialog.getByLabel('QuickBooks refused')).toBeVisible();
      await expect(resultsDialog.getByLabel('Not imported yet')).toHaveCount(0);
      await resultsDialog.getByLabel('Imported').check();
      await resultsDialog.getByRole('button', { name: 'Save results' }).click();
      await expect(page.getByText(/Marked quickbooks-online-journals-2026-01-15\.csv as imported into QuickBooks\./)).toBeVisible();
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
    });
  });
}
