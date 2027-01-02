// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CompanyListItem, PayScheduleSettingsResponse, payScheduleSettingsApi } from '@/services/api';
import { PayScheduleSettings } from './PayScheduleSettings';

type ScheduleUpdate = Parameters<typeof payScheduleSettingsApi.update>[0];
const mocks = vi.hoisted(() => ({
  activeCompany: null as CompanyListItem | null,
  activeCompanyId: 2 as number | null,
  companyLoading: false,
  authLoading: false,
  isSuperAdmin: false,
  capabilities: ['manage_client_configuration'],
  get: vi.fn<(params?: { effective_on?: string }, options?: { signal?: AbortSignal }) => Promise<PayScheduleSettingsResponse>>(),
  update: vi.fn<(data: ScheduleUpdate) => Promise<PayScheduleSettingsResponse>>(),
  paydayCalendar: vi.fn((): Promise<unknown> => Promise.resolve({ payday_calendar: null, reason: 'No automatic pay schedule is set up.' })),
  paydayPreview: vi.fn((): Promise<unknown> => Promise.resolve({ current_paydays: [], proposed_paydays: [], reason: null })),
  upcomingPaydays: vi.fn((): Promise<unknown> => Promise.resolve({ upcoming_paydays: [], firm_ops_enabled: false, reason: 'No automatic pay schedule is set up.' })),
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  isLoading: mocks.authLoading,
  isSuperAdmin: mocks.isSuperAdmin,
  hasCapability: (capability: string) => mocks.capabilities.includes(capability),
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeCompany: mocks.activeCompany && { ...mocks.activeCompany, client_capabilities: mocks.capabilities }, activeCompanyId: mocks.activeCompanyId, loading: mocks.companyLoading,
}) }));
vi.mock('@/lib/useStepUpPost', () => ({ useStepUpPut: () => vi.fn() }));
vi.mock('@/services/api', () => ({ payScheduleSettingsApi: { get: mocks.get, update: (data: ScheduleUpdate) => mocks.update(data), paydayCalendar: mocks.paydayCalendar, upcomingPaydays: mocks.upcomingPaydays, paydayPreview: mocks.paydayPreview } }));

function company(overrides: Partial<CompanyListItem> = {}): CompanyListItem {
  return {
    id: 2, organization_id: 1, name: 'QA Schedule Workspace', active: true,
    active_employees: 1, total_employees: 1, pay_frequency: 'biweekly', historical_payroll_enabled: false,
    payroll_environment: 'migration_rehearsal', test_workspace: true, test_workspace_purpose: 'sandbox',
    workspace_can_write: true, workspace_write_permissions: { payroll_operations: true, manage_client_configuration: true },
    ...overrides,
  };
}
const retainedSettings: PayScheduleSettingsResponse = { pay_schedule_settings: {
  pay_schedule: {
    id: 11, effective_on: '2026-01-01', frequency: 'biweekly', period_rule: 'biweekly',
    period_start_weekday: 1, period_anchor_date: '2026-01-05', pay_date_rule: 'days_after_period_end',
    pay_date_offset_days: 5, payroll_cutoff_days_before: 7, time_tracking_cutoff_rule: 'before_pay_date',
    time_tracking_cutoff_days: 7, payroll_cutoff_at_minutes: 1020, timezone: 'Pacific/Guam',
    source: 'operator_confirmed', confirmation_status: 'confirmed', notes: 'Original employer confirmation',
  },
  workweek: {
    id: 12, effective_on: '2026-01-01', starts_on_weekday: 0, starts_at_minutes: 0,
    timezone: 'Pacific/Guam', source: 'operator_confirmed', confirmation_status: 'confirmed',
    notes: 'Original employer confirmation',
  },
} };
function savedSettings(data: ScheduleUpdate): PayScheduleSettingsResponse {
  return { pay_schedule_settings: {
    pay_schedule: { ...retainedSettings.pay_schedule_settings.pay_schedule, ...data.pay_schedule, id: 13, effective_on: data.effective_on },
    workweek: { ...retainedSettings.pay_schedule_settings.workweek, ...data.workweek, id: 14, effective_on: data.effective_on },
  } };
}
function withEffectiveRule(
  response: PayScheduleSettingsResponse,
  params?: { effective_on?: string },
): PayScheduleSettingsResponse {
  if (!params?.effective_on) return response;
  const fallbackRule = response.pay_schedule_settings.payday_rule ?? {
    rule: 'keep_in_calendar_year' as const,
    rule_label: 'Previous business day, keeping the pay count in the calendar year',
    calendar: 'fed_and_guam' as const,
  };
  return {
    pay_schedule_settings: {
      ...response.pay_schedule_settings,
      payday_rule_at_effective_on: response.pay_schedule_settings.payday_rule_at_effective_on ?? fallbackRule,
    },
  };
}
async function waitForSaveReady() {
  await waitFor(() => expect(screen.getByRole('button', { name: 'Confirm & save schedule' }).matches(':disabled')).toBe(false));
}
/** A confirmed schedule is a short summary until someone asks to change it. */
async function openForm() {
  await waitFor(() => expect(screen.queryByLabelText('Pay frequency') ?? screen.queryByRole('button', { name: 'Change schedule or workweek' })).toBeTruthy());
  const open = screen.queryByRole('button', { name: 'Change schedule or workweek' });
  if (open) fireEvent.click(open);
}
/** A confirmed schedule saves only once something changed; a fresh note is the smallest change. */
function recordConfirmation() {
  change('Who told you this?', 'Checked again with the owner');
}
async function openPage() {
  const view = render(<PayScheduleSettings />);
  await openForm();
  await screen.findByLabelText('Pay frequency');
  return view;
}
function change(label: string, value: string) {
  fireEvent.change(screen.getByLabelText(label), { target: { value } });
}
function assertReadOnly() {
  const group = screen.getByRole('group', { name: 'Pay schedule and legal workweek configuration' });
  const fields = group.querySelectorAll('input,select,textarea');
  expect(fields.length).toBeGreaterThan(8);
  // Native disabled fieldsets disable descendants even when .disabled is false.
  for (const field of fields) expect(field.matches(':disabled')).toBe(true);
  expect(screen.getByRole('button', { name: 'Confirm & save schedule' }).matches(':disabled')).toBe(true);
  expect(screen.getByRole('button', { name: 'Cancel' }).matches(':disabled')).toBe(false);
  expect(screen.getByText('Read-only schedule.')).toBeTruthy();
}

beforeEach(() => {
  vi.clearAllMocks();
  mocks.get.mockReset();
  mocks.update.mockReset();
  mocks.activeCompany = company();
  mocks.activeCompanyId = 2;
  mocks.companyLoading = false;
  mocks.authLoading = false;
  mocks.isSuperAdmin = false;
  mocks.capabilities = ['manage_client_configuration'];
  mocks.get.mockImplementation(async (params) => withEffectiveRule(retainedSettings, params));
  mocks.update.mockImplementation(async (data) => savedSettings(data));
});
afterEach(cleanup);

