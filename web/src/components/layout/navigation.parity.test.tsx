// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { AuthEntitlements, StaffAuthEntitlements } from '@/services/platform-entitlements';
import { platformShortcut } from '@/lib/keyboard-shortcuts';
import { Sidebar } from './Sidebar';
import { CommandPalette } from './CommandPalette';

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
  practice_portal: boolean;
  form_941x_workspace_available: boolean;
  client_managed_employee_lifecycle: boolean;
  has_open_employee_verifications: boolean;
  client_capabilities: string[];
  active_employees?: number;
  pay_frequency?: string;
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
vi.mock('@/hooks/useAccountingHandoffAvailability', () => ({
  useAccountingHandoffAvailability: (_organizationId: number | null, enabled: boolean) => enabled && state.accountingHandoffAvailable,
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
      form_941x_workspace_available: options.form941xAvailable ?? false,
      client_managed_employee_lifecycle: options.clientManagedLifecycle ?? false,
      has_open_employee_verifications: false,
      client_capabilities: ROLE_CLIENT_CAPABILITIES[role],
      active_employees: 12,
      pay_frequency: 'biweekly',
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
  icon: string | null;
  items: RenderedSidebarItem[];
}

function readIconName(container: Element): string | null {
  const svg = container.querySelector('svg');
  if (!svg) return null;
  const classes = (svg.getAttribute('class') ?? '').split(/\s+/);
  return classes.find((token) => token.startsWith('lucide-')) ?? null;
}

/** Reads every section heading, section icon, and link (label + href + icon) rendered inside the sidebar <nav>. */
function readSidebarSections(): RenderedSidebarSection[] {
  const nav = screen.getByRole('navigation');
  const sections: RenderedSidebarSection[] = [];
  let currentHeading = 'Primary';
  let currentSectionIcon: string | null = null;

  for (const child of Array.from(nav.children)) {
    const links = Array.from(child.querySelectorAll('a'));
    if (links.length === 0) {
      currentHeading = child.textContent?.trim() || currentHeading;
      currentSectionIcon = readIconName(child);
    } else {
      sections.push({
        section: currentHeading,
        icon: currentSectionIcon,
        items: links.map((link) => ({
          label: link.querySelector('[data-nav-label]')?.textContent?.trim() ?? link.querySelector('span')?.textContent?.trim() ?? link.textContent?.trim() ?? '',
          href: link.getAttribute('href'),
          icon: readIconName(link),
        })),
      });
    }
  }
  return sections;
}

// Explicit expected lists based on origin/main's Sidebar.tsx (never generated from navigation.ts).
const PRIMARY_STAFF_WITH_PORTALS: RenderedSidebarItem[] = [
  { label: 'Home', href: '/app', icon: 'lucide-layout-dashboard' },
  { label: 'Client Inbox', href: '/app/client-inbox', icon: 'lucide-files' },
  { label: 'Agency Notices', href: '/app/agency-notices', icon: 'lucide-file-exclamation-point' },
  { label: 'Employees', href: '/companies/7/employees', icon: 'lucide-users' },
  { label: 'Employee app', href: '/companies/7/employee-app/rollout', icon: 'lucide-smartphone' },
  { label: 'Employee app status', href: '/companies/7/employee-app/status', icon: 'lucide-clipboard-check' },
  { label: 'Contact Details', href: '/companies/7/employees/contact-details', icon: 'lucide-mail' },
  { label: 'Departments', href: '/departments', icon: 'lucide-building' },
  { label: 'Pay Periods', href: '/companies/7/pay-runs', icon: 'lucide-calendar-days' },
  { label: 'Checks & Payments', href: '/checks-payments', icon: 'lucide-wallet-cards' },
  { label: 'Reports', href: '/reports', icon: 'lucide-file-chart-column' },
  { label: 'Year-End Filing', href: '/year-end', icon: 'lucide-calendar-check' },
  { label: 'Employee Loans', href: '/employee-loans', icon: 'lucide-hand-coins' },
];

const PRIMARY_STAFF_NO_PORTALS: RenderedSidebarItem[] = [
  { label: 'Home', href: '/app', icon: 'lucide-layout-dashboard' },
  { label: 'Client Inbox', href: '/app/client-inbox', icon: 'lucide-files' },
  { label: 'Agency Notices', href: '/app/agency-notices', icon: 'lucide-file-exclamation-point' },
  { label: 'Employees', href: '/companies/7/employees', icon: 'lucide-users' },
  { label: 'Contact Details', href: '/companies/7/employees/contact-details', icon: 'lucide-mail' },
  { label: 'Departments', href: '/departments', icon: 'lucide-building' },
  { label: 'Pay Periods', href: '/companies/7/pay-runs', icon: 'lucide-calendar-days' },
  { label: 'Checks & Payments', href: '/checks-payments', icon: 'lucide-wallet-cards' },
  { label: 'Reports', href: '/reports', icon: 'lucide-file-chart-column' },
  { label: 'Year-End Filing', href: '/year-end', icon: 'lucide-calendar-check' },
  { label: 'Employee Loans', href: '/employee-loans', icon: 'lucide-hand-coins' },
];

const PRIMARY_STAFF_WITH_941X_AND_W2C: RenderedSidebarItem[] = [
  { label: 'Home', href: '/app', icon: 'lucide-layout-dashboard' },
  { label: 'Client Inbox', href: '/app/client-inbox', icon: 'lucide-files' },
  { label: 'Agency Notices', href: '/app/agency-notices', icon: 'lucide-file-exclamation-point' },
  { label: 'Form 941-X', href: '/app/form-941x', icon: 'lucide-receipt-text' },
  { label: 'Employees', href: '/companies/7/employees', icon: 'lucide-users' },
  { label: 'Employee app', href: '/companies/7/employee-app/rollout', icon: 'lucide-smartphone' },
  { label: 'Employee app status', href: '/companies/7/employee-app/status', icon: 'lucide-clipboard-check' },
  { label: 'Contact Details', href: '/companies/7/employees/contact-details', icon: 'lucide-mail' },
  { label: 'Departments', href: '/departments', icon: 'lucide-building' },
  { label: 'Pay Periods', href: '/companies/7/pay-runs', icon: 'lucide-calendar-days' },
  { label: 'Checks & Payments', href: '/checks-payments', icon: 'lucide-wallet-cards' },
  { label: 'Reports', href: '/reports', icon: 'lucide-file-chart-column' },
  { label: 'Year-End Filing', href: '/year-end', icon: 'lucide-calendar-check' },
  { label: 'W-2c Corrections', href: '/app/w2c-corrections', icon: 'lucide-receipt-text' },
  { label: 'Employee Loans', href: '/employee-loans', icon: 'lucide-hand-coins' },
];

const PRIMARY_STAFF_NO_COMPANY: RenderedSidebarItem[] = [
  { label: 'Home', href: '/app', icon: 'lucide-layout-dashboard' },
  { label: 'Client Inbox', href: '/app/client-inbox', icon: 'lucide-files' },
  { label: 'Agency Notices', href: '/app/agency-notices', icon: 'lucide-file-exclamation-point' },
  { label: 'Employees', href: '/employees', icon: 'lucide-users' },
  { label: 'Contact Details', href: '/contact-details', icon: 'lucide-mail' },
  { label: 'Departments', href: '/departments', icon: 'lucide-building' },
  { label: 'Pay Periods', href: '/pay-periods', icon: 'lucide-calendar-days' },
  { label: 'Checks & Payments', href: '/checks-payments', icon: 'lucide-wallet-cards' },
  { label: 'Reports', href: '/reports', icon: 'lucide-file-chart-column' },
  { label: 'Year-End Filing', href: '/year-end', icon: 'lucide-calendar-check' },
  { label: 'Employee Loans', href: '/employee-loans', icon: 'lucide-hand-coins' },
];

const PRIMARY_CLIENT_WITH_PORTALS: RenderedSidebarItem[] = [
  { label: 'Dashboard', href: '/app', icon: 'lucide-layout-dashboard' },
  { label: 'Pay period files', href: '/payroll-files', icon: 'lucide-file-spreadsheet' },
  { label: 'Messages', href: '/messages', icon: 'lucide-messages-square' },
  { label: 'Employees', href: '/companies/7/employees', icon: 'lucide-users' },
  { label: 'Employee app', href: '/companies/7/employee-app/rollout', icon: 'lucide-smartphone' },
  { label: 'Employee app status', href: '/companies/7/employee-app/status', icon: 'lucide-clipboard-check' },
  { label: 'Contact details', href: '/companies/7/employees/contact-details', icon: 'lucide-mail' },
  { label: 'Departments', href: '/departments', icon: 'lucide-building' },
  { label: 'Pay periods', href: '/companies/7/pay-runs', icon: 'lucide-calendar-days' },
  { label: 'Reports', href: '/reports', icon: 'lucide-file-chart-column' },
  { label: 'Documents', href: '/documents', icon: 'lucide-folder-open' },
  { label: 'Change requests', href: '/change-requests', icon: 'lucide-clipboard-check' },
  { label: 'Support access', href: '/support-access', icon: 'lucide-shield-check' },
];

const PRIMARY_CLIENT_WITH_TEAM_ACCESS: RenderedSidebarItem[] = [
  { label: 'Dashboard', href: '/app', icon: 'lucide-layout-dashboard' },
  { label: 'Pay period files', href: '/payroll-files', icon: 'lucide-file-spreadsheet' },
  { label: 'Messages', href: '/messages', icon: 'lucide-messages-square' },
  { label: 'Employees', href: '/companies/7/employees', icon: 'lucide-users' },
  { label: 'Employee app', href: '/companies/7/employee-app/rollout', icon: 'lucide-smartphone' },
  { label: 'Employee app status', href: '/companies/7/employee-app/status', icon: 'lucide-clipboard-check' },
  { label: 'Contact details', href: '/companies/7/employees/contact-details', icon: 'lucide-mail' },
  { label: 'Departments', href: '/departments', icon: 'lucide-building' },
  { label: 'Pay periods', href: '/companies/7/pay-runs', icon: 'lucide-calendar-days' },
  { label: 'Reports', href: '/reports', icon: 'lucide-file-chart-column' },
  { label: 'Documents', href: '/documents', icon: 'lucide-folder-open' },
  { label: 'Change requests', href: '/change-requests', icon: 'lucide-clipboard-check' },
  { label: 'Team Access', href: '/team-access', icon: 'lucide-user-cog' },
  { label: 'Support access', href: '/support-access', icon: 'lucide-shield-check' },
];

const PRIMARY_CLIENT_NO_PORTALS: RenderedSidebarItem[] = [
  { label: 'Dashboard', href: '/app', icon: 'lucide-layout-dashboard' },
  { label: 'Pay period files', href: '/payroll-files', icon: 'lucide-file-spreadsheet' },
  { label: 'Messages', href: '/messages', icon: 'lucide-messages-square' },
  { label: 'Employees', href: '/companies/7/employees', icon: 'lucide-users' },
  { label: 'Contact details', href: '/companies/7/employees/contact-details', icon: 'lucide-mail' },
  { label: 'Departments', href: '/departments', icon: 'lucide-building' },
  { label: 'Pay periods', href: '/companies/7/pay-runs', icon: 'lucide-calendar-days' },
  { label: 'Reports', href: '/reports', icon: 'lucide-file-chart-column' },
  { label: 'Documents', href: '/documents', icon: 'lucide-folder-open' },
  { label: 'Change requests', href: '/change-requests', icon: 'lucide-clipboard-check' },
  { label: 'Support access', href: '/support-access', icon: 'lucide-shield-check' },
];

const PRIMARY_CLIENT_NO_COMPANY: RenderedSidebarItem[] = [
  { label: 'Dashboard', href: '/app', icon: 'lucide-layout-dashboard' },
  { label: 'Pay period files', href: '/payroll-files', icon: 'lucide-file-spreadsheet' },
  { label: 'Messages', href: '/messages', icon: 'lucide-messages-square' },
  { label: 'Employees', href: '/employees', icon: 'lucide-users' },
  { label: 'Contact details', href: '/contact-details', icon: 'lucide-mail' },
  { label: 'Departments', href: '/departments', icon: 'lucide-building' },
  { label: 'Pay periods', href: '/pay-periods', icon: 'lucide-calendar-days' },
  { label: 'Reports', href: '/reports', icon: 'lucide-file-chart-column' },
  { label: 'Documents', href: '/documents', icon: 'lucide-folder-open' },
  { label: 'Change requests', href: '/change-requests', icon: 'lucide-clipboard-check' },
  { label: 'Support access', href: '/support-access', icon: 'lucide-shield-check' },
];

const TOOLS_ADMIN: RenderedSidebarItem[] = [
  { label: 'Timecard OCR', href: '/tools/timecard-ocr', icon: 'lucide-scan-line' },
  { label: 'Transmittal Builder', href: '/tools/transmittals', icon: 'lucide-clipboard-check' },
  { label: 'Finance Overview', href: '/tools/finance', icon: 'lucide-layout-dashboard' },
  { label: 'Client Profitability', href: '/reports/client-profitability', icon: 'lucide-chart-pie' },
  { label: 'Invoice Center', href: '/tools/invoices', icon: 'lucide-receipt-text' },
  { label: 'Bills & Purchases', href: '/tools/expenses', icon: 'lucide-wallet-cards' },
];

const TOOLS_ADMIN_WITH_MIGRATION: RenderedSidebarItem[] = [
  { label: 'Data Migration', href: '/historical-payroll', icon: 'lucide-archive-restore' },
  { label: 'Payroll Go-live', href: '/companies/7/payroll-go-live', icon: 'lucide-route' },
  ...TOOLS_ADMIN,
];

const TOOLS_NON_ADMIN: RenderedSidebarItem[] = [
  { label: 'Timecard OCR', href: '/tools/timecard-ocr', icon: 'lucide-scan-line' },
  { label: 'Transmittal Builder', href: '/tools/transmittals', icon: 'lucide-clipboard-check' },
];

const TOOLS_NON_ADMIN_WITH_MIGRATION: RenderedSidebarItem[] = [
  { label: 'Data Migration', href: '/historical-payroll', icon: 'lucide-archive-restore' },
  { label: 'Payroll Go-live', href: '/companies/7/payroll-go-live', icon: 'lucide-route' },
  ...TOOLS_NON_ADMIN,
];

const TOOLS_FIRM_OPS_OFF: RenderedSidebarItem[] = [
  { label: 'Timecard OCR', href: '/tools/timecard-ocr', icon: 'lucide-scan-line' },
];

const TIMEKEEPING_DEMO_SETTINGS: RenderedSidebarItem[] = [
  { label: 'Schedules & work choices', href: '/companies/7/timekeeping-assignments', icon: 'lucide-calendar-days' },
  { label: 'Client & task choices', href: '/companies/7/timekeeping-practice-choices', icon: 'lucide-list-plus' },
  { label: 'Tax time history', href: '/companies/7/timekeeping-staff-time-history', icon: 'lucide-history' },
  { label: 'Site kiosks', href: '/companies/7/timekeeping-kiosks', icon: 'lucide-smartphone' },
  { label: 'Shift review & corrections', href: '/companies/7/timekeeping-review', icon: 'lucide-clipboard-check' },
  { label: 'Weekly schedule', href: '/companies/7/timekeeping-schedule', icon: 'lucide-calendar-range' },
  { label: "Who's working & team activity", href: '/companies/7/timekeeping-team', icon: 'lucide-users-round' },
  { label: 'Work details & Unassigned', href: '/companies/7/timekeeping-work-details', icon: 'lucide-list-checks' },
  { label: 'Staff hours & exports', href: '/companies/7/timekeeping-hours-report', icon: 'lucide-clock3' },
  { label: 'Roles & access', href: '/companies/7/timekeeping-roles-access', icon: 'lucide-shield-check' },
  { label: 'Site location rules', href: '/companies/7/timekeeping-location-rules', icon: 'lucide-map-pin' },
  { label: 'Hours exports', href: '/companies/7/timekeeping-workforce-exports', icon: 'lucide-file-spreadsheet' },
  { label: 'Timekeeping activity', href: '/companies/7/timekeeping-activity-history', icon: 'lucide-clipboard-list' },
];

const PORTAL_ADMIN_WITH_CONFIG: RenderedSidebarItem[] = [
  { label: 'Pay Period Files', href: '/settings/payroll-submissions', icon: 'lucide-file-spreadsheet' },
  { label: 'Client Messages', href: '/settings/client-messages', icon: 'lucide-messages-square' },
  { label: 'Client Documents', href: '/settings/client-documents', icon: 'lucide-files' },
  { label: 'Change Requests', href: '/settings/client-change-requests', icon: 'lucide-clipboard-check' },
];

const PORTAL_ADMIN_NO_CONFIG: RenderedSidebarItem[] = [
  { label: 'Pay Period Files', href: '/settings/payroll-submissions', icon: 'lucide-file-spreadsheet' },
  { label: 'Client Messages', href: '/settings/client-messages', icon: 'lucide-messages-square' },
  { label: 'Client Documents', href: '/settings/client-documents', icon: 'lucide-files' },
];

function expectedAdminItems(opts: { superAdmin: boolean; demo: boolean }): RenderedSidebarItem[] {
  return [
    ...(opts.superAdmin ? [{ label: 'Organizations', href: '/settings/organizations', icon: 'lucide-building2' }] : []),
    { label: 'Live Activity', href: '/settings/activity', icon: 'lucide-activity' },
    { label: 'Client Management', href: '/settings/clients', icon: 'lucide-building2' },
    { label: 'Organization package', href: '/settings/organization-package', icon: 'lucide-package' },
    { label: 'Firm defaults', href: '/settings/organization-package?tab=firm-defaults', icon: 'lucide-sliders-horizontal' },
    { label: 'Firm checklists', href: '/settings/organization-package?tab=checklists', icon: 'lucide-list-checks' },
    { label: 'Tax Configuration', href: '/settings/tax-config', icon: 'lucide-sliders-horizontal' },
    { label: 'User Management', href: '/settings/users', icon: 'lucide-user-cog' },
    ...(opts.demo ? [{ label: 'Demo access', href: '/settings/demo-access', icon: 'lucide-mail-check' }] : []),
    { label: 'Release Notes', href: '/settings/release-notes', icon: 'lucide-sparkles' },
    { label: 'Activity History', href: '/settings/audit-logs', icon: 'lucide-clipboard-list' },
  ];
}

function expectedAdminSettings(opts: {
  superAdmin: boolean;
  demo: boolean;
  portals: boolean;
  hasStaffEntitlements?: boolean;
}): RenderedSidebarItem[] {
  return [
    ...(opts.superAdmin ? [{ label: 'Sign in as', href: '/app/sign-in-as', icon: 'lucide-shield-check' }] : []),
    { label: 'Standing Changes', href: '/standing-changes', icon: 'lucide-list-plus' },
    { label: 'Time tracking account', href: '/app/aire-account-connection', icon: 'lucide-link2' },
    { label: 'How this client runs', href: '/companies/7/operating-profile', icon: 'lucide-sliders-horizontal' },
    ...(opts.hasStaffEntitlements === false
      ? []
      : [{ label: 'Company package', href: '/companies/7/package', icon: 'lucide-package' }]),
    { label: 'Close-out checklist', href: '/companies/7/closeout-checklist', icon: 'lucide-list-checks' },
    { label: 'Pay Schedule', href: '/pay-schedule-settings', icon: 'lucide-calendar-days' },
    ...(opts.portals
      ? [
          { label: 'Employee app branding & help', href: '/companies/7/employee-app', icon: 'lucide-smartphone' },
          { label: 'Employee app switch', href: '/companies/7/employee-app/switch', icon: 'lucide-toggle-right' },
        ]
      : []),
    ...(opts.demo ? TIMEKEEPING_DEMO_SETTINGS : []),
    { label: 'My Printer & Checks', href: '/check-settings', icon: 'lucide-printer' },
    { label: 'Payroll Fields', href: '/payroll-fields', icon: 'lucide-list-plus' },
    { label: 'Payroll Reminders', href: '/payroll-reminders', icon: 'lucide-bell' },
    { label: 'Time Tracking Sources', href: '/time-tracking-sources', icon: 'lucide-link2' },
    { label: 'Review AIRE history', href: '/app/aire-history-approval', icon: 'lucide-link2' },
  ];
}

function expectedManagerSettings(opts: {
  demo: boolean;
  portals: boolean;
  hasStaffEntitlements?: boolean;
}): RenderedSidebarItem[] {
  return [
    { label: 'Standing Changes', href: '/standing-changes', icon: 'lucide-list-plus' },
    { label: 'Time tracking account', href: '/app/aire-account-connection', icon: 'lucide-link2' },
    { label: 'How this client runs', href: '/companies/7/operating-profile', icon: 'lucide-sliders-horizontal' },
    ...(opts.hasStaffEntitlements === false
      ? []
      : [{ label: 'Company package', href: '/companies/7/package', icon: 'lucide-package' }]),
    { label: 'Close-out checklist', href: '/companies/7/closeout-checklist', icon: 'lucide-list-checks' },
    { label: 'Pay Schedule', href: '/pay-schedule-settings', icon: 'lucide-calendar-days' },
    ...(opts.portals
      ? [{ label: 'Employee app branding & help', href: '/companies/7/employee-app', icon: 'lucide-smartphone' }]
      : []),
    ...(opts.demo ? TIMEKEEPING_DEMO_SETTINGS : []),
    { label: 'My Printer & Checks', href: '/check-settings', icon: 'lucide-printer' },
    { label: 'Payroll Fields', href: '/payroll-fields', icon: 'lucide-list-plus' },
    { label: 'Payroll Reminders', href: '/payroll-reminders', icon: 'lucide-bell' },
  ];
}

function expectedAccountantSettings(opts: { hasStaffEntitlements?: boolean } = {}): RenderedSidebarItem[] {
  return [
    { label: 'Time tracking account', href: '/app/aire-account-connection', icon: 'lucide-link2' },
    { label: 'How this client runs', href: '/companies/7/operating-profile', icon: 'lucide-sliders-horizontal' },
    ...(opts.hasStaffEntitlements === false
      ? []
      : [{ label: 'Company package', href: '/companies/7/package', icon: 'lucide-package' }]),
    { label: 'Pay Schedule', href: '/pay-schedule-settings', icon: 'lucide-calendar-days' },
    { label: 'My Printer & Checks', href: '/check-settings', icon: 'lucide-printer' },
    { label: 'Payroll Fields', href: '/payroll-fields', icon: 'lucide-list-plus' },
    { label: 'Review AIRE history', href: '/app/aire-history-approval', icon: 'lucide-link2' },
  ];
}

const SETTINGS_ADMIN_NO_COMPANY: RenderedSidebarItem[] = [
  { label: 'Time tracking account', href: '/app/aire-account-connection', icon: 'lucide-link2' },
  { label: 'My Printer & Checks', href: '/check-settings', icon: 'lucide-printer' },
  { label: 'Payroll Fields', href: '/payroll-fields', icon: 'lucide-list-plus' },
  { label: 'Time Tracking Sources', href: '/time-tracking-sources', icon: 'lucide-link2' },
  { label: 'Review AIRE history', href: '/app/aire-history-approval', icon: 'lucide-link2' },
];

const CLIENT_BRANDING_SETTING: RenderedSidebarItem[] = [
  { label: 'Employee app branding & help', href: '/companies/7/employee-app', icon: 'lucide-smartphone' },
];

const CLIENTS_SECTION_ITEM: RenderedSidebarItem[] = [
  { label: 'Client Management', href: '/settings/clients', icon: 'lucide-building2' },
];

const ACTIVITY_SECTION_ITEM: RenderedSidebarItem[] = [
  { label: 'Activity History', href: '/settings/audit-logs', icon: 'lucide-clipboard-list' },
];

beforeEach(() => {
  Element.prototype.scrollIntoView = vi.fn();
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('Sidebar parity matrix across roles and client types (labels, hrefs, and icons)', () => {
  const cases: Array<{ role: TestRole; clientKind: ClientKind; expected: RenderedSidebarSection[] }> = [
    // Super Admin
    {
      role: 'super_admin',
      clientKind: 'demo',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedAdminSettings({ superAdmin: true, demo: true, portals: true }) },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: true, demo: true }) },
      ],
    },
    {
      role: 'super_admin',
      clientKind: 'normal',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedAdminSettings({ superAdmin: true, demo: false, portals: true }) },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: true, demo: false }) },
      ],
    },
    {
      role: 'super_admin',
      clientKind: 'no_portals',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_NO_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedAdminSettings({ superAdmin: true, demo: false, portals: false }) },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: true, demo: false }) },
      ],
    },
    // Organization Admin
    {
      role: 'org_admin',
      clientKind: 'demo',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedAdminSettings({ superAdmin: false, demo: true, portals: true }) },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: false, demo: true }) },
      ],
    },
    {
      role: 'org_admin',
      clientKind: 'normal',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedAdminSettings({ superAdmin: false, demo: false, portals: true }) },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: false, demo: false }) },
      ],
    },
    {
      role: 'org_admin',
      clientKind: 'no_portals',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_NO_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedAdminSettings({ superAdmin: false, demo: false, portals: false }) },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: false, demo: false }) },
      ],
    },
    // Manager
    {
      role: 'manager',
      clientKind: 'demo',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_NON_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedManagerSettings({ demo: true, portals: true }) },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
      ],
    },
    {
      role: 'manager',
      clientKind: 'normal',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_NON_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedManagerSettings({ demo: false, portals: true }) },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
      ],
    },
    {
      role: 'manager',
      clientKind: 'no_portals',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_NO_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_NON_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedManagerSettings({ demo: false, portals: false }) },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
        { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
      ],
    },
    // Accountant
    {
      role: 'accountant',
      clientKind: 'demo',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_NON_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedAccountantSettings() },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_NO_CONFIG },
        { section: 'Activity', icon: 'lucide-clipboard-list', items: ACTIVITY_SECTION_ITEM },
        { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
      ],
    },
    {
      role: 'accountant',
      clientKind: 'normal',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_NON_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedAccountantSettings() },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_NO_CONFIG },
        { section: 'Activity', icon: 'lucide-clipboard-list', items: ACTIVITY_SECTION_ITEM },
        { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
      ],
    },
    {
      role: 'accountant',
      clientKind: 'no_portals',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_STAFF_NO_PORTALS },
        { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_NON_ADMIN },
        { section: 'Settings', icon: 'lucide-settings', items: expectedAccountantSettings() },
        { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_NO_CONFIG },
        { section: 'Activity', icon: 'lucide-clipboard-list', items: ACTIVITY_SECTION_ITEM },
        { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
      ],
    },
    // Client portal user (manager)
    {
      role: 'client',
      clientKind: 'demo',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_CLIENT_WITH_PORTALS },
        { section: 'Settings', icon: 'lucide-settings', items: CLIENT_BRANDING_SETTING },
      ],
    },
    {
      role: 'client',
      clientKind: 'normal',
      expected: [
        { section: 'Primary', icon: null, items: PRIMARY_CLIENT_WITH_PORTALS },
        { section: 'Settings', icon: 'lucide-settings', items: CLIENT_BRANDING_SETTING },
      ],
    },
    {
      role: 'client',
      clientKind: 'no_portals',
      expected: [{ section: 'Primary', icon: null, items: PRIMARY_CLIENT_NO_PORTALS }],
    },
  ];

  it.each(cases)(
    'renders exact sidebar sections, items, hrefs, and icons for $role on $clientKind client',
    ({ role, clientKind, expected }) => {
      configureScenario(role, clientKind);
      render(
        <MemoryRouter>
          <Sidebar />
        </MemoryRouter>,
      );
      expect(readSidebarSections()).toEqual(expected);
    },
  );
});

