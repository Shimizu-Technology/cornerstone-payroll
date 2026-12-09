// Single source of truth for app navigation (desktop sidebar, ⌘K command palette,
// and phone header scope). Add new pages here — never directly in Sidebar.tsx or
// CommandPalette.tsx.
import {
  Activity,
  ArchiveRestore,
  Bell,
  Building,
  Building2,
  CalendarCheck,
  CalendarDays,
  CalendarRange,
  ClipboardCheck,
  ClipboardList,
  Clock3,
  FileBarChart2,
  FileSpreadsheet,
  FileWarning,
  Files,
  FolderOpen,
  HandCoins,
  History,
  Landmark,
  LayoutDashboard,
  Link2,
  ListChecks,
  ListPlus,
  Mail,
  MailCheck,
  MapPin,
  MessagesSquare,
  Package,
  PieChart,
  Printer,
  ReceiptText,
  Route,
  ScanLine,
  Settings,
  Shield,
  ShieldCheck,
  SlidersHorizontal,
  Smartphone,
  Sparkles,
  Timer,
  ToggleRight,
  UserCog,
  Users,
  UsersRound,
  WalletCards,
  Wrench,
  type LucideIcon,
} from 'lucide-react';
import type { StaffAuthEntitlements } from '@/services/platform-entitlements';
import { canViewReleaseNotes } from '@/hooks/useReleaseNotesUnread';
import {
  FIRM_CHECKLISTS_TAB,
  FIRM_DEFAULTS_TAB,
  ORGANIZATION_PACKAGE_PATH,
  accountingHandoffPath,
  companyCloseoutChecklistPath,
  companyOperatingProfilePath,
  companyPackagePath,
  employeeAppRolloutPath,
  employeeAppSettingsPath,
  employeeAppStatusPath,
  employeeAppSwitchPath,
  employeeContactDetailsPath,
  employeesPath,
  organizationPackagePath,
  payRunsPath,
  payrollGoLivePath,
} from '@/lib/routes';

export type NavigationScope = 'client' | 'firm' | 'personal' | 'platform' | 'tax';

export type NavigationGroupId =
  | 'primary'
  | 'tools'
  | 'settings'
  | 'client_portal'
  | 'tax_practice'
  | 'activity'
  | 'administration'
  | 'account';

export interface NavigationGroup {
  id: NavigationGroupId;
  /** Heading shown in the sidebar section divider; omitted for the top primary section. */
  label?: string | ((ctx: NavigationContext) => string);
  /** Group badge shown in the ⌘K command palette. */
  commandLabel: string;
  /** Icon rendered in the sidebar section divider. */
  icon?: LucideIcon;
  /** Where the group renders in the sidebar: main `<nav>` (default) or the footer account menu. */
  placement?: 'sidebar' | 'account_menu';
}

export interface NavigationCompany {
  id: number;
  active?: boolean;
  demo?: boolean;
  organization_id?: number;
  historical_payroll_enabled?: boolean;
  firm_ops_enabled?: boolean;
  practice_portal?: boolean;
  form_941x_workspace_available?: boolean;
  client_managed_employee_lifecycle?: boolean;
  has_open_employee_verifications?: boolean;
}

export interface NavigationUser {
  role?: string;
  organization_id?: number;
  client_access_level?: 'manager' | 'viewer' | null;
  /** An active Tax staff grant (never in a support view). */
  tax_staff?: boolean;
  /** Tax access and the organization's Tax Practice workspace is on. */
  tax_workspace_active?: boolean;
  /** Organization modules in the plan, for example org.tax_practice. */
  organization_modules?: string[];
}

export interface NavigationCounts {
  unread_count?: number;
  waiting_count?: number;
}

export interface NavigationContext {
  user: NavigationUser | null | undefined;
  isAdmin: boolean;
  isSuperAdmin: boolean;
  isAccountant: boolean;
  isClient: boolean;
  hasCapability: (capability: string) => boolean;
  canManageClientConfiguration: boolean;
  canManageClientAdministration: boolean;
  canViewClientManagement: boolean;
  activeCompany: NavigationCompany | null | undefined;
  activeCompanyId: number | null;
  activeOrganizationId: number | null;
  companies: readonly NavigationCompany[];
  verificationCompany: Pick<NavigationCompany, 'id'> | null;
  staffEntitlements: StaffAuthEntitlements | null;
  permitsCompanyModule: (moduleKey: string, companyId: number | null | undefined) => boolean;
  permitsOrganizationModule: (moduleKey: string, organizationId: number | null | undefined) => boolean;
  w2cCorrectionsAvailable: boolean;
  accountingHandoffAvailable: boolean;
  counts?: NavigationCounts | null;
}

export interface NavigationEntry {
  id: string;
  label: string;
  /** Optional ⌘K display label when it differs from the sidebar label. */
  commandLabel?: string;
  /** Short second line in the sidebar that tells two similar names apart. */
  hint?: string;
  description: string;
  group: NavigationGroupId;
  scope: NavigationScope;
  href: (ctx: NavigationContext) => string;
  visible: (ctx: NavigationContext) => boolean;
  icon: LucideIcon;
  keywords: string[];
  count?: (ctx: NavigationContext) => number | undefined;
  /** For entries that open one tab of a page (?tab=): whether the page's current tab is this entry's. */
  matchesTab?: (tab: string | null) => boolean;
  /** Whether child paths under this entry's path inherit its scope in the phone header. */
  matchPrefix?: boolean;
}

export const NAVIGATION_GROUPS: readonly NavigationGroup[] = [
  { id: 'primary', commandLabel: 'Sidebar' },
  { id: 'tools', label: 'Tools', commandLabel: 'Tools', icon: Wrench },
  { id: 'settings', label: 'Settings', commandLabel: 'Settings', icon: Settings },
  { id: 'client_portal', label: 'Client Portal', commandLabel: 'Client Portal', icon: FileSpreadsheet },
  { id: 'tax_practice', label: 'Tax Practice', commandLabel: 'Tax Practice', icon: Landmark },
  { id: 'activity', label: 'Activity', commandLabel: 'Administration', icon: ClipboardList },
  {
    id: 'administration',
    label: (ctx) => (ctx.isAdmin ? 'Administration' : 'Clients'),
    commandLabel: 'Administration',
    icon: Shield,
  },
  { id: 'account', commandLabel: 'Account', placement: 'account_menu' },
];

