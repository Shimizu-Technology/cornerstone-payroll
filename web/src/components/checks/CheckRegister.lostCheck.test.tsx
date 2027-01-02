// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CheckRegister as CheckRegisterData, CheckRegisterRow } from '@/types';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { CheckRegister } from './CheckRegister';

const apiMocks = vi.hoisted(() => ({ get: vi.fn(), recordEvent: vi.fn(), exportCsv: vi.fn() }));
vi.mock('@/services/api', () => ({ checkRegisterApi: apiMocks }));

const paycheck: CheckRegisterRow = {
  source_type: 'payroll_item',
  source_id: 22,
  pay_period_id: 8,
  check_number: '8200',
  previous_check_numbers: [],
  payee: 'Sample Worker',
  amount: '1425.75',
  register_date: '2026-12-31',
  status: 'issued',
  reconciliation_status: 'outstanding',
  issue_state: 'issued',
  issue_state_on: '2026-12-31',
  issued_on: '2026-12-31',
  issued_by: 'Payroll Admin',
  issuance_method: 'hand_delivery',
  issuance_reference: null,
  latest_reconciliation_event: null,
};

function registerWith(rows: CheckRegisterRow[]): CheckRegisterData {
  const empty = { count: 0, amount: '0.0' };
  return {
    from: '2026-01-01',
    to: '2026-12-31',
    rows,
    summary: {
      count: rows.length, amount: '0', reconciled_count: 0, outstanding_count: rows.length, action_required_count: 0,
      by_status: { unprepared: empty, prepared: empty, issued: empty, cleared: empty, replacement_required: empty, voided: empty, not_reconcilable: empty },
    },
  };
}

function Where() {
  const location = useLocation();
  return <p data-testid="where">{location.pathname}{location.search}</p>;
}

