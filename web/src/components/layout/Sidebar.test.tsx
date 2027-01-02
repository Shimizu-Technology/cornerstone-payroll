// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { clearClientBrandLogoCache } from '@/hooks/useClientBrandLogo';
import { Sidebar } from './Sidebar';
const actor = vi.hoisted(() => ({
  allowed: true,
  delegated: false,
  selectedId: 7,
  role: 'accountant',
  access: 'manager',
  mosa: false,
  queue: false,
  otherOpen: false,
  logoDigest: null as string | null,
  displayName: null as string | null,
  firmOpsEnabled: false,
  employeePortalEnabled: false as boolean | undefined,
  practicePortal: false,
  accountingHandoff: false,
  employeeAppUrl: null as string | null,
  timeEntryUrl: null as string | null,
  taxPortals: [] as { organization_id: number; organization_name: string; portal_url: string }[],
  demo: false,
}));
const getBlobMock = vi.hoisted(() => vi.fn());
const signOutMock = vi.hoisted(() => vi.fn());
vi.mock('@/services/api', () => ({ apiClient: { getBlobWithParams: getBlobMock } }));
const releaseNotesUnread = vi.hoisted(() => ({ hasUnread: false }));
vi.mock('@/hooks/usePortalCounts', () => ({ usePortalCounts: () => null }));
vi.mock('@/hooks/useReleaseNotesUnread', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/hooks/useReleaseNotesUnread')>();
  return {
    ...actual,
    useReleaseNotesUnread: () => ({
      unreadCount: releaseNotesUnread.hasUnread ? 2 : 0,
      hasUnread: releaseNotesUnread.hasUnread,
      majorNote: null,
      dismissMajorNote: vi.fn(),
      refresh: vi.fn(),
    }),
  };
});
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: {
    role: actor.role,
    organization_id: 1,
    client_access_level: actor.access,
    name: 'Assigned accountant',
    email: 'accountant@example.test',
    employee_app_url: actor.employeeAppUrl,
    time_entry_url: actor.timeEntryUrl,
    tax_portal_workspaces: actor.taxPortals,
  },
  isAccountant: true, signOut: signOutMock,
  hasCapability: (capability: string) => actor.allowed && ['manage_own_aire_account_link', 'payroll_operations'].includes(capability),
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeCompanyId: actor.selectedId,
  companies: [{ id: 9, organization_id: 1, active: true, has_open_employee_verifications: actor.otherOpen }],
  activeCompany: {
    id: 7,
    active: true,
    demo: actor.demo,
    phone_clock_on: actor.demo,
    client_managed_employee_lifecycle: actor.queue,
    name: 'Assigned client',
    brand_display_name: actor.displayName,
    brand_logo_digest: actor.logoDigest,
    payroll_intake_source_types: actor.mosa ? ['mosa_revel'] : [],
    client_capabilities: actor.delegated ? ['manage_client_configuration', 'manage_client_administration'] : [],
    firm_ops_enabled: actor.firmOpsEnabled,
    ...(actor.employeePortalEnabled === undefined ? {} : { employee_portal_enabled: actor.employeePortalEnabled }),
    practice_portal: actor.practicePortal,
  },
  canViewClientManagement: false,
}) }));
vi.mock('@/hooks/useAccountingHandoffAvailability', () => ({
  useAccountingHandoffAvailability: (_organizationId: number | null, enabled: boolean) => enabled && actor.accountingHandoff,
}));
vi.mock('./CompanySwitcher', () => ({ CompanySwitcher: () => null }));
vi.mock('./OrganizationSwitcher', () => ({ OrganizationSwitcher: () => null }));
beforeEach(() => {
  actor.taxPortals = [];
  clearClientBrandLogoCache();
  getBlobMock.mockReset();
  signOutMock.mockReset().mockResolvedValue(undefined);
  actor.allowed = true;
  actor.delegated = false;
  actor.selectedId = 7;
  actor.role = 'accountant';
  actor.access = 'manager';
  actor.mosa = false;
  actor.queue = false;
  actor.otherOpen = false;
  actor.logoDigest = null;
  actor.displayName = null;
  actor.firmOpsEnabled = false;
  actor.employeePortalEnabled = false;
  actor.practicePortal = false;
  actor.accountingHandoff = false;
  actor.employeeAppUrl = null;
  actor.timeEntryUrl = null;
  actor.demo = false;
  releaseNotesUnread.hasUnread = false;
});
afterEach(() => {
  cleanup();
  localStorage.clear();
  clearClientBrandLogoCache();
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
});
/** Opens every folded sidebar group (This client's setup, Your firm…) and the account menu. */
function openEverything(): void {
  for (const fold of screen.queryAllByRole('button', { expanded: false }).filter((button) => button.hasAttribute('data-nav-fold'))) {
    fireEvent.click(fold);
  }
  const accountButton = screen.queryByRole('button', { name: /^Open account menu/ });
  if (accountButton?.getAttribute('aria-expanded') === 'false') fireEvent.click(accountButton);
}

