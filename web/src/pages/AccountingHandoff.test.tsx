// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { AccountingHandoffMetrics, AccountingHandoffSummaryResponse } from '@/services/accounting-handoff';
import { ApiError } from '@/services/api';
import { AccountingHandoff } from './AccountingHandoff';

const apiMocks = vi.hoisted(() => ({
  summary: vi.fn(),
  availability: vi.fn(),
  log: vi.fn(),
  remove: vi.fn(),
}));

vi.mock('@/services/accounting-handoff', () => ({
  accountingHandoffApi: apiMocks,
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: 11, activeOrganizationId: 1 }),
}));

vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, actions }: { title: string; actions?: React.ReactNode }) => (
    <header>
      <h1>{title}</h1>
      {actions}
    </header>
  ),
}));

function LocationSearchProbe() {
  const location = useLocation();
  return <output data-testid="location-search">{location.search}</output>;
}

const liveMetrics: AccountingHandoffMetrics = {
  runs_logged: 7,
  median_minutes: 25,
  mean_minutes: 27.1,
  total_minutes: 190,
  total_hours: 3.17,
  total_errors: 3,
  runs_with_errors: 2,
  error_rate: 0.2857,
  errors_per_run: 0.43,
};

function buildResponse(overrides: Partial<AccountingHandoffSummaryResponse> = {}, canLog = true): AccountingHandoffSummaryResponse {
  return {
    summary: { live: liveMetrics, demo: null, demo_runs_logged: 2 },
    by_client: [
      { company_id: 11, company_name: 'Harbor Lane Bakery', demo: false, runs_logged: 3, median_minutes: 20, mean_minutes: 23.3,
        total_minutes: 70, total_hours: 1.17, total_errors: 2, runs_with_errors: 1, error_rate: 0.3333, errors_per_run: 0.67 },
      { company_id: 12, company_name: 'Tidepool Hardware', demo: false, runs_logged: 4, median_minutes: 27.5, mean_minutes: 30,
        total_minutes: 120, total_hours: 2, total_errors: 1, runs_with_errors: 1, error_rate: 0.25, errors_per_run: 0.25 },
    ],
    sessions: [
      { id: 501, company_id: 11, company_name: 'Harbor Lane Bakery', demo: false,
        pay_period: { id: 81, start_date: '2026-11-01', end_date: '2026-11-15', pay_date: '2026-11-20', cycle: 'regular' },
        target_system: 'quickbooks', target_system_label: 'QuickBooks', minutes_spent: 40, error_count: 2,
        error_notes: 'Two memo lines keyed to the wrong class', recorded_by_name: null, recorded_at: '2026-12-01T02:30:00Z' },
    ],
    meta: {
      companies: [
        { id: 11, name: 'Harbor Lane Bakery', demo: false, can_log: canLog, has_measurements: true },
        { id: 12, name: 'Tidepool Hardware', demo: false, can_log: canLog, has_measurements: true },
        { id: 30, name: 'Coral Demo Co', demo: true, can_log: canLog, has_measurements: true },
      ],
      active_company: {
        id: 11, name: 'Harbor Lane Bakery', demo: false, can_log: canLog,
        pay_periods: canLog ? [{ id: 81, start_date: '2026-11-01', end_date: '2026-11-15', pay_date: '2026-11-20', cycle: 'regular' }] : [],
      },
      filters: { company_id: null, target_system: null, include_demo: false },
      target_systems: [{ value: 'quickbooks', label: 'QuickBooks' }, { value: 'other', label: 'Other accounting system' }],
      recent_limit: 50,
      as_of_chst: '2026-12-07',
      timezone: 'Pacific/Guam',
    },
    ...overrides,
  };
}

function renderPage(initialEntry = '/reports/accounting-handoff') {
  return render(
    <MemoryRouter initialEntries={[initialEntry]}>
      <AccountingHandoff />
      <LocationSearchProbe />
    </MemoryRouter>,
  );
}

