// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import type { ReactNode } from 'react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CheckItem, CheckRegisterRow, NonEmployeeCheck, PayPeriod, PayrollItem } from '@/types';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { CheckRegister } from '@/components/checks/CheckRegister';
import { NonEmployeeChecksPanel } from '@/components/checks/NonEmployeeChecksPanel';
import { PAYROLL_SOURCE_FRESHNESS_EVENT } from '@/lib/payroll-source-freshness-event';
import { ChecksPanel } from './ChecksPanel';
import { PaymentHoldNote } from './PaymentHoldNote';
import { ReplaceCheckModal } from './ReplaceCheckModal';

// With the payment hold rule on, every window that meets a hold says what is
// on hold, why and the next step, with a link. With it off, nothing changes.
// Made-up people and round amounts.

const api = vi.hoisted(() => ({
  list: vi.fn(), checkPdf: vi.fn(), taxList: vi.fn(), taxPdf: vi.fn(), register: vi.fn(),
}));
const auth = vi.hoisted(() => ({ capabilities: new Set<string>() }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ hasCapability: (key: string) => auth.capabilities.has(key) }) }));
const company = vi.hoisted(() => ({ active: { id: 7, workspace_can_write: true } }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: company.active }) }));
vi.mock('@/services/api', () => ({
  checksApi: { list: api.list, checkPdf: api.checkPdf, replaceCheckPreview: vi.fn(), replaceCheck: vi.fn(), reprint: vi.fn() },
  payStubsApi: {}, payPeriodsApi: {},
  nonEmployeeChecksApi: { list: api.taxList, checkPdf: api.taxPdf, nextCheckNumber: vi.fn().mockResolvedValue({}) },
  companiesApi: { get: vi.fn().mockResolvedValue({ company: {} }) },
  checkRegisterApi: { get: api.register },
}));
vi.mock('@/components/documents/PdfPreview', () => ({
  PdfPreview: ({ artifact }: { artifact: { title?: string } | null }) => artifact ? <div role="dialog" aria-label="Check preview">{artifact.title}</div> : null,
}));

const HOLD_LINK = '/companies/7/pay-runs/8/work#payroll-source-freshness';
const UNCONFIRMED_SENTENCE = 'Server words for unconfirmed time.';
const CHANGED_SENTENCE = 'Server words for changed time.';

const Page = ({ children }: { children: ReactNode }) => <MemoryRouter><FeedbackProvider>{children}</FeedbackProvider></MemoryRouter>;
const plain = (element: HTMLElement) => (element.textContent ?? '').replace(/\s+/g, ' ');

const check = {
  id: 42, pay_period_id: 8, employee_id: 1, employee_name: 'Avery Example', check_number: '8101', check_status: 'printed',
  reconciliation_status: 'prepared', check_print_count: 1, check_printed_at: '2026-12-30T08:00:00Z', check_prepared_at: '2026-12-30T08:00:00Z',
  voided: false, voided_at: null, void_reason: null, reprint_of_check_number: null, gross_pay: 1000, net_pay: 800, events: [],
} satisfies CheckItem;

// payrollHold: the payroll's own hold, which the server sends only with the rule on.
function checksList(item: CheckItem, ruleOn: boolean, payrollHold?: string) {
  return { checks: [item], direct_deposit_items: [], earnings_statement_items: [], meta: {
    total: 1, unprinted: 0, prepared: 0, printed: 1, delivered: 0, voided: 0, direct_deposit_count: 0, check_stock_type: 'bottom_check',
    ...(ruleOn ? { hold_rule: 'on' as const, ...(payrollHold ? { payment_hold_code: payrollHold } : {}) } : {}) } };
}
const held = (code: string, sentence: string, extra: Partial<CheckItem> = {}): CheckItem =>
  ({ ...check, source_payment_blocker: sentence, source_payment_hold_code: code, ...extra });
const renderChecks = () => render(<Page><ChecksPanel payPeriod={{ id: 8, company_id: 7, status: 'committed' } as PayPeriod} /></Page>);

beforeEach(() => { Object.values(api).forEach((mock) => mock.mockReset()); auth.capabilities = new Set(); company.active = { id: 7, workspace_can_write: true }; });
afterEach(cleanup);

