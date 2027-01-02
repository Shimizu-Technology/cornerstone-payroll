import { useCallback, useEffect, useLayoutEffect, useRef, useState, type CSSProperties, type ReactNode } from 'react';
import { Outlet, useLocation, useOutlet } from 'react-router';
import { ChevronDown, FlaskConical, Menu, Search, X } from 'lucide-react';
import { Dialog, DialogContent } from '@/components/ui/dialog';
import { DemoBadge } from '@/components/ui/demo-badge';
import { Sidebar } from './Sidebar';
import { CommandPalette } from './CommandPalette';
import { resolveNavigationEntry, resolveNavigationScope } from './navigation';
import { clientLabels, organizationClients } from '@/lib/client-switch-labels';
import { FinanceWriteNotice } from '@/components/finance/FinanceWriteNotice';
import { MajorReleaseBanner } from '@/components/release-notes/MajorReleaseBanner';
import { canWriteCompany, companyReadOnlyMessage } from '@/lib/company-write-access';
import { ViewOnlyNotice } from '@/components/client-portal/ViewOnlyNotice';
import { useOptionalEntitlements } from '@/hooks/useEntitlements';
import { PORTALS_MODULE } from '@/lib/coworker-access';
import { useClientBrandLogo } from '@/hooks/useClientBrandLogo';
import { useActivityHeartbeat } from '@/hooks/useActivityHeartbeat';
import { useW2cCorrectionsAvailability } from '@/hooks/useW2cCorrectionsAvailability';
import { useAccountingHandoffAvailability } from '@/hooks/useAccountingHandoffAvailability';
import { RemittanceQueueAvailabilityContext, useRemittanceQueueAvailability } from '@/hooks/useRemittanceQueueAvailability';
import { canViewReleaseNotes, useReleaseNotesUnread } from '@/hooks/useReleaseNotesUnread';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { ReleaseNotesUnreadProvider } from '@/contexts/ReleaseNotesUnreadContext';

