// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { NextPayPeriodReadiness } from './NextPayPeriodReadiness';
import { cutoffBadge, notifyPayPeriodReadinessChanged, readinessDetail } from '@/lib/pay-period-readiness';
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
  start_date: '2026-11-16',
  end_date: '2026-11-30',
  pay_date: '2026-12-15',
  cutoff_at: '2026-12-07T17:00:00+10:00',
  warn_from: '2026-12-02T17:00:00+10:00',
  lead_days: 5,
  pay_period_id: null,
  dates_provisional: false,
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
    expect(screen.getByText('No pay run yet. Create it and publish its cutoff to AIRE time tracking by Dec 7, 5:00 PM ChST.')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Create pay run' }));
    expect(onNavigate).toHaveBeenCalledWith(expect.objectContaining({ company_id: 7 }), '/companies/7/pay-runs?new_regular=2026-11-16_2026-11-30_2026-12-15');
  });

  it.each([
    ['delivered', 'success', 'AIRE time tracking confirmed the cutoff for Nov 16 – 30, 2026.'],
    ['pending', 'info', 'Cutoff sent to AIRE time tracking for Nov 16 – 30, 2026. Waiting for AIRE time tracking to confirm it.'],
    ['failed', 'error', "AIRE time tracking didn't accept the cutoff for Nov 16 – 30, 2026. Open the pay run to see why and send it again."],
  ] as const)('publishes in one click and reports a %s delivery honestly', async (delivery, tone, message) => {
    mocks.readiness
      .mockResolvedValueOnce({ data: [alert({ state: 'needs_publication', pay_period_id: 41, can_publish: true })], meta: { lead_days: 5 } })
      .mockResolvedValueOnce({ data: delivery === 'delivered' ? [] : [alert({ state: delivery === 'pending' ? 'publication_pending' : 'publication_failed', pay_period_id: 41 })], meta: { lead_days: 5 } });
    mocks.publish.mockResolvedValue({ created: true, aire_payroll_calendar: { publication: { delivery_status: delivery } } });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    expect(await screen.findByText("The pay run exists, but its cutoff isn't published to AIRE time tracking yet. Publish it by Dec 7, 5:00 PM ChST.")).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Publish cutoff' }));

    await waitFor(() => expect(mocks.publish).toHaveBeenCalledWith(41, 7));
    expect(mocks.notify).toHaveBeenCalledWith({ tone, message });
    await waitFor(() => expect(mocks.readiness).toHaveBeenCalledTimes(2));
    if (delivery === 'delivered') await waitFor(() => expect(screen.queryByRole('heading')).toBeNull());
    else expect(screen.queryByRole('button', { name: 'Publish cutoff' })).toBeNull();
  });

  it('shows a cutoff waiting for AIRE and one AIRE refused, each pointing to the pay run', async () => {
    mocks.readiness.mockResolvedValue({
      data: [
        alert({ key: 'a', state: 'publication_failed', pay_period_id: 41, publication_error: "The pay date does not match AIRE's payroll calendar" }),
        alert({ key: 'b', state: 'publication_pending', pay_period_id: 42 }),
      ],
      meta: { lead_days: 5 },
    });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    expect(await screen.findByText("AIRE time tracking didn't accept the cutoff: The pay date does not match AIRE's payroll calendar Open the pay run, fix the problem and send it again by Dec 7, 5:00 PM ChST.")).toBeTruthy();
    expect(screen.getByText(/hasn't confirmed it yet\. If it isn't confirmed soon, open the pay run to check the connection and retry/)).toBeTruthy();
    expect(screen.getAllByRole('button', { name: 'Open pay run' })).toHaveLength(2);
    expect(screen.queryByRole('button', { name: 'Publish cutoff' })).toBeNull();
  });

  it('labels estimated dates and a pay schedule that needs checking', async () => {
    mocks.readiness.mockResolvedValue({
      data: [alert({ dates_provisional: true, schedule_blocker: 'The previous regular payday must use the fixed scheduled date.' })],
      meta: { lead_days: 5 },
    });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    expect(await screen.findByText('No pay run yet. Create it and publish its cutoff to AIRE time tracking by Dec 7, 5:00 PM ChST (estimated from the pay schedule).')).toBeTruthy();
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

  it('says plainly when the cutoff was missed and names the recovery', async () => {
    mocks.readiness.mockResolvedValue({ data: [alert({ state: 'cutoff_missed', pay_period_id: 41 })], meta: { lead_days: 5 } });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    expect(await screen.findByText('Cutoff missed')).toBeTruthy();
    expect(screen.getByText("The cutoff passed on Dec 7, 5:00 PM ChST before AIRE time tracking confirmed this period, so Payroll can't publish it now. In AIRE time tracking, use “Lock without a published period”. Then open the pay run and choose “Retrieve Finalized Batch”.")).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Open pay run' })).toBeTruthy();
  });

  it('uses native timekeeping wording when Payroll tracks time itself', async () => {
    mocks.readiness.mockResolvedValue({
      data: [alert({ source_kind: 'native_timekeeping', source_name: 'Timekeeping' }), alert({ key: 'b', source_kind: 'native_timekeeping', source_name: 'Timekeeping', state: 'cutoff_missed' })],
      meta: { lead_days: 5 },
    });
    render(<NextPayPeriodReadiness companyId={7} onNavigate={vi.fn()} />);

    expect(await screen.findByRole('heading', { name: '2 pay periods not ready' })).toBeTruthy();
    expect(screen.getByText('No pay run yet. Create it by Dec 7, 5:00 PM ChST.')).toBeTruthy();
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
  it('counts down to the cutoff', () => {
    const cutoff = new Date('2026-12-07T17:00:00+10:00').getTime();
    expect(cutoffBadge(alert(), cutoff - 3 * 60 * 60 * 1000)).toBe('Cutoff in 3 hours');
    expect(cutoffBadge(alert(), cutoff - 49 * 60 * 60 * 1000)).toBe('Cutoff in 2 days');
    expect(cutoffBadge(alert({ state: 'cutoff_missed' }))).toBe('Cutoff missed');
  });

  it('never names AIRE or promises cutoff enforcement for native timekeeping', () => {
    for (const state of ['needs_pay_run', 'cutoff_missed'] as const) {
      expect(readinessDetail(alert({ state, source_kind: 'native_timekeeping', source_name: 'Timekeeping' }))).not.toMatch(/AIRE|remind workers|enforce/);
    }
  });
});
