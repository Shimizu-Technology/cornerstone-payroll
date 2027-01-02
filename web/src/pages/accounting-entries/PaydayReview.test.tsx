// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { BooksApi, ExportStatus, PaydayDetail } from '@/services/books';
import { PaydayReview } from './PaydayReview';

afterEach(cleanup);

function makeDetail(exportStatus: ExportStatus, journalNumber: string | null): PaydayDetail {
  return {
    pay_period_id: 100,
    can_sign: true,
    refused_reason: null,
    tips: null,
    register: null,
    liabilities: null,
    entries: [
      {
        kind: 'payday',
        source_id: 100,
        date: '2026-01-08',
        fingerprint: 'a'.repeat(64),
        missing: [],
        accounts: [
          {
            account: { id: 1, name: 'Payroll:Wages', number: '6000', type: 'expense' },
            debit_cents: 10_000,
            credit_cents: 0,
            lines: [{ description: 'Regular wages', side: 'debit', amount_cents: 10_000, person: 'Suri Example' }],
          },
          {
            account: { id: 2, name: 'Payroll Checking', number: '1010', type: 'asset' },
            debit_cents: 0,
            credit_cents: 10_000,
            lines: [{ description: 'Take-home pay', side: 'credit', amount_cents: 10_000, person: 'Suri Example' }],
          },
        ],
        debit_cents: 10_000,
        credit_cents: 10_000,
        loans: [],
        signed: {
          id: 501,
          kind: 'payday',
          source_id: 100,
          date: '2026-01-08',
          signed_by: 'Sample Signer',
          signed_at: '2026-01-09T01:00:00Z',
          person: null,
          accounts: [
            {
              account: { id: 1, name: 'Payroll:Wages', number: '6000', type: 'expense' },
              debit_cents: 10_000,
              credit_cents: 0,
              lines: [{ description: 'Regular wages', side: 'debit', amount_cents: 10_000, person: 'Suri Example' }],
            },
            {
              account: { id: 2, name: 'Payroll Checking', number: '1010', type: 'asset' },
              debit_cents: 0,
              credit_cents: 10_000,
              lines: [{ description: 'Take-home pay', side: 'credit', amount_cents: 10_000, person: 'Suri Example' }],
            },
          ],
          debit_cents: 10_000,
          credit_cents: 10_000,
          event: null,
          journal_number: journalNumber,
          export_status: exportStatus,
          export_count: exportStatus === 'not_exported' ? 0 : 1,
          latest_export: null,
          seen_token: `tok-${exportStatus}`,
        } as PaydayDetail['entries'][number]['signed'],
      },
    ],
    summaries: [
      {
        kind: 'payday',
        source_id: 100,
        date: '2026-01-08',
        status: 'signed',
        reason: null,
        person: null,
        debit_cents: 10_000,
        signed_by: 'Sample Signer',
        signed_at: '2026-01-09T01:00:00Z',
        journal_number: journalNumber,
        export_status: exportStatus,
      },
    ],
    account_setup: [{ kind: 'payday', source_id: 100, items: [] }],
    withdrawn: [],
  };
}

