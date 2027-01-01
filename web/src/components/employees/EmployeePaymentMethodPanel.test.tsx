// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { EmployeePaymentMethodPanel } from './EmployeePaymentMethodPanel';
import type { Employee } from '@/types';
const mocks = vi.hoisted(() => ({ update: vi.fn(), canChange: true }));
vi.mock('@/services/api', () => ({ employeesApi: { update: mocks.update } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ hasCapability: () => mocks.canChange }) }));
const employee = { id: 19, company_id: 6, first_name: 'Avery', last_name: 'Example', payment_delivery_method: 'paper_check' } as Employee;
afterEach(cleanup);
describe('employee future payment default', () => {
  beforeEach(() => { vi.clearAllMocks(); mocks.canChange = true; mocks.update.mockResolvedValue({ data: employee }); });
  it('submits only the chosen default without touching the rest of the employee setup', async () => {
    const user = userEvent.setup();
    const refresh = vi.fn().mockResolvedValue(undefined);
    render(<FeedbackProvider><EmployeePaymentMethodPanel employee={employee} onEmployeeReload={refresh} /></FeedbackProvider>);
    await user.click(screen.getByRole('button', { name: 'Change how they’re paid from now on' }));
    await user.selectOptions(screen.getByLabelText('How they’re paid from now on'), 'direct_deposit');
    await user.click(screen.getByRole('button', { name: 'Save payment method' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledWith(19, { payment_delivery_method: 'direct_deposit' }, 6));
    expect(refresh).toHaveBeenCalledOnce();
    expect(screen.getByText('Saved. Avery Example will be paid by direct deposit from now on. Payrolls already started keep the method they have.')).toBeTruthy();
  });
  it('says there are no bank numbers to enter, only for direct deposit', async () => {
    const user = userEvent.setup();
    render(<EmployeePaymentMethodPanel employee={employee} onEmployeeReload={vi.fn()} />);
    expect(screen.queryByText(/bank numbers/)).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Change how they’re paid from now on' }));
    await user.selectOptions(screen.getByLabelText('How they’re paid from now on'), 'direct_deposit');
    const note = screen.getByText('There are no bank numbers to enter here. The transfer is sent outside this app.');
    // Under Save, so choosing it never moves the button.
    expect(screen.getByRole('button', { name: 'Save payment method' }).compareDocumentPosition(note) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });
  it('disables saving an unchanged reviewed default', async () => {
    const user = userEvent.setup();
    render(<EmployeePaymentMethodPanel employee={employee} onEmployeeReload={vi.fn()} />);
    await user.click(screen.getByRole('button', { name: 'Change how they’re paid from now on' }));
    expect((screen.getByRole('button', { name: 'Save payment method' }) as HTMLButtonElement).disabled).toBe(true);
    expect(mocks.update).not.toHaveBeenCalled();
  });
  it('reports the saved outcome even when reload fails', async () => {
    const user = userEvent.setup();
    render(<FeedbackProvider><EmployeePaymentMethodPanel employee={employee} onEmployeeReload={vi.fn().mockRejectedValue(new Error('Offline'))} /></FeedbackProvider>);
    await user.click(screen.getByRole('button', { name: 'Change how they’re paid from now on' }));
    await user.selectOptions(screen.getByLabelText('How they’re paid from now on'), 'direct_deposit');
    await user.click(screen.getByRole('button', { name: 'Save payment method' }));
    expect(await screen.findByText(/payment method was saved, but the employee screen could not refresh/)).toBeTruthy();
    expect(mocks.update).toHaveBeenCalledOnce();
  });
  it('does not reload an old employee after a delayed save completes following navigation', async () => {
    const user = userEvent.setup();
    let finish!: (value: { data: Employee }) => void;
    mocks.update.mockReturnValue(new Promise(resolve => { finish = resolve; }));
    const reload = vi.fn();
    const view = render(<FeedbackProvider><EmployeePaymentMethodPanel employee={employee} onEmployeeReload={reload} /></FeedbackProvider>);
    await user.click(screen.getByRole('button', { name: 'Change how they’re paid from now on' }));
    await user.selectOptions(screen.getByLabelText('How they’re paid from now on'), 'direct_deposit');
    await user.click(screen.getByRole('button', { name: 'Save payment method' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledOnce());
    view.unmount();
    await act(async () => { finish({ data: employee }); });
    expect(reload).not.toHaveBeenCalled();
  });
  it('explains when older approvals need review again after preserving their delivery choices', async () => {
    const user = userEvent.setup();
    mocks.update.mockResolvedValue({ data: employee, payment_method_review: { reapproval_pay_period_ids: [8] } });
    render(<FeedbackProvider><EmployeePaymentMethodPanel employee={employee} onEmployeeReload={vi.fn().mockResolvedValue(undefined)} /></FeedbackProvider>);
    await user.click(screen.getByRole('button', { name: 'Change how they’re paid from now on' }));
    await user.selectOptions(screen.getByLabelText('How they’re paid from now on'), 'direct_deposit');
    await user.click(screen.getByRole('button', { name: 'Save payment method' }));
    expect(await screen.findByText(/Review and approve pay runs #8 again/)).toBeTruthy();
  });
  it('keeps client viewers out of staff payment settings', () => {
    mocks.canChange = false;
    render(<EmployeePaymentMethodPanel employee={employee} onEmployeeReload={vi.fn()} />);
    expect(screen.queryByRole('button', { name: 'Change how they’re paid from now on' })).toBeNull();
    expect(screen.getByText(/Ask the payroll team/)).toBeTruthy();
  });
});
