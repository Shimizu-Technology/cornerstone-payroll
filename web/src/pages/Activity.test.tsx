// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { Activity } from './Activity';
import type { ActivityOverviewResponse } from '@/services/activity';

const mocks = vi.hoisted(() => ({
  overview: vi.fn(),
}));

vi.mock('@/services/activity', () => ({
  activityApi: {
    overview: mocks.overview,
    deployReadinessEndpointUrl: () => 'https://api.example.test/api/v1/admin/activity/deploy_readiness',
  },
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompany: { id: 1, name: 'Acme Bakery', demo: false } }),
}));

function buildSampleResponse(overrides: Partial<ActivityOverviewResponse> = {}): ActivityOverviewResponse {
  return {
    deploy_readiness: {
      status: 'not_safe',
      safe_to_deploy: false,
      headline: 'Not yet',
      summary: 'Not yet: 2 people active in the last 15 minutes; Acme Bakery Nov 16–29 is calculated (not committed); 1 background job running.',
      checked_at: '2026-11-30T12:30:00Z',
      guam_time: '10:30 PM ChST',
      minutes_since_last_activity: 3,
      presence_coverage_known: true,
      queue_available: true,
      excluded_current_user: true,
      only_current_user_active: false,
      blocking_reasons: [
        '2 people active in the last 15 minutes',
        'Acme Bakery Nov 16–29 is calculated (not committed)',
        '1 background job running',
      ],
      advisory_reasons: [],
      quiet_signals: ['AIRE is in quiet hours'],
      aire: {
        connected: true,
        active_source_count: 1,
        in_quiet_hours: true,
        guam_hour: 22,
        quiet_window_label: '8:00 PM – 5:00 AM Guam (ChST)',
        active_window_label: '5:00 AM – 8:00 PM Guam (ChST)',
        last_synced_at: '2026-11-30T10:00:00Z',
        note: 'AIRE is in quiet hours (10:30 PM ChST; clock-ins are mostly 5:00 AM–8:00 PM Guam).',
      },
      counts: {
        active_users_5m: 1,
        active_users_15m: 2,
        active_users_60m: 3,
        other_active_users_15m: 2,
        open_pay_runs: 1,
        in_flight_pay_runs: 1,
        running_jobs: 1,
        queued_jobs: 0,
        blocked_jobs: 0,
        failed_jobs_24h: 0,
        active_check_prints: 0,
        pending_reviews: 1,
      },
    },
    online_now: {
      counts: { last_5m: 1, last_15m: 2, last_60m: 3, staff_15m: 1, client_15m: 1 },
      users: [
        {
          id: 1,
          name: 'Alex Rivera',
          role: 'accountant',
          role_group: 'staff',
          is_current_user: false,
          organization_name: 'Harbor Services',
          company_id: 10,
          company_name: 'Acme Bakery',
          area: 'pay_run_detail',
          area_label: 'Payroll run · Acme Bakery · Nov 16–29',
          pay_period_id: 55,
          last_active_at: '2026-11-30T12:27:00Z',
          seconds_ago: 180,
        },
        {
          id: 2,
          name: 'Sam Chen',
          role: 'client',
          role_group: 'client',
          is_current_user: false,
          organization_name: 'Harbor Services',
          company_id: 10,
          company_name: 'Acme Bakery',
          area: 'client_portal_home',
          area_label: 'Client portal home',
          pay_period_id: null,
          last_active_at: '2026-11-30T12:20:00Z',
          seconds_ago: 600,
        },
        {
          id: 3,
          name: 'Jordan Taylor',
          role: 'manager',
          role_group: 'staff',
          is_current_user: false,
          organization_name: 'Harbor Services',
          company_id: 11,
          company_name: 'Pacific Cafe',
          area: 'employees',
          area_label: 'Employees',
          pay_period_id: null,
          last_active_at: '2026-11-30T11:50:00Z',
          seconds_ago: 2400,
        },
      ],
    },
    work_in_progress: {
      pay_runs: [
        {
          id: 55,
          company_id: 10,
          company_name: 'Acme Bakery',
          period_label: 'Nov 16 – Nov 29, 2026',
          short_period_label: 'Nov 16–29',
          pay_date: '2026-12-04',
          status: 'calculated',
          cycle: 'regular',
          run_purpose: 'regular',
          last_touched_at: '2026-11-30T12:22:00Z',
          last_touched_by: 'Alex Rivera',
          recently_touched: true,
          blocks_deploy: true,
        },
      ],
      pending_reviews: [
        {
          id: 'submission-1',
          kind: 'portal_submission',
          kind_label: 'Payroll submission',
          company_id: 10,
          company_name: 'Acme Bakery',
          label: 'Nov 16 – Nov 29, 2026',
          status: 'submitted',
          status_label: 'Sent to Cornerstone',
          updated_at: '2026-11-30T12:10:00Z',
          by_name: 'Sam Chen',
          href: '/companies/10/payroll-submissions/1',
        },
      ],
      background_jobs: {
        available: true,
        worker_online: true,
        running_count: 1,
        queued_count: 0,
        blocked_count: 0,
        failed_24h_count: 0,
        jobs: [
          {
            id: 901,
            class_name: 'CheckPrintGenerationJob',
            queue_name: 'default',
            state: 'running',
            at: '2026-11-30T12:29:00Z',
          },
        ],
      },
      mid_flight_tasks: [],
      counts: {
        open_pay_runs: 1,
        in_flight_pay_runs: 1,
        pending_reviews: 1,
        active_check_prints: 0,
        mid_flight_tasks: 0,
      },
    },
    analytics: {
      days: 30,
      daily_active_users: [
        { date: '2026-11-28', label: 'Nov 28', staff: 1, client: 1, total: 2 },
        { date: '2026-11-29', label: 'Nov 29', staff: 2, client: 1, total: 3 },
        { date: '2026-11-30', label: 'Nov 30', staff: 3, client: 2, total: 5 },
      ],
      summary: {
        unique_staff: 4,
        unique_clients: 2,
        avg_daily_active: 3.3,
        peak_day: { date: '2026-11-30', label: 'Nov 30', total: 5 },
      },
      top_areas: [
        { area: 'pay_run_detail', label: 'Payroll run', visits: 18, unique_users: 3, staff_users: 3, client_users: 0 },
        { area: 'client_portal_home', label: 'Client portal home', visits: 9, unique_users: 2, staff_users: 0, client_users: 2 },
      ],
    },
    meta: {
      scope: 'platform',
      organization_name: 'All organizations',
      generated_at: '2026-11-30T12:30:00Z',
      guam_time: '10:30 PM ChST',
      windows_minutes: [5, 15, 60],
      analytics_days: 30,
    },
    ...overrides,
  };
}