describe('pay schedule effective configuration access', () => {
  it('shows the year\'s moved paydays, the rule and the 27th-check flag', async () => {
    mocks.get.mockResolvedValue({ pay_schedule_settings: { ...retainedSettings.pay_schedule_settings,
      payday_rule: { rule: 'keep_in_calendar_year', rule_label: 'Previous business day, keeping the pay count in the calendar year', calendar: 'fed_and_guam' } } });
    mocks.paydayCalendar.mockResolvedValueOnce({ payday_calendar: {
      year: 2026, frequency: 'biweekly', rule: 'keep_in_calendar_year', rule_label: 'x', calendar: 'fed_and_guam',
      count: 27, scheduled_count: 26, expected_count: 26, schedule_effective_on: '2026-01-01', schedule_ends_on: null,
      flags: [{ code: 'extra_payday', year: 2026, count: 27, expected: 26, message: '2026 has 27 biweekly pay dates instead of 26.', salary_choice: 'Salaried pay is not changed automatically.' }],
      pay_dates: [
        { scheduled_on: '2026-07-03', pay_on: '2026-07-02', status: 'shifted', reason: 'Fri Jul 3, 2026 is Independence Day (observed), a bank holiday. Moved to the previous business day.' },
        { scheduled_on: '2026-07-17', pay_on: '2026-07-17', status: 'on_schedule', reason: null },
      ],
    } });
    await openPage();
    expect(await screen.findByText('2026 has 27 biweekly pay dates instead of 26.')).toBeTruthy();
    expect(screen.getByText(/Salaried pay is not changed automatically/)).toBeTruthy();
    expect(screen.getByText(/Rule: Previous business day, keeping the pay count/)).toBeTruthy();
    const list = screen.getByRole('list', { name: 'Paydays the rule affects in 2026' });
    expect(list.querySelectorAll('li')).toHaveLength(1);
    expect(screen.getByText(/Independence Day \(observed\)/)).toBeTruthy();
  });

  it('confirms a backdated workweek without submitting payroll cadence edits', async () => {
    const user = userEvent.setup();
    await openPage();

    change('Effective date', '2026-08-02');
    change('Pay frequency', 'semimonthly');
    change('Who told you this?', 'Employer confirmed Sunday midnight');
    await user.click(screen.getByRole('button', { name: 'Confirm workweek only' }));

    expect(mocks.update).toHaveBeenCalledWith({
      effective_on: '2026-08-02',
      workweek_only: true,
      workweek: { starts_on_weekday: 0, starts_at_minutes: 0, timezone: 'Pacific/Guam', notes: 'Employer confirmed Sunday midnight' },
    });
    expect(await screen.findByText(/Workweek confirmed from Aug 2, 2026/)).toBeTruthy();
  });
  it('lets a reviewer read saved values and Cancel while blocking native edits and Save', async () => {
    mocks.activeCompany = company({ workspace_can_write: false, workspace_write_permissions: { payroll_operations: false, manage_client_configuration: false } });
    const user = userEvent.setup();
    await openPage();
    assertReadOnly();
    expect((screen.getByLabelText('Pay frequency') as HTMLSelectElement).value).toBe('biweekly');
    expect((screen.getByLabelText('Known period start date') as HTMLInputElement).value).toBe('2026-01-05');
    expect((screen.getByLabelText('Time of day (Guam)') as HTMLInputElement).value).toBe('17:00');
    expect((screen.getByLabelText('Who told you this?') as HTMLTextAreaElement).value).toBe('Original employer confirmation');
    expect(screen.getByText(/You have read-only access to this workspace/)).toBeTruthy();
    await user.selectOptions(screen.getByLabelText('Pay frequency'), 'weekly');
    await user.type(screen.getByLabelText('Who told you this?'), ' accidental edit');
    expect((screen.getByLabelText('Pay frequency') as HTMLSelectElement).value).toBe('biweekly');
    expect((screen.getByLabelText('Who told you this?') as HTMLTextAreaElement).value).toBe('Original employer confirmation');
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    expect(mocks.update).not.toHaveBeenCalled();
    await user.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(mocks.get).toHaveBeenCalledTimes(1);
    expect(mocks.update).not.toHaveBeenCalled();
    expect(screen.getByRole('heading', { name: 'Pay schedule & workweek' })).toBeTruthy();
  });

  it('renders only a plain read-only summary, history notice when relevant, and payday calendar for ordinary staff without configuration capability', async () => {
    mocks.activeCompany = company({ test_workspace: false, payroll_environment: 'live' });
    mocks.capabilities = ['payroll_operations'];
    mocks.get.mockResolvedValue({
      pay_schedule_settings: {
        ...retainedSettings.pay_schedule_settings,
        payday_rule: {
          rule: 'keep_in_calendar_year',
          rule_label: 'Previous business day, keeping the pay count in the calendar year',
          calendar: 'fed_and_guam',
        },
        open_calculated_history_runs: [],
      },
    });
    render(<PayScheduleSettings />);
    expect(await screen.findByText('Biweekly: periods start on Monday, paid 5 days after the period ends.')).toBeTruthy();
    expect(screen.getByText('Pay schedule effective Jan 1, 2026.')).toBeTruthy();
    expect(screen.getByText('Overtime workweek starts on Sunday. Workweek effective Jan 1, 2026.')).toBeTruthy();
    expect(screen.getByText('Read-only schedule.')).toBeTruthy();
    expect(screen.getByText('Paydays on weekends and bank holidays')).toBeTruthy();
    expect(screen.queryByRole('group', { name: 'Pay schedule and legal workweek configuration' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Confirm & save schedule' })).toBeNull();
    expect(screen.queryByLabelText('Effective date')).toBeNull();
    expect(mocks.get).toHaveBeenCalledTimes(1);
    expect(mocks.update).not.toHaveBeenCalled();
  });

  it.each([
    { label: 'payroll operator without configuration grant', setup: () => { mocks.activeCompany = company({ workspace_write_permissions: { payroll_operations: true, manage_client_configuration: false } }); } },
    { label: 'workspace with missing configuration grant', setup: () => { mocks.activeCompany = company({ workspace_write_permissions: { payroll_operations: true } }); } },
    { label: 'expired workspace', setup: () => { mocks.activeCompany = company({ test_workspace_expired: true }); } },
    { label: 'sealed workspace', setup: () => { mocks.activeCompany = company({ test_workspace_sealed_at: '2026-01-01T00:00:00Z' }); } },
    { label: 'preserved backup', setup: () => { mocks.activeCompany = company({ test_workspace_purpose: 'backup_snapshot' }); } },
    { label: 'explicitly read-only ordinary client', setup: () => { mocks.activeCompany = company({ test_workspace: false, payroll_environment: 'live', test_workspace_read_only: true }); } },
    { label: 'loading auth', setup: () => { mocks.authLoading = true; } },
    { label: 'loading company', setup: () => { mocks.companyLoading = true; } },
    { label: 'missing company', setup: () => { mocks.activeCompany = null; } },
    { label: 'missing selected company ID', setup: () => { mocks.activeCompanyId = null; } },
    { label: 'mismatched company', setup: () => { mocks.activeCompany = company({ id: 9 }); } },
  ])('fails closed for $label while retaining read access', async ({ setup }) => {
    setup();
    await openPage();
    assertReadOnly();
    expect(mocks.get).toHaveBeenCalledTimes(1);
    expect(mocks.update).not.toHaveBeenCalled();
  });

  it.each(['workspace administrator', 'ordinary live manager'])('preserves an authorized %s combined schedule/workweek save', async (kind) => {
    if (kind === 'ordinary live manager') mocks.activeCompany = company({ test_workspace: false, payroll_environment: 'live', workspace_can_write: undefined, workspace_write_permissions: undefined });
    const user = userEvent.setup();
    await openPage();
    expect(screen.queryByText('Read-only schedule.')).toBeNull();
    expect(screen.getByLabelText('Pay frequency').matches(':disabled')).toBe(false);
    expect(screen.getByLabelText('Start time (Guam)').matches(':disabled')).toBe(true);
    change('Effective date', '2099-02-01');
    change('Pay frequency', 'weekly');
    change('How pay periods are set', 'weekly');
    change('Days after period end', '3');
    change('Last day to send hours', 'after_previous_regular_payday');
    change('Calendar days after', '2');
    change('Time of day (Guam)', '16:30');
    change('Workweek starts on', '3');
    change('Who told you this?', 'Confirmed revised employer agreement');
    await waitForSaveReady();
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await screen.findByText(/^Saved\. This schedule and workweek start .+\. Payrolls already made didn’t change\.$/);
    expect(mocks.update).toHaveBeenCalledExactlyOnceWith({
      effective_on: '2099-02-01',
      pay_schedule: {
        frequency: 'weekly', period_rule: 'weekly', period_start_weekday: 1, period_anchor_date: null,
        pay_date_rule: 'days_after_period_end', pay_date_offset_days: 3, payroll_cutoff_days_before: 7,
        time_tracking_cutoff_rule: 'after_previous_regular_payday', time_tracking_cutoff_days: 2,
        payroll_cutoff_at_minutes: 990, timezone: 'Pacific/Guam', notes: 'Confirmed revised employer agreement',
      },
      workweek: { starts_on_weekday: 3, starts_at_minutes: 0, timezone: 'Pacific/Guam', notes: 'Confirmed revised employer agreement' },
    });
  });


  it('rejects retained and newly entered AIRE paydays below two days', async () => {
    const current = structuredClone(retainedSettings);
    current.pay_schedule_settings.aire_connected = true;
    current.pay_schedule_settings.pay_schedule.pay_date_offset_days = 0;
    mocks.get.mockImplementation(async (params) => withEffectiveRule(current, params));
    await openPage();
    recordConfirmation();
    await waitForSaveReady();

    expect(screen.getByText(/Enter 2–7 calendar days/)).toBeTruthy();
    const save = screen.getByRole('button', { name: 'Confirm & save schedule' });
    fireEvent.click(save);
    expect(await screen.findByText('AIRE needs payday at least 2 days after period end.')).toBeTruthy();
    expect(mocks.update).not.toHaveBeenCalled();

    change('Days after period end', '3');
    const cutoff = screen.getByLabelText<HTMLInputElement>('Calendar days before').value;
    const offset = screen.getByLabelText<HTMLInputElement>('Days after period end');
    fireEvent.focus(offset);
    change('Days after period end', '1');
    fireEvent.blur(offset);
    fireEvent.click(save);
    expect(offset.value).toBe('1');
    expect(screen.getByLabelText<HTMLInputElement>('Calendar days before').value).toBe(cutoff);
    expect(await screen.findByText('AIRE needs payday at least 2 days after period end.')).toBeTruthy();
    expect(mocks.update).not.toHaveBeenCalled();

    change('Days after period end', '2');
    fireEvent.click(save);
    await waitFor(() => expect(mocks.update).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
      pay_schedule: expect.objectContaining({ pay_date_offset_days: 2 }),
    })));
  });

  it('switches a legacy AIRE schedule to a lock after period end and permits a reasoned super-admin exception', async () => {
    mocks.isSuperAdmin = true;
    const current = structuredClone(retainedSettings);
    current.pay_schedule_settings.aire_connected = true;
    Object.assign(current.pay_schedule_settings.pay_schedule, {
      pay_date_rule: 'semimonthly_15th_and_month_end', time_tracking_cutoff_rule: 'after_previous_regular_payday', time_tracking_cutoff_days: 7,
    });
    mocks.get.mockImplementation(async (params) => withEffectiveRule(current, params));
    await openPage();
    recordConfirmation();
    await waitForSaveReady();

    change('Pay-date rule', 'days_after_period_end');
    expect((screen.getByLabelText('Last day to send hours') as HTMLSelectElement).value).toBe('before_pay_date');
    expect((screen.getByLabelText('Calendar days before') as HTMLInputElement).value).toBe(String(Math.max(3, retainedSettings.pay_schedule_settings.pay_schedule.pay_date_offset_days ?? 0) - 1));
    change('Days after period end', '9');
    const button = screen.getByRole('button', { name: 'Confirm & save schedule' });
    fireEvent.click(button);
    expect(await screen.findByText('Enter a reason for the payday exception.')).toBeTruthy();
    expect(mocks.update).not.toHaveBeenCalled();

    change('Payday exception reason', 'Temporary funding schedule');
    change('Exception end date (optional)', '2099-08-30');
    fireEvent.click(button);
    await waitFor(() => expect(mocks.update).toHaveBeenCalledWith(expect.objectContaining({
      pay_schedule: expect.objectContaining({ pay_date_offset_days: 9, payday_exception_reason: 'Temporary funding schedule', payday_exception_ends_on: '2099-08-30' }),
    })));
  });

  it('preserves the same-company draft through permission loss and restoration without reloading or auto-saving', async () => {
    const user = userEvent.setup();
    const view = await openPage();
    recordConfirmation();
    await waitForSaveReady();
    const initialEffectiveOn = (screen.getByLabelText('Effective date') as HTMLInputElement).value;
    expect(mocks.get).toHaveBeenCalledTimes(2);
    expect(mocks.get).toHaveBeenNthCalledWith(1);
    expect(mocks.get).toHaveBeenNthCalledWith(2, { effective_on: initialEffectiveOn }, { signal: expect.any(AbortSignal) });
    change('Effective date', '2099-02-01');
    change('Who told you this?', 'Retained confirmation draft');
    change('Time of day (Guam)', '16:30');
    change('Workweek starts on', '3');
    mocks.activeCompany = company({ workspace_write_permissions: { payroll_operations: true, manage_client_configuration: false } });
    view.rerender(<PayScheduleSettings />);
    assertReadOnly();
    expect((screen.getByLabelText('Effective date') as HTMLInputElement).value).toBe('2099-02-01');
    expect((screen.getByLabelText('Who told you this?') as HTMLTextAreaElement).value).toBe('Retained confirmation draft');
    expect((screen.getByLabelText('Time of day (Guam)') as HTMLInputElement).value).toBe('16:30');
    expect((screen.getByLabelText('Workweek starts on') as HTMLSelectElement).value).toBe('3');
    expect(mocks.get).toHaveBeenCalledTimes(2);
    expect(mocks.update).not.toHaveBeenCalled();
    mocks.activeCompany = company();
    view.rerender(<PayScheduleSettings />);
    await waitForSaveReady();
    expect(mocks.update).not.toHaveBeenCalled();
    expect(mocks.get).toHaveBeenCalledTimes(3);
    expect(mocks.get).toHaveBeenNthCalledWith(1);
    expect(mocks.get).toHaveBeenNthCalledWith(2, { effective_on: initialEffectiveOn }, { signal: expect.any(AbortSignal) });
    expect(mocks.get).toHaveBeenNthCalledWith(3, { effective_on: '2099-02-01' }, { signal: expect.any(AbortSignal) });
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0]).toMatchObject({ effective_on: '2099-02-01', pay_schedule: { notes: 'Retained confirmation draft', payroll_cutoff_at_minutes: 990 }, workweek: { starts_on_weekday: 3 } });
  });

  it.each([403, 422])('retains rejected draft and permits a deliberate retry after server%s', async (status) => {
    mocks.update.mockRejectedValueOnce(Object.assign(new Error(`Server ${status}: review schedule access or inputs`), { status }));
    const user = userEvent.setup();
    await openPage();
    change('Who told you this?', 'Draft retained after server rejection');
    change('Time of day (Guam)', '16:30');
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await screen.findByText(`Server ${status}: review schedule access or inputs`);
    expect((screen.getByLabelText('Who told you this?') as HTMLTextAreaElement).value).toBe('Draft retained after server rejection');
    expect((screen.getByLabelText('Time of day (Guam)') as HTMLInputElement).value).toBe('16:30');
    expect(screen.getByRole('button', { name: 'Confirm & save schedule' }).matches(':disabled')).toBe(false);
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(2));
    expect(mocks.update.mock.calls[1][0]).toEqual(mocks.update.mock.calls[0][0]);
  });

  it('blocks duplicate saving and edits while the one combined request is pending', async () => {
    let finish!: (response: PayScheduleSettingsResponse) => void;
    mocks.update.mockReturnValueOnce(new Promise((resolve) => { finish = resolve; }));
    const user = userEvent.setup();
    await openPage();
    recordConfirmation();
    await waitForSaveReady();
    await user.dblClick(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    expect(mocks.update).toHaveBeenCalledTimes(1);
    expect(screen.getByRole('button', { name: 'Saving…' }).matches(':disabled')).toBe(true);
    expect(screen.getByRole('button', { name: 'Cancel' }).matches(':disabled')).toBe(true);
    expect(screen.getByLabelText('Who told you this?').matches(':disabled')).toBe(true);
    await act(async () => { finish(savedSettings(mocks.update.mock.calls[0][0])); });
    // Saved: back to the summary, with nothing left to save by accident.
    expect(screen.queryByRole('button', { name: 'Confirm & save schedule' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Change schedule or workweek' })).toBeTruthy();
  });

  it.each([
    { label: 'short confirmation note', field: 'Who told you this?', value: '', message: 'Say who confirmed this schedule, or where it came from, under “Who told you this?”' },
    { label: 'missing biweekly anchor', field: 'Known period start date', value: '', message: 'Pick the first day of any two-week pay period you’re sure of.' },
    { label: 'wrong anchor weekday', field: 'Known period start date', value: '2026-01-06', message: 'The known period start date has to be a Monday.' },
    { label: 'invalid cutoff clock', field: 'Time of day (Guam)', value: '', message: 'Choose a valid Guam payroll cutoff time.' },
    { label: 'invalid cutoff interval', field: 'Calendar days before', value: '32', message: 'Choose a time-tracking cutoff between zero and 31 calendar days.' },
  ])('keeps existing validation for $label', async ({ field, value, message }) => {
    await openPage();
    change(field, value);
    // Save stays disabled until the effective-date baseline loads; clicking earlier does nothing.
    const save = screen.getByRole('button', { name: 'Confirm & save schedule' });
    await waitFor(() => expect(save.matches(':disabled')).toBe(false));
    fireEvent.click(save);
    expect(await screen.findByText(message)).toBeTruthy();
    expect(mocks.update).not.toHaveBeenCalled();
  });
});

describe('changing a confirmed schedule', () => {
  const payday = (start_date: string, end_date: string, pay_date: string, more = {}) => ({ start_date, end_date, pay_date, payroll_made: false, needs_decision: false, ...more });
  const preview = {
    current_paydays: [payday('2099-02-02', '2099-02-15', '2099-02-20', { payroll_made: true }), payday('2099-02-16', '2099-03-01', '2099-03-06')],
    proposed_paydays: [payday('2099-02-02', '2099-02-15', '2099-02-20', { payroll_made: true }), payday('2099-02-16', '2099-03-01', '2099-03-04')],
    reason: null,
  };

  it('stays a short summary with nothing to save until someone asks to change it', async () => {
    render(<PayScheduleSettings />);
    const open = await screen.findByRole('button', { name: 'Change schedule or workweek' });
    expect(screen.queryByLabelText('Pay frequency')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Confirm & save schedule' })).toBeNull();

    fireEvent.click(open);
    expect(screen.getByRole('button', { name: 'Confirm & save schedule' }).matches(':disabled')).toBe(true);
    expect(screen.getByText('Nothing to save yet.')).toBeTruthy();
    expect(mocks.paydayPreview).not.toHaveBeenCalled();

    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByLabelText('Pay frequency')).toBeNull();
  });

  it('shows the old and new paydays before saving, and marks the ones that move', async () => {
    mocks.paydayPreview.mockResolvedValue(preview);
    await openPage();
    change('Effective date', '2099-02-02');
    change('Days after period end', '3');

    const region = await screen.findByRole('region', { name: 'Paydays before and after this change' });
    const now = await within(region).findByRole('region', { name: 'Paydays now' });
    const next = within(region).getByRole('region', { name: 'Paydays if you save' });
    expect(within(region).getByText('These paydays will change')).toBeTruthy();
    expect(within(now).getAllByText('Goes away')).toHaveLength(1);
    expect(within(now).getByText('Goes away').closest('li')?.textContent).toContain('Mar 6, 2099');
    expect(within(next).getAllByText('New date')).toHaveLength(1);
    expect(within(next).getByText('New date').closest('li')?.textContent).toContain('Mar 4, 2099');
    expect(mocks.paydayPreview).toHaveBeenLastCalledWith(expect.objectContaining({
      effective_on: '2099-02-02', period_rule: 'biweekly', period_start_weekday: 1, period_anchor_date: '2026-01-05',
      pay_date_rule: 'days_after_period_end', pay_date_offset_days: 3,
    }), { signal: expect.any(AbortSignal) });
    expect(mocks.update).not.toHaveBeenCalled();
  });

  it.each([
    ['Calendar days before', '3', { time_tracking_cutoff_days: 3 }],
    ['Last day to send hours', 'after_previous_regular_payday', { time_tracking_cutoff_rule: 'after_previous_regular_payday' }],
  ])('previews a change to only "%s", which can move a payday off a closed day', async (label, value, sent) => {
    mocks.paydayPreview.mockResolvedValue(preview);
    await openPage();
    change(label, value);
    expect(await screen.findByRole('region', { name: 'Paydays before and after this change' })).toBeTruthy();
    await waitFor(() => expect(mocks.paydayPreview).toHaveBeenLastCalledWith(expect.objectContaining(sent), expect.anything()));
  });

  it('previews what a save would send, without the free text people typed', async () => {
    mocks.isSuperAdmin = true;
    const user = userEvent.setup();
    await openPage();
    change('Effective date', '2099-02-02');
    change('Days after period end', '9');
    change('Payday exception reason', 'Funding arrives late');
    change('Calendar days before', '3');
    change('Who told you this?', 'The owner, by phone');
    await waitFor(() => expect(mocks.paydayPreview).toHaveBeenLastCalledWith(expect.objectContaining({ pay_date_offset_days: 9, time_tracking_cutoff_days: 3 }), expect.anything()));
    const [[params]] = mocks.paydayPreview.mock.calls.slice(-1) as unknown as [[Record<string, unknown>]];
    await waitForSaveReady();
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    const { notes, payday_exception_reason: reason, ...sent } = mocks.update.mock.calls[0][0].pay_schedule as Record<string, unknown>;
    expect([notes, reason]).toEqual(['The owner, by phone', 'Funding arrives late']);
    // A blank end date is sent as blank, so the saved one isn't used in its place.
    expect(params).toEqual({ ...sent, effective_on: '2099-02-02', payday_non_business_day_rule: 'keep_in_calendar_year', payday_exception_ends_on: '' });
  });

  it('shows what is wrong with the days beside their box, and clears it once they change', async () => {
    const refusal = Object.assign(new Error('Enter a whole number of days from 0 to 7.'), { status: 422, data: { field: 'pay_date_offset_days' } });
    mocks.paydayPreview.mockRejectedValue(refusal);
    await openPage();
    change('Effective date', '2099-02-02');
    change('Days after period end', '-1');

    const box = screen.getByLabelText('Days after period end');
    await waitFor(() => expect(box.getAttribute('aria-invalid')).toBe('true'));
    expect(box.getAttribute('aria-describedby')?.split(' ').map(id => document.getElementById(id)?.textContent)[0]).toBe('Enter a whole number of days from 0 to 7.');
    // Said once: the preview only points back to the box.
    expect(screen.getAllByText('Enter a whole number of days from 0 to 7.')).toHaveLength(1);
    expect(screen.getByText('Fix the box marked in red above to see the new paydays.')).toBeTruthy();

    mocks.paydayPreview.mockResolvedValue(preview);
    change('Days after period end', '3');
    expect(screen.queryByText('Enter a whole number of days from 0 to 7.')).toBeNull();
    expect(box.getAttribute('aria-invalid')).toBeNull();
    expect(await screen.findByText('These paydays will change')).toBeTruthy();
  });

  it('says so when no payday moves, and says why when none can be worked out', async () => {
    mocks.paydayPreview.mockResolvedValue({ ...preview, proposed_paydays: preview.current_paydays });
    await openPage();
    change('Effective date', '2099-02-02');
    expect(await screen.findByText('These paydays stay the same')).toBeTruthy();

    mocks.paydayPreview.mockResolvedValue({ ...preview, proposed_paydays: [], reason: 'With pay dates set by hand, each payday is chosen when its payroll is made.' });
    change('Pay-date rule', 'manual');
    expect(await screen.findByText(/each payday is chosen when its payroll is made/)).toBeTruthy();
  });

  it('leaves the payday preview out when only the overtime week changes', async () => {
    await openPage();
    change('Workweek starts on', '3');
    await waitForSaveReady();
    expect(screen.queryByRole('region', { name: 'Paydays before and after this change' })).toBeNull();
  });
});

describe('C-01 firm schedule dates', () => {
  const firmSettings: PayScheduleSettingsResponse = { pay_schedule_settings: {
    ...retainedSettings.pay_schedule_settings,
    firm_ops_enabled: true,
    firm_deadline_defaults: { client_files_due_days_before_payday: 4, client_approval_due_days_before_payday: 2, max_days_before_payday: 31 },
    next_firm_schedule: {
      start_date: '2026-11-29', end_date: '2026-12-12', files_due_on: '2026-12-14', approval_due_on: '2026-12-16', pay_date: '2026-12-18',
      files_due_overridden: false, approval_due_overridden: false, warnings: [],
    },
  } };
  // The retained schedule pays every two weeks on Friday (Monday start, five days after the period ends).
  const fridayPaydays = (warnings: string[] = []) => ({
    upcoming_paydays: [
      { start_date: '2026-11-30', end_date: '2026-12-13', pay_date: '2026-12-18', files_due_on: '2026-12-14', approval_due_on: '2026-12-16', files_due_overridden: false, approval_due_overridden: false, warnings },
      { start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2027-01-01', files_due_on: '2026-12-28', approval_due_on: '2026-12-30', files_due_overridden: false, approval_due_overridden: false, warnings: [] },
    ],
    firm_ops_enabled: true, reason: null,
  });
  const withSchedule = (schedule: Partial<PayScheduleSettingsResponse['pay_schedule_settings']['pay_schedule']>): PayScheduleSettingsResponse => ({
    pay_schedule_settings: { ...firmSettings.pay_schedule_settings, pay_schedule: { ...firmSettings.pay_schedule_settings.pay_schedule, ...schedule } },
  });
  const select = (label: string) => screen.getByLabelText(label) as HTMLSelectElement;

  beforeEach(() => {
    mocks.upcomingPaydays.mockImplementation(() => Promise.resolve(fridayPaydays()));
  });

  it('says the deadlines come with the firm payroll tools, and never sends offsets, while payroll.firm_ops is off', async () => {
    const user = userEvent.setup();
    await openPage();
    expect(screen.getByText('Files due and Approve by')).toBeTruthy();
    expect(screen.getByText('These dates are off for this client.')).toBeTruthy();
    expect(screen.getByText(/also turns on payday reminders, the payday checklist, the Payroll runs board, worksheet autosave/)).toBeTruthy();
    expect(screen.getByText(/An owner or admin at your firm turns on “Run deadlines & cycle reminders” for this client/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open How this client runs' }).getAttribute('href')).toBe('/companies/2/operating-profile');
    expect(screen.queryByLabelText('Files due')).toBeNull();
    change('Effective date', '2099-02-01');
    change('Who told you this?', 'Confirmed revised employer agreement');
    await waitForSaveReady();
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0].pay_schedule).not.toHaveProperty('client_files_due_days_before_payday');
    expect(mocks.update.mock.calls[0][0].pay_schedule).not.toHaveProperty('client_approval_due_days_before_payday');
  });

  it('puts the deadlines first, offers weekdays for a Friday payday, previews the dates and saves ordered offsets', async () => {
    mocks.get.mockImplementation(async (params) => withEffectiveRule(firmSettings, params));
    const user = userEvent.setup();
    await openPage();
    const group = screen.getByRole('group', { name: 'Pay schedule and legal workweek configuration' });
    expect(group.firstElementChild?.textContent).toContain('Files due and Approve by');
    expect(screen.getByText(/These aren’t tax deposit dates/)).toBeTruthy();
    expect(select('Files due').value).toBe('');
    expect([...select('Files due').options].map(option => option.text).slice(0, 5)).toEqual([
      'Usual: Monday (4 days before payday)', 'Friday (payday itself)', 'Thursday (1 day before payday)', 'Wednesday (2 days before payday)', 'Tuesday (3 days before payday)',
    ]);
    expect([...select('Files due').options].some(option => option.text === 'Thursday the week before (8 days before payday)')).toBe(true);
    // Weekend days land on the Friday before, so they aren't offered as their own choice.
    expect([...select('Files due').options].map(option => option.text).filter(text => /^(Saturday|Sunday)/.test(text))).toEqual([]);
    // Coming paydays lists the saved dates, once. This card adds its own list only for a change.
    const deadlineCard = document.getElementById('client-deadlines') as HTMLElement;
    const coming = document.getElementById('coming-paydays') as HTMLElement;
    expect(await within(coming).findByText('Mon, Dec 14, 2026')).toBeTruthy();
    await new Promise(resolve => setTimeout(resolve, 400));
    expect(within(deadlineCard).queryByText('Mon, Dec 14, 2026')).toBeNull();

    change('Effective date', '2099-02-01');
    change('Who told you this?', 'Confirmed revised employer agreement');
    change('Files due', '1');
    await waitFor(() => expect(mocks.upcomingPaydays).toHaveBeenLastCalledWith(
      expect.objectContaining({ files_due_days: 1, approval_due_days: '', effective_on: '2099-02-01' }), expect.anything(),
    ));
    expect(await within(deadlineCard).findByText('Wed, Dec 16, 2026')).toBeTruthy();
    expect(within(deadlineCard).getByText('Fri, Dec 18, 2026')).toBeTruthy();
    await waitForSaveReady();
    fireEvent.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    expect(screen.getByText('Files due must be at least as many days before payday as Approve by.')).toBeTruthy();
    expect(mocks.update).not.toHaveBeenCalled();

    // Files by Tuesday, approve by Wednesday.
    change('Files due', '3');
    change('Approve by', '2');
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0].pay_schedule).toMatchObject({
      payroll_cutoff_days_before: 7, client_files_due_days_before_payday: 3, client_approval_due_days_before_payday: 2,
    });
  });

  it('keeps the schedule’s Friday payday when Christmas and New Year move two of four paydays to Thursday', async () => {
    // Weekly from Monday, paid five days after the period ends: Fridays.
    mocks.get.mockImplementation(async (params) => withEffectiveRule(withSchedule({ frequency: 'weekly', period_rule: 'weekly', period_anchor_date: null }), params));
    const row = (start: string, end: string, pay: string) => ({
      start_date: start, end_date: end, pay_date: pay, files_due_on: null, approval_due_on: null,
      files_due_overridden: false, approval_due_overridden: false, warnings: [],
    });
    mocks.upcomingPaydays.mockImplementation(() => Promise.resolve({
      upcoming_paydays: [
        row('2026-12-14', '2026-12-20', '2026-12-24'), // Fri Dec 25 is Christmas
        row('2026-12-21', '2026-12-27', '2026-12-31'), // Fri Jan 1 is New Year's Day
        row('2026-12-28', '2027-01-03', '2027-01-08'),
        row('2027-01-04', '2027-01-10', '2027-01-15'),
      ],
      firm_ops_enabled: true, reason: null,
    }));
    await openPage();
    expect((await screen.findAllByText('Thu, Dec 24, 2026')).length).toBeGreaterThan(0);
    expect(select('Files due').options[0].text).toBe('Usual: Monday (4 days before payday)');
    expect(screen.getAllByText('Payday is usually a Friday.').length).toBe(2);
  });

  it('names a deadline two weeks before payday as two weeks, not the week before', async () => {
    mocks.get.mockImplementation(async (params) => withEffectiveRule(withSchedule({ client_files_due_days_before_payday: 13, client_approval_due_days_before_payday: 8 }), params));
    await openPage();
    await screen.findAllByText('Mon, Dec 14, 2026');
    const files = select('Files due');
    expect(files.options[files.selectedIndex].text).toBe('Friday two weeks before (13 days before payday is a Saturday)');
    const approval = select('Approve by');
    expect(approval.options[approval.selectedIndex].text).toBe('Thursday the week before (8 days before payday)');
  });

  it('says why there are no dates when the server gives no reason', async () => {
    mocks.get.mockImplementation(async (params) => withEffectiveRule(firmSettings, params));
    mocks.upcomingPaydays.mockImplementation(() => Promise.resolve({ upcoming_paydays: [], firm_ops_enabled: true, reason: null }));
    await openPage();
    expect(await screen.findByText('No coming paydays are set yet.')).toBeTruthy();
    // Changing a date asks for a preview, which says the same.
    change('Files due', '3');
    await waitFor(() => expect(screen.getAllByText('No coming paydays are set yet.').length).toBe(2));
    expect(screen.queryByText(/Loading the coming dates|Loading coming paydays/)).toBeNull();
  });

  it('refreshes the deadline dates after a conflict reload, though the draft keeps the same days', async () => {
    mocks.get.mockImplementation(async (params) => withEffectiveRule(firmSettings, params));
    mocks.update.mockImplementationOnce(async () => { throw Object.assign(new Error('Conflict'), { status: 409 }); });
    // The draft's days match the saved ones, so the card reads the saved dates (no offsets, no effective date).
    const previewCalls = () => (mocks.upcomingPaydays.mock.calls as unknown as [{ count: number; effective_on?: string }][])
      .filter(([params]) => params.count === 4).length;
    const user = userEvent.setup();
    await openPage();
    change('Effective date', '2099-02-01');
    change('Who told you this?', 'Confirmed revised employer agreement');
    await waitForSaveReady();
    await waitFor(() => expect(previewCalls()).toBe(1));
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    const reload = await screen.findByRole('button', { name: 'Reload latest settings' });
    expect(previewCalls()).toBe(1);
    await user.click(reload);
    await screen.findByText(/Latest settings loaded/);
    expect(select('Files due').value).toBe('');
    await waitFor(() => expect(previewCalls()).toBe(2));
  });

  it('keeps the saved deadline dates on screen when only the effective date changes', async () => {
    mocks.get.mockImplementation(async (params) => withEffectiveRule(firmSettings, params));
    await openPage();
    const coming = document.getElementById('coming-paydays') as HTMLElement;
    await within(coming).findByText('Mon, Dec 14, 2026');
    change('Effective date', '2099-02-01');
    expect(within(coming).getByText('Mon, Dec 14, 2026')).toBeTruthy();
    expect(screen.queryByText('Loading the coming dates…')).toBeNull();
  });

  it('clears the dates for the last choices as soon as Files due changes, until the new dates arrive', async () => {
    mocks.get.mockImplementation(async (params) => withEffectiveRule(firmSettings, params));
    await openPage();
    const deadlineCard = document.getElementById('client-deadlines') as HTMLElement;
    change('Files due', '2');
    await within(deadlineCard).findByText('Mon, Dec 14, 2026');
    let resolvePreview!: (value: unknown) => void;
    mocks.upcomingPaydays.mockImplementation(() => new Promise(resolve => { resolvePreview = resolve; }));
    change('Files due', '3');
    expect(within(deadlineCard).queryByText('Mon, Dec 14, 2026')).toBeNull();
    expect(within(deadlineCard).getByText('Loading the coming dates…')).toBeTruthy();
    await waitFor(() => expect(resolvePreview).toBeDefined());
    const tuesday = fridayPaydays();
    tuesday.upcoming_paydays[0].files_due_on = '2026-12-15';
    await act(async () => { resolvePreview(tuesday); });
    expect(await within(deadlineCard).findByText('Tue, Dec 15, 2026')).toBeTruthy();
  });

  it('says the preview paydays are the saved ones when set weekdays or the holiday rule change', async () => {
    const note = 'Paydays here are from the saved schedule. Save the schedule change to see its new paydays.';
    mocks.get.mockImplementation(async (params) => withEffectiveRule(firmSettings, params));
    const view = await openPage();
    recordConfirmation();
    await waitForSaveReady();
    expect(screen.queryByText(note)).toBeNull();
    change('If a payday falls on a weekend or bank holiday', 'no_shift');
    // No paydays are listed here until Files due or Approve by changes.
    expect(screen.queryByText(note)).toBeNull();
    change('Files due', '2');
    expect(await screen.findByText(note)).toBeTruthy();
    view.unmount();

    mocks.get.mockImplementation(async (params) => withEffectiveRule(withSchedule({
      frequency: 'semimonthly', period_rule: 'semimonthly_nth_weekdays', period_start_weekday: null, period_anchor_date: null,
      semimonthly_weekday: 3, semimonthly_first_ordinal: 2, semimonthly_second_ordinal: 4,
      pay_date_rule: 'days_after_period_end', pay_date_offset_days: 0,
    }), params));
    await openPage();
    await screen.findByLabelText('Payday weekday');
    expect(screen.queryByText(note)).toBeNull();
    change('Payday weekday', '5');
    expect(screen.queryByText(note)).toBeNull();
    fireEvent.change(document.getElementById('files-due-days')!, { target: { value: '2' } });
    expect(await screen.findByText(note)).toBeTruthy();
  });

  it('reloads Coming paydays after a conflict reload brings a new future schedule', async () => {
    let serverUpdated = false;
    const future = { ...firmSettings.pay_schedule_settings.pay_schedule, id: 31, effective_on: '2027-03-01', pay_date_offset_days: 6 };
    mocks.get.mockImplementation(async (params) => withEffectiveRule(serverUpdated
      ? { pay_schedule_settings: { ...firmSettings.pay_schedule_settings, upcoming_pay_schedule: future } }
      : firmSettings, params));
    mocks.update.mockImplementationOnce(async () => {
      serverUpdated = true;
      throw Object.assign(new Error('Conflict'), { status: 409 });
    });
    const comingCalls = () => (mocks.upcomingPaydays.mock.calls as unknown as [{ count: number }][]).filter(([params]) => params.count === 6).length;
    const user = userEvent.setup();
    await openPage();
    await waitFor(() => expect(comingCalls()).toBe(1));
    change('Effective date', '2099-02-01');
    change('Who told you this?', 'Confirmed revised employer agreement');
    await waitForSaveReady();
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await user.click(await screen.findByRole('button', { name: 'Reload latest settings' }));
    await screen.findByText(/Latest settings loaded/);
    await waitFor(() => expect(comingCalls()).toBe(2));
  });

  it('asks for days before payday when payday is not on a set weekday', async () => {
    mocks.get.mockImplementation(async (params) => withEffectiveRule(withSchedule({
      frequency: 'semimonthly', period_rule: 'semimonthly', period_start_weekday: null, period_anchor_date: null,
      pay_date_rule: 'semimonthly_15th_and_month_end', pay_date_offset_days: null,
    }), params));
    await openPage();
    const files = screen.getByLabelText('Files due (days before payday)') as HTMLInputElement;
    expect(files.tagName).toBe('INPUT');
    expect(screen.getByLabelText('Approve by (days before payday)')).toBeTruthy();
    expect(screen.getAllByText('Calendar days. Leave blank to use 4.').length).toBe(1);
  });

  it('shows a non-blocking calendar warning from the coming dates', async () => {
    mocks.get.mockImplementation(async (params) => withEffectiveRule(firmSettings, params));
    mocks.upcomingPaydays.mockImplementation(() => Promise.resolve(fridayPaydays(['Guam holidays for 2028 aren’t loaded yet, so firm dates in 2028 skip weekends only. Check them against the holiday calendar.'])));
    await openPage();
    recordConfirmation();
    await waitForSaveReady();
    expect(await screen.findByText(/Guam holidays for 2028 aren’t loaded yet/)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Confirm & save schedule' }).matches(':disabled')).toBe(false);
  });

  it('keeps blank firm offsets null and lets staff go back to the usual day', async () => {
    const blankFirmSettings = withSchedule({ client_files_due_days_before_payday: null, client_approval_due_days_before_payday: null });
    mocks.get.mockImplementation(async (params) => withEffectiveRule(blankFirmSettings, params));
    mocks.update.mockResolvedValue(blankFirmSettings);
    const user = userEvent.setup();
    await openPage();
    expect(select('Files due').value).toBe('');
    expect(select('Approve by').value).toBe('');

    change('Effective date', '2099-02-01');
    change('Who told you this?', 'Confirmed revised employer agreement');
    await waitForSaveReady();
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0].pay_schedule).toMatchObject({
      client_files_due_days_before_payday: null,
      client_approval_due_days_before_payday: null,
    });

    // Going back to the usual day sends null (default), not 0.
    mocks.update.mockClear();
    await openForm();
    recordConfirmation();
    change('Files due', '5');
    change('Approve by', '3');
    change('Files due', '');
    change('Approve by', '');
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0].pay_schedule).toMatchObject({
      client_files_due_days_before_payday: null,
      client_approval_due_days_before_payday: null,
    });
  });

  // A client who changes nothing keeps the same saved days, whatever its pay frequency,
  // so every date worked out from them stays the same.
  it.each([
    { frequency: 'weekly', schedule: { frequency: 'weekly', period_rule: 'weekly', period_start_weekday: 1, period_anchor_date: null, pay_date_rule: 'days_after_period_end', pay_date_offset_days: 5 }, picker: 'select' },
    { frequency: 'every two weeks', schedule: {}, picker: 'select' },
    { frequency: 'twice a month', schedule: { frequency: 'semimonthly', period_rule: 'semimonthly_nth_weekdays', period_start_weekday: null, period_anchor_date: null, semimonthly_weekday: 3, semimonthly_first_ordinal: 2, semimonthly_second_ordinal: 4, pay_date_rule: 'days_after_period_end', pay_date_offset_days: 0 }, picker: 'input', effective: '2099-02-12' },
    { frequency: 'monthly', schedule: { frequency: 'monthly', period_rule: 'manual', period_start_weekday: null, period_anchor_date: null, pay_date_rule: 'manual', pay_date_offset_days: null }, picker: 'input' },
  ] as const)('keeps saved days unchanged on save for $frequency', async (row) => {
    const { schedule, picker } = row;
    // Twice a month on set weekdays: the new schedule must start the day after a payday.
    const effective = ('effective' in row && row.effective) || '2099-02-01';
    for (const [files, approval] of [[9, 1], [null, null], [20, 6]] as const) {
      cleanup();
      mocks.update.mockClear();
      const saved = withSchedule({ ...schedule, client_files_due_days_before_payday: files, client_approval_due_days_before_payday: approval } as Partial<PayScheduleSettingsResponse['pay_schedule_settings']['pay_schedule']>);
      mocks.get.mockImplementation(async (params) => withEffectiveRule(saved, params));
      mocks.update.mockResolvedValue(saved);
      const user = userEvent.setup();
      await openPage();
      const field = screen.getByLabelText(picker === 'select' ? 'Files due' : 'Files due (days before payday)');
      expect(field.tagName).toBe(picker === 'select' ? 'SELECT' : 'INPUT');
      expect((field as HTMLInputElement).value).toBe(files === null ? '' : String(files));
      change('Effective date', effective);
      change('Who told you this?', 'Confirmed revised employer agreement');
      await waitForSaveReady();
      await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
      await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
      expect(mocks.update.mock.calls[0][0].pay_schedule).toMatchObject({
        client_files_due_days_before_payday: files,
        client_approval_due_days_before_payday: approval,
      });
    }
  });

  it('shows the saved deadlines on a read-only page, the same as Coming paydays, when a later schedule has its own', async () => {
    mocks.activeCompany = company({ test_workspace: false, payroll_environment: 'live' });
    mocks.capabilities = ['payroll_operations'];
    mocks.get.mockImplementation(async (params) => withEffectiveRule(withSchedule({ client_files_due_days_before_payday: 4, client_approval_due_days_before_payday: 2 }), params));
    // Saved: the Jan 1 payday belongs to a later schedule with its own deadlines (Tue and Wed).
    // A preview of today's 4 and 2 days would put Mon Dec 28 and Wed Dec 30 on it instead.
    mocks.upcomingPaydays.mockImplementation((...args: unknown[]) => {
      const saved = fridayPaydays();
      saved.upcoming_paydays[1].files_due_on = '2026-12-29';
      saved.upcoming_paydays[1].approval_due_on = '2026-12-31';
      const params = args[0] as { files_due_days?: unknown };
      return Promise.resolve('files_due_days' in params ? fridayPaydays() : saved);
    });
    render(<PayScheduleSettings />);
    expect(await screen.findByText('Read-only schedule.')).toBeTruthy();
    const deadlineCard = document.getElementById('client-deadlines') as HTMLElement;
    const coming = document.getElementById('coming-paydays') as HTMLElement;
    expect(await within(coming).findByText('Tue, Dec 29, 2026')).toBeTruthy();
    expect(within(coming).getByText('Thu, Dec 31, 2026')).toBeTruthy();
    await waitFor(() => expect(mocks.upcomingPaydays).toHaveBeenCalledWith({ count: 4 }, expect.anything()));
    expect(screen.queryByText('Mon, Dec 28, 2026')).toBeNull();
    expect(within(deadlineCard).queryByText('Tue, Dec 29, 2026')).toBeNull();
    const calls = mocks.upcomingPaydays.mock.calls as unknown as [Record<string, unknown>][];
    expect(calls.every(([params]) => !('files_due_days' in params) && !('approval_due_days' in params))).toBe(true);
    expect(calls).toContainEqual([{ count: 4 }, expect.anything()]);
  });

  it('lists the coming paydays from the saved schedule', async () => {
    mocks.get.mockImplementation(async (params) => withEffectiveRule(firmSettings, params));
    await openPage();
    const card = (await screen.findByText('Coming paydays')).closest('[id="coming-paydays"]') as HTMLElement;
    expect(card).toBeTruthy();
    expect(mocks.upcomingPaydays).toHaveBeenCalledWith({ count: 6 }, expect.anything());
    await waitFor(() => expect(card.textContent).toContain('Fri, Jan 1, 2027'));
    expect(card.textContent).not.toContain('Set by hand');
  });

  it('marks a payday someone set by hand, with the payday the schedule gives', async () => {
    mocks.get.mockImplementation(async (params) => withEffectiveRule(firmSettings, params));
    const list = fridayPaydays();
    Object.assign(list.upcoming_paydays[0], { pay_date: '2026-12-21', schedule_pay_date: '2026-12-18' });
    mocks.upcomingPaydays.mockImplementation(() => Promise.resolve(list));
    await openPage();
    expect((await screen.findAllByText('Set by hand. The schedule says Fri, Dec 18, 2026.')).length).toBe(1);
  });
});

