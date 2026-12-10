// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ApiError } from '@/services/api';
import { timekeepingKiosksApi } from '@/services/timekeeping-kiosks';
import { timekeepingAssignmentsApi } from '@/services/timekeeping-assignments';
import type { Employee } from '@/types';
import { EmployeeTimeClockCard } from './EmployeeTimeClockCard';

vi.mock('@/services/timekeeping-kiosks', () => ({
  timekeepingKiosksApi: {
    getWorkspace: vi.fn(), assignWorkerPin: vi.fn(), checkWorkerPin: vi.fn(), configureWorkerCredential: vi.fn(), disableWorkerCredential: vi.fn(), unlockWorkerCredential: vi.fn(),
  },
}));
vi.mock('@/services/timekeeping-assignments', () => ({ timekeepingAssignmentsApi: { getWorkspace: vi.fn(), assignWorker: vi.fn() } }));
vi.mock('@/services/module-switches', () => ({ moduleSwitchesApi: { get: vi.fn() } }));

import { moduleSwitchesApi } from '@/services/module-switches';

const employee = { id: 21, company_id: 1, first_name: 'Ana', last_name: 'Cruz', status: 'active' } as Employee;
const credential = { id: 'c1', employee_id: '21', worker_code: '1101', status: 'active' as const, configured_at: '2026-12-01T00:00:00Z', disabled_at: null, locked_until: null, pin_assigned: true };

afterEach(() => { cleanup(); vi.clearAllMocks(); });

function renderCard(): void {
  render(<FeedbackProvider><MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit /></MemoryRouter></FeedbackProvider>);
}

function pinOnlyWorkspace(): void {
  vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ modules: [{ key: 'timekeeping.phone_clock', on: true }] } as never);
  vi.mocked(timekeepingKiosksApi.getWorkspace).mockResolvedValue({
    company_id: 1, module_open: true, sites: [], devices: [], settings: { identification_mode: 'pin_only', break_types: [] },
    workers: [{ employee_id: '21', full_name: 'Ana Cruz', status: 'active', credential: null, assigned_sites: [] }],
  });
  vi.mocked(timekeepingAssignmentsApi.getWorkspace).mockResolvedValue({
    company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 1,
    sites: [], review_groups: [], work_categories: [], schedules: [], workers: [],
  });
}

