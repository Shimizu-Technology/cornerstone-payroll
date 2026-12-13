import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { Link, Navigate, Outlet, useLocation } from 'react-router';
import {
  ArrowLeft, CalendarCheck, ClipboardList, Clock, FileSpreadsheet, FileStack, Home, Inbox, Landmark, ListOrdered, LogOut, ScrollText, Send, Settings2, SlidersHorizontal, Tags,
  Users,
} from 'lucide-react';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { WorkspaceTabs, type WorkspaceTab } from '@/components/records/WorkspaceTabs';
import { DemoBadge } from '@/components/ui/demo-badge';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useSignOutToLogin } from '@/hooks/useSignOutToLogin';
import { ApiError } from '@/services/api';
import { supportToken } from '@/support/grant';
import { taxPracticeApi, type TaxPracticeContext } from '@/services/tax-practice';
import {
  localTaxAccessProblem, supportViewProblem, taxAccessProblem, TAX_AUDIT_LOG_PATH, TAX_CLIENTS_PATH, TAX_DAILY_TASKS_PATH, TAX_HOME_PATH,
  TAX_IMPORT_PATH, TAX_OPERATIONS_PATH, TAX_RETURNS_PATH, TAX_SERVICE_TYPES_PATH, TAX_SETTINGS_PATH, TAX_STAGES_PATH, TAX_TRANSMITTALS_PATH,
  taxSetupPath, type TaxAccessProblem,
} from '@/lib/tax-practice';
import { TAX_INTAKE_PATH } from './intake/intakeCopy';
import { TaxAccessNotice } from './TaxAccessNotice';
import { TaxPanelErrorBoundary } from './TaxPanelErrorBoundary';
import { TaxPracticeContextProvider, useIsTaxAdmin } from './TaxPracticeContext';

const ADMIN_SETTINGS_PATHS = [
  TAX_SETTINGS_PATH,
  TAX_STAGES_PATH,
  TAX_SERVICE_TYPES_PATH,
  TAX_IMPORT_PATH,
  TAX_AUDIT_LOG_PATH,
];

function safeHttpUrl(value: string | null | undefined): string | null {
  const trimmed = value?.trim();
  if (!trimmed) return null;
  try {
    const url = new URL(trimmed);
    return url.protocol === 'https:' || url.protocol === 'http:' ? url.toString() : null;
  } catch {
    return null;
  }
}

/** Logins that never hold a Tax staff grant; they go back to their own workspace. */
const NON_STAFF_ROLES = new Set(['client', 'employee', 'portal_employee']);

const topLinkClass = 'inline-flex min-h-11 items-center gap-2 rounded-full px-3 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10';

/**
 * The Tax Practice workspace: its own header and navigation, kept apart from
 * Payroll's sidebar. Without a Tax grant, or while the workspace switch is
 * off (both from /auth/me), it explains why without asking the Tax API, so
 * no refused request is logged. /auth/me describes the home organization, so
 * a platform admin viewing another organization asks the server instead.
 * Otherwise the workspace opens only after the server confirms the session
 * (grant, second factor, switch on), and a refusal is explained with the next
 * step instead of a partial screen.
 */
