// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CheckRegister as CheckRegisterData } from '@/types';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { CheckRegister, issueLine } from './CheckRegister';
import { formatDate } from '@/lib/display-date';

const apiMocks = vi.hoisted(() => ({ get: vi.fn(), recordEvent: vi.fn(), exportCsv: vi.fn() }));

vi.mock('@/services/api', () => ({ checkRegisterApi: apiMocks }));

const register: CheckRegisterData = {
  from: '2026-01-01',
  to: '2026-09-14',
  rows: [
    {
      source_type: 'payroll_item',
      source_id: 22,
      pay_period_id: 8,
      check_number: '8200',
      previous_check_numbers: [],
      payee: 'Mo Shimizu',
      amount: '1425.75',
      register_date: '2026-08-20',
      status: 'issued',
      reconciliation_status: 'outstanding',
      issue_state: 'issued',
      issue_state_on: '2026-08-20',
      issued_on: '2026-08-20',
      issued_by: 'Payroll Admin',
      issuance_method: 'hand_delivery',
      issuance_reference: 'Reception log',
      latest_reconciliation_event: null,
    },
  ],
  summary: {
    count: 1,
    amount: '1425.75',
    reconciled_count: 0,
    outstanding_count: 1,
    action_required_count: 0,
    by_status: {
      unprepared: { count: 0, amount: '0.0' },
      prepared: { count: 0, amount: '0.0' },
      issued: { count: 1, amount: '1425.75' },
      cleared: { count: 0, amount: '0.0' },
      replacement_required: { count: 0, amount: '0.0' },
      voided: { count: 0, amount: '0.0' },
      not_reconcilable: { count: 0, amount: '0.0' },
    },
  },
};

