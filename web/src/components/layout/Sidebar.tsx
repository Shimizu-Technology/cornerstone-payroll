import { usePortalCounts } from '@/hooks/usePortalCounts';
import { createPortal } from 'react-dom';
import { useEffect, useRef, useState } from 'react';
import { NavLink, useLocation, useNavigate } from 'react-router';
import {
  UserCog,
  Activity as ActivityIcon,
  ClipboardList,
  Shield,
  Building2,
  LayoutDashboard,
  Users,
  Mail,
  Building,
  CalendarDays,
  CalendarCheck,
  FileBarChart2,
  FileSpreadsheet,
  WalletCards,
  FolderOpen,
  HandCoins,
  ListPlus,
  SlidersHorizontal,
  Printer,
  Bell,
  Link2,
  Search,
  Settings,
  Wrench,
  ScanLine,
  ClipboardCheck,
  ReceiptText,
  PanelLeftClose,
  PanelLeftOpen,
  Files,
  FileWarning,
  LogOut,
  ShieldCheck,
  ArchiveRestore,
  Route,
  MessagesSquare,
  PieChart,
  Smartphone,
  ToggleRight,
  Package,
  MailCheck,
  ListChecks,
  Sparkles,
} from 'lucide-react';
import { cn } from '@/lib/utils';
import { useClientBrandLogo } from '@/hooks/useClientBrandLogo';
import { canViewReleaseNotes, useReleaseNotesUnread } from '@/hooks/useReleaseNotesUnread';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useW2cCorrectionsAvailability } from '@/hooks/useW2cCorrectionsAvailability';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useEntitlements } from '@/hooks/useEntitlements';
import { CompanySwitcher } from './CompanySwitcher';
import { OrganizationSwitcher } from './OrganizationSwitcher';
import { roleLabel } from '@/lib/role-labels';
import { platformShortcut } from '@/lib/keyboard-shortcuts';
import { FIRM_CHECKLISTS_TAB, FIRM_DEFAULTS_TAB, ORGANIZATION_PACKAGE_PATH, companyCloseoutChecklistPath, companyPackagePath, employeeAppRolloutPath, employeeAppSettingsPath, employeeAppStatusPath, employeeAppSwitchPath, employeeContactDetailsPath, employeesPath, organizationPackagePath, payrollGoLivePath, payRunsPath } from '@/lib/routes';

interface NavItem {
  name: string;
  href: string;
  icon: React.ReactNode;
  count?: number;
  /** For entries that open one tab of a page (?tab=): whether the page's current tab is this entry's. */
  matchesTab?: (tab: string | null) => boolean;
}

interface SidebarProps {
  className?: string;
  onNavigate?: () => void;
  collapsed?: boolean;
  onToggleCollapse?: () => void;
  onOpenCommandPalette?: () => void;
}