const IN_USE = 'That PIN is already in use at this company. Pick a different one.';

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
    vi.mocked(timekeepingKiosksApi.assignWorkerPin).mockResolvedValue({ pin: null, mode: 'custom', credential });
    vi.mocked(timekeepingKiosksApi.checkWorkerPin).mockResolvedValue({ available: true });
    renderCard();
    expect(await screen.findByText('Needs a PIN')).toBeTruthy();
    expect(screen.queryByText(/Worker number/)).toBeNull();
    expect((screen.getByLabelText('Assign site') as HTMLSelectElement).value).toBe('5');
    expect(screen.getByLabelText('Let them set it in the app')).toBeTruthy();
    expect(screen.getByLabelText("I'll type one")).toBeTruthy();
    await userEvent.click(screen.getByLabelText("I'll type one"));
    await userEvent.type(screen.getByLabelText('6-digit PIN'), '482910');
    await waitFor(() => expect((screen.getByRole('button', { name: 'Save PIN' }) as HTMLButtonElement).disabled).toBe(false));
    await userEvent.click(screen.getByRole('button', { name: 'Save PIN' }));
    await waitFor(() => expect(timekeepingKiosksApi.assignWorkerPin).toHaveBeenCalledWith('21', { mode: 'custom', pin: '482910' }));
    expect(timekeepingKiosksApi.checkWorkerPin).toHaveBeenCalledWith('21', '482910');
    expect(await screen.findByText('PIN saved for Ana Cruz.')).toBeTruthy();
  });

  it('says why a typed PIN can’t be used and keeps Save off, before and after saving', async () => {
    pinOnlyWorkspace();
    vi.mocked(timekeepingKiosksApi.checkWorkerPin).mockImplementation(async (_id, pin) => (pin === '482910'
      ? { available: false, code: 'pin_in_use', error: IN_USE }
      : { available: true }));
    vi.mocked(timekeepingKiosksApi.assignWorkerPin).mockRejectedValue(new ApiError(IN_USE, 422, undefined, { code: 'pin_in_use', error: IN_USE }));
    renderCard();
    await userEvent.click(await screen.findByLabelText("I'll type one"));
    const input = screen.getByLabelText('6-digit PIN');
    const save = screen.getByRole('button', { name: 'Save PIN' }) as HTMLButtonElement;

    await userEvent.type(input, '482910');
    expect(await screen.findByText(IN_USE)).toBeTruthy();
    expect(save.disabled).toBe(true);

    // The server checks again on save; a PIN taken in between shows the same reason.
    await userEvent.clear(input);
    await userEvent.type(input, '111111');
    await waitFor(() => expect(save.disabled).toBe(false));
    await userEvent.click(save);
    expect(await screen.findByText(IN_USE)).toBeTruthy();
    expect(save.disabled).toBe(true);
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('locks the typed PIN while saving', async () => {
    pinOnlyWorkspace();
    vi.mocked(timekeepingKiosksApi.checkWorkerPin).mockResolvedValue({ available: true });
    let finish!: (value: Awaited<ReturnType<typeof timekeepingKiosksApi.assignWorkerPin>>) => void;
    vi.mocked(timekeepingKiosksApi.assignWorkerPin).mockReturnValue(new Promise((resolve) => { finish = resolve; }));
    renderCard();
    await userEvent.click(await screen.findByLabelText("I'll type one"));
    const input = screen.getByLabelText('6-digit PIN') as HTMLInputElement;
    expect(input.getAttribute('autocomplete')).toBe('off');
    await userEvent.type(input, '739184');
    const save = screen.getByRole('button', { name: 'Save PIN' }) as HTMLButtonElement;
    await waitFor(() => expect(save.disabled).toBe(false));
    await userEvent.click(save);
    await waitFor(() => expect(input.readOnly).toBe(true));
    finish({ pin: null, mode: 'custom', credential });
    expect(await screen.findByText('PIN saved for Ana Cruz.')).toBeTruthy();
    expect(input.readOnly).toBe(false);
  });

  it('confirms when the worker can set their own PIN', async () => {
    pinOnlyWorkspace();
    vi.mocked(timekeepingKiosksApi.assignWorkerPin).mockResolvedValue({
      pin: null, mode: 'worker_self_set', credential: { ...credential, pin_assigned: false, pin_self_set_pending: true },
    });
    renderCard();
    await userEvent.click(await screen.findByRole('button', { name: 'Ask worker to set PIN' }));
    await waitFor(() => expect(timekeepingKiosksApi.assignWorkerPin).toHaveBeenCalledWith('21', { mode: 'worker_self_set' }));
    expect(await screen.findByText('Ana Cruz can now set their PIN in the employee app.')).toBeTruthy();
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
    renderCard();
    expect(await screen.findByText(/Worker number/)).toBeTruthy();
    expect(screen.queryByLabelText('Generate one')).toBeNull();
    await userEvent.click(screen.getByLabelText("I'll type one"));
    await userEvent.type(screen.getByLabelText('PIN (4–8 digits)'), '48291');
    await userEvent.click(screen.getByRole('button', { name: 'Save PIN' }));
    await waitFor(() => expect(timekeepingKiosksApi.configureWorkerCredential).toHaveBeenCalledWith('21', { worker_code: '1101', pin: '48291' }));
    expect(timekeepingKiosksApi.checkWorkerPin).not.toHaveBeenCalled();
    expect(await screen.findByText('PIN saved for Ana Cruz.')).toBeTruthy();
  });

  it('shows a retryable error when loading fails instead of hiding the card', async () => {
    vi.mocked(moduleSwitchesApi.get).mockRejectedValueOnce(new Error('Temporary outage'));
    render(<MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit /></MemoryRouter>);
    expect(await screen.findByText('Temporary outage')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
  });
});
