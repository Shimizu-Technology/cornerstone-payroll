// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { CertifiedPayControls } from './CertifiedPayControls';
import { payrollItemsApi } from '@/services/api';
import type { PayPeriod, PayrollItem } from '@/types';

vi.mock('@/services/api', () => ({
  payrollItemsApi: { resetCertifiedPay: vi.fn(), discardCertifiedHours: vi.fn() },
}));

const payRun = { id: 9, status: 'calculated', correction_status: null } as unknown as PayPeriod;
const item = (overrides: Partial<PayrollItem> = {}): PayrollItem =>
  ({ id: 21, employee_id: 5, certified_hours: true, certified_hours_entered: true, ...overrides }) as PayrollItem;

function renderControls(overrides: Partial<PayrollItem> = {}, run: PayPeriod = payRun, onDone = vi.fn()) {
  render(<CertifiedPayControls companyId={7} payRun={run} payrollItem={item(overrides)} employeeName="Joaquin Cruz" canWrite onDone={onDone} />);
  return onDone;
}

describe('certified pay controls', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(() => cleanup());

  it('resets certified pay only after a plain confirmation with a reason', async () => {
    vi.mocked(payrollItemsApi.resetCertifiedPay).mockResolvedValue({ payroll_item: item({ certified_hours: false }) });
    const user = userEvent.setup();
    const onDone = renderControls();

    expect(screen.getByText("Joaquin Cruz's regular and overtime hours on this paycheck come from certified hours.")).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Reset certified pay' }));
    expect(screen.getByText(/clears the certified pay on this paycheck/)).toBeTruthy();
    const confirm = screen.getAllByRole('button', { name: 'Reset certified pay' }).at(-1) as HTMLButtonElement;
    expect(confirm.disabled).toBe(true);

    await user.type(screen.getByLabelText('Reason'), 'Hours moved to ordinary pay');
    await user.click(confirm);
    await waitFor(() => expect(payrollItemsApi.resetCertifiedPay).toHaveBeenCalledWith(9, 21, 'Hours moved to ordinary pay', 7));
    expect(onDone).toHaveBeenCalled();
    expect(await screen.findByText('Certified pay was reset. Calculate the payroll again.')).toBeTruthy();
  });

  it('removes the worker\'s certified hours from the run', async () => {
    vi.mocked(payrollItemsApi.discardCertifiedHours).mockResolvedValue({ removed: 5 });
    const user = userEvent.setup();
    renderControls({ certified_hours: false });

    expect(screen.queryByRole('button', { name: 'Reset certified pay' })).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Remove certified hours' }));
    await user.type(screen.getByLabelText('Reason'), 'Switch is off for this client');
    await user.click(screen.getAllByRole('button', { name: 'Remove certified hours' }).at(-1) as HTMLButtonElement);
    await waitFor(() => expect(payrollItemsApi.discardCertifiedHours).toHaveBeenCalledWith(9, [ 5 ], 'Switch is off for this client', 7));
  });

  it('shows the refusal message and offers nothing on a committed run or an ordinary paycheck', async () => {
    vi.mocked(payrollItemsApi.resetCertifiedPay).mockRejectedValue(new Error('This payroll is final, so certified pay on it can\'t be reset.'));
    const user = userEvent.setup();
    renderControls();
    await user.click(screen.getByRole('button', { name: 'Reset certified pay' }));
    await user.type(screen.getByLabelText('Reason'), 'Try anyway');
    await user.click(screen.getAllByRole('button', { name: 'Reset certified pay' }).at(-1) as HTMLButtonElement);
    expect(await screen.findByText("This payroll is final, so certified pay on it can't be reset.")).toBeTruthy();
    cleanup();

    renderControls({}, { ...payRun, status: 'committed' } as PayPeriod);
    expect(screen.queryByText('Certified pay')).toBeNull();
    cleanup();
    renderControls({ certified_hours: false, certified_hours_entered: false });
    expect(screen.queryByText('Certified pay')).toBeNull();
  });
});
