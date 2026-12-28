// @vitest-environment jsdom
import { ClerkInstanceContext } from '@clerk/shared/react';
import { cleanup, fireEvent, render as renderBase, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ContextType, PropsWithChildren, ReactElement } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError, MFA_REQUIRED_EVENT } from '@/services/api';
import { moduleSwitchesApi, type CompanyModule, type ModuleSwitchStatus } from '@/services/module-switches';
import { CompanyModules } from './CompanyModules';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';

const refreshCompanies = vi.hoisted(() => vi.fn());
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ refreshCompanies }) }));
vi.mock('@/services/module-switches', () => ({
  moduleSwitchesApi: { get: vi.fn(), update: vi.fn(), previewCatchUp: vi.fn(), sendWithToken: vi.fn() },
}));

// The real Clerk step-up hook, whatever the build's Clerk key, against a
// stubbed Clerk instance (as in useStepUpRequest.test.tsx).
const { getToken } = vi.hoisted(() => ({ getToken: vi.fn() }));
vi.mock('@clerk/react', async (importOriginal) => ({
  ...await importOriginal<typeof import('@clerk/react')>(),
  useAuth: () => ({ getToken }),
}));
vi.mock('@/components/timekeeping/TimekeepingPolicySettingsCard', () => ({
  TimekeepingPolicySettingsCard: ({ companyId, onWordingApprovalChange }: { companyId?: number; onWordingApprovalChange?: () => void }) => (
    <div data-testid="timekeeping-policy-card">
      {companyId}
      <button type="button" onClick={onWordingApprovalChange}>Approval changed</button>
    </div>
  ),
}));
vi.mock('@/lib/useOptionalStepUpRequest', async () => ({
  useOptionalStepUpRequest: (await import('@/lib/useStepUpRequest')).useStepUpRequest,
}));

type Clerk = NonNullable<ContextType<typeof ClerkInstanceContext>>['value'];
const openReverification = vi.fn<Clerk['__internal_openReverification']>();
const clerk = {
  __internal_openReverification: openReverification,
  session: { reload: () => Promise.resolve() },
} as unknown as Clerk;
const wrapper = ({ children }: PropsWithChildren) =>
  <ClerkInstanceContext.Provider value={{ value: clerk }}>{children}</ClerkInstanceContext.Provider>;
const render = (ui: ReactElement) => renderBase(ui, { wrapper });

const off: CompanyModule = {
  key: 'hr.checklists', label: 'Staff checklists', on: false, latest_id: null,
  parent_label: null, parent_on: true, activation_blocker: null, required_checks: {},
  missed_notifications: 0, history: [],
};
const on: CompanyModule = {
  ...off, on: true, latest_id: 18,
  history: [{ id: 18, on: true, at: '2026-12-01T18:00:00Z', by: 'Example Administrator' }],
};
const defaultStatus: ModuleSwitchStatus = { guam_today: '2026-12-02', practice_copy: false, modules: [off] };

