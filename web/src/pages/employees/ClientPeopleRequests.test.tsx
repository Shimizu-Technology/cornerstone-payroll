// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Employee } from '@/types';
import { ClientPeopleRequests, type PeopleRequestsContext } from './ClientPeopleRequests';

const apiMocks = vi.hoisted(() => ({ ask: vi.fn() }));
vi.mock('@/services/api', () => ({ clientEmployeeChangeRequestsApi: { ask: apiMocks.ask } }));

const mia = {
  id: 7, company_id: 1, first_name: 'Mia', last_name: 'Cruz', status: 'active', employment_type: 'hourly',
  pay_rate: 15, pay_frequency: 'biweekly',
} as unknown as Employee;
const context: PeopleRequestsContext = {
  available: true, own_record: false, today: '2026-12-28', employee_lifecycle_mode: 'approval_first', waiting_request: null,
};

function show(employee: Employee = mia, ctx: PeopleRequestsContext = context, onSent = vi.fn()) {
  render(<ClientPeopleRequests employee={employee} context={ctx} firmName="Tasa Practice" onSent={onSent} />);
  return onSent;
}

afterEach(() => { cleanup(); vi.clearAllMocks(); });

describe('ClientPeopleRequests', () => {
  it('asks for a raise with the new pay and start date, and says who has it next', async () => {
    apiMocks.ask.mockResolvedValue({ data: { id: 40 }, message: "Tasa Practice now has Mia's raise, starting Jan 11, 2027. They'll check it and put it on payroll." });
    const onSent = show();
    fireEvent.click(screen.getByRole('button', { name: 'Ask for a raise' }));
    expect(screen.getByText('This goes to Tasa Practice. Tasa Practice has it next.')).toBeTruthy();
    fireEvent.change(screen.getByLabelText('New pay (per hour)'), { target: { value: '18.50' } });
    fireEvent.change(screen.getByLabelText('New pay starts'), { target: { value: '2027-01-11' } });
    expect(screen.getByText("That's after today. Tasa Practice can approve it now, and the new pay starts on Jan 11, 2027.")).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Send to Tasa Practice' }));
    await waitFor(() => expect(apiMocks.ask).toHaveBeenCalledWith({
      employee_id: 7, kind: 'raise', requested_effective_on: '2027-01-11', pay_rate: '18.50',
      reason_category: undefined, note: undefined, expected_lifecycle_mode: 'approval_first',
    }));
    expect(await screen.findByText(/Tasa Practice now has Mia's raise/)).toBeTruthy();
    expect(onSent).toHaveBeenCalled();
  });

  it('says someone left with a last day and an optional plain reason', async () => {
    apiMocks.ask.mockResolvedValue({ data: { id: 41 }, message: 'Sent.' });
    show();
    fireEvent.click(screen.getByRole('button', { name: 'Someone left' }));
    fireEvent.change(screen.getByLabelText('Last day on payroll'), { target: { value: '2026-12-20' } });
    fireEvent.change(screen.getByLabelText('Why did they leave? (optional)'), { target: { value: 'voluntary' } });
    expect(screen.getByRole('option', { name: 'Quit' })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Send to Tasa Practice' }));
    await waitFor(() => expect(apiMocks.ask).toHaveBeenCalledWith(expect.objectContaining({
      kind: 'termination', requested_effective_on: '2026-12-20', reason_category: 'voluntary',
    })));
  });

  it('offers to bring back someone who left, and nothing else', () => {
    show({ ...mia, status: 'terminated' } as Employee);
    expect(screen.getByRole('button', { name: 'Bring Mia back' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Ask for a raise' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Someone left' })).toBeNull();
  });

  it('says a later leaving is finished on its day', () => {
    show();
    fireEvent.click(screen.getByRole('button', { name: 'Someone left' }));
    fireEvent.change(screen.getByLabelText('Last day on payroll'), { target: { value: '2027-01-05' } });
    expect(screen.getByText("That's after today. Tasa Practice finishes it on Jan 5, 2027.")).toBeTruthy();
  });

  it('brings back someone marked inactive', () => {
    show({ ...mia, status: 'inactive' } as Employee);
    expect(screen.getByRole('button', { name: 'Bring Mia back' })).toBeTruthy();
  });

  it("offers nothing for someone who hasn't started: a W-9 intake or a turned-down new hire", () => {
    show({ ...mia, status: 'inactive', w9_intake_pending: true } as Employee);
    expect(screen.queryByRole('button')).toBeNull();
    cleanup();
    show({ ...mia, status: 'inactive', portal_pending_approval: true } as Employee);
    expect(screen.queryByRole('button')).toBeNull();
    cleanup();
    show({ ...mia, status: 'inactive' } as Employee, { ...context, not_started: true });
    expect(screen.queryByRole('button')).toBeNull();
  });

  it('hides Ask for a raise when pay is set each payday', () => {
    show({ ...mia, employment_type: 'salary', salary_type: 'variable' } as Employee);
    expect(screen.queryByRole('button', { name: 'Ask for a raise' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Someone left' })).toBeTruthy();
  });

  it('says a raise changes only the main rate when there are others', () => {
    show(mia, { ...context, main_rate: { label: 'Kitchen', other_rates: 2 } });
    fireEvent.click(screen.getByRole('button', { name: 'Ask for a raise' }));
    expect(screen.getByText("This changes Mia's main rate (Kitchen). Their other 2 rates stay the same.")).toBeTruthy();
  });

  it('keeps a firm with no name lowercase mid-sentence and capitalized at the start', () => {
    render(<ClientPeopleRequests employee={mia} context={context} firmName="your payroll team" onSent={vi.fn()} />);
    expect(screen.getByText('Ask your payroll team for a change')).toBeTruthy();
    expect(screen.getByText("Your payroll team makes the change and you'll see it here when it's done.")).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Ask for a raise' }));
    expect(screen.getByText('This goes to your payroll team. Your payroll team has it next.')).toBeTruthy();
  });

  it('checks the pay before sending', async () => {
    show();
    fireEvent.click(screen.getByRole('button', { name: 'Ask for a raise' }));
    fireEvent.click(screen.getByRole('button', { name: 'Send to Tasa Practice' }));
    expect(await screen.findByText('Enter the new pay as a number, like 16.50.')).toBeTruthy();
    expect(apiMocks.ask).not.toHaveBeenCalled();
  });

  it('shows the waiting request and who sent it instead of the buttons', () => {
    show(mia, { ...context, waiting_request: {
      id: 9, kind: 'raise', from_employee_app: false, requested_by_name: 'Sam Reyes',
      created_at: '2026-12-27T01:00:00Z', requested_effective_on: '2027-01-11',
    } });
    expect(screen.getByText(/Sam Reyes asked Tasa Practice about a raise \(for Jan 11, 2027\) on Dec 27, 2026/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Ask for a raise' })).toBeNull();
  });

  it("says when the worker's own address request holds the place", () => {
    show(mia, { ...context, waiting_request: {
      id: 9, kind: 'address', from_employee_app: true, requested_by_name: 'Mia', created_at: '2026-12-26T01:00:00Z',
    } });
    expect(screen.getByText(/Mia asked for an address change in the employee app on Dec 26, 2026/)).toBeTruthy();
  });

  it('never offers the buttons on your own record', () => {
    show(mia, { ...context, own_record: true });
    expect(screen.getByText(/This is your own record/)).toBeTruthy();
    expect(screen.queryByRole('button')).toBeNull();
  });

  it('shows nothing when asking is not available (View As)', () => {
    show(mia, { ...context, available: false });
    expect(screen.queryByText(/Ask Tasa Practice/)).toBeNull();
  });

  it('keeps showing what someone else asked first, even if reloading the page fails', async () => {
    const error = Object.assign(new Error('A request from Sam Reyes is already waiting.'), { data: { code: 'request_waiting',
      waiting_request: { id: 12, kind: 'termination', from_employee_app: false, requested_by_name: 'Sam Reyes',
        created_at: '2026-12-28T01:00:00Z', requested_effective_on: '2026-12-27' } } });
    apiMocks.ask.mockRejectedValue(error);
    // The parent's reload fails, so the context never gets the waiting request.
    const onSent = show();
    fireEvent.click(screen.getByRole('button', { name: 'Someone left' }));
    fireEvent.click(screen.getByRole('button', { name: 'Send to Tasa Practice' }));
    await waitFor(() => expect(onSent).toHaveBeenCalled());
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(screen.getByText('Sam Reyes asked Tasa Practice about their last day (for Dec 27, 2026) on Dec 28, 2026. Tasa Practice has it now. You can ask for something else once it\'s done.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Someone left' })).toBeNull();
  });

  it('keeps the form open with the message when the refusal says no more', async () => {
    apiMocks.ask.mockRejectedValue(Object.assign(new Error('A request from Sam Reyes is already waiting.'), { data: { code: 'request_waiting' } }));
    const onSent = show();
    fireEvent.click(screen.getByRole('button', { name: 'Someone left' }));
    fireEvent.click(screen.getByRole('button', { name: 'Send to Tasa Practice' }));
    expect(await screen.findByText('A request from Sam Reyes is already waiting.')).toBeTruthy();
    expect(screen.getByRole('dialog')).toBeTruthy();
    expect(onSent).not.toHaveBeenCalled();
  });
});