export const NAVIGATION_GROUP_ORDER: readonly NavigationGroupId[] = NAVIGATION_GROUPS.map((group) => group.id);

const permitsPortals = (ctx: NavigationContext) =>
  ctx.permitsCompanyModule('company.portals_and_hr', ctx.activeCompanyId);

const permitsTimekeeping = (ctx: NavigationContext) =>
  ctx.permitsCompanyModule('company.timekeeping', ctx.activeCompanyId);

const permitsFirmOps = (ctx: NavigationContext) =>
  ctx.permitsOrganizationModule('org.firm_ops', ctx.activeOrganizationId);

const TAX_PRACTICE_MODULE = 'org.tax_practice';
/** Mirrors TaxStaffAccess::GrantService::INELIGIBLE_USER_ROLES on the backend. */
const TAX_INELIGIBLE_ROLES = new Set(['client', 'employee', 'portal_employee', 'time_supervisor']);

const isDemoCompanyStaff = (ctx: NavigationContext) =>
  Boolean(ctx.activeCompanyId) && ctx.activeCompany?.demo === true && !ctx.isClient;

export const NAVIGATION_ENTRIES: readonly NavigationEntry[] = [
  // ── Primary ──────────────────────────────────────────────────────────
  {
    id: 'home',
    label: 'Home',
    description: 'Open the main workspace overview.',
    group: 'primary',
    scope: 'client',
    href: () => '/app',
    visible: (ctx) => !ctx.isClient,
    icon: LayoutDashboard,
    keywords: ['home', 'overview', 'app', 'dashboard'],
  },
  {
    id: 'portal-dashboard',
    label: 'Dashboard',
    description: 'Open the main workspace overview.',
    group: 'primary',
    scope: 'client',
    href: () => '/app',
    visible: (ctx) => ctx.isClient,
    icon: LayoutDashboard,
    keywords: ['home', 'overview', 'app', 'dashboard'],
  },
  {
    id: 'client-inbox',
    label: 'Client Inbox',
    description: 'Portal work across your accessible clients.',
    group: 'primary',
    scope: 'firm',
    href: () => '/app/client-inbox',
    visible: (ctx) => !ctx.isClient,
    icon: Files,
    keywords: ['inbox', 'client inbox', 'waiting', 'messages', 'portal'],
    count: (ctx) => ctx.counts?.waiting_count,
  },
  {
    id: 'agency-notices',
    label: 'Agency Notices',
    description: 'Track employer payroll agency notices across authorized clients.',
    group: 'primary',
    scope: 'firm',
    href: () => '/app/agency-notices',
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('payroll_operations'),
    icon: FileWarning,
    keywords: ['agency notices', 'notices', 'irs', 'drt', 'compliance'],
  },
  {
    id: 'form-941x',
    label: 'Form 941-X',
    description: 'Prepare Form 941-X corrected quarterly tax filings.',
    group: 'primary',
    scope: 'client',
    href: () => '/app/form-941x',
    visible: (ctx) =>
      !ctx.isClient &&
      ctx.hasCapability('payroll_operations') &&
      ctx.activeCompany?.form_941x_workspace_available === true,
    icon: ReceiptText,
    keywords: ['form 941-x', '941x', '941-x', 'corrected filings', 'amended'],
  },
  {
    id: 'portal-payroll-files',
    label: 'Pay period files',
    description: 'Upload and track payroll files for each pay period.',
    group: 'primary',
    scope: 'client',
    href: () => '/payroll-files',
    visible: (ctx) => ctx.isClient,
    icon: FileSpreadsheet,
    keywords: ['pay period files', 'payroll files', 'submissions', 'uploads'],
  },
  {
    id: 'portal-messages',
    label: 'Messages',
    description: 'Message your payroll team and share files.',
    group: 'primary',
    scope: 'client',
    href: () => '/messages',
    visible: (ctx) => ctx.isClient,
    icon: MessagesSquare,
    keywords: ['messages', 'chat', 'conversations', 'payroll team'],
    count: (ctx) => ctx.counts?.unread_count,
  },
  {
    id: 'employees',
    label: 'Employees',
    description: 'Manage employee profiles, rates, and payroll setup.',
    group: 'primary',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeesPath(ctx.activeCompanyId) : '/employees'),
    visible: () => true,
    icon: Users,
    keywords: ['workers', 'staff', 'employee list'],
  },
  {
    id: 'employee-app-rollout',
    label: 'Employee app',
    description: 'Invite employees and track employee app rollout.',
    group: 'primary',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeAppRolloutPath(ctx.activeCompanyId) : '/employee-app/rollout'),
    visible: (ctx) => Boolean(ctx.activeCompanyId) && permitsPortals(ctx),
    icon: Smartphone,
    keywords: ['employee app', 'employee app rollout', 'rollout', 'invites', 'portal'],
  },
  {
    id: 'employee-app-status',
    label: 'Employee app status',
    description: 'Check employee app sign-in and activation status.',
    group: 'primary',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeAppStatusPath(ctx.activeCompanyId) : '/employee-app/status'),
    visible: (ctx) => Boolean(ctx.activeCompanyId) && permitsPortals(ctx),
    icon: ClipboardCheck,
    keywords: ['employee app', 'employee app status', 'status', 'activation'],
  },
  {
    id: 'contact-details',
    label: 'Contact Details',
    description: 'Update employee emails, mobile numbers, and mailing addresses in one place.',
    group: 'primary',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeContactDetailsPath(ctx.activeCompanyId) : '/contact-details'),
    visible: (ctx) => !ctx.isClient,
    icon: Mail,
    keywords: ['email', 'phone', 'mobile', 'address', 'contacts', 'shared inbox'],
  },
  {
    id: 'portal-contact-details',
    label: 'Contact details',
    description: 'Update employee emails, mobile numbers, and mailing addresses in one place.',
    group: 'primary',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeContactDetailsPath(ctx.activeCompanyId) : '/contact-details'),
    visible: (ctx) => ctx.isClient,
    icon: Mail,
    keywords: ['email', 'phone', 'mobile', 'address', 'contacts', 'shared inbox'],
  },
  {
    id: 'departments',
    label: 'Departments',
    description: 'Manage department lists for payroll grouping.',
    group: 'primary',
    scope: 'client',
    href: () => '/departments',
    visible: () => true,
    icon: Building,
    keywords: ['teams', 'groups'],
  },
  {
    id: 'pay-periods',
    label: 'Pay Periods',
    description: 'Review, calculate, approve, and commit payroll runs.',
    group: 'primary',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? payRunsPath(ctx.activeCompanyId) : '/pay-periods'),
    visible: (ctx) => !ctx.isClient,
    icon: CalendarDays,
    keywords: ['payroll', 'run payroll', 'periods', 'pay runs'],
  },
  {
    id: 'portal-pay-periods',
    label: 'Pay periods',
    description: 'Review payroll runs and pay period summaries.',
    group: 'primary',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? payRunsPath(ctx.activeCompanyId) : '/pay-periods'),
    visible: (ctx) => ctx.isClient,
    icon: CalendarDays,
    keywords: ['payroll', 'run payroll', 'periods', 'pay runs'],
  },
  {
    id: 'checks-payments',
    label: 'Checks & Payments',
    description: 'Manage standalone checks, tax deposits, and payment records.',
    group: 'primary',
    scope: 'client',
    href: () => '/checks-payments',
    visible: (ctx) => !ctx.isClient,
    icon: WalletCards,
    keywords: ['checks', 'payments', 'deposits'],
  },
  {
    id: 'reports',
    label: 'Reports',
    description: 'Open the reports center.',
    group: 'primary',
    scope: 'client',
    href: () => '/reports',
    visible: () => true,
    icon: FileBarChart2,
    keywords: ['reports', 'exports', 'reports center'],
  },
  {
    id: 'year-end',
    label: 'Year-End Filing',
    description: 'Prepare W-2GU and 1099 year-end filings across clients.',
    group: 'primary',
    scope: 'firm',
    href: () => '/year-end',
    visible: (ctx) => !ctx.isClient,
    icon: CalendarCheck,
    keywords: ['year-end', 'year end', 'w-2', 'w2', '1099', 'filing'],
  },
  {
    id: 'w2c-corrections',
    label: 'W-2c Corrections',
    description: 'Prepare W-2c and W-3c corrections for this client.',
    group: 'primary',
    scope: 'client',
    href: () => '/app/w2c-corrections',
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('payroll_operations') && ctx.w2cCorrectionsAvailable,
    icon: ReceiptText,
    keywords: ['w-2c', 'w2c', 'w-3c', 'corrections', 'amended'],
  },
  {
    id: 'employee-loans',
    label: 'Employee Loans',
    description: 'Manage employee installment loan balances and payments.',
    group: 'primary',
    scope: 'client',
    href: () => '/employee-loans',
    visible: (ctx) => !ctx.isClient,
    icon: HandCoins,
    keywords: ['loans', 'deductions'],
  },
  {
    id: 'portal-documents',
    label: 'Documents',
    description: 'View and upload payroll documents.',
    group: 'primary',
    scope: 'client',
    href: () => '/documents',
    visible: (ctx) => ctx.isClient,
    icon: FolderOpen,
    keywords: ['client documents', 'documents', 'uploads', 'portal', 'client portal'],
  },
  {
    id: 'portal-change-requests',
    label: 'Change requests',
    description: 'Submit and track payroll change requests.',
    group: 'primary',
    scope: 'client',
    href: () => '/change-requests',
    visible: (ctx) => ctx.isClient,
    icon: ClipboardCheck,
    keywords: ['change requests', 'updates', 'requests'],
  },
  {
    id: 'portal-team-access',
    label: 'Team Access',
    description: 'Manage who on your team can access the client portal.',
    group: 'primary',
    scope: 'client',
    href: () => '/team-access',
    visible: (ctx) =>
      ctx.isClient &&
      ctx.user?.client_access_level === 'manager' &&
      ctx.activeCompany?.firm_ops_enabled === true &&
      !ctx.activeCompany?.practice_portal,
    icon: UserCog,
    keywords: ['team access', 'users', 'invites', 'permissions'],
  },
  {
    id: 'portal-support-access',
    label: 'Support access',
    description: 'Review support view sessions and access logs.',
    group: 'primary',
    scope: 'client',
    href: () => '/support-access',
    visible: (ctx) => ctx.isClient,
    icon: ShieldCheck,
    keywords: ['support access', 'view as', 'audit', 'logs'],
  },

  // ── Tools ────────────────────────────────────────────────────────────
  {
    id: 'data-migration',
    label: 'Data Migration',
    description: 'Import, reconcile, and lock source payroll records.',
    group: 'tools',
    scope: 'client',
    href: () => '/historical-payroll',
    visible: (ctx) => !ctx.isClient && ctx.activeCompany?.historical_payroll_enabled === true,
    icon: ArchiveRestore,
    keywords: ['quickbooks', 'historical payroll', 'migration', 'import'],
  },
  {
    id: 'payroll-go-live',
    label: 'Payroll Go-live',
    description: 'Transfer reviewed setup, reconcile parallel runs, and approve launch.',
    group: 'tools',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? payrollGoLivePath(ctx.activeCompanyId) : '/payroll-go-live'),
    visible: (ctx) => !ctx.isClient && ctx.activeCompany?.historical_payroll_enabled === true,
    icon: Route,
    keywords: ['quickbooks', 'parallel payroll', 'cutover', 'migration', 'go-live'],
  },
  {
    id: 'timecard-ocr',
    label: 'Timecard OCR',
    description: 'Import and review scanned timecards.',
    group: 'tools',
    scope: 'client',
    href: () => '/tools/timecard-ocr',
    visible: (ctx) => !ctx.isClient,
    icon: ScanLine,
    keywords: ['timecards', 'ocr', 'scan'],
  },
  {
    id: 'transmittals',
    label: 'Transmittal Builder',
    description: 'Build pay-period or standalone transmittals with preserved versions.',
    group: 'tools',
    scope: 'client',
    href: () => '/tools/transmittals',
    visible: (ctx) => !ctx.isClient && permitsFirmOps(ctx),
    icon: ClipboardCheck,
    keywords: ['transmittal', 'documents'],
  },
  {
    id: 'finance-overview',
    label: 'Finance Overview',
    description: 'Invoices owed to you and expenses you owe, together in one financial book.',
    group: 'tools',
    scope: 'firm',
    href: () => '/tools/finance',
    visible: (ctx) => !ctx.isClient && ctx.isAdmin && permitsFirmOps(ctx),
    icon: LayoutDashboard,
    keywords: ['finance', 'books', 'overview', 'accounting', 'receivables', 'payables'],
    matchPrefix: true,
  },
  {
    id: 'client-profitability',
    label: 'Client Profitability',
    description: 'Compare revenue, costs, and margins across clients.',
    group: 'tools',
    scope: 'firm',
    href: () => '/reports/client-profitability',
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('view_client_profitability') && permitsFirmOps(ctx),
    icon: PieChart,
    keywords: ['profitability', 'margin', 'revenue', 'clients', 'reports'],
  },
  {
    id: 'accounting-handoff',
    label: 'Re-keying Log',
    description: 'Track accounting re-keying time and errors across clients.',
    group: 'tools',
    scope: 'firm',
    href: () => accountingHandoffPath(),
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('payroll_operations') && ctx.accountingHandoffAvailable,
    icon: Timer,
    keywords: ['re-keying', 'rekeying', 'accounting handoff', 'quickbooks', 'measurement', 'log', 'reports'],
  },
  {
    id: 'invoice-center',
    label: 'Invoice Center',
    description: 'Create, import, and track customer invoices and receivables.',
    group: 'tools',
    scope: 'firm',
    href: () => '/tools/invoices',
    visible: (ctx) => !ctx.isClient && ctx.isAdmin && permitsFirmOps(ctx),
    icon: ReceiptText,
    keywords: ['invoice', 'billing', 'receivables', 'payments'],
    matchPrefix: true,
  },
  {
    id: 'bills-purchases',
    label: 'Bills & Purchases',
    description: 'See what you owe, what you paid, and original vendor documents.',
    group: 'tools',
    scope: 'firm',
    href: () => '/tools/expenses',
    visible: (ctx) => !ctx.isClient && ctx.isAdmin && permitsFirmOps(ctx),
    icon: WalletCards,
    keywords: ['bills', 'purchases', 'expenses', 'vendors', 'payables'],
    matchPrefix: true,
  },

  // ── Settings ─────────────────────────────────────────────────────────
  {
    id: 'sign-in-as',
    label: 'Sign in as',
    description: 'View the client portal as a client user without signing out.',
    group: 'settings',
    scope: 'client',
    href: () => '/app/sign-in-as',
    visible: (ctx) => Boolean(ctx.activeCompanyId) && ctx.hasCapability('start_view_as'),
    icon: ShieldCheck,
    keywords: ['view as', 'sign in as', 'impersonate', 'client portal', 'preview client', 'portal'],
  },
  {
    id: 'standing-changes',
    label: 'Standing Changes',
    description: 'Manage recurring standing payroll changes for this client.',
    group: 'settings',
    scope: 'client',
    href: () => '/standing-changes',
    visible: (ctx) => ctx.canManageClientConfiguration,
    icon: ListPlus,
    keywords: ['standing changes', 'recurring', 'changes'],
  },
  {
    id: 'aire-account-connection',
    label: 'Time tracking account',
    description: 'Connect your personal time tracking account for this client.',
    group: 'settings',
    scope: 'client',
    href: () => '/app/aire-account-connection',
    visible: (ctx) => ctx.hasCapability('manage_own_aire_account_link'),
    icon: Link2,
    keywords: ['aire', 'time tracking', 'account', 'connection'],
  },
  {
    id: 'operating-profile',
    label: 'How this client runs',
    description: 'Configure operating profile, modules, and client behavior.',
    group: 'settings',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? companyOperatingProfilePath(ctx.activeCompanyId) : '/operating-profile'),
    visible: (ctx) => Boolean(ctx.activeCompanyId) && ctx.hasCapability('payroll_operations'),
    icon: SlidersHorizontal,
    keywords: ['operating profile', 'how this client runs', 'modules', 'switches'],
  },
  {
    id: 'company-package',
    label: 'Company package',
    description: 'See the plan, add-ons, who pays, and whether the plan is enforced.',
    group: 'settings',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? companyPackagePath(ctx.activeCompanyId) : '/company-package'),
    visible: (ctx) => Boolean(ctx.activeCompanyId) && !ctx.isClient && Boolean(ctx.staffEntitlements),
    icon: Package,
    keywords: ['plan', 'package', 'add-ons', 'modules', 'tier', 'entitlements'],
  },
  {
    id: 'company-closeout-checklist',
    label: 'Close-out checklist',
    description: 'This client’s pay-run close-out items: firm items, its changes to them, and its own.',
    group: 'settings',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? companyCloseoutChecklistPath(ctx.activeCompanyId) : '/closeout-checklist'),
    visible: (ctx) => Boolean(ctx.activeCompanyId) && !ctx.isClient && ctx.canManageClientConfiguration,
    icon: ListChecks,
    keywords: ['close-out checklist', 'closeout', 'checklist', 'custom checklist', 'checklist overrides', 'fulfillment', 'eftps', 'remittance'],
  },
  {
    id: 'pay-schedule-settings',
    label: 'Pay Schedule',
    description: 'Confirm pay schedule and the legal overtime workweek.',
    group: 'settings',
    scope: 'client',
    href: () => '/pay-schedule-settings',
    visible: (ctx) => Boolean(ctx.activeCompanyId) && ctx.hasCapability('payroll_operations'),
    icon: CalendarDays,
    keywords: ['pay schedule', 'workweek', 'frequency', 'pay date'],
  },
  {
    id: 'employee-app-settings',
    label: 'Employee app branding & help',
    description: 'Customize employee app branding, logo, and help contacts.',
    group: 'settings',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeAppSettingsPath(ctx.activeCompanyId) : '/employee-app'),
    visible: (ctx) =>
      permitsPortals(ctx) &&
      Boolean(ctx.activeCompanyId) &&
      (ctx.isClient ? ctx.user?.client_access_level !== 'viewer' : ctx.canManageClientAdministration),
    icon: Smartphone,
    keywords: ['employee app', 'branding', 'help', 'logo', 'portal'],
  },
  {
    id: 'employee-app-switch',
    label: 'Employee app switch',
    description: 'Turn employee app features on or off for this client.',
    group: 'settings',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeAppSwitchPath(ctx.activeCompanyId) : '/employee-app/switch'),
    visible: (ctx) =>
      permitsPortals(ctx) &&
      Boolean(ctx.activeCompanyId) &&
      ctx.hasCapability('manage_employee_app_switch'),
    icon: ToggleRight,
    keywords: ['employee app', 'switch', 'toggle', 'features'],
  },
  {
    id: 'timekeeping-assignments',
    label: 'Schedules & work choices',
    hint: 'Sites and work categories for hourly staff',
    description: 'Manage employee work schedules and timekeeping assignments.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-assignments` : '/timekeeping-assignments',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientAdministration,
    icon: CalendarDays,
    keywords: ['timekeeping', 'schedules', 'assignments', 'work choices'],
  },
  {
    id: 'timekeeping-practice-choices',
    label: 'Client & task choices',
    hint: 'The practice’s clients, categories and tasks',
    description: 'Manage shared practice clients, categories, and tasks for staff time.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-practice-choices`
        : '/timekeeping-practice-choices',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientAdministration,
    icon: ListPlus,
    keywords: ['timekeeping', 'practice', 'clients', 'categories', 'tasks', 'choices'],
  },
  {
    id: 'timekeeping-staff-time-history',
    label: 'Tax time history',
    hint: 'Imported Tax staff time and what didn’t reconcile',
    description: 'Import and reconcile historical Cornerstone Tax staff time.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-staff-time-history`
        : '/timekeeping-staff-time-history',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientAdministration,
    icon: History,
    keywords: ['timekeeping', 'tax', 'history', 'import', 'reconcile', 'staff time'],
  },
  {
    id: 'timekeeping-kiosks',
    label: 'Site kiosks',
    description: 'Set up and manage on-site timekeeping kiosks.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-kiosks` : '/timekeeping-kiosks',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientAdministration,
    icon: Smartphone,
    keywords: ['timekeeping', 'kiosks', 'clock', 'tablet'],
  },
  {
    id: 'timekeeping-review',
    label: 'Shift review & corrections',
    description: 'Review punches, shifts, and timekeeping corrections.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-review` : '/timekeeping-review',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientConfiguration,
    icon: ClipboardCheck,
    keywords: ['timekeeping', 'shift review', 'corrections', 'punches'],
  },
  {
    id: 'timekeeping-schedule',
    label: 'Weekly schedule',
    description: 'Plan and publish weekly employee shifts and schedule presets.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-schedule` : '/timekeeping-schedule',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientAdministration,
    icon: CalendarRange,
    keywords: ['timekeeping', 'weekly schedule', 'shifts', 'presets', 'roster'],
  },
  {
    id: 'timekeeping-team',
    label: "Who's working & team activity",
    description: 'See who is currently clocked in and monitor recent team activity.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-team` : '/timekeeping-team',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientConfiguration,
    icon: UsersRound,
    keywords: ['timekeeping', 'team', 'whos working', 'attendance', 'activity'],
  },
  {
    id: 'timekeeping-work-details',
    label: 'Work details & Unassigned',
    hint: 'Required client, category and task',
    description: 'Review staff work lines, day logs, and unassigned client work details.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-work-details`
        : '/timekeeping-work-details',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientConfiguration,
    icon: ListChecks,
    keywords: ['timekeeping', 'work details', 'unassigned', 'day logs', 'split work'],
  },
  {
    id: 'timekeeping-hours-report',
    label: 'Staff hours & exports',
    hint: 'Period hours, flags and saved exports',
    description: 'Review staff hours, data-quality flags, and saved hours report exports.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-hours-report`
        : '/timekeeping-hours-report',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientConfiguration,
    icon: Clock3,
    keywords: ['timekeeping', 'hours report', 'staff hours', 'exports', 'data quality'],
  },
  {
    id: 'timekeeping-roles-access',
    label: 'Roles & access',
    description: 'Manage timekeeping supervisor roles and access.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-roles-access` : '/timekeeping-roles-access',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientConfiguration,
    icon: ShieldCheck,
    keywords: ['timekeeping', 'roles', 'access', 'supervisors'],
  },
  {
    id: 'timekeeping-location-rules',
    label: 'Site location rules',
    description: 'Configure site location rules and geofence pins for phone clock-ins.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-location-rules`
        : '/timekeeping-location-rules',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientConfiguration,
    icon: MapPin,
    keywords: ['timekeeping', 'location', 'location rules', 'site location rules', 'geofence', 'pins', 'phone'],
  },
  {
    id: 'timekeeping-workforce-exports',
    label: 'Hours exports',
    description: 'Export approved timekeeping hours for payroll.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-workforce-exports`
        : '/timekeeping-workforce-exports',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientConfiguration,
    icon: FileSpreadsheet,
    keywords: ['timekeeping', 'hours', 'exports', 'workforce'],
  },
  {
    id: 'timekeeping-activity-history',
    label: 'Timekeeping activity',
    description: 'Review timekeeping audit and activity history.',
    group: 'settings',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-activity-history`
        : '/timekeeping-activity-history',
    visible: (ctx) => permitsTimekeeping(ctx) && isDemoCompanyStaff(ctx) && ctx.canManageClientConfiguration,
    icon: ClipboardList,
    keywords: ['timekeeping', 'activity', 'history', 'audit'],
  },
  {
    id: 'check-settings',
    label: 'My Printer & Checks',
    description: 'Choose your printer profile and calibrate check alignment.',
    group: 'settings',
    scope: 'client',
    href: () => '/check-settings',
    visible: (ctx) => ctx.hasCapability('use_printer_profiles'),
    icon: Printer,
    keywords: ['printer', 'checks', 'layout', 'calibration'],
  },
  {
    id: 'payroll-fields',
    label: 'Payroll Fields',
    description: 'Manage reusable client-wide additions, deductions, and employer contributions.',
    group: 'settings',
    scope: 'client',
    href: () => '/payroll-fields',
    visible: (ctx) => ctx.hasCapability('manage_payroll_fields'),
    icon: ListPlus,
    keywords: ['payroll fields', 'deductions', 'additions', 'employer contributions', '401k', 'rent', 'benefits'],
  },
  {
    id: 'payroll-reminders',
    label: 'Payroll Reminders',
    description: 'Configure payroll reminder recipients and timing.',
    group: 'settings',
    scope: 'client',
    href: () => '/payroll-reminders',
    visible: (ctx) => ctx.canManageClientConfiguration,
    icon: Bell,
    keywords: ['reminders', 'notifications', 'email'],
  },
  {
    id: 'time-tracking-sources',
    label: 'Time Tracking Sources',
    description: 'Configure external time tracking import sources.',
    group: 'settings',
    scope: 'client',
    href: () => '/time-tracking-sources',
    visible: (ctx) => ctx.isAdmin,
    icon: Link2,
    keywords: ['time tracking', 'integrations', 'sources'],
  },
  {
    id: 'aire-history-approval',
    label: 'Review AIRE history',
    description: 'Review and approve imported AIRE time tracking history.',
    group: 'settings',
    scope: 'client',
    href: () => '/app/aire-history-approval',
    visible: (ctx) => (ctx.isAdmin || ctx.isAccountant) && ctx.hasCapability('payroll_operations'),
    icon: Link2,
    keywords: ['aire', 'history', 'approval', 'time tracking'],
  },

  // ── Client Portal (staff admin) ──────────────────────────────────────
  {
    id: 'payroll-submissions',
    label: 'Pay Period Files',
    description: 'Review pay period files submitted by the client.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/settings/payroll-submissions',
    visible: (ctx) => !ctx.isClient,
    icon: FileSpreadsheet,
    keywords: ['pay period files', 'submissions', 'uploads', 'portal'],
  },
  {
    id: 'client-messages-admin',
    label: 'Client Messages',
    description: 'Conversations and file requests with the selected client.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/settings/client-messages',
    visible: (ctx) => !ctx.isClient,
    icon: MessagesSquare,
    keywords: ['messages', 'portal', 'file request', 'missing file'],
  },
  {
    id: 'client-documents-admin',
    label: 'Client Documents',
    description: 'Review documents uploaded through the client portal.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/settings/client-documents',
    visible: (ctx) => !ctx.isClient,
    icon: Files,
    keywords: ['documents', 'portal', 'uploads'],
  },
  {
    id: 'client-change-requests',
    label: 'Change Requests',
    description: 'Review and approve payroll changes requested by client managers and employees.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/settings/client-change-requests',
    visible: (ctx) => !ctx.isClient && ctx.canManageClientConfiguration,
    icon: ClipboardCheck,
    keywords: ['change requests', 'approvals', 'portal'],
  },
  {
    id: 'employee-verifications',
    label: 'To verify',
    description: 'Verify client-managed employee updates and lifecycle changes.',
    group: 'client_portal',
    scope: 'client',
    href: (ctx) =>
      ctx.verificationCompany ? `/companies/${ctx.verificationCompany.id}/verifications` : '/verifications',
    visible: (ctx) => !ctx.isClient && Boolean(ctx.verificationCompany) && ctx.hasCapability('payroll_operations'),
    icon: ClipboardCheck,
    keywords: ['to verify', 'verifications', 'queue', 'employees'],
  },

  // ── Tax Practice ─────────────────────────────────────────────────────
  // Tax Practice opens only for someone with Tax access while the workspace is
  // on; setup shows only to an organization or platform admin whose plan
  // includes it. A live firm with the workspace off sees nothing new.
  {
    id: 'tax-practice',
    label: 'Tax Practice',
    description: 'Open the Tax Practice workspace: tax clients, returns, and daily work.',
    group: 'tax_practice',
    scope: 'tax',
    href: () => '/tax/clients',
    visible: (ctx) =>
      !ctx.isClient &&
      !TAX_INELIGIBLE_ROLES.has(ctx.user?.role ?? '') &&
      ctx.user?.tax_staff === true &&
      ctx.user.tax_workspace_active === true,
    icon: Landmark,
    keywords: ['tax practice', 'tax clients', 'tax returns', 'tax workspace', 'preparer'],
  },
  {
    id: 'tax-practice-setup',
    label: 'Tax Practice setup',
    description: 'Turn on the Tax Practice workspace and choose who has Tax access.',
    group: 'tax_practice',
    scope: 'platform',
    href: () => '/settings/tax-practice',
    visible: (ctx) =>
      !ctx.isClient &&
      (ctx.user?.role === 'org_admin' || ctx.isSuperAdmin) &&
      ctx.user?.organization_modules?.includes(TAX_PRACTICE_MODULE) === true,
    icon: SlidersHorizontal,
    keywords: ['tax practice setup', 'tax practice settings', 'tax access', 'tax staff', 'tax workspace'],
  },

  // ── Activity (accountant) ────────────────────────────────────────────
  {
    id: 'accountant-audit-logs',
    label: 'Activity History',
    description: 'Review activity for the selected client.',
    group: 'activity',
    scope: 'client',
    href: () => '/settings/audit-logs',
    visible: (ctx) => ctx.isAccountant,
    icon: ClipboardList,
    keywords: ['audit', 'logs', 'history', 'activity'],
  },

  // ── Administration ───────────────────────────────────────────────────
  {
    id: 'organizations',
    label: 'Organizations',
    description: 'Manage organization-level settings and accounts.',
    group: 'administration',
    scope: 'platform',
    href: () => '/settings/organizations',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isSuperAdmin,
    icon: Building2,
    keywords: ['orgs', 'platform', 'organizations'],
  },
  {
    id: 'live-activity',
    label: 'Live Activity',
    description: 'See who is online, work in progress, and whether it is safe to deploy.',
    group: 'administration',
    scope: 'firm',
    href: () => '/settings/activity',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin,
    icon: Activity,
    keywords: ['online', 'presence', 'deploy', 'safe', 'activity', 'jobs', 'analytics'],
  },
  {
    id: 'clients',
    label: 'Client Management',
    description: 'Manage company/client records.',
    group: 'administration',
    scope: 'firm',
    href: () => '/settings/clients',
    visible: (ctx) => ctx.canViewClientManagement,
    icon: Building2,
    keywords: ['clients', 'companies', 'client management'],
  },
  {
    id: 'organization-package',
    label: 'Organization package',
    description: 'Firm modules, client and staff limits, managed companies, and organization switches.',
    group: 'administration',
    scope: 'firm',
    href: () => ORGANIZATION_PACKAGE_PATH,
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin && ctx.hasCapability('manage_organization_modules'),
    icon: Package,
    keywords: ['organization', 'firm', 'package', 'limits', 'seats', 'seasonal', 'switches', 'firm operations', 'tax practice', 'firm defaults'],
    matchesTab: (tab) => tab !== FIRM_DEFAULTS_TAB && tab !== FIRM_CHECKLISTS_TAB,
  },
  {
    id: 'firm-configuration-defaults',
    label: 'Firm defaults',
    description: 'Tip, overtime and portal defaults every inheriting client follows, with Guam effective dates.',
    group: 'administration',
    scope: 'firm',
    href: () => organizationPackagePath(FIRM_DEFAULTS_TAB),
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin && ctx.hasCapability('manage_organization_modules'),
    icon: SlidersHorizontal,
    keywords: ['firm configuration defaults', 'organization defaults', 'tips default', 'overtime', 'workweek alignment', 'former employee access', 'sensitive documents'],
    matchesTab: (tab) => tab === FIRM_DEFAULTS_TAB,
  },
  {
    id: 'firm-closeout-checklists',
    label: 'Firm checklists',
    commandLabel: 'Firm close-out checklists',
    description: 'Core close-out steps and the firm’s custom checklist items for every committed pay run.',
    group: 'administration',
    scope: 'firm',
    href: () => organizationPackagePath(FIRM_CHECKLISTS_TAB),
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin && ctx.hasCapability('manage_organization_modules'),
    icon: ListChecks,
    keywords: ['close-out checklists', 'closeout checklist', 'checklist defaults', 'fulfillment steps', 'firm checklist', 'firm checklists', 'eftps'],
    matchesTab: (tab) => tab === FIRM_CHECKLISTS_TAB,
  },
  {
    id: 'tax-config',
    label: 'Tax Configuration',
    description: 'Review tax tables and payroll tax configuration.',
    group: 'administration',
    scope: 'tax',
    href: () => '/settings/tax-config',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin,
    icon: SlidersHorizontal,
    keywords: ['tax config', 'rates', 'tax configuration'],
  },
  {
    id: 'users',
    label: 'User Management',
    description: 'Invite and manage staff and client users.',
    group: 'administration',
    scope: 'firm',
    href: () => '/settings/users',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin,
    icon: UserCog,
    keywords: ['users', 'permissions', 'invites'],
  },
  {
    id: 'demo-access',
    label: 'Demo access',
    description: 'Choose who can sign in to a demo company and get its emails.',
    group: 'administration',
    scope: 'firm',
    href: () => '/settings/demo-access',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin && ctx.companies.some((company) => company.demo),
    icon: MailCheck,
    keywords: ['demo', 'allow list', 'approved emails', 'invites'],
  },
  {
    id: 'release-notes-admin',
    label: 'Release Notes',
    description: "Draft, approve, and publish What's new updates for firm staff and client portal users.",
    group: 'administration',
    scope: 'firm',
    href: () => '/settings/release-notes',
    visible: (ctx) => ctx.isAdmin && ctx.hasCapability('manage_release_notes'),
    icon: Sparkles,
    keywords: ["what's new", 'whats new', 'release notes', 'changelog', 'drafts', 'approve', 'publish', 'updates'],
  },
  {
    id: 'admin-audit-logs',
    label: 'Activity History',
    description: 'Review organization activity and security events.',
    group: 'administration',
    scope: 'firm',
    href: () => '/settings/audit-logs',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin,
    icon: ClipboardList,
    keywords: ['audit', 'logs', 'history', 'activity'],
  },

  // ── Account (sidebar account menu + ⌘K) ──────────────────────────────
  {
    id: 'account-security',
    label: 'Account & security',
    description: 'Manage your sign-in methods, MFA, and security settings.',
    group: 'account',
    scope: 'personal',
    href: () => '/app/account-security',
    visible: () => true,
    icon: ShieldCheck,
    keywords: ['account', 'security', 'mfa', 'password', 'two-factor', '2fa', 'profile'],
  },
  {
    id: 'whats-new',
    label: "What's new",
    description: 'See recent product updates, why they changed, and where to find them.',
    group: 'account',
    scope: 'personal',
    href: () => '/app/whats-new',
    visible: (ctx) => canViewReleaseNotes(ctx.user?.role),
    icon: Sparkles,
    keywords: ["what's new", 'whats new', 'release notes', 'changelog', 'updates', 'account'],
  },
  {
    id: 'notifications',
    label: 'Notifications',
    description: 'Configure your personal email and in-app notification preferences.',
    group: 'account',
    scope: 'personal',
    href: () => '/app/notifications',
    visible: (ctx) => ctx.user?.role !== 'employee',
    icon: Bell,
    keywords: ['notifications', 'alerts', 'email preferences', 'account'],
  },
];

export interface BuildNavigationContextInput {
  user?: NavigationUser | null;
  isAdmin?: boolean;
  isSuperAdmin?: boolean;
  isAccountant?: boolean;
  isClient?: boolean;
  hasCapability: (capability: string) => boolean;
  canManageClientConfiguration: boolean;
  canManageClientAdministration: boolean;
  canViewClientManagement?: boolean;
  activeCompany?: NavigationCompany | null;
  activeCompanyId?: number | null;
  activeOrganizationId?: number | null;
  companies?: readonly NavigationCompany[];
  staffEntitlements: StaffAuthEntitlements | null;
  permitsCompanyModule: (moduleKey: string, companyId: number | null | undefined) => boolean;
  permitsOrganizationModule: (moduleKey: string, organizationId: number | null | undefined) => boolean;
  w2cCorrectionsAvailable: boolean;
  accountingHandoffAvailable?: boolean;
  counts?: NavigationCounts | null;
}

function isAdminRole(role?: string): boolean {
  return role === 'admin' || role === 'org_admin' || role === 'super_admin';
}

function queueAvailable(company: NavigationCompany | null | undefined): boolean {
  return Boolean(company?.active && (company.client_managed_employee_lifecycle || company.has_open_employee_verifications));
}

export function buildNavigationContext(input: BuildNavigationContextInput): NavigationContext {
  const role = input.user?.role;
  const isSuperAdmin = role !== undefined ? role === 'super_admin' : Boolean(input.isSuperAdmin);
  const isAdmin = role !== undefined ? isAdminRole(role) : Boolean(input.isAdmin);
  const isClient = role !== undefined ? role === 'client' : Boolean(input.isClient);
  const isAccountant = input.isAccountant !== undefined ? input.isAccountant : role === 'accountant';
  const activeCompanyId = input.activeCompanyId !== undefined ? input.activeCompanyId : (input.activeCompany?.id ?? null);
  const activeOrganizationId = input.activeOrganizationId ?? null;
  const companies = input.companies ?? [];
  const organizationId = activeOrganizationId ?? input.user?.organization_id;
  const verificationCompany = queueAvailable(input.activeCompany)
    ? input.activeCompany ?? null
    : companies.find((company) => company.organization_id === organizationId && queueAvailable(company)) ?? null;

  return {
    user: input.user,
    isAdmin,
    isSuperAdmin,
    isAccountant,
    isClient,
    hasCapability: input.hasCapability,
    canManageClientConfiguration: input.canManageClientConfiguration,
    canManageClientAdministration: input.canManageClientAdministration,
    canViewClientManagement: input.canViewClientManagement ?? isAdmin,
    activeCompany: input.activeCompany,
    activeCompanyId,
    activeOrganizationId,
    companies,
    verificationCompany,
    staffEntitlements: input.staffEntitlements,
    permitsCompanyModule: input.permitsCompanyModule,
    permitsOrganizationModule: input.permitsOrganizationModule,
    w2cCorrectionsAvailable: input.w2cCorrectionsAvailable,
    accountingHandoffAvailable: input.accountingHandoffAvailable ?? false,
    counts: input.counts,
  };
}

export interface VisibleNavigationGroup {
  group: NavigationGroup;
  label?: string;
  entries: NavigationEntry[];
}

export function getVisibleNavigationGroups(
  ctx: NavigationContext,
  options: { includeAccountMenu?: boolean } = {},
): VisibleNavigationGroup[] {
  return NAVIGATION_GROUPS.flatMap((group) => {
    if (group.placement === 'account_menu' && !options.includeAccountMenu) return [];
    const entries = NAVIGATION_ENTRIES.filter((entry) => entry.group === group.id && entry.visible(ctx));
    if (entries.length === 0) return [];
    const label = typeof group.label === 'function' ? group.label(ctx) : group.label;
    return [{ group, label, entries }];
  });
}

export function getVisibleNavigationEntries(
  ctx: NavigationContext,
  options?: { includeAccountMenu?: boolean },
): NavigationEntry[] {
  return getVisibleNavigationGroups(ctx, options).flatMap(({ entries }) => entries);
}

const normalizePath = (path: string): string => {
  const withoutQuery = path.split('?')[0] ?? path;
  const trimmed = withoutQuery.length > 1 ? withoutQuery.replace(/\/+$/, '') : withoutQuery;
  return trimmed.toLowerCase();
};

const normalizeCompanySegment = (path: string): string =>
  path.replace(/^\/companies\/\d+(?=\/|$)/, '/companies/1');

const PROBE_BASE_CONTEXT: Omit<NavigationContext, 'activeCompanyId' | 'verificationCompany'> = {
  user: null,
  isAdmin: false,
  isSuperAdmin: false,
  isAccountant: false,
  isClient: false,
  hasCapability: () => false,
  canManageClientConfiguration: false,
  canManageClientAdministration: false,
  canViewClientManagement: false,
  activeCompany: null,
  activeOrganizationId: null,
  companies: [],
  staffEntitlements: null,
  permitsCompanyModule: () => true,
  permitsOrganizationModule: () => true,
  w2cCorrectionsAvailable: false,
  accountingHandoffAvailable: false,
};

const PROBE_STATIC_CTX: NavigationContext = {
  ...PROBE_BASE_CONTEXT,
  activeCompanyId: null,
  verificationCompany: null,
};

const PROBE_COMPANY_CTX: NavigationContext = {
  ...PROBE_BASE_CONTEXT,
  activeCompanyId: 1,
  verificationCompany: { id: 1 },
};

/**
 * Resolves the scope ('client' | 'firm' | 'personal' | 'platform' | 'tax') for a URL
 * using NAVIGATION_ENTRIES, or returns null when no entry matches so callers can fall
 * back to existing behavior.
 */
export function resolveNavigationScope(
  pathname: string,
  search: string,
  options: { isAdmin: boolean },
): NavigationScope | null {
  const normalized = normalizePath(pathname);

  if (normalized === '/settings/audit-logs') {
    const hasCompanyFilter = Boolean(Number(new URLSearchParams(search).get('company_id')));
    return options.isAdmin && !hasCompanyFilter ? 'firm' : 'client';
  }

  const normalizedCompanyPath = normalizeCompanySegment(normalized);

  for (const entry of NAVIGATION_ENTRIES) {
    const staticPath = normalizePath(entry.href(PROBE_STATIC_CTX));
    const companyPath = normalizePath(entry.href(PROBE_COMPANY_CTX));

    if (
      normalized === staticPath ||
      normalized === companyPath ||
      normalizedCompanyPath === companyPath
    ) {
      return entry.scope;
    }

    if (
      entry.matchPrefix &&
      (normalized.startsWith(`${staticPath}/`) || normalizedCompanyPath.startsWith(`${companyPath}/`))
    ) {
      return entry.scope;
    }
  }

  return null;
}
