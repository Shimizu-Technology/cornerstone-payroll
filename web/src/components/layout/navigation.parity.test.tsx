// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { AuthEntitlements, StaffAuthEntitlements } from '@/services/platform-entitlements';
import { Sidebar } from './Sidebar';
import { CommandPalette } from './CommandPalette';

type TestRole = 'super_admin' | 'org_admin' | 'manager' | 'accountant' | 'client';
type ClientKind = 'demo' | 'normal' | 'no_portals';

const ROLE_CAPABILITIES: Record<TestRole, string[]> = {
  super_admin: [
    'payroll_operations',
    'manage_payroll_fields',
    'use_printer_profiles',
    'manage_own_aire_account_link',
    'view_client_profitability',
    'start_view_as',
    'manage_employee_app_switch',
    'manage_organization_modules',
  ],
  org_admin: [
    'payroll_operations',
    'manage_payroll_fields',
    'use_printer_profiles',
    'manage_own_aire_account_link',
    'view_client_profitability',
    'manage_employee_app_switch',
    'manage_organization_modules',
  ],
  manager: [
    'payroll_operations',
    'manage_payroll_fields',
    'use_printer_profiles',
    'manage_own_aire_account_link',
  ],
  accountant: [
    'payroll_operations',
    'manage_payroll_fields',
    'use_printer_profiles',
    'manage_own_aire_account_link',
  ],
  client: [],
};

const ROLE_CLIENT_CAPABILITIES: Record<TestRole, string[]> = {
  super_admin: ['manage_client_configuration', 'manage_client_administration'],
  org_admin: ['manage_client_configuration', 'manage_client_administration'],
  manager: ['manage_client_configuration', 'manage_client_administration'],
  accountant: [],
  client: [],
};

const state = vi.hoisted(() => ({
  role: 'super_admin' as TestRole,
  clientAccessLevel: 'manager' as 'manager' | 'viewer',
  entitlements: undefined as AuthEntitlements | null | undefined,
  company: {
    id: 7,
    name: 'Acme Payroll Co',
    active: true,
    demo: false,
    organization_id: 1,
    historical_payroll_enabled: false,
    firm_ops_enabled: false,
    practice_portal: false,
    form_941x_workspace_available: false,
    client_managed_employee_lifecycle: false,
    has_open_employee_verifications: false,
    client_capabilities: [] as string[],
  },
  w2cAvailable: false,
}));

vi.mock('@/services/api', () => ({ apiClient: { getBlobWithParams: vi.fn() } }));
vi.mock('@/hooks/usePortalCounts', () => ({ usePortalCounts: () => null }));
vi.mock('@/hooks/useW2cCorrectionsAvailability', () => ({
  useW2cCorrectionsAvailability: () => state.w2cAvailable,
}));
vi.mock('@/support/grant', () => ({ supportToken: null }));
vi.mock('./CompanySwitcher', () => ({ CompanySwitcher: () => null }));
vi.mock('./OrganizationSwitcher', () => ({ OrganizationSwitcher: () => null }));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: {
      id: 1,
      role: state.role,
      organization_id: 1,
      client_access_level: state.role === 'client' ? state.clientAccessLevel : 'manager',
      name: 'Test User',
      email: 'test@example.test',
      company_capabilities: { 7: state.company.client_capabilities },
    },
    entitlements: state.entitlements,
    isAdmin: state.role === 'super_admin' || state.role === 'org_admin',
    isSuperAdmin: state.role === 'super_admin',
    isAccountant: state.role === 'accountant',
    isClient: state.role === 'client',
    signOut: vi.fn(),
    hasCapability: (capability: string) => ROLE_CAPABILITIES[state.role].includes(capability),
  }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: state.company.id,
    activeOrganizationId: 1,
    companies: [state.company],
    activeCompany: state.company,
    canViewClientManagement: state.role !== 'client',
    canSwitchCompany: false,
    switchCompany: vi.fn(),
  }),
}));

