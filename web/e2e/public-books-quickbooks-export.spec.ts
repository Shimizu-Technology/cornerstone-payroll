import { expect, test, type Page, type Route } from '@playwright/test';
import type { BooksExportsResponse, ExportBatch, ExportableEntry, PaydayDetail, QuickBooksEdition } from '../src/services/books';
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
  'TRNS\tGENERAL JOURNAL\t01/15/2026\tPayroll:Wages\t\t200.00\tPR-0002\tBonus wages — 01/15/2026 bonus',
  'SPL\tGENERAL JOURNAL\t01/15/2026\tPayroll checking\t\t-200.00\tPR-0002\tTake-home pay — 01/15/2026 bonus',
  'ENDTRNS',
  '',
].join('\r\n');

function initialEntries(): ExportableEntry[] {
  return [
    {
      id: 701, pay_period_id: recorded.signed.detail.pay_period_id, pay_date: '2026-01-08', start_date: '2026-01-01', end_date: '2026-01-07',
      run_type: null, kind: 'payday', source_id: recorded.signed.detail.pay_period_id, date: '2026-01-08',
      debit_cents: 10_000, credit_cents: 10_000, signed_by: recorded.actor_name, signed_at: '2026-01-09T01:00:00Z',
      person: null, journal_number: null, export_status: 'not_exported', export_count: 0, latest_export: null,
    },
    {
      id: 702, pay_period_id: recorded.signed.detail.pay_period_id + 1, pay_date: '2026-01-15', start_date: '2026-01-08', end_date: '2026-01-14',
      run_type: 'bonus', kind: 'payday', source_id: recorded.signed.detail.pay_period_id + 1, date: '2026-01-15',
      debit_cents: 20_000, credit_cents: 20_000, signed_by: recorded.actor_name, signed_at: '2026-01-16T01:00:00Z',
      person: null, journal_number: null, export_status: 'not_exported', export_count: 0, latest_export: null,
    },
  ];
}

