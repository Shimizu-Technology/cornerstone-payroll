import { usePortalCounts } from '@/hooks/usePortalCounts';
import { createPortal } from 'react-dom';
import { useEffect, useId, useRef, useState } from 'react';
import { Link, NavLink, useLocation, useResolvedPath } from 'react-router';
import {
  Building2,
  ChevronDown,
  Search,
  PanelLeftClose,
  PanelLeftOpen,
  LogOut,
  Smartphone,
  Timer,
  FileText,
  Ellipsis,
  Landmark,
} from 'lucide-react';
import type { TaxPracticeContext } from '@/services/tax-practice';
import { TAX_HOME_PATH } from '@/lib/tax-practice';
import { DemoBadge } from '@/components/ui/demo-badge';
import { cn } from '@/lib/utils';
import { useClientBrandLogo } from '@/hooks/useClientBrandLogo';
import { canViewReleaseNotes, useReleaseNotesUnread } from '@/hooks/useReleaseNotesUnread';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useW2cCorrectionsAvailability } from '@/hooks/useW2cCorrectionsAvailability';
import { useAccountingHandoffAvailability } from '@/hooks/useAccountingHandoffAvailability';
import { useRemittanceQueueAvailability } from '@/hooks/useRemittanceQueueAvailability';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useEntitlements } from '@/hooks/useEntitlements';
import { useSupportSession } from '@/lib/support-session';
import { useSignOutToLogin } from '@/hooks/useSignOutToLogin';
import { CompanySwitcher } from './CompanySwitcher';
import { OrganizationSwitcher } from './OrganizationSwitcher';
import { roleLabel } from '@/lib/role-labels';
import { clientLabels, organizationClients } from '@/lib/client-switch-labels';
import { useMoreBelow } from './useMoreBelow';
import { platformShortcut } from '@/lib/keyboard-shortcuts';
import { safeExternalUrl } from '@/lib/safe-url';
import {
  buildNavigationContext,
  getVisibleNavigationGroups,
  type NavigationContext,
  type VisibleNavigationGroup,
} from './navigation';

interface NavItem {
  name: string;
  href: string;
  icon: React.ReactNode;
  count?: number;
  /** A short second line that tells two similar names apart. */
  hint?: string;
  /** For entries that open one tab of a page (?tab=): whether the page's current tab is this entry's. */
  matchesTab?: (tab: string | null) => boolean;
  matchesSearch?: (params: URLSearchParams) => boolean;
  current?: boolean;
  /** Alternate URLs that open the same page, so this sidebar item stays highlighted there too. */
  alsoAt?: string[];
}

interface SidebarProps {
  className?: string;
  onNavigate?: () => void;
  collapsed?: boolean;
  onToggleCollapse?: () => void;
  onOpenCommandPalette?: () => void;
  w2cCorrectionsAvailable?: boolean;
  accountingHandoffAvailable?: boolean;
  remittanceQueueAvailable?: boolean;
  taxContext?: TaxPracticeContext | null;
  taxLetterDetail?: boolean;
}

const OPEN_GROUPS_KEY_PREFIX = 'sidebar-open-groups:';

/** The groups a person chose to keep open; closed is the default, so only opened groups are stored. */
function readOpenGroups(key: string): Set<string> {
  try {
    const parsed: unknown = JSON.parse(localStorage.getItem(key) ?? '{}');
    if (!parsed || typeof parsed !== 'object') return new Set();
    return new Set(Object.entries(parsed).filter(([, open]) => open === true).map(([groupId]) => groupId));
  } catch {
    return new Set();
  }
}

/**
 * Which foldable groups are open, remembered per user in this browser. A folded group
 * also opens by itself while you are on one of its pages; closing it there hides it
 * only until you leave that page, so later visits (a deep link, ⌘K, an in-page link)
 * still open it.
 */
interface OpenGroups {
  isOpen: (groupId: string, containsCurrentPage: boolean) => boolean;
  setGroupOpen: (groupId: string, open: boolean, containsCurrentPage: boolean) => void;
}