function staffEntitlements(companyModules: string[]): StaffAuthEntitlements {
  return {
    organization_id: 1,
    organization_modules: ['org.firm_ops'],
    organization_enforcement_mode: 'enforced',
    organization_legacy: false,
    company_id: 7,
    company_plan: companyModules.includes('company.timekeeping')
      ? 'workforce_suite'
      : companyModules.includes('company.portals_and_hr')
        ? 'portals_hr'
        : 'base',
    company_addons: [],
    company_modules: companyModules,
    company_legacy: false,
    payer_type: 'firm',
    enforcement_mode: 'enforced',
    limits_summary: {
      live_payroll_clients: { count: 1, limit: null, unlimited: true, over_limit: false },
      staff_seats: {
        count: 1,
        regular_limit: null,
        seasonal_limit: null,
        seasonal_seats_active_until: null,
        seasonal_boost_active: false,
        capacity: null,
        unlimited: true,
        over_limit: false,
      },
      custom_domain_limit: null,
    },
  };
}

function configureScenario(role: TestRole, clientKind: ClientKind) {
  state.role = role;
  state.clientAccessLevel = 'manager';
  state.w2cAvailable = false;

  const companyModules =
    clientKind === 'demo'
      ? ['core.payroll', 'company.portals_and_hr', 'company.timekeeping']
      : clientKind === 'normal'
        ? ['core.payroll', 'company.portals_and_hr']
        : ['core.payroll'];

  state.company = {
    id: 7,
    name: clientKind === 'demo' ? 'Demo Client' : 'Normal Client',
    active: true,
    demo: clientKind === 'demo',
    organization_id: 1,
    historical_payroll_enabled: false,
    firm_ops_enabled: false,
    practice_portal: false,
    form_941x_workspace_available: false,
    client_managed_employee_lifecycle: false,
    has_open_employee_verifications: false,
    client_capabilities: ROLE_CLIENT_CAPABILITIES[role],
  };

  state.entitlements =
    role === 'client'
      ? { company_modules: companyModules, enforcement_mode: 'enforced' }
      : staffEntitlements(companyModules);
}

interface RenderedSidebarSection {
  section: string;
  items: Array<{ label: string; href: string | null }>;
}

/** Reads every section heading and link (label + href) rendered inside the sidebar <nav>. */
function readSidebarSections(): RenderedSidebarSection[] {
  const nav = screen.getByRole('navigation');
  const sections: RenderedSidebarSection[] = [];
  let currentHeading = 'Primary';

  for (const child of Array.from(nav.children)) {
    const links = Array.from(child.querySelectorAll('a'));
    if (links.length === 0) {
      currentHeading = child.textContent?.trim() || currentHeading;
    } else {
      sections.push({
        section: currentHeading,
        items: links.map((link) => ({
          label: link.textContent?.trim() ?? '',
          href: link.getAttribute('href'),
        })),
      });
    }
  }
  return sections;
}

const PRIMARY_STAFF_WITH_PORTALS = [
  { label: 'Home', href: '/app' },
  { label: 'Client Inbox', href: '/app/client-inbox' },
  { label: 'Agency Notices', href: '/app/agency-notices' },
  { label: 'Employees', href: '/companies/7/employees' },
  { label: 'Employee app', href: '/companies/7/employee-app/rollout' },
  { label: 'Employee app status', href: '/companies/7/employee-app/status' },
  { label: 'Contact Details', href: '/companies/7/employees/contact-details' },
  { label: 'Departments', href: '/departments' },
  { label: 'Pay Periods', href: '/companies/7/pay-runs' },
  { label: 'Checks & Payments', href: '/checks-payments' },
  { label: 'Reports', href: '/reports' },
  { label: 'Year-End Filing', href: '/year-end' },
  { label: 'Employee Loans', href: '/employee-loans' },
];

const PRIMARY_STAFF_NO_PORTALS = PRIMARY_STAFF_WITH_PORTALS.filter(
  (item) => item.label !== 'Employee app' && item.label !== 'Employee app status',
);

