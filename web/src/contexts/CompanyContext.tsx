/* eslint-disable react-refresh/only-export-components */
import { createContext, useContext, useState, useEffect, useCallback, useRef, type ReactNode } from 'react';
import { useLocation } from 'react-router';
import { confirmPayrollScopeChange } from '@/lib/payroll-scope-change';
import { isBillingClient } from '@/lib/company-write-access';
import { analytics } from '@/lib/analytics';
import { takeEarlyCompanyList } from '@/lib/company-list-bootstrap';
import { companiesApi, type CompanyListItem, type CompanyListResponse } from '@/services/api';
import { useAuth } from '@/contexts/AuthContext';
import { isStaffEntitlements } from '@/services/platform-entitlements';

interface CompanyContextValue {
  companies: CompanyListItem[];
  organizations: Array<{ id: number; name: string }>;
  activeCompany: CompanyListItem | null;
  activeCompanyId: number | null;
  activeOrganizationId: number | null;
  activeOrganizationName: string | null;
  canManageClients: boolean;
  canViewClientManagement: boolean;
  canSwitchCompany: boolean;
  billingCompanyIds: number[] | null;
  loading: boolean;
  scopeChangePending: boolean;
  switchCompany: (companyId: number) => boolean;
  switchOrganization: (organizationId: number) => boolean;
  refreshCompanies: () => Promise<void>;
}

const CompanyContext = createContext<CompanyContextValue>({
  companies: [],
  organizations: [],
  activeCompany: null,
  activeCompanyId: null,
  activeOrganizationId: null,
  activeOrganizationName: null,
  canManageClients: false,
  canViewClientManagement: false,
  canSwitchCompany: false,
  billingCompanyIds: null,
  loading: true,
  scopeChangePending: false,
  switchCompany: () => false,
  switchOrganization: () => false,
  refreshCompanies: async () => {},
});

export function useCompany() {
  return useContext(CompanyContext);
}

function applyCompanyResponse(
  res: { companies: CompanyListItem[]; can_manage_clients: boolean; can_view_client_management?: boolean; can_switch_company: boolean; current_company_id: number; billing_company_ids?: number[] },
  setCompanies: (c: CompanyListItem[]) => void,
  setBillingCompanyIds: (ids: number[] | null) => void,
  setCanManageClients: (v: boolean) => void,
  setCanViewClientManagement: (v: boolean) => void,
  setCanSwitchCompany: (v: boolean) => void,
  setActiveCompanyId: (id: number | null) => void,
  setFetched: (v: boolean) => void,
) {
  setCompanies(res.companies);
  setBillingCompanyIds(res.billing_company_ids ?? null);
  setCanManageClients(res.can_manage_clients);
  setCanViewClientManagement(res.can_view_client_management ?? res.can_manage_clients);
  setCanSwitchCompany(res.can_switch_company ?? res.can_manage_clients);

  const storedId = companiesApi.getActiveCompanyId();
  if (storedId && res.companies.some(c => c.id === storedId)) {
    setActiveCompanyId(storedId);
    companiesApi.switchCompany(storedId, res.companies.find(c => c.id === storedId)?.organization_id);
  } else if (res.current_company_id) {
    setActiveCompanyId(res.current_company_id);
    companiesApi.switchCompany(res.current_company_id, res.companies.find(c => c.id === res.current_company_id)?.organization_id);
    if (storedId && storedId !== res.current_company_id) {
      analytics.companySwitch();
    }
  }
  setFetched(true);
}