function useOpenGroups(userId: number | string | null | undefined, pathname: string): OpenGroups {
  const key = `${OPEN_GROUPS_KEY_PREFIX}${userId ?? 'anonymous'}`;
  const [stored, setStored] = useState(() => ({ key, open: readOpenGroups(key) }));
  const [closedHere, setClosedHere] = useState<{ groupId: string; pathname: string } | null>(null);
  // The signed-in user can arrive after the first render: read that user's choices once.
  if (stored.key !== key) setStored({ key, open: readOpenGroups(key) });
  // A close on one page lasts until you leave it; coming back later opens the group again.
  if (closedHere && closedHere.pathname !== pathname) setClosedHere(null);

  const isOpen = (groupId: string, containsCurrentPage: boolean): boolean =>
    stored.open.has(groupId) ||
    (containsCurrentPage && !(closedHere?.groupId === groupId && closedHere.pathname === pathname));

  const setGroupOpen = (groupId: string, open: boolean, containsCurrentPage: boolean): void => {
    const next = new Set(stored.open);
    if (open) next.add(groupId);
    else next.delete(groupId);
    setStored({ key, open: next });
    setClosedHere(!open && containsCurrentPage ? { groupId, pathname } : null);
    try {
      localStorage.setItem(key, JSON.stringify(Object.fromEntries([...next].map((groupId) => [groupId, true]))));
    } catch { /* ignore */ }
  };

  return { isOpen, setGroupOpen };
}

/** Links whose pages have child pages that belong to other links (Employee app branding vs. /employee-app/rollout). */
function matchesExactly(href: string): boolean {
  const path = href.split('?')[0];
  // Payments & check register has its own sidebar entry for Saved payees under it.
  return path === TAX_HOME_PATH || path === '/app' || path === '/reports' || path === '/checks-payments' || path.endsWith('/employee-app');
}

function hrefIsActive(href: string, pathname: string): boolean {
  const path = href.split('?')[0];
  if (matchesExactly(href)) return pathname === path;
  return pathname === path || pathname.startsWith(`${path}/`);
}

function matchesAlsoAt(alsoAt: string[] | undefined, pathname: string): boolean {
  if (!alsoAt?.length) return false;
  const normalized = pathname.length > 1 ? pathname.replace(/\/+$/, '').toLowerCase() : pathname.toLowerCase();
  const normalizedCompany = normalized.replace(/^\/companies\/\d+(?=\/|$)/, '/companies/1');
  return alsoAt.some((candidate) => {
    const withoutQuery = candidate.split('?')[0] ?? candidate;
    const normCandidate =
      withoutQuery.length > 1 ? withoutQuery.replace(/\/+$/, '').toLowerCase() : withoutQuery.toLowerCase();
    const normCandidateCompany = normCandidate.replace(/^\/companies\/(?:\d+|:companyid)(?=\/|$)/, '/companies/1');
    return normCandidate === normalized || normCandidateCompany === normalizedCompany;
  });
}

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
  const resolved = useResolvedPath(item.href);
  const isContactDetailsRoute = location.pathname.endsWith('/employees/contact-details');
  const end = matchesExactly(item.href) || (item.href.endsWith('/employees') && isContactDetailsRoute);
  const toPathname = resolved.pathname.toLowerCase();
  const locationPathname = location.pathname.toLowerCase();
  const endSlashPosition = toPathname !== '/' && toPathname.endsWith('/') ? toPathname.length - 1 : toPathname.length;
  const pathMatches =
    locationPathname === toPathname ||
    (!end && locationPathname.startsWith(toPathname) && locationPathname.charAt(endSlashPosition) === '/');
  // Entries for one tab of a page share its path, so only the entry for the open tab is current.
  // Entries with `alsoAt` also stay current when visiting their alternate URLs.
  const params = new URLSearchParams(location.search);
  const tabMatches = item.matchesTab?.(params.get('tab')) ?? true;
  const searchMatches = item.matchesSearch?.(params) ?? true;
  const isCurrent = item.current ?? ((pathMatches && tabMatches && searchMatches) || matchesAlsoAt(item.alsoAt, location.pathname));

  return (
    <>
      <Link
        ref={anchorRef}
        to={item.href}
        onClick={onNavigate}
        aria-current={isCurrent ? 'page' : undefined}
        aria-label={item.count ? `${item.name}, ${item.count} ${item.href === '/messages' ? 'unread' : 'waiting on staff'}` : item.name}
        onMouseEnter={() => setTooltipVisible(true)}
        onMouseLeave={() => setTooltipVisible(false)}
        onFocus={() => setTooltipVisible(true)}
        onBlur={() => setTooltipVisible(false)}
        className={cn(
          'group relative flex items-center rounded-xl text-[15px] font-medium transition-colors duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2',
          item.href === TAX_HOME_PATH || item.href.startsWith('/tax/') ? 'min-h-11' : 'min-h-[42px]',
          collapsed ? 'justify-center px-2 py-2' : 'gap-3 px-3 py-2',
          isCurrent
            ? collapsed
              ? 'bg-primary-100 text-primary-800 shadow-sm ring-1 ring-primary-300'
              : 'bg-primary-50 font-semibold text-primary-800 shadow-sm ring-1 ring-primary-200'
            : collapsed
              ? 'text-neutral-700 hover:bg-primary-50 hover:text-primary-700 hover:ring-1 hover:ring-primary-200'
              : 'text-neutral-800 hover:bg-neutral-900/5 hover:text-neutral-950'
        )}
      >
        {item.icon}
        {!collapsed && (item.hint ? (
          <span className="flex flex-col leading-tight">
            <span data-nav-label="">{item.name}</span>
            <span className="text-xs font-normal text-neutral-600">{item.hint}</span>
          </span>
        ) : <span data-nav-label="">{item.name}</span>)}
        {!!item.count && <span className={cn('rounded-full bg-primary-100 px-2 py-0.5 text-xs font-bold tabular-nums text-primary-900', collapsed ? 'absolute -right-1 -top-1' : 'ml-auto')}>{item.count > 99 ? '99+' : item.count}</span>}
      </Link>
      {collapsed && <FloatingTooltip anchorRef={anchorRef} label={item.name} visible={tooltipVisible} />}
    </>
  );
}

