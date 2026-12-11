/* eslint-disable react-refresh/only-export-components -- the provider and its hook belong together */
import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactElement, type ReactNode } from 'react';
import { useLocation, useNavigate, useSearchParams } from 'react-router';
import { safeExternalUrl } from '@/lib/safe-url';
import { parseProfileId, PORTAL_INVITE_PATH, portalPath, PROFILE_PARAM } from '@/lib/tax-portal';
import type { TaxPortalHost } from '@/lib/tax-portal-host';
import { ApiError, authApi, setAuthTokenProvider } from '@/services/api';
import { taxPortalApi, type TaxPortalBranding, type TaxPortalContext, type TaxPortalLink } from '@/services/tax-portal';
import { supportToken } from '@/support/grant';

// Who is signed in to the Tax Client Portal and which taxpayer profile they
// act for (#990). The acting profile is the ?profile= link in the URL; the
// server re-checks it on every request.

export type TaxPortalStatus =
  | 'loading' | 'signed_out' | 'mfa_required' | 'mfa_enrollment_required' | 'no_profile' | 'support_view'
  | 'unavailable' | 'session_ended' | 'error' | 'ready';

/** The sign-in the portal runs on: Clerk in a real build, none in a local build without a Clerk key. */
export interface TaxPortalAuth {
  loaded: boolean;
  signedIn: boolean;
  getToken: (options?: { skipCache?: boolean }) => Promise<string | null>;
  /** Ends the session, then opens redirectUrl (the portal's returns by default). */
  signOut: (redirectUrl?: string) => Promise<void>;
}

/** Another firm's portal where the same sign-in has a profile. */
export interface TaxPortalWorkspace {
  organizationId: number;
  organizationName: string;
  url: string;
}

interface TaxPortalSessionValue {
  host: TaxPortalHost;
  branding: TaxPortalBranding | null;
  status: TaxPortalStatus;
  /** Plain-words reason for an error or unavailable status. */
  problem: string | null;
  context: TaxPortalContext | null;
  activeLink: TaxPortalLink | null;
  /**
   * The URL names another profile than the one loaded: pages must not render
   * (or read) until it loads, so one taxpayer's page never shows under another's URL.
   */
  switching: boolean;
  /** Set when the profile in the URL was no longer available and the portal opened another. */
  profileNotice: string | null;
  /** Other firms' portals for this sign-in; empty in a support view. */
  workspaces: TaxPortalWorkspace[];
  /** The Payroll app, for a sign-in that also has Payroll access; null otherwise or in a support view. */
  payrollUrl: string | null;
  auth: TaxPortalAuth;
  reload: (options?: { skipTokenCache?: boolean }) => Promise<void>;
  /** Opens `path` acting for another linked profile. */
  switchProfile: (linkId: number, path: string) => void;
}

const TaxPortalSessionContext = createContext<TaxPortalSessionValue | null>(null);

const MFA_CODES = new Set(['mfa_required', 'mfa_enrollment_required']);

function problemFrom(error: unknown): { status: TaxPortalStatus; problem: string | null } {
  if (!(error instanceof ApiError)) return { status: 'error', problem: 'The portal couldn’t be reached. Check your internet connection and try again.' };
  const code = error.data && typeof error.data === 'object' ? (error.data as { code?: unknown }).code : undefined;
  if (error.status === 403 && typeof code === 'string' && MFA_CODES.has(code)) return { status: code as TaxPortalStatus, problem: null };
  if (error.status === 401 && code === 'session_revoked') return { status: 'session_ended', problem: error.message };
  if (error.status === 401) return { status: 'session_ended', problem: 'Your sign-in ended. Sign in again to continue.' };
  if (error.status === 404) return { status: 'no_profile', problem: null };
  if (error.status === 503) return { status: 'unavailable', problem: error.message || 'The portal is briefly unavailable. Try again in a few minutes.' };
  if (error.status === 403) return { status: 'error', problem: error.message || 'This sign-in can’t open the portal.' };
  return { status: 'error', problem: 'The portal couldn’t be loaded. Try again.' };
}

/** Payroll's address (VITE_PAYROLL_APP_URL); a local development build serves Payroll from this same origin. */
function payrollAppUrl(): string | null {
  return safeExternalUrl(import.meta.env.VITE_PAYROLL_APP_URL) ?? (import.meta.env.DEV ? safeExternalUrl(window.location.origin) : null);
}