const PRIMARY_CLIENT_WITH_PORTALS = [
  { label: 'Dashboard', href: '/app' },
  { label: 'Pay period files', href: '/payroll-files' },
  { label: 'Messages', href: '/messages' },
  { label: 'Employees', href: '/companies/7/employees' },
  { label: 'Employee app', href: '/companies/7/employee-app/rollout' },
  { label: 'Employee app status', href: '/companies/7/employee-app/status' },
  { label: 'Contact details', href: '/companies/7/employees/contact-details' },
  { label: 'Departments', href: '/departments' },
  { label: 'Pay periods', href: '/companies/7/pay-runs' },
  { label: 'Reports', href: '/reports' },
  { label: 'Documents', href: '/documents' },
  { label: 'Change requests', href: '/change-requests' },
  { label: 'Support access', href: '/support-access' },
];

const PRIMARY_CLIENT_NO_PORTALS = PRIMARY_CLIENT_WITH_PORTALS.filter(
  (item) => item.label !== 'Employee app' && item.label !== 'Employee app status',
);

const TOOLS_ADMIN = [
  { label: 'Timecard OCR', href: '/tools/timecard-ocr' },
  { label: 'Transmittal Builder', href: '/tools/transmittals' },
  { label: 'Finance Overview', href: '/tools/finance' },
  { label: 'Client Profitability', href: '/reports/client-profitability' },
  { label: 'Invoice Center', href: '/tools/invoices' },
  { label: 'Bills & Purchases', href: '/tools/expenses' },
];

const TOOLS_NON_ADMIN = [
  { label: 'Timecard OCR', href: '/tools/timecard-ocr' },
  { label: 'Transmittal Builder', href: '/tools/transmittals' },
];

const TIMEKEEPING_DEMO_SETTINGS = [
  { label: 'Schedules & work choices', href: '/companies/7/timekeeping-assignments' },
  { label: 'Site kiosks', href: '/companies/7/timekeeping-kiosks' },
  { label: 'Shift review & corrections', href: '/companies/7/timekeeping-review' },
  { label: 'Roles & access', href: '/companies/7/timekeeping-roles-access' },
  { label: 'Hours exports', href: '/companies/7/timekeeping-workforce-exports' },
  { label: 'Timekeeping activity', href: '/companies/7/timekeeping-activity-history' },
];

const PORTAL_ADMIN_WITH_CONFIG = [
  { label: 'Pay Period Files', href: '/settings/payroll-submissions' },
  { label: 'Client Messages', href: '/settings/client-messages' },
  { label: 'Client Documents', href: '/settings/client-documents' },
  { label: 'Change Requests', href: '/settings/client-change-requests' },
];

const PORTAL_ADMIN_NO_CONFIG = PORTAL_ADMIN_WITH_CONFIG.filter((item) => item.label !== 'Change Requests');

function expectedAdminItems(opts: { superAdmin: boolean; demo: boolean }) {
  return [
    ...(opts.superAdmin ? [{ label: 'Organizations', href: '/settings/organizations' }] : []),
    { label: 'Live Activity', href: '/settings/activity' },
    { label: 'Client Management', href: '/settings/clients' },
    { label: 'Organization package', href: '/settings/organization-package' },
    { label: 'Firm defaults', href: '/settings/organization-package?tab=firm-defaults' },
    { label: 'Firm checklists', href: '/settings/organization-package?tab=checklists' },
    { label: 'Tax Configuration', href: '/settings/tax-config' },
    { label: 'User Management', href: '/settings/users' },
    ...(opts.demo ? [{ label: 'Demo access', href: '/settings/demo-access' }] : []),
    { label: 'Activity History', href: '/settings/audit-logs' },
  ];
}

