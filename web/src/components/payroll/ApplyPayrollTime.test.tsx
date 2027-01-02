// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { ApplyPayrollTime } from './ApplyPayrollTime';
import { NativeHoursWorksheetPreview } from './NativeHoursWorksheetPreview';
import { ApiError } from '@/services/api';
import { nativeTimePayApi, type NativeTimePayAvailability } from '@/services/native-time-pay';
import { nativeHoursPreviewApi } from '@/services/native-hours-preview';
import { PAYROLL_SOURCE_FRESHNESS_EVENT } from '@/lib/payroll-source-freshness-event';

vi.mock('@/services/native-time-pay', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/native-time-pay')>()),
  nativeTimePayApi: { getAvailability: vi.fn(), apply: vi.fn() },
}));

vi.mock('@/services/native-hours-preview', () => ({
  nativeHoursPreviewApi: { getPreview: vi.fn(), generatePreview: vi.fn() },
}));

const DIGEST = 'abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890';
const EMOJI = /\p{Extended_Pictographic}/u;

const enabled: NativeTimePayAvailability = {
  enabled: true,
  reason: null,
  message: null,
  authorization: { id: 3, starts_on: '2026-12-06', ends_on: null },
  latest_application: null,
};

const application = {
  id: 9,
  manifest_digest: DIGEST,
  source_digest: 'f'.repeat(64),
  employee_count: 1,
  day_count: 5,
  applied_at: '2026-12-20T00:30:00Z',
  applied_by_name: 'Rosa Admin',
  lines: [{ employee_id: 10, employee_name: 'Ana Cruz', outcome: 'applied' as const, regular_hours: '40.0', overtime_hours: '2.5', day_count: 5 }],
};

function renderPanel(overrides: Partial<Parameters<typeof ApplyPayrollTime>[0]> = {}) {
  return render(
    <ApplyPayrollTime payPeriodId={42} manifestDigest={DIGEST} pendingDayCount={0} heldDayCount={0} {...overrides} />
  );
}

