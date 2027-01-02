// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ApiError } from '@/services/api';
import { clientTimekeepingKiosksApi, timekeepingKiosksApi } from '@/services/timekeeping-kiosks';
import { clientTimekeepingAssignmentsApi, timekeepingAssignmentsApi } from '@/services/timekeeping-assignments';
import type { Employee } from '@/types';
import { EmployeeTimeClockCard } from './EmployeeTimeClockCard';

vi.mock('@/services/timekeeping-kiosks', () => ({
  clientTimekeepingKiosksApi: { getWorkspace: vi.fn() },
  timekeepingKiosksApi: {
    getWorkspace: vi.fn(), assignWorkerPin: vi.fn(), checkWorkerPin: vi.fn(), configureWorkerCredential: vi.fn(), disableWorkerCredential: vi.fn(), unlockWorkerCredential: vi.fn(),
  },
}));
vi.mock('@/services/timekeeping-assignments', () => ({ clientTimekeepingAssignmentsApi: { getWorkspace: vi.fn() }, timekeepingAssignmentsApi: { getWorkspace: vi.fn(), assignWorker: vi.fn() } }));
vi.mock('@/services/module-switches', () => ({ moduleSwitchesApi: { get: vi.fn() } }));

import { moduleSwitchesApi } from '@/services/module-switches';
import { clientEmployeeTimeClockApi, type EmployeeTimeClockApi } from './employee-time-clock-api';

const employee = { id: 21, company_id: 1, first_name: 'Ana', last_name: 'Cruz', status: 'active' } as Employee;
const credential = { id: 'c1', employee_id: '21', worker_code: '1101', status: 'active' as const, configured_at: '2026-12-01T00:00:00Z', disabled_at: null, locked_until: null, pin_assigned: true };

afterEach(() => { cleanup(); vi.clearAllMocks(); window.location.hash = ''; });

function renderCard(): void {
  render(<FeedbackProvider><MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit /></MemoryRouter></FeedbackProvider>);
}

