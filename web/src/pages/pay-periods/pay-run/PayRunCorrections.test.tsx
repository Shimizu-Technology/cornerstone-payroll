// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import type { ComponentProps } from 'react';
import type { PayPeriod } from '@/types';
import { PayRunCorrections } from './PayRunCorrections';

vi.mock('@/components/payroll/CorrectionPanel', () => ({ CorrectionPanel: () => <div>Void and correction history</div> }));

type Props = ComponentProps<typeof PayRunCorrections>;
const period = (overrides: Partial<PayPeriod> = {}) => ({
  id: 12, company_id: 7, status: 'committed', cycle: 'regular', run_purpose: 'regular', correction_status: null,
  can_issue_corrective_paycheck: true, ...overrides,
}) as PayPeriod;
const props = (payPeriod: PayPeriod, flags: Partial<Props> = {}): Props => ({
  commitRouteGenerationRef: { current: 0 }, correctionRouteGeneration: 0, isCommitted: payPeriod.status === 'committed',
  isCorrection: false, isVoided: payPeriod.correction_status === 'voided', loadPayPeriod: vi.fn(), payPeriod, payRunId: payPeriod.id,
  returnTo: '/companies/7/pay-runs', setCheckPrintRefreshToken: vi.fn(), setPayPeriod: vi.fn(), setPayrollItems: vi.fn(), ...flags,
}) as unknown as Props;

afterEach(cleanup);

describe('PayRunCorrections', () => {
  it('says how to fix one person and links to the row menu where it starts', () => {
    render(<MemoryRouter><PayRunCorrections {...props(period())} /></MemoryRouter>);

    expect(screen.getByText('Fix one person’s pay')).toBeTruthy();
    expect(screen.getByText(/open the/).textContent).toMatch(/More actions.*Correct/);
    expect(screen.getByRole('link', { name: 'Go to Results' }).getAttribute('href'))
      .toBe('/companies/7/pay-runs/12/work?return_to=%2Fcompanies%2F7%2Fpay-runs#payroll-results');
    expect(screen.getByText(/To redo the whole payroll, void it below/)).toBeTruthy();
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