function expectedAdminSettings(opts: { superAdmin: boolean; demo: boolean; portals: boolean }) {
  return [
    ...(opts.superAdmin ? [{ label: 'Sign in as', href: '/app/sign-in-as' }] : []),
    { label: 'Standing Changes', href: '/standing-changes' },
    { label: 'Time tracking account', href: '/app/aire-account-connection' },
    { label: 'How this client runs', href: '/companies/7/operating-profile' },
    { label: 'Company package', href: '/companies/7/package' },
    { label: 'Close-out checklist', href: '/companies/7/closeout-checklist' },
    { label: 'Pay Schedule', href: '/pay-schedule-settings' },
    ...(opts.portals
      ? [
          { label: 'Employee app branding & help', href: '/companies/7/employee-app' },
          { label: 'Employee app switch', href: '/companies/7/employee-app/switch' },
        ]
      : []),
    ...(opts.demo ? TIMEKEEPING_DEMO_SETTINGS : []),
    { label: 'My Printer & Checks', href: '/check-settings' },
    { label: 'Payroll Fields', href: '/payroll-fields' },
    { label: 'Payroll Reminders', href: '/payroll-reminders' },
    { label: 'Time Tracking Sources', href: '/time-tracking-sources' },
    { label: 'Review AIRE history', href: '/app/aire-history-approval' },
  ];
}

function expectedManagerSettings(opts: { demo: boolean; portals: boolean }) {
  return [
    { label: 'Standing Changes', href: '/standing-changes' },
    { label: 'Time tracking account', href: '/app/aire-account-connection' },
    { label: 'How this client runs', href: '/companies/7/operating-profile' },
    { label: 'Company package', href: '/companies/7/package' },
    { label: 'Close-out checklist', href: '/companies/7/closeout-checklist' },
    { label: 'Pay Schedule', href: '/pay-schedule-settings' },
    ...(opts.portals ? [{ label: 'Employee app branding & help', href: '/companies/7/employee-app' }] : []),
    ...(opts.demo ? TIMEKEEPING_DEMO_SETTINGS : []),
    { label: 'My Printer & Checks', href: '/check-settings' },
    { label: 'Payroll Fields', href: '/payroll-fields' },
    { label: 'Payroll Reminders', href: '/payroll-reminders' },
  ];
}

const ACCOUNTANT_SETTINGS = [
  { label: 'Time tracking account', href: '/app/aire-account-connection' },
  { label: 'How this client runs', href: '/companies/7/operating-profile' },
  { label: 'Company package', href: '/companies/7/package' },
  { label: 'My Printer & Checks', href: '/check-settings' },
  { label: 'Payroll Fields', href: '/payroll-fields' },
  { label: 'Review AIRE history', href: '/app/aire-history-approval' },
];

