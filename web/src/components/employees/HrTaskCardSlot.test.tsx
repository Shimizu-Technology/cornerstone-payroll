// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import api, { ApiError } from '@/services/api';
import HrTaskCardSlot from './HrTaskCardSlot';

vi.mock('@/services/api', async importOriginal => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), patch: vi.fn() },
}));

const task = {
  id: 1, label: 'Review onboarding paperwork', lifecycle_kind: 'onboarding', owner_party: 'client',
  status: 'open', completed_on: null, writable: true, lock_version: 0, activation_ended_on: null,
};
const checklist = { turned_off_at: null, tasks: [task] };

describe('HrTaskCardSlot', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(cleanup);

  it('keeps the client owner label after completion', async () => {
    vi.mocked(api.get).mockResolvedValue(checklist);
    vi.mocked(api.patch).mockResolvedValue({ ...task, status: 'done', writable: false, lock_version: 1 });
    const user = userEvent.setup();
    render(<HrTaskCardSlot companyId={7} employeeId={9} audience="client" />);

    await user.click(await screen.findByRole('button', { name: 'Update Review onboarding paperwork' }));
    await user.click(screen.getByRole('button', { name: 'Mark done' }));

    expect(await screen.findByText('Done')).toBeTruthy();
    expect(screen.getByText('You ·')).toBeTruthy();
    expect(api.patch).toHaveBeenCalledWith('/client/employees/9/hr_tasks/1',
      { status: 'done', note: '', lock_version: 0 }, { companyId: 7 });
  });

  it('keeps the client owner label for a read-only client and hides update controls', async () => {
    vi.mocked(api.get).mockResolvedValue({ ...checklist, tasks: [{ ...task, writable: false }] });
    render(<HrTaskCardSlot companyId={7} employeeId={9} audience="client" />);
    expect(await screen.findByText('You ·')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Update/ })).toBeNull();
  });

  it('hides an empty closed checklist', async () => {
    vi.mocked(api.get).mockResolvedValue({ turned_off_at: '2026-11-29T18:00:00Z', tasks: [] });
    const { container } = render(<HrTaskCardSlot companyId={7} employeeId={9} audience="staff" />);
    await waitFor(() => expect(api.get).toHaveBeenCalled());
    expect(container.innerHTML).toBe('');
  });

  it('reloads a conflict with fresh versions and closes all editors', async () => {
    const other = { ...task, id: 2, label: 'Other paperwork' };
    let taskReads = 0;
    vi.mocked(api.get).mockImplementation(async path => {
      if (path.endsWith('/hr_tasks')) {
        taskReads += 1;
        return taskReads === 1
          ? { ...checklist, tasks: [task, other] }
          : { ...checklist, tasks: [{ ...task, lock_version: 2 }, other] };
      }
      return undefined;
    });
    vi.mocked(api.patch)
      .mockRejectedValueOnce(new ApiError('This task changed.', 409))
      .mockResolvedValueOnce({ ...task, status: 'done', writable: false, lock_version: 3 });
    const user = userEvent.setup();
    render(<HrTaskCardSlot companyId={7} employeeId={9} audience="staff" />);

    await user.click(await screen.findByRole('button', { name: 'Update Review onboarding paperwork' }));
    await user.click(screen.getByRole('button', { name: 'Update Other paperwork' }));
    const form = () => within(screen.getByRole('form', { name: task.label }));
    await user.type(form().getByLabelText('Note'), 'Fixture review');
    await user.click(form().getByRole('button', { name: 'Save status' }));
    expect((await form().findByRole('alert')).textContent).toContain('This task changed.');

    await user.click(form().getByRole('button', { name: 'Reload checklist' }));
    const update = await screen.findByRole('button', { name: 'Update Review onboarding paperwork' });
    expect(screen.queryAllByRole('form')).toHaveLength(0);
    expect(screen.queryByText('This task changed.')).toBeNull();
    await user.click(update);
    await user.type(form().getByLabelText('Note'), 'Reviewed fresh state');
    await user.click(form().getByRole('button', { name: 'Save status' }));
    expect(api.patch).toHaveBeenLastCalledWith('/admin/employees/9/hr_tasks/1',
      { status: 'done', note: 'Reviewed fresh state', lock_version: 2 }, { companyId: 7 });
  });
});
