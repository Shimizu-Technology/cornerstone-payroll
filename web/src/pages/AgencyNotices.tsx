import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useFeedback } from '@/components/ui/action-feedback';
import { Link, useSearchParams } from 'react-router';
import {
  AlertTriangle,
  ArrowUpRight,
  Clock,
  Download,
  FileText,
  Link2,
  Paperclip,
  Plus,
  RefreshCw,
  Search,
  ShieldAlert,
  Unlink,
  Upload,
} from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { InboxReturnLink } from '@/components/client-portal/InboxReturnLink';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { DemoBadge } from '@/components/ui/demo-badge';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { useCompany } from '@/contexts/CompanyContext';
import { useAuth } from '@/contexts/AuthContext';
import { companyModulesPath } from '@/lib/routes';
import { isTestWorkspaceCompany } from '@/lib/company-write-access';
import { TAX_LETTERS_PATH } from '@/lib/tax-practice';
import { supportToken } from '@/support/grant';
import { moduleSwitchesApi } from '@/services/module-switches';
import {
  AGENCY_NOTICE_ROUTING_WARNING,
  AGENCY_NOTICE_SCOPE_CUE,
  AGENCY_OPTIONS,
  DISPOSITION_LABELS,
  DISPOSITION_OPTIONS,
  DOCUMENT_ROLE_LABELS,
  DOCUMENT_ROLE_OPTIONS,
  EASTERN_TIME_CUTOFF_MESSAGE,
  EVENT_TYPE_LABELS,
  STATUS_LABELS,
  STATUS_OPTIONS,
  hasPayrollTaxRoutingWarning,
  isClosedStatus,
  type AgencyNoticeAgency,
  type AgencyNoticeDisposition,
  type AgencyNoticeDocumentRole,
  type AgencyNoticeStatus,
} from '@/lib/agency-notice-routing';
import {
  agencyNoticesApi,
  type AgencyNoticeAssigneeOption,
  type AgencyNoticeCompanyOption,
  type AgencyNoticeDetail,
  type AgencyNoticeEvent,
  type AgencyNoticeFilingRecordSummary,
  type AgencyNoticeForm941xSummary,
  type AgencyNoticePickerMeta,
  type AgencyNoticeQueueResponse,
  type AgencyNoticeSummary,
  type AgencyNoticeW2cBatchSummary,
  type LinkableClientDocumentOption,
  type UpdateAgencyNoticeInput,
} from '@/services/agency-notices';

function parsePositiveIntParam(raw: string | null): number | null {
  if (!raw || !/^[1-9]\d{0,18}$/.test(raw)) return null;
  const parsed = Number(raw);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : null;
}

const VALID_STATUS_FILTERS = new Set<string>([
  'active',
  'overdue',
  'all',
  'closed',
  ...STATUS_OPTIONS.map(option => option.value),
]);

function parseStatusFilterParam(raw: string | null): string {
  return raw && VALID_STATUS_FILTERS.has(raw) ? raw : 'active';
}

function parseMetadataPositiveInt(value: unknown): number | null {
  if (typeof value === 'number') {
    return Number.isSafeInteger(value) && value > 0 ? value : null;
  }
  if (typeof value === 'string') {
    return parsePositiveIntParam(value);
  }
  return null;
}

function readMetadataLabel(value: unknown): string | null {
  return typeof value === 'string' && value.trim().length > 0 ? value.trim() : null;
}

function formatEventAmendmentLinkSummary(event: AgencyNoticeEvent): string | null {
  if (event.event_type === 'note_added' && event.note) return null;
  const metadata = event.metadata;
  if (!metadata || typeof metadata !== 'object') return null;

  const parts: string[] = [];

  if (Object.prototype.hasOwnProperty.call(metadata, 'to_linked_w2c_batch_id')) {
    const toW2cId = parseMetadataPositiveInt(metadata.to_linked_w2c_batch_id);
    if (toW2cId !== null) {
      const label = readMetadataLabel(metadata.to_linked_w2c_batch_label) ?? `W-2c batch #${toW2cId}`;
      parts.push(`Linked ${label}`);
    } else if (metadata.to_linked_w2c_batch_id === null) {
      parts.push('Unlinked W-2c batch');
    }
  } else if (Object.prototype.hasOwnProperty.call(metadata, 'linked_w2c_batch_id')) {
    const w2cId = parseMetadataPositiveInt(metadata.linked_w2c_batch_id);
    if (w2cId !== null) {
      const label = readMetadataLabel(metadata.linked_w2c_batch_label) ?? `W-2c batch #${w2cId}`;
      parts.push(`Linked ${label}`);
    }
  }

  if (Object.prototype.hasOwnProperty.call(metadata, 'to_linked_form_941x_id')) {
    const to941xId = parseMetadataPositiveInt(metadata.to_linked_form_941x_id);
    if (to941xId !== null) {
      const label = readMetadataLabel(metadata.to_linked_form_941x_label) ?? `Form 941-X #${to941xId}`;
      parts.push(`Linked ${label}`);
    } else if (metadata.to_linked_form_941x_id === null) {
      parts.push('Unlinked Form 941-X correction');
    }
  } else if (Object.prototype.hasOwnProperty.call(metadata, 'linked_form_941x_id')) {
    const form941xId = parseMetadataPositiveInt(metadata.linked_form_941x_id);
    if (form941xId !== null) {
      const label = readMetadataLabel(metadata.linked_form_941x_label) ?? `Form 941-X #${form941xId}`;
      parts.push(`Linked ${label}`);
    }
  }

  return parts.length > 0 ? parts.join('; ') : null;
}

function w2cBatchLinkPath(companyId: number, batchId: number): string {
  return `/app/w2c-corrections?batch_id=${batchId}&company_id=${companyId}`;
}

function form941xLinkPath(companyId: number, correctionId: number): string {
  return `/app/form-941x?correction_id=${correctionId}&company_id=${companyId}`;
}

function formatIsoDate(value: string | null): string {
  if (!value) return '—';
  const [year, month, day] = value.split('-').map(Number);
  if (!year || !month || !day) return value;
  return new Date(Date.UTC(year, month - 1, day)).toLocaleDateString('en-US', {
    month: 'short',
    day: 'numeric',
    year: 'numeric',
    timeZone: 'UTC',
  });
}

function formatChstTimestamp(value: string): string {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;
  return `${date.toLocaleString('en-US', {
    month: 'short',
    day: 'numeric',
    year: 'numeric',
    hour: 'numeric',
    minute: '2-digit',
    timeZone: 'Pacific/Guam',
  })} ChST`;
}

function statusBadgeVariant(status: AgencyNoticeStatus): 'default' | 'info' | 'warning' | 'success' {
  switch (status) {
    case 'open':
      return 'warning';
    case 'in_progress':
      return 'info';
    case 'response_sent':
      return 'info';
    case 'resolved':
      return 'success';
    case 'closed_no_action':
      return 'default';
  }
}

function todayChstIso(): string {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Pacific/Guam',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(new Date());
  const byType = Object.fromEntries(parts.map(p => [p.type, p.value]));
  return `${byType.year}-${byType.month}-${byType.day}`;
}

const NOTICES_MODULE = 'Corrected filings, notices & commit receipts';

const NOTICES_MODULE_KEY = 'payroll.filing_corrections_and_notices';

type NoticesModuleState = { companyId: number; notInPlan: boolean; organizationPlan: boolean; practiceCopy: boolean } | { companyId: number; failed: true };

/** Who turns logging on and where, for the person reading. */
function LoggingOffNotice() {
  const auth = useAuth();
  const { activeCompany } = useCompany();
  // Matches who can change Modules on How this client runs.
  const isAdmin = auth.isAdmin && auth.hasCapability('manage_organization');
  const practiceCopy = isTestWorkspaceCompany(activeCompany);
  const companyId = activeCompany && !practiceCopy ? activeCompany.id : null;
  const [module, setModule] = useState<NoticesModuleState | null>(null);
  useEffect(() => {
    if (!isAdmin || !companyId) return;
    const controller = new AbortController();
    moduleSwitchesApi.get(companyId, controller.signal)
      .then(status => {
        const item = status.modules.find(row => row.key === NOTICES_MODULE_KEY);
        setModule({ companyId, notInPlan: item?.combined_status === 'not_in_plan', organizationPlan: item?.enforcement_scope === 'organization', practiceCopy: status.practice_copy === true });
      })
      .catch(() => { if (!controller.signal.aborted) setModule({ companyId, failed: true }); });
    return () => controller.abort();
  }, [companyId, isAdmin]);
  const checked = module && module.companyId === companyId ? module : null;
  // An admin's answer depends on the client's plan; wait for it rather than say the wrong thing.
  if (isAdmin && companyId && !checked) return null;
  const known = checked && !('failed' in checked) ? checked : null;
  const inPracticeCopy = practiceCopy || !!known?.practiceCopy;
  const notInPlan = !!known?.notInPlan;
  const canTurnOn = isAdmin && !!known && !notInPlan && !inPracticeCopy;
  const name = activeCompany?.name;
  const planOwner = known?.organizationPlan ? 'your organization’s plan' : `${name}’s plan`;
  return (
    <Alert tone="warning" role="status">
      <div className="space-y-2 text-sm">
        <p className="font-semibold text-neutral-950">Logging letters is turned off for your clients</p>
        <p className="text-neutral-800">
          {inPracticeCopy
            ? <>Practice copies can’t log letters. To log one, switch to the live client. The person who manages your firm’s access turns logging on there, under <strong>Modules</strong> on its <strong>How this client runs</strong> page.</>
            : canTurnOn
              ? <>You can turn it on for each client: open the client’s <strong>How this client runs</strong> page, go to <strong>Modules</strong> and turn on “{NOTICES_MODULE}”.</>
              : isAdmin && notInPlan
                ? <>“{NOTICES_MODULE}” isn’t in {planOwner}, so it can’t be turned on for {name} yet. Its Modules page says which plan includes it.</>
                : isAdmin && companyId
                  ? <>We couldn’t check whether it can be turned on for {name}. Its <strong>Modules</strong> page, on <strong>How this client runs</strong>, shows “{NOTICES_MODULE}”.</>
                  : <>Ask the person who manages access for your payroll firm, such as the firm owner, to open <strong>How this client runs</strong> for the client on the letter. They can turn on “{NOTICES_MODULE}” under <strong>Modules</strong>.</>}
          {' '}Letters already logged stay here to read.
        </p>
        {activeCompany && !inPracticeCopy && (
          <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={companyModulesPath(activeCompany.id)}>
            {canTurnOn ? `Turn it on for ${activeCompany.name}` : `See Modules for ${activeCompany.name}`}
          </Link>
        )}
      </div>
    </Alert>
  );
}

