import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { Link, Navigate, Outlet, useLocation, useMatch } from 'react-router';
import { ArrowLeft } from 'lucide-react';
import { Layout } from '@/components/layout/Layout';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { ApiError } from '@/services/api';
import { supportToken } from '@/support/grant';
import { taxPracticeApi, type TaxPracticeContext } from '@/services/tax-practice';
import {
  localTaxAccessProblem, rememberReturnOrigin, supportViewProblem, taxAccessProblem, TAX_HOME_PATH, type TaxAccessProblem,
} from '@/lib/tax-practice';
import { TaxAccessNotice } from './TaxAccessNotice';
import { TaxPanelErrorBoundary } from './TaxPanelErrorBoundary';
import { TaxPracticeContextProvider, useIsTaxAdmin } from './TaxPracticeContext';

/** Logins that never hold a Tax staff grant; they go back to their own workspace. */
const NON_STAFF_ROLES = new Set(['client', 'employee', 'portal_employee']);

/**
 * Tax Practice uses the shared layout. Without a Tax grant, or while the workspace switch is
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
  const { activeOrganizationId, loading: companyLoading } = useCompany();
  const location = useLocation();
  const returnRoute = useMatch('/tax/returns/:returnId/:tab?');
  const [letterReturnId, setLetterReturnId] = useState<number | null>(null);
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

  const userId = context?.user_id;
  const organizationId = context?.organization_id;
  useEffect(() => {
    if (!userId || !organizationId) return;
    rememberReturnOrigin({ user_id: userId, organization_id: organizationId }, `${location.pathname}${location.search}`);
  }, [userId, organizationId, location.pathname, location.search]);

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

  // Never show records or navigation from a previous login or organization.
  const activeContext = !shownProblem && !waitingForActiveOrg && context && context.user_id === user?.id
    && (!isSuperAdmin || activeOrganizationId == null || context.organization_id === activeOrganizationId)
    ? context : undefined;

  return (
    <Layout taxContext={activeContext ?? null} taxLetterDetail={letterReturnId === Number(returnRoute?.params.returnId)}>
      <div className="px-4 py-6 sm:px-6 lg:px-8">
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
            <TaxPanelErrorBoundary
              resetKey={`${activeContext.organization_id}:${location.pathname}`}
              title="This page ran into a problem. Nothing was lost."
              description="Try loading it again, or use the menu to open another part of Tax Practice."
            >
              <Outlet context={setLetterReturnId} />
            </TaxPanelErrorBoundary>
          </TaxPracticeContextProvider>
        )}
      </div>
    </Layout>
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
