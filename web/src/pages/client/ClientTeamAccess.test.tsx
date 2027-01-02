// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { ClientTeamAccess } from './ClientTeamAccess';
import type { ClientTeamAccessChangeRequestResponse, ClientTeamAccessResponse } from '@/services/api';

const authState = vi.hoisted(() => ({
  role: 'client',
  clientAccessLevel: 'manager' as 'manager' | 'viewer',
}));

const companyState = vi.hoisted(() => ({
  companyId: 7,
  firmOpsEnabled: true,
  practicePortal: false,
  lifecycleMode: 'approval_first' as 'approval_first' | 'client_managed',
  loading: false,
}));

const apiMocks = vi.hoisted(() => ({
  get: vi.fn<() => Promise<ClientTeamAccessResponse>>(),
  createChangeRequest: vi.fn<(payload: unknown) => Promise<ClientTeamAccessChangeRequestResponse>>(),
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: {
      id: 101,
      name: 'Alex Morgan',
      email: 'alex.morgan@example.test',
      role: authState.role,
      client_access_level: authState.clientAccessLevel,
    },
    isClient: authState.role === 'client',
    isClientViewer: authState.role === 'client' && authState.clientAccessLevel === 'viewer',
  }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: companyState.companyId,
    activeCompany: {
      id: companyState.companyId,
      name: 'Harbor Finch Bakery',
      firm_ops_enabled: companyState.firmOpsEnabled,
      practice_portal: companyState.practicePortal,
      employee_lifecycle_mode: companyState.lifecycleMode,
      organization_name: 'Tasa Bookkeeping',
    },
    activeOrganizationName: 'Tasa Bookkeeping',
    loading: companyState.loading,
  }),
}));

vi.mock('@/services/api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/api')>();
  return {
    ...actual,
    clientTeamAccessApi: {
      get: () => apiMocks.get(),
      createChangeRequest: (payload: unknown) => apiMocks.createChangeRequest(payload),
    },
  };
});

const sampleDirectory: ClientTeamAccessResponse = {
  company: { id: 7, name: 'Harbor Finch Bakery' },
  counts: { total: 3, managers: 1, viewers: 2, active: 2, invited: 1 },
  members: [
    {
      id: 101,
      name: 'Alex Morgan',
      email: 'alex.morgan@example.test',
      access_level: 'manager',
      access_level_label: 'Manager',
      status: 'active',
      status_label: 'Active',
      last_sign_in_at: '2026-12-06T22:15:00Z',
      is_current_user: true,
    },
    {
      id: 102,
      name: 'Jordan Lee',
      email: 'jordan.lee@example.test',
      access_level: 'viewer',
      access_level_label: 'View-only',
      status: 'active',
      status_label: 'Active',
      last_sign_in_at: '2026-12-05T18:30:00Z',
      is_current_user: false,
    },
    {
      id: 103,
      name: 'Casey Park',
      email: 'casey.park@example.test',
      access_level: 'viewer',
      access_level_label: 'View-only',
      status: 'invited',
      status_label: 'Invited',
      last_sign_in_at: null,
      is_current_user: false,
    },
  ],
};

function renderPage() {
  return render(
    <MemoryRouter initialEntries={['/client/team-access']}>
      <ClientTeamAccess />
    </MemoryRouter>,
  );
}

beforeEach(() => {
  authState.role = 'client';
  authState.clientAccessLevel = 'manager';
  companyState.companyId = 7;
  companyState.firmOpsEnabled = true;
  companyState.practicePortal = false;
  companyState.lifecycleMode = 'approval_first';
  companyState.loading = false;
  apiMocks.get.mockReset();
  apiMocks.createChangeRequest.mockReset();
  apiMocks.get.mockResolvedValue(sampleDirectory);
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  setClerkImpersonating(false);
});

