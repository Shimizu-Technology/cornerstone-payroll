import { useCallback, useEffect, useId, useState, type FormEvent, type ReactNode } from 'react';
import { Link } from 'react-router';
import { DemoBadge } from '@/components/ui/demo-badge';
import { Header } from '@/components/layout/Header';
import { EmployeeAppTurnOnStep } from '@/components/employee-app/EmployeeAppTurnOnStep';
import { InviteGroupProgress } from '@/components/employee-app/InviteGroupProgress';
import { InviteList } from '@/components/employee-app/InviteList';
import { PrintedInvites } from '@/components/employee-app/PrintedInvites';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { useCompany } from '@/contexts/CompanyContext';
import { employeeAppRolloutPath, employeeAppSettingsPath, employeeAppStatusPath, employeeContactDetailsPath, employeePath } from '@/lib/routes';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import {
  employeeAppOff, employeeAppRolloutApi, formatEmployeeAppDate,
  type EmployeeAppRollout as Rollout, type InviteBatch, type PrintedInvite, type WaveOutcome,
} from '@/services/employee-app-rollout-api';
const textLink = 'inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-2 [overflow-wrap:anywhere]';

export function EmployeeAppRollout({ audience }: { audience: 'admin' | 'client' }) {
  const { activeCompany } = useCompany();
  const canManageSettings = useSelectedCompanyCapability('manage_client_administration');
  const viewOnly = useClientViewOnly() && audience === 'client';
  if (!activeCompany) return <WorkspaceLoader label="Loading client" />;
  return <CompanyRollout key={`${activeCompany.id}:${audience}`} companyId={activeCompany.id} companyName={activeCompany.name} audience={audience}
    showSettings={audience === 'client' ? !viewOnly : canManageSettings} />;
}

/** Of two reads of the company's invite groups, the one to show: the newer group, and never a step back in the same one. */
function newestRead(previous: InviteBatch | null, next: InviteBatch): InviteBatch {
  if (!previous || next.id > previous.id) return next;
  if (next.id < previous.id || next.done < previous.done) return previous;
  if (previous.state === 'finished') return next.state === 'finished' ? next : previous;
  // A stopped group whose job starts again has done more; with the same count, "running" is an old answer.
  return previous.state === 'stopped' && next.state === 'running' && next.done === previous.done ? previous : next;
}