export function AgencyNotices() {
  const { activeOrganizationId } = useCompany();
  return <AgencyNoticesView key={activeOrganizationId ?? 'default'} />;
}

function AgencyNoticesView() {
  const { user, isClerkImpersonating } = useAuth();
  const { activeOrganizationId } = useCompany();
  const canOpenTaxNotices = user?.tax_staff === true && user.tax_workspace_active === true
    && (activeOrganizationId == null || activeOrganizationId === user.organization_id)
    && !supportToken && !isClerkImpersonating;
  const [searchParams, setSearchParams] = useSearchParams();
  const statusFilter = parseStatusFilterParam(searchParams.get('status'));
  const parsedCompanyIdParam = parsePositiveIntParam(searchParams.get('company_id'));
  const companyFilter = parsedCompanyIdParam ? String(parsedCompanyIdParam) : '';
  const selectedNoticeId =
    parsePositiveIntParam(searchParams.get('notice')) ??
    parsePositiveIntParam(searchParams.get('notice_id'));

  const [queue, setQueue] = useState<AgencyNoticeQueueResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const [agencyFilter, setAgencyFilter] = useState('');
  const [assigneeFilter, setAssigneeFilter] = useState('');
  const [searchInput, setSearchInput] = useState('');
  const [page, setPage] = useState(1);
  const [revision, setRevision] = useState(0);

  const createOpen = searchParams.get('new') === '1';
  const setCreateOpen = (open: boolean) => setSearchParams((current) => {
    const next = new URLSearchParams(current);
    if (open) next.set('new', '1');
    else next.delete('new');
    return next;
  }, { replace: true });

  const handleCompanyFilterChange = useCallback(
    (nextCompanyId: string) => {
      const normalized = parsePositiveIntParam(nextCompanyId);
      setPage(1);
      setSearchParams(
        prev => {
          const next = new URLSearchParams(prev);
          if (normalized) {
            next.set('company_id', String(normalized));
          } else {
            next.delete('company_id');
          }
          return next;
        },
        { replace: true },
      );
    },
    [setSearchParams],
  );

  const handleStatusFilterChange = useCallback(
    (nextStatus: string) => {
      const normalized = parseStatusFilterParam(nextStatus);
      setPage(1);
      setSearchParams(
        prev => {
          const next = new URLSearchParams(prev);
          if (normalized === 'active') {
            next.delete('status');
          } else {
            next.set('status', normalized);
          }
          return next;
        },
        { replace: true },
      );
    },
    [setSearchParams],
  );

  const handleSelectNotice = useCallback(
    (noticeId: number) => {
      setSearchParams(
        prev => {
          const next = new URLSearchParams(prev);
          next.set('notice', String(noticeId));
          next.delete('new');
          next.delete('notice_id');
          return next;
        },
        { replace: true },
      );
    },
    [setSearchParams],
  );

  const handleCloseDetail = useCallback(() => {
    setSearchParams(
      prev => {
        if (!prev.has('notice') && !prev.has('notice_id')) return prev;
        const next = new URLSearchParams(prev);
        next.delete('notice');
        next.delete('notice_id');
        return next;
      },
      { replace: true },
    );
  }, [setSearchParams]);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setError(null);
    void agencyNoticesApi
      .list(
        {
          company_id: companyFilter || undefined,
          agency: agencyFilter || undefined,
          assigned_to_id: assigneeFilter || undefined,
          status: statusFilter,
          search: searchInput || undefined,
          page,
        },
        controller.signal,
      )
      .then(
        response => {
          if (controller.signal.aborted) return;
          const responseTotalPages = response.meta.total_pages ?? 0;
          if (response.data.length === 0 && page > 1 && responseTotalPages < page) {
            setPage(Math.max(1, responseTotalPages));
            return;
          }
          setQueue(response);
          setLoading(false);
        },
        failure => {
          if (controller.signal.aborted) return;
          setError(failure instanceof Error ? failure.message : 'Could not load agency notices.');
          setLoading(false);
        },
      );
    return () => controller.abort();
  }, [companyFilter, agencyFilter, assigneeFilter, statusFilter, searchInput, page, revision]);

  const refreshQueue = useCallback(() => {
    setRevision(current => current + 1);
  }, []);

  const eligibleCompanies = queue?.meta.eligible_companies ?? [];
  // Logging needs the module on for a client. When it's on for none, say who
  // turns it on and where, instead of a Log button that can't work (round 1, P2).
  const loggingOff = queue !== null && eligibleCompanies.length === 0;
  const filterCompanies = queue?.meta.filter_companies ?? [];
  const filterAssignees = queue?.meta.filter_assignees ?? [];
  const summary = queue?.summary ?? { overdue_count: 0, due_soon_count: 0, open_count: 0, demo_open_count: 0 };
  const notices = queue?.data ?? [];
  const totalCount = queue?.meta.total_count ?? 0;
  const perPage = queue?.meta.per_page || 50;
  const totalPages = Math.max(1, queue?.meta.total_pages ?? Math.ceil(totalCount / perPage));

  return (
    <>
      <Header
        contextLabel="Staff Operations"
        contextValue="Employer Payroll Notices"
        title="Tax agency letters"
        description={
          <>
            Letters from tax agencies about payroll taxes, for every client you can see.
            {canOpenTaxNotices && (
              <> See tax and payroll letters together in <Link to={TAX_LETTERS_PATH} className="font-semibold text-primary-800 underline underline-offset-4">Letters</Link>.</>
            )}
          </>
        }
        actions={
          <>
            <Button
              variant="outline"
              onClick={refreshQueue}
              disabled={loading}
            >
              <RefreshCw className="mr-1.5 h-4 w-4" aria-hidden="true" />
              Refresh
            </Button>
            {/* Only once the queue says some client can log one, so it never shows while loading. */}
            {eligibleCompanies.length > 0 && (
              <Button onClick={() => setCreateOpen(true)}>
                <Plus className="mr-1.5 h-4 w-4" aria-hidden="true" />
                Log Agency Notice
              </Button>
            )}
          </>
        }
      />

      <div className="space-y-5 p-4 sm:p-6 lg:p-8" aria-busy={loading}>
        <InboxReturnLink />
        {loggingOff && <LoggingOffNotice />}
        {/* Payroll-vs.-Tax Scope Cue */}
        <Alert tone="info" className="border-primary-200 bg-primary-50/70">
          <div className="flex items-start gap-3">
            <ShieldAlert className="mt-0.5 h-5 w-5 shrink-0 text-primary-700" aria-hidden="true" />
            <div className="space-y-1">
              <p className="font-semibold text-neutral-950">Payroll vs. Tax notice routing</p>
              <p className="text-sm text-neutral-800">{queue?.meta.scope_cue ?? AGENCY_NOTICE_SCOPE_CUE}</p>
            </div>
          </div>
        </Alert>

        {/* Live Summary Counters (demo excluded) */}
        <dl aria-label="Live agency notice summary" className="grid grid-cols-1 gap-3 sm:grid-cols-3">
          <div className="rounded-xl border border-neutral-200 bg-white p-4 shadow-2xs">
            <dt className="text-xs font-semibold uppercase tracking-wide text-neutral-600">Live Overdue (ChST)</dt>
            <dd
              data-testid="summary-overdue-count"
              className={`mt-1 text-2xl font-bold tabular-nums ${summary.overdue_count > 0 ? 'text-danger-700' : 'text-neutral-950'}`}
            >
              {summary.overdue_count}
            </dd>
          </div>
          <div className="rounded-xl border border-neutral-200 bg-white p-4 shadow-2xs">
            <dt className="text-xs font-semibold uppercase tracking-wide text-neutral-600">Due Within 7 Days</dt>
            <dd data-testid="summary-due-soon-count" className="mt-1 text-2xl font-bold tabular-nums text-neutral-950">
              {summary.due_soon_count}
            </dd>
          </div>
          <div className="rounded-xl border border-neutral-200 bg-white p-4 shadow-2xs">
            <dt className="text-xs font-semibold uppercase tracking-wide text-neutral-600">Live Active Notices</dt>
            <dd data-testid="summary-open-count" className="mt-1 text-2xl font-bold tabular-nums text-neutral-950">
              {summary.open_count}
            </dd>
            {summary.demo_open_count > 0 && (
              <p className="mt-1 text-xs text-neutral-500">
                +{summary.demo_open_count} demo active (excluded from live overdue counts)
              </p>
            )}
          </div>
        </dl>

        {/* Filters */}
        <div className="grid grid-cols-1 gap-3 rounded-xl border border-neutral-200 bg-white p-4 sm:grid-cols-2 lg:grid-cols-5">
          <div>
            <Label htmlFor="notice-filter-client" className="text-xs text-neutral-600">
              Client
            </Label>
            <Select
              id="notice-filter-client"
              value={companyFilter}
              onChange={e => handleCompanyFilterChange(e.target.value)}
            >
              <option value="">All accessible clients</option>
              {filterCompanies.map(company => (
                <option key={company.id} value={String(company.id)}>
                  {company.name}
                  {company.is_demo ? ' (Demo)' : ''}
                </option>
              ))}
            </Select>
          </div>

          <div>
            <Label htmlFor="notice-filter-agency" className="text-xs text-neutral-600">
              Agency
            </Label>
            <Select
              id="notice-filter-agency"
              value={agencyFilter}
              onChange={e => {
                setAgencyFilter(e.target.value);
                setPage(1);
              }}
            >
              <option value="">All agencies</option>
              {AGENCY_OPTIONS.map(option => (
                <option key={option.value} value={option.value}>
                  {option.label}
                </option>
              ))}
            </Select>
          </div>

          <div>
            <Label htmlFor="notice-filter-owner" className="text-xs text-neutral-600">
              Owner
            </Label>
            <Select
              id="notice-filter-owner"
              value={assigneeFilter}
              onChange={e => {
                setAssigneeFilter(e.target.value);
                setPage(1);
              }}
            >
              <option value="">All owners</option>
              <option value="unassigned">Unassigned</option>
              {filterAssignees.map(person => (
                <option key={person.id} value={String(person.id)}>
                  {person.name}
                </option>
              ))}
            </Select>
          </div>

          <div>
            <Label htmlFor="notice-filter-status" className="text-xs text-neutral-600">
              Status
            </Label>
            <Select
              id="notice-filter-status"
              value={statusFilter}
              onChange={e => handleStatusFilterChange(e.target.value)}
            >
              <option value="active">Active (open / in progress / sent)</option>
              <option value="overdue">Overdue only</option>
              <option value="all">All statuses</option>
              {STATUS_OPTIONS.map(option => (
                <option key={option.value} value={option.value}>
                  {option.label}
                </option>
              ))}
              <option value="closed">Closed (resolved / no action)</option>
            </Select>
          </div>

          <div>
            <Label htmlFor="notice-filter-search" className="text-xs text-neutral-600">
              Search
            </Label>
            <div className="relative">
              <Search className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" aria-hidden="true" />
              <Input
                id="notice-filter-search"
                value={searchInput}
                onChange={e => {
                  setSearchInput(e.target.value);
                  setPage(1);
                }}
                placeholder="Code, title, or client..."
                className="pl-9"
              />
            </div>
          </div>
        </div>

        {error && <Alert tone="error">{error}</Alert>}

        {loading && !queue && (
          <p role="status" className="rounded-xl border border-neutral-200 bg-white p-6 text-sm text-neutral-600">
            Loading agency notices…
          </p>
        )}

        {!loading && notices.length === 0 && !error && (
          <div className="rounded-xl border border-neutral-200 bg-white p-8 text-center">
            <FileText className="mx-auto h-8 w-8 text-neutral-400" aria-hidden="true" />
            <h3 className="mt-3 text-base font-semibold text-neutral-900">No agency notices match these filters</h3>
            <p className="mt-1 text-sm text-neutral-600">
              {eligibleCompanies.length > 0
                ? 'Log an employer payroll notice or adjust your filters to see closed history.'
                : 'Enable "Corrected filings, notices & commit receipts" on a client to log new agency notices.'}
            </p>
          </div>
        )}

        {notices.length === 0 && page > 1 && (
          <nav
            aria-label="Agency notices pagination"
            className="flex flex-wrap items-center justify-between gap-3 rounded-xl border border-neutral-200 bg-neutral-50/70 px-4 py-3 text-xs text-neutral-600"
          >
            <span>Page {page}</span>
            <div className="flex items-center gap-2">
              <Button
                type="button"
                size="sm"
                variant="outline"
                onClick={() => setPage(current => Math.max(1, current - 1))}
                disabled={loading}
              >
                Previous
              </Button>
            </div>
          </nav>
        )}

        {notices.length > 0 && (
          <div className="overflow-hidden rounded-xl border border-neutral-200 bg-white shadow-2xs">
            <div className="border-b border-neutral-200 bg-neutral-50/70 px-4 py-2.5 text-xs text-neutral-600">
              Sorted by ChST urgency ({queue?.meta.as_of_chst ?? todayChstIso()} · Pacific/Guam): overdue first, then soonest response deadline.
            </div>
            <ul aria-label="Agency notices queue" className="divide-y divide-neutral-200">
              {notices.map(notice => (
                <NoticeRow
                  key={notice.id}
                  notice={notice}
                  onOpen={() => handleSelectNotice(notice.id)}
                />
              ))}
            </ul>
            {(totalPages > 1 || page > 1) && (
              <nav
                aria-label="Agency notices pagination"
                className="flex flex-wrap items-center justify-between gap-3 border-t border-neutral-200 bg-neutral-50/70 px-4 py-3 text-xs text-neutral-600"
              >
                <span>
                  Page {page} of {totalPages} ({totalCount} notices)
                </span>
                <div className="flex items-center gap-2">
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    onClick={() => setPage(current => Math.max(1, current - 1))}
                    disabled={loading || page <= 1}
                  >
                    Previous
                  </Button>
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    onClick={() => setPage(current => Math.min(totalPages, current + 1))}
                    disabled={loading || page >= totalPages}
                  >
                    Next
                  </Button>
                </div>
              </nav>
            )}
          </div>
        )}
      </div>

      {createOpen && eligibleCompanies.length > 0 && (
        <LogAgencyNoticeDialog
          open={createOpen}
          onClose={() => setCreateOpen(false)}
          eligibleCompanies={eligibleCompanies}
          onCreated={created => {
            refreshQueue();
            handleSelectNotice(created.id);
          }}
        />
      )}

      {selectedNoticeId !== null && (
        <AgencyNoticeDetailDialog
          noticeId={selectedNoticeId}
          onClose={handleCloseDetail}
          onChanged={refreshQueue}
        />
      )}
    </>
  );
}

