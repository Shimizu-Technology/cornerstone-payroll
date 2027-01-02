// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CompanyListItem } from '@/services/api';
import type { CheckItem, EarningsStatementItem, PayPeriod, PaymentCancellationSync } from '@/types';
import { ChecksPanel } from './ChecksPanel';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { MemoryRouter } from 'react-router';
import { currentFilePurpose } from '@/lib/file-purpose';

const companyContext = vi.hoisted(() => ({ activeCompany: null as CompanyListItem | null }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => companyContext }));
beforeEach(() => { companyContext.activeCompany = null; });

const apiMocks = vi.hoisted(() => ({
  list: vi.fn(),
  checkPdf: vi.fn(),
  markDelivered: vi.fn(),
  issueReview: vi.fn(),
  markAllDelivered: vi.fn(),
  confirmDirectDepositPayment: vi.fn(),
  reversePaycheck: vi.fn(),
  batchPdf: vi.fn(),
  directDepositStubsPdf: vi.fn(),
  updateCheckNumbers: vi.fn(),
  releaseCheckNumber: vi.fn(),
}));

vi.mock('@/services/payroll-approval-api', () => ({ sendPayrollApprovalRequest: apiMocks.releaseCheckNumber }));

vi.mock('@/services/api', () => ({
  checksApi: { reversePaycheck: apiMocks.reversePaycheck, checkPdf: apiMocks.checkPdf, list: apiMocks.list, markDelivered: apiMocks.markDelivered, issueReview: apiMocks.issueReview, markAllDelivered: apiMocks.markAllDelivered, confirmDirectDepositPayment: apiMocks.confirmDirectDepositPayment, updateCheckNumbers: apiMocks.updateCheckNumbers },
  payStubsApi: { batchPdf: apiMocks.batchPdf, directDepositStubsPdf: apiMocks.directDepositStubsPdf },
}));

// A fixed business date in the checks' year, so the calendar never makes
// these checks "released in another year". Cross-year cases pass their dates.
vi.mock('@/lib/payrollBusinessDate', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/lib/payrollBusinessDate')>();
  return { ...actual, guamBusinessDate: (date?: Date) => (date ? actual.guamBusinessDate(date) : '2026-10-09') };
});

const previewMocks = vi.hoisted(() => ({ show: vi.fn() }));
// "Record issued" loads each check as the server will record it.
beforeEach(() => {
  apiMocks.issueReview.mockImplementation(async (_payPeriodId: number, ids: number[]) => ({ data: { checks: ids.map((id) => ({
    payroll_item_id: id, check_number: String(id), net_pay: '1.0', payee: 'Reviewed payee', payee_address: null, check_date: null, fingerprint: `f-${id}`,
  })) } }));
});

vi.mock('@/components/documents/PdfPreview', () => ({
  PdfPreview: ({ artifact, onClose, actions }: { artifact: { blob: Blob; filename: string; title?: string } | null; onClose: () => void; actions?: import('react').ReactNode }) => {
    if (artifact) previewMocks.show(artifact);
    return artifact ? (
    <section role="dialog" aria-label={artifact.title}>
      <p>{artifact.filename}</p>
      <p>Shared PDF preview</p>
      {actions}
      <button onClick={onClose}>Close PDF preview</button>
    </section>
  ) : null; },
}));

const check = {
  id: 42,
  pay_period_id: 8,
  employee_id: 1,
  employee_name: 'Avery Example',
  check_number: '8101',
  check_status: 'prepared',
  reconciliation_status: 'prepared',
  check_print_count: 0,
  check_printed_at: null,
  check_prepared_at: '2026-09-27T08:00:00Z',
  voided: false,
  voided_at: null,
  void_reason: null,
  reprint_of_check_number: null,
  gross_pay: 1200,
  net_pay: 960,
  events: [],
} satisfies CheckItem;

const meta = {
  total: 1,
  unprinted: 0,
  prepared: 1,
  printed: 0,
  delivered: 0,
  voided: 0,
  direct_deposit_count: 0,
  check_stock_type: 'bottom_check',
};

describe('ChecksPanel status changes', () => {
  afterEach(cleanup);

  it('notifies its parent after an issued check is refreshed', async () => {
    vi.clearAllMocks();
    apiMocks.list
      .mockResolvedValueOnce({ checks: [check], direct_deposit_items: [], meta })
      .mockResolvedValueOnce({ checks: [{ ...check, check_status: 'delivered' }], direct_deposit_items: [], meta: { ...meta, prepared: 0, delivered: 1 } });
    apiMocks.markDelivered.mockResolvedValue({});
    const onChecksChanged = vi.fn().mockResolvedValue(undefined);

    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} onChecksChanged={onChecksChanged} />);

    fireEvent.click((await screen.findAllByRole('button', { name: 'Record issued' }))[0]);
    const dialog = screen.getByRole('dialog', { name: 'Record check issued' });
    await within(dialog).findByRole('list', { name: 'Checks to record' });
    fireEvent.click(within(dialog).getByRole('checkbox', { name: /I confirm this check was released/ }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Record issued' }));

    await waitFor(() => expect(onChecksChanged).toHaveBeenCalledOnce());
    expect(apiMocks.list).toHaveBeenCalledTimes(2);
  });

  it('names the Payroll tab search when it hides every check', async () => {
    vi.clearAllMocks();
    apiMocks.list.mockResolvedValue({ checks: [check], direct_deposit_items: [], meta });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} searchTerm="  Jordan " />);
    expect(await screen.findByText('No checks match “Jordan”, the search on the Payroll tab.')).toBeTruthy();
    expect(screen.queryByText('No checks match this search.')).toBeNull();
  });

  it('says the number was released if refreshing payroll totals fails', async () => {
    vi.clearAllMocks();
    const retired: CheckItem = { ...check, voided: true, check_status: 'voided', number_release_review: {
      token: 'synthetic-release-review', saved_files: [], print_history: [],
    } };
    apiMocks.list.mockResolvedValueOnce({ checks: [retired], meta }).mockResolvedValue({
      checks: [{ ...retired, check_number: null, number_release_review: undefined, number_release: { number: '8101', reused_path: null } }], meta,
    });
    apiMocks.releaseCheckNumber.mockResolvedValue({ ok: true });
    const onChecksChanged = vi.fn(async () => {
      throw new Error('Synthetic totals refresh failure');
    });

    render(<FeedbackProvider><MemoryRouter><ChecksPanel payPeriod={{ id: 8, company_id: 1, status: 'committed' } as PayPeriod}
      onChecksChanged={onChecksChanged} /></MemoryRouter></FeedbackProvider>);
    await chooseFrom('More for check #8101 for Avery Example', 'Release check number');
    const dialog = screen.getByRole('dialog', { name: 'Release check number #8101?' });
    fireEvent.click(within(dialog).getByRole('radio', { name: 'Never printed or handed out' }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Release number' }));

    expect(await screen.findByText("Check number released, but payroll totals didn't refresh. Reload the page to see them.")).toBeTruthy();
    expect(screen.queryByRole('dialog', { name: 'Release check number #8101?' })).toBeNull();
    expect(await screen.findAllByText(/Given up for reuse/)).not.toHaveLength(0);
    expect(onChecksChanged).toHaveBeenCalledOnce();
  });

});

describe('ChecksPanel recording many checks as issued', () => {
  afterEach(cleanup);

  it('offers every ready check at once, names the ones held back and why, and records at most 100', async () => {
    vi.clearAllMocks();
    const ready = Array.from({ length: 101 }, (_, index) => ({ ...check, id: 1000 + index, check_number: String(9000 + index), employee_name: `Employee ${index}` }));
    const held = { ...check, id: 2000, check_number: '9999', employee_name: 'Held Example', source_payment_blocker: 'Time tracking hours need review' };
    apiMocks.list.mockResolvedValue({ checks: [...ready, held], direct_deposit_items: [], meta: { ...meta, total: 102 } });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} />);

    // By text, not role: working out the accessible name of every button in 102 rows takes most of the test.
    const button = await screen.findByText('Record all as issued (100)', { selector: 'button' });
    expect(screen.getByText("101 checks are saved for printing. Record a check as issued only after it's printed and handed out.")).toBeTruthy();
    expect(screen.getByText('Up to 100 are recorded at a time; record the rest after.')).toBeTruthy();
    expect(screen.getByText('Not included: #9999 Held Example (Time tracking hours need review).')).toBeTruthy();

    fireEvent.click(button);
    const dialog = await screen.findByRole('dialog', { name: 'Record 100 checks as issued' });
    await within(dialog).findByRole('list', { name: 'Checks to record' });
    expect(apiMocks.issueReview).toHaveBeenCalledWith(8, ready.slice(0, 100).map((item) => item.id));
  });

  // Firm tools retest: "14 printed checks are ready" sat under "14 prepared · 0 printed".
  it.each([
    [['prepared', 'prepared'], "2 checks are saved for printing. Record a check as issued only after it's printed and handed out."],
    [['prepared'], "1 check is saved for printing. Record a check as issued only after it's printed and handed out."],
    [['printed', 'prepared', 'prepared'], "3 checks: 1 printed, 2 saved for printing. Record a check as issued only after it's printed and handed out."],
    [['printed', 'printed'], '2 printed checks are ready to record as issued.'],
    [['printed'], '1 printed check is ready to record as issued.'],
  ] as const)('calls only printed checks printed (%j)', async (statuses, text) => {
    vi.clearAllMocks();
    const rows = statuses.map((status, index) => ({ ...check, id: 3000 + index, check_number: String(7000 + index), employee_name: `Employee ${index}`, check_status: status }));
    apiMocks.list.mockResolvedValue({ checks: rows, direct_deposit_items: [], meta: { ...meta, total: rows.length } });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} />);

    expect(await screen.findByText(text)).toBeTruthy();
    expect(screen.queryByText(/printed checks? (is|are) ready/)).toBe(statuses.every((status) => status === 'printed') ? screen.getByText(text) : null);
  });
});

