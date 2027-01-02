// @vitest-environment jsdom
import { MemoryRouter } from 'react-router';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { AdminEmployeeChangeRequestsPage } from './AdminEmployeeChangeRequestsPage';

const apiMocks = vi.hoisted(() => ({ list: vi.fn(), get: vi.fn(), approve: vi.fn(), reject: vi.fn() }));
const filesMocks = vi.hoisted(() => ({ list: vi.fn() }));
vi.mock('@/services/api', () => ({ adminEmployeeChangeRequestsApi: apiMocks }));
vi.mock('@/services/payrollSubmissions', () => ({ adminPayrollSubmissionsApi: filesMocks }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 1, activeCompany: null }) }));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
afterEach(cleanup);

it('says how many raises wait on the pay period files, with a link to each, even when nothing waits here', async () => {
  vi.clearAllMocks();
  apiMocks.list.mockResolvedValue({ data: [] });
  const period = { start_date: '2026-12-14', end_date: '2026-12-27' };
  filesMocks.list.mockResolvedValue({ data: [
    { ...period, id: 31, ref: '2026-12-14_2026-12-27', raises_waiting: 11 },
    { id: 30, ref: '2026-11-30_2026-12-13', start_date: '2026-11-30', end_date: '2026-12-13' },
  ] });
  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  expect(await screen.findByText('11 raises are waiting on the client’s pay period files.')).toBeTruthy();
  const links = screen.getAllByRole('link');
  expect(links).toHaveLength(1);
  expect(links[0].textContent).toMatch(/11 raises to decide/);
  expect(links[0].getAttribute('href')).toBe('/companies/1/payroll-submissions/31#next-step');
  expect(screen.getByText('Nothing is waiting for you.')).toBeTruthy();
  expect(screen.queryByText('Request details')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'See all requests' }));
  await waitFor(() => expect(apiMocks.list).toHaveBeenLastCalledWith({ status: undefined }));
  expect(screen.getByRole<HTMLSelectElement>('combobox', { name: 'Show' }).value).toBe('');
});

it('says nothing about raises when that list can’t be read', async () => {
  vi.clearAllMocks();
  apiMocks.list.mockResolvedValue({ data: [] });
  filesMocks.list.mockRejectedValue(new Error('offline'));
  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  expect(await screen.findByText('Nothing is waiting for you.')).toBeTruthy();
  expect(screen.queryByText(/waiting on the client/)).toBeNull();
});
