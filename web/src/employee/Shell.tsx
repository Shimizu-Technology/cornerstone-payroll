import { useEffect, useRef, useState, type ReactElement, type ReactNode, type Ref } from 'react';
import { Link, NavLink, useLocation } from 'react-router';
import { Banknote, Briefcase, Building2, CircleHelp, ClipboardCheck, FileText, House, LogOut, ShieldCheck, Timer, UserRound, WifiOff, type LucideIcon } from 'lucide-react';
import { keepFormNames } from './formNames';
import { useBrand, useEmployeeSession, useIsContractor } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import { useSignOut } from './hooks';
import { NO_DESTINATIONS, type WorkspaceDestinations } from './time-only-contracts';
import { SECURITY_PATH, securityLinkState, TIME_ONLY_PATH } from './routing';
import { useOnline } from './useOnline';
import { BrandMark, DemoPill } from './ui';
import { practicePass } from '@/support/practice';
import { ViewOnlyBanner, type ViewOnlyGrant } from './ViewOnlyBanner';

const TABS: ReadonlyArray<{ to: string; label: string; icon: LucideIcon }> = [
  { to: '/', label: 'Home', icon: House },
  { to: '/pay', label: 'Pay', icon: Banknote },
  { to: '/taxes', label: 'Tax forms', icon: FileText },
  { to: '/my-info', label: 'My info', icon: UserRound },
  { to: '/help', label: 'Help', icon: CircleHelp },
];

function MainNav({ navRef }: { navRef: Ref<HTMLElement> }): ReactElement {
  return (
    <nav ref={navRef} className="emp-nav" aria-label="Main">
      {TABS.map(({ to, label, icon: Icon }) => (
        <NavLink key={to} to={to} end={to === '/'} className="emp-tab" onClick={focusHeadingOnNextScreen}>
          <Icon aria-hidden="true" className="emp-tab-icon" />
          <span>{label}</span>
        </NavLink>
      ))}
    </nav>
  );
}

/**
 * The other views this login may open (p2.01): the staff console and time
 * for costing. Only menu entries: each destination checks its own access.
 * A failed lookup shows none and never stops the employee app.
 */
function useWorkspaceDestinations(): WorkspaceDestinations {
  const { state, api, isViewOnly } = useEmployeeSession();
  const ready = state.status === 'ready';
  const [destinations, setDestinations] = useState<WorkspaceDestinations>(NO_DESTINATIONS);

  useEffect(() => {
    if (!ready || isViewOnly) return undefined;
    const controller = new AbortController();
    api.workspaces(controller.signal).then((value) => {
      if (!controller.signal.aborted) setDestinations(value);
    }, () => undefined);
    return () => controller.abort();
  }, [api, ready, isViewOnly]);

  if (isViewOnly) return NO_DESTINATIONS;
  // The staff site would open signed in as whoever uses this browser.
  return practicePass ? { ...destinations, staffConsoleUrl: null } : destinations;
}

function SwitchLinks({ destinations, className, onNavigate }: { destinations: WorkspaceDestinations; className: string; onNavigate?: () => void }): ReactElement {
  return (
    <>
      {destinations.timeOnlyGrants.length > 0 && (
        <Link to={TIME_ONLY_PATH} className={className} onClick={onNavigate}>
          <Timer aria-hidden="true" className="size-5 shrink-0 text-neutral-600" />
          Time for costing
        </Link>
      )}
      {destinations.staffConsoleUrl && (
        <a href={destinations.staffConsoleUrl} className={className} onClick={onNavigate}>
          <Briefcase aria-hidden="true" className="size-5 shrink-0 text-neutral-600" />
          Staff console
        </a>
      )}
    </>
  );
}

