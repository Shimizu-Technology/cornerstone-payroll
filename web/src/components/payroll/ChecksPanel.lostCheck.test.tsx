// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CompanyListItem } from '@/services/api';
import type { CheckItem, PayPeriod } from '@/types';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ChecksPanel } from './ChecksPanel';

const companyContext = vi.hoisted(() => ({ activeCompany: null as CompanyListItem | null }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => companyContext }));

const apiMocks = vi.hoisted(() => ({ list: vi.fn(), reprint: vi.fn(), batchPdf: vi.fn(), checkPdf: vi.fn() }));
vi.mock('@/services/api', () => ({
  checksApi: { list: apiMocks.list, reprint: apiMocks.reprint, checkPdf: apiMocks.checkPdf },
  payStubsApi: { batchPdf: apiMocks.batchPdf },
}));

const base = {
  id: 42,
  pay_period_id: 8,
  employee_id: 1,
  employee_name: 'Avery Example',
  check_number: '8101',
  check_status: 'prepared',
  reconciliation_status: 'prepared',
  check_print_count: 0,
  check_printed_at: null,
  check_prepared_at: '2026-12-30T08:00:00Z',
  voided: false,
  voided_at: null,
  void_reason: null,
  reprint_of_check_number: null,
  gross_pay: 1200,
  net_pay: 960,
  events: [],
} satisfies CheckItem;

const meta = { total: 1, unprinted: 0, prepared: 1, printed: 0, delivered: 0, voided: 0, direct_deposit_count: 0, check_stock_type: 'bottom_check' as const };

function renderPanel(checks: CheckItem[], props: Partial<Parameters<typeof ChecksPanel>[0]> = {}, statements: object[] = []) {
  apiMocks.list.mockResolvedValue({ checks, direct_deposit_items: [], earnings_statement_items: statements, meta: { ...meta, total: checks.length } });
  return render(<MemoryRouter><FeedbackProvider><ChecksPanel payPeriod={{ id: 8, company_id: 7, status: 'committed' } as PayPeriod} {...props} /></FeedbackProvider></MemoryRouter>);
}

// The table (wide screens) and the cards (phones) both render in jsdom.
async function lostButtons(name = /Lost check #8101 for Avery Example/) {
  return screen.findAllByRole('button', { name });
}

beforeEach(() => {
  vi.clearAllMocks();
  companyContext.activeCompany = { id: 7, workspace_can_write: true } as CompanyListItem;
  apiMocks.reprint.mockResolvedValue({ original_check_number: '8101', replacement_check_number: '8150' });
});
afterEach(cleanup);

