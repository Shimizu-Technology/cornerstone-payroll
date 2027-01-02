// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { adminPayrollSubmissionsApi, clientPayrollSubmissionsApi } from '@/services/payrollSubmissions';
import { PayrollPeriodsList } from './PayrollPeriodsList';

const company = vi.hoisted(() => ({ name: undefined as string | undefined }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeOrganizationName: company.name, activeCompanyId: 2, activeCompany: { id: 2, name: 'Harbor Finch Kitchen' } }) }));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/services/payrollSubmissions', () => ({
  clientPayrollSubmissionsApi: { list: vi.fn() },
  adminPayrollSubmissionsApi: { list: vi.fn() },
}));

afterEach(() => { cleanup(); company.name = undefined; });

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

it('tells clients when they sent files and who set the periods up, and staff the same date, without revision numbers', async () => {
  company.name = 'Tasa Bookkeeping';
  const rows = {
    data: [{
      ref: '9', label: 'Nov 2–15, 2026', start_date: '2026-11-02', end_date: '2026-11-15', pay_date: null, status: 'submitted',
      status_label: 'Sent to Cornerstone', client_state: 'files_sent', current_revision: 2, last_submitted_at: '2026-11-17T02:00:00Z',
    }],
    meta: { derives_from_schedule: false },
  } as unknown as Awaited<ReturnType<typeof clientPayrollSubmissionsApi.list>>;
  vi.mocked(clientPayrollSubmissionsApi.list).mockResolvedValue(rows);
  vi.mocked(adminPayrollSubmissionsApi.list).mockResolvedValue(rows);
  render(<MemoryRouter><PayrollPeriodsList audience="client" /></MemoryRouter>);
  const row = await screen.findByRole('link', { name: /Payroll Nov 2 – 15, 2026/ });
  expect(row.textContent).toContain('Pay date set by Tasa Bookkeeping · Sent Nov 17, 12:00 PM Guam time');
  expect(row.textContent).not.toMatch(/Revision|Cornerstone/);
  expect(screen.getByText(/Periods are the pay periods Tasa Bookkeeping has set up\./)).toBeTruthy();
  cleanup();
  render(<MemoryRouter><PayrollPeriodsList audience="staff" /></MemoryRouter>);
  const staffRow = await screen.findByRole('link', { name: /Payroll Nov 2 – 15, 2026/ });
  expect(staffRow.textContent).toContain('Pay date set by Cornerstone · Sent Nov 17, 12:00 PM Guam time');
});

it('says plainly when the firm has put no send-by or approve-by days here, and offers a way to ask', async () => {
  company.name = 'Tasa Bookkeeping';
  const row = {
    ref: '9', label: 'Nov 15 – 28, 2026', start_date: '2026-11-15', end_date: '2026-11-28', pay_date: '2026-12-04', status: 'waiting_for_files',
    status_label: 'Waiting for files', open_for_files: true, opens_on: '2026-11-28',
  };
  vi.mocked(clientPayrollSubmissionsApi.list).mockResolvedValue({ data: [row], meta: { derives_from_schedule: true } } as unknown as Awaited<ReturnType<typeof clientPayrollSubmissionsApi.list>>);
  render(<MemoryRouter><PayrollPeriodsList audience="client" /></MemoryRouter>);
  const note = (await screen.findByRole('heading', { name: 'Send-by and approve-by days' })).closest('section') as HTMLElement;
  expect(note.textContent).toContain('Tasa Bookkeeping hasn’t put send-by or approve-by days here.');
  expect(within(note).getByRole('button', { name: 'Ask Tasa Bookkeeping' })).toBeTruthy();
  cleanup();

  // With the firm's dates on, the dates answer it and the note stays away.
  vi.mocked(clientPayrollSubmissionsApi.list).mockResolvedValue({ data: [{ ...row,
    firm_schedule: { files_due_on: '2026-11-30', approval_due_on: '2026-12-02', pay_date: '2026-12-04', files_due_overridden: false, approval_due_overridden: false, warnings: [] } }],
  meta: { derives_from_schedule: true } } as unknown as Awaited<ReturnType<typeof clientPayrollSubmissionsApi.list>>);
  render(<MemoryRouter><PayrollPeriodsList audience="client" /></MemoryRouter>);
  await screen.findByRole('link', { name: /Payroll Nov 15 – 28, 2026/ });
  expect(screen.queryByRole('heading', { name: 'Send-by and approve-by days' })).toBeNull();
});
