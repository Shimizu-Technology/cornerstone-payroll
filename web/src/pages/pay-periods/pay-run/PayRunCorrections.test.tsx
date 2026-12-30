// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import type { ComponentProps } from 'react';
import type { PayPeriod } from '@/types';
import { PayRunCorrections } from './PayRunCorrections';

vi.mock('@/components/payroll/CorrectionPanel', () => ({ CorrectionPanel: () => <div>Void and correction history</div> }));

type Props = ComponentProps<typeof PayRunCorrections>;
const period = (overrides: Partial<PayPeriod> = {}) => ({
  id: 12, company_id: 7, status: 'committed', cycle: 'regular', run_purpose: 'regular', correction_status: null,
  can_issue_corrective_paycheck: true, can_void: true,
  payroll_items: [{ id: 3, employee_id: 4, employee_name: 'Casey Example', employment_type: 'hourly', check_number: '1001' }], ...overrides,
}) as PayPeriod;
const props = (payPeriod: PayPeriod, flags: Partial<Props> = {}): Props => ({
  commitRouteGenerationRef: { current: 0 }, correctionRouteGeneration: 0, isCommitted: payPeriod.status === 'committed',
  isCorrection: false, isVoided: payPeriod.correction_status === 'voided', loadPayPeriod: vi.fn(), payPeriod, payRunId: payPeriod.id,
  returnTo: '/companies/7/pay-runs', setCheckPrintRefreshToken: vi.fn(), setPayPeriod: vi.fn(), setPayrollItems: vi.fn(), ...flags,
}) as unknown as Props;

afterEach(cleanup);