describe('ApplyPayrollTime', () => {
  beforeEach(() => {
    vi.mocked(nativeTimePayApi.getAvailability).mockResolvedValue(enabled);
  });

  afterEach(() => {
    cleanup();
    vi.clearAllMocks();
  });

  it('uses the standard touch target for Apply Payroll time', async () => {
    renderPanel();
    const button = await screen.findByRole('button', { name: 'Apply Payroll time' });
    expect(button.classList.contains('min-h-11')).toBe(true);
    expect(button.classList.contains('sm:pointer-coarse:min-h-11')).toBe(true);
  });

  it('applies the reviewed manifest once, shows the evidence and refreshes the run', async () => {
    const onApplied = vi.fn();
    const freshness = vi.fn();
    window.addEventListener(PAYROLL_SOURCE_FRESHNESS_EVENT, freshness);
    vi.mocked(nativeTimePayApi.apply).mockResolvedValue({
      replayed: false,
      application,
      native_time_pay: { ...enabled, latest_application: application },
    });
    renderPanel({ onApplied });

    expect(await screen.findByText(/authorized to pay from Dec 6, 2026/)).toBeTruthy();
    expect(screen.getByTestId('apply-payroll-time-feedback')).toBeTruthy();
    const button = screen.getByRole('button', { name: 'Apply Payroll time' });
    await waitFor(() => expect((button as HTMLButtonElement).disabled).toBe(false));

    fireEvent.click(button);
    fireEvent.click(button);

    expect(await screen.findByText(/Payroll time applied for 1 worker \(5 days\)/)).toBeTruthy();
    expect(nativeTimePayApi.apply).toHaveBeenCalledTimes(1);
    expect(vi.mocked(nativeTimePayApi.apply).mock.calls[0][0]).toBe(42);
    expect(vi.mocked(nativeTimePayApi.apply).mock.calls[0][1]).toBe(DIGEST);
    expect(vi.mocked(nativeTimePayApi.apply).mock.calls[0][2]).toMatch(/^payroll-time-/);
    expect(onApplied).toHaveBeenCalledTimes(1);
    expect(freshness).toHaveBeenCalledTimes(1);
    expect(screen.getByRole('button', { name: 'Apply Payroll time' })).toBeTruthy();
    const evidence = screen.getByTestId('payroll-time-evidence');
    expect(evidence.textContent).toContain('abcdef123456');
    expect(evidence.textContent).toContain('Ana Cruz');
    expect(evidence.textContent).toContain('40.00h regular · 2.50h OT');
    expect(EMOJI.test(document.body.textContent ?? '')).toBe(false);
    window.removeEventListener(PAYROLL_SOURCE_FRESHNESS_EVENT, freshness);
  });

  it('explains a stale review and each blocker in plain English', async () => {
    vi.mocked(nativeTimePayApi.apply)
      .mockRejectedValueOnce(new ApiError('Payroll time changed since you reviewed it. Refresh the preview and review it again.', 409,
        undefined, { code: 'stale_manifest' }))
      .mockRejectedValueOnce(new ApiError('Payroll time was not applied. Fix this item first, then apply again.', 422,
        { blockers: [{ employee_id: 10, employee_name: 'Ana Cruz', code: 'unreviewed_time', message: 'Ana Cruz has time that is not approved yet (Dec 8).' }] },
        { code: 'apply_blocked', details: { blockers: [{ employee_id: 10, employee_name: 'Ana Cruz', code: 'unreviewed_time', message: 'Ana Cruz has time that is not approved yet (Dec 8).' }] } }));
    renderPanel();
    const button = await screen.findByRole('button', { name: 'Apply Payroll time' });
    await waitFor(() => expect((button as HTMLButtonElement).disabled).toBe(false));

    fireEvent.click(button);
    expect(await screen.findByText(/changed since you reviewed it/)).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Apply Payroll time' }));
    expect(await screen.findByText('Ana Cruz has time that is not approved yet (Dec 8).')).toBeTruthy();
  });

  it('reports busy from the apply until the reload after it has finished', async () => {
    const calls: string[] = [];
    let finishReload: () => void = () => {};
    const onApplied = vi.fn(() => new Promise<void>((resolve) => {
      calls.push('reload started');
      finishReload = () => { calls.push('reload finished'); resolve(); };
    }));
    const onApplyingChange = vi.fn((applying: boolean) => { calls.push(applying ? 'busy' : 'idle'); });
    vi.mocked(nativeTimePayApi.apply).mockResolvedValue({
      replayed: false, application, native_time_pay: { ...enabled, latest_application: application },
    });
    renderPanel({ onApplied, onApplyingChange });
    const button = await screen.findByRole('button', { name: 'Apply Payroll time' });
    await waitFor(() => expect((button as HTMLButtonElement).disabled).toBe(false));

    fireEvent.click(button);
    await waitFor(() => expect(onApplied).toHaveBeenCalledTimes(1));
    expect(calls).toEqual([ 'busy', 'reload started' ]);

    finishReload();
    await waitFor(() => expect(onApplyingChange).toHaveBeenLastCalledWith(false));
    expect(calls).toEqual([ 'busy', 'reload started', 'reload finished', 'idle' ]);
  });

  it('stays disabled with the reason when time is held, pending or unsaved, or the run is approved', async () => {
    const { unmount } = renderPanel({ heldDayCount: 1 });
    expect(await screen.findByText(/not approved yet/)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Apply Payroll time' }) as HTMLButtonElement).disabled).toBe(true);
    unmount();

    renderPanel({ hasStagedChanges: true });
    expect(await screen.findByText(/unsaved worksheet changes/)).toBeTruthy();
    cleanup();

    vi.mocked(nativeTimePayApi.getAvailability).mockResolvedValue({
      ...enabled, enabled: false, reason: 'payroll_approved', message: 'Unapprove this payroll before applying Payroll time.',
    });
    renderPanel();
    expect(await screen.findByText('Unapprove this payroll before applying Payroll time.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Apply Payroll time' }) as HTMLButtonElement).disabled).toBe(true);
    expect(nativeTimePayApi.apply).not.toHaveBeenCalled();
  });
});