describe('CheckRegister', () => {
  beforeEach(() => {
    apiMocks.get.mockReset().mockResolvedValue({ check_register: register });
    apiMocks.recordEvent.mockReset().mockResolvedValue({ event: {} });
    apiMocks.exportCsv.mockReset();
    vi.stubGlobal('crypto', { randomUUID: () => 'event-key-1' });
  });
  afterEach(() => {
    cleanup();
    vi.unstubAllGlobals();
  });

  it('makes issued-but-uncleared checks visible and records clearing evidence', async () => {
    const user = userEvent.setup();
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);

    expect(await screen.findByText('Mo Shimizu')).toBeTruthy();
    // A paycheck is Issued; the word is the page's one status vocabulary.
    expect(screen.getAllByText('Issued')).toHaveLength(1);
    expect(screen.getByText('$1,425.75 · Register date Aug 20, 2026')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Mark Cleared' }));
    fireEvent.change(screen.getByLabelText('Evidence reference'), { target: { value: 'August statement line 15' } });
    const saveButton = screen.getByRole('button', { name: 'Save Evidence' });
    await waitFor(() => expect((saveButton as HTMLButtonElement).disabled).toBe(false));
    await user.click(saveButton);

    await waitFor(() => expect(apiMocks.recordEvent).toHaveBeenCalledWith(expect.objectContaining({
      source_type: 'payroll_item',
      source_id: 22,
      event_type: 'cleared',
      evidence_type: 'bank_statement',
      evidence_reference: 'August statement line 15',
      idempotency_key: 'event-key-1',
    })));
  });

  it('asks the server for one page of the filtered register, newest first, and exports every matching row', async () => {
    const user = userEvent.setup();
    const other = { ...register.rows[0], source_type: 'non_employee_check' as const, source_id: 41, pay_period_id: null, check_number: '3145',
      payee: 'Treasurer of Guam', status: 'prepared' as const, issue_state: 'printed' as const, issue_state_on: '2026-12-10', issued_on: null, issued_by: null };
    apiMocks.get.mockResolvedValue({ check_register: { ...register, rows: [other, register.rows[0]],
      summary: { ...register.summary, count: 60 }, pagination: { page: 1, per_page: 25, total_count: 60, total_pages: 3, next_page: 2 } } });
    apiMocks.exportCsv.mockResolvedValue({ blob: new Blob(['x']), filename: 'register.csv' });
    vi.stubGlobal('URL', Object.assign(URL, { createObjectURL: () => 'blob:x', revokeObjectURL: () => undefined }));
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);

    expect(await screen.findByText(/60 checks from/)).toBeTruthy();
    expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ page: 1, per_page: 25 }));
    // A printed check that isn't issued yet reads Printed, and opens its payment.
    expect(screen.getByText('Printed')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Treasurer of Guam' }).getAttribute('href')).toBe('/checks-payments?tab=payments&payment=41');

    await user.click(screen.getByRole('button', { name: /Older/ }));
    await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ page: 2 })));

    await user.type(screen.getByRole('searchbox', { name: 'Search the register' }), '3145');
    await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ q: '3145', page: 1 })));
    await user.selectOptions(screen.getByRole('combobox', { name: 'Which checks' }), 'payroll_item');
    await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ source: 'payroll_item', q: '3145', page: 1 })));

    await user.click(screen.getByRole('button', { name: /Export CSV/ }));
    await waitFor(() => expect(apiMocks.exportCsv).toHaveBeenCalledTimes(1));
    const [exported] = apiMocks.exportCsv.mock.calls[0];
    expect(exported).toEqual(expect.objectContaining({ q: '3145', source: 'payroll_item' }));
    expect(exported).not.toHaveProperty('page');
  });

  it('keeps the latest search when an older search answers last', async () => {
    const user = userEvent.setup();
    const demoRow = (payee: string, number: string) => ({ ...register.rows[0], payee, check_number: number });
    let resolveOlder!: (value: { check_register: CheckRegisterData }) => void;
    apiMocks.get.mockImplementation(async ({ q }: { q?: string }) => {
      if (q === '314') return new Promise((resolve) => { resolveOlder = resolve; });
      if (q === '3145') return { check_register: { ...register, rows: [demoRow('Reef Repairs Demo', '3145')] } };
      return { check_register: register };
    });
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    await screen.findByText('$1,425.75 · Register date Aug 20, 2026');

    const search = screen.getByRole('searchbox', { name: 'Search the register' });
    await user.type(search, '314');
    await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ q: '314' })));
    await user.type(search, '5');
    expect(await screen.findByText('Reef Repairs Demo')).toBeTruthy();

    await act(async () => { resolveOlder({ check_register: { ...register, rows: [demoRow('Harbor Supply Demo', '3140')] } }); });
    expect(screen.queryByText('Harbor Supply Demo')).toBeNull();
    expect(screen.getByText('Reef Repairs Demo')).toBeTruthy();
  });

  it('goes back to the last page there is when a reconciliation empties the page shown', async () => {
    const user = userEvent.setup();
    let cleared = false;
    apiMocks.get.mockImplementation(async ({ page }: { page: number }) => {
      if (!cleared) {
        return { check_register: { ...register, summary: { ...register.summary, count: 26 },
          pagination: { page, per_page: 25, total_count: 26, total_pages: 2, next_page: page === 1 ? 2 : null } } };
      }
      return { check_register: { ...register, rows: page === 1 ? register.rows : [], summary: { ...register.summary, count: 25 },
        pagination: { page, per_page: 25, total_count: 25, total_pages: 1, next_page: null } } };
    });
    apiMocks.recordEvent.mockImplementation(async () => { cleared = true; return { event: {} }; });
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    await user.click(await screen.findByRole('button', { name: /Older/ }));
    await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ page: 2 })));

    await user.click(await screen.findByRole('button', { name: 'Mark Cleared' }));
    fireEvent.change(screen.getByLabelText('Evidence reference'), { target: { value: 'December statement line 4' } });
    const saveButton = screen.getByRole('button', { name: 'Save Evidence' });
    await waitFor(() => expect((saveButton as HTMLButtonElement).disabled).toBe(false));
    await user.click(saveButton);

    await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ page: 1 })));
    expect(await screen.findByText(/25 checks from/)).toBeTruthy();
  });

  it('names an other payment by its type, so a GRT check reads GRT, not Other payment', async () => {
    const grt = { ...register.rows[0], source_type: 'non_employee_check' as const, source_id: 61, pay_period_id: null, check_number: '1039',
      check_type: 'grt' as const, payee: 'Saltwind Tax Office (demo)', status: 'unprepared' as const, issue_state: 'planned' as const };
    const untyped = { ...grt, source_id: 62, check_number: '1040', check_type: undefined, payee: 'Older Row Demo' };
    apiMocks.get.mockResolvedValue({ check_register: { ...register, rows: [grt, untyped, register.rows[0]] } });
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    expect(await screen.findByText('Saltwind Tax Office (demo)')).toBeTruthy();
    expect(screen.getByText('GRT')).toBeTruthy();
    expect(screen.getByText('Paycheck')).toBeTruthy();
    // A row from a server without the type still says what it is.
    expect(screen.getAllByText('Other payment')).toHaveLength(1);
  });

  it('keeps a failed export apart from the list: its own message, and a retry that exports again', async () => {
    const user = userEvent.setup();
    apiMocks.exportCsv.mockRejectedValueOnce(new Error('Service unavailable')).mockResolvedValueOnce({ blob: new Blob(['x']), filename: 'register.csv' });
    const createObjectURL = vi.fn(() => 'blob:x');
    vi.stubGlobal('URL', Object.assign(URL, { createObjectURL, revokeObjectURL: () => undefined }));
    render(<MemoryRouter><FeedbackProvider><CheckRegister companyId={7} /></FeedbackProvider></MemoryRouter>);
    await screen.findByText('Mo Shimizu');
    const loads = apiMocks.get.mock.calls.length;

    await user.click(screen.getByRole('button', { name: /Export CSV/ }));
    expect(await screen.findByText(/The CSV export didn’t finish, so nothing was downloaded\. Service unavailable/)).toBeTruthy();
    // The list loaded fine and stays on screen; nothing says it didn't.
    expect(screen.queryByText(/The check register didn’t load/)).toBeNull();
    expect(screen.getByText('Mo Shimizu')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Try the export again' }));
    await waitFor(() => expect(apiMocks.exportCsv).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(createObjectURL).toHaveBeenCalledTimes(1));
    expect(screen.queryByText(/The CSV export didn’t finish/)).toBeNull();
    // Retrying the export never reloads the list.
    expect(apiMocks.get.mock.calls.length).toBe(loads);
  });

  it('drops an export that answers after the client changed or the register closed', async () => {
    const user = userEvent.setup();
    let answer!: (value: { blob: Blob; filename: string }) => void;
    apiMocks.exportCsv.mockImplementation(() => new Promise((resolve) => { answer = resolve; }));
    const createObjectURL = vi.fn(() => 'blob:x');
    vi.stubGlobal('URL', Object.assign(URL, { createObjectURL, revokeObjectURL: () => undefined }));
    const view = render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    await screen.findByText('Mo Shimizu');
    await user.click(screen.getByRole('button', { name: /Export CSV/ }));
    await waitFor(() => expect(apiMocks.exportCsv).toHaveBeenCalledTimes(1));
    view.rerender(<MemoryRouter><CheckRegister companyId={8} /></MemoryRouter>);
    await act(async () => { answer({ blob: new Blob(['x']), filename: 'register.csv' }); });
    expect(createObjectURL).not.toHaveBeenCalled();

    // Closed while the file was on its way.
    await screen.findByText('Mo Shimizu');
    await user.click(screen.getByRole('button', { name: /Export CSV/ }));
    await waitFor(() => expect(apiMocks.exportCsv).toHaveBeenCalledTimes(2));
    view.unmount();
    await act(async () => { answer({ blob: new Blob(['x']), filename: 'register.csv' }); });
    expect(createObjectURL).not.toHaveBeenCalled();
  });

  it('frees Export on a client switch mid-export, and never saves an export abandoned by switching away and back', async () => {
    const user = userEvent.setup();
    const answers: Array<(value: { blob: Blob; filename: string }) => void> = [];
    apiMocks.exportCsv.mockImplementation(() => new Promise((resolve) => { answers.push(resolve); }));
    const createObjectURL = vi.fn(() => 'blob:x');
    vi.stubGlobal('URL', Object.assign(URL, { createObjectURL, revokeObjectURL: () => undefined }));
    const view = render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    await screen.findByText('Mo Shimizu');
    await user.click(screen.getByRole('button', { name: /Export CSV/ }));
    await waitFor(() => expect(apiMocks.exportCsv).toHaveBeenCalledTimes(1));
    expect(screen.getByRole('button', { name: /Exporting/ })).toBeTruthy();

    // Client B: its Export isn't stuck behind client A's unfinished file.
    view.rerender(<MemoryRouter><CheckRegister companyId={8} /></MemoryRouter>);
    await waitFor(() => expect((screen.getByRole('button', { name: /Export CSV/ }) as HTMLButtonElement).disabled).toBe(false));

    // Back to client A: the file asked for before the switch is still not saved.
    view.rerender(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    await act(async () => { answers[0]({ blob: new Blob(['x']), filename: 'register.csv' }); });
    expect(createObjectURL).not.toHaveBeenCalled();

    // A new export for client A downloads.
    await user.click(screen.getByRole('button', { name: /Export CSV/ }));
    await waitFor(() => expect(apiMocks.exportCsv).toHaveBeenCalledTimes(2));
    await act(async () => { answers[1]({ blob: new Blob(['x']), filename: 'register.csv' }); });
    expect(createObjectURL).toHaveBeenCalledTimes(1);
  });

  it('shows a paid catch-up check with no number as paid, with no number to match', async () => {
    apiMocks.get.mockResolvedValue({ check_register: { ...register, rows: [{ ...register.rows[0], source_type: 'non_employee_check', source_id: 50,
      check_number: null as unknown as string, payee: 'Treasurer of Guam', status: 'not_reconcilable', reconciliation_status: 'not_reconcilable',
      issuance_method: 'catch_up' }] } });
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    expect(await screen.findByText('No number')).toBeTruthy();
    expect(screen.getByText('Paid')).toBeTruthy();
    expect(screen.getAllByText('No check number to match to the bank').some((element) => element.tagName === 'SPAN')).toBe(true);
    expect(screen.queryByRole('button', { name: 'Mark Cleared' })).toBeNull();
  });

  it('files a printed check that isn\u2019t issued yet under "Saved or printed, not issued"', async () => {
    const user = userEvent.setup();
    // As the server reports it: printed, not issued, status prepared.
    const printed = { ...register.rows[0], source_type: 'non_employee_check' as const, source_id: 41, pay_period_id: null, check_number: '3145',
      payee: 'Harbor Supply Demo', status: 'prepared' as const, reconciliation_status: 'outstanding' as const, issue_state: 'printed' as const,
      issue_state_on: '2026-12-10', issued_on: null, issued_by: null };
    apiMocks.get.mockImplementation(async ({ status }: { status?: string }) => ({ check_register: { ...register,
      rows: !status || status === 'prepared' ? [printed] : [] } }));
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    await screen.findByText('Harbor Supply Demo');

    const filter = screen.getByRole('combobox', { name: 'Payment status' });
    expect(screen.queryByRole('option', { name: /Draft or printed/ })).toBeNull();
    await user.selectOptions(filter, screen.getByRole('option', { name: 'Saved or printed, not issued' }));
    await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ status: 'prepared' })));
    expect(await screen.findByText('Harbor Supply Demo')).toBeTruthy();
    await user.selectOptions(filter, screen.getByRole('option', { name: 'Draft, not saved for printing' }));
    await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ status: 'unprepared' })));
    await waitFor(() => expect(screen.queryByText('Harbor Supply Demo')).toBeNull());
  });

  it('shows the total without voided checks and says what it includes', async () => {
    apiMocks.get.mockResolvedValue({ check_register: { ...register,
      summary: { ...register.summary, count: 3, amount: '2851.50', active_amount: '1425.75', voided_count: 1 } } });
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    const line = await screen.findByText(/3 checks from/);
    expect(line.textContent).toContain('$1,425.75 total');
    expect(line.textContent).toContain('not counting 1 voided');
    expect(line.textContent).toContain('Includes checks not issued yet and checks needing replacement');
    expect(line.textContent).not.toContain('$2,851.50');
  });

  it('says Issued outside the app only for checks recorded outside the app', async () => {
    const caughtUp = { ...register.rows[0], source_type: 'non_employee_check' as const, source_id: 51, pay_period_id: null, payee: 'Reef Repairs Demo',
      check_number: '3301', issuance_method: 'catch_up', status: 'issued' as const };
    apiMocks.get.mockResolvedValue({ check_register: { ...register, rows: [
      { ...caughtUp, issued_outside_app: true },
      { ...caughtUp, source_id: 52, payee: 'Harbor Supply Demo', check_number: '3302', issued_outside_app: false },
    ] } });
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    await screen.findByText('Reef Repairs Demo');
    expect(screen.getAllByText('Issued outside the app')).toHaveLength(1);
  });

  it('offers a retry in place when the reload after an emptied last page fails', async () => {
    const user = userEvent.setup();
    let cleared = false;
    let failPageOne = false;
    apiMocks.get.mockImplementation(async ({ page }: { page: number }) => {
      if (!cleared) {
        return { check_register: { ...register, summary: { ...register.summary, count: 26 },
          pagination: { page, per_page: 25, total_count: 26, total_pages: 2, next_page: page === 1 ? 2 : null } } };
      }
      if (page === 1 && failPageOne) {
        failPageOne = false;
        throw new Error('Service unavailable');
      }
      return { check_register: { ...register, rows: page === 1 ? register.rows : [], summary: { ...register.summary, count: 25 },
        pagination: { page, per_page: 25, total_count: 25, total_pages: 1, next_page: null } } };
    });
    apiMocks.recordEvent.mockImplementation(async () => { cleared = true; failPageOne = true; return { event: {} }; });
    render(<MemoryRouter><FeedbackProvider><CheckRegister companyId={7} /></FeedbackProvider></MemoryRouter>);
    await user.click(await screen.findByRole('button', { name: /Older/ }));
    await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ page: 2 })));

    await user.click(await screen.findByRole('button', { name: 'Mark Cleared' }));
    fireEvent.change(screen.getByLabelText('Evidence reference'), { target: { value: 'December statement line 4' } });
    const saveButton = screen.getByRole('button', { name: 'Save Evidence' });
    await waitFor(() => expect((saveButton as HTMLButtonElement).disabled).toBe(false));
    await user.click(saveButton);

    // Page 2 came back empty, page 1 failed: the pager is gone, the retry is here.
    expect(await screen.findByText(/The check register didn\u2019t load/)).toBeTruthy();
    expect(screen.queryByRole('navigation', { name: 'Check register pages' })).toBeNull();
    expect(screen.queryByText('No paper checks fall in this date range.')).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ page: 1 })));
    expect(await screen.findByText(/25 checks from/)).toBeTruthy();
    expect(screen.queryByText(/didn\u2019t load/)).toBeNull();
  });

  it('uses the Guam business date at the UTC day boundary', () => {
    expect(guamBusinessDate(new Date('2026-08-31T16:30:00Z'))).toBe('2026-09-01');
  });

  it('reuses one idempotency key when a save is retried', async () => {
    const user = userEvent.setup();
    apiMocks.recordEvent.mockRejectedValueOnce(new Error('Temporary failure')).mockResolvedValueOnce({ event: {} });
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    await screen.findByText('Mo Shimizu');
    await user.click(screen.getByRole('button', { name: 'Mark Cleared' }));
    fireEvent.change(screen.getByLabelText('Evidence reference'), { target: { value: 'Statement reference' } });
    const saveButton = screen.getByRole('button', { name: 'Save Evidence' });
    await waitFor(() => expect((saveButton as HTMLButtonElement).disabled).toBe(false));
    await user.click(saveButton);
    await screen.findByText('Temporary failure');
    await user.click(screen.getByRole('button', { name: 'Save Evidence' }));
    await waitFor(() => expect(apiMocks.recordEvent).toHaveBeenCalledTimes(2));
    expect(apiMocks.recordEvent.mock.calls.map(([payload]) => payload.idempotency_key)).toEqual(['event-key-1', 'event-key-1']);
  });

  describe('which dates it covers', () => {
    const today = guamBusinessDate();
    const ninetyBack = new Date(Date.parse(`${today}T00:00:00Z`) - 90 * 86_400_000).toISOString().slice(0, 10);
    // As the server does, answer with the dates it was asked for.
    const answer = (rows: CheckRegisterData['rows'] = register.rows) => apiMocks.get.mockImplementation(async ({ from, to }: { from: string; to: string }) =>
      ({ check_register: { ...register, from, to, rows, summary: rows.length ? register.summary : { ...register.summary, count: 0, amount: '0.0', active_amount: '0.0', outstanding_count: 0 } } }));

    it('opens on the last 90 days and says so beside the totals', async () => {
      answer();
      render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
      await screen.findByText('Mo Shimizu');
      expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ from: ninetyBack, to: today }));
      const totals = screen.getByRole('region', { name: 'Check totals' });
      expect(totals.textContent).toContain(`Checks dated from ${formatDate(ninetyBack)} through ${formatDate(today)}`);
      expect(screen.getByRole('button', { name: 'Filter' })).toBeTruthy();
    });

    it('looks for a check number on every date, and goes back to the chosen dates for a payee', async () => {
      const user = userEvent.setup();
      answer();
      render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
      await screen.findByText('Mo Shimizu');
      const search = screen.getByRole('searchbox', { name: 'Search the register' });
      await user.type(search, '3145');
      await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ q: '3145', from: '1900-01-01', to: '9999-12-31' })));
      expect(await screen.findByText('A check number search looks at every date.')).toBeTruthy();
      expect(screen.getByRole('region', { name: 'Check totals' }).textContent).toContain('Checks on any date');

      await user.clear(search);
      await user.type(search, 'Harbor');
      await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ q: 'Harbor', from: ninetyBack, to: today })));
      expect(screen.queryByText('A check number search looks at every date.')).toBeNull();
    });

    it('counts as outstanding only the checks “Outstanding checks, any date” lists', async () => {
      const none = { count: 0, amount: '0.0' };
      apiMocks.get.mockResolvedValue({ check_register: { ...register, summary: { ...register.summary, count: 3, outstanding_count: 3,
        by_status: { ...register.summary.by_status, unprepared: { ...none, count: 1 }, prepared: { ...none, count: 1 }, issued: { ...none, count: 1 } } } } });
      render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
      await screen.findByText('Mo Shimizu');
      expect(within(screen.getByRole('region', { name: 'Check totals' })).getByText('Outstanding').parentElement!.textContent).toBe('1Outstanding');
    });

    it('shows every outstanding check, however old, in one press, and goes back in another', async () => {
      const user = userEvent.setup();
      answer();
      render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
      await screen.findByText('Mo Shimizu');
      await user.selectOptions(screen.getByRole('combobox', { name: 'Which checks' }), 'payroll_item');
      await user.type(screen.getByRole('searchbox', { name: 'Search the register' }), 'Harbor');
      const button = screen.getByRole('button', { name: 'Outstanding checks, any date' });
      expect(button.getAttribute('aria-pressed')).toBe('false');
      await user.click(button);
      await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(
        { from: '1900-01-01', to: '9999-12-31', status: 'issued', q: undefined, source: undefined, page: 1, per_page: 25 }));
      expect(button.getAttribute('aria-pressed')).toBe('true');
      expect((await screen.findByRole('region', { name: 'Check totals' })).textContent).toContain('Checks on any date');
      expect(screen.getByText(/checks? on any date/, { selector: 'p' }).textContent).not.toContain('Includes checks not issued yet');
      // A check printed but never marked issued isn't among them, so the page says where it is.
      await user.click(screen.getByRole('button', { name: 'Show checks not marked issued' }));
      await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ from: '1900-01-01', status: 'prepared' })));

      await user.click(button);
      await user.click(button);
      await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ from: ninetyBack, to: today, status: undefined })));
    });

    it('offers every date when nothing is found in these', async () => {
      const user = userEvent.setup();
      answer([]);
      render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
      await user.click(await screen.findByRole('button', { name: 'Search all dates' }));
      await waitFor(() => expect(apiMocks.get).toHaveBeenLastCalledWith(expect.objectContaining({ from: '1900-01-01', to: '9999-12-31' })));
      expect(await screen.findByText('No paper checks on any date.')).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Search all dates' })).toBeNull();
      expect(screen.getByRole('button', { name: 'Filter · 1 set' })).toBeTruthy();
    });
  });

  it('shows a view-only person the register with nothing to change', async () => {
    const cleared = { ...register.rows[0], source_id: 23, check_number: '8201', payee: 'Ana Demo', status: 'cleared' as const, reconciliation_status: 'reconciled' as const };
    apiMocks.get.mockResolvedValue({ check_register: { ...register, rows: [register.rows[0], cleared] } });
    render(<MemoryRouter><CheckRegister companyId={7} readOnly /></MemoryRouter>);
    expect(await screen.findByText('Ana Demo')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Mark Cleared|Needs Replacement|Correct Clearing|Lost check/ })).toBeNull();
    expect(screen.getByRole('button', { name: /Export CSV/ })).toBeTruthy();
  });
});