describe('ChecksPanel with a W-F payment hold', () => {
  afterEach(cleanup);

  const UNCONFIRMED = "Time clock hours were recorded for dates this payroll covers, but they weren't part of it when it was committed. An Organization Admin needs to check whether those hours were already paid before payment is released.";
  const UNSEALED = 'This payroll was committed without a time record for its native hours. Review the native hours with an admin before releasing payment.';

  it('names a held check with one short line that points to the pay run note', async () => {
    vi.clearAllMocks();
    const held = { ...check, id: 2001, check_number: '9998', employee_name: 'Quill Moonfield', source_payment_blocker: UNCONFIRMED };
    apiMocks.list.mockResolvedValue({ checks: [check, held], direct_deposit_items: [], meta: { ...meta, total: 2 } });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} />);

    expect(await screen.findByText("Not included: #9998 Quill Moonfield (Waiting on this payroll's time review. See the note at the top.).")).toBeTruthy();
    const issued = screen.getAllByText('Record issued', { selector: 'button' }).filter((button) => (button as HTMLButtonElement).disabled);
    expect(issued.length).toBeGreaterThan(0);
    expect(issued.every((button) => button.getAttribute('title') === "Waiting on this payroll's time review. See the note at the top.")).toBe(true);
  });

  const MISSING_SEAL = "This payroll was paid from time clock hours, but its saved time record is missing. Contact support with this pay run's pay date. Admins can't clear this one.";
  const ROW_NOTE = "Waiting on this payroll's time review. See the note at the top.";

  it('uses the short line for a missing time record, by its code', async () => {
    vi.clearAllMocks();
    const held = { ...check, id: 2003, check_number: '9996', employee_name: 'Juniper Tidewell', source_payment_blocker: MISSING_SEAL, source_payment_hold_code: 'payroll_source_missing_seal' };
    apiMocks.list.mockResolvedValue({ checks: [check, held], direct_deposit_items: [], meta: { ...meta, total: 2 } });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} />);

    expect(await screen.findByText(`Not included: #9996 Juniper Tidewell (${ROW_NOTE}).`)).toBeTruthy();
    expect(screen.queryByText(new RegExp(MISSING_SEAL.slice(0, 40)))).toBeNull();
  });

  it('prefers the code: a null code keeps the server words, even when they match', async () => {
    vi.clearAllMocks();
    const held = { ...check, id: 2004, check_number: '9995', employee_name: 'Quill Moonfield', source_payment_blocker: UNCONFIRMED, source_payment_hold_code: null };
    apiMocks.list.mockResolvedValue({ checks: [check, held], direct_deposit_items: [], meta: { ...meta, total: 2 } });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} />);

    expect(await screen.findByText(`Not included: #9995 Quill Moonfield (${UNCONFIRMED}).`)).toBeTruthy();
  });

  it('puts the short line on a held direct deposit’s bank payment button', async () => {
    vi.clearAllMocks();
    const deposit = { id: 45, employee_id: 4, employee_name: 'Zephyr Ashgrove', net_pay: 900, payment_confirmation: null,
      source_payment_blocker: UNCONFIRMED, source_payment_hold_code: 'payroll_source_unconfirmed' };
    apiMocks.list.mockResolvedValue({ checks: [], direct_deposit_items: [deposit], earnings_statement_items: [{ ...depositStatement, id: 45, employee_id: 4, employee_name: 'Zephyr Ashgrove' }], meta });
    render(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} /></FeedbackProvider>);

    const button = await screen.findByRole('button', { name: 'Confirm bank payment' }) as HTMLButtonElement;
    expect(button.disabled).toBe(true);
    expect(button.getAttribute('title')).toBe(ROW_NOTE);
  });

  it('keeps the server words on the bank payment button for today’s holds', async () => {
    vi.clearAllMocks();
    const deposit = { id: 46, employee_id: 5, employee_name: 'Orla Fernwood', net_pay: 700, payment_confirmation: null,
      source_payment_blocker: UNSEALED, source_payment_hold_code: 'payroll_source_unsealed' };
    apiMocks.list.mockResolvedValue({ checks: [], direct_deposit_items: [deposit], earnings_statement_items: [{ ...depositStatement, id: 46, employee_id: 5, employee_name: 'Orla Fernwood' }], meta });
    render(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} /></FeedbackProvider>);

    const button = await screen.findByRole('button', { name: 'Confirm bank payment' });
    expect(button.getAttribute('title')).toBe(UNSEALED);
  });

  it('keeps the server words for today’s holds', async () => {
    vi.clearAllMocks();
    const held = { ...check, id: 2002, check_number: '9997', employee_name: 'Zephyr Ashgrove', source_payment_blocker: UNSEALED, source_payment_hold_code: 'payroll_source_unsealed' };
    apiMocks.list.mockResolvedValue({ checks: [check, held], direct_deposit_items: [], meta: { ...meta, total: 2 } });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} />);

    expect(await screen.findByText(`Not included: #9997 Zephyr Ashgrove (${UNSEALED}).`)).toBeTruthy();
  });
});

