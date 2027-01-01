// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useLocation, useNavigate } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { AuthEntitlements, StaffAuthEntitlements } from '@/services/platform-entitlements';
import { platformShortcut } from '@/lib/keyboard-shortcuts';
import { Sidebar } from './Sidebar';
import { CommandPalette } from './CommandPalette';
import { resolveNavigationEntry } from './navigation';

type TestRole = 'super_admin' | 'org_admin' | 'manager' | 'accountant' | 'client' | 'employee';
type ClientKind = 'demo' | 'normal' | 'no_portals';

interface TestCompany {
  id: number;
  name: string;
  active: boolean;
  demo: boolean;
  organization_id: number;
  historical_payroll_enabled: boolean;
  firm_ops_enabled: boolean;
  employee_portal_enabled?: boolean;
  practice_portal: boolean;
  test_workspace?: boolean;
  migration_rehearsal_status?: string;
  form_941x_workspace_available: boolean;
  client_managed_employee_lifecycle: boolean;
  has_open_employee_verifications: boolean;
  client_capabilities: string[];
  active_employees?: number;
  pay_frequency?: string;
  timekeeping_used?: boolean;
  phone_clock_on?: boolean;
}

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
    'manage_release_notes',
    'manage_client_administration',
    'manage_external_workforce_history',
  ],
  org_admin: [
    'payroll_operations',
    'manage_payroll_fields',
    'use_printer_profiles',
    'manage_own_aire_account_link',
    'view_client_profitability',
    'manage_employee_app_switch',
    'manage_organization_modules',
    'manage_release_notes',
    'manage_client_administration',
    'manage_external_workforce_history',
  ],
  // Mirrors StaffRolePolicy::CAPABILITY_ROLES: managers hold manage_client_administration, accountants don't.
  manager: [
    'payroll_operations',
    'manage_payroll_fields',
    'use_printer_profiles',
    'manage_own_aire_account_link',
    'manage_client_administration',
  ],
  accountant: [
    'payroll_operations',
    'manage_payroll_fields',
    'use_printer_profiles',
    'manage_own_aire_account_link',
  ],
  client: [],
  employee: [],
};

const ROLE_CLIENT_CAPABILITIES: Record<TestRole, string[]> = {
  super_admin: ['manage_client_configuration', 'manage_client_administration'],
  org_admin: ['manage_client_configuration', 'manage_client_administration'],
  manager: ['manage_client_configuration', 'manage_client_administration'],
  accountant: [],
  client: [],
  employee: [],
};

const state = vi.hoisted(() => ({
  role: 'super_admin' as TestRole,
  clientAccessLevel: 'manager' as 'manager' | 'viewer',
  capabilitiesOverride: null as string[] | null,
  entitlements: undefined as AuthEntitlements | null | undefined,
  company: null as TestCompany | null,
  companies: [] as TestCompany[],
  canSwitchCompany: false,
  canViewClientManagementOverride: null as boolean | null,
  w2cAvailable: false,
  accountingHandoffAvailable: false,
  counts: null as { unread_count?: number; waiting_count?: number } | null,
  taxStaff: false,
  taxWorkspaceActive: false,
  organizationModules: [] as string[],
  remittanceAvailable: false,
}));

vi.mock('@/services/api', () => ({ apiClient: { getBlobWithParams: vi.fn() } }));
vi.mock('@/hooks/usePortalCounts', () => ({ usePortalCounts: () => state.counts }));
vi.mock('@/hooks/useReleaseNotesUnread', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/hooks/useReleaseNotesUnread')>();
  return {
    ...actual,
    useReleaseNotesUnread: () => ({
      unreadCount: 0,
      hasUnread: false,
      majorNote: null,
      dismissMajorNote: vi.fn(),
      refresh: vi.fn(),
    }),
  };
});
vi.mock('@/hooks/useW2cCorrectionsAvailability', () => ({
  useW2cCorrectionsAvailability: (_companyId: number | null, enabled: boolean) => enabled && state.w2cAvailable,
}));
vi.mock('@/hooks/useRemittanceQueueAvailability', () => ({
  useRemittanceQueueAvailability: (_scope: string, enabled: boolean): boolean => enabled && state.remittanceAvailable,
}));
vi.mock('@/hooks/useAccountingHandoffAvailability', () => ({
  useAccountingHandoffAvailability: (_organizationId: number | null, enabled: boolean): boolean => enabled && state.accountingHandoffAvailable,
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
      company_capabilities: state.company ? { [state.company.id]: state.company.client_capabilities } : {},
      tax_staff: state.taxStaff,
      tax_workspace_active: state.taxStaff && state.taxWorkspaceActive,
      organization_modules: state.organizationModules,
    },
    entitlements: state.entitlements,
    isAdmin: state.role === 'super_admin' || state.role === 'org_admin',
    isSuperAdmin: state.role === 'super_admin',
    isAccountant: state.role === 'accountant',
    isClient: state.role === 'client',
    signOut: vi.fn(),
    hasCapability: (capability: string) =>
      (state.capabilitiesOverride ?? ROLE_CAPABILITIES[state.role]).includes(capability),
  }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: state.company?.id ?? null,
    activeOrganizationId: 1,
    companies: state.companies,
    activeCompany: state.company,
    canViewClientManagement: state.canViewClientManagementOverride ?? state.role !== 'client',
    canSwitchCompany: state.canSwitchCompany,
    switchCompany: vi.fn(),
  }),
}));

function staffEntitlements(
  companyModules: string[],
  overrides: Partial<StaffAuthEntitlements> = {},
): StaffAuthEntitlements {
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
    ...overrides,
  };
}

interface ScenarioOptions {
  clientAccessLevel?: 'manager' | 'viewer';
  firmOpsModuleEnabled?: boolean;
  missingStaffEntitlements?: boolean;
  noActiveCompany?: boolean;
  capabilities?: string[] | null;
  w2cAvailable?: boolean;
  accountingHandoffAvailable?: boolean;
  form941xAvailable?: boolean;
  historicalPayrollEnabled?: boolean;
  clientFirmOpsEnabled?: boolean;
  practicePortal?: boolean;
  clientManagedLifecycle?: boolean;
  extraCompanies?: TestCompany[];
  canSwitchCompany?: boolean;
  canViewClientManagement?: boolean;
  counts?: { unread_count?: number; waiting_count?: number } | null;
  taxStaff?: boolean;
  taxWorkspaceActive?: boolean;
  taxPracticeModule?: boolean;
  remittanceAvailable?: boolean;
  practiceCopy?: boolean;
  /** The phone clock's current switch state; a demo client defaults to on. `undefined` leaves the hint off the payload. */
  phoneClockOn?: boolean | null;
  /** The phone clock was on at some point. */
  timekeepingUsed?: boolean;
  /** Whether the company's Employee app is switched on today. `null` omits the field from the payload. */
  employeePortalEnabled?: boolean | null;
}

function configureScenario(role: TestRole, clientKind: ClientKind, options: ScenarioOptions = {}) {
  state.role = role;
  state.clientAccessLevel = options.clientAccessLevel ?? 'manager';
  state.capabilitiesOverride = options.capabilities ?? null;
  state.w2cAvailable = options.w2cAvailable ?? false;
  state.accountingHandoffAvailable = options.accountingHandoffAvailable ?? false;
  state.canSwitchCompany = options.canSwitchCompany ?? false;
  state.canViewClientManagementOverride = options.canViewClientManagement ?? null;
  state.counts = options.counts ?? null;
  state.taxStaff = options.taxStaff ?? false;
  state.taxWorkspaceActive = options.taxWorkspaceActive ?? false;
  state.remittanceAvailable = options.remittanceAvailable ?? false;
  state.organizationModules = options.taxPracticeModule ? ['org.firm_ops', 'org.tax_practice'] : ['org.firm_ops'];

  const companyModules =
    clientKind === 'demo'
      ? ['core.payroll', 'company.portals_and_hr', 'company.timekeeping']
      : clientKind === 'normal'
        ? ['core.payroll', 'company.portals_and_hr']
        : ['core.payroll'];

  if (options.noActiveCompany) {
    state.company = null;
    state.companies = options.extraCompanies ?? [];
  } else {
    const company: TestCompany = {
      id: 7,
      name: clientKind === 'demo' ? 'Demo Client' : 'Normal Client',
      active: true,
      demo: clientKind === 'demo',
      organization_id: 1,
      historical_payroll_enabled: options.historicalPayrollEnabled ?? false,
      firm_ops_enabled: options.clientFirmOpsEnabled ?? false,
      practice_portal: options.practicePortal ?? false,
      test_workspace: options.practiceCopy ?? false,
      form_941x_workspace_available: options.form941xAvailable ?? false,
      client_managed_employee_lifecycle: options.clientManagedLifecycle ?? false,
      has_open_employee_verifications: false,
      client_capabilities: ROLE_CLIENT_CAPABILITIES[role],
      active_employees: 12,
      pay_frequency: 'biweekly',
      ...(options.timekeepingUsed === undefined ? {} : { timekeeping_used: options.timekeepingUsed }),
      ...(options.phoneClockOn === null ? {} : { phone_clock_on: options.phoneClockOn ?? clientKind === 'demo' }),
      ...(options.employeePortalEnabled === null ? {} : { employee_portal_enabled: options.employeePortalEnabled ?? true }),
    };
    state.company = company;
    state.companies = [company, ...(options.extraCompanies ?? [])];
  }

  if (role === 'client') {
    state.entitlements = { company_modules: companyModules, enforcement_mode: 'enforced' };
  } else if (options.missingStaffEntitlements) {
    state.entitlements = null;
  } else {
    state.entitlements = staffEntitlements(companyModules, {
      organization_modules: options.firmOpsModuleEnabled === false ? [] : ['org.firm_ops'],
      organization_enforcement_mode: 'enforced',
    });
  }
}

interface RenderedSidebarItem {
  label: string;
  href: string | null;
  icon: string | null;
}

interface RenderedSidebarSection {
  section: string;
  items: RenderedSidebarItem[];
}

function readIconName(container: Element): string | null {
  const svg = container.querySelector('svg');
  if (!svg) return null;
  const classes = (svg.getAttribute('class') ?? '').split(/\s+/);
  return classes.find((token) => token.startsWith('lucide-')) ?? null;
}

function readLinks(container: Element): RenderedSidebarItem[] {
  return Array.from(container.querySelectorAll('a')).map((link) => ({
    label: link.querySelector('[data-nav-label]')?.textContent?.trim() ?? link.querySelector('span')?.textContent?.trim() ?? link.textContent?.trim() ?? '',
    href: link.getAttribute('href'),
    icon: readIconName(link),
  }));
}