describe('CheckRegister voided row', () => {
  beforeEach(() => {
    apiMocks.get.mockReset();
  });
  afterEach(() => cleanup());

  it('shows a voided, never-issued check as Voided with no planned line', async () => {
    const voidedRow = {
      ...register.rows[0],
      source_type: 'non_employee_check' as const,
      source_id: 94,
      pay_period_id: null,
      check_number: '1207',
      payee: 'Harbor Supply Co.',
      status: 'voided' as const,
      // Voided checks count as reconciled (check_register_service.rb).
      reconciliation_status: 'reconciled' as const,
      issue_state: 'planned' as const,
      issue_state_on: '2026-12-20',
      issued_on: null,
      issued_by: null,
      issuance_method: null,
      issuance_reference: null,
    };
    apiMocks.get.mockResolvedValue({ check_register: { ...register, rows: [voidedRow] } });
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);

    expect(await screen.findByText('Harbor Supply Co.')).toBeTruthy();
    expect(screen.getAllByText('Voided').length).toBeGreaterThan(0);
    expect(screen.queryByText(/· not issued yet/)).toBeNull();
    expect(screen.queryByText(/^Planned/)).toBeNull();
    // Nothing for the middle column: hidden on a phone, kept for alignment on a wide screen.
    expect(screen.getByTestId('register-row-no-details').className).toContain('hidden lg:block');
  });
});