describe('ChecksPanel when a batch is refused because a check changed', () => {
  afterEach(cleanup);

  it('keeps the dialog and what was typed, shows why, and reloads the list after it closes', async () => {
    vi.clearAllMocks();
    const message = 'A check changed since you opened this (its number, amount, payee or address, or it was reissued). Review and try again.';
    apiMocks.list.mockResolvedValue({ checks: [check, { ...check, id: 43, check_number: '8102', employee_name: 'Blake Example' }], direct_deposit_items: [], meta });
    apiMocks.markAllDelivered.mockRejectedValueOnce(Object.assign(new Error(message), { data: { error: message, code: 'check_changed' } }));
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} />);

    fireEvent.click(await screen.findByRole('button', { name: 'Record all as issued (2)' }));
    const dialog = await screen.findByRole('dialog', { name: 'Record 2 checks as issued' });
    await within(dialog).findByRole('list', { name: 'Checks to record' });
    fireEvent.change(within(dialog).getByRole('textbox', { name: 'Reference (optional)' }), { target: { value: 'Front desk log 9' } });
    fireEvent.click(within(dialog).getByRole('checkbox', { name: /I confirm these 2 checks/ }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Record 2 as issued' }));

    expect(await within(dialog).findByText(`Nothing was recorded. ${message}`)).toBeTruthy();
    expect((within(dialog).getByRole('textbox', { name: 'Reference (optional)' }) as HTMLInputElement).value).toBe('Front desk log 9');
    expect(apiMocks.list).toHaveBeenCalledOnce();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(apiMocks.list).toHaveBeenCalledTimes(2));
  });

  it('keeps the one-check dialog on a refusal, shows the new number, and reloads the list after it closes', async () => {
    vi.clearAllMocks();
    const message = 'A check changed since you opened this (its number, amount, payee or address, or it was reissued). Review and try again.';
    apiMocks.list.mockResolvedValue({ checks: [check], direct_deposit_items: [], meta });
    apiMocks.issueReview
      .mockResolvedValueOnce({ data: { checks: [{ payroll_item_id: 42, check_number: '8101', net_pay: '1.0', payee: 'Avery Example', payee_address: null, check_date: null, fingerprint: 'f-42' }] } })
      .mockResolvedValue({ data: { checks: [{ payroll_item_id: 42, check_number: '8102', net_pay: '1.0', payee: 'Avery Example', payee_address: null, check_date: null, fingerprint: 'f-42b' }] } });
    apiMocks.markDelivered.mockRejectedValueOnce(Object.assign(new Error(message), { data: { error: message, code: 'check_changed' } }));
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} />);

    fireEvent.click((await screen.findAllByRole('button', { name: 'Record issued' }))[0]);
    const dialog = screen.getByRole('dialog', { name: 'Record check issued' });
    await within(dialog).findByRole('list', { name: 'Checks to record' });
    fireEvent.click(within(dialog).getByRole('checkbox', { name: /I confirm this check was released/ }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Record issued' }));

    expect(await within(dialog).findByText('Check #8101 (Avery Example): its number is now #8102.')).toBeTruthy();
    expect(within(dialog).getByText(/^Check #8102 for Avery Example\./)).toBeTruthy();
    expect(apiMocks.list).toHaveBeenCalledOnce();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(apiMocks.list).toHaveBeenCalledTimes(2));
  });

  it.each([
    ['Record issued', 'Record check issued', 'Record issued'],
    ['Record all as issued (1)', 'Record 1 check as issued', 'Record 1 as issued'],
  ])('asks for the year confirmation again after a refusal, even when the reloaded check is the same (%s)', async (open, title, save) => {
    vi.clearAllMocks();
    apiMocks.list.mockResolvedValue({ checks: [check], direct_deposit_items: [], meta });
    const refusal = Object.assign(new Error('A check changed.'), { data: { error: 'A check changed.', code: 'check_changed' } });
    if (title === 'Record check issued') apiMocks.markDelivered.mockRejectedValueOnce(refusal);
    else apiMocks.markAllDelivered.mockRejectedValueOnce(refusal);
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2025-12-31' } as PayPeriod} />);

    fireEvent.click((await screen.findAllByRole('button', { name: open }))[0]);
    const dialog = screen.getByRole('dialog', { name: title });
    await within(dialog).findByRole('list', { name: 'Checks to record' });
    fireEvent.click(within(dialog).getByRole('checkbox', { name: /I confirm this check was released/ }));
    fireEvent.click(within(dialog).getByRole('checkbox', { name: 'Confirm the issue year' }));
    fireEvent.click(within(dialog).getByRole('button', { name: save }));

    expect(await within(dialog).findByText('Nothing was recorded. A check changed.')).toBeTruthy();
    expect((within(dialog).getByRole('checkbox', { name: /I confirm this check was released/ }) as HTMLInputElement).checked).toBe(false);
    expect((within(dialog).getByRole('checkbox', { name: 'Confirm the issue year' }) as HTMLInputElement).checked).toBe(false);
  });

  it('closes the batch dialog when the pay run changes, and forgets the refusal from the earlier run', async () => {
    vi.clearAllMocks();
    apiMocks.list.mockResolvedValue({ checks: [check], direct_deposit_items: [], meta });
    apiMocks.markAllDelivered.mockRejectedValueOnce(Object.assign(new Error('A check changed.'), { data: { error: 'A check changed.', code: 'check_changed' } }));
    const view = render(<ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} />);

    fireEvent.click(await screen.findByRole('button', { name: 'Record all as issued (1)' }));
    const dialog = screen.getByRole('dialog', { name: 'Record 1 check as issued' });
    await within(dialog).findByRole('list', { name: 'Checks to record' });
    fireEvent.click(within(dialog).getByRole('checkbox', { name: /I confirm this check was released/ }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Record 1 as issued' }));
    await within(dialog).findByText('Nothing was recorded. A check changed.');

    view.rerender(<ChecksPanel payPeriod={{ id: 9, status: 'committed', pay_date: '2026-10-22' } as PayPeriod} />);
    const open = await screen.findByRole('button', { name: 'Record all as issued (1)' });
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(apiMocks.list).toHaveBeenCalledTimes(2);

    // Closing this run's dialog reloads the list only after a refusal in this run.
    fireEvent.click(open);
    fireEvent.click(within(screen.getByRole('dialog', { name: 'Record 1 check as issued' })).getByRole('button', { name: 'Cancel' }));
    expect(apiMocks.list).toHaveBeenCalledTimes(2);
  });
});

const statementOnly = {
  id: 43, employee_id: 2, employee_name: 'Casey Zero', gross_pay: 197.67,
  total_deductions: 197.67, net_pay: 0, payment_delivery_method: 'paper_check', statement_only: true,
} satisfies EarningsStatementItem;
const depositStatement = {
  id: 44, employee_id: 3, employee_name: 'Drew Deposit', gross_pay: 600,
  total_deductions: 100, net_pay: 500, payment_delivery_method: 'direct_deposit', statement_only: false,
} satisfies EarningsStatementItem;
const paperStatement = {
  id: check.id, employee_id: check.employee_id, employee_name: check.employee_name,
  gross_pay: check.gross_pay, total_deductions: 240, net_pay: check.net_pay,
  payment_delivery_method: 'paper_check', statement_only: false,
} satisfies EarningsStatementItem;

const printWindow = () => ({ closed: false, close: vi.fn(), focus: vi.fn(), print: vi.fn(), location: { href: 'about:blank', replace: vi.fn() } }) as unknown as Window;

function renderStatements(statements = [paperStatement, depositStatement, statementOnly], extraProps = {}) {
  apiMocks.list.mockResolvedValue({ checks: statements.some((item) => item.id === check.id) ? [check] : [],
    direct_deposit_items: [], earnings_statement_items: statements, meta });
  return render(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} {...extraProps} /></FeedbackProvider>);
}

/** The phone cards and the wide table both render in jsdom, so a check's own menu is there twice. */
async function chooseFrom(menu: string, name: string | RegExp): Promise<void> {
  const [trigger] = await screen.findAllByRole('button', { name: menu });
  await waitFor(() => expect((trigger as HTMLButtonElement).disabled).toBe(false));
  fireEvent.click(trigger);
  fireEvent.click(await screen.findByRole('menuitem', { name }));
}
const STUBS_MENU = 'More pay stub actions';

/** A check's number field, opened with Edit when it still reads as text. */
async function numberField(name: string): Promise<HTMLInputElement> {
  await screen.findAllByText(name);
  const open = () => screen.queryAllByRole<HTMLInputElement>('textbox', { name: `Check number for ${name}` })[0];
  if (!open()) fireEvent.click(screen.getAllByRole('button', { name: new RegExp(`^Edit check number \\d+ for ${name}$`) })[0]);
  return open();
}

it('offers no pay stub actions when there are no pay stubs, and never says everyone is paid by check', async () => {
  apiMocks.list.mockResolvedValue({ checks: [], direct_deposit_items: [], earnings_statement_items: [], meta: { total: 0 } });
  render(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} /></FeedbackProvider>);
  expect(await screen.findByText('No pay stubs are needed for this payday: nobody was paid.')).toBeTruthy();
  expect(screen.queryByRole('button', { name: STUBS_MENU })).toBeNull();
  cleanup();
});