export function CompanyProvider({ children }: { children: ReactNode }) {
  const location = useLocation();
  const [scopeChangeLocationKey, setScopeChangeLocationKey] = useState<string | null>(null);
  const { isAuthenticated, isLoading: authLoading, user, entitlements, entitlementsCompanyId, refreshEntitlements } = useAuth();
  const userId = user?.id ?? null;
  // Tax-only staff have no payroll clients: the server refuses them the list, so don't ask for it.
  const taxOnly = user?.role === 'tax_only';
  const [companies, setCompanies] = useState<CompanyListItem[]>([]);
  const [billingCompanyIds, setBillingCompanyIds] = useState<number[] | null>(null);
  const [activeCompanyId, setActiveCompanyId] = useState<number | null>(
    companiesApi.getActiveCompanyId()
  );
  const [canManageClients, setCanManageClients] = useState(false);
  const [canViewClientManagement, setCanViewClientManagement] = useState(false);
  const [canSwitchCompany, setCanSwitchCompany] = useState(false);
  const [loading, setLoading] = useState(true);
  const [fetched, setFetched] = useState(false);
  const mountedRef = useRef(true);
  // Every load belongs to one generation. Signing out, another user, or a newer
  // load starts a new one, and an older load's answer, fallback and retry are dropped.
  const loadGenerationRef = useRef(0);
  const retryTimerRef = useRef<number | undefined>(undefined);
  const supersedeLoads = useCallback(() => {
    loadGenerationRef.current += 1;
    window.clearTimeout(retryTimerRef.current);
    retryTimerRef.current = undefined;
    return loadGenerationRef.current;
  }, []);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      supersedeLoads();
    };
  }, [supersedeLoads]);

  const resetCompanyState = useCallback(() => {
    supersedeLoads();
    companiesApi.clearActiveCompanyId();
    setCompanies([]);
    setBillingCompanyIds(null);
    setActiveCompanyId(null);
    setScopeChangeLocationKey(null);
    setCanManageClients(false);
    setCanViewClientManagement(false);
    setCanSwitchCompany(false);
    setFetched(false);
    setLoading(false);
  }, [supersedeLoads]);

  const loadCompanies = useCallback(async (earlyList: Promise<CompanyListResponse> | null) => {
    const generation = supersedeLoads();
    const current = () => mountedRef.current && loadGenerationRef.current === generation;
    try {
      // The sign-in read started beside /auth/me; if it failed, read again now as before.
      const res = await (earlyList
        ? earlyList.catch(() => (current() ? companiesApi.list() : Promise.reject(new Error('superseded'))))
        : companiesApi.list());
      if (!current()) return;
      applyCompanyResponse(res, setCompanies, setBillingCompanyIds, setCanManageClients, setCanViewClientManagement, setCanSwitchCompany, setActiveCompanyId, setFetched);
    } catch {
      if (!current()) return;
      // Retry once after a short delay (handles race with auth/server startup)
      retryTimerRef.current = window.setTimeout(async () => {
        retryTimerRef.current = undefined;
        if (!current()) return;
        try {
          const res = await companiesApi.list();
          if (!current()) return;
          applyCompanyResponse(res, setCompanies, setBillingCompanyIds, setCanManageClients, setCanViewClientManagement, setCanSwitchCompany, setActiveCompanyId, setFetched);
        } catch { /* give up */ }
        if (current()) setLoading(false);
      }, 1500);
      return;
    }
    setLoading(false);
  }, [supersedeLoads]);

  const refreshCompanies = useCallback(() => loadCompanies(null), [loadCompanies]);

  useEffect(() => {
    if (authLoading) {
      return;
    }

    // A different account (or none): nothing still loading for the last one may land.
    supersedeLoads();

    if (!isAuthenticated || userId === null) {
      const resetTimer = window.setTimeout(() => {
        if (!mountedRef.current) return;
        resetCompanyState();
      }, 0);
      return () => window.clearTimeout(resetTimer);
    }

    const initTimer = window.setTimeout(() => {
      if (!mountedRef.current) return;
      setLoading(true);
      setFetched(false);
    }, 0);

    return () => window.clearTimeout(initTimer);
  }, [authLoading, isAuthenticated, userId, resetCompanyState, supersedeLoads]);

  useEffect(() => {
    if (authLoading || !isAuthenticated || userId === null || fetched) return;

    const fetchTimer = window.setTimeout(() => {
      if (taxOnly) {
        setLoading(false);
        return;
      }
      void loadCompanies(takeEarlyCompanyList(userId));
    }, 0);

    return () => window.clearTimeout(fetchTimer);
  }, [authLoading, isAuthenticated, userId, fetched, loadCompanies, taxOnly]);

  const switchCompany = useCallback((companyId: number) => {
    const company = companies.find((candidate) => candidate.id === companyId);
    if (!company) return false;
    if (companyId === activeCompanyId) return true;
    if (!confirmPayrollScopeChange()) return false;

    // The old route can render again before its accepted redirect commits,
    // including when AppFeedback remounts it. Do not let it undo this choice.
    setScopeChangeLocationKey(location.key);
    setActiveCompanyId(companyId);
    companiesApi.switchCompany(companyId, company.organization_id);
    analytics.companySwitch();
    return true;
  }, [activeCompanyId, companies, location.key]);

  // A switch is pending only until its redirect leaves that history entry.
  // Left set, returning with Back or Forward would look like a pending switch
  // and the route would wait forever instead of opening the client in its URL.
  useEffect(() => {
    setScopeChangeLocationKey((pendingKey) => (pendingKey === location.key ? pendingKey : null));
  }, [location.key]);

  // Back can also land before the redirect commits. The location then never
  // changes, so the effect above can't see it.
  useEffect(() => {
    const clearPendingSwitch = () => setScopeChangeLocationKey(null);
    window.addEventListener('popstate', clearPendingSwitch);
    return () => window.removeEventListener('popstate', clearPendingSwitch);
  }, []);

  // /auth/me answers entitlements for the client selected when it loaded. Re-read them
  // when the selection changes so navigation never adapts to another client's plan.
  const entitlementCompanyRef = useRef<number | null>(null);
  const [failedEntitlementCompanyId, setFailedEntitlementCompanyId] = useState<number | null>(null);
  const refreshingEntitlementRef = useRef(false);

  const runEntitlementRefresh = useCallback((companyId: number) => {
    if (!refreshEntitlements) return;
    refreshingEntitlementRef.current = true;
    void Promise.resolve(refreshEntitlements(companyId))
      .then((succeeded) => {
        if (!mountedRef.current || entitlementCompanyRef.current !== companyId) return;
        setFailedEntitlementCompanyId(succeeded === false ? companyId : null);
      })
      .finally(() => {
        refreshingEntitlementRef.current = false;
      });
  }, [refreshEntitlements]);

  useEffect(() => {
    if (!isAuthenticated) { entitlementCompanyRef.current = null; return; }
    if (!activeCompanyId || !refreshEntitlements) return;
    const previous = entitlementCompanyRef.current;
    entitlementCompanyRef.current = activeCompanyId;
    if (previous === activeCompanyId) return;
    // /auth/me answered for user.company_id; a summary without a company of its own (none at all) describes that one.
    const summaryCompanyId = isStaffEntitlements(entitlements) ? entitlements.company_id : entitlementsCompanyId ?? user?.company_id;
    // On first load the summary already describes this client unless it says otherwise.
    if (previous === null && (summaryCompanyId === undefined || summaryCompanyId === activeCompanyId)) return;
    runEntitlementRefresh(activeCompanyId);
  }, [activeCompanyId, entitlements, entitlementsCompanyId, isAuthenticated, refreshEntitlements, runEntitlementRefresh, user?.company_id]);

  // After a failed entitlement refresh, retry when connectivity or window focus returns.
  useEffect(() => {
    if (!isAuthenticated || !activeCompanyId || failedEntitlementCompanyId !== activeCompanyId) return;
    const retry = () => {
      if (refreshingEntitlementRef.current || entitlementCompanyRef.current !== activeCompanyId) return;
      runEntitlementRefresh(activeCompanyId);
    };
    window.addEventListener('online', retry);
    window.addEventListener('focus', retry);
    return () => {
      window.removeEventListener('online', retry);
      window.removeEventListener('focus', retry);
    };
  }, [activeCompanyId, failedEntitlementCompanyId, isAuthenticated, runEntitlementRefresh]);

  const activeCompany = companies.find(c => c.id === activeCompanyId) || null;
  const activeOrganizationId = activeCompany?.organization_id ?? user?.organization_id ?? null;
  const activeOrganizationName = activeCompany?.organization_name || user?.organization_name || null;
  const organizations = Array.from(new Map(companies.map((company) => [
    company.organization_id,
    { id: company.organization_id, name: company.organization_name || `Organization #${company.organization_id}` },
  ])).values()).sort((left, right) => left.name.localeCompare(right.name));
  const switchOrganization = (organizationId: number) => {
    if (organizationId === activeOrganizationId) return true;
    const destination = companies.find((company) => company.organization_id === organizationId && isBillingClient(company, billingCompanyIds))
      || companies.find((company) => company.organization_id === organizationId);
    return destination ? switchCompany(destination.id) : false;
  };

  return (
    <CompanyContext.Provider
      value={{
        companies,
        organizations,
        activeCompany,
        activeCompanyId,
        activeOrganizationId,
        activeOrganizationName,
        canManageClients,
        canViewClientManagement,
        canSwitchCompany,
        billingCompanyIds,
        loading,
        scopeChangePending: scopeChangeLocationKey === location.key,
        switchCompany,
        switchOrganization,
        refreshCompanies,
      }}
    >
      {children}
    </CompanyContext.Provider>
  );
}