/** Opens every folded group, then reads each sidebar group's heading and links (label + href + icon), top to bottom. */
function readSidebarSections(): RenderedSidebarSection[] {
  const nav = screen.getByRole('navigation', { name: 'Main menu' });
  for (const fold of within(nav).queryAllByRole('button', { expanded: false })) fireEvent.click(fold);
  return Array.from(nav.querySelectorAll('[data-nav-group]')).map((group) => ({
    section: group.getAttribute('aria-label') ?? '',
    items: readLinks(group),
  }));
}

/** Opens the footer account menu and reads its links. */
function readAccountMenu(): RenderedSidebarItem[] {
  fireEvent.click(screen.getByRole('button', { name: /^Open account menu/ }));
  return readLinks(screen.getByTestId('account-menu'));
}

// ── Expected sidebar after the Dec 2026 regroup (explicit lists, never generated from navigation.ts) ──

const item = (label: string, href: string, icon: string): RenderedSidebarItem => ({ label, href, icon });

interface StaffScenario {
  role: Exclude<TestRole, 'client' | 'employee'>;
  demo?: boolean;
  portals?: boolean;
  company?: boolean;
  entitlements?: boolean;
  firmOps?: boolean;
  payrollOperations?: boolean;
  historical?: boolean;
  form941x?: boolean;
  w2c?: boolean;
  verifyHref?: string | null;
  /** Updates to verify for another client (the selected one has none): listed with the firm-wide work. */
  verifyElsewhereHref?: string | null;
  accountingHandoff?: boolean;
  remittance?: boolean;
  /** The overrides report capability; super admins, org admins and managers hold it. */
  overridesReport?: boolean;
  /** Workforce history shows for firm admins on a demo client whose phone clock is on right now. */
  workforceHistory?: boolean;
  /** Pay stub requests show for staff who manage the client's configuration while the phone clock is on right now. */
  payStubRequests?: boolean;
  /** Leave requests show on a demo client whose phone clock is on right now, like Pay stub requests. */
  leaveRequests?: boolean;
  /** Clock rules show on a demo client whose phone clock is on right now, like Leave requests (p3.02). */
  clockRules?: boolean;
}

/** The sidebar groups a staff member sees, top to bottom: all clients, the selected client's frame, then the firm. */
function expectedStaffSections(scenario: StaffScenario): RenderedSidebarSection[] {
  const {
    role,
    demo = false,
    portals = true,
    company = true,
    entitlements = true,
    firmOps = true,
    payrollOperations = true,
    historical = false,
    form941x = false,
    w2c = false,
    verifyHref = null,
    verifyElsewhereHref = null,
    accountingHandoff = false,
    remittance = false,
    workforceHistory = true,
    payStubRequests = true,
    leaveRequests = true,
    clockRules = true,
    overridesReport = scenario.role !== 'accountant',
  } = scenario;
  const superAdmin = role === 'super_admin';
  const admin = role === 'super_admin' || role === 'org_admin';
  const accountant = role === 'accountant';
  // Super admins, org admins and managers hold the selected client's configuration and administration grants.
  const clientGrants = company && !accountant;
  const timekeeping = demo && company;
  const companyPath = (path: string, fallback: string): string => (company ? `/companies/7${path}` : fallback);

  const sections: RenderedSidebarSection[] = [
    {
      section: 'All clients',
      items: [
        item('Inbox', '/app/client-inbox', 'lucide-inbox'),
        ...(remittance ? [item('Withheld money', '/app/remittance-queue', 'lucide-piggy-bank')] : []),
        ...(payrollOperations ? [item('Tax agency letters', '/app/agency-notices', 'lucide-file-exclamation-point')] : []),
        item('Year-end filing', '/year-end', 'lucide-calendar-check'),
        ...(verifyElsewhereHref && payrollOperations ? [item('Updates to verify', verifyElsewhereHref, 'lucide-badge-check')] : []),
      ],
    },
    {
      section: 'Payroll',
      items: [
        item('Client overview', '/app', 'lucide-layout-dashboard'),
        item('Pay periods', companyPath('/pay-runs', '/pay-periods'), 'lucide-calendar-days'),
        item('Payments & check register', '/checks-payments', 'lucide-wallet-cards'),
        ...(payrollOperations ? [item('Saved payees & templates', '/checks-payments/saved-payees', 'lucide-contact')] : []),
        item('Check printing setup', '/check-settings', 'lucide-printer'),
        item('Reports', '/reports', 'lucide-file-chart-column'),
        ...(firmOps ? [item('Payroll summaries for clients', '/tools/transmittals', 'lucide-send')] : []),
        item('Scan timecards', '/tools/timecard-ocr', 'lucide-scan-line'),
        ...(form941x && payrollOperations ? [item('Form 941-X', '/app/form-941x', 'lucide-receipt-text')] : []),
        ...(w2c && payrollOperations ? [item('W-2c corrections', '/app/w2c-corrections', 'lucide-file-check-corner')] : []),
      ],
    },
    {
      section: 'Client portal',
      items: [
        item('Pay period files', '/settings/payroll-submissions', 'lucide-file-spreadsheet'),
        item('Messages', '/settings/client-messages', 'lucide-messages-square'),
        item('Documents', '/settings/client-documents', 'lucide-folder-open'),
        ...(clientGrants ? [item('Change requests', '/settings/client-change-requests', 'lucide-file-pen-line')] : []),
        ...(verifyHref && payrollOperations ? [item('Updates to verify', verifyHref, 'lucide-badge-check')] : []),
      ],
    },
    {
      section: 'People',
      items: [
        item('Employees', companyPath('/employees', '/employees'), 'lucide-users'),
        item('Contact details', companyPath('/employees/contact-details', '/contact-details'), 'lucide-mail'),
        item('Loans & deductions', '/employee-loans', 'lucide-hand-coins'),
        item('Departments', '/departments', 'lucide-building'),
        ...(company && portals && payrollOperations
          ? [
              item('Company policies', '/companies/7/policies', 'lucide-book-open-check'),
              item('Licenses & certificates', '/companies/7/credentials', 'lucide-id-card'),
            ]
          : []),
        ...(company && portals
          ? [
              item('Employee app', '/companies/7/employee-app/rollout', 'lucide-smartphone'),
              item('App sign-ups', '/companies/7/employee-app/status', 'lucide-user-check'),
            ]
          : []),
      ],
    },
  ];

  const time = [
    ...(timekeeping && clientGrants
      ? [
          ...(leaveRequests ? [item("Today & Who's Working", '/companies/7/timekeeping-today', 'lucide-sun')] : []),
          item('Review shifts', '/companies/7/timekeeping-review', 'lucide-clock'),
          item('Weekly schedule', '/companies/7/timekeeping-schedule', 'lucide-calendar-plus'),
          item("Who's working", '/companies/7/timekeeping-team', 'lucide-users-round'),
          ...(leaveRequests ? [item('Leave requests', '/companies/7/timekeeping-leave', 'lucide-calendar-off')] : []),
          item('Work details', '/companies/7/timekeeping-work-details', 'lucide-clipboard-pen'),
          item('Staff hours', '/companies/7/timekeeping-hours-report', 'lucide-clock3'),
          item('Assignments', '/companies/7/timekeeping-assignments', 'lucide-calendar-range'),
          item('Client & task choices', '/companies/7/timekeeping-practice-choices', 'lucide-list-tree'),
          item('Tax time history', '/companies/7/timekeeping-staff-time-history', 'lucide-folder-clock'),
          item('Time-clock kiosks', '/companies/7/timekeeping-kiosks', 'lucide-tablet'),
          item('Hours exports', '/companies/7/timekeeping-review?tab=report', 'lucide-file-down'),
          item('Timekeeping activity', '/companies/7/timekeeping-activity-history', 'lucide-history'),
        ]
      : []),
    ...(timekeeping && clientGrants && payStubRequests ? [item('Pay stub requests', '/companies/7/timekeeping-pay-stubs', 'lucide-file-text')] : []),
    ...(timekeeping && admin && workforceHistory ? [item('Workforce history', '/companies/7/workforce-history', 'lucide-database-backup')] : []),
    ...((admin || accountant) && payrollOperations ? [item('Review time history', '/app/aire-history-approval', 'lucide-file-clock')] : []),
  ];
  if (time.length) sections.push({ section: 'Time & shifts', items: time });

  sections.push({
    section: "This client's setup",
    items: [
      ...(company && payrollOperations ? [item('How this client runs', '/companies/7/operating-profile', 'lucide-sliders-horizontal')] : []),
      ...(company && entitlements ? [item('Client plan & features', '/companies/7/package', 'lucide-package')] : []),
      ...(company && payrollOperations ? [item('Pay schedule & workweek', '/pay-schedule-settings', 'lucide-calendar-clock')] : []),
      ...(clientGrants ? [item('Payday checklist (this client)', '/companies/7/closeout-checklist', 'lucide-list-checks')] : []),
      ...(clientGrants ? [item('Recurring pay changes', '/standing-changes', 'lucide-repeat')] : []),
      item('Pay items & deductions', '/payroll-fields', 'lucide-list-plus'),
      ...(clientGrants ? [item('Payroll reminders', '/payroll-reminders', 'lucide-bell-ring')] : []),
      ...(company && portals && clientGrants ? [item('Employee app branding & help', '/companies/7/employee-app', 'lucide-palette')] : []),
      ...(company && portals && admin ? [item('Turn employee app on or off', '/companies/7/employee-app/switch', 'lucide-toggle-right')] : []),
      ...(admin ? [item('Time-clock connections', '/time-tracking-sources', 'lucide-plug')] : []),
      ...(timekeeping && clientGrants
        ? [
            item('Timekeeping access', '/companies/7/timekeeping-roles-access', 'lucide-key-round'),
            item('Site location rules', '/companies/7/timekeeping-location-rules', 'lucide-map-pin'),
            ...(clockRules ? [item('Clock rules', '/companies/7/timekeeping-clock-rules', 'lucide-alarm-clock-check')] : []),
          ]
        : []),
      ...(historical
        ? [
            item('Import old payroll', '/historical-payroll', 'lucide-archive-restore'),
            item('Go-live checklist', '/companies/7/payroll-go-live', 'lucide-rocket'),
          ]
        : []),
      ...(accountant ? [item('Activity history', '/settings/audit-logs', 'lucide-clipboard-list')] : []),
      ...(superAdmin && company ? [item('View as this client', '/app/sign-in-as', 'lucide-eye')] : []),
    ],
  });

  sections.push({
    section: 'Your firm (all clients)',
    items: [
      item('Client list', '/settings/clients', 'lucide-building2'),
      ...(admin
        ? [
            item('Users & access', '/settings/users', 'lucide-user-cog'),
            item('Firm plan & defaults', '/settings/organization-package', 'lucide-boxes'),
            item('Payday checklist (all clients)', '/settings/organization-package?tab=checklists', 'lucide-list-todo'),
            item('Tax rates & tables', '/settings/tax-config', 'lucide-percent'),
          ]
        : []),
      ...(overridesReport ? [item('Rules skipped, and who allowed it', '/reports/overrides', 'lucide-shield-alert')] : []),
      ...(accountingHandoff && payrollOperations ? [item('Time spent copying into the books', '/reports/accounting-handoff', 'lucide-timer')] : []),
      ...(admin
        ? [
            item('Activity history', '/settings/audit-logs', 'lucide-clipboard-list'),
            item('Live activity', '/settings/activity', 'lucide-activity'),
            ...(demo ? [item('Demo access', '/settings/demo-access', 'lucide-mail-check')] : []),
            item('Release notes', '/settings/release-notes', 'lucide-megaphone'),
            item('Employee app legal text', '/settings/employee-legal-text', 'lucide-scroll-text'),
          ]
        : []),
    ],
  });

  if (admin && firmOps) {
    sections.push({
      section: 'Firm finances (all clients)',
      items: [
        item('Finances overview', '/tools/finance', 'lucide-chart-line'),
        item('Invoices', '/tools/invoices', 'lucide-receipt'),
        item('Bills & purchases', '/tools/expenses', 'lucide-shopping-bag'),
        item('Client profitability', '/reports/client-profitability', 'lucide-chart-pie'),
      ],
    });
  }

  if (superAdmin) sections.push({ section: 'Platform', items: [item('Organizations', '/settings/organizations', 'lucide-network')] });

  return sections.filter((section) => section.items.length > 0);
}

