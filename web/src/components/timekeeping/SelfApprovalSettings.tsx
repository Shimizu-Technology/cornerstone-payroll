import { useEffect, useId, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Plus, UserMinus } from 'lucide-react';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { useStepUpPost } from '@/lib/useStepUpPost';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { selfApprovalApi, type SelfApprovalGrant, type SelfApprovalWorkspace } from '@/services/timekeeping-self-approval';

function message(error: unknown, fallback: string): string {
  return error instanceof Error && error.message ? error.message : fallback;
}

type PeopleDialog = { kind: 'add' } | { kind: 'remove'; grant: SelfApprovalGrant } | null;

/**
 * "Approvers can approve their own time" for the selected company. Off until someone names an
 * approver. Each named approver can approve, send back and fix their own shifts; each of those is
 * marked "Approved own time" (or similar) in review history and reports. Every change asks to confirm it's you.
 */
export function SelfApprovalSettings({ onForbidden, embedded = false, onSummary }: {
  onForbidden?: () => void;
  /** Inside a section that already has the title and the border. */
  embedded?: boolean;
  /** What's set now, in one line. */
  onSummary?: (summary: string) => void;
} = {}): ReactElement {
  const post = useStepUpPost();
  const [workspace, setWorkspace] = useState<SelfApprovalWorkspace | null>(null);
  const [loadFailed, setLoadFailed] = useState(false);
  const [forbidden, setForbidden] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [dialog, setDialog] = useState<PeopleDialog>(null);
  const [userId, setUserId] = useState('');
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState('');
  const [saved, setSaved] = useState('');
  const running = useRef(false);
  const headingId = useId();
  const onForbiddenRef = useRef(onForbidden);
  useEffect(() => { onForbiddenRef.current = onForbidden; }, [onForbidden]);

  useEffect(() => {
    let stale = false;
    selfApprovalApi.workspace().then(
      (next) => { if (!stale) { setWorkspace(next); setLoadFailed(false); } },
      (problem) => {
        if (stale) return;
        // No Client management for this company: the setting isn't theirs to change, so it isn't shown.
        if (problem instanceof ApiError && problem.status === 403) { setForbidden(true); onForbiddenRef.current?.(); }
        else setLoadFailed(true);
      },
    );
    return () => { stale = true; };
  }, [attempt]);

  const current = workspace?.grants.filter((grant) => grant.status === 'active') ?? [];
  const past = workspace?.grants.filter((grant) => grant.status !== 'active') ?? [];
  const candidates = workspace?.candidates ?? [];
  // Only a loaded answer says On or Off: a failed load never claims Off.
  const summary = !workspace || loadFailed ? null : workspace.enabled ? 'On for some approvers.' : 'Off. Every approver’s shifts need someone else to approve them.';
  useEffect(() => { if (summary) onSummary?.(summary); }, [summary, onSummary]);

  function open(next: PeopleDialog) {
    setUserId('');
    setReason('');
    setFailure('');
    setSaved('');
    setDialog(next);
  }

  async function change(task: () => Promise<unknown>, done: string) {
    if (running.current) return;
    running.current = true;
    setBusy(true);
    setFailure('');
    try {
      await task();
      setDialog(null);
      setSaved(done);
      setAttempt((value) => value + 1);
    } catch (problem) {
      setFailure(message(problem, 'That couldn’t be saved. Try again.'));
      if (problem instanceof ApiError && problem.status === 409) setAttempt((value) => value + 1);
    } finally {
      running.current = false;
      setBusy(false);
    }
  }

  function addPerson(event: FormEvent) {
    event.preventDefault();
    if (!userId || !reason.trim()) return;
    const person = candidates.find((item) => item.id === userId);
    void change(
      () => selfApprovalApi.grant({ user_id: userId, reason: reason.trim() }, post),
      `${person?.name ?? 'They'} can now approve their own time.`,
    );
  }

  function removePerson(event: FormEvent) {
    event.preventDefault();
    if (dialog?.kind !== 'remove' || !reason.trim()) return;
    const { grant } = dialog;
    void change(() => selfApprovalApi.revoke(grant.id, reason.trim(), post), `${grant.user.name} can no longer approve their own time.`);
  }

  if (forbidden) return <></>;

  const Frame = embedded ? 'div' : Card;
  const Body = embedded ? 'div' : CardContent;
  return (
    <Frame>
      {embedded ? (
        <p className="mb-3 max-w-2xl text-sm text-neutral-700">
          Off unless you name someone. Use it when an approver also clocks in and nobody else can approve their time, such as an owner who rarely clocks in.
        </p>
      ) : <CardHeader>
        <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div className="min-w-0 space-y-1">
            <CardTitle id={headingId}>Approvers can approve their own time</CardTitle>
            <p className="max-w-2xl text-sm text-neutral-600">
              Off unless you name someone. Use it when an approver also clocks in and nobody else can approve their time, such as an owner who rarely clocks in.
            </p>
          </div>
          {/* Only a loaded answer says On or Off: a failed load never claims Off. */}
          {workspace && !loadFailed && (
            <Badge variant={workspace.enabled ? 'warning' : 'default'} className="self-start shrink-0">{workspace.enabled ? 'On for some approvers' : 'Off'}</Badge>
          )}
        </div>
      </CardHeader>}
      <Body className="space-y-3">
        <Alert tone="info">
          The trade-off: nobody else checks that person’s hours before payroll. Each time they approve, send back or fix their own shift,
          it’s saved in the audit trail and marked “Approved own time” in review history and reports. Everyone you don’t name still needs a second approver.
        </Alert>
        <div className="flex justify-end">
          <Button type="button" variant="outline" disabled={!workspace || loadFailed} onClick={() => open({ kind: 'add' })}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add approver</Button>
        </div>
        {saved && <Alert tone="success" role="status">{saved}</Alert>}
        {loadFailed ? (
          <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
            <span>This setting couldn’t be loaded.</span>
            <Button type="button" variant="outline" onClick={() => { setWorkspace(null); setLoadFailed(false); setAttempt((value) => value + 1); }}>Try again</Button>
          </Alert>
        ) : !workspace ? <WorkspaceLoader label="Loading who can approve their own time" minHeightClassName="min-h-24" /> : current.length === 0 ? (
          <p className="text-sm text-neutral-600">Nobody can approve their own time here. Every approver’s shifts need someone else to approve them.</p>
        ) : (
          <ul aria-label="Approvers who can approve their own time" className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200">
            {current.map((grant) => (
              <li key={grant.id} className="flex flex-col gap-3 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
                <div className="min-w-0">
                  <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
                    <span className="min-w-0 break-words">{grant.user.name}</span>
                    {!grant.in_effect && <Badge variant="warning">Not working now</Badge>}
                  </p>
                  <p className="mt-0.5 break-words text-sm text-neutral-600">
                    Turned on by {grant.granted_by} on {formatGuamDate(grant.granted_at)} · {grant.reason}
                  </p>
                  {!grant.in_effect && <p className="mt-0.5 text-sm text-neutral-600">They no longer approve time here or no longer clock in here, so this does nothing for now.</p>}
                </div>
                <Button type="button" variant="ghost" className="shrink-0" aria-label={`Turn off for ${grant.user.name}`} onClick={() => open({ kind: 'remove', grant })}><UserMinus aria-hidden="true" className="mr-2 h-4 w-4" />Turn off</Button>
              </li>
            ))}
          </ul>
        )}
        {!loadFailed && past.length > 0 && (
          <details className="text-sm">
            <summary className="min-h-11 cursor-pointer py-2.5 font-semibold text-neutral-800">History ({past.length})</summary>
            <ul className="space-y-1.5 pb-1 text-neutral-700">
              {past.map((grant) => (
                <li key={grant.id} className="break-words">
                  {grant.user.name} · turned off{grant.revoked_by ? ` by ${grant.revoked_by}` : ''} on {formatGuamDate(grant.revoked_at)}{grant.revocation_reason ? ` · ${grant.revocation_reason}` : ''}
                </li>
              ))}
            </ul>
          </details>
        )}

        <Dialog open={dialog?.kind === 'add'} onOpenChange={(next) => { if (!next && !busy) setDialog(null); }} dismissOnEscape={!busy}>
          <DialogContent className="w-full max-w-lg">
            <DialogHeader>
              <DialogTitle>Let an approver approve their own time</DialogTitle>
              <DialogDescription>For this client only. You can’t choose yourself. You’ll be asked to confirm it’s you before it saves.</DialogDescription>
            </DialogHeader>
            <form className="space-y-4" onSubmit={addPerson}>
              {failure && <Alert tone="error">{failure}</Alert>}
              {candidates.length === 0 ? (
                <Alert tone="info">Nobody can be added. Only people who approve time here and also have their own employee record here can be added.</Alert>
              ) : (<>
                <Select label="Approver" value={userId} disabled={busy} onChange={(event) => setUserId(event.target.value)}>
                  <option value="">Choose an approver</option>
                  {candidates.map((person) => <option key={person.id} value={person.id}>{person.name}</option>)}
                </Select>
                <Input label="Reason" required value={reason} maxLength={500} disabled={busy} helperText="For example: owner rarely clocks in, and nobody else approves their time." onChange={(event) => setReason(event.target.value)} />
              </>)}
              <DialogFooter>
                <Button type="button" variant="ghost" disabled={busy} onClick={() => setDialog(null)}>Cancel</Button>
                <Button type="submit" loading={busy} disabled={!userId || !reason.trim()}>Turn on</Button>
              </DialogFooter>
            </form>
          </DialogContent>
        </Dialog>

        <Dialog open={dialog?.kind === 'remove'} onOpenChange={(next) => { if (!next && !busy) setDialog(null); }} dismissOnEscape={!busy}>
          <DialogContent className="w-full max-w-lg">
            <DialogHeader>
              <DialogTitle>{dialog?.kind === 'remove' ? `Turn off for ${dialog.grant.user.name}?` : 'Turn this off?'}</DialogTitle>
              <DialogDescription>Someone else will need to approve their shifts again. Shifts they already approved stay approved and stay marked.</DialogDescription>
            </DialogHeader>
            <form className="space-y-4" onSubmit={removePerson}>
              {failure && <Alert tone="error">{failure}</Alert>}
              <Input label="Reason" required value={reason} maxLength={500} disabled={busy} onChange={(event) => setReason(event.target.value)} />
              <DialogFooter>
                <Button type="button" variant="ghost" disabled={busy} onClick={() => setDialog(null)}>Cancel</Button>
                <Button type="submit" variant="danger" loading={busy} disabled={!reason.trim()}>Turn off</Button>
              </DialogFooter>
            </form>
          </DialogContent>
        </Dialog>
      </Body>
    </Frame>
  );
}
