// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor, within, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { confirmPayrollScopeChange } from '@/lib/payroll-scope-change';
import api from '@/services/api';
import { CompanyCredentials, UNSAVED_CREDENTIAL_TYPE_MESSAGE } from './CompanyCredentials';
import { CompanyPolicies, UNSAVED_POLICY_MESSAGE } from './CompanyPolicies';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ isClient: false }),
}));

vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, description }: { title: string; description?: string }) => (
    <header>
      <h1>{title}</h1>
      {description && <p>{description}</p>}
    </header>
  ),
}));

vi.mock('@/services/api', async importOriginal => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), post: vi.fn(), patch: vi.fn() },
}));

function renderPoliciesRoute(companyId = 7) {
  const router = createMemoryRouter([
    { path: '/companies/:companyId/policies', element: <CompanyPolicies /> },
    { path: '/companies/:companyId/operating-profile', element: <p>Client modules page</p> },
  ], { initialEntries: [`/companies/${companyId}/policies`] });
  render(<RouterProvider router={router} />);
  return router;
}

function renderCredentialsRoute(companyId = 7) {
  const router = createMemoryRouter([
    { path: '/companies/:companyId/credentials', element: <CompanyCredentials /> },
    { path: '/companies/:companyId/operating-profile', element: <p>Client modules page</p> },
  ], { initialEntries: [`/companies/${companyId}/credentials`] });
  render(<RouterProvider router={router} />);
  return router;
}

describe('CompanyPolicies pre-activation setup and unsaved-changes guard', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(() => { cleanup(); vi.restoreAllMocks(); });

  it('shows a not-active-yet banner and allows setting up a policy before hr.policies is active', async () => {
    vi.mocked(api.get).mockResolvedValue({
      turned_off_at: null,
      active: false,
      never_activated: true,
      can_manage: true,
      guam_today: '2026-11-30',
      policies: [],
    });
    vi.mocked(api.post).mockResolvedValue({
      id: 11,
      title: 'Employee Handbook',
      owner_party: 'client',
      audience_rule: { scope: 'all_active' },
      ack_due_days: 14,
      status: 'active',
      archived_at: null,
      latest_version: null,
      versions: [],
    });

    const user = userEvent.setup();
    renderPoliciesRoute();

    expect(await screen.findByText(/Policies are not active yet\./)).toBeTruthy();
    expect(screen.getByText('Not active yet')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Add policy' }));
    expect(screen.getByText('New policy (setup — not active yet)')).toBeTruthy();

    const form = within(screen.getByRole('form', { name: 'New policy' }));
    await user.type(form.getByLabelText('Policy title'), 'Employee Handbook');
    await user.type(form.getByLabelText('Where the master policy copy is kept'), 'HR binder tab 1');
    await user.type(form.getByLabelText('Summary'), 'Initial workplace handbook');
    await user.click(form.getByRole('button', { name: 'Save policy' }));

    await waitFor(() => {
      expect(api.post).toHaveBeenCalledWith(
        '/admin/policies',
        expect.objectContaining({ title: 'Employee Handbook', master_copy_location: 'HR binder tab 1' }),
        { companyId: 7 },
      );
    });
    expect(await screen.findByText('Saved Employee Handbook (not active yet).')).toBeTruthy();
  });

  it('guards reload, in-app navigation, and company switch while the new-policy form is dirty, and clears on save or cancel', async () => {
    vi.mocked(api.get).mockResolvedValue({
      turned_off_at: null,
      active: true,
      never_activated: false,
      can_manage: true,
      guam_today: '2026-11-30',
      policies: [],
    });
    vi.mocked(api.post)
      .mockRejectedValueOnce(new Error('Network offline'))
      .mockResolvedValueOnce({
        id: 12,
        title: 'Safety Rules',
        owner_party: 'client',
        audience_rule: { scope: 'all_active' },
        ack_due_days: 14,
        status: 'active',
        archived_at: null,
        latest_version: null,
        versions: [],
      });

    const user = userEvent.setup();
    const router = renderPoliciesRoute();

    await user.click(await screen.findByRole('button', { name: 'Add policy' }));
    const form = within(screen.getByRole('form', { name: 'New policy' }));

    // Clean form does not block reload.
    expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(true);

    // Dirty form blocks beforeunload, in-app navigation, and company scope switch.
    await user.type(form.getByLabelText('Policy title'), 'Safety Rules');
    await user.type(form.getByLabelText('Where the master policy copy is kept'), 'Safety binder');
    await user.type(form.getByLabelText('Summary'), 'Shop floor safety policy');
    expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(false);

    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    await router.navigate('/companies/7/operating-profile');
    expect(confirm).toHaveBeenCalledWith(UNSAVED_POLICY_MESSAGE);
    expect(router.state.location.pathname).toBe('/companies/7/policies');
    expect((form.getByLabelText('Policy title') as HTMLInputElement).value).toBe('Safety Rules');

    // Scope change also prompts and stays when declined.
    expect(confirmPayrollScopeChange()).toBe(false);
    expect(confirm).toHaveBeenCalledTimes(2);

    // Failed save keeps draft values and keeps the guard active.
    await user.click(form.getByRole('button', { name: 'Publish policy' }));
    expect(await form.findByRole('alert')).toBeTruthy();
    expect((form.getByLabelText('Policy title') as HTMLInputElement).value).toBe('Safety Rules');
    expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(false);

    // Successful save clears the guard so reload and navigation do not prompt.
    await user.click(form.getByRole('button', { name: 'Publish policy' }));
    expect(await screen.findByText('Published Safety Rules.')).toBeTruthy();
    expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(true);

    // Opening again, typing, then clicking Cancel also clears the guard.
    await user.click(screen.getByRole('button', { name: 'Add policy' }));
    fireEvent.change(screen.getByLabelText('Policy title'), { target: { value: 'Abandoned draft' } });
    expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(false);
    await user.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(true);
    await router.navigate('/companies/7/operating-profile');
    expect(await screen.findByText('Client modules page')).toBeTruthy();
  });
});