describe('ClientTeamAccess', () => {
  it('lists the team during Sign in as but sends no access request, and says why once', async () => {
    setClerkImpersonating(true);
    renderPage();
    expect(await screen.findByText('People who can sign in for Harbor Finch Bakery')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByLabelText('What would you like to request?')).toBeNull();
    expect(apiMocks.createChangeRequest).not.toHaveBeenCalled();
  });

  it('says managers add and update employees themselves when the client manages its own staff', async () => {
    companyState.lifecycleMode = 'client_managed';
    renderPage();
    expect(await screen.findByText('People who can sign in for Harbor Finch Bakery')).toBeTruthy();
    const roles = screen.getByTestId('team-access-roles').textContent;
    expect(roles).toContain('Managers can send files and messages, approve payroll, and add and update employees, which Tasa Bookkeeping then checks.');
    expect(roles).not.toContain('ask for employee changes');
  });

  it('renders desktop table and mobile cards with plain-English roles, statuses, and Guam time last sign-in for a manager', async () => {
    renderPage();

    await waitFor(() => expect(apiMocks.get).toHaveBeenCalledTimes(1));

    expect(await screen.findByText('People who can sign in for Harbor Finch Bakery')).toBeTruthy();
    expect(screen.getByTestId('team-access-roles').textContent).toBe('Managers can send files and messages, approve payroll and ask for employee changes. View-only people can see payroll, pay stubs and files, and send messages. They can’t send files, approve or change anything, and don’t see birth dates.');
    expect(screen.queryByText(/Cornerstone/)).toBeNull();

    // Desktop table rows
    const table = screen.getByRole('table');
    expect(within(table).getByText('Alex Morgan')).toBeTruthy();
    expect(within(table).getByText('Manager')).toBeTruthy();
    expect(within(table).getAllByText('View-only').length).toBe(2);
    expect(within(table).getByText('Invited')).toBeTruthy();
    expect(within(table).getByText('Never signed in')).toBeTruthy();
    expect(within(table).getByText(/Dec 7, 2026.*Guam time/)).toBeTruthy();

    // Mobile 390px cards
    const mobileCards = screen.getByTestId('team-access-mobile-cards');
    expect(within(mobileCards).getByText('Alex Morgan')).toBeTruthy();
    expect(within(mobileCards).getByText('casey.park@example.test')).toBeTruthy();
    expect(within(mobileCards).getByText('Never signed in')).toBeTruthy();
  });

  it('submits Request a change (add_user and change_role) and links to the created Messages thread with UI-07 stability', async () => {
    let resolveRequest: ((value: ClientTeamAccessChangeRequestResponse) => void) | null = null;
    apiMocks.createChangeRequest.mockImplementation(
      () => new Promise<ClientTeamAccessChangeRequestResponse>((resolve) => { resolveRequest = resolve; }),
    );

    renderPage();
    await screen.findByText('People who can sign in for Harbor Finch Bakery');

    const submitButton = screen.getByRole('button', { name: 'Send request' });
    const feedbackRegion = screen.getByTestId('team-access-request-feedback');

    // UI-07: reserved feedback container exists before any tap and button has >=44px mobile height class.
    expect(feedbackRegion.className).toContain('min-h-');
    expect(submitButton.className).toContain('min-h-11');
    expect(submitButton.compareDocumentPosition(feedbackRegion) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Full name'), { target: { value: 'Taylor Brooks' } });
    fireEvent.change(screen.getByLabelText('Email address'), { target: { value: 'taylor.brooks@example.test' } });
    fireEvent.change(screen.getByLabelText('Notes (optional)'), { target: { value: 'Needs payroll report access.' } });
    fireEvent.click(submitButton);

    // UI-07: button label stays constant while submitting and exposes aria-busy="true".
    expect(submitButton.textContent).toBe('Send request');
    expect(submitButton.getAttribute('aria-busy')).toBe('true');
    expect((submitButton as HTMLButtonElement).disabled).toBe(true);

    resolveRequest!({
      thread_id: 412,
      message_id: 908,
      thread: {} as ClientTeamAccessChangeRequestResponse['thread'],
      message: {} as ClientTeamAccessChangeRequestResponse['message'],
      request: {
        request_type: 'add_user',
        target_user_id: null,
        target_name: 'Taylor Brooks',
        target_email: 'taylor.brooks@example.test',
        current_role: null,
        requested_role: 'viewer',
        notes: 'Needs payroll report access.',
      },
    });

    await waitFor(() => expect(submitButton.getAttribute('aria-busy')).toBeNull());
    expect(submitButton.textContent).toBe('Send request');
    expect(apiMocks.createChangeRequest).toHaveBeenCalledWith(
      expect.objectContaining({
        request_type: 'add_user',
        target_name: 'Taylor Brooks',
        target_email: 'taylor.brooks@example.test',
        requested_role: 'viewer',
        notes: 'Needs payroll report access.',
        idempotency_key: expect.stringMatching(/^team-access-/),
      }),
    );

    const threadLink = await screen.findByRole('link', { name: 'Open conversation in Messages' });
    expect(threadLink.getAttribute('href')).toBe('/messages?thread_id=412');
    expect(threadLink.className).toContain('min-h-11');

    // Switch to Change role: auto-selects first non-current member (Jordan Lee, View-only) and defaults requested role to Manager.
    apiMocks.createChangeRequest.mockResolvedValueOnce({
      thread_id: 415,
      message_id: 912,
      thread: {} as ClientTeamAccessChangeRequestResponse['thread'],
      message: {} as ClientTeamAccessChangeRequestResponse['message'],
      request: {
        request_type: 'change_role',
        target_user_id: 102,
        target_name: 'Jordan Lee',
        target_email: 'jordan.lee@example.test',
        current_role: 'viewer',
        requested_role: 'manager',
        notes: null,
      },
    });

    fireEvent.change(screen.getByLabelText('What would you like to request?'), { target: { value: 'change_role' } });
    fireEvent.click(submitButton);

    await waitFor(() => expect(apiMocks.createChangeRequest).toHaveBeenCalledTimes(2));
    expect(apiMocks.createChangeRequest).toHaveBeenLastCalledWith(
      expect.objectContaining({
        request_type: 'change_role',
        target_user_id: 102,
        requested_role: 'manager',
      }),
    );
  });

  it('blocks view-only client users without fetching directory data or showing a request button', () => {
    authState.clientAccessLevel = 'viewer';
    renderPage();

    expect(screen.getByText('Manager access required')).toBeTruthy();
    expect(screen.getByText(/Only a manager at your company can see this page/)).toBeTruthy();
    expect(apiMocks.get).not.toHaveBeenCalled();
    expect(screen.queryByRole('button', { name: 'Send request' })).toBeNull();
    expect(screen.queryByRole('table')).toBeNull();
  });

  it('hides directory and request form when payroll.firm_ops is OFF', () => {
    companyState.firmOpsEnabled = false;
    renderPage();

    expect(screen.getByText(/^Ask .+ who can sign in$/)).toBeTruthy();
    expect(apiMocks.get).not.toHaveBeenCalled();
    expect(screen.queryByRole('button', { name: 'Send request' })).toBeNull();
  });
});