function CompanyRollout({ companyId, companyName, audience, showSettings }: {
  companyId: number;
  companyName: string;
  audience: 'admin' | 'client';
  showSettings: boolean;
}) {
  const [rollout, setRollout] = useState<Rollout | null>(null);
  const [loadError, setLoadError] = useState('');
  const [attempt, setAttempt] = useState(0);
  // The newest group, as last read by the page, its progress panel or a row, so they never disagree.
  const [latestGroup, setLatestGroup] = useState<InviteBatch | null>(null);
  // A group the server no longer has.
  const [goneGroup, setGoneGroup] = useState<number | null>(null);
  const [hiddenGroup, setHiddenGroup] = useState<number | null>(null);
  // The progress panel couldn't read the running group, so the list stops saying it's going out.
  const [groupUnconfirmed, setGroupUnconfirmed] = useState(false);
  const activeDemo = useCompany().activeCompany?.demo;
  const firm = useFirmName();
  const showGroup = useCallback((next: InviteBatch) => setLatestGroup((previous) => newestRead(previous, next)), []);
  // Until the reload lands, the list may still offer an invite to someone just invited.
  const [reloading, setReloading] = useState(false);
  const refresh = useCallback(() => { setReloading(true); setAttempt((value) => value + 1); }, []);
  const dropGroup = useCallback((batchId: number) => { setGoneGroup(batchId); refresh(); }, [refresh]);
  const getRollout = useCallback(() => employeeAppRolloutApi(companyId, audience).get(), [companyId, audience]);

  useEffect(() => {
    let current = true;
    void getRollout().then(({ data }) => {
      if (!current) return;
      setRollout(data);
      setLoadError('');
      setReloading(false);
      if (data.invite_batch) showGroup(data.invite_batch);
    }).catch(() => {
      if (current) setLoadError('Could not load the company rollout. Try again.');
    });
    return () => { current = false; };
  }, [getRollout, attempt, showGroup]);

  function recordPath(employeeId: number) {
    return employeePath(companyId, employeeId, 'overview', { returnTo: employeeAppRolloutPath(companyId) });
  }
  const group = latestGroup && latestGroup.id !== goneGroup ? latestGroup : null;
  const shownGroup = group && group.id !== hiddenGroup ? group : null;

  return (
    <div>
      <Header title="Employee app" mobileSticky={false} actions={(
        <div className="flex flex-wrap gap-x-4">
          <Link className={textLink} to={employeeAppStatusPath(companyId)}>Who has signed up</Link>
          {showSettings && <Link className={textLink} to={employeeAppSettingsPath(companyId)}>Branding and Help settings</Link>}
        </div>
      )} />
      <div className="mx-auto max-w-6xl space-y-5 p-4 sm:p-6 lg:p-8">
        {loadError && <div className="flex flex-wrap items-center gap-2"><p role="alert" className="text-sm text-danger-700">{loadError}</p><Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button></div>}
        {!rollout && !loadError && <WorkspaceLoader label="Loading rollout" />}
        {rollout && <>
          {!rollout.enabled && (
            <div role="status" className="space-y-1 rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-800">
              <p className="font-semibold text-neutral-900">{employeeAppOff}</p>
              <p>
                {audience === 'client' && `${sentenceStart(firm)} turns the app on. `}
                You can add missing emails and mobile numbers now so invites are ready.
              </p>
              {audience === 'admin' && <p><EmployeeAppTurnOnStep companyId={companyId} audience="admin" /></p>}
            </div>
          )}
          <Card>
            <CardHeader>
              <CardTitle className="flex flex-wrap items-center gap-2">Invites {audience === 'admin' && activeDemo && <DemoBadge />}</CardTitle>
              <CardDescription>
                {!rollout.can_manage_invites
                  ? 'See where everyone is with the app. A manager on your team can send invites.'
                  : rollout.enabled
                    ? 'Each invite goes to the person’s email on file. Invite everyone at once, tick people below, or use Invite on one person’s row.'
                    : audience === 'client' ? `You can invite employees once ${firm} turns the app on.` : 'You can invite employees once the app is turned on.'}
              </CardDescription>
            </CardHeader>
            <CardContent className="space-y-4">
              {shownGroup && <InviteGroupProgress batch={shownGroup} companyId={companyId} audience={audience} recordPath={recordPath}
                onFinished={refresh} onRead={showGroup} onGone={dropGroup} onUnconfirmed={setGroupUnconfirmed} onHide={() => setHiddenGroup(shownGroup.id)} />}
              <InviteList people={rollout.people ?? []} companyId={companyId} audience={audience} enabled={rollout.enabled}
                canManage={rollout.can_manage_invites} groupRunning={group?.state === 'running'} groupUnconfirmed={groupUnconfirmed} reloading={reloading}
                group={group} goneGroupId={goneGroup} onGroupRead={showGroup} onGroupGone={dropGroup} recordPath={recordPath} refresh={refresh}
                onStarted={(batch) => { showGroup(batch); setHiddenGroup(null); }} />
            </CardContent>
          </Card>
          <Card>
            <CardHeader><CardTitle>To do</CardTitle></CardHeader>
            <CardContent className="space-y-3">
              {rollout.lock_alert && (
                <p role="status" className="rounded-xl border border-amber-200 bg-amber-50 p-3 text-sm text-amber-950">
                  Several sign-ups were locked within an hour. Alert recorded {formatEmployeeAppDate(rollout.lock_alert, true)} (Guam time).
                </p>
              )}
              <div className="grid gap-3 lg:grid-cols-3">
                <EmployeeTasks title="Locked sign-ups" rows={rollout.todo.locked} recordPath={recordPath} detail={(row) => `Locked until ${formatEmployeeAppDate(row.locked_until, true)} (Guam time)`} />
                <EmployeeTasks title="Missing contact details" rows={rollout.todo.needs_contact_details} recordPath={recordPath} />
                <EmployeeTasks title="Expiring or expired invites" rows={rollout.todo.expiring} recordPath={recordPath}
                  detail={(row) => `${row.expired ? 'Expired' : 'Expires'} ${formatEmployeeAppDate(row.invite_expires_at, true)} (Guam time)`} />
                {audience === 'admin' && <EmployeeTasks title="Sign-up resets to finish" rows={rollout.todo.reset_pending} recordPath={recordPath} />}
              </div>
              <div className="flex flex-wrap gap-x-4">
                <Link className={textLink} to={employeeContactDetailsPath(companyId)}>Open contact details</Link>
                {audience === 'client' && <Link className={textLink} to="/change-requests">Review employee changes</Link>}
              </div>
            </CardContent>
          </Card>
          {rollout.can_print_codes === true && rollout.enabled && <PrintedCodeWave rollout={rollout} companyId={companyId} companyName={companyName}
            audience={audience} recordPath={recordPath} refresh={refresh} />}
          <Card>
            <CardHeader>
              <CardTitle>Cleanup report</CardTitle>
              <CardDescription>Review inactive employees with no termination date.</CardDescription>
            </CardHeader>
            <CardContent>
              <EmployeeTasks title="Missing termination date" rows={rollout.todo.cleanup} recordPath={recordPath} />
            </CardContent>
          </Card>
        </>}
      </div>
    </div>
  );
}