beforeEach(() => {
  Element.prototype.scrollIntoView = vi.fn();
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('Sidebar parity matrix across roles and client types', () => {
  const cases: Array<{ role: TestRole; clientKind: ClientKind; expected: RenderedSidebarSection[] }> = [
    // Super Admin
    {
      role: 'super_admin',
      clientKind: 'demo',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', items: TOOLS_ADMIN },
        { section: 'Settings', items: expectedAdminSettings({ superAdmin: true, demo: true, portals: true }) },
        { section: 'Client Portal', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', items: expectedAdminItems({ superAdmin: true, demo: true }) },
      ],
    },
    {
      role: 'super_admin',
      clientKind: 'normal',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', items: TOOLS_ADMIN },
        { section: 'Settings', items: expectedAdminSettings({ superAdmin: true, demo: false, portals: true }) },
        { section: 'Client Portal', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', items: expectedAdminItems({ superAdmin: true, demo: false }) },
      ],
    },
    {
      role: 'super_admin',
      clientKind: 'no_portals',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_NO_PORTALS },
        { section: 'Tools', items: TOOLS_ADMIN },
        { section: 'Settings', items: expectedAdminSettings({ superAdmin: true, demo: false, portals: false }) },
        { section: 'Client Portal', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', items: expectedAdminItems({ superAdmin: true, demo: false }) },
      ],
    },
    // Organization Admin
    {
      role: 'org_admin',
      clientKind: 'demo',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', items: TOOLS_ADMIN },
        { section: 'Settings', items: expectedAdminSettings({ superAdmin: false, demo: true, portals: true }) },
        { section: 'Client Portal', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', items: expectedAdminItems({ superAdmin: false, demo: true }) },
      ],
    },
    {
      role: 'org_admin',
      clientKind: 'normal',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', items: TOOLS_ADMIN },
        { section: 'Settings', items: expectedAdminSettings({ superAdmin: false, demo: false, portals: true }) },
        { section: 'Client Portal', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', items: expectedAdminItems({ superAdmin: false, demo: false }) },
      ],
    },
    {
      role: 'org_admin',
      clientKind: 'no_portals',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_NO_PORTALS },
        { section: 'Tools', items: TOOLS_ADMIN },
        { section: 'Settings', items: expectedAdminSettings({ superAdmin: false, demo: false, portals: false }) },
        { section: 'Client Portal', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', items: expectedAdminItems({ superAdmin: false, demo: false }) },
      ],
    },
    // Manager
    {
      role: 'manager',
      clientKind: 'demo',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', items: TOOLS_NON_ADMIN },
        { section: 'Settings', items: expectedManagerSettings({ demo: true, portals: true }) },
        { section: 'Client Portal', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Clients', items: [{ label: 'Client Management', href: '/settings/clients' }] },
      ],
    },
    {
      role: 'manager',
      clientKind: 'normal',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', items: TOOLS_NON_ADMIN },
        { section: 'Settings', items: expectedManagerSettings({ demo: false, portals: true }) },
        { section: 'Client Portal', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Clients', items: [{ label: 'Client Management', href: '/settings/clients' }] },
      ],
    },
    {
      role: 'manager',
      clientKind: 'no_portals',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_NO_PORTALS },
        { section: 'Tools', items: TOOLS_NON_ADMIN },
        { section: 'Settings', items: expectedManagerSettings({ demo: false, portals: false }) },
        { section: 'Client Portal', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Clients', items: [{ label: 'Client Management', href: '/settings/clients' }] },
      ],
    },
    // Accountant
    {
      role: 'accountant',
      clientKind: 'demo',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', items: TOOLS_NON_ADMIN },
        { section: 'Settings', items: ACCOUNTANT_SETTINGS },
        { section: 'Client Portal', items: PORTAL_ADMIN_NO_CONFIG },
        { section: 'Activity', items: [{ label: 'Activity History', href: '/settings/audit-logs' }] },
        { section: 'Clients', items: [{ label: 'Client Management', href: '/settings/clients' }] },
      ],
    },
    {
      role: 'accountant',
      clientKind: 'normal',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', items: TOOLS_NON_ADMIN },
        { section: 'Settings', items: ACCOUNTANT_SETTINGS },
        { section: 'Client Portal', items: PORTAL_ADMIN_NO_CONFIG },
        { section: 'Activity', items: [{ label: 'Activity History', href: '/settings/audit-logs' }] },
        { section: 'Clients', items: [{ label: 'Client Management', href: '/settings/clients' }] },
      ],
    },
    {
      role: 'accountant',
      clientKind: 'no_portals',
      expected: [
        { section: 'Primary', items: PRIMARY_STAFF_NO_PORTALS },
        { section: 'Tools', items: TOOLS_NON_ADMIN },
        { section: 'Settings', items: ACCOUNTANT_SETTINGS },
        { section: 'Client Portal', items: PORTAL_ADMIN_NO_CONFIG },
        { section: 'Activity', items: [{ label: 'Activity History', href: '/settings/audit-logs' }] },
        { section: 'Clients', items: [{ label: 'Client Management', href: '/settings/clients' }] },
      ],
    },
    // Client portal user (manager)
    {
      role: 'client',
      clientKind: 'demo',
      expected: [
        { section: 'Primary', items: PRIMARY_CLIENT_WITH_PORTALS },
        { section: 'Settings', items: [{ label: 'Employee app branding & help', href: '/companies/7/employee-app' }] },
      ],
    },
    {
      role: 'client',
      clientKind: 'normal',
      expected: [
        { section: 'Primary', items: PRIMARY_CLIENT_WITH_PORTALS },
        { section: 'Settings', items: [{ label: 'Employee app branding & help', href: '/companies/7/employee-app' }] },
      ],
    },
    {
      role: 'client',
      clientKind: 'no_portals',
      expected: [{ section: 'Primary', items: PRIMARY_CLIENT_NO_PORTALS }],
    },
  ];

  it.each(cases)('renders exact sidebar sections and items for $role on $clientKind client', ({ role, clientKind, expected }) => {
    configureScenario(role, clientKind);
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expected);
  });
});

