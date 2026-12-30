// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { PrintHistoryData, PrintHistoryEntry } from '@/services/api';
import { rememberFile } from '@/lib/file-purpose';
import { historyLines, historyTime } from './print-history-text';
import { PrintHistory } from './PrintHistory';

const get = vi.hoisted(() => vi.fn());
vi.mock('@/services/api', () => ({ printHistoryApi: { get } }));

const NOW = new Date('2026-12-31T02:00:00Z');
let nextId = 1;
const entry = (values: Partial<PrintHistoryEntry> = {}): PrintHistoryEntry => ({
  id: nextId++, at: '2026-12-29T20:44:00Z', who: 'Dana Cruz', by_client: false, purpose: 'save', group: 'checks',
  file: 'Checks file #2 (12 checks)', ...values,
});
const history = (values: Partial<PrintHistoryData> = {}): PrintHistoryData => ({
  entries: [], more: false, checks: null, stubs: null, unmatched_older_files: false, voided_run_file: false, ...values,
});
const latest = (values: Partial<NonNullable<PrintHistoryData['checks']>>) => ({
  made: null, saved: null, print: null, opened: null, unsure: false, ...values,
});
const lines = (values: Partial<PrintHistoryData>) => historyLines(history(values), NOW);

describe('the line on the pay run', () => {
  it('says who saved the file and when its print window opened, in Guam time', () => {
    const saved = entry();
    const print = entry({ purpose: 'print', at: '2026-12-29T20:45:00Z' });
    expect(lines({ checks: latest({ saved, print }) })).toEqual([
      'Checks file #2 (12 checks) saved Dec 30, 6:44 AM by Dana Cruz. Print window opened 6:45 AM.',
    ]);
  });

  it('keeps the order things happened, and names a second person and another day', () => {
    const print = entry({ purpose: 'print' });
    const saved = entry({ at: '2026-12-31T01:00:00Z', who: 'Riley Santos' });
    expect(lines({ checks: latest({ saved, print }) })).toEqual([
      'Checks file #2 (12 checks): print window opened Dec 30, 6:44 AM by Dana Cruz. File saved Dec 31, 11:00 AM by Riley Santos.',
    ]);
  });

  it('gives checks and pay stubs a line each', () => {
    expect(lines({
      checks: latest({ made: entry({ purpose: 'made' }) }),
      stubs: latest({ print: entry({ purpose: 'print', group: 'stubs', file: 'Pay stubs (12 people)' }) }),
    })).toEqual([
      'Checks file #2 (12 checks) made Dec 30, 6:44 AM by Dana Cruz. Print window not opened yet.',
      'Pay stubs (12 people): print window opened Dec 30, 6:44 AM by Dana Cruz.',
    ]);
  });

  it('only says an older file was opened: it may have been printed', () => {
    const opened = entry({ purpose: null });
    expect(lines({ checks: latest({ opened, unsure: true }) })).toEqual(['Checks file #2 (12 checks) opened Dec 30, 6:44 AM by Dana Cruz.']);
    expect(lines({ checks: latest({ made: entry({ purpose: 'made' }), opened, unsure: true }) })).toEqual([
      'Checks file #2 (12 checks) made Dec 30, 6:44 AM by Dana Cruz. File opened 6:44 AM.',
    ]);
  });

  it('says when nothing was printed or saved, and only when that is known', () => {
    expect(lines({})).toEqual(['Nothing printed or saved yet.']);
    expect(lines({ entries: [entry({ group: 'reports' })] })).toEqual(['No checks or pay stubs printed or saved yet.']);
    expect(lines({ unmatched_older_files: true })).toEqual([
      'No checks or pay stubs are recorded here. Some older files couldn’t be matched to a pay run, so they aren’t listed.',
    ]);
    expect(lines({ unmatched_older_files: true, voided_run_file: true })).toEqual([
      'No checks are recorded here. The checks file made for the voided pay run isn’t for this one.',
    ]);
    expect(lines({ voided_run_file: true })).toEqual([
      'No checks printed or saved for this pay run yet. The checks file made for the voided pay run isn’t for this one.',
    ]);
  });

  it('never says a file was printed', () => {
    const all = (['print', 'save', 'view', 'made', null] as const).flatMap((purpose) => lines({ checks: latest({ opened: entry({ purpose }) }) }));
    expect(all.join(' ')).not.toMatch(/\bprinted\b/i);
  });

  it('adds the year once it isn’t this year', () => {
    expect(historyTime('2025-12-29T20:44:00Z', NOW)).toBe('Dec 30, 2025, 6:44 AM');
  });
});

describe('PrintHistory', () => {
  beforeEach(() => { get.mockReset(); });
  afterEach(cleanup);

  it('lists what happened on request, with "File opened" for older entries and the client named', async () => {
    get.mockResolvedValue({ print_history: history({
      checks: latest({ opened: entry({ purpose: null }), unsure: true }),
      entries: [entry({ purpose: 'print' }), entry({ purpose: null }), entry({ group: 'stubs', file: 'Pay stub for Avery Monroe', purpose: null, by_client: true, who: 'Casey Client' })],
    }) });
    render(<PrintHistory payPeriodId={8} companyId={1} />);

    fireEvent.click(await screen.findByText('Print history'));

    const rows = within(screen.getByRole('list', { name: 'Print history' })).getAllByRole('listitem').map((row) => row.textContent);
    expect(rows[0]).toContain('Print window opened');
    expect(rows[1]).toContain('File opened');
    expect(rows[2]).toContain('Casey Client (client)');
    expect(get).toHaveBeenCalledExactlyOnceWith(8, 1);
  });

  it('says under the list when older files were left out', async () => {
    get.mockResolvedValue({ print_history: history({ entries: [entry()], checks: latest({ saved: entry() }), unmatched_older_files: true }) });
    render(<PrintHistory payPeriodId={8} companyId={1} />);

    expect(await screen.findByText('Some older files couldn’t be matched to a pay run, so they aren’t listed.')).toBeTruthy();
  });

  it('loads again after a file is opened, saved or printed', async () => {
    get.mockResolvedValue({ print_history: history() });
    render(<PrintHistory payPeriodId={8} companyId={1} />);
    expect(await screen.findByText('Nothing printed or saved yet.')).toBeTruthy();
    expect(screen.queryByText('Print history')).toBeNull();

    get.mockResolvedValue({ print_history: history({ entries: [entry()], checks: latest({ saved: entry() }) }) });
    await act(async () => { rememberFile(new Blob(['%PDF']), async () => undefined); });

    expect(await screen.findByText(/Checks file #2 \(12 checks\) saved/)).toBeTruthy();
  });

  it('never shows one pay run’s history on another', async () => {
    get.mockResolvedValueOnce({ print_history: history({ checks: latest({ saved: entry() }) }) }).mockReturnValue(new Promise(() => {}));
    const view = render(<PrintHistory payPeriodId={8} companyId={1} />);
    await screen.findByText(/saved/);

    view.rerender(<PrintHistory payPeriodId={9} companyId={1} />);

    expect(screen.queryByText(/saved/)).toBeNull();
  });

  it('says printing still works when the history doesn’t load, and can try again', async () => {
    get.mockRejectedValueOnce(new Error('offline')).mockResolvedValue({ print_history: history() });
    render(<PrintHistory payPeriodId={8} companyId={1} />);
    expect(await screen.findByText('The print history didn’t load. Printing still works.')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));

    expect(await screen.findByText('Nothing printed or saved yet.')).toBeTruthy();
  });
});