interface ClientScenario {
  portals?: boolean;
  employeePortalEnabled?: boolean;
  company?: boolean;
  coworkerAccess?: boolean;
  viewer?: boolean;
  teamAccess?: boolean;
}

/** A client portal login's sidebar: the same groups, in their own words, with nothing firm-wide. */
function expectedClientSections({ portals = true, employeePortalEnabled = true, company = true, viewer = false, teamAccess = false, coworkerAccess = !viewer && portals }: ClientScenario = {}): RenderedSidebarSection[] {
  const companyPath = (path: string, fallback: string): string => (company ? `/companies/7${path}` : fallback);
  const showEmployeeApp = company && portals && employeePortalEnabled;
  const sections: RenderedSidebarSection[] = [
    {
      section: 'Payroll',
      items: [
        item('Dashboard', '/app', 'lucide-layout-dashboard'),
        item('Pay periods', companyPath('/pay-runs', '/pay-periods'), 'lucide-calendar-days'),
        item('Reports', '/reports', 'lucide-file-chart-column'),
      ],
    },
    {
      section: 'Files & messages',
      items: [
        item('Pay period files', '/payroll-files', 'lucide-file-spreadsheet'),
        item('Messages', '/messages', 'lucide-messages-square'),
        item('Documents', '/documents', 'lucide-folder-open'),
        item('Change requests', '/change-requests', 'lucide-clipboard-check'),
      ],
    },
    {
      section: 'People',
      items: [
        item('Employees', companyPath('/employees', '/employees'), 'lucide-users'),
        item('Employee contact details', companyPath('/employees/contact-details', '/contact-details'), 'lucide-mail'),
        item('Departments', '/departments', 'lucide-building'),
        ...(showEmployeeApp
          ? [
              item('Employee app', '/companies/7/employee-app/rollout', 'lucide-smartphone'),
              item('App sign-ups', '/companies/7/employee-app/status', 'lucide-user-check'),
            ]
          : []),
        ...(coworkerAccess ? [item('Give a coworker access', '/give-coworker-access', 'lucide-user-plus')] : []),
      ],
    },
    {
      section: 'Settings',
      items: [
        ...(showEmployeeApp && !viewer ? [item('Employee app branding & help', '/companies/7/employee-app', 'lucide-palette')] : []),
        ...(teamAccess ? [item('Team Access', '/team-access', 'lucide-user-cog')] : []),
        item('Visits from your payroll firm', '/support-access', 'lucide-shield-check'),
        ...(coworkerAccess ? [item('Give a coworker access', '/give-coworker-access', 'lucide-user-round-plus')] : []),
      ],
    },
  ];
  return sections;
}

// ── Frozen before-regroup visibility (Dec 2026) ──────────────────────
// Every page each role could reach from the sidebar before the regroup, copied from the parity
// matrix on origin/main (not generated from navigation.ts). The regroup may move or rename links,
// but no role may gain or lose a page — except the buried pages it deliberately surfaces (each
// gated exactly like the page's own route) and Firm defaults, which is now a tab found in ⌘K.
const BEFORE_PRIMARY_STAFF = (portals: boolean): string[] => [
  '/app', '/app/client-inbox', '/app/agency-notices', '/companies/7/employees',
  ...(portals ? ['/companies/7/employee-app/rollout', '/companies/7/employee-app/status'] : []),
  '/companies/7/employees/contact-details', '/departments', '/companies/7/pay-runs', '/checks-payments', '/reports', '/year-end', '/employee-loans',
];
const BEFORE_PRIMARY_CLIENT = (portals: boolean): string[] => [
  '/app', '/payroll-files', '/messages', '/companies/7/employees',
  ...(portals ? ['/companies/7/employee-app/rollout', '/companies/7/employee-app/status'] : []),
  '/companies/7/employees/contact-details', '/departments', '/companies/7/pay-runs', '/reports', '/documents', '/change-requests', '/support-access',
];
const BEFORE_TOOLS_ADMIN = ['/tools/timecard-ocr', '/tools/transmittals', '/tools/finance', '/reports/client-profitability', '/tools/invoices', '/tools/expenses'];
const BEFORE_TOOLS_NON_ADMIN = ['/tools/timecard-ocr', '/tools/transmittals'];
const BEFORE_TIMEKEEPING_DEMO = [
  '/companies/7/timekeeping-today', '/companies/7/timekeeping-assignments', '/companies/7/timekeeping-practice-choices', '/companies/7/timekeeping-staff-time-history', '/companies/7/timekeeping-kiosks', '/companies/7/timekeeping-review', '/companies/7/timekeeping-schedule', '/companies/7/timekeeping-team', '/companies/7/timekeeping-leave', '/companies/7/timekeeping-clock-rules', '/companies/7/timekeeping-work-details', '/companies/7/timekeeping-hours-report', '/companies/7/timekeeping-roles-access',
  '/companies/7/timekeeping-location-rules', '/companies/7/timekeeping-workforce-exports', '/companies/7/timekeeping-activity-history',
];
const BEFORE_SETTINGS = (role: TestRole, demo: boolean, portals: boolean): string[] => {
  if (role === 'accountant') {
    return ['/app/aire-account-connection', '/companies/7/operating-profile', '/companies/7/package', '/pay-schedule-settings', '/check-settings', '/payroll-fields', '/app/aire-history-approval'];
  }
  const admin = role === 'super_admin' || role === 'org_admin';
  return [
    ...(role === 'super_admin' ? ['/app/sign-in-as'] : []),
    '/standing-changes', '/app/aire-account-connection', '/companies/7/operating-profile', '/companies/7/package', '/companies/7/closeout-checklist', '/pay-schedule-settings',
    ...(portals ? ['/companies/7/employee-app', ...(admin ? ['/companies/7/employee-app/switch'] : [])] : []),
    ...(demo ? BEFORE_TIMEKEEPING_DEMO : []),
    '/check-settings', '/payroll-fields', '/payroll-reminders',
    ...(admin ? ['/time-tracking-sources', '/app/aire-history-approval'] : []),
  ];
};
const BEFORE_PORTAL = (clientConfiguration: boolean): string[] => [
  '/settings/payroll-submissions', '/settings/client-messages', '/settings/client-documents',
  ...(clientConfiguration ? ['/settings/client-change-requests'] : []),
];
const BEFORE_ADMIN = (superAdmin: boolean, demo: boolean): string[] => [
  ...(superAdmin ? ['/settings/organizations'] : []),
  '/settings/activity', '/settings/clients', '/settings/organization-package', '/settings/organization-package?tab=firm-defaults',
  '/settings/organization-package?tab=checklists', '/settings/tax-config', '/settings/users',
  ...(demo ? ['/settings/demo-access'] : []),
  '/settings/release-notes', '/settings/audit-logs',
];

function beforeRegroupHrefs(role: TestRole, clientKind: ClientKind): string[] {
  const demo = clientKind === 'demo';
  const portals = clientKind !== 'no_portals';
  if (role === 'client') return [...BEFORE_PRIMARY_CLIENT(portals), ...(portals ? ['/companies/7/employee-app'] : [])];
  const admin = role === 'super_admin' || role === 'org_admin';
  return [
    ...BEFORE_PRIMARY_STAFF(portals),
    ...(admin ? BEFORE_TOOLS_ADMIN : BEFORE_TOOLS_NON_ADMIN),
    ...BEFORE_SETTINGS(role, demo, portals),
    ...BEFORE_PORTAL(role !== 'accountant'),
    ...(admin ? BEFORE_ADMIN(role === 'super_admin', demo) : ['/settings/clients', ...(role === 'accountant' ? ['/settings/audit-logs'] : [])]),
  ];
}

/** Buried pages the regroup surfaces, each shown only to people its own route already lets in. */
function surfacedHrefs(role: TestRole, clientKind: ClientKind): string[] {
  // Give a coworker access (Dec 2026): a client manager asks the firm for a login. It's under People and Settings,
  // only where the plan lets the client portal send messages (Portals & HR).
  if (role === 'client') return clientKind === 'no_portals' ? [] : ['/give-coworker-access', '/give-coworker-access'];
  return [
    // Company policies and Licenses & certificates: payroll staff on a client whose plan has Portals & HR.
    ...(clientKind === 'no_portals' ? [] : ['/companies/7/policies', '/companies/7/credentials']),
    // Rules skipped, and who allowed it: the overrides report capability (not accountants).
    ...(role === 'accountant' ? [] : ['/reports/overrides']),
    // Employee app legal text (added Dec 2026): organization and platform admins.
    ...(role === 'super_admin' || role === 'org_admin' ? ['/settings/employee-legal-text'] : []),
    // Workforce history (p3.12): firm admins on a demo client with Time & shifts.
    ...((role === 'super_admin' || role === 'org_admin') && clientKind === 'demo' ? ['/companies/7/workforce-history'] : []),
    // Saved payees & templates (Dec 2026): payroll staff, like the page's own route.
    '/checks-payments/saved-payees',
    // Pay stub requests (p3.07): staff who manage the client's configuration, on a demo client whose phone clock is on.
    ...(role !== 'accountant' && clientKind === 'demo' ? ['/companies/7/timekeeping-pay-stubs'] : []),
  ];
}

