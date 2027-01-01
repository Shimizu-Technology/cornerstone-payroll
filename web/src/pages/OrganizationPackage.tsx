import { useEffect, useRef, type KeyboardEvent } from 'react';
import { useSearchParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { organizationAccess, type OrganizationLock, type OrganizationRole } from '@/components/platform/organization/access';
import { OrganizationLockNotice } from '@/components/platform/organization/OrganizationLockNotice';
import { ORGANIZATION_PLAN_TAB, ORGANIZATION_TABS, organizationTab } from '@/components/platform/organization/organizationTabs';
import { SupportContactReminder } from '@/components/platform/organization/SupportContactPanel';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useEntitlements } from '@/hooks/useEntitlements';
import { isTestWorkspaceCompany } from '@/lib/company-write-access';
import { FIRM_CHECKLISTS_TAB, FIRM_CLIENT_CONTACT_TAB } from '@/lib/routes';
import { cn } from '@/lib/utils';
import type { CompanyListItem } from '@/services/api';

// Each tab keeps its own filters and views in the URL; switching tabs starts the next one clean.
const TAB_SCOPED_PARAMS = ['view', 'q', 'show'];
// One organization's company search and filter mean nothing for the next one.
const ORGANIZATION_SCOPED_PARAMS = ['q', 'show'];

const contained = (company: CompanyListItem | null | undefined) => Boolean(company && (company.demo || isTestWorkspaceCompany(company)));

function roleOf(role: string | undefined): OrganizationRole {
  return role === 'super_admin' || role === 'org_admin' || role === 'admin' ? role : 'other';
}

/**
 * Organization Package & Firm Defaults: what the firm is entitled to, its
 * capacity, the companies it manages, and its organization switches, one tab
 * each. The selected organization is the app's (platform admins switch it
 * from the client switcher); everyone else sees their own.
 */
