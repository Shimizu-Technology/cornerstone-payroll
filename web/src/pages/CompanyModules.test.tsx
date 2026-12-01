// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { moduleSwitchesApi, type CompanyModule, type ModuleSwitchStatus } from '@/services/module-switches';
import { CompanyModules } from './CompanyModules';

vi.mock('@/services/module-switches', () => ({
  moduleSwitchesApi: { get: vi.fn(), update: vi.fn(), previewCatchUp: vi.fn() },
}));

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
  beforeEach(() => vi.resetAllMocks());
  afterEach(cleanup);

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
});
