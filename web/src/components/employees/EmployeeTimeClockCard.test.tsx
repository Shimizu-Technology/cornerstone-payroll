// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { timekeepingKiosksApi } from '@/services/timekeeping-kiosks';
import { timekeepingAssignmentsApi } from '@/services/timekeeping-assignments';
import type { Employee } from '@/types';
import { EmployeeTimeClockCard } from './EmployeeTimeClockCard';

vi.mock('@/services/timekeeping-kiosks', () => ({
  timekeepingKiosksApi: {
    getWorkspace: vi.fn(), assignWorkerPin: vi.fn(), configureWorkerCredential: vi.fn(), disableWorkerCredential: vi.fn(), unlockWorkerCredential: vi.fn(),
  },
}));
vi.mock('@/services/timekeeping-assignments', () => ({ timekeepingAssignmentsApi: { getWorkspace: vi.fn(), assignWorker: vi.fn() } }));
vi.mock('@/services/module-switches', () => ({ moduleSwitchesApi: { get: vi.fn() } }));

import { moduleSwitchesApi } from '@/services/module-switches';

const employee = { id: 21, company_id: 1, first_name: 'Ana', last_name: 'Cruz', status: 'active' } as Employee;
const credential = { id: 'c1', employee_id: '21', worker_code: '1101', status: 'active' as const, configured_at: '2026-12-01T00:00:00Z', disabled_at: null, locked_until: null, pin_assigned: true };

afterEach(() => { cleanup(); vi.clearAllMocks(); });

describe('EmployeeTimeClockCard', () => {
  it('does not request timekeeping APIs when the module is unavailable', () => {
    const { container } = render(<EmployeeTimeClockCard employee={employee} enabled={false} canEdit />);
    expect(container.firstChild).toBeNull();
    expect(timekeepingKiosksApi.getWorkspace).not.toHaveBeenCalled();
    expect(timekeepingAssignmentsApi.getWorkspace).not.toHaveBeenCalled();
  });

  it('checks the company module before requesting timekeeping records', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ modules: [{ key: 'timekeeping.phone_clock', on: false }] } as never);
    const { container } = render(<EmployeeTimeClockCard employee={employee} enabled canEdit />);
    await waitFor(() => expect(moduleSwitchesApi.get).toHaveBeenCalledWith(1));
    expect(timekeepingKiosksApi.getWorkspace).not.toHaveBeenCalled();
    expect(timekeepingAssignmentsApi.getWorkspace).not.toHaveBeenCalled();
    expect(container.firstChild).toBeNull();
  });

  it('offers all PIN choices and hides worker numbers in PIN-only mode', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ modules: [{ key: 'timekeeping.phone_clock', on: true }] } as never);
    vi.mocked(timekeepingKiosksApi.getWorkspace).mockResolvedValue({
      company_id: 1, module_open: true, sites: [], devices: [], settings: { identification_mode: 'pin_only', break_types: [] },
      workers: [{ employee_id: '21', full_name: 'Ana Cruz', status: 'active', credential: null, assigned_sites: [] }],
    });
    vi.mocked(timekeepingAssignmentsApi.getWorkspace).mockResolvedValue({
      company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 1,
      sites: [{ id: 5, name: 'Main', code: null, timezone: 'Pacific/Guam', status: 'active', archived_at: null }],
      review_groups: [], work_categories: [], schedules: [], workers: [{ employee_id: 21, full_name: 'Ana Cruz', status: 'active', assignment: null, evidence_count: 0 }],
    });
    vi.mocked(timekeepingKiosksApi.assignWorkerPin).mockResolvedValue({ pin: '482910', mode: 'generate', credential });
    render(<MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit /></MemoryRouter>);
    expect(await screen.findByText('Needs a PIN')).toBeTruthy();
    expect(screen.queryByText(/Worker number/)).toBeNull();
    expect((screen.getByLabelText('Assign site') as HTMLSelectElement).value).toBe('5');
    expect(screen.getByLabelText('Let them set it in the app')).toBeTruthy();
    expect(screen.getByLabelText("I'll type one")).toBeTruthy();
    await userEvent.click(screen.getByLabelText("I'll type one"));
    await userEvent.type(screen.getByLabelText('6-digit PIN'), '482910');
    await userEvent.click(screen.getByRole('button', { name: 'Save PIN' }));
    await waitFor(() => expect(timekeepingKiosksApi.assignWorkerPin).toHaveBeenCalledWith('21', { mode: 'custom', pin: '482910' }));
  });

  it('uses configureWorkerCredential with worker number and 5-to-8-digit PIN in worker number + PIN mode', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ modules: [{ key: 'timekeeping.phone_clock', on: true }] } as never);
    vi.mocked(timekeepingKiosksApi.getWorkspace).mockResolvedValue({
      company_id: 1, module_open: true, sites: [], devices: [], settings: { identification_mode: 'worker_code_and_pin', break_types: [] },
      workers: [{ employee_id: '21', full_name: 'Ana Cruz', status: 'active', credential, assigned_sites: [] }],
    });
    vi.mocked(timekeepingAssignmentsApi.getWorkspace).mockResolvedValue({
      company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 1,
      sites: [], review_groups: [], work_categories: [], schedules: [], workers: [],
    });
    vi.mocked(timekeepingKiosksApi.configureWorkerCredential).mockResolvedValue({ credential });
    render(<MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit /></MemoryRouter>);
    expect(await screen.findByText(/Worker number/)).toBeTruthy();
    expect(screen.queryByLabelText('Generate one')).toBeNull();
    await userEvent.click(screen.getByLabelText("I'll type one"));
    await userEvent.type(screen.getByLabelText('PIN (4–8 digits)'), '48291');
    await userEvent.click(screen.getByRole('button', { name: 'Save PIN' }));
    await waitFor(() => expect(timekeepingKiosksApi.configureWorkerCredential).toHaveBeenCalledWith('21', { worker_code: '1101', pin: '48291' }));
  });

  it('shows a retryable error when loading fails instead of hiding the card', async () => {
    vi.mocked(moduleSwitchesApi.get).mockRejectedValueOnce(new Error('Temporary outage'));
    render(<MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit /></MemoryRouter>);
    expect(await screen.findByText('Temporary outage')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
  });
});