describe('Behavior fix 1: Employee app links follow company.portals_and_hr in both Sidebar and ⌘K', () => {
  it.each(['org_admin', 'client'] as const)(
    'hides all Employee app links for %s when an enforced plan lacks company.portals_and_hr',
    async (role) => {
      configureScenario(role, 'no_portals');
      render(
        <MemoryRouter>
          <Sidebar />
          <CommandPalette open onOpenChange={vi.fn()} />
        </MemoryRouter>,
      );

      for (const name of ['Employee app', 'Employee app status', 'Employee app branding & help', 'Employee app switch']) {
        expect(screen.queryByRole('link', { name })).toBeNull();
      }

      const input = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');
      await userEvent.setup().type(input, 'Employee app');
      const dialog = screen.getByRole('dialog', { name: 'Command palette' });
      expect(within(dialog).queryByRole('button', { name: /Employee app/i })).toBeNull();
    },
  );
});

describe('Behavior fix 3: Every visible sidebar entry is findable in ⌘K for each role', { timeout: 30_000 }, () => {
  function LocationEcho() {
    const location = useLocation();
    return <output data-testid="current-location">{`${location.pathname}${location.search}`}</output>;
  }

  it.each(['super_admin', 'org_admin', 'manager', 'accountant', 'client'] as const)(
    'finds every visible sidebar entry in ⌘K and navigates to the same route for %s',
    async (role) => {
      configureScenario(role, 'demo');
      if (role !== 'client') {
        state.company.historical_payroll_enabled = true;
        state.company.form_941x_workspace_available = true;
        state.company.client_managed_employee_lifecycle = true;
        state.w2cAvailable = true;
      } else {
        state.company.firm_ops_enabled = true;
      }

      const { unmount } = render(
        <MemoryRouter>
          <Sidebar />
        </MemoryRouter>,
      );
      const sidebarItems = readSidebarSections().flatMap((section) => section.items);
      expect(sidebarItems.length).toBeGreaterThan(0);
      unmount();

      const user = userEvent.setup();
      render(
        <MemoryRouter initialEntries={['/initial']}>
          <LocationEcho />
          <CommandPalette open onOpenChange={vi.fn()} />
        </MemoryRouter>,
      );

      const input = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');
      const dialog = screen.getByRole('dialog', { name: 'Command palette' });

      for (const item of sidebarItems) {
        await user.clear(input);
        await user.type(input, item.label);

        const buttons = within(dialog)
          .getAllByRole('button')
          .filter((button) => button.getAttribute('aria-label') !== 'Close command palette');
        expect(buttons.length, `Expected ⌘K to find sidebar item "${item.label}" for ${role}`).toBeGreaterThan(0);

        const match =
          buttons.find((button) => {
            const title = button.querySelector('span.truncate')?.textContent?.trim();
            return title?.toLowerCase() === item.label.toLowerCase();
          }) ?? buttons[0];

        await user.click(match);
        expect(
          screen.getByTestId('current-location').textContent,
          `Expected ⌘K result for "${item.label}" (${role}) to navigate to ${item.href}`,
        ).toBe(item.href);
      }
    },
  );
});
