import { usePortalCounts } from '@/hooks/usePortalCounts';
import { createPortal } from 'react-dom';
import { Fragment, useEffect, useRef, useState } from 'react';
import { NavLink, useLocation, useNavigate } from 'react-router';
import {
  Bell,
  Search,
  PanelLeftClose,
  PanelLeftOpen,
  LogOut,
  ShieldCheck,
  Smartphone,
  Sparkles,
  Timer,
} from 'lucide-react';
import { cn } from '@/lib/utils';
import { useClientBrandLogo } from '@/hooks/useClientBrandLogo';
import { canViewReleaseNotes, useReleaseNotesUnread } from '@/hooks/useReleaseNotesUnread';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useW2cCorrectionsAvailability } from '@/hooks/useW2cCorrectionsAvailability';
import { useAccountingHandoffAvailability } from '@/hooks/useAccountingHandoffAvailability';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useEntitlements } from '@/hooks/useEntitlements';
import { CompanySwitcher } from './CompanySwitcher';
import { OrganizationSwitcher } from './OrganizationSwitcher';
import { roleLabel } from '@/lib/role-labels';
import { platformShortcut } from '@/lib/keyboard-shortcuts';
import { safeExternalUrl } from '@/lib/safe-url';
import { buildNavigationContext, getVisibleNavigationGroups } from './navigation';

interface NavItem {
  name: string;
  href: string;
  icon: React.ReactNode;
  count?: number;
  /** A short second line that tells two similar names apart. */
  hint?: string;
  /** For entries that open one tab of a page (?tab=): whether the page's current tab is this entry's. */
  matchesTab?: (tab: string | null) => boolean;
}

interface SidebarProps {
  className?: string;
  onNavigate?: () => void;
  collapsed?: boolean;
  onToggleCollapse?: () => void;
  onOpenCommandPalette?: () => void;
  w2cCorrectionsAvailable?: boolean;
  accountingHandoffAvailable?: boolean;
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
        {!collapsed && (item.hint ? (
          <span className="flex flex-col leading-tight">
            <span data-nav-label="">{item.name}</span>
            <span className="text-[11px] font-normal text-neutral-500">{item.hint}</span>
          </span>
        ) : <span data-nav-label="">{item.name}</span>)}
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

export function Sidebar({ className, onNavigate, collapsed = false, onToggleCollapse, onOpenCommandPalette, w2cCorrectionsAvailable: w2cCorrectionsAvailableProp, accountingHandoffAvailable: accountingHandoffAvailableProp }: SidebarProps) {
  const counts = usePortalCounts();
  const { user, isAccountant, hasCapability, signOut } = useAuth();
  const employeeAppUrl = safeExternalUrl(user?.employee_app_url);
  const timeEntryUrl = safeExternalUrl(user?.time_entry_url);
  const { activeCompany, activeCompanyId, activeOrganizationId, canViewClientManagement, companies } = useCompany();
  const navigate = useNavigate();
  const canManageClientConfiguration = useSelectedCompanyCapability('manage_client_configuration');
  const canManageClientAdministration = useSelectedCompanyCapability('manage_client_administration');
  const isClient = user?.role === 'client';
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
  const clientLogoUrl = useClientBrandLogo(activeCompany, isClient, user?.id ?? null);
  const [failedLogoUrl, setFailedLogoUrl] = useState<string | null>(null);
  const clientLogoFailed = Boolean(clientLogoUrl) && failedLogoUrl === clientLogoUrl;
  const showClientBrand = isClient && Boolean(clientLogoUrl) && !clientLogoFailed;
  const clientBrandName = activeCompany?.brand_display_name || activeCompany?.name || 'Cornerstone Payroll';
  const collapseButtonRef = useRef<HTMLButtonElement | null>(null);
  const commandButtonRef = useRef<HTMLButtonElement | null>(null);
  const userMenuRef = useRef<HTMLDivElement | null>(null);
  const [collapseTooltipVisible, setCollapseTooltipVisible] = useState(false);
  const [commandTooltipVisible, setCommandTooltipVisible] = useState(false);
  const [userMenuOpen, setUserMenuOpen] = useState(false);
  // /auth/me entitlements: links leave only when the plan is enforced and lacks the module.
  const { staff: staffEntitlements, permitsCompanyModule, permitsOrganizationModule } = useEntitlements();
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
    w2cCorrectionsAvailable,
    accountingHandoffAvailable,
    counts,
  });
  const navigationGroups = getVisibleNavigationGroups(navContext);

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
        {navigationGroups.map(({ group, label, entries }) => {
          const items: NavItem[] = entries.map((entry) => {
            const Icon = entry.icon;
            return {
              name: entry.label,
              href: entry.href(navContext),
              icon: <Icon className="h-[18px] w-[18px] shrink-0" />,
              count: entry.count?.(navContext),
              hint: entry.hint,
              matchesTab: entry.matchesTab,
            };
          });
          const GroupIcon = group.icon;

          if (!label || !GroupIcon) {
            return (
              <div key={group.id} className="space-y-1">
                <NavSection items={items} collapsed={collapsed} onNavigate={onNavigate} />
              </div>
            );
          }

          return (
            <Fragment key={group.id}>
              <SectionDivider icon={<GroupIcon className="h-3.5 w-3.5 shrink-0 text-neutral-400" />} label={label} collapsed={collapsed} />
              <div className="space-y-1.5">
                <NavSection items={items} collapsed={collapsed} onNavigate={onNavigate} />
              </div>
            </Fragment>
          );
        })}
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
                className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-neutral-700 hover:bg-neutral-50"
              >
                <ShieldCheck className="h-4 w-4 shrink-0" aria-hidden="true" />
                Account &amp; security
              </NavLink>
              {/* View switch for a login with more than one role (p2.01). Each destination checks its own access. */}
              {employeeAppUrl && (
                <a
                  href={employeeAppUrl}
                  className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-neutral-700 hover:bg-neutral-50"
                >
                  <Smartphone className="h-4 w-4 shrink-0" aria-hidden="true" />
                  My employee app
                </a>
              )}
              {timeEntryUrl && (
                <a
                  href={timeEntryUrl}
                  title="Record time for client costing. It isn't paid time."
                  className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-neutral-700 hover:bg-neutral-50"
                >
                  <Timer className="h-4 w-4 shrink-0" aria-hidden="true" />
                  <span className="flex min-w-0 flex-col">
                    <span>Time for costing</span>
                    <span className="text-xs text-neutral-600">Not paid time</span>
                  </span>
                </a>
              )}
              {showWhatsNew && (
                <NavLink
                  to="/app/whats-new"
                  onClick={() => { setUserMenuOpen(false); onNavigate?.(); }}
                  className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-neutral-700 hover:bg-neutral-50"
                >
                  <Sparkles className="h-4 w-4 shrink-0" aria-hidden="true" />
                  <span className="flex-1">What&apos;s new</span>
                  {hasUnreadReleaseNotes && (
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
              )}
              {user?.role !== 'employee' && (
                <NavLink
                  to="/app/notifications"
                  onClick={() => { setUserMenuOpen(false); onNavigate?.(); }}
                  className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-neutral-700 hover:bg-neutral-50"
                >
                  <Bell className="h-4 w-4" />
                  Notifications
                </NavLink>
              )}
              <button
                type="button"
                className="flex min-h-11 w-full items-center gap-2 px-4 py-2.5 text-left text-[15px] text-danger-600 hover:bg-danger-50"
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