describe('issueLine', () => {
  const base = register.rows[0];

  it('says Planned until the check is issued, Printed once printed, Issued only after', () => {
    expect(issueLine({ ...base, issue_state: 'planned', issue_state_on: '2026-12-18', issued_on: null, issued_by: null }))
      .toBe(`Planned ${formatDate('2026-12-18')} · not issued yet`);
    expect(issueLine({ ...base, issue_state: 'printed', issue_state_on: '2026-12-18', issued_on: null, issued_by: null }))
      .toBe(`Printed ${formatDate('2026-12-18')} · not issued yet`);
    expect(issueLine(base)).toBe(`Issued ${formatDate('2026-08-20')} by Payroll Admin`);
  });

  it('never says Planned or not issued yet for a voided check', () => {
    const voided = { ...base, status: 'voided' as const, issued_on: null, issued_by: null };
    expect(issueLine({ ...voided, issue_state: 'planned', issue_state_on: '2026-12-20' })).toBeNull();
    expect(issueLine({ ...voided, issue_state: 'planned', issue_state_on: null })).toBeNull();
    expect(issueLine({ ...voided, issue_state: 'printed', issue_state_on: '2026-12-18' })).toBe(`Printed ${formatDate('2026-12-18')}`);
    // A check voided after it went out keeps its issue history.
    expect(issueLine({ ...base, status: 'voided' })).toBe(`Issued ${formatDate('2026-08-20')} by Payroll Admin`);
  });
});
