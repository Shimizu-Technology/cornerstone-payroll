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

  it('renders practice modules off without toggle controls', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...defaultStatus, practice_copy: true });
    render(<CompanyModules companyId={7} canManage />);
    expect(await screen.findByText('Modules are off in practice copies.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Turn on Staff checklists' })).toBeNull();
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
});