export function TaxPortalSessionProvider({ host, branding, auth, children }: {
  host: TaxPortalHost;
  branding: TaxPortalBranding | null;
  auth: TaxPortalAuth;
  children: ReactNode;
}): ReactElement {
  const [params, setParams] = useSearchParams();
  const navigate = useNavigate();
  // Accepting an invitation needs no profile yet: a first-time invitee has none,
  // and asking would only log a refusal before they accept.
  const onInvitePage = useLocation().pathname === PORTAL_INVITE_PATH;
  const requestedId = parseProfileId(params.get(PROFILE_PARAM));
  const [status, setStatus] = useState<TaxPortalStatus>(supportToken ? 'support_view' : 'loading');
  const [problem, setProblem] = useState<string | null>(null);
  const [context, setContext] = useState<TaxPortalContext | null>(null);
  const [profileNotice, setProfileNotice] = useState<string | null>(null);
  const [otherPortals, setOtherPortals] = useState<TaxPortalWorkspace[]>([]);
  const sequence = useRef(0);
  // The link the loaded context acts for, so writing it into the URL doesn't load it twice.
  const loadedLinkId = useRef<number | null>(null);
  const { loaded, signedIn, getToken } = auth;

  useEffect(() => {
    if (supportToken) return undefined;
    setAuthTokenProvider(() => getToken());
    return () => setAuthTokenProvider(null);
  }, [getToken]);

  const load = useCallback(async (linkId: number | null, skipTokenCache = false) => {
    const request = ++sequence.current;
    if (skipTokenCache) await getToken({ skipCache: true }).catch(() => null);
    try {
      let next: TaxPortalContext;
      try {
        next = await taxPortalApi.context(linkId);
      } catch (error) {
        // A profile that's gone (access ended, or a stale link) opens the first one still available.
        if (!(linkId && error instanceof ApiError && error.status === 404)) throw error;
        next = await taxPortalApi.context(null);
        if (request === sequence.current) setProfileNotice('That profile isn’t available anymore, so your first profile opened instead.');
      }
      if (request !== sequence.current) return;
      loadedLinkId.current = next.active_link.id;
      setContext(next);
      setProblem(null);
      setStatus('ready');
      if (next.active_link.id !== linkId) {
        setParams((current) => {
          const updated = new URLSearchParams(current);
          updated.set(PROFILE_PARAM, String(next.active_link.id));
          return updated;
        }, { replace: true });
      }
    } catch (error) {
      if (request !== sequence.current) return;
      const outcome = problemFrom(error);
      loadedLinkId.current = null;
      setContext(null);
      setStatus(outcome.status);
      setProblem(outcome.problem);
    }
  }, [getToken, setParams]);

  useEffect(() => {
    if (supportToken) return;
    if (!loaded) {
      setStatus('loading');
      return;
    }
    if (!signedIn) {
      sequence.current += 1;
      loadedLinkId.current = null;
      setContext(null);
      setStatus('signed_out');
      return;
    }
    if (onInvitePage) return;
    if (requestedId !== null && requestedId === loadedLinkId.current) return;
    // A profile switch keeps the frame; the shell holds the page back until it loads.
    setStatus((current) => (current === 'ready' ? current : 'loading'));
    void load(requestedId);
  }, [loaded, signedIn, requestedId, onInvitePage, load]);

  // Other firms' portals come from /auth/me; it's optional, so a failure just hides them.
  const organizationId = context?.organization.id ?? null;
  useEffect(() => {
    if (supportToken || status !== 'ready' || organizationId === null) return undefined;
    let cancelled = false;
    authApi.me().then((response) => {
      if (cancelled) return;
      const list = (response as { tax_portal_workspaces?: unknown }).tax_portal_workspaces;
      const portals = Array.isArray(list) ? list : [];
      setOtherPortals(portals.flatMap((item: { organization_id?: unknown; organization_name?: unknown; portal_url?: unknown }) => {
        const url = safeExternalUrl(item.portal_url);
        if (!url || typeof item.organization_id !== 'number' || item.organization_id === organizationId) return [];
        return [{ organizationId: item.organization_id, organizationName: String(item.organization_name ?? 'Another firm'), url }];
      }));
    }).catch(() => { if (!cancelled) setOtherPortals([]); });
    return () => { cancelled = true; };
  }, [status, organizationId]);

  const switchProfile = useCallback((linkId: number, path: string) => {
    setProfileNotice(null);
    navigate(portalPath(path, linkId));
  }, [navigate]);

  const reload = useCallback(async (options?: { skipTokenCache?: boolean }) => {
    await load(requestedId, options?.skipTokenCache === true);
  }, [load, requestedId]);

  const value = useMemo<TaxPortalSessionValue>(() => {
    const viewAs = Boolean(supportToken);
    const dual = context ? context.user.role !== 'tax_client' : false;
    return {
      host,
      branding,
      status,
      problem,
      context,
      activeLink: context?.active_link ?? null,
      switching: context !== null && requestedId !== null && context.active_link.id !== requestedId,
      profileNotice,
      workspaces: viewAs ? [] : otherPortals,
      payrollUrl: !viewAs && dual ? payrollAppUrl() : null,
      auth,
      reload,
      switchProfile,
    };
  }, [host, branding, status, problem, context, requestedId, profileNotice, otherPortals, auth, reload, switchProfile]);

  return <TaxPortalSessionContext.Provider value={value}>{children}</TaxPortalSessionContext.Provider>;
}

export function useTaxPortalSession(): TaxPortalSessionValue {
  const value = useContext(TaxPortalSessionContext);
  if (!value) throw new Error('useTaxPortalSession must be used inside TaxPortalSessionProvider');
  return value;
}

/** The acting profile; only for pages the shell renders once the session is ready. */
export function useActingLink(): TaxPortalLink {
  const { activeLink } = useTaxPortalSession();
  if (!activeLink) throw new Error('useActingLink needs a ready portal session');
  return activeLink;
}