describe('CompanyModules', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    getToken.mockResolvedValue('session-token');
  });
  afterEach(() => { cleanup(); setClerkImpersonating(false); });

  it('lists modules during Sign in as but turns none on or off, and says why once', async () => {
    setClerkImpersonating(true);
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [off, { ...on, key: 'payroll.firm_ops', label: 'Team access' }] });
    render(<CompanyModules companyId={7} canManage />);
    expect(await screen.findByText('Team access')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /^Turn (on|off) / })).toBeNull();
    expect(screen.queryByText(/Changes take effect immediately/)).toBeNull();
  });

  it('leaves the note to the page around it when asked', async () => {
    setClerkImpersonating(true);
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue(defaultStatus);
    render(<CompanyModules companyId={7} canManage supportSessionNote={false} />);
    expect(await screen.findByText('Staff checklists')).toBeTruthy();
    expect(screen.queryByText(SUPPORT_SESSION_ACCESS_NOTE)).toBeNull();
    expect(screen.queryByRole('button', { name: /^Turn (on|off) / })).toBeNull();
  });

  it('shows pass and failure reasons for both W-4 signing modes to staff', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({
      ...defaultStatus,
      w4_readiness: {
        self_service: [
          { key: 'counsel_text', name: 'Self-service text', status: 'passed', detail: 'Demo approval uses draft wording.' },
          { key: 'w4_mfa', name: 'Two-step sign-in', status: 'failed', detail: 'Enable REQUIRE_MFA on both services.' },
        ],
        assisted_in_person: [
          { key: 'assisted_proxy', name: 'Assisted signing proxy secret', status: 'failed', detail: 'Configure the proxy secret.' },
        ],
      },
    });
    render(<CompanyModules companyId={7} canManage={false} />);
    const panel = within(await screen.findByRole('region', { name: 'W-4 readiness' }));
    expect(panel.getByRole('heading', { name: 'Employee self-service' })).toBeTruthy();
    expect(panel.getByRole('heading', { name: 'Assisted in-person signing' })).toBeTruthy();
    expect(panel.getByText('Passed')).toBeTruthy();
    expect(panel.getAllByText('Blocked')).toHaveLength(2);
    expect(panel.getByText('Demo approval uses draft wording.')).toBeTruthy();
    expect(panel.getByText('Enable REQUIRE_MFA on both services.')).toBeTruthy();
    expect(panel.getByText('Configure the proxy secret.')).toBeTruthy();
  });

  it('turns on an off module for the selected client and renders the saved Guam history', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue(defaultStatus);
    vi.mocked(moduleSwitchesApi.update).mockResolvedValue({ ...defaultStatus, modules: [on] });
    const user = userEvent.setup();
    render(<CompanyModules companyId={7} canManage />);
    await user.click(await screen.findByRole('button', { name: 'Turn on Staff checklists' }));
    await user.click(screen.getByRole('button', { name: 'Confirm turn on' }));

    expect(moduleSwitchesApi.update).toHaveBeenCalledWith(7, {
      key: off.key, on: true, expected_id: null, checks: {}, catch_up_from: null,
    });
    expect(await screen.findByText('Staff checklists turned on.')).toBeTruthy();
    expect(screen.getByText(/Dec 2, 2026.*by Example Administrator/)).toBeTruthy();
    // Menu hints (Time & shifts after the phone clock, for one) come from the companies list.
    expect(refreshCompanies).toHaveBeenCalledTimes(1);
  });

  it('reloads the companies list after turning on the phone clock, so Time & shifts appears', async () => {
    const phoneClock: CompanyModule = { ...off, key: 'timekeeping.phone_clock', label: 'Phone clock' };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [phoneClock] });
    vi.mocked(moduleSwitchesApi.update).mockResolvedValue({ ...defaultStatus, modules: [{ ...phoneClock, on: true, latest_id: 9 }] });
    const user = userEvent.setup();
    render(<CompanyModules companyId={7} canManage />);
    await user.click(await screen.findByRole('button', { name: 'Turn on Phone clock' }));
    await user.click(screen.getByRole('button', { name: 'Confirm turn on' }));
    expect(await screen.findByText('Phone clock turned on.')).toBeTruthy();
    expect(refreshCompanies).toHaveBeenCalledTimes(1);
  });

  it('shows switch-on warnings in the turn-on form without blocking it', async () => {
    const certified: CompanyModule = {
      ...off, key: 'payroll.certified_payroll', label: 'Certified payroll',
      activation_warnings: ['Pay periods on this schedule split workweeks. Overtime is checked across both payrolls.'],
    };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [certified] });
    const user = userEvent.setup();
    render(<CompanyModules companyId={7} canManage />);
    await user.click(await screen.findByRole('button', { name: 'Turn on Certified payroll' }));
    expect(screen.getByText('Pay periods on this schedule split workweeks. Overtime is checked across both payrolls.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Confirm turn on' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it.each(['Client', 'Cornerstone'])('requires selecting %s as the Guam new-hire report submitter before saving', async submitter => {
    const report = { ...off, key: 'hr.new_hire_report', label: 'Guam new-hire reports',
      required_checks: { submitter: 'Who submits?' }, missed_task_sources: 2 };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [report] });
    vi.mocked(moduleSwitchesApi.update).mockResolvedValue({ ...defaultStatus, modules: [{ ...report, on: true }] });
    const user = userEvent.setup();
    render(<CompanyModules companyId={7} canManage />);
    await user.click(await screen.findByRole('button', { name: 'Turn on Guam new-hire reports' }));
    expect(screen.getByText(/2 hires or rehires missing Guam new-hire reporting tasks/)).toBeTruthy();
    const select = screen.getByRole<HTMLSelectElement>('combobox', { name: 'Who submits?' });
    const confirm = screen.getByRole('button', { name: 'Confirm turn on' });
    expect(select.value).toBe('');
    await user.click(confirm);
    expect(moduleSwitchesApi.update).not.toHaveBeenCalled();
    await user.selectOptions(select, submitter);
    await user.click(confirm);
    expect(moduleSwitchesApi.update).toHaveBeenCalledWith(7, {
      key: report.key, on: true, expected_id: null, checks: { submitter }, catch_up_from: null,
    });
    expect(await screen.findByText('Guam new-hire reports turned on.')).toBeTruthy();
  });

  it('asks for a reason, discloses closing open children and reloads state on a conflict', async () => {
    const child = { ...on, key: 'hr.checklists.client_view', label: 'Client checklists', parent_label: 'Staff checklists' };
    vi.mocked(moduleSwitchesApi.get)
      .mockResolvedValueOnce({ ...defaultStatus, modules: [on, child] })
      .mockResolvedValueOnce(defaultStatus);
    vi.mocked(moduleSwitchesApi.update).mockRejectedValue(new ApiError('This module changed.', 409));
    const user = userEvent.setup();
    render(<CompanyModules companyId={7} canManage />);
    await user.click(await screen.findByRole('button', { name: 'Turn off Staff checklists' }));
    const form = within(screen.getByRole('form', { name: 'Turn off Staff checklists' }));
    expect(form.getByText('Also turns off Client checklists.')).toBeTruthy();
    expect(form.getByText(/at most one per person/)).toBeTruthy();

    await user.type(form.getByLabelText('Reason for turning off'), 'Pause rollout');
    await user.click(form.getByRole('button', { name: 'Confirm turn off' }));
    expect(moduleSwitchesApi.update).toHaveBeenCalledWith(7, { key: on.key, on: false, expected_id: 18, reason: 'Pause rollout' });
    expect((await form.findByRole('alert')).textContent).toContain('This module changed.');
    await user.click(form.getByRole('button', { name: 'Reload modules' }));
    expect(await screen.findByRole('button', { name: 'Turn on Staff checklists' })).toBeTruthy();
  });

  it('shows the schedule cap warning and records the selected recipient terms', async () => {
    const remittance = {
      ...off, key: 'payroll.remittance_estimates', label: 'Remittance estimates',
      remittance_readiness: {
        schedule_id: 27, schedule_frequency: 'semimonthly', pay_date_rule: 'days_after_period_end',
        pay_date_offset_days: 9, statutory_cap_warning: true, recipients: ['Example Retirement'],
        generic_order_recipients: ['Child support agency'],
      },
    };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [remittance] });
    vi.mocked(moduleSwitchesApi.update).mockResolvedValue({ ...defaultStatus, modules: [{ ...remittance, on: true }] });
    const user = userEvent.setup();
    render(<CompanyModules companyId={7} canManage />);
    await user.click(await screen.findByRole('button', { name: 'Turn on Remittance estimates' }));
    expect(screen.getByText(/more than seven days/)).toBeTruthy();
    expect(screen.getByText(/Child support agency will always need review/)).toBeTruthy();
    await user.type(screen.getByLabelText('Calendar-day counting approval'), 'Synthetic approval');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Example Retirement' }), 'earlier_term_applies');
    await user.click(screen.getByRole('button', { name: 'Confirm turn on' }));

    expect(moduleSwitchesApi.update).toHaveBeenCalledWith(7, {
      key: remittance.key, on: true, expected_id: null, catch_up_from: null,
      checks: {
        pay_schedule: 27, counting_rule: 'Synthetic approval', earlier_terms: { 'Example Retirement': 'earlier_term_applies' },
      },
    });
  });

  it('shows the timekeeping policy beside Phone clock to staff who manage modules', async () => {
    const phoneClock: CompanyModule = {
      ...off, key: 'timekeeping.phone_clock', label: 'Phone clock',
      activation_blocker: 'Phone clock is available for demo companies only during Phase 1.',
    };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [phoneClock] });
    render(<CompanyModules companyId={7} canManage />);
    expect((await screen.findByTestId('timekeeping-policy-card')).textContent).toContain('7');
    cleanup();

    render(<CompanyModules companyId={7} canManage={false} />);
    expect(await screen.findByText('Phone clock')).toBeTruthy();
    expect(screen.queryByTestId('timekeeping-policy-card')).toBeNull();
    cleanup();

    vi.mocked(moduleSwitchesApi.get).mockResolvedValue(defaultStatus);
    render(<CompanyModules companyId={7} canManage />);
    expect(await screen.findByText('Staff checklists')).toBeTruthy();
    expect(screen.queryByTestId('timekeeping-policy-card')).toBeNull();
  });

  it('refreshes Phone clock readiness after the wording approval is recorded or withdrawn', async () => {
    const needed: CompanyModule = {
      ...off, key: 'timekeeping.phone_clock', label: 'Phone clock',
      activation_blocker: 'Record the client’s approval of the time clock rules and worker wording in Timekeeping policy before turning on Phone clock.',
    };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValueOnce({ ...defaultStatus, modules: [needed] });
    render(<CompanyModules companyId={7} canManage />);
    expect(await screen.findByText(needed.activation_blocker as string)).toBeTruthy();

    vi.mocked(moduleSwitchesApi.get).mockResolvedValueOnce({ ...defaultStatus, modules: [{ ...needed, activation_blocker: null }] });
    fireEvent.click(screen.getByRole('button', { name: 'Approval changed' }));

    await waitFor(() => expect(screen.queryByText(needed.activation_blocker as string)).toBeNull());
    expect(moduleSwitchesApi.get).toHaveBeenCalledTimes(2);
    // The policy card stays mounted, so an approval in progress isn't lost.
    expect(screen.getByTestId('timekeeping-policy-card')).toBeTruthy();
  });

  it('renders practice modules off without toggle controls', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, practice_copy: true });
    render(<CompanyModules companyId={7} canManage />);
    expect(await screen.findByText('Modules are off in practice copies.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Turn on Staff checklists' })).toBeNull();
  });

  it('requires a successful catch-up preview for the selected date before confirming', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue(defaultStatus);
    vi.mocked(moduleSwitchesApi.previewCatchUp)
      .mockRejectedValueOnce(new Error('Preview failed'))
      .mockResolvedValueOnce({ employees: 2, sources: 3 });
    vi.mocked(moduleSwitchesApi.update).mockResolvedValue({ ...defaultStatus, modules: [on] });
    const user = userEvent.setup();
    render(<CompanyModules companyId={7} canManage />);
    await user.click(await screen.findByRole('button', { name: 'Turn on Staff checklists' }));
    const date = screen.getByLabelText('Catch-up from (optional)');
    const confirm = screen.getByRole<HTMLButtonElement>('button', { name: 'Confirm turn on' });

    fireEvent.change(date, { target: { value: '2026-11-29' } });
    expect(await screen.findByText(/The preview could not be loaded/)).toBeTruthy();
    expect(confirm.disabled).toBe(true);
    fireEvent.change(date, { target: { value: '2026-11-30' } });
    expect(await screen.findByText(/2 employees across 3 hires or status changes/)).toBeTruthy();
    expect(moduleSwitchesApi.previewCatchUp).toHaveBeenLastCalledWith(7, '2026-11-30', expect.any(AbortSignal));
    await user.click(confirm);
    expect(moduleSwitchesApi.update).toHaveBeenCalledWith(7, expect.objectContaining({ catch_up_from: '2026-11-30' }));
  });

  it('explains that turning off the W-4 summary hides it and keeps saved elections', async () => {
    const summary = { ...on, key: 'hr.w4_summary', label: 'Paper W-4 summary' };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [summary] });
    const user = userEvent.setup();
    render(<CompanyModules companyId={7} canManage />);

    await user.click(await screen.findByRole('button', { name: 'Turn off Paper W-4 summary' }));
    const form = within(screen.getByRole('form', { name: 'Turn off Paper W-4 summary' }));
    expect(form.getByText('Turning this off hides the W-4 summary. Saved W-4 elections stay unchanged. Nothing is deleted.')).toBeTruthy();
    expect(form.queryByText(/stops new messages/)).toBeNull();
  });

  it('offers catch-up only for the task-seeding module and bounds the date in Guam', async () => {
    const child = { ...off, key: 'hr.checklists.client_view', label: 'Client checklists', parent_label: 'Staff checklists' };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [off, child] });
    const user = userEvent.setup();
    render(<CompanyModules companyId={7} canManage />);

    await user.click(await screen.findByRole('button', { name: 'Turn on Client checklists' }));
    expect(screen.queryByLabelText('Catch-up from (optional)')).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Turn on Staff checklists' }));
    const catchUp = screen.getByLabelText('Catch-up from (optional)');
    expect(catchUp.getAttribute('min')).toBe('2026-10-03');
    expect(catchUp.getAttribute('max')).toBe('2026-12-02');
  });

  it('shows pre-activation setup links for policies and credentials and blocks credentials turn-on until an active type exists', async () => {
    const policiesOff: CompanyModule = {
      ...off, key: 'hr.policies', label: 'Policies', parent_label: 'Staff checklists', parent_on: true,
    };
    const credsBlocked: CompanyModule = {
      ...off,
      key: 'hr.credentials',
      label: 'Credentials',
      parent_label: 'Staff checklists',
      parent_on: true,
      activation_blocker: 'Add at least one active credential type before turning on Credentials.',
    };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [on, policiesOff, credsBlocked] });
    render(<CompanyModules companyId={7} canManage />);

    const policiesLink = await screen.findByRole('link', { name: 'Set up policies (not active yet)' });
    expect(policiesLink.getAttribute('href')).toBe('/companies/7/policies');
    const credsLink = screen.getByRole('link', { name: 'Set up credential types (not active yet)' });
    expect(credsLink.getAttribute('href')).toBe('/companies/7/credentials');
    expect(screen.getByText('Add at least one active credential type before turning on Credentials.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Turn on Credentials' })).toBeNull();
  });

  it('links each pay run the Phone clock go-live blocker names, and shows nothing extra for another blocker', async () => {
    const blocked: CompanyModule = {
      ...off, key: 'timekeeping.phone_clock', label: 'Phone clock', parent_label: null, parent_on: true,
      activation_blocker: "Time tracking can't start for this company yet. It has 1 pay run to review first.",
      activation_blocker_runs: [{ id: 42, label: 'regular payroll paid Nov 13, 2026 (committed, time needs an admin’s review)' }],
    };
    const other: CompanyModule = { ...off, key: 'hr.credentials', label: 'Credentials', activation_blocker: 'Add a type.', activation_blocker_runs: [] };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [blocked, other] });
    render(<CompanyModules companyId={7} canManage />);

    const link = await screen.findByRole('link', { name: 'Review regular payroll paid Nov 13, 2026 (committed, time needs an admin’s review)' });
    expect(link.getAttribute('href')).toBe('/companies/7/pay-runs/42/overview');
    expect(screen.getAllByRole('list', { name: 'Pay runs to review' })).toHaveLength(1);
    expect(screen.queryByRole('button', { name: 'Turn on Phone clock' })).toBeNull();
  });

  it('turns on credentials without a typed attestation once an active credential type exists', async () => {
    const credsReady: CompanyModule = {
      ...off, key: 'hr.credentials', label: 'Credentials', parent_label: 'Staff checklists', parent_on: true,
    };
    const credsOn: CompanyModule = {
      ...credsReady,
      on: true,
      latest_id: 22,
      history: [{
        id: 22,
        on: true,
        at: '2026-12-01T18:00:00Z',
        by: 'Example Administrator',
        checks: [{ key: 'credential_type', label: 'At least one active credential type defined', result: '1 active type: DPHSS Health Certificate' }],
      }],
    };
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [on, credsReady] });
    vi.mocked(moduleSwitchesApi.update).mockResolvedValue({ ...defaultStatus, modules: [on, credsOn] });
    const user = userEvent.setup();
    render(<CompanyModules companyId={7} canManage />);

    await user.click(await screen.findByRole('button', { name: 'Turn on Credentials' }));
    const form = within(screen.getByRole('form', { name: 'Turn on Credentials' }));
    expect(form.queryByRole('textbox')).toBeNull();
    await user.click(form.getByRole('button', { name: 'Confirm turn on' }));

    expect(moduleSwitchesApi.update).toHaveBeenCalledWith(7, {
      key: 'hr.credentials', on: true, expected_id: null, checks: {}, catch_up_from: null,
    });
    expect(await screen.findByText('Credentials turned on.')).toBeTruthy();
  });

  describe('Digital W-4', () => {
    const summary: CompanyModule = { ...on, key: 'hr.w4_summary', label: 'Paper W-4 summary' };
    const digital: CompanyModule = {
      ...off, key: 'hr.w4_digital', label: 'Digital W-4', parent_label: 'Paper W-4 summary', parent_on: true,
      required_checks: { staff_script: 'Staff paper W-4 and exempt walkthrough passed for this client' },
      note: 'Arrives with paper W-4 entry. Until then, turning this on changes nothing.',
      second_factor_required: true,
    };
    const digitalOn: CompanyModule = { ...digital, on: true, latest_id: 31 };
    const transition = {
      key: 'hr.w4_digital', on: true, expected_id: null, checks: { staff_script: 'Walkthrough passed' }, catch_up_from: null,
    };
    const reverification = () => Response.json({
      clerk_error: {
        type: 'forbidden', reason: 'reverification-error',
        metadata: { reverification: { level: 'second_factor', afterMinutes: 10 } },
      },
    }, { status: 403 });

    async function confirmTurnOn() {
      const user = userEvent.setup();
      render(<CompanyModules companyId={7} canManage />);
      expect(await screen.findByText(digital.note!)).toBeTruthy();
      await user.click(screen.getByRole('button', { name: 'Turn on Digital W-4' }));
      const form = within(screen.getByRole('form', { name: 'Turn on Digital W-4' }));
      expect(form.getByText(/confirm it’s you with your second sign-in step, such as a text-message code or passkey/)).toBeTruthy();
      await user.type(form.getByLabelText(digital.required_checks.staff_script), 'Walkthrough passed');
      await user.click(form.getByRole('button', { name: 'Confirm turn on' }));
      return form;
    }

    beforeEach(() => {
      vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [summary, digital] });
    });

    it('asks Clerk for a second factor and retries the turn-on with the verified token', async () => {
      getToken.mockResolvedValueOnce('session-token').mockResolvedValueOnce('verified-token');
      openReverification.mockImplementation(props => props?.afterVerification?.({}));
      vi.mocked(moduleSwitchesApi.sendWithToken)
        .mockResolvedValueOnce(reverification())
        .mockResolvedValueOnce(Response.json({ ...defaultStatus, modules: [summary, digitalOn] }));

      await confirmTurnOn();

      expect(await screen.findByText('Digital W-4 turned on.')).toBeTruthy();
      expect(openReverification).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ level: 'second_factor' }));
      expect(vi.mocked(moduleSwitchesApi.sendWithToken).mock.calls).toEqual([
        ['session-token', 7, transition], ['verified-token', 7, transition],
      ]);
      expect(moduleSwitchesApi.update).not.toHaveBeenCalled();
    });

    it('explains enrollment in place without starting the app-wide sign-in MFA flow', async () => {
      const onMfa = vi.fn();
      window.addEventListener(MFA_REQUIRED_EVENT, onMfa);
      vi.mocked(moduleSwitchesApi.sendWithToken).mockResolvedValueOnce(Response.json({
        error: 'Set up two-step sign-in on your own account before turning on Digital W-4.', code: 'mfa_enrollment_required',
      }, { status: 403 }));
      try {
        const form = await confirmTurnOn();

        expect((await form.findByRole('alert')).textContent)
          .toBe('Set up two-step sign-in on your own account before turning on Digital W-4.');
        expect(onMfa).not.toHaveBeenCalled();
        expect(openReverification).not.toHaveBeenCalled();
        expect(form.getByRole('button', { name: 'Confirm turn on' })).toBeTruthy();
      } finally {
        window.removeEventListener(MFA_REQUIRED_EVENT, onMfa);
      }
    });

    it('reports a cancelled sign-in check without changing the module', async () => {
      openReverification.mockImplementation(props => props?.afterVerificationCancelled?.());
      vi.mocked(moduleSwitchesApi.sendWithToken).mockResolvedValueOnce(reverification());

      const form = await confirmTurnOn();

      expect((await form.findByRole('alert')).textContent).toBe('Sign-in check cancelled. Nothing was changed.');
      expect(moduleSwitchesApi.sendWithToken).toHaveBeenCalledTimes(1);
      expect(screen.queryByText('Digital W-4 turned on.')).toBeNull();
    });

    it('turns Digital W-4 off without a step-up and keeps saved elections', async () => {
      vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [summary, digitalOn] });
      vi.mocked(moduleSwitchesApi.update).mockResolvedValue({ ...defaultStatus, modules: [summary, digital] });
      const user = userEvent.setup();
      render(<CompanyModules companyId={7} canManage />);

      await user.click(await screen.findByRole('button', { name: 'Turn off Digital W-4' }));
      const form = within(screen.getByRole('form', { name: 'Turn off Digital W-4' }));
      expect(form.getByText('Saved W-4 elections stay unchanged. Nothing is deleted.')).toBeTruthy();
      await user.type(form.getByLabelText('Reason for turning off'), 'Pause rollout');
      await user.click(form.getByRole('button', { name: 'Confirm turn off' }));

      expect(moduleSwitchesApi.update).toHaveBeenCalledWith(7, { key: 'hr.w4_digital', on: false, expected_id: 31, reason: 'Pause rollout' });
      expect(moduleSwitchesApi.sendWithToken).not.toHaveBeenCalled();
    });

    it('turns Signed paper form uploads off with retention messaging and keeps saved uploads', async () => {
      const uploadsOn: CompanyModule = {
        ...on,
        key: 'hr.signed_form_uploads',
        label: 'Signed paper form uploads',
        latest_id: 41,
        required_checks: {
          upload_walkthrough: 'Signed paper form upload, download, private-bucket and role-restriction walkthrough passed for this client',
          r2_private_bucket: 'Production bucket has no r2.dev or custom-domain public access',
          r2_no_overwrite_412: 'A second PUT to the same key on staging R2 returns 412',
        },
        second_factor_required: true,
      };
      const uploadsOff: CompanyModule = { ...uploadsOn, on: false };
      vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [uploadsOn] });
      vi.mocked(moduleSwitchesApi.update).mockResolvedValue({ ...defaultStatus, modules: [uploadsOff] });
      const user = userEvent.setup();
      render(<CompanyModules companyId={7} canManage />);

      await user.click(await screen.findByRole('button', { name: 'Turn off Signed paper form uploads' }));
      const form = within(screen.getByRole('form', { name: 'Turn off Signed paper form uploads' }));
      expect(form.getByText('Turning this off hides signed paper form uploads. Saved uploads stay retained and unchanged. Nothing is deleted.')).toBeTruthy();
      await user.type(form.getByLabelText('Reason for turning off'), 'Pause uploads');
      await user.click(form.getByRole('button', { name: 'Confirm turn off' }));

      expect(moduleSwitchesApi.update).toHaveBeenCalledWith(7, {
        key: 'hr.signed_form_uploads',
        on: false,
        expected_id: 41,
        reason: 'Pause uploads',
      });
    });

    it('blocks turning on Phone clock in a real company while hiding the Turn on action', async () => {
      const phoneClockBlocked: CompanyModule = {
        ...off,
        key: 'timekeeping.phone_clock',
        label: 'Phone clock',
        activation_blocker: 'This timekeeping module is available for demo companies only during Phase 1.',
      };
      vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [phoneClockBlocked] });
      render(<CompanyModules companyId={7} canManage />);

      expect(await screen.findByText('This timekeeping module is available for demo companies only during Phase 1.')).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Turn on Phone clock' })).toBeNull();
    });

    it('renders "paid on period end" for remittance readiness when days after period end is 0', async () => {
      const remittanceZero: CompanyModule = {
        ...off,
        key: 'payroll.remittance_estimates',
        label: 'Remittance estimates',
        remittance_readiness: {
          schedule_id: 31,
          schedule_frequency: 'semimonthly',
          pay_date_rule: 'days_after_period_end',
          pay_date_offset_days: 0,
          statutory_cap_warning: false,
          recipients: [],
          generic_order_recipients: [],
        },
      };
      vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, modules: [remittanceZero] });
      const user = userEvent.setup();
      render(<CompanyModules companyId={7} canManage />);

      await user.click(await screen.findByRole('button', { name: 'Turn on Remittance estimates' }));
      expect(screen.getByText('Confirmed semimonthly schedule · paid on period end')).toBeTruthy();
      expect(screen.queryByText(/payday 0 days after period end/)).toBeNull();
    });
  });
});
