// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import TimekeepingRolesAccess from '@/pages/TimekeepingRolesAccess';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { timekeepingRolesAccessApi, type RolesAccessGuide } from '@/services/timekeeping-roles-access';

const auth = vi.hoisted(() => ({ capabilities: ['manage_organization'] as string[] }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ hasCapability: (capability: string) => auth.capabilities.includes(capability) }) }));
const companyContext = vi.hoisted(() => ({ companies: [] as { id: number; demo?: boolean }[] }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 14, companies: companyContext.companies }) }));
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

const sampleGuide: RolesAccessGuide = {
  company: { id: 14, name: 'Harbor Finch Kitchen' },
  self_review: { key: 'another_reviewer_required', label: 'Another reviewer required', description: 'No one can approve, deny or correct their own shifts.' },
  roles: [
    { key: 'employee', name: 'Employee', scope: 'Their own records', can: ['Clock in and out'], cannot: ['See anyone else’s pay'] },
    { key: 'time_supervisor', name: 'Time supervisor', scope: 'Assigned review groups', can: ['Review team shifts'], cannot: ['See coworkers’ pay rates', 'Open any other company'] },
    { key: 'firm_administrator', name: 'Firm administrator', scope: 'Every company in the firm', can: ['Invite time supervisors'], cannot: ['Approve their own shifts'] },
  ],
  viewer: { role: 'firm_administrator', review_groups: [], employee_view_available: false },
};

function delivered(status: 'submitted' | 'queued' | 'captured' | 'failed' | 'skipped', error: string | null = null) {
  return {
    data: { id: 31, email: 'sam@example.test', name: 'Sam Supervisor', role: 'time_supervisor' },
    invitation_delivery_status: status,
    invitation_sent: status === 'submitted',
    invitation_error: error,
  } as never;
}

function renderPage() {
  return render(<MemoryRouter><TimekeepingRolesAccess /></MemoryRouter>);
}

