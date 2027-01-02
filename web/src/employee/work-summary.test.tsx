// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { EmployeeApiError, createEmployeeApi, type EmployeeApi } from './api';
import { EmployeeSessionContext, type EmployeeSessionValue } from './contexts';
import { TimeOnlySummary, WorkSummaryScreen } from './work-summary';
import { parseWorkSummary } from './work-summary-contracts';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

const amount = (minutes: number) => ({ minutes, hours: (minutes / 60).toFixed(2) });
const byStatus = (approved: number, pending: number) => ({
  approved: amount(approved), pending: amount(pending), needs_correction: amount(0), denied: amount(0),
});

const CURRENT = { key: '2026-11-30..2026-12-13', start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026',
  source: 'pay_run', source_label: 'Pay period', current: true };
const PREVIOUS = { key: '2026-11-16..2026-11-29', start_date: '2026-11-16', end_date: '2026-11-29', label: 'Nov 16 – Nov 29, 2026',
  source: 'pay_run', source_label: 'Pay period', current: false };

function summaryPayload(period = CURRENT) {
  return {
    worker: { name: 'Ana Cruz', kind: 'employee' },
    company: { name: 'Harbor Summary Demo', demo: true },
    period,
    periods: [CURRENT, PREVIOUS],
    statuses: [
      { key: 'approved', label: 'Approved' }, { key: 'pending', label: 'Pending review' },
      { key: 'needs_correction', label: 'Needs correction' }, { key: 'denied', label: 'Denied' },
    ],
    sources: [{ key: 'clock', label: 'Clock sessions' }, { key: 'day_log', label: 'Log my day' }],
    clients: [
      {
        name: 'Alpha Co', internal: false, unassigned: false, ...amount(210), by_status: byStatus(120, 90),
        categories: [{
          name: 'Bookkeeping', unassigned: false, ...amount(210), by_status: byStatus(120, 90),
          tasks: [
            { name: 'Bank reconciliation', unassigned: false, adjustment: false, ...amount(120), by_status: byStatus(120, 0) },
            { name: 'No task', unassigned: true, adjustment: false, ...amount(90), by_status: byStatus(0, 90) },
          ],
        }],
      },
      {
        name: 'Internal – Cornerstone', internal: true, unassigned: false, ...amount(165), by_status: byStatus(0, 165),
        categories: [{
          name: 'Meetings with Dafne', unassigned: false, ...amount(165), by_status: byStatus(0, 165),
          tasks: [{ name: 'No task', unassigned: true, adjustment: false, ...amount(165), by_status: byStatus(0, 165) }],
        }],
      },
    ],
    totals: { ...amount(375), by_status: byStatus(120, 255), by_source: { clock: amount(300), day_log: amount(75) } },
    notes: ['Only approved time has been reviewed. Pending, needs-correction and denied time is not approved.'],
    generated_at: '2026-12-08T09:00:00+10:00',
  };
}

function makeSession(api: EmployeeApi, reportError = vi.fn()): EmployeeSessionValue {
  return {
    api,
    state: {
      status: 'ready',
      link: { id: '1', companyName: 'Harbor Summary Demo', subdomainSlug: 'harbor', demo: true, status: 'active', formerAccessUntil: null, latestPayDate: null },
      links: [],
      info: {
        firstName: 'Ana', status: 'active', formerAccessUntil: null, nextPayday: null, w2Delivery: null, demo: true,
        features: { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: true, withholding: false, w4Drafts: false, phoneClock: true },
      },
    },
    isFormer: false,
    isViewOnly: false,
    readOnly: false,
    memory: new Map<string, unknown>(),
    retry: vi.fn(),
    chooseLink: vi.fn(),
    reportError,
  } as EmployeeSessionValue;
}

function Address(): null {
  const location = useLocation();
  document.body.dataset.address = `${location.pathname}${location.search}`;
  return null;
}

function renderScreen(api: EmployeeApi, path = '/clock/summary', reportError = vi.fn()) {
  return render(
    <EmployeeSessionContext.Provider value={makeSession(api, reportError)}>
      <MemoryRouter initialEntries={[path]}>
        <Address />
        <Routes><Route path="/clock/summary" element={<WorkSummaryScreen />} /></Routes>
      </MemoryRouter>
    </EmployeeSessionContext.Provider>,
  );
}