import { supportToken } from '@/support/grant';
import { practicePass } from '@/support/practice';
import { useRouteScroll } from './useRouteScroll';
import { hasCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import type { TaxPracticeContext } from '@/services/tax-practice';

// A support view or practice tab keeps its bar above this layout.
const hasTopBar = Boolean(supportToken || practicePass);

const SIDEBAR_COLLAPSED_KEY = 'sidebar-collapsed';

function isEditableShortcutTarget(target: EventTarget | null) {
  if (!(target instanceof HTMLElement)) return false;
  const tagName = target.tagName.toLowerCase();
  return target.isContentEditable || tagName === 'input' || tagName === 'textarea' || tagName === 'select';
}

function MobileNavTrigger({
  expanded,
  onOpen,
  role,
}: {
  expanded: boolean;
  onOpen: () => void;
  role: string | null | undefined;
}) {
  const { hasUnread } = useReleaseNotesUnread();
  const showUnreadDot = canViewReleaseNotes(role) && hasUnread;

  return (
    <button
      type="button"
      className="relative inline-flex min-h-11 min-w-11 items-center justify-center rounded-xl border border-neutral-300 bg-white p-2 text-neutral-700 shadow-sm transition hover:bg-neutral-50"
      onClick={onOpen}
      aria-label={showUnreadDot ? 'Open navigation (unread updates)' : 'Open navigation'}
      aria-expanded={expanded}
      aria-haspopup="dialog"
    >
      <Menu className="h-5 w-5" />
      {showUnreadDot && (
        <span
          data-testid="mobile-nav-unread-dot"
          className="absolute -right-0.5 -top-0.5 h-2.5 w-2.5 rounded-full bg-primary-600 ring-2 ring-white"
          aria-hidden="true"
        />
      )}
    </button>
  );
}

/** What a view-only client login can do: messages too, where the plan has them. */
function ViewerBanner({ companyId, companyName }: { companyId: number | null; companyName: string }) {
  const { permitsCompanyModule } = useOptionalEntitlements();
  const can = permitsCompanyModule(PORTALS_MODULE, companyId) ? 'look and send messages' : 'look';
  return <ViewOnlyNotice className="mx-auto max-w-screen-2xl" message={`Your login can ${can}, but not change anything. A manager at ${companyName} can.`} />;
}

interface LayoutProps {
  children?: ReactNode;
  /** Null on a Tax page while its access check is pending or refused. */
  taxContext?: TaxPracticeContext | null;
  taxLetterDetail?: boolean;
}

export function Layout({ children, taxContext, taxLetterDetail }: LayoutProps = {}) {
  useActivityHeartbeat();
  const companyContext = useCompany();
  const { activeCompany, activeCompanyId, activeOrganizationName, activeOrganizationId, canSwitchCompany, companies } = companyContext;
  const { user, isAdmin, isClientViewer, hasCapability } = useAuth();
  const isClient = user?.role === 'client';
  const taxOnly = user?.role === 'tax_only';
  const taxPage = taxContext !== undefined;
  const canUsePayroll = !isClient && !taxOnly && hasCapability('payroll_operations');
  const w2cCorrectionsAvailable = useW2cCorrectionsAvailability(
    activeCompanyId,
    canUsePayroll,
  );
  const accountingHandoffAvailable = useAccountingHandoffAvailability(
    activeOrganizationId ?? user?.organization_id,
    canUsePayroll,
  );
  const remittanceQueueAvailable = useRemittanceQueueAvailability(
    `${user?.id}:${activeOrganizationId}`,
    canUsePayroll,
  );
  const clientLogoUrl = useClientBrandLogo(activeCompany, isClient, user?.id ?? null);
  const [failedLogoUrl, setFailedLogoUrl] = useState<string | null>(null);
  const clientLogoFailed = Boolean(clientLogoUrl) && failedLogoUrl === clientLogoUrl;
  const showClientBrand = isClient && Boolean(clientLogoUrl) && !clientLogoFailed;
  const clientBrandName = activeCompany?.brand_display_name || activeCompany?.name || 'Client portal';
  const location = useLocation();
  useRouteScroll();
  const financePage = location.pathname.startsWith('/tools/finance') || location.pathname.startsWith('/tools/invoices') || location.pathname.startsWith('/tools/expenses');
  const routeScope = resolveNavigationScope(location.pathname, location.search, { isAdmin });
  const showClientHeader = !taxPage && (routeScope !== null ? routeScope === 'client' : !financePage);
  // The phone header says what the page acts on: the client on client pages, all
  // clients on firm pages, and just you on your own account pages.
  const routeEntry = resolveNavigationEntry(location.pathname, location.search);
  const routeLabel = (taxContext !== null ? routeEntry?.label : undefined)
    ?? (taxPage ? 'Tax Practice' : isClient ? 'Client portal' : 'Cornerstone Payroll');
  const staffScopeLabel = taxPage
    ? taxContext?.organization_name ?? activeOrganizationName ?? user?.organization_name ?? 'Tax Practice'
    : financePage
    ? activeOrganizationName || 'All clients'
    : routeEntry?.phoneScopeLabel
      ? routeEntry.phoneScopeLabel
    : routeScope === 'personal'
      ? 'Just you'
      : routeScope === 'platform'
        ? 'Platform'
        : 'All clients';
  const organizationCompanies = organizationClients(companies ?? [], activeOrganizationId);
  const canSwitchFromHeader = (isAdmin && !isClient) || (canSwitchCompany && organizationCompanies.length > 1);
  const activeClientLabel = activeCompany ? clientLabels(organizationCompanies).clientLabel(activeCompany) : null;
  // Bank details and check numbers are typed here, so the header keeps saying whose they are.
  const clientCapability = routeEntry?.phoneClientCapability;
  const headerNamesClient = Boolean(clientCapability && !taxPage && activeCompany && activeClientLabel
    && hasCompanyCapability({ user, isLoading: false }, companyContext, clientCapability)
    && canWriteCompany(activeCompany, clientCapability));
  const practicePortal = activeCompany?.practice_portal === true;
  const readOnlyWorkspace = !practicePortal && !canWriteCompany(activeCompany);
  const outlet = useOutlet();
  const [mobileNavOpen, setMobileNavOpen] = useState(false);
  const pendingMobileCommand = useRef<'all' | 'companies' | null>(null);
  const [commandPaletteOpen, setCommandPaletteOpen] = useState(false);
  const [commandPaletteMode, setCommandPaletteMode] = useState<'all' | 'companies'>('all');
  const [collapsed, setCollapsed] = useState(() => {
    try { return localStorage.getItem(SIDEBAR_COLLAPSED_KEY) === 'true'; } catch { return false; }
  });
  const [displayedCompanyId, setDisplayedCompanyId] = useState(activeCompanyId);
  const [isSwitchingCompany, setIsSwitchingCompany] = useState(false);
  const isFirstCompanyRender = useRef(true);
  const displayedCompanyIdRef = useRef(activeCompanyId);

  const toggleCollapse = useCallback(() => {
    setCollapsed((prev) => {
      const next = !prev;
      try { localStorage.setItem(SIDEBAR_COLLAPSED_KEY, String(next)); } catch { /* ignore */ }
      return next;
    });
  }, []);

  const openCommandPalette = useCallback((mode: 'all' | 'companies' = 'all') => {
    if (taxOnly && mode === 'companies') return;
    if (mobileNavOpen) {
      pendingMobileCommand.current = mode;
      setMobileNavOpen(false);
      return;
    }
    setCommandPaletteMode(mode);
    setCommandPaletteOpen(true);
  }, [mobileNavOpen, taxOnly]);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        if (!document.querySelector('[data-dialog-portal]')) setCommandPaletteOpen(false);
        return;
      }

      const usesCommandModifier = event.metaKey || event.ctrlKey;
      if (!usesCommandModifier) return;

      const key = event.key.toLowerCase();
      const isKShortcut = key === 'k' || event.code === 'KeyK';
      if (event.altKey && !isKShortcut) return;

      if (isKShortcut) {
        event.preventDefault();
        event.stopPropagation();
        openCommandPalette(event.altKey ? 'companies' : 'all');
        return;
      }

      if (isEditableShortcutTarget(event.target)) return;

      if (key === 'b' && !event.shiftKey) {
        event.preventDefault();
        if (window.matchMedia('(min-width: 1024px)').matches) {
          toggleCollapse();
        } else {
          setMobileNavOpen((current) => !current);
        }
      }
    };

    document.addEventListener('keydown', onKeyDown, true);
    return () => document.removeEventListener('keydown', onKeyDown, true);
  }, [openCommandPalette, toggleCollapse]);

  useEffect(() => {
    displayedCompanyIdRef.current = displayedCompanyId;
  }, [displayedCompanyId]);

  useLayoutEffect((): void | (() => void) => {
    if (isFirstCompanyRender.current) {
      isFirstCompanyRender.current = false;
      displayedCompanyIdRef.current = activeCompanyId;
      return;
    }

    const currentDisplayedCompanyId = displayedCompanyIdRef.current;

    if (activeCompanyId == null || currentDisplayedCompanyId == null) {
      setDisplayedCompanyId(activeCompanyId);
      displayedCompanyIdRef.current = activeCompanyId;
      setIsSwitchingCompany(false);
      return;
    }

    if (activeCompanyId === currentDisplayedCompanyId) {
      const settleTimer = window.setTimeout(() => {
        setIsSwitchingCompany(false);
      }, 0);

      return () => {
        window.clearTimeout(settleTimer);
      };
    }

    setIsSwitchingCompany(true);
    setDisplayedCompanyId(activeCompanyId);
    displayedCompanyIdRef.current = activeCompanyId;

    const settleTimer = window.setTimeout(() => {
      setIsSwitchingCompany(false);
    }, 520);

    return () => {
      window.clearTimeout(settleTimer);
    };
  }, [activeCompanyId]);

  const switchingPayrollCompany = isSwitchingCompany && !taxPage;

  return (
    <ReleaseNotesUnreadProvider>
    <div
      data-testid="app-shell"
      className={`flex bg-transparent text-neutral-950 ${hasTopBar ? 'flex-1 lg:min-h-0' : 'app-shell-viewport'} ${taxPage ? 'tax-shell' : ''}`}
      style={{ '--sidebar-width': collapsed ? '4rem' : '18rem' } as CSSProperties}
    >
      <Sidebar
        className={taxPage ? 'hidden lg:flex print:hidden' : 'hidden lg:flex'}
        collapsed={collapsed}
        taxContext={taxContext}
        taxLetterDetail={taxLetterDetail}
        onToggleCollapse={toggleCollapse}
        onOpenCommandPalette={(): void => openCommandPalette('all')}
        w2cCorrectionsAvailable={w2cCorrectionsAvailable}
        accountingHandoffAvailable={accountingHandoffAvailable}
        remittanceQueueAvailable={remittanceQueueAvailable}
      />

      <div className={`relative flex min-w-0 flex-1 flex-col overflow-x-clip lg:overflow-hidden ${taxPage ? 'print:block print:overflow-visible' : ''}`}>
        <div data-app-top-bar className={`sticky z-40 flex items-center gap-2 border-b border-neutral-200/80 bg-white pb-3 pl-[calc(1rem+env(safe-area-inset-left))] pr-[calc(1rem+env(safe-area-inset-right))] lg:hidden ${taxPage ? 'print:hidden' : ''} ${hasTopBar ? 'top-(--support-bar-height,0px) pt-3' : 'top-0 pt-[calc(0.75rem+env(safe-area-inset-top))]'}`}>
          <MobileNavTrigger
            expanded={mobileNavOpen}
            onOpen={() => setMobileNavOpen(true)}
            role={user?.role}
          />
          {isClient ? (
            <div className="flex min-w-0 flex-1 items-center justify-center gap-2.5">
              {showClientBrand && clientLogoUrl && (
                <span className="flex h-8 w-8 shrink-0 items-center justify-center overflow-hidden rounded-lg border border-neutral-200 bg-white p-0.5 shadow-xs">
                  <img
                    src={clientLogoUrl}
                    alt=""
                    className="h-full w-full object-contain"
                    onError={() => setFailedLogoUrl(clientLogoUrl)}
                  />
                </span>
              )}
              <div className="min-w-0 text-center">
                <p className="truncate text-sm font-semibold tracking-tight text-neutral-900">
                  {showClientBrand ? clientBrandName : activeOrganizationName?.trim() || 'Client portal'}
                </p>
                {showClientHeader && (
                  <div className="flex items-center justify-center gap-1.5">
                    <p className="truncate text-[13px] font-medium text-primary-700">
                      {showClientBrand ? 'Client portal' : activeCompany?.name || 'Payroll workspace'}
                    </p>
                    {activeCompany?.demo && <DemoBadge />}
                  </div>
                )}
              </div>
            </div>
          ) : showClientHeader ? (
            <button
              type="button"
              data-testid="phone-header-scope"
              disabled={!canSwitchFromHeader}
              onClick={() => openCommandPalette('companies')}
              aria-label={canSwitchFromHeader ? `Working on ${activeClientLabel ?? 'a client'}. Switch client` : undefined}
              className="flex min-h-11 min-w-0 flex-1 items-center gap-2 rounded-xl px-2 text-left transition-colors enabled:hover:bg-amber-50 disabled:cursor-default"
            >
              <span className="min-w-0 flex-1">
                <span className="block text-xs font-bold uppercase tracking-wide text-amber-800">Working on</span>
                <span className="flex min-w-0 items-center gap-1.5">
                  <span className="truncate text-[15px] font-bold text-neutral-950">{activeClientLabel || 'Choose a client'}</span>
                  {activeCompany?.demo && <DemoBadge />}
                </span>
              </span>
              {canSwitchFromHeader && <ChevronDown className="h-4 w-4 shrink-0 text-neutral-600" aria-hidden="true" />}
            </button>
          ) : headerNamesClient ? (
            <div data-testid="phone-header-scope" className="min-w-0 flex-1 px-2">
              <p className="truncate text-xs font-bold uppercase tracking-wide text-amber-800">{routeLabel}</p>
              <div className="flex min-w-0 items-center gap-1.5">
                <p className="truncate text-[15px] font-bold text-neutral-950">{activeClientLabel}</p>
                {activeCompany?.demo && <DemoBadge />}
              </div>
            </div>
          ) : (
            <div data-testid="phone-header-scope" className="min-w-0 flex-1 px-2">
              {/* All clients is its own page name too; say it once. */}
              {staffScopeLabel !== routeLabel && (
                <div className="flex min-w-0 items-center gap-1.5">
                  <p className="truncate text-xs font-bold uppercase tracking-wide text-primary-700">{staffScopeLabel}</p>
                  {taxContext?.demo && <DemoBadge />}
                </div>
              )}
              <p className="truncate text-[15px] font-bold text-neutral-950">{routeLabel}</p>
            </div>
          )}
          <button
            type="button"
            onClick={() => openCommandPalette('all')}
            className="inline-flex min-h-11 shrink-0 items-center gap-1.5 rounded-xl border border-neutral-300 bg-white px-3 text-sm font-semibold text-neutral-800 shadow-sm transition hover:bg-neutral-50"
            aria-label={isClient || taxContext === null && taxOnly ? 'Find a page' : 'Find a page or client'}
          >
            <Search className="h-[18px] w-[18px]" aria-hidden="true" />
            Find
          </button>
        </div>

        <main id={taxPage ? 'main-content' : undefined} className={`relative min-w-0 flex-1 overflow-x-clip bg-neutral-50 lg:overflow-x-hidden lg:overflow-y-auto pb-[env(safe-area-inset-bottom)] pl-[env(safe-area-inset-left)] pr-[env(safe-area-inset-right)] lg:pl-0 lg:pr-0 ${taxPage ? 'print:overflow-visible' : ''}`}>
          {!taxPage && !financePage && activeCompany && (activeCompany.test_workspace ?? activeCompany.payroll_environment === 'migration_rehearsal') && (
            <div className="sticky top-(--app-sticky-top) z-20 border-b border-amber-300 bg-amber-50 px-4 py-2.5 text-amber-950 sm:px-6">
              <div className="mx-auto flex max-w-screen-2xl items-start gap-2.5 text-sm">
                <FlaskConical className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
                <div>
                  <span className="font-semibold">
                    Practice copy — {readOnlyWorkspace ? 'read-only' : 'no live payroll'}.
                  </span>{' '}
                  {practicePortal
                    ? 'You can upload files, exchange messages, and review or approve drafts here. These practice records stay separate from real clients.'
                    : readOnlyWorkspace
                    ? companyReadOnlyMessage(activeCompany)
                    : 'Changes stay in this test workspace. Payroll cannot be committed. Only VOID-marked test checks can be previewed and downloaded; real checks, payments, communications, and filing-ready actions remain blocked.'}
                  {activeCompany.migration_source_company_name && (
                    <span className="text-amber-800"> Source: {activeCompany.migration_source_company_name}.</span>
                  )}
                </div>
              </div>
            </div>
          )}
          {financePage && <FinanceWriteNotice />}
          {isClientViewer && (
            <div className="border-b border-neutral-200 bg-white px-4 py-2.5 sm:px-6">
              {/* The one place a viewer is told what their login can do; other screens say who to ask. */}
              <ViewerBanner companyId={activeCompanyId} companyName={activeCompany?.name || 'your company'} />
            </div>
          )}
          <MajorReleaseBanner className={taxPage ? 'print:hidden' : undefined} />
          <div
            className={`min-h-full transition-opacity duration-200 ease-out ${
              switchingPayrollCompany ? 'opacity-55' : 'opacity-100'
            }`}
          >
            <div key={taxPage ? 'tax' : location.pathname === '/app/client-inbox' ? `client-inbox:${activeOrganizationId ?? 'no-organization'}` : financePage ? `finance:${activeOrganizationId ?? 'no-organization'}` : displayedCompanyId ?? 'no-company'} className="min-h-full">
              <RemittanceQueueAvailabilityContext.Provider value={remittanceQueueAvailable}>
                {children ?? outlet ?? <Outlet />}
              </RemittanceQueueAvailabilityContext.Provider>
            </div>
          </div>

          <div
            className={`pointer-events-none fixed inset-x-0 bottom-0 top-(--app-sticky-top) z-[35] transition-opacity lg:absolute lg:inset-0 lg:z-10 duration-300 ${
              switchingPayrollCompany ? 'opacity-100' : 'opacity-0'
            }`}
            aria-hidden={!switchingPayrollCompany}
          >
            <div className="absolute inset-0 bg-white/38 backdrop-blur-[1.5px]" />
            <div className="absolute left-1/2 top-8 -translate-x-1/2">
              <div className="inline-flex items-center gap-3 rounded-full border border-white/80 bg-white/92 px-4 py-2 text-sm text-neutral-700 shadow-lg shadow-primary-100/40">
                <span className="h-2.5 w-2.5 animate-pulse rounded-full bg-primary-600" />
                <span>
                  Switching to <span className="font-semibold text-neutral-900">{activeCompany?.name ?? 'client'}</span>
                </span>
              </div>
            </div>
          </div>
        </main>
      </div>

      <CommandPalette
        open={commandPaletteOpen}
        onOpenChange={setCommandPaletteOpen}
        mode={commandPaletteMode}
        taxContext={taxContext}
        onModeChange={setCommandPaletteMode}
        w2cCorrectionsAvailable={w2cCorrectionsAvailable}
        accountingHandoffAvailable={accountingHandoffAvailable}
        remittanceQueueAvailable={remittanceQueueAvailable}
      />

      <Dialog open={mobileNavOpen} onOpenChange={setMobileNavOpen} placement="left" dismissOnEscape={!isClient} onAfterClose={() => {
        const mode = pendingMobileCommand.current;
        pendingMobileCommand.current = null;
        if (mode) openCommandPalette(mode);
      }}>
        <DialogContent variant="drawer" aria-label="Navigation" onKeyDown={isClient ? event => {
          // Let the company list close before its enclosing phone menu.
          if (event.key === 'Escape' && !event.defaultPrevented) {
            event.preventDefault();
            setMobileNavOpen(false);
          }
        } : undefined}>
          <Sidebar
            className="w-full"
            taxContext={taxContext}
            taxLetterDetail={taxLetterDetail}
            onNavigate={() => setMobileNavOpen(false)}
            onOpenCommandPalette={() => openCommandPalette('all')}
            w2cCorrectionsAvailable={w2cCorrectionsAvailable}
            accountingHandoffAvailable={accountingHandoffAvailable}
            remittanceQueueAvailable={remittanceQueueAvailable}
          />
          <button type="button" className="absolute right-3 top-3 z-40 inline-flex h-11 w-11 items-center justify-center rounded-full border border-neutral-200 bg-white text-neutral-700 hover:bg-neutral-100"
            onClick={() => setMobileNavOpen(false)} aria-label="Close navigation">
            <X className="h-4 w-4" />
          </button>
        </DialogContent>
      </Dialog>
    </div>
    </ReleaseNotesUnreadProvider>
  );
}