function pinOnlyWorkspace(appStatus?: 'active' | 'invited' | 'not_invited' | 'inactive'): void {
  vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ modules: [{ key: 'timekeeping.phone_clock', on: true }] } as never);
  vi.mocked(timekeepingKiosksApi.getWorkspace).mockResolvedValue({
    company_id: 1, module_open: true, sites: [], devices: [], settings: { identification_mode: 'pin_only', break_types: [] },
    workers: [{ employee_id: '21', full_name: 'Ana Cruz', status: 'active', credential: null, assigned_sites: [], ...(appStatus ? { employee_app_status: appStatus } : {}) }],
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
    // The only active site is chosen for a worker with none yet.
    expect((screen.getByLabelText('Main') as HTMLInputElement).checked).toBe(true);
    expect(screen.getByLabelText('Let them set it in the app')).toBeTruthy();
    expect(screen.getByLabelText("I'll type one")).toBeTruthy();
    await userEvent.click(screen.getByLabelText("I'll type one"));
    await userEvent.type(screen.getByLabelText('PIN (6–8 digits)'), '482910');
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
    const input = screen.getByLabelText('PIN (6–8 digits)');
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
    const input = screen.getByLabelText('PIN (6–8 digits)') as HTMLInputElement;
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

  it('keeps Generate selected when reloading a worker without app access', async () => {
    pinOnlyWorkspace('inactive');
    const card = (enabled: boolean) => (
      <FeedbackProvider><MemoryRouter><EmployeeTimeClockCard employee={employee} enabled={enabled} canEdit /></MemoryRouter></FeedbackProvider>
    );
    const view = render(card(true));
    await userEvent.click(await screen.findByLabelText('Generate one'));
    view.rerender(card(false));
    view.rerender(card(true));
    expect((await screen.findByLabelText('Generate one') as HTMLInputElement).checked).toBe(true);
  });

  it('confirms when the worker can set their own PIN', async () => {
    pinOnlyWorkspace('active');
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
    expect(await screen.findByLabelText('Worker number')).toBeTruthy();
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
  describe('time hub', () => {
    const site = (id: number, name: string) => ({ id, name, code: null, timezone: 'Pacific/Guam', status: 'active' as const, archived_at: null });
    const catalogWorkspace = (assignment: unknown = null) => ({
      company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 1,
      sites: [site(5, 'Main'), site(6, 'Annex'), { ...site(7, 'Old yard'), status: 'archived' as const }],
      review_groups: [{ id: 3, name: 'Clinic leads', code: null, status: 'active' as const, archived_at: null }],
      work_categories: [{ id: 8, name: 'Front desk', code: null, status: 'active' as const, archived_at: null }],
      schedules: [{ id: 9, name: 'Weekdays', timezone: 'Pacific/Guam', workdays: [1, 2, 3, 4, 5], start_time_minutes: 540, end_time_minutes: 1020, crosses_midnight: false, early_clock_in_minutes: 0, status: 'active' as const, archived_at: null }],
      workers: [{ employee_id: 21, full_name: 'Ana Cruz', status: 'active', assignment, evidence_count: 0 }],
    }) as never;
    const assigned = (extra: Record<string, unknown> = {}) => ({
      id: 1, employee_id: 21, version: 1, status: 'active', assigned_at: '2026-12-01T00:00:00Z', assigned_by_name: null, superseded_at: null,
      flexible_hours: false, schedule: null, review_group: null, sites: [{ ...site(5, 'Main'), is_primary: true }], work_categories: [], ...extra,
    });
    const hubWorkspace = (appStatus: 'active' | 'invited' | 'not_invited' | 'inactive' = 'active'): void => {
      pinOnlyWorkspace(appStatus);
      vi.mocked(timekeepingAssignmentsApi.getWorkspace).mockResolvedValue(catalogWorkspace(assigned()));
    };

    it('says whether the worker can set their own PIN, from the status the server worked out', async () => {
      hubWorkspace('active');
      renderCard();
      expect((await screen.findByTestId('time-clock-app-readiness')).textContent).toContain('My info → Time clock PIN');
      cleanup();
      hubWorkspace('not_invited');
      renderCard();
      expect((await screen.findByTestId('time-clock-app-readiness')).textContent).toContain('Kiosk only for now');
      cleanup();
      // Signed up but switched off or locked: never described as ready to self-set.
      hubWorkspace('inactive');
      renderCard();
      const line = (await screen.findByTestId('time-clock-app-readiness')).textContent ?? '';
      expect((screen.getByLabelText('Let them set it in the app') as HTMLInputElement).disabled).toBe(true);
      expect((screen.getByLabelText("I'll type one") as HTMLInputElement).checked).toBe(true);
      expect(line).toContain('Not available for a self-set PIN');
      expect(line).not.toContain('My info → Time clock PIN');
    });

    it('shows a contractor the real app status and the same PIN choices as an employee', async () => {
      const contractor = { ...employee, employment_type: 'contractor' } as Employee;
      hubWorkspace('not_invited');
      render(<FeedbackProvider><MemoryRouter><EmployeeTimeClockCard employee={contractor} enabled canEdit /></MemoryRouter></FeedbackProvider>);
      expect((await screen.findByTestId('time-clock-app-readiness')).textContent).toContain('Not invited. Kiosk only for now');
      cleanup();
      hubWorkspace('active');
      render(<FeedbackProvider><MemoryRouter><EmployeeTimeClockCard employee={contractor} enabled canEdit /></MemoryRouter></FeedbackProvider>);
      expect((await screen.findByTestId('time-clock-app-readiness')).textContent).toContain('My info → Time clock PIN');
      expect((screen.getByLabelText('Let them set it in the app') as HTMLInputElement).checked).toBe(true);
      expect(screen.getByLabelText("I'll type one")).toBeTruthy();
      expect(screen.getByLabelText('Generate one')).toBeTruthy();
    });

    it('shows no app readiness line when the server sends no status, and makes no extra app request', async () => {
      pinOnlyWorkspace();
      renderCard();
      expect(await screen.findByText('Needs a PIN')).toBeTruthy();
      expect(screen.queryByTestId('time-clock-app-readiness')).toBeNull();
    });

    it('shows pay, sites, review group, categories and schedule on one card with shortcuts', async () => {
      hubWorkspace();
      vi.mocked(timekeepingAssignmentsApi.getWorkspace).mockResolvedValue(catalogWorkspace(assigned({
        sites: [{ ...site(5, 'Main'), is_primary: true }, { ...site(6, 'Annex'), is_primary: false }],
        review_group: { id: 3, name: 'Clinic leads', code: null, status: 'active', archived_at: null },
        work_categories: [{ id: 8, name: 'Front desk', code: null, status: 'active', archived_at: null }],
        flexible_hours: true,
      })));
      render(<FeedbackProvider><MemoryRouter><EmployeeTimeClockCard employee={{ ...employee, employment_type: 'hourly', pay_rate: 18.5 } as Employee} enabled canEdit /></MemoryRouter></FeedbackProvider>);
      expect(await screen.findByText('Main (primary), Annex')).toBeTruthy();
      expect(screen.getByText('Clinic leads')).toBeTruthy();
      expect(screen.getByText('Front desk')).toBeTruthy();
      expect(screen.getByText('Flexible hours')).toBeTruthy();
      expect(screen.getByText(/Hourly · \$18\.50 \/ hour/)).toBeTruthy();
      expect(screen.getByRole('link', { name: 'Review shifts' }).getAttribute('href')).toBe('/timekeeping-review');
      expect(screen.getByRole('link', { name: 'Time clocks → Workers' }).getAttribute('href')).toBe('/timekeeping-kiosks?tab=workers');
    });

    it('saves several sites, a primary site, review group, schedule, categories and flexible hours together', async () => {
      hubWorkspace();
      vi.mocked(timekeepingAssignmentsApi.assignWorker).mockResolvedValue({ assignment: assigned({ sites: [{ ...site(5, 'Main'), is_primary: false }, { ...site(6, 'Annex'), is_primary: true }] }) } as never);
      renderCard();
      await userEvent.click(await screen.findByRole('button', { name: 'Edit sites and schedule' }));
      expect(screen.queryByLabelText(/Old yard/)).toBeNull();
      await userEvent.click(screen.getByLabelText('Annex'));
      await userEvent.selectOptions(screen.getByLabelText('Primary site'), '6');
      await userEvent.selectOptions(screen.getByLabelText('Review group'), '3');
      await userEvent.selectOptions(screen.getByLabelText('Schedule'), '9');
      await userEvent.click(screen.getByLabelText(/Flexible hours/));
      await userEvent.click(screen.getByLabelText('Front desk'));
      await userEvent.click(screen.getByRole('button', { name: 'Save sites and schedule' }));
      await waitFor(() => expect(timekeepingAssignmentsApi.assignWorker).toHaveBeenCalledWith(21, {
        schedule_id: 9, review_group_id: 3, site_ids: [5, 6], primary_site_id: 6, work_category_ids: [8], flexible_hours: true,
      }));
      expect(await screen.findByText('Sites and schedule saved for Ana Cruz.')).toBeTruthy();
      expect(await screen.findByText('Main, Annex (primary)')).toBeTruthy();
    });

    it('starts a worker with no setup on the company’s Flexible hours default, and keeps a saved choice', async () => {
      const flexible = async (saved: ReturnType<typeof assigned> | null, companyDefault: boolean) => {
        pinOnlyWorkspace('active');
        const base = catalogWorkspace(saved ?? assigned()) as unknown as Awaited<ReturnType<typeof timekeepingAssignmentsApi.getWorkspace>>;
        vi.mocked(timekeepingAssignmentsApi.getWorkspace).mockResolvedValue({
          ...base, flexible_hours_default: companyDefault, workers: saved ? base.workers : base.workers.map((row) => ({ ...row, assignment: null })),
        });
        renderCard();
        await userEvent.click(await screen.findByRole('button', { name: /sites and schedule/i }));
        const checked = (screen.getByLabelText(/Flexible hours/) as HTMLInputElement).checked;
        cleanup();
        return checked;
      };
      expect(await flexible(null, true)).toBe(true);
      expect(await flexible(null, false)).toBe(false);
      expect(await flexible(assigned({ flexible_hours: false }), true)).toBe(false);
    });

    it('does not save over a change someone else made while the form was open', async () => {
      hubWorkspace();
      renderCard();
      await userEvent.click(await screen.findByRole('button', { name: 'Edit sites and schedule' }));
      // Meanwhile another operator moves Ana to the Clinic leads group (a new revision).
      vi.mocked(timekeepingAssignmentsApi.getWorkspace).mockResolvedValue(catalogWorkspace(assigned({
        version: 2, review_group: { id: 3, name: 'Clinic leads', code: null, status: 'active', archived_at: null },
      })));
      await userEvent.click(screen.getByLabelText('Annex'));
      await userEvent.click(screen.getByRole('button', { name: 'Save sites and schedule' }));
      expect((await screen.findByRole('status', { name: '' })).textContent).toContain('Someone else changed Ana Cruz’s sites or schedule');
      expect(timekeepingAssignmentsApi.assignWorker).not.toHaveBeenCalled();
      // The form now shows the latest server state, not the edit that would have overwritten it.
      expect((screen.getByLabelText('Review group') as HTMLSelectElement).value).toBe('3');
      expect((screen.getByLabelText('Annex') as HTMLInputElement).checked).toBe(false);

      vi.mocked(timekeepingAssignmentsApi.assignWorker).mockResolvedValue({ assignment: assigned({ version: 3 }) } as never);
      await userEvent.click(screen.getByRole('button', { name: 'Save sites and schedule' }));
      await waitFor(() => expect(timekeepingAssignmentsApi.assignWorker).toHaveBeenCalledWith(21, expect.objectContaining({ review_group_id: 3, site_ids: [5] })));
    });

    it('asks again instead of silently saving a smaller set when a chosen site was archived', async () => {
      hubWorkspace();
      vi.mocked(timekeepingAssignmentsApi.getWorkspace).mockResolvedValue(catalogWorkspace(assigned({
        sites: [{ ...site(5, 'Main'), is_primary: true }, { ...site(6, 'Annex'), is_primary: false }],
      })));
      renderCard();
      await userEvent.click(await screen.findByRole('button', { name: 'Edit sites and schedule' }));
      // Annex is archived by someone else after the form opened; the assignment itself is unchanged.
      const archived = catalogWorkspace(assigned({ sites: [{ ...site(5, 'Main'), is_primary: true }, { ...site(6, 'Annex'), is_primary: false }] })) as unknown as { sites: Array<{ id: number; status: string }> };
      archived.sites = archived.sites.map((row) => (row.id === 6 ? { ...row, status: 'archived' } : row));
      vi.mocked(timekeepingAssignmentsApi.getWorkspace).mockResolvedValue(archived as never);
      await userEvent.click(screen.getByRole('button', { name: 'Save sites and schedule' }));
      expect((await screen.findByRole('status', { name: '' })).textContent).toContain('Annex is no longer active');
      expect(timekeepingAssignmentsApi.assignWorker).not.toHaveBeenCalled();
      expect(screen.queryByLabelText('Annex')).toBeNull();

      vi.mocked(timekeepingAssignmentsApi.assignWorker).mockResolvedValue({ assignment: assigned() } as never);
      await userEvent.click(screen.getByRole('button', { name: 'Save sites and schedule' }));
      await waitFor(() => expect(timekeepingAssignmentsApi.assignWorker).toHaveBeenCalledWith(21, expect.objectContaining({ site_ids: [5], primary_site_id: 5 })));
    });

    it('never submits an empty site list when the only chosen site was archived', async () => {
      hubWorkspace();
      renderCard();
      await userEvent.click(await screen.findByRole('button', { name: 'Edit sites and schedule' }));
      const archived = catalogWorkspace(assigned()) as unknown as { sites: Array<{ id: number; status: string }> };
      archived.sites = archived.sites.map((row) => (row.id === 5 ? { ...row, status: 'archived' } : row));
      vi.mocked(timekeepingAssignmentsApi.getWorkspace).mockResolvedValue(archived as never);
      await userEvent.click(screen.getByRole('button', { name: 'Save sites and schedule' }));
      expect((await screen.findByRole('status', { name: '' })).textContent).toContain('Main is no longer active');
      expect(timekeepingAssignmentsApi.assignWorker).not.toHaveBeenCalled();
      expect((screen.getByRole('button', { name: 'Save sites and schedule' }) as HTMLButtonElement).disabled).toBe(true);
    });

    it('scrolls to itself when the page opens at #time-clock', async () => {
      hubWorkspace();
      window.location.hash = '#time-clock';
      const scroll = vi.fn();
      Element.prototype.scrollIntoView = scroll;
      renderCard();
      await screen.findByText('Needs a PIN');
      await waitFor(() => expect(scroll).toHaveBeenCalledTimes(1));
      expect(document.getElementById('time-clock')).toBeTruthy();
    });

    it('re-aligns #time-clock when async sibling cards mount above it, ignores siblings below, and stops once the user manually scrolls', async () => {
      hubWorkspace();
      window.location.hash = '#time-clock';
      const scroll = vi.fn();
      Element.prototype.scrollIntoView = scroll;

      const renderOverview = (opts: { returned?: boolean; hrTasks?: boolean; payHistory?: boolean }) => (
        <FeedbackProvider>
          <MemoryRouter>
            <main>
              <div data-page-header style={{ position: 'sticky' }} />
              <div className="space-y-6">
                {opts.returned ? <section>Returned items</section> : null}
                {opts.hrTasks ? (
                  <>
                    <section>Onboarding</section>
                    <section>Other HR tasks</section>
                  </>
                ) : null}
                <EmployeeTimeClockCard employee={employee} enabled canEdit />
                {opts.payHistory ? <section>Pay history</section> : null}
              </div>
            </main>
          </MemoryRouter>
        </FeedbackProvider>
      );

      const { rerender } = render(renderOverview({}));

      await screen.findByText('Needs a PIN');
      await waitFor(() => expect(scroll).toHaveBeenCalledTimes(1));

      // Mounting an async sibling below #time-clock should NOT trigger unnecessary re-alignment.
      rerender(renderOverview({ payHistory: true }));
      await act(async () => {
        await new Promise((resolve) => window.setTimeout(resolve, 40));
      });
      expect(scroll).toHaveBeenCalledTimes(1);

      // Async Onboarding / Other HR tasks cards mounting above #time-clock re-align it into view.
      rerender(renderOverview({ hrTasks: true, payHistory: true }));
      await waitFor(() => expect(scroll).toHaveBeenCalledTimes(2));
      expect(scroll).toHaveBeenLastCalledWith({ block: 'start' });

      // Once the user manually scrolls, never hijack scroll when another async card mounts above.
      fireEvent.scroll(window);

      rerender(renderOverview({ returned: true, hrTasks: true, payHistory: true }));
      await act(async () => {
        await new Promise((resolve) => window.setTimeout(resolve, 40));
      });
      expect(scroll).toHaveBeenCalledTimes(2);
    });

    it('re-aligns #time-clock when an existing sibling above grows via ResizeObserver and stops after wheel interaction', async () => {
      hubWorkspace();
      window.location.hash = '#time-clock';
      const scroll = vi.fn();
      Element.prototype.scrollIntoView = scroll;

      let resizeCallback: ResizeObserverCallback | null = null;
      const observed = new Set<Element>();
      const OriginalResizeObserver = globalThis.ResizeObserver;
      class FakeResizeObserver {
        constructor(cb: ResizeObserverCallback) { resizeCallback = cb; }
        observe(el: Element) { observed.add(el); }
        unobserve(el: Element) { observed.delete(el); }
        disconnect() { observed.clear(); }
      }
      vi.stubGlobal('ResizeObserver', FakeResizeObserver);

      try {
        render(
          <FeedbackProvider>
            <MemoryRouter>
              <div className="space-y-6">
                <section data-testid="above-card">Employee app</section>
                <EmployeeTimeClockCard employee={employee} enabled canEdit />
              </div>
            </MemoryRouter>
          </FeedbackProvider>,
        );

        await screen.findByText('Needs a PIN');
        await waitFor(() => expect(scroll).toHaveBeenCalledTimes(1));

        const aboveCard = screen.getByTestId('above-card');
        expect(observed.has(aboveCard)).toBe(true);

        // Simulate the sibling above expanding from 0px to 240px as its async content renders.
        act(() => {
          resizeCallback?.([{ target: aboveCard, contentRect: { height: 240 } } as unknown as ResizeObserverEntry], {} as ResizeObserver);
        });
        await waitFor(() => expect(scroll).toHaveBeenCalledTimes(2));

        // User interacts via wheel — ResizeObserver disconnects and stops re-aligning.
        fireEvent.wheel(window);
        expect(observed.size).toBe(0);
        act(() => {
          resizeCallback?.([{ target: aboveCard, contentRect: { height: 420 } } as unknown as ResizeObserverEntry], {} as ResizeObserver);
        });
        await act(async () => {
          await new Promise((resolve) => window.setTimeout(resolve, 40));
        });
        expect(scroll).toHaveBeenCalledTimes(2);
      } finally {
        vi.stubGlobal('ResizeObserver', OriginalResizeObserver);
      }
    });

    it('hides itself without an error when the server says no (403 or 404)', async () => {
      pinOnlyWorkspace();
      vi.mocked(timekeepingKiosksApi.getWorkspace).mockRejectedValue(new ApiError('Forbidden', 403));
      const { container } = render(<MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit /></MemoryRouter>);
      await waitFor(() => expect(timekeepingKiosksApi.getWorkspace).toHaveBeenCalled());
      await waitFor(() => expect(container.querySelector('#time-clock')).toBeNull());
      expect(screen.queryByRole('alert')).toBeNull();
    });

    it('skips assignments when only paused kiosk access remains', async () => {
      vi.mocked(clientTimekeepingKiosksApi.getWorkspace).mockResolvedValue({ module_open: false } as never);
      const api = clientEmployeeTimeClockApi({ id: 1, manage_client_timekeeping: true });
      render(<MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit audience="client" api={api} /></MemoryRouter>);
      await waitFor(() => expect(clientTimekeepingKiosksApi.getWorkspace).toHaveBeenCalled());
      expect(clientTimekeepingAssignmentsApi.getWorkspace).not.toHaveBeenCalled();
      expect(document.querySelector('#time-clock')).toBeNull();
    });

    it.each([403, 404])('quietly hides a client hub after a %i', async (status) => {
      vi.mocked(clientTimekeepingKiosksApi.getWorkspace).mockRejectedValue(new ApiError('Unavailable', status));
      const api = clientEmployeeTimeClockApi({ id: 1, manage_client_timekeeping: true });
      render(<MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit audience="client" api={api} /></MemoryRouter>);
      await waitFor(() => expect(clientTimekeepingKiosksApi.getWorkspace).toHaveBeenCalled());
      expect(document.querySelector('#time-clock')).toBeNull();
      expect(screen.queryByRole('alert')).toBeNull();
      expect(moduleSwitchesApi.get).not.toHaveBeenCalled();
      expect(timekeepingKiosksApi.getWorkspace).not.toHaveBeenCalled();
      expect(timekeepingAssignmentsApi.getWorkspace).not.toHaveBeenCalled();
    });

    it('renders nothing for the client audience until an adapter is supplied', () => {
      const { container } = render(<MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit audience="client" /></MemoryRouter>);
      expect(container.firstChild).toBeNull();
      expect(moduleSwitchesApi.get).not.toHaveBeenCalled();
      expect(timekeepingKiosksApi.getWorkspace).not.toHaveBeenCalled();
    });

    it('runs every call through a supplied adapter and uses its links', async () => {
      pinOnlyWorkspace('active');
      const kiosks = await timekeepingKiosksApi.getWorkspace();
      const assignments = await timekeepingAssignmentsApi.getWorkspace();
      vi.clearAllMocks();
      const clientApi: EmployeeTimeClockApi = {
        audience: 'client',
        links: { assignments: null, review: '/client/time', workers: null },
        isModuleOn: vi.fn().mockResolvedValue(true),
        getKioskWorkspace: vi.fn().mockResolvedValue(kiosks),
        getAssignmentsWorkspace: vi.fn().mockResolvedValue(assignments),
        assignWorker: vi.fn(),
        assignWorkerPin: vi.fn().mockResolvedValue({ pin: null, mode: 'worker_self_set', credential: { ...credential, pin_self_set_pending: true, pin_assigned: false } }),
        configureWorkerCredential: vi.fn(),
        disableWorkerCredential: vi.fn(),
        unlockWorkerCredential: vi.fn(),
        checkWorkerPin: vi.fn(),
      };
      render(<FeedbackProvider><MemoryRouter><EmployeeTimeClockCard employee={employee} enabled canEdit audience="client" api={clientApi} /></MemoryRouter></FeedbackProvider>);
      await userEvent.click(await screen.findByRole('button', { name: 'Ask worker to set PIN' }));
      await waitFor(() => expect(clientApi.assignWorkerPin).toHaveBeenCalledWith('21', { mode: 'worker_self_set' }));
      expect(screen.getByRole('link', { name: 'Review shifts' }).getAttribute('href')).toBe('/client/time');
      expect(screen.queryByRole('link', { name: 'Time clocks → Workers' })).toBeNull();
      expect(moduleSwitchesApi.get).not.toHaveBeenCalled();
      expect(timekeepingKiosksApi.getWorkspace).not.toHaveBeenCalled();
      expect(timekeepingKiosksApi.assignWorkerPin).not.toHaveBeenCalled();
    });
  });
});
