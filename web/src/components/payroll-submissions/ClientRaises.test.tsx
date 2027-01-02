// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ClientRaises } from './ClientRaises';
import type { ClientRaise, ClientRaises as RaisesData } from '@/services/payrollSubmissions';

const api = vi.hoisted(() => ({ raises: vi.fn(), approveRaises: vi.fn(), declineRaise: vi.fn(), setUpRaise: vi.fn() }));
const notify = vi.hoisted(() => vi.fn());
vi.mock('@/services/payrollSubmissions', () => ({ adminPayrollSubmissionsApi: api }));
vi.mock('@/components/ui/action-feedback', () => ({ useFeedback: () => ({ notify }) }));

const raise = (id: number, name: string, extra: Partial<ClientRaise> = {}): ClientRaise => ({
  key: `raise-${id}`, employee_id: id, employee_name: name, state: 'waiting', new_pay: '18.00', per: 'hour', requested_on: '2026-11-02', starts_on: '2026-11-02',
  raise_plan: { revision: `plan-${id}`, main: { label: 'Hourly rate', from_cents: 1500, to_cents: 1800 }, jobs: [] }, warnings: [], lower: false, ...extra,
});
const counter = { id: 71, label: 'Counter', from_cents: 1500, moves: true, selectable: true };
const list = (rows: ClientRaise[], extra: Partial<RaisesData> = {}): { data: RaisesData } => ({ data: {
  rows, removed: [], waiting: rows.filter(row => row.state === 'waiting').length, can_decide: true, ...extra } });
const show = (props: Partial<Parameters<typeof ClientRaises>[0]> = {}) => render(<MemoryRouter><ClientRaises periodRef="4" companyId={9} {...props} /></MemoryRouter>);
const item = (name: string): HTMLElement => screen.getByRole('listitem', { name: `Raise for ${name}` });