describe('Activity page', () => {
  beforeEach(() => {
    mocks.overview.mockReset();
    vi.spyOn(Date, 'now').mockReturnValue(Date.parse('2026-11-30T12:30:00Z'));
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  it('renders deploy verdict, online users with window/role filters, work in progress, and usage analytics for super_admin', async () => {
    mocks.overview.mockResolvedValue(buildSampleResponse());

    const { container } = render(
      <MemoryRouter>
        <Activity />
      </MemoryRouter>
    );

    await waitFor(() => {
      expect(screen.getByText(/Safe to deploy\? — Not yet/)).toBeTruthy();
    });

    // Verdict reasons & AIRE quiet hours
    expect(screen.getByText('Hold deploy')).toBeTruthy();
    expect(screen.getByText('10:30 PM ChST')).toBeTruthy();
    expect(screen.getByText(/AIRE is in quiet hours/)).toBeTruthy();

    // Default 15m window shows Alex Rivera (3m) and Sam Chen (10m), not Jordan Taylor (40m)
    expect(screen.getAllByText('Alex Rivera').length).toBeGreaterThan(0);
    expect(screen.getAllByText('Sam Chen').length).toBeGreaterThan(0);
    expect(screen.queryByText('Jordan Taylor')).toBeNull();
    expect(screen.getAllByText('Payroll run · Acme Bakery · Nov 16–29').length).toBeGreaterThan(0);

    // Switch to 60m window -> Jordan Taylor appears
    fireEvent.click(screen.getByRole('button', { name: /60m/i }));
    expect(screen.getAllByText('Jordan Taylor').length).toBeGreaterThan(0);

    // Filter to Clients -> only Sam Chen
    fireEvent.click(screen.getByRole('button', { name: 'Clients' }));
    expect(screen.queryByText('Jordan Taylor')).toBeNull();
    expect(screen.getAllByText('Sam Chen').length).toBeGreaterThan(0);

    // Work in progress & jobs
    expect(screen.getByText('CheckPrintGenerationJob')).toBeTruthy();
    expect(screen.getByText('Sent to Cornerstone')).toBeTruthy();

    // Chart accessibility: no focusable bars inside SVG, single focusable group with arrow-key navigation
    expect(container.querySelector('svg[role="img"]')).toBeNull();
    expect(container.querySelectorAll('svg [tabindex]').length).toBe(0);

    const chartGroup = screen.getByRole('group', { name: /Daily active staff and client users/i });
    expect(chartGroup.getAttribute('tabindex')).toBe('0');
    expect(screen.getByText('Nov 30 (2026-11-30)')).toBeTruthy();

    fireEvent.keyDown(chartGroup, { key: 'ArrowLeft' });
    expect(screen.getByText('Nov 29 (2026-11-29)')).toBeTruthy();

    fireEvent.keyDown(chartGroup, { key: 'Home' });
    expect(screen.getByText('Nov 28 (2026-11-28)')).toBeTruthy();

    fireEvent.keyDown(chartGroup, { key: 'End' });
    expect(screen.getByText('Nov 30 (2026-11-30)')).toBeTruthy();

    // Touch-friendly day stepper button also navigates days
    fireEvent.click(screen.getByRole('button', { name: 'Previous day' }));
    expect(screen.getByText('Nov 29 (2026-11-29)')).toBeTruthy();

    // Toggle 30-day usage from Chart to Table
    fireEvent.click(screen.getByRole('button', { name: 'Table' }));
    expect(screen.getByText('(2026-11-30)')).toBeTruthy();
  });

  it('hides the deploy verdict banner and platform jobs for org_admin scope', async () => {
    const base = buildSampleResponse();
    mocks.overview.mockResolvedValue(
      buildSampleResponse({
        deploy_readiness: null,
        work_in_progress: {
          ...base.work_in_progress,
          background_jobs: null,
        },
        meta: {
          ...base.meta,
          scope: 'organization',
          organization_name: 'Harbor Services',
        },
      })
    );

    render(
      <MemoryRouter>
        <Activity />
      </MemoryRouter>
    );

    await waitFor(() => {
      expect(screen.getByText("Who's online now")).toBeTruthy();
    });

    expect(screen.queryByText(/Safe to deploy\?/)).toBeNull();
    expect(screen.queryByText(/deploy_readiness/)).toBeNull();
    expect(screen.queryByText('Background jobs')).toBeNull();
    expect(screen.queryByText('CheckPrintGenerationJob')).toBeNull();
    expect(screen.getByRole('heading', { name: 'Mid-flight tasks' })).toBeTruthy();
    expect(screen.getAllByText('Alex Rivera').length).toBeGreaterThan(0);
    expect(screen.getByText('Uncommitted pay runs')).toBeTruthy();
    expect(screen.getByText('Active users per day')).toBeTruthy();
  });

  it('replaces a stale green safe banner with an unavailable grey status announced via aria-live when refresh fails', async () => {
    const base = buildSampleResponse();
    const safeResponse = buildSampleResponse({
      deploy_readiness: {
        ...base.deploy_readiness!,
        status: 'safe',
        safe_to_deploy: true,
        headline: 'Looks quiet',
        summary: 'Looks quiet: no one active for 35 minutes, no runs mid-calculation, no jobs running.',
        checked_at: '2026-11-30T12:30:00Z',
        blocking_reasons: [],
        advisory_reasons: [],
        quiet_signals: ['no one active for 35 minutes', 'no runs mid-calculation', 'no jobs running'],
      },
      online_now: { counts: { last_5m: 0, last_15m: 0, last_60m: 0, staff_15m: 0, client_15m: 0 }, users: [] },
      work_in_progress: {
        pay_runs: [],
        pending_reviews: [],
        background_jobs: { available: true, worker_online: true, running_count: 0, queued_count: 0, blocked_count: 0, failed_24h_count: 0, jobs: [] },
        mid_flight_tasks: [],
        counts: { open_pay_runs: 0, in_flight_pay_runs: 0, pending_reviews: 0, active_check_prints: 0, mid_flight_tasks: 0 },
      },
    });

    mocks.overview.mockResolvedValueOnce(safeResponse).mockRejectedValueOnce(new Error('Network timeout'));

    render(
      <MemoryRouter>
        <Activity />
      </MemoryRouter>
    );

    await waitFor(() => {
      expect(screen.getByText(/Safe to deploy\? — Looks quiet/)).toBeTruthy();
    });
    expect(screen.getByText('Safe window')).toBeTruthy();

    // Trigger refresh -> fails -> old green safe banner must be replaced by grey stale state.
    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));

    await waitFor(() => {
      expect(screen.getByText(/Safe to deploy\? — Unavailable/)).toBeTruthy();
    });
    expect(screen.queryByText('Safe window')).toBeNull();
    expect(screen.queryByText(/Looks quiet/)).toBeNull();
    expect(screen.getByText('Stale')).toBeTruthy();
    expect(screen.getByText(/Couldn't refresh, last checked 22:30/)).toBeTruthy();

    const liveSection = screen.getByRole('status');
    expect(liveSection.getAttribute('aria-live')).toBe('assertive');
  });

  it('expires a safe verdict 60 seconds after receipt with auto-refresh off and recovers after retry', async () => {
    vi.useFakeTimers({ toFake: ['performance', 'setTimeout', 'clearTimeout', 'setInterval', 'clearInterval'] });

    const base = buildSampleResponse();
    const safeReadiness = { ...base.deploy_readiness!, status: 'safe' as const, headline: 'Looks quiet', safe_to_deploy: true };
    mocks.overview
      .mockResolvedValueOnce({ ...base, deploy_readiness: safeReadiness })
      .mockResolvedValueOnce({ ...base, deploy_readiness: { ...safeReadiness, checked_at: '2026-11-30T12:30:30Z' } });

    await act(async () => {
      render(<MemoryRouter><Activity /></MemoryRouter>);
    });
    fireEvent.click(screen.getByRole('button', { name: 'Auto-refresh on' }));
    expect(screen.getByText('Safe window')).toBeTruthy();

    act(() => {
      vi.advanceTimersByTime(59_999);
    });
    expect(screen.getByText('Safe window')).toBeTruthy();

    act(() => {
      vi.advanceTimersByTime(1);
    });
    expect(screen.queryByText('Safe window')).toBeNull();
    expect(screen.getByText('Stale')).toBeTruthy();
    expect(screen.getByText(/Verdict expired, last checked 22:30/)).toBeTruthy();
    expect(mocks.overview).toHaveBeenCalledTimes(1);

    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Retry check' }));
    });
    expect(screen.getByText('Safe window')).toBeTruthy();
    expect(screen.queryByText('Stale')).toBeNull();
  });

  it('shows fresh verdicts after load and retry when the client clock is one minute ahead', async () => {
    vi.mocked(Date.now).mockReturnValue(Date.parse('2026-11-30T12:31:00Z'));
    const response = buildSampleResponse();
    mocks.overview.mockResolvedValueOnce(response)
      .mockRejectedValueOnce(new Error('Network timeout'))
      .mockResolvedValueOnce(response);

    await act(async () => {
      render(<MemoryRouter><Activity /></MemoryRouter>);
    });
    expect(screen.getByText('Hold deploy')).toBeTruthy();

    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    });
    expect(screen.getByText('Stale')).toBeTruthy();

    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Retry check' }));
    });
    expect(screen.getByText('Hold deploy')).toBeTruthy();
    expect(screen.queryByText('Stale')).toBeNull();
  });

  it('coalesces overlapping timer and visibilitychange refreshes while a request is in flight', async () => {
    vi.useFakeTimers({ toFake: ['performance', 'setTimeout', 'clearTimeout', 'setInterval', 'clearInterval'] });

    const base = buildSampleResponse();
    let resolvePending!: (value: ActivityOverviewResponse) => void;
    const pendingRefresh = new Promise<ActivityOverviewResponse>((resolve) => {
      resolvePending = resolve;
    });

    mocks.overview.mockResolvedValueOnce(base).mockReturnValueOnce(pendingRefresh);

    await act(async () => {
      render(<MemoryRouter><Activity /></MemoryRouter>);
    });
    expect(screen.getByText(/Safe to deploy\? — Not yet/)).toBeTruthy();
    expect(mocks.overview).toHaveBeenCalledTimes(1);

    // 30s auto-refresh starts request #2 (still in flight).
    act(() => {
      vi.mocked(Date.now).mockReturnValue(Date.parse('2026-11-30T12:30:30Z'));
      vi.advanceTimersByTime(30_000);
    });
    expect(mocks.overview).toHaveBeenCalledTimes(2);
    expect(screen.queryByText('Stale')).toBeNull();

    // Overlapping visibilitychange and another 30s tick must coalesce instead of starting new requests.
    act(() => {
      document.dispatchEvent(new Event('visibilitychange'));
      vi.advanceTimersByTime(30_000);
    });
    expect(mocks.overview).toHaveBeenCalledTimes(2);
    expect(screen.getByText('Stale')).toBeTruthy();

    await act(async () => {
      resolvePending(base);
      await pendingRefresh;
    });
    expect(screen.queryByText('Stale')).toBeNull();
  });

  it('keeps the banner stale when an older safe response arrives after a newer refresh failure', async () => {
    vi.useFakeTimers({ toFake: ['setInterval', 'clearInterval'] });

    const base = buildSampleResponse();
    const safeResponse = buildSampleResponse({
      deploy_readiness: {
        ...base.deploy_readiness!,
        status: 'safe',
        safe_to_deploy: true,
        headline: 'Looks quiet',
        summary: 'Looks quiet: no one active for 35 minutes, no runs mid-calculation, no jobs running.',
        checked_at: '2026-11-30T12:30:00Z',
        blocking_reasons: [],
        advisory_reasons: [],
        quiet_signals: ['no one active for 35 minutes', 'no runs mid-calculation', 'no jobs running'],
      },
      online_now: { counts: { last_5m: 0, last_15m: 0, last_60m: 0, staff_15m: 0, client_15m: 0 }, users: [] },
      work_in_progress: {
        pay_runs: [],
        pending_reviews: [],
        background_jobs: { available: true, worker_online: true, running_count: 0, queued_count: 0, blocked_count: 0, failed_24h_count: 0, jobs: [] },
        mid_flight_tasks: [],
        counts: { open_pay_runs: 0, in_flight_pay_runs: 0, pending_reviews: 0, active_check_prints: 0, mid_flight_tasks: 0 },
      },
    });

    let resolveOlder!: (value: ActivityOverviewResponse) => void;
    const olderRequest = new Promise<ActivityOverviewResponse>((resolve) => {
      resolveOlder = resolve;
    });

    let rejectNewer!: (reason?: unknown) => void;
    const newerRequest = new Promise<ActivityOverviewResponse>((_resolve, reject) => {
      rejectNewer = reject;
    });

    mocks.overview
      .mockResolvedValueOnce(safeResponse)
      .mockReturnValueOnce(olderRequest)
      .mockReturnValueOnce(newerRequest);

    render(
      <MemoryRouter>
        <Activity />
      </MemoryRouter>
    );

    await waitFor(() => {
      expect(screen.getByText(/Safe to deploy\? — Looks quiet/)).toBeTruthy();
    });

    // Older background refresh starts and stays in flight.
    act(() => {
      vi.advanceTimersByTime(30_000);
    });
    expect(mocks.overview).toHaveBeenCalledTimes(2);

    // Newer manual refresh starts, superseding the older request.
    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    expect(mocks.overview).toHaveBeenCalledTimes(3);

    // Newer request fails -> banner becomes stale.
    await act(async () => {
      rejectNewer(new Error('Network timeout'));
      await newerRequest.catch(() => {});
    });

    await waitFor(() => {
      expect(screen.getByText(/Safe to deploy\? — Unavailable/)).toBeTruthy();
    });
    expect(screen.getByText('Stale')).toBeTruthy();
    expect(screen.queryByText('Safe window')).toBeNull();

    // Older request resolves safe AFTER the newer failure -> must be ignored; banner stays stale.
    await act(async () => {
      resolveOlder(safeResponse);
      await olderRequest;
    });

    expect(screen.getByText(/Safe to deploy\? — Unavailable/)).toBeTruthy();
    expect(screen.getByText('Stale')).toBeTruthy();
    expect(screen.queryByText('Safe window')).toBeNull();
    expect(screen.queryByText(/Looks quiet/)).toBeNull();
  });

  it('surfaces dormant run summary even when blocking reasons exist and lists extra dormant runs for cleanup', async () => {
    const base = buildSampleResponse();
    mocks.overview.mockResolvedValue({
      ...base,
      deploy_readiness: {
        ...base.deploy_readiness!,
        pay_run_activity: {
          active_window_minutes: 120,
          draft_window_minutes: 30,
          blocking_count: 1,
          blocking_company_count: 1,
          newest_blocking_activity_at: '2026-11-30T12:22:00Z',
          dormant_count: 2,
          dormant_company_count: 2,
          newest_dormant_activity_at: '2026-11-20T12:00:00Z',
        },
      },
      work_in_progress: {
        ...base.work_in_progress,
        dormant_pay_runs: [
          {
            id: 901,
            company_id: 22,
            company_name: 'Harbor Grill',
            period_label: 'Sep 1 – Sep 14, 2026',
            short_period_label: 'Sep 1–14',
            pay_date: '2026-09-18',
            status: 'calculated',
            cycle: 'regular',
            run_purpose: 'regular',
            last_touched_at: '2026-09-15T12:00:00Z',
            last_touched_by: null,
            recently_touched: false,
            blocks_deploy: false,
          },
        ],
        counts: {
          ...base.work_in_progress.counts,
          dormant_pay_runs: 2,
        },
      },
    });

    render(
      <MemoryRouter>
        <Activity />
      </MemoryRouter>
    );

    await waitFor(() => {
      expect(screen.getByText(/Ignored as dormant: 2 open runs across 2 companies/)).toBeTruthy();
    });
    expect(screen.getByText('Dormant open runs (ignored for deploy)')).toBeTruthy();
    expect(screen.getByText('Harbor Grill')).toBeTruthy();
  });

  it('shows an error alert when the initial overview request fails', async () => {
    mocks.overview.mockRejectedValue(new Error('Admin access required'));

    render(
      <MemoryRouter>
        <Activity />
      </MemoryRouter>
    );

    await waitFor(() => {
      expect(screen.getByRole('alert')).toBeTruthy();
    });
    expect(screen.getByText('Admin access required')).toBeTruthy();
  });
});