function makeApi(extra: Partial<EmployeeApi> = {}): EmployeeApi {
  return {
    workSummary: vi.fn(async (_linkId: string, period: string | null) => parseWorkSummary(summaryPayload(period === PREVIOUS.key ? PREVIOUS : CURRENT))),
    workSummaryFile: vi.fn().mockResolvedValue(new Blob(['csv'], { type: 'text/csv' })),
    ...extra,
  } as unknown as EmployeeApi;
}

describe('WorkSummaryScreen', () => {
  it('shows the pay period hours by client, category and task with the totals by status', async () => {
    renderScreen(makeApi());

    expect(await screen.findByRole('heading', { level: 1, name: 'My hours' })).toBeTruthy();
    expect(await screen.findByText('6.25')).toBeTruthy();
    expect(screen.getByText(/hours · 6 h 15 min/)).toBeTruthy();
    expect((screen.getByLabelText('Pay period') as HTMLSelectElement).value).toBe(CURRENT.key);
    expect(within(screen.getByLabelText('Pay period')).getAllByRole('option').map((option) => option.textContent)).toEqual([
      'Nov 30 – Dec 13, 2026 (current)', 'Nov 16 – Nov 29, 2026',
    ]);

    const clients = screen.getByRole('list', { name: 'Hours by client' });
    expect(within(clients).getByText('Alpha Co')).toBeTruthy();
    expect(within(clients).getByText('Internal')).toBeTruthy();
    const tasks = screen.getByRole('list', { name: 'Alpha Co, Bookkeeping' });
    expect(within(tasks).getAllByRole('listitem').map((item) => item.textContent)).toEqual([
      'Bank reconciliation2.00 h2.00 Approved',
      'No task1.50 h1.50 Waiting for approval',
    ]);
    const breakdown = screen.getByRole('region', { name: 'Total' });
    expect(within(breakdown).getByText('Approved').nextSibling?.textContent).toBe('2.00 h');
    expect(within(breakdown).getByText('Waiting for approval').nextSibling?.textContent).toBe('4.25 h');
    expect(within(breakdown).getByText('Log my day').nextSibling?.textContent).toBe('1.25 h');
    expect(screen.getByText(/Only approved time has been reviewed/)).toBeTruthy();
    expect(document.body.innerHTML).not.toMatch(/\p{Extended_Pictographic}/u);
  });

  it('shows only the statuses with hours, and a way back to last period when this one has none', async () => {
    renderScreen(makeApi());
    const total = await screen.findByRole('region', { name: 'Total' });
    expect(within(total).queryByText('Denied')).toBeNull();
    expect(within(total).queryByText('Needs correction')).toBeNull();
    cleanup();

    const empty = { ...summaryPayload(), clients: [], totals: { ...amount(0), by_status: byStatus(0, 0), by_source: { clock: amount(0), day_log: amount(0) } } };
    const workSummary = vi.fn(async (_linkId: string, period: string | null) => parseWorkSummary(period === PREVIOUS.key ? summaryPayload(PREVIOUS) : empty));
    renderScreen(makeApi({ workSummary } as unknown as Partial<EmployeeApi>));
    expect(await screen.findByText('No hours yet for Nov 30 – Dec 13, 2026.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Download/ })).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'See Nov 16 – Nov 29, 2026' }));
    expect(await screen.findByText('6.25')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Download PDF' })).toBeTruthy();
  });

  it('keeps the chosen period in the address and loads it', async () => {
    const api = makeApi();
    renderScreen(api);
    await screen.findByText('6.25');

    await userEvent.selectOptions(screen.getByLabelText('Pay period'), PREVIOUS.key);
    await waitFor(() => expect(api.workSummary).toHaveBeenLastCalledWith('1', PREVIOUS.key, expect.anything()));
    expect(document.body.dataset.address).toBe(`/clock/summary?period=${encodeURIComponent(PREVIOUS.key)}`);
    await waitFor(() => expect((screen.getByLabelText('Pay period') as HTMLSelectElement).value).toBe(PREVIOUS.key));
  });

  it('falls back to the current period when the address names one the API refuses', async () => {
    const workSummary = vi.fn(async (_linkId: string, period: string | null) => {
      if (period) throw new EmployeeApiError('invalid', 422);
      return parseWorkSummary(summaryPayload());
    });
    renderScreen(makeApi({ workSummary } as Partial<EmployeeApi>), '/clock/summary?period=1999-01-01..1999-01-14');

    expect(await screen.findByText('6.25')).toBeTruthy();
    expect(workSummary.mock.calls.map(([, period]) => period)).toEqual(['1999-01-01..1999-01-14', null]);
    await waitFor(() => expect(document.body.dataset.address).toBe('/clock/summary'));
  });

  it('downloads the CSV and PDF for the shown period without moving the buttons', async () => {
    const saved: string[] = [];
    vi.stubGlobal('URL', Object.assign(URL, { createObjectURL: vi.fn(() => 'blob:summary'), revokeObjectURL: vi.fn() }));
    vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(function (this: HTMLAnchorElement) { saved.push(this.download); });
    let finish: (blob: Blob) => void = () => {};
    const workSummaryFile = vi.fn((_linkId: string, _period: string, format: string) => (format === 'csv'
      ? new Promise<Blob>((resolve) => { finish = resolve; })
      : Promise.resolve(new Blob(['%PDF'], { type: 'application/pdf' }))));
    renderScreen(makeApi({ workSummaryFile } as Partial<EmployeeApi>));
    await screen.findByText('6.25');

    const csv = screen.getByRole('button', { name: 'Download CSV' });
    await userEvent.click(csv);
    expect(csv.textContent).toBe('Download CSV');
    expect(csv.getAttribute('aria-busy')).toBe('true');
    expect((screen.getByRole('button', { name: 'Download PDF' }) as HTMLButtonElement).disabled).toBe(true);
    finish(new Blob(['csv'], { type: 'text/csv' }));
    await waitFor(() => expect(saved).toEqual(['work-summary-2026-11-30-to-2026-12-13.csv']));

    await userEvent.click(screen.getByRole('button', { name: 'Download PDF' }));
    await waitFor(() => expect(saved).toEqual(['work-summary-2026-11-30-to-2026-12-13.csv', 'work-summary-2026-11-30-to-2026-12-13.pdf']));
    expect(workSummaryFile.mock.calls.map(([, period, format]) => [period, format])).toEqual([[CURRENT.key, 'csv'], [CURRENT.key, 'pdf']]);
  });

  it('shows a download problem in its reserved space and hands a session failure to the app', async () => {
    const reportError = vi.fn();
    const workSummaryFile = vi.fn()
      .mockRejectedValueOnce(new EmployeeApiError('network'))
      .mockRejectedValueOnce(new EmployeeApiError('resource_not_found', 404))
      .mockRejectedValueOnce(new EmployeeApiError('invalid', 422))
      .mockRejectedValueOnce(new EmployeeApiError('not_found', 404));
    renderScreen(makeApi({ workSummaryFile } as Partial<EmployeeApi>), '/clock/summary', reportError);
    await screen.findByText('6.25');

    await userEvent.click(screen.getByRole('button', { name: 'Download PDF' }));
    expect((await screen.findByRole('alert')).textContent).toBe("We couldn't reach the server. Try the download again.");
    expect(screen.getByRole('alert').closest('.emp-summary-feedback')).toBeTruthy();

    await userEvent.click(screen.getByRole('button', { name: 'Download PDF' }));
    expect((await screen.findByRole('alert')).textContent).toBe("This summary isn't available anymore.");

    await userEvent.click(screen.getByRole('button', { name: 'Download PDF' }));
    expect((await screen.findByRole('alert')).textContent).toBe('This period list is out of date. Reload to refresh the period list.');

    await userEvent.click(screen.getByRole('button', { name: 'Download PDF' }));
    await waitFor(() => expect(reportError).toHaveBeenCalledWith(expect.objectContaining({ kind: 'not_found' })));
  });
});

describe('TimeOnlySummary', () => {
  it('reads the contributor summary and files with the grant header, never an employee link', async () => {
    const calls: Array<{ url: string; headers: Record<string, string> }> = [];
    vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input, init) => {
      calls.push({ url: String(input), headers: (init?.headers ?? {}) as Record<string, string> });
      const payload = {
        ...summaryPayload(),
        worker: { name: 'Owner', kind: 'time_only' },
        statuses: [{ key: 'submitted', label: 'Submitted' }],
        sources: [{ key: 'time_only', label: 'Time for costing' }],
        clients: [{
          name: 'Unassigned', internal: false, unassigned: true, ...amount(75), by_status: { submitted: amount(75) },
          categories: [{ name: 'Uncategorized', unassigned: true, ...amount(75), by_status: { submitted: amount(75) },
            tasks: [{ name: 'No task', unassigned: true, adjustment: false, ...amount(75), by_status: { submitted: amount(75) } }] }],
        }],
        totals: { ...amount(75), by_status: { submitted: amount(75) }, by_source: { time_only: amount(75) } },
      };
      return Response.json(payload);
    }));
    const api = createEmployeeApi({ baseUrl: 'http://localhost/api/v1', getToken: async () => 'token', isOnline: () => true });
    render(<MemoryRouter><TimeOnlySummary api={api} grantId="71" refreshKey={0} /></MemoryRouter>);

    expect(await screen.findByText('1.25')).toBeTruthy();
    expect(screen.getByRole('list', { name: 'Hours by client' }).textContent).toContain('Unassigned');
    expect(calls[0].url).toMatch(/\/employee\/time_only\/summary$/);
    expect(calls[0].headers).toMatchObject({ 'X-Time-Only-Grant-Id': '71' });
    expect(calls[0].headers).not.toHaveProperty('X-Employee-Link-Id');

    await userEvent.selectOptions(screen.getByLabelText('Pay period'), PREVIOUS.key);
    await waitFor(() => expect(calls.at(-1)?.url).toContain(`/employee/time_only/summary?period=${encodeURIComponent(PREVIOUS.key)}`));
  });
});

