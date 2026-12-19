// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CheckRegister as CheckRegisterData } from '@/types';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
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

  it('shows a paid catch-up check with no number as paid and not reconcilable', async () => {
    apiMocks.get.mockResolvedValue({ check_register: { ...register, rows: [{ ...register.rows[0], source_type: 'non_employee_check', source_id: 50,
      check_number: null as unknown as string, payee: 'Treasurer of Guam', status: 'not_reconcilable', reconciliation_status: 'not_reconcilable',
      issuance_method: 'catch_up' }] } });
    render(<MemoryRouter><CheckRegister companyId={7} /></MemoryRouter>);
    expect(await screen.findByText('No number')).toBeTruthy();
    expect(screen.getByText('Paid')).toBeTruthy();
    expect(screen.getAllByText('No check number — not reconcilable').some((element) => element.tagName === 'SPAN')).toBe(true);
    expect(screen.queryByRole('button', { name: 'Mark Cleared' })).toBeNull();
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
});