describe('Accountant personal connection navigation', () => {
  it('offers My time-clock login in the account menu and read-only Pay schedule & workweek without source or calendar configuration rights', () => {
    render(<MemoryRouter><Sidebar /></MemoryRouter>);
    openEverything();
    expect(screen.getByRole('link', { name: 'My time-clock login' }).getAttribute('href')).toBe('/app/aire-account-connection');
    expect(screen.getByRole('link', { name: 'Pay schedule & workweek' }).getAttribute('href')).toBe('/pay-schedule-settings');
    expect(screen.queryByRole('link', { name: /Time-clock connections|Recurring pay changes|Pay items & deductions/ })).toBeNull();
  });
  it('hides My time-clock login and Pay schedule & workweek when the server does not grant their capabilities', () => {
    actor.allowed = false;
    render(<MemoryRouter><Sidebar /></MemoryRouter>);
    openEverything();
    expect(screen.queryByRole('link', { name: 'My time-clock login' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Pay schedule & workweek' })).toBeNull();
  });
  it('offers selected-client settings after a grant while keeping Users, tax and source credentials restricted', () => {
    actor.delegated = true;
    const view = render(<MemoryRouter><Sidebar /></MemoryRouter>);
    openEverything();
    expect(screen.getByRole('link', { name: 'Recurring pay changes' })).toBeTruthy();
    expect(screen.queryByRole('link', { name: /Time-clock connections|Users|Tax rates/ })).toBeNull();
    actor.selectedId = 8;
    view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
    expect(screen.queryByRole('link', { name: 'Recurring pay changes' })).toBeNull();
  });
  it('shows the weekly schedule and team views for a demo client with their own icons', () => {
    actor.delegated = true;
    const view = render(<MemoryRouter><Sidebar /></MemoryRouter>);
    expect(screen.queryByRole('link', { name: 'Weekly schedule' })).toBeNull();
    actor.demo = true;
    view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
    const weekly = screen.getByRole('link', { name: 'Weekly schedule' });
    const team = screen.getByRole('link', { name: "Who's working" });
    expect(weekly.getAttribute('href')).toContain('/companies/7/timekeeping-schedule');
    expect(team.getAttribute('href')).toContain('/companies/7/timekeeping-team');
    const iconOf = (link: HTMLElement) => link.querySelector('svg')?.getAttribute('class') ?? '';
    const leave = screen.getByRole('link', { name: 'Leave requests' });
    expect(leave.getAttribute('href')).toContain('/companies/7/timekeeping-leave');
    expect(iconOf(leave)).not.toBe(iconOf(weekly));
    // Each item has its own icon, distinct from its neighbours.
    expect(iconOf(weekly)).not.toBe(iconOf(screen.getByRole('link', { name: 'Assignments' })));
    expect(iconOf(team)).not.toBe(iconOf(screen.getByRole('link', { name: 'Review shifts' })));
  });

});

describe('Time spent copying into the books navigation', () => {
  it('shows the re-keying log only when a reachable client can log or has logged sessions', () => {
    const { unmount } = render(<MemoryRouter><Sidebar /></MemoryRouter>);
    openEverything();
    expect(screen.queryByRole('link', { name: 'Time spent copying into the books' })).toBeNull();
    unmount();

    actor.accountingHandoff = true;
    render(<MemoryRouter><Sidebar /></MemoryRouter>);
    openEverything();
    expect(screen.getByRole('link', { name: 'Time spent copying into the books' }).getAttribute('href')).toBe('/reports/accounting-handoff');
  });

  it('never shows it to client users or staff without payroll operations', () => {
    actor.accountingHandoff = true;
    actor.allowed = false;
    const { unmount } = render(<MemoryRouter><Sidebar /></MemoryRouter>);
    openEverything();
    expect(screen.queryByRole('link', { name: 'Time spent copying into the books' })).toBeNull();
    unmount();

    actor.allowed = true;
    actor.role = 'client';
    render(<MemoryRouter><Sidebar /></MemoryRouter>);
    openEverything();
    expect(screen.queryByRole('link', { name: 'Time spent copying into the books' })).toBeNull();
  });
});

describe('Similar timekeeping choice pages', () => {
  it('tells Assignments apart from Client & task choices with a short hint under each', () => {
    actor.delegated = true;
    actor.demo = true;
    render(<MemoryRouter><Sidebar /></MemoryRouter>);
    const schedules = screen.getByRole('link', { name: 'Assignments' });
    const clients = screen.getByRole('link', { name: 'Client & task choices' });
    expect(schedules.getAttribute('href')).toBe('/companies/7/timekeeping-assignments');
    expect(clients.getAttribute('href')).toBe('/companies/7/timekeeping-practice-choices');
    expect(schedules.textContent).toContain('Sites and work categories for hourly staff');
    expect(clients.textContent).toContain('The practice’s clients, categories and tasks');
    expect(screen.getByRole('link', { name: /Tax time history/ }).getAttribute('href')).toBe('/companies/7/timekeeping-staff-time-history');
  });

  it('links Staff hours for a demo client only, so live clients see no change while it ships dark', () => {
    actor.delegated = true;
    actor.demo = true;
    const view = render(<MemoryRouter><Sidebar /></MemoryRouter>);
    const hours = screen.getByRole('link', { name: 'Staff hours' });
    expect(hours.getAttribute('href')).toBe('/companies/7/timekeeping-hours-report');
    expect(hours.textContent).toContain('Period hours, flags and saved exports');

    actor.demo = false;
    view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
    expect(screen.queryByRole('link', { name: 'Staff hours' })).toBeNull();
  });
});

describe('Account menu', () => {
  it('switches a dual-role login to its employee app and time entry only when the server names them', () => {
    const view = render(<MemoryRouter><Sidebar /></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: 'Open account menu' }));
    expect(screen.queryByRole('link', { name: 'My employee app' })).toBeNull();
    expect(screen.queryByRole('link', { name: /^Time for costing/ })).toBeNull();

    actor.employeeAppUrl = 'https://employees.example.test';
    actor.timeEntryUrl = 'https://employees.example.test/time';
    view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
    expect(screen.getByRole('link', { name: 'My employee app' }).getAttribute('href')).toBe('https://employees.example.test');
    const timeLink = screen.getByRole('link', { name: /^Time for costing/ });
    expect(timeLink.getAttribute('href')).toBe('https://employees.example.test/time');
    expect(timeLink.textContent).toContain('Not paid time');
    expect(timeLink.getAttribute('title')).toMatch(/isn't paid time/);
    for (const name of ['Account & security', 'My employee app', /^Time for costing/, 'Notifications']) {
      expect(screen.getByRole('link', { name }).className).toContain('min-h-11');
    }
    expect(screen.getByRole('button', { name: 'Log out' }).className).toContain('min-h-11');
  });

  it('offers each firm’s tax portal to a login that also has a tax profile', () => {
    const view = render(<MemoryRouter><Sidebar /></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: 'Open account menu' }));
    expect(screen.queryByRole('link', { name: /My tax portal/ })).toBeNull();

    actor.taxPortals = [{ organization_id: 1, organization_name: 'Sample Tax Firm', portal_url: 'https://sample-firm.portal.portal-base.example.test' }];
    view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
    const portal = screen.getByRole('link', { name: /My tax portal/ });
    expect(portal.getAttribute('href')).toBe('https://sample-firm.portal.portal-base.example.test');
    expect(portal.textContent).toContain('Sample Tax Firm');
    expect(portal.className).toContain('min-h-11');
  });

  it('never turns an unsafe server link into a menu entry', () => {
    actor.employeeAppUrl = 'javascript:alert(1)';
    actor.timeEntryUrl = 'http://employees.example.test/time';
    render(<MemoryRouter><Sidebar /></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: 'Open account menu' }));
    expect(screen.queryByRole('link', { name: 'My employee app' })).toBeNull();
    expect(screen.queryByRole('link', { name: /^Time for costing/ })).toBeNull();
  });

  it('hands Log out to Clerk and never routes to the lazy /login page in place', async () => {
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_synthetic');
    let finishSignOut!: () => void;
    signOutMock.mockReturnValue(new Promise<void>((resolve) => { finishSignOut = resolve; }));
    function Path() { return <output data-testid="path">{useLocation().pathname}</output>; }
    render(<MemoryRouter initialEntries={['/app']}><Sidebar /><Path /></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: 'Open account menu' }));
    fireEvent.click(screen.getByRole('button', { name: 'Log out' }));
    expect(signOutMock).toHaveBeenCalledExactlyOnceWith({ redirectUrl: '/login', showSigningOut: true });

    // Let the whole handler finish: after a deploy the old sign-in chunk is
    // gone, so an in-app route to /login showed "Something went wrong".
    await act(async () => { finishSignOut(); await Promise.resolve(); });
    await act(async () => {});
    expect(screen.getByTestId('path').textContent).toBe('/app');
  });

  it('routes to /login itself in dev mode, where no Clerk page change follows', async () => {
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
    function Path() { return <output data-testid="path">{useLocation().pathname}</output>; }
    render(<MemoryRouter initialEntries={['/app']}><Sidebar /><Path /></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: 'Open account menu' }));
    fireEvent.click(screen.getByRole('button', { name: 'Log out' }));
    await waitFor(() => expect(screen.getByTestId('path').textContent).toBe('/login'));
  });

  it('links to account & security and personal notification settings for staff and clients', () => {
    const onNavigate = vi.fn();
    const view = render(<MemoryRouter><Sidebar onNavigate={onNavigate} /></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: 'Open account menu' }));

    const securityLink = screen.getByRole('link', { name: 'Account & security' });
    expect(securityLink.getAttribute('href')).toBe('/app/account-security');
    expect(securityLink.className).toContain('min-h-11');
    expect(screen.getByRole('link', { name: "What's new" }).getAttribute('href')).toBe('/app/whats-new');
    expect(screen.queryByTestId('whats-new-unread-pill')).toBeNull();
    expect(screen.getByRole('link', { name: 'Notifications' }).getAttribute('href')).toBe('/app/notifications');

    fireEvent.click(securityLink);
    expect(onNavigate).toHaveBeenCalledTimes(1);

    actor.role = 'client';
    releaseNotesUnread.hasUnread = true;
    view.rerender(<MemoryRouter><Sidebar onNavigate={onNavigate} /></MemoryRouter>);
    expect(screen.getByTestId('account-menu-unread-dot')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Open account menu (unread updates)' }));
    expect(screen.getByRole('link', { name: 'Account & security' }).getAttribute('href')).toBe('/app/account-security');
    const whatsNewLink = screen.getByRole('link', { name: /What's new \(unread updates\)/ });
    expect(whatsNewLink.getAttribute('href')).toBe('/app/whats-new');
    expect(whatsNewLink.className).toContain('min-h-11');
    const unreadPill = screen.getByTestId('whats-new-unread-pill');
    expect(unreadPill.textContent).toBe('New');
    expect(unreadPill.getAttribute('aria-hidden')).toBe('true');
    expect(unreadPill.getAttribute('aria-label')).toBeNull();
  });
});


