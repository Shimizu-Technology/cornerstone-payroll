// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ClientMissingCheck } from './ClientMissingCheck';

const apiMocks = vi.hoisted(() => ({ list: vi.fn(), get: vi.fn(), submission: vi.fn() }));
vi.mock('@/services/api', () => ({ clientPayPeriodsApi: { list: apiMocks.list, get: apiMocks.get } }));
vi.mock('@/services/payrollSubmissions', () => ({ clientPayrollSubmissionsApi: { get: apiMocks.submission } }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ user: { id: 7 }, isClientViewer: false }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 3, activeOrganizationName: 'Tasa Bookkeeping' }) }));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <h1>{title}</h1> }));

const row = (id: number, payDate: string, extra: Record<string, unknown> = {}) => ({
  id, key: `native:${id}`, record_type: 'native', status: 'committed', correction_status: null, test_workspace_role: null,
  start_date: '2026-12-14', end_date: '2026-12-27', pay_date: payDate, ...extra,
});

const payday = (id: number) => ({
  id, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31', status: 'committed',
  payroll_items: [{ id: 1, employee_name: 'Mia Sample', payment_method: 'paper_check', effective_check_date: '2026-12-31' }],
});

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(new Date('2027-01-02T00:00:00Z'));
  apiMocks.list.mockReset();
  apiMocks.get.mockReset().mockImplementation((id: number) => Promise.resolve({ pay_period: payday(id) }));
  apiMocks.submission.mockReset().mockResolvedValue({ data: { thread_id: 44 } });
});
afterEach(() => { cleanup(); vi.useRealTimers(); });

const renderPage = () => render(<MemoryRouter><ClientMissingCheck /></MemoryRouter>);
const paydayOptions = () => Array.from((screen.getByLabelText('Which payday?') as HTMLSelectElement).options).map(option => option.textContent);

it('lists finished paydays from the register, newest first, and opens the newest', async () => {
  apiMocks.list.mockResolvedValue({ pay_periods: [
    row(90, '2026-12-31'),
    row(80, '2026-12-17'),
    row(70, '2026-12-03', { record_type: 'imported', status: 'locked' }),
  ] });
  renderPage();

  expect(await screen.findByLabelText('Who?')).toBeTruthy();
  expect(apiMocks.list).toHaveBeenCalledWith(expect.objectContaining({ register_eligible: true, source: 'cornerstone', sort: 'pay_date', direction: 'desc' }));
  expect(paydayOptions()).toEqual(['Dec 31, 2026 payday, for Dec 14 – 27, 2026', 'Dec 17, 2026 payday, for Dec 14 – 27, 2026']);
  expect(apiMocks.get).toHaveBeenCalledWith(90, 3);
  fireEvent.change(screen.getByLabelText('Who?'), { target: { value: '1' } });
  expect(screen.getByText('Paper check')).toBeTruthy();
});

it("lists a practice copy's copied paydays", async () => {
  apiMocks.list.mockResolvedValue({ pay_periods: [row(60, '2026-11-19', { status: 'calculated', test_workspace_role: 'baseline' })] });
  renderPage();

  expect(await screen.findByLabelText('Who?')).toBeTruthy();
  expect(paydayOptions()).toEqual(['Nov 19, 2026 payday, for Dec 14 – 27, 2026']);
  expect(apiMocks.get).toHaveBeenCalledWith(60, 3);
});

it('says so when there are no finished paydays yet', async () => {
  apiMocks.list.mockResolvedValue({ pay_periods: [] });
  renderPage();

  expect(await screen.findByText('There are no finished paydays yet, so no checks or deposits have gone out.')).toBeTruthy();
  expect(screen.queryByLabelText('Which payday?')).toBeNull();
});

it("says when the list or a payday didn't load, and tries the payday again", async () => {
  apiMocks.list.mockRejectedValueOnce(new Error('offline'));
  renderPage();
  expect((await screen.findByRole('alert')).textContent).toContain("This page didn't load.");
  cleanup();

  apiMocks.list.mockResolvedValue({ pay_periods: [row(90, '2026-12-31')] });
  apiMocks.get.mockRejectedValueOnce(new Error('offline'));
  renderPage();
  expect((await screen.findByRole('alert')).textContent).toContain("This payday didn't load.");
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
  expect(await screen.findByLabelText('Who?')).toBeTruthy();
  expect(apiMocks.get).toHaveBeenCalledTimes(2);
});
