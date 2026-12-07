// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import SupervisorWorkspace from '@/pages/supervisor/SupervisorWorkspace';
import api from '@/services/api';
import { timekeepingRolesAccessApi } from '@/services/timekeeping-roles-access';

const signOut = vi.fn();
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { name: 'Sam Supervisor', employee_app_url: null }, signOut }) }));
vi.mock('@/pages/TimekeepingShiftReview', () => ({
  default: ({ audience }: { audience: string }) => <p>Review page for {audience}</p>,
}));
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

function renderAt(path: string) {
  return render(<MemoryRouter initialEntries={[path]}><SupervisorWorkspace /></MemoryRouter>);
}

describe('SupervisorWorkspace', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    api.setActiveCompanyId(null);
  });
  afterEach(cleanup);

  it('opens team review for the first company and links to the same identity’s employee view', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' },
      companies: [{ id: 14, name: 'Harbor Finch Kitchen', demo: true }, { id: 15, name: 'Second Kitchen', demo: true }],
      employee_app_url: 'https://harbor.example.test',
    });
    renderAt('/supervisor');
    expect(await screen.findByText('Review page for supervisor')).toBeTruthy();
    expect(api.getActiveCompanyId()).toBe(14);
    expect(screen.getByRole('link', { name: 'My employee view' }).getAttribute('href')).toBe('https://harbor.example.test');

    fireEvent.change(screen.getByLabelText('Company'), { target: { value: '15' } });
    await waitFor(() => expect(api.getActiveCompanyId()).toBe(15));
  });

  it('sends any other path back to review and explains an empty workspace', async () => {
    vi.mocked(timekeepingRolesAccessApi.getSupervisorContext).mockResolvedValue({
      user: { id: 1, name: 'Sam Supervisor', email: 'sam@example.test' }, companies: [], employee_app_url: null,
    });
    renderAt('/employees');
    expect(await screen.findByText(/No company has team time review switched on/)).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'My employee view' })).toBeNull();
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
    expect(await screen.findByText('Review groups: North.')).toBeTruthy();
    expect(screen.getByText('You also have an employee view here, with the same sign-in.')).toBeTruthy();
    expect(timekeepingRolesAccessApi.getAdminGuide).not.toHaveBeenCalled();
  });
});