describe('Lost check on the pay period check list', () => {
  it('opens the same Lost check window from the first list and returns focus there', async () => {
    renderPanel([base], {}, [
      { id: base.id, employee_name: base.employee_name, payment_delivery_method: 'paper_check', statement_only: false },
      { id: 88, employee_name: 'Birch Demo', payment_delivery_method: 'direct_deposit', statement_only: false },
    ]);
    const row = await screen.findByRole('listitem', { name: 'Pay stub for Avery Example' });
    fireEvent.click(screen.getByRole('button', { name: 'More for Birch Demo' }));
    expect(await screen.findByRole('menuitem', { name: 'Print stub' })).toBeTruthy();
    expect(screen.queryByRole('menuitem', { name: /Lost check/ })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'More for Birch Demo' }));
    const trigger = within(row).getByRole('button', { name: 'More for Avery Example' });
    fireEvent.click(trigger);
    fireEvent.click(await screen.findByRole('menuitem', { name: /Lost check.*torn or damaged/i }));
    const dialog = screen.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
    fireEvent.keyDown(dialog, { key: 'Escape' });
    await waitFor(() => expect(document.activeElement).toBe(trigger));
  });

  it('waits while that check is opening, and says why, in the first list too', async () => {
    apiMocks.checkPdf.mockReturnValue(new Promise(() => {}));
    renderPanel([base], {}, [{ id: base.id, employee_name: base.employee_name, payment_delivery_method: 'paper_check', statement_only: false }]);
    const row = await screen.findByRole('listitem', { name: 'Pay stub for Avery Example' });
    fireEvent.click(screen.getAllByRole('button', { name: 'Preview' })[0]);
    fireEvent.click(within(row).getByRole('button', { name: 'More for Avery Example' }));
    const lost = await screen.findByRole('menuitem', { name: /Lost check.*This check is still opening\. Try again in a moment\./ });
    expect(lost.getAttribute('aria-disabled')).toBe('true');
    fireEvent.click(lost);
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it.each([
    ['in a saved print package', { check_status: 'prepared' as const }],
    ['in an outdated package', { check_status: 'unprinted' as const, check_exposure_recorded: true }],
    ['printed', { check_status: 'printed' as const, check_printed_at: '2026-12-30T09:00:00Z' }],
    ['issued', { check_status: 'delivered' as const, reconciliation_status: 'issued' as const }],
    ['a replacement for an earlier check', { check_status: 'prepared' as const, reprint_of_check_number: '8001' }],
  ])('requires a stop-payment answer for a check %s, and keeps the amount', async (_label, change) => {
    renderPanel([{ ...base, ...change }]);

    const buttons = await lostButtons();
    expect(buttons).toHaveLength(2);
    expect(screen.queryByRole('button', { name: 'Reissue' })).toBeNull();
    fireEvent.click(buttons[0]);

    const dialog = screen.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
    const yes = within(dialog).getByRole('radio', { name: 'Yes' }) as HTMLInputElement;
    const no = within(dialog).getByRole('radio', { name: /^No, because/ }) as HTMLInputElement;
    expect([yes.checked, no.checked]).toEqual([false, false]);
    expect((within(dialog).getByRole('button', { name: 'Make the new check' }) as HTMLButtonElement).disabled).toBe(true);
    expect(within(dialog).queryByText(/no record of this check being printed/)).toBeNull();
    expect(within(dialog).getByText(/ask the bank to stop payment on it/)).toBeTruthy();
    expect(within(dialog).getByText(/Payroll can only update its own records/)).toBeTruthy();
    expect(within(dialog).getByText('Payroll wages, taxes, deductions, and net pay stay exactly the same.')).toBeTruthy();
    expect(within(dialog).queryByText(/can't be cashed|cannot be cashed/i)).toBeNull();

    fireEvent.click(yes);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Make the new check' }));
    await waitFor(() => expect(apiMocks.reprint).toHaveBeenCalledWith(42, {
      purpose: 'lost_check', expected_check_number: '8101', bank_stop_payment: 'requested', replacement_check_number: undefined,
    }));
    await waitFor(() => expect(screen.queryByRole('dialog', { name: /Lost, stolen or damaged/ })).toBeNull());
  });

  it('says a check in a package may already be on paper', async () => {
    renderPanel([base]);
    fireEvent.click((await lostButtons())[0]);
    expect(screen.getByText(/may already be on paper/)).toBeTruthy();
  });

  it('asks about an outside print and offers Print checks for a check with no print record', async () => {
    const onPrintChecks = vi.fn();
    renderPanel([{ ...base, check_status: 'unprinted', reconciliation_status: 'unprepared', check_prepared_at: null }], { onPrintChecks });

    fireEvent.click((await lostButtons())[0]);

    const dialog = screen.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
    expect(within(dialog).getByText(/Was it printed outside Payroll/)).toBeTruthy();
    fireEvent.click(within(dialog).getByRole('button', { name: 'Print checks' }));
    expect(onPrintChecks).toHaveBeenCalledOnce();
    expect(screen.queryByRole('dialog', { name: 'Lost, stolen or damaged check #8101' })).toBeNull();
    expect(apiMocks.reprint).not.toHaveBeenCalled();
  });

  it('holds the window, Print checks and Escape while the new check is being made', async () => {
    let fail: (reason: Error) => void = () => undefined;
    apiMocks.reprint.mockReturnValue(new Promise((_, reject) => { fail = reject; }));
    renderPanel([{ ...base, check_status: 'unprinted', reconciliation_status: 'unprepared', check_prepared_at: null }], { onPrintChecks: vi.fn() });
    fireEvent.click((await lostButtons())[0]);
    const dialog = screen.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
    fireEvent.click(within(dialog).getByRole('radio', { name: 'Yes' }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Make the new check' }));

    expect((within(dialog).getByRole('button', { name: 'Print checks' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.keyDown(document, { key: 'Escape' });
    expect(screen.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' })).toBeTruthy();
    fail(new Error('This check was already replaced by #8150.'));
    expect(await screen.findByText('This check was already replaced by #8150.')).toBeTruthy();
  });

  it('offers no new check while payment is on hold, and says what can be done now', async () => {
    renderPanel([{ ...base, check_status: 'printed', source_payment_blocker: 'Time changed after this payroll was committed.', source_payment_hold_code: 'payroll_source_changed' }]);
    fireEvent.click((await lostButtons())[0]);

    const dialog = screen.getByRole('dialog', { name: 'Check #8101 can’t be replaced yet' });
    expect(within(dialog).getByText(/Payment for this payroll is on hold. Time changed after this payroll was committed./)).toBeTruthy();
    expect(within(dialog).getByText(/ask the bank to stop payment on it now/).textContent).toMatch(/choose Void on this check.*choose Reissue/);
    expect(within(dialog).queryByRole('button', { name: 'Make the new check' })).toBeNull();
  });

  it('explains a cleared check and points to the register, without reissuing', async () => {
    renderPanel([{ ...base, check_status: 'delivered', reconciliation_status: 'cleared' }]);
    fireEvent.click((await lostButtons())[0]);

    const dialog = screen.getByRole('dialog', { name: 'Check #8101 is recorded as cleared' });
    expect(within(dialog).getByRole('link', { name: 'Check register' }).getAttribute('href')).toBe('/checks-payments?tab=register');
    expect(within(dialog).queryByRole('button', { name: 'Make the new check' })).toBeNull();
    expect(apiMocks.reprint).not.toHaveBeenCalled();
  });

  it('keeps Reissue, not Lost check, on a voided check whose wages are still owed', async () => {
    renderPanel([{ ...base, voided: true, check_status: 'voided', reconciliation_status: 'voided', void_reason: 'Wrong address' }]);

    expect(await screen.findAllByRole('button', { name: 'Reissue' })).toHaveLength(2);
    expect(screen.queryByRole('button', { name: /Lost check/ })).toBeNull();
  });

  it('offers nothing for view-only people, even from a Lost check link', async () => {
    companyContext.activeCompany = { id: 7, payroll_environment: 'migration_rehearsal', workspace_can_write: false } as CompanyListItem;
    const onLinkedLostOpened = vi.fn();
    renderPanel([{ ...base, check_status: 'delivered', reconciliation_status: 'issued' }], { linkedCheckId: 42, openLost: true, onLinkedLostOpened });

    await screen.findAllByText('Avery Example');
    expect(screen.queryByRole('button', { name: /Lost check|Reissue/ })).toBeNull();
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(onLinkedLostOpened).not.toHaveBeenCalled();
  });
});

describe('A link to one check', () => {
  it('lands on the check and opens its Lost check once', async () => {
    const scrollIntoView = vi.fn();
    Element.prototype.scrollIntoView = scrollIntoView;
    // jsdom lays nothing out: count every row as on screen.
    const rects = vi.spyOn(Element.prototype, 'getClientRects').mockReturnValue([{}] as unknown as DOMRectList);
    const onLinkedLostOpened = vi.fn();
    renderPanel([{ ...base, check_status: 'delivered', reconciliation_status: 'issued' }], { linkedCheckId: 42, openLost: true, onLinkedLostOpened });

    expect(await screen.findByRole('dialog', { name: 'Lost, stolen or damaged check #8101' })).toBeTruthy();
    expect(onLinkedLostOpened).toHaveBeenCalledOnce();
    expect(scrollIntoView).toHaveBeenCalled();
    rects.mockRestore();
  });

  it("opens nothing for a check that isn't on this pay run (another run or company)", async () => {
    const onLinkedLostOpened = vi.fn();
    renderPanel([base], { linkedCheckId: 999, openLost: true, onLinkedLostOpened });

    await screen.findAllByText('Avery Example');
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(onLinkedLostOpened).not.toHaveBeenCalled();
  });
});

describe('No paper checks', () => {
  it('points to Payments & check register', async () => {
    renderPanel([]);
    const link = await screen.findByRole('link', { name: 'Payments & check register' });
    expect(link.getAttribute('href')).toBe('/checks-payments');
  });
});