describe('TimeOnlySummary revalidation', () => {
  it('keeps the shown summary in place while a saved entry refreshes it', async () => {
    let finish: (value: ReturnType<typeof parseWorkSummary>) => void = () => {};
    const timeOnlySummary = vi.fn()
      .mockResolvedValueOnce(parseWorkSummary(summaryPayload()))
      .mockImplementationOnce(() => new Promise((resolve) => { finish = resolve; }));
    const api = { timeOnlySummary } as unknown as EmployeeApi;
    const view = render(<MemoryRouter><TimeOnlySummary api={api} grantId="71" refreshKey={0} /></MemoryRouter>);
    expect(await screen.findByText('6.25')).toBeTruthy();

    view.rerender(<MemoryRouter><TimeOnlySummary api={api} grantId="71" refreshKey={1} /></MemoryRouter>);
    await waitFor(() => expect(timeOnlySummary).toHaveBeenCalledTimes(2));
    expect(screen.getByText('6.25')).toBeTruthy();
    expect(screen.queryByText('Loading your hours')).toBeNull();
    finish(parseWorkSummary(summaryPayload()));
    expect(await screen.findByText('6.25')).toBeTruthy();
  });
});

describe('TimeOnlySummary refusals', () => {
  it('keeps a refused summary inside its card so time entry keeps working', async () => {
    const timeOnlySummary = vi.fn().mockRejectedValue(new EmployeeApiError('not_found', 404));
    render(<MemoryRouter><TimeOnlySummary api={{ timeOnlySummary } as unknown as EmployeeApi} grantId="71" refreshKey={0} /></MemoryRouter>);

    expect((await screen.findByRole('alert')).textContent).toContain("Your hours can't be shown right now.");
    timeOnlySummary.mockResolvedValueOnce(parseWorkSummary(summaryPayload()));
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('6.25')).toBeTruthy();
  });
});

describe('parseWorkSummary', () => {
  it('refuses a payload with a missing status amount or malformed hours', () => {
    const payload = summaryPayload();
    expect(parseWorkSummary(payload)).not.toBeNull();
    expect(parseWorkSummary({ ...payload, totals: { ...payload.totals, hours: '6.3' } })).toBeNull();
    const partial: Partial<typeof payload.totals.by_status> = { ...payload.totals.by_status };
    delete partial.denied;
    expect(parseWorkSummary({ ...payload, totals: { ...payload.totals, by_status: partial } })).toBeNull();
    expect(parseWorkSummary({ ...payload, worker: { name: 'Ana', kind: 'staff' } })).toBeNull();
  });
});