export function TaxPracticeShell(): ReactElement {
  const { user, refreshUser } = useAuth();
  // Tax-only logins mount no CompanyProvider, so only a platform admin reads the active organization.
  const { activeOrganizationId, activeOrganizationName, loading: companyLoading } = useCompany();
  const leave = useSignOutToLogin();
  const location = useLocation();
  const [context, setContext] = useState<TaxPracticeContext>();
  const [problem, setProblem] = useState<TaxAccessProblem>();
  const [attempt, setAttempt] = useState(0);
  const [checking, setChecking] = useState(false);
  const blockedRole = user ? NON_STAFF_ROLES.has(user.role) : false;
  const isSuperAdmin = user?.role === 'super_admin';
  // Until the organization list settles, the request would carry the wrong organization.
  const waitingForActiveOrg = isSuperAdmin && companyLoading;
  const viewingOtherOrg = isSuperAdmin && activeOrganizationId != null && activeOrganizationId !== user?.organization_id;
  // A support view never asks: the server refuses it and logs the refusal.
  const localState = supportToken ? 'support'
    : waitingForActiveOrg || viewingOtherOrg ? null
      : user?.tax_staff !== true ? 'tax_grant_required'
        : user.tax_workspace_active !== true ? 'tax_workspace_off' : null;

  useEffect(() => {
    if (localState || blockedRole || waitingForActiveOrg) {
      setContext(undefined);
      setProblem(undefined);
      return;
    }
    const controller = new AbortController();
    // Another organization's answer never stays on screen while this one loads.
    setContext(undefined);
    setProblem(undefined);
    taxPracticeApi.context(controller.signal)
      .then((next) => {
        if (controller.signal.aborted) return;
        setContext(next);
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        setContext(undefined);
        setProblem(taxAccessProblem(error));
      });
    return () => controller.abort();
  }, [activeOrganizationId, attempt, blockedRole, localState, user?.id, waitingForActiveOrg]);

  const retry = useCallback(() => setAttempt((value) => value + 1), []);
  const checkAgain = useCallback(async () => {
    setChecking(true);
    try {
      await refreshUser({ skipTokenCache: true });
    } catch {
      // The account context explains a failed refresh on its own.
    } finally {
      setChecking(false);
    }
    // Another organization's grant and switch come from the server, not /auth/me.
    if (viewingOtherOrg) retry();
  }, [refreshUser, retry, viewingOtherOrg]);
  const shownProblem = localState === 'support' ? supportViewProblem
    : localState ? localTaxAccessProblem(localState) : problem;
  const canCheckAgain = localState ? localState !== 'support'
    : viewingOtherOrg && (problem?.state === 'grant_required' || problem?.state === 'workspace_off');

  if (blockedRole) return <Navigate to="/app" replace />;

  const taxOnly = user?.role === 'tax_only';
  const canOpenSetup = !taxOnly && (user?.role === 'org_admin' || user?.role === 'super_admin');
  // Never show one organization's workspace while another is selected.
  const activeContext = context && (!isSuperAdmin || activeOrganizationId == null || context.organization_id === activeOrganizationId)
    ? context : undefined;
  const isAdmin = activeContext?.tax_role === 'admin';
  const tabs: WorkspaceTab[] = [
    { id: 'home', label: 'Home', href: TAX_HOME_PATH, icon: Home, end: true },
    { id: 'clients', label: 'Clients', href: TAX_CLIENTS_PATH, icon: Users },
    { id: 'returns', label: 'Returns', href: TAX_RETURNS_PATH, icon: FileStack },
    { id: 'daily-tasks', label: 'Daily tasks', href: TAX_DAILY_TASKS_PATH, icon: CalendarCheck },
    { id: 'operations', label: 'Recurring work', href: TAX_OPERATIONS_PATH, icon: ClipboardList },
    { id: 'transmittals', label: 'Transmittals', href: TAX_TRANSMITTALS_PATH, icon: Send },
    // Dark until Public Personal Tax Intake is on (#991).
    ...(context?.public_intake_active ? [{ id: 'intake', label: 'Intake review', href: TAX_INTAKE_PATH, icon: Inbox }] : []),
    ...(isAdmin ? [
      { id: 'settings', label: 'Settings', href: TAX_SETTINGS_PATH, icon: SlidersHorizontal, matchPaths: ADMIN_SETTINGS_PATHS },
    ] : []),
  ];
  const settingsSubTabs: WorkspaceTab[] = [
    { id: 'practice-settings', label: 'Practice settings', href: TAX_SETTINGS_PATH, icon: SlidersHorizontal },
    { id: 'stages', label: 'Workflow stages', href: TAX_STAGES_PATH, icon: ListOrdered },
    { id: 'service-types', label: 'Service types', href: TAX_SERVICE_TYPES_PATH, icon: Tags },
    { id: 'import', label: 'Import clients', href: TAX_IMPORT_PATH, icon: FileSpreadsheet },
    { id: 'audit-log', label: 'Audit log', href: TAX_AUDIT_LOG_PATH, icon: ScrollText },
  ];
  // Only a link the server hands out (/auth/me); nothing shows until then.
  const timeEntryUrl = safeHttpUrl(user?.time_entry_url) ?? safeHttpUrl(user?.employee_app_url);
  const signedInAs = user?.name ? `${user.name} · ${isAdmin ? 'Tax admin' : 'Tax staff'}` : null;
  const onSettingsRoute = ADMIN_SETTINGS_PATHS.some((prefix) => location.pathname === prefix || location.pathname.startsWith(`${prefix}/`));

  return (
    <div className="min-h-dvh bg-neutral-50">
      <header className="sticky top-0 z-30 border-b border-neutral-200/80 bg-white/90 backdrop-blur-xl">
        <div className="flex min-h-16 items-center justify-between gap-3 px-4 sm:px-6 lg:px-8">
          <Link to={TAX_HOME_PATH} className="flex min-w-0 items-center gap-3 rounded-xl focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2">
            <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-primary-700 text-white">
              <Landmark aria-hidden="true" className="h-5 w-5" />
            </span>
            <span className="min-w-0">
              <span className="block text-sm font-extrabold tracking-tight text-neutral-950">Tax Practice</span>
              <span className="flex min-w-0 items-center gap-1.5 text-xs text-neutral-600">
                <span className="truncate">{activeContext?.organization_name ?? (viewingOtherOrg ? activeOrganizationName : user?.organization_name) ?? ''}</span>
                {activeContext?.demo && <DemoBadge />}
              </span>
              {activeContext && signedInAs && (
                <span className="block truncate text-xs text-neutral-600" data-testid="tax-signed-in-as">
                  <span className="sr-only">Signed in as </span>{signedInAs}
                </span>
              )}
            </span>
          </Link>
          <nav aria-label="Leave Tax Practice" className="flex shrink-0 items-center gap-1">
            {activeContext && timeEntryUrl && (
              <a href={timeEntryUrl} className={topLinkClass} aria-label="Log my time">
                <Clock aria-hidden="true" className="h-4 w-4" /><span className="hidden sm:inline">Log my time</span>
              </a>
            )}
            {canOpenSetup && (
              <Link to={taxSetupPath()} className={topLinkClass} aria-label="Tax Practice setup">
                <Settings2 aria-hidden="true" className="h-4 w-4" /><span className="hidden sm:inline">Setup</span>
              </Link>
            )}
            {taxOnly ? (
              <button type="button" className={topLinkClass} onClick={() => { void leave(); }}>
                <LogOut aria-hidden="true" className="h-4 w-4" /><span>Sign out</span>
              </button>
            ) : (
              <Link to="/app" className={topLinkClass}>
                <ArrowLeft aria-hidden="true" className="h-4 w-4" /><span>Payroll</span>
              </Link>
            )}
          </nav>
        </div>
        {activeContext && <WorkspaceTabs label="Tax Practice" tabs={tabs} />}
      </header>
      <main id="main-content" className="px-4 py-6 sm:px-6 lg:px-8">
        {shownProblem ? (
          <TaxAccessNotice
            problem={shownProblem}
            onRetry={retry}
            onCheckAgain={canCheckAgain ? () => { void checkAgain(); } : undefined}
            checking={checking}
          />
        ) : !activeContext ? (
          <WorkspaceLoader label="Checking your Tax Practice access" />
        ) : (
          <TaxPracticeContextProvider key={activeContext.organization_id} value={activeContext}>
            {isAdmin && onSettingsRoute && (
              <div className="-mx-4 mb-5 sm:mx-auto sm:max-w-7xl sm:overflow-hidden sm:rounded-2xl sm:border sm:border-neutral-200">
                <WorkspaceTabs label="Tax Practice settings" tabs={settingsSubTabs} />
              </div>
            )}
            {/* A page that fails to draw keeps the header and tabs; moving to another page clears it. */}
            <TaxPanelErrorBoundary
              resetKey={`${activeContext.organization_id}:${location.pathname}`}
              title="This page ran into a problem. Nothing was lost."
              description="Try loading it again, or use the tabs above to open another part of Tax Practice."
            >
              <Outlet />
            </TaxPanelErrorBoundary>
          </TaxPracticeContextProvider>
        )}
      </main>
    </div>
  );
}

/** Admin-only Tax pages: staff see why, with a way back, instead of a refused screen. */
export function TaxAdminRoute({ children }: { children: ReactElement }): ReactElement {
  const isAdmin = useIsTaxAdmin();
  if (isAdmin) return children;
  return (
    <TaxAccessNotice
      problem={taxAccessProblem(new ApiError('Tax admin role required', 403, undefined, { code: 'tax_admin_required' }))}
      backAction={(
        <Link to={TAX_HOME_PATH} className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2">
          <ArrowLeft aria-hidden="true" className="mr-2 h-4 w-4" />Back to Tax Home
        </Link>
      )}
    />
  );
}
