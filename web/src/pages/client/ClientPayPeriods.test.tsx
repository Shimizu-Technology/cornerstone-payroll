// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { clientPayPeriodsApi } from '@/services/api';
import { ClientPayPeriods } from './ClientPayPeriods';

vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/services/api', () => ({ clientPayPeriodsApi: { list: vi.fn() } }));
const navigateSpy = vi.hoisted(() => vi.fn());
vi.mock('react-router', async (importOriginal) => ({ ...(await importOriginal<typeof import('react-router')>()), useNavigate: () => navigateSpy }));

afterEach(cleanup);

it('shows an unset pay date and preserves the Locked label for QuickBooks history', async () => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValue({
    open_period: {
      ref: '2026-11-01_2026-11-15',
      start_date: '2026-11-01',
      end_date: '2026-11-15',
      pay_date: null,
      client_payroll_status: 'preparing',
    },
    pay_periods: [{
      id: 19, key: 'imported:19', record_type: 'imported', status: 'locked',
      start_date: '2026-10-16', end_date: '2026-10-31', pay_date: '2026-11-05',
      source: { label: 'QuickBooks import' },
    }],
  } as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
  render(<MemoryRouter initialEntries={['/companies/2/pay-runs']}>
    <Routes><Route path="/companies/:companyId/pay-runs" element={<ClientPayPeriods />} /></Routes>
  </MemoryRouter>);
  expect(await screen.findByText(/Pay date to be set/)).toBeTruthy();
  const row = screen.getByRole('row', { name: /Oct 16 – 31, 2026/ });
  expect(within(row).getByText('Locked')).toBeTruthy();
  expect(within(row).getByText('Oct 16 – 31, 2026')).toBeTruthy();

  fireEvent.change(screen.getByPlaceholderText('Search pay periods...'), { target: { value: 'Oct 16 - 31, 2026' } });
  expect(screen.getByRole('row', { name: /Oct 16 – 31, 2026/ })).toBeTruthy();
});

it('has no Source column, and the row and its View button each open the payroll once', async () => {
  navigateSpy.mockClear();
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValue({
    open_period: null,
    pay_periods: [{
      id: 31, key: 'native:31', record_type: 'native', status: 'committed', run_purpose: 'regular',
      start_date: '2026-11-16', end_date: '2026-11-30', pay_date: '2026-12-05',
      employee_count: 8, total_gross: 12000, total_net: 9800, source: { label: 'Cornerstone' },
    }],
  } as unknown as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
  render(<MemoryRouter initialEntries={['/companies/2/pay-runs']}>
    <Routes><Route path="/companies/:companyId/pay-runs" element={<ClientPayPeriods />} /></Routes>
  </MemoryRouter>);

  const row = await screen.findByRole('row', { name: /Nov 16 – 30, 2026/ });
  expect(screen.queryByRole('columnheader', { name: 'Source' })).toBeNull();
  expect(screen.queryByText('Cornerstone')).toBeNull();
  expect(screen.queryByText('Source')).toBeNull();

  fireEvent.click(within(row).getByText('$9,800.00'));
  expect(navigateSpy).toHaveBeenCalledTimes(1);
  expect(navigateSpy.mock.calls[0][0]).toContain('/companies/2/pay-runs/31');
  fireEvent.click(within(row).getByRole('button', { name: 'View' }));
  expect(navigateSpy).toHaveBeenCalledTimes(2);
});

it('displays a purpose badge for non-regular pay runs and omits it for regular runs', async () => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValue({
    open_period: {
      ref: '2026-12-01_2026-12-15',
      start_date: '2026-12-01',
      end_date: '2026-12-15',
      pay_date: '2026-12-20',
      client_payroll_status: 'preparing', client_state: 'not_started', pay_date_expected: true,
    },
    pay_periods: [
      {
        id: 21, key: 'native:21', record_type: 'native', status: 'committed', run_purpose: 'bonus',
        start_date: '2026-12-01', end_date: '2026-12-15', pay_date: '2026-12-06',
        employee_count: 4, total_gross: 5000, total_net: 4100,
        source: { label: 'Cornerstone' },
      },
      {
        id: 22, key: 'native:22', record_type: 'native', status: 'committed', run_purpose: 'regular',
        start_date: '2026-11-16', end_date: '2026-11-30', pay_date: '2026-12-05',
        employee_count: 8, total_gross: 12000, total_net: 9800,
        source: { label: 'Cornerstone' },
      },
    ],
  } as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);

  render(<MemoryRouter initialEntries={['/companies/2/pay-runs']}>
    <Routes><Route path="/companies/:companyId/pay-runs" element={<ClientPayPeriods />} /></Routes>
  </MemoryRouter>);

  expect(await screen.findByText('Expected pay date Dec 20, 2026 · Not started yet')).toBeTruthy();
  expect(screen.getByText('Your payroll firm hasn’t started this payroll yet. The pay date is set when they do.')).toBeTruthy();
  expect(screen.queryByText(/Being prepared/)).toBeNull();

  const bonusRow = await screen.findByRole('row', { name: /Dec 1 – 15, 2026/ });
  expect(within(bonusRow).getByText('Bonus')).toBeTruthy();

  const regularRow = screen.getByRole('row', { name: /Nov 16 – 30, 2026/ });
  expect(within(regularRow).queryByText('Regular')).toBeNull();
  expect(within(regularRow).queryByText('Bonus')).toBeNull();
});