/** Compact phone header menu so Sign out and Switch employer are reachable from any screen. */
function PhoneAccountMenu({ destinations }: { destinations: WorkspaceDestinations }): ReactElement {
  const { state, chooseLink, isViewOnly } = useEmployeeSession();
  const signOut = useSignOut();
  const location = useLocation();
  const [open, setOpen] = useState(false);
  const wrapRef = useRef<HTMLDivElement>(null);
  const buttonRef = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    setOpen(false);
  }, [location.pathname]);

  useEffect(() => {
    if (!open) return undefined;
    const onPointerDown = (event: PointerEvent): void => {
      if (wrapRef.current && !wrapRef.current.contains(event.target as Node)) setOpen(false);
    };
    const onKeyDown = (event: KeyboardEvent): void => {
      if (event.key === 'Escape') {
        setOpen(false);
        buttonRef.current?.focus();
      }
    };
    document.addEventListener('pointerdown', onPointerDown);
    document.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('pointerdown', onPointerDown);
      document.removeEventListener('keydown', onKeyDown);
    };
  }, [open]);

  const ready = state.status === 'ready' ? state : null;
  const firstName = ready?.info.firstName ?? null;
  const canSwitchEmployer = Boolean(ready && ready.links.length > 1);
  const showSecurityLink = Boolean(ready && !isViewOnly);
  const contractor = ready?.info.workerType === '1099';
  const supervisorWorkspaceUrl = isViewOnly || practicePass ? undefined : ready?.info.supervisorWorkspaceUrl;

  return (
    <div
      ref={wrapRef}
      className="emp-header-account-wrap"
      // A disclosure, not a menu: it closes once focus moves past its last link.
      // Safari doesn't focus a clicked button, so a blur with no new target is
      // left to the outside-click handler and never swallows the click.
      onBlur={(event) => {
        const next = event.relatedTarget as Node | null;
        if (next && !event.currentTarget.contains(next)) setOpen(false);
      }}
    >
      <button
        ref={buttonRef}
        type="button"
        className="emp-btn emp-btn-quiet emp-header-account"
        aria-expanded={open}
        aria-controls={open ? 'emp-account-menu' : undefined}
        aria-label={firstName ? `Account, ${firstName}` : 'Account'}
        onClick={() => setOpen((current) => !current)}
      >
        <UserRound aria-hidden="true" className="size-5 shrink-0" />
        <span>Account</span>
      </button>
      {open && (
        <nav id="emp-account-menu" className="emp-account-menu" aria-label="Account">
          {firstName && <p className="emp-account-name">{firstName}</p>}
          {canSwitchEmployer && (
            <button
              type="button"
              className="emp-account-item"
              onClick={() => {
                setOpen(false);
                chooseLink(null);
              }}
            >
              <Building2 aria-hidden="true" className="size-5 shrink-0 text-neutral-600" />
              Switch employer
            </button>
          )}
          <SwitchLinks destinations={destinations} className="emp-account-item" onNavigate={() => setOpen(false)} />
          {showSecurityLink && (
            <Link
              to={SECURITY_PATH}
              state={securityLinkState(contractor)}
              className="emp-account-item"
              onClick={() => setOpen(false)}
            >
              <ShieldCheck aria-hidden="true" className="size-5 shrink-0 text-neutral-600" />
              Sign-in &amp; security
            </Link>
          )}
          {supervisorWorkspaceUrl && (
            <a href={supervisorWorkspaceUrl} className="emp-account-item">
              <ClipboardCheck aria-hidden="true" className="size-5 shrink-0 text-neutral-600" />
              Supervisor view
            </a>
          )}
          <button
            type="button"
            className="emp-account-item"
            onClick={() => {
              setOpen(false);
              void signOut();
            }}
          >
            <LogOut aria-hidden="true" className="size-5 shrink-0 text-neutral-600" />
            Sign out
          </button>
        </nav>
      )}
    </div>
  );
}

interface EmployeeShellProps {
  viewAs?: ViewOnlyGrant | null;
  /** False while the whole app can't load (error, offline, too many tries): the tabs would lead nowhere. */
  showNav?: boolean;
  children: ReactNode;
}