/** The account menu's own links, which were in the account menu before the regroup too. */
const ACCOUNT_MENU_BEFORE = new Set(['/app/account-security', '/app/whats-new', '/app/notifications']);

beforeEach(() => {
  Element.prototype.scrollIntoView = vi.fn();
});

afterEach(() => {
  cleanup();
  localStorage.clear();
  vi.restoreAllMocks();
});

const STAFF_ROLES = ['super_admin', 'org_admin', 'manager', 'accountant'] as const;
const CLIENT_KINDS: ClientKind[] = ['demo', 'normal', 'no_portals'];

describe('No role gains or loses a page in the regroup', () => {
  const cases = [...STAFF_ROLES, 'client' as const].flatMap((role) => CLIENT_KINDS.map((clientKind) => ({ role, clientKind })));

  it.each(cases)('$role on a $clientKind client reaches the same pages as before (sidebar + account menu)', ({ role, clientKind }) => {
    configureScenario(role, clientKind);
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const sidebarHrefs = readSidebarSections().flatMap((section) => section.items.map((link) => link.href ?? ''));
    const accountHrefs = readAccountMenu().map((link) => link.href ?? '').filter((href) => !ACCOUNT_MENU_BEFORE.has(href));
    const now = [...sidebarHrefs, ...accountHrefs].sort();
    const expected = [
      ...beforeRegroupHrefs(role, clientKind)
        .filter((href) => href !== '/settings/organization-package?tab=firm-defaults')
        // Hours exports now opens the embedded Hours report tab inside Review shifts (legacy route stays reachable via alsoAt).
        .map((href) =>
          href === '/companies/7/timekeeping-workforce-exports'
            ? '/companies/7/timekeeping-review?tab=report'
            : href,
        ),
      ...surfacedHrefs(role, clientKind),
    ].sort();
    expect(now).toEqual(expected);
  });

  it('keeps Firm defaults findable in ⌘K for the same people who had its sidebar link', async () => {
    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    await userEvent.setup().type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'Firm defaults');
    expect(screen.getByRole('button', { name: /^Firm defaults/ })).toBeTruthy();
  });
});

describe('Sidebar regroup matrix across roles and client types (labels, hrefs, and icons)', () => {
  it.each(STAFF_ROLES.flatMap((role) => CLIENT_KINDS.map((clientKind) => ({ role, clientKind }))))(
    'renders exact sidebar groups, items, hrefs, and icons for $role on $clientKind client',
    ({ role, clientKind }) => {
      configureScenario(role, clientKind);
      render(
        <MemoryRouter>
          <Sidebar />
        </MemoryRouter>,
      );
      expect(readSidebarSections()).toEqual(
        expectedStaffSections({ role, demo: clientKind === 'demo', portals: clientKind !== 'no_portals' }),
      );
    },
  );

  it.each(CLIENT_KINDS)('renders exact sidebar groups for a client manager on a %s client', (clientKind) => {
    configureScenario('client', clientKind);
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedClientSections({ portals: clientKind !== 'no_portals' }));
  });

  it('puts firm-wide work above the client frame, the selected client inside it, and firm setup below', () => {
    configureScenario('super_admin', 'demo');
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const nav = screen.getByRole('navigation', { name: 'Main menu' });
    const frame = within(nav).getByRole('region', { name: 'Working on Demo Client' });
    const groupIds = (container: Element): Array<string | null> =>
      Array.from(container.querySelectorAll('[data-nav-group]')).map((group) => group.getAttribute('data-nav-group'));
    expect(groupIds(frame)).toEqual(['payroll', 'client_portal', 'people', 'time', 'client_setup']);
    expect(groupIds(nav)).toEqual(['all_clients', 'payroll', 'client_portal', 'people', 'time', 'client_setup', 'firm', 'firm_finances', 'platform']);
    // Client overview (was Home) shows one client, so it sits first inside the frame.
    expect(within(frame).getAllByRole('link')[0].textContent).toBe('Client overview');
  });

  it('gives every link a distinct icon for each role', () => {
    for (const role of [...STAFF_ROLES, 'client' as const]) {
      configureScenario(role, 'demo', {
        historicalPayrollEnabled: role !== 'client',
        form941xAvailable: role !== 'client',
        w2cAvailable: role !== 'client',
        clientManagedLifecycle: role !== 'client',
        accountingHandoffAvailable: true,
        remittanceAvailable: true,
        clientFirmOpsEnabled: role === 'client',
        taxStaff: true,
        taxWorkspaceActive: true,
        taxPracticeModule: true,
      });
      const view = render(
        <MemoryRouter>
          <Sidebar />
        </MemoryRouter>,
      );
      const icons = readSidebarSections().flatMap((section) => section.items.map((link) => link.icon));
      expect(new Set(icons).size, `duplicate sidebar icons for ${role}`).toBe(icons.length);
      view.unmount();
    }
  });
});