describe('PayRunCorrections', () => {
  it('says how to fix one person in both Results layouts and links to Results', () => {
    render(<MemoryRouter><PayRunCorrections {...props(period())} /></MemoryRouter>);

    expect(screen.getByText('Fix one person’s pay')).toBeTruthy();
    const steps = screen.getByText(/go to Results and choose/).textContent ?? '';
    // With tax detail shown, Correct is a button on the row; without it, it's in the More actions menu.
    expect(steps).toMatch(/Correct.*button on their row when tax detail is shown/);
    expect(steps).toMatch(/More actions.*when it isn’t/);
    expect(steps).toContain('The preview shows what changes and how it’s paid.');
    expect(steps).not.toMatch(/separate check/);
    const checkSteps = screen.getByText(/For an uncashed paper check with the wrong amount, choose/).textContent ?? '';
    expect(checkSteps).toMatch(/wrong amount, choose Replace check/);
    expect(checkSteps).toMatch(/with the right amount goes to Lost check/);
    expect(screen.getByRole('link', { name: 'Lost check on the Paychecks tab' }).getAttribute('href'))
      .toBe('/companies/7/pay-runs/12/checks?return_to=%2Fcompanies%2F7%2Fpay-runs');
    expect(screen.getByRole('link', { name: 'Go to Results' }).getAttribute('href'))
      .toBe('/companies/7/pay-runs/12/work?return_to=%2Fcompanies%2F7%2Fpay-runs#payroll-results');
    // One line per button shown, in general terms, then that the app checks first.
    expect(within(screen.getByRole('list', { name: 'What each button is for' })).getAllByRole('listitem').map(item => item.textContent)).toEqual([
      'Reopen unpaid payroll: change this payroll before it’s paid.',
      'Void This Pay Period: cancel this whole payroll.',
      'Correct, on Results: fix just one person’s pay.',
    ]);
    expect(screen.getByText(/The app checks what’s been paid first and tells you if one isn’t possible\./)).toBeTruthy();
    expect(screen.queryByText(/void it below|already gone out|nobody has been paid/)).toBeNull();
  });

  it('names the void button of a correction run as the button does', () => {
    render(<MemoryRouter><PayRunCorrections {...props(period({ correction_status: 'correction' }), { isCorrection: true })} /></MemoryRouter>);
    const lines = within(screen.getByRole('list', { name: 'What each button is for' })).getAllByRole('listitem').map(item => item.textContent);
    expect(lines).toContain('Void This Correction Run: cancel this whole payroll.');
    expect(lines.join(' ')).not.toContain('Void This Pay Period');
  });

  it('says an admin redoes the whole payroll when this person cannot void it, with no line for buttons they can’t see', () => {
    render(<MemoryRouter><PayRunCorrections {...props(period({ can_void: false }))} /></MemoryRouter>);
    expect(screen.queryByText(/Reopen unpaid payroll|Void This Pay Period/)).toBeNull();
    expect(screen.getByText(/ask an admin to void it and start a correction run/)).toBeTruthy();
    expect(within(screen.getByRole('list', { name: 'What each button is for' })).getAllByRole('listitem').map(item => item.textContent)).toEqual(['Correct, on Results: fix just one person’s pay.']);
  });

  it('leaves Replace check out when no check can be replaced', () => {
    render(<MemoryRouter><PayRunCorrections {...props(period({ payroll_items: [{ id: 3, employee_id: 4, employee_name: 'Casey Example', employment_type: 'hourly', check_number: null }] as PayPeriod['payroll_items'] }))} /></MemoryRouter>);
    expect(screen.getByText('Fix one person’s pay')).toBeTruthy();
    expect(screen.queryByText(/Replace check/)).toBeNull();
  });

  it('leaves the Correct line out when the one-person box isn’t shown', () => {
    render(<MemoryRouter><PayRunCorrections {...props(period({ can_issue_corrective_paycheck: false }))} /></MemoryRouter>);
    expect(screen.queryByText('Fix one person’s pay')).toBeNull();
    expect(screen.queryByText(/Correct, on Results/)).toBeNull();
    expect(screen.getByText('Void This Pay Period: cancel this whole payroll.')).toBeTruthy();
  });

  it('shows no button lines and no checks line when nothing can be done here', () => {
    render(<MemoryRouter><PayRunCorrections {...props(period({ can_void: false, can_issue_corrective_paycheck: false }))} /></MemoryRouter>);
    expect(screen.queryByRole('list', { name: 'What each button is for' })).toBeNull();
    expect(screen.queryByText(/The app checks what’s been paid first/)).toBeNull();
  });

  it('says nothing about voiding or fixing one person on a corrective paycheck', () => {
    render(<MemoryRouter><PayRunCorrections {...props(period({ cycle: 'supplemental', run_purpose: 'correction' }))} /></MemoryRouter>);
    expect(screen.queryByText('Fix one person’s pay')).toBeNull();
    expect(screen.queryByText(/redo the whole payroll/)).toBeNull();
    expect(screen.getByText(/Earlier corrections, and the correction run for this payroll/)).toBeTruthy();
  });

  it('leaves the one-person steps out when everyone on the payroll is a contractor', () => {
    render(<MemoryRouter><PayRunCorrections {...props(period({ payroll_items: [{ id: 3, employee_id: 4, employee_name: 'Casey Example', employment_type: 'contractor', check_number: '1001' }] as PayPeriod['payroll_items'] }))} /></MemoryRouter>);
    expect(screen.queryByText('Fix one person’s pay')).toBeNull();
    expect(screen.queryByText(/Replace check/)).toBeNull();
  });

  it.each([
    ['voided', { voided: true }],
    ['reversed', { payroll_included: false }],
  ] as const)('leaves the one-person steps out when every paycheck is %s, as Results does', (_label, state) => {
    render(<MemoryRouter><PayRunCorrections {...props(period({ payroll_items: [{ id: 3, employee_id: 4, employee_name: 'Casey Example', employment_type: 'hourly', check_number: '1001', ...state }] as PayPeriod['payroll_items'] }))} /></MemoryRouter>);
    expect(screen.queryByText('Fix one person’s pay')).toBeNull();
  });

  it('leaves the one-person steps out where a corrective paycheck is not offered', () => {
    render(<MemoryRouter><PayRunCorrections {...props(period({ correction_status: 'voided' }))} /></MemoryRouter>);
    expect(screen.queryByText('Fix one person’s pay')).toBeNull();
    expect(screen.getByText(/Earlier corrections, and the correction run for this payroll/)).toBeTruthy();

    cleanup();
    render(<MemoryRouter><PayRunCorrections {...props(period({ can_issue_corrective_paycheck: false }))} /></MemoryRouter>);
    expect(screen.queryByText('Fix one person’s pay')).toBeNull();
  });
});