describe('ApplyPayrollTime preview state and period changes', () => {
  beforeEach(() => {
    vi.mocked(nativeTimePayApi.getAvailability).mockResolvedValue(enabled);
  });

  afterEach(() => {
    cleanup();
    vi.clearAllMocks();
  });

  it('waits for a refreshing preview without claiming unsaved worksheet changes', async () => {
    renderPanel({ previewBusy: true });
    expect(await screen.findByText(/Refreshing the Payroll time preview/)).toBeTruthy();
    expect(screen.queryByText(/unsaved worksheet changes/)).toBeNull();
    expect((screen.getByRole('button', { name: 'Apply Payroll time' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('stays disabled and says what to finish while the old clock’s hours aren’t final', async () => {
    const message = 'This payroll starts partway through a workweek. Commit the payroll that pays those days, then refresh this preview.';
    renderPanel({ oldClockMessage: message });
    expect(await screen.findByText(message)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Apply Payroll time' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('says plainly when nobody had approved time to apply', async () => {
    vi.mocked(nativeTimePayApi.apply).mockResolvedValue({
      replayed: false,
      application: { ...application, employee_count: 0, day_count: 0, lines: [] },
      native_time_pay: enabled,
    });
    renderPanel();
    const button = await screen.findByRole('button', { name: 'Apply Payroll time' });
    await waitFor(() => expect((button as HTMLButtonElement).disabled).toBe(false));
    fireEvent.click(button);

    expect(await screen.findByText(/no worker has approved time to pay on this payroll/)).toBeTruthy();
    expect(screen.queryByText(/applied for 0 workers/)).toBeNull();
  });

  it('drops the previous payroll status and feedback when the pay period changes', async () => {
    const signals: AbortSignal[] = [];
    vi.mocked(nativeTimePayApi.getAvailability).mockImplementation((id, signal) => {
      if (signal) signals.push(signal);
      return id === 42
        ? Promise.resolve({ ...enabled, latest_application: application })
        : new Promise<NativeTimePayAvailability>(() => {});
    });
    vi.mocked(nativeTimePayApi.apply).mockRejectedValue(new ApiError('Payroll time was not applied.', 422, undefined, { code: 'apply_blocked' }));
    const { rerender } = render(<ApplyPayrollTime payPeriodId={42} manifestDigest={DIGEST} pendingDayCount={0} heldDayCount={0} />);
    expect(await screen.findByTestId('payroll-time-evidence')).toBeTruthy();
    const button = screen.getByRole('button', { name: 'Apply Payroll time' });
    await waitFor(() => expect((button as HTMLButtonElement).disabled).toBe(false));
    fireEvent.click(button);
    expect(await screen.findByText('Payroll time was not applied.')).toBeTruthy();

    rerender(<ApplyPayrollTime payPeriodId={43} manifestDigest={DIGEST} pendingDayCount={0} heldDayCount={0} />);

    await waitFor(() => expect(screen.queryByTestId('payroll-time-evidence')).toBeNull());
    expect(screen.queryByText('Payroll time was not applied.')).toBeNull();
    expect(signals[0].aborted).toBe(true);
    expect(signals[1].aborted).toBe(false);
  });
});

describe('NativeHoursWorksheetPreview payable gate', () => {
  beforeEach(() => {
    vi.mocked(nativeTimePayApi.getAvailability).mockResolvedValue(enabled);
    vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValue({
      adapter_key: 'native_clock_preview', preview_only: true, payable: false, authority_level: 'preview_only', demo_only: true,
      persisted: false, company_id: 1, pay_period_id: 42, pay_period_start_date: '2026-12-06', pay_period_end_date: '2026-12-19',
      timezone: 'Pacific/Guam',
      manifest: {
        manifest_version: 4, manifest_digest: DIGEST, projected_day_count: 0, pending_projection_day_count: 0, held_day_count: 0,
        daily_time_record_revisions: [], boundary_workweek_revisions: [], pending_projection_days: [], held_days: [],
        generated_at: '2026-12-20T00:00:00Z',
      },
      employees: [],
    });
  });

  afterEach(() => {
    cleanup();
    vi.clearAllMocks();
  });

  it('keeps a preview-only company non-payable with no Apply control', async () => {
    render(<NativeHoursWorksheetPreview payPeriodId={42} />);
    expect(await screen.findByText('Demo · Preview only · Non-payable')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Apply Payroll time' })).toBeNull();
    expect(nativeTimePayApi.getAvailability).not.toHaveBeenCalled();
  });

  it('shows Apply Payroll time only for a company authorized to pay this period', async () => {
    render(<NativeHoursWorksheetPreview payPeriodId={42} payable />);
    expect(await screen.findByText('Demo · Authorized to pay')).toBeTruthy();
    expect(await screen.findByRole('button', { name: 'Apply Payroll time' })).toBeTruthy();
    expect(nativeTimePayApi.getAvailability).toHaveBeenCalledWith(42, expect.any(AbortSignal));
  });

  it('only lets held time of workers paid on this run stop Apply', async () => {
    const withHeld = (employeeIds: number[]) => ({
      adapter_key: 'native_clock_preview' as const, preview_only: true as const, payable: false as const,
      authority_level: 'preview_only' as const, demo_only: true as const, persisted: false, company_id: 1, pay_period_id: 42,
      pay_period_start_date: '2026-12-06', pay_period_end_date: '2026-12-19', timezone: 'Pacific/Guam',
      manifest: {
        manifest_version: 4, manifest_digest: DIGEST, projected_day_count: 0, pending_projection_day_count: 0,
        held_day_count: employeeIds.length, daily_time_record_revisions: [], boundary_workweek_revisions: [],
        pending_projection_days: [],
        held_days: employeeIds.map((employee_id) => ({
          employee_id, work_date: '2026-12-08', status: 'held_unreviewed', hold_reasons: [ 'unreviewed_shift' ],
        })),
        generated_at: '2026-12-20T00:00:00Z',
      },
      employees: [],
    });
    const heldMessage = /Some time is not approved yet/;

    // Ben (20) is left out of this run: his held day does not stop Ana (10).
    vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValue(withHeld([ 20 ]));
    const { unmount } = render(<NativeHoursWorksheetPreview payPeriodId={42} payable excludedEmployeeIds={[ 20 ]} />);
    const button = await screen.findByRole('button', { name: 'Apply Payroll time' });
    await waitFor(() => expect((button as HTMLButtonElement).disabled).toBe(false));
    expect(screen.queryByText(heldMessage)).toBeNull();
    unmount();

    // On a final run, only workers with a paycheck count.
    render(<NativeHoursWorksheetPreview payPeriodId={42} payable payrollEmployeeIds={[ 10 ]} />);
    const finalButton = await screen.findByRole('button', { name: 'Apply Payroll time' });
    await waitFor(() => expect((finalButton as HTMLButtonElement).disabled).toBe(false));
    cleanup();

    // A worker who is paid on this run still blocks it.
    vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValue(withHeld([ 10 ]));
    render(<NativeHoursWorksheetPreview payPeriodId={42} payable excludedEmployeeIds={[ 20 ]} payrollEmployeeIds={[ 10 ]} />);
    expect(await screen.findByText(heldMessage)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Apply Payroll time' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('keeps internal table names out of the helper text', async () => {
    render(<NativeHoursWorksheetPreview payPeriodId={42} payable />);
    expect(await screen.findByText('Demo · Authorized to pay')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/DailyTimeRecord|native_clock/);
  });
});
