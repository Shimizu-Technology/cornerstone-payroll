// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { CorrectivePaycheckModal } from './CorrectivePaycheckModal';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { CorrectionIncomeTaxFigures, CorrectivePayLine, CorrectivePaycheckPreview, CorrectivePaycheckSnapshot, PayPeriod, PayrollItem } from '@/types';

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
function setup(originalItem = item, originalPeriod = period) {
  const onIssued = vi.fn();
  const onOpenChange = vi.fn();
  const view = render(<FeedbackProvider><CorrectivePaycheckModal open originalPayPeriod={originalPeriod} originalItem={originalItem}
    onIssued={onIssued} onOpenChange={onOpenChange} /></FeedbackProvider>, { wrapper: MemoryRouter });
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

  it('sends the original hours it filled in when recorded hours are below zero, even if staff leave or retype them', async () => {
    mockSignedBaseline();
    const { user, onIssued } = setup({ ...item, ...snapshot(10, 150) });
    const input = screen.getByLabelText('Regular hours') as HTMLInputElement;
    await waitFor(() => expect(input.disabled).toBe(false));
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(12, expect.objectContaining({ corrected_inputs: { hours_worked: 10 } })));
    await user.clear(input); await user.type(input, '10');
    await user.type(screen.getByLabelText(/Reason/), 'Put back the original ten hours');
    const issue = screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement;
    await waitFor(() => expect(issue.disabled).toBe(false));
    await user.click(issue);
    expect(api.issue).toHaveBeenCalledWith(12, expect.objectContaining({ corrected_inputs: { hours_worked: 10 } }), expect.any(Function));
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
    expect(screen.getByText(/No payment will be issued/).textContent).toContain('Take-home pay goes down by $180.00');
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

  // Staff type hours; the refresh brings in someone else's correction of them.
  it.each([[80, 350, 350, false], [350, 80, 340, true]])('checks too many hours against %s recorded hours refreshed to %s', async (initial, refreshed, typed, refused) => {
    vi.useFakeTimers();
    let recorded = initial;
    api.preview.mockImplementation(async (_period, request) => {
      const hours = request.corrected_inputs.hours_worked ?? recorded;
      if (hours > 336 && hours > recorded) throw new Error(`${hours} hours is too many for one paycheck.`);
      const result = preview(hours);
      return { ...result, recorded: snapshot(recorded, recorded * 15),
        meta: { ...result.meta, is_zero_change: hours === recorded } };
    });
    await act(async () => { setup(); });
    const hours = screen.getByLabelText('Regular hours') as HTMLInputElement;
    fireEvent.change(hours, { target: { value: String(typed) } });
    recorded = refreshed;
    await act(async () => fireEvent.click(screen.getByRole('button', { name: 'Refresh correction preview' })));
    expect(hours.value).toBe(String(typed));
    await act(() => vi.advanceTimersByTimeAsync(1_500));
    expect(Boolean(screen.queryByText(new RegExp(`${typed} hours is too many for one paycheck`)))).toBe(refused);
    expect(api.preview).toHaveBeenCalledTimes(refused ? 3 : 2);
    expect(screen.getByText(`Recorded ${refreshed}.00`)).toBeTruthy();
    if (!refused) expect(screen.getByText(/nothing to issue/)).toBeTruthy();
  });

  // Hours this window didn't change are never sent, so a stale 350 can't be
  // refused or undo a later correction; the box follows what is recorded.
  it.each([[350, 80, true], [350, 350, false]])('changing only the bonus with %s recorded hours, later %s, never resends the hours or repeats itself', async (initial, latest, changed) => {
    vi.useFakeTimers();
    let recorded = initial;
    api.preview.mockImplementation(async (_period, request) => {
      const hours = request.corrected_inputs.hours_worked;
      if (hours !== undefined && hours > 336) throw new Error(`${hours} hours is too many for one paycheck.`);
      return { ...preview(hours ?? recorded), recorded: snapshot(recorded, recorded * 15) };
    });
    await act(async () => { setup(); });
    recorded = latest;
    fireEvent.change(screen.getByLabelText('Bonus'), { target: { value: '50' } });
    await act(() => vi.advanceTimersByTimeAsync(1_500));
    const calls = api.preview.mock.calls.length;
    await act(() => vi.advanceTimersByTimeAsync(5_000));
    expect(api.preview).toHaveBeenCalledTimes(calls);
    expect(api.preview.mock.calls.slice(1).every(([, request]) => !('hours_worked' in request.corrected_inputs))).toBe(true);
    expect(screen.queryByText(/hours is too many for one paycheck/)).toBeNull();
    expect(screen.getByText(`Recorded ${changed ? 80 : 350}.00`)).toBeTruthy();
    expect((screen.getByLabelText('Regular hours') as HTMLInputElement).value).toBe(String(latest));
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

describe('CorrectivePaycheckModal saved pay lines', () => {
  const bonusLine = (recorded: number, corrected = recorded) => ({ key: 'adjustment:0', label: 'Bonus', kind: 'taxable_addition' as const,
    source: 'payroll_adjustment' as const, recorded, corrected });
  const allowanceLine = { key: 'field:44', label: 'Car allowance', kind: 'non_taxable_addition' as const, source: 'payroll_field' as const,
    recorded: 300, corrected: 300 };
  const owner = (net: number, gross: number): CorrectivePaycheckSnapshot => ({ ...snapshot(0, gross), net_pay: net, retirement_payment: 500 });
  // What is recorded now: another person's correction can change it after
  // this window opened.
  const recordedNow = { allowance: 300, hours: 0, tips: 0 };
  const figures = (onRecord: number, after: number): CorrectionIncomeTaxFigures => ({
    auto_income_tax_deposits: true, income_tax_checks_on_record: onRecord, income_tax_after_correction: after,
    income_tax_deposit_difference: Math.round((onRecord - after) * 100) / 100 });
  const noFigures = (auto = true): CorrectionIncomeTaxFigures => ({ auto_income_tax_deposits: auto, income_tax_checks_on_record: null,
    income_tax_after_correction: null, income_tax_deposit_difference: null });
  function mockLines({ tax = figures(1000, 900), genericBonus = 0, recordedNet = 4000, extraLines = () => [], bonusOrigin }: {
    tax?: CorrectionIncomeTaxFigures; genericBonus?: number; recordedNet?: number; extraLines?: (lowered: boolean) => CorrectivePayLine[];
    bonusOrigin?: string;
  } = {}) {
    recordedNow.allowance = 300; recordedNow.hours = 0; recordedNow.tips = 0;
    api.preview.mockImplementation((_period, request) => {
      const sent = request.corrected_inputs.pay_lines?.find((line: { key: string }) => line.key === 'adjustment:0')?.amount;
      const amount = sent === undefined ? 1000 : Number(sent);
      const lowered = amount < 1000;
      const original = { ...owner(4000, 6000), bonus: genericBonus };
      const recorded = { ...owner(recordedNet, 6000), bonus: genericBonus, hours_worked: recordedNow.hours, reported_tips: recordedNow.tips };
      const allowance = { ...allowanceLine, recorded: recordedNow.allowance, corrected: recordedNow.allowance };
      return Promise.resolve({
        original, recorded,
        corrected: lowered ? { ...owner(3650, 5500), bonus: genericBonus, withholding_tax: 900, hours_worked: recordedNow.hours, reported_tips: recordedNow.tips } : recorded,
        deltas: lowered ? { gross_pay: -500, net_pay: -350, withholding_tax: -100, retirement_payment: 0 } : { gross_pay: 0, net_pay: 0 },
        meta: { ...preview(80).meta, review_digest: (lowered ? 'b' : 'a').repeat(64), will_generate_check: false, is_zero_change: !lowered,
          pay_lines: [{ ...bonusLine(1000, amount), ...(bonusOrigin ? { origin: bonusOrigin } : {}) }, allowance, ...extraLines(lowered)],
          income_tax_change: lowered ? -100 : 0, ...tax },
      } as CorrectivePaycheckPreview);
    });
  }
  async function lowerBonus(user: ReturnType<typeof userEvent.setup>) {
    await screen.findByText('Extra pay on this paycheck');
    const bonus = screen.getByLabelText('Bonus') as HTMLInputElement;
    await waitFor(() => expect(bonus.value).toBe('1000'));
    await user.clear(bonus); await user.type(bonus, '500');
    return bonus;
  }
  const ownerItem = { ...item, employee_name: 'Avery', employment_type: 'salary', effective_payment_delivery_method: 'direct_deposit' } as PayrollItem;

  it('lists the saved lines by name with their recorded amounts and hides an empty generic Bonus box', async () => {
    mockLines();
    setup(ownerItem);
    await screen.findByText('Extra pay on this paycheck');
    const bonus = screen.getByLabelText('Bonus') as HTMLInputElement;
    await waitFor(() => expect(bonus.value).toBe('1000'));
    expect(screen.getByText('Extra pay on this paycheck')).toBeTruthy();
    expect((screen.getByLabelText('Car allowance') as HTMLInputElement).value).toBe('300');
    expect(screen.getByText('Not taxed')).toBeTruthy();
    expect(screen.getByText('Recorded $1,000.00')).toBeTruthy();
    expect(screen.queryByLabelText(/Other bonus/)).toBeNull();
    expect(screen.getAllByLabelText('Bonus')).toHaveLength(1);
  });

  it('keeps a generic bonus that has money in it and names it apart from the saved line', async () => {
    mockLines({ genericBonus: 50 });
    setup(ownerItem);
    await waitFor(() => expect((screen.getByLabelText('Other bonus (not a saved line)') as HTMLInputElement).value).toBe('50'));
    expect((screen.getByLabelText('Bonus') as HTMLInputElement).value).toBe('1000');
  });

  it('sends only the changed line and says what to do when take-home pay goes down', async () => {
    mockLines({ recordedNet: 3800 });
    const { user } = setup(ownerItem, { ...period, can_void: true });
    await screen.findByText('Extra pay on this paycheck');
    const bonus = screen.getByLabelText('Bonus') as HTMLInputElement;
    await waitFor(() => expect(bonus.value).toBe('1000'));
    await user.clear(bonus); await user.type(bonus, '500');
    const heading = await screen.findByText('Take-home pay goes down by $350.00. No payment will be issued.');
    const box = heading.parentElement!;
    expect(box.textContent).toContain('If nobody has been paid yet, close this and check whether you can reopen it with Reopen unpaid payroll in Payroll corrections instead. Reopening redoes the checks, deposits and tax deposit at the right amounts.');
    // The original payment, not the amount after an earlier correction ($3,800.00).
    expect(box.textContent).toContain('Already paid? The original deposit stays at $4,000.00 in the app. Correct pay is $3,650.00. Compare that with what was actually paid and arrange any difference.');
    expect(screen.getByRole('link', { name: 'Payroll corrections' }).getAttribute('href')).toBe('/companies/6/pay-runs/12/activity#payroll-corrections');
    expect(box.textContent).not.toMatch(/overpaid|get it back/);
    expect(screen.getByText('401(k)').parentElement!.textContent).toContain('Difference $0.00');
    expect(api.preview).toHaveBeenLastCalledWith(12, expect.objectContaining({ corrected_inputs: { pay_lines: [{ key: 'adjustment:0', amount: '500' }] } }));
    await user.type(screen.getByLabelText(/Reason/), 'Bonus should match the capped 401(k)');
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    expect(api.issue).toHaveBeenCalledWith(12, expect.objectContaining({ expected_review_digest: 'b'.repeat(64),
      corrected_inputs: { pay_lines: [{ key: 'adjustment:0', amount: '500' }] } }), expect.any(Function));
  });

  it('gives three plain tax figures for the whole payroll, as an estimate, and asks to compare them with what was really deposited', async () => {
    mockLines({ tax: figures(2000, 1800) });
    const { user } = setup(ownerItem);
    await lowerBonus(user);
    const note = (await screen.findByText('Guam income tax goes down by $100.00.')).parentElement!;
    expect(note.textContent).toContain('estimate until you issue');
    expect(note.textContent).toContain('Tax checks on record$2,000.00');
    expect(note.textContent).toContain('Tax after this correction$1,800.00');
    expect(note.textContent).toContain('Difference$200.00');
    expect(note.textContent).toContain('Before changing or sending any tax check, compare these figures with what has really been deposited and any credit already taken.');
    expect(note.textContent).not.toMatch(/should be|next .*deposit|change (it|them) so|Void/);
  });

  // The app can't see what was really deposited or credited, so the same
  // sentence goes with the figures whatever the checks' state, even when the
  // payroll's tax comes to $0.
  it('never tells staff to change or void a tax check, even when the payroll’s tax comes to $0', async () => {
    mockLines({ tax: figures(100, 0) });
    const { user } = setup(ownerItem);
    await lowerBonus(user);
    const note = (await screen.findByText('Guam income tax goes down by $100.00.')).parentElement!;
    expect(note.textContent).toContain('Difference$100.00');
    expect(note.textContent).toContain('Before changing or sending any tax check, compare these figures with what has really been deposited and any credit already taken.');
    expect(note.textContent).not.toMatch(/Void|change (it|them) so|printed or marked paid|a check can’t be/);
  });

  // A raise that makes its own tax check: the figures count that check, so
  // the preview and the result agree ($500 on record, $400 withheld, +$20).
  it('shows the figures when a correction raises tax and counts the tax check it adds', async () => {
    mockLines({ tax: figures(520, 420) });
    const base = api.preview.getMockImplementation()!;
    api.preview.mockImplementation((periodId, request) => (base(periodId, request) as Promise<CorrectivePaycheckPreview>).then(result => {
      const raised = Number(request.corrected_inputs.pay_lines?.[0]?.amount ?? 0) > 1000;
      return raised ? { ...result, corrected: { ...result.recorded!, withholding_tax: 320 }, deltas: { gross_pay: 100, net_pay: 70, withholding_tax: 20 },
        meta: { ...result.meta, review_digest: 'f'.repeat(64), will_generate_check: true, is_zero_change: false, income_tax_change: 20, income_tax_new_check: 20 } } : result;
    }));
    api.issue.mockResolvedValue({ supplemental_pay_period: { id: 50 }, corrective_payroll_item: { id: 71 }, income_tax: figures(520, 420) });
    const { user, onIssued } = setup(ownerItem);
    await screen.findByText('Extra pay on this paycheck');
    const bonus = screen.getByLabelText('Bonus') as HTMLInputElement;
    await waitFor(() => expect(bonus.value).toBe('1000'));
    await user.clear(bonus); await user.type(bonus, '1100');
    const note = (await screen.findByText('Guam income tax goes up by $20.00.')).parentElement!;
    expect(note.textContent).toContain('Issuing this adds a Guam income tax check of $20.00, counted below.');
    expect(note.textContent).toContain('Tax checks on record$520.00');
    expect(note.textContent).toContain('Tax after this correction$420.00');
    expect(note.textContent).toContain('Difference$100.00');
    expect(note.textContent).toContain('Before changing or sending any tax check, compare these figures with what has really been deposited and any credit already taken.');
    await user.type(screen.getByLabelText(/Reason/), 'Bonus was short');
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    const result = (await screen.findByText('Tax for this payroll now')).parentElement!;
    expect(result.textContent).toContain('Tax checks on record$520.00Tax for this payroll now$420.00Difference$100.00');
    expect(onIssued).not.toHaveBeenCalled();
  });

  it('shows the figures when tax doesn’t change but the checks on record don’t match it', async () => {
    mockLines({ tax: figures(500, 400) });
    const base = api.preview.getMockImplementation()!;
    api.preview.mockImplementation((periodId, request) => (base(periodId, request) as Promise<CorrectivePaycheckPreview>)
      .then(result => ({ ...result, meta: { ...result.meta, income_tax_change: 0 } })));
    const { user } = setup(ownerItem);
    await lowerBonus(user);
    const note = (await screen.findByText('Tax checks on record')).closest('[role="note"]')!;
    expect(note.textContent).toContain('Difference$100.00');
    expect(note.textContent).not.toMatch(/goes (down|up) by/);
    expect(note.textContent).toContain('Before changing or sending any tax check, compare these figures with what has really been deposited and any credit already taken.');
  });

  it('uses check wording, no tax figures and no reopen line when the app made no tax check and the person can’t reopen', async () => {
    mockLines({ tax: noFigures(false) });
    const { user } = setup({ ...ownerItem, effective_payment_delivery_method: 'paper_check' } as PayrollItem);
    await lowerBonus(user);
    expect(await screen.findByText(/Already paid\? The original check stays at \$4,000\.00 in the app\./)).toBeTruthy();
    expect(screen.getByText('Guam income tax for this payroll goes down by $100.00.')).toBeTruthy();
    expect(screen.queryByText(/Tax checks on record|too high/)).toBeNull();
    expect(screen.queryByText(/Reopen unpaid payroll/)).toBeNull();
  });

  it('leaves out the tax deposit promise when automatic tax checks are off', async () => {
    mockLines({ tax: noFigures(false) });
    const { user } = setup(ownerItem, { ...period, can_void: true });
    await lowerBonus(user);
    expect(await screen.findByText(/Reopening redoes the checks and deposits at the right amounts\./)).toBeTruthy();
    expect(screen.queryByText(/tax deposit at the right amounts/)).toBeNull();
  });

  it('shows the tax figures the server counted once the correction is issued', async () => {
    mockLines({ tax: figures(2000, 1900) });
    api.issue.mockResolvedValue({ supplemental_pay_period: { id: 50 }, corrective_payroll_item: { id: 71 }, income_tax: figures(2000, 1800) });
    const { user, onIssued } = setup(ownerItem);
    await lowerBonus(user);
    await screen.findByText('Guam income tax goes down by $100.00.');
    await user.type(screen.getByLabelText(/Reason/), 'Bonus should match the capped 401(k)');
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    // Someone else's correction landed first: the result counts it.
    const result = (await screen.findByText('Tax for this payroll now')).parentElement!;
    expect(result.textContent).toContain('Tax checks on record$2,000.00Tax for this payroll now$1,800.00Difference$200.00');
    expect(onIssued).not.toHaveBeenCalled();
    await user.click(screen.getByRole('button', { name: 'Done' }));
    expect(onIssued).toHaveBeenCalledWith({ supplemental: { id: 50 }, correctiveItem: { id: 71 } });
  });

  it('shows a percentage line’s calculated amount, says why it changes, and doesn’t let it be typed over', async () => {
    const phone = (lowered: boolean): CorrectivePayLine[] => [{ key: 'field:45', label: 'Phone reimbursement', kind: 'non_taxable_addition',
      source: 'payroll_field', recorded: 110, corrected: lowered ? 105 : 110, follows_pay: true }];
    mockLines({ extraLines: phone });
    const { user } = setup(ownerItem);
    await screen.findByText('Extra pay on this paycheck');
    expect((screen.getByLabelText('Phone reimbursement') as HTMLInputElement).disabled).toBe(true);
    expect(screen.getByText('Not taxed · a percentage of pay')).toBeTruthy();
    await lowerBonus(user);
    expect(await screen.findByText('Phone reimbursement changes too, because it’s a percentage of pay.')).toBeTruthy();
    expect(screen.getByText('Phone reimbursement', { selector: 'span' }).parentElement!.textContent).toContain('$105');
    await user.type(screen.getByLabelText(/Reason/), 'Bonus should match the capped 401(k)');
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    expect(api.issue).toHaveBeenCalledWith(12, expect.objectContaining({ corrected_inputs: { pay_lines: [{ key: 'adjustment:0', amount: '500' }] } }), expect.any(Function));
  });

  it('a box put back to what it showed is no longer an edit, so someone else’s correction of it stays', async () => {
    mockLines();
    const { user } = setup(ownerItem);
    await screen.findByText('Extra pay on this paycheck');
    const allowance = screen.getByLabelText('Car allowance') as HTMLInputElement;
    await waitFor(() => expect(allowance.value).toBe('300'));
    await user.clear(allowance); await user.type(allowance, '320');
    await user.clear(allowance); await user.type(allowance, '300');
    // Someone else lowers the allowance to $600 meanwhile.
    recordedNow.allowance = 600;
    await lowerBonus(user);
    await screen.findByText('Take-home pay goes down by $350.00. No payment will be issued.');
    await waitFor(() => expect(allowance.value).toBe('600'));
    expect(api.preview).toHaveBeenLastCalledWith(12, expect.objectContaining({ corrected_inputs: { pay_lines: [{ key: 'adjustment:0', amount: '500' }] } }));
  });

  it('leaves tips nobody touched here to what is recorded when someone else corrects them', async () => {
    mockLines();
    const { user } = setup(ownerItem);
    const tips = screen.getByLabelText('Reported tips') as HTMLInputElement;
    await waitFor(() => expect(tips.value).toBe('0'));
    recordedNow.tips = 20;
    await lowerBonus(user);
    await screen.findByText('Take-home pay goes down by $350.00. No payment will be issued.');
    await waitFor(() => expect(tips.value).toBe('20'));
    for (const [, request] of api.preview.mock.calls.slice(1)) expect(request.corrected_inputs).not.toHaveProperty('reported_tips');
  });

  it('refuses a minus sign in a line instead of turning -100 into 100', async () => {
    mockLines();
    setup(ownerItem);
    await screen.findByText('Extra pay on this paycheck');
    const bonus = screen.getByLabelText('Bonus') as HTMLInputElement;
    await waitFor(() => expect(bonus.value).toBe('1000'));
    api.preview.mockClear();
    fireEvent.focus(bonus);
    fireEvent.change(bonus, { target: { value: '-100' } });
    expect(await screen.findByText('Bonus can’t be less than zero.')).toBeTruthy();
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 400)); });
    expect(api.preview.mock.calls.some(([, request]) => request.corrected_inputs.pay_lines?.length)).toBe(false);
    expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('says what kind each line is when two lines have the same name, and the note when the kind is the same too', async () => {
    const twins = (): CorrectivePayLine[] => [
      { key: 'adjustment:1', label: 'Bonus', kind: 'non_taxable_addition', source: 'payroll_adjustment', recorded: 50, corrected: 50 },
      { key: 'adjustment:2', label: 'Car allowance', kind: 'non_taxable_addition', source: 'payroll_adjustment', recorded: 20, corrected: 20, note: 'Parking' },
    ];
    mockLines({ extraLines: twins });
    setup(ownerItem);
    await screen.findByText('Extra pay on this paycheck');
    expect(screen.getByLabelText('Bonus (taxed)')).toBeTruthy();
    expect(screen.getByLabelText('Bonus (not taxed)')).toBeTruthy();
    expect(screen.getByLabelText('Car allowance (not taxed, Parking)')).toBeTruthy();
    // On screen too, not only for screen readers.
    expect(screen.getByText('Bonus (taxed)')).toBeTruthy();
    expect(screen.getByText('Bonus (not taxed)')).toBeTruthy();
    expect(screen.getByText('Car allowance (not taxed, Parking)')).toBeTruthy();
    expect(screen.queryByText('Bonus')).toBeNull();
  });

  it('names the recurring field and the pay-period adjustment when two lines have the same name', async () => {
    const field = (): CorrectivePayLine[] => [{ key: 'field:46', label: 'Bonus', kind: 'taxable_addition', source: 'payroll_field',
      recorded: 120, corrected: 120, origin: 'recurring field' }];
    mockLines({ extraLines: field, bonusOrigin: 'pay-period adjustment' });
    setup(ownerItem);
    await screen.findByText('Extra pay on this paycheck');
    expect((screen.getByLabelText('Bonus (pay-period adjustment)') as HTMLInputElement).value).toBe('1000');
    expect((screen.getByLabelText('Bonus (recurring field)') as HTMLInputElement).value).toBe('120');
    expect(screen.getByText('Bonus (pay-period adjustment)')).toBeTruthy();
    expect(screen.getByText('Bonus (recurring field)')).toBeTruthy();
  });

  // $100 recorded; this person types $150 while someone else corrects it to
  // $150; then that person raises it to $200. The box must follow to $200,
  // never send $150 again, and only review what the server really previewed.
  it('stops counting a box as edited once what it asks for is recorded, and keeps a later correction of it ($100, $150, $200)', async () => {
    let recordedBonus = 100;
    api.preview.mockImplementation((_period, request) => {
      const sent = request.corrected_inputs.pay_lines?.[0]?.amount;
      const amount = sent === undefined ? recordedBonus : Number(sent);
      const changed = Math.abs(amount - recordedBonus) > 0.005;
      const recorded = owner(4000, 6000);
      return Promise.resolve({ original: owner(4000, 6000), recorded, corrected: recorded,
        deltas: changed ? { gross_pay: amount - recordedBonus, net_pay: (amount - recordedBonus) * 0.7 } : { gross_pay: 0, net_pay: 0 },
        meta: { ...preview(80).meta, review_digest: 'c'.repeat(64), will_generate_check: changed && amount > recordedBonus, is_zero_change: !changed,
          pay_lines: [bonusLine(recordedBonus, amount)] } } as CorrectivePaycheckPreview);
    });
    const { user } = setup(ownerItem);
    await screen.findByText('Extra pay on this paycheck');
    const bonus = screen.getByLabelText('Bonus') as HTMLInputElement;
    await waitFor(() => expect(bonus.value).toBe('100'));
    recordedBonus = 150;
    await user.clear(bonus); await user.type(bonus, '150');
    await waitFor(() => expect(api.preview).toHaveBeenCalledWith(12, expect.objectContaining({ corrected_inputs: { pay_lines: [{ key: 'adjustment:0', amount: '150' }] } })));
    // The server previewed the $150 request, but $150 is now recorded, so the
    // window sends nothing for the line and previews that before showing it.
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(12, expect.objectContaining({ corrected_inputs: {} })));
    await screen.findByText('The corrected inputs match the recorded amounts — nothing to issue.');

    recordedBonus = 200;
    const before = api.preview.mock.calls.length;
    await user.click(screen.getByRole('button', { name: 'Refresh correction preview' }));
    await waitFor(() => expect(bonus.value).toBe('200'));
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 400)); });
    for (const [, request] of api.preview.mock.calls.slice(before)) expect(request.corrected_inputs).toEqual({});
    expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('keeps another person’s later correction of a different line, and of hours, when this window changes one line', async () => {
    mockLines();
    const { user } = setup(ownerItem);
    await screen.findByText('Extra pay on this paycheck');
    const bonus = screen.getByLabelText('Bonus') as HTMLInputElement;
    await waitFor(() => expect(bonus.value).toBe('1000'));
    expect((screen.getByLabelText('Car allowance') as HTMLInputElement).value).toBe('300');
    // Someone else corrects the allowance and the hours while this window is open.
    recordedNow.allowance = 600; recordedNow.hours = 4;
    await user.clear(bonus); await user.type(bonus, '500');
    await screen.findByText('Take-home pay goes down by $350.00. No payment will be issued.');
    for (const [, request] of api.preview.mock.calls.slice(1)) {
      expect(request.corrected_inputs).toEqual({ pay_lines: [{ key: 'adjustment:0', amount: '500' }] });
    }
    // Boxes nobody touched here follow what is recorded now.
    await waitFor(() => expect((screen.getByLabelText('Car allowance') as HTMLInputElement).value).toBe('600'));
    expect((screen.getByLabelText('Regular hours') as HTMLInputElement).value).toBe('4');
    await user.type(screen.getByLabelText(/Reason/), 'Bonus should match the capped 401(k)');
    await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
    expect(api.issue).toHaveBeenCalledWith(12, expect.objectContaining({ corrected_inputs: { pay_lines: [{ key: 'adjustment:0', amount: '500' }] } }), expect.any(Function));
  });

  it('says take-home pay doesn’t change without any word about getting money back', async () => {
    api.preview.mockImplementation((_period, request) => {
      const base = preview(80);
      const changed = request.corrected_inputs.hours_worked === 81;
      return Promise.resolve({ ...base, corrected: changed ? { ...base.recorded!, hours_worked: 81 } : base.recorded!,
        deltas: { gross_pay: 0, net_pay: 0 }, meta: { ...base.meta, review_digest: 'e'.repeat(64), will_generate_check: false, is_zero_change: !changed } });
    });
    const { user } = setup();
    const input = screen.getByLabelText('Regular hours') as HTMLInputElement;
    await waitFor(() => expect(input.value).toBe('80'));
    await user.clear(input); await user.type(input, '81');
    const heading = await screen.findByText('Take-home pay doesn’t change. No payment will be issued.');
    expect(heading.parentElement!.textContent).not.toMatch(/overpa|recover|get it back/i);
  });

  describe('a pay cut dated in a later quarter', () => {
    const marchPeriod = { ...period, start_date: '2024-03-10', end_date: '2024-03-23', pay_date: '2024-03-28' } as PayPeriod;
    const amendment = { quarter: 'Q1 2024', path: '/app/form-941x?company_id=6' };
    const refusal = 'This correction lowers taxable wages, so its pay date must be in the same quarter as the paycheck it corrects ' +
      '(Jan 1, 2024 to Mar 31, 2024), because Form 941 counts wages by the date they\'re paid. Use a pay date from Mar 28, 2024 to Mar 31, 2024.';
    function mockQuarter(filed: boolean) {
      mockLines();
      const base = api.preview.getMockImplementation()!;
      api.preview.mockImplementation((periodId, request) => {
        const lowering = !!request.corrected_inputs.pay_lines?.length;
        if (lowering && request.pay_date > '2024-03-31') {
          return Promise.reject(Object.assign(new Error(refusal), { data: { error: refusal, code: 'pay_date_outside_quarter',
            suggested_pay_date: '2024-03-31', form_941_amendment: filed ? amendment : null } }));
        }
        return (base(periodId, request) as Promise<CorrectivePaycheckPreview>).then(result => lowering && filed
          ? { ...result, meta: { ...result.meta, form_941_amendment: amendment } } : result);
      });
    }
    beforeEach(() => { vi.setSystemTime(new Date('2024-04-05T02:00:00Z')); });

    it('moves the default pay date into the paycheck’s quarter and says why', async () => {
      mockQuarter(false);
      const { user } = setup(ownerItem, marchPeriod);
      const payDate = screen.getByLabelText(/Corrective check pay date/) as HTMLInputElement;
      expect(payDate.value).toBe('2024-04-05');
      await lowerBonus(user);
      await screen.findByText('Take-home pay goes down by $350.00. No payment will be issued.');
      expect(payDate.value).toBe('2024-03-31');
      expect(screen.getByText('Set to Mar 31, 2024: a correction that lowers taxable wages is dated in the same quarter as the paycheck it corrects.')).toBeTruthy();
      expect(screen.queryByText(refusal)).toBeNull();
      await user.type(screen.getByLabelText(/Reason/), 'Bonus should match the capped 401(k)');
      await user.click(screen.getByRole('button', { name: 'Issue corrective paycheck' }));
      expect(api.issue).toHaveBeenCalledWith(12, expect.objectContaining({ pay_date: '2024-03-31' }), expect.any(Function));
    });

    it('refuses a date staff picked in another quarter, offers the date that works, and links to Form 941-X when that 941 is filed', async () => {
      mockQuarter(true);
      const { user, onOpenChange } = setup(ownerItem, marchPeriod);
      const payDate = screen.getByLabelText(/Corrective check pay date/) as HTMLInputElement;
      fireEvent.change(payDate, { target: { value: '2024-04-10' } });
      await lowerBonus(user);
      expect(await screen.findByText(refusal)).toBeTruthy();
      expect(payDate.value).toBe('2024-04-10');
      const link = screen.getByRole('link', { name: 'Open Form 941-X corrections' });
      expect(link.getAttribute('href')).toBe('/app/form-941x?company_id=6');
      // A new tab, so the correction being typed isn't lost.
      expect(link.getAttribute('target')).toBe('_blank');
      expect(link.getAttribute('rel')).toBe('noopener noreferrer');
      expect(link.parentElement!.textContent).toContain('(opens in a new tab)');
      await user.click(link);
      expect(onOpenChange).not.toHaveBeenCalledWith(false);
      expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);

      await user.click(screen.getByRole('button', { name: 'Use Mar 31, 2024' }));
      await screen.findByText('Take-home pay goes down by $350.00. No payment will be issued.');
      expect(payDate.value).toBe('2024-03-31');
      const note = screen.getByText(/The app shows the Q1 2024 Form 941 as filed\./);
      expect(note.textContent).toContain('so that 941 must be amended with a Form 941-X too.');
      expect(screen.getByRole('link', { name: 'Open Form 941-X corrections' }).getAttribute('href')).toBe('/app/form-941x?company_id=6');
    });
  });

  // The server's review covers the pay date: Issue waits for a preview of
  // the date on screen and sends that same date.
  it('enables Issue only for a preview of the pay date on screen', async () => {
    mockLines();
    const { user } = setup(ownerItem);
    await lowerBonus(user);
    await screen.findByText('Take-home pay goes down by $350.00. No payment will be issued.');
    await user.type(screen.getByLabelText(/Reason/), 'Bonus should match the capped 401(k)');
    const issue = screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement;
    await waitFor(() => expect(issue.disabled).toBe(false));
    const base = api.preview.getMockImplementation()!;
    let release: () => void = () => {};
    api.preview.mockImplementation((periodId, request) => new Promise(resolve => { release = () => resolve(base(periodId, request)); }));
    fireEvent.change(screen.getByLabelText(/Corrective check pay date/), { target: { value: '2024-01-26' } });
    expect(issue.disabled).toBe(true);
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(12, expect.objectContaining({ pay_date: '2024-01-26' })));
    expect(issue.disabled).toBe(true);
    await act(async () => { release(); });
    await waitFor(() => expect(issue.disabled).toBe(false));
    await user.click(issue);
    expect(api.issue).toHaveBeenCalledWith(12, expect.objectContaining({ pay_date: '2024-01-26' }), expect.any(Function));
  });

  it('refuses a third decimal place before asking the server', async () => {
    mockLines();
    const { user } = setup(ownerItem);
    await screen.findByText('Extra pay on this paycheck');
    const bonus = screen.getByLabelText('Bonus') as HTMLInputElement;
    await waitFor(() => expect(bonus.value).toBe('1000'));
    api.preview.mockClear();
    fireEvent.change(bonus, { target: { value: '500.005' } });
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 400)); });
    expect(api.preview.mock.calls.some(([, request]) => request.corrected_inputs.pay_lines?.[0]?.amount === '500.005')).toBe(false);
    expect((screen.getByRole('button', { name: 'Issue corrective paycheck' }) as HTMLButtonElement).disabled).toBe(true);
    void user;
  });
});
