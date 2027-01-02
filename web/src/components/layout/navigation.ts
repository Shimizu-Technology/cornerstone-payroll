// Single source of truth for app navigation (desktop sidebar, ⌘K command palette,
// and phone header scope). Add new pages here — never directly in Sidebar.tsx or
// CommandPalette.tsx.
//
// The sidebar reads top to bottom by scope: work across all clients, then the
// client switcher and the selected client's groups inside a "Working on" frame,
// then the firm's own setup and finances. Put a page in the group whose scope it
// acts on, keep optional pages at the bottom of their group, and keep old names
// and everyday words in `keywords` so ⌘K still finds them.
import {
  Activity,
  AppWindow,
  PhoneCall,
  Globe,
  ArchiveRestore,
  BadgeCheck,
  Bell,
  BellRing,
  BookOpenCheck,
  BookOpenText,
  Boxes,
  Building,
  Building2,
  CalendarCheck,
  CalendarCheck2,
  CalendarSync,
  CalendarClock,
  CalendarDays,
  AlarmClockCheck,
  CalendarOff,
  CalendarPlus,
  CalendarRange,
  ChartLine,
  ClipboardCheck,
  ClipboardList,
  Contact,
  ContactRound,
  ClipboardPen,
  Clock,
  Clock3,
  DatabaseBackup,
  Eye,
  FileBarChart2,
  FileClock,
  FileDown,
  FileInput,
  FileText,
  FilePenLine,
  FileSpreadsheet,
  FileStack,
  ListOrdered,
  Tags,
  FileWarning,
  FileUp,
  Fingerprint,
  FolderClock,
  FolderOpen,
  HandCoins,
  History,
  IdCard,
  Inbox,
  KeyRound,
  Landmark,
  LayoutDashboard,
  ListChecks,
  ListPlus,
  ListTodo,
  ListTree,
  Mail,
  MailOpen,
  LockKeyhole,
  MailCheck,
  MapPin,
  Megaphone,
  MessagesSquare,
  Network,
  Package,
  Palette,
  Percent,
  PieChart,
  PiggyBank,
  Plug,
  Printer,
  Receipt,
  ReceiptText,
  Repeat,
  Rocket,
  ScanLine,
  ScrollText,
  Send,
  SendHorizontal,
  Settings2,
  Settings,
  ShieldAlert,
  ShieldCheck,
  ShoppingBag,
  SlidersHorizontal,
  Smartphone,
  Sparkles,
  Sun,
  Tablet,
  Timer,
  ToggleRight,
  UserCheck,
  UserCog,
  Users,
  UsersRound,
  WalletCards,
  FileCheck2,
  type LucideIcon,
  UserPlus,
  UserRoundPlus,
} from 'lucide-react';
import type { StaffAuthEntitlements } from '@/services/platform-entitlements';
import type { TaxPracticeContext } from '@/services/tax-practice';
import {
  TAX_AUDIT_LOG_PATH, TAX_CLIENTS_PATH, TAX_DAILY_TASKS_PATH, TAX_HOME_PATH, TAX_IMPORT_PATH, TAX_OPERATIONS_PATH,
  TAX_LETTERS_PATH, TAX_RETURNS_PATH, TAX_SERVICE_TYPES_PATH, TAX_SETTINGS_PATH, TAX_STAGES_PATH, TAX_TRANSMITTALS_PATH,
} from '@/lib/tax-practice';
import { TAX_INTAKE_PATH } from '@/components/tax/intake/intakeCopy';
import type { CompanyListItem } from '@/services/api';
import type { ClientCapability } from '@/hooks/useSelectedCompanyCapability';
import { coworkerAccessBlock } from '@/lib/coworker-access';
import { hasPortalSubmittableAdapter } from '@/lib/importSources';
import { canViewReleaseNotes } from '@/hooks/useReleaseNotesUnread';
import {
  FIRM_CHECKLISTS_TAB,
  FIRM_CLIENT_CONTACT_TAB,
  FIRM_DEFAULTS_TAB,
  FIRM_WEBSITE_PATH,
  ORGANIZATION_PACKAGE_PATH,
  accountingHandoffPath,
  companyCloseoutChecklistPath,
  companyOperatingProfilePath,
  companyPackagePath,
  companyWebsitePath,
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
  | 'all_clients'
  | 'payroll'
  | 'client_portal'
  | 'people'
  | 'time'
  | 'client_setup'
  | 'firm'
  | 'firm_finances'
  | 'tax'
  | 'tax_more'
  | 'tax_practice'
  | 'platform'
  | 'account';

/** Where a group renders: above the client switcher, inside the selected client's frame, or below it. */
export type NavigationSection = 'all_clients' | 'client' | 'firm' | 'tax';

export interface NavigationGroup {
  id: NavigationGroupId;
  /** Heading shown in the sidebar. */
  label?: string | ((ctx: NavigationContext) => string);
  /** Where the group renders in the sidebar: main `<nav>` (default) or the footer account menu. */
  placement?: 'sidebar' | 'account_menu';
  section?: NavigationSection;
  /**
   * Starts folded for staff, with a chevron and item count; the open/closed choice is
   * remembered per user. Only setup and firm groups fold — never daily work.
   */
  foldable?: boolean;
}

export interface NavigationCompany extends Partial<Pick<CompanyListItem, 'portal_payroll_files_enabled' | 'payroll_intake_adapters' | 'payroll_intake_source_types'>> {
  id: number;
  active?: boolean;
  demo?: boolean;
  organization_id?: number;
  historical_payroll_enabled?: boolean;
  firm_ops_enabled?: boolean;
  accounting_entries_available?: boolean;
  /** Whether this company's employee app is switched on and open today. */
  employee_portal_enabled?: boolean;
  /** Staff only: the phone clock has been on for this client at some point. */
  timekeeping_used?: boolean;
  /** Staff only: the phone clock is switched on for this client right now. */
  phone_clock_on?: boolean;
  /** Staff only: this person was given time-lock rights for this client. False for organization admins, who need no grant. */
  can_lock_time?: boolean;
  /** Staff only: cutoff notices are on, which opens leave and pay stub requests for a real client. */
  cutoff_controls_on?: boolean;
  /** Staff only: clock rules, hours alerts and review batches are on for a real client (timekeeping.clock_rules). */
  clock_rules_on?: boolean;
  /** Staff only: the Workforce history workspace is open for this client (ExternalWorkforceHistory::Gate). */
  external_workforce_history_enabled?: boolean;
  /** Staff only: this client is its organization's practice company, the only one with practice choices and Tax time history. */
  timekeeping_practice_company?: boolean;
  manage_client_timekeeping?: boolean;
  /** Staff only: this client has an active AIRE connection. */
  aire_source_active?: boolean;
  practice_portal?: boolean;
  /** Read for "Give a coworker access" (coworkerAccessBlock): hidden during support, as a convenience. */
  client_view_only?: boolean;
  test_workspace_read_only?: boolean;
  test_workspace_expired?: boolean;
  test_workspace_archived_at?: string | null;
  test_workspace_sealed_at?: string | null;
  test_workspace_purpose?: CompanyListItem['test_workspace_purpose'];
  test_workspace?: boolean;
  payroll_environment?: string;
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
  /** Strictly in the company's plan (undefined while unknown): modules that ship dark stay hidden until then. */
  entitlesCompanyModule: (moduleKey: string, companyId: number | null | undefined) => boolean | undefined;
  w2cCorrectionsAvailable: boolean;
  accountingHandoffAvailable: boolean;
  /** At least one eligible live payroll client has the withheld-money (remittance) queue turned on for this staff member. */
  remittanceQueueAvailable: boolean;
  /** A Sign in as or View As session (useSupportSession): pages that only send for the client stay out. */
  supportSession?: boolean;
  counts?: NavigationCounts | null;
  taxContext?: TaxPracticeContext | null;
}

export interface NavigationEntry {
  id: string;
  label: string;
  /** Optional ⌘K display label when it differs from the sidebar label. */
  commandLabel?: string;
  /** Short second line in the sidebar that tells two similar names apart. */
  hint?: string;
  /** The name this page had before the Dec 2026 menu cleanup; ⌘K still finds it and says so. */
  formerLabel?: string;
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
  matchesSearch?: (params: URLSearchParams) => boolean;
  /** The phone header's line above the page name, when the scope's own words ("Just you") would be unclear. */
  phoneScopeLabel?: string;
  /** The page also changes this client's records for people with this grant, so their phone header names the client. */
  phoneClientCapability?: ClientCapability;
  /** Whether child paths under this entry's path inherit its scope in the phone header. */
  matchPrefix?: boolean;
  /** Found in ⌘K only; the sidebar reaches it through another entry's page. */
  searchOnly?: boolean;
  /** Other URLs that open this same page, so the phone header names it there too. */
  alsoAt?: string[];
  /**
   * The id of the entry whose page this link opens. The phone header names that page by
   * the other entry, so a firm-wide shortcut never relabels a client's page.
   */
  shortcutTo?: string;
}

/** Only the firm makes logins; a client manager asks for one (view-only people can't). */
function canAskForCoworkerAccess(ctx: NavigationContext): boolean {
  return ctx.isClient && ctx.user?.client_access_level === 'manager'
    && coworkerAccessBlock(ctx.activeCompany, {
      isClientViewer: false, supportSession: Boolean(ctx.supportSession), portalMessagesAllowed: permitsPortals(ctx),
    }) === null;
}

export const NAVIGATION_GROUPS: readonly NavigationGroup[] = [
  { id: 'tax', label: 'Tax', section: 'tax' },
  { id: 'tax_more', label: 'More', section: 'tax', foldable: true },
  { id: 'all_clients', label: 'All clients', section: 'all_clients' },
  { id: 'payroll', label: 'Payroll', section: 'client' },
  {
    id: 'client_portal',
    label: (ctx) => (ctx.isClient ? 'Files & messages' : 'Client portal'),
    section: 'client',
  },
  { id: 'people', label: 'People', section: 'client' },
  { id: 'time', label: (ctx) => ctx.isClient ? 'Time' : 'Time & shifts', section: 'client' },
  {
    id: 'client_setup',
    label: (ctx) => (ctx.isClient ? 'Settings' : "This client's setup"),
    section: 'client',
    foldable: true,
  },
  { id: 'firm', label: 'Your firm (all clients)', section: 'firm', foldable: true },
  { id: 'firm_finances', label: 'Firm finances (all clients)', section: 'firm', foldable: true },
  { id: 'tax_practice', label: 'Tax Practice', section: 'firm' },
  { id: 'platform', label: 'Platform', section: 'firm', foldable: true },
  { id: 'account', placement: 'account_menu' },
];

export const NAVIGATION_GROUP_ORDER: readonly NavigationGroupId[] = NAVIGATION_GROUPS.map((group) => group.id);

const permitsPortals = (ctx: NavigationContext) =>
  ctx.permitsCompanyModule('company.portals_and_hr', ctx.activeCompanyId);

const permitsTimekeeping = (ctx: NavigationContext) =>
  ctx.permitsCompanyModule('company.timekeeping', ctx.activeCompanyId);

const permitsFirmOps = (ctx: NavigationContext) =>
  ctx.permitsOrganizationModule('org.firm_ops', ctx.activeOrganizationId);

const TAX_PRACTICE_MODULE = 'org.tax_practice';
/** Mirrors the Website admin controllers: org.website for organization and platform admins, company.website for company admins. */
const WEBSITE_COMPANY_STAFF_ROLES = new Set(['super_admin', 'org_admin', 'admin']);
/** Mirrors TaxStaffAccess::GrantService::INELIGIBLE_USER_ROLES on the backend. */
const TAX_INELIGIBLE_ROLES = new Set(['client', 'employee', 'portal_employee', 'time_supervisor', 'website_editor']);

export function canUseTaxNavigation(
  ctx: Pick<NavigationContext, 'isClient' | 'isSuperAdmin' | 'supportSession' | 'activeOrganizationId' | 'user' | 'taxContext'>,
): boolean {
  if (ctx.isClient || ctx.supportSession || TAX_INELIGIBLE_ROLES.has(ctx.user?.role ?? '')) return false;
  if (ctx.taxContext !== undefined) return ctx.taxContext !== null;

  // /auth/me describes the home firm. A different firm needs its own confirmed Tax context.
  if (ctx.isSuperAdmin && ctx.activeOrganizationId != null && ctx.activeOrganizationId !== ctx.user?.organization_id) return false;
  return ctx.user?.tax_staff === true && ctx.user.tax_workspace_active === true;
}

const canAdministerTax = (ctx: NavigationContext) => canUseTaxNavigation(ctx) && ctx.taxContext?.tax_role === 'admin';

const isDemoCompanyStaff = (ctx: NavigationContext) =>
  Boolean(ctx.activeCompanyId) && ctx.activeCompany?.demo === true && !ctx.isClient;

/**
 * Staff at a company that has the Phase 3 worker pages (leave and pay stub requests): every demo,
 * and a real client only once cutoff notices are on. Mirrors Timekeeping::RealCompanyRollout, so a
 * real client with only the phone clock on sees neither.
 */
const hasPhase3TimePages = (ctx: NavigationContext): boolean =>
  isDemoCompanyStaff(ctx) ||
  (Boolean(ctx.activeCompanyId) &&
    !ctx.isClient &&
    ctx.activeCompany?.active === true &&
    ctx.activeCompany?.cutoff_controls_on === true);

/**
 * The timekeeping pages, for a client whose phone clock has been on (its history stays
 * reviewable after it's turned off). A demo client with no hint still sees them; a real
 * client needs the server's hint, so the pages stay hidden until Phone clock is turned on.
 */
export const companyUsesTimekeeping = (company: NavigationContext['activeCompany']): boolean =>
  company?.demo === true ? company.timekeeping_used !== false : company?.timekeeping_used === true;

/** What people type when hours are locked and they need to change one. */
export const LOCKED_HOURS_WORDS: readonly string[] = ['hours', 'time', 'unlock hours', 'locked hours', 'reopen hours', 'open locked hours'];

export const usesTimekeeping = (ctx: NavigationContext) =>
  permitsTimekeeping(ctx) && Boolean(ctx.activeCompanyId) && !ctx.isClient && companyUsesTimekeeping(ctx.activeCompany);

/**
 * Client & task choices and Tax time history answer only the organization's practice company, so an
 * ordinary real client never sees them. A demo client keeps them (demo fixtures stand in for the practice).
 */
const usesPracticeTime = (ctx: NavigationContext) =>
  usesTimekeeping(ctx) &&
  (ctx.activeCompany?.demo === true || ctx.activeCompany?.timekeeping_practice_company === true);

const managesClientTime = (ctx: NavigationContext) =>
  ctx.isClient && ctx.user?.client_access_level === 'manager' &&
  ctx.activeCompany?.id === ctx.activeCompanyId && ctx.activeCompany?.manage_client_timekeeping === true;

const clientTimeLabels: Record<string, string> = {
  'timekeeping-assignments': 'Assignments',
  'timekeeping-schedule': 'Schedule',
  'timekeeping-team': "Who's working",
  'timekeeping-workforce-exports': 'Hours report',
  'timekeeping-activity-history': 'Activity history',
};

/** Mirrors Company#practice_copy?: a test workspace that isn't a demo company. */
const isPracticeCopy = (ctx: NavigationContext) =>
  (ctx.activeCompany?.test_workspace ?? ctx.activeCompany?.payroll_environment === 'migration_rehearsal') &&
  ctx.activeCompany?.demo !== true;

/** Policies and licenses open from How this client runs, which hides them on practice copies. */
const showsHrComplianceLinks = (ctx: NavigationContext) =>
  !ctx.isClient &&
  Boolean(ctx.activeCompanyId) &&
  ctx.hasCapability('payroll_operations') &&
  permitsPortals(ctx) &&
  !isPracticeCopy(ctx);

/** Client portal users only see Employee app nav links while the company's Employee app is switched on. */
const showsEmployeeAppNav = (ctx: NavigationContext): boolean =>
  Boolean(ctx.activeCompanyId) &&
  permitsPortals(ctx) &&
  (!ctx.isClient || (ctx.activeCompany?.id === ctx.activeCompanyId && ctx.activeCompany?.employee_portal_enabled === true));

export const NAVIGATION_ENTRIES: readonly NavigationEntry[] = [
  // ── All clients (firm-wide work, above the client switcher) ──────────
  {
    id: 'client-inbox',
    label: 'Inbox',
    formerLabel: 'Client Inbox',
    description: 'Everything waiting on you across all clients: hours sent in, messages, and HR tasks.',
    group: 'all_clients',
    scope: 'firm',
    href: () => '/app/client-inbox',
    visible: (ctx) => !ctx.isClient,
    icon: Inbox,
    keywords: ['inbox', 'client inbox', 'waiting', 'messages', 'portal'],
    count: (ctx) => ctx.counts?.waiting_count,
  },
  {
    id: 'remittance-queue',
    label: 'Withheld money',
    description: 'Money taken out of paychecks that still has to be paid to someone, across all clients.',
    group: 'all_clients',
    scope: 'firm',
    href: () => '/app/remittance-queue',
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('payroll_operations') && ctx.remittanceQueueAvailable,
    icon: PiggyBank,
    keywords: ['withheld money', 'remittance', 'remittance queue', '401k', 'child support', 'garnishment', 'insurance', 'liabilities'],
  },
  {
    id: 'agency-notices',
    label: 'Tax agency letters',
    formerLabel: 'Agency notices',
    description: 'Letters from the IRS, Social Security and DRT across your clients, and what still needs an answer.',
    group: 'all_clients',
    scope: 'firm',
    href: () => '/app/agency-notices',
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('payroll_operations'),
    icon: FileWarning,
    keywords: ['agency notices', 'notices', 'irs', 'drt', 'ssa', 'letter', '941', 'compliance'],
  },
  {
    id: 'year-end',
    label: 'Year-end filing',
    formerLabel: 'Year-End Filing',
    description: 'Prepare W-2GU and 1099 year-end filings across clients.',
    group: 'all_clients',
    scope: 'firm',
    href: () => '/year-end',
    visible: (ctx) => !ctx.isClient,
    icon: CalendarCheck,
    keywords: ['year-end', 'year end', 'w-2', 'w2', 'w-2gu', 'w-3', '1099', 'filing'],
  },
  {
    // When the selected client has no queue, the link opens another client's, so it
    // sits with the firm-wide work instead of inside the selected client's frame.
    id: 'employee-verifications-other-client',
    shortcutTo: 'employee-verifications',
    label: 'Updates to verify',
    formerLabel: 'To verify',
    description: 'Changes clients made themselves that Cornerstone should double-check. Opens a client that has open work.',
    group: 'all_clients',
    scope: 'firm',
    href: (ctx) =>
      ctx.verificationCompany ? `/companies/${ctx.verificationCompany.id}/verifications` : '/verifications',
    visible: (ctx) =>
      !ctx.isClient &&
      ctx.hasCapability('payroll_operations') &&
      Boolean(ctx.verificationCompany) &&
      ctx.verificationCompany?.id !== ctx.activeCompanyId,
    icon: BadgeCheck,
    keywords: ['to verify', 'verifications', 'queue', 'employees'],
  },

  // ── Payroll (selected client) ────────────────────────────────────────
  {
    id: 'home',
    label: 'Client overview',
    formerLabel: 'Home',
    description: "This client's current pay period, headcount, and year-to-date totals.",
    group: 'payroll',
    scope: 'client',
    href: () => '/app',
    visible: (ctx) => !ctx.isClient,
    icon: LayoutDashboard,
    keywords: ['home', 'overview', 'app', 'dashboard', 'client overview'],
  },
  {
    id: 'portal-dashboard',
    label: 'Dashboard',
    description: 'Open the main workspace overview.',
    group: 'payroll',
    scope: 'client',
    href: () => '/app',
    visible: (ctx) => ctx.isClient,
    icon: LayoutDashboard,
    keywords: ['home', 'overview', 'app', 'dashboard'],
  },
  {
    id: 'pay-periods',
    label: 'Pay periods',
    formerLabel: 'Pay Periods',
    description: 'Review, calculate, approve, and commit payroll runs.',
    group: 'payroll',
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
    group: 'payroll',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? payRunsPath(ctx.activeCompanyId) : '/pay-periods'),
    visible: (ctx) => ctx.isClient,
    icon: CalendarDays,
    keywords: ['payroll', 'run payroll', 'periods', 'pay runs'],
  },
  {
    id: 'checks-payments',
    label: 'Payments & check register',
    formerLabel: 'Checks & payments',
    description: 'Tax payments, other checks and payment records, and the register of every check written. Paychecks are printed from each payday\'s Paychecks tab.',
    group: 'payroll',
    scope: 'client',
    href: () => '/checks-payments',
    // The sidebar matches this entry exactly (Saved payees has its own); its other child pages stay under it.
    alsoAt: ['/checks-payments/catch-up'],
    visible: (ctx) => !ctx.isClient,
    icon: WalletCards,
    keywords: ['checks', 'payments', 'checks & payments', 'check register', 'register', 'deposits', 'direct deposit', 'lost check'],
  },
  {
    id: 'saved-payees',
    label: 'Saved payees & templates',
    hint: 'Payees and payment templates',
    description: 'Names you pay often and templates for payments you make every month, quarter or year.',
    group: 'payroll',
    scope: 'client',
    href: () => '/checks-payments/saved-payees',
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('payroll_operations'),
    icon: Contact,
    keywords: ['payees', 'saved payees', 'payable to', 'templates', 'payment templates', 'grt', 'memo'],
  },
  {
    id: 'check-settings',
    label: 'Check printing setup',
    hint: 'Printer, alignment, test print',
    formerLabel: 'My printer & checks',
    description: 'Choose your printer, line up checks with your paper, and print a test page.',
    group: 'payroll',
    scope: 'personal',
    // The printer choice is personal; the page also shows the client's check controls.
    phoneScopeLabel: 'Your printer',
    phoneClientCapability: 'manage_client_check_settings',
    href: () => '/check-settings',
    visible: (ctx) => ctx.hasCapability('use_printer_profiles'),
    icon: Printer,
    keywords: ['printer', 'checks', 'check settings', 'my printer & checks', 'printer profile', 'alignment', 'test print', 'offset', 'layout', 'calibration'],
  },
  {
    id: 'reports',
    label: 'Reports',
    description: 'Open the reports center.',
    group: 'payroll',
    scope: 'client',
    href: () => '/reports',
    visible: () => true,
    icon: FileBarChart2,
    keywords: ['reports', 'exports', 'reports center', 'register'],
  },
  {
    id: 'accounting-entries',
    label: 'Accounting entries',
    description: 'Check and sign the accounting entry for a payday.',
    group: 'payroll',
    scope: 'client',
    href: () => '/accounting-entries',
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('payroll_operations') &&
      ctx.activeCompany?.id === ctx.activeCompanyId && ctx.activeCompany?.accounting_entries_available === true,
    icon: BookOpenCheck,
    keywords: ['accounting', 'books', 'journal', 'debit', 'credit', 'payday', 'sign'],
  },
  {
    id: 'transmittals',
    label: 'Payroll summaries for clients',
    formerLabel: 'Payroll transmittals',
    description: 'Build the summary package sent to the client after each payroll, with saved versions.',
    group: 'payroll',
    scope: 'client',
    href: () => '/tools/transmittals',
    visible: (ctx) => !ctx.isClient && permitsFirmOps(ctx),
    icon: Send,
    keywords: ['transmittal', 'transmittal builder', 'package', 'documents'],
  },
  {
    id: 'timecard-ocr',
    label: 'Scan timecards',
    formerLabel: 'Timecard OCR',
    description: 'Upload photos of paper timecards and turn them into hours.',
    group: 'payroll',
    scope: 'client',
    href: () => '/tools/timecard-ocr',
    visible: (ctx) => !ctx.isClient,
    icon: ScanLine,
    keywords: ['timecards', 'timecard ocr', 'ocr', 'scan', 'photo', 'paper'],
  },
  {
    id: 'form-941x',
    label: 'Fix a filed 941 (941-X)',
    formerLabel: 'Form 941-X',
    description: 'Correct a federal quarterly return the client already filed.',
    group: 'payroll',
    scope: 'client',
    href: () => '/app/form-941x',
    visible: (ctx) =>
      !ctx.isClient &&
      ctx.hasCapability('payroll_operations') &&
      ctx.activeCompany?.form_941x_workspace_available === true,
    icon: ReceiptText,
    keywords: ['form 941-x', '941x', '941-x', '941', 'corrected filings', 'amended'],
  },
  {
    id: 'w2c-corrections',
    label: 'W-2c corrections',
    formerLabel: 'W-2c Corrections',
    description: 'Prepare W-2c and W-3c corrections for this client.',
    group: 'payroll',
    scope: 'client',
    href: () => '/app/w2c-corrections',
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('payroll_operations') && ctx.w2cCorrectionsAvailable,
    icon: FileCheck2,
    keywords: ['w-2c', 'w2c', 'w-3c', 'w-2', 'w2', 'corrections', 'amended'],
  },

  // ── Client portal (selected client) ──────────────────────────────────
  {
    id: 'portal-payroll-files',
    label: 'Pay period files',
    description: 'Send payroll files for each pay period, and see when they’re due and when to approve.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/payroll-files',
    visible: (ctx) => ctx.isClient,
    icon: FileSpreadsheet,
    // Clients ask "when is it due?" in their own words (wave 6 retest).
    keywords: ['pay period files', 'payroll files', 'submissions', 'uploads', 'deadline', 'deadlines', 'due', 'due date', 'schedule', 'when', 'send by', 'approve by', 'cutoff'],
  },
  {
    id: 'portal-payday-changes',
    label: 'Owner pay and other changes for a payday',
    description: 'Open the pay period that is taking files and say what changed: owner pay, wages, new hires and deductions.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/payroll-files',
    // Only for someone who can really send them: the change form isn't there otherwise.
    visible: (ctx) => ctx.isClient && ctx.user?.client_access_level !== 'viewer' && !ctx.supportSession && permitsPortals(ctx) && hasPortalSubmittableAdapter(ctx.activeCompany),
    icon: FileSpreadsheet,
    keywords: ['owner', 'owner pay', 'same every payday', 'every payday', 'repeat', 'recurring'],
    searchOnly: true,
  },
  {
    id: 'portal-messages',
    label: 'Messages',
    description: 'Message your payroll team and share files.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/messages',
    visible: (ctx) => ctx.isClient,
    icon: MessagesSquare,
    keywords: ['messages', 'chat', 'conversations', 'payroll team', 'bookkeeper', 'accountant', 'contact', 'ask', 'question', 'help'],
    count: (ctx) => ctx.counts?.unread_count,
  },
  {
    id: 'portal-documents',
    label: 'Documents',
    description: 'View and upload payroll documents.',
    group: 'client_portal',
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
    group: 'client_portal',
    scope: 'client',
    href: () => '/change-requests',
    visible: (ctx) => ctx.isClient,
    icon: ClipboardCheck,
    keywords: ['change requests', 'updates', 'requests'],
  },
  {
    id: 'payroll-submissions',
    label: 'Pay period files',
    formerLabel: 'Pay Period Files',
    description: 'Hours and files the client sends in for each payroll.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/settings/payroll-submissions',
    visible: (ctx) => !ctx.isClient,
    icon: FileSpreadsheet,
    keywords: ['pay period files', 'submissions', 'uploads', 'hours', 'portal'],
  },
  {
    id: 'client-messages-admin',
    label: 'Messages',
    formerLabel: 'Client Messages',
    description: 'Conversations and file requests with the selected client.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/settings/client-messages',
    visible: (ctx) => !ctx.isClient,
    icon: MessagesSquare,
    keywords: ['messages', 'client messages', 'portal', 'file request', 'missing file'],
  },
  {
    id: 'client-documents-admin',
    label: 'Documents',
    formerLabel: 'Client Documents',
    description: 'Review documents uploaded through the client portal.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/settings/client-documents',
    visible: (ctx) => !ctx.isClient,
    icon: FolderOpen,
    keywords: ['documents', 'client documents', 'portal', 'uploads'],
  },
  {
    id: 'client-change-requests',
    label: 'Change requests',
    formerLabel: 'Change Requests',
    description: 'Review and approve payroll changes requested by client managers and employees.',
    group: 'client_portal',
    scope: 'client',
    href: () => '/settings/client-change-requests',
    visible: (ctx) => !ctx.isClient && ctx.canManageClientConfiguration,
    icon: FilePenLine,
    keywords: ['change requests', 'approvals', 'new hire', 'raise', 'portal'],
  },
  {
    id: 'employee-verifications',
    label: 'Updates to verify',
    formerLabel: 'To verify',
    description: 'Changes the client made themselves that Cornerstone should double-check.',
    group: 'client_portal',
    scope: 'client',
    href: (ctx) =>
      ctx.verificationCompany ? `/companies/${ctx.verificationCompany.id}/verifications` : '/verifications',
    visible: (ctx) =>
      !ctx.isClient &&
      ctx.hasCapability('payroll_operations') &&
      Boolean(ctx.verificationCompany) &&
      ctx.verificationCompany?.id === ctx.activeCompanyId,
    icon: BadgeCheck,
    keywords: ['to verify', 'verifications', 'queue', 'employees'],
  },

  // ── People (selected client) ─────────────────────────────────────────
  {
    id: 'employees',
    label: 'Employees',
    description: 'Manage employee profiles, rates, and payroll setup, including W-4 and W-9 reviews.',
    group: 'people',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeesPath(ctx.activeCompanyId) : '/employees'),
    visible: () => true,
    icon: Users,
    keywords: ['workers', 'staff', 'employee list', 'w-4', 'w-9'],
  },
  {
    id: 'contact-details',
    label: 'Contact details',
    formerLabel: 'Contact Details',
    description: 'Update employee emails, mobile numbers, and mailing addresses in one place.',
    group: 'people',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeContactDetailsPath(ctx.activeCompanyId) : '/contact-details'),
    visible: (ctx) => !ctx.isClient,
    icon: Mail,
    keywords: ['email', 'phone', 'mobile', 'address', 'contacts', 'shared inbox'],
  },
  {
    id: 'portal-contact-details',
    label: 'Employee contact details',
    description: 'Update employee emails, mobile numbers, and mailing addresses in one place.',
    group: 'people',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeContactDetailsPath(ctx.activeCompanyId) : '/contact-details'),
    visible: (ctx) => ctx.isClient,
    icon: Mail,
    keywords: ['email', 'phone', 'mobile', 'address', 'contacts', 'shared inbox'],
  },
  {
    id: 'employee-loans',
    label: 'Loans & deductions',
    formerLabel: 'Employee Loans',
    description: 'Manage employee installment loans and recurring deductions.',
    group: 'people',
    scope: 'client',
    href: () => '/employee-loans',
    visible: (ctx) => !ctx.isClient,
    icon: HandCoins,
    keywords: ['loans', 'employee loans', 'deductions', 'repayment'],
  },
  {
    id: 'departments',
    label: 'Departments',
    description: 'Manage department lists for payroll grouping.',
    group: 'people',
    scope: 'client',
    href: () => '/departments',
    visible: () => true,
    icon: Building,
    keywords: ['teams', 'groups'],
  },
  {
    id: 'company-policies',
    label: 'Company policies',
    description: 'Handbooks and policies employees sign, with paper acknowledgments.',
    group: 'people',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/policies` : '/policies'),
    visible: showsHrComplianceLinks,
    icon: BookOpenCheck,
    keywords: ['policies', 'policy', 'handbook', 'acknowledgments', 'sign'],
  },
  {
    id: 'company-credentials',
    label: 'Licenses & certificates',
    description: 'Health cards, licenses, and certificates, with expiry dates.',
    group: 'people',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/credentials` : '/credentials'),
    visible: showsHrComplianceLinks,
    icon: IdCard,
    keywords: ['licenses', 'certificates', 'credentials', 'health card', 'health certificate', 'food handler', 'expiry'],
  },
  {
    id: 'employee-app-rollout',
    label: 'Employee app',
    description: 'Invite employees to the app and fix what stops an invite.',
    group: 'people',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeAppRolloutPath(ctx.activeCompanyId) : '/employee-app/rollout'),
    visible: showsEmployeeAppNav,
    icon: Smartphone,
    keywords: ['employee app', 'employee app rollout', 'rollout', 'invites', 'portal'],
  },
  {
    id: 'employee-app-status',
    label: 'App sign-ups',
    formerLabel: 'Employee app status',
    description: 'Who has signed up for the employee app, who has opened it, and who hasn’t.',
    group: 'people',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeAppStatusPath(ctx.activeCompanyId) : '/employee-app/status'),
    visible: showsEmployeeAppNav,
    icon: UserCheck,
    keywords: ['employee app', 'employee app status', 'status', 'activation', 'sign-ups', 'signed up', 'who has signed up'],
  },
  {
    id: 'people-give-coworker-access',
    label: 'Give a coworker access',
    description: 'Ask your payroll firm to set up a login for someone at your company. Only the firm creates logins.',
    group: 'people',
    scope: 'client',
    href: () => '/give-coworker-access',
    visible: canAskForCoworkerAccess,
    icon: UserPlus,
    keywords: ['add user', 'add a user', 'invite coworker', 'coworker', 'new login', 'give access', 'team access', 'add someone'],
  },

  // ── Time & shifts (selected client) ──────────────────────────────────
  {
    id: 'timekeeping-today',
    label: "Today & Who's Working",
    description: 'Actionable timekeeping attention list and live Who’s Working board.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-today` : '/timekeeping-today',
    // Wherever the phone clock is on now. Mirrors Timekeeping::TodayAttention.available?, which needs no cutoff notices.
    visible: (ctx) =>
      usesTimekeeping(ctx) &&
      (ctx.activeCompany?.demo === true || ctx.activeCompany?.active === true) &&
      ctx.activeCompany?.phone_clock_on === true &&
      ctx.canManageClientConfiguration,
    icon: Sun,
    keywords: ['timekeeping', 'today', 'attention', 'whos working', "who's working", 'live', 'open clocks'],
  },
  {
    id: 'timekeeping-review',
    label: 'Review shifts',
    formerLabel: 'Shift review & corrections',
    description: 'Check clock-ins and fix missed punches before payroll.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-review` : '/timekeeping-review',
    visible: (ctx) => managesClientTime(ctx) || (usesTimekeeping(ctx) && ctx.canManageClientConfiguration),
    icon: Clock,
    keywords: ['timekeeping', 'shift review', 'corrections', 'punches', 'missed punch', 'clock in', 'timecard'],
    matchesTab: (tab) => tab !== 'report',
  },
  {
    id: 'timekeeping-lock',
    label: 'Time lock',
    description: "Lock or unlock this client's dates and move a pay period's cutoff.",
    group: 'time',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-lock` : '/timekeeping-lock'),
    // For staff given time-lock rights only (W-D). Anyone who can open Review shifts has the same controls there.
    visible: (ctx) =>
      usesTimekeeping(ctx) && ctx.activeCompany?.id === ctx.activeCompanyId && ctx.activeCompany?.can_lock_time === true &&
      !ctx.canManageClientConfiguration,
    icon: LockKeyhole,
    keywords: ['timekeeping', 'time lock', 'lock dates', 'unlock', 'cutoff', 'locked period', ...LOCKED_HOURS_WORDS],
  },
  {
    id: 'timekeeping-schedule',
    label: 'Weekly schedule',
    description: 'Plan and publish weekly employee shifts and schedule presets.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-schedule` : '/timekeeping-schedule',
    visible: (ctx) => managesClientTime(ctx) || (usesTimekeeping(ctx) && ctx.canManageClientAdministration),
    icon: CalendarPlus,
    keywords: ['timekeeping', 'weekly schedule', 'shifts', 'presets', 'roster'],
  },
  {
    id: 'timekeeping-team',
    label: "Who's working",
    description: 'See who is currently clocked in and monitor recent team activity.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-team` : '/timekeeping-team',
    visible: (ctx) => managesClientTime(ctx) || (usesTimekeeping(ctx) && ctx.canManageClientConfiguration),
    icon: UsersRound,
    keywords: ['timekeeping', 'team', 'whos working', "Who's working & team activity", 'attendance', 'activity'],
  },
  {
    id: 'timekeeping-leave',
    label: 'Leave requests',
    description: 'Review and decide time-off requests from employees.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-leave` : '/timekeeping-leave',
    // Demo companies, and real ones with cutoff notices on; the phone clock alone isn't enough (#878).
    visible: (ctx) =>
      hasPhase3TimePages(ctx) && usesTimekeeping(ctx) && ctx.activeCompany?.phone_clock_on === true && ctx.canManageClientConfiguration,
    icon: CalendarOff,
    keywords: ['timekeeping', 'leave', 'time off', 'vacation', 'sick', 'requests', 'approve', 'decline'],
  },
  {
    id: 'timekeeping-work-details',
    label: 'Work details',
    hint: 'Required client, category and task',
    formerLabel: 'Work details & Unassigned',
    description: 'Review staff work lines, day logs, and unassigned client work details.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-work-details`
        : '/timekeeping-work-details',
    visible: (ctx) => usesTimekeeping(ctx) && ctx.canManageClientConfiguration,
    icon: ClipboardPen,
    keywords: ['timekeeping', 'work details', 'unassigned', 'day logs', 'split work', 'log my day'],
  },
  {
    id: 'timekeeping-hours-report',
    label: 'Staff hours',
    hint: 'Period hours, flags and saved exports',
    formerLabel: 'Staff hours & exports',
    description: 'Review staff hours, data-quality flags, and saved hours report exports.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-hours-report`
        : '/timekeeping-hours-report',
    visible: (ctx) => usesTimekeeping(ctx) && ctx.canManageClientConfiguration,
    icon: Clock3,
    keywords: ['timekeeping', 'hours report', 'staff hours', 'exports', 'data quality'],
  },
  {
    id: 'timekeeping-assignments',
    label: 'Assignments',
    hint: 'Sites and work categories for hourly staff',
    formerLabel: 'Schedules & work choices',
    description: 'Manage employee work schedules and timekeeping assignments.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-assignments` : '/timekeeping-assignments',
    visible: (ctx) => managesClientTime(ctx) || (usesTimekeeping(ctx) && ctx.canManageClientAdministration),
    icon: CalendarRange,
    keywords: ['timekeeping', 'schedules', 'assignments', 'work choices'],
  },
  {
    id: 'timekeeping-practice-choices',
    label: 'Client & task choices',
    hint: 'The practice’s clients, categories and tasks',
    description: 'Manage shared practice clients, categories, and tasks for staff time.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-practice-choices`
        : '/timekeeping-practice-choices',
    visible: (ctx) => usesPracticeTime(ctx) && ctx.canManageClientAdministration,
    icon: ListTree,
    keywords: ['timekeeping', 'practice', 'clients', 'categories', 'tasks', 'choices'],
  },
  {
    id: 'timekeeping-staff-time-history',
    label: 'Tax time history',
    hint: 'Imported Tax staff time and what didn’t reconcile',
    description: 'Import and reconcile historical Cornerstone Tax staff time.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-staff-time-history`
        : '/timekeeping-staff-time-history',
    visible: (ctx) => usesPracticeTime(ctx) && ctx.canManageClientAdministration,
    icon: FolderClock,
    keywords: ['timekeeping', 'tax', 'history', 'import', 'reconcile', 'staff time'],
  },
  {
    id: 'timekeeping-kiosks',
    label: 'Time-clock kiosks',
    formerLabel: 'Site kiosks',
    description: 'Set up and manage the tablets employees clock in on.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-kiosks` : '/timekeeping-kiosks',
    visible: (ctx) => managesClientTime(ctx) || (usesTimekeeping(ctx) && ctx.canManageClientAdministration),
    icon: Tablet,
    keywords: ['timekeeping', 'kiosks', 'site kiosks', 'clock', 'tablet'],
  },
  {
    id: 'client-timekeeping-location-rules',
    label: 'Location rules',
    description: 'Set site pins and choose where employees can clock in.',
    group: 'time',
    scope: 'client',
    href: (ctx) => `/companies/${ctx.activeCompanyId}/timekeeping-location-rules`,
    visible: managesClientTime,
    icon: MapPin,
    keywords: ['location', 'site', 'geofence', 'radius'],
  },
  {
    id: 'timekeeping-workforce-exports',
    label: 'Hours exports',
    description: 'Export approved timekeeping hours for payroll.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-review?tab=report`
        : '/timekeeping-review?tab=report',
    alsoAt: ['/companies/:companyId/timekeeping-workforce-exports', '/timekeeping-workforce-exports'],
    visible: (ctx) => managesClientTime(ctx) || (usesTimekeeping(ctx) && ctx.canManageClientConfiguration),
    icon: FileDown,
    keywords: ['timekeeping', 'hours', 'hours report', 'exports', 'workforce'],
    matchesTab: (tab) => tab === 'report',
  },
  {
    id: 'timekeeping-activity-history',
    label: 'Timekeeping activity',
    description: 'Review timekeeping audit and activity history.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-activity-history`
        : '/timekeeping-activity-history',
    visible: (ctx) => managesClientTime(ctx) || (usesTimekeeping(ctx) && ctx.canManageClientConfiguration),
    icon: History,
    keywords: ['timekeeping', 'activity', 'history', 'audit'],
  },
  {
    id: 'timekeeping-pay-stubs',
    label: 'Pay stub requests',
    description: 'Answer pay stub requests from the time clock and email a worker a link to their own pay stub.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-pay-stubs` : '/timekeeping-pay-stubs',
    // The page and API are dark unless the phone clock is on right now, so a missing hint hides the link.
    visible: (ctx) =>
      permitsTimekeeping(ctx) && hasPhase3TimePages(ctx) && ctx.activeCompany?.phone_clock_on === true &&
      ctx.canManageClientConfiguration,
    icon: FileText,
    keywords: ['timekeeping', 'pay stub', 'pay stubs', 'statement', 'time clock', 'email', 'request'],
  },
  {
    id: 'external-workforce-history',
    label: 'Workforce history',
    description: 'Review the frozen workforce history snapshot and decide who each worker is.',
    group: 'time',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/workforce-history` : '/workforce-history',
    // Mirrors ExternalWorkforceHistory::Gate: a demo with the phone clock on, or a real client the
    // server marks open (AIRE source active, or phone clock with cutoff notices). Staff only; a missing
    // hint hides the link.
    visible: (ctx) =>
      permitsTimekeeping(ctx) && Boolean(ctx.activeCompanyId) && !ctx.isClient &&
      (isDemoCompanyStaff(ctx)
        ? ctx.activeCompany?.phone_clock_on === true
        : ctx.activeCompany?.external_workforce_history_enabled === true) &&
      ctx.hasCapability('manage_external_workforce_history'),
    icon: DatabaseBackup,
    keywords: ['workforce history', 'snapshot', 'identity', 'worker mapping', 'external', 'import'],
  },
  {
    id: 'aire-history-approval',
    label: 'Review time history',
    formerLabel: 'Review AIRE history',
    description: 'Review and approve time records brought over from the old time app.',
    group: 'time',
    scope: 'client',
    href: () => '/app/aire-history-approval',
    visible: (ctx) =>
      (ctx.isAdmin || ctx.isAccountant) && ctx.hasCapability('payroll_operations') && ctx.activeCompany?.aire_source_active !== false,
    icon: FileClock,
    keywords: ['aire', 'review aire history', 'history', 'approval', 'time tracking', 'old time app'],
  },

  // ── Client setup (selected client; folded for staff) ─────────────────
  {
    id: 'operating-profile',
    label: 'How this client runs',
    description: "One page that describes this client's payroll setup, modules, and behavior.",
    group: 'client_setup',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? companyOperatingProfilePath(ctx.activeCompanyId) : '/operating-profile'),
    visible: (ctx) => Boolean(ctx.activeCompanyId) && ctx.hasCapability('payroll_operations'),
    icon: SlidersHorizontal,
    keywords: ['operating profile', 'how this client runs', 'modules', 'switches'],
  },
  {
    id: 'client-sends-files',
    label: 'Let this client send payroll files',
    description: 'Whether this client can send payroll files here in the portal, and how to turn it on. On How this client runs.',
    group: 'client_setup',
    scope: 'client',
    href: (ctx) => `${ctx.activeCompanyId ? companyOperatingProfilePath(ctx.activeCompanyId) : '/operating-profile'}#client-can-do`,
    visible: (ctx) => Boolean(ctx.activeCompanyId) && ctx.hasCapability('payroll_operations'),
    icon: FileSpreadsheet,
    keywords: ['send files', 'payroll files', 'client files', 'upload files', 'file uploads', 'portal files', 'payroll file formats', 'what this client can do'],
    searchOnly: true,
  },
  {
    id: 'company-package',
    label: 'Client plan & features',
    formerLabel: 'Company package',
    description: 'See the plan, add-ons, who pays, and whether the plan is enforced.',
    group: 'client_setup',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? companyPackagePath(ctx.activeCompanyId) : '/company-package'),
    visible: (ctx) => Boolean(ctx.activeCompanyId) && !ctx.isClient && Boolean(ctx.staffEntitlements),
    icon: Package,
    keywords: ['plan', 'package', 'company package', 'add-ons', 'modules', 'features', 'tier', 'entitlements'],
  },
  {
    // Only once company.website is in this client's plan; a client login sees its own company's site and nothing else.
    id: 'company-website',
    label: 'Website',
    hint: 'This client’s own site and leads',
    description: "This client's own website: address, pages, publishing, its own domain, and leads from its forms.",
    group: 'client_setup',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? companyWebsitePath(ctx.activeCompanyId) : '/website'),
    visible: (ctx) =>
      Boolean(ctx.activeCompanyId) &&
      ctx.entitlesCompanyModule('company.website', ctx.activeCompanyId) === true &&
      (ctx.isClient || WEBSITE_COMPANY_STAFF_ROLES.has(ctx.user?.role ?? '')),
    icon: AppWindow,
    keywords: ['website', 'site', 'web page', 'domain', 'publish', 'leads', 'inquiries', 'contact form'],
  },
  {
    id: 'pay-schedule-settings',
    label: 'Pay schedule & workweek',
    formerLabel: 'Pay Schedule',
    description: 'Confirm how often this client pays and the legal overtime workweek.',
    group: 'client_setup',
    scope: 'client',
    href: () => '/pay-schedule-settings',
    visible: (ctx) => Boolean(ctx.activeCompanyId) && ctx.hasCapability('payroll_operations'),
    icon: CalendarClock,
    keywords: ['pay schedule', 'workweek', 'frequency', 'pay date', 'overtime'],
  },
  {
    id: 'client-deadlines',
    label: 'Files due and Approve by',
    description: "When this client's payroll files are due and when it approves payroll, on Pay schedule & workweek.",
    group: 'client_setup',
    scope: 'client',
    href: () => '/pay-schedule-settings#client-deadlines',
    visible: (ctx) => Boolean(ctx.activeCompanyId) && ctx.hasCapability('payroll_operations'),
    icon: CalendarCheck,
    keywords: ['files due', 'deadlines', 'deadline', 'due dates', 'approve by', 'approval deadline', 'files by', 'cutoff for files', 'firm schedule dates'],
    searchOnly: true,
  },
  {
    id: 'coming-paydays',
    label: 'Coming paydays',
    description: "This client's next paydays from its pay schedule.",
    group: 'client_setup',
    scope: 'client',
    href: () => '/pay-schedule-settings#coming-paydays',
    visible: (ctx) => Boolean(ctx.activeCompanyId) && ctx.hasCapability('payroll_operations'),
    icon: CalendarDays,
    keywords: ['paydays', 'next payday', 'upcoming paydays', 'pay dates', 'payday list', 'payroll calendar', 'when is payday'],
    searchOnly: true,
  },
  {
    id: 'company-closeout-checklist',
    label: 'Payday checklist (this client)',
    formerLabel: 'Pay-run checklist',
    description: 'The steps to finish each of this client’s payrolls: firm items, its changes to them, and its own.',
    group: 'client_setup',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? companyCloseoutChecklistPath(ctx.activeCompanyId) : '/closeout-checklist'),
    visible: (ctx) => Boolean(ctx.activeCompanyId) && !ctx.isClient && ctx.canManageClientConfiguration,
    icon: ListChecks,
    keywords: ['close-out checklist', 'closeout', 'checklist', 'pay-run steps', 'custom checklist', 'checklist overrides', 'fulfillment', 'eftps', 'remittance'],
  },
  {
    id: 'standing-changes',
    label: 'Recurring pay changes',
    formerLabel: 'Standing Changes',
    description: 'Changes that repeat every payroll for this client, like a fixed bonus.',
    group: 'client_setup',
    scope: 'client',
    href: () => '/standing-changes',
    visible: (ctx) => ctx.canManageClientConfiguration,
    icon: Repeat,
    keywords: ['standing changes', 'recurring', 'repeat', 'changes'],
  },
  {
    id: 'payroll-fields',
    label: 'Pay items & deductions',
    formerLabel: 'Payroll Fields',
    description: 'The kinds of pay, deductions, and employer contributions this client uses.',
    group: 'client_setup',
    scope: 'client',
    href: () => '/payroll-fields',
    visible: (ctx) => ctx.hasCapability('manage_payroll_fields'),
    icon: ListPlus,
    keywords: ['payroll fields', 'pay items', 'earnings codes', 'deductions', 'additions', 'employer contributions', '401k', 'rent', 'benefits'],
  },
  {
    id: 'payroll-reminders',
    label: 'Payroll reminders',
    formerLabel: 'Payroll Reminders',
    description: 'Configure payroll reminder recipients and timing.',
    group: 'client_setup',
    scope: 'client',
    href: () => '/payroll-reminders',
    visible: (ctx) => ctx.canManageClientConfiguration,
    icon: BellRing,
    keywords: ['reminders', 'notifications', 'email'],
  },
  {
    id: 'employee-app-settings',
    label: 'Employee app branding & help',
    description: 'Customize employee app branding, logo, and help contacts.',
    group: 'client_setup',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? employeeAppSettingsPath(ctx.activeCompanyId) : '/employee-app'),
    visible: (ctx) =>
      showsEmployeeAppNav(ctx) &&
      (ctx.isClient ? ctx.user?.client_access_level !== 'viewer' : ctx.canManageClientAdministration),
    icon: Palette,
    keywords: ['employee app', 'branding', 'help', 'logo', 'portal'],
  },
  {
    id: 'employee-app-switch',
    label: 'Turn employee app on or off',
    formerLabel: 'Employee app switch',
    description: 'Turn employee app features on or off for this client.',
    group: 'client_setup',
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
    id: 'time-tracking-sources',
    label: 'Time-clock connections',
    formerLabel: 'Time Tracking Sources',
    description: "Where this client's hours come from: external time tracking import sources.",
    group: 'client_setup',
    scope: 'client',
    href: () => '/time-tracking-sources',
    visible: (ctx) => ctx.isAdmin,
    icon: Plug,
    keywords: ['time tracking', 'time tracking sources', 'integrations', 'sources', 'aire'],
  },
  {
    id: 'timekeeping-roles-access',
    label: 'Timekeeping access',
    formerLabel: 'Roles & access',
    description: 'Who can approve hours for this client: timekeeping supervisor roles and access.',
    group: 'client_setup',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-roles-access` : '/timekeeping-roles-access',
    visible: (ctx) => usesTimekeeping(ctx) && ctx.canManageClientConfiguration,
    icon: KeyRound,
    keywords: ['timekeeping', 'roles', 'access', 'supervisors'],
  },
  {
    id: 'timekeeping-location-rules',
    label: 'Site location rules',
    description: 'Configure site location rules and geofence pins for phone clock-ins.',
    group: 'client_setup',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId
        ? `/companies/${ctx.activeCompanyId}/timekeeping-location-rules`
        : '/timekeeping-location-rules',
    visible: (ctx) => usesTimekeeping(ctx) && ctx.canManageClientConfiguration,
    icon: MapPin,
    keywords: ['timekeeping', 'location', 'location rules', 'site location rules', 'geofence', 'pins', 'phone'],
  },
  {
    id: 'timekeeping-clock-rules',
    label: 'Clock rules',
    hint: 'Early window, required schedule, hours alerts',
    description: 'Set the early clock-in window, whether a scheduled shift is required, and daily and weekly hours alerts.',
    group: 'client_setup',
    scope: 'client',
    href: (ctx) =>
      ctx.activeCompanyId ? `/companies/${ctx.activeCompanyId}/timekeeping-clock-rules` : '/timekeeping-clock-rules',
    // Demo companies, and a real client only once timekeeping.clock_rules is on (Timekeeping::ClockRules.opted_in?).
    visible: (ctx) =>
      (isDemoCompanyStaff(ctx) || (ctx.activeCompany?.active === true && ctx.activeCompany?.clock_rules_on === true)) &&
      usesTimekeeping(ctx) && ctx.activeCompany?.phone_clock_on === true && ctx.canManageClientConfiguration,
    icon: AlarmClockCheck,
    keywords: ['timekeeping', 'clock rules', 'early clock-in', 'schedule required', 'hours alerts', 'overtime warning'],
  },
  {
    id: 'data-migration',
    label: 'Import old payroll',
    formerLabel: 'Data Migration',
    description: 'Bring in payroll history from a previous provider: import, reconcile, and lock it.',
    group: 'client_setup',
    scope: 'client',
    href: () => '/historical-payroll',
    visible: (ctx) => !ctx.isClient && ctx.activeCompany?.historical_payroll_enabled === true,
    icon: ArchiveRestore,
    keywords: ['quickbooks', 'historical payroll', 'data migration', 'prior provider', 'migration', 'import'],
  },
  {
    id: 'payroll-go-live',
    label: 'Go-live checklist',
    formerLabel: 'Payroll Go-live',
    description: 'Steps before running the first real payroll: transfer setup, reconcile parallel runs, approve launch.',
    group: 'client_setup',
    scope: 'client',
    href: (ctx) => (ctx.activeCompanyId ? payrollGoLivePath(ctx.activeCompanyId) : '/payroll-go-live'),
    visible: (ctx) => !ctx.isClient && ctx.activeCompany?.historical_payroll_enabled === true,
    icon: Rocket,
    keywords: ['quickbooks', 'parallel payroll', 'cutover', 'migration', 'go-live', 'payroll go-live'],
  },
  {
    id: 'accountant-audit-logs',
    label: 'Activity history',
    formerLabel: 'Activity History',
    description: 'Review activity for the selected client.',
    group: 'client_setup',
    scope: 'client',
    href: () => '/settings/audit-logs',
    visible: (ctx) => ctx.isAccountant,
    icon: ClipboardList,
    keywords: ['audit', 'logs', 'history', 'activity'],
  },
  {
    id: 'sign-in-as',
    label: 'View as this client',
    formerLabel: 'Sign in as',
    description: 'See the client portal the way this client sees it. You stay signed in.',
    group: 'client_setup',
    scope: 'client',
    href: () => '/app/sign-in-as',
    visible: (ctx) => Boolean(ctx.activeCompanyId) && ctx.hasCapability('start_view_as'),
    icon: Eye,
    keywords: ['view as', 'sign in as', 'impersonate', 'client portal', 'preview client', 'portal'],
  },
  {
    id: 'portal-team-access',
    label: 'Team Access',
    description: 'Manage who on your team can access the client portal.',
    group: 'client_setup',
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
    label: 'Visits from your payroll firm',
    formerLabel: 'Support access',
    description: 'Each time your payroll firm opened your portal to help you, and who it was.',
    group: 'client_setup',
    scope: 'client',
    href: () => '/support-access',
    visible: (ctx) => ctx.isClient,
    icon: ShieldCheck,
    keywords: ['support access', 'firm visits', 'who opened my portal', 'view as', 'audit', 'logs'],
  },
  {
    id: 'settings-give-coworker-access',
    label: 'Give a coworker access',
    description: 'Ask your payroll firm to set up a login for someone at your company. Only the firm creates logins.',
    group: 'client_setup',
    scope: 'client',
    href: () => '/give-coworker-access',
    visible: canAskForCoworkerAccess,
    icon: UserRoundPlus,
    keywords: ['add user', 'add a user', 'invite coworker', 'coworker', 'new login', 'give access', 'team access', 'add someone'],
  },

  // ── Your firm (all clients; folded) ──────────────────────────────────
  {
    id: 'clients',
    label: 'Client list',
    formerLabel: 'All clients',
    description: 'Add, edit, and close out clients.',
    group: 'firm',
    scope: 'firm',
    href: () => '/settings/clients',
    visible: (ctx) => ctx.canViewClientManagement,
    icon: Building2,
    keywords: ['clients', 'companies', 'client management', 'client info', 'all clients'],
  },
  {
    id: 'users',
    label: 'Users & access',
    formerLabel: 'User Management',
    description: 'Staff and client user accounts, and what each person can do.',
    group: 'firm',
    scope: 'firm',
    href: () => '/settings/users',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin,
    icon: UserCog,
    // "Team" found only Departments, and a helper's new phone found nothing (retest, Q3).
    keywords: ['users', 'user management', 'staff', 'team', 'helper', 'coworker', 'permissions', 'invites', 'new phone', 'sign-in code',
      'give someone access', 'give access', 'add a user', 'remove access', 'who can see', 'login'],
  },
  {
    id: 'organization-package',
    label: 'Firm plan & defaults',
    formerLabel: 'Organization package',
    description: "The firm's plan, features, client and staff limits, and the defaults new clients start with.",
    group: 'firm',
    scope: 'firm',
    href: () => ORGANIZATION_PACKAGE_PATH,
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin && ctx.hasCapability('manage_organization_modules'),
    icon: Boxes,
    keywords: ['organization', 'organization package', 'firm', 'package', 'modules', 'limits', 'seats', 'seasonal', 'switches', 'firm operations', 'tax practice', 'firm defaults'],
    matchesTab: (tab) => tab !== FIRM_CHECKLISTS_TAB,
  },
  {
    id: 'firm-configuration-defaults',
    label: 'Firm defaults',
    description: 'Tip, overtime and portal defaults every inheriting client follows, with Guam effective dates.',
    group: 'firm',
    scope: 'firm',
    href: () => organizationPackagePath(FIRM_DEFAULTS_TAB),
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin && ctx.hasCapability('manage_organization_modules'),
    icon: SlidersHorizontal,
    keywords: ['firm configuration defaults', 'organization defaults', 'tips default', 'overtime', 'workweek alignment', 'former employee access', 'sensitive documents'],
    matchesTab: (tab) => tab === FIRM_DEFAULTS_TAB,
    searchOnly: true,
  },
  {
    id: 'firm-closeout-checklists',
    label: 'Payday checklist (all clients)',
    formerLabel: 'Pay-run checklist (all clients)',
    description: 'Checklist steps that apply to every client’s committed pay runs: core steps and the firm’s own items.',
    group: 'firm',
    scope: 'firm',
    href: () => organizationPackagePath(FIRM_CHECKLISTS_TAB),
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin && ctx.hasCapability('manage_organization_modules'),
    icon: ListTodo,
    keywords: ['close-out checklists', 'closeout checklist', 'checklist defaults', 'every client', 'fulfillment steps', 'firm checklist', 'firm checklists', 'eftps'],
    matchesTab: (tab) => tab === FIRM_CHECKLISTS_TAB,
  },
  {
    id: 'firm-client-contact',
    label: 'Who clients call',
    description: 'The phone number and email your clients see when they have a question.',
    group: 'firm',
    scope: 'firm',
    href: () => organizationPackagePath(FIRM_CLIENT_CONTACT_TAB),
    // The firm's owner or organization admin (manage_organization); the API checks it's their own firm.
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin && ctx.hasCapability('manage_organization'),
    icon: PhoneCall,
    keywords: ['phone', 'phone number', 'email', 'contact', 'support', 'who to call', 'client contact', 'firm contact'],
    matchesTab: (tab) => tab === FIRM_CLIENT_CONTACT_TAB,
    searchOnly: true,
  },
  {
    // Dark until org.website is in the firm's plan (it comes with Firm Operations or Tax Practice).
    id: 'firm-website',
    label: 'Firm website',
    description: "The firm's own website: address, pages, publishing, its own domain, and leads from its forms.",
    group: 'firm',
    scope: 'firm',
    href: () => FIRM_WEBSITE_PATH,
    // The staff summary for the selected organization, never the signed-in user's own (a platform admin switches organizations).
    visible: (ctx) =>
      !ctx.isClient &&
      (ctx.user?.role === 'org_admin' || ctx.isSuperAdmin) &&
      Boolean(ctx.activeOrganizationId) &&
      ctx.staffEntitlements?.organization_id === ctx.activeOrganizationId &&
      ctx.staffEntitlements.organization_modules.includes('org.website'),
    icon: Globe,
    keywords: ['website', 'firm website', 'site', 'domain', 'publish', 'leads', 'inquiries', 'contact form', 'seo'],
  },
  {
    id: 'tax-config',
    label: 'Tax rates & tables',
    formerLabel: 'Tax Configuration',
    description: 'Withholding tables and wage limits for each year.',
    group: 'firm',
    scope: 'firm',
    href: () => '/settings/tax-config',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin,
    icon: Percent,
    keywords: ['tax config', 'tax configuration', 'rates', 'withholding', 'wage base'],
  },
  {
    id: 'overrides-report',
    label: 'Rules skipped, and who allowed it',
    formerLabel: 'Exceptions & approvals',
    description: 'Warnings someone overrode and exceptions they approved across all clients, for the dates you choose.',
    group: 'firm',
    scope: 'firm',
    href: () => '/reports/overrides',
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('manage_client_administration'),
    icon: ShieldAlert,
    keywords: ['override', 'overrides', 'overrides report', 'exceptions', 'approvals'],
  },
  {
    id: 'accounting-handoff',
    label: 'Time spent copying into the books',
    formerLabel: 'Re-keying log',
    description: 'Track accounting re-keying time and errors across clients.',
    group: 'firm',
    scope: 'firm',
    href: () => accountingHandoffPath(),
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('payroll_operations') && ctx.accountingHandoffAvailable,
    icon: Timer,
    keywords: ['re-keying', 'rekeying', 'accounting handoff', 'quickbooks', 'measurement', 'log', 'reports', 'entries', 'copy'],
  },
  {
    id: 'admin-audit-logs',
    label: 'Activity history',
    formerLabel: 'Activity History',
    description: 'Who changed what, and when: organization activity and security events.',
    group: 'firm',
    scope: 'firm',
    href: () => '/settings/audit-logs',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin,
    icon: ClipboardList,
    keywords: ['audit', 'logs', 'history', 'activity'],
  },
  {
    id: 'live-activity',
    label: 'Live activity',
    formerLabel: 'Live Activity',
    description: 'See who is online, work in progress, and whether it is safe to deploy.',
    group: 'firm',
    scope: 'firm',
    href: () => '/settings/activity',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin,
    icon: Activity,
    keywords: ['online', 'presence', 'deploy', 'safe', 'activity', 'jobs', 'analytics'],
  },
  {
    id: 'demo-access',
    label: 'Demo access',
    description: 'Choose who can sign in to a demo company and get its emails.',
    group: 'firm',
    scope: 'firm',
    href: () => '/settings/demo-access',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isAdmin && ctx.companies.some((company) => company.demo),
    icon: MailCheck,
    keywords: ['demo', 'allow list', 'approved emails', 'invites'],
  },
  {
    id: 'practice-as',
    label: 'Practice as someone',
    description: 'Open a demo company as one of its people, without a sign-in code.',
    group: 'firm',
    scope: 'firm',
    href: () => '/settings/demo-access#practice-as',
    visible: (ctx) => ctx.isSuperAdmin && ctx.supportSession !== true && ctx.companies.some((company) => company.demo),
    icon: UserCheck,
    keywords: ['practice', 'practice as', 'demo', 'act as', 'sign in as', 'no code', 'test login'],
    searchOnly: true,
  },
  {
    id: 'release-notes-admin',
    label: 'Release notes',
    formerLabel: 'Release Notes',
    description: "Draft, approve, and publish What's new updates for firm staff and client portal users.",
    group: 'firm',
    scope: 'firm',
    href: () => '/settings/release-notes',
    visible: (ctx) => ctx.isAdmin && ctx.hasCapability('manage_release_notes'),
    icon: Megaphone,
    keywords: ["what's new", 'whats new', 'release notes', 'changelog', 'drafts', 'approve', 'publish', 'updates'],
  },
  {
    id: 'employee-legal-text',
    label: 'Employee app legal text',
    description: 'The terms, privacy notice and e-delivery consents employees agree to, with version history and review notes.',
    group: 'firm',
    scope: 'firm',
    href: () => '/settings/employee-legal-text',
    visible: (ctx) => !ctx.isClient && (ctx.user?.role === 'super_admin' || ctx.user?.role === 'org_admin'),
    icon: ScrollText,
    keywords: ['terms', 'terms of use', 'privacy', 'privacy notice', 'legal', 'consent', 'e-delivery', 'electronic delivery', 'w-2gu', 'pay statement', 'counsel', 'review notes'],
  },

  // ── Firm finances (all clients; folded) ──────────────────────────────
  {
    id: 'finance-overview',
    label: 'Finances overview',
    formerLabel: 'Finance Overview',
    description: "The firm's own money: invoices owed to you and expenses you owe, in one financial book.",
    group: 'firm_finances',
    scope: 'firm',
    href: () => '/tools/finance',
    visible: (ctx) => !ctx.isClient && ctx.isAdmin && permitsFirmOps(ctx),
    icon: ChartLine,
    keywords: ['finance', 'finance overview', 'books', 'overview', 'accounting', 'receivables', 'payables'],
    matchPrefix: true,
  },
  {
    id: 'invoice-center',
    label: 'Invoices',
    formerLabel: 'Invoice Center',
    description: 'Create, import, and track the invoices the firm sends its clients.',
    group: 'firm_finances',
    scope: 'firm',
    href: () => '/tools/invoices',
    visible: (ctx) => !ctx.isClient && ctx.isAdmin && permitsFirmOps(ctx),
    icon: Receipt,
    keywords: ['invoice', 'invoice center', 'billing', 'receivables', 'payments'],
    matchPrefix: true,
  },
  {
    id: 'bills-purchases',
    label: 'Bills & purchases',
    formerLabel: 'Bills & Purchases',
    description: 'See what the firm owes, what it paid, and original vendor documents.',
    group: 'firm_finances',
    scope: 'firm',
    href: () => '/tools/expenses',
    visible: (ctx) => !ctx.isClient && ctx.isAdmin && permitsFirmOps(ctx),
    icon: ShoppingBag,
    keywords: ['bills', 'purchases', 'expenses', 'vendors', 'payables'],
    matchPrefix: true,
  },
  {
    id: 'client-profitability',
    label: 'Client profitability',
    formerLabel: 'Client Profitability',
    description: 'Compare revenue, costs, and margins across clients.',
    group: 'firm_finances',
    scope: 'firm',
    href: () => '/reports/client-profitability',
    visible: (ctx) => !ctx.isClient && ctx.hasCapability('view_client_profitability') && permitsFirmOps(ctx),
    icon: PieChart,
    keywords: ['profitability', 'margin', 'revenue', 'clients', 'reports'],
  },

  // ── Tax Practice ─────────────────────────────────────────────────────
  {
    id: 'tax-practice',
    label: 'Home',
    commandLabel: 'Tax Home',
    description: 'See what needs attention in Tax Practice.',
    group: 'tax',
    scope: 'tax',
    href: () => TAX_HOME_PATH,
    visible: canUseTaxNavigation,
    icon: Landmark,
    phoneScopeLabel: 'Tax',
    keywords: ['tax practice', 'tax workspace', 'preparer'],
  },
  {
    id: 'tax-returns',
    label: 'Returns',
    commandLabel: 'Tax Returns',
    description: 'Open the returns in your tax practice.',
    group: 'tax',
    scope: 'tax',
    href: () => TAX_RETURNS_PATH,
    visible: canUseTaxNavigation,
    icon: FileStack,
    matchPrefix: true,
    keywords: ['tax returns', 'tax preparation', 'filing'],
  },
  {
    id: 'tax-clients',
    label: 'Clients',
    commandLabel: 'Tax Clients',
    description: 'Open the client list in your tax practice.',
    group: 'tax',
    scope: 'tax',
    href: () => TAX_CLIENTS_PATH,
    visible: canUseTaxNavigation,
    icon: ContactRound,
    matchPrefix: true,
    keywords: ['tax clients', 'taxpayer'],
  },
  {
    id: 'tax-letters',
    label: 'Letters',
    commandLabel: 'Tax Letters',
    description: 'Open letters from tax agencies for your tax clients.',
    group: 'tax',
    scope: 'tax',
    href: () => TAX_LETTERS_PATH,
    visible: canUseTaxNavigation,
    icon: MailOpen,
    keywords: ['tax letters', 'notice responses'],
  },
  {
    id: 'tax-daily-tasks',
    label: 'Daily tasks',
    commandLabel: 'Tax Daily tasks',
    description: 'See today’s tasks for the tax practice.',
    group: 'tax',
    scope: 'tax',
    href: () => TAX_DAILY_TASKS_PATH,
    visible: canUseTaxNavigation,
    icon: CalendarCheck2,
    keywords: ['tax daily tasks'],
  },
  ...([
    ['operations', 'Recurring work', TAX_OPERATIONS_PATH, CalendarSync, canUseTaxNavigation],
    ['transmittals', 'Transmittals', TAX_TRANSMITTALS_PATH, SendHorizontal, canUseTaxNavigation],
    ['intake', 'Intake review', TAX_INTAKE_PATH, FileInput, (ctx: NavigationContext) => canUseTaxNavigation(ctx) && ctx.taxContext?.public_intake_active === true],
    ['settings', 'Practice settings', TAX_SETTINGS_PATH, Settings, canAdministerTax],
    ['stages', 'Workflow stages', TAX_STAGES_PATH, ListOrdered, canAdministerTax],
    ['service-types', 'Service types', TAX_SERVICE_TYPES_PATH, Tags, canAdministerTax],
    ['import', 'Import clients', TAX_IMPORT_PATH, FileUp, canAdministerTax],
    ['audit-log', 'Audit log', TAX_AUDIT_LOG_PATH, BookOpenText, canAdministerTax],
  ] as const).map(([id, label, path, icon, visible]): NavigationEntry => ({
    id: `tax-${id}`, label, description: '', group: 'tax_more', scope: 'tax', href: () => path,
    icon, visible, matchPrefix: true, keywords: [`tax ${label.toLowerCase()}`],
  })),
  {
    id: 'tax-practice-setup',
    label: 'Tax Practice setup',
    description: 'Turn on the Tax Practice workspace and choose who has Tax access.',
    group: 'tax_practice',
    scope: 'firm',
    href: () => '/settings/tax-practice',
    visible: (ctx) =>
      !ctx.isClient &&
      (ctx.user?.role === 'org_admin' || ctx.isSuperAdmin) &&
      (ctx.taxContext !== undefined || ctx.user?.organization_modules?.includes(TAX_PRACTICE_MODULE) === true),
    icon: Settings2,
    keywords: ['tax practice setup', 'tax practice settings', 'tax access', 'tax staff', 'tax workspace'],
  },

  // ── Platform (super admin; folded) ───────────────────────────────────
  {
    id: 'organizations',
    label: 'Organizations',
    description: 'Manage organization-level settings and accounts.',
    group: 'platform',
    scope: 'platform',
    href: () => '/settings/organizations',
    visible: (ctx) => ctx.canViewClientManagement && ctx.isSuperAdmin,
    icon: Network,
    keywords: ['orgs', 'platform', 'organizations'],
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
  {
    id: 'aire-account-connection',
    label: 'My time-clock login',
    formerLabel: 'Time tracking account',
    description: 'Connect your own time tracking sign-in for clocking in.',
    group: 'account',
    scope: 'personal',
    href: () => '/app/aire-account-connection',
    alsoAt: ['/app/time-account-connection'],
    visible: (ctx) => ctx.hasCapability('manage_own_aire_account_link'),
    icon: Fingerprint,
    keywords: ['aire', 'time tracking', 'time tracking account', 'clock', 'account', 'connection'],
  },
];

export interface BuildNavigationContextInput {
  supportSession?: boolean;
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
  entitlesCompanyModule?: (moduleKey: string, companyId: number | null | undefined) => boolean | undefined;
  w2cCorrectionsAvailable: boolean;
  accountingHandoffAvailable?: boolean;
  remittanceQueueAvailable?: boolean;
  counts?: NavigationCounts | null;
  taxContext?: TaxPracticeContext | null;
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
    entitlesCompanyModule: input.entitlesCompanyModule ?? (() => false),
    w2cCorrectionsAvailable: input.w2cCorrectionsAvailable,
    accountingHandoffAvailable: input.accountingHandoffAvailable ?? false,
    remittanceQueueAvailable: input.remittanceQueueAvailable ?? false,
    supportSession: input.supportSession ?? false,
    counts: input.counts,
    taxContext: input.taxContext,
  };
}

export interface VisibleNavigationGroup {
  group: NavigationGroup;
  label?: string;
  entries: NavigationEntry[];
  /** Starts folded with a chevron and count. Client portal users have few links, so theirs never fold. */
  foldable: boolean;
}

export interface VisibleNavigationOptions {
  /** Include the footer account menu group (⌘K lists it; the sidebar renders it separately). */
  includeAccountMenu?: boolean;
  /** Include ⌘K-only entries. */
  includeSearchOnly?: boolean;
}

export function getVisibleNavigationGroups(
  ctx: NavigationContext,
  options: VisibleNavigationOptions = {},
): VisibleNavigationGroup[] {
  return NAVIGATION_GROUPS.flatMap((group) => {
    if (group.placement === 'account_menu' && !options.includeAccountMenu) return [];
    if (ctx.user?.role === 'tax_only' && group.section !== 'tax') return [];
    let entries = NAVIGATION_ENTRIES.filter(
      (entry) => entry.group === group.id && (options.includeSearchOnly || !entry.searchOnly) && (ctx.user?.role === 'website_editor' ? entry.id === 'company-website' : entry.visible(ctx)),
    );
    if (entries.length === 0) return [];
    if (ctx.isClient && group.id === 'time') {
      entries = entries.map((entry) => ({ ...entry, label: clientTimeLabels[entry.id] ?? entry.label, formerLabel: undefined, hint: undefined }));
    }
    const label = typeof group.label === 'function' ? group.label(ctx) : group.label;
    return [{ group, label, entries, foldable: Boolean(group.foldable) && !ctx.isClient }];
  });
}

export function getVisibleNavigationEntries(
  ctx: NavigationContext,
  options?: VisibleNavigationOptions,
): NavigationEntry[] {
  return getVisibleNavigationGroups(ctx, options).flatMap(({ entries }) => entries);
}

const normalizePath = (path: string): string => {
  const withoutQuery = path.split('?')[0] ?? path;
  const trimmed = withoutQuery.length > 1 ? withoutQuery.replace(/\/+$/, '') : withoutQuery;
  return trimmed.toLowerCase();
};

const normalizeCompanySegment = (path: string): string =>
  path.replace(/^\/companies\/(?:\d+|:companyid)(?=\/|$)/, '/companies/1');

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
  entitlesCompanyModule: () => true,
  w2cCorrectionsAvailable: false,
  accountingHandoffAvailable: false,
  remittanceQueueAvailable: false,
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
  if (normalizePath(pathname) === '/settings/audit-logs') {
    const hasCompanyFilter = Boolean(Number(new URLSearchParams(search).get('company_id')));
    return options.isAdmin && !hasCompanyFilter ? 'firm' : 'client';
  }

  return resolveNavigationEntry(pathname, search)?.scope ?? null;
}

/**
 * The first navigation entry whose page is at this URL (or under it, for `matchPrefix`
 * entries). Entries for one tab of a page (?tab=) match only on their own tab.
 */
export function resolveNavigationEntry(pathname: string, search = ''): NavigationEntry | null {
  const normalized = normalizePath(pathname);
  const normalizedCompanyPath = normalizeCompanySegment(normalized);
  const params = new URLSearchParams(search);
  const tab = params.get('tab');

  for (const entry of NAVIGATION_ENTRIES) {
    if (entry.shortcutTo) continue;
    const matchesAlsoAt =
      entry.alsoAt?.some((path) => {
        const normalizedAlsoAt = normalizePath(path);
        return (
          normalizedAlsoAt === normalized ||
          normalizeCompanySegment(normalizedAlsoAt) === normalizedCompanyPath
        );
      }) ?? false;
    if (matchesAlsoAt) {
      return entry;
    }

    if (entry.matchesTab && !entry.matchesTab(tab)) continue;
    if (entry.matchesSearch && !entry.matchesSearch(params)) continue;
    const staticPath = normalizePath(entry.href(PROBE_STATIC_CTX));
    const companyPath = normalizePath(entry.href(PROBE_COMPANY_CTX));

    if (
      normalized === staticPath ||
      normalized === companyPath ||
      normalizedCompanyPath === companyPath
    ) {
      return entry;
    }

    if (
      entry.matchPrefix &&
      (normalized.startsWith(`${staticPath}/`) || normalizedCompanyPath.startsWith(`${companyPath}/`))
    ) {
      return entry;
    }
  }

  return null;
}