export function OrganizationPackage() {
  const { user } = useAuth();
  const { activeOrganizationId, activeOrganizationName, organizations, activeCompany, companies, loading: companyLoading } = useCompany();
  const { viewAs } = useEntitlements();
  const [params, setParams] = useSearchParams();
  // A link saved when the plan was the first tab has its filters but no tab; it still opens the plan.
  const planLink = !params.has('tab') && TAB_SCOPED_PARAMS.some((key) => params.has(key));
  const tab = organizationTab(planLink ? ORGANIZATION_PLAN_TAB : params.get('tab'));
  const role = roleOf(user?.role);
  const organizationId = (role === 'super_admin' ? activeOrganizationId : null) ?? user?.organization_id ?? null;
  const organizationName = (organizationId === activeOrganizationId ? activeOrganizationName : null)
    ?? organizations.find((item) => item.id === organizationId)?.name ?? user?.organization_name ?? 'This organization';

  useEffect(() => {
    if (!planLink) return;
    setParams((current) => {
      const next = new URLSearchParams(current);
      next.set('tab', ORGANIZATION_PLAN_TAB);
      return next;
    }, { replace: true });
  }, [planLink, setParams]);

  // On a phone the open tab can start off to the side of the row; bring it into view.
  useEffect(() => {
    document.getElementById(`organization-tab-${tab.id}`)?.scrollIntoView?.({ block: 'nearest', inline: 'nearest' });
  }, [tab.id, companyLoading]);

  // When the organization changes under the page (a platform admin picks another organization's client), start its table unfiltered.
  const seenOrganization = useRef<number | null>(null);
  useEffect(() => {
    if (companyLoading || !organizationId) return;
    const previous = seenOrganization.current;
    seenOrganization.current = organizationId;
    if (previous === null || previous === organizationId) return;
    setParams((current) => {
      const next = new URLSearchParams(current);
      ORGANIZATION_SCOPED_PARAMS.forEach((key) => next.delete(key));
      return next;
    }, { replace: true });
  }, [companyLoading, organizationId, setParams]);

  const header = <Header title={tab.id === FIRM_CHECKLISTS_TAB ? tab.label : "Firm plan & defaults"} organizationWide contextLabel="Organization" contextValue={companyLoading ? undefined : organizationName}
    description={tab.id === FIRM_CHECKLISTS_TAB ? undefined : "What every new client starts with, who clients call, and what your plan includes."} />;

  // Until the client list loads, the selected organization and any demo or practice lock aren't known yet.
  if (companyLoading) return <>{header}<WorkspaceLoader label="Loading organization workspace" /></>;

  // A support view shows what a client sees; organization settings are explained, never shown.
  if (viewAs) {
    return <>{header}<div className="mx-auto max-w-6xl p-4 sm:p-6 lg:p-8"><OrganizationLockNotice lock={{ kind: 'view_as' }} /></div></>;
  }

  if (!user || !organizationId) {
    return <>{header}<div className="mx-auto max-w-6xl p-4 sm:p-6 lg:p-8">
      <Alert tone="info">Your login isn’t part of an organization, so there are no firm settings to show.</Alert>
    </div></>;
  }

  const liveCompany = companies.find((company) => company.organization_id === organizationId && company.active !== false && !contained(company));
  const lock: OrganizationLock | null = viewAs ? { kind: 'view_as' }
    : contained(activeCompany) ? { kind: 'contained', companyName: activeCompany!.name, liveCompany: liveCompany ? { id: liveCompany.id, name: liveCompany.name } : null }
      : null;
  const access = organizationAccess({ organizationId, organizationName, role, userId: user.id, lock, ownOrganization: organizationId === user.organization_id });

  function selectTab(id: string) {
    // The tab already open keeps its search, filter and view.
    if (id === tab.id) return;
    setParams((current) => {
      const next = new URLSearchParams(current);
      TAB_SCOPED_PARAMS.forEach((key) => next.delete(key));
      if (id === ORGANIZATION_TABS[0].id) next.delete('tab'); else next.set('tab', id);
      return next;
    });
  }

  // Arrow, Home and End keys move between tabs (WAI-ARIA tabs pattern).
  function moveTab(event: KeyboardEvent<HTMLDivElement>) {
    const index = ORGANIZATION_TABS.findIndex((item) => item.id === tab.id);
    const last = ORGANIZATION_TABS.length - 1;
    const target = event.key === 'ArrowLeft' ? (index === 0 ? last : index - 1)
      : event.key === 'ArrowRight' ? (index === last ? 0 : index + 1)
        : event.key === 'Home' ? 0 : event.key === 'End' ? last : null;
    if (target === null) return;
    event.preventDefault();
    const next = ORGANIZATION_TABS[target];
    selectTab(next.id);
    document.getElementById(`organization-tab-${next.id}`)?.focus();
  }

  const Panel = tab.Panel;
  return (
    <>
      {header}
      <div className="mx-auto max-w-6xl min-w-0 space-y-5 p-4 sm:p-6 lg:p-8">
        {lock && <OrganizationLockNotice lock={lock} />}
        {tab.id !== FIRM_CLIENT_CONTACT_TAB && <SupportContactReminder key={organizationId} access={access} />}
        {/* One line that scrolls sideways on its own; the page never does. */}
        <div role="tablist" aria-label="Organization settings" onKeyDown={moveTab}
          data-scroll-row className="-mx-1 flex flex-nowrap gap-1.5 overflow-x-auto px-1 py-1 [scrollbar-width:thin]">
          {ORGANIZATION_TABS.map((item) => (
            <button key={item.id} type="button" role="tab" id={`organization-tab-${item.id}`} aria-selected={tab.id === item.id}
              aria-controls={`organization-panel-${item.id}`} tabIndex={tab.id === item.id ? 0 : -1} onClick={() => selectTab(item.id)}
              className={cn('min-h-11 flex-none whitespace-nowrap rounded-full border px-4 py-1.5 text-center text-sm font-medium leading-tight transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10',
                tab.id === item.id ? 'border-primary-300 bg-primary-50 text-primary-900' : 'border-neutral-200 bg-white text-neutral-700 hover:border-neutral-300 hover:text-neutral-950')}>
              {item.label}
            </button>
          ))}
        </div>
        <div role="tabpanel" id={`organization-panel-${tab.id}`} aria-labelledby={`organization-tab-${tab.id}`} className="min-w-0">
          {/* Keyed by organization: switching organizations never carries a draft, filter or error across. */}
          <Panel key={`${tab.id}:${organizationId}`} access={access} />
        </div>
      </div>
    </>
  );
}