function NoticeRow({ notice, onOpen }: { notice: AgencyNoticeSummary; onOpen: () => void }) {
  return (
    <li className="p-4 transition-colors hover:bg-neutral-50/80">
      <div className="flex flex-col gap-3 lg:flex-row lg:items-start lg:justify-between">
        <div className="min-w-0 flex-1 space-y-1.5">
          <div className="flex flex-wrap items-center gap-2">
            <Badge variant="outline">{notice.agency_label}</Badge>
            <span className="font-mono text-xs font-semibold text-neutral-800">{notice.notice_code}</span>
            <Badge variant={statusBadgeVariant(notice.status)}>{STATUS_LABELS[notice.status]}</Badge>
            {notice.overdue && notice.status !== 'response_sent' && <Badge variant="danger">Overdue (ChST)</Badge>}
            {!notice.overdue && notice.due_soon && notice.status !== 'response_sent' && <Badge variant="warning">Due soon</Badge>}
            {notice.is_demo && <DemoBadge />}
            {!notice.module_enabled && <Badge variant="default">Read-only history</Badge>}
            {notice.routing_warning && (
              <Badge variant="warning">Check Cornerstone Tax scope</Badge>
            )}
          </div>

          <button
            type="button"
            onClick={onOpen}
            className="block text-left text-base font-semibold text-neutral-950 hover:text-primary-700 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-400"
          >
            {notice.title}
          </button>

          <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-neutral-600">
            <span className="font-medium text-neutral-800">{notice.company_name}</span>
            {notice.tax_year && (
              <span>
                Tax period: {notice.tax_year}
                {notice.quarter ? ` Q${notice.quarter}` : ' Annual'}
              </span>
            )}
            <span>Received: {formatIsoDate(notice.received_on)}</span>
            <span>Owner: {notice.assigned_to_name ?? 'Unassigned'}</span>
            <span className="inline-flex items-center gap-1">
              <Paperclip className="h-3.5 w-3.5" aria-hidden="true" />
              {notice.active_document_count} active · {notice.proof_document_count} proof
            </span>
          </div>

          {(notice.linked_w2c_batch || notice.linked_form_941x) && (
            <div className="flex flex-wrap items-center gap-2 pt-0.5">
              {notice.linked_w2c_batch && (
                <Link
                  to={w2cBatchLinkPath(notice.company_id, notice.linked_w2c_batch.id)}
                  data-testid={`notice-linked-w2c-link-${notice.id}`}
                  className="inline-flex min-h-11 items-center gap-1 rounded-full border border-primary-200 bg-primary-50 px-3 py-1.5 text-xs font-medium text-primary-800 hover:bg-primary-100 sm:min-h-7 sm:px-2.5 sm:py-0.5"
                >
                  <Link2 className="h-3 w-3 shrink-0" aria-hidden="true" />
                  {notice.linked_w2c_batch.label} ({notice.linked_w2c_batch.status_label ?? notice.linked_w2c_batch.status.replace(/_/g, ' ')})
                  <ArrowUpRight className="h-3 w-3 shrink-0" aria-hidden="true" />
                </Link>
              )}
              {notice.linked_form_941x && (
                <Link
                  to={form941xLinkPath(notice.company_id, notice.linked_form_941x.id)}
                  className="inline-flex min-h-11 items-center gap-1 rounded-full border border-primary-200 bg-primary-50 px-3 py-1.5 text-xs font-medium text-primary-800 hover:bg-primary-100 sm:min-h-7 sm:px-2.5 sm:py-0.5"
                >
                  <Link2 className="h-3 w-3 shrink-0" aria-hidden="true" />
                  {notice.linked_form_941x.label}
                  <ArrowUpRight className="h-3 w-3 shrink-0" aria-hidden="true" />
                </Link>
              )}
            </div>
          )}

          {notice.eastern_time_cutoff_warning && (
            <p className="inline-flex items-center gap-1.5 rounded-md bg-warning-50 px-2.5 py-1 text-xs font-medium text-warning-900">
              <Clock className="h-3.5 w-3.5 shrink-0" aria-hidden="true" />
              {notice.eastern_time_cutoff_message ?? EASTERN_TIME_CUTOFF_MESSAGE}
            </p>
          )}
        </div>

        <div className="flex shrink-0 flex-row items-center justify-between gap-3 lg:flex-col lg:items-end">
          <div className="text-left lg:text-right">
            <p className="text-[11px] font-medium uppercase tracking-wide text-neutral-500">Response due (ChST)</p>
            <p
              className={`text-sm font-semibold tabular-nums ${
                notice.overdue ? 'text-danger-700' : notice.due_soon ? 'text-warning-800' : 'text-neutral-900'
              }`}
            >
              {formatIsoDate(notice.response_due_on)}
            </p>
          </div>
          <Button
            variant="outline"
            size="sm"
            className="min-h-11 sm:min-h-9"
            onClick={onOpen}
            aria-label={`Open notice #${notice.id} (${notice.notice_code} for ${notice.company_name})`}
          >
            Open notice
          </Button>
        </div>
      </div>
    </li>
  );
}

interface LogAgencyNoticeDialogProps {
  open: boolean;
  onClose: () => void;
  eligibleCompanies: AgencyNoticeCompanyOption[];
  onCreated: (notice: AgencyNoticeDetail) => void;
}