/**
 * The signed-in frame. Phone: header with Account menu, content, and five tabs at the bottom.
 * From 600px: a top bar with the tabs and Sign out, and centered content.
 */
export function EmployeeShell({ viewAs, showNav = true, children }: EmployeeShellProps): ReactElement {
  const brand = useBrand();
  const online = useOnline();
  const { switchFailure, state, isViewOnly } = useEmployeeSession();
  const signOut = useSignOut();
  const destinations = useWorkspaceDestinations();
  const hasSwitch = destinations.timeOnlyGrants.length > 0 || Boolean(destinations.staffConsoleUrl);
  const supervisorWorkspaceUrl = !isViewOnly && !practicePass && state.status === 'ready' ? state.info.supervisorWorkspaceUrl : undefined;
  // The header names a 1099 contractor's app as theirs, never "Employee pay" (review 1, point 5).
  const contractor = useIsContractor();
  const shell = useRef<HTMLDivElement>(null);
  const top = useRef<HTMLDivElement>(null);
  const nav = useRef<HTMLElement>(null);

  // The banner and status bars change the sticky top's height; anchor jumps land below it.
  useEffect(() => {
    const node = top.current;
    if (!node) return;
    const root = document.documentElement;
    const update = () => root.style.setProperty('--emp-top-height', `${node.offsetHeight}px`);
    update();
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(update);
    observer?.observe(node);
    return () => {
      observer?.disconnect();
      root.style.removeProperty('--emp-top-height');
    };
  }, []);

  // Extra rows of larger tab labels need more room at the bottom of the page.
  useEffect(() => {
    const bar = nav.current;
    const frame = shell.current;
    if (!bar || !frame) return;
    const update = () => frame.style.setProperty('--emp-tabbar-reserve', `${bar.offsetHeight}px`);
    update();
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(update);
    observer?.observe(bar);
    return () => {
      observer?.disconnect();
      frame.style.removeProperty('--emp-tabbar-reserve');
    };
  }, [showNav]);

  return (
    <div ref={shell} className="emp-shell" data-banner={viewAs || practicePass ? 'true' : undefined} data-nav={showNav ? undefined : 'hidden'} data-switch={hasSwitch ? 'true' : undefined}>
      <div ref={top} className="emp-top">
        {viewAs && <ViewOnlyBanner {...viewAs} />}
        <header className="emp-header">
          <div className="emp-header-inner">
            <span className="emp-brand">
              <BrandMark />
              <span className="emp-brand-text">
                <span className="emp-brand-name-row">
                  <span className="emp-brand-name">{brand.appName ?? brand.name}</span>
                  {brand.demo && <DemoPill />}
                </span>
                <span className="emp-brand-sub">{brand.appName ? brand.name : contractor ? 'Contractor pay' : 'Employee pay'}</span>
              </span>
            </span>
            {showNav && <MainNav navRef={nav} />}
            <PhoneAccountMenu destinations={destinations} />
            <div className="emp-header-signout">
              {supervisorWorkspaceUrl && (
                <a href={supervisorWorkspaceUrl} className="emp-btn emp-btn-quiet">Supervisor view</a>
              )}
              <button type="button" className="emp-btn emp-btn-quiet" onClick={() => { void signOut(); }}>
                Sign out
              </button>
            </div>
          </div>
        </header>
        {!online && (
          <div className="emp-offline-bar" role="status">
            <WifiOff aria-hidden="true" className="size-5 shrink-0" />
            You're offline
          </div>
        )}
        {switchFailure && <div className="emp-offline-bar" role="alert">{keepFormNames('We couldn’t clear this employer’s W-4 draft. Try switching employers again.')}</div>}
      </div>
      <main id="emp-main" className="emp-main">
        <div className="emp-container">{children}</div>
      </main>
    </div>
  );
}
