// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { WorkerStatementsPanel } from '@/components/timekeeping/WorkerStatementsPanel';
import { ApiError } from '@/services/api';
import type { StatementLinkSummary, StatementsApi, StatementsHelp, WorkerStatements } from '@/services/timekeeping-statements';

const HELP: StatementsHelp = {
  scope: 'review_groups',
  review_groups_assigned: true,
  open_request_count: 1,
  requests: [{ id: '31', employee_id: '7', full_name: 'Kai Reyes', source: 'kiosk', status: 'open', requested_at: '2026-12-07T23:15:00Z', resolved_at: null }],
  workers: [
    { employee_id: '5', full_name: 'Ana Cruz', email_on_file: true, open_request_id: null },
    { employee_id: '7', full_name: 'Kai Reyes', email_on_file: true, open_request_id: '31' },
    { employee_id: '9', full_name: 'Noel Tan', email_on_file: false, open_request_id: null },
  ],
  limits: { link_hours: 72, uses_per_link: 3, sends_per_worker_per_day: 10, sends_per_statement_per_day: 3 },
};

const KAI: WorkerStatements = {
  worker: HELP.workers[1],
  sends_left_today: 10,
  statements: [{ id: '501', pay_date: '2026-11-27', period_start: '2026-11-14', period_end: '2026-11-21', sent_today: 0, sent_total: 0, can_send: true }],
  recent_links: [],
};

const ACTIVE_LINK: StatementLinkSummary = {
  id: '88', statement_id: '501', pay_date: '2026-11-27', period_start: '2026-11-14', period_end: '2026-11-21', origin: 'staff',
  email_status: 'captured', state: 'active', sent_at: '2026-12-07T23:00:00Z', expires_at: '2026-12-10T23:00:00Z', max_uses: 3, uses_left: 3,
};
const EXPIRED_LINK: StatementLinkSummary = { ...ACTIVE_LINK, id: '87', state: 'expired', uses_left: 3 };
const FAILED_LINK: StatementLinkSummary = { ...ACTIVE_LINK, id: '86', email_status: 'failed', state: 'failed', sent_at: null };

function fakeApi(): StatementsApi & { [K in keyof StatementsApi]: ReturnType<typeof vi.fn> } {
  return { getHelp: vi.fn(), getWorker: vi.fn(), send: vi.fn(), dismiss: vi.fn(), revoke: vi.fn() } as never;
}

function renderPanel(statementsApi: StatementsApi, audience: 'staff' | 'supervisor' = 'supervisor') {
  return render(<MemoryRouter><WorkerStatementsPanel statementsApi={statementsApi} audience={audience} /></MemoryRouter>);
}

