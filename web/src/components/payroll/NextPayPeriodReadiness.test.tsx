// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { NextPayPeriodReadiness, READINESS_REFRESH_MS } from './NextPayPeriodReadiness';
import { cutoffBadge, notifyPayPeriodReadinessChanged, publishOutcome, readinessDetail } from '@/lib/pay-period-readiness';
import type { PayPeriodReadinessAlert } from '@/services/clientInbox';

const mocks = vi.hoisted(() => ({ readiness: vi.fn(), publish: vi.fn(), notify: vi.fn() }));
vi.mock('@/services/clientInbox', async original => ({ ...await original<object>(), clientInboxApi: { payPeriodReadiness: mocks.readiness } }));
vi.mock('@/services/api', async original => ({ ...await original<object>(), payPeriodsApi: { publishAireCalendar: mocks.publish } }));
vi.mock('@/components/ui/action-feedback', async original => ({ ...await original<object>(), useFeedback: () => ({ notify: mocks.notify, dismiss: vi.fn() }) }));

const alert = (overrides: Partial<PayPeriodReadinessAlert> = {}): PayPeriodReadinessAlert => ({
  key: '7:2026-11-16:2026-11-30',
  company_id: 7,
  company_name: 'Coral Reef Cleaning',
  source_kind: 'calendar_source',
  source_name: 'AIRE time tracking',
  state: 'needs_pay_run',
  publication_status: 'none',
  recovery: null,
  start_date: '2026-11-16',
  end_date: '2026-11-30',
  pay_date: '2026-12-15',
  cutoff_at: '2026-12-07T17:00:00+10:00',
  warn_from: '2026-12-02T17:00:00+10:00',
  lead_days: 5,
  pay_period_id: null,
  dates_provisional: false,
  create_blocked: false,
  create_prerequisite: null,
  schedule_blocker: null,
  publish_blocker: null,
  publication_error: null,
  connected_payroll_enabled: true,
  can_publish: false,
  ...overrides,
});

beforeEach(() => {
  vi.clearAllMocks();
});
afterEach(cleanup);