describe('ChecksPanel pay stubs', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    const BrowserURL = URL;
    vi.stubGlobal('URL', class extends BrowserURL {
      static createObjectURL = vi.fn(() => 'blob:statement-test');
      static revokeObjectURL = vi.fn();
    });
    apiMocks.batchPdf.mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'statements.pdf' });
    apiMocks.directDepositStubsPdf.mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'deposits.pdf' });
    vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
    vi.spyOn(window, 'open').mockReturnValue(printWindow());
  });
  afterEach(() => { cleanup(); vi.restoreAllMocks(); vi.unstubAllGlobals(); });

  it('keeps reviewer records and previews readable without payment mutation controls', async () => {
    companyContext.activeCompany = { id: 7, payroll_environment: 'migration_rehearsal', workspace_can_write: false } as CompanyListItem;
    apiMocks.checkPdf.mockResolvedValue(new Blob(['%PDF']));
    renderStatements();
    await screen.findByRole('listitem', { name: 'Pay stub for Avery Example' });
    expect(screen.queryByRole('button', { name: /Record issued|Reissue|Void|Confirm bank payment|Change payment method/ })).toBeNull();
    expect(screen.queryByRole('textbox', { name: 'Check number for Avery Example' })).toBeNull();
    expect(screen.queryByRole('button', { name: /Edit check number/ })).toBeNull();
    fireEvent.click(screen.getAllByRole('button', { name: /^More for check/ })[0]);
    expect((await screen.findAllByRole('menuitem')).map((item) => item.textContent)).toEqual(['Print stub']);
    fireEvent.keyDown(screen.getByRole('menu'), { key: 'Escape' });
    fireEvent.click(screen.getAllByRole('button', { name: 'Preview' })[0]);
    expect(await screen.findByText('Shared PDF preview')).toBeTruthy();
    expect(apiMocks.checkPdf).toHaveBeenCalledWith(42, undefined);
    expect(screen.getByRole('button', { name: STUBS_MENU })).toBeTruthy();
  });

  it('retains an issued-check draft after denied save and a capability refresh', async () => {
    companyContext.activeCompany = { id: 7, payroll_environment: 'migration_rehearsal', workspace_can_write: true } as CompanyListItem;
    apiMocks.markDelivered.mockRejectedValueOnce(new Error('Workspace access expired. No changes were saved.'));
    const rendered = renderStatements();
    fireEvent.click((await screen.findAllByRole('button', { name: 'Record issued' }))[0]);
    const dialog = screen.getByRole('dialog', { name: 'Record check issued' });
    fireEvent.change(within(dialog).getByRole('textbox', { name: 'Note (optional)' }), { target: { value: 'Keep the entered handoff draft' } });
    await within(dialog).findByRole('list', { name: 'Checks to record' });
    fireEvent.click(within(dialog).getByRole('checkbox', { name: /I confirm this check was released/ }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Record issued' }));
    await screen.findByText('Workspace access expired. No changes were saved.');
    companyContext.activeCompany = { ...companyContext.activeCompany, workspace_can_write: false, test_workspace_expired: true };
    rendered.rerender(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} /></FeedbackProvider>);
    const retained = screen.getByRole('dialog', { name: 'Record check issued' });
    expect((within(retained).getByRole('textbox', { name: 'Note (optional)' }) as HTMLInputElement).value).toBe('Keep the entered handoff draft');
    expect((within(retained).getByRole('button', { name: 'Record issued' }) as HTMLButtonElement).disabled).toBe(true);
    expect((within(retained).getByRole('button', { name: 'Cancel' }) as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(within(retained).getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByRole('dialog', { name: 'Record check issued' })).toBeNull();
    expect(apiMocks.markDelivered).toHaveBeenCalledOnce();
  });

  it.each([
    ['Record issued', 'Record check issued'],
    ['Record all as issued (1)', 'Record 1 check as issued'],
  ])('keeps a confirmation ticked the moment the review shows (%s)', async (open, title) => {
    // A review this slow to render makes React yield before running its effects, as on a busy machine.
    const row = { payroll_item_id: 42, check_number: '8101', net_pay: '960.0', payee_address: null, check_date: null, fingerprint: 'f-42', get payee() {
      const until = performance.now() + 20;
      while (performance.now() < until) { /* hold the thread */ }
      return 'Reviewed payee';
    } };
    apiMocks.issueReview.mockResolvedValue({ data: { checks: [row] } });
    renderStatements();
    fireEvent.click((await screen.findAllByRole('button', { name: open }))[0]);
    const dialog = screen.getByRole('dialog', { name: title });
    const box = within(dialog).getByRole('checkbox', { name: /I confirm this check was released/ }) as HTMLInputElement;
    // Typing first matters: until another update lands, React runs the review's effects right away.
    fireEvent.change(within(dialog).getByRole('textbox', { name: 'Note (optional)' }), { target: { value: 'Front desk' } });
    // Tick inside the wait: the box is enabled, but that render's effects haven't run yet.
    await waitFor(() => {
      expect(box.disabled).toBe(false);
      fireEvent.click(box);
    });
    await act(async () => {});
    expect(box.checked).toBe(true);
  });

  it('shows a statement-only employee once with amounts and no physical-payment actions', async () => {
    renderStatements();
    const statement = await screen.findByRole('listitem', { name: 'Pay stub for Casey Zero' });
    expect(within(statement).getByText(/Gross \$197.67 · Deductions \$197.67 · Net \$0.00/)).toBeTruthy();
    expect(within(statement).getByText(/No payment issued/)).toBeTruthy();
    expect(within(statement).queryByRole('button', { name: /Record issued|Reissue|Void/ })).toBeNull();
    expect(screen.getAllByText('Casey Zero')).toHaveLength(1);
    expect(screen.getByText('3 pay stubs · 1 direct deposit · 1 with no payment')).toBeTruthy();
    expect(screen.getByText('Pay stub only · no payment (1)')).toBeTruthy();
  });

  it('keeps all methods available as a secondary statement action', async () => {
    renderStatements();
    await chooseFrom(STUBS_MENU, 'Print every pay stub');
    await waitFor(() => expect(apiMocks.batchPdf).toHaveBeenCalledWith(8, undefined));
    expect(apiMocks.directDepositStubsPdf).not.toHaveBeenCalled();
  });

  it('says why each file is fetched: print, save or only a look', async () => {
    const purposes: unknown[] = [];
    apiMocks.batchPdf.mockImplementation(async () => { purposes.push(currentFilePurpose()); return { blob: new Blob(['%PDF']) }; });
    apiMocks.checkPdf.mockImplementation(async () => { purposes.push(currentFilePurpose()); return new Blob(['%PDF']); });
    renderStatements();
    const row = within(await screen.findByRole('listitem', { name: 'Pay stub for Drew Deposit' }));
    const press = async (button: HTMLElement) => {
      await waitFor(() => expect((button as HTMLButtonElement).disabled).toBe(false));
      fireEvent.click(button);
    };
    const actions = [
      () => chooseFrom(STUBS_MENU, 'Print every pay stub'),
      () => press(screen.getByRole('button', { name: 'Print stubs (no paper check)' })),
      () => chooseFrom(STUBS_MENU, 'Download stubs (no paper check)'),
      () => chooseFrom('More for Drew Deposit', 'Print stub'),
      () => chooseFrom('More for Drew Deposit', 'Download stub'),
      () => press(row.getByRole('button', { name: 'View stub' })),
      () => press(screen.getAllByRole('button', { name: 'Preview' })[0]),
    ];
    for (const [index, act] of actions.entries()) {
      await act();
      await waitFor(() => expect(purposes).toHaveLength(index + 1));
    }
    expect(purposes).toEqual(['print', 'print', 'save', 'print', 'save', 'view', 'view']);
  });

  it('asks for no file when the browser blocks the print window', async () => {
    vi.mocked(window.open).mockReturnValue(null);
    renderStatements();

    await chooseFrom(STUBS_MENU, 'Print every pay stub');

    expect(await screen.findByText(/Pop-up blocked/)).toBeTruthy();
    expect(apiMocks.batchPdf).not.toHaveBeenCalled();
  });

  it('closes the print window when the stubs can’t be made', async () => {
    const target = printWindow();
    vi.mocked(window.open).mockReturnValue(target);
    apiMocks.batchPdf.mockRejectedValue(new Error('Statement could not be generated. Try again.'));
    renderStatements();

    await chooseFrom(STUBS_MENU, 'Print every pay stub');

    expect(await screen.findByText('Statement could not be generated. Try again.')).toBeTruthy();
    expect(target.close).toHaveBeenCalledOnce();
  });

  it('defaults to non-check statements, including zero-net rows, for print and download', async () => {
    renderStatements();
    fireEvent.click(await screen.findByRole('button', { name: 'Print stubs (no paper check)' }));
    await waitFor(() => expect(apiMocks.batchPdf).toHaveBeenCalledWith(8, undefined, true));
    await chooseFrom(STUBS_MENU, 'Download stubs (no paper check)');
    await waitFor(() => expect(apiMocks.batchPdf).toHaveBeenCalledTimes(2));
    expect(apiMocks.batchPdf).toHaveBeenLastCalledWith(8, undefined, true);
  });

  it('disables the default action for a paper-check-only run and keeps all statements available', async () => {
    renderStatements([paperStatement]);
    expect((await screen.findByRole('button', { name: 'Print stubs (no paper check)' }) as HTMLButtonElement).disabled).toBe(true);
    await chooseFrom(STUBS_MENU, 'Print every pay stub');
    await waitFor(() => expect(apiMocks.batchPdf).toHaveBeenCalledWith(8, undefined));
  });

  it.each([0, -10])('enables non-check statements for paper-check net pay %s even without the statement-only flag', async netPay => {
    renderStatements([{ ...paperStatement, net_pay: netPay, statement_only: false }]);
    const print = await screen.findByRole('button', { name: 'Print stubs (no paper check)' });
    expect((print as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(print);
    await waitFor(() => expect(apiMocks.batchPdf).toHaveBeenCalledWith(8, undefined, true));
  });

  it('refreshes default eligibility after the run payment method changes in either direction', async () => {
    const view = renderStatements([paperStatement]);
    expect((await screen.findByRole('button', { name: 'Print stubs (no paper check)' }) as HTMLButtonElement).disabled).toBe(true);
    apiMocks.list.mockResolvedValue({ checks: [], direct_deposit_items: [], earnings_statement_items: [{ ...paperStatement, payment_delivery_method: 'direct_deposit' }], meta });
    view.rerender(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} refreshToken={1} /></FeedbackProvider>);
    await waitFor(() => expect((screen.getByRole('button', { name: 'Print stubs (no paper check)' }) as HTMLButtonElement).disabled).toBe(false));
    await chooseFrom(STUBS_MENU, 'Download stubs (no paper check)');
    await waitFor(() => expect(apiMocks.batchPdf).toHaveBeenCalledWith(8, undefined, true));
    apiMocks.list.mockResolvedValue({ checks: [check], direct_deposit_items: [], earnings_statement_items: [paperStatement], meta });
    view.rerender(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} refreshToken={2} /></FeedbackProvider>);
    await waitFor(() => expect((screen.getByRole('button', { name: 'Print stubs (no paper check)' }) as HTMLButtonElement).disabled).toBe(true));
  });

  it('keeps selections across searches and prints exactly the selected statement IDs', async () => {
    renderStatements();
    fireEvent.click(await screen.findByRole('checkbox', { name: 'Select pay stub for Casey Zero' }));
    fireEvent.change(screen.getByRole('textbox', { name: 'Search pay stubs' }), { target: { value: 'Deposit' } });
    fireEvent.click(screen.getByRole('checkbox', { name: 'Select all visible pay stubs' }));
    fireEvent.click(screen.getByRole('button', { name: 'Print 2 selected pay stubs' }));
    await waitFor(() => expect(apiMocks.batchPdf).toHaveBeenCalledWith(8, [43, 44]));
    fireEvent.click(screen.getByRole('button', { name: 'Clear selection (2)' }));
    expect(screen.getByRole('button', { name: 'Print stubs (no paper check)' })).toBeTruthy();
  });

  it('applies local statement search within the parent search results', async () => {
    renderStatements([paperStatement, depositStatement, { ...statementOnly, employee_name: 'Casey Example' }], { searchTerm: 'Example' });
    const section = await screen.findByRole('region', { name: 'Pay stubs' });
    await within(section).findByText('Casey Example');
    expect(within(section).getAllByRole('listitem')).toHaveLength(2);
    expect(within(section).queryByText('Drew Deposit')).toBeNull();

    fireEvent.change(within(section).getByRole('textbox', { name: 'Search pay stubs' }), { target: { value: 'CASEY' } });
    expect(within(section).getAllByRole('listitem')).toHaveLength(1);
    expect(within(section).getByText('Casey Example')).toBeTruthy();
    expect(within(section).queryByText('Avery Example')).toBeNull();

    fireEvent.change(within(section).getByRole('textbox', { name: 'Search pay stubs' }), { target: { value: '' } });
    expect(within(section).getAllByRole('listitem')).toHaveLength(2);
    expect(within(section).queryByText('Drew Deposit')).toBeNull();
  });

  it('works for a run containing only statement-only rows and can view or download one', async () => {
    renderStatements([statementOnly]);
    const statement = await screen.findByRole('listitem', { name: 'Pay stub for Casey Zero' });
    expect((screen.getByRole('button', { name: 'Print stubs (no paper check)' }) as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(within(statement).getByRole('button', { name: 'View stub' }));
    const preview = await screen.findByRole('dialog', { name: 'Pay stub — Casey Zero' });
    expect(within(preview).getByText('Shared PDF preview')).toBeTruthy();
    await waitFor(() => expect(apiMocks.batchPdf).toHaveBeenCalledTimes(1));
    expect(apiMocks.batchPdf).toHaveBeenNthCalledWith(1, 8, [43]);
    fireEvent.click(within(preview).getByRole('button', { name: 'Close PDF preview' }));
    expect(screen.queryByRole('dialog', { name: 'Pay stub — Casey Zero' })).toBeNull();
    await chooseFrom('More for Casey Zero', 'Download stub');
    await waitFor(() => expect(apiMocks.batchPdf).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(URL.revokeObjectURL).toHaveBeenCalledWith('blob:statement-test'));
  });

  it('offers only non-check and all statement actions, and refresh removes an obsolete selected row', async () => {
    const view = renderStatements();
    await screen.findByRole('button', { name: 'Print stubs (no paper check)' });
    expect(screen.queryByRole('button', { name: 'Print direct-deposit statements' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Download direct-deposit statements' })).toBeNull();
    fireEvent.click(screen.getByRole('checkbox', { name: 'Select pay stub for Casey Zero' }));
    apiMocks.list.mockResolvedValue({ checks: [check], direct_deposit_items: [], earnings_statement_items: [paperStatement], meta });
    view.rerender(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} refreshToken={1} /></FeedbackProvider>);
    // The refresh shows a loading line first, which has no Casey either; wait for the refreshed list itself.
    await waitFor(() => {
      expect(apiMocks.list).toHaveBeenCalledTimes(2);
      expect(screen.getByRole('listitem', { name: 'Pay stub for Avery Example' })).toBeTruthy();
    });
    expect(screen.queryByText('Casey Zero')).toBeNull();
    expect(screen.getByRole('button', { name: 'Print stubs (no paper check)' })).toBeTruthy();
  });

  it('ignores a stale list response after moving to another pay run', async () => {
    let resolveOld!: (value: unknown) => void;
    apiMocks.list.mockReturnValueOnce(new Promise((resolve) => { resolveOld = resolve; }));
    const view = render(<ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} />);
    apiMocks.list.mockResolvedValue({ checks: [], direct_deposit_items: [], earnings_statement_items: [statementOnly], meta });
    view.rerender(<ChecksPanel payPeriod={{ id: 9, status: 'committed' } as PayPeriod} />);
    await screen.findByText('Casey Zero');
    await act(async () => {
      resolveOld({ checks: [check], direct_deposit_items: [], earnings_statement_items: [paperStatement], meta });
    });
    expect(apiMocks.list).toHaveBeenCalledTimes(2);
    expect(screen.queryByText('Avery Example')).toBeNull();
    expect(screen.getByText('Casey Zero')).toBeTruthy();
  });

  it('explains an empty run, empty search, and failed statement generation', async () => {
    const view = renderStatements([]);
    await screen.findByText(/No pay stubs are needed/);
    expect((screen.getByRole('button', { name: 'Print stubs (no paper check)' }) as HTMLButtonElement).disabled).toBe(true);
    cleanup();
    renderStatements([statementOnly]);
    await screen.findByText('Casey Zero');
    fireEvent.change(screen.getByRole('textbox', { name: 'Search pay stubs' }), { target: { value: 'not found' } });
    expect(screen.getByText('No pay stubs match this search.')).toBeTruthy();
    apiMocks.batchPdf.mockRejectedValue(new Error('Statement could not be generated. Try again.'));
    await chooseFrom(STUBS_MENU, 'Download stubs (no paper check)');
    expect(await screen.findByRole('alert')).toHaveProperty('textContent', expect.stringContaining('Statement could not be generated'));
    view.unmount();
  });
  it('keeps bank confirmation alongside statement actions and refreshes its exact saved evidence', async () => {
    const deposit = { id: 44, employee_id: 3, employee_name: 'Drew Deposit', net_pay: 1272.03, payment_confirmation: null };
    const response = { checks: [], direct_deposit_items: [deposit], earnings_statement_items: [depositStatement], meta };
    apiMocks.list.mockResolvedValueOnce(response).mockResolvedValue({ ...response, direct_deposit_items: [{ ...deposit, payment_confirmation: { settled_on: '2026-10-07', bank_reference: 'QA-BANK-44', confirmed_at: '2026-10-07T00:00:00Z' } }] });
    apiMocks.confirmDirectDepositPayment.mockResolvedValue({});
    const onChecksChanged = vi.fn().mockResolvedValue(undefined);
    render(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} onChecksChanged={onChecksChanged} /></FeedbackProvider>);
    fireEvent.click(await screen.findByRole('button', { name: 'Confirm bank payment' }));
    const dialog = screen.getByRole('dialog', { name: 'Confirm bank payment' });
    expect(within(dialog).getByText(/Drew Deposit · \$1,272\.03 net\./)).toBeTruthy();
    expect((within(dialog).getByRole('button', { name: 'Confirm payment' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.change(within(dialog).getByLabelText('Bank settlement date'), { target: { value: '2026-10-07' } });
    fireEvent.change(within(dialog).getByLabelText('Bank confirmation or transaction reference'), { target: { value: 'QA-BANK-44' } });
    fireEvent.click(within(dialog).getByRole('checkbox'));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm payment' }));
    await waitFor(() => expect(apiMocks.confirmDirectDepositPayment).toHaveBeenCalledExactlyOnceWith(44, { settled_on: '2026-10-07', bank_reference: 'QA-BANK-44', note: undefined, attestation: true }));
    await screen.findByText('Bank paid Oct 7, 2026 · QA-BANK-44');
    expect(onChecksChanged).toHaveBeenCalledOnce();
    expect(screen.queryByRole('dialog', { name: 'Confirm bank payment' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Print stubs (no paper check)' })).toBeTruthy();
    expect(screen.getByText('Bank payment recorded for Drew Deposit.')).toBeTruthy();
  });

  it('closes bank confirmation when moving to another run', async () => {
    apiMocks.list.mockResolvedValue({ checks: [], direct_deposit_items: [{ id: 44, employee_id: 3, employee_name: 'Drew Deposit', net_pay: 500 }], earnings_statement_items: [depositStatement], meta });
    const view = render(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} /></FeedbackProvider>);
    fireEvent.click(await screen.findByRole('button', { name: 'Confirm bank payment' }));
    apiMocks.list.mockResolvedValue({ checks: [], direct_deposit_items: [], earnings_statement_items: [statementOnly], meta });
    view.rerender(<FeedbackProvider><ChecksPanel payPeriod={{ id: 9, status: 'committed' } as PayPeriod} /></FeedbackProvider>);
    await screen.findByText('Casey Zero');
    expect(screen.queryByRole('dialog', { name: 'Confirm bank payment' })).toBeNull();
    expect(apiMocks.confirmDirectDepositPayment).not.toHaveBeenCalled();
  });

});


describe('ChecksPanel paper status scope', () => {
  const noPaperMeta = { ...meta, total: 0, unprinted: 0, prepared: 0, printed: 0, delivered: 0, voided: 0 };
  const bankConfirmation = { settled_on: '2026-11-22', bank_reference: 'SYNTHETIC-P01-BANK-20261122-4H', confirmed_at: '2026-11-22T07:02:00Z' };
  const deposit = { id: depositStatement.id, employee_id: depositStatement.employee_id, employee_name: depositStatement.employee_name, net_pay: depositStatement.net_pay };
  const countLabel = (count: number, label: string) => (_: string, element: Element | null) =>
    Boolean(element?.tagName === 'SPAN' && element.textContent === `${count} ${label}`);

  beforeEach(() => { apiMocks.list.mockReset(); });
  afterEach(cleanup);

  it.each([false, true])('omits paper status pills for DD-only payroll, confirmed=%s', async (confirmed) => {
    apiMocks.list.mockResolvedValue({ checks: [], direct_deposit_items: [{ ...deposit, payment_confirmation: confirmed ? bankConfirmation : null }], earnings_statement_items: [depositStatement], meta: { ...noPaperMeta, direct_deposit_count: 1 } });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} />);
    await screen.findByText(depositStatement.employee_name);
    expect(screen.queryByRole('group', { name: 'Paper check status' })).toBeNull();
    expect(screen.queryByText(countLabel(0, 'issued'))).toBeNull();
    expect(screen.queryByText(countLabel(0, 'not printed yet'))).toBeNull();
    expect(screen.getByText(countLabel(0, 'paper checks'))).toBeTruthy();
    expect(screen.getByText(countLabel(1, 'direct-deposit stubs'))).toBeTruthy();
    if (confirmed) {
      expect(screen.getByText(`Bank paid Nov 22, 2026 · ${bankConfirmation.bank_reference}`)).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Confirm bank payment' })).toBeNull();
    } else {
      expect(screen.getByRole('button', { name: 'Confirm bank payment' })).toBeTruthy();
    }
  });

  it('scopes issued counts to the paper item in a mixed confirmed-bank run', async () => {
    const delivered = { ...check, check_status: 'delivered' as const };
    apiMocks.list.mockResolvedValue({ checks: [delivered], direct_deposit_items: [{ ...deposit, payment_confirmation: bankConfirmation }], earnings_statement_items: [paperStatement, depositStatement], meta: { ...meta, prepared: 0, delivered: 1, direct_deposit_count: 1 } });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} />);
    await screen.findByText(depositStatement.employee_name);
    const group = screen.getByRole('group', { name: 'Paper check status' });
    expect(within(group).getByText('Paper check status')).toBeTruthy();
    expect(within(group).getByText(countLabel(1, 'issued'))).toBeTruthy();
    expect(screen.getByText(`Bank paid Nov 22, 2026 · ${bankConfirmation.bank_reference}`)).toBeTruthy();
    expect(within(group).queryByText(/Bank paid/)).toBeNull();
  });

  it('preserves every supplied paper status count including voided history', async () => {
    const statuses = ['unprinted', 'prepared', 'printed', 'delivered', 'voided'] as const;
    const paperChecks = statuses.map((status, index) => ({ ...check, id: 42 + index, employee_name: `Paper Employee ${index}`, check_number: String(8101 + index), check_status: status, voided: status === 'voided' }));
    apiMocks.list.mockResolvedValue({ checks: paperChecks, direct_deposit_items: [], earnings_statement_items: [], meta: { ...meta, total: 5, unprinted: 1, prepared: 1, printed: 1, delivered: 1, voided: 1 } });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} />);
    await screen.findByText(countLabel(5, 'paper checks'));
    const group = screen.getByRole('group', { name: 'Paper check status' });
    for (const label of ['not printed yet', 'saved for printing', 'printed', 'issued', 'voided']) {
      expect(within(group).getByText(countLabel(1, label))).toBeTruthy();
    }
  });

  it('omits irrelevant paper status pills for an empty run', async () => {
    apiMocks.list.mockResolvedValue({ checks: [], direct_deposit_items: [], earnings_statement_items: [], meta: noPaperMeta });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} />);
    await screen.findByText(countLabel(0, 'paper checks'));
    expect(screen.queryByRole('group', { name: 'Paper check status' })).toBeNull();
    expect(screen.queryByText(countLabel(0, 'issued'))).toBeNull();
  });
});

const pendingCancellation = { status: 'pending' as const, pending_count: 2, acknowledged_count: 1,
  oldest_pending_at: '2026-10-08T01:00:00Z', errors: [], hours_reserved: true };

function renderCancellationStatement(state: PaymentCancellationSync = pendingCancellation, confirmed = false) {
  const item = { ...depositStatement, payment_cancellation_sync: state };
  apiMocks.list.mockResolvedValue({ checks: [], earnings_statement_items: [item],
    direct_deposit_items: [{ ...item, payment_confirmation: confirmed ? { settled_on: '2026-10-08', bank_reference: 'Bank completed 42', confirmed_at: '2026-10-08T04:00:00Z' } : null }],
    meta: { ...meta, total: 0, prepared: 0, direct_deposit_count: 1 } });
  return render(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, company_id: 7, status: 'committed' } as PayPeriod}
    timeTrackingReviewHref="/companies/7/pay-runs/8/work?return_to=%2Fcompanies%2F7%2Fpay-runs%2F8%2Fchecks#time-tracking-sync" /></FeedbackProvider>);
}