describe('twice a month on set weekdays (semimonthly_nth_weekdays)', () => {
  afterEach(() => vi.useRealTimers());

  const nthWeekdaySaved: PayScheduleSettingsResponse = {
    pay_schedule_settings: {
      pay_schedule: {
        id: 21,
        effective_on: '2026-12-10',
        frequency: 'semimonthly',
        period_rule: 'semimonthly_nth_weekdays',
        period_start_weekday: null,
        period_anchor_date: null,
        semimonthly_weekday: 3,
        semimonthly_first_ordinal: 2,
        semimonthly_second_ordinal: 4,
        pay_date_rule: 'days_after_period_end',
        pay_date_offset_days: 0,
        payroll_cutoff_days_before: 7,
        time_tracking_cutoff_rule: 'before_pay_date',
        time_tracking_cutoff_days: 1,
        payroll_cutoff_at_minutes: 1020,
        timezone: 'Pacific/Guam',
        source: 'operator_confirmed',
        confirmation_status: 'confirmed',
        notes: 'Confirmed by client office manager',
      },
      workweek: {
        id: 22,
        effective_on: '2026-12-10',
        starts_on_weekday: 4,
        starts_at_minutes: 0,
        timezone: 'Pacific/Guam',
        source: 'operator_confirmed',
        confirmation_status: 'confirmed',
        notes: 'Confirmed by client office manager',
      },
      payday_rule: {
        rule: 'next_business_day',
        rule_label: 'Next business day (within 7 days of the period end)',
        calendar: 'fed_and_guam',
      },
      operating_profile_lock_version: 3,
      open_calculated_history_runs: [],
    },
  };

  it('configures set weekdays, snaps effective date, adjusts cutoff to 0, filters invalid second-payday options, preselects next business day at lag 0, shows preview and submits exact payload', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));
    mocks.get.mockImplementation(async (params) => withEffectiveRule({
      pay_schedule_settings: {
        ...retainedSettings.pay_schedule_settings,
        payday_rule: {
          rule: 'keep_in_calendar_year',
          rule_label: 'Previous business day, keeping the pay count in the calendar year',
          calendar: 'fed_and_guam',
        },
        operating_profile_lock_version: 4,
        open_calculated_history_runs: [],
      },
    }, params));
    const user = userEvent.setup();
    const { container } = await openPage();

    change('How pay periods are set', 'semimonthly_nth_weekdays');

    // Automatically snaps effective date to next period start on or after today (Thu Dec 10, 2026)
    const effectiveInput = screen.getByLabelText('Effective date') as HTMLInputElement;
    expect(effectiveInput.value).toBe('2026-12-10');

    // Automatically sets semimonthly (locked), days_after_period_end (locked with helper), 0 days, and cutoff 0
    const frequency = screen.getByLabelText('Pay frequency') as HTMLSelectElement;
    const payDateRule = screen.getByLabelText('Pay-date rule') as HTMLSelectElement;
    const daysAfter = screen.getByLabelText('Days after period end') as HTMLInputElement;
    const cutoffDays = screen.getByLabelText('Calendar days before') as HTMLInputElement;
    expect(frequency.value).toBe('semimonthly');
    expect(frequency.disabled).toBe(true);
    expect(payDateRule.value).toBe('days_after_period_end');
    expect(payDateRule.disabled).toBe(true);
    expect(screen.getByText('Twice a month on set weekdays always uses Days after period ends.')).toBeTruthy();
    expect(daysAfter.value).toBe('0');
    expect(cutoffDays.value).toBe('0');

    // Effective-date help text and plain lag-0 time-tracking note
    expect(screen.getByText('Use the first day of the pay period where this schedule starts (for example, the day after the last prior payday).')).toBeTruthy();
    expect(screen.getByText("Because payday is the last day of the period, connected time-tracking calendar sync can't be used with this schedule. Set at least 1 day after the period ends if you need it.")).toBeTruthy();

    // Shortened holiday rule options, preselected to next_business_day at lag 0 with 7-day limit in helper text
    const holidaySelect = screen.getByLabelText('If a payday falls on a weekend or bank holiday') as HTMLSelectElement;
    expect(Array.from(holidaySelect.options).map((o) => o.textContent)).toEqual([
      'Previous business day (same year)',
      'Previous business day',
      'Next business day',
      'Keep the date',
    ]);
    expect(holidaySelect.value).toBe('next_business_day');
    expect(screen.getByText(/Pays a little late, and never more than 7 days after the pay period ends\./)).toBeTruthy();
    const operatingProfileLink = screen.getByRole('link', { name: 'How this client runs → Paydays' });
    expect(operatingProfileLink.getAttribute('href')).toBe('/companies/2/operating-profile');

    // Verify every interactive control and link added for this feature has an accessible label and 44px target class
    const labeledControls = [
      effectiveInput,
      frequency,
      screen.getByLabelText('How pay periods are set'),
      screen.getByLabelText('Payday weekday'),
      screen.getByLabelText('First payday of the month'),
      screen.getByLabelText('Second payday of the month'),
      payDateRule,
      daysAfter,
      holidaySelect,
      screen.getByLabelText('Workweek starts on'),
    ];
    for (const control of labeledControls) {
      expect(control.className).toMatch(/\bmin-h-11\b/);
    }
    expect(operatingProfileLink.className).toMatch(/\bmin-h-11\b/);
    const fieldset = screen.getByRole('group', { name: 'Pay schedule and legal workweek configuration' });
    expect(fieldset.className).toMatch(/\bmin-w-0\b/);
    for (const select of fieldset.querySelectorAll('select')) {
      expect(select.className).toMatch(/\bmax-w-full\b/);
    }
    expect(container.textContent ?? '').not.toMatch(/\b(ordinal|cadence|anchor|offset)\b/i);

    // Second-payday choices dynamically filtered for 2nd -> only 4th and Last (no 3rd)
    const secondPayday = screen.getByLabelText('Second payday of the month') as HTMLSelectElement;
    expect(Array.from(secondPayday.options).map((o) => o.value)).toEqual(['4', '-1']);

    // Live two-payday preview for 2nd & 4th Wednesday (reference date is snapped Dec 10)
    expect(screen.getByText(/Scheduled paydays are the 2nd and 4th Wednesday of each month \(24 paydays\/year\)\./)).toBeTruthy();
    expect(screen.getByText(/Next two scheduled paydays \(before weekend or holiday moves\): Wed, Dec 23, 2026 \(Dec 10 – Dec 23\) and Wed, Jan 13, 2027 \(Dec 24, 2026 – Jan 13, 2027\)\./)).toBeTruthy();

    // Switching First payday to 1st opens 3rd, 4th, Last; selecting 3rd then switching back to 2nd resets to 4th
    change('First payday of the month', '1');
    expect(Array.from(secondPayday.options).map((o) => o.value)).toEqual(['3', '4', '-1']);
    change('Second payday of the month', '3');
    expect(secondPayday.value).toBe('3');
    change('First payday of the month', '2');
    expect(secondPayday.value).toBe('4');

    // Weekend payday shows inline note referencing "Keep the date" and possible confirmation
    change('Payday weekday', '6');
    expect(screen.getByText(/Unless “Keep the date” is selected, this client’s holiday rule may propose a different date or ask for confirmation for weekend paydays\./)).toBeTruthy();
    change('Payday weekday', '3');
    expect(screen.queryByText(/may propose a different date or ask for confirmation for weekend paydays/)).toBeNull();

    // Admin can still choose another holiday rule and it sticks
    change('If a payday falls on a weekend or bank holiday', 'keep_in_calendar_year');
    expect(holidaySelect.value).toBe('keep_in_calendar_year');
    change('Days after period end', '2');
    expect(screen.queryByText(/connected time-tracking calendar sync can't be used/)).toBeNull();
    change('Days after period end', '0');
    expect(holidaySelect.value).toBe('keep_in_calendar_year');
    expect(cutoffDays.value).toBe('0');

    // Switch holiday rule back to next_business_day and save
    change('If a payday falls on a weekend or bank holiday', 'next_business_day');
    change('Workweek starts on', '4');
    change('Who told you this?', 'Confirmed with client office manager');
    await waitForSaveReady();
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update).toHaveBeenCalledWith({
      effective_on: '2026-12-10',
      payday_non_business_day_rule: 'next_business_day',
      operating_profile_lock_version: 4,
      pay_schedule: {
        frequency: 'semimonthly',
        period_rule: 'semimonthly_nth_weekdays',
        period_start_weekday: null,
        period_anchor_date: null,
        semimonthly_weekday: 3,
        semimonthly_first_ordinal: 2,
        semimonthly_second_ordinal: 4,
        pay_date_rule: 'days_after_period_end',
        pay_date_offset_days: 0,
        payroll_cutoff_days_before: 7,
        time_tracking_cutoff_rule: 'before_pay_date',
        time_tracking_cutoff_days: 0,
        payroll_cutoff_at_minutes: 1020,
        timezone: 'Pacific/Guam',
        notes: 'Confirmed with client office manager',
      },
      workweek: {
        starts_on_weekday: 4,
        starts_at_minutes: 0,
        timezone: 'Pacific/Guam',
        notes: 'Confirmed with client office manager',
      },
    });
  });

  it('validates off-grid effective_on inline with server examples and a one-tap snap button', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));
    mocks.get.mockResolvedValue(nthWeekdaySaved);
    const user = userEvent.setup();
    await openPage();

    // Saved schedule starts Dec 10, so default next effective_on snaps to Thu Dec 24, 2026
    const effectiveInput = screen.getByLabelText('Effective date') as HTMLInputElement;
    expect(effectiveInput.value).toBe('2026-12-24');

    // Typing an off-grid date shows PR 1's exact sentence and a one-tap Use button
    change('Effective date', '2026-12-15');
    expect(screen.getByText('Start this schedule on the first day of a pay period (for example Thu Dec 24, 2026).')).toBeTruthy();
    const snapButton = screen.getByRole('button', { name: 'Use Thu Dec 24, 2026' });
    expect(snapButton.className).toMatch(/\bmin-h-11\b/);

    // Saving while off-grid is blocked client-side
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    expect(mocks.update).not.toHaveBeenCalled();

    // Clicking the one-tap button snaps the date and clears the inline error
    await user.click(snapButton);
    expect(effectiveInput.value).toBe('2026-12-24');
    expect(screen.queryByRole('button', { name: 'Use Thu Dec 24, 2026' })).toBeNull();
  });

  it('does not send payday_non_business_day_rule or lock version on a plain schedule save when the holiday rule is unchanged', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));
    mocks.get.mockImplementation(async (params) => withEffectiveRule(nthWeekdaySaved, params));
    const user = userEvent.setup();
    await openPage();
    recordConfirmation();
    await waitForSaveReady();

    change('Who told you this?', 'Updated notes without touching holiday rule');
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0]).not.toHaveProperty('payday_non_business_day_rule');
    expect(mocks.update.mock.calls[0][0]).not.toHaveProperty('operating_profile_lock_version');
  });

  it('does not override a saved Keep the date holiday rule for an already-configured nth-weekday schedule', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));
    mocks.get.mockResolvedValue({
      pay_schedule_settings: {
        ...nthWeekdaySaved.pay_schedule_settings,
        pay_schedule: {
          ...nthWeekdaySaved.pay_schedule_settings.pay_schedule,
          pay_date_offset_days: 2,
        },
        payday_rule: {
          rule: 'no_shift',
          rule_label: 'Keep the scheduled date',
          calendar: 'fed_and_guam',
        },
      },
    });
    await openPage();

    const holidaySelect = screen.getByLabelText('If a payday falls on a weekend or bank holiday') as HTMLSelectElement;
    expect(holidaySelect.value).toBe('no_shift');
    change('Days after period end', '0');
    expect(holidaySelect.value).toBe('no_shift');
  });

  it('keeps the admin draft (weekday and occurrences) after a 409 reload, shows what changed, and allows saving again', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));
    let serverUpdated = false;
    mocks.get.mockImplementation(async (params) => withEffectiveRule(serverUpdated
      ? {
          pay_schedule_settings: {
            ...nthWeekdaySaved.pay_schedule_settings,
            payday_rule: {
              rule: 'previous_business_day',
              rule_label: 'Previous business day',
              calendar: 'fed_and_guam',
            },
            operating_profile_lock_version: 5,
          },
        }
      : nthWeekdaySaved, params));
    mocks.update
      .mockImplementationOnce(async () => {
        serverUpdated = true;
        throw Object.assign(new Error('Conflict'), { status: 409 });
      })
      .mockImplementationOnce(async (data) => savedSettings(data));
    const user = userEvent.setup();
    await openPage();

    change('Payday weekday', '5');
    change('First payday of the month', '1');
    change('Second payday of the month', '3');
    // Snap effective date onto the new 1st & 3rd Friday grid via the one-tap button
    await user.click(screen.getByRole('button', { name: /^Use / }));
    change('If a payday falls on a weekend or bank holiday', 'no_shift');
    await waitForSaveReady();
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));

    expect(await screen.findByText(/Someone else updated this client’s holiday rule or schedule while you were editing/)).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Reload latest settings' }));

    // Shows what changed on the server while preserving the admin's chosen weekday, occurrences, and holiday rule
    expect(await screen.findByText(/Holiday rule is now Previous business day\./)).toBeTruthy();
    expect((screen.getByLabelText('Payday weekday') as HTMLSelectElement).value).toBe('5');
    expect((screen.getByLabelText('First payday of the month') as HTMLSelectElement).value).toBe('1');
    expect((screen.getByLabelText('Second payday of the month') as HTMLSelectElement).value).toBe('3');
    expect((screen.getByLabelText('If a payday falls on a weekend or bank holiday') as HTMLSelectElement).value).toBe('no_shift');

    // Saving again uses the refreshed lock version with the kept draft
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(2));
    expect(mocks.update.mock.calls[1][0]).toMatchObject({
      payday_non_business_day_rule: 'no_shift',
      operating_profile_lock_version: 5,
      pay_schedule: {
        semimonthly_weekday: 5,
        semimonthly_first_ordinal: 1,
        semimonthly_second_ordinal: 3,
      },
    });
  });

  it('rejects dates on or before latest effective date (11/20 off-grid and 11/26 on-grid when latest is 12/01) and offers next period start', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));
    mocks.get.mockResolvedValue({
      pay_schedule_settings: {
        ...nthWeekdaySaved.pay_schedule_settings,
        pay_schedule: {
          ...nthWeekdaySaved.pay_schedule_settings.pay_schedule,
          effective_on: '2026-12-01',
        },
        workweek: {
          ...nthWeekdaySaved.pay_schedule_settings.workweek,
          effective_on: '2026-12-01',
        },
      },
    });
    const user = userEvent.setup();
    await openPage();

    const effectiveInput = screen.getByLabelText('Effective date') as HTMLInputElement;
    expect(effectiveInput.value).toBe('2026-12-10');

    // 11/20: off-grid AND before 12/01 -> server's validate_effective_date! message first
    change('Effective date', '2026-11-20');
    expect(document.getElementById('effective-on-error')?.textContent).toContain("Effective date must be after the current configuration's effective date (2026-12-01)");
    expect(screen.getByRole('button', { name: 'Use Thu Dec 10, 2026' })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    expect(mocks.update).not.toHaveBeenCalled();

    // 11/26: on-grid period start, still before 12/01 -> same message and Use Thu Dec 10, 2026
    change('Effective date', '2026-11-26');
    expect(document.getElementById('effective-on-error')?.textContent).toContain("Effective date must be after the current configuration's effective date (2026-12-01)");
    const useButton = screen.getByRole('button', { name: 'Use Thu Dec 10, 2026' });
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    expect(mocks.update).not.toHaveBeenCalled();

    // Tapping Use Thu Dec 10, 2026 snaps to 2026-12-10 and clears the alert
    await user.click(useButton);
    expect(effectiveInput.value).toBe('2026-12-10');
    expect(document.getElementById('effective-on-error')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Use Thu Dec 10, 2026' })).toBeNull();
  });

  it('re-validates kept draft effective_on after a 409 reload moves the latest effective date forward', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));
    const initialSchedule: PayScheduleSettingsResponse = {
      pay_schedule_settings: {
        ...nthWeekdaySaved.pay_schedule_settings,
        pay_schedule: {
          ...nthWeekdaySaved.pay_schedule_settings.pay_schedule,
          effective_on: '2026-11-26',
        },
        workweek: {
          ...nthWeekdaySaved.pay_schedule_settings.workweek,
          effective_on: '2026-11-26',
        },
        operating_profile_lock_version: 3,
      },
    };
    const movedSchedule: PayScheduleSettingsResponse = {
      pay_schedule_settings: {
        ...nthWeekdaySaved.pay_schedule_settings,
        pay_schedule: {
          ...nthWeekdaySaved.pay_schedule_settings.pay_schedule,
          effective_on: '2026-12-10',
        },
        workweek: {
          ...nthWeekdaySaved.pay_schedule_settings.workweek,
          effective_on: '2026-12-10',
        },
        operating_profile_lock_version: 4,
      },
    };
    let serverMoved = false;
    mocks.get.mockImplementation(async (params) => withEffectiveRule(serverMoved ? movedSchedule : initialSchedule, params));
    mocks.update
      .mockImplementationOnce(async () => {
        serverMoved = true;
        throw Object.assign(new Error('Conflict'), { status: 409 });
      })
      .mockImplementationOnce(async (data) => savedSettings(data));

    const user = userEvent.setup();
    await openPage();

    // Default effective_on is 2026-12-10 (valid on-grid after 2026-11-26)
    const effectiveInput = screen.getByLabelText('Effective date') as HTMLInputElement;
    expect(effectiveInput.value).toBe('2026-12-10');

    change('If a payday falls on a weekend or bank holiday', 'previous_business_day');
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    expect(await screen.findByText(/Someone else updated this client’s holiday rule or schedule while you were editing/)).toBeTruthy();

    // Reloading moves latest effective_on to 2026-12-10 while keeping the draft at 2026-12-10
    await user.click(screen.getByRole('button', { name: 'Reload latest settings' }));
    expect(await screen.findByText(/Saved schedule is now effective Dec 10, 2026\./)).toBeTruthy();
    expect(effectiveInput.value).toBe('2026-12-10');

    // Kept draft date is now on the new latest effective date -> shows server error & Use Thu Dec 24, 2026
    expect(screen.getByText("Effective date must be after the current configuration's effective date (2026-12-10)")).toBeTruthy();
    const useButton = screen.getByRole('button', { name: 'Use Thu Dec 24, 2026' });
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    expect(mocks.update).toHaveBeenCalledTimes(1);

    // Tapping Use Thu Dec 24, 2026 fixes the date while keeping the draft holiday rule, then save succeeds
    await user.click(useButton);
    expect(effectiveInput.value).toBe('2026-12-24');
    await waitForSaveReady();
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(2));
    expect(mocks.update.mock.calls[1][0]).toMatchObject({
      effective_on: '2026-12-24',
      payday_non_business_day_rule: 'previous_business_day',
      operating_profile_lock_version: 4,
    });
  });

  it('refetches open calculated history runs for a 2024 default schedule when the admin sets Dec 10, 2026 without clobbering the draft', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));

    const allCalculatedRuns = [
      { id: 201, start_date: '2026-10-08', end_date: '2026-10-28', pay_date: '2026-10-28' },
    ];
    mocks.get.mockImplementation(async (params) => {
      const cutoff = params?.effective_on ?? '2024-01-01';
      return {
        pay_schedule_settings: {
          ...retainedSettings.pay_schedule_settings,
          pay_schedule: {
            ...retainedSettings.pay_schedule_settings.pay_schedule,
            effective_on: '2024-01-01',
            period_rule: 'manual',
            pay_date_rule: 'manual',
            source: 'legacy_system_default',
            confirmation_status: 'needs_confirmation',
          },
          workweek: {
            ...retainedSettings.pay_schedule_settings.workweek,
            effective_on: '2024-01-01',
            source: 'legacy_system_default',
            confirmation_status: 'needs_confirmation',
          },
          open_calculated_history_runs: allCalculatedRuns.filter((run) => run.start_date < cutoff),
        },
      };
    });

    await openPage();

    // Initial GET used default cutoff 2024-01-01 so no 2026 runs were returned yet
    expect(mocks.get).toHaveBeenCalledWith();
    expect(screen.queryByText(/Older history entries are still open/)).toBeNull();

    // Admin edits draft notes and sets Dec 10, 2026
    change('Who told you this?', 'Client confirmed switch for Dec 10');
    change('Effective date', '2026-12-10');

    // Debounced refetch passes effective_on=2026-12-10, shows the notice, and keeps the draft intact
    expect(await screen.findByText('Older history entries are still open. Record them as prior-provider history before the first live payroll.')).toBeTruthy();
    expect(mocks.get).toHaveBeenCalledWith({ effective_on: '2026-12-10' }, { signal: expect.any(AbortSignal) });
    expect((screen.getByLabelText('Effective date') as HTMLInputElement).value).toBe('2026-12-10');
    expect((screen.getByLabelText('Who told you this?') as HTMLTextAreaElement).value).toBe('Client confirmed switch for Dec 10');
  });

  it('shows the prior-provider history gate notice only when uncommitted calculated runs precede effective_on', async () => {
    mocks.get.mockResolvedValue({
      pay_schedule_settings: {
        ...nthWeekdaySaved.pay_schedule_settings,
        open_calculated_history_runs: [
          { id: 101, start_date: '2026-10-08', end_date: '2026-10-28', pay_date: '2026-10-28' },
        ],
      },
    });
    await openPage();

    change('Effective date', '2026-12-10');
    expect(screen.getByText('Older history entries are still open. Record them as prior-provider history before the first live payroll.')).toBeTruthy();
    const historyLink = screen.getByRole('link', { name: 'Open Prior-provider history' });
    expect(historyLink.getAttribute('href')).toBe('/companies/2/prior-provider-history');

    // Moving effective_on on or before the earliest run hides the notice
    change('Effective date', '2026-10-01');
    expect(screen.queryByText(/Older history entries are still open/)).toBeNull();
  });

  it('shows only a plain read-only summary, history notice, and payday calendar for accountants without edit form or sticky save bar', async () => {
    mocks.activeCompany = company({
      test_workspace: false,
      payroll_environment: 'live',
      workspace_can_write: undefined,
      workspace_write_permissions: undefined,
    });
    mocks.capabilities = ['payroll_operations'];
    mocks.get.mockResolvedValue({
      pay_schedule_settings: {
        ...nthWeekdaySaved.pay_schedule_settings,
        open_calculated_history_runs: [
          { id: 101, start_date: '2026-10-08', end_date: '2026-10-28', pay_date: '2026-10-28' },
        ],
      },
    });
    const { container } = render(<PayScheduleSettings />);

    expect(await screen.findByText('Twice a month: scheduled paydays on the 2nd and 4th Wednesday, on the last day of the period (24 paydays/year, before weekend or holiday moves).')).toBeTruthy();
    expect(screen.getByText('Pay schedule effective Dec 10, 2026.')).toBeTruthy();
    expect(screen.getByText('Overtime workweek starts on Thursday. Workweek effective Dec 10, 2026.')).toBeTruthy();
    expect(screen.getByText('Read-only schedule.')).toBeTruthy();
    expect(screen.getByText('Older history entries are still open. Record them as prior-provider history before the first live payroll.')).toBeTruthy();
    expect(screen.getByText('Paydays on weekends and bank holidays')).toBeTruthy();

    // No edit form, no effective-date input, no sticky save bar
    expect(screen.queryByRole('group', { name: 'Pay schedule and legal workweek configuration' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Confirm & save schedule' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Cancel' })).toBeNull();
    expect(screen.queryByLabelText('Effective date')).toBeNull();

    // Verify zero banned jargon words appear anywhere in rendered visible text
    const visibleText = container.textContent ?? '';
    expect(visibleText).not.toMatch(/\b(ordinal|cadence|anchor|offset)\b/i);
  });

  it('shows separate effective dates in the read-only summary when the schedule and workweek differ', async () => {
    mocks.activeCompany = company({
      test_workspace: false,
      payroll_environment: 'live',
      workspace_can_write: undefined,
      workspace_write_permissions: undefined,
    });
    mocks.capabilities = ['payroll_operations'];
    mocks.get.mockResolvedValue({
      pay_schedule_settings: {
        ...nthWeekdaySaved.pay_schedule_settings,
        pay_schedule: {
          ...nthWeekdaySaved.pay_schedule_settings.pay_schedule,
          effective_on: '2026-12-10',
        },
        workweek: {
          ...nthWeekdaySaved.pay_schedule_settings.workweek,
          effective_on: '2026-12-15',
        },
      },
    });

    render(<PayScheduleSettings />);

    expect(await screen.findByText('Pay schedule effective Dec 10, 2026.')).toBeTruthy();
    expect(screen.getByText('Overtime workweek starts on Thursday. Workweek effective Dec 15, 2026.')).toBeTruthy();
  });

  it('rejects a cleared effective date inline and blocks saving an nth-weekday draft', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));
    mocks.get.mockResolvedValue(nthWeekdaySaved);
    const user = userEvent.setup();
    await openPage();

    change('Effective date', '');
    expect(document.getElementById('effective-on-error')?.textContent).toBe('Enter an effective date.');
    expect(screen.getByLabelText('Effective date').getAttribute('aria-invalid')).toBe('true');

    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    expect(mocks.update).not.toHaveBeenCalled();
  });

  it('disables writes while conflict reload is pending so a reload cannot race Confirm workweek only', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));
    let resolveReload!: (value: PayScheduleSettingsResponse) => void;
    let conflictTriggered = false;
    mocks.get.mockImplementation((params) => {
      if (!conflictTriggered) return Promise.resolve(withEffectiveRule(nthWeekdaySaved, params));
      return new Promise((resolve) => { resolveReload = resolve; });
    });
    mocks.update.mockImplementationOnce(async () => {
      conflictTriggered = true;
      throw Object.assign(new Error('Conflict'), { status: 409 });
    });
    const user = userEvent.setup();
    await openPage();
    recordConfirmation();
    await waitForSaveReady();

    change('If a payday falls on a weekend or bank holiday', 'previous_business_day');
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    expect(await screen.findByText(/Someone else updated this client’s holiday rule or schedule/)).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Reload latest settings' }));
    expect(screen.getByRole('button', { name: 'Reloading…' }).matches(':disabled')).toBe(true);
    expect(screen.getByRole('button', { name: 'Confirm workweek only' }).matches(':disabled')).toBe(true);
    expect(screen.getByRole('button', { name: 'Confirm & save schedule' }).matches(':disabled')).toBe(true);
    expect(screen.getByRole('button', { name: 'Cancel' }).matches(':disabled')).toBe(true);
    expect(mocks.get.mock.calls.at(-1)?.[1]).toEqual({ signal: expect.any(AbortSignal) });

    await act(async () => {
      resolveReload(withEffectiveRule({
        pay_schedule_settings: {
          ...nthWeekdaySaved.pay_schedule_settings,
          operating_profile_lock_version: 6,
        },
      }, { effective_on: '2026-12-24' }));
    });

    expect(await screen.findByText(/Latest settings loaded\. Your draft changes were kept/)).toBeTruthy();
    expect((screen.getByLabelText('If a payday falls on a weekend or bank holiday') as HTMLSelectElement).value).toBe('previous_business_day');
    expect(screen.getByRole('button', { name: 'Confirm workweek only' }).matches(':disabled')).toBe(false);
    expect(screen.getByRole('button', { name: 'Confirm & save schedule' }).matches(':disabled')).toBe(false);
  });

  it('compares the draft holiday rule against payday_rule_at_effective_on when a future rule is queued', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-08-03T12:00:00+10:00'));

    const todayNoShift = {
      rule: 'no_shift' as const,
      rule_label: 'Keep the scheduled date',
      calendar: 'fed_and_guam' as const,
    };
    const aug10QueuedRule = {
      rule: 'next_business_day' as const,
      rule_label: 'Next business day (within 7 days of the period end)',
      calendar: 'fed_and_guam' as const,
    };
    const baseResponse: PayScheduleSettingsResponse = {
      pay_schedule_settings: {
        ...retainedSettings.pay_schedule_settings,
        pay_schedule: {
          ...retainedSettings.pay_schedule_settings.pay_schedule,
          effective_on: '2026-01-01',
          frequency: 'semimonthly',
          period_rule: 'semimonthly',
          pay_date_rule: 'days_after_period_end',
          pay_date_offset_days: 5,
        },
        workweek: {
          ...retainedSettings.pay_schedule_settings.workweek,
          effective_on: '2026-01-01',
        },
        payday_rule: todayNoShift,
        operating_profile_lock_version: 1,
        open_calculated_history_runs: [],
      },
    };
    mocks.get.mockImplementation(async (params) => ({
      pay_schedule_settings: {
        ...baseResponse.pay_schedule_settings,
        payday_rule: todayNoShift,
        payday_rule_at_effective_on: params?.effective_on && params.effective_on >= '2026-08-10'
          ? aug10QueuedRule
          : params?.effective_on
            ? todayNoShift
            : null,
      },
    }));

    const user = userEvent.setup();
    await openPage();

    const holidaySelect = screen.getByLabelText('If a payday falls on a weekend or bank holiday') as HTMLSelectElement;
    expect(holidaySelect.value).toBe('no_shift');

    // Setting effective_on to 2026-08-10 loads the queued next_business_day rule as the effective-date baseline
    change('Effective date', '2026-08-10');
    await waitFor(() => expect(holidaySelect.value).toBe('next_business_day'));

    // Saving while keeping next_business_day matches the Aug 10 baseline -> omits payday_non_business_day_rule
    change('Who told you this?', 'Keep queued Aug 10 rule');
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0]).not.toHaveProperty('payday_non_business_day_rule');
    expect(mocks.update.mock.calls[0][0]).not.toHaveProperty('operating_profile_lock_version');

    // Re-open with the same queued Aug 10 rule and explicitly choose Keep the date (no_shift)
    mocks.update.mockClear();
    cleanup();
    await openPage();
    const holidaySelect2 = screen.getByLabelText('If a payday falls on a weekend or bank holiday') as HTMLSelectElement;
    change('Effective date', '2026-08-10');
    await waitFor(() => expect(holidaySelect2.value).toBe('next_business_day'));
    change('If a payday falls on a weekend or bank holiday', 'no_shift');
    change('Who told you this?', 'Override queued Aug 10 rule back to Keep the date');
    await user.click(screen.getByRole('button', { name: 'Confirm & save schedule' }));

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0]).toMatchObject({
      effective_on: '2026-08-10',
      payday_non_business_day_rule: 'no_shift',
      operating_profile_lock_version: 1,
    });
  });

  it('disables Confirm & save and shows status while the changed effective-date baseline is pending', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-08-03T12:00:00+10:00'));

    const todayNoShift = {
      rule: 'no_shift' as const,
      rule_label: 'Keep the scheduled date',
      calendar: 'fed_and_guam' as const,
    };
    const aug10QueuedRule = {
      rule: 'next_business_day' as const,
      rule_label: 'Next business day (within 7 days of the period end)',
      calendar: 'fed_and_guam' as const,
    };
    const baseSettings = {
      ...retainedSettings.pay_schedule_settings,
      payday_rule: todayNoShift,
      operating_profile_lock_version: 2,
      open_calculated_history_runs: [],
    };
    let resolveAug10!: (value: PayScheduleSettingsResponse) => void;
    mocks.get.mockImplementation((params) => {
      if (!params?.effective_on) {
        return Promise.resolve({ pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: null } });
      }
      if (params.effective_on === '2026-08-10') {
        return new Promise((resolve) => { resolveAug10 = resolve; });
      }
      return Promise.resolve({
        pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: todayNoShift },
      });
    });

    const user = userEvent.setup();
    await openPage();
    recordConfirmation();
    await waitForSaveReady();

    const saveButton = screen.getByRole('button', { name: 'Confirm & save schedule' });
    expect(saveButton.matches(':disabled')).toBe(false);

    change('Effective date', '2026-08-10');

    // Immediately disabled while pending (both before and during the request)
    expect(saveButton.matches(':disabled')).toBe(true);
    expect(screen.getByText('Checking the holiday rule for that date…')).toBeTruthy();
    await user.click(saveButton);
    expect(mocks.update).not.toHaveBeenCalled();

    await waitFor(() => expect(mocks.get).toHaveBeenCalledWith(
      { effective_on: '2026-08-10' },
      { signal: expect.any(AbortSignal) },
    ));
    expect(saveButton.matches(':disabled')).toBe(true);
    expect(screen.getByText('Checking the holiday rule for that date…')).toBeTruthy();

    await act(async () => {
      resolveAug10({
        pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: aug10QueuedRule },
      });
    });

    await waitForSaveReady();
    expect(screen.queryByText('Checking the holiday rule for that date…')).toBeNull();
    expect((screen.getByLabelText('If a payday falls on a weekend or bank holiday') as HTMLSelectElement).value).toBe('next_business_day');

    change('If a payday falls on a weekend or bank holiday', 'no_shift');
    change('Who told you this?', 'Override queued rule after baseline loaded');
    await user.click(saveButton);

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0]).toMatchObject({
      effective_on: '2026-08-10',
      payday_non_business_day_rule: 'no_shift',
      operating_profile_lock_version: 2,
    });
  });

  it('shows a plain error with Retry and keeps save disabled when the effective-date baseline fails', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-08-03T12:00:00+10:00'));

    const todayNoShift = {
      rule: 'no_shift' as const,
      rule_label: 'Keep the scheduled date',
      calendar: 'fed_and_guam' as const,
    };
    const baseSettings = {
      ...retainedSettings.pay_schedule_settings,
      payday_rule: todayNoShift,
      operating_profile_lock_version: 2,
      open_calculated_history_runs: [],
    };
    mocks.get.mockImplementation((params) => {
      if (!params?.effective_on) {
        return Promise.resolve({ pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: null } });
      }
      if (params.effective_on === '2026-08-10') {
        return Promise.reject(new Error('Network error'));
      }
      return Promise.resolve({
        pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: null },
      });
    });

    const user = userEvent.setup();
    await openPage();

    change('Effective date', '2026-08-10');

    expect(await screen.findByText('Could not check the holiday rule for that date. Retry before saving.')).toBeTruthy();
    expect(screen.queryByText('Checking the holiday rule for that date…')).toBeNull();
    const retryButton = screen.getByRole('button', { name: 'Retry' });
    expect(retryButton.className).toMatch(/\bmin-h-11\b/);
    const saveButton = screen.getByRole('button', { name: 'Confirm & save schedule' });
    expect(saveButton.matches(':disabled')).toBe(true);

    await user.click(saveButton);
    expect(mocks.update).not.toHaveBeenCalled();

    // Missing payday_rule_at_effective_on in a 200 response also fails closed
    change('Effective date', '2026-08-15');
    expect(await screen.findByText('Could not check the holiday rule for that date. Retry before saving.')).toBeTruthy();
    expect(saveButton.matches(':disabled')).toBe(true);
    await user.click(saveButton);
    expect(mocks.update).not.toHaveBeenCalled();
  });

  it('retries a failed effective-date baseline and enables save once it succeeds', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-08-03T12:00:00+10:00'));

    const todayNoShift = {
      rule: 'no_shift' as const,
      rule_label: 'Keep the scheduled date',
      calendar: 'fed_and_guam' as const,
    };
    const aug10QueuedRule = {
      rule: 'next_business_day' as const,
      rule_label: 'Next business day (within 7 days of the period end)',
      calendar: 'fed_and_guam' as const,
    };
    const baseSettings = {
      ...retainedSettings.pay_schedule_settings,
      payday_rule: todayNoShift,
      operating_profile_lock_version: 2,
      open_calculated_history_runs: [],
    };
    let aug10Attempts = 0;
    let resolveRetry!: (value: PayScheduleSettingsResponse) => void;
    mocks.get.mockImplementation((params) => {
      if (!params?.effective_on) {
        return Promise.resolve({ pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: null } });
      }
      if (params.effective_on === '2026-08-10') {
        aug10Attempts += 1;
        if (aug10Attempts === 1) {
          return Promise.reject(new Error('Temporary outage'));
        }
        return new Promise((resolve) => { resolveRetry = resolve; });
      }
      return Promise.resolve({
        pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: todayNoShift },
      });
    });

    const user = userEvent.setup();
    await openPage();

    change('Effective date', '2026-08-10');
    expect(await screen.findByText('Could not check the holiday rule for that date. Retry before saving.')).toBeTruthy();
    const saveButton = screen.getByRole('button', { name: 'Confirm & save schedule' });
    expect(saveButton.matches(':disabled')).toBe(true);

    await user.click(screen.getByRole('button', { name: 'Retry' }));
    expect(screen.queryByText('Could not check the holiday rule for that date. Retry before saving.')).toBeNull();
    expect(screen.getByText('Checking the holiday rule for that date…')).toBeTruthy();
    expect(saveButton.matches(':disabled')).toBe(true);
    await waitFor(() => expect(aug10Attempts).toBe(2));

    await act(async () => {
      resolveRetry({
        pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: aug10QueuedRule },
      });
    });

    await waitForSaveReady();
    expect(screen.queryByText('Checking the holiday rule for that date…')).toBeNull();
    expect((screen.getByLabelText('If a payday falls on a weekend or bank holiday') as HTMLSelectElement).value).toBe('next_business_day');

    change('If a payday falls on a weekend or bank holiday', 'no_shift');
    change('Who told you this?', 'Override queued rule after retry succeeded');
    await user.click(saveButton);

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0]).toMatchObject({
      effective_on: '2026-08-10',
      payday_non_business_day_rule: 'no_shift',
      operating_profile_lock_version: 2,
    });
  });

  it('ignores a stale effective-date baseline response for an older date and waits for the current date', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-08-03T12:00:00+10:00'));

    const todayNoShift = {
      rule: 'no_shift' as const,
      rule_label: 'Keep the scheduled date',
      calendar: 'fed_and_guam' as const,
    };
    const aug10Rule = {
      rule: 'previous_business_day' as const,
      rule_label: 'Previous business day',
      calendar: 'fed_and_guam' as const,
    };
    const aug20Rule = {
      rule: 'next_business_day' as const,
      rule_label: 'Next business day (within 7 days of the period end)',
      calendar: 'fed_and_guam' as const,
    };
    const baseSettings = {
      ...retainedSettings.pay_schedule_settings,
      payday_rule: todayNoShift,
      operating_profile_lock_version: 2,
      open_calculated_history_runs: [],
    };
    let resolveAug10!: (value: PayScheduleSettingsResponse) => void;
    let resolveAug20!: (value: PayScheduleSettingsResponse) => void;
    let signalAug10: AbortSignal | undefined;
    mocks.get.mockImplementation((params, options) => {
      if (!params?.effective_on) {
        return Promise.resolve({ pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: null } });
      }
      if (params.effective_on === '2026-08-10') {
        signalAug10 = options?.signal;
        return new Promise((resolve) => { resolveAug10 = resolve; });
      }
      if (params.effective_on === '2026-08-20') {
        return new Promise((resolve) => { resolveAug20 = resolve; });
      }
      return Promise.resolve({
        pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: todayNoShift },
      });
    });

    const user = userEvent.setup();
    await openPage();

    const saveButton = screen.getByRole('button', { name: 'Confirm & save schedule' });
    const holidaySelect = screen.getByLabelText('If a payday falls on a weekend or bank holiday') as HTMLSelectElement;

    change('Effective date', '2026-08-10');
    await waitFor(() => expect(resolveAug10).toBeTypeOf('function'));

    // Change to a newer date while the older date's request is still in-flight
    change('Effective date', '2026-08-20');
    expect(signalAug10?.aborted).toBe(true);
    await waitFor(() => expect(resolveAug20).toBeTypeOf('function'));

    // Stale response for 2026-08-10 resolves out of order -> must be ignored
    await act(async () => {
      resolveAug10({
        pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: aug10Rule },
      });
    });

    expect(holidaySelect.value).toBe('no_shift');
    expect(screen.getByText('Checking the holiday rule for that date…')).toBeTruthy();
    expect(saveButton.matches(':disabled')).toBe(true);
    await user.click(saveButton);
    expect(mocks.update).not.toHaveBeenCalled();

    // Current response for 2026-08-20 resolves -> unlocks save with 2026-08-20 baseline
    await act(async () => {
      resolveAug20({
        pay_schedule_settings: { ...baseSettings, payday_rule_at_effective_on: aug20Rule },
      });
    });

    await waitForSaveReady();
    expect(screen.queryByText('Checking the holiday rule for that date…')).toBeNull();
    expect(holidaySelect.value).toBe('next_business_day');

    change('Who told you this?', 'Keep Aug 20 queued rule');
    await user.click(saveButton);
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0]).not.toHaveProperty('payday_non_business_day_rule');
    expect(mocks.update.mock.calls[0][0]).not.toHaveProperty('operating_profile_lock_version');
  });

  it('fetches the baseline immediately on load for the initial computed draft date, disables save while pending, and enables save on success', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));

    const todayRule = {
      rule: 'no_shift' as const,
      rule_label: 'Keep the scheduled date',
      calendar: 'fed_and_guam' as const,
    };
    const dec24QueuedRule = {
      rule: 'next_business_day' as const,
      rule_label: 'Next business day (within 7 days of the period end)',
      calendar: 'fed_and_guam' as const,
    };
    const savedOnDec10: PayScheduleSettingsResponse = {
      pay_schedule_settings: {
        ...nthWeekdaySaved.pay_schedule_settings,
        payday_rule: todayRule,
        operating_profile_lock_version: 3,
      },
    };
    let resolveDec24!: (value: PayScheduleSettingsResponse) => void;
    mocks.get.mockImplementation((params) => {
      if (!params?.effective_on) {
        return Promise.resolve({
          pay_schedule_settings: { ...savedOnDec10.pay_schedule_settings, payday_rule_at_effective_on: null },
        });
      }
      if (params.effective_on === '2026-12-24') {
        return new Promise((resolve) => { resolveDec24 = resolve; });
      }
      return Promise.resolve(withEffectiveRule(savedOnDec10, params));
    });

    const user = userEvent.setup();
    await openPage();
    recordConfirmation();

    // Saved schedule is 2026-12-10; buildForm computes 2026-12-24 and fetches baseline right away
    expect((screen.getByLabelText('Effective date') as HTMLInputElement).value).toBe('2026-12-24');
    await waitFor(() => expect(mocks.get).toHaveBeenCalledWith(
      { effective_on: '2026-12-24' },
      { signal: expect.any(AbortSignal) },
    ));

    const saveButton = screen.getByRole('button', { name: 'Confirm & save schedule' });
    expect(saveButton.matches(':disabled')).toBe(true);
    expect(screen.getByText('Checking the holiday rule for that date…')).toBeTruthy();
    await user.click(saveButton);
    expect(mocks.update).not.toHaveBeenCalled();

    await act(async () => {
      resolveDec24({
        pay_schedule_settings: {
          ...savedOnDec10.pay_schedule_settings,
          payday_rule_at_effective_on: dec24QueuedRule,
        },
      });
    });

    await waitForSaveReady();
    expect(screen.queryByText('Checking the holiday rule for that date…')).toBeNull();
    expect((screen.getByLabelText('If a payday falls on a weekend or bank holiday') as HTMLSelectElement).value).toBe('next_business_day');

    // Explicitly selecting Keep the date overrides the queued Dec 24 rule instead of dropping it
    change('If a payday falls on a weekend or bank holiday', 'no_shift');
    change('Who told you this?', 'Override queued Dec 24 rule');
    await user.click(saveButton);

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0]).toMatchObject({
      effective_on: '2026-12-24',
      payday_non_business_day_rule: 'no_shift',
      operating_profile_lock_version: 3,
    });
  });

  it('shows error with Retry and keeps save disabled when the initial computed draft date baseline fails', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));

    const dec24Rule = {
      rule: 'next_business_day' as const,
      rule_label: 'Next business day (within 7 days of the period end)',
      calendar: 'fed_and_guam' as const,
    };
    let dec24Attempts = 0;
    mocks.get.mockImplementation((params) => {
      if (!params?.effective_on) {
        return Promise.resolve({
          pay_schedule_settings: { ...nthWeekdaySaved.pay_schedule_settings, payday_rule_at_effective_on: null },
        });
      }
      if (params.effective_on === '2026-12-24') {
        dec24Attempts += 1;
        if (dec24Attempts === 1) {
          return Promise.reject(new Error('Baseline fetch failed'));
        }
        return Promise.resolve({
          pay_schedule_settings: {
            ...nthWeekdaySaved.pay_schedule_settings,
            payday_rule_at_effective_on: dec24Rule,
          },
        });
      }
      return Promise.resolve(withEffectiveRule(nthWeekdaySaved, params));
    });

    const user = userEvent.setup();
    await openPage();
    recordConfirmation();

    expect((screen.getByLabelText('Effective date') as HTMLInputElement).value).toBe('2026-12-24');
    expect(await screen.findByText('Could not check the holiday rule for that date. Retry before saving.')).toBeTruthy();
    expect(screen.queryByText('Checking the holiday rule for that date…')).toBeNull();
    const retryButton = screen.getByRole('button', { name: 'Retry' });
    expect(retryButton.className).toMatch(/\bmin-h-11\b/);
    const saveButton = screen.getByRole('button', { name: 'Confirm & save schedule' });
    expect(saveButton.matches(':disabled')).toBe(true);

    await user.click(saveButton);
    expect(mocks.update).not.toHaveBeenCalled();

    await user.click(retryButton);
    await waitForSaveReady();
    expect(dec24Attempts).toBe(2);
    expect(screen.queryByText('Could not check the holiday rule for that date. Retry before saving.')).toBeNull();
  });

  it('shows error with Retry and keeps save disabled when the initial computed draft date lookup omits payday_rule_at_effective_on', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-09T12:00:00+10:00'));

    const dec24Rule = {
      rule: 'next_business_day' as const,
      rule_label: 'Next business day (within 7 days of the period end)',
      calendar: 'fed_and_guam' as const,
    };
    let dec24Attempts = 0;
    mocks.get.mockImplementation((params) => {
      if (!params?.effective_on) {
        return Promise.resolve({
          pay_schedule_settings: { ...nthWeekdaySaved.pay_schedule_settings, payday_rule_at_effective_on: null },
        });
      }
      if (params.effective_on === '2026-12-24') {
        dec24Attempts += 1;
        return Promise.resolve({
          pay_schedule_settings: {
            ...nthWeekdaySaved.pay_schedule_settings,
            payday_rule_at_effective_on: dec24Attempts === 1 ? null : dec24Rule,
          },
        });
      }
      return Promise.resolve(withEffectiveRule(nthWeekdaySaved, params));
    });

    const user = userEvent.setup();
    await openPage();
    recordConfirmation();

    expect((screen.getByLabelText('Effective date') as HTMLInputElement).value).toBe('2026-12-24');
    expect(await screen.findByText('Could not check the holiday rule for that date. Retry before saving.')).toBeTruthy();
    expect(screen.queryByText('Checking the holiday rule for that date…')).toBeNull();
    const retryButton = screen.getByRole('button', { name: 'Retry' });
    const saveButton = screen.getByRole('button', { name: 'Confirm & save schedule' });
    expect(saveButton.matches(':disabled')).toBe(true);

    await user.click(saveButton);
    expect(mocks.update).not.toHaveBeenCalled();

    await user.click(retryButton);
    await waitForSaveReady();
    expect(dec24Attempts).toBe(2);
    expect(screen.queryByText('Could not check the holiday rule for that date. Retry before saving.')).toBeNull();
  });

  it('allows plain saves with no extra lookup when effective_on equals the saved schedule effective_on', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-08-03T12:00:00+10:00'));

    const savedSettingsSameDate: PayScheduleSettingsResponse = {
      pay_schedule_settings: {
        ...retainedSettings.pay_schedule_settings,
        pay_schedule: {
          ...retainedSettings.pay_schedule_settings.pay_schedule,
          effective_on: '2026-01-01',
        },
        payday_rule: {
          rule: 'keep_in_calendar_year',
          rule_label: 'Previous business day, keeping the pay count in the calendar year',
          calendar: 'fed_and_guam',
        },
        operating_profile_lock_version: 2,
        open_calculated_history_runs: [],
      },
    };
    mocks.get.mockImplementation((params) => {
      if (!params?.effective_on) {
        return Promise.resolve(savedSettingsSameDate);
      }
      // Keep the computed draft date lookup pending so only matching the saved date can enable save
      return new Promise(() => {});
    });

    const user = userEvent.setup();
    await openPage();

    const saveButton = screen.getByRole('button', { name: 'Confirm & save schedule' });
    expect(saveButton.matches(':disabled')).toBe(true);
    const callsBeforeMatch = mocks.get.mock.calls.length;

    // Matching the currently saved schedule's effective_on unlocks plain save with no extra lookup
    change('Effective date', '2026-01-01');
    expect(saveButton.matches(':disabled')).toBe(false);
    expect(screen.queryByText('Checking the holiday rule for that date…')).toBeNull();
    expect(mocks.get).toHaveBeenCalledTimes(callsBeforeMatch);

    change('Who told you this?', 'Plain save at saved effective date');
    await user.click(saveButton);

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][0]).not.toHaveProperty('payday_non_business_day_rule');
    expect(mocks.update.mock.calls[0][0]).not.toHaveProperty('operating_profile_lock_version');
    expect(mocks.get).not.toHaveBeenCalledWith({ effective_on: '2026-01-01' }, expect.anything());
  });
});