function toNavItems(group: VisibleNavigationGroup, navContext: NavigationContext, taxLetterDetail?: boolean): NavItem[] {
  return group.entries.map((entry) => {
    const Icon = entry.icon;
    return {
      name: entry.label,
      href: entry.href(navContext),
      icon: <Icon className="h-[18px] w-[18px] shrink-0" aria-hidden="true" />,
      count: entry.count?.(navContext),
      hint: entry.hint,
      matchesTab: entry.matchesTab,
      matchesSearch: entry.matchesSearch,
      current: taxLetterDetail && (entry.id === 'tax-letters' || entry.id === 'tax-returns')
        ? entry.id === 'tax-letters' : undefined,
      alsoAt: entry.alsoAt,
    };
  });
}

function NavGroup({
  group,
  items,
  headingStyle,
  open,
  onToggle,
  collapsed,
  onNavigate,
}: {
  group: VisibleNavigationGroup;
  items: NavItem[];
  /** Section headings (All clients, Your firm) are capitalized; groups inside the client frame are not. */
  headingStyle: 'section' | 'client';
  open: boolean;
  onToggle: () => void;
  collapsed?: boolean;
  onNavigate?: () => void;
}): React.ReactElement {
  const label = group.label ?? '';
  const linksId = useId();
  const links = (
    <div id={linksId}>
      {items.map((item) => (
        <CollapsedNavLink key={item.href + item.name} item={item} collapsed={collapsed} onNavigate={onNavigate} />
      ))}
    </div>
  );

  // The icon rail has no room for headings, so it lists every link under a divider.
  if (collapsed && group.group.id === 'tax_more') {
    return (
      <div data-nav-group={group.group.id}>
        <button type="button" aria-label={label} aria-expanded={open} aria-controls={open ? linksId : undefined}
          title={label} onClick={onToggle}
          className="flex min-h-11 w-full items-center justify-center rounded-xl text-neutral-700 hover:bg-primary-50 focus-visible:ring-2 focus-visible:ring-primary-300">
          <Ellipsis className="size-5" aria-hidden="true" />
        </button>
        {open && links}
      </div>
    );
  }
  if (collapsed) {
    return (
      <div data-nav-group={group.group.id} role="group" aria-label={label} className="border-t border-neutral-200 pt-2 first:border-t-0 first:pt-0">
        {links}
      </div>
    );
  }

  if (group.foldable) {
    return (
      <div data-nav-group={group.group.id} role="group" aria-label={label} className="pt-2">
        <button
          type="button"
          data-nav-fold
          aria-expanded={open}
          aria-controls={open ? linksId : undefined}
          onClick={onToggle}
          className="flex min-h-11 w-full items-center gap-2 rounded-xl border border-neutral-300 bg-white px-3 text-left text-[13px] font-bold uppercase tracking-wide text-neutral-800 transition-colors hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
        >
          <ChevronDown className={cn('h-4 w-4 shrink-0 motion-safe:transition-transform', !open && '-rotate-90')} aria-hidden="true" />
          <span className="min-w-0 flex-1">{label}</span>{' '}
          <span className="rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-semibold normal-case tracking-normal tabular-nums text-neutral-700">
            {items.length}<span className="sr-only">{items.length === 1 ? ' link' : ' links'}</span>
          </span>
        </button>
        {open && <div className="pt-2">{links}</div>}
      </div>
    );
  }

  return (
    <div data-nav-group={group.group.id} role="group" aria-label={label}>
      <p className={cn(
        'px-3 text-neutral-700',
        headingStyle === 'section'
          ? 'pb-1.5 pt-4 text-[13px] font-bold uppercase tracking-wide'
          : 'pb-1 pt-3 text-sm font-bold'
      )}>
        {label}
      </p>
      {links}
    </div>
  );
}