describe('Replace check during a hold', () => {
  const item = { id: 42, employee_id: 1, employee_name: 'Avery Example', employment_type: 'hourly', pay_rate: 20, hours_worked: 40,
    overtime_hours: 0, gross_pay: 800, net_pay: 700, check_number: '8101' } as PayrollItem;
  const open = (hold?: { canClear: boolean; companyId: number }, onOpenChange = vi.fn()) => {
    render(<Page><ReplaceCheckModal open onOpenChange={onOpenChange} payPeriod={{ id: 8, company_id: 7, status: 'committed' } as PayPeriod}
      payrollItem={item} onReplaced={vi.fn()} hold={hold} /><section id="payroll-source-freshness" tabIndex={-1} aria-label="Time check" /></Page>);
    return onOpenChange;
  };

  it('says before anyone starts that the amount can be fixed and the check waits, with the link that clears it', async () => {
    const onOpenChange = open({ canClear: true, companyId: 7 });
    const note = screen.getByRole('note', { name: 'Payment hold' });
    expect(plain(note)).toContain("This payroll is on hold. You can fix the amount now. The new check can't be printed until the hold is cleared.");
    const link = within(note).getByRole('link', { name: 'Clear the hold' });
    expect(link.getAttribute('href')).toBe(HOLD_LINK);
    // Replacing stays possible: the first value takes the focus, not the note.
    await waitFor(() => expect((document.activeElement as HTMLElement).tagName).toBe('INPUT'));

    fireEvent.click(link);
    expect(onOpenChange).toHaveBeenCalledWith(false);
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('region', { name: 'Time check', hidden: true })));
  });

  it('points someone who cannot clear it at what has to be cleared, and says nothing with no hold', () => {
    open({ canClear: false, companyId: 7 });
    expect(screen.getByRole('link', { name: 'See what has to be cleared' }).getAttribute('href')).toBe(HOLD_LINK);
    cleanup();
    open();
    expect(screen.queryByText(/on hold/)).toBeNull();
  });
});