describe('WorkerStatementsPanel (#880)', () => {
  let statementsApi: ReturnType<typeof fakeApi>;
  beforeEach(() => {
    statementsApi = fakeApi();
    statementsApi.getHelp.mockResolvedValue(HELP);
    statementsApi.getWorker.mockResolvedValue(KAI);
  });
  afterEach(cleanup);

  it('flags the time clock request and sends the chosen stub for it, with no address or pay shown', async () => {
    statementsApi.send.mockResolvedValue({ link: {}, request: { ...HELP.requests[0], status: 'fulfilled' } });
    renderPanel(statementsApi);
    expect(await screen.findByText('1 worker asked for a pay stub at the time clock')).toBeTruthy();
    expect(screen.getByText(/you never see the stub or the pay on it/)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Choose a pay stub for Noel Tan' }).hasAttribute('disabled')).toBe(true);

    fireEvent.click(screen.getByRole('button', { name: 'Send Kai Reyes a pay stub' }));
    const dialog = await screen.findByRole('dialog');
    expect(await within(dialog).findByText('Paid Nov 27, 2026')).toBeTruthy();
    const sendButton = within(dialog).getByRole('button', { name: 'Send the Nov 27, 2026 pay stub' });
    fireEvent.click(sendButton);

    await waitFor(() => expect(statementsApi.send).toHaveBeenCalledWith('7', { statementId: '501', requestId: '31' }));
    expect(await within(dialog).findByText("Sent the Nov 27, 2026 pay stub to Kai Reyes's email on file.")).toBeTruthy();
    // The outcome line was reserved: the Send button is still the same element in the same list.
    expect(within(dialog).getByRole('button', { name: 'Send the Nov 27, 2026 pay stub' })).toBe(sendButton);
    expect(document.body.textContent).not.toMatch(/\$|@|https?:/);
  });

  it('says which pay stub was asked for, and puts that one first, marked and ready to send', async () => {
    const older = { ...KAI.statements[0], id: '499', pay_date: '2026-11-13', period_start: '2026-10-31', period_end: '2026-11-07' };
    statementsApi.getWorker.mockResolvedValue({ ...KAI, statements: [older, KAI.statements[0]] });
    renderPanel(statementsApi);
    expect((await screen.findAllByText('Asked for: latest pay stub')).length).toBe(2); // the request and the worker's row

    fireEvent.click(screen.getByRole('button', { name: 'Send Kai Reyes a pay stub' }));
    const list = await within(await screen.findByRole('dialog')).findByRole('list', { name: 'Pay stubs' });
    const [first, second] = within(list).getAllByRole('listitem');
    expect(first.textContent).toContain('Asked for: latest pay stub');
    expect(first.textContent).toContain('Paid Nov 27, 2026');
    expect(second.textContent).toContain('Paid Nov 13, 2026');
    expect(second.textContent).not.toContain('Asked for');
  });

  it('marks no pay stub when nobody asked for one', async () => {
    renderPanel(statementsApi);
    fireEvent.click(await screen.findByRole('button', { name: 'Choose a pay stub for Ana Cruz' }));
    const list = await within(await screen.findByRole('dialog')).findByRole('list', { name: 'Pay stubs' });
    expect(list.textContent).not.toContain('Asked for');
  });

  it('closes a request only with a reason and shows a refused send plainly', async () => {
    statementsApi.dismiss.mockResolvedValue({ request: { ...HELP.requests[0], status: 'dismissed' } });
    statementsApi.send.mockRejectedValue(new ApiError('This pay stub has already been emailed 3 times today. Try again tomorrow.', 429));
    renderPanel(statementsApi, 'staff');

    fireEvent.click(await screen.findByRole('button', { name: "Close Kai Reyes's request" }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Close request' }));
    expect(within(dialog).getByText("Say why you're closing this request.")).toBeTruthy();
    expect(statementsApi.dismiss).not.toHaveBeenCalled();
    fireEvent.change(within(dialog).getByLabelText('Reason'), { target: { value: 'Gave a printed copy' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Close request' }));
    await waitFor(() => expect(statementsApi.dismiss).toHaveBeenCalledWith('31', 'Gave a printed copy'));

    fireEvent.click(await screen.findByRole('button', { name: 'Choose a pay stub for Ana Cruz' }));
    const chooser = await screen.findByRole('dialog');
    fireEvent.click(await within(chooser).findByRole('button', { name: 'Send the Nov 27, 2026 pay stub' }));
    expect(await within(chooser).findByText('This pay stub has already been emailed 3 times today. Try again tomorrow.')).toBeTruthy();
  });

  it("never shows one worker's late error in another worker's chooser", async () => {
    let failAna: (error: Error) => void = () => undefined;
    statementsApi.getWorker.mockImplementation((id: string) => (
      id === '5' ? new Promise((_resolve, reject) => { failAna = reject; }) : Promise.resolve(KAI)
    ));
    renderPanel(statementsApi);

    fireEvent.click(await screen.findByRole('button', { name: 'Choose a pay stub for Ana Cruz' }));
    fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Done' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

    fireEvent.click(screen.getByRole('button', { name: 'Choose a pay stub for Kai Reyes' }));
    const chooser = await screen.findByRole('dialog');
    expect(await within(chooser).findByRole('button', { name: 'Send the Nov 27, 2026 pay stub' })).toBeTruthy();

    failAna(new ApiError("Ana Cruz's pay stubs did not load.", 500));
    await new Promise((resolve) => setTimeout(resolve, 20));
    expect(within(chooser).queryByText(/Ana Cruz/)).toBeNull();
    expect(within(chooser).queryByRole('alert')).toBeNull();
  });

  it('revokes an active link only with a reason and shows it as turned off at once, with nothing about the stub or address', async () => {
    statementsApi.getWorker.mockResolvedValue({ ...KAI, recent_links: [ACTIVE_LINK, EXPIRED_LINK, FAILED_LINK] });
    statementsApi.revoke.mockResolvedValue({ link: { ...ACTIVE_LINK, state: 'revoked' } });
    renderPanel(statementsApi);

    fireEvent.click(await screen.findByRole('button', { name: 'Choose a pay stub for Kai Reyes' }));
    const dialog = await screen.findByRole('dialog');
    const links = await within(dialog).findByRole('list', { name: 'Recent links' });
    const rows = within(links).getAllByRole('listitem');
    expect(within(rows[0]).getByText('Active')).toBeTruthy();
    expect(within(rows[1]).getByText('Expired')).toBeTruthy();
    // A link whose email never went out says so, with no "Sent" line under it.
    expect(within(rows[2]).getByText('Not sent')).toBeTruthy();
    expect(within(rows[2]).queryByText(/^Sent/)).toBeNull();
    // Only the active link can be revoked.
    expect(within(links).getAllByRole('button', { name: 'Turn off this link for Nov 27, 2026' })).toHaveLength(1);
    expect(within(rows[1]).queryByRole('button')).toBeNull();

    fireEvent.click(within(rows[0]).getByRole('button', { name: 'Turn off this link for Nov 27, 2026' }));
    const confirm = within(rows[0]).getByRole('button', { name: 'Turn off this link' });
    fireEvent.click(confirm);
    expect(within(rows[0]).getByText("Say why you're turning off this link.")).toBeTruthy();
    expect(statementsApi.revoke).not.toHaveBeenCalled();

    fireEvent.change(within(rows[0]).getByLabelText('Why turn it off?'), { target: { value: '  Forwarded by mistake ' } });
    fireEvent.click(confirm);
    await waitFor(() => expect(statementsApi.revoke).toHaveBeenCalledWith('88', 'Forwarded by mistake'));
    expect(await within(rows[0]).findByText('Turned off', { exact: true })).toBeTruthy();
    expect(within(rows[0]).queryByRole('button')).toBeNull();
    expect(within(dialog).getByText('Turned off the Nov 27, 2026 link for Kai Reyes. It no longer opens.')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/\$|@|https?:|token/i);
  });

  it('keeps the link and shows a refused revoke plainly, and Keep link closes the form', async () => {
    statementsApi.getWorker.mockResolvedValue({ ...KAI, recent_links: [ACTIVE_LINK] });
    statementsApi.revoke.mockRejectedValue(new ApiError('That link has already expired.', 409, undefined, { code: 'link_not_active' }));
    renderPanel(statementsApi, 'staff');

    fireEvent.click(await screen.findByRole('button', { name: 'Choose a pay stub for Ana Cruz' }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.click(await within(dialog).findByRole('button', { name: 'Turn off this link for Nov 27, 2026' }));
    fireEvent.change(within(dialog).getByLabelText('Why turn it off?'), { target: { value: 'Wrong person' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Turn off this link' }));
    expect(await within(dialog).findByText('That link has already expired.')).toBeTruthy();
    expect(within(dialog).getByText('Active')).toBeTruthy();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Keep link' }));
    expect(within(dialog).queryByLabelText('Why turn it off?')).toBeNull();
    expect(within(dialog).getByRole('button', { name: 'Turn off this link for Nov 27, 2026' })).toBeTruthy();
  });

  it('explains why a supervisor with no assigned team sees no workers', async () => {
    statementsApi.getHelp.mockResolvedValue({
      ...HELP, review_groups_assigned: false, open_request_count: 0, workers: [], requests: [],
    });
    renderPanel(statementsApi);
    expect(await screen.findByText(/Your firm administrator can assign you a team to help/)).toBeTruthy();
  });

  it('says pay stub sending is unavailable where pay stub links are switched off', async () => {
    statementsApi.getHelp.mockRejectedValue(new ApiError('off', 404));
    renderPanel(statementsApi);
    await waitFor(() => expect(statementsApi.getHelp).toHaveBeenCalled());
    expect(await screen.findByText('Pay stub sending is not available for this company right now.')).toBeTruthy();
  });
});
