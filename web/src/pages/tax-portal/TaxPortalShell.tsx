import { useEffect, useId, useState, type ReactElement, type ReactNode } from 'react';
import { NavLink, Outlet, useLocation } from 'react-router';
import { ArrowLeftRight, FileSignature, FileText, LogOut, Menu, Settings, ShieldCheck, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { FIELD_LABEL, controlClassName } from '@/components/ui/field-styles';
import { TaxPanelErrorBoundary } from '@/components/tax/TaxPanelErrorBoundary';
import { TaxPortalSignIn, TaxPortalTwoStep } from '@/components/tax-portal/TaxPortalSignIn';
import { useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { cn } from '@/lib/utils';
import {
  ALL_RETURNS, PORTAL_CONSENTS_PATH, PORTAL_RETURNS_PATH, PORTAL_SETTINGS_PATH, portalPath, profileLabels,
} from '@/lib/tax-portal';

// The portal's own frame: its header, one main landmark, and the screens for
// every session state. It sits outside Payroll's Layout, so it supplies <main>.

const NAV = [
  // The whole list, even when /returns alone would open the one return still open.
  { href: PORTAL_RETURNS_PATH, label: 'Returns', icon: FileText, extra: ALL_RETURNS },
  { href: PORTAL_CONSENTS_PATH, label: 'Consents & sharing', icon: FileSignature, extra: {} },
  { href: PORTAL_SETTINGS_PATH, label: 'Settings', icon: Settings, extra: {} },
] as const;

const navLinkClass = ({ isActive }: { isActive: boolean }) => cn(
  'inline-flex min-h-11 items-center gap-2 rounded-full px-4 text-sm font-semibold focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300',
  isActive ? 'bg-primary-50 text-primary-800' : 'text-neutral-700 hover:bg-neutral-100 hover:text-neutral-950',
);

export function TaxPortalFrame({ firmName, children, actions, navigation, busy = false }: {
  firmName: string | null;
  children?: ReactNode;
  actions?: ReactNode;
  navigation?: ReactNode;
  busy?: boolean;
}): ReactElement {
  return (
    <div className="flex min-h-dvh flex-col bg-neutral-50 text-neutral-900">
      <a href="#portal-main" className="sr-only focus:not-sr-only focus:absolute focus:left-4 focus:top-4 focus:z-50 focus:rounded-full focus:bg-white focus:px-4 focus:py-2.5 focus:font-semibold focus:shadow">
        Skip to content
      </a>
      <header className="border-b border-neutral-200 bg-white">
        <div className="mx-auto flex min-h-16 w-full max-w-5xl items-center justify-between gap-3 px-4 py-2 sm:px-6">
          <div className="min-w-0">
            <p className="truncate font-display text-lg font-extrabold text-neutral-950">{firmName ?? 'Your taxes'}</p>
            {firmName && <p className="text-xs text-neutral-600">Your taxes</p>}
          </div>
          {actions}
        </div>
        {navigation}
      </header>
      <main id="portal-main" tabIndex={-1} className="mx-auto w-full min-w-0 max-w-5xl flex-1 px-4 py-6 focus:outline-none sm:px-6 sm:py-8">
        {busy ? (
          <LoadingRegion label="Loading your taxes" className="space-y-4">
            <Skeleton className="h-8 w-1/2" />
            <Skeleton className="h-24 w-full" />
            <Skeleton className="h-24 w-full" />
          </LoadingRegion>
        ) : children}
      </main>
      <footer className="border-t border-neutral-200 bg-white">
        <p className="mx-auto flex w-full max-w-5xl items-center gap-2 px-4 py-4 text-xs text-neutral-600 sm:px-6">
          <ShieldCheck aria-hidden="true" className="h-4 w-4 shrink-0" />
          Your tax information is protected with two-step sign-in and is shared only with your permission.
        </p>
      </footer>
    </div>
  );
}

export function TaxPortalUnavailable({ firmName, reason, onRetry, action }: { firmName: string | null; reason: string; onRetry?: () => void; action?: ReactNode }): ReactElement {
  return (
    <TaxPortalFrame firmName={firmName}>
      <div className="mx-auto max-w-xl space-y-4">
        <h1 className="font-display text-2xl font-extrabold text-neutral-950">Your taxes</h1>
        <Alert tone="warning">{reason}</Alert>
        <div className="flex flex-col gap-2 sm:flex-row">
          {onRetry && <Button type="button" onClick={onRetry}>Try again</Button>}
          {action}
        </div>
      </div>
    </TaxPortalFrame>
  );
}

/** "Taxes for": which linked taxpayer profile the pages act for. */
function ProfileSwitcher({ className }: { className?: string }): ReactElement | null {
  const { context, activeLink, switchProfile } = useTaxPortalSession();
  const { pathname } = useLocation();
  const id = useId();
  if (!context || !activeLink || context.links.length < 2) return null;
  const labels = profileLabels(context.links);
  const section = NAV.find((item) => pathname.startsWith(item.href))?.href ?? PORTAL_RETURNS_PATH;
  return (
    <div className={cn('min-w-0 space-y-1', className)}>
      <label htmlFor={id} className={FIELD_LABEL}>Taxes for</label>
      <select
        id={id}
        className={controlClassName('min-h-11 w-full sm:w-64')}
        value={activeLink.id}
        onChange={(event) => switchProfile(Number(event.target.value), section)}
      >
        {context.links.map((link) => <option key={link.id} value={link.id}>{labels.get(link.id)}</option>)}
      </select>
    </div>
  );
}

/** Payroll and other firms' portals for the same sign-in. The session leaves both empty in a support view. */
function WorkspaceLinks({ onNavigate }: { onNavigate?: () => void }): ReactElement | null {
  const { payrollUrl, workspaces } = useTaxPortalSession();
  if (!payrollUrl && workspaces.length === 0) return null;
  return (
    <nav aria-label="Switch workspace" className="space-y-1">
      <p className="px-1 text-xs font-semibold text-neutral-600">Switch to</p>
      <ul className="space-y-1">
        {payrollUrl && (
          <li>
            <a href={`${payrollUrl}/app`} onClick={onNavigate} className="flex min-h-11 items-center gap-2 rounded-xl px-3 text-sm font-semibold text-neutral-800 hover:bg-neutral-100">
              <ArrowLeftRight aria-hidden="true" className="h-4 w-4 shrink-0" />Payroll
            </a>
          </li>
        )}
        {workspaces.map((workspace) => (
          <li key={workspace.organizationId}>
            <a href={workspace.url} onClick={onNavigate} className="flex min-h-11 items-center gap-2 rounded-xl px-3 text-sm font-semibold text-neutral-800 hover:bg-neutral-100">
              <ArrowLeftRight aria-hidden="true" className="h-4 w-4 shrink-0" />
              <span className="min-w-0 truncate" title={`Taxes with ${workspace.organizationName}`}>Taxes with {workspace.organizationName}</span>
            </a>
          </li>
        ))}
      </ul>
    </nav>
  );
}

function SignedInShell(): ReactElement {
  const { branding, activeLink, auth, profileNotice, switching } = useTaxPortalSession();
  const { pathname } = useLocation();
  const [menuOpen, setMenuOpen] = useState(false);
  const [signingOut, setSigningOut] = useState(false);
  const menuId = useId();
  const profileId = activeLink?.id ?? null;

  useEffect(() => { setMenuOpen(false); }, [pathname]);

  const signOut = () => {
    setSigningOut(true);
    void auth.signOut().catch(() => setSigningOut(false));
  };

  const navLinks = (vertical: boolean) => (
    <ul className={vertical ? 'space-y-1' : 'flex items-center gap-1'}>
      {NAV.map(({ href, label, icon: Icon, extra }) => (
        <li key={href}>
          <NavLink to={portalPath(href, profileId, extra)} className={(state) => cn(navLinkClass(state), vertical && 'flex w-full rounded-xl')}>
            <Icon aria-hidden="true" className="h-4 w-4 shrink-0" />{label}
          </NavLink>
        </li>
      ))}
    </ul>
  );

  const actions = (
    <div className="flex shrink-0 items-center gap-2">
      <div className="hidden items-end gap-3 md:flex">
        <ProfileSwitcher />
        <Button type="button" variant="outline" loading={signingOut} onClick={signOut}>
          <LogOut aria-hidden="true" className="mr-2 h-4 w-4" />Sign out
        </Button>
      </div>
      <Button
        type="button"
        variant="outline"
        className="md:hidden"
        aria-expanded={menuOpen}
        aria-controls={menuId}
        onClick={() => setMenuOpen((open) => !open)}
      >
        {menuOpen ? <X aria-hidden="true" className="mr-2 h-4 w-4" /> : <Menu aria-hidden="true" className="mr-2 h-4 w-4" />}
        Menu
      </Button>
    </div>
  );

  const navigation = (
    <>
      <nav aria-label="Your taxes" className="mx-auto hidden w-full max-w-5xl items-center justify-between gap-4 px-4 pb-2 sm:px-6 md:flex">
        {navLinks(false)}
        <div className="w-56 shrink-0"><WorkspaceLinksInline /></div>
      </nav>
      {menuOpen && (
        <div id={menuId} className="space-y-4 border-t border-neutral-200 px-4 py-4 md:hidden">
          <nav aria-label="Your taxes">{navLinks(true)}</nav>
          <ProfileSwitcher />
          <WorkspaceLinks onNavigate={() => setMenuOpen(false)} />
          <Button type="button" variant="outline" className="w-full" loading={signingOut} onClick={signOut}>
            <LogOut aria-hidden="true" className="mr-2 h-4 w-4" />Sign out
          </Button>
        </div>
      )}
    </>
  );

  return (
    <TaxPortalFrame firmName={branding?.name ?? null} actions={actions} navigation={navigation}>
      {switching ? (
        // Nothing from the last profile renders, or reads, under the next profile's URL.
        <LoadingRegion label="Opening this profile" className="space-y-4">
          <Skeleton className="h-8 w-1/2" />
          <Skeleton className="h-24 w-full" />
        </LoadingRegion>
      ) : (
        <>
          {profileNotice && <Alert tone="info" className="mb-4">{profileNotice}</Alert>}
          {/* Keyed by profile, so every page starts with fresh state for the next taxpayer. */}
          <TaxPanelErrorBoundary key={profileId ?? 'none'} resetKey={pathname}>
            <Outlet />
          </TaxPanelErrorBoundary>
        </>
      )}
    </TaxPortalFrame>
  );
}

/** On a wide screen the workspace switch is a short disclosure beside the navigation. */
function WorkspaceLinksInline(): ReactElement | null {
  const { payrollUrl, workspaces } = useTaxPortalSession();
  if (!payrollUrl && workspaces.length === 0) return null;
  return (
    <details className="group relative">
      <summary className="ml-auto flex min-h-11 w-fit cursor-pointer list-none items-center gap-2 rounded-full px-4 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 [&::-webkit-details-marker]:hidden">
        <ArrowLeftRight aria-hidden="true" className="h-4 w-4" />Switch workspace
      </summary>
      <div className="absolute right-0 z-20 mt-1 w-64 rounded-xl border border-neutral-200 bg-white p-2 shadow-lg">
        <WorkspaceLinks />
      </div>
    </details>
  );
}

export function TaxPortalShell(): ReactElement {
  const { branding, status, problem, reload, auth } = useTaxPortalSession();
  const firmName = branding?.name ?? null;
  const signOutAction = <Button type="button" variant="outline" onClick={() => { void auth.signOut(); }}>Sign out</Button>;

  switch (status) {
    case 'ready':
      return <SignedInShell />;
    case 'loading':
      return <TaxPortalFrame firmName={firmName} busy />;
    case 'signed_out':
      return <TaxPortalFrame firmName={firmName}><TaxPortalSignIn firmName={firmName} /></TaxPortalFrame>;
    case 'mfa_required':
    case 'mfa_enrollment_required':
      return <TaxPortalFrame firmName={firmName}><TaxPortalTwoStep enrollment={status === 'mfa_enrollment_required'} /></TaxPortalFrame>;
    case 'support_view':
      return <TaxPortalUnavailable firmName={firmName} reason="Support views can’t open a client’s tax pages. Taxpayer information is only shown to the taxpayer and the people they allow." />;
    case 'no_profile':
      return (
        <TaxPortalUnavailable
          firmName={firmName}
          reason={`This sign-in doesn’t have a tax profile${firmName ? ` with ${firmName}` : ''} yet. If your tax preparer sent you an invitation, open the link in that email. Otherwise, contact them.`}
          action={signOutAction}
        />
      );
    case 'session_ended':
      return <TaxPortalUnavailable firmName={firmName} reason={problem ?? 'Your sign-in ended. Sign in again to continue.'} action={signOutAction} />;
    default:
      return <TaxPortalUnavailable firmName={firmName} reason={problem ?? 'This page couldn’t be loaded.'} onRetry={() => { void reload(); }} action={signOutAction} />;
  }
}