describe('Paychecks list during a hold', () => {
  it('closes an open check and reloads the list when the payroll goes on hold', async () => {
    api.list.mockResolvedValueOnce(checksList(check, true));
    api.checkPdf.mockResolvedValue(new Blob(['pdf']));
    const payPeriod = { id: 8, company_id: 7, status: 'committed' } as PayPeriod;
    const view = render(<Page><ChecksPanel payPeriod={payPeriod} /></Page>);
    fireEvent.click((await screen.findAllByRole('button', { name: 'Preview' }))[0]);
    await screen.findByRole('dialog', { name: 'Check preview' });

    api.list.mockResolvedValue(checksList(held('payroll_source_unconfirmed', UNCONFIRMED_SENTENCE), true));
    view.rerender(<Page><ChecksPanel payPeriod={payPeriod} refreshToken={1} /></Page>);
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Check preview' })).toBeNull());
  });

  it.each([[true, 2], [false, 1]])('a refused check with the rule on=%s loads the list %i time(s)', async (ruleOn, loads) => {
    api.list.mockResolvedValue(checksList(check, ruleOn));
    api.checkPdf.mockRejectedValue(Object.assign(new Error(UNCONFIRMED_SENTENCE), { status: 422 }));
    renderChecks();
    fireEvent.click((await screen.findAllByRole('button', { name: 'Preview' }))[0]);
    expect(await screen.findByText(UNCONFIRMED_SENTENCE)).toBeTruthy();
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 20)); });
    expect(api.list).toHaveBeenCalledTimes(loads);
  });

  it('a refused check says what is on hold in plain words, with the link, and not the server’s sentence', async () => {
    api.list.mockResolvedValue(checksList(check, true));
    api.checkPdf.mockRejectedValue(Object.assign(new Error(CHANGED_SENTENCE), { status: 422, data: { error: CHANGED_SENTENCE, code: 'payroll_source_changed', pay_period_id: 8 } }));
    renderChecks();
    fireEvent.click((await screen.findAllByRole('button', { name: 'Preview' }))[0]);
    const toast = await screen.findByRole('alert');
    expect(plain(toast)).toContain('Someone changed time after this payroll was committed. The amounts on these checks stay the same.');
    expect(plain(toast)).not.toContain(CHANGED_SENTENCE);
    expect(within(toast).getByRole('link', { name: 'Open the pay run' }).getAttribute('href')).toBe(HOLD_LINK);
  });

  async function openLost() {
    fireEvent.click((await screen.findAllByRole('button', { name: 'More for check #8101 for Avery Example' }))[0]);
    fireEvent.click(await screen.findByRole('menuitem', { name: 'Lost check #8101 for Avery Example' }));
    return screen.getByRole('dialog', { name: 'Check #8101 can’t be replaced yet' });
  }

  it('Lost check says why no new check can be made, the next step, and links to it', async () => {
    api.list.mockResolvedValue(checksList(held('payroll_source_changed', CHANGED_SENTENCE), true));
    renderChecks();
    let dialog = await openLost();
    expect(plain(dialog)).toContain('Someone changed time after this payroll was committed. The amounts on these checks stay the same. The change has to be assigned to a later payroll before these checks can be printed.');
    expect(within(dialog).getByRole('link', { name: 'Open the pay run' }).getAttribute('href')).toBe(HOLD_LINK);
    cleanup();

    auth.capabilities = new Set(['confirm_payroll_time_source']);
    api.list.mockResolvedValue(checksList(held('payroll_source_unconfirmed', UNCONFIRMED_SENTENCE), true));
    renderChecks();
    dialog = await openLost();
    expect(plain(dialog)).toContain('Review the hours and mark each worker as already paid or still owed.');
    expect(within(dialog).getByRole('link', { name: 'Review time for this payroll' }).getAttribute('href')).toBe(HOLD_LINK);
  });

  it.each([
    ['can only view this company', { id: 7, workspace_can_write: false }],
    ['is working in another company', { id: 6, workspace_can_write: true }],
  ])('tells an Organization Admin who %s who can clear the hold', async (_name, active) => {
    auth.capabilities = new Set(['confirm_payroll_time_source']);
    company.active = active;
    render(<Page><PaymentHoldNote code="payroll_source_unconfirmed" companyId={7} payPeriodId={8} /></Page>);
    expect(screen.getByText(/Ask an Organization Admin to open this pay run and choose Review time for this payroll\./)).toBeTruthy();
    expect(screen.queryByText(/It takes your second sign-in step/)).toBeNull();
    expect(screen.getAllByRole('link').map((link) => link.textContent)).toEqual(['Open the pay run']);
  });

  it('Lost check keeps the server’s words, and no link, with the rule off', async () => {
    api.list.mockResolvedValue(checksList(held('payroll_source_changed', CHANGED_SENTENCE), false));
    renderChecks();
    const dialog = await openLost();
    expect(plain(dialog)).toContain(`Payment for this payroll is on hold. ${CHANGED_SENTENCE}`);
    expect(within(dialog).queryByRole('link')).toBeNull();
  });

  // A voided check carries no hold of its own; the list says whether its payroll is on hold.
  const voidedCheck: CheckItem = { ...check, voided: true, check_status: 'voided', source_payment_blocker: null, source_payment_hold_code: null };
  it.each([
    ['the payroll on hold', true, 'payroll_source_changed', 1],
    ['nothing on hold', true, undefined, 0],
    ['the rule off', false, undefined, 0],
  ] as const)('Reissue on a voided check with %s', async (_name, ruleOn, payrollHold, notes) => {
    api.list.mockResolvedValue(checksList(voidedCheck, ruleOn, payrollHold));
    api.checkPdf.mockResolvedValue(new Blob(['pdf']));
    renderChecks();
    // Its own copy still opens.
    fireEvent.click((await screen.findAllByRole('button', { name: /^More for check #8101/ }))[0]);
    fireEvent.click(await screen.findByRole('menuitem', { name: /^View voided check/ }));
    await screen.findByRole('dialog', { name: 'Check preview' });

    fireEvent.click(screen.getAllByRole('button', { name: 'Reissue' })[0]);
    const dialog = screen.getByRole('dialog', { name: 'Reissue Check #8101' });
    fireEvent.change(within(dialog).getByLabelText(/^Reason/), { target: { value: 'Damaged check stock' } });
    expect(within(dialog).queryAllByText(/This payroll is on hold\. The new check can't be made until the hold is cleared\./)).toHaveLength(notes);
    expect(within(dialog).queryAllByRole('link', { name: 'Open the pay run' }).map((link) => link.getAttribute('href'))).toEqual(Array(notes).fill(HOLD_LINK));
    expect((within(dialog).getByRole('button', { name: 'Reissue Check' }) as HTMLButtonElement).disabled).toBe(notes === 1);
  });
});

describe('Tax checks on a payroll that is on hold', () => {
  const tax = { id: 5, pay_period_id: 8, company_id: 7, payable_to: 'Treasurer of Guam', amount: 100, check_type: 'tax_deposit', check_number: '9050',
    payment_period_type: 'pay_period', payment_method: 'check', line_items: [], print_count: 0, voided: false, check_status: 'unprinted',
    created_at: '2026-12-15T00:00:00Z', updated_at: '2026-12-15T00:00:00Z', version: 'v1' } as unknown as NonEmployeeCheck;

  it.each([[true, 1], [false, 0]])('with the rule on=%s, a refusal has %i link(s) to the hold', async (ruleOn, links) => {
    api.taxList.mockResolvedValue({ non_employee_checks: [tax] });
    api.taxPdf.mockRejectedValue(Object.assign(new Error(CHANGED_SENTENCE), { status: 422,
      data: { error: CHANGED_SENTENCE, ...(ruleOn ? { code: 'payroll_source_changed', pay_period_id: 8 } : {}) } }));
    const timeCheck = vi.fn();
    window.addEventListener(PAYROLL_SOURCE_FRESHNESS_EVENT, timeCheck);
    render(<Page><NonEmployeeChecksPanel payPeriodId={8} companyId={7} payPeriodStatus="committed" /></Page>);
    await screen.findByText('Treasurer of Guam');
    const before = api.taxList.mock.calls.length;

    fireEvent.click(screen.getByRole('button', { name: 'Preview' }));
    const toast = await screen.findByRole('alert');
    expect(plain(toast)).toContain(ruleOn ? 'Someone changed time after this payroll was committed.' : CHANGED_SENTENCE);
    expect(within(toast).queryAllByRole('link', { name: 'Open the pay run' }).map((link) => link.getAttribute('href'))).toEqual(Array(links).fill(HOLD_LINK));
    await waitFor(() => expect(api.taxList.mock.calls.length - before).toBe(links));
    expect(timeCheck).toHaveBeenCalledTimes(links);
    window.removeEventListener(PAYROLL_SOURCE_FRESHNESS_EVENT, timeCheck);
  });
});

describe('Check register during a hold', () => {
  const row: CheckRegisterRow = { source_type: 'payroll_item', source_id: 42, pay_period_id: 8, committed_payroll: true, check_number: '8101',
    previous_check_numbers: [], payee: 'Avery Example', amount: '800', register_date: '2026-01-02', status: 'unprepared', reconciliation_status: 'outstanding',
    issue_state: 'planned', issue_state_on: '2026-01-02', issued_on: null, issued_by: null, issuance_method: null, issuance_reference: null, latest_reconciliation_event: null };
  const show = async (extra: Partial<CheckRegisterRow>) => {
    const empty = { count: 0, amount: '0' };
    api.register.mockResolvedValue({ check_register: { from: '2026-01-01', to: '2026-12-31', rows: [{ ...row, ...extra }], summary: { count: 1, amount: '800',
      reconciled_count: 0, outstanding_count: 1, action_required_count: 0, by_status: { unprepared: empty, prepared: empty, issued: empty, cleared: empty, replacement_required: empty, voided: empty, not_reconcilable: empty } } } });
    render(<Page><CheckRegister companyId={7} /></Page>);
    return screen.findByTestId('register-row-payroll_item-42');
  };

  it.each([
    ['payroll_source_unconfirmed', 'Time clock hours came in after this payroll was committed'],
    ['payroll_source_changed', 'Someone changed time after this payroll was committed'],
    ['payroll_source_missing_seal', "This payroll's saved time record is missing"],
  ])('%s: says why the check can’t print and links to it, instead of offering Print', async (code, why) => {
    const line = await show({ payment_hold_code: code });
    expect(plain(line)).toContain(`On hold. ${why}, so it can't print yet.`);
    expect(within(line).getByRole('link', { name: 'Open the pay run holding check #8101 for Avery Example' }).getAttribute('href')).toBe(HOLD_LINK);
    expect(within(line).queryByRole('button', { name: /^Print check/ })).toBeNull();
    expect(plain(screen.getByRole('region', { name: 'Paydays that have passed' }))).toContain('(1) · on hold');
  });

  it.each([
    ['payroll_source_unconfirmed', 'Time clock hours came in after this payroll was committed.', 'An Organization Admin checks whether they were already paid.'],
    ['payroll_source_changed', 'Someone changed time after this payroll was committed.', 'The change has to be assigned to a later payroll first.'],
    ['payroll_source_missing_seal', "This payroll's saved time record is missing.", 'Contact support with the pay date.'],
  ])('%s: tells people to keep a check that is already on paper', async (code, why, next) => {
    const line = await show({ payment_hold_code: code, status: 'prepared', issue_state: 'printed' });
    expect(plain(line)).toContain(`On hold. ${why} Keep this paper check and don't hand it out until the hold is cleared. ${next}`);
    expect(plain(line)).not.toContain("can't print yet");
  });

  it('offers Print as before with no hold on the row', async () => {
    const line = await show({});
    expect(within(line).getByRole('button', { name: /^Print check #8101/ })).toBeTruthy();
    expect(plain(line)).not.toContain('hold');
    expect(plain(screen.getByRole('region', { name: 'Paydays that have passed' }))).not.toContain('hold');
  });
});
