import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Navigate, Link, useLocation, useParams, useSearchParams } from 'react-router';
import { TriangleAlert } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { TaxPanelErrorBoundary } from '@/components/tax/TaxPanelErrorBoundary';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { WebsiteAddressSection } from '@/components/website-admin/WebsiteAddressSection';
import { WebsiteDomains } from '@/components/website-admin/WebsiteDomains';
import { WebsiteMediaLibrary, WebsiteMediaProvider } from '@/components/website-admin/WebsiteMediaLibrary';
import { WebsiteEditor } from '@/components/website-admin/WebsiteEditor';
import { WebsiteLeads } from '@/components/website-admin/WebsiteLeads';
import { WebsitePublishingSwitch } from '@/components/website-admin/WebsitePublishingSwitch';
import { WebsiteReleases } from '@/components/website-admin/WebsiteReleases';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useEntitlements } from '@/hooks/useEntitlements';
import { readSessionDraft } from '@/lib/session-draft';
import { cn } from '@/lib/utils';
import {
  sitesBaseDomain, usableDraft, websiteDraftKey, websiteErrorCode, websiteTab, WEBSITE_TAB_LABELS, WEBSITE_TABS, type WebsiteDraft, type WebsiteTab,
} from '@/lib/website-admin';
import { ApiError } from '@/services/api';
import {
  websiteAdminApi, websiteScopeKey, type WebsiteAdminPage, type WebsiteAdminSite, type WebsiteOverview, type WebsiteScope,
} from '@/services/website-admin';
import { supportToken } from '@/support/grant';

const COMPANY_STAFF_ROLES = new Set(['super_admin', 'org_admin', 'admin']);
const MANAGE_SWITCH_ROLES = new Set(['super_admin', 'org_admin', 'admin']);

type LoadState =
  | { kind: 'loading' }
  | { kind: 'ready'; overview: WebsiteOverview }
  | { kind: 'not_in_plan' }
  | { kind: 'no_access' }
  | { kind: 'error' };

/**
 * The Website module (#992) for a firm (org.website, organization admins) or
 * one client company (company.website, that company's admins). Six tabs in
 * the address: the site's address and publishing switch, pages and look, media,
 * publishing and rollback, the firm's or company's own domain, and leads.
 * Nothing here asks the server anything until the plan includes Website.
 */
export function WebsiteAdmin({ mode }: { mode: 'organization' | 'company' }): ReactElement {
  const { user, isSuperAdmin, isClient, isClientViewer } = useAuth();
  const { activeOrganizationId } = useCompany();
  const { entitlesCompanyModule, entitlesOrganizationModule } = useEntitlements();
  const { companyId: companyParam } = useParams();
  const organizationId = activeOrganizationId ?? user?.organization_id ?? null;
  const companyId = Number(companyParam);

  const scope = useMemo<WebsiteScope | null>(() => {
    if (mode === 'organization') return organizationId ? { kind: 'organization', organizationId } : null;
    return Number.isSafeInteger(companyId) && companyId > 0 ? { kind: 'company', companyId } : null;
  }, [mode, organizationId, companyId]);

  // Dark until the plan includes Website: org.website for the firm, company.website for this company.
  // Platform admins get no shortcut: the summary for the selected organization must list it.
  const entitled = mode === 'organization'
    ? entitlesOrganizationModule('org.website', organizationId)
    : entitlesCompanyModule('company.website', companyId);
  const roleAllowed = mode === 'organization'
    ? user?.role === 'org_admin' || isSuperAdmin
    : isClient || COMPANY_STAFF_ROLES.has(user?.role ?? '');

  const title = mode === 'organization' ? 'Firm website' : 'Website';
  const description = mode === 'organization'
    ? 'Your firm’s public website: its address, pages, publishing, your own domain, and messages from its forms.'
    : 'This company’s public website: its address, pages, publishing, its own domain, and messages from its forms.';

  let body: ReactElement;
  if (supportToken) body = <Alert tone="info">Support views can’t open website settings. Leave the support view and sign in as yourself.</Alert>;
  else if (!roleAllowed) body = <Alert tone="info">Only {mode === 'organization' ? 'organization' : 'company'} administrators can manage the website.</Alert>;
  else if (!scope) body = <Alert tone="warning">{mode === 'organization' ? 'Choose an organization first.' : 'Choose a company first.'}</Alert>;
  else if (entitled === undefined) body = <WorkspaceLoader label="Checking the plan" minHeightClassName="min-h-40" />;
  else if (!entitled) body = <NotInPlan mode={mode} />;
  else {
    body = (
      <WebsiteWorkspace
        key={websiteScopeKey(scope)}
        scope={scope}
        readOnly={mode === 'company' && isClientViewer}
        canManageSwitch={MANAGE_SWITCH_ROLES.has(user?.role ?? '')}
      />
    );
  }

  return (
    <div>
      <Header title={title} organizationWide={mode === 'organization'} description={description} />
      <div className="mx-auto max-w-7xl space-y-6 p-4 sm:p-6 lg:p-8">{body}</div>
    </div>
  );
}

