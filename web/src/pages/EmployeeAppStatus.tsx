import { useCallback, useEffect, useId, useMemo, useState } from 'react';
import { Link } from 'react-router';
import { ArrowDown, ArrowUp, ArrowUpDown, Download } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { AccountCell, AnswerCell, NothingYet, TermsFact } from '@/components/employee-app/AppStatusFacts';
import { RowInvite } from '@/components/employee-app/RowInvite';
import { sendingInvite, UNCONFIRMED_AFTER_MS, useRowInvites } from '@/components/employee-app/useRowInvites';
import { Button, ButtonLink } from '@/components/ui/button';
import { Card } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { Select } from '@/components/ui/select';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { useCompany } from '@/contexts/CompanyContext';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { employeeAppRolloutPath, employeeAppStatusPath, employeePath } from '@/lib/routes';
import { saveBlob } from '@/lib/save-blob';
import { employeeAppOff, employeeAppRolloutApi, groupGone, type RolloutPerson } from '@/services/employee-app-rollout-api';
import {
  employeeAppStatusApi, opensCoverageNote, type AppStatusFilter, type AppStatusQuery, type AppStatusReport, type AppStatusRow,
} from '@/services/employee-app-status-api';

const STATUS_FILTERS: [AppStatusFilter, string][] = [
  ['not_signed_up', 'Not signed up'],
  ['signed_up_no_opens', 'Signed up, no recorded opens'],
  ['invite_expired', 'Invite expired'],
  ['terms_not_accepted', 'Hasn’t accepted terms'],
  ['no_paperless_answer', 'No paperless answer'],
  ['kept_paper', 'Kept paper (needs paper copies)'],
];

// Nobody is asked while paperless delivery is off, and paper continues for everyone.
const PAPERLESS_FILTERS = new Set<AppStatusFilter>(['no_paperless_answer', 'kept_paper']);
// How often a group of invites already going out is checked, as on the invites page.
const GROUP_POLL_MS = 3_000;

type SortKey = 'name' | 'account';
const textLink = 'inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-2 [overflow-wrap:anywhere]';

export function EmployeeAppStatus({ audience }: { audience: 'admin' | 'client' }) {
  const { activeCompany } = useCompany();
  if (!activeCompany) return <WorkspaceLoader label="Loading client" />;
  return <CompanyAppStatus key={`${activeCompany.id}:${audience}`} companyId={activeCompany.id} audience={audience} />;
}

function useDebounced<T>(value: T, delay = 250): T {
  const [debounced, setDebounced] = useState(value);
  useEffect(() => {
    const timer = window.setTimeout(() => setDebounced(value), delay);
    return () => window.clearTimeout(timer);
  }, [value, delay]);
  return debounced;
}