function LogAgencyNoticeDialog({ open, onClose, eligibleCompanies, onCreated }: LogAgencyNoticeDialogProps) {
  const defaultDate = todayChstIso();
  const { notify } = useFeedback();
  const [companyId, setCompanyId] = useState<string>(eligibleCompanies[0] ? String(eligibleCompanies[0].id) : '');
  const [agency, setAgency] = useState<AgencyNoticeAgency>('irs');
  const [noticeCode, setNoticeCode] = useState('');
  const [title, setTitle] = useState('');
  const [taxYear, setTaxYear] = useState('');
  const [quarter, setQuarter] = useState('');
  const [noticeDate, setNoticeDate] = useState(defaultDate);
  const [receivedOn, setReceivedOn] = useState(defaultDate);
  const [responseDueOn, setResponseDueOn] = useState('');
  const [assignedToId, setAssignedToId] = useState('');
  const [linkedFilingId, setLinkedFilingId] = useState('');
  const [linkedW2cBatchId, setLinkedW2cBatchId] = useState('');
  const [linkedForm941xId, setLinkedForm941xId] = useState('');
  const [selectedFilingOption, setSelectedFilingOption] = useState<AgencyNoticeFilingRecordSummary | null>(null);
  const [note, setNote] = useState('');

  const [assignees, setAssignees] = useState<AgencyNoticeAssigneeOption[]>([]);
  const [filingRecords, setFilingRecords] = useState<AgencyNoticeFilingRecordSummary[]>([]);
  const [w2cBatches, setW2cBatches] = useState<AgencyNoticeW2cBatchSummary[]>([]);
  const [form941xCorrections, setForm941xCorrections] = useState<AgencyNoticeForm941xSummary[]>([]);
  const [filingSearch, setFilingSearch] = useState('');
  const [filingPage, setFilingPage] = useState(1);
  const [filingMeta, setFilingMeta] = useState<AgencyNoticePickerMeta | null>(null);
  const [assigneesError, setAssigneesError] = useState<string | null>(null);
  const [filingsError, setFilingsError] = useState<string | null>(null);
  const [amendmentsError, setAmendmentsError] = useState<string | null>(null);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const assigneesRequestIdRef = useRef(0);
  const filingRequestIdRef = useRef(0);
  const amendmentsRequestIdRef = useRef(0);

  const handleCompanyChange = (nextCompanyId: string) => {
    assigneesRequestIdRef.current += 1;
    filingRequestIdRef.current += 1;
    amendmentsRequestIdRef.current += 1;
    setCompanyId(nextCompanyId);
    setAssignedToId('');
    setAssignees([]);
    setAssigneesError(null);
    setLinkedFilingId('');
    setLinkedW2cBatchId('');
    setLinkedForm941xId('');
    setSelectedFilingOption(null);
    setFilingRecords([]);
    setFilingMeta(null);
    setFilingSearch('');
    setFilingPage(1);
    setFilingsError(null);
    setW2cBatches([]);
    setForm941xCorrections([]);
    setAmendmentsError(null);
  };

  useEffect(() => {
    const requestId = ++assigneesRequestIdRef.current;
    const parsed = Number(companyId);
    setAssignees([]);
    setAssigneesError(null);
    if (!parsed) {
      return;
    }
    const controller = new AbortController();
    void agencyNoticesApi.assignees(parsed, controller.signal).then(
      assigneesRes => {
        if (controller.signal.aborted || assigneesRequestIdRef.current !== requestId) return;
        setAssignees(assigneesRes.data);
      },
      failure => {
        if (controller.signal.aborted || assigneesRequestIdRef.current !== requestId) return;
        setAssignees([]);
        setAssigneesError(failure instanceof Error ? failure.message : 'Could not load eligible staff owners.');
      },
    );
    return () => controller.abort();
  }, [companyId]);

  useEffect(() => {
    const requestId = ++filingRequestIdRef.current;
    const parsed = Number(companyId);
    setFilingsError(null);
    if (!parsed) {
      setFilingRecords([]);
      setFilingMeta(null);
      return;
    }
    const controller = new AbortController();
    void agencyNoticesApi
      .filingRecords(parsed, { search: filingSearch || undefined, page: filingPage }, controller.signal)
      .then(
        filingsRes => {
          if (controller.signal.aborted || filingRequestIdRef.current !== requestId) return;
          const nextMeta = filingsRes.meta ?? null;
          setFilingRecords(filingsRes.data);
          setFilingMeta(nextMeta);
          if (filingsRes.data.length === 0 && filingPage > 1) {
            const clampedPage = Math.max(1, nextMeta?.total_pages ?? 1);
            if (clampedPage < filingPage) {
              setFilingPage(clampedPage);
            }
          }
        },
        failure => {
          if (controller.signal.aborted || filingRequestIdRef.current !== requestId) return;
          setFilingRecords([]);
          setFilingMeta(null);
          setFilingsError(failure instanceof Error ? failure.message : 'Could not load payroll filing records.');
        },
      );
    return () => controller.abort();
  }, [companyId, filingSearch, filingPage]);

  useEffect(() => {
    const requestId = ++amendmentsRequestIdRef.current;
    const parsed = Number(companyId);
    setW2cBatches([]);
    setForm941xCorrections([]);
    setAmendmentsError(null);
    if (!parsed) {
      return;
    }
    const controller = new AbortController();
    void agencyNoticesApi.linkableAmendments(parsed, controller.signal).then(
      amendmentsRes => {
        if (controller.signal.aborted || amendmentsRequestIdRef.current !== requestId) return;
        setW2cBatches(amendmentsRes.data.w2c_batches);
        setForm941xCorrections(amendmentsRes.data.form_941x_corrections);
      },
      failure => {
        if (controller.signal.aborted || amendmentsRequestIdRef.current !== requestId) return;
        setW2cBatches([]);
        setForm941xCorrections([]);
        setAmendmentsError(failure instanceof Error ? failure.message : 'Could not load linkable amendments.');
      },
    );
    return () => controller.abort();
  }, [companyId]);

  const displayedFilingOptions = useMemo(() => {
    if (!selectedFilingOption || !linkedFilingId || String(selectedFilingOption.id) !== linkedFilingId) {
      return filingRecords;
    }
    if (filingRecords.some(record => record.id === selectedFilingOption.id)) {
      return filingRecords;
    }
    return [selectedFilingOption, ...filingRecords];
  }, [filingRecords, linkedFilingId, selectedFilingOption]);

  const showRoutingWarning = useMemo(
    () => hasPayrollTaxRoutingWarning(noticeCode, title),
    [noticeCode, title],
  );
  const showEtWarning = agency === 'irs' || agency === 'ssa';

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    if (!companyId) {
      setError('Select a client company.');
      return;
    }
    setSubmitting(true);
    try {
      const response = await agencyNoticesApi.create({
        company_id: Number(companyId),
        agency,
        notice_code: noticeCode.trim(),
        title: title.trim(),
        tax_year: taxYear ? Number(taxYear) : null,
        quarter: quarter ? Number(quarter) : null,
        notice_date: noticeDate,
        received_on: receivedOn,
        response_due_on: responseDueOn || null,
        assigned_to_id: assignedToId ? Number(assignedToId) : null,
        linked_filing_record_id: linkedFilingId ? Number(linkedFilingId) : null,
        linked_w2c_batch_id: linkedW2cBatchId ? Number(linkedW2cBatchId) : null,
        linked_form_941x_id: linkedForm941xId ? Number(linkedForm941xId) : null,
        note: note.trim() || null,
      });
      notify({ tone: 'success', message: 'Agency notice logged.' });
      onCreated(response.data);
    } catch (failure) {
      notify({ tone: 'error', message: failure instanceof Error ? failure.message : 'Could not save agency notice.' });
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={next => { if (!next) onClose(); }}>
      <DialogContent className="w-full max-w-2xl">
        <DialogHeader>
          <DialogTitle>Log Agency Notice</DialogTitle>
          <DialogDescription>
            Staff-only employer payroll notice record. Never visible in the Client Portal.
          </DialogDescription>
        </DialogHeader>

        <form onSubmit={e => void handleSubmit(e)} className="mt-4 space-y-4">
          <Alert tone="info" className="text-xs leading-5">
            {AGENCY_NOTICE_SCOPE_CUE}
          </Alert>

          {showRoutingWarning && (
            <Alert tone="warning" role="alert" data-testid="routing-warning-banner">
              <div className="flex items-start gap-2.5">
                <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-warning-800" aria-hidden="true" />
                <div>
                  <p className="font-semibold">Possible income-tax or GRT notice</p>
                  <p className="mt-0.5">{AGENCY_NOTICE_ROUTING_WARNING}</p>
                </div>
              </div>
            </Alert>
          )}

          {error && <Alert tone="error">{error}</Alert>}

          <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div>
              <Label htmlFor="create-notice-company">Client company *</Label>
              <Select
                id="create-notice-company"
                value={companyId}
                onChange={e => handleCompanyChange(e.target.value)}
                required
              >
                {eligibleCompanies.map(company => (
                  <option key={company.id} value={String(company.id)}>
                    {company.name}
                    {company.is_demo ? ' (Demo)' : ''}
                  </option>
                ))}
              </Select>
            </div>

            <div>
              <Label htmlFor="create-notice-agency">Agency *</Label>
              <Select
                id="create-notice-agency"
                value={agency}
                onChange={e => setAgency(e.target.value as AgencyNoticeAgency)}
                required
              >
                {AGENCY_OPTIONS.map(option => (
                  <option key={option.value} value={option.value}>
                    {option.label}
                  </option>
                ))}
              </Select>
            </div>
          </div>

          {showEtWarning && (
            <p className="inline-flex items-center gap-1.5 rounded-lg bg-warning-50 px-3 py-1.5 text-xs font-medium text-warning-900">
              <Clock className="h-3.5 w-3.5 shrink-0" aria-hidden="true" />
              {EASTERN_TIME_CUTOFF_MESSAGE}
            </p>
          )}

          <div className="grid grid-cols-1 gap-4 sm:grid-cols-3">
            <div>
              <Label htmlFor="create-notice-code">Notice code *</Label>
              <Input
                id="create-notice-code"
                value={noticeCode}
                onChange={e => setNoticeCode(e.target.value)}
                placeholder="e.g., CP161, LTR 2645C, DRT-W1"
                aria-describedby="create-notice-code-help"
                required
              />
              <p id="create-notice-code-help" className="mt-1 text-xs text-neutral-600">Usually near the top of the letter. If it has none, type None.</p>
            </div>

            <div className="sm:col-span-2">
              <Label htmlFor="create-notice-title">Title / subject *</Label>
              <Input
                id="create-notice-title"
                value={title}
                onChange={e => setTitle(e.target.value)}
                placeholder="e.g., Form 941 Q2 deposit mismatch"
                required
              />
            </div>
          </div>

          <div className="grid grid-cols-1 gap-4 sm:grid-cols-3">
            <div>
              <Label htmlFor="create-notice-date">Notice date *</Label>
              <Input
                id="create-notice-date"
                type="date"
                value={noticeDate}
                onChange={e => setNoticeDate(e.target.value)}
                required
              />
            </div>
            <div>
              <Label htmlFor="create-received-on">Received on (ChST) *</Label>
              <Input
                id="create-received-on"
                type="date"
                value={receivedOn}
                onChange={e => setReceivedOn(e.target.value)}
                required
              />
            </div>
            <div>
              <Label htmlFor="create-due-on">Response due on (ChST)</Label>
              <Input
                id="create-due-on"
                type="date"
                value={responseDueOn}
                onChange={e => setResponseDueOn(e.target.value)}
              />
            </div>
          </div>

          <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div>
              <Label htmlFor="create-tax-year">Tax year (optional)</Label>
              <Input
                id="create-tax-year"
                type="number"
                min={2000}
                max={2100}
                value={taxYear}
                onChange={e => setTaxYear(e.target.value)}
                placeholder="2026"
              />
            </div>
            <div>
              <Label htmlFor="create-quarter">Quarter (optional)</Label>
              <Select
                id="create-quarter"
                value={quarter}
                onChange={e => setQuarter(e.target.value)}
              >
                <option value="">Annual / N/A</option>
                <option value="1">Q1</option>
                <option value="2">Q2</option>
                <option value="3">Q3</option>
                <option value="4">Q4</option>
              </Select>
            </div>
          </div>

          <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div>
              <Label htmlFor="create-assignee">Assigned staff owner</Label>
              <Select
                id="create-assignee"
                value={assignedToId}
                onChange={e => setAssignedToId(e.target.value)}
              >
                <option value="">Unassigned</option>
                {assignees.map(staff => (
                  <option key={staff.id} value={String(staff.id)}>
                    {staff.name}
                  </option>
                ))}
              </Select>
              {assigneesError && (
                <p role="alert" className="mt-1 text-xs text-danger-700">
                  {assigneesError}
                </p>
              )}
            </div>

            <div className="space-y-1.5">
              <Label htmlFor="create-filing-record">Linked payroll filing (optional)</Label>
              <Input
                id="create-filing-search"
                aria-label="Search payroll filings"
                value={filingSearch}
                onChange={e => {
                  setFilingSearch(e.target.value);
                  setFilingPage(1);
                }}
                placeholder="Search by confirmation #, type, or year..."
              />
              <Select
                id="create-filing-record"
                value={linkedFilingId}
                onChange={e => {
                  const nextId = e.target.value;
                  setLinkedFilingId(nextId);
                  if (!nextId) {
                    setSelectedFilingOption(null);
                  } else {
                    const matched =
                      displayedFilingOptions.find(record => String(record.id) === nextId) ?? null;
                    setSelectedFilingOption(matched);
                  }
                }}
              >
                <option value="">None</option>
                {displayedFilingOptions.map(record => (
                  <option key={record.id} value={String(record.id)}>
                    {record.display_name} · {record.tax_year}
                    {record.quarter ? ` Q${record.quarter}` : ''} ({record.confirmation_number})
                  </option>
                ))}
              </Select>
              {filingsError && (
                <p role="alert" className="text-xs text-danger-700">
                  {filingsError}
                </p>
              )}
              {(filingPage > 1 || (filingMeta && filingMeta.total_pages > 1)) && (
                <div className="flex items-center justify-between text-xs text-neutral-600">
                  <span>
                    {filingMeta && filingMeta.total_pages > 0
                      ? `Page ${filingMeta.page} of ${filingMeta.total_pages}`
                      : `Page ${filingPage}`}
                  </span>
                  <div className="flex gap-1.5">
                    <Button
                      type="button"
                      size="sm"
                      variant="outline"
                      onClick={() => setFilingPage(current => Math.max(1, current - 1))}
                      disabled={filingPage <= 1}
                    >
                      Previous
                    </Button>
                    <Button
                      type="button"
                      size="sm"
                      variant="outline"
                      onClick={() =>
                        setFilingPage(current =>
                          filingMeta ? Math.min(filingMeta.total_pages, current + 1) : current + 1,
                        )
                      }
                      disabled={!filingMeta || filingPage >= filingMeta.total_pages}
                    >
                      Next
                    </Button>
                  </div>
                </div>
              )}
            </div>
          </div>

          <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div>
              <Label htmlFor="create-linked-w2c-batch">Linked W-2c batch (optional)</Label>
              <Select
                id="create-linked-w2c-batch"
                value={linkedW2cBatchId}
                onChange={e => setLinkedW2cBatchId(e.target.value)}
              >
                <option value="">None</option>
                {w2cBatches.map(batch => (
                  <option key={batch.id} value={String(batch.id)}>
                    {batch.label} ({batch.status_label ?? batch.status.replace(/_/g, ' ')})
                  </option>
                ))}
              </Select>
            </div>

            <div>
              <Label htmlFor="create-linked-form-941x">Linked Form 941-X correction (optional)</Label>
              <Select
                id="create-linked-form-941x"
                value={linkedForm941xId}
                onChange={e => setLinkedForm941xId(e.target.value)}
              >
                <option value="">None</option>
                {form941xCorrections.map(correction => (
                  <option key={correction.id} value={String(correction.id)}>
                    {correction.label} ({correction.status.replace(/_/g, ' ')})
                  </option>
                ))}
              </Select>
            </div>
          </div>

          {amendmentsError && (
            <p role="alert" className="text-xs text-danger-700">
              {amendmentsError}
            </p>
          )}

          <div>
            <Label htmlFor="create-notice-note">Initial internal note (optional)</Label>
            <Textarea
              id="create-notice-note"
              rows={2}
              value={note}
              onChange={e => setNote(e.target.value)}
              placeholder="Cross-reference details or first triage notes..."
            />
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" onClick={onClose} disabled={submitting}>
              Cancel
            </Button>
            <Button type="submit" disabled={submitting}>
              {submitting ? 'Saving…' : 'Save Agency Notice'}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

interface AgencyNoticeDetailDialogProps {
  noticeId: number;
  onClose: () => void;
  onChanged: () => void;
}

function AgencyNoticeDetailDialog({ noticeId, onClose, onChanged }: AgencyNoticeDetailDialogProps) {
  const [notice, setNotice] = useState<AgencyNoticeDetail | null>(null);
  const { notify, dismiss } = useFeedback();
  // A download sends no success toast, so a retry withdraws its earlier failure.
  const downloadFailure = useRef<string | null>(null);
  const [assignees, setAssignees] = useState<AgencyNoticeAssigneeOption[]>([]);
  const [assigneesLoaded, setAssigneesLoaded] = useState(false);
  const [assigneesError, setAssigneesError] = useState<string | null>(null);
  const [linkableDocs, setLinkableDocs] = useState<LinkableClientDocumentOption[]>([]);
  const [linkDocSearch, setLinkDocSearch] = useState('');
  const [linkDocPage, setLinkDocPage] = useState(1);
  const [linkDocMeta, setLinkDocMeta] = useState<AgencyNoticePickerMeta | null>(null);
  const [linkDocsError, setLinkDocsError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [busyAction, setBusyAction] = useState<string | null>(null);

  const [status, setStatus] = useState<AgencyNoticeStatus>('open');
  const [assignedToId, setAssignedToId] = useState('');
  const [responseDueOn, setResponseDueOn] = useState('');
  const [receiptReference, setReceiptReference] = useState('');
  const [disposition, setDisposition] = useState<AgencyNoticeDisposition | ''>('');
  const [resolutionSummary, setResolutionSummary] = useState('');
  const [linkedW2cBatchId, setLinkedW2cBatchId] = useState('');
  const [linkedForm941xId, setLinkedForm941xId] = useState('');
  const [w2cBatches, setW2cBatches] = useState<AgencyNoticeW2cBatchSummary[]>([]);
  const [form941xCorrections, setForm941xCorrections] = useState<AgencyNoticeForm941xSummary[]>([]);
  const [amendmentsError, setAmendmentsError] = useState<string | null>(null);
  const [noteInput, setNoteInput] = useState('');

  const [uploadFile, setUploadFile] = useState<File | null>(null);
  const uploadInputRef = useRef<HTMLInputElement | null>(null);
  const [uploadTitle, setUploadTitle] = useState('');
  const [uploadRole, setUploadRole] = useState<AgencyNoticeDocumentRole>('notice_copy');
  const [linkDocId, setLinkDocId] = useState('');
  const [selectedLinkDocOption, setSelectedLinkDocOption] = useState<LinkableClientDocumentOption | null>(null);
  const [linkRole, setLinkRole] = useState<AgencyNoticeDocumentRole>('supporting_evidence');

  const syncForm = useCallback((loaded: AgencyNoticeDetail) => {
    setNotice(loaded);
    setStatus(loaded.status);
    setAssignedToId(loaded.assigned_to_id ? String(loaded.assigned_to_id) : '');
    setResponseDueOn(loaded.response_due_on ?? '');
    setReceiptReference(loaded.receipt_reference ?? '');
    setDisposition(loaded.disposition ?? '');
    setResolutionSummary(loaded.resolution_summary ?? '');
    setLinkedW2cBatchId(loaded.linked_w2c_batch_id ? String(loaded.linked_w2c_batch_id) : '');
    setLinkedForm941xId(loaded.linked_form_941x_id ? String(loaded.linked_form_941x_id) : '');
  }, []);

  // Preserve unsaved workflow form edits and original lock_version when
  // attaching/unlinking proof or recording an internal note.
  const mergeProofAndTimeline = useCallback((updated: AgencyNoticeDetail) => {
    setNotice(current => {
      if (!current) return updated;
      return {
        ...current,
        module_enabled: updated.module_enabled,
        active_document_count: updated.active_document_count,
        proof_document_count: updated.proof_document_count,
        documents: updated.documents,
        proof_history_documents: updated.proof_history_documents,
        events: updated.events,
      };
    });
  }, []);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setError(null);
    setLinkDocId('');
    setSelectedLinkDocOption(null);
    setLinkDocSearch('');
    setLinkDocPage(1);
    void agencyNoticesApi.show(noticeId, controller.signal).then(
      res => {
        if (controller.signal.aborted) return;
        syncForm(res.data);
        setLoading(false);
      },
      failure => {
        if (controller.signal.aborted) return;
        setError(failure instanceof Error ? failure.message : 'Could not load notice details.');
        setLoading(false);
      },
    );
    return () => controller.abort();
  }, [noticeId, syncForm]);

  const noticeCompanyId = notice?.company_id ?? null;

  useEffect(() => {
    if (!noticeCompanyId) {
      setAssignees([]);
      setAssigneesLoaded(false);
      setAssigneesError(null);
      return;
    }
    const controller = new AbortController();
    setAssigneesLoaded(false);
    setAssigneesError(null);
    void agencyNoticesApi.assignees(noticeCompanyId, controller.signal).then(
      aRes => {
        if (controller.signal.aborted) return;
        setAssignees(aRes.data);
        setAssigneesLoaded(true);
      },
      failure => {
        if (controller.signal.aborted) return;
        setAssignees([]);
        setAssigneesLoaded(false);
        setAssigneesError(failure instanceof Error ? failure.message : 'Could not load eligible staff owners.');
      },
    );
    return () => controller.abort();
  }, [noticeCompanyId]);

  useEffect(() => {
    if (!noticeCompanyId) {
      setLinkableDocs([]);
      setLinkDocMeta(null);
      setLinkDocsError(null);
      return;
    }
    const controller = new AbortController();
    setLinkDocsError(null);
    void agencyNoticesApi
      .linkableDocuments(noticeCompanyId, { search: linkDocSearch || undefined, page: linkDocPage }, controller.signal)
      .then(
        dRes => {
          if (controller.signal.aborted) return;
          const nextMeta = dRes.meta ?? null;
          setLinkableDocs(dRes.data);
          setLinkDocMeta(nextMeta);
          if (dRes.data.length === 0 && linkDocPage > 1) {
            const clampedPage = Math.max(1, nextMeta?.total_pages ?? 1);
            if (clampedPage < linkDocPage) {
              setLinkDocPage(clampedPage);
            }
          }
        },
        failure => {
          if (controller.signal.aborted) return;
          setLinkableDocs([]);
          setLinkDocMeta(null);
          setLinkDocsError(failure instanceof Error ? failure.message : 'Could not load linkable client documents.');
        },
      );
    return () => controller.abort();
  }, [noticeCompanyId, linkDocSearch, linkDocPage]);

  useEffect(() => {
    if (!noticeCompanyId) {
      setW2cBatches([]);
      setForm941xCorrections([]);
      setAmendmentsError(null);
      return;
    }
    const controller = new AbortController();
    setAmendmentsError(null);
    void agencyNoticesApi.linkableAmendments(noticeCompanyId, controller.signal).then(
      res => {
        if (controller.signal.aborted) return;
        setW2cBatches(res.data.w2c_batches);
        setForm941xCorrections(res.data.form_941x_corrections);
      },
      failure => {
        if (controller.signal.aborted) return;
        setW2cBatches([]);
        setForm941xCorrections([]);
        setAmendmentsError(failure instanceof Error ? failure.message : 'Could not load linkable amendments.');
      },
    );
    return () => controller.abort();
  }, [noticeCompanyId]);

  const handleSaveChanges = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!notice) return;
    setError(null);
    setBusyAction('save');
    try {
      const initialAssignedToId = notice.assigned_to_id != null ? String(notice.assigned_to_id) : '';
      const initialLinkedW2cBatchId = notice.linked_w2c_batch_id != null ? String(notice.linked_w2c_batch_id) : '';
      const initialLinkedForm941xId = notice.linked_form_941x_id != null ? String(notice.linked_form_941x_id) : '';
      const payload: UpdateAgencyNoticeInput = {
        status,
        response_due_on: responseDueOn || null,
        receipt_reference: receiptReference.trim() || null,
        disposition: isClosedStatus(status) ? (disposition || null) : null,
        resolution_summary: resolutionSummary.trim() || null,
        lock_version: notice.lock_version,
      };
      if (assignedToId !== initialAssignedToId) {
        payload.assigned_to_id = assignedToId ? Number(assignedToId) : null;
      }
      if (linkedW2cBatchId !== initialLinkedW2cBatchId) {
        payload.linked_w2c_batch_id = linkedW2cBatchId ? Number(linkedW2cBatchId) : null;
      }
      if (linkedForm941xId !== initialLinkedForm941xId) {
        payload.linked_form_941x_id = linkedForm941xId ? Number(linkedForm941xId) : null;
      }
      const res = await agencyNoticesApi.update(notice.id, payload);
      syncForm(res.data);
      notify({ tone: 'success', message: 'Notice updated.' });
      onChanged();
    } catch (failure) {
      notify({ tone: 'error', message: failure instanceof Error ? failure.message : 'Could not update notice.' });
    } finally {
      setBusyAction(null);
    }
  };

  const handleAddNote = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!notice || !noteInput.trim()) return;
    setError(null);
    setBusyAction('note');
    try {
      const res = await agencyNoticesApi.addNote(notice.id, noteInput.trim());
      mergeProofAndTimeline(res.data);
      setNoteInput('');
      notify({ tone: 'success', message: 'Note added.' });
      onChanged();
    } catch (failure) {
      notify({ tone: 'error', message: failure instanceof Error ? failure.message : 'Could not add note.' });
    } finally {
      setBusyAction(null);
    }
  };

  const handleUpload = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!notice || !uploadFile) return;
    setError(null);
    setBusyAction('upload');
    try {
      const res = await agencyNoticesApi.uploadDocument(notice.id, uploadFile, {
        title: uploadTitle,
        role: uploadRole,
      });
      mergeProofAndTimeline(res.data);
      setUploadFile(null);
      setUploadTitle('');
      if (uploadInputRef.current) uploadInputRef.current.value = '';
      notify({ tone: 'success', message: 'Document uploaded to this notice.' });
      onChanged();
    } catch (failure) {
      notify({ tone: 'error', message: failure instanceof Error ? failure.message : 'Could not upload document.' });
    } finally {
      setBusyAction(null);
    }
  };

  const handleLinkExisting = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!notice || !linkDocId) return;
    setError(null);
    setBusyAction('link');
    try {
      const res = await agencyNoticesApi.linkDocument(notice.id, Number(linkDocId), linkRole);
      mergeProofAndTimeline(res.data);
      setLinkDocId('');
      setSelectedLinkDocOption(null);
      notify({ tone: 'success', message: 'Document linked to this notice.' });
      onChanged();
    } catch (failure) {
      notify({ tone: 'error', message: failure instanceof Error ? failure.message : 'Could not link document.' });
    } finally {
      setBusyAction(null);
    }
  };

  const handleUnlink = async (clientDocumentId: number) => {
    if (!notice) return;
    setError(null);
    setBusyAction(`unlink:${clientDocumentId}`);
    try {
      const res = await agencyNoticesApi.unlinkDocument(notice.id, clientDocumentId);
      mergeProofAndTimeline(res.data);
      notify({ tone: 'success', message: 'Document unlinked.' });
      onChanged();
    } catch (failure) {
      notify({ tone: 'error', message: failure instanceof Error ? failure.message : 'Could not unlink document.' });
    } finally {
      setBusyAction(null);
    }
  };

  const handleDownload = async (clientDocumentId: number, fallbackFilename: string) => {
    if (!notice) return;
    setError(null);
    if (downloadFailure.current) dismiss({ tone: 'error', message: downloadFailure.current });
    downloadFailure.current = null;
    setBusyAction(`download:${clientDocumentId}`);
    try {
      const { blob, filename } = await agencyNoticesApi.downloadDocument(notice.id, clientDocumentId);
      const url = URL.createObjectURL(blob);
      const anchor = document.createElement('a');
      anchor.href = url;
      anchor.download = filename || fallbackFilename;
      document.body.appendChild(anchor);
      anchor.click();
      anchor.remove();
      URL.revokeObjectURL(url);
    } catch (failure) {
      downloadFailure.current = failure instanceof Error ? failure.message : 'Could not download proof document.';
      notify({ tone: 'error', message: downloadFailure.current });
    } finally {
      setBusyAction(null);
    }
  };

  const displayedLinkableDocs = useMemo(() => {
    if (!selectedLinkDocOption || !linkDocId || String(selectedLinkDocOption.id) !== linkDocId) {
      return linkableDocs;
    }
    if (linkableDocs.some(doc => doc.id === selectedLinkDocOption.id)) {
      return linkableDocs;
    }
    return [selectedLinkDocOption, ...linkableDocs];
  }, [linkableDocs, linkDocId, selectedLinkDocOption]);

  const pinnedOwnerLabel = useMemo(() => {
    if (!notice?.assigned_to_id) return null;
    if (assignees.some(staff => staff.id === notice.assigned_to_id)) return null;
    const baseName = notice.assigned_to_name || `User #${notice.assigned_to_id}`;
    if (assigneesLoaded && !assigneesError) {
      return `${baseName} (unavailable — select a new owner)`;
    }
    return baseName;
  }, [assignees, assigneesError, assigneesLoaded, notice]);

  const displayedW2cBatches = useMemo(() => {
    if (!notice?.linked_w2c_batch) return w2cBatches;
    if (w2cBatches.some(batch => batch.id === notice.linked_w2c_batch?.id)) return w2cBatches;
    return [notice.linked_w2c_batch, ...w2cBatches];
  }, [notice?.linked_w2c_batch, w2cBatches]);

  const displayedForm941xCorrections = useMemo(() => {
    if (!notice?.linked_form_941x) return form941xCorrections;
    if (form941xCorrections.some(correction => correction.id === notice.linked_form_941x?.id)) {
      return form941xCorrections;
    }
    return [notice.linked_form_941x, ...form941xCorrections];
  }, [form941xCorrections, notice?.linked_form_941x]);

  const readOnly = notice ? !notice.module_enabled : true;

  return (
    <Dialog open onOpenChange={next => { if (!next) onClose(); }}>
      <DialogContent className="w-full max-w-4xl">
        <DialogHeader>
          <DialogTitle>
            {notice ? `${notice.agency_label} ${notice.notice_code} — ${notice.title}` : 'Agency Notice'}
          </DialogTitle>
          {notice && (
            <DialogDescription>
              {notice.company_name}
              {notice.tax_year ? ` · ${notice.tax_year}${notice.quarter ? ` Q${notice.quarter}` : ' Annual'}` : ''}
              {' · '}Notice dated {formatIsoDate(notice.notice_date)}, received {formatIsoDate(notice.received_on)}
            </DialogDescription>
          )}
        </DialogHeader>

        {loading && <p role="status" className="py-6 text-sm text-neutral-600">Loading notice details…</p>}
        {error && <Alert tone="error" className="mt-3">{error}</Alert>}

        {notice && !loading && (
          <div className="mt-4 space-y-6">
            <div className="flex flex-wrap items-center gap-2">
              <Badge variant={statusBadgeVariant(notice.status)}>{STATUS_LABELS[notice.status]}</Badge>
              {notice.overdue && notice.status !== 'response_sent' && <Badge variant="danger">Overdue (ChST)</Badge>}
              {notice.is_demo && <DemoBadge />}
              {notice.disposition && (
                <Badge variant="outline">Disposition: {DISPOSITION_LABELS[notice.disposition] ?? notice.disposition}</Badge>
              )}
              {notice.linked_filing_record && (
                <Badge variant="info">
                  Linked filing: {notice.linked_filing_record.display_name} ({notice.linked_filing_record.confirmation_number})
                </Badge>
              )}
              {notice.linked_w2c_batch && (
                <Link
                  to={w2cBatchLinkPath(notice.company_id, notice.linked_w2c_batch.id)}
                  data-testid="detail-linked-w2c-link"
                  className="inline-flex min-h-11 items-center gap-1 rounded-full border border-primary-200 bg-primary-50 px-3 py-1.5 text-xs font-medium text-primary-800 hover:bg-primary-100 sm:min-h-7 sm:px-2.5 sm:py-0.5"
                >
                  <Link2 className="h-3 w-3 shrink-0" aria-hidden="true" />
                  Linked W-2c: {notice.linked_w2c_batch.label} ({notice.linked_w2c_batch.status_label ?? notice.linked_w2c_batch.status.replace(/_/g, ' ')})
                  <ArrowUpRight className="h-3 w-3 shrink-0" aria-hidden="true" />
                </Link>
              )}
              {notice.linked_form_941x && (
                <Link
                  to={form941xLinkPath(notice.company_id, notice.linked_form_941x.id)}
                  data-testid="detail-linked-form-941x-link"
                  className="inline-flex min-h-11 items-center gap-1 rounded-full border border-primary-200 bg-primary-50 px-3 py-1.5 text-xs font-medium text-primary-800 hover:bg-primary-100 sm:min-h-7 sm:px-2.5 sm:py-0.5"
                >
                  <Link2 className="h-3 w-3 shrink-0" aria-hidden="true" />
                  Linked 941-X: {notice.linked_form_941x.label}
                  <ArrowUpRight className="h-3 w-3 shrink-0" aria-hidden="true" />
                </Link>
              )}
            </div>

            {readOnly && (
              <Alert tone="warning" data-testid="read-only-history-banner">
                Corrected filings, notices &amp; commit receipts is turned off for this client. Historical notice records, timeline events, and retained proof document downloads remain available in read-only mode.
              </Alert>
            )}

            {notice.eastern_time_cutoff_warning && (
              <Alert tone="warning">
                <span className="inline-flex items-center gap-2 font-medium">
                  <Clock className="h-4 w-4 shrink-0" aria-hidden="true" />
                  {notice.eastern_time_cutoff_message ?? EASTERN_TIME_CUTOFF_MESSAGE}
                </span>
              </Alert>
            )}

            {notice.routing_warning && (
              <Alert tone="warning">
                {notice.routing_warning_message ?? AGENCY_NOTICE_ROUTING_WARNING}
              </Alert>
            )}

            {/* Status & Assignment Form */}
            <form onSubmit={e => void handleSaveChanges(e)} className="space-y-4 rounded-xl border border-neutral-200 bg-neutral-50/60 p-4">
              <h3 className="text-sm font-semibold text-neutral-900">Workflow &amp; Resolution</h3>
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
                <div>
                  <Label htmlFor="detail-status">Status</Label>
                  <Select
                    id="detail-status"
                    value={status}
                    onChange={e => setStatus(e.target.value as AgencyNoticeStatus)}
                    disabled={readOnly || busyAction !== null}
                  >
                    {STATUS_OPTIONS.map(option => (
                      <option key={option.value} value={option.value}>
                        {option.label}
                      </option>
                    ))}
                  </Select>
                </div>

                <div>
                  <Label htmlFor="detail-assignee">Assigned staff owner</Label>
                  <Select
                    id="detail-assignee"
                    value={assignedToId}
                    onChange={e => setAssignedToId(e.target.value)}
                    disabled={readOnly || busyAction !== null}
                  >
                    <option value="">Unassigned</option>
                    {notice.assigned_to_id && pinnedOwnerLabel && (
                      <option value={String(notice.assigned_to_id)}>
                        {pinnedOwnerLabel}
                      </option>
                    )}
                    {assignees.map(staff => (
                      <option key={staff.id} value={String(staff.id)}>
                        {staff.name}
                      </option>
                    ))}
                  </Select>
                  {assigneesError && (
                    <p role="alert" className="mt-1 text-xs text-danger-700">
                      {assigneesError}
                    </p>
                  )}
                </div>

                <div>
                  <Label htmlFor="detail-due-on">Response due (ChST)</Label>
                  <Input
                    id="detail-due-on"
                    type="date"
                    value={responseDueOn}
                    onChange={e => setResponseDueOn(e.target.value)}
                    disabled={readOnly || busyAction !== null}
                  />
                </div>
              </div>

              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                <div>
                  <Label htmlFor="detail-receipt-ref">Receipt / confirmation reference</Label>
                  <Input
                    id="detail-receipt-ref"
                    value={receiptReference}
                    onChange={e => setReceiptReference(e.target.value)}
                    placeholder="e.g., IRS e-Fax ref, certified mail #"
                    disabled={readOnly || busyAction !== null}
                  />
                </div>

                {isClosedStatus(status) && (
                  <div>
                    <Label htmlFor="detail-disposition">Disposition *</Label>
                    <Select
                      id="detail-disposition"
                      value={disposition}
                      onChange={e => setDisposition(e.target.value as AgencyNoticeDisposition)}
                      disabled={readOnly || busyAction !== null}
                      required
                    >
                      <option value="">Select disposition…</option>
                      {DISPOSITION_OPTIONS.map(option => (
                        <option key={option.value} value={option.value}>
                          {option.label}
                        </option>
                      ))}
                    </Select>
                  </div>
                )}
              </div>

              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                <div>
                  <Label htmlFor="detail-linked-w2c-batch">Linked W-2c batch</Label>
                  <Select
                    id="detail-linked-w2c-batch"
                    value={linkedW2cBatchId}
                    onChange={e => setLinkedW2cBatchId(e.target.value)}
                    disabled={readOnly || busyAction !== null}
                  >
                    <option value="">None</option>
                    {displayedW2cBatches.map(batch => (
                      <option key={batch.id} value={String(batch.id)}>
                        {batch.label} ({batch.status_label ?? batch.status.replace(/_/g, ' ')})
                      </option>
                    ))}
                  </Select>
                </div>

                <div>
                  <Label htmlFor="detail-linked-form-941x">Linked Form 941-X correction</Label>
                  <Select
                    id="detail-linked-form-941x"
                    value={linkedForm941xId}
                    onChange={e => setLinkedForm941xId(e.target.value)}
                    disabled={readOnly || busyAction !== null}
                  >
                    <option value="">None</option>
                    {displayedForm941xCorrections.map(correction => (
                      <option key={correction.id} value={String(correction.id)}>
                        {correction.label} ({correction.status.replace(/_/g, ' ')})
                      </option>
                    ))}
                  </Select>
                </div>
              </div>

              {amendmentsError && (
                <p role="alert" className="text-xs text-danger-700">
                  {amendmentsError}
                </p>
              )}

              <div>
                <Label htmlFor="detail-resolution-summary">Resolution summary</Label>
                <Textarea
                  id="detail-resolution-summary"
                  rows={2}
                  value={resolutionSummary}
                  onChange={e => setResolutionSummary(e.target.value)}
                  disabled={readOnly || busyAction !== null}
                  placeholder="Summary of agency response or closing disposition..."
                />
              </div>

              {!readOnly && (
                <div className="flex justify-end">
                  <Button type="submit" disabled={busyAction !== null}>
                    {busyAction === 'save' ? 'Saving…' : 'Save changes'}
                  </Button>
                </div>
              )}
            </form>

            {/* Documents & Retained Proof History */}
            <section className="space-y-4 rounded-xl border border-neutral-200 p-4" aria-label="Documents and proof history">
              <div>
                <h3 className="text-sm font-semibold text-neutral-900">Documents &amp; Retained Proof History</h3>
                <p className="text-xs text-neutral-600">
                  Uploaded notice files are saved as staff-only tax notice documents (never visible in Client Portal) and permanently retained against deletion or archival.
                </p>
              </div>

              {!readOnly && (
                <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
                  <form onSubmit={e => void handleUpload(e)} className="space-y-2.5 rounded-lg border border-neutral-200 bg-neutral-50/70 p-3">
                    <p className="inline-flex items-center gap-1.5 text-xs font-semibold text-neutral-800">
                      <Upload className="h-3.5 w-3.5" aria-hidden="true" />
                      Upload staff-only tax notice file
                    </p>
                    <Input
                      ref={uploadInputRef}
                      type="file"
                      aria-label="Upload notice file"
                      onChange={e => setUploadFile(e.target.files?.[0] ?? null)}
                      disabled={busyAction !== null}
                    />
                    <div className="grid grid-cols-2 gap-2">
                      <div>
                        <Label htmlFor="detail-upload-title" className="text-xs text-neutral-600">
                          Document title (optional)
                        </Label>
                        <Input
                          id="detail-upload-title"
                          value={uploadTitle}
                          onChange={e => setUploadTitle(e.target.value)}
                          placeholder="Optional title"
                          disabled={busyAction !== null}
                        />
                      </div>
                      <div>
                        <Label htmlFor="detail-upload-role" className="text-xs text-neutral-600">
                          Document role
                        </Label>
                        <Select
                          id="detail-upload-role"
                          aria-label="Upload document role"
                          value={uploadRole}
                          onChange={e => setUploadRole(e.target.value as AgencyNoticeDocumentRole)}
                          disabled={busyAction !== null}
                        >
                          {DOCUMENT_ROLE_OPTIONS.map(option => (
                            <option key={option.value} value={option.value}>
                              {option.label}
                            </option>
                          ))}
                        </Select>
                      </div>
                    </div>
                    <Button type="submit" size="sm" className="min-h-11 sm:min-h-9" disabled={!uploadFile || busyAction !== null}>
                      {busyAction === 'upload' ? 'Uploading…' : 'Upload & retain'}
                    </Button>
                  </form>

                  <form onSubmit={e => void handleLinkExisting(e)} className="space-y-2.5 rounded-lg border border-neutral-200 bg-neutral-50/70 p-3">
                    <p className="inline-flex items-center gap-1.5 text-xs font-semibold text-neutral-800">
                      <Link2 className="h-3.5 w-3.5" aria-hidden="true" />
                      Link existing Client Document (no duplicate upload)
                    </p>
                    <div>
                      <Label htmlFor="detail-link-doc-search" className="text-xs text-neutral-600">
                        Search client documents
                      </Label>
                      <Input
                        id="detail-link-doc-search"
                        value={linkDocSearch}
                        onChange={e => {
                          setLinkDocSearch(e.target.value);
                          setLinkDocPage(1);
                        }}
                        placeholder="Filter by title or filename..."
                        disabled={busyAction !== null}
                      />
                    </div>
                    <Select
                      aria-label="Existing client document"
                      value={linkDocId}
                      onChange={e => {
                        const nextId = e.target.value;
                        setLinkDocId(nextId);
                        if (!nextId) {
                          setSelectedLinkDocOption(null);
                        } else {
                          const matched =
                            displayedLinkableDocs.find(doc => String(doc.id) === nextId) ?? null;
                          setSelectedLinkDocOption(matched);
                        }
                      }}
                      disabled={busyAction !== null}
                    >
                      <option value="">Choose an active document…</option>
                      {displayedLinkableDocs.map(doc => (
                        <option key={doc.id} value={String(doc.id)}>
                          {doc.title} ({doc.file_name})
                        </option>
                      ))}
                    </Select>
                    {linkDocsError && (
                      <p role="alert" className="text-xs text-danger-700">
                        {linkDocsError}
                      </p>
                    )}
                    {(linkDocPage > 1 || (linkDocMeta && linkDocMeta.total_pages > 1)) && (
                      <div className="flex items-center justify-between text-xs text-neutral-600">
                        <span>
                          {linkDocMeta && linkDocMeta.total_pages > 0
                            ? `Page ${linkDocMeta.page} of ${linkDocMeta.total_pages}`
                            : `Page ${linkDocPage}`}
                        </span>
                        <div className="flex gap-1.5">
                          <Button
                            type="button"
                            size="sm"
                            variant="outline"
                            onClick={() => setLinkDocPage(current => Math.max(1, current - 1))}
                            disabled={busyAction !== null || linkDocPage <= 1}
                          >
                            Previous
                          </Button>
                          <Button
                            type="button"
                            size="sm"
                            variant="outline"
                            onClick={() =>
                              setLinkDocPage(current =>
                                linkDocMeta ? Math.min(linkDocMeta.total_pages, current + 1) : current + 1,
                              )
                            }
                            disabled={busyAction !== null || !linkDocMeta || linkDocPage >= linkDocMeta.total_pages}
                          >
                            Next
                          </Button>
                        </div>
                      </div>
                    )}
                    <div className="flex items-center gap-2">
                      <Select
                        aria-label="Linked document role"
                        value={linkRole}
                        onChange={e => setLinkRole(e.target.value as AgencyNoticeDocumentRole)}
                        disabled={busyAction !== null}
                      >
                        {DOCUMENT_ROLE_OPTIONS.map(option => (
                          <option key={option.value} value={option.value}>
                            {option.label}
                          </option>
                        ))}
                      </Select>
                      <Button type="submit" size="sm" variant="outline" className="min-h-11 sm:min-h-9" disabled={!linkDocId || busyAction !== null}>
                        {busyAction === 'link' ? 'Linking…' : 'Link'}
                      </Button>
                    </div>
                  </form>
                </div>
              )}

              {/* Active links */}
              <div className="space-y-2">
                <h4 className="text-xs font-semibold uppercase tracking-wide text-neutral-600">
                  Active attached documents ({notice.documents.length})
                </h4>
                {notice.documents.length === 0 ? (
                  <p className="text-xs text-neutral-500">No documents currently linked.</p>
                ) : (
                  <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200">
                    {notice.documents.map(doc => (
                      <li key={doc.id} className="flex flex-wrap items-center justify-between gap-2 p-3 text-sm">
                        <div className="min-w-0">
                          <p className="font-medium text-neutral-900">{doc.title}</p>
                          <p className="text-xs text-neutral-600">
                            {doc.file_name} · {DOCUMENT_ROLE_LABELS[doc.role] ?? doc.role} ·{' '}
                            {doc.visible_to_client ? 'Shared client doc' : 'Staff-only tax notice'}
                          </p>
                        </div>
                        <div className="flex items-center gap-2">
                          <Button
                            type="button"
                            size="sm"
                            variant="outline"
                            className="min-h-11 sm:min-h-9"
                            onClick={() => void handleDownload(doc.client_document_id, doc.file_name)}
                            disabled={busyAction !== null}
                          >
                            <Download className="mr-1 h-3.5 w-3.5" aria-hidden="true" />
                            Download
                          </Button>
                          {!readOnly && (
                            <Button
                              type="button"
                              size="sm"
                              variant="outline"
                              className="min-h-11 sm:min-h-9"
                              onClick={() => void handleUnlink(doc.client_document_id)}
                              disabled={busyAction !== null}
                            >
                              <Unlink className="mr-1 h-3.5 w-3.5" aria-hidden="true" />
                              Unlink
                            </Button>
                          )}
                        </div>
                      </li>
                    ))}
                  </ul>
                )}
              </div>

              {/* Full Retained Proof History (active + unlinked) */}
              <div className="space-y-2">
                <h4 className="text-xs font-semibold uppercase tracking-wide text-neutral-600">
                  Retained Proof History ({notice.proof_history_documents.length})
                </h4>
                {notice.proof_history_documents.length === 0 ? (
                  <p className="text-xs text-neutral-500">No proof documents recorded yet.</p>
                ) : (
                  <ul
                    aria-label="Retained proof history"
                    className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-neutral-50/40"
                  >
                    {notice.proof_history_documents.map(doc => (
                      <li key={doc.client_document_id} className="flex flex-wrap items-center justify-between gap-2 p-3 text-sm">
                        <div className="min-w-0 space-y-0.5">
                          <div className="flex flex-wrap items-center gap-2">
                            <span className="font-medium text-neutral-900">{doc.title}</span>
                            {doc.active ? (
                              <Badge variant="success">Active</Badge>
                            ) : (
                              <Badge variant="default">Unlinked · Retained proof</Badge>
                            )}
                            {doc.evidence_retained && <Badge variant="outline">Retention locked</Badge>}
                          </div>
                          <p className="text-xs text-neutral-600">
                            {doc.file_name} · Attached {formatChstTimestamp(doc.first_attached_at)}
                            {doc.last_unlinked_at ? ` · Unlinked ${formatChstTimestamp(doc.last_unlinked_at)}` : ''}
                          </p>
                        </div>
                        <Button
                          type="button"
                          size="sm"
                          variant="outline"
                          className="min-h-11 sm:min-h-9"
                          aria-label={`Download proof ${doc.file_name}`}
                          onClick={() => void handleDownload(doc.client_document_id, doc.file_name)}
                          disabled={busyAction !== null}
                        >
                          <Download className="mr-1 h-3.5 w-3.5" aria-hidden="true" />
                          Download proof
                        </Button>
                      </li>
                    ))}
                  </ul>
                )}
              </div>
            </section>

            {/* Add Note & Append-Only Timeline */}
            <section className="space-y-3 rounded-xl border border-neutral-200 p-4" aria-label="Notice activity timeline">
              <h3 className="text-sm font-semibold text-neutral-900">Append-Only Timeline</h3>

              {!readOnly && (
                <form onSubmit={e => void handleAddNote(e)} className="flex flex-col gap-2 sm:flex-row">
                  <Input
                    aria-label="Add internal note"
                    value={noteInput}
                    onChange={e => setNoteInput(e.target.value)}
                    placeholder="Record an internal note on this notice…"
                    disabled={busyAction !== null}
                  />
                  <Button type="submit" variant="outline" disabled={!noteInput.trim() || busyAction !== null}>
                    {busyAction === 'note' ? 'Adding…' : 'Add note'}
                  </Button>
                </form>
              )}

              <ol className="space-y-2 border-l-2 border-neutral-200 pl-4">
                {notice.events.map(event => {
                  const amendmentLinkSummary = formatEventAmendmentLinkSummary(event);
                  return (
                    <li key={event.id} className="text-sm">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="font-semibold text-neutral-900">
                          {EVENT_TYPE_LABELS[event.event_type] ?? event.event_type}
                        </span>
                        <span className="text-xs text-neutral-500">
                          {event.actor_name ?? 'Staff'} · {formatChstTimestamp(event.occurred_at)}
                        </span>
                      </div>
                      {event.from_status && event.to_status && (
                        <p className="text-xs text-neutral-600">
                          {STATUS_LABELS[event.from_status as AgencyNoticeStatus] ?? event.from_status} →{' '}
                          {STATUS_LABELS[event.to_status as AgencyNoticeStatus] ?? event.to_status}
                        </p>
                      )}
                      {event.document_file_name && (
                        <p className="text-xs text-neutral-600">Document: {event.document_file_name}</p>
                      )}
                      {amendmentLinkSummary && (
                        <p className="text-xs text-neutral-600">{amendmentLinkSummary}</p>
                      )}
                      {event.note && <p className="mt-0.5 text-xs text-neutral-800">{event.note}</p>}
                    </li>
                  );
                })}
              </ol>
            </section>
          </div>
        )}

        <DialogFooter>
          <Button type="button" variant="outline" onClick={onClose}>
            Close
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