describe('TimekeepingRolesAccess', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    auth.capabilities = ['manage_organization'];
    companyContext.companies = [];
  });
  afterEach(() => {
    cleanup();
    setClerkImpersonating(false);
  });

  it('offers no supervisor invite during Sign in as and says why once', async () => {
    setClerkImpersonating(true);
    vi.mocked(timekeepingRolesAccessApi.getAdminGuide).mockResolvedValue(sampleGuide);
    renderPage();
    expect(await screen.findByText('Invite a time supervisor')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: 'Send invitation' })).toBeNull();
    expect(screen.queryByLabelText('Email')).toBeNull();
  });

  it('shows each role, the self-review rule and the viewer badge', async () => {
    vi.mocked(timekeepingRolesAccessApi.getAdminGuide).mockResolvedValue(sampleGuide);
    renderPage();
    expect(await screen.findByText('Your access at Harbor Finch Kitchen')).toBeTruthy();
    expect(screen.getByText('Another reviewer required')).toBeTruthy();
    expect(screen.getByText('See coworkers’ pay rates')).toBeTruthy();
    expect(screen.getByText('You')).toBeTruthy();
  });

  it('invites a time supervisor for this company and points to review groups', async () => {
    vi.mocked(timekeepingRolesAccessApi.getAdminGuide).mockResolvedValue(sampleGuide);
    const invite = vi.mocked(timekeepingRolesAccessApi.inviteTimeSupervisor).mockResolvedValue(delivered('submitted'));
    renderPage();
    fireEvent.change(await screen.findByLabelText('Name'), { target: { value: 'Sam Supervisor' } });
    fireEvent.change(screen.getByLabelText('Email'), { target: { value: ' sam@example.test ' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send invitation' }));
    await waitFor(() => expect(invite).toHaveBeenCalledWith({ email: 'sam@example.test', name: 'Sam Supervisor', companyId: 14 }));
    expect((await screen.findByRole('link', { name: 'Schedules & work choices' })).getAttribute('href')).toBe('/companies/14/timekeeping-assignments');
  });

  it('says when the invitation email was not sent instead of claiming it was', async () => {
    vi.mocked(timekeepingRolesAccessApi.getAdminGuide).mockResolvedValue(sampleGuide);
    vi.mocked(timekeepingRolesAccessApi.inviteTimeSupervisor).mockResolvedValue(delivered('failed', 'Mailbox unavailable'));
    renderPage();
    fireEvent.change(await screen.findByLabelText('Email'), { target: { value: 'sam@example.test' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send invitation' }));

    const notice = await screen.findByRole('status');
    expect(notice.textContent).toContain('was created, but the invitation email was not sent');
    expect(notice.textContent).toContain('Mailbox unavailable');
    expect(notice.textContent).not.toContain('Invitation sent to');
    expect(within(notice).getByRole('link', { name: 'Open Users' }).getAttribute('href')).toBe('/settings/users');
  });

  it.each([
    ['queued', 'Invitation queued for email delivery.'],
    ['captured', 'Captured in staging (not sent).'],
  ] as const)('uses neutral account-created text for %s invitation delivery', async (status, expectedMessage) => {
    vi.mocked(timekeepingRolesAccessApi.getAdminGuide).mockResolvedValue(sampleGuide);
    vi.mocked(timekeepingRolesAccessApi.inviteTimeSupervisor).mockResolvedValue(delivered(status));
    renderPage();
    fireEvent.change(await screen.findByLabelText('Email'), { target: { value: 'sam@example.test' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send invitation' }));

    const notice = await screen.findByRole('status');
    expect(notice.textContent).toContain('Account created for sam@example.test.');
    expect(notice.textContent).toContain(expectedMessage);
    expect(notice.textContent).not.toContain('Invitation sent to');
    expect(within(notice).queryByRole('link', { name: 'Open Users' })).toBeNull();
  });

  it('says plainly what a demo supervisor login means, and keeps only the address from a pasted mailto link', async () => {
    const note = 'This person will see demo data and get emails from the demo.';
    vi.mocked(timekeepingRolesAccessApi.getAdminGuide).mockResolvedValue(sampleGuide);
    const invite = vi.mocked(timekeepingRolesAccessApi.inviteTimeSupervisor).mockResolvedValue(delivered('submitted'));
    companyContext.companies = [{ id: 14, demo: true }];
    renderPage();
    expect((await screen.findByRole('note')).textContent).toBe(note);

    fireEvent.change(screen.getByLabelText('Email'), { target: { value: 'mailto:sam+demo@example.test?subject=Hi' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send invitation' }));
    await waitFor(() => expect(invite).toHaveBeenCalledWith({ email: 'sam+demo@example.test', name: '', companyId: 14 }));
  });

  it('shows no demo note for a live company and one line per server refusal', async () => {
    vi.mocked(timekeepingRolesAccessApi.getAdminGuide).mockResolvedValue(sampleGuide);
    companyContext.companies = [{ id: 14, demo: false }];
    vi.mocked(timekeepingRolesAccessApi.inviteTimeSupervisor).mockRejectedValue(
      new ApiError('Email is invalid', 422, undefined, { error: ['Email is invalid', 'Name can\'t be blank'] }),
    );
    renderPage();
    await screen.findByLabelText('Name');
    expect(screen.queryByRole('note')).toBeNull();

    fireEvent.change(screen.getByLabelText('Email'), { target: { value: 'sam@example.test' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send invitation' }));
    expect((await screen.findByRole('alert')).textContent).toBe("Email is invalid.\nName can't be blank.");
  });

  it('shows a send error below the button and keeps the button label stable', async () => {
    vi.mocked(timekeepingRolesAccessApi.getAdminGuide).mockResolvedValue(sampleGuide);
    renderPage();
    await screen.findByLabelText('Name');

    fireEvent.click(screen.getByRole('button', { name: 'Send invitation' }));
    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toBe('Enter the email address to send the invitation to.');
    const button = screen.getByRole('button', { name: 'Send invitation' });
    expect(button.compareDocumentPosition(alert) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();

    let release: () => void = () => {};
    vi.mocked(timekeepingRolesAccessApi.inviteTimeSupervisor).mockReturnValue(new Promise((resolve) => { release = () => resolve(delivered('submitted')); }));
    fireEvent.change(screen.getByLabelText('Email'), { target: { value: 'sam@example.test' } });
    fireEvent.click(button);
    // Both labels stay in the button, so it never resizes while sending.
    await waitFor(() => expect(button.getAttribute('aria-busy')).toBe('true'));
    expect(button.textContent).toContain('Sending…');
    release();
    await waitFor(() => expect(button.getAttribute('aria-busy')).toBeNull());
  });

  it('hides the invite form without organization admin access and says when the clock is off', async () => {
    auth.capabilities = [];
    vi.mocked(timekeepingRolesAccessApi.getAdminGuide).mockResolvedValue(sampleGuide);
    renderPage();
    expect(await screen.findByText('Your access at Harbor Finch Kitchen')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Send invitation' })).toBeNull();
    cleanup();

    vi.mocked(timekeepingRolesAccessApi.getAdminGuide).mockRejectedValue(new ApiError('Off', 404, undefined, { code: 'module_switched_off' }));
    renderPage();
    expect(await screen.findByText('Timekeeping phone clock is switched off for this company.')).toBeTruthy();
  });
});