function CompanyAppStatus({ companyId, audience }: { companyId: number; audience: 'admin' | 'client' }) {
  const api = useMemo(() => employeeAppStatusApi(companyId, audience), [companyId, audience]);
  // The result on screen and the exact params it was loaded with: exports use these.
  const [loaded, setLoaded] = useState<{ report: AppStatusReport; params: AppStatusQuery } | null>(null);
  const report = loaded?.report ?? null;
  const [loadError, setLoadError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const [filter, setFilter] = useState<AppStatusFilter | null>(null);
  const [departmentId, setDepartmentId] = useState('');
  const [role, setRole] = useState('');
  const [search, setSearch] = useState('');
  const [sort, setSort] = useState<{ key: SortKey; direction: 'asc' | 'desc' }>({ key: 'name', direction: 'asc' });
  const [downloading, setDownloading] = useState<'csv' | 'xlsx' | null>(null);
  const [downloadError, setDownloadError] = useState('');
  const query = useDebounced(search.trim());
  const searchId = useId();
  // Who can get an invite now, by the invite's own rule (EmployeeAppRollout#person): the
  // report has no email checks, so Invite shows only where the rollout says it would go out.
  const [invitable, setInvitable] = useState<Map<number, RolloutPerson>>(new Map());
  const [invitableAttempt, setInvitableAttempt] = useState(0);
  // Why a row has no Invite button: there is no email to send it to.
  const [missingEmail, setMissingEmail] = useState<Set<number>>(new Set());
  // A login that can only look still gets to the app page, but the link doesn't promise inviting.
  const [canManageInvites, setCanManageInvites] = useState(false);
  // A group of invites already going out when the page opened (or since): Invite waits until it ends.
  const [runningGroup, setRunningGroup] = useState<number | null>(null);
  // When that group was last read; after UNCONFIRMED_AFTER_MS the page stops saying it's going out, as a row does.
  const [groupReadAt, setGroupReadAt] = useState(0);
  const [groupUnconfirmed, setGroupUnconfirmed] = useState(false);
  // Until who can be invited has loaded again, the old list may still offer Invite to someone just invited.
  const [reloadingInvitable, setReloadingInvitable] = useState(false);
  // After an invite ends, reload both who can be invited and everyone's status.
  const reloadAfterInvite = useCallback(() => {
    setReloadingInvitable(true);
    setInvitableAttempt((value) => value + 1);
    setAttempt((value) => value + 1);
  }, []);
  const rowInvites = useRowInvites({ companyId, audience, onFinished: reloadAfterInvite });

  useEffect(() => {
    let current = true;
    void employeeAppRolloutApi(companyId, audience).get().then(({ data }) => {
      if (!current) return;
      setCanManageInvites(data.can_manage_invites);
      const canInvite = data.enabled && data.can_manage_invites;
      setMissingEmail(new Set((data.people ?? []).filter((person) => person.state === 'missing_email' && person.email_problem === 'missing').map((person) => person.id)));
      setInvitable(new Map((canInvite ? data.people ?? [] : []).filter((person) => person.can_invite).map((person) => [person.id, person])));
      setRunningGroup(canInvite && data.invite_batch?.state === 'running' ? data.invite_batch.id : null);
      setGroupReadAt(Date.now());
      setGroupUnconfirmed(false);
      setReloadingInvitable(false);
    }).catch(() => {
      // Without it the page still shows everyone's status; Invite stays on the invites page.
      if (!current) return;
      setInvitable(new Map());
      setMissingEmail(new Set());
      setReloadingInvitable(false);
    });
    return () => { current = false; };
  }, [companyId, audience, invitableAttempt]);

  // Follow that group with the same live refresh the invites page uses, and bring Invite back when it ends.
  useLiveRefresh({
    intervalMs: GROUP_POLL_MS,
    enabled: runningGroup !== null,
    resetKey: runningGroup,
    onRefresh: async (signal) => {
      if (runningGroup === null) return;
      try {
        const { data } = await employeeAppRolloutApi(companyId, audience).group(runningGroup, signal);
        if (data.state === 'running') {
          setGroupReadAt(Date.now());
          setGroupUnconfirmed(false);
          return;
        }
      } catch (caught) {
        if (!groupGone(caught)) throw caught;
      }
      setRunningGroup(null);
      reloadAfterInvite();
    },
  });
  useEffect(() => {
    if (runningGroup === null || groupUnconfirmed) return;
    const timer = setTimeout(() => setGroupUnconfirmed(true), Math.max(0, groupReadAt + UNCONFIRMED_AFTER_MS - Date.now()));
    return () => clearTimeout(timer);
  }, [groupReadAt, groupUnconfirmed, runningGroup]);
  const inviting = runningGroup !== null || reloadingInvitable || rowInvites.busy;
  // Invite shows where the rollout offers it, and stays (with its result) once tapped.
  const showInvite = (id: number) => invitable.has(id) || rowInvites.used(id);

  // Filtering happens in the API, so the export matches what's on screen.
  const params: AppStatusQuery = useMemo(() => ({
    filter: filter ?? undefined, department_id: departmentId || undefined, role: role || undefined, q: query || undefined,
  }), [filter, departmentId, role, query]);

  useEffect(() => {
    let current = true;
    void api.get(params).then(({ data }) => {
      if (current) { setLoaded({ report: data, params }); setLoadError(''); }
    }).catch(() => {
      if (current) setLoadError('Could not load the employee app status. Try again.');
    });
    return () => { current = false; };
  }, [api, params, attempt]);

  // The paperless chips are hidden while paperless delivery is off, so a filter left on from
  // before would hide people with no way to clear it. Drop it and reload.
  const consentOff = report ? !report.delivery_consent_enabled : false;
  useEffect(() => {
    if (consentOff) setFilter((current) => (current && PAPERLESS_FILTERS.has(current) ? null : current));
  }, [consentOff]);

  const rows = useMemo(() => sortRows(report?.employees ?? [], sort.key, sort.direction), [report, sort]);
  const returnTo = employeeAppStatusPath(companyId);
  const recordPath = (employeeId: number) => employeePath(companyId, employeeId, 'overview', { returnTo });
  const toggleSort = (key: SortKey) => setSort((current) => ({
    key, direction: current.key === key && current.direction === 'asc' ? 'desc' : 'asc',
  }));

  // Until the result for the current filters arrives, the screen shows the
  // previous one; exporting then would not match it, so Download waits.
  const stale = !loaded || loaded.params !== params;

  async function download(format: 'csv' | 'xlsx') {
    if (!loaded || stale) return;
    setDownloading(format);
    setDownloadError('');
    try {
      const { blob, filename } = await api.download(format, loaded.params);
      saveBlob(blob, filename || `employee-app-status.${format}`);
    } catch {
      setDownloadError('Could not download the report. Try again.');
    } finally {
      setDownloading(null);
    }
  }

  function inviteOrWhy(row: AppStatusRow) {
    if (showInvite(row.id)) return <RowInvite personId={row.id} personName={row.name} invites={rowInvites} disabled={inviting} />;
    if (!missingEmail.has(row.id)) return null;
    return (
      <p className="text-sm text-neutral-700">
        No email on file.{canManageInvites && <>{' '}<Link className={textLink} to={recordPath(row.id)} aria-label={`Add an email for ${row.name}`}>Add one</Link></>}
      </p>
    );
  }

  const summary = report?.summary;
  return (
    <div>
      <Header title="Who has signed up for the employee app" mobileSticky={false} actions={
        canManageInvites
          ? <ButtonLink to={employeeAppRolloutPath(companyId)}>Invite people</ButtonLink>
          : <Link className={textLink} to={employeeAppRolloutPath(companyId)}>Employee app</Link>
      } />
      <div className="mx-auto max-w-6xl space-y-5 p-4 sm:p-6 lg:p-8">
        {loadError && <div className="flex flex-wrap items-center gap-2"><p role="alert" className="text-sm text-danger-700">{loadError}</p><Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button></div>}
        {runningGroup !== null && <p role="status" className="text-sm text-neutral-700">{groupUnconfirmed
          ? 'We couldn’t confirm these invites were sent. Refresh the page to check. Invite stays off on each row until we can.'
          : 'Invites are going out now. Invite comes back on each row when they finish.'}</p>}
        {!report && !loadError && <WorkspaceLoader label="Loading employee app status" />}
        {report && summary && <>
          {!report.enabled && <p role="status" className="rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-800">{employeeAppOff}</p>}
          <section aria-label="Summary" className="space-y-3">
            <p className="text-2xl font-semibold text-neutral-950">
              <span className="tabular-nums">{summary.signed_up}</span> of <span className="tabular-nums">{summary.total}</span> signed up
              <span className="text-neutral-500"> · </span>
              <span className="tabular-nums">{summary.opened}</span> {summary.opened === 1 ? 'has' : 'have'} opened the app
            </p>
            <p className="text-sm text-neutral-700">
              Signed up means their app account works now. {opensCoverageNote(report.opens_recorded_since)}
            </p>
            {!report.delivery_consent_enabled && (
              <p className="text-sm text-neutral-700">Employees aren’t asked about paperless pay stubs or W-2GU yet. Paper copies continue for everyone.</p>
            )}
          </section>

          <section aria-label="Filters" className="space-y-3">
            <div>
              <div className="-m-2 flex flex-nowrap gap-2 overflow-x-auto p-2" role="group" aria-label="Show only" data-scroll-row>
                <FilterChip label="All active employees" count={summary.total} pressed={filter === null} onClick={() => setFilter(null)} />
                {STATUS_FILTERS.filter(([key]) => report.delivery_consent_enabled || !PAPERLESS_FILTERS.has(key)).map(([key, label]) => (
                  <FilterChip key={key} label={label} count={summary[key]} pressed={filter === key}
                    onClick={() => setFilter((current) => (current === key ? null : key))} />
                ))}
              </div>
            </div>
            <div className="grid gap-3 sm:grid-cols-3">
              <div className="space-y-1.5">
                <label htmlFor={searchId} className="text-sm font-semibold text-neutral-800">Search by name</label>
                <Input id={searchId} type="search" value={search} onChange={(event) => setSearch(event.target.value)} className="text-base" autoComplete="off" />
              </div>
              {report.departments.length > 0 && (
                <Select label="Department" value={departmentId} onChange={(event) => setDepartmentId(event.target.value)}
                  options={[{ value: '', label: 'All departments' }, ...report.departments.map((department) => ({ value: String(department.id), label: department.name }))]} />
              )}
              {report.roles.length > 0 && (
                <Select label="Role" value={role} onChange={(event) => setRole(event.target.value)}
                  options={[{ value: '', label: 'All roles' }, ...report.roles.map((name) => ({ value: name, label: name }))]} />
              )}
            </div>
            <div className="flex flex-wrap items-center justify-between gap-2">
              <p role="status" aria-live="polite" className="text-sm text-neutral-700">
                {stale ? 'Updating…' : `Showing ${rows.length} ${rows.length === 1 ? 'employee' : 'employees'}`}
              </p>
              <div role="group" aria-label="Download this list" className="flex flex-wrap items-center gap-1">
                <span className="text-sm text-neutral-700">Download</span>
                <Button type="button" variant="ghost" className="gap-2" loading={downloading === 'csv'} disabled={downloading !== null || stale} onClick={() => void download('csv')}>
                  <Download aria-hidden="true" className="size-4" /> CSV
                </Button>
                <Button type="button" variant="ghost" className="gap-2" loading={downloading === 'xlsx'} disabled={downloading !== null || stale} onClick={() => void download('xlsx')}>
                  <Download aria-hidden="true" className="size-4" /> Excel
                </Button>
              </div>
            </div>
            {downloadError && <p role="alert" className="text-sm text-danger-700">{downloadError}</p>}
          </section>

          {rows.length === 0 ? (
            <p className="rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-700">No employees match these filters.</p>
          ) : <>
            <div className="sm:hidden">
              <Select label="Sort by" value={`${sort.key}:${sort.direction}`}
                onChange={(event) => {
                  const [key, direction] = event.target.value.split(':') as [SortKey, 'asc' | 'desc'];
                  setSort({ key, direction });
                }}
                options={[
                  { value: 'name:asc', label: 'Name, A to Z' },
                  { value: 'name:desc', label: 'Name, Z to A' },
                  { value: 'account:asc', label: 'App account, needs attention first' },
                  { value: 'account:desc', label: 'App account, signed up first' },
                ]} />
            </div>
            <ul className="space-y-3 sm:hidden" aria-label="Employees">
              {rows.map((row) => (
                <li key={row.id}>
                  <MobileRecordCard>
                    <Link className="inline-flex min-h-11 items-center text-base font-semibold text-primary-800 underline underline-offset-2 [overflow-wrap:anywhere]" to={recordPath(row.id)}>{row.name}</Link>
                    {(row.department || row.role) && <p className="mt-1 text-sm text-neutral-600">{[row.department?.name, row.role].filter(Boolean).join(' · ')}</p>}
                    <div className="mt-1 flex flex-wrap items-start justify-between gap-x-3 gap-y-2">
                      <AccountCell account={row.account} showLastOpened sending={sendingInvite(rowInvites, row.id)} />
                      {inviteOrWhy(row)}
                    </div>
                    {/* Terms and paperless answers come with signing up, so until then there is nothing to list. */}
                    {answered(row) && <div className="mt-3 grid grid-cols-2 gap-3">
                      <MobileField label="Terms" value={<TermsFact terms={row.terms} />} className="col-span-2" />
                      <MobileField label="Pay stubs" value={<AnswerCell fact={row.pay_statements} notAsked={!report.delivery_consent_enabled} />} />
                      <MobileField label="W-2GU" value={<AnswerCell fact={row.w2gu} notAsked={!report.delivery_consent_enabled} />} />
                    </div>}
                  </MobileRecordCard>
                </li>
              ))}
            </ul>
            <Card className="hidden sm:block">
              <Table>
                <TableHeader>
                  <TableRow>
                    <SortHead label="Employee" column="name" sort={sort} onToggle={toggleSort} />
                    <SortHead label="App account" column="account" sort={sort} onToggle={toggleSort} />
                    <TableHead>Terms</TableHead>
                    <TableHead>Pay stubs</TableHead>
                    <TableHead>W-2GU</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {rows.map((row) => (
                    <TableRow key={row.id}>
                      <TableCell>
                        <div className="w-48 whitespace-normal [overflow-wrap:anywhere]">
                          <Link className="font-semibold text-primary-800 underline underline-offset-2" to={recordPath(row.id)}>{row.name}</Link>
                          {(row.department || row.role) && <p className="text-xs text-neutral-600">{[row.department?.name, row.role].filter(Boolean).join(' · ')}</p>}
                        </div>
                      </TableCell>
                      <TableCell className="whitespace-normal">
                        <AccountCell account={row.account} showLastOpened sending={sendingInvite(rowInvites, row.id)} />
                        <div className="mt-2 empty:hidden">{inviteOrWhy(row)}</div>
                      </TableCell>
                      <TableCell>{row.account.status === 'not_invited' && !row.terms.accepted_at ? <NothingYet /> : <TermsFact terms={row.terms} />}</TableCell>
                      <TableCell>{answered(row) ? <AnswerCell fact={row.pay_statements} notAsked={!report.delivery_consent_enabled} /> : <NothingYet />}</TableCell>
                      <TableCell>{answered(row) ? <AnswerCell fact={row.w2gu} notAsked={!report.delivery_consent_enabled} /> : <NothingYet />}</TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            </Card>
          </>}
        </>}
      </div>
    </div>
  );
}

function FilterChip({ label, count, pressed, onClick }: { label: string; count: number; pressed: boolean; onClick: () => void }) {
  return (
    <button type="button" aria-pressed={pressed} onClick={onClick}
      className={`inline-flex min-h-11 shrink-0 items-center gap-2 whitespace-nowrap rounded-full border px-4 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 ${pressed
        ? 'border-primary-700 bg-primary-700 text-white'
        : 'border-neutral-300 bg-white text-neutral-800 hover:border-primary-300'}`}>
      {label}{' '}
      <span className={`tabular-nums ${pressed ? 'text-white' : 'text-neutral-600'}`}>{count}</span>
    </button>
  );
}

function SortHead({ label, column, sort, onToggle }: {
  label: string;
  column: SortKey;
  sort: { key: SortKey; direction: 'asc' | 'desc' };
  onToggle: (column: SortKey) => void;
}) {
  const active = sort.key === column;
  const Icon = !active ? ArrowUpDown : sort.direction === 'asc' ? ArrowUp : ArrowDown;
  return (
    <TableHead aria-sort={active ? (sort.direction === 'asc' ? 'ascending' : 'descending') : 'none'} className="bg-gray-50">
      <button type="button" onClick={() => onToggle(column)}
        className="inline-flex min-h-11 items-center gap-1.5 rounded text-left text-xs font-medium text-neutral-600 hover:text-neutral-900">
        {label}
        <Icon aria-hidden="true" className="size-3.5" />
      </button>
    </TableHead>
  );
}

/** Signed up, or answered during an earlier sign-up: answers on record always show. */
function answered(row: AppStatusRow): boolean {
  return row.account.signed_up || !!row.terms.accepted_at || [row.pay_statements, row.w2gu].some((fact) => !!fact.answered_at);
}

const ACCOUNT_ORDER = ['not_invited', 'invite_expired', 'locked', 'reinvited', 'invited', 'revoked', 'deactivated', 'former', 'active'];

function sortRows(rows: AppStatusRow[], key: SortKey, direction: 'asc' | 'desc'): AppStatusRow[] {
  const value = (row: AppStatusRow): string | number => {
    switch (key) {
      case 'account': return ACCOUNT_ORDER.indexOf(row.account.status);
      default: return row.name.toLowerCase();
    }
  };
  const sign = direction === 'asc' ? 1 : -1;
  // Array#sort is stable, so ties keep the API's name order.
  return [...rows].sort((a, b) => {
    const left = value(a);
    const right = value(b);
    return left < right ? -sign : left > right ? sign : 0;
  });
}
