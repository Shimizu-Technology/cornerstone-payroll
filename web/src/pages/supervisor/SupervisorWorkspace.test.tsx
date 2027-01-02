// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import SupervisorWorkspace from '@/pages/supervisor/SupervisorWorkspace';
import api from '@/services/api';
import { supervisorKioskPinHelpApi } from '@/services/timekeeping-kiosk-pins';
import { timekeepingLocationRulesApi } from '@/services/timekeeping-location-rules';
import { timekeepingRolesAccessApi } from '@/services/timekeeping-roles-access';
import { supervisorStatementsApi, type StatementsHelp } from '@/services/timekeeping-statements';

const signOut = vi.fn();
const authUser = vi.hoisted(() => ({ value: { name: 'Sam Supervisor', employee_app_url: null as string | null } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: authUser.value, signOut }) }));
vi.mock('@/pages/TimekeepingShiftReview', () => ({
  default: function ReviewPage({ audience }: { audience: string }) {
    const { search } = useLocation();
    return <p data-search={search}>Review page for {audience}</p>;
  },
}));
vi.mock('@/pages/TimekeepingLeave', () => ({
  default: ({ audience, leaveApi }: { audience: string; leaveApi: unknown }) => (
    <p>Leave page for {audience}{leaveApi ? ' with its own API' : ''}</p>
  ),
}));
vi.mock('@/pages/TimekeepingToday', () => ({
  default: ({ audience, todayApi }: { audience: string; todayApi: unknown }) => (
    <p>Today page for {audience}{todayApi === supervisorApis.today ? ' via supervisor API' : ''}</p>
  ),
}));
vi.mock('@/pages/TimekeepingWorkforceExports', () => ({
  default: ({ audience, exportsApi }: { audience: string; exportsApi: unknown }) => (
    <p>Hours page for {audience}{exportsApi === supervisorApis.exports ? ' via supervisor API' : ''}</p>
  ),
}));
vi.mock('@/pages/TimekeepingActivityHistory', () => ({
  default: ({ audience, historyApi }: { audience: string; historyApi: unknown }) => (
    <p>Activity page for {audience}{historyApi === supervisorApis.history ? ' via supervisor API' : ''}</p>
  ),
}));
const supervisorApis = vi.hoisted(() => ({ exports: { tag: 'exports' }, history: { tag: 'history' }, today: { tag: 'today' } }));
vi.mock('@/services/timekeeping-workforce-exports', () => ({ supervisorWorkforceExportsApi: supervisorApis.exports }));
vi.mock('@/services/timekeeping-activity-history', () => ({ supervisorActivityHistoryApi: supervisorApis.history }));
vi.mock('@/services/timekeeping-today', () => ({ supervisorTimekeepingTodayApi: supervisorApis.today }));
vi.mock('@/services/timekeeping-roles-access', async () => {
  const actual = await vi.importActual<typeof import('@/services/timekeeping-roles-access')>('@/services/timekeeping-roles-access');
  return {
    ...actual,
    timekeepingRolesAccessApi: {
      getAdminGuide: vi.fn(),
      getSupervisorGuide: vi.fn(),
      getSupervisorContext: vi.fn(),
      inviteTimeSupervisor: vi.fn(),
    },
  };
});

vi.mock('@/services/timekeeping-location-rules', async () => {
  const actual = await vi.importActual<typeof import('@/services/timekeeping-location-rules')>('@/services/timekeeping-location-rules');
  return { ...actual, timekeepingLocationRulesApi: { ...actual.timekeepingLocationRulesApi, getForSupervisor: vi.fn() } };
});

vi.mock('@/services/timekeeping-kiosk-pins', async () => {
  const actual = await vi.importActual<typeof import('@/services/timekeeping-kiosk-pins')>('@/services/timekeeping-kiosk-pins');
  return { ...actual, supervisorKioskPinHelpApi: { getHelp: vi.fn(), unlock: vi.fn(), reset: vi.fn() } };
});

vi.mock('@/services/timekeeping-statements', async () => {
  const actual = await vi.importActual<typeof import('@/services/timekeeping-statements')>('@/services/timekeeping-statements');
  return { ...actual, supervisorStatementsApi: { getHelp: vi.fn(), getWorker: vi.fn(), send: vi.fn(), dismiss: vi.fn() } };
});