describe('ChecksPanel cancellation sync evidence', () => {
  beforeEach(() => vi.clearAllMocks());
  afterEach(cleanup);

  it('shows pending reservation coverage without disabling truthful bank confirmation', async () => {
    renderCancellationStatement();
    expect(await screen.findByText('Check cancellation pending time tracking confirmation')).toBeTruthy();
    expect(screen.getByText(/2 cancellation records awaiting confirmation/)).toBeTruthy();
    expect(screen.getByText(/payroll hours remain reserved in time tracking/)).toBeTruthy();
    const link = screen.getByRole('link', { name: 'Review time tracking sync' });
    expect(link.getAttribute('href')).toBe('/companies/7/pay-runs/8/work?return_to=%2Fcompanies%2F7%2Fpay-runs%2F8%2Fchecks#time-tracking-sync');
    const confirm = screen.getByRole('button', { name: 'Confirm bank payment' }) as HTMLButtonElement;
    expect(confirm.disabled).toBe(false);
    fireEvent.click(confirm);
    expect(await screen.findByRole('dialog', { name: 'Confirm bank payment' })).toBeTruthy();
    expect(apiMocks.confirmDirectDepositPayment).not.toHaveBeenCalled();
  });

  it('keeps actual completed bank evidence visible while source cancellation still waits', async () => {
    renderCancellationStatement(pendingCancellation, true);
    expect(await screen.findByText(/Bank paid Oct 8, 2026 · Bank completed 42/)).toBeTruthy();
    expect(screen.getByText('Check cancellation pending time tracking confirmation')).toBeTruthy();
    expect(screen.getByText(/separate from any recorded bank payment/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Confirm bank payment' })).toBeNull();
  });

  it('distinguishes a failed cancellation from bank evidence and provides review guidance', async () => {
    renderCancellationStatement({ ...pendingCancellation, status: 'error', errors: ['The connected source could not confirm this cancellation.'] }, true);
    expect(await screen.findByText('Check cancellation sync needs attention')).toBeTruthy();
    expect(screen.getByText('The connected source could not confirm this cancellation.')).toBeTruthy();
    expect(screen.getByText(/Bank paid Oct 8, 2026/)).toBeTruthy();
  });

  it('clears waiting guidance only after the API reports acknowledgement', async () => {
    const view = renderCancellationStatement();
    await screen.findByText('Check cancellation pending time tracking confirmation');
    apiMocks.list.mockResolvedValue({ checks: [], earnings_statement_items: [{ ...depositStatement,
      payment_cancellation_sync: { ...pendingCancellation, status: 'acknowledged', pending_count: 0, oldest_pending_at: null, hours_reserved: false } }],
      direct_deposit_items: [], meta: { ...meta, total: 0, direct_deposit_count: 1 } });
    view.rerender(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, company_id: 7, status: 'committed' } as PayPeriod} refreshToken={1} /></FeedbackProvider>);
    expect(await screen.findByText('Check cancellation confirmed by time tracking')).toBeTruthy();
    expect(screen.queryByText(/payroll hours remain reserved/)).toBeNull();
    expect(screen.queryByRole('link', { name: 'Review time tracking sync' })).toBeNull();
  });

  it('does not invent a sync label for an ordinary no-source payment', async () => {
    renderStatements([depositStatement]);
    await screen.findByText('Drew Deposit');
    expect(screen.queryByText(/Check cancellation/)).toBeNull();
  });

  it('shows the same cancellation status in paper card and table without copying it to another item', async () => {
    apiMocks.list.mockResolvedValue({ checks: [{ ...check, payment_cancellation_sync: pendingCancellation },
      { ...check, id: 99, employee_id: 99, employee_name: 'Other Employee', check_number: '8199' }],
      direct_deposit_items: [], earnings_statement_items: [], meta: { ...meta, total: 2 } });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} />);
    const notices = await screen.findAllByText('Check cancellation pending time tracking confirmation');
    expect(notices).toHaveLength(2);
    const otherRow = screen.getAllByRole('row').find(row => within(row).queryByText('Other Employee'))!;
    expect(within(otherRow).queryByText(/Check cancellation/)).toBeNull();
  });
});