describe('CompanyPolicies save confirmations', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(() => { cleanup(); vi.restoreAllMocks(); });

  it('confirms a repeated identical save again after the first toast was dismissed', async () => {
    vi.mocked(api.get).mockResolvedValue({ turned_off_at: null, active: true, never_activated: false, can_manage: true, guam_today: '2026-11-30', policies: [] });
    vi.mocked(api.post).mockResolvedValue({ id: 12, title: 'Safety Rules', owner_party: 'client', audience_rule: { scope: 'all_active' }, ack_due_days: 14, status: 'active', archived_at: null, latest_version: null, versions: [] });
    const user = userEvent.setup();
    renderPoliciesRoute();
    for (const attempt of [1, 2]) {
      await user.click(await screen.findByRole('button', { name: 'Add policy' }));
      const form = within(screen.getByRole('form', { name: 'New policy' }));
      await user.type(form.getByLabelText('Policy title'), 'Safety Rules');
      await user.type(form.getByLabelText('Where the master policy copy is kept'), 'Safety binder');
      await user.type(form.getByLabelText('Summary'), 'Shop floor safety policy');
      await user.click(form.getByRole('button', { name: 'Publish policy' }));
      expect(await screen.findByText('Published Safety Rules.')).toBeTruthy();
      expect(api.post).toHaveBeenCalledTimes(attempt);
      await user.click(screen.getByRole('button', { name: 'Dismiss notification', description: 'Published Safety Rules.' }));
      expect(screen.queryByText('Published Safety Rules.')).toBeNull();
    }
  });
});

describe('CompanyCredentials pre-activation setup and unsaved-changes guard', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(() => { cleanup(); vi.restoreAllMocks(); });

  it('shows not-active-yet banner, allows creating credential types before activation, and guards dirty edits', async () => {
    vi.mocked(api.get).mockResolvedValue({
      turned_off_at: null,
      active: false,
      never_activated: true,
      can_manage: true,
      guam_today: '2026-11-30',
      summary: { current: 0, expiring_soon: 0, expired: 0, total_active: 0 },
      credential_types: [],
      credentials: [],
    });
    vi.mocked(api.post).mockResolvedValue({
      id: 21,
      name: 'Food Safety Card',
      category: 'health_certificate',
      owner_party: 'client',
      reminder_days: [30, 7, 0],
      status: 'active',
      archived_at: null,
    });

    const user = userEvent.setup();
    const router = renderCredentialsRoute();

    expect(await screen.findByText(/Credentials are not active yet\./)).toBeTruthy();
    expect(screen.getByText('Not active yet')).toBeTruthy();
    expect(screen.getByText('Employee credentials can be recorded once Credentials is turned on.')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Add credential type' }));
    expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(true);

    const nameInput = screen.getByLabelText('Credential type name');
    await user.clear(nameInput);
    await user.type(nameInput, 'Food Safety Card');
    expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(false);

    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    await router.navigate('/companies/7/operating-profile');
    expect(confirm).toHaveBeenCalledWith(UNSAVED_CREDENTIAL_TYPE_MESSAGE);
    expect(router.state.location.pathname).toBe('/companies/7/credentials');

    await user.click(screen.getByRole('button', { name: 'Save credential type' }));
    expect(await screen.findByText('Added Food Safety Card.')).toBeTruthy();
    expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(true);
  });
});