const NO_STUB_REQUESTS: StatementsHelp = {
  scope: 'review_groups', review_groups_assigned: true, open_request_count: 0, requests: [], workers: [],
  limits: { link_hours: 72, uses_per_link: 3, sends_per_worker_per_day: 10, sends_per_statement_per_day: 3 },
};

function renderAt(path: string) {
  return render(<MemoryRouter initialEntries={[path]}><SupervisorWorkspace /></MemoryRouter>);
}

describe('SupervisorWorkspace', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    vi.mocked(supervisorKioskPinHelpApi.getHelp).mockResolvedValue({
      scope: 'review_groups', review_groups_assigned: true, module_open: true, can_reset: true, identification_mode: 'worker_code_and_pin', kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false }, locked_count: 0, workers: [],
    });
    vi.mocked(supervisorStatementsApi.getHelp).mockResolvedValue(NO_STUB_REQUESTS);
    authUser.value = { name: 'Sam Supervisor', employee_app_url: null };
    api.setActiveCompanyId(null);
  });
  afterEach(cleanup);

  it('opens team review for the first company and links to the same identity’s employee view', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Harbor Finch Kitchen', demo: true, leave_requests_available: true }, { id: 15, name: 'Second Kitchen', demo: true, leave_requests_available: true }],
      employee_app_url: 'https://harbor.example.test',
    });
    renderAt('/supervisor');
    expect(await screen.findByText('Review page for supervisor')).toBeTruthy();
    expect(api.getActiveCompanyId()).toBe(14);
    expect(screen.getByRole('link', { name: 'My employee view' }).getAttribute('href')).toBe('https://harbor.example.test');

    fireEvent.change(screen.getByLabelText('Company'), { target: { value: '15' } });
    await waitFor(() => expect(api.getActiveCompanyId()).toBe(15));

    const nav = screen.getByRole('navigation', { name: 'Supervisor' });
    expect(nav.hasAttribute('data-scroll-row')).toBe(false);
    expect(nav.contains(screen.getByRole('link', { name: 'Location rules' }))).toBe(true);
    expect(nav.contains(screen.getByLabelText('Company'))).toBe(false);

    // On a phone the less-used pages wait behind one button.
    expect(screen.getByRole('link', { name: 'Location rules' }).className).toContain('max-sm:hidden');
    expect(screen.getByRole('link', { name: 'Team hours' }).className).not.toContain('max-sm:hidden');
    const more = screen.getByRole('button', { name: 'More pages' });
    // What it opens comes after it, so Tab and a swipe go on to those pages.
    expect(more.compareDocumentPosition(screen.getByRole('link', { name: 'Activity' })) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(document.getElementById(more.getAttribute('aria-controls') ?? '')?.contains(screen.getByRole('link', { name: 'Activity' }))).toBe(true);
    fireEvent.click(more);
    expect(screen.getByRole('link', { name: 'Location rules' }).className).not.toContain('max-sm:hidden');

    fireEvent.click(screen.getByRole('link', { name: 'Leave requests' }));
    expect(await screen.findByText('Leave page for supervisor with its own API')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'More pages' }).getAttribute('aria-expanded')).toBe('false');

    cleanup();
    expect(api.getActiveCompanyId()).toBeNull();
  });

  it('hides Leave requests and Today, and sends their paths back to review, where the server offers neither', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 21, name: 'Real Kitchen', demo: false, leave_requests_available: false, today_available: false }],
      employee_app_url: null,
    });
    renderAt('/supervisor/leave');
    expect(await screen.findByText('Review page for supervisor')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Leave requests' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Today' })).toBeNull();
    expect(screen.queryByText(/Leave page for/)).toBeNull();
    expect(screen.getByRole('link', { name: 'Review shifts' })).toBeTruthy();

    cleanup();
    renderAt('/supervisor/today');
    expect(await screen.findByText('Review page for supervisor')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Today' })).toBeNull();
    expect(screen.queryByText(/Today page for/)).toBeNull();
  });

  it('lands on Today, keeps Review shifts one tap away, and sends a filtered review link straight to review', async () => {
    // A real company with only the phone clock on: Today is open, the Phase 3 pages are not.
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 21, name: 'Real Kitchen', demo: false, leave_requests_available: false, today_available: true, statements_available: false }],
      employee_app_url: null,
    });
    renderAt('/supervisor');
    expect(await screen.findByText('Today page for supervisor via supervisor API')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Leave requests' })).toBeNull();
    expect(screen.getByRole('link', { name: 'Review shifts' }).getAttribute('href')).toBe('/supervisor/shifts');
    fireEvent.click(screen.getByRole('link', { name: 'Review shifts' }));
    expect(await screen.findByText('Review page for supervisor')).toBeTruthy();

    cleanup();
    renderAt('/supervisor?status=pending');
    expect((await screen.findByText('Review page for supervisor')).getAttribute('data-search')).toBe('?status=pending');
  });

  it('opens Today, team hours, and activity through the supervisor API (#881, #883)', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Harbor Finch Kitchen', demo: true, today_available: true }],
      employee_app_url: null,
    });
    renderAt('/supervisor/hours');
    expect(await screen.findByText('Hours page for supervisor via supervisor API')).toBeTruthy();
    const nav = screen.getByRole('navigation', { name: 'Supervisor' });
    expect(['Today', 'Review shifts', 'Team hours', 'Activity', 'Roles & access'].map((name) => nav.contains(screen.getByRole('link', { name })))).toEqual([true, true, true, true, true]);

    fireEvent.click(screen.getByRole('link', { name: 'Today' }));
    expect(await screen.findByText('Today page for supervisor via supervisor API')).toBeTruthy();

    fireEvent.click(screen.getByRole('link', { name: 'Activity' }));
    expect(await screen.findByText('Activity page for supervisor via supervisor API')).toBeTruthy();
  });

  it('sends any other path back to review and explains an empty workspace', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' }, companies: [], employee_app_url: null,
    });
    renderAt('/employees');
    expect(await screen.findByText(/No company has team time review switched on/)).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'My employee view' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Review shifts' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Leave requests' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Roles & access' })).toBeNull();
    expect(api.getActiveCompanyId()).toBeNull();
  });

  it('shows the Roles & access guide from the supervisor API', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Harbor Finch Kitchen', demo: true }],
      employee_app_url: null,
    });
    vi.mocked(timekeepingRolesAccessApi.getSupervisorGuide).mockResolvedValue({
      company: { id: 14, name: 'Harbor Finch Kitchen' },
      self_review: { key: 'another_reviewer_required', label: 'Another reviewer required', description: 'A different reviewer must act.' },
      roles: [{ key: 'time_supervisor', name: 'Time supervisor', scope: 'Assigned review groups', can: ['Review team shifts'], cannot: ['See coworkers’ pay rates'] }],
      viewer: { role: 'time_supervisor', review_groups: [{ id: 3, name: 'North' }], employee_view_available: true },
    });
    renderAt('/supervisor/roles-access');
    expect(await screen.findByText('You approve time for: North.')).toBeTruthy();
    expect(screen.getByText('You also have an employee view here, with the same sign-in.')).toBeTruthy();
    expect(timekeepingRolesAccessApi.getAdminGuide).not.toHaveBeenCalled();
  });

  it('trusts the loaded context over a stale sign-in payload URL, including no employee view', async () => {
    authUser.value = { name: 'Sam Supervisor', employee_app_url: 'https://stale.example.test' };
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Harbor Finch Kitchen', demo: true }],
      employee_app_url: null,
    });
    renderAt('/supervisor');
    expect(await screen.findByText('Review page for supervisor')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'My employee view' })).toBeNull();
  });

  it('keeps an employee view link for each employer, the active company first', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Harbor Finch Kitchen', demo: true }, { id: 15, name: 'Second Kitchen', demo: true }],
      employee_app_url: 'https://harbor.example.test',
      employee_app_urls: [
        { company_id: 15, company_name: 'Second Kitchen', url: 'https://second.example.test' },
        { company_id: 14, company_name: 'Harbor Finch Kitchen', url: 'https://harbor.example.test' },
      ],
    });
    renderAt('/supervisor');
    await screen.findByText('Review page for supervisor');
    const links = screen.getAllByRole('link', { name: /My employee view/ });
    expect(links.map((link) => link.getAttribute('href'))).toEqual(['https://harbor.example.test', 'https://second.example.test']);
    expect(links[1].textContent).toBe('My employee view · Second Kitchen');

    fireEvent.change(screen.getByLabelText('Company'), { target: { value: '15' } });
    await waitFor(() => expect(screen.getAllByRole('link', { name: /My employee view/ })[0].getAttribute('href')).toBe('https://second.example.test'));
  });

  it('signs out through the shared Signing out screen and a fresh /login page', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Harbor Finch Kitchen', demo: true }], employee_app_url: null,
    });
    signOut.mockResolvedValueOnce(undefined);
    renderAt('/supervisor');
    await screen.findByText('Review page for supervisor');
    fireEvent.click(screen.getByRole('button', { name: 'Sign out' }));
    await waitFor(() => expect(signOut).toHaveBeenCalledWith({ redirectUrl: '/login', showSigningOut: true }));
  });
  it('shows the company site location rules read only', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Harbor Finch Kitchen', demo: true }],
      employee_app_url: null,
    });
    vi.mocked(timekeepingLocationRulesApi.getForSupervisor).mockResolvedValue({
      company_id: 14,
      can_manage: false,
      place_search_provider: null,
      place_search_available: false,
      radius_bounds: { min_meters: 25, max_meters: 3000 },
      policy: { enforcement: 'require', unavailable_action: 'block', description: 'Phone clock-ins at a pinned site must be inside its radius.', updated_at: null, updated_by_name: null },
      worker_notice: 'Your employer checks your location once.',
      sites: [{ id: 31, name: 'Harbor Yard', code: null, status: 'active', pin: { latitude: 13.4757, longitude: 144.7489, radius_meters: 150, label: null, set_at: '2026-12-06T07:00:00Z', set_by_name: 'Rosa Admin' } }],
    });
    renderAt('/supervisor/location-rules');
    expect(await screen.findByText('Harbor Yard')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Location rules' })).toBeTruthy();
    expect(screen.getByText(/the clock-in is not saved; the worker records the time for review/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /pin|Save/ })).toBeNull();
  });

  it('opens time clock PIN help for its groups and flags a locked worker on its other pages (#877)', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Harbor Finch Kitchen', demo: true }],
      employee_app_url: null,
    });
    vi.mocked(supervisorKioskPinHelpApi.getHelp).mockResolvedValue({
      scope: 'review_groups', review_groups_assigned: true, module_open: true, can_reset: true, identification_mode: 'worker_code_and_pin', kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false }, locked_count: 1,
      workers: [{ employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: '2026-12-07T23:15:00Z' }],
    });
    renderAt('/supervisor');
    expect(await screen.findByText('Kai Reyes is locked out of the time clock.')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Time clock PINs' })).toBeTruthy();

    fireEvent.click(screen.getByRole('link', { name: 'Help them sign in' }));
    expect(await screen.findByRole('heading', { name: 'Time clock PINs', level: 1 })).toBeTruthy();
    expect(await screen.findByRole('button', { name: 'Give Kai Reyes a new PIN' })).toBeTruthy();
    expect(screen.queryByText('Kai Reyes is locked out of the time clock.')).toBeNull();
  });

  it('keeps a PIN success across pages of one company and clears it when switching company', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Harbor Finch Kitchen', demo: true }, { id: 15, name: 'Second Kitchen', demo: true }],
      employee_app_url: null,
    });
    vi.mocked(supervisorKioskPinHelpApi.getHelp).mockResolvedValue({
      scope: 'review_groups', review_groups_assigned: true, module_open: true, can_reset: true, identification_mode: 'worker_code_and_pin', kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false }, locked_count: 1,
      workers: [{ employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: '2026-12-07T23:15:00Z' }],
    });
    vi.mocked(supervisorKioskPinHelpApi.unlock).mockResolvedValue({ worker: { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: null } });
    renderAt('/supervisor/kiosk-pins');
    fireEvent.click(await screen.findByRole('button', { name: "Unlock Kai Reyes's number" }));
    const toast = (): string | null | undefined => document.querySelector('[data-feedback-portal] [role="status"]')?.textContent;
    await waitFor(() => expect(toast()).toContain("Kai Reyes's number is unlocked."));

    fireEvent.click(screen.getByRole('link', { name: 'Activity' }));
    expect(await screen.findByText('Activity page for supervisor via supervisor API')).toBeTruthy();
    expect(toast()).toContain("Kai Reyes's number is unlocked.");

    fireEvent.change(screen.getByLabelText('Company'), { target: { value: '15' } });
    await waitFor(() => expect(toast()).toBeUndefined());
  });

  it('flags a pay stub request from the time clock and opens blind pay stub delivery for its groups (#880)', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Demo Bakery Co', demo: true, statements_available: true }],
      employee_app_url: null,
    });
    vi.mocked(supervisorStatementsApi.getHelp).mockResolvedValue({
      ...NO_STUB_REQUESTS,
      open_request_count: 1,
      requests: [{ id: '31', employee_id: '7', full_name: 'Kai Reyes', source: 'kiosk', status: 'open', requested_at: '2026-12-07T23:15:00Z', resolved_at: null }],
      workers: [{ employee_id: '7', full_name: 'Kai Reyes', email_on_file: true, open_request_id: '31' }],
    });
    renderAt('/supervisor');
    expect(await screen.findByText('1 worker asked for a pay stub at the time clock.')).toBeTruthy();

    fireEvent.click(screen.getByRole('link', { name: 'Send pay stubs' }));
    expect(await screen.findByRole('heading', { name: 'Pay stubs', level: 1 })).toBeTruthy();
    expect(await screen.findByRole('button', { name: 'Send Kai Reyes a pay stub' })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Pay stubs' }).getAttribute('href')).toBe('/supervisor/pay-stubs');
    expect(screen.queryByText('1 worker asked for a pay stub at the time clock.')).toBeNull();
    expect(screen.getByText(/you never see the stub or the pay on it/)).toBeTruthy();
  });

  it.each(['/supervisor/today', '/supervisor/today/', '/supervisor', '/supervisor/', '/', '/employees'])('does not duplicate or load locked-PIN or pay-stub banners on the way to Today (%s)', async (path) => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Demo Bakery Co', demo: true, today_available: true, statements_available: true }],
      employee_app_url: null,
    });
    vi.mocked(supervisorKioskPinHelpApi.getHelp).mockResolvedValue({
      scope: 'review_groups', review_groups_assigned: true, module_open: true, can_reset: true,
      identification_mode: 'worker_code_and_pin',
      kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false },
      locked_count: 1,
      workers: [{ employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: '2026-12-07T23:15:00Z' }],
    });
    vi.mocked(supervisorStatementsApi.getHelp).mockResolvedValue({
      ...NO_STUB_REQUESTS,
      open_request_count: 1,
      requests: [{ id: '31', employee_id: '7', full_name: 'Kai Reyes', source: 'kiosk', status: 'open', requested_at: '2026-12-07T23:15:00Z', resolved_at: null }],
      workers: [{ employee_id: '7', full_name: 'Kai Reyes', email_on_file: true, open_request_id: '31' }],
    });

    renderAt(path);
    expect(await screen.findByText('Today page for supervisor via supervisor API')).toBeTruthy();
    expect(screen.queryByText('Kai Reyes is locked out of the time clock.')).toBeNull();
    expect(screen.queryByText('1 worker asked for a pay stub at the time clock.')).toBeNull();
    expect(supervisorKioskPinHelpApi.getHelp).not.toHaveBeenCalled();
    expect(supervisorStatementsApi.getHelp).not.toHaveBeenCalled();
  });
  it('never asks for pay stub requests while pay stub links are off, so Review shifts opens without a refused call', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Demo Bakery Co', demo: true, statements_available: false }],
      employee_app_url: null,
    });
    vi.mocked(supervisorStatementsApi.getHelp).mockClear();
    renderAt('/supervisor');
    expect(await screen.findByRole('link', { name: 'Review shifts' })).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Pay stubs' })).toBeNull();
    expect(supervisorStatementsApi.getHelp).not.toHaveBeenCalled();
  });
  it('sends a saved Pay stubs link back to Review shifts where pay stub links are off, without a refused call', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Demo Bakery Co', demo: true, statements_available: false }],
      employee_app_url: null,
    });
    vi.mocked(supervisorStatementsApi.getHelp).mockClear();
    renderAt('/supervisor/pay-stubs');
    expect(await screen.findByText('Review page for supervisor')).toBeTruthy();
    expect(supervisorStatementsApi.getHelp).not.toHaveBeenCalled();
    expect(supervisorStatementsApi.getWorker).not.toHaveBeenCalled();
  });
});
