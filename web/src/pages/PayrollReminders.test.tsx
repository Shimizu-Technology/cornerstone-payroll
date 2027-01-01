// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { PayrollReminderConfig, PayrollReminderLog } from '@/services/api';
import PayrollReminders from './PayrollReminders';

const mocks = vi.hoisted(() => ({
  getConfig: vi.fn<() => Promise<{ payroll_reminder_config: PayrollReminderConfig }>>(),
  getLogs: vi.fn<() => Promise<{ logs: PayrollReminderLog[] }>>(),
  updateConfig: vi.fn(),
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeCompany: { id: 2, name: 'Sample Client', payroll_environment: 'live', test_workspace: false }, activeCompanyId: 2,
}) }));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <h1>{title}</h1> }));
vi.mock('@/services/api', () => ({ payrollReminderApi: {
  getConfig: mocks.getConfig, getLogs: mocks.getLogs, updateConfig: mocks.updateConfig, sendTest: vi.fn(),
} }));

const config: PayrollReminderConfig = {
  id: 1, enabled: true, recipients: ['payroll@example.test'], days_before_due: 3, send_overdue_alerts: true,
  firm_ops_enabled: true, created_at: null, updated_at: null,
};

const logs: PayrollReminderLog[] = [
  {
    id: 3, reminder_type: 'approval_due', sent_at: '2026-12-13T22:00:00Z', recipients_snapshot: ['payroll@example.test'],
    expected_pay_date: null, scheduled_pay_date: '2026-12-18', cycle_start_date: '2026-11-29', cycle_end_date: '2026-12-12',
    pay_period: { id: 9, start_date: '2026-11-29', end_date: '2026-12-12', pay_date: '2026-12-17', status: 'draft' },
  },
  {
    id: 2, reminder_type: 'files_due', sent_at: '2026-12-10T22:00:00Z', recipients_snapshot: ['payroll@example.test'],
    expected_pay_date: null, scheduled_pay_date: '2026-12-18', cycle_start_date: '2026-11-29', cycle_end_date: '2026-12-12',
  },
  {
    id: 1, reminder_type: 'overdue', sent_at: '2026-11-20T22:00:00Z', recipients_snapshot: ['payroll@example.test'],
    expected_pay_date: null, pay_period: { id: 8, start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', status: 'draft' },
  },
];

beforeEach(() => {
  vi.clearAllMocks();
  mocks.getConfig.mockResolvedValue({ payroll_reminder_config: config });
  mocks.getLogs.mockResolvedValue({ logs });
});
afterEach(cleanup);

async function openLog() {
  render(<PayrollReminders />);
  await userEvent.setup().click(await screen.findByRole('button', { name: 'See sent reminders' }));
  await screen.findByRole('table');
}

describe('payroll reminder log', () => {
  it('labels cycle reminders in plain English and keeps the send-time payday on the phone layout', async () => {
    await openLog();
    const cards = screen.getByRole('table').closest('.hidden')!.previousElementSibling as HTMLElement;
    const [approval, files, overdue] = Array.from(cards.children) as HTMLElement[];

    expect(within(approval).getByText('Approve by')).toBeTruthy();
    expect(within(approval).getByText('Pay date: Dec 18, 2026')).toBeTruthy();
    expect(within(approval).getByText('Pay date is now Dec 17, 2026')).toBeTruthy();
    expect(within(files).getByText('Files due')).toBeTruthy();
    expect(within(files).getByText('Pay date: Dec 18, 2026')).toBeTruthy();
    expect(within(files).getByText(/pay period not created when sent/i)).toBeTruthy();
    expect(within(overdue).getByText('Pay date: Nov 20, 2026')).toBeTruthy();
    expect(cards.textContent).not.toMatch(/files_due|approval_due/);
  });

  it('keeps the send-time payday on the desktop table', async () => {
    await openLog();
    const [, approval, files] = within(screen.getByRole('table')).getAllByRole('row');

    expect(within(approval).getByText('Approve by')).toBeTruthy();
    expect(within(approval).getByText('Dec 18, 2026')).toBeTruthy();
    expect(within(approval).getByText('Now Dec 17, 2026')).toBeTruthy();
    expect(within(files).getByText('Files due')).toBeTruthy();
    expect(within(files).getByText('Dec 18, 2026')).toBeTruthy();
    expect(screen.getByRole('table').textContent).not.toMatch(/files_due|approval_due/);
  });

  it('labels a next pay period not ready reminder with its period and payday', async () => {
    mocks.getLogs.mockResolvedValue({ logs: [{
      id: 4, reminder_type: 'pay_period_not_ready', sent_at: '2026-12-02T22:00:00Z', recipients_snapshot: ['payroll@example.test'],
      expected_pay_date: '2026-12-15', scheduled_pay_date: '2026-12-15', cycle_start_date: '2026-11-16', cycle_end_date: '2026-11-30',
    }] });
    await openLog();
    const [, row] = within(screen.getByRole('table')).getAllByRole('row');

    expect(within(row).getByText('Next pay period not ready')).toBeTruthy();
    expect(within(row).getByText('Dec 15, 2026')).toBeTruthy();
    expect(row.textContent).not.toMatch(/pay_period_not_ready/);
  });

  // Round 5: one try per recipient; failures are shown, never resent.
  it('shows recipients that were not delivered or whose delivery is unknown', async () => {
    mocks.getLogs.mockResolvedValue({ logs: [{
      id: 5, reminder_type: 'pay_period_not_ready', sent_at: '2026-12-02T22:00:00Z', recipients_snapshot: [],
      not_delivered_recipients: ['owner@example.test'], delivery_unknown_recipients: ['payroll@example.test'],
      skipped_recipients: { not_needed: ['backup@example.test'], removed: ['former@example.test'] },
      expected_pay_date: null, scheduled_pay_date: '2026-12-15', cycle_start_date: '2026-11-16', cycle_end_date: '2026-11-30',
    }] });
    await openLog();
    const [, row] = within(screen.getByRole('table')).getAllByRole('row');

    expect(within(row).getByText('Delivery unknown: payroll@example.test')).toBeTruthy();
    expect(within(row).getByText('Not delivered: owner@example.test')).toBeTruthy();
    expect(within(row).getByText('Skipped — no longer needed: backup@example.test')).toBeTruthy();
    expect(within(row).getByText('Skipped — removed: former@example.test')).toBeTruthy();
    expect(within(row).getByText(/No one yet/)).toBeTruthy();
  });

  it.each([
    ['an empty skipped_recipients object', {}],
    ['empty skipped lists', { not_needed: [], removed: [] }],
    ['a partial skipped_recipients object', { removed: [] }],
  ])('opens the sent log without crashing when a standard log has %s', async (_label, skipped) => {
    mocks.getLogs.mockResolvedValue({ logs: [{
      id: 6, reminder_type: 'upcoming', sent_at: '2026-12-02T22:00:00Z', recipients_snapshot: ['payroll@example.test'],
      skipped_recipients: skipped, expected_pay_date: '2026-12-15',
    }] });
    await openLog();
    const [, row] = within(screen.getByRole('table')).getAllByRole('row');

    expect(within(row).getByText('payroll@example.test')).toBeTruthy();
    expect(row.textContent).not.toMatch(/Skipped/);
  });

  it('labels a per-run approval reminder Approve by', async () => {
    mocks.getLogs.mockResolvedValue({ logs: [{ ...logs[0], id: 7, reminder_type: 'client_approval_due' }] });
    await openLog();
    const [, row] = within(screen.getByRole('table')).getAllByRole('row');

    expect(within(row).getByText('Approve by')).toBeTruthy();
    expect(row.textContent).not.toMatch(/client_approval_due/);
  });

  it('says next to each saved address why it gets less, or nothing', async () => {
    mocks.getConfig.mockResolvedValue({ payroll_reminder_config: {
      ...config,
      recipients: ['payroll@example.test', 'off@example.test', 'bookkeeper@example.test'],
      recipient_notes: [
        { email: 'off@example.test', note: 'This login is turned off, so it gets no reminders.', gets_nothing: true },
        { email: 'bookkeeper@example.test', note: 'No login uses this address, so its reminders leave out company names and details.', gets_nothing: false },
      ],
    } });
    render(<PayrollReminders />);
    const list = await screen.findByRole('list', { name: 'Reminder recipients' });
    const [full, off, bookkeeper] = within(list).getAllByRole('listitem');

    expect(full.textContent).toBe('payroll@example.test');
    expect(within(off).getByText('This login is turned off, so it gets no reminders.')).toBeTruthy();
    expect(within(bookkeeper).getByText(/leave out company names and details/)).toBeTruthy();
    // The remove button names the note, so a screen reader hears why.
    expect(within(off).getByRole('button', { name: 'Remove off@example.test' }).getAttribute('aria-describedby')).toBe('recipient-note-1');
  });

  it('says at the top of the page when nobody on the list gets reminders', async () => {
    const warning = 'Nobody on this list can get reminders, so none are sent. Add the address of someone who can open this company.';
    mocks.getConfig.mockResolvedValue({ payroll_reminder_config: { ...config, recipients: ['off@example.test'], reach_warning: warning,
      recipient_notes: [{ email: 'off@example.test', note: 'This login is turned off, so it gets no reminders.', gets_nothing: true }] } });
    render(<PayrollReminders />);
    const status = await screen.findByText(warning);
    const list = screen.getByRole('list', { name: 'Reminder recipients' });
    // Before the switch and the list, not only beside the address.
    expect(status.compareDocumentPosition(screen.getByRole('switch', { name: 'Email reminders' })) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(status.compareDocumentPosition(list) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it('explains that the window counts back from each firm deadline', async () => {
    render(<PayrollReminders />);
    expect(await screen.findByText('day(s) before Files due and Approve by')).toBeTruthy();
  });

  it('keeps Save in reach, says what it waits for, and folds the details away', async () => {
    mocks.getConfig.mockResolvedValue({ payroll_reminder_config: { ...config, enabled: false, recipients: [] } });
    render(<PayrollReminders />);
    expect(await screen.findByText('Everything is saved.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Save reminders' }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText('No one gets reminders yet. Add an email address below.')).toBeTruthy();
    const details = screen.getByText('How reminders work').closest('details') as HTMLDetailsElement;
    expect(details.open).toBe(false);
    expect(details.textContent).not.toMatch(/committed|Start payroll/);

    await userEvent.setup().click(screen.getByRole('switch', { name: 'Email reminders' }));
    expect(screen.getByText('Your changes aren’t saved yet.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Save reminders' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('never says everything is saved with an address still in the box, and Save adds it', async () => {
    mocks.updateConfig.mockImplementation(async (data: object) => ({ payroll_reminder_config: { ...config, ...data } }));
    const user = userEvent.setup();
    render(<PayrollReminders />);
    const box = await screen.findByRole('textbox', { name: 'Reminder recipient email' });
    const save = () => screen.getByRole('button', { name: 'Save reminders' }) as HTMLButtonElement;
    await user.type(box, 'office@');
    expect(screen.queryByText('Everything is saved.')).toBeNull();
    expect(screen.getByText('The email address you typed isn’t saved yet. Save reminders adds it.')).toBeTruthy();

    // Half an address is never sent, and stays in the box to fix.
    await user.click(save());
    expect(screen.getByText(/Check the email address you typed: office@\. Fix it or clear the box, then save\./)).toBeTruthy();
    expect(mocks.updateConfig).not.toHaveBeenCalled();

    await user.type(box, 'example.test');
    await user.click(save());
    expect(mocks.updateConfig).toHaveBeenCalledWith(expect.objectContaining({ recipients: ['payroll@example.test', 'office@example.test'] }));
    expect(await screen.findByText('Everything is saved.')).toBeTruthy();
    expect((box as HTMLInputElement).value).toBe('');
    expect(screen.getByRole('button', { name: 'Remove office@example.test' })).toBeTruthy();
  });

  it('shows no form and no saved message when the settings did not load, and tries again', async () => {
    mocks.getConfig.mockRejectedValueOnce(new Error('Payroll could not be reached.'));
    render(<PayrollReminders />);
    expect(await screen.findByText(/These settings didn’t load\. Payroll could not be reached\./)).toBeTruthy();
    expect(screen.queryByText('Everything is saved.')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Save reminders' })).toBeNull();
    await userEvent.setup().click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('Everything is saved.')).toBeTruthy();
  });

  it('keeps the number of days when the box is emptied, and says so while it is empty', async () => {
    const user = userEvent.setup();
    render(<PayrollReminders />);
    const days = await screen.findByLabelText('Send reminder') as HTMLInputElement;
    await user.clear(days);
    expect(screen.queryByText('Everything is saved.')).toBeNull();
    expect(screen.getByText('Type how many days before, or leave it at 3.')).toBeTruthy();
    await user.tab();
    expect(days.value).toBe('3');
    expect(screen.getByText('Everything is saved.')).toBeTruthy();
  });
});