describe('Folding: only setup and firm groups fold, with a count, remembered per user', () => {
  it("starts This client's setup, Your firm, Firm finances, and Platform folded with item counts and never folds daily work", () => {
    configureScenario('super_admin', 'normal');
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const folds = screen.getAllByRole('button', { expanded: false }).filter((button) => button.hasAttribute('data-nav-fold'));
    expect(folds.map((button) => button.textContent)).toEqual([
      "This client's setup 11 links",
      'Your firm (all clients) 10 links',
      'Firm finances (all clients) 4 links',
      'Platform 1 link',
    ]);
    for (const daily of ['Inbox', 'Pay periods', 'Messages', 'Employees']) {
      expect(screen.getByRole('link', { name: daily })).toBeTruthy();
    }
    expect(screen.queryByRole('link', { name: 'Recurring pay changes' })).toBeNull();
  });

  it('opens a folded group by itself while you are on one of its pages', () => {
    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter initialEntries={['/standing-changes']}>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(screen.getByRole('button', { name: /^This client's setup/ }).getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByRole('link', { name: 'Recurring pay changes' }).getAttribute('aria-current')).toBe('page');
  });

  it('remembers which groups each person opened', () => {
    configureScenario('org_admin', 'normal');
    const first = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    fireEvent.click(screen.getByRole('button', { name: /^Your firm \(all clients\)/ }));
    expect(screen.getByRole('link', { name: 'Users & access' })).toBeTruthy();
    first.unmount();

    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(screen.getByRole('button', { name: /^Your firm \(all clients\)/ }).getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByRole('button', { name: /^This client's setup/ }).getAttribute('aria-expanded')).toBe('false');
    expect(localStorage.getItem('sidebar-open-groups:1')).toBe(JSON.stringify({ firm: true }));
  });

  it('opens a folded group again on a later visit after you closed it on one of its pages', () => {
    function GoTo({ path }: { path: string }): React.ReactElement {
      const navigate = useNavigate();
      return <button type="button" onClick={() => navigate(path)}>{`Go to ${path}`}</button>;
    }
    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter initialEntries={['/standing-changes']}>
        <GoTo path="/app" />
        <GoTo path="/standing-changes" />
        <GoTo path="/payroll-reminders" />
        <Sidebar />
      </MemoryRouter>,
    );
    const clientSetup = (): HTMLElement => screen.getByRole('button', { name: /^This client's setup/ });
    expect(clientSetup().getAttribute('aria-expanded')).toBe('true');

    // Closing it here hides it on this page and stores nothing.
    fireEvent.click(clientSetup());
    expect(clientSetup().getAttribute('aria-expanded')).toBe('false');
    expect(localStorage.getItem('sidebar-open-groups:1')).toBe('{}');

    // Somewhere else it stays folded; arriving at another of its pages (⌘K, a deep or in-page link) opens it again.
    fireEvent.click(screen.getByRole('button', { name: 'Go to /app' }));
    expect(clientSetup().getAttribute('aria-expanded')).toBe('false');
    // Coming back to the page where you closed it opens it again too.
    fireEvent.click(screen.getByRole('button', { name: 'Go to /standing-changes' }));
    expect(clientSetup().getAttribute('aria-expanded')).toBe('true');
    fireEvent.click(screen.getByRole('button', { name: 'Go to /app' }));
    expect(clientSetup().getAttribute('aria-expanded')).toBe('false');
    fireEvent.click(screen.getByRole('button', { name: 'Go to /payroll-reminders' }));
    expect(clientSetup().getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByRole('link', { name: 'Payroll reminders' }).getAttribute('aria-current')).toBe('page');
  });

  it('points each fold button at the links it shows and reads its count as a separate word', () => {
    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const firm = screen.getByRole('button', { name: /^Your firm \(all clients\)/ });
    expect(firm.getAttribute('aria-controls')).toBeNull();
    fireEvent.click(firm);
    const controls = firm.getAttribute('aria-controls');
    expect(controls).toBeTruthy();
    expect(within(document.getElementById(controls!)!).getByRole('link', { name: 'Users & access' })).toBeTruthy();
    expect(firm.textContent).toMatch(/^Your firm \(all clients\) \d+ links$/);
  });

  it("keeps Employee app pages from opening This client's setup or marking Employee app branding current", () => {
    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter initialEntries={['/companies/7/employee-app/rollout']}>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(screen.getByRole('link', { name: 'Employee app' }).getAttribute('aria-current')).toBe('page');
    const clientSetup = screen.getByRole('button', { name: /^This client's setup/ });
    expect(clientSetup.getAttribute('aria-expanded')).toBe('false');
    fireEvent.click(clientSetup);
    expect(screen.getByRole('link', { name: 'Employee app branding & help' }).getAttribute('aria-current')).toBeNull();
    expect(screen.getByRole('link', { name: 'Turn employee app on or off' }).getAttribute('aria-current')).toBeNull();
  });

  it('never folds a client portal login’s Settings', () => {
    configureScenario('client', 'normal');
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(screen.queryAllByRole('button').some((button) => button.hasAttribute('data-nav-fold'))).toBe(false);
    expect(screen.getByRole('link', { name: 'Visits from your payroll firm' })).toBeTruthy();
  });
});

describe('Account menu holds the personal pages', () => {
  it.each([
    { role: 'org_admin', expected: ['Account & security', "What's new", 'Notifications', 'My time-clock login'] },
    { role: 'manager', expected: ['Account & security', "What's new", 'Notifications', 'My time-clock login'] },
    { role: 'accountant', expected: ['Account & security', "What's new", 'Notifications', 'My time-clock login'] },
    { role: 'client', expected: ['Account & security', "What's new", 'Notifications'] },
  ] as const)('lists the personal pages for $role', ({ role, expected }) => {
    configureScenario(role, 'normal');
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readAccountMenu().map((link) => link.label)).toEqual([...expected]);
  });

  it('shows My time-clock login only with the capability, for processors as well as admins', () => {
    configureScenario('manager', 'normal', { capabilities: ['payroll_operations', 'use_printer_profiles'] });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const labels = readAccountMenu().map((link) => link.label);
    expect(labels).toEqual(['Account & security', "What's new", 'Notifications']);
    expect(labels).not.toContain('My time-clock login');
  });
});

describe('Surfaced pages keep their own route gates', () => {
  it('hides Company policies and Licenses & certificates on a practice copy, as How this client runs does', () => {
    configureScenario('org_admin', 'normal', { practiceCopy: true });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const people = readSidebarSections().find((section) => section.section === 'People');
    expect(people?.items.map((link) => link.label)).not.toContain('Company policies');
    expect(people?.items.map((link) => link.label)).not.toContain('Licenses & certificates');
  });


  it('shows Withheld money only when an eligible live client has the queue turned on, and only to payroll staff', () => {
    configureScenario('manager', 'normal', { remittanceAvailable: true });
    const view = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(screen.getByRole('link', { name: 'Withheld money' }).getAttribute('href')).toBe('/app/remittance-queue');
    view.unmount();

    configureScenario('manager', 'normal', { remittanceAvailable: true, capabilities: ['use_printer_profiles'] });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(screen.queryByRole('link', { name: 'Withheld money' })).toBeNull();
  });

  it('shows Rules skipped, and who allowed it only with the overrides report capability', () => {
    configureScenario('org_admin', 'normal');
    const view = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const firm = readSidebarSections().find((section) => section.section === 'Your firm (all clients)');
    expect(firm?.items).toContainEqual(item('Rules skipped, and who allowed it', '/reports/overrides', 'lucide-shield-alert'));
    view.unmount();

    configureScenario('org_admin', 'normal', {
      capabilities: ROLE_CAPABILITIES.org_admin.filter((capability) => capability !== 'manage_client_administration'),
    });
    const withoutCapability = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    readSidebarSections();
    expect(screen.queryByRole('link', { name: 'Rules skipped, and who allowed it' })).toBeNull();
    withoutCapability.unmount();

    // Accountants never hold it.
    configureScenario('accountant', 'normal');
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    readSidebarSections();
    expect(screen.queryByRole('link', { name: 'Rules skipped, and who allowed it' })).toBeNull();
  });

  it('keeps View as this client to super admins in ⌘K, found by its old name', async () => {
    configureScenario('org_admin', 'normal');
    const user = userEvent.setup();
    const orgView = render(
      <MemoryRouter>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'sign in as');
    expect(screen.queryByRole('button', { name: /^View as this client/ })).toBeNull();
    orgView.unmount();

    configureScenario('super_admin', 'normal');
    render(
      <MemoryRouter>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'sign in as');
    expect(screen.getByRole('button', { name: /^View as this client/ })).toBeTruthy();
    expect(screen.getByText(/Used to be called “Sign in as”/)).toBeTruthy();
  });

  it.each([
    ['printer', 'Check printing setup'],
    ['check settings', 'Check printing setup'],
    ['My printer & checks', 'Check printing setup'],
    ['W-2', 'Year-end filing'],
    ['941', 'Tax agency letters'],
    ['health card', 'Licenses & certificates'],
    ['missed punch', 'Review shifts'],
    ['override', 'Rules skipped, and who allowed it'],
    ['remittance', 'Withheld money'],
    ['Timecard OCR', 'Scan timecards'],
    ['Standing Changes', 'Recurring pay changes'],
    ['Payroll Fields', 'Pay items & deductions'],
    ['AIRE', 'Review time history'],
  ])('finds %s → %s in ⌘K', async (query, label) => {
    configureScenario('super_admin', 'demo', { remittanceAvailable: true });
    render(
      <MemoryRouter>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    await userEvent.setup().type(screen.getByRole('textbox', { name: 'Find a page or client' }), query);
    const dialog = screen.getByRole('dialog', { name: 'Find a page or client' });
    expect(within(dialog).getByRole('button', { name: new RegExp(`^${label.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}`) })).toBeTruthy();
  });

  it('tells duplicate client names apart in ⌘K client search and leaves out test workspaces that are not ready', async () => {
    const extra = (id: number, name: string, overrides: Partial<TestCompany> = {}): TestCompany => ({
      id, name, active: true, demo: false, organization_id: 1, historical_payroll_enabled: false, firm_ops_enabled: false,
      practice_portal: false, form_941x_workspace_available: false, client_managed_employee_lifecycle: false,
      has_open_employee_verifications: false, client_capabilities: [], active_employees: 4, pay_frequency: 'biweekly', ...overrides,
    });
    configureScenario('org_admin', 'normal', {
      canSwitchCompany: true,
      extraCompanies: [
        extra(21, 'Harbor Finch Kitchen'),
        extra(22, 'HARBOR FINCH KITCHEN'),
        extra(23, 'Harbor Finch Practice', { test_workspace: true, migration_rehearsal_status: 'preparing' }),
        // Another organization's client: never offered, and it doesn't make a name a duplicate.
        extra(31, 'Harbor Finch Bistro', { organization_id: 2 }),
        extra(32, 'Normal Client', { organization_id: 2 }),
      ],
    });
    render(
      <MemoryRouter>
        <CommandPalette open mode="companies" onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    await userEvent.setup().type(screen.getByRole('textbox', { name: 'Search clients' }), 'harbor');
    const dialog = screen.getByRole('dialog', { name: 'Switch client' });
    expect(within(dialog).getByRole('button', { name: /^Harbor Finch Kitchen · Client #21/ })).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: /^HARBOR FINCH KITCHEN · Client #22/ })).toBeTruthy();
    expect(within(dialog).queryByRole('button', { name: /Harbor Finch Practice/ })).toBeNull();
    expect(within(dialog).queryByRole('button', { name: /Harbor Finch Bistro/ })).toBeNull();

    const user = userEvent.setup();
    await user.clear(screen.getByRole('textbox', { name: 'Search clients' }));
    await user.type(screen.getByRole('textbox', { name: 'Search clients' }), 'normal');
    expect(within(dialog).getByRole('button', { name: /^Normal Client/ }).textContent).not.toContain('Client #');
  });

  it('labels each ⌘K result with what it acts on', async () => {
    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const user = userEvent.setup();
    const input = screen.getByRole('textbox', { name: 'Find a page or client' });
    const badge = async (query: string, label: RegExp): Promise<string | null | undefined> => {
      await user.clear(input);
      await user.type(input, query);
      return within(screen.getByRole('button', { name: label })).getAllByText(/./)[1]?.textContent;
    };
    expect(await badge('Year-end filing', /^Year-end filing/)).toBe('All clients');
    expect(await badge('Pay periods', /^Pay periods/)).toBe('Normal Client');
    expect(await badge('Check printing', /^Check printing setup/)).toBe('Just you');
  });
});

describe('Extended sidebar regroup matrix (optional flags, viewer vs manager, Firm Ops off, no active company, missing entitlements)', () => {
  it('shows Form 941-X, W-2c corrections, and Updates to verify when enabled for payroll operators', () => {
    configureScenario('org_admin', 'normal', {
      form941xAvailable: true,
      w2cAvailable: true,
      clientManagedLifecycle: true,
    });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(
      expectedStaffSections({ role: 'org_admin', form941x: true, w2c: true, verifyHref: '/companies/7/verifications' }),
    );
  });

  it('lists Updates to verify with the firm-wide work, not inside the selected client, when it opens another client with open work', () => {
    configureScenario('accountant', 'normal', {
      extraCompanies: [
        {
          id: 9,
          name: 'Other Client',
          active: true,
          demo: false,
          organization_id: 1,
          historical_payroll_enabled: false,
          firm_ops_enabled: false,
          practice_portal: false,
          form_941x_workspace_available: false,
          client_managed_employee_lifecycle: false,
          has_open_employee_verifications: true,
          client_capabilities: [],
        },
      ],
    });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedStaffSections({ role: 'accountant', verifyElsewhereHref: '/companies/9/verifications' }));
    const frame = screen.getByRole('region', { name: 'Working on Normal Client' });
    expect(within(frame).queryByRole('link', { name: 'Updates to verify' })).toBeNull();
  });

  it("shows Import old payroll and Go-live checklist in This client's setup when historical_payroll_enabled is on for staff", () => {
    configureScenario('org_admin', 'normal', { historicalPayrollEnabled: true });
    const adminView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedStaffSections({ role: 'org_admin', historical: true }));
    adminView.unmount();

    configureScenario('manager', 'normal', { historicalPayrollEnabled: true });
    const managerView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedStaffSections({ role: 'manager', historical: true }));
    managerView.unmount();

    configureScenario('client', 'normal', { historicalPayrollEnabled: true });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedClientSections());
  });

  it('shows Team Access for client manager when firm_ops_enabled is on (and hides it for practice portal and client viewer)', () => {
    configureScenario('client', 'normal', { clientAccessLevel: 'manager', clientFirmOpsEnabled: true, practicePortal: false });
    const managerView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedClientSections({ teamAccess: true }));
    expect(screen.getByText('Client manager')).toBeTruthy();
    managerView.unmount();

    configureScenario('client', 'normal', { clientAccessLevel: 'manager', clientFirmOpsEnabled: true, practicePortal: true });
    const practiceView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedClientSections({ coworkerAccess: false }));
    practiceView.unmount();

    configureScenario('client', 'normal', { clientAccessLevel: 'viewer', clientFirmOpsEnabled: true, practicePortal: false });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedClientSections({ viewer: true }));
    expect(screen.getByText('Client viewer')).toBeTruthy();
  });

  it('hides all Firm Operations tools when org.firm_ops is off on an enforced org plan', () => {
    for (const role of ['org_admin', 'manager', 'accountant'] as const) {
      configureScenario(role, 'normal', { firmOpsModuleEnabled: false });
      const view = render(
        <MemoryRouter>
          <Sidebar />
        </MemoryRouter>,
      );
      expect(readSidebarSections()).toEqual(expectedStaffSections({ role, firmOps: false }));
      view.unmount();
    }
  });

  it('uses static routes and omits company-dependent items when there is no active company', () => {
    configureScenario('org_admin', 'normal', { noActiveCompany: true });
    const adminView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedStaffSections({ role: 'org_admin', company: false }));
    expect(screen.getByText('Choose a client to see its payroll and people.')).toBeTruthy();
    adminView.unmount();

    configureScenario('client', 'normal', { noActiveCompany: true });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedClientSections({ company: false }));
  });

  it('hides Client plan & features while keeping module links when staff entitlements are missing', () => {
    configureScenario('org_admin', 'demo', { missingStaffEntitlements: true });
    const adminView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedStaffSections({ role: 'org_admin', demo: true, entitlements: false }));
    adminView.unmount();

    configureScenario('accountant', 'normal', { missingStaffEntitlements: true });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedStaffSections({ role: 'accountant', entitlements: false }));
  });

  it('hides Workforce history once the phone clock is switched back off, though other time pages stay', () => {
    configureScenario('org_admin', 'demo', { timekeepingUsed: true, phoneClockOn: false });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedStaffSections({ role: 'org_admin', demo: true, workforceHistory: false, payStubRequests: false, leaveRequests: false, clockRules: false }));
    expect(screen.queryByRole('link', { name: 'Workforce history' })).toBeNull();
    expect(screen.getByRole('link', { name: 'Review shifts' })).toBeTruthy();
  });

  it('hides Pay stub requests once the phone clock is switched back off (on, then off), though other time pages stay', () => {
    configureScenario('org_admin', 'demo', { timekeepingUsed: true, phoneClockOn: true });
    const on = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const onSections = readSidebarSections();
    expect(onSections).toEqual(expectedStaffSections({ role: 'org_admin', demo: true, payStubRequests: true }));
    // It sits under Time & shifts, not This client's setup.
    const sectionOf = (sections: RenderedSidebarSection[], label: string): string | undefined =>
      sections.find((entry) => entry.items.some((link) => link.label === label))?.section;
    expect(sectionOf(onSections, 'Pay stub requests')).toBe('Time & shifts');
    on.unmount();

    configureScenario('org_admin', 'demo', { timekeepingUsed: true, phoneClockOn: false });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(expectedStaffSections({ role: 'org_admin', demo: true, workforceHistory: false, payStubRequests: false, leaveRequests: false, clockRules: false }));
    expect(screen.queryByRole('link', { name: 'Pay stub requests' })).toBeNull();
    expect(screen.getByRole('link', { name: 'Review shifts' })).toBeTruthy();
  });

  it('hides Pay stub requests when the server sends no current phone clock state', () => {
    configureScenario('org_admin', 'demo', { phoneClockOn: null });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(screen.queryByRole('link', { name: 'Pay stub requests' })).toBeNull();
  });

  it('hides Workforce history when the server sends no current phone clock state', () => {
    configureScenario('org_admin', 'demo', { phoneClockOn: null });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(screen.queryByRole('link', { name: 'Workforce history' })).toBeNull();
  });

  it('hides payroll_operations-gated entries when staff lacks payroll_operations capability', () => {
    configureScenario('org_admin', 'normal', {
      capabilities: [
        'manage_payroll_fields',
        'use_printer_profiles',
        'manage_own_aire_account_link',
        'view_client_profitability',
        'manage_employee_app_switch',
        'manage_organization_modules',
        'manage_release_notes',
      ],
      form941xAvailable: true,
      w2cAvailable: true,
      clientManagedLifecycle: true,
    });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual(
      expectedStaffSections({
        role: 'org_admin',
        payrollOperations: false,
        overridesReport: false,
        form941x: true,
        w2c: true,
        verifyHref: '/companies/7/verifications',
      }),
    );
  });
});

describe('Sidebar badges, ?tab= active state, and collapsed-mode tooltips & aria-labels', () => {
  it('renders badge counts, 99+ overflow, and count aria-labels for Client Inbox (staff) and Messages (client)', () => {
    configureScenario('org_admin', 'normal', { counts: { waiting_count: 5, unread_count: 3 } });
    const staffView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const inboxLink = screen.getByRole('link', { name: 'Inbox, 5 waiting on staff' });
    expect(within(inboxLink).getByText('5')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Client overview' }).getAttribute('aria-label')).toBe('Client overview');
    staffView.unmount();

    configureScenario('org_admin', 'normal', { counts: { waiting_count: 142 } });
    const staffOverflowView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const overflowInboxLink = screen.getByRole('link', { name: 'Inbox, 142 waiting on staff' });
    expect(within(overflowInboxLink).getByText('99+')).toBeTruthy();
    staffOverflowView.unmount();

    configureScenario('client', 'normal', { counts: { unread_count: 4, waiting_count: 9 } });
    const clientView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const messagesLink = screen.getByRole('link', { name: 'Messages, 4 unread' });
    expect(within(messagesLink).getByText('4')).toBeTruthy();
    clientView.unmount();

    configureScenario('client', 'normal', { counts: { unread_count: 105 } });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const overflowMessagesLink = screen.getByRole('link', { name: 'Messages, 105 unread' });
    expect(within(overflowMessagesLink).getByText('99+')).toBeTruthy();
  });

  it.each([
    { path: '/settings/organization-package', expectedCurrent: ['Firm plan & defaults'] },
    { path: '/settings/organization-package?tab=firm-defaults', expectedCurrent: ['Firm plan & defaults'] },
    { path: '/settings/organization-package?tab=checklists', expectedCurrent: ['Payday checklist (all clients)'] },
    { path: '/settings/organization-package?tab=switches', expectedCurrent: ['Firm plan & defaults'] },
  ])('marks only the matching Firm plan & defaults ?tab= link as current for $path', ({ path, expectedCurrent }) => {
    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter initialEntries={[path]}>
        <Sidebar />
      </MemoryRouter>,
    );
    // Your firm opens by itself on its own pages.
    const tabEntries = ['Firm plan & defaults', 'Payday checklist (all clients)'];
    const current = tabEntries.filter(
      (label) => screen.getByRole('link', { name: label }).getAttribute('aria-current') === 'page',
    );
    expect(current).toEqual(expectedCurrent);
  });

  it.each([
    { path: '/companies/7/timekeeping-review', expectedCurrent: ['Review shifts'], expectedId: 'timekeeping-review' },
    { path: '/companies/7/timekeeping-review?tab=review', expectedCurrent: ['Review shifts'], expectedId: 'timekeeping-review' },
    { path: '/companies/7/timekeeping-review?tab=report', expectedCurrent: ['Hours exports'], expectedId: 'timekeeping-workforce-exports' },
    { path: '/companies/7/timekeeping-workforce-exports', expectedCurrent: ['Hours exports'], expectedId: 'timekeeping-workforce-exports' },
  ])('marks only the matching Review shifts / Hours exports link as current for $path', ({ path, expectedCurrent, expectedId }) => {
    configureScenario('org_admin', 'demo');
    render(
      <MemoryRouter initialEntries={[path]}>
        <Sidebar />
      </MemoryRouter>,
    );
    const timeEntries = ['Review shifts', 'Hours exports'];
    const current = timeEntries.filter(
      (label) => screen.getByRole('link', { name: label }).getAttribute('aria-current') === 'page',
    );
    expect(current).toEqual(expectedCurrent);
    const [pathname, search = ''] = path.split('?');
    expect(resolveNavigationEntry(pathname, search ? `?${search}` : '')?.id).toBe(expectedId);
  });

  it('preserves aria-labels, collapsed count badges, and hover/focus FloatingTooltips in collapsed mode', () => {
    configureScenario('org_admin', 'normal', { counts: { waiting_count: 7 } });
    render(
      <MemoryRouter>
        <Sidebar collapsed onToggleCollapse={vi.fn()} onOpenCommandPalette={vi.fn()} />
      </MemoryRouter>,
    );

    const inboxLink = screen.getByRole('link', { name: 'Inbox, 7 waiting on staff' });
    expect(within(inboxLink).queryByText('Inbox')).toBeNull();
    expect(within(inboxLink).getByText('7')).toBeTruthy();

    const payPeriodsLink = screen.getByRole('link', { name: 'Pay periods' });
    expect(within(payPeriodsLink).queryByText('Pay periods')).toBeNull();
    expect(screen.queryByText('Pay periods')).toBeNull();

    fireEvent.mouseEnter(payPeriodsLink);
    expect(screen.getByText('Pay periods')).toBeTruthy();
    fireEvent.mouseLeave(payPeriodsLink);
    expect(screen.queryByText('Pay periods')).toBeNull();

    fireEvent.focus(inboxLink);
    expect(screen.getByText('Inbox')).toBeTruthy();
    fireEvent.blur(inboxLink);
    expect(screen.queryByText('Inbox')).toBeNull();

    // The icon rail lists every link, folded groups included, so nothing is out of reach.
    expect(screen.getByRole('link', { name: 'Recurring pay changes' })).toBeTruthy();

    const commandButton = screen.getByRole('button', { name: 'Find a page or client' });
    fireEvent.mouseEnter(commandButton);
    expect(screen.getByText(`Find a page or client ${platformShortcut('K')}`)).toBeTruthy();
    fireEvent.mouseLeave(commandButton);
    expect(screen.queryByText(`Find a page or client ${platformShortcut('K')}`)).toBeNull();

    // A clear Show menu button sits at the top of the icon rail to bring the words back.
    const showMenuButton = screen.getByRole('button', { name: 'Show menu' });
    fireEvent.focus(showMenuButton);
    expect(screen.getByText(`Show menu ${platformShortcut('B')}`)).toBeTruthy();
    fireEvent.blur(showMenuButton);
    expect(screen.queryByText(`Show menu ${platformShortcut('B')}`)).toBeNull();
    expect(screen.queryByRole('button', { name: /Hide menu/ })).toBeNull();
  });

  it('labels the expanded sidebar toggle Hide menu', () => {
    configureScenario('org_admin', 'normal');
    const onToggleCollapse = vi.fn();
    render(
      <MemoryRouter>
        <Sidebar onToggleCollapse={onToggleCollapse} onOpenCommandPalette={vi.fn()} />
      </MemoryRouter>,
    );
    fireEvent.click(screen.getByRole('button', { name: /^Hide menu/ }));
    expect(onToggleCollapse).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole('button', { name: 'Show menu' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Find a page or client…' })).toBeTruthy();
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

      readSidebarSections();
      for (const name of ['Employee app', 'App sign-ups', 'Employee app branding & help', 'Turn employee app on or off']) {
        expect(screen.queryByRole('link', { name })).toBeNull();
      }

      const input = screen.getByRole('textbox', { name: role === 'client' ? 'Find a page' : 'Find a page or client' });
      await userEvent.setup().type(input, 'Employee app');
      const dialog = screen.getByRole('dialog', { name: role === 'client' ? 'Find a page' : 'Find a page or client' });
      // The firm-wide legal text page isn't a client's employee app page, so it stays.
      expect(within(dialog).queryByRole('button', { name: /Employee app(?! legal text)/i })).toBeNull();
    },
  );

  it.each([false, null] as const)(
    'hides all 3 Employee app links from client managers and viewers in Sidebar and ⌘K when employee_portal_enabled is %s',
    async (employeePortalEnabled) => {
      for (const clientAccessLevel of ['manager', 'viewer'] as const) {
        configureScenario('client', 'normal', { clientAccessLevel, employeePortalEnabled });
        const view = render(
          <MemoryRouter>
            <Sidebar />
            <CommandPalette open onOpenChange={vi.fn()} />
          </MemoryRouter>,
        );

        expect(readSidebarSections()).toEqual(
          expectedClientSections({ employeePortalEnabled: false, viewer: clientAccessLevel === 'viewer' }),
        );

        const input = screen.getByRole('textbox', { name: 'Find a page' });
        await userEvent.setup().type(input, 'Employee app');
        const dialog = screen.getByRole('dialog', { name: 'Find a page' });
        expect(within(dialog).queryByRole('button', { name: /Employee app/i })).toBeNull();
        view.unmount();
      }
    },
  );

  it('keeps staff Employee app links 100% unchanged when employee_portal_enabled is false', () => {
    for (const role of STAFF_ROLES) {
      configureScenario(role, 'normal', { employeePortalEnabled: false });
      const view = render(
        <MemoryRouter>
          <Sidebar />
        </MemoryRouter>,
      );
      expect(readSidebarSections()).toEqual(expectedStaffSections({ role, demo: false, portals: true }));
      view.unmount();
    }
  });
});

describe('⌘K ranking, client-switch reservation, and restored client-portal keywords', { timeout: 15_000 }, () => {
  const switchableClients: TestCompany[] = [
    {
      id: 11,
      name: 'Harbor Bakery LLC',
      active: true,
      demo: false,
      organization_id: 1,
      historical_payroll_enabled: false,
      firm_ops_enabled: false,
      practice_portal: false,
      form_941x_workspace_available: false,
      client_managed_employee_lifecycle: false,
      has_open_employee_verifications: false,
      client_capabilities: [],
      active_employees: 18,
      pay_frequency: 'biweekly',
    },
    {
      id: 12,
      name: 'Pacific Cafe',
      active: true,
      demo: false,
      organization_id: 1,
      historical_payroll_enabled: false,
      firm_ops_enabled: false,
      practice_portal: false,
      form_941x_workspace_available: false,
      client_managed_employee_lifecycle: false,
      has_open_employee_verifications: false,
      client_capabilities: [],
      active_employees: 9,
      pay_frequency: 'weekly',
    },
    {
      id: 13,
      name: 'Island Logistics',
      active: true,
      demo: false,
      organization_id: 1,
      historical_payroll_enabled: false,
      firm_ops_enabled: false,
      practice_portal: false,
      form_941x_workspace_available: false,
      client_managed_employee_lifecycle: false,
      has_open_employee_verifications: false,
      client_capabilities: [],
      active_employees: 24,
      pay_frequency: 'biweekly',
    },
    {
      id: 14,
      name: 'Coral Dental',
      active: true,
      demo: false,
      organization_id: 1,
      historical_payroll_enabled: false,
      firm_ops_enabled: false,
      practice_portal: false,
      form_941x_workspace_available: false,
      client_managed_employee_lifecycle: false,
      has_open_employee_verifications: false,
      client_capabilities: [],
      active_employees: 6,
      pay_frequency: 'semimonthly',
    },
  ];

  function readCommandTitles(dialog: HTMLElement): string[] {
    return within(dialog)
      .getAllByRole('button')
      .filter((button) => button.getAttribute('aria-label') !== 'Close search')
      .map((button) => button.querySelector('span.truncate')?.textContent?.trim() ?? '');
  }

  it('keeps Inbox, Year-end filing, Loans & deductions, and Employee app settings in the first 12 empty-query results', () => {
    configureScenario('super_admin', 'demo', {
      form941xAvailable: true,
      w2cAvailable: true,
      historicalPayrollEnabled: true,
      clientManagedLifecycle: true,
      canSwitchCompany: true,
      extraCompanies: switchableClients,
    });
    render(
      <MemoryRouter>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const dialog = screen.getByRole('dialog', { name: 'Find a page or client' });
    const titles = readCommandTitles(dialog);
    const firstTwelve = titles.slice(0, 12);

    expect(firstTwelve).toContain('Client overview');
    expect(firstTwelve).toContain('Employees');
    expect(firstTwelve).toContain('Pay periods');
    expect(firstTwelve).toContain('Inbox');
    expect(firstTwelve).toContain('Reports');
    expect(firstTwelve).toContain('Year-end filing');
    expect(firstTwelve).toContain('Loans & deductions');
    expect(firstTwelve).toContain('Employee app branding & help');
    expect(firstTwelve).toContain('Turn employee app on or off');
  });

  it('keeps matching clients visible when searching "client" and "employee"', async () => {
    configureScenario('super_admin', 'demo', {
      form941xAvailable: true,
      w2cAvailable: true,
      historicalPayrollEnabled: true,
      clientManagedLifecycle: true,
      canSwitchCompany: true,
      extraCompanies: switchableClients,
    });
    const user = userEvent.setup();
    render(
      <MemoryRouter>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const dialog = screen.getByRole('dialog', { name: 'Find a page or client' });
    const input = screen.getByRole('textbox', { name: 'Find a page or client' });

    await user.type(input, 'client');
    const clientQueryTitles = readCommandTitles(dialog);
    expect(clientQueryTitles).toContain('Inbox');
    expect(clientQueryTitles).toContain('Client list');
    const switchClientMatches = clientQueryTitles.filter((title) =>
      ['Demo Client', 'Harbor Bakery LLC', 'Pacific Cafe', 'Island Logistics', 'Coral Dental'].includes(title),
    );
    expect(switchClientMatches.length).toBeGreaterThanOrEqual(3);

    await user.clear(input);
    await user.type(input, 'employee');
    const employeeQueryTitles = readCommandTitles(dialog);
    expect(employeeQueryTitles).toContain('Employees');
    expect(employeeQueryTitles).toContain('Loans & deductions');
    expect(employeeQueryTitles).toContain('Add Employee');
    const employeeSwitchClientMatches = employeeQueryTitles.filter((title) =>
      ['Demo Client', 'Harbor Bakery LLC', 'Pacific Cafe', 'Island Logistics', 'Coral Dental'].includes(title),
    );
    expect(employeeSwitchClientMatches.length).toBeGreaterThanOrEqual(3);

    await user.clear(input);
    await user.type(input, 'Harbor');
    expect(readCommandTitles(dialog)[0]).toBe('Harbor Bakery LLC');
  });

  it.each(['team', 'helper', 'new phone'])('finds Users & access for "%s" (retest, Q3)', async (words) => {
    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const dialog = screen.getByRole('dialog', { name: 'Find a page or client' });
    await userEvent.setup().type(screen.getByRole('textbox', { name: 'Find a page or client' }), words);
    expect(readCommandTitles(dialog)).toContain('Users & access');
  });

  it('restores client-portal keywords so "portal" finds Documents, "shared inbox" finds Employee contact details, and "run payroll" finds Pay periods', async () => {
    configureScenario('client', 'normal');
    const user = userEvent.setup();
    render(
      <MemoryRouter>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const dialog = screen.getByRole('dialog', { name: 'Find a page' });
    const input = screen.getByRole('textbox', { name: 'Find a page' });

    await user.type(input, 'portal');
    expect(readCommandTitles(dialog)).toContain('Documents');

    await user.clear(input);
    await user.type(input, 'shared inbox');
    expect(readCommandTitles(dialog)).toContain('Employee contact details');

    await user.clear(input);
    await user.type(input, 'run payroll');
    expect(readCommandTitles(dialog)).toContain('Pay periods');
  });

  it("surfaces Account & security, What's new, and Notifications in ⌘K while keeping them in the account menu and hiding What's new and Notifications from employees", async () => {
    function LocationEcho() {
      const location = useLocation();
      return <output data-testid="account-cmd-location">{location.pathname}</output>;
    }

    configureScenario('org_admin', 'normal');
    const user = userEvent.setup();
    const staffView = render(
      <MemoryRouter initialEntries={['/app']}>
        <LocationEcho />
        <Sidebar />
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );

    // Account items stay in the account menu rather than the main sidebar <nav>.
    const navLinks = within(screen.getByRole('navigation')).getAllByRole('link').map((el) => el.textContent?.trim());
    expect(navLinks).not.toContain('Account & security');
    expect(navLinks).not.toContain("What's new");
    expect(navLinks).not.toContain('Notifications');

    const dialog = screen.getByRole('dialog', { name: 'Find a page or client' });
    const input = screen.getByRole('textbox', { name: 'Find a page or client' });

    await user.type(input, 'Account & security');
    const securityButton = within(dialog).getByRole('button', { name: /^Account & security/ });
    await user.click(securityButton);
    expect(screen.getByTestId('account-cmd-location').textContent).toBe('/app/account-security');

    await user.clear(input);
    await user.type(input, "What's new");
    const whatsNewButton = within(dialog).getByRole('button', { name: /^What's new/ });
    await user.click(whatsNewButton);
    expect(screen.getByTestId('account-cmd-location').textContent).toBe('/app/whats-new');

    await user.clear(input);
    await user.type(input, 'Notifications');
    const notificationsButton = within(dialog).getByRole('button', { name: /^Notifications/ });
    await user.click(notificationsButton);
    expect(screen.getByTestId('account-cmd-location').textContent).toBe('/app/notifications');
    staffView.unmount();

    // Preserve the existing Notifications and What's new visibility rules for employees.
    configureScenario('employee', 'normal');
    render(
      <MemoryRouter initialEntries={['/app']}>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const employeeDialog = screen.getByRole('dialog', { name: 'Find a page or client' });
    const employeeInput = screen.getByRole('textbox', { name: 'Find a page or client' });

    await user.type(employeeInput, 'Account & security');
    expect(within(employeeDialog).getByRole('button', { name: /^Account & security/ })).toBeTruthy();

    await user.clear(employeeInput);
    await user.type(employeeInput, "What's new");
    expect(within(employeeDialog).queryByRole('button', { name: /^What's new/ })).toBeNull();

    await user.clear(employeeInput);
    await user.type(employeeInput, 'Notifications');
    expect(within(employeeDialog).queryByRole('button', { name: /^Notifications/ })).toBeNull();
  });
});

describe('Behavior fix 3: Every visible sidebar entry is findable in ⌘K for each role', { timeout: 60_000 }, () => {
  function LocationEcho() {
    const location = useLocation();
    return <output data-testid="current-location">{`${location.pathname}${location.search}`}</output>;
  }

  it.each(['super_admin', 'org_admin', 'manager', 'accountant', 'client'] as const)(
    'finds every visible sidebar entry in ⌘K and navigates to the same route for %s',
    async (role) => {
      configureScenario(role, 'demo', {
        historicalPayrollEnabled: role !== 'client',
        form941xAvailable: role !== 'client',
        clientManagedLifecycle: role !== 'client',
        w2cAvailable: role !== 'client',
        clientFirmOpsEnabled: role === 'client',
      });

      const { unmount } = render(
        <MemoryRouter>
          <Sidebar />
        </MemoryRouter>,
      );
      const sidebarItems = readSidebarSections().flatMap((section) => section.items);
      expect(sidebarItems.length).toBeGreaterThan(0);
      unmount();

      // No pause between keystrokes: this loop types every sidebar label for the role.
      const user = userEvent.setup({ delay: null });
      render(
        <MemoryRouter initialEntries={['/initial']}>
          <LocationEcho />
          <CommandPalette open onOpenChange={vi.fn()} />
        </MemoryRouter>,
      );

      const input = screen.getByRole('textbox', { name: role === 'client' ? 'Find a page' : 'Find a page or client' });
      const dialog = screen.getByRole('dialog', { name: role === 'client' ? 'Find a page' : 'Find a page or client' });

      for (const item of sidebarItems) {
        await user.clear(input);
        await user.type(input, item.label);

        const buttons = within(dialog)
          .getAllByRole('button')
          .filter((button) => button.getAttribute('aria-label') !== 'Close search');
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

  it('keeps Release Notes visible for org admins even when client list loading fails (canViewClientManagement=false), and hides it without manage_release_notes', () => {
    configureScenario('org_admin', 'normal', { canViewClientManagement: false, noActiveCompany: true });
    const { unmount } = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const items = readSidebarSections().flatMap((section) => section.items);
    expect(items).toContainEqual({ label: 'Release notes', href: '/settings/release-notes', icon: 'lucide-megaphone' });
    unmount();

    configureScenario('org_admin', 'normal', {
      canViewClientManagement: false,
      noActiveCompany: true,
      capabilities: ['payroll_operations'],
    });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const itemsWithoutCap = readSidebarSections().flatMap((section) => section.items);
    expect(itemsWithoutCap.some((item) => item.href === '/settings/release-notes')).toBe(false);
  });
});

describe('Tax Practice navigation stays merge-dark per role (shared navigation.ts entries)', () => {
  const ALL_ROLES = ['super_admin', 'org_admin', 'manager', 'accountant', 'client', 'employee'] as const;
  const TAX_PRACTICE_ITEM: RenderedSidebarItem = { label: 'Tax Practice', href: '/tax', icon: 'lucide-landmark' };
  const TAX_SETUP_ITEM: RenderedSidebarItem = { label: 'Tax Practice setup', href: '/settings/tax-practice', icon: 'lucide-settings2' };

  function taxSection(): RenderedSidebarSection | undefined {
    return readSidebarSections().find((section) => section.section === 'Tax Practice');
  }

  /** The workspace link, with the section it sits in and the link just before it. */
  function workspaceLink(): { section: string | undefined; after: string | undefined } | undefined {
    const section = readSidebarSections().find((item) => item.items.some((link) => link.href === '/tax'));
    if (!section) return undefined;
    const position = section.items.findIndex((link) => link.href === '/tax');
    expect(section.items[position]).toEqual(TAX_PRACTICE_ITEM);
    return { section: section.section ?? undefined, after: section.items[position - 1]?.label };
  }

  function renderSidebar() {
    return render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
  }

  it.each(ALL_ROLES)('adds no Tax Practice items for %s on a live firm without org.tax_practice and the workspace off', (role) => {
    configureScenario(role, 'normal');
    renderSidebar();
    expect(taxSection()).toBeUndefined();
    const labels = within(screen.getByRole('navigation')).queryAllByRole('link').map((link) => link.textContent?.trim());
    expect(labels).not.toContain('Tax Practice');
    expect(labels).not.toContain('Tax Practice setup');
  });

  it.each(ALL_ROLES)('adds no Tax Practice link for %s with a Tax grant while the workspace is off', (role) => {
    configureScenario(role, 'normal', { taxStaff: true, taxWorkspaceActive: false });
    renderSidebar();
    expect(taxSection()).toBeUndefined();
  });

  it.each([
    { role: 'super_admin', expected: [TAX_SETUP_ITEM] },
    { role: 'org_admin', expected: [TAX_SETUP_ITEM] },
    { role: 'manager', expected: null },
    { role: 'accountant', expected: null },
    { role: 'client', expected: null },
    { role: 'employee', expected: null },
  ] as const)('shows only setup to platform/organization admins when the plan includes org.tax_practice ($role)', ({ role, expected }) => {
    configureScenario(role, 'normal', { taxPracticeModule: true });
    renderSidebar();
    if (expected === null) {
      expect(taxSection()).toBeUndefined();
    } else {
      expect(taxSection()).toEqual({ section: 'Tax Practice', items: [...expected] });
    }
  });

  it.each([
    { role: 'super_admin', opens: true, setup: true },
    { role: 'org_admin', opens: true, setup: true },
    { role: 'manager', opens: true, setup: false },
    { role: 'accountant', opens: true, setup: false },
    { role: 'client', opens: false, setup: false },
    { role: 'employee', opens: false, setup: false },
  ] as const)('opens Tax Practice with the all-clients links for granted staff once the workspace is on ($role)', ({ role, opens, setup }) => {
    configureScenario(role, 'normal', { taxStaff: true, taxWorkspaceActive: true, taxPracticeModule: true });
    renderSidebar();
    const found = workspaceLink();
    if (opens) {
      const sections = readSidebarSections().map((section) => section.section ?? undefined);
      const work = readSidebarSections().find((section) => section.items.some((item) => item.label === 'Inbox'));
      expect(found?.section).toBe(work?.section ?? undefined);
      expect(sections.findIndex((section) => section === found?.section)).toBeLessThanOrEqual(1);
    } else {
      expect(found).toBeUndefined();
    }
    expect(taxSection()).toEqual(setup ? { section: 'Tax Practice', items: [TAX_SETUP_ITEM] } : undefined);
  });

  it('places Tax Practice setup below the firm groups, outside the selected client’s frame', () => {
    configureScenario('org_admin', 'normal', { taxStaff: true, taxWorkspaceActive: true, taxPracticeModule: true });
    renderSidebar();
    const order = readSidebarSections().map((section) => section.section);
    expect(order.indexOf('Firm finances (all clients)')).toBeGreaterThanOrEqual(0);
    expect(order.indexOf('Tax Practice')).toBeGreaterThan(order.indexOf('Firm finances (all clients)'));
    const taxGroup = screen.getByRole('group', { name: 'Tax Practice' });
    expect(taxGroup.closest('[data-nav-section="client"]')).toBeNull();
  });

  it('finds both Tax entries in ⌘K and navigates to the same routes, and hides them when Tax is off', async () => {
    function LocationEcho() {
      const location = useLocation();
      return <output data-testid="tax-cmd-location">{location.pathname}</output>;
    }

    configureScenario('org_admin', 'normal', { taxStaff: true, taxWorkspaceActive: true, taxPracticeModule: true });
    const user = userEvent.setup();
    const onView = render(
      <MemoryRouter initialEntries={['/app']}>
        <LocationEcho />
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const dialog = screen.getByRole('dialog', { name: 'Find a page or client' });
    const input = screen.getByRole('textbox', { name: 'Find a page or client' });

    await user.type(input, 'Tax Practice setup');
    await user.click(within(dialog).getByRole('button', { name: /^Tax Practice setup/ }));
    expect(screen.getByTestId('tax-cmd-location').textContent).toBe('/settings/tax-practice');

    await user.clear(input);
    await user.type(input, 'Tax Practice');
    await user.click(within(dialog).getByRole('button', { name: /^Tax Practice(?! setup)/ }));
    expect(screen.getByTestId('tax-cmd-location').textContent).toBe('/tax');
    onView.unmount();

    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter initialEntries={['/app']}>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const offDialog = screen.getByRole('dialog', { name: 'Find a page or client' });
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'Tax Practice');
    expect(within(offDialog).queryByRole('button', { name: /^Tax Practice/ })).toBeNull();
  });
});

describe('Time spent copying into the books navigation parity', () => {
  const renderSidebar = () => render(<MemoryRouter initialEntries={['/app']}><Sidebar /></MemoryRouter>);

  it('shows Time spent copying into the books in Your firm and ⌘K when available for payroll staff, and hides it when unavailable or for clients', async () => {
    configureScenario('org_admin', 'normal', { accountingHandoffAvailable: true });
    const sidebarView = renderSidebar();
    const firm = readSidebarSections().find((section) => section.section === 'Your firm (all clients)');
    expect(firm?.items).toContainEqual({
      label: 'Time spent copying into the books',
      href: '/reports/accounting-handoff',
      icon: 'lucide-timer',
    });
    sidebarView.unmount();

    const user = userEvent.setup();
    const cmdView = render(
      <MemoryRouter initialEntries={['/app']}>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const dialog = screen.getByRole('dialog', { name: 'Find a page or client' });
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'Re-keying Log');
    expect(within(dialog).getByRole('button', { name: /^Time spent copying into the books/ })).toBeTruthy();
    cmdView.unmount();

    configureScenario('org_admin', 'normal', { accountingHandoffAvailable: false });
    const offView = renderSidebar();
    expect(screen.queryByRole('link', { name: 'Time spent copying into the books' })).toBeNull();
    offView.unmount();

    configureScenario('client', 'normal', { accountingHandoffAvailable: true });
    renderSidebar();
    expect(screen.queryByRole('link', { name: 'Time spent copying into the books' })).toBeNull();
  });
});