async function mockExportFlow(page: Page, options: { importedDetail?: boolean } = {}) {
  let edition: QuickBooksEdition = 'quickbooks_online';
  let nextBatchId = 900;
  const entries = initialEntries();
  const batches: ExportBatch[] = [];
  const downloads: { edition: QuickBooksEdition; signed_entry_ids: number[]; include_already_exported?: boolean; retry_batch_id?: number }[] = [];
  let withdrawAcknowledged = false;

  const baseDetail = structuredClone(recorded.void.detail) as unknown as PaydayDetail;
  if (options.importedDetail && baseDetail.entries[0]?.signed) {
    baseDetail.entries[0].signed.journal_number = 'PR-0001';
    baseDetail.entries[0].signed.export_status = 'imported';
    baseDetail.summaries[0].journal_number = 'PR-0001';
    baseDetail.summaries[0].export_status = 'imported';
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
      const payload: BooksExportsResponse = { edition, can_export: true, signed_entries: entries, batches };
      return json(route, payload);
    }

    if (path === `${books}/exports/settings` && req.method() === 'PATCH') {
      edition = req.postDataJSON().edition;
      return json(route, { edition });
    }

    if (path === `${books}/exports` && req.method() === 'POST') {
      const body = req.postDataJSON();
      downloads.push(body);
      edition = body.edition;
      const picked = entries.filter((item) => body.signed_entry_ids.includes(item.id));
      const batchId = ++nextBatchId;
      const isIif = edition === 'quickbooks_desktop';
      const filename = isIif ? 'quickbooks-desktop-journals-2026-01-15.iif' : 'quickbooks-online-journals-2026-01-15.csv';
      const batchEntries = picked.map((item, idx) => {
        const journalNo = item.journal_number ?? (item.id === 701 ? 'PR-0001' : 'PR-0002');
        item.journal_number = journalNo;
        item.export_status = 'downloaded';
        item.export_count += 1;
        item.latest_export = {
          batch_id: batchId, edition, by: recorded.actor_name, at: '2026-01-16T02:00:00Z',
          import_status: 'downloaded', import_note: null, import_status_updated_by: null, import_status_updated_at: null,
          re_export: Boolean(body.retry_batch_id || body.include_already_exported),
        };
        return {
          id: batchId * 10 + idx, signed_entry_id: item.id, pay_period_id: item.pay_period_id, pay_date: item.pay_date,
          run_type: item.run_type, kind: item.kind, source_id: item.source_id, date: item.date, person: item.person,
          withdrawn: false, journal_number: journalNo, part_index: 1, row_count: 3, debit_cents: item.debit_cents,
          credit_cents: item.credit_cents, re_export: Boolean(body.retry_batch_id || body.include_already_exported),
          re_export_reason: body.retry_batch_id ? 'retry_refused' : null,
          import_status: 'downloaded' as const, import_note: null, import_status_updated_by: null, import_status_updated_at: null,
          can_retry: false,
        };
      });
      if (body.retry_batch_id) {
        const prev = batches.find((b) => b.id === body.retry_batch_id);
        prev?.entries.forEach((entry) => {
          if (body.signed_entry_ids.includes(entry.signed_entry_id)) entry.can_retry = false;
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
          'Content-Type': isIif ? 'text/plain; charset=utf-8' : 'text/csv; charset=utf-8',
          'Content-Disposition': `attachment; filename="${filename}"`,
        },
        body: isIif ? sampleIif : sampleCsv,
      });
    }

    const statusMatch = /\/exports\/(\d+)\/import_status$/.exec(path);
    if (statusMatch && req.method() === 'POST') {
      const batchId = Number(statusMatch[1]);
      const batch = batches.find((b) => b.id === batchId)!;
      const updates = req.postDataJSON().entries as { signed_entry_id: number; status: 'imported' | 'refused'; note?: string }[];
      for (const update of updates) {
        const row = batch.entries.find((e) => e.signed_entry_id === update.signed_entry_id)!;
        row.import_status = update.status;
        row.import_note = update.status === 'refused' ? (update.note ?? null) : null;
        row.can_retry = update.status === 'refused';
        const item = entries.find((e) => e.id === update.signed_entry_id)!;
        item.export_status = update.status;
        if (item.latest_export) {
          item.latest_export.import_status = update.status;
          item.latest_export.import_note = row.import_note;
        }
      }
      return json(route, { batch });
    }

    if (/\/signed_entries\/\d+\/withdraw$/.exec(path)) {
      const body = req.postDataJSON();
      withdrawAcknowledged = Boolean(body.acknowledge_imported);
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

    test('downloads Online CSV, handles partial refusal and Desktop retry, keeps chips on one line with no sideways page scroll', async ({ page }) => {
      const { downloads } = await mockExportFlow(page);
      await page.goto('/accounting-entries?view=export');

      await expect(page.getByRole('heading', { name: 'QuickBooks edition' })).toBeVisible();
      await expect(page.getByRole('radio', { name: 'QuickBooks Online (CSV)' })).toHaveAttribute('aria-checked', 'true');
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);

      // Filter chips stay on one horizontal row.
      const chips = page.getByRole('group', { name: 'Filter signed entries' }).getByRole('button');
      const tops = await chips.evaluateAll((els) => els.map((el) => Math.round(el.getBoundingClientRect().top)));
      expect(new Set(tops).size).toBe(1);

      // Select both entries, check totals, download QBO CSV.
      await page.getByRole('button', { name: 'Select shown' }).click();
      await expect(page.getByText('2 entries selected')).toBeVisible();
      await expect(page.getByText('Debits $300.00 · Credits $300.00')).toBeVisible();
      await page.getByRole('button', { name: /Download QuickBooks Online file/ }).click();
      await expect(page.getByText(/Downloaded quickbooks-online-journals-2026-01-15\.csv/)).toBeVisible();
      expect(downloads[0]).toEqual({ edition: 'quickbooks_online', signed_entry_ids: [701, 702], include_already_exported: false });

      // Mark one imported and one refused, then switch to Desktop and retry ONLY the refused one.
      await page.getByRole('button', { name: 'QuickBooks refused some' }).click();
      const dialog = page.getByRole('dialog', { name: 'QuickBooks import results' });
      await dialog.getByLabel('QuickBooks refused').nth(1).check();
      await dialog.getByLabel(/What QuickBooks said/).fill('Account missing');
      await dialog.getByRole('button', { name: 'Save results' }).click();
      await expect(page.getByText(/1 entry marked refused and ready to retry/)).toBeVisible();

      await page.getByRole('radio', { name: 'QuickBooks Desktop (IIF)' }).click();
      await expect(page.getByText(/Accounts must exist in QuickBooks Desktop first/)).toBeVisible();
      await expect(page.getByRole('heading', { name: 'How to import into QuickBooks Desktop' })).toBeVisible();

      await page.getByRole('button', { name: 'Retry 1 refused entry' }).click();
      await expect(page.getByText(/Downloaded quickbooks-desktop-journals-2026-01-15\.iif/)).toBeVisible();
      expect(downloads[1]).toEqual({ edition: 'quickbooks_desktop', signed_entry_ids: [702], retry_batch_id: 901 });
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
    });

    test('warns that QuickBooks still has an imported entry on withdraw and offers the reversing entry', async ({ page }) => {
      const { getWithdrawAcknowledged } = await mockExportFlow(page, { importedDetail: true });
      await page.goto('/accounting-entries');
      await page.getByRole('button', { name: /Signed/ }).first().click();

      await expect(page.getByText('Imported into QuickBooks (PR-0001)')).toBeVisible();
      await page.getByRole('button', { name: 'Withdraw signature' }).first().click();

      const dialog = page.getByRole('dialog', { name: 'Withdraw this signature?' });
      await expect(dialog.getByText(/QuickBooks still has journal PR-0001\. Withdrawing/)).toBeVisible();
      await expect(dialog.getByRole('button', { name: 'Go to reversing entry' })).toBeVisible();
      const submitBtn = dialog.getByRole('button', { name: 'Withdraw signature' });
      await expect(submitBtn).toBeDisabled();

      await dialog.getByLabel('Reason for withdrawing').fill('Wrong account');
      await expect(submitBtn).toBeDisabled();
      await dialog.getByLabel(/I understand QuickBooks still has journal PR-0001/).check();
      await expect(submitBtn).toBeEnabled();
      await submitBtn.click();

      await expect(page.getByText(/Signature withdrawn/)).toBeVisible();
      expect(getWithdrawAcknowledged()).toBe(true);
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
    });
  });
}
