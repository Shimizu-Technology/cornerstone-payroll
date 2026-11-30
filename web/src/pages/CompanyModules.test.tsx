// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { moduleSwitchesApi, type CompanyModule, type ModuleSwitchStatus } from '@/services/module-switches';
import { CompanyModules } from './CompanyModules';

vi.mock('@/services/module-switches', () => ({
  moduleSwitchesApi: { get: vi.fn(), update: vi.fn() },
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
});