function renderRegister(rows: CheckRegisterRow[], props: { readOnly?: boolean } = {}) {
  apiMocks.get.mockResolvedValue({ check_register: registerWith(rows) });
  return render(
    <MemoryRouter initialEntries={['/checks-payments?tab=register']}>
      <FeedbackProvider>
        <Routes><Route path="*" element={<><CheckRegister companyId={7} {...props} /><Where /></>} /></Routes>
      </FeedbackProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => { vi.clearAllMocks(); });
afterEach(cleanup);

describe('Check register rows', () => {
  it('opens a paycheck on its payday when the row is tapped', async () => {
    renderRegister([paycheck]);
    fireEvent.click(await screen.findByTestId('register-row-payroll_item-22'));
    expect(screen.getByTestId('where').textContent).toBe('/companies/7/pay-runs/8/checks?check=22');
  });

  it('opens another payment on Payments when the row is tapped', async () => {
    renderRegister([{ ...paycheck, source_type: 'non_employee_check', source_id: 5, pay_period_id: null, check_type: 'grt', payee: 'Treasurer of Guam' }]);
    fireEvent.click(await screen.findByTestId('register-row-non_employee_check-5'));
    expect(screen.getByTestId('where').textContent).toBe('/checks-payments?tab=payments&payment=5');
    expect(screen.queryByRole('button', { name: /Lost check/ })).toBeNull();
  });

  it('keeps a button on the row to its own job', async () => {
    renderRegister([paycheck]);
    fireEvent.click(await screen.findByRole('button', { name: 'Mark cleared' }));
    expect(screen.getByTestId('where').textContent).toBe('/checks-payments?tab=register');
    expect(screen.getByRole('dialog', { name: 'Record cleared check' })).toBeTruthy();
  });

  it('names the payee as a link to the check, for keyboards', async () => {
    renderRegister([paycheck]);
    const link = await screen.findByRole('link', { name: 'Sample Worker' });
    expect(link.getAttribute('href')).toBe('/companies/7/pay-runs/8/checks?check=22');
  });
});

const unprinted: CheckRegisterRow = { ...paycheck, status: 'unprepared', issue_state: 'planned', issued_on: null, committed_payroll: true };

describe('Paydays that have passed', () => {
  it('asks whether people were already paid, and links each payday', async () => {
    renderRegister([
      { ...unprinted, register_date: '2026-01-15' }, { ...unprinted, source_id: 23, register_date: '2026-01-15' },
      { ...unprinted, source_id: 24, pay_period_id: 9, register_date: '2026-01-01' },
      // Printed already, or a payday still to come: neither is late.
      { ...paycheck, source_id: 25, pay_period_id: 10, register_date: '2026-01-08' },
      { ...unprinted, source_id: 26, pay_period_id: 11, register_date: '2999-01-08' },
    ]);
    const warning = await screen.findByRole('region', { name: 'Paydays that have passed' });
    expect(warning.textContent).toContain('3 paychecks aren’t printed yet, and payday has passed.');
    expect(warning.textContent).toContain('Were these people already paid?');
    expect(within(warning).getAllByRole('link').map((link) => [link.textContent, link.getAttribute('href')])).toEqual([
      ['Jan 1, 2026 (1)', '/companies/7/pay-runs/9/checks'], ['Jan 15, 2026 (2)', '/companies/7/pay-runs/8/checks'],
    ]);
  });

  it('stays quiet when every past paycheck was printed', async () => {
    renderRegister([paycheck]);
    await screen.findByTestId('register-row-payroll_item-22');
    expect(screen.queryByRole('region', { name: 'Paydays that have passed' })).toBeNull();
  });
});

describe('Lost check on the register', () => {
  it.each([
    ['issued', { status: 'issued' as const }],
    ['printed, not issued', { status: 'prepared' as const, issue_state: 'printed' as const }],
    ['needing replacement', { status: 'replacement_required' as const, reconciliation_status: 'action_required' as const }],
    ['issued outside the app', { status: 'issued' as const, issued_outside_app: true }],
    ['replacing an earlier check', { status: 'issued' as const, previous_check_numbers: ['8100'] }],
  ])('opens Lost check on the payday for a paycheck %s', async (_label, change) => {
    renderRegister([{ ...paycheck, ...change }]);
    fireEvent.click(await screen.findByRole('button', { name: 'Lost check #8200 for Sample Worker' }));
    expect(screen.getByTestId('where').textContent).toBe('/companies/7/pay-runs/8/checks?check=22&lost=1');
  });

  it('offers Print, and no Lost check, for a check never printed', async () => {
    renderRegister([unprinted]);
    const print = await screen.findByRole('button', { name: 'Print check #8200 for Sample Worker from its payday' });
    expect(screen.queryByRole('button', { name: /Lost check/ })).toBeNull();
    expect(within(screen.getByTestId('register-row-payroll_item-22')).getByText('Not printed yet')).toBeTruthy();
    fireEvent.click(print);
    expect(screen.getByTestId('where').textContent).toBe('/companies/7/pay-runs/8/checks?check=22');
  });

  it('offers Lost check, and never says unprinted, when an out-of-date print file had the number', async () => {
    renderRegister([{ ...unprinted, register_date: '2026-01-15', check_exposure_recorded: true }]);
    expect(await screen.findByRole('button', { name: 'Lost check #8200 for Sample Worker' })).toBeTruthy();
    const row = within(screen.getByTestId('register-row-payroll_item-22'));
    expect(row.getByText('Not recorded as printed')).toBeTruthy();
    expect(row.queryByText('Not printed yet')).toBeNull();
    expect(screen.queryByText(/already paid\?/)).toBeNull();
  });

  it('is not offered on voided checks, checks with no number, or to view-only people', async () => {
    renderRegister([{ ...paycheck, status: 'voided' }, { ...paycheck, source_id: 23, check_number: '', status: 'not_reconcilable' }]);
    await screen.findByTestId('register-row-payroll_item-22');
    expect(screen.queryByRole('button', { name: /Lost check/ })).toBeNull();
    cleanup();

    renderRegister([paycheck], { readOnly: true });
    await screen.findByTestId('register-row-payroll_item-22');
    expect(screen.queryByRole('button', { name: /Lost check/ })).toBeNull();
    // They can still open the check to read it.
    expect(screen.getByRole('link', { name: 'Sample Worker' })).toBeTruthy();
  });

  it('says where to make the new paycheck after recording a replacement is needed', async () => {
    renderRegister([paycheck]);
    fireEvent.click(await screen.findByRole('button', { name: 'Needs replacement' }));
    const dialog = screen.getByRole('dialog', { name: 'Record replacement needed' });
    expect(within(dialog).getByText(/choose/).textContent).toContain('Lost check');
  });

  it('points to the Paychecks tab when the register is empty', async () => {
    renderRegister([]);
    expect(await screen.findByText(/Paychecks are printed from each payday/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'open pay periods' }).getAttribute('href')).toBe('/companies/7/pay-runs');
  });
});
