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

// The policy and credential cards load their own data and have their own tests.
vi.mock('@/components/employees/EmployeePoliciesCard', () => ({ EmployeePoliciesCard: () => null }));
vi.mock('@/components/employees/EmployeeCredentialsCard', () => ({ EmployeeCredentialsCard: () => null }));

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

  it.each([
    { audience: 'staff', noteLabel: 'Note', submitLabel: 'Save status' },
    { audience: 'client', noteLabel: 'Note (optional)', submitLabel: 'Mark done' },
  ] as const)('shows the private identifier hint and a rejected note to $audience', async ({ audience, noteLabel, submitLabel }) => {
    const error = 'Remove document numbers and Social Security numbers from the record';
    vi.mocked(api.get).mockResolvedValue(checklist);
    vi.mocked(api.patch).mockRejectedValue(new ApiError(error, 422));
    const user = userEvent.setup();
    render(<HrTaskCardSlot companyId={7} employeeId={9} audience={audience} />);

    await user.click(await screen.findByRole('button', { name: 'Update Review onboarding paperwork' }));
    const note = screen.getByRole('textbox', { name: noteLabel, description: "Don't record SSNs or document numbers" });
    await user.type(note, '999-00-1234');
    await user.click(screen.getByRole('button', { name: submitLabel }));

    expect((await screen.findByRole('alert')).textContent).toContain(error);
    expect(screen.getByText('Open')).toBeTruthy();
    expect(screen.queryByText('Done', { selector: 'span' })).toBeNull();
  });

  it('says how a done W-4 was signed, with no paper label and no past due date', async () => {
    vi.mocked(api.get).mockResolvedValue({ turned_off_at: null, tasks: [{
      ...task, id: 3, task_key: 'complete_your_w4', label: 'Complete your W-4', owner_party: 'employee', status: 'done',
      completed_on: '2026-12-23', writable: false, due_on: '2026-01-20', due_basis: 'Before first payday',
      completed_via: 'Signed online through an emailed link', completed_signed_on: '2026-12-23',
    }] });
    render(<HrTaskCardSlot companyId={7} employeeId={9} audience="staff" />);

    expect(await screen.findByText('Signed online through an emailed link · Signed Dec 23, 2026')).toBeTruthy();
    expect(screen.getByText('Employee ·')).toBeTruthy();
    expect(screen.queryByText(/on paper/)).toBeNull();
    expect(screen.queryByText(/^Due /)).toBeNull();
    expect(screen.queryByText('Before first payday')).toBeNull();
  });

  it('keeps the due date on an open W-4 task', async () => {
    vi.mocked(api.get).mockResolvedValue({ turned_off_at: null, tasks: [{
      ...task, id: 3, task_key: 'complete_your_w4', label: 'Complete your W-4', owner_party: 'employee', writable: false,
      due_on: '2027-01-20', due_basis: 'Before first payday',
    }] });
    render(<HrTaskCardSlot companyId={7} employeeId={9} audience="staff" />);
    expect(await screen.findByText('Due Jan 20, 2027')).toBeTruthy();
    expect(screen.queryByText(/on paper/)).toBeNull();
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

  it('explains a disabled new-hire checklist and reloads its saved read-only state', async () => {
    const message = "This checklist was turned off for this client while you were editing. Your change wasn't saved. Reload to see the current state.";
    const report = { ...task, task_key: 'csed_new_hire_report', label: 'Record Guam new-hire report',
      compliance: { attempts: [] } };
    vi.mocked(api.get)
      .mockResolvedValueOnce({ ...checklist, tasks: [report] })
      .mockResolvedValueOnce({ ...checklist, tasks: [{ ...report, writable: false, activation_ended_on: '2026-11-30T02:00:00Z' }] });
    vi.mocked(api.patch).mockRejectedValue(new ApiError(message, 404, undefined, { code: 'hr_checklist_off' }));
    const user = userEvent.setup();
    render(<HrTaskCardSlot companyId={7} employeeId={9} audience="staff" />);

    await user.click(await screen.findByRole('button', { name: 'Update Record Guam new-hire report' }));
    const form = within(screen.getByRole('form', { name: report.label }));
    await user.type(form.getByLabelText('First day reporting to work'), '2026-11-29');
    await user.type(form.getByLabelText('First compensated day'), '2026-11-29');
    await user.click(form.getByRole('button', { name: 'Save details' }));
    expect((await form.findByRole('alert')).textContent).toBe(message);
    expect((form.getByRole('button', { name: 'Save details' }) as HTMLButtonElement).disabled).toBe(true);

    await user.click(form.getByRole('button', { name: 'Reload' }));
    expect(await screen.findByText(/Activation ended/)).toBeTruthy();
    expect(screen.getByText('Open')).toBeTruthy();
    expect(screen.queryByRole('form', { name: report.label })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Update Record Guam new-hire report' })).toBeNull();
  });
});