it('highlights only Inbox when visiting its route', () => {
  render(<MemoryRouter initialEntries={['/app/client-inbox']}><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Client overview' }).getAttribute('aria-current')).toBeNull();
  expect(screen.getByRole('link', { name: 'Inbox' }).getAttribute('aria-current')).toBe('page');
});

it('shows sentence-case client navigation including Pay period files to every portal client', () => {
  actor.role = 'client';
  const view = render(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Pay period files' })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Employee contact details' })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Pay periods' })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Change requests' })).toBeTruthy();
  actor.mosa = true;
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Pay period files' })).toBeTruthy();
});

it('highlights only Contact details when visiting its route', () => {
  render(<MemoryRouter initialEntries={['/companies/7/employees/contact-details']}><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Employees' }).getAttribute('aria-current')).toBeNull();
  expect(screen.getByRole('link', { name: 'Contact details' }).getAttribute('aria-current')).toBe('page');
});

it('highlights only Saved payees, not its parent Payments & check register, on the saved payees page', () => {
  const view = render(<MemoryRouter initialEntries={['/checks-payments/saved-payees']}><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Payments & check register' }).getAttribute('aria-current')).toBeNull();
  expect(screen.getByRole('link', { name: 'Saved payees & templates' }).getAttribute('aria-current')).toBe('page');
  view.unmount();

  render(<MemoryRouter initialEntries={['/checks-payments']}><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Payments & check register' }).getAttribute('aria-current')).toBe('page');
  expect(screen.getByRole('link', { name: 'Saved payees & templates' }).getAttribute('aria-current')).toBeNull();
});

it.each([
  ['/checks-payments', 'Payments & check register'],
  ['/checks-payments/catch-up', 'Payments & check register'],
  ['/checks-payments/saved-payees', 'Saved payees & templates'],
])('highlights exactly one Payments & check register destination on %s', (path, current) => {
  render(<MemoryRouter initialEntries={[path]}><Sidebar /></MemoryRouter>);
  for (const name of ['Payments & check register', 'Saved payees & templates']) {
    expect(screen.getByRole('link', { name }).getAttribute('aria-current')).toBe(name === current ? 'page' : null);
  }
});

it('routes Hours exports to ?tab=report and highlights the matching Time & shifts entry on review, report, and legacy export URLs', () => {
  actor.demo = true;
  actor.delegated = true;

  const reviewView = render(<MemoryRouter initialEntries={['/companies/7/timekeeping-review']}><Sidebar /></MemoryRouter>);
  const hoursExportsLink = screen.getByRole('link', { name: 'Hours exports' });
  expect(hoursExportsLink.getAttribute('href')).toBe('/companies/7/timekeeping-review?tab=report');
  expect(screen.getByRole('link', { name: 'Review shifts' }).getAttribute('aria-current')).toBe('page');
  expect(hoursExportsLink.getAttribute('aria-current')).toBeNull();
  reviewView.unmount();

  const reportView = render(<MemoryRouter initialEntries={['/companies/7/timekeeping-review?tab=report']}><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Review shifts' }).getAttribute('aria-current')).toBeNull();
  expect(screen.getByRole('link', { name: 'Hours exports' }).getAttribute('aria-current')).toBe('page');
  reportView.unmount();

  render(<MemoryRouter initialEntries={['/companies/7/timekeeping-workforce-exports']}><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Review shifts' }).getAttribute('aria-current')).toBeNull();
  expect(screen.getByRole('link', { name: 'Hours exports' }).getAttribute('aria-current')).toBe('page');
});

it('hides the command shortcut badge on mobile viewports', () => {
  render(<MemoryRouter><Sidebar onOpenCommandPalette={vi.fn()} /></MemoryRouter>);
  const commandButton = screen.getByRole('button', { name: 'Find a page or client…' });
  const shortcutBadge = commandButton.querySelector('span.ml-auto');
  expect(shortcutBadge?.className).toContain('hidden');
  expect(shortcutBadge?.className).toContain('lg:inline-flex');
});

it.each(['manager', 'viewer'])('shows client branding navigation only to a %s when employee_portal_enabled is on', (access) => {
  actor.role = 'client';
  actor.access = access;
  actor.employeePortalEnabled = true;
  render(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(Boolean(screen.queryByRole('link', { name: 'Employee app branding & help' }))).toBe(access === 'manager');
  expect(screen.getByText(access === 'manager' ? 'Client manager' : 'Client viewer')).toBeTruthy();
});

it('hides all 3 Employee app links from client users when employee_portal_enabled is off or omitted, auto-shows when on, and leaves staff unchanged', () => {
  actor.role = 'client';
  actor.access = 'manager';
  actor.employeePortalEnabled = false;
  const view = render(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.queryByRole('link', { name: 'Employee app' })).toBeNull();
  expect(screen.queryByRole('link', { name: 'App sign-ups' })).toBeNull();
  expect(screen.queryByRole('link', { name: 'Employee app branding & help' })).toBeNull();

  // Fail closed when omitted from company payload.
  actor.employeePortalEnabled = undefined;
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.queryByRole('link', { name: 'Employee app' })).toBeNull();
  expect(screen.queryByRole('link', { name: 'App sign-ups' })).toBeNull();
  expect(screen.queryByRole('link', { name: 'Employee app branding & help' })).toBeNull();

  // Client manager sees all 3 once employee_portal_enabled turns on.
  actor.employeePortalEnabled = true;
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Employee app' }).getAttribute('href')).toBe('/companies/7/employee-app/rollout');
  expect(screen.getByRole('link', { name: 'App sign-ups' }).getAttribute('href')).toBe('/companies/7/employee-app/status');
  expect(screen.getByRole('link', { name: 'Employee app branding & help' }).getAttribute('href')).toBe('/companies/7/employee-app');

  // Client viewer sees rollout + status when on, never branding & help.
  actor.access = 'viewer';
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Employee app' })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'App sign-ups' })).toBeTruthy();
  expect(screen.queryByRole('link', { name: 'Employee app branding & help' })).toBeNull();

  // Client viewer with employee_portal_enabled off sees none of the 3.
  actor.employeePortalEnabled = false;
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.queryByRole('link', { name: 'Employee app' })).toBeNull();
  expect(screen.queryByRole('link', { name: 'App sign-ups' })).toBeNull();
  expect(screen.queryByRole('link', { name: 'Employee app branding & help' })).toBeNull();

  // Staff visibility is unchanged even when employee_portal_enabled is false.
  actor.role = 'accountant';
  actor.delegated = true;
  actor.employeePortalEnabled = false;
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  openEverything();
  expect(screen.getByRole('link', { name: 'Employee app' })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'App sign-ups' })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Employee app branding & help' })).toBeTruthy();
});

it('shows Team Access navigation only to client managers when payroll.firm_ops is ON and never to viewers or when OFF', () => {
  actor.role = 'client';
  actor.access = 'manager';
  actor.firmOpsEnabled = false;
  const view = render(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.queryByRole('link', { name: 'Who can sign in' })).toBeNull();

  actor.firmOpsEnabled = true;
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Who can sign in' }).getAttribute('href')).toBe('/team-access');

  actor.access = 'viewer';
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.queryByRole('link', { name: 'Who can sign in' })).toBeNull();

  actor.access = 'manager';
  actor.practicePortal = true;
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.queryByRole('link', { name: 'Who can sign in' })).toBeNull();
});

it('keeps Updates to verify dormant and exposes it to payroll operators when a client is active or has open work', () => {
  const view = render(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.queryByRole('link', { name: 'Updates to verify' })).toBeNull();
  actor.otherOpen = true;
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Updates to verify' }).getAttribute('href')).toBe('/companies/9/verifications');
  actor.queue = true;
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.getByRole('link', { name: 'Updates to verify' }).getAttribute('href')).toBe('/companies/7/verifications');
  actor.role = 'client';
  view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
  expect(screen.queryByRole('link', { name: 'Updates to verify' })).toBeNull();
});