describe('NextPayPeriodReadiness', () => {
  it('renders nothing when every next pay period is ready', async () => {
    mocks.readiness.mockResolvedValue({ data: [], meta: { lead_days: 5 } });
    const { container } = render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);
    await waitFor(() => expect(mocks.readiness).toHaveBeenCalledWith({ company_id: 7 }));
    expect(container.innerHTML).toBe('');
  });

  it('asks for the pay run and opens the create dialog with the scheduled dates', async () => {
    mocks.readiness.mockResolvedValue({ data: [alert()], meta: { lead_days: 5 } });
    const onNavigate = vi.fn();
    render(<NextPayPeriodReadiness onNavigate={onNavigate} showCompany />);

    expect(await screen.findByRole('heading', { name: 'Next pay period not ready' })).toBeTruthy();
    expect(mocks.readiness).toHaveBeenCalledWith({});
    expect(screen.getByText(/Coral Reef Cleaning · Nov 16/)).toBeTruthy();
    expect(screen.getByText('No pay run yet. Create it and publish its cutoff to AIRE time tracking by Dec 7, 5:00 PM Guam time.')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Create pay run' }));
    expect(onNavigate).toHaveBeenCalledWith(expect.objectContaining({ company_id: 7 }), '/companies/7/pay-runs?new_regular=2026-11-16_2026-11-30_2026-12-15');
  });

  it.each([
    ['delivered', { delivery_status: 'delivered', last_response_status: 200 }, 'success', 'AIRE time tracking confirmed the cutoff for Nov 16 – 30, 2026.'],
    ['pending', { delivery_status: 'pending' }, 'info', "Cutoff sent to AIRE time tracking for Nov 16 – 30, 2026, but AIRE time tracking hasn't confirmed it yet. If it doesn't confirm soon, retry delivery from the pay run; if AIRE time tracking still doesn't confirm, contact Shimizu Technology before the cutoff."],
    ['retryable 503', { delivery_status: 'failed', last_response_status: 503, last_error: 'TimeTracking::Client::Error: Service Unavailable' }, 'info', "Cutoff sent to AIRE time tracking for Nov 16 – 30, 2026, but AIRE time tracking hasn't confirmed it yet. If it doesn't confirm soon, retry delivery from the pay run; if AIRE time tracking still doesn't confirm, contact Shimizu Technology before the cutoff."],
    ['refused 422', { delivery_status: 'failed', last_response_status: 422, last_error: "TimeTracking::Client::Error: AIRE time tracking: The pay date does not match AIRE's payroll calendar" }, 'error', "AIRE time tracking refused the cutoff for Nov 16 – 30, 2026: The pay date does not match AIRE's payroll calendar Open the pay run to fix it and send it again."],
  ] as const)('publishes in one click and reports a %s delivery honestly', async (label, publication, tone, message) => {
    mocks.readiness
      .mockResolvedValueOnce({ data: [alert({ state: 'needs_publication', pay_period_id: 41, can_publish: true })], meta: { lead_days: 5 } })
      .mockResolvedValueOnce({ data: label === 'delivered' ? [] : [alert({ state: label === 'refused 422' ? 'publication_failed' : 'publication_pending', pay_period_id: 41 })], meta: { lead_days: 5 } });
    mocks.publish.mockResolvedValue({ created: true, aire_payroll_calendar: { publication } });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    expect(await screen.findByText("The pay run exists, but its cutoff isn't published to AIRE time tracking yet. Publish it by Dec 7, 5:00 PM Guam time.")).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Publish cutoff' }));

    await waitFor(() => expect(mocks.publish).toHaveBeenCalledWith(41, 7));
    expect(mocks.notify).toHaveBeenCalledWith({ tone, message });
    await waitFor(() => expect(mocks.readiness).toHaveBeenCalledTimes(2));
    if (label === 'delivered') await waitFor(() => expect(screen.queryByRole('heading')).toBeNull());
    else expect(screen.queryByRole('button', { name: 'Publish cutoff' })).toBeNull();
  });

  it('shows a cutoff waiting for AIRE and one AIRE refused, each pointing to the pay run', async () => {
    mocks.readiness.mockResolvedValue({
      data: [
        alert({ key: 'a', state: 'publication_failed', pay_period_id: 41, publication_error: "The pay date does not match AIRE's payroll calendar" }),
        alert({ key: 'b', state: 'publication_pending', publication_status: 'pending', pay_period_id: 42 }),
      ],
      meta: { lead_days: 5 },
    });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    expect(await screen.findByText("AIRE time tracking didn't accept the cutoff. AIRE time tracking said: The pay date does not match AIRE's payroll calendar Open the pay run, fix the problem and send it again by Dec 7, 5:00 PM Guam time.")).toBeTruthy();
    expect(screen.getByText(/hasn't confirmed it yet\. Retry delivery from the pay run; if AIRE time tracking still doesn't confirm, contact Shimizu Technology before the cutoff/)).toBeTruthy();
    expect(screen.getAllByRole('button', { name: 'Open pay run' })).toHaveLength(2);
    expect(screen.queryByRole('button', { name: 'Publish cutoff' })).toBeNull();
  });

  it('labels estimated dates and a pay schedule that needs checking', async () => {
    mocks.readiness.mockResolvedValue({
      data: [alert({ dates_provisional: true, schedule_blocker: 'The previous regular payday must use the fixed scheduled date.' })],
      meta: { lead_days: 5 },
    });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    expect(await screen.findByText('No pay run yet. Create it and publish its cutoff to AIRE time tracking by Dec 7, 5:00 PM Guam time (estimated from the pay schedule).')).toBeTruthy();
    expect(screen.getByText(/Pay date Dec 15, 2026 \(from the pay schedule\)/)).toBeTruthy();
    expect(screen.getByText('Check the pay schedule: The previous regular payday must use the fixed scheduled date.')).toBeTruthy();
  });

  it('checks again when a pay run is created elsewhere on the page', async () => {
    mocks.readiness.mockResolvedValue({ data: [], meta: { lead_days: 5 } });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);
    await waitFor(() => expect(mocks.readiness).toHaveBeenCalledTimes(1));

    act(() => notifyPayPeriodReadinessChanged());
    await waitFor(() => expect(mocks.readiness).toHaveBeenCalledTimes(2));
  });

  it('links to the pay run instead of publishing when the user cannot publish or a fix is needed first', async () => {
    mocks.readiness.mockResolvedValue({
      data: [alert({ state: 'needs_publication', pay_period_id: 41, publish_blocker: 'Confirm the legal overtime workweek before publishing this period' })],
      meta: { lead_days: 5 },
    });
    const onNavigate = vi.fn();
    render(<NextPayPeriodReadiness companyId={7} onNavigate={onNavigate} />);

    expect(await screen.findByText('Fix this first: Confirm the legal overtime workweek before publishing this period')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Publish cutoff' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Open pay run' }));
    expect(onNavigate).toHaveBeenCalledWith(expect.anything(), '/companies/7/pay-runs/41/work');
  });

  it('gives the manual-lock recovery, with AIRE\'s reason, only when the period is known unpublished', async () => {
    mocks.readiness.mockResolvedValue({ data: [alert({
      state: 'cutoff_missed', pay_period_id: 41, publication_status: 'rejected', recovery: 'lock_without_published_period',
      publication_error: "The pay date does not match AIRE's payroll calendar",
    })], meta: { lead_days: 5 } });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    expect(await screen.findByText('Cutoff missed')).toBeTruthy();
    expect(screen.getByText("The cutoff passed on Dec 7, 5:00 PM Guam time before AIRE time tracking had this period, so Payroll can't publish it now. AIRE time tracking said: The pay date does not match AIRE's payroll calendar In AIRE time tracking, use “Lock without a published period”. Then open the pay run and choose “Retrieve Finalized Batch”.")).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Open pay run' })).toBeTruthy();
  });

  it('asks for a delivery retry first when AIRE may already have the cutoff', async () => {
    mocks.readiness.mockResolvedValue({ data: [alert({
      state: 'cutoff_missed', pay_period_id: 41, publication_status: 'unconfirmed', recovery: 'retry_delivery',
      publication_error: 'Net::ReadTimeout with #<TCPSocket:(closed)>',
    })], meta: { lead_days: 5 } });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    const detail = await screen.findByText(/hasn't confirmed it\. It may already have it\./);
    expect(detail.textContent).toContain('AIRE time tracking said: Net::ReadTimeout');
    expect(detail.textContent).toContain("Retry delivery from the pay run; if AIRE time tracking still doesn't confirm, contact Shimizu Technology.");
    expect(detail.textContent).not.toMatch(/Lock without a published period|Retrieve Finalized Batch/);
  });

  // Round 4 item 4: an unconfirmed delivery never gets manual-lock steps.
  it.each(['pending', 'unconfirmed'] as const)('keeps manual-lock steps out of a %s delivery before the cutoff', async (status) => {
    mocks.readiness.mockResolvedValue({ data: [alert({ state: 'publication_pending', publication_status: status, pay_period_id: 41 })], meta: { lead_days: 5 } });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    const detail = await screen.findByText(/Retry delivery from the pay run/);
    expect(detail.textContent).toContain("if AIRE time tracking still doesn't confirm, contact Shimizu Technology before the cutoff (Dec 7, 5:00 PM Guam time).");
    expect(detail.textContent).not.toMatch(/Lock without a published period/);
  });

  it('withdraws Create pay run as soon as the run is created, before the refresh returns', async () => {
    let resolveRefresh!: (value: unknown) => void;
    mocks.readiness
      .mockResolvedValueOnce({ data: [alert()], meta: { lead_days: 5 } })
      .mockImplementationOnce(() => new Promise(resolve => { resolveRefresh = resolve; }));
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);
    expect(await screen.findByRole('button', { name: 'Create pay run' })).toBeTruthy();

    act(() => notifyPayPeriodReadinessChanged({ companyId: 7, startDate: '2026-11-16', endDate: '2026-11-30' }));

    expect(screen.queryByRole('button', { name: 'Create pay run' })).toBeNull();
    expect((screen.getByRole('button', { name: 'Pay run created' }) as HTMLButtonElement).disabled).toBe(true);
    await act(async () => { resolveRefresh({ data: [alert({ state: 'needs_publication', pay_period_id: 41, can_publish: true })], meta: { lead_days: 5 } }); });
    expect(screen.getByRole('button', { name: 'Publish cutoff' })).toBeTruthy();
  });

  // Round 4 item 1: the marker yields to the server once a later refresh returns.
  it('offers Create again when a refresh after the create still finds no run (the draft was deleted)', async () => {
    mocks.readiness.mockResolvedValue({ data: [alert()], meta: { lead_days: 5 } });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);
    expect(await screen.findByRole('button', { name: 'Create pay run' })).toBeTruthy();

    act(() => notifyPayPeriodReadinessChanged({ companyId: 7, startDate: '2026-11-16', endDate: '2026-11-30' }));
    expect(screen.getByRole('button', { name: 'Pay run created' })).toBeTruthy();

    expect(await screen.findByRole('button', { name: 'Create pay run' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Pay run created' })).toBeNull();
  });

  it('offers Fix pay schedule instead of Create when the schedule can\'t set the payday', async () => {
    mocks.readiness.mockResolvedValue({ data: [alert({
      state: 'needs_schedule_fix', create_blocked: true, dates_provisional: true,
      schedule_blocker: "This pay schedule's payday exception ended on November 30, 2026, so it can't set this period's payday. Update the pay schedule, then create the pay run.",
    })], meta: { lead_days: 5 } });
    const onNavigate = vi.fn();
    render(<NextPayPeriodReadiness companyId={7} onNavigate={onNavigate} />);

    fireEvent.click(await screen.findByRole('button', { name: 'Fix pay schedule' }));
    expect(onNavigate).toHaveBeenCalledWith(expect.anything(), '/companies/7/pay-schedule-settings');
    expect(screen.queryByRole('button', { name: 'Create pay run' })).toBeNull();
  });

  // Round 4 item 6: the prerequisite comes with the alert from the server, so
  // Inbox and Client overview show it too.
  it('shows the server prerequisite in place of Create pay run', async () => {
    mocks.readiness.mockResolvedValue({ data: [alert({ create_prerequisite: {
      message: 'Turn on year-to-date for the recorded previous-provider history before creating this pay run.',
      link_label: 'Turn on YTD', path: '/companies/7/prior-provider-history',
    } })], meta: { lead_days: 5 } });
    const onNavigate = vi.fn();
    render(<NextPayPeriodReadiness showCompany onNavigate={onNavigate} />);

    fireEvent.click(await screen.findByRole('button', { name: 'Turn on YTD' }));
    expect(onNavigate).toHaveBeenCalledWith(expect.anything(), '/companies/7/prior-provider-history');
    expect(screen.queryByRole('button', { name: 'Create pay run' })).toBeNull();
  });

  it('checks again on an interval while visible, and on focus or return to the tab', async () => {
    vi.useFakeTimers();
    try {
      mocks.readiness.mockResolvedValue({ data: [], meta: { lead_days: 5 } });
      const { unmount } = render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);
      await act(async () => { await Promise.resolve(); });
      expect(mocks.readiness).toHaveBeenCalledTimes(1);

      await act(async () => { vi.advanceTimersByTime(READINESS_REFRESH_MS); });
      expect(mocks.readiness).toHaveBeenCalledTimes(2);

      Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'hidden' });
      await act(async () => { vi.advanceTimersByTime(READINESS_REFRESH_MS); });
      expect(mocks.readiness).toHaveBeenCalledTimes(2);

      Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' });
      act(() => { document.dispatchEvent(new Event('visibilitychange')); });
      act(() => { window.dispatchEvent(new Event('focus')); });
      expect(mocks.readiness).toHaveBeenCalledTimes(4);

      unmount();
      await act(async () => { vi.advanceTimersByTime(READINESS_REFRESH_MS * 3); });
      window.dispatchEvent(new Event('focus'));
      expect(mocks.readiness).toHaveBeenCalledTimes(4);
    } finally {
      vi.useRealTimers();
      Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' });
    }
  });

  it('uses native timekeeping wording when Payroll tracks time itself', async () => {
    mocks.readiness.mockResolvedValue({
      data: [alert({ source_kind: 'native_timekeeping', source_name: 'Timekeeping' }), alert({ key: 'b', source_kind: 'native_timekeeping', source_name: 'Timekeeping', state: 'cutoff_missed' })],
      meta: { lead_days: 5 },
    });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    expect(await screen.findByRole('heading', { name: '2 pay periods not ready' })).toBeTruthy();
    expect(screen.getByText('No pay run yet. Create it by Dec 7, 5:00 PM Guam time.')).toBeTruthy();
    expect(screen.queryByText(/remind workers|apply the cutoff/)).toBeNull();
    expect(screen.getByText(/with no pay run\. Create the pay run now and check that time for the period is reviewed/)).toBeTruthy();
  });

  it('offers a retry when the check fails', async () => {
    mocks.readiness.mockRejectedValueOnce(new Error('offline')).mockResolvedValueOnce({ data: [], meta: { lead_days: 5 } });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    fireEvent.click(await screen.findByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull());
    expect(mocks.readiness).toHaveBeenCalledTimes(2);
  });
});