function NotInPlan({ mode }: { mode: 'organization' | 'company' }): ReactElement {
  return (
    <Alert tone="info">
      {mode === 'organization'
        ? 'A website isn’t part of your firm’s plan. It comes with Firm Operations or Tax Practice; a platform administrator can add it.'
        : 'A website isn’t part of this company’s plan. Your payroll firm can add it.'}
    </Alert>
  );
}

export function WebsiteEditorWorkspace(): ReactElement {
  const { user, signOut } = useAuth();
  const { companyId } = useParams();
  const ids = user?.website_company_ids ?? [];
  const id = Number(companyId);
  if (ids.length && !ids.includes(id)) return <Navigate replace to={'/companies/' + ids[0] + '/website'} />;
  return <main className="mx-auto max-w-7xl space-y-6 p-4 sm:p-8">
    <header className="flex flex-wrap items-center justify-between gap-3 border-b border-neutral-200 pb-4">
      <nav aria-label="Main" className="flex flex-wrap gap-4">
        {ids.map(value => <Link key={value} aria-current={id === value ? 'page' : undefined} className="font-semibold aria-[current=page]:underline"
          to={'/companies/' + value + '/website'}>Website{ids.length > 1 ? ' ' + value : ''}</Link>)}
      </nav>
      <Button variant="outline" onClick={() => void signOut()}>Sign out</Button>
    </header>
    {ids.includes(id) && !supportToken
      ? <WebsiteWorkspace key={id} scope={{ kind: 'company', companyId: id }} readOnly={false} canManageSwitch={false} />
      : <Alert tone="info">No company website is available for this login.</Alert>}
  </main>;
}