describe('Client portal sidebar branding', () => {
  it('shows the active company logo and name for client users via the authenticated logo route', async () => {
    vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:client-logo');
    vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => undefined);
    getBlobMock.mockResolvedValue({ blob: new Blob(['png'], { type: 'image/png' }) });
    actor.role = 'client';
    actor.logoDigest = '0123456789abcdef';
    actor.displayName = 'Harbor Finch Kitchen';

    render(<MemoryRouter><Sidebar /></MemoryRouter>);

    await waitFor(() => expect(getBlobMock).toHaveBeenCalledWith('/client/employee_app_settings/logo', undefined, {
      companyId: 7,
      notifyMaintenance: false,
    }));
    const img = await screen.findByAltText('Harbor Finch Kitchen logo') as HTMLImageElement;
    expect(img.getAttribute('src')).toBe('blob:client-logo');
    expect(screen.getByText('Harbor Finch Kitchen')).toBeTruthy();
    expect(screen.getByText('Client portal')).toBeTruthy();
    expect(screen.queryByText('CP')).toBeNull();
  });

  it('uses a neutral portal label when the client has no logo or firm name', () => {
    actor.role = 'client';
    const view = render(<MemoryRouter><Sidebar /></MemoryRouter>);
    expect(screen.getByText('Client portal')).toBeTruthy();
    expect(screen.queryByText('Cornerstone Payroll')).toBeNull();
    expect(getBlobMock).not.toHaveBeenCalled();

    // Staff view stays Cornerstone Payroll even when the active company has a logo.
    actor.role = 'accountant';
    actor.logoDigest = '0123456789abcdef';
    actor.displayName = 'Harbor Finch Kitchen';
    view.rerender(<MemoryRouter><Sidebar /></MemoryRouter>);
    expect(screen.getByText('CP')).toBeTruthy();
    expect(screen.getByText('Cornerstone Payroll')).toBeTruthy();
    expect(screen.queryByAltText('Harbor Finch Kitchen logo')).toBeNull();
    expect(getBlobMock).not.toHaveBeenCalled();
  });
});