describe('individual check preview', () => {
  beforeEach(() => { vi.clearAllMocks(); apiMocks.checkPdf.mockReset(); });
  afterEach(cleanup);

  it('opens the original PDF with matching filename and stub actions without issuing a payment', async () => {
    const blob = new Blob(['original-check'], { type: 'application/pdf' });
    apiMocks.checkPdf.mockResolvedValue(blob);
    renderStatements([paperStatement]);
    fireEvent.click((await screen.findAllByRole('button', { name: 'Preview' }))[0]);
    const dialog = await screen.findByRole('dialog', { name: 'Check #8101 — Avery Example' });
    expect(previewMocks.show).toHaveBeenLastCalledWith(expect.objectContaining({ blob, filename: 'check_8101.pdf' }));
    expect(within(dialog).getByRole('button', { name: 'Print stub' })).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Download stub' })).toBeTruthy();
    expect(apiMocks.markDelivered).not.toHaveBeenCalled();
    expect(apiMocks.confirmDirectDepositPayment).not.toHaveBeenCalled();
    fireEvent.click(within(dialog).getByRole('button', { name: 'Close PDF preview' }));
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it('ignores a previous period response arriving after navigation', async () => {
    let resolve!: (blob: Blob) => void;
    apiMocks.checkPdf.mockReturnValue(new Promise<Blob>((done) => { resolve = done; }));
    const view = renderStatements([paperStatement]);
    fireEvent.click((await screen.findAllByRole('button', { name: 'Preview' }))[0]);
    apiMocks.list.mockResolvedValue({ checks: [], direct_deposit_items: [], earnings_statement_items: [], meta });
    view.rerender(<FeedbackProvider><ChecksPanel payPeriod={{ id: 9, status: 'committed' } as PayPeriod} /></FeedbackProvider>);
    await act(async () => { resolve(new Blob(['old-period'])); });
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(previewMocks.show).not.toHaveBeenCalled();
  });

  it('keeps the most recently requested check when an older request finishes later', async () => {
    let resolveFirst!: (blob: Blob) => void;
    const latest = new Blob(['latest-check']);
    apiMocks.checkPdf.mockReturnValueOnce(new Promise<Blob>((done) => { resolveFirst = done; })).mockResolvedValueOnce(latest);
    apiMocks.list.mockResolvedValue({ checks: [check, { ...check, id: 43, check_number: '8102', employee_name: 'Second Employee' }], direct_deposit_items: [], earnings_statement_items: [], meta });
    render(<FeedbackProvider><ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} /></FeedbackProvider>);
    const buttons = await screen.findAllByRole('button', { name: 'Preview' });
    fireEvent.click(buttons[0]);
    fireEvent.click(buttons[1]);
    await screen.findByRole('dialog', { name: 'Check #8102 — Second Employee' });
    await act(async () => { resolveFirst(new Blob(['earlier-check'])); });
    expect(previewMocks.show).toHaveBeenLastCalledWith(expect.objectContaining({ blob: latest, filename: 'check_8102.pdf' }));
    expect(screen.queryByRole('dialog', { name: 'Check #8101 — Avery Example' })).toBeNull();
  });
});

it('does not promise payment or official statement actions on a valid approved workspace baseline', () => {
  companyContext.activeCompany = { test_workspace: true, workspace_can_write: false } as unknown as CompanyListItem;
  render(<ChecksPanel payPeriod={{ id: 8, company_id: 7, status: 'approved', parallel_run: true, test_workspace_role: 'baseline' } as PayPeriod} />);
  expect(screen.getByText(/Practice clients have no real checks or pay stubs/)).toBeTruthy();
  expect(screen.queryByRole('button', { name: /Print|Download|View stub|Issue|Record/i })).toBeNull();
});

describe('retired check obligations', () => {
  afterEach(cleanup);
  it('explains wages remain owed and offers reissue and a distinct reversal', async () => {
    apiMocks.list.mockResolvedValue({ checks: [{ ...check, voided: true, payroll_included: true, check_status: 'voided' }], direct_deposit_items: [], meta });
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} />);
    expect((await screen.findAllByText(/Check voided — wages still owed, reissue or reverse/)).length).toBeGreaterThan(0);
    expect(screen.getAllByRole('button', { name: 'Reissue' }).length).toBeGreaterThan(0);
    await chooseFrom('More for check #8101 for Avery Example', 'Reverse paycheck');
    expect(screen.getByRole('dialog')).toBeTruthy();
  });
});