// Tax's existing server-sent time links may use HTTP or HTTPS.
function safeTaxTimeUrl(value: string | null | undefined): string | null {
  if (!value?.trim()) return null;
  try {
    const url = new URL(value);
    return url.protocol === 'https:' || url.protocol === 'http:' ? url.toString() : null;
  } catch {
    return null;
  }
}

export function Sidebar({ className, onNavigate, collapsed = false, onToggleCollapse, onOpenCommandPalette, w2cCorrectionsAvailable: w2cCorrectionsAvailableProp, accountingHandoffAvailable: accountingHandoffAvailableProp, remittanceQueueAvailable: remittanceQueueAvailableProp, taxContext, taxLetterDetail }: SidebarProps) {
  const counts = usePortalCounts();
  const { user, isAdmin, isAccountant, hasCapability } = useAuth();
  const employeeAppUrl = safeExternalUrl(user?.employee_app_url);
  const timeEntryUrl = safeExternalUrl(user?.time_entry_url);
  const taxTimeUrl = taxContext && (safeTaxTimeUrl(user?.time_entry_url) ?? safeTaxTimeUrl(user?.employee_app_url));
  // Empty in a support view (AuthContext), so View-As never offers the switch.
  const taxPortals = user?.tax_portal_workspaces ?? [];
  const { activeCompany, activeCompanyId, activeOrganizationId, activeOrganizationName, canViewClientManagement, companies, organizations = [] } = useCompany();
  const location = useLocation();
  const canManageClientConfiguration = useSelectedCompanyCapability('manage_client_configuration');
  const canManageClientAdministration = useSelectedCompanyCapability('manage_client_administration');
  const isClient = user?.role === 'client';
  const taxOnly = user?.role === 'tax_only';
  const taxPage = taxContext !== undefined;
  const costingUrl = taxOnly ? null : timeEntryUrl;
  const accountEmployeeAppUrl = taxPage && costingUrl === employeeAppUrl ? null : employeeAppUrl;
  const sharedTaxTimeUrl = safeExternalUrl(taxTimeUrl);
  const taxTimeLink = sharedTaxTimeUrl && (sharedTaxTimeUrl === accountEmployeeAppUrl || sharedTaxTimeUrl === costingUrl)
    ? null : taxTimeUrl;
  const canSwitchOrganization = user?.role === 'super_admin' && organizations.length > 1;
  const taxRole = taxContext ? (taxContext.tax_role === 'admin' ? 'Tax admin' : 'Tax staff') : null;
  const findLabel = isClient || taxOnly && !taxContext ? 'Find a page' : 'Find a page or client';
  const showWhatsNew = canViewReleaseNotes(user?.role);
  const { hasUnread: hasUnreadReleaseNotes } = useReleaseNotesUnread();
  const fetchedW2cCorrectionsAvailable = useW2cCorrectionsAvailability(
    activeCompanyId,
    w2cCorrectionsAvailableProp === undefined && !isClient && hasCapability('payroll_operations'),
  );
  const w2cCorrectionsAvailable = w2cCorrectionsAvailableProp ?? fetchedW2cCorrectionsAvailable;
  const fetchedAccountingHandoffAvailable = useAccountingHandoffAvailability(
    activeOrganizationId ?? user?.organization_id,
    accountingHandoffAvailableProp === undefined && !isClient && hasCapability('payroll_operations'),
  );
  const accountingHandoffAvailable = accountingHandoffAvailableProp ?? fetchedAccountingHandoffAvailable;
  const fetchedRemittanceQueueAvailable = useRemittanceQueueAvailability(
    `${user?.id}:${activeOrganizationId}`,
    remittanceQueueAvailableProp === undefined && !isClient && hasCapability('payroll_operations'),
  );
  const remittanceQueueAvailable = remittanceQueueAvailableProp ?? fetchedRemittanceQueueAvailable;
  const clientLogoUrl = useClientBrandLogo(activeCompany, isClient, user?.id ?? null);
  const [failedLogoUrl, setFailedLogoUrl] = useState<string | null>(null);
  const clientLogoFailed = Boolean(clientLogoUrl) && failedLogoUrl === clientLogoUrl;
  const showClientBrand = isClient && Boolean(clientLogoUrl) && !clientLogoFailed;
  const clientBrandName = activeCompany?.brand_display_name || activeCompany?.name || 'Client portal';
  const expandButtonRef = useRef<HTMLButtonElement | null>(null);
  const commandButtonRef = useRef<HTMLButtonElement | null>(null);
  const userMenuRef = useRef<HTMLDivElement | null>(null);
  const navRef = useRef<HTMLElement | null>(null);
  // The tag is about 70px: a menu box under 240px gets none rather than one that covers what's focused.
  const moreBelow = useMoreBelow(navRef, [collapsed], { minHeight: 240 });
  const [expandTooltipVisible, setExpandTooltipVisible] = useState(false);
  const [commandTooltipVisible, setCommandTooltipVisible] = useState(false);
  const [userMenuOpen, setUserMenuOpen] = useState(false);
  const { isOpen: isGroupOpen, setGroupOpen } = useOpenGroups(user?.id, location.pathname);
  // /auth/me entitlements: links leave only when the plan is enforced and lacks the module.
  const { staff: staffEntitlements, permitsCompanyModule, permitsOrganizationModule, entitlesCompanyModule } = useEntitlements();
  // Sign in as or View As: pages that only send for the client stay out of the menu and Find.
  const supportSession = useSupportSession();
  const navContext = buildNavigationContext({
    user,
    isAccountant,
    hasCapability,
    canManageClientConfiguration,
    canManageClientAdministration,
    canViewClientManagement,
    activeCompany,
    activeCompanyId,
    activeOrganizationId,
    companies,
    staffEntitlements,
    permitsCompanyModule,
    permitsOrganizationModule,
    entitlesCompanyModule,
    w2cCorrectionsAvailable,
    accountingHandoffAvailable,
    remittanceQueueAvailable,
    supportSession,
    counts,
    taxContext,
  });
  const navigationGroups = getVisibleNavigationGroups(navContext, { includeAccountMenu: true });
  const sidebarGroups = navigationGroups.filter(({ group }) => group.placement !== 'account_menu');
  const accountEntries = navigationGroups.find(({ group }) => group.placement === 'account_menu')?.entries ?? [];
  const taxGroups = sidebarGroups.filter(({ group }) => group.section === 'tax');
  const allClientsGroups = sidebarGroups.filter(({ group }) => group.section === 'all_clients');
  const clientGroups = sidebarGroups.filter(({ group }) => group.section === 'client');
  const firmGroups = sidebarGroups.filter(({ group }) => group.section === 'firm');
  const payrollClientLabel = taxPage && activeCompany
    ? clientLabels(organizationClients(companies ?? [], activeOrganizationId)).clientLabel(activeCompany)
    : 'Choose a client';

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

  const handleSignOut = useSignOutToLogin();

  const renderGroup = (group: VisibleNavigationGroup, headingStyle: 'section' | 'client'): React.ReactNode => {
    const items = toNavItems(group, navContext, taxLetterDetail);
    const containsCurrentPage = items.some(
      (item) => hrefIsActive(item.href, location.pathname) || matchesAlsoAt(item.alsoAt, location.pathname),
    );
    const open = !group.foldable || isGroupOpen(group.group.id, containsCurrentPage);
    return (
      <NavGroup
        key={group.group.id}
        group={group}
        items={items}
        headingStyle={headingStyle}
        open={open}
        onToggle={() => setGroupOpen(group.group.id, !open, containsCurrentPage)}
        collapsed={collapsed}
        onNavigate={onNavigate}
      />
    );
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
          to={taxOnly ? TAX_HOME_PATH : "/app"}
          onClick={onNavigate}
          aria-label={taxOnly ? "Go to Tax Home" : "Go to payroll home"}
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
              {taxOnly ? <Landmark className="size-5" aria-hidden="true" /> : isClient ? <Building2 className="size-5" aria-hidden="true" /> : <span className="text-sm font-bold tracking-tight">CP</span>}
            </div>
          )}
          {!collapsed && (
            <div className="min-w-0">
              <p className="truncate text-sm font-semibold tracking-tight text-neutral-900">
                {isClient ? (showClientBrand ? clientBrandName : activeOrganizationName?.trim() || 'Client portal') : taxOnly ? 'Tax Practice' : 'Cornerstone Payroll'}
              </p>
              {isClient
                ? (showClientBrand || activeOrganizationName?.trim()) && <p className="truncate text-xs font-semibold text-primary-700">Client portal</p>
                : taxPage ? (
                  <span className="flex min-w-0 items-center gap-1.5 text-xs text-neutral-600">
                    <span className="truncate">{taxContext?.organization_name ?? activeOrganizationName ?? user?.organization_name}</span>
                    {taxContext?.demo && <DemoBadge />}
                  </span>
                ) : <p className="text-xs text-neutral-600">Payroll workspace</p>}
            </div>
          )}
        </NavLink>
      </div>

      {/* Organization — hide when collapsed */}
      {!collapsed && !taxOnly && (!taxPage || canSwitchOrganization) && <OrganizationSwitcher onNavigate={onNavigate} />}

      {/* Show menu (icon rail) and Find a page or client */}
      <div className={cn('shrink-0 space-y-2 border-b border-neutral-200/70', collapsed ? 'px-2 py-2.5' : 'px-3 py-3')}>
        {collapsed && onToggleCollapse && (
          <>
            <button
              ref={expandButtonRef}
              type="button"
              onClick={onToggleCollapse}
              onMouseEnter={() => setExpandTooltipVisible(true)}
              onMouseLeave={() => setExpandTooltipVisible(false)}
              onFocus={() => setExpandTooltipVisible(true)}
              onBlur={() => setExpandTooltipVisible(false)}
              className="flex min-h-11 w-full items-center justify-center rounded-xl bg-primary-700 text-white shadow-sm transition-colors hover:bg-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2"
              aria-label="Show menu"
            >
              <PanelLeftOpen className="h-5 w-5" aria-hidden="true" />
            </button>
            <FloatingTooltip anchorRef={expandButtonRef} label={`Show menu ${platformShortcut('B')}`} visible={expandTooltipVisible} />
          </>
        )}
        {onOpenCommandPalette && (
          <>
            <button
              ref={commandButtonRef}
              type="button"
              onClick={onOpenCommandPalette}
              onMouseEnter={() => setCommandTooltipVisible(true)}
              onMouseLeave={() => setCommandTooltipVisible(false)}
              onFocus={() => setCommandTooltipVisible(true)}
              onBlur={() => setCommandTooltipVisible(false)}
              className={cn(
                'group flex min-h-11 w-full items-center rounded-xl border border-neutral-300 bg-neutral-50 text-[15px] font-medium text-neutral-900 shadow-xs transition-colors hover:border-neutral-400 hover:bg-white focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2',
                collapsed ? 'justify-center px-2' : 'gap-2.5 px-3'
              )}
              aria-label={collapsed ? findLabel : undefined}
            >
              <Search className="h-[18px] w-[18px] shrink-0 text-neutral-700" aria-hidden="true" />
              {!collapsed && (
                <>
                  <span>{findLabel}…</span>
                  <span className="ml-auto hidden rounded-md border border-neutral-200 bg-white px-1.5 py-0.5 text-xs font-semibold text-neutral-600 lg:inline-flex" aria-hidden="true">
                    {platformShortcut('K')}
                  </span>
                </>
              )}
            </button>
            {collapsed && <FloatingTooltip anchorRef={commandButtonRef} label={`${findLabel} ${platformShortcut('K')}`} visible={commandTooltipVisible} />}
          </>
        )}
      </div>

      {/* Nav: all clients, then the selected client's frame, then the firm */}
      {/* While "More below" shows, scroll-padding keeps a link keyboard focus scrolls to clear of it. */}
      <nav ref={navRef} aria-label="Main menu" className={cn('relative min-h-0 flex-1 overflow-y-auto', moreBelow && 'scroll-pb-24', collapsed ? 'space-y-2 px-2 pt-2' : 'px-3 pt-1')}>
        {taxGroups.map((group) => renderGroup(group, 'section'))}
        {allClientsGroups.map((group) => renderGroup(group, 'section'))}

        {clientGroups.length > 0 && (taxPage && !collapsed ? (
          <details data-nav-section="client" className="group/payroll mt-3 rounded-xl border border-amber-200 bg-amber-50/70">
            <summary className="flex min-h-11 cursor-pointer list-none items-center gap-2 rounded-xl px-3 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 [&::-webkit-details-marker]:hidden">
              <span className="shrink-0 text-xs font-semibold text-amber-800">Payroll client</span>
              <span className="min-w-0 flex-1 truncate text-sm font-semibold text-neutral-950">{payrollClientLabel}</span>
              <ChevronDown className="size-4 shrink-0 text-neutral-700 group-open/payroll:rotate-180" aria-hidden="true" />
            </summary>
            <div className="px-1.5 pb-2">
              <CompanySwitcher onNavigate={onNavigate} canAddClient={isAdmin} />
              {clientGroups.map((group) => renderGroup(group, 'client'))}
            </div>
          </details>
        ) : (
          <section
            data-nav-section="client"
            aria-label={activeCompany ? `Working on ${activeCompany.name}` : 'Selected client'}
            className={cn(
              collapsed
                ? 'space-y-2 rounded-xl border-l-4 border-amber-300 pl-1'
                : 'mt-3 rounded-2xl border-2 border-amber-200 bg-amber-50/70 px-1.5 pb-2'
            )}
          >
            {!collapsed && <CompanySwitcher isClient={isClient} onNavigate={onNavigate} canAddClient={isAdmin && !isClient} />}
            {!collapsed && !isClient && !activeCompany && (
              <p className="px-3 pb-1 pt-2 text-sm text-neutral-700">Choose a client to see its payroll and people.</p>
            )}
            {clientGroups.map((group) => renderGroup(group, 'client'))}
          </section>
        ))}

        {firmGroups.length > 0 && (
          <div className={cn(!collapsed && 'mt-3')}>
            {firmGroups.map((group) => renderGroup(group, 'section'))}
          </div>
        )}
        {/* The menu's bottom space, as an element: padding on the box would hold the tag above its bottom edge. */}
        <div aria-hidden="true" className="h-4" />
        {moreBelow && (
          // A sign the menu goes on. Keyboard and screen reader users already
          // reach every link (focus scrolls it into view, clear of this tag),
          // so this is for a mouse or finger and stays out of the tab order.
          // It takes no height, so it never counts as more menu to scroll to.
          // On the right, so the link beside it can still be read and tapped.
          <div className={cn('pointer-events-none sticky bottom-0 z-10 h-0', collapsed ? '-mx-2' : '-mx-3')}>
            <div className={cn('absolute inset-x-0 bottom-0 flex bg-gradient-to-t from-white via-white/70 to-transparent pb-2 pt-6', collapsed ? 'justify-center' : 'justify-end pr-2')} data-menu-more-below>
            <button type="button" tabIndex={-1} aria-hidden="true"
              onClick={() => navRef.current?.scrollBy({ top: Math.round(navRef.current.clientHeight * 0.7), behavior: 'smooth' })}
              className="pointer-events-auto inline-flex min-h-9 items-center gap-1 rounded-full border border-neutral-300 bg-white px-3 text-xs font-semibold text-neutral-800 shadow-sm hover:bg-neutral-50">
              <ChevronDown className="h-4 w-4" aria-hidden="true" />{!collapsed && 'More below'}
            </button>
            </div>
          </div>
        )}
      </nav>

      {/* Hide menu + account */}
      <div className="shrink-0 space-y-1.5 border-t border-neutral-200/70 p-2.5">
        {onToggleCollapse && !collapsed && (
          <button
            type="button"
            onClick={onToggleCollapse}
            className="group relative flex min-h-11 w-full items-center gap-2.5 rounded-xl px-3 text-sm font-medium text-neutral-700 transition-colors hover:bg-neutral-100 hover:text-neutral-900"
          >
            <PanelLeftClose className="h-[18px] w-[18px]" aria-hidden="true" />
            <span>Hide menu</span>
            <span className="ml-auto rounded-md border border-neutral-200 bg-white px-1.5 py-0.5 text-xs font-semibold text-neutral-600 group-hover:text-neutral-900" aria-hidden="true">
              {platformShortcut('B')}
            </span>
          </button>
        )}
        <div className="relative" ref={userMenuRef}>
          {userMenuOpen && (
            <div data-testid="account-menu" className={cn(
              // Opens upward from your name; on a short screen it scrolls rather than running off the top.
              'absolute z-50 overflow-y-auto overscroll-contain rounded-xl border border-neutral-200 bg-white shadow-lg',
              collapsed ? 'bottom-0 left-full ml-2 max-h-[calc(100dvh-2rem)] w-64' : 'bottom-full left-0 right-0 mb-2 max-h-[calc(100dvh-10rem)]'
            )}>
              {!collapsed && (
                <div className="border-b border-neutral-100 px-4 py-3">
                  <p className="truncate text-sm font-semibold text-neutral-900">{user?.name || 'User'}</p>
                  <p className="truncate text-xs text-neutral-600">{user?.email}</p>
                  <p className="mt-1 truncate text-xs text-neutral-600">{user?.company_name}</p>
                </div>
              )}
              {accountEntries.map((entry) => {
                const Icon = entry.icon;
                const showUnread = entry.id === 'whats-new' && showWhatsNew && hasUnreadReleaseNotes;
                return (
                  <NavLink
                    key={entry.id}
                    to={entry.href(navContext)}
                    onClick={() => { setUserMenuOpen(false); onNavigate?.(); }}
                    className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-neutral-800 hover:bg-neutral-50"
                  >
                    <Icon className="h-4 w-4 shrink-0" aria-hidden="true" />
                    <span className="flex-1">{entry.label}</span>
                    {showUnread && (
                      <>
                        <span
                          data-testid="whats-new-unread-pill"
                          className="inline-flex items-center rounded-full bg-primary-100 px-2.5 py-0.5 text-[15px] font-semibold text-primary-800"
                          aria-hidden="true"
                        >
                          New
                        </span>
                        {' '}
                        <span className="sr-only">(unread updates)</span>
                      </>
                    )}
                  </NavLink>
                );
              })}
              {/* View switch for a login with more than one role (p2.01). Each destination checks its own access. */}
              {accountEmployeeAppUrl && (
                <a
                  href={accountEmployeeAppUrl}
                  className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-neutral-800 hover:bg-neutral-50"
                >
                  <Smartphone className="h-4 w-4 shrink-0" aria-hidden="true" />
                  My employee app
                </a>
              )}
              {taxTimeLink && (
                <a href={taxTimeLink} className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-sm text-neutral-800 hover:bg-neutral-50">
                  <Timer className="h-4 w-4 shrink-0" aria-hidden="true" />
                  Log my time
                </a>
              )}
              {costingUrl && (
                <a
                  href={costingUrl}
                  title="Record time for client costing. It isn't paid time."
                  className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-neutral-800 hover:bg-neutral-50"
                >
                  <Timer className="h-4 w-4 shrink-0" aria-hidden="true" />
                  <span className="flex min-w-0 flex-col">
                    <span>Time for costing</span>
                    <span className="text-xs text-neutral-600">Not paid time</span>
                  </span>
                </a>
              )}
              {taxPortals.map((portal) => (
                <a
                  key={portal.organization_id}
                  href={portal.portal_url}
                  className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-neutral-800 hover:bg-neutral-50"
                >
                  <FileText className="h-4 w-4 shrink-0" aria-hidden="true" />
                  <span className="flex min-w-0 flex-col">
                    <span>My tax portal</span>
                    <span className="truncate text-xs text-neutral-600">{portal.organization_name}</span>
                  </span>
                </a>
              ))}
              <button
                type="button"
                className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-danger-600 hover:bg-danger-50"
                onClick={() => void handleSignOut()}
              >
                <LogOut className="h-4 w-4" aria-hidden="true" />
                {taxOnly ? 'Sign out' : 'Log out'}
              </button>
            </div>
          )}
          <button
            type="button"
            onClick={() => setUserMenuOpen((open) => !open)}
            aria-expanded={userMenuOpen}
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
                <p className="truncate text-sm font-semibold text-neutral-900">{user?.name || 'User'}</p>
                <p className="truncate text-[13px] text-neutral-700">
                  {taxRole ?? (isClient ? (user?.client_access_level === 'viewer' ? 'Client viewer' : 'Client manager') : roleLabel(user?.role))}
                </p>
              </div>
            )}
          </button>
        </div>
      </div>
    </aside>
  );
}