const clientNavigation: NavItem[] = [
  { name: 'Home', href: '/app', icon: <LayoutDashboard className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Client Inbox', href: '/app/client-inbox', icon: <Files className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Agency Notices', href: '/app/agency-notices', icon: <FileWarning className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Form 941-X', href: '/app/form-941x', icon: <ReceiptText className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Employees', href: '/employees', icon: <Users className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Employee app', href: '/employee-app/rollout', icon: <Smartphone className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Employee app status', href: '/employee-app/status', icon: <ClipboardCheck className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Contact Details', href: '/contact-details', icon: <Mail className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Departments', href: '/departments', icon: <Building className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Pay Periods', href: '/pay-periods', icon: <CalendarDays className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Checks & Payments', href: '/checks-payments', icon: <WalletCards className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Reports', href: '/reports', icon: <FileBarChart2 className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Year-End Filing', href: '/year-end', icon: <CalendarCheck className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'W-2c Corrections', href: '/app/w2c-corrections', icon: <ReceiptText className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Employee Loans', href: '/employee-loans', icon: <HandCoins className="h-[18px] w-[18px] shrink-0" /> },
];

const portalNavigation: NavItem[] = [
  { name: 'Dashboard', href: '/app', icon: <LayoutDashboard className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Pay period files', href: '/payroll-files', icon: <FileSpreadsheet className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Messages', href: '/messages', icon: <MessagesSquare className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Employees', href: '/employees', icon: <Users className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Employee app', href: '/employee-app/rollout', icon: <Smartphone className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Employee app status', href: '/employee-app/status', icon: <ClipboardCheck className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Contact details', href: '/contact-details', icon: <Mail className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Departments', href: '/departments', icon: <Building className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Pay periods', href: '/pay-periods', icon: <CalendarDays className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Reports', href: '/reports', icon: <FileBarChart2 className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Documents', href: '/documents', icon: <FolderOpen className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Change requests', href: '/change-requests', icon: <ClipboardCheck className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Team Access', href: '/team-access', icon: <UserCog className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Support access', href: '/support-access', icon: <ShieldCheck className="h-[18px] w-[18px] shrink-0" /> },
];

const toolsNavigation: NavItem[] = [
  { name: 'Data Migration', href: '/historical-payroll', icon: <ArchiveRestore className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Payroll Go-live', href: '/payroll-go-live', icon: <Route className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Timecard OCR', href: '/tools/timecard-ocr', icon: <ScanLine className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Transmittal Builder', href: '/tools/transmittals', icon: <ClipboardCheck className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Finance Overview', href: '/tools/finance', icon: <LayoutDashboard className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Client Profitability', href: '/reports/client-profitability', icon: <PieChart className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Invoice Center', href: '/tools/invoices', icon: <ReceiptText className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Bills & Purchases', href: '/tools/expenses', icon: <WalletCards className="h-[18px] w-[18px] shrink-0" /> },
];

const clientSettingsNavigation: NavItem[] = [
  { name: 'Sign in as', href: '/app/sign-in-as', icon: <ShieldCheck className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Standing Changes', href: '/standing-changes', icon: <ListPlus className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Time tracking account', href: '/app/aire-account-connection', icon: <Link2 className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'How this client runs', href: '/operating-profile', icon: <SlidersHorizontal className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Company package', href: '/company-package', icon: <Package className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Close-out checklist', href: '/closeout-checklist', icon: <ListChecks className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Pay Schedule', href: '/pay-schedule-settings', icon: <CalendarDays className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Employee app branding & help', href: '/employee-app', icon: <Smartphone className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Employee app switch', href: '/employee-app/switch', icon: <ToggleRight className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Schedules & work choices', href: '/timekeeping-assignments', icon: <CalendarDays className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Site kiosks', href: '/timekeeping-kiosks', icon: <Smartphone className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Shift review & corrections', href: '/timekeeping-review', icon: <ClipboardCheck className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Roles & access', href: '/timekeeping-roles-access', icon: <ShieldCheck className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Hours exports', href: '/timekeeping-workforce-exports', icon: <FileSpreadsheet className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Timekeeping activity', href: '/timekeeping-activity-history', icon: <ClipboardList className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'My Printer & Checks', href: '/check-settings', icon: <Printer className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Payroll Fields', href: '/payroll-fields', icon: <ListPlus className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Payroll Reminders', href: '/payroll-reminders', icon: <Bell className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Time Tracking Sources', href: '/time-tracking-sources', icon: <Link2 className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Review AIRE history', href: '/app/aire-history-approval', icon: <Link2 className="h-[18px] w-[18px] shrink-0" /> },
];

// Approved demo emails; shown only when the organization has a demo company.
const DEMO_ACCESS_PATH = '/settings/demo-access';
const adminNavigation: NavItem[] = [
  { name: 'Live Activity', href: '/settings/activity', icon: <ActivityIcon className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Client Management', href: '/settings/clients', icon: <Building2 className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Organization package', href: ORGANIZATION_PACKAGE_PATH, icon: <Package className="h-[18px] w-[18px] shrink-0" />,
    matchesTab: (tab) => tab !== FIRM_DEFAULTS_TAB && tab !== FIRM_CHECKLISTS_TAB },
  { name: 'Firm defaults', href: organizationPackagePath(FIRM_DEFAULTS_TAB), icon: <SlidersHorizontal className="h-[18px] w-[18px] shrink-0" />,
    matchesTab: (tab) => tab === FIRM_DEFAULTS_TAB },
  { name: 'Firm checklists', href: organizationPackagePath(FIRM_CHECKLISTS_TAB), icon: <ListChecks className="h-[18px] w-[18px] shrink-0" />,
    matchesTab: (tab) => tab === FIRM_CHECKLISTS_TAB },
  { name: 'Tax Configuration', href: '/settings/tax-config', icon: <SlidersHorizontal className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'User Management', href: '/settings/users', icon: <UserCog className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Demo access', href: DEMO_ACCESS_PATH, icon: <MailCheck className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Activity History', href: '/settings/audit-logs', icon: <ClipboardList className="h-[18px] w-[18px] shrink-0" /> },
];
const platformNavigation: NavItem[] = [
  { name: 'Organizations', href: '/settings/organizations', icon: <Building2 className="h-[18px] w-[18px] shrink-0" /> },
];
const CLIENT_MANAGEMENT_PATH = '/settings/clients';
// Organization Package entries: shown to those who manage organization modules.
const ORGANIZATION_PACKAGE_ENTRIES = [ORGANIZATION_PACKAGE_PATH, organizationPackagePath(FIRM_DEFAULTS_TAB), organizationPackagePath(FIRM_CHECKLISTS_TAB)];
// Tools that belong to the Firm Operations organization module.
const FIRM_OPERATIONS_TOOLS = ['/tools/transmittals', '/tools/finance', '/reports/client-profitability', '/tools/invoices', '/tools/expenses'];
const PORTALS_AND_HR_SETTINGS = ['/employee-app', '/employee-app/switch'];
const TIMEKEEPING_SETTINGS = [
  '/timekeeping-assignments', '/timekeeping-kiosks', '/timekeeping-review', '/timekeeping-roles-access',
  '/timekeeping-workforce-exports', '/timekeeping-activity-history',
];

const portalAdminNavigation: NavItem[] = [
  { name: 'Pay Period Files', href: '/settings/payroll-submissions', icon: <FileSpreadsheet className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Client Messages', href: '/settings/client-messages', icon: <MessagesSquare className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Client Documents', href: '/settings/client-documents', icon: <Files className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'Change Requests', href: '/settings/client-change-requests', icon: <ClipboardCheck className="h-[18px] w-[18px] shrink-0" /> },
  { name: 'To verify', href: '/verifications', icon: <ClipboardCheck className="h-[18px] w-[18px] shrink-0" /> },
];

function FloatingTooltip({ anchorRef, label, visible }: { anchorRef: React.RefObject<HTMLElement | null>; label: string; visible: boolean }) {
  const [position, setPosition] = useState<{ top: number; left: number } | null>(null);

  useEffect(() => {
    if (!visible) return;

    const updatePosition = () => {
      const anchor = anchorRef.current;
      if (!anchor) return;
      const rect = anchor.getBoundingClientRect();
      setPosition({
        top: rect.top + rect.height / 2,
        left: rect.right + 18,
      });
    };

    updatePosition();
    window.addEventListener('resize', updatePosition);
    window.addEventListener('scroll', updatePosition, true);

    return () => {
      window.removeEventListener('resize', updatePosition);
      window.removeEventListener('scroll', updatePosition, true);
    };
  }, [anchorRef, visible]);

  if (!visible || !position || typeof document === 'undefined') return null;

  return createPortal(
    <div
      className="pointer-events-none fixed z-[120] flex -translate-y-1/2 items-center"
      style={{ top: position.top, left: position.left }}
    >
      <span className="h-3 w-3 translate-x-[7px] rotate-45 rounded-[3px] bg-neutral-950 shadow-lg shadow-neutral-900/25" />
      <span className="whitespace-nowrap rounded-xl bg-neutral-950 px-3.5 py-2 text-sm font-semibold text-white shadow-2xl shadow-neutral-900/30">
        {label}
      </span>
    </div>,
    document.body
  );
}

function CollapsedNavLink({
  item,
  collapsed,
  onNavigate,
}: {
  item: NavItem;
  collapsed?: boolean;
  onNavigate?: () => void;
}) {
  const anchorRef = useRef<HTMLAnchorElement | null>(null);
  const [tooltipVisible, setTooltipVisible] = useState(false);
  const location = useLocation();
  const isContactDetailsRoute = location.pathname.endsWith('/employees/contact-details');
  // Entries for one tab of a page share its path, so only the entry for the open tab is current.
  const tabMatches = item.matchesTab?.(new URLSearchParams(location.search).get('tab')) ?? true;

  return (
    <>
      <NavLink
        ref={anchorRef}
        to={item.href}
        end={item.href === '/app' || item.href === '/reports' || (item.href.endsWith('/employees') && isContactDetailsRoute)}
        onClick={onNavigate}
        aria-current={tabMatches ? 'page' : false}
        aria-label={item.count ? `${item.name}, ${item.count} ${item.href === '/messages' ? 'unread' : 'waiting on staff'}` : item.name}
        onMouseEnter={() => setTooltipVisible(true)}
        onMouseLeave={() => setTooltipVisible(false)}
        onFocus={() => setTooltipVisible(true)}
        onBlur={() => setTooltipVisible(false)}
        className={({ isActive }) =>
          cn(
            'group relative flex min-h-11 items-center rounded-xl text-sm font-medium transition-all duration-200 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 lg:min-h-0',
            collapsed ? 'justify-center px-2 py-2.5 lg:py-2' : 'gap-3 px-3 py-2.5 lg:py-2',
            isActive && tabMatches
              ? collapsed
                ? 'bg-primary-100 text-primary-800 shadow-sm ring-1 ring-primary-300'
                : 'bg-primary-50 text-primary-700 shadow-sm ring-1 ring-primary-200'
              : collapsed
                ? 'text-neutral-600 hover:bg-primary-50 hover:text-primary-700 hover:ring-1 hover:ring-primary-200'
                : 'text-neutral-600 hover:bg-neutral-100 hover:text-neutral-900'
          )
        }
      >
        {item.icon}
        {!collapsed && <span>{item.name}</span>}
        {!!item.count && <span className={cn('rounded-full bg-primary-100 px-2 py-0.5 text-xs font-bold tabular-nums text-primary-900', collapsed ? 'absolute -right-1 -top-1' : 'ml-auto')}>{item.count > 99 ? '99+' : item.count}</span>}
      </NavLink>
      {collapsed && <FloatingTooltip anchorRef={anchorRef} label={item.name} visible={tooltipVisible} />}
    </>
  );
}

function NavSection({ items, collapsed, onNavigate }: { items: NavItem[]; collapsed?: boolean; onNavigate?: () => void }) {
  return (
    <>
      {items.map((item) => (
        <CollapsedNavLink key={item.name} item={item} collapsed={collapsed} onNavigate={onNavigate} />
      ))}
    </>
  );
}

function SectionDivider({ icon, label, collapsed }: { icon: React.ReactNode; label: string; collapsed?: boolean }) {
  return (
    <div className={cn('my-5', collapsed ? 'px-1' : 'px-2')}>
      <div className={cn(
        'flex items-center border-t border-neutral-200 pt-4',
        collapsed ? 'justify-center' : 'gap-2'
      )}>
        {icon}
        {!collapsed && (
          <span className="text-xs font-semibold text-neutral-600">
            {label}
          </span>
        )}
      </div>
    </div>
  );
}

export function Sidebar({ className, onNavigate, collapsed = false, onToggleCollapse, onOpenCommandPalette }: SidebarProps) {
  const counts = usePortalCounts();
  const { user, isAccountant, hasCapability, signOut } = useAuth();
  const { activeCompany, activeCompanyId, activeOrganizationId, canViewClientManagement, companies } = useCompany();
  const navigate = useNavigate();
  const isAdmin = user?.role === 'admin' || user?.role === 'org_admin' || user?.role === 'super_admin';
  const canManageClientConfiguration = useSelectedCompanyCapability('manage_client_configuration');
  const canManageClientAdministration = useSelectedCompanyCapability('manage_client_administration');
  const isSuperAdmin = user?.role === 'super_admin';
  const isClient = user?.role === 'client';
  const showWhatsNew = canViewReleaseNotes(user?.role);
  const { hasUnread: hasUnreadReleaseNotes } = useReleaseNotesUnread();
  const hasDemoCompany = companies?.some((company) => company.demo) ?? false;
  const w2cCorrectionsAvailable = useW2cCorrectionsAvailability(activeCompanyId, !isClient && hasCapability('payroll_operations'));
  const clientLogoUrl = useClientBrandLogo(activeCompany, isClient, user?.id ?? null);
  const [failedLogoUrl, setFailedLogoUrl] = useState<string | null>(null);
  const clientLogoFailed = Boolean(clientLogoUrl) && failedLogoUrl === clientLogoUrl;
  const showClientBrand = isClient && Boolean(clientLogoUrl) && !clientLogoFailed;
  const clientBrandName = activeCompany?.brand_display_name || activeCompany?.name || 'Cornerstone Payroll';
  const queueAvailable = (company: typeof activeCompany) => company?.active && (company.client_managed_employee_lifecycle || company.has_open_employee_verifications);
  const verificationCompany = queueAvailable(activeCompany) ? activeCompany
    : companies?.find(company => company.organization_id === (activeOrganizationId ?? user?.organization_id) && queueAvailable(company));
  const portalAdminItems = portalAdminNavigation.flatMap(item => {
    if (item.href === '/settings/client-change-requests' && !canManageClientConfiguration) return [];
    if (item.href === '/verifications') {
      return verificationCompany && hasCapability('payroll_operations') ? [{ ...item, href: `/companies/${verificationCompany.id}/verifications` }] : [];
    }
    return [item];
  });
  const collapseButtonRef = useRef<HTMLButtonElement | null>(null);
  const commandButtonRef = useRef<HTMLButtonElement | null>(null);
  const userMenuRef = useRef<HTMLDivElement | null>(null);
  const [collapseTooltipVisible, setCollapseTooltipVisible] = useState(false);
  const [commandTooltipVisible, setCommandTooltipVisible] = useState(false);
  const [userMenuOpen, setUserMenuOpen] = useState(false);
  const historicalPayrollEnabled = activeCompany?.historical_payroll_enabled === true;
  const canUsePrinterProfiles = hasCapability('use_printer_profiles');
  // /auth/me entitlements: links leave only when the plan is enforced and lacks the module.
  const { staff: staffEntitlements, permitsCompanyModule, permitsOrganizationModule } = useEntitlements();
  const visibleClientSettingsNavigation = clientSettingsNavigation.filter((item) => {
    if (PORTALS_AND_HR_SETTINGS.includes(item.href) && !permitsCompanyModule('company.portals_and_hr', activeCompanyId)) return false;
    if (TIMEKEEPING_SETTINGS.includes(item.href) && !permitsCompanyModule('company.timekeeping', activeCompanyId)) return false;
    if (item.href === '/company-package') return !!activeCompanyId && !isClient && Boolean(staffEntitlements);
    if (item.href === '/closeout-checklist') return !!activeCompanyId && !isClient && canManageClientConfiguration;
    if (item.href === '/app/aire-account-connection') return hasCapability('manage_own_aire_account_link');
    if (item.href === '/app/sign-in-as') return !!activeCompanyId && hasCapability('start_view_as');
    if (item.href === '/operating-profile') return !!activeCompanyId && hasCapability('payroll_operations');
    if (item.href === '/check-settings') return canUsePrinterProfiles;
    if (item.href === '/payroll-fields') return hasCapability('manage_payroll_fields');
    if (item.href === '/time-tracking-sources') return isAdmin;
    if (item.href === '/app/aire-history-approval') return (isAdmin || isAccountant) && hasCapability('payroll_operations');
    if (item.href === '/employee-app') return !!activeCompanyId && (isClient ? user?.client_access_level !== 'viewer' : canManageClientAdministration);
    if (item.href === '/employee-app/switch') return !!activeCompanyId && hasCapability('manage_employee_app_switch');
    if (item.href === '/timekeeping-assignments') return !!activeCompanyId && activeCompany?.demo === true && !isClient && canManageClientAdministration;
    if (item.href === '/timekeeping-kiosks') return !!activeCompanyId && activeCompany?.demo === true && !isClient && canManageClientAdministration;
    if (item.href === '/timekeeping-review') return !!activeCompanyId && activeCompany?.demo === true && !isClient && canManageClientConfiguration;
    if (item.href === '/timekeeping-roles-access') return !!activeCompanyId && activeCompany?.demo === true && !isClient && canManageClientConfiguration;
    if (item.href === '/timekeeping-workforce-exports') return !!activeCompanyId && activeCompany?.demo === true && !isClient && canManageClientConfiguration;
    if (item.href === '/timekeeping-activity-history') return !!activeCompanyId && activeCompany?.demo === true && !isClient && canManageClientConfiguration;
    if (!canManageClientConfiguration) return false;
    return true;
  }).map((item) => {
    if (item.href === '/operating-profile') return { ...item, href: `/companies/${activeCompanyId}/operating-profile` };
    if (item.href === '/company-package' && activeCompanyId) return { ...item, href: companyPackagePath(activeCompanyId) };
    if (item.href === '/closeout-checklist' && activeCompanyId) return { ...item, href: companyCloseoutChecklistPath(activeCompanyId) };
    if (item.href === '/employee-app' && activeCompanyId) return { ...item, href: employeeAppSettingsPath(activeCompanyId) };
    if (item.href === '/employee-app/switch' && activeCompanyId) return { ...item, href: employeeAppSwitchPath(activeCompanyId) };
    if (item.href === '/timekeeping-assignments' && activeCompanyId) return { ...item, href: `/companies/${activeCompanyId}/timekeeping-assignments` };
    if (item.href === '/timekeeping-kiosks' && activeCompanyId) return { ...item, href: `/companies/${activeCompanyId}/timekeeping-kiosks` };
    if (item.href === '/timekeeping-review' && activeCompanyId) return { ...item, href: `/companies/${activeCompanyId}/timekeeping-review` };
    if (item.href === '/timekeeping-roles-access' && activeCompanyId) return { ...item, href: `/companies/${activeCompanyId}/timekeeping-roles-access` };
    if (item.href === '/timekeeping-workforce-exports' && activeCompanyId) return { ...item, href: `/companies/${activeCompanyId}/timekeeping-workforce-exports` };
    if (item.href === '/timekeeping-activity-history' && activeCompanyId) return { ...item, href: `/companies/${activeCompanyId}/timekeeping-activity-history` };
    return item;
  });
  const primaryNavigation = (isClient ? portalNavigation : clientNavigation).map((item): NavItem => {
    if (item.href === '/messages') return { ...item, count: counts?.unread_count };
    if (item.href === '/app/client-inbox') return { ...item, count: counts?.waiting_count };
    if (!activeCompanyId) return item;
    if (item.href === '/employees') return { ...item, href: employeesPath(activeCompanyId) };
    if (item.href === '/contact-details') return { ...item, href: employeeContactDetailsPath(activeCompanyId) };
    if (item.href === '/pay-periods') return { ...item, href: payRunsPath(activeCompanyId) };
    if (item.href === '/employee-app/rollout') return { ...item, href: employeeAppRolloutPath(activeCompanyId) };
    if (item.href === '/employee-app/status') return { ...item, href: employeeAppStatusPath(activeCompanyId) };
    return item;
  }).filter((item) => {
    if (item.href === '/team-access') {
      return isClient && user?.client_access_level === 'manager' && activeCompany?.firm_ops_enabled === true && !activeCompany?.practice_portal;
    }
    if (item.href === '/app/agency-notices') return !isClient && hasCapability('payroll_operations');
    if (item.href === '/app/form-941x') return !isClient && hasCapability('payroll_operations') && activeCompany?.form_941x_workspace_available === true;
    if (item.href === '/app/w2c-corrections') return w2cCorrectionsAvailable;
    return item.href !== '/employee-app/rollout' && item.href !== '/employee-app/status';
  });
  const visibleToolsNavigation = toolsNavigation.filter((item) => {
    if (FIRM_OPERATIONS_TOOLS.includes(item.href) && !permitsOrganizationModule('org.firm_ops', activeOrganizationId)) return false;
    if (item.href === '/historical-payroll' || item.href === '/payroll-go-live') return historicalPayrollEnabled;
    if (item.href === '/tools/finance' || item.href === '/tools/invoices' || item.href === '/tools/expenses') return isAdmin;
    if (item.href === '/reports/client-profitability') return hasCapability('view_client_profitability');
    return true;
  }).map((item) => item.href === '/payroll-go-live' && activeCompanyId
    ? { ...item, href: payrollGoLivePath(activeCompanyId) }
    : item);

  useEffect(() => {
    if (!userMenuOpen) return;

    const handlePointerDown = (event: PointerEvent) => {
      if (!userMenuRef.current?.contains(event.target as Node)) {
        setUserMenuOpen(false);
      }
    };

    window.addEventListener('pointerdown', handlePointerDown);
    return () => window.removeEventListener('pointerdown', handlePointerDown);
  }, [userMenuOpen]);

  const handleSignOut = async () => {
    await signOut();
    setUserMenuOpen(false);
    navigate('/login', { replace: true });
  };

  return (
    <aside className={cn(
      'relative z-30 flex h-full min-h-0 flex-col border-r border-neutral-200/80 bg-white/90 backdrop-blur-sm transition-[width] duration-150 ease-in-out overflow-visible',
      collapsed ? 'w-16' : 'w-72',
      className
    )}>
      {/* Logo */}
      <div className="shrink-0 border-b border-neutral-200/70 px-3 py-3.5">
        <NavLink
          to="/app"
          onClick={onNavigate}
          aria-label="Go to payroll home"
          className={cn(
            'flex items-center rounded-2xl transition-colors hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2',
            collapsed ? 'justify-center p-1' : 'gap-3 px-3 py-1'
          )}
        >
          {showClientBrand && clientLogoUrl ? (
            <div className="flex h-10 w-10 shrink-0 items-center justify-center overflow-hidden rounded-xl border border-neutral-200 bg-white p-1 shadow-xs">
              <img
                src={clientLogoUrl}
                alt={`${clientBrandName} logo`}
                className="h-full w-full object-contain"
                onError={() => setFailedLogoUrl(clientLogoUrl)}
              />
            </div>
          ) : (
            <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-gradient-to-br from-primary-600 to-primary-800 text-white shadow-md shadow-primary-700/25">
              <span className="text-sm font-bold tracking-tight">CP</span>
            </div>
          )}
          {!collapsed && (
            <div className="min-w-0">
              <p className="truncate text-sm font-semibold tracking-tight text-neutral-900">
                {showClientBrand ? clientBrandName : 'Cornerstone Payroll'}
              </p>
              {isClient
                ? <p className="truncate text-xs font-semibold text-primary-700">Client portal</p>
                : <p className="text-xs text-neutral-600">Payroll workspace</p>}
            </div>
          )}
        </NavLink>
      </div>

      {/* Workspace selectors — hide when collapsed */}
      {!collapsed && <OrganizationSwitcher onNavigate={onNavigate} />}
      {!collapsed && <CompanySwitcher />}

      {/* Nav */}
      <nav className={cn('min-h-0 flex-1 overflow-y-auto py-3', collapsed ? 'px-2' : 'px-4')}>
        <div className="space-y-1">
          <NavSection items={primaryNavigation} collapsed={collapsed} onNavigate={onNavigate} />
        </div>

        {!isClient && (
          <>
            <SectionDivider icon={<Wrench className="h-3.5 w-3.5 text-neutral-400 shrink-0" />} label="Tools" collapsed={collapsed} />
            <div className="space-y-1.5">
              <NavSection
                items={visibleToolsNavigation}
                collapsed={collapsed}
                onNavigate={onNavigate}
              />
            </div>
          </>
        )}

        {visibleClientSettingsNavigation.length > 0 && (
          <>
            <SectionDivider icon={<Settings className="h-3.5 w-3.5 text-neutral-400 shrink-0" />} label="Settings" collapsed={collapsed} />
            <div className="space-y-1.5">
              <NavSection
                items={visibleClientSettingsNavigation}
                collapsed={collapsed}
                onNavigate={onNavigate}
              />
            </div>
          </>
        )}

        {!isClient && (
          <>
            <SectionDivider icon={<FileSpreadsheet className="h-3.5 w-3.5 text-neutral-400 shrink-0" />} label="Client Portal" collapsed={collapsed} />
            <div className="space-y-1.5">
              <NavSection
                items={portalAdminItems}
                collapsed={collapsed}
                onNavigate={onNavigate}
              />
            </div>
          </>
        )}

        {isAccountant && (
          <>
            <SectionDivider icon={<ClipboardList className="h-3.5 w-3.5 shrink-0 text-neutral-400" />} label="Activity" collapsed={collapsed} />
            <div className="space-y-1.5">
              <NavSection
                items={adminNavigation.filter((item) => item.href === '/settings/audit-logs')}
                collapsed={collapsed}
                onNavigate={onNavigate}
              />
            </div>
          </>
        )}

        {canViewClientManagement && (
          <>
            <SectionDivider icon={<Shield className="h-3.5 w-3.5 text-neutral-400 shrink-0" />} label={isAdmin ? 'Administration' : 'Clients'} collapsed={collapsed} />
            <div className="space-y-1.5">
              {isSuperAdmin && (
                <NavSection items={platformNavigation} collapsed={collapsed} onNavigate={onNavigate} />
              )}
              <NavSection
                items={isAdmin
                  // Organization admins and platform admins manage the organization package and switches.
                  ? adminNavigation.filter((item) => (!ORGANIZATION_PACKAGE_ENTRIES.includes(item.href) || hasCapability('manage_organization_modules')) &&
                    (item.href !== DEMO_ACCESS_PATH || hasDemoCompany))
                  : adminNavigation.filter((item) => item.href === CLIENT_MANAGEMENT_PATH)}
                collapsed={collapsed}
                onNavigate={onNavigate}
              />
            </div>
          </>
        )}
      </nav>

      {/* Collapse toggle + user */}
      <div className="shrink-0 space-y-1.5 border-t border-neutral-200/70 p-2.5">
        {onOpenCommandPalette && (
          <button
            ref={commandButtonRef}
            type="button"
            onClick={onOpenCommandPalette}
            onMouseEnter={() => setCommandTooltipVisible(true)}
            onMouseLeave={() => setCommandTooltipVisible(false)}
            onFocus={() => setCommandTooltipVisible(true)}
            onBlur={() => setCommandTooltipVisible(false)}
            className={cn(
              'group relative flex min-h-11 w-full min-w-11 items-center rounded-lg px-2 py-2 text-neutral-500 hover:bg-neutral-100 hover:text-neutral-700 transition-colors lg:min-h-0',
              collapsed ? 'justify-center' : 'gap-2'
            )}
            aria-label="Open command menu"
          >
            <Search className="h-4 w-4" />
            {!collapsed && (
              <>
                <span className="text-xs">Command menu</span>
                <span className="ml-auto hidden rounded-md border border-neutral-200 bg-white px-1.5 py-0.5 text-xs font-semibold text-neutral-600 group-hover:text-neutral-900 lg:inline-flex">
                  {platformShortcut('K')}
                </span>
              </>
            )}
          </button>
        )}
        {collapsed && onOpenCommandPalette && <FloatingTooltip anchorRef={commandButtonRef} label={`Command menu ${platformShortcut('K')}`} visible={commandTooltipVisible} />}
        {onToggleCollapse && (
          <button
            ref={collapseButtonRef}
            onClick={onToggleCollapse}
            onMouseEnter={() => setCollapseTooltipVisible(true)}
            onMouseLeave={() => setCollapseTooltipVisible(false)}
            onFocus={() => setCollapseTooltipVisible(true)}
            onBlur={() => setCollapseTooltipVisible(false)}
            className={cn(
              'group relative flex w-full items-center rounded-lg px-2 py-2 text-neutral-500 hover:bg-neutral-100 hover:text-neutral-700 transition-colors',
              collapsed ? 'justify-center' : 'gap-2'
            )}
            aria-label={collapsed ? 'Expand sidebar' : 'Collapse sidebar'}
          >
            {collapsed
              ? <PanelLeftOpen className="h-4 w-4" />
              : <>
                  <PanelLeftClose className="h-4 w-4" />
                  <span className="text-xs">Collapse</span>
                  <span className="ml-auto rounded-md border border-neutral-200 bg-white px-1.5 py-0.5 text-xs font-semibold text-neutral-600 group-hover:text-neutral-900">
                    {platformShortcut('B')}
                  </span>
                </>
            }
          </button>
        )}
        {collapsed && <FloatingTooltip anchorRef={collapseButtonRef} label={`Expand sidebar ${platformShortcut('B')}`} visible={collapseTooltipVisible} />}
        <div className="relative" ref={userMenuRef}>
          {userMenuOpen && (
            <div className={cn(
              'absolute z-50 overflow-hidden rounded-xl border border-neutral-200 bg-white shadow-lg',
              collapsed ? 'bottom-0 left-full ml-2 w-56' : 'bottom-full left-0 right-0 mb-2'
            )}>
              {!collapsed && (
                <div className="border-b border-neutral-100 px-4 py-3">
                  <p className="truncate text-sm font-semibold text-neutral-900">{user?.name || 'User'}</p>
                  <p className="truncate text-xs text-neutral-600">{user?.email}</p>
                  <p className="mt-1 truncate text-xs text-neutral-600">{user?.company_name}</p>
                </div>
              )}
              <NavLink
                to="/app/account-security"
                onClick={() => { setUserMenuOpen(false); onNavigate?.(); }}
                className="flex w-full items-center gap-2 px-4 py-2.5 text-left text-sm text-neutral-700 hover:bg-neutral-50"
              >
                <ShieldCheck className="h-4 w-4 shrink-0" aria-hidden="true" />
                Account &amp; security
              </NavLink>
              {showWhatsNew && (
                <NavLink
                  to="/app/whats-new"
                  onClick={() => { setUserMenuOpen(false); onNavigate?.(); }}
                  className="flex w-full items-center gap-2 px-4 py-2.5 text-left text-sm text-neutral-700 hover:bg-neutral-50"
                >
                  <Sparkles className="h-4 w-4 shrink-0" aria-hidden="true" />
                  <span className="flex-1">What&apos;s new</span>
                  {hasUnreadReleaseNotes && (
                    <>
                      <span
                        data-testid="whats-new-unread-dot"
                        className="h-2.5 w-2.5 shrink-0 rounded-full bg-primary-600"
                        aria-hidden="true"
                      />
                      {' '}
                      <span className="sr-only">(unread updates)</span>
                    </>
                  )}
                </NavLink>
              )}
              {user?.role !== 'employee' && (
                <NavLink
                  to="/app/notifications"
                  onClick={() => { setUserMenuOpen(false); onNavigate?.(); }}
                  className="flex w-full items-center gap-2 px-4 py-2.5 text-left text-sm text-neutral-700 hover:bg-neutral-50"
                >
                  <Bell className="h-4 w-4" />
                  Notifications
                </NavLink>
              )}
              <button
                type="button"
                className="flex w-full items-center gap-2 px-4 py-2.5 text-left text-sm text-danger-600 hover:bg-danger-50"
                onClick={() => void handleSignOut()}
              >
                <LogOut className="h-4 w-4" />
                Log out
              </button>
            </div>
          )}
          <button
            type="button"
            onClick={() => setUserMenuOpen((open) => !open)}
            className={cn(
              'flex w-full items-center rounded-xl border border-neutral-200/80 bg-neutral-50/70 hover:bg-neutral-100 transition-colors',
              collapsed ? 'justify-center px-1.5 py-2' : 'gap-3 px-3 py-2.5'
            )}
            aria-label={showWhatsNew && hasUnreadReleaseNotes ? 'Open account menu (unread updates)' : 'Open account menu'}
          >
            <div className="relative flex h-8 w-8 shrink-0 items-center justify-center rounded-full bg-primary-100 text-sm font-semibold text-primary-700">
              {(user?.name || 'User').charAt(0).toUpperCase()}
              {showWhatsNew && hasUnreadReleaseNotes && (
                <span
                  data-testid="account-menu-unread-dot"
                  className="absolute -right-0.5 -top-0.5 h-2.5 w-2.5 rounded-full bg-primary-600 ring-2 ring-white"
                  aria-hidden="true"
                />
              )}
            </div>
            {!collapsed && (
              <div className="min-w-0 flex-1 text-left">
                <p className="truncate text-sm font-medium text-neutral-900">{user?.name || 'User'}</p>
                <p className="truncate text-xs text-neutral-600">
                  {isClient ? (user?.client_access_level === 'viewer' ? 'Client viewer' : 'Client manager') : roleLabel(user?.role)}
                </p>
              </div>
            )}
          </button>
        </div>
      </div>
    </aside>
  );
}