describe('PaydayReview withdraw warnings', () => {
  it('warns with distinct wording when withdrawing an unmarked downloaded entry vs a marked imported entry', async () => {
    const withdraw = vi.fn(async () => ({}));
    const downloadedApi = {
      payday: vi.fn(async () => makeDetail('downloaded', 'PR-0001')),
      unsigned: vi.fn(async () => ({ entries: [] })),
      withdraw,
    } as unknown as BooksApi;

    render(
      <PaydayReview
        api={downloadedApi}
        selection={{ payday: { id: 100, pay_date: '2026-01-08', start_date: '2026-01-01', end_date: '2026-01-07', run_type: null } }}
        signer="Sample Signer"
        support={false}
        readOnly={false}
        open={vi.fn()}
        onBack={vi.fn()}
      />,
    );

    await screen.findByRole('button', { name: 'Withdraw signature' });
    fireEvent.click(screen.getByRole('button', { name: 'Withdraw signature' }));
    const dialog = screen.getByRole('dialog', { name: 'Withdraw this signature?' });
    expect(within(dialog).getByText(/downloaded in a QuickBooks file.*nobody has said whether it was imported/i)).toBeTruthy();

    fireEvent.change(within(dialog).getByLabelText('Reason for withdrawing'), { target: { value: 'Updating account' } });
    const confirmBtn = within(dialog).getByRole('button', { name: 'Withdraw signature' }) as HTMLButtonElement;
    expect(confirmBtn.disabled).toBe(true);

    fireEvent.click(within(dialog).getByLabelText(/PR-0001/));
    expect(confirmBtn.disabled).toBe(false);
    fireEvent.click(confirmBtn);
    await waitFor(() => expect(withdraw).toHaveBeenCalledWith(501, 'Updating account', {
      seenToken: 'tok-downloaded',
      acknowledgeImported: false,
      acknowledgeExported: true,
    }));

    // Marked imported uses imported wording instead of unmarked-download wording.
    cleanup();
    const importedApi = {
      payday: vi.fn(async () => makeDetail('imported', 'PR-0001')),
      unsigned: vi.fn(async () => ({ entries: [] })),
      withdraw,
    } as unknown as BooksApi;

    render(
      <PaydayReview
        api={importedApi}
        selection={{ payday: { id: 100, pay_date: '2026-01-08', start_date: '2026-01-01', end_date: '2026-01-07', run_type: null } }}
        signer="Sample Signer"
        support={false}
        readOnly={false}
        open={vi.fn()}
        onBack={vi.fn()}
      />,
    );

    await screen.findByRole('button', { name: 'Withdraw signature' });
    fireEvent.click(screen.getByRole('button', { name: 'Withdraw signature' }));
    const importedDialog = screen.getByRole('dialog', { name: 'Withdraw this signature?' });
    expect(within(importedDialog).getByText(/QuickBooks still has journal PR-0001\. Withdrawing/i)).toBeTruthy();
    expect(within(importedDialog).queryByText(/nobody has said whether it was imported/i)).toBeNull();
  });

  it('focuses the reversing entry after the withdraw dialog closes', async () => {
    const detail = makeDetail('imported', 'PR-0001');
    detail.entries.push({
      ...detail.entries[0],
      kind: 'payroll_void',
      source_id: 200,
      date: '2026-01-10',
      signed: null,
    });
    detail.summaries.push({
      ...detail.summaries[0],
      kind: 'payroll_void',
      source_id: 200,
      date: '2026-01-10',
      status: 'ready',
      signed_by: null,
      signed_at: null,
      journal_number: null,
      export_status: undefined,
    });
    detail.account_setup.push({ kind: 'payroll_void', source_id: 200, items: [] });

    const api = {
      payday: vi.fn(async () => detail),
      unsigned: vi.fn(async () => ({ entries: [] })),
      withdraw: vi.fn(async () => ({})),
    } as unknown as BooksApi;

    render(
      <PaydayReview
        api={api}
        selection={{ payday: { id: 100, pay_date: '2026-01-08', start_date: '2026-01-01', end_date: '2026-01-07', run_type: null } }}
        signer="Sample Signer"
        support={false}
        readOnly={false}
        open={vi.fn()}
        onBack={vi.fn()}
      />,
    );

    await screen.findByRole('button', { name: 'Withdraw signature' });
    fireEvent.click(screen.getByRole('button', { name: 'Withdraw signature' }));
    const dialog = screen.getByRole('dialog', { name: 'Withdraw this signature?' });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Go to reversing entry' }));

    await waitFor(() => {
      expect(screen.queryByRole('dialog')).toBeNull();
      expect(document.activeElement?.id).toBe('payroll_void-200');
    });
  });
});