function EmployeeTasks<Row extends { id: number; name: string }>({ title, rows, recordPath, detail }: {
  title: string;
  rows: Row[];
  recordPath: (employeeId: number) => string;
  detail?: (row: Row) => ReactNode;
}) {
  return (
    <details className="rounded-xl border border-neutral-200 bg-white px-3">
      <summary className="min-h-11 cursor-pointer py-3 text-sm font-semibold text-neutral-800">
        <span className="inline-flex items-center">{title} ({rows.length})</span>
      </summary>
      {rows.length === 0 ? <p className="pb-3 text-sm text-neutral-600">No employees to review.</p> : (
        <ul className="max-h-64 divide-y divide-neutral-100 overflow-y-auto pb-1">
          {rows.map((row) => (
            <li key={row.id} className="pb-2">
              <Link className={textLink} to={recordPath(row.id)}>{row.name}</Link>
              {detail && <p className="text-sm text-neutral-600">{detail(row)}</p>}
            </li>
          ))}
        </ul>
      )}
    </details>
  );
}

type WaveResult = Omit<WaveOutcome, 'print'> & { name: string; codeCreated: boolean };

// Printed sign-up codes, for employees without a personal email. Staff only.
// Each code shows once, in the response, so codes are made a printable group
// at a time (max_wave_size).
function PrintedCodeWave({ rollout, companyId, companyName, audience, recordPath, refresh }: {
  rollout: Rollout;
  companyId: number;
  companyName: string;
  audience: 'admin' | 'client';
  recordPath: (employeeId: number) => string;
  refresh: () => void;
}) {
  const searchId = useId();
  const max = rollout.max_wave_size;
  const [query, setQuery] = useState('');
  const [selected, setSelected] = useState<number[]>([]);
  const [busy, setBusy] = useState(false);
  const [results, setResults] = useState<WaveResult[]>([]);
  const [problem, setProblem] = useState('');
  const [printed, setPrinted] = useState<PrintedInvite[]>([]);
  const eligible = rollout.candidates;
  const matches = eligible.filter((candidate) => `${candidate.name} ${candidate.email || ''}`.toLowerCase().includes(query.trim().toLowerCase()));
  const selectedIds = selected.filter((id) => eligible.some((candidate) => candidate.id === id));
  const room = Math.max(max - selectedIds.length, 0);
  const moreThanOneWave = matches.filter((employee) => !selectedIds.includes(employee.id)).length > room;

  async function createCodes(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (busy || !selectedIds.length) return;
    setBusy(true);
    setProblem('');
    setResults([]);
    try {
      const { data } = await employeeAppRolloutApi(companyId, audience).inviteWave(selectedIds, 'code');
      setResults(data.map(({ print, ...row }) => ({
        ...row,
        name: eligible.find((candidate) => candidate.id === row.id)?.name || 'Employee',
        codeCreated: !!print,
      })));
      setPrinted(data.flatMap((row) => row.print ? [row.print] : []));
      setSelected([]);
    } catch (caught) {
      setProblem(caught instanceof Error ? caught.message : 'Could not create these codes. Review employee status before trying again.');
    } finally {
      setBusy(false);
      refresh();
    }
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>Printed sign-up codes</CardTitle>
        <CardDescription>For employees without a personal email. Choose up to {max} at a time, then print the codes and hand them out in person.</CardDescription>
      </CardHeader>
      <CardContent className="space-y-4">
        <form className="space-y-3" onSubmit={(event) => void createCodes(event)}>
          <div className="space-y-1">
            <label htmlFor={searchId} className="text-sm font-semibold">Find employees</label>
            <Input id={searchId} type="search" className="max-w-md text-base" value={query} onChange={(event) => setQuery(event.target.value)} />
          </div>
          {matches.length > 0 && (
            <div className="flex flex-wrap gap-2">
              <Button type="button" variant="outline" size="sm"
                disabled={busy || selectedIds.length >= max || matches.every((employee) => selectedIds.includes(employee.id))}
                onClick={() => setSelected(Array.from(new Set([...selectedIds, ...matches.map((employee) => employee.id)])).slice(0, max))}>
                {moreThanOneWave ? `Select next ${room || max}` : 'Select all matches'}
              </Button>
              {selectedIds.length > 0 && <Button type="button" variant="ghost" size="sm" onClick={() => setSelected([])} disabled={busy}>Clear selection</Button>}
            </div>
          )}
          {matches.length > max && (
            <p className="text-sm text-neutral-600">
              {matches.length} {query.trim() ? 'matching employees are' : 'employees are'} ready. Printed codes are made {max} at a time: create this group, then select the next.
            </p>
          )}
          {matches.length === 0 ? (
            <p className="text-sm text-neutral-600">{query ? 'No matching employees.' : 'No employees are ready for a printed code.'}</p>
          ) : (
            <ul className="max-h-72 divide-y divide-neutral-100 overflow-auto rounded-xl border border-neutral-200">
              {matches.map((employee) => {
                const checked = selected.includes(employee.id);
                return (
                  <li key={employee.id}>
                    <label className="flex min-h-11 cursor-pointer items-center gap-3 px-3 py-2 text-sm has-checked:bg-primary-50">
                      <input type="checkbox" className="accent-primary-700" checked={checked}
                        disabled={busy || (!checked && selectedIds.length >= max)}
                        onChange={() => setSelected((previous) => checked ? previous.filter((id) => id !== employee.id) : [...previous, employee.id])} />
                      <span className="min-w-0 [overflow-wrap:anywhere]"><strong>{employee.name}</strong></span>
                    </label>
                  </li>
                );
              })}
            </ul>
          )}
          <div className="flex flex-wrap items-center gap-3">
            <Button type="submit" disabled={selectedIds.length === 0} loading={busy}>Create printed codes</Button>
            <p role="status" className="text-sm text-neutral-600">{selectedIds.length} selected</p>
          </div>
        </form>
        {problem && <p role="alert" className="text-sm text-danger-700">{problem}</p>}
        {results.length > 0 && (
          <section aria-label="Printed code results" className="rounded-xl border border-neutral-200 p-3">
            <h3 className="font-semibold">Printed code results</h3>
            <ul className="divide-y divide-neutral-100">
              {results.map((row) => (
                <li key={row.id} className="space-y-1 py-2 text-sm [overflow-wrap:anywhere]">
                  <Link className={textLink} to={recordPath(row.id)}>{row.name}</Link>
                  <p className={row.error ? 'text-danger-700' : 'text-neutral-700'}>{row.error || (row.codeCreated ? 'Code created.' : 'No code created.')}</p>
                </li>
              ))}
            </ul>
          </section>
        )}
        <PrintedInvites invites={printed} companyName={companyName} onClose={() => setPrinted([])} />
      </CardContent>
    </Card>
  );
}