describe('Extended sidebar parity matrix (optional flags, viewer vs manager, Firm Ops off, no active company, missing entitlements)', () => {
  it('shows Form 941-X, W-2c Corrections, and To verify when enabled for payroll operators', () => {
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
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_941X_AND_W2C },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN },
      { section: 'Settings', icon: 'lucide-settings', items: expectedAdminSettings({ superAdmin: false, demo: false, portals: true }) },
      {
        section: 'Client Portal',
        icon: 'lucide-file-spreadsheet',
        items: [
          ...PORTAL_ADMIN_WITH_CONFIG,
          { label: 'To verify', href: '/companies/7/verifications', icon: 'lucide-clipboard-check' },
        ],
      },
      { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: false, demo: false }) },
    ]);
  });

  it('points To verify to another active org company with open verifications when the active client has none', () => {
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
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_NON_ADMIN },
      { section: 'Settings', icon: 'lucide-settings', items: expectedAccountantSettings() },
      {
        section: 'Client Portal',
        icon: 'lucide-file-spreadsheet',
        items: [
          ...PORTAL_ADMIN_NO_CONFIG,
          { label: 'To verify', href: '/companies/9/verifications', icon: 'lucide-clipboard-check' },
        ],
      },
      { section: 'Activity', icon: 'lucide-clipboard-list', items: ACTIVITY_SECTION_ITEM },
      { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
    ]);
  });

  it('shows Data Migration and Payroll Go-live in Tools when historical_payroll_enabled is on for staff', () => {
    configureScenario('org_admin', 'normal', { historicalPayrollEnabled: true });
    const adminView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN_WITH_MIGRATION },
      { section: 'Settings', icon: 'lucide-settings', items: expectedAdminSettings({ superAdmin: false, demo: false, portals: true }) },
      { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
      { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: false, demo: false }) },
    ]);
    adminView.unmount();

    configureScenario('manager', 'normal', { historicalPayrollEnabled: true });
    const managerView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_NON_ADMIN_WITH_MIGRATION },
      { section: 'Settings', icon: 'lucide-settings', items: expectedManagerSettings({ demo: false, portals: true }) },
      { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
      { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
    ]);
    managerView.unmount();

    configureScenario('client', 'normal', { historicalPayrollEnabled: true });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_CLIENT_WITH_PORTALS },
      { section: 'Settings', icon: 'lucide-settings', items: CLIENT_BRANDING_SETTING },
    ]);
  });

  it('shows Team Access for client manager when firm_ops_enabled is on (and hides it for practice portal and client viewer)', () => {
    configureScenario('client', 'normal', { clientAccessLevel: 'manager', clientFirmOpsEnabled: true, practicePortal: false });
    const managerView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_CLIENT_WITH_TEAM_ACCESS },
      { section: 'Settings', icon: 'lucide-settings', items: CLIENT_BRANDING_SETTING },
    ]);
    expect(screen.getByText('Client manager')).toBeTruthy();
    managerView.unmount();

    configureScenario('client', 'normal', { clientAccessLevel: 'manager', clientFirmOpsEnabled: true, practicePortal: true });
    const practiceView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_CLIENT_WITH_PORTALS },
      { section: 'Settings', icon: 'lucide-settings', items: CLIENT_BRANDING_SETTING },
    ]);
    practiceView.unmount();

    configureScenario('client', 'normal', { clientAccessLevel: 'viewer', clientFirmOpsEnabled: true, practicePortal: false });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_CLIENT_WITH_PORTALS },
    ]);
    expect(screen.getByText('Client viewer')).toBeTruthy();
  });

  it('hides all Firm Operations tools when org.firm_ops is off on an enforced org plan', () => {
    configureScenario('org_admin', 'normal', { firmOpsModuleEnabled: false });
    const adminView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_FIRM_OPS_OFF },
      { section: 'Settings', icon: 'lucide-settings', items: expectedAdminSettings({ superAdmin: false, demo: false, portals: true }) },
      { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
      { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: false, demo: false }) },
    ]);
    adminView.unmount();

    configureScenario('manager', 'normal', { firmOpsModuleEnabled: false });
    const managerView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_FIRM_OPS_OFF },
      { section: 'Settings', icon: 'lucide-settings', items: expectedManagerSettings({ demo: false, portals: true }) },
      { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
      { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
    ]);
    managerView.unmount();

    configureScenario('accountant', 'normal', { firmOpsModuleEnabled: false });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_FIRM_OPS_OFF },
      { section: 'Settings', icon: 'lucide-settings', items: expectedAccountantSettings() },
      { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_NO_CONFIG },
      { section: 'Activity', icon: 'lucide-clipboard-list', items: ACTIVITY_SECTION_ITEM },
      { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
    ]);
  });

  it('uses static routes and omits company-dependent items when there is no active company', () => {
    configureScenario('org_admin', 'normal', { noActiveCompany: true });
    const adminView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_STAFF_NO_COMPANY },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN },
      { section: 'Settings', icon: 'lucide-settings', items: SETTINGS_ADMIN_NO_COMPANY },
      { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_NO_CONFIG },
      { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: false, demo: false }) },
    ]);
    adminView.unmount();

    configureScenario('client', 'normal', { noActiveCompany: true });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_CLIENT_NO_COMPANY },
    ]);
  });

  it('hides Company package while keeping module links when staff entitlements are missing', () => {
    configureScenario('org_admin', 'demo', { missingStaffEntitlements: true });
    const adminView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN },
      {
        section: 'Settings',
        icon: 'lucide-settings',
        items: expectedAdminSettings({ superAdmin: false, demo: true, portals: true, hasStaffEntitlements: false }),
      },
      { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
      { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: false, demo: true }) },
    ]);
    adminView.unmount();

    configureScenario('accountant', 'normal', { missingStaffEntitlements: true });
    render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    expect(readSidebarSections()).toEqual([
      { section: 'Primary', icon: null, items: PRIMARY_STAFF_WITH_PORTALS },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_NON_ADMIN },
      { section: 'Settings', icon: 'lucide-settings', items: expectedAccountantSettings({ hasStaffEntitlements: false }) },
      { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_NO_CONFIG },
      { section: 'Activity', icon: 'lucide-clipboard-list', items: ACTIVITY_SECTION_ITEM },
      { section: 'Clients', icon: 'lucide-shield', items: CLIENTS_SECTION_ITEM },
    ]);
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
    expect(readSidebarSections()).toEqual([
      {
        section: 'Primary',
        icon: null,
        items: [
          { label: 'Home', href: '/app', icon: 'lucide-layout-dashboard' },
          { label: 'Client Inbox', href: '/app/client-inbox', icon: 'lucide-files' },
          { label: 'Employees', href: '/companies/7/employees', icon: 'lucide-users' },
          { label: 'Employee app', href: '/companies/7/employee-app/rollout', icon: 'lucide-smartphone' },
          { label: 'Employee app status', href: '/companies/7/employee-app/status', icon: 'lucide-clipboard-check' },
          { label: 'Contact Details', href: '/companies/7/employees/contact-details', icon: 'lucide-mail' },
          { label: 'Departments', href: '/departments', icon: 'lucide-building' },
          { label: 'Pay Periods', href: '/companies/7/pay-runs', icon: 'lucide-calendar-days' },
          { label: 'Checks & Payments', href: '/checks-payments', icon: 'lucide-wallet-cards' },
          { label: 'Reports', href: '/reports', icon: 'lucide-file-chart-column' },
          { label: 'Year-End Filing', href: '/year-end', icon: 'lucide-calendar-check' },
          { label: 'Employee Loans', href: '/employee-loans', icon: 'lucide-hand-coins' },
        ],
      },
      { section: 'Tools', icon: 'lucide-wrench', items: TOOLS_ADMIN },
      {
        section: 'Settings',
        icon: 'lucide-settings',
        items: [
          { label: 'Standing Changes', href: '/standing-changes', icon: 'lucide-list-plus' },
          { label: 'Time tracking account', href: '/app/aire-account-connection', icon: 'lucide-link2' },
          { label: 'Company package', href: '/companies/7/package', icon: 'lucide-package' },
          { label: 'Close-out checklist', href: '/companies/7/closeout-checklist', icon: 'lucide-list-checks' },
          { label: 'Employee app branding & help', href: '/companies/7/employee-app', icon: 'lucide-smartphone' },
          { label: 'Employee app switch', href: '/companies/7/employee-app/switch', icon: 'lucide-toggle-right' },
          { label: 'My Printer & Checks', href: '/check-settings', icon: 'lucide-printer' },
          { label: 'Payroll Fields', href: '/payroll-fields', icon: 'lucide-list-plus' },
          { label: 'Payroll Reminders', href: '/payroll-reminders', icon: 'lucide-bell' },
          { label: 'Time Tracking Sources', href: '/time-tracking-sources', icon: 'lucide-link2' },
        ],
      },
      { section: 'Client Portal', icon: 'lucide-file-spreadsheet', items: PORTAL_ADMIN_WITH_CONFIG },
      { section: 'Administration', icon: 'lucide-shield', items: expectedAdminItems({ superAdmin: false, demo: false }) },
    ]);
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
    const inboxLink = screen.getByRole('link', { name: 'Client Inbox, 5 waiting on staff' });
    expect(within(inboxLink).getByText('5')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Home' }).getAttribute('aria-label')).toBe('Home');
    staffView.unmount();

    configureScenario('org_admin', 'normal', { counts: { waiting_count: 142 } });
    const staffOverflowView = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const overflowInboxLink = screen.getByRole('link', { name: 'Client Inbox, 142 waiting on staff' });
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
    { path: '/settings/organization-package', expectedCurrent: ['Organization package'] },
    { path: '/settings/organization-package?tab=firm-defaults', expectedCurrent: ['Firm defaults'] },
    { path: '/settings/organization-package?tab=checklists', expectedCurrent: ['Firm checklists'] },
    { path: '/settings/organization-package?tab=switches', expectedCurrent: ['Organization package'] },
  ])('marks only the matching Organization Package ?tab= link as current for $path', ({ path, expectedCurrent }) => {
    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter initialEntries={[path]}>
        <Sidebar />
      </MemoryRouter>,
    );
    const tabEntries = ['Organization package', 'Firm defaults', 'Firm checklists'];
    const current = tabEntries.filter(
      (label) => screen.getByRole('link', { name: label }).getAttribute('aria-current') === 'page',
    );
    expect(current).toEqual(expectedCurrent);
  });

  it('preserves aria-labels, collapsed count badges, and hover/focus FloatingTooltips in collapsed mode', () => {
    configureScenario('org_admin', 'normal', { counts: { waiting_count: 7 } });
    render(
      <MemoryRouter>
        <Sidebar collapsed onToggleCollapse={vi.fn()} onOpenCommandPalette={vi.fn()} />
      </MemoryRouter>,
    );

    const inboxLink = screen.getByRole('link', { name: 'Client Inbox, 7 waiting on staff' });
    expect(within(inboxLink).queryByText('Client Inbox')).toBeNull();
    expect(within(inboxLink).getByText('7')).toBeTruthy();

    const payPeriodsLink = screen.getByRole('link', { name: 'Pay Periods' });
    expect(within(payPeriodsLink).queryByText('Pay Periods')).toBeNull();
    expect(screen.queryByText('Pay Periods')).toBeNull();

    fireEvent.mouseEnter(payPeriodsLink);
    expect(screen.getByText('Pay Periods')).toBeTruthy();
    fireEvent.mouseLeave(payPeriodsLink);
    expect(screen.queryByText('Pay Periods')).toBeNull();

    fireEvent.focus(inboxLink);
    expect(screen.getByText('Client Inbox')).toBeTruthy();
    fireEvent.blur(inboxLink);
    expect(screen.queryByText('Client Inbox')).toBeNull();

    const commandButton = screen.getByRole('button', { name: 'Open command menu' });
    fireEvent.mouseEnter(commandButton);
    expect(screen.getByText(`Command menu ${platformShortcut('K')}`)).toBeTruthy();
    fireEvent.mouseLeave(commandButton);
    expect(screen.queryByText(`Command menu ${platformShortcut('K')}`)).toBeNull();

    const expandButton = screen.getByRole('button', { name: 'Expand sidebar' });
    fireEvent.focus(expandButton);
    expect(screen.getByText(`Expand sidebar ${platformShortcut('B')}`)).toBeTruthy();
    fireEvent.blur(expandButton);
    expect(screen.queryByText(`Expand sidebar ${platformShortcut('B')}`)).toBeNull();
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
      .filter((button) => button.getAttribute('aria-label') !== 'Close command palette')
      .map((button) => button.querySelector('span.truncate')?.textContent?.trim() ?? '');
  }

  it('keeps Year-End Filing, Employee Loans, and Employee app settings in the first 12 empty-query results', () => {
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
    const dialog = screen.getByRole('dialog', { name: 'Command palette' });
    const titles = readCommandTitles(dialog);
    const firstTwelve = titles.slice(0, 12);

    expect(firstTwelve).toContain('Home');
    expect(firstTwelve).toContain('Employees');
    expect(firstTwelve).toContain('Pay Periods');
    expect(firstTwelve).toContain('Client Inbox');
    expect(firstTwelve).toContain('Reports');
    expect(firstTwelve).toContain('Year-End Filing');
    expect(firstTwelve).toContain('Employee Loans');
    expect(firstTwelve).toContain('Employee app branding & help');
    expect(firstTwelve).toContain('Employee app switch');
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
    const dialog = screen.getByRole('dialog', { name: 'Command palette' });
    const input = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');

    await user.type(input, 'client');
    const clientQueryTitles = readCommandTitles(dialog);
    expect(clientQueryTitles).toContain('Client Inbox');
    expect(clientQueryTitles).toContain('Client Management');
    const switchClientMatches = clientQueryTitles.filter((title) =>
      ['Demo Client', 'Harbor Bakery LLC', 'Pacific Cafe', 'Island Logistics', 'Coral Dental'].includes(title),
    );
    expect(switchClientMatches.length).toBeGreaterThanOrEqual(3);

    await user.clear(input);
    await user.type(input, 'employee');
    const employeeQueryTitles = readCommandTitles(dialog);
    expect(employeeQueryTitles).toContain('Employees');
    expect(employeeQueryTitles).toContain('Employee Loans');
    expect(employeeQueryTitles).toContain('Add Employee');
    const employeeSwitchClientMatches = employeeQueryTitles.filter((title) =>
      ['Demo Client', 'Harbor Bakery LLC', 'Pacific Cafe', 'Island Logistics', 'Coral Dental'].includes(title),
    );
    expect(employeeSwitchClientMatches.length).toBeGreaterThanOrEqual(3);

    await user.clear(input);
    await user.type(input, 'Harbor');
    expect(readCommandTitles(dialog)[0]).toBe('Harbor Bakery LLC');
  });

  it('restores client-portal keywords so "portal" finds Documents, "shared inbox" finds Contact details, and "run payroll" finds Pay periods', async () => {
    configureScenario('client', 'normal');
    const user = userEvent.setup();
    render(
      <MemoryRouter>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const dialog = screen.getByRole('dialog', { name: 'Command palette' });
    const input = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');

    await user.type(input, 'portal');
    expect(readCommandTitles(dialog)).toContain('Documents');

    await user.clear(input);
    await user.type(input, 'shared inbox');
    expect(readCommandTitles(dialog)).toContain('Contact details');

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

    const dialog = screen.getByRole('dialog', { name: 'Command palette' });
    const input = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');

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
    const employeeDialog = screen.getByRole('dialog', { name: 'Command palette' });
    const employeeInput = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');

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

describe('Behavior fix 3: Every visible sidebar entry is findable in ⌘K for each role', { timeout: 30_000 }, () => {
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

  it('keeps Release Notes visible for org admins even when client list loading fails (canViewClientManagement=false), and hides it without manage_release_notes', () => {
    configureScenario('org_admin', 'normal', { canViewClientManagement: false, noActiveCompany: true });
    const { unmount } = render(
      <MemoryRouter>
        <Sidebar />
      </MemoryRouter>,
    );
    const items = readSidebarSections().flatMap((section) => section.items);
    expect(items).toContainEqual({ label: 'Release Notes', href: '/settings/release-notes', icon: 'lucide-sparkles' });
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
  const TAX_PRACTICE_ITEM: RenderedSidebarItem = { label: 'Tax Practice', href: '/tax/clients', icon: 'lucide-landmark' };
  const TAX_SETUP_ITEM: RenderedSidebarItem = { label: 'Tax Practice setup', href: '/settings/tax-practice', icon: 'lucide-sliders-horizontal' };

  function taxSection(): RenderedSidebarSection | undefined {
    return readSidebarSections().find((section) => section.section === 'Tax Practice');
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
      expect(taxSection()).toEqual({ section: 'Tax Practice', icon: 'lucide-landmark', items: [...expected] });
    }
  });

  it.each([
    { role: 'super_admin', expected: [TAX_PRACTICE_ITEM, TAX_SETUP_ITEM] },
    { role: 'org_admin', expected: [TAX_PRACTICE_ITEM, TAX_SETUP_ITEM] },
    { role: 'manager', expected: [TAX_PRACTICE_ITEM] },
    { role: 'accountant', expected: [TAX_PRACTICE_ITEM] },
    { role: 'client', expected: null },
    { role: 'employee', expected: null },
  ] as const)('opens Tax Practice for granted staff once the workspace is on ($role)', ({ role, expected }) => {
    configureScenario(role, 'normal', { taxStaff: true, taxWorkspaceActive: true, taxPracticeModule: true });
    renderSidebar();
    if (expected === null) {
      expect(taxSection()).toBeUndefined();
    } else {
      expect(taxSection()).toEqual({ section: 'Tax Practice', icon: 'lucide-landmark', items: [...expected] });
    }
  });

  it('places the Tax Practice section after Client Portal and before Administration', () => {
    configureScenario('org_admin', 'normal', { taxStaff: true, taxWorkspaceActive: true, taxPracticeModule: true });
    renderSidebar();
    const order = readSidebarSections().map((section) => section.section);
    expect(order.indexOf('Tax Practice')).toBeGreaterThan(order.indexOf('Client Portal'));
    expect(order.indexOf('Tax Practice')).toBeLessThan(order.indexOf('Administration'));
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
    const dialog = screen.getByRole('dialog', { name: 'Command palette' });
    const input = screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...');

    await user.type(input, 'Tax Practice setup');
    await user.click(within(dialog).getByRole('button', { name: /^Tax Practice setup/ }));
    expect(screen.getByTestId('tax-cmd-location').textContent).toBe('/settings/tax-practice');

    await user.clear(input);
    await user.type(input, 'Tax Practice');
    await user.click(within(dialog).getByRole('button', { name: /^Tax Practice(?! setup)/ }));
    expect(screen.getByTestId('tax-cmd-location').textContent).toBe('/tax/clients');
    onView.unmount();

    configureScenario('org_admin', 'normal');
    render(
      <MemoryRouter initialEntries={['/app']}>
        <CommandPalette open onOpenChange={vi.fn()} />
      </MemoryRouter>,
    );
    const offDialog = screen.getByRole('dialog', { name: 'Command palette' });
    await user.type(screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...'), 'Tax Practice');
    expect(within(offDialog).queryByRole('button', { name: /^Tax Practice/ })).toBeNull();
  });
});

describe('Re-keying Log navigation parity', () => {
  const renderSidebar = () => render(<MemoryRouter initialEntries={['/app']}><Sidebar /></MemoryRouter>);

  it('shows Re-keying Log in Tools and ⌘K when available for payroll staff, and hides it when unavailable or for clients', async () => {
    configureScenario('org_admin', 'normal', { accountingHandoffAvailable: true });
    const sidebarView = renderSidebar();
    const tools = readSidebarSections().find((section) => section.section === 'Tools');
    expect(tools?.items).toContainEqual({
      label: 'Re-keying Log',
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
    const dialog = screen.getByRole('dialog', { name: 'Command palette' });
    await user.type(screen.getByPlaceholderText('Search sidebar pages, reports, actions, or clients...'), 'Re-keying Log');
    expect(within(dialog).getByRole('button', { name: /^Re-keying Log/ })).toBeTruthy();
    cmdView.unmount();

    configureScenario('org_admin', 'normal', { accountingHandoffAvailable: false });
    const offView = renderSidebar();
    expect(screen.queryByRole('link', { name: 'Re-keying Log' })).toBeNull();
    offView.unmount();

    configureScenario('client', 'normal', { accountingHandoffAvailable: true });
    renderSidebar();
    expect(screen.queryByRole('link', { name: 'Re-keying Log' })).toBeNull();
  });
});