function WebsiteWorkspace({ scope, readOnly, canManageSwitch }: { scope: WebsiteScope; readOnly: boolean; canManageSwitch: boolean }): ReactElement {
  const location = useLocation();
  const [params] = useSearchParams();
  const tab = websiteTab(params.get('tab'));
  const scopeKey = websiteScopeKey(scope);
  const [state, setState] = useState<LoadState>({ kind: 'loading' });
  const [attempt, setAttempt] = useState(0);
  const [notice, setNotice] = useState<string>();
  const [building, setBuilding] = useState(false);
  const tabsRef = useRef<HTMLUListElement>(null);

  useEffect(() => {
    const controller = new AbortController();
    websiteAdminApi.overview(scope, controller.signal)
      .then((overview) => {
        if (controller.signal.aborted) return;
        // An advisory plan permits Website without including it: that stays dark too.
        setState(overview.entitled ? { kind: 'ready', overview } : { kind: 'not_in_plan' });
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (websiteErrorCode(error) === 'module_not_entitled') setState({ kind: 'not_in_plan' });
        else if (error instanceof ApiError && (error.status === 403 || error.status === 404)) setState({ kind: 'no_access' });
        else setState({ kind: 'error' });
      });
    return () => controller.abort();
  }, [scope, attempt]);

  const reload = useCallback(() => setAttempt((value) => value + 1), []);
  const ready = state.kind === 'ready';

  // On a phone the tab row scrolls sideways: keep the open tab in view after Back or a reload.
  useEffect(() => {
    tabsRef.current?.querySelector<HTMLElement>('[aria-current="page"]')?.scrollIntoView?.({ block: 'nearest', inline: 'nearest' });
  }, [tab, ready]);

  const unlockedSite = state.kind === 'ready' && state.overview.site && !state.overview.site.site_host_label_locked;

  // The address can't change while a first publish builds; ask only while it still could.
  useEffect(() => {
    if (!unlockedSite || tab !== 'address') return undefined;
    const controller = new AbortController();
    websiteAdminApi.publishing(scope, controller.signal)
      .then((status) => { if (!controller.signal.aborted) setBuilding(Boolean(status.building_release)); })
      .catch(() => undefined);
    return () => controller.abort();
  }, [scope, unlockedSite, tab, attempt]);

  const hrefFor = (next: WebsiteTab) => {
    const search = new URLSearchParams(params);
    for (const key of ['tab', 'page', 'view', 'status', 'kind']) search.delete(key);
    if (next !== 'address') search.set('tab', next);
    const query = search.toString();
    return `${location.pathname}${query ? `?${query}` : ''}`;
  };

  if (state.kind === 'loading') return <WorkspaceLoader label="Loading the website" minHeightClassName="min-h-60" />;
  if (state.kind === 'not_in_plan') return <NotInPlan mode={scope.kind} />;
  if (state.kind === 'no_access') return <Alert tone="info">The website isn’t available to your login here.</Alert>;
  if (state.kind === 'error') {
    return (
      <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <span>The website couldn’t be loaded. Check your connection and try again.</span>
        <Button type="button" variant="outline" onClick={reload}>Try again</Button>
      </Alert>
    );
  }

  const { overview } = state;
  const site = overview.site;
  const baseDomain = sitesBaseDomain(overview.sites_base_domain, site);
  const hasDraft = Boolean(usableDraft(readSessionDraft<WebsiteDraft>(websiteDraftKey(scopeKey))));
  const dangling = overview.domains.filter((domain) => domain.dangling_dns_warning);
  const setSite = (next: WebsiteAdminSite, pages?: WebsiteAdminPage[] | null) => setState((current) => current.kind === 'ready'
    ? { kind: 'ready', overview: { ...current.overview, site: next, pages: pages ?? current.overview.pages } }
    : current);
  const setPage = (page: WebsiteAdminPage) => setState((current) => {
    if (current.kind !== 'ready') return current;
    // The editor uses the original order to break ties between equal positions.
    const pages = [...current.overview.pages];
    const index = pages.findIndex((item) => item.page_key === page.page_key);
    if (index === -1) pages.push(page);
    else pages[index] = page;
    return { ...current, overview: { ...current.overview, pages } };
  });
  const panelBoundary = (child: ReactElement) => (
    <TaxPanelErrorBoundary resetKey={`${tab}-${attempt}`} title="This part of the website settings ran into a problem. Nothing was lost.">{child}</TaxPanelErrorBoundary>
  );

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center gap-2 text-sm text-neutral-700" data-testid="website-status-line">
        <span className="font-semibold text-neutral-900">Status:</span>
        {!site ? <Badge>Not set up</Badge> : site.status === 'published' ? <Badge variant="success">Published</Badge> : site.status === 'unpublished' ? <Badge variant="warning">Offline</Badge> : <Badge>Draft</Badge>}
        {overview.publishing_on ? <Badge variant="success">Publishing on</Badge> : <Badge>Publishing off</Badge>}
        {site?.default_host && <span className="min-w-0 break-all">{site.default_host}</span>}
      </div>

      <nav aria-label="Website settings" className="-mx-4 overflow-x-auto px-4 [scrollbar-width:none] sm:mx-0 sm:px-0 [&::-webkit-scrollbar]:hidden">
        <ul ref={tabsRef} className="flex min-w-max gap-1 border-b border-neutral-200">
          {WEBSITE_TABS.map((item) => (
            <li key={item}>
              <Link
                to={hrefFor(item)}
                aria-current={tab === item ? 'page' : undefined}
                className={cn(
                  'inline-flex min-h-11 items-center whitespace-nowrap border-b-2 px-3 text-sm font-semibold transition-colors',
                  tab === item ? 'border-primary-700 text-primary-800' : 'border-transparent text-neutral-700 hover:text-neutral-950',
                )}
              >
                {WEBSITE_TAB_LABELS[item]}
              </Link>
            </li>
          ))}
        </ul>
      </nav>

      {notice && <Alert tone="success" role="status">{notice}</Alert>}

      {tab === 'address' && panelBoundary(
        <div className="grid min-w-0 gap-6 lg:grid-cols-2">
          <div className="min-w-0 space-y-6">
            {dangling.map((domain) => (
              <Alert key={domain.id} tone="warning" className="flex gap-2">
                <TriangleAlert aria-hidden="true" className="mt-1 h-4 w-4 shrink-0" />
                <span className="min-w-0 break-words">{domain.dangling_dns_warning} <Link to={hrefFor('domains')} className="font-semibold underline underline-offset-4">Your own domain</Link></span>
              </Alert>
            ))}
            <WebsiteAddressSection
              key={site?.id ?? 'new'}
              scope={scope}
              site={site}
              baseDomain={baseDomain}
              building={building}
              readOnly={readOnly}
              defaultTemplate={scope.kind === 'organization' ? 'accounting_tax_firm' : 'employer_business'}
              onSaved={(next, pages, message) => { setSite(next, pages); setNotice(message); }}
            />
          </div>
          <div className="min-w-0 space-y-6">
            <WebsitePublishingSwitch
              scope={scope}
              publishingOn={overview.publishing_on}
              canManage={canManageSwitch && !readOnly}
              domains={overview.domains}
              domainsHref={hrefFor('domains')}
              onChanged={(message) => { setNotice(message); reload(); }}
            />
            <p className="text-sm text-neutral-700">
              Connect a domain you own in <Link to={hrefFor('domains')} className="font-semibold text-primary-700 underline underline-offset-4">Your own domain</Link>
              {overview.domains.length > 0 ? ` (${overview.domains.filter((domain) => domain.serving).length} showing your site).` : '.'}
            </p>
          </div>
        </div>,
      )}

      {tab === 'media' && panelBoundary(site
        ? <WebsiteMediaProvider scope={scope}><WebsiteMediaLibrary scope={scope} readOnly={readOnly} /></WebsiteMediaProvider>
        : <Alert tone="info">Create the website first to add media.</Alert>)}

      {tab === 'content' && panelBoundary(site
        ? (
          <WebsiteMediaProvider scope={scope}><WebsiteEditor
            key={site.id}
            scope={scope}
            scopeKey={scopeKey}
            site={site}
            pages={overview.pages}
            readOnly={readOnly}
            onSiteSaved={(next) => setSite(next)}
            onPageSaved={setPage}
            onPageDeleted={(key) => setState((current) => current.kind === 'ready'
              ? { ...current, overview: { ...current.overview, pages: current.overview.pages.filter((item) => item.page_key !== key) } }
              : current)}
          /></WebsiteMediaProvider>
        )
        : <Alert tone="info">Create the website in <Link to={hrefFor('address')} className="font-semibold underline underline-offset-4">Address & publishing</Link> first.</Alert>)}

      {tab === 'publish' && panelBoundary(site
        ? (
          <WebsiteReleases
            scope={scope}
            readOnly={readOnly}
            hasUnsavedDraft={hasDraft}
            contentHref={hrefFor('content')}
            addressHref={hrefFor('address')}
            onPublished={reload}
          />
        )
        : <Alert tone="info">Create the website in <Link to={hrefFor('address')} className="font-semibold underline underline-offset-4">Address & publishing</Link> first.</Alert>)}

      {tab === 'domains' && panelBoundary(
        <WebsiteDomains
          scope={scope}
          readOnly={readOnly}
          publishingOn={overview.publishing_on}
          siteExists={Boolean(site)}
          addressHref={hrefFor('address')}
          onChanged={reload}
        />,
      )}

      {tab === 'leads' && panelBoundary(
        <WebsiteLeads scope={scope} readOnly={readOnly} siteExists={Boolean(site)} template={site?.template_key ?? null} />,
      )}
    </div>
  );
}
