// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { CorrectivePaycheckModal } from './CorrectivePaycheckModal';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { CorrectivePaycheckPreview, CorrectivePaycheckSnapshot, PayPeriod, PayrollItem } from '@/types';

const api = vi.hoisted(() => ({ preview: vi.fn(), issue: vi.fn() }));
vi.mock('@/services/api', () => ({ payPeriodsApi: { correctivePaycheckPreview: api.preview, issueCorrectivePaycheck: api.issue } }));
afterEach(() => { cleanup(); vi.useRealTimers(); });
const snapshot = (hours: number, gross: number): CorrectivePaycheckSnapshot => ({
  gross_pay: gross, net_pay: gross * 0.8, hours_worked: hours, overtime_hours: 0, holiday_hours: 0, pto_hours: 0,
  bonus: 0, reported_tips: 0, tips_paid_out: 0, pay_rate: 15, withholding_tax: 0, social_security_tax: 0, medicare_tax: 0,
  employer_social_security_tax: 0, employer_medicare_tax: 0, additional_withholding: 0, retirement_payment: 0,
  roth_retirement_payment: 0, employer_retirement_match: 0, employer_roth_retirement_match: 0, total_additions: 0,
  total_deductions: 0, custom_earnings: [], custom_deductions: [], custom_columns_data: {},
});
const preview = (hours = 80): CorrectivePaycheckPreview => ({
  original: snapshot(60, 900), recorded: snapshot(80, 1200), corrected: snapshot(hours, hours * 15),
  deltas: { gross_pay: (hours - 80) * 15, net_pay: (hours - 80) * 12 },
  meta: { original_pay_period_id: 12, original_payroll_item_id: 31, employee_id: 19, employee_name: 'Casey',
    active_corrective_count: 1, review_digest: String(hours).padStart(64, '0'), will_generate_check: hours > 80, is_zero_change: hours === 80 },
});
const period = { id: 12, company_id: 6, start_date: '2024-01-01', end_date: '2024-01-14', pay_date: '2024-01-19', status: 'committed' } as PayPeriod;
const item = { id: 31, employee_id: 19, employee_name: 'Casey', employment_type: 'hourly', company_id: 6, pay_period_id: 12, ...snapshot(60, 900) } as PayrollItem;
function setup(originalItem = item) {
  const onIssued = vi.fn();
  const onOpenChange = vi.fn();
  const view = render(<FeedbackProvider><CorrectivePaycheckModal open originalPayPeriod={period} originalItem={originalItem}
    onIssued={onIssued} onOpenChange={onOpenChange} /></FeedbackProvider>);
  return { user: userEvent.setup(), onIssued, onOpenChange, view };
}
beforeEach(() => {
  vi.resetAllMocks();
  vi.setSystemTime(new Date("2024-02-09T12:00:00Z"));
  api.preview.mockImplementation((_period, request) => Promise.resolve(preview(request.corrected_inputs.hours_worked ?? 80)));
  api.issue.mockResolvedValue({ supplemental_pay_period: { id: 50 }, corrective_payroll_item: { id: 71 } });
});

