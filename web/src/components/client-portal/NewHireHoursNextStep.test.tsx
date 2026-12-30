// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { NewHireHoursNextStep } from './NewHireHoursNextStep';

const mocks = vi.hoisted(() => ({ list: vi.fn(), get: vi.fn() }));
vi.mock('@/services/payrollSubmissions', () => ({ clientPayrollSubmissionsApi: { list: mocks.list, get: mocks.get } }));

const summary = { ref: '9', id: 9, start_date: '2026-12-14', end_date: '2026-12-27', label: 'Dec 14 – 27, 2026', pay_date: '2027-01-01', accepts_files: true, open_for_files: true };
const detail = (extra: Record<string, unknown> = {}) => ({ data: { ...summary, allowed_actions: ['submit', 'message'], submissions: [], ...extra } });
beforeEach(() => {
  vi.clearAllMocks();
  mocks.list.mockResolvedValue({ data: [summary], meta: { derives_from_schedule: false } });
  mocks.get.mockResolvedValue(detail());
});
afterEach(cleanup);
const mount = () => render(<MemoryRouter><NewHireHoursNextStep name="Paul Sample" /></MemoryRouter>);

it('asks whether the new hire already worked and links to the open payday on a New hire row', async () => {
  mount();
  const link = await screen.findByRole('link', { name: 'Send Paul Sample’s hours for the Jan 1, 2027 payday' });
  expect(link.getAttribute('href')).toBe('/payroll-files/9?add=new_hire&name=Paul%20Sample');
  expect(screen.getByText('Did Paul Sample already work?')).toBeTruthy();
});

it('says nothing when what was sent for that payday already has a New hire row for them', async () => {
  mocks.get.mockResolvedValue(detail({ submissions: [{ id: 3, current: true, changes: [{ kind: 'new_hire', name: ' paul sample ', hours: '12' }] }] }));
  mount();
  await waitFor(() => expect(mocks.get).toHaveBeenCalled());
  await new Promise(resolve => setTimeout(resolve, 0));
  expect(screen.queryByText(/already work/)).toBeNull();
});

it('says nothing when no payday takes files from this login now', async () => {
  mocks.get.mockResolvedValue(detail({ allowed_actions: ['message'] }));
  const { unmount } = mount();
  await waitFor(() => expect(mocks.get).toHaveBeenCalled());
  await new Promise(resolve => setTimeout(resolve, 0));
  expect(screen.queryByText(/already work/)).toBeNull();
  unmount();
  mocks.list.mockResolvedValue({ data: [{ ...summary, open_for_files: false }], meta: { derives_from_schedule: false } });
  mocks.get.mockClear();
  mount();
  await waitFor(() => expect(mocks.list).toHaveBeenCalledTimes(2));
  await new Promise(resolve => setTimeout(resolve, 0));
  expect(mocks.get).not.toHaveBeenCalled();
  expect(screen.queryByText(/already work/)).toBeNull();
});
