// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { payrollItemsApi } from '@/services/api';
import { certifiedPayrollApi, type CertifiedHoursRecoveryRow } from '@/services/certified-payroll';
import { CertifiedHoursRecovery } from './CertifiedHoursRecovery';

vi.mock('@/services/api', () => ({ payrollItemsApi: { discardCertifiedHours: vi.fn() } }));
vi.mock('@/services/certified-payroll', () => ({ certifiedPayrollApi: { listHoursRecovery: vi.fn() } }));

const row = (overrides: Partial<CertifiedHoursRecoveryRow> = {}): CertifiedHoursRecoveryRow => ({
  pay_period_id: 9, start_date: '2026-06-07', end_date: '2026-06-13', status: 'draft', employee_id: 5, name: 'Joaquin Cruz',
  hours: '40.0', payroll_item_id: null, paycheck: 'none', ...overrides,
});

function renderRecovery() {
  render(<MemoryRouter><CertifiedHoursRecovery companyId={7} /></MemoryRouter>);
}

describe('certified hours recovery', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(() => cleanup());

  it('removes a worker\'s certified hours with no paycheck, after a reason, and reloads', async () => {
    vi.mocked(certifiedPayrollApi.listHoursRecovery)
      .mockResolvedValueOnce({ rows: [ row() ], can_manage: true })
      .mockResolvedValueOnce({ rows: [], can_manage: true });
    vi.mocked(payrollItemsApi.discardCertifiedHours).mockResolvedValue({ removed: 5 });
    const user = userEvent.setup();
    renderRecovery();

    expect(await screen.findByText('2026-06-07 to 2026-06-13 · 40.0 hours · No paycheck yet')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Remove certified hours' }));
    const confirm = screen.getAllByRole('button', { name: 'Remove certified hours' }).at(-1) as HTMLButtonElement;
    expect(confirm.disabled).toBe(true);
    await user.type(screen.getByLabelText('Reason'), 'Certified payroll is off for this client');
    await user.click(confirm);
    await waitFor(() => expect(payrollItemsApi.discardCertifiedHours).toHaveBeenCalledWith(9, [ 5 ], 'Certified payroll is off for this client', 7));
    expect(await screen.findByText("Joaquin Cruz's certified hours were removed from the 2026-06-07 to 2026-06-13 payroll.")).toBeTruthy();
    expect(certifiedPayrollApi.listHoursRecovery).toHaveBeenCalledTimes(2);
  });

  it('links a certified paycheck to its Reset, and offers no removal without permission', async () => {
    vi.mocked(certifiedPayrollApi.listHoursRecovery).mockResolvedValue({
      rows: [ row({ paycheck: 'certified', payroll_item_id: 21 }) ], can_manage: false,
    });
    renderRecovery();
    const link = await screen.findByRole('link', { name: 'Open the paycheck to reset' });
    expect(link.getAttribute('href')).toContain('/pay-runs/9/payroll-items/21');
    expect(screen.queryByRole('button', { name: 'Remove certified hours' })).toBeNull();
  });

  it('shows nothing when no open payroll holds certified hours', async () => {
    vi.mocked(certifiedPayrollApi.listHoursRecovery).mockResolvedValue({ rows: [], can_manage: true });
    renderRecovery();
    await waitFor(() => expect(certifiedPayrollApi.listHoursRecovery).toHaveBeenCalled());
    expect(screen.queryByText('Certified hours on open payrolls')).toBeNull();
  });
});