describe('readiness copy', () => {
  it('tells a refusal from a delivery that may still arrive', () => {
    expect(publishOutcome('AIRE', 'Nov 16 – 30', { delivery_status: 'failed', last_response_status: 409, last_error: 'X::Error: AIRE: Conflict' }).tone).toBe('error');
    expect(publishOutcome('AIRE', 'Nov 16 – 30', { delivery_status: 'failed', last_response_status: null, last_error: 'Net::ReadTimeout' }).tone).toBe('info');
    expect(publishOutcome('AIRE', 'Nov 16 – 30', { delivery_status: 'failed', last_response_status: 502 }).message).not.toMatch(/refused/);
  });

  it('counts down to the cutoff and says missed once it has passed', () => {
    const cutoff = new Date('2026-12-07T17:00:00+10:00').getTime();
    expect(cutoffBadge(alert(), cutoff - 3 * 60 * 60 * 1000)).toBe('Cutoff in 3 hours');
    expect(cutoffBadge(alert(), cutoff - 10 * 60 * 1000)).toBe('Cutoff in 1 hour');
    expect(cutoffBadge(alert({ state: 'publication_pending' }), cutoff)).toBe('Cutoff missed');
    expect(cutoffBadge(alert(), cutoff + 60 * 1000)).toBe('Cutoff missed');
    expect(cutoffBadge(alert(), cutoff - 49 * 60 * 60 * 1000)).toBe('Cutoff in 2 days');
    expect(cutoffBadge(alert({ state: 'cutoff_missed' }))).toBe('Cutoff missed');
  });

  it('never names AIRE or promises cutoff enforcement for native timekeeping', () => {
    for (const state of ['needs_pay_run', 'cutoff_missed'] as const) {
      expect(readinessDetail(alert({ state, source_kind: 'native_timekeeping', source_name: 'Timekeeping' }))).not.toMatch(/AIRE|remind workers|enforce/);
    }
  });
});