describe('explicit paycheck reversal', () => {
  afterEach(cleanup);
  it('keeps the accounting reason visible after a rejected reversal', async () => {
    apiMocks.list.mockReset().mockResolvedValue({ checks: [{ ...check, voided: true, payroll_included: true, check_status: 'voided' }], direct_deposit_items: [], meta });
    apiMocks.reversePaycheck.mockReset().mockRejectedValue(new Error('Review issued payment evidence first'));
    render(<ChecksPanel payPeriod={{ id: 8, status: 'committed' } as PayPeriod} />);
    await chooseFrom('More for check #8101 for Avery Example', 'Reverse paycheck');
    const dialog = screen.getByRole('dialog');
    fireEvent.change(within(dialog).getByRole('textbox'), { target: { value: 'Erroneous duplicate earned wages' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Reverse paycheck' }));
    await waitFor(() => expect(apiMocks.reversePaycheck).toHaveBeenCalledWith(42, 'Erroneous duplicate earned wages', check.check_number));
    expect((await within(dialog).findByText('Review issued payment evidence first')).textContent).toContain('issued payment evidence');
    expect((within(dialog).getByRole('textbox') as HTMLTextAreaElement).value).toBe('Erroneous duplicate earned wages');
    expect(within(dialog).getByRole('button', { name: 'Cancel' })).toBeTruthy();
  });
});

describe('ChecksPanel next check number confirmation', () => {
  afterEach(cleanup);
  const askFirst = () => Object.assign(new Error('Next check number will change from 8102 to 9001. Confirm to save these check numbers.'), {
    status: 409,
    data: { code: 'next_check_number_advance_confirmation_required', current_next_check_number: 8102, proposed_next_check_number: 9001 },
  });
  const panel = (props: Partial<import('react').ComponentProps<typeof ChecksPanel>> = {}) => (
    <ChecksPanel payPeriod={{ id: 8, company_id: 1, status: 'committed', pay_date: '2026-10-08' } as PayPeriod} {...props} />
  );

  async function askAboutNumber(view: ReturnType<typeof render>) {
    const field = await numberField('Avery Example');
    fireEvent.change(field, { target: { value: '9000' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
    return view;
  }

  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.list.mockResolvedValue({ checks: [check], direct_deposit_items: [], meta });
  });

  it('drops the question when the payroll search changes', async () => {
    apiMocks.updateCheckNumbers.mockRejectedValue(askFirst());
    const view = await askAboutNumber(render(panel()));
    expect(await screen.findByText('Next check number will change from 8102 to 9001.')).toBeTruthy();

    view.rerender(panel({ searchTerm: 'Avery' }));
    expect(screen.queryByText(/Next check number will change/)).toBeNull();
    expect(screen.queryByRole('button', { name: 'Confirm and save check numbers' })).toBeNull();
  });

  it('says plainly that someone else moved the next check number, without asking again', async () => {
    const message = "This client's next check number changed to 9500 before you confirmed. Your check numbers were not saved—review the updated list and save again.";
    apiMocks.updateCheckNumbers.mockRejectedValueOnce(askFirst()).mockRejectedValueOnce(Object.assign(new Error(message), {
      status: 409, data: { code: 'next_check_number_changed', error: message, current_next_check_number: 9500, proposed_next_check_number: null },
    }));
    await askAboutNumber(render(panel()));
    fireEvent.click(await screen.findByRole('button', { name: 'Confirm and save check numbers' }));

    expect(await screen.findByText(message)).toBeTruthy();
    expect(screen.queryByText(/Next check number will change/)).toBeNull();
    expect(screen.queryByText(/9001/)).toBeNull();
    expect(apiMocks.updateCheckNumbers).toHaveBeenLastCalledWith(8, [{ source_type: 'payroll_item', source_id: 42, check_number: '9000' }],
      'Saved from the pay period Checks worksheet',
      { confirm_next_check_number_advance: true, expected_next_check_number: 8102, confirmed_next_check_number: 9001 });
  });

  it('names the record that already uses a refused number and links to it', async () => {
    apiMocks.updateCheckNumbers.mockRejectedValueOnce(Object.assign(new Error('used'), { status: 422, data: {
      code: 'check_number_conflict', error: 'Check number 9000 is already used by the GRT check for November 2026 (#09000). Use a different number.',
      conflict: { number: '9000', kind: 'payment', live: true, description: 'the GRT check for November 2026 (#09000)',
        message: 'Check number 9000 is already used by the GRT check for November 2026 (#09000). Use a different number.',
        link: { path: '/checks-payments?payment=78', label: 'Open that check' } } } }));
    await askAboutNumber(render(<MemoryRouter>{panel()}</MemoryRouter>));

    expect(await screen.findByText(/already used by the GRT check for November 2026/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open that check' }).getAttribute('href')).toBe('/checks-payments?payment=78');
  });

  it('shows no record link for an ordinary refusal', async () => {
    apiMocks.updateCheckNumbers.mockRejectedValueOnce(new Error('Could not save check numbers.'));
    await askAboutNumber(render(<MemoryRouter>{panel()}</MemoryRouter>));

    expect(await screen.findByText('Could not save check numbers.')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Open that check' })).toBeNull();
  });

  it('ignores an answer that arrives after the panel moved to another pay run', async () => {
    let answer!: (value: unknown) => void;
    apiMocks.updateCheckNumbers.mockImplementation(() => new Promise((_resolve, reject) => { answer = () => reject(new Error('Check number 9000 is already used by another payroll check')); }));
    const view = await askAboutNumber(render(panel()));
    await waitFor(() => expect(apiMocks.updateCheckNumbers).toHaveBeenCalledOnce());

    apiMocks.list.mockResolvedValue({ checks: [{ ...check, id: 77, pay_period_id: 9, employee_name: 'Other Run Payee', check_number: '7001' }], direct_deposit_items: [], meta });
    view.rerender(panel({ payPeriod: { id: 9, company_id: 1, status: 'committed', pay_date: '2026-10-22' } as PayPeriod }));
    expect((await screen.findAllByText('Other Run Payee'))[0]).toBeTruthy();

    await act(async () => { answer(undefined); });
    expect(screen.queryByText(/already used by another payroll check/)).toBeNull();
    expect(screen.queryByText('Saving…')).toBeNull();
  });

  it('asks with Cancel focused, Tab goes on to Confirm, and Cancel returns focus to Save', async () => {
    const user = userEvent.setup();
    apiMocks.updateCheckNumbers.mockRejectedValue(askFirst());
    await askAboutNumber(render(panel()));

    const cancel = await screen.findByRole('button', { name: 'Cancel — review numbers' });
    await waitFor(() => expect(document.activeElement).toBe(cancel));
    await user.tab();
    expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Confirm and save check numbers' }));
    await user.tab({ shift: true });
    await user.keyboard('{Enter}');
    expect(screen.queryByText(/Next check number will change/)).toBeNull();
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Save check numbers' })));
  });

  it('does not open the question when its answer arrives after the payroll search changed', async () => {
    let answer!: () => void;
    apiMocks.updateCheckNumbers.mockImplementation(() => new Promise((_resolve, reject) => { answer = () => reject(askFirst()); }));
    const view = await askAboutNumber(render(panel()));
    await waitFor(() => expect(apiMocks.updateCheckNumbers).toHaveBeenCalledOnce());

    view.rerender(panel({ searchTerm: 'nobody here' }));
    await act(async () => { answer(); });
    expect(screen.queryByText(/Next check number will change/)).toBeNull();
    expect(screen.queryByRole('button', { name: 'Confirm and save check numbers' })).toBeNull();
    expect(screen.queryByText('Saving…')).toBeNull();
  });

  describe('when the panel moves between pay runs while a save is in flight', () => {
    const runA = { id: 8, company_id: 1, status: 'committed', pay_date: '2026-10-08' } as PayPeriod;
    const runB = { id: 9, company_id: 1, status: 'committed', pay_date: '2026-10-22' } as PayPeriod;
    const checkB = { ...check, id: 77, pay_period_id: 9, employee_name: 'Bea Other', check_number: '7001' };
    const fieldFor = (name: string) => numberField(name);

    it('keeps a number typed after coming back (A → B → A) when the first visit\'s save finishes late', async () => {
      let finishSave!: () => void;
      apiMocks.list.mockImplementation(async (id: number) => ({ checks: [id === 9 ? checkB : check], direct_deposit_items: [], meta }));
      apiMocks.updateCheckNumbers.mockImplementationOnce(() => new Promise<void>((resolve) => { finishSave = resolve; }));
      const onA = vi.fn();
      const view = render(panel({ payPeriod: runA, onChecksChanged: onA }));
      fireEvent.change(await fieldFor('Avery Example'), { target: { value: '9000' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await waitFor(() => expect(apiMocks.updateCheckNumbers).toHaveBeenCalledOnce());

      view.rerender(panel({ payPeriod: runB, onChecksChanged: onA }));
      expect(await fieldFor('Bea Other')).toBeTruthy();
      view.rerender(panel({ payPeriod: runA, onChecksChanged: onA }));
      const field = await fieldFor('Avery Example');
      await waitFor(() => expect(field.disabled).toBe(false));
      fireEvent.change(field, { target: { value: '9444' } });

      const listCalls = apiMocks.list.mock.calls.length;
      await act(async () => { finishSave(); });
      expect((await fieldFor('Avery Example')).value).toBe('9444');
      expect(apiMocks.list.mock.calls.length).toBe(listCalls);
      expect(onA).not.toHaveBeenCalled();
    });

    it("ignores the first run's late refresh: B's pending save stays pending and A's callback is not called", async () => {
      let finishRefreshA!: () => void;
      let listCallsForA = 0;
      apiMocks.list.mockImplementation((id: number) => {
        if (id === 9) return Promise.resolve({ checks: [checkB], direct_deposit_items: [], meta });
        listCallsForA += 1;
        if (listCallsForA === 1) return Promise.resolve({ checks: [check], direct_deposit_items: [], meta });
        return new Promise((resolve) => { finishRefreshA = () => resolve({ checks: [{ ...check, check_number: '9000' }], direct_deposit_items: [], meta }); });
      });
      apiMocks.updateCheckNumbers
        .mockResolvedValueOnce({ updated_count: 1 })
        .mockImplementationOnce(() => new Promise(() => {}));
      const onA = vi.fn();
      const onB = vi.fn();
      const view = render(panel({ payPeriod: runA, onChecksChanged: onA }));
      fireEvent.change(await fieldFor('Avery Example'), { target: { value: '9000' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await waitFor(() => expect(listCallsForA).toBe(2));

      view.rerender(panel({ payPeriod: runB, onChecksChanged: onB }));
      const fieldB = await fieldFor('Bea Other');
      await waitFor(() => expect(fieldB.disabled).toBe(false));
      fireEvent.change(fieldB, { target: { value: '7002' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await waitFor(() => expect(apiMocks.updateCheckNumbers).toHaveBeenCalledTimes(2));
      expect((await fieldFor('Bea Other')).disabled).toBe(true);

      await act(async () => { finishRefreshA(); });
      expect((await fieldFor('Bea Other')).disabled).toBe(true);
      expect(screen.getByText('Saving…')).toBeTruthy();
      expect(onA).not.toHaveBeenCalled();
      expect(onB).not.toHaveBeenCalled();
    });

    it('clears a check-number refusal when switching to another pay run', async () => {
      const refusal = 'Check number 9000 is already used by another payroll check';
      apiMocks.list.mockImplementation(async (id: number) => ({ checks: [id === 9 ? checkB : check], direct_deposit_items: [], meta }));
      apiMocks.updateCheckNumbers.mockRejectedValueOnce(new Error(refusal));
      const view = render(panel({ payPeriod: runA }));
      fireEvent.change(await fieldFor('Avery Example'), { target: { value: '9000' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
      expect(await screen.findByText(refusal)).toBeTruthy();

      view.rerender(panel({ payPeriod: runB }));
      expect(await fieldFor('Bea Other')).toBeTruthy();
      expect(screen.queryByText(refusal)).toBeNull();
    });
  });
});