describe('CorrectivePaycheckModal recorded baseline', () => {
  it.each([
    ['2024-01-16T12:00:00Z', '2024-01-19'],
    ['2024-02-09T16:00:00Z', '2024-02-10'],
    ['2025-01-01T12:00:00Z', '2024-01-19'],
  ])('starts with an accepted pay date on %s', async (now, expected) => {
    vi.setSystemTime(new Date(now));
    setup();
    await waitFor(() => expect((screen.getByLabelText('Regular hours') as HTMLInputElement).value).toBe('80'));
    expect((screen.getByLabelText(/Corrective check pay date/) as HTMLInputElement).value).toBe(expected);
  });

  it('shows the difference from recorded hours as the total is typed, with focus kept', async () => {
    const { user } = setup();
    const input = screen.getByLabelText('Regular hours') as HTMLInputElement;
    await waitFor(() => expect(input.value).toBe('80'));
    await user.clear(input);
    expect(screen.getByText('Difference -80.00')).toBeTruthy();
    await user.type(input, '85');
    expect(screen.getByText('Difference +5.00')).toBeTruthy();
    expect(document.activeElement).toBe(input);
  });

  it('discloses retained legacy employer omissions in the correction review', async () => {
    api.preview.mockResolvedValue({ ...preview(85), meta: { ...preview(85).meta,
      legacy_unposted_employer_component: [{ payroll_item_id: 31, component_key: 'payroll_field:7:9', label: 'Historical employer source', amount: '45.0', reason: 'Employer field category was not posted by the legacy rules', source_posting_ids: [4] }] } });
    setup();
    expect(await screen.findByText('Reviewed legacy employer omissions')).toBeTruthy();
    expect(screen.getByText(/Historical employer source.*\$45.00/)).toBeTruthy();
    expect(screen.getByText(/This correction posts only the change/)).toBeTruthy();
  });

  it('says a direct-deposit employee gets a direct-deposit payment, not a check', async () => {
    api.preview.mockResolvedValue(preview(85));
    setup({ ...item, employee_payment_delivery_method: 'direct_deposit' } as PayrollItem);
    expect(await screen.findByText('A new direct-deposit payment of $60.00 will be recorded.')).toBeTruthy();
    expect(screen.queryByText(/A new check will be cut/)).toBeNull();
  });

  it('follows the service fallback (paper check) when the employee has no delivery method', async () => {
    api.preview.mockResolvedValue(preview(85));
    setup({ ...item, employee_payment_delivery_method: null, effective_payment_delivery_method: 'direct_deposit' } as PayrollItem);
    expect(await screen.findByText('A new check will be cut for $60.00.')).toBeTruthy();
  });

  it('still says a check will be cut for a paper-check employee', async () => {
    api.preview.mockResolvedValue(preview(85));
    setup({ ...item, employee_payment_delivery_method: 'paper_check' } as PayrollItem);
    expect(await screen.findByText('A new check will be cut for $60.00.')).toBeTruthy();
  });

  function mockSignedBaseline() {
    api.preview.mockImplementation((_period, request) => {
      const hours = request.corrected_inputs.hours_worked;
      if (hours === undefined) return Promise.reject(new Error('The corrected absolute hours must be nonnegative'));
      return Promise.resolve({ ...preview(hours), original: snapshot(10, 150), recorded: snapshot(-9, -135),
        corrected: snapshot(hours, hours * 15), deltas: { gross_pay: (hours + 9) * 15, net_pay: (hours + 9) * 12 },
        meta: { ...preview(hours).meta, review_digest: String(hours).padStart(64, 'd'), will_generate_check: true, is_zero_change: false } });
    });
  }

  it('opens a signed recorded balance with original hour targets, then issues only a freshly reviewed edited target', async () => {
    mockSignedBaseline();
    const { user, onIssued } = setup({ ...item, ...snapshot(10, 150) });
    const input = screen.getByLabelText('Regular hours') as HTMLInputElement;
    await waitFor(() => expect(input.value).toBe('10'));
    await waitFor(() => expect(input.disabled).toBe(false));
    await screen.findByText(/Check what the total hours should have been/);
    expect(api.preview).toHaveBeenCalledWith(12, { employee_id: 19, corrected_inputs: { hours_worked: 10, overtime_hours: 0, holiday_hours: 0, pto_hours: 0 } });
    await user.clear(input); await user.type(input, '1');
    await waitFor(() => expect(screen.getByText('Gross pay').parentElement!.textContent).toContain('$15.00'));
    expect(screen.getByText('Gross pay').parentElement!.textContent).toContain('-$135.00');
    await user.type(screen.getByLabelText(/Reason/), 'Review final absolute one hour');
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    expect(api.issue).toHaveBeenCalledWith(12, expect.objectContaining({ expected_review_digest: 'd'.repeat(63) + '1',
      corrected_inputs: expect.objectContaining({ hours_worked: 1 }) }), expect.any(Function));
    expect(onIssued).toHaveBeenCalledOnce();
  });

  it('retries and reopens signed history without carrying an earlier edited target or issuing it', async () => {
    mockSignedBaseline();
    api.preview.mockRejectedValueOnce(new Error('Connection unavailable'));
    const originalItem = { ...item, ...snapshot(10, 150) };
    const { user, view, onIssued, onOpenChange } = setup(originalItem);
    await screen.findByText('Connection unavailable');
    await user.click(screen.getByRole('button', { name: 'Refresh correction preview' }));
    const input = screen.getByLabelText('Regular hours') as HTMLInputElement;
    await waitFor(() => expect(input.disabled).toBe(false));
    expect(input.value).toBe('10');
    await user.clear(input); await user.type(input, '1');
    const modal = (open: boolean) => <FeedbackProvider><CorrectivePaycheckModal open={open} originalPayPeriod={period} originalItem={originalItem}
      onIssued={onIssued} onOpenChange={onOpenChange} /></FeedbackProvider>;
    view.rerender(modal(false));
    view.rerender(modal(true));
    await waitFor(() => expect((screen.getByLabelText('Regular hours') as HTMLInputElement).disabled).toBe(false));
    expect((screen.getByLabelText('Regular hours') as HTMLInputElement).value).toBe('10');
    expect(api.issue).not.toHaveBeenCalled();
  });

  it('keeps a nonnegative latest recorded baseline at twenty rather than prefilling the original ten', async () => {
    api.preview.mockResolvedValue({ ...preview(20), original: snapshot(10, 150), recorded: snapshot(20, 300),
      corrected: snapshot(20, 300), deltas: { gross_pay: 0, net_pay: 0 }, meta: { ...preview(20).meta, is_zero_change: true } });
    const { user } = setup({ ...item, ...snapshot(10, 150) });
    await waitFor(() => expect((screen.getByLabelText('Regular hours') as HTMLInputElement).value).toBe('20'));
    await user.type(screen.getByLabelText(/Reason/), 'Review the current twenty hours');
    expect(api.preview).toHaveBeenCalledOnce();
    expect(api.preview).toHaveBeenCalledWith(12, { employee_id: 19, corrected_inputs: {} });
    expect(screen.queryByText(/Check what the total hours should have been/)).toBeNull();
    expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
    expect(api.issue).not.toHaveBeenCalled();
  });

  it('initializes absolute inputs from active corrections and shows recorded-to-target arrows with the original paycheck shown separately', async () => {
    const { user, onIssued } = setup();
    const input = screen.getByLabelText('Regular hours') as HTMLInputElement;
    await waitFor(() => expect(input.value).toBe('80'));
    await user.clear(input); await user.type(input, '65');
    await screen.findByText(/Original paycheck: gross \$900.00/);
    const gross = screen.getByText('Gross pay').parentElement!;
    expect(gross.textContent).toContain('$1,200.00');
    expect(gross.textContent).toContain('$975.00');
    expect(gross.textContent).toContain('Difference -$225.00');
    expect(screen.getByText(/No payment will be issued/).textContent).toContain('-$180.00');
    await user.type(screen.getByLabelText(/Reason/), 'Verified target is 65 hours');
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    expect(api.issue).toHaveBeenCalledWith(12, expect.objectContaining({ employee_id: 19, expected_review_digest: preview(65).meta.review_digest, corrected_inputs: expect.objectContaining({ hours_worked: 65 }) }), expect.any(Function));
    expect(onIssued).toHaveBeenCalledOnce();
  });

  it('does not offer another correction for the already recorded target', async () => {
    const { user } = setup();
    await waitFor(() => expect((screen.getByLabelText('Regular hours') as HTMLInputElement).value).toBe('80'));
    await user.type(screen.getByLabelText(/Reason/), 'Same recorded target');
    expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
    expect(api.issue).not.toHaveBeenCalled();
  });

  it('ignores an older preview and blocks issuing while the current target is still being verified', async () => {
    let resolveOld!: (value: CorrectivePaycheckPreview) => void;
    api.preview.mockImplementation((_period, request) => request.corrected_inputs.hours_worked === 65
      ? new Promise(resolve => { resolveOld = resolve; }) : Promise.resolve(preview(request.corrected_inputs.hours_worked ?? 80)));
    const { user } = setup();
    const input = screen.getByLabelText('Regular hours') as HTMLInputElement;
    await waitFor(() => expect(input.value).toBe('80'));
    await user.type(screen.getByLabelText(/Reason/), 'Verified target after earlier correction');
    await user.clear(input); await user.type(input, '65');
    await waitFor(() => expect(resolveOld).toBeTypeOf('function'));
    expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
    await user.clear(input); await user.type(input, '70');
    await screen.findByText(/Original paycheck:/);
    await act(async () => resolveOld(preview(65)));
    expect(screen.getByText('Gross pay').parentElement!.textContent).toContain('$1,050.00');
    expect(screen.getByText('Gross pay').parentElement!.textContent).not.toContain('$975.00');
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    expect(api.issue).toHaveBeenCalledWith(12, expect.objectContaining({ corrected_inputs: expect.objectContaining({ hours_worked: 70 }) }), expect.any(Function));
  });

  it('fails closed when recorded history cannot be verified', async () => {
    api.preview.mockRejectedValue(new Error('Prior correction input history is missing; review the earlier corrective payroll'));
    setup();
    await screen.findByText(/Prior correction input history is missing/);
    expect((screen.getByLabelText('Regular hours') as HTMLInputElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
    expect(api.issue).not.toHaveBeenCalled();
    expect(api.preview).toHaveBeenCalledOnce();
  });

  it('requires a fresh reviewed proof after another correction made confirmation stale', async () => {
    api.issue.mockRejectedValueOnce(new Error('The correction preview changed. Refresh and review the current remaining balance'));
    const { user } = setup();
    const input = screen.getByLabelText('Regular hours') as HTMLInputElement;
    await waitFor(() => expect(input.value).toBe('80'));
    await user.clear(input); await user.type(input, '65');
    await screen.findByText(/Original paycheck:/);
    await user.type(screen.getByLabelText(/Reason/), 'Verified absolute target');
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    await screen.findByText(/correction preview changed/);
    expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
    const refreshed = { ...preview(65), recorded: snapshot(70, 1050), deltas: { gross_pay: -75, net_pay: -60 },
      meta: { ...preview(65).meta, review_digest: 'c'.repeat(64), active_corrective_count: 2 } };
    api.preview.mockResolvedValue(refreshed);
    await user.click(screen.getByRole('button', { name: 'Refresh correction preview' }));
    await waitFor(() => expect(screen.getByText('Gross pay').parentElement!.textContent).toContain('$1,050.00'));
    expect(screen.getByText('Recorded 70.00')).toBeTruthy();
    expect(screen.getByText('Difference -5.00')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    expect(api.issue).toHaveBeenLastCalledWith(12, expect.objectContaining({ expected_review_digest: 'c'.repeat(64) }), expect.any(Function));
    expect(api.issue).toHaveBeenCalledTimes(2);
  });

  it('can review the original target after a refresh and gets a new zero-change preview for the current baseline', async () => {
    vi.useFakeTimers();
    let recorded = 80;
    api.preview.mockImplementation(async (_period, request) => {
      const hours = request.corrected_inputs.hours_worked ?? recorded;
      const result = preview(hours);
      return { ...result, recorded: snapshot(recorded, recorded * 15),
        deltas: { gross_pay: (hours - recorded) * 15, net_pay: (hours - recorded) * 12 },
        meta: { ...result.meta, is_zero_change: hours === recorded, will_generate_check: hours > recorded } };
    });
    api.issue.mockRejectedValueOnce(new Error('The correction preview changed.'));
    await act(async () => { setup(); });
    const hours = screen.getByLabelText('Regular hours') as HTMLInputElement;
    const issue = screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement;
    const refresh = screen.getByRole('button', { name: 'Refresh correction preview' });
    const previewEditedHours = async (value: string) => {
      fireEvent.change(hours, { target: { value } });
      await act(() => vi.advanceTimersByTimeAsync(350));
    };
    await previewEditedHours('65');
    fireEvent.change(screen.getByLabelText(/Reason/), { target: { value: 'Verify current totals' } });
    await act(async () => fireEvent.click(issue));
    expect(screen.getByText('The correction preview changed.')).toBeTruthy();

    recorded = 70;
    await act(async () => fireEvent.click(refresh));
    expect(hours.value).toBe('65');
    await previewEditedHours('80');
    expect(screen.getByText('Difference +10.00')).toBeTruthy();
    expect(api.preview).toHaveBeenCalledTimes(4);
    expect(api.preview).toHaveBeenLastCalledWith(12, expect.objectContaining({ corrected_inputs: expect.objectContaining({ hours_worked: 80 }) }));
    expect(issue.disabled).toBe(false);

    await previewEditedHours('70');
    expect(screen.getByText(/nothing to issue/)).toBeTruthy();
    expect(issue.disabled).toBe(true);
    await act(() => vi.advanceTimersByTimeAsync(1_500));
    expect(api.preview).toHaveBeenCalledTimes(5);
  });

  it.each([[80, 350, false], [350, 80, true]])('checks too many hours against %s recorded hours refreshed to %s', async (initial, refreshed, refused) => {
    vi.useFakeTimers();
    let recorded = initial;
    api.preview.mockImplementation(async (_period, request) => {
      const hours = request.corrected_inputs.hours_worked ?? recorded;
      if (hours > 336 && hours > recorded) throw new Error('350 hours is too many for one paycheck.');
      const result = preview(hours);
      return { ...result, recorded: snapshot(recorded, recorded * 15),
        meta: { ...result.meta, is_zero_change: hours === recorded } };
    });
    await act(async () => { setup(); });
    const hours = screen.getByLabelText('Regular hours') as HTMLInputElement;
    if (initial !== 350) fireEvent.change(hours, { target: { value: '350' } });
    recorded = refreshed;
    await act(async () => fireEvent.click(screen.getByRole('button', { name: 'Refresh correction preview' })));
    expect(hours.value).toBe('350');
    await act(() => vi.advanceTimersByTimeAsync(1_500));
    expect(Boolean(screen.queryByText(/350 hours is too many for one paycheck/))).toBe(refused);
    expect(api.preview).toHaveBeenCalledTimes(refused ? 3 : 2);
    expect(screen.getByText(`Recorded ${refreshed}.00`)).toBeTruthy();
    if (!refused) expect(screen.getByText(/nothing to issue/)).toBeTruthy();
  });

  it.each([[350, 80, true], [350, 350, false]])('after a too-many-hours refusal, updates %s recorded hours to %s without repeating itself', async (initial, latest, changed) => {
    vi.useFakeTimers();
    let recorded = initial;
    let refuse = false;
    api.preview.mockImplementation(async (_period, request) => {
      const hours = request.corrected_inputs.hours_worked;
      if (refuse && hours === 350) throw new Error('350 hours is too many for one paycheck.');
      return { ...preview(hours ?? recorded), recorded: snapshot(recorded, recorded * 15) };
    });
    await act(async () => { setup(); });
    recorded = latest;
    refuse = true;
    fireEvent.change(screen.getByLabelText('Bonus'), { target: { value: '50' } });
    await act(() => vi.advanceTimersByTimeAsync(1_500));
    const calls = api.preview.mock.calls.length;
    await act(() => vi.advanceTimersByTimeAsync(5_000));
    expect(api.preview).toHaveBeenCalledTimes(calls);
    expect(screen.getByText(/350 hours is too many for one paycheck/)).toBeTruthy();
    expect(screen.getByText(`Recorded ${changed ? 80 : 350}.00`)).toBeTruthy();
  });

  it('does not issue from a preview without a verified digest', async () => {
    api.preview.mockImplementation((_period, request) => Promise.resolve({ ...preview(request.corrected_inputs.hours_worked ?? 80),
      meta: { ...preview().meta, review_digest: undefined, is_zero_change: false } }));
    const { user } = setup();
    await screen.findByText(/A verified preview is required/);
    await user.type(screen.getByLabelText(/Reason/), 'Target verified without server proof');
    expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
    expect(api.issue).not.toHaveBeenCalled();
  });

  it('can retry a failed baseline read without restoring frozen values over prior corrections', async () => {
    api.preview.mockRejectedValueOnce(new Error('Connection unavailable'));
    const { user } = setup();
    await screen.findByText('Connection unavailable');
    await user.click(screen.getByRole('button', { name: 'Refresh correction preview' }));
    await waitFor(() => expect((screen.getByLabelText('Regular hours') as HTMLInputElement).value).toBe('80'));
    expect(api.preview).toHaveBeenLastCalledWith(12, { employee_id: 19, corrected_inputs: {} });
    expect(api.issue).not.toHaveBeenCalled();
  });
});


it.each([['Regular hours', '7.333', '7.33', 'hours_worked'], ['Bonus', '1.005', '1.01', 'bonus']] as const)(
  'explains excessive precision for %s and submits only the explicitly reviewed two-decimal value', async (label, invalid, valid, field) => {
    api.preview.mockImplementation((_period, request) => {
      const inputs = request.corrected_inputs;
      return Promise.resolve({ ...preview(inputs.hours_worked ?? 80), corrected: { ...preview(inputs.hours_worked ?? 80).corrected, ...inputs },
        meta: { ...preview().meta, review_digest: 'a'.repeat(64), is_zero_change: Object.keys(inputs).length === 0 } });
    });
    const { user } = setup();
    const input = screen.getByLabelText(label) as HTMLInputElement;
    await waitFor(() => expect(input.disabled).toBe(false));
    await user.clear(input); await user.type(input, invalid);
    await screen.findByText(/Hours and money must use no more than two decimal places/);
    await user.type(screen.getByLabelText(/Reason/), 'Reviewed exact precision');
    expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
    expect(api.issue).not.toHaveBeenCalled();
    await user.clear(input); await user.type(input, valid);
    await waitFor(() => expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(false));
    expect(screen.queryByText(/Hours and money must use no more than two decimal places/)).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    expect(api.issue).toHaveBeenCalledWith(12, expect.objectContaining({ corrected_inputs: expect.objectContaining({ [field]: Number(valid) }) }), expect.any(Function));
    expect(api.preview.mock.calls.some(([, request]) => request.corrected_inputs[field] === Number(invalid))).toBe(false);
  });


it('sends the selected tax year for preview and blocks issue when the server holds a prior-year correction', async () => {
  const { user } = setup();
  const input = screen.getByLabelText('Regular hours') as HTMLInputElement;
  await waitFor(() => expect(input.value).toBe('80'));
  api.preview.mockRejectedValue(new Error('Prior-year corrections require a separately reviewed prior-year process'));
  await user.clear(input); await user.type(input, '85');
  await screen.findByText(/Prior-year corrections require a separately reviewed/);
  expect(api.preview).toHaveBeenLastCalledWith(12, expect.objectContaining({ pay_date: expect.any(String) }));
  expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
  expect(api.issue).not.toHaveBeenCalled();
});


it('holds a cross-year pay date before a baseline or unchanged target can be issued', async () => {
  api.preview.mockResolvedValue({ ...preview(80), meta: { ...preview(80).meta, is_zero_change: false } });
  const { user } = setup();
  await waitFor(() => expect((screen.getByLabelText('Regular hours') as HTMLInputElement).value).toBe('80'));
  await user.type(screen.getByLabelText(/Reason/), 'Reviewed signed balance');
  await user.clear(screen.getByLabelText(/Corrective check pay date/));
  await user.type(screen.getByLabelText(/Corrective check pay date/), '2025-01-10');
  await screen.findByText(/Prior-year corrections require a separately reviewed prior-year process/);
  expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
  expect(api.issue).not.toHaveBeenCalled();
});

it('replaces the old hours when you click and type, and refuses hours the period does not have', async () => {
  const { user } = setup();
  const hours = await screen.findByRole('textbox', { name: 'Regular hours' }) as HTMLInputElement;
  await waitFor(() => expect(hours.disabled).toBe(false));
  await user.click(hours);
  await user.keyboard('90');
  expect(hours.value).toBe('90');
  await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(12, expect.objectContaining({ corrected_inputs: expect.objectContaining({ hours_worked: 90 }) })));

  const calls = api.preview.mock.calls.length;
  await user.keyboard('80');
  expect(hours.value).toBe('9080');
  expect(screen.getByRole('alert').textContent).toContain('9,080 hours is too many for one paycheck');
  await new Promise(resolve => { setTimeout(resolve, 500); });
  expect(api.preview.mock.calls.length).toBe(calls);
});

it('can retry loading a paycheck that already has more hours than the limit', async () => {
  api.preview.mockRejectedValueOnce(new Error('Connection unavailable')).mockResolvedValue({ ...preview(350), recorded: snapshot(350, 5250) });
  const { user } = setup({ ...item, hours_worked: 350 } as PayrollItem);
  await screen.findByText('Connection unavailable');
  expect(screen.queryByText(/hours is too many/)).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Refresh correction preview' }));
  const hours = screen.getByLabelText('Regular hours') as HTMLInputElement;
  await waitFor(() => expect(hours.disabled).toBe(false));
  expect(screen.queryByText(/hours is too many/)).toBeNull();
});

it('keeps the corrective preview and reason when the high hours question is canceled', async () => {
  const { user, onIssued } = setup();
  api.issue.mockImplementation(async (_id, _data, confirmHighHours) => {
    if (!await confirmHighHours({ employeeId: 19, name: 'Casey', message: '170 hours in 14 days is more than 12 hours a day.' })) {
      throw Object.assign(new Error('Canceled'), { data: { code: 'high_hours_canceled' } });
    }
    return { supplemental_pay_period: { id: 50 }, corrective_payroll_item: { id: 71 } };
  });
  const hours = await screen.findByLabelText('Regular hours');
  await waitFor(() => expect((hours as HTMLInputElement).value).toBe('80'));
  await user.clear(hours);
  await user.type(hours, '170');
  const reason = screen.getByLabelText(/Reason/);
  await user.type(reason, 'Correct the recorded hours');
  const issue = screen.getByRole('button', { name: 'Issue corrective paycheck' });
  await waitFor(() => expect((issue as HTMLButtonElement).disabled).toBe(false));
  await user.click(issue);
  expect(await screen.findByText('170 hours in 14 days is more than 12 hours a day.')).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Go back and fix' }));
  expect((hours as HTMLInputElement).value).toBe('170');
  expect((reason as HTMLTextAreaElement).value).toBe('Correct the recorded hours');
  expect(onIssued).not.toHaveBeenCalled();
  await user.click(issue);
  await user.click(await screen.findByRole('button', { name: 'These hours are right' }));
  expect(onIssued).toHaveBeenCalledOnce();
});
