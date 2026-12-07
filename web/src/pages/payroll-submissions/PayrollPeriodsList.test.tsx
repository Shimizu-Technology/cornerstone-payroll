// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { clientPayrollSubmissionsApi } from '@/services/payrollSubmissions';
import { PayrollPeriodsList } from './PayrollPeriodsList';

vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({}) }));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/services/payrollSubmissions', () => ({
  clientPayrollSubmissionsApi: { list: vi.fn() },
  adminPayrollSubmissionsApi: { list: vi.fn() },
}));

afterEach(cleanup);

it('shows outstanding file requests alongside the finalized status', async () => {
  vi.mocked(clientPayrollSubmissionsApi.list).mockResolvedValue({
    data: [{
      ref: '9', label: 'Nov 2–15, 2026', start_date: '2026-11-02', end_date: '2026-11-15', pay_date: '2026-11-20', status: 'in_review',
      status_label: 'Requested files outstanding', client_payroll_status: 'committed',
    }],
    meta: { derives_from_schedule: true },
  } as Awaited<ReturnType<typeof clientPayrollSubmissionsApi.list>>);
  render(<MemoryRouter><PayrollPeriodsList audience="client" /></MemoryRouter>);
  const row = await screen.findByRole('link', { name: /Payroll Nov 2 – 15, 2026/ });
  expect(within(row).getByText('Finalized')).toBeTruthy();
  expect(within(row).getByText('Requested files outstanding')).toBeTruthy();
});

it('lists firm schedule dates only when the server sends them', async () => {
  vi.mocked(clientPayrollSubmissionsApi.list).mockResolvedValue({
    data: [
      {
        ref: '10', label: 'Nov 29 – Dec 12, 2026', start_date: '2026-11-29', end_date: '2026-12-12', pay_date: '2026-12-18', status: 'waiting_for_files',
        status_label: 'Waiting for files', open_for_files: true, opens_on: '2026-12-12',
        firm_schedule: { files_due_on: '2026-12-14', approval_due_on: '2026-12-16', pay_date: '2026-12-18', files_due_overridden: false, approval_due_overridden: false, warnings: [] },
      },
      {
        ref: '9', label: 'Nov 15 – 28, 2026', start_date: '2026-11-15', end_date: '2026-11-28', pay_date: '2026-12-04', status: 'waiting_for_files',
        status_label: 'Waiting for files', open_for_files: true, opens_on: '2026-11-28',
      },
    ],
    meta: { derives_from_schedule: true },
  } as Awaited<ReturnType<typeof clientPayrollSubmissionsApi.list>>);
  render(<MemoryRouter><PayrollPeriodsList audience="client" /></MemoryRouter>);
  const withFirm = await screen.findByRole('link', { name: /Payroll Nov 29 – Dec 12, 2026/ });
  expect(within(withFirm).getByText('Firm schedule: Files due Dec 14, 2026 · Approve by Dec 16, 2026 · Pay date Dec 18, 2026')).toBeTruthy();
  const withoutFirm = screen.getByRole('link', { name: /Payroll Nov 15 – 28, 2026/ });
  expect(within(withoutFirm).queryByText(/Firm schedule/)).toBeNull();
});