describe('ClientRaises', () => {
  afterEach(() => { cleanup(); vi.clearAllMocks(); });

  it('ticks every ready raise and approves them with what staff saw', async () => {
    const avery = raise(1, 'Avery Sample', { warnings: [{ code: 'mid_period', key: 'mid:1', message: 'Starts partway through.' }],
      raise_plan: { revision: 'plan-1', main: { label: 'Kitchen', from_cents: 1500, to_cents: 1800 }, jobs: [counter, { ...counter, id: 72, label: 'Bar', from_cents: 2000, moves: false }] } });
    const lower = raise(3, 'Casey Sample', { new_pay: '12.00', lower: true });
    api.raises.mockResolvedValue(list([avery, raise(2, 'Blake Sample'), lower]));
    api.approveRaises.mockResolvedValue(list([{ ...avery, state: 'approved', raise_plan: undefined, decided_by: 'Sam Staff' }, { ...raise(2, 'Blake Sample'), refusal: 'Blake left.', raise_plan: undefined }, lower], {
      results: [{ employee_id: 1, key: 'raise-1', ok: true, message: 'Avery Sample\'s raise is approved. Their paycheck was worked out again.' }, { employee_id: 2, key: 'raise-2', ok: false, message: 'Blake left.' }] }));
    const onWaitingChange = vi.fn();
    const onDecided = vi.fn();
    show({ onWaitingChange, onDecided });
    const button = await screen.findByRole('button', { name: 'Approve 2 raises' });
    expect(item('Avery Sample').textContent).toContain('$15.00 → $18.00 an hour');
    expect(item('Avery Sample').textContent).toContain('Also goes up: Counter ($15.00 now)');
    expect(item('Avery Sample').textContent).toContain('Stays the same: Bar ($20.00)');
    expect(item('Avery Sample').textContent).toContain('Starts partway through.');
    expect((within(item('Casey Sample')).getByRole('checkbox') as HTMLInputElement).checked).toBe(false);
    expect(item('Casey Sample').textContent).toContain('less than they’re paid now');
    fireEvent.click(button);
    await waitFor(() => expect(onDecided).toHaveBeenCalledOnce());
    expect(api.approveRaises).toHaveBeenCalledWith('4', [
      { employee_id: 1, key: 'raise-1', starts_on: '2026-11-02', seen_warnings: ['mid:1'], raise_plan_revision: 'plan-1', raise_job_ids: [71] },
      { employee_id: 2, key: 'raise-2', starts_on: '2026-11-02', seen_warnings: [], raise_plan_revision: 'plan-2', raise_job_ids: [] },
    ]);
    expect(notify).toHaveBeenCalledWith({ tone: 'warning', message: '1 raise approved. 1 still needs a look.' });
    expect(item('Avery Sample').textContent).toContain('Approved, starting Nov 2, 2026 · Sam Staff');
    expect(item('Avery Sample').textContent).toContain('Their paycheck was worked out again.');
    expect(within(item('Avery Sample')).queryByRole('checkbox')).toBeNull();
    expect(item('Blake Sample').textContent).toContain('Needs a look: Blake left.');
    expect((within(item('Blake Sample')).getByRole('checkbox') as HTMLButtonElement).disabled).toBe(true);
    expect(onWaitingChange).toHaveBeenLastCalledWith(2);
  });

  it('finds one person and approves only that raise while the others are still ticked', async () => {
    const first = raise(1, 'Avery Sample');
    const last = raise(25, 'Blake Sample');
    const rows = [first, ...Array.from({ length: 23 }, (_, i) => raise(i + 2, `Test Worker ${i}`)), last];
    api.raises.mockResolvedValue(list(rows));
    api.approveRaises.mockResolvedValue(list([...rows.slice(0, -1), { ...last, state: 'approved' }]));
    show();

    fireEvent.change(await screen.findByRole('searchbox', { name: 'Find a person' }), { target: { value: 'blake' } });
    expect(screen.queryByRole('listitem', { name: 'Raise for Avery Sample' })).toBeNull();
    fireEvent.click(within(item('Blake Sample')).getByRole('button', { name: 'Decline the raise for Blake Sample' }));
    expect(within(item('Blake Sample')).getByRole('textbox', { name: /Why is Blake/ })).toBeTruthy();
    fireEvent.click(within(item('Blake Sample')).getByRole('button', { name: 'Approve only the raise for Blake Sample' }));
    await waitFor(() => expect(item('Blake Sample').textContent).toContain('Approved'));
    expect(api.approveRaises).toHaveBeenCalledWith('4', [
      { employee_id: 25, key: 'raise-25', starts_on: '2026-11-02', seen_warnings: [], raise_plan_revision: 'plan-25', raise_job_ids: [] },
    ]);
  });

  it('checks another start date before it can be approved, and leaves a job out', async () => {
    const plan = { revision: 'plan-1', main: { label: 'Kitchen', from_cents: 1500, to_cents: 1800 }, jobs: [counter] };
    api.raises.mockResolvedValueOnce(list([raise(1, 'Avery Sample', { raise_plan: plan })]));
    let answer: (value: { data: RaisesData }) => void = () => {};
    api.raises.mockReturnValueOnce(new Promise(resolve => { answer = resolve; }));
    api.approveRaises.mockResolvedValue(list([raise(1, 'Avery Sample', { state: 'approved' })]));
    show();
    fireEvent.click(await screen.findByRole('button', { name: 'Change the start date or jobs for Avery Sample' }));
    fireEvent.change(screen.getByLabelText('Raise starts'), { target: { value: '2026-11-16' } });
    expect(api.raises).toHaveBeenLastCalledWith('4', { 1: '2026-11-16' });
    expect((within(item('Avery Sample')).getByRole('checkbox', { name: 'Approve the raise for Avery Sample' }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'Tick the raises to approve' }) as HTMLButtonElement).disabled).toBe(true);
    answer(list([raise(1, 'Avery Sample', { starts_on: '2026-11-16', raise_plan: { ...plan, revision: 'plan-1b' } })]));
    await screen.findByRole('button', { name: 'Approve 1 raise' });
    expect(item('Avery Sample').textContent).toContain('Starts Nov 16, 2026. The client asked for Nov 2, 2026.');
    fireEvent.click(screen.getByRole('checkbox', { name: /Counter/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Approve 1 raise' }));
    await waitFor(() => expect(api.approveRaises).toHaveBeenCalledWith('4', [
      { employee_id: 1, key: 'raise-1', starts_on: '2026-11-16', seen_warnings: [], raise_plan_revision: 'plan-1b', raise_job_ids: [] }]));
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('heading', { name: 'Raises the client asked for' })));
  });

  it('declines only with a reason, and keeps the reason when it does not save', async () => {
    api.raises.mockResolvedValue(list([raise(1, 'Avery Sample')]));
    const onUnsavedChange = vi.fn();
    show({ onUnsavedChange });
    fireEvent.click(await screen.findByRole('button', { name: 'Decline the raise for Avery Sample' }));
    const save = screen.getByRole('button', { name: 'Decline this raise' });
    expect((save as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText('Their pay stays as it is. If you agree on it later, change it on their page, or the client can ask again with a different amount or start date.')).toBeTruthy();
    fireEvent.change(screen.getByLabelText(/The client reads this/), { target: { value: 'Check the amount' } });
    expect(onUnsavedChange).toHaveBeenLastCalledWith(true);
    api.declineRaise.mockRejectedValueOnce(new Error('No connection'));
    fireEvent.click(save);
    await waitFor(() => expect(notify).toHaveBeenCalledWith({ tone: 'error', message: 'No connection' }));
    expect((screen.getByLabelText(/The client reads this/) as HTMLTextAreaElement).value).toBe('Check the amount');
    api.declineRaise.mockResolvedValueOnce(list([raise(1, 'Avery Sample', { state: 'declined', reason: 'Check the amount', decided_by: 'Sam Staff' })]));
    fireEvent.click(save);
    await waitFor(() => expect(item('Avery Sample').textContent).toContain('Declined · Sam Staff: Check the amount'));
    expect(api.declineRaise).toHaveBeenLastCalledWith('4', { employee_id: 1, key: 'raise-1', reason: 'Check the amount' });
    // React reports this from an effect, which can run just after the row's text changes.
    await waitFor(() => expect(onUnsavedChange).toHaveBeenLastCalledWith(false));
    expect(screen.getByText('All decided')).toBeTruthy();
  });

  it('shows raises changed or taken off after approval, and where to fix them', async () => {
    api.raises.mockResolvedValue(list([raise(1, 'Avery Sample', { new_pay: '20.00', approved_before: { new_pay: '18.00', starts_on: '2026-11-02' } }),
      raise(3, 'Casey Sample', { raise_plan: undefined, refusal: 'Another change is waiting.', other_change: true })],
      { removed: [{ employee_id: 2, employee_name: 'Blake Sample', new_pay: '19.00', per: 'hour', starts_on: '2026-11-02' }] }));
    show();
    expect(await screen.findByText(/You approved \$18.00 an hour from Nov 2, 2026 before. The client now asks for \$20.00 an hour./)).toBeTruthy();
    expect(screen.getByText('Blake Sample is still paid $19.00 an hour from Nov 2, 2026')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open pay for Blake Sample' }).getAttribute('href')).toContain('/companies/9/employees/2/pay-setup');
    expect(within(item('Casey Sample')).getByRole('link', { name: 'Open Change requests' }).getAttribute('href')).toBe('/companies/9/client-change-requests');
  });

  it('shows staff who can’t change pay the list with nothing to press', async () => {
    api.raises.mockResolvedValue(list([raise(1, 'Avery Sample')], { can_decide: false }));
    show();
    expect(await screen.findByText(/Someone who can change employee pay has to decide these/)).toBeTruthy();
    expect(screen.queryByRole('button')).toBeNull();
    expect(screen.queryByRole('checkbox')).toBeNull();
  });

  it.each([
    [{ names: ['Dana Lead'], more: false }, 'Ask Dana Lead to decide these.'],
    [{ names: ['Dana Lead', 'Eli Lead'], more: false }, 'Ask Dana Lead or Eli Lead to decide these.'],
    [{ names: ['Dana Lead', 'Eli Lead', 'Fran Lead'], more: true }, 'Ask Dana Lead, Eli Lead, Fran Lead or another admin to decide these.'],
    [{ names: [], more: false }, 'Someone who can change employee pay has to decide these.'],
  ])('names who can decide: %o', async (deciders, words) => {
    api.raises.mockResolvedValue(list([raise(1, 'Avery Sample')], { can_decide: false, deciders }));
    show();
    expect(await screen.findByText(`${words} Importing waits until they do.`)).toBeTruthy();
  });

  it('leaves an amount the files don’t explain for staff to tick', async () => {
    const message = 'The files don’t say if $50,000.00 is for a year or a payday.';
    api.raises.mockResolvedValue(list([raise(1, 'Avery Sample', { per: undefined, warnings: [{ code: 'amount_unclear', key: 'amount_unclear:year', message }] })]));
    show();
    expect(await screen.findByText(message)).toBeTruthy();
    expect((within(item('Avery Sample')).getByRole('checkbox') as HTMLInputElement).checked).toBe(false);
    fireEvent.click(within(item('Avery Sample')).getByRole('checkbox'));
    expect(screen.getByRole('button', { name: 'Approve 1 raise' })).toBeTruthy();
  });

  it('marks a raise as set up on their page, says by whom and when, and puts it back', async () => {
    const changed = raise(1, 'Avery Sample', { raise_plan: undefined, refusal: 'Avery already has a pay change on Nov 9.', can_mark_set_up: true });
    api.raises.mockResolvedValue(list([changed, raise(2, 'Blake Sample')]));
    api.setUpRaise.mockResolvedValueOnce(list([{ ...changed, state: 'set_up', refusal: undefined, can_mark_set_up: undefined, decided_by: 'Sam Staff', decided_at: '2026-11-17T02:00:00Z' }, raise(2, 'Blake Sample')],
      { results: [{ employee_id: 1, key: 'raise-1', ok: true, message: 'Avery Sample\'s raise is marked as set up on their page.' }] }));
    show();
    fireEvent.click(await screen.findByRole('button', { name: 'Mark the raise for Avery Sample as already set up on their page' }));
    expect(within(item('Blake Sample')).queryByRole('button', { name: /already set up/ })).toBeNull();
    await waitFor(() => expect(item('Avery Sample').textContent).toContain('Set up on their page · Sam Staff · Nov 17'));
    expect(api.setUpRaise).toHaveBeenLastCalledWith('4', { employee_id: 1, key: 'raise-1', done: true });
    api.setUpRaise.mockResolvedValueOnce(list([changed]));
    fireEvent.click(screen.getByRole('button', { name: 'Put the raise for Avery Sample back on the list to decide' }));
    await waitFor(() => expect(item('Avery Sample').textContent).toContain('Needs a look'));
    expect(api.setUpRaise).toHaveBeenLastCalledWith('4', { employee_id: 1, key: 'raise-1', done: false });
  });

  it('shows what somebody else recorded first', async () => {
    const approved = raise(1, 'Avery Sample', { state: 'approved', raise_plan: undefined, decided_by: 'Toni Staff' });
    api.raises.mockResolvedValueOnce(list([raise(1, 'Avery Sample'), raise(2, 'Blake Sample')])).mockResolvedValueOnce(list([approved, raise(2, 'Blake Sample')]));
    const onUnsavedChange = vi.fn();
    show({ onUnsavedChange });
    fireEvent.click(await screen.findByRole('button', { name: 'Decline the raise for Avery Sample' }));
    fireEvent.change(screen.getByLabelText(/The client reads this/), { target: { value: 'Not yet' } });
    api.declineRaise.mockRejectedValueOnce(new Error('Toni Staff already approved this raise.'));
    fireEvent.click(screen.getByRole('button', { name: 'Decline this raise' }));
    await waitFor(() => expect(item('Avery Sample').textContent).toContain('Approved, starting Nov 2, 2026 · Toni Staff'));
    expect(notify).toHaveBeenCalledWith({ tone: 'error', message: 'Toni Staff already approved this raise.' });
    await waitFor(() => expect(onUnsavedChange).toHaveBeenLastCalledWith(false));

    api.approveRaises.mockResolvedValue(list([approved, raise(2, 'Blake Sample', { state: 'declined', decided_by: 'Toni Staff', reason: 'Wrong amount' })],
      { results: [{ employee_id: 2, key: 'raise-2', ok: false, message: 'Toni Staff already declined this raise: Wrong amount' }] }));
    fireEvent.click(screen.getByRole('button', { name: 'Approve 1 raise' }));
    await waitFor(() => expect(notify).toHaveBeenCalledWith({ tone: 'warning', message: '1 was already decided by someone else.' }));
    expect(item('Blake Sample').textContent).toContain('Declined · Toni Staff: Wrong amount');
  });

  it('offers another try when the list does not load', async () => {
    api.raises.mockRejectedValueOnce(new Error('down')).mockResolvedValueOnce(list([raise(1, 'Avery Sample')]));
    show();
    fireEvent.click(await screen.findByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('button', { name: 'Approve 1 raise' })).toBeTruthy();
  });
});