beforeEach(() => {
  apiMocks.summary.mockResolvedValue(buildResponse());
  apiMocks.log.mockResolvedValue({ data: { id: 900, company_id: 11 } });
  apiMocks.remove.mockResolvedValue(undefined);
});

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
  vi.restoreAllMocks();
});

describe('AccountingHandoff', () => {
  it('shows live firm metrics, the by-client breakdown and recent sessions', async () => {
    renderPage();

    expect(await screen.findByTestId('live-runs')).toHaveProperty('textContent', '7');
    expect(screen.getByTestId('live-median').textContent).toBe('25');
    expect(screen.getByTestId('live-mean').textContent).toBe('27.1');
    expect(screen.getByTestId('live-hours').textContent).toBe('3.17');
    expect(screen.getByTestId('live-error-rate').textContent).toBe('28.6%');
    expect(screen.getByTestId('live-errors-detail').textContent).toContain('2 of 7 runs had at least one error · 3 errors caught in total');
    expect(screen.getByTestId('hidden-demo-runs').textContent).toContain('2 demo sessions are not shown');

    const table = within(screen.getByTestId('by-client-table'));
    const tidepool = table.getByText('Tidepool Hardware').closest('tr') as HTMLElement;
    expect(within(tidepool).getByText('27.5')).toBeTruthy();
    expect(within(tidepool).getByText('2.00')).toBeTruthy();
    expect(within(tidepool).getByText('25%')).toBeTruthy();

    const session = screen.getByTestId('session-row');
    expect(session.textContent).toContain('Nov 1 – Nov 15, 2026 · paid Nov 20 · QuickBooks');
    expect(session.textContent).toContain('40 min · 2 errors');
    expect(session.textContent).toContain('Former staff member');
    expect(session.textContent).toContain('ChST');
    expect(apiMocks.summary).toHaveBeenCalledWith(
      expect.objectContaining({ include_demo: false, active_company_id: 11 }),
      expect.anything(),
    );
  });

  it('labels demo totals and demo sessions with a Demo badge when demo clients are shown', async () => {
    apiMocks.summary.mockResolvedValue(buildResponse({
      summary: { live: liveMetrics, demo: { ...liveMetrics, runs_logged: 2, median_minutes: 150, mean_minutes: 150, total_hours: 5 }, demo_runs_logged: 2 },
      sessions: [{ ...buildResponse().sessions[0], id: 777, company_id: 30, company_name: 'Coral Demo Co', demo: true }],
    }));
    renderPage('/reports/accounting-handoff?demo=1');

    expect(await screen.findByRole('heading', { name: 'Demo totals' })).toBeTruthy();
    expect(screen.getByTestId('demo-runs').textContent).toBe('2');
    expect(screen.getByTestId('demo-median').textContent).toBe('150');
    expect(screen.getByTestId('live-runs').textContent).toBe('7');
    expect(within(screen.getByTestId('session-row')).getByText('Demo')).toBeTruthy();
    expect(screen.queryByTestId('hidden-demo-runs')).toBeNull();
    expect(apiMocks.summary).toHaveBeenCalledWith(expect.objectContaining({ include_demo: true }), expect.anything());
  });

  it('keeps the demo toggle in the URL', async () => {
    renderPage();
    await screen.findByTestId('live-runs');

    fireEvent.click(screen.getByLabelText('Show demo clients'));

    await waitFor(() => expect(screen.getByTestId('location-search').textContent).toBe('?demo=1'));
    await waitFor(() => expect(apiMocks.summary).toHaveBeenLastCalledWith(expect.objectContaining({ include_demo: true }), expect.anything()));
  });

  it('logs a session against a committed payroll and refreshes the summary', async () => {
    renderPage();
    await screen.findByTestId('live-runs');

    fireEvent.change(screen.getByLabelText('Committed payroll (optional)'), { target: { value: '81' } });
    fireEvent.change(screen.getByLabelText('Minutes spent'), { target: { value: '45' } });
    fireEvent.change(screen.getByLabelText('Errors caught'), { target: { value: '1' } });
    fireEvent.change(screen.getByLabelText('Error notes (optional)'), { target: { value: ' Wrong class ' } });
    fireEvent.click(screen.getByRole('button', { name: 'Log session' }));

    await waitFor(() => expect(apiMocks.log).toHaveBeenCalledWith({
      company_id: 11,
      pay_period_id: 81,
      target_system: 'quickbooks',
      minutes_spent: 45,
      error_count: 1,
      error_notes: 'Wrong class',
    }));
    expect((await screen.findByTestId('log-feedback')).textContent).toContain('Session logged.');
    await waitFor(() => expect(apiMocks.summary).toHaveBeenCalledTimes(2));
    expect((screen.getByLabelText('Minutes spent') as HTMLInputElement).value).toBe('');
  });

  it('shows inline errors for zero minutes and negative errors without calling the server', async () => {
    renderPage();
    await screen.findByTestId('live-runs');
    const submit = screen.getByRole('button', { name: 'Log session' });

    fireEvent.change(screen.getByLabelText('Minutes spent'), { target: { value: '0' } });
    fireEvent.change(screen.getByLabelText('Errors caught'), { target: { value: '-1' } });
    fireEvent.click(submit);

    expect(await screen.findByText('Enter the minutes spent as a whole number above 0.')).toBeTruthy();
    expect(screen.getByText('Enter the number of errors as a whole number, 0 or more.')).toBeTruthy();
    expect(screen.getByLabelText('Minutes spent').getAttribute('aria-invalid')).toBe('true');
    expect(apiMocks.log).not.toHaveBeenCalled();
    // Error text renders into space reserved up front (UI-07).
    expect(document.getElementById('log-minutes-error')?.className).toContain('min-h-8');
    expect(document.getElementById('log-errors-error')?.className).toContain('min-h-8');
  });

  it('shows the server reason when logging is refused', async () => {
    apiMocks.log.mockRejectedValue(new ApiError('Register import across tax years is turned off for this client.', 422));
    renderPage();
    await screen.findByTestId('live-runs');

    fireEvent.change(screen.getByLabelText('Minutes spent'), { target: { value: '30' } });
    fireEvent.click(screen.getByRole('button', { name: 'Log session' }));

    await waitFor(() => expect(screen.getByTestId('log-feedback').textContent).toContain('turned off for this client'));
  });

  it('stays read-only when Register import is off everywhere', async () => {
    apiMocks.summary.mockResolvedValue(buildResponse({}, false));
    renderPage();

    expect(await screen.findByText(/Logging is off for every client you can reach/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Log session' })).toBeNull();
    expect(screen.getByTestId('session-row').textContent).toContain('Harbor Lane Bakery');
    expect(screen.queryByRole('button', { name: /Remove/ })).toBeNull();
    expect(screen.getByTestId('live-runs').textContent).toBe('7');
  });

  it('removes a session after confirmation', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    renderPage();
    await screen.findByTestId('live-runs');

    fireEvent.click(screen.getByRole('button', { name: 'Remove 40-minute session for Harbor Lane Bakery' }));

    await waitFor(() => expect(apiMocks.remove).toHaveBeenCalledWith(501));
    await waitFor(() => expect(apiMocks.summary).toHaveBeenCalledTimes(2));
    expect(screen.getByTestId('remove-feedback').textContent).toBe('Session removed.');
    expect(screen.getByTestId('log-feedback').textContent).toBe('');
  });

  it('shows a remove failure beside the sessions list', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    apiMocks.remove.mockRejectedValue(new ApiError('Register import across tax years is turned off for this client.', 422));
    renderPage();
    await screen.findByTestId('live-runs');

    fireEvent.click(screen.getByRole('button', { name: 'Remove 40-minute session for Harbor Lane Bakery' }));

    await waitFor(() => expect(screen.getByTestId('remove-feedback').textContent).toContain('turned off for this client'));
    expect(screen.getByTestId('remove-feedback').className).toContain('min-h-5');
  });

  it('J3.2: logging a demo session turns on demo clients so the session and demo totals appear', async () => {
    renderPage();
    await screen.findByTestId('live-runs');
    expect((screen.getByLabelText('Show demo clients') as HTMLInputElement).checked).toBe(false);

    fireEvent.change(screen.getByLabelText('Client', { selector: '#log-client' }), { target: { value: '30' } });
    fireEvent.change(screen.getByLabelText('Minutes spent'), { target: { value: '35' } });
    fireEvent.click(screen.getByRole('button', { name: 'Log session' }));

    await waitFor(() => expect(apiMocks.log).toHaveBeenCalledWith(expect.objectContaining({ company_id: 30, minutes_spent: 35 })));
    await waitFor(() => expect(screen.getByTestId('location-search').textContent).toBe('?demo=1'));
    expect(screen.getByTestId('log-feedback').textContent).toContain('Demo clients are now shown');
    await waitFor(() => expect(apiMocks.summary).toHaveBeenLastCalledWith(
      expect.objectContaining({ include_demo: true, active_company_id: 30 }),
      expect.anything(),
    ));
    expect((screen.getByLabelText('Show demo clients') as HTMLInputElement).checked).toBe(true);
  });

  it('says so when the current filters hide the session just logged', async () => {
    renderPage('/reports/accounting-handoff?client=12');
    await screen.findByTestId('live-runs');

    fireEvent.change(screen.getByLabelText('Minutes spent'), { target: { value: '20' } });
    fireEvent.click(screen.getByRole('button', { name: 'Log session' }));

    await waitFor(() => expect(screen.getByTestId('log-feedback').textContent).toContain('The current filters hide it'));
    expect(screen.getByTestId('location-search').textContent).toBe('?client=12');
  });

  it('shows the demo checkbox as on, and locked, while a demo client is selected', async () => {
    renderPage('/reports/accounting-handoff?client=30');
    await screen.findByTestId('live-runs');

    const checkbox = screen.getByLabelText(/Show demo clients/) as HTMLInputElement;
    expect(checkbox.checked).toBe(true);
    expect(checkbox.disabled).toBe(true);
    expect(screen.getByText('On while a demo client is selected')).toBeTruthy();
  });

  it('offers to clear a client filter the person can no longer see', async () => {
    apiMocks.summary.mockImplementation((filters: { company_id?: number | null }) => (
      filters.company_id ? Promise.reject(new ApiError('Company not found', 404)) : Promise.resolve(buildResponse())
    ));
    renderPage('/reports/accounting-handoff?client=999&system=other');

    expect(await screen.findByText(/This filter no longer matches a client you can see/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Log session' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Clear filters' }));

    await waitFor(() => expect(screen.getByTestId('location-search').textContent).toBe(''));
    expect(await screen.findByTestId('live-runs')).toBeTruthy();
    expect(screen.queryByText(/This filter no longer matches/)).toBeNull();
  });

  it('shows only a loading state until the server authorizes the log (AUTH-06)', async () => {
    let resolveSummary: (value: AccountingHandoffSummaryResponse) => void = () => {};
    apiMocks.summary.mockReturnValue(new Promise(resolve => { resolveSummary = resolve; }));
    renderPage();

    expect(screen.getByText('Loading the re-keying log…')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Log session' })).toBeNull();
    expect(screen.queryByLabelText('Show demo clients')).toBeNull();
    expect(screen.queryByRole('heading', { name: 'By client' })).toBeNull();
    expect(screen.queryByRole('heading', { name: 'Recent sessions' })).toBeNull();

    resolveSummary(buildResponse());
    expect(await screen.findByRole('button', { name: 'Log session' })).toBeTruthy();
    expect(screen.queryByText('Loading the re-keying log…')).toBeNull();
  });

  it('explains a missing permission instead of showing an empty log', async () => {
    apiMocks.summary.mockRejectedValue(new ApiError('Payroll operations access required', 403));
    renderPage();

    expect(await screen.findByText(/You do not have access to the re-keying log/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Log session' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull();
    expect(screen.queryByLabelText('Show demo clients')).toBeNull();
    expect(screen.queryByRole('heading', { name: 'Recent sessions' })).toBeNull();
  });
});
