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
import { formatDate } from '@/lib/display-date';
import { useGuamToday } from '@/lib/useGuamToday';
import { useStepUpPost } from '@/lib/useStepUpPost';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  timeLockSettingsApi,
  type TimeCutoffMode,
  type TimeCutoffModeSettings,
  type TimeLockGrant,
  type TimeLockGrantsWorkspace,
  type TimeLockPersonKind,
} from '@/services/timekeeping-lock-settings';

const MODE_LABEL: Record<TimeCutoffMode, string> = { off: 'Off', remind: 'Remind', lock: 'Lock' };
const KIND_LABEL: Record<TimeLockPersonKind, string> = { staff: 'Staff', client: 'Client manager' };

function modeHint(mode: TimeCutoffMode, lockEnforced: boolean): string {
  if (mode === 'off') return 'No cutoff, notices or reminder emails.';
  if (mode === 'remind') return 'Workers and managers see the cutoff, and managers are reminded to approve time. Late approvals still count.';
  return lockEnforced
    ? 'Same as Remind, and time not approved by the cutoff stays out of the pay run.'
    : 'Works like Remind for now. Keeping unapproved time out of a pay run isn’t available yet.';
}

function message(error: unknown, fallback: string): string {
  return error instanceof Error && error.message ? error.message : fallback;
}

/**
 * Time lock settings for the selected company (W-D): how it uses the cutoff, and who besides
 * organization admins may lock time. Every change asks the admin to confirm it's them.
 */
export function TimeLockSettings({ embedded = false, onSummary }: {
  /** Inside a section that already has the title and the border. */
  embedded?: boolean;
  /** What's set now, in one line. */
  onSummary?: (summary: string) => void;
} = {}): ReactElement {
  if (embedded) return (
    <div className="divide-y divide-neutral-200 *:py-5 *:first:pt-0 *:last:pb-0">
      <p className="text-sm text-neutral-700">How this client uses the time cutoff, and who may lock its time. Each change asks you to confirm it’s you.</p>
      <CutoffModeSection onSummary={onSummary} />
      <LockPeopleSection />
    </div>
  );
  return (
    <Card>
      <CardHeader>
        <CardTitle>Time lock</CardTitle>
        <p className="text-sm text-neutral-600">How this client uses the time cutoff, and who may lock its time. Each change asks you to confirm it’s you.</p>
      </CardHeader>
      <CardContent className="divide-y divide-neutral-200 *:py-5 *:first:pt-0 *:last:pb-0">
        <CutoffModeSection />
        <LockPeopleSection />
      </CardContent>
    </Card>
  );
}

function LoadFailure({ text, onRetry }: { text: string; onRetry: () => void }): ReactElement {
  return (
    <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <span>{text}</span>
      <Button type="button" variant="outline" onClick={onRetry}>Try again</Button>
    </Alert>
  );
}

const MODE_SUMMARY: Record<TimeCutoffMode, string> = {
  off: 'Off. There’s no cutoff for approving time.',
  remind: 'Remind. People see the cutoff, and late approvals still count.',
  lock: 'Lock. Time has to be approved by the cutoff.',
};

function CutoffModeSection({ onSummary }: { onSummary?: (summary: string) => void }): ReactElement {
  const post = useStepUpPost();
  const [settings, setSettings] = useState<TimeCutoffModeSettings | null>(null);
  const [loadFailed, setLoadFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [choice, setChoice] = useState<TimeCutoffMode | null>(null);
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [reloading, setReloading] = useState(false);
  const [error, setError] = useState('');
  const [saved, setSaved] = useState('');
  const headingId = useId();

  useEffect(() => {
    let stale = false;
    timeLockSettingsApi.mode().then(
      (next) => { if (!stale) { setSettings(next); setLoadFailed(false); setReloading(false); } },
      () => { if (!stale) { setLoadFailed(true); setReloading(false); } },
    );
    return () => { stale = true; };
  }, [attempt]);

  const mode = settings?.mode;
  useEffect(() => { if (mode) onSummary?.(MODE_SUMMARY[mode]); }, [mode, onSummary]);

  const selected = choice ?? settings?.mode;
  const changed = settings !== null && selected !== settings.mode;

  async function save(event: FormEvent) {
    event.preventDefault();
    if (!settings || !selected || !changed || !reason.trim() || reloading) return;
    setSaving(true);
    setError('');
    try {
      const next = await timeLockSettingsApi.changeMode({ mode: selected, reason: reason.trim(), expected_version: settings.version }, post);
      setSettings(next);
      setChoice(null);
      setReason('');
      setSaved(`The time cutoff is set to ${MODE_LABEL[next.mode]}.`);
    } catch (problem) {
      setError(message(problem, 'The time cutoff couldn’t be changed. Try again.'));
      // Someone else changed it first: reload so the next save starts from theirs, and wait for it before saving again.
      if (problem instanceof ApiError && problem.status === 409) {
        setReloading(true);
        setAttempt((value) => value + 1);
      }
    } finally {
      setSaving(false);
    }
  }

  return (
    <section aria-labelledby={headingId} className="space-y-3">
      <h4 id={headingId} className="text-base font-semibold text-neutral-950">Time cutoff</h4>
      {loadFailed ? (
        <LoadFailure text="The time cutoff setting couldn’t be loaded." onRetry={() => setAttempt((value) => value + 1)} />
      ) : !settings ? <WorkspaceLoader label="Loading time cutoff" minHeightClassName="min-h-32" /> : (
        <form className="space-y-3" onSubmit={(event) => void save(event)}>
          {!settings.clock_on && <Alert tone="info">The phone time clock is off for this client, so nobody sees a cutoff until it’s turned on.</Alert>}
          <fieldset disabled={saving} className="min-w-0 space-y-2">
            <legend className="sr-only">Time cutoff</legend>
            {settings.modes.map((mode) => (
              <label key={mode} className={`flex min-h-11 cursor-pointer items-start gap-3 rounded-xl border px-3 py-3 ${selected === mode ? 'border-primary-300 bg-primary-50/60' : 'border-neutral-200'}`}>
                <input
                  type="radio"
                  name={`${headingId}-mode`}
                  className="mt-0.5 h-5 w-5 shrink-0 text-primary-700"
                  checked={selected === mode}
                  onChange={() => { setChoice(mode); setSaved(''); setError(''); }}
                />
                <span>
                  <span className="block text-sm font-semibold text-neutral-950">{MODE_LABEL[mode]}</span>
                  <span className="block text-sm text-neutral-600">{modeHint(mode, settings.lock_enforced)}</span>
                </span>
              </label>
            ))}
          </fieldset>
          {error && <Alert tone="error">{error}</Alert>}
          {saved && <Alert tone="success" role="status">{saved}</Alert>}
          {changed && (
            <div className="space-y-3">
              <Input label="Reason for the change" required value={reason} maxLength={500} disabled={saving} onChange={(event) => setReason(event.target.value)} />
              <div className="flex flex-wrap gap-2">
                <Button type="submit" loading={saving} loadingLabel="Saving" disabled={reloading || !reason.trim()}>Save time cutoff</Button>
                <Button type="button" variant="ghost" disabled={saving} onClick={() => { setChoice(null); setReason(''); setError(''); }}>Cancel</Button>
              </div>
            </div>
          )}
        </form>
      )}
    </section>
  );
}

type PeopleDialog = { kind: 'add' } | { kind: 'remove'; grant: TimeLockGrant } | null;

function LockPeopleSection(): ReactElement {
  const post = useStepUpPost();
  const guamToday = useGuamToday();
  const [workspace, setWorkspace] = useState<TimeLockGrantsWorkspace | null>(null);
  const [loadFailed, setLoadFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [dialog, setDialog] = useState<PeopleDialog>(null);
  const [userId, setUserId] = useState('');
  const [reason, setReason] = useState('');
  const [expiresOn, setExpiresOn] = useState('');
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState('');
  const [saved, setSaved] = useState('');
  const running = useRef(false);
  const headingId = useId();

  useEffect(() => {
    let stale = false;
    timeLockSettingsApi.grants().then(
      (next) => { if (!stale) { setWorkspace(next); setLoadFailed(false); } },
      () => { if (!stale) setLoadFailed(true); },
    );
    return () => { stale = true; };
  }, [attempt]);

  const current = workspace?.grants.filter((grant) => grant.status === 'active') ?? [];
  const past = workspace?.grants.filter((grant) => grant.status !== 'active') ?? [];
  const candidates = workspace?.candidates ?? [];

  function open(next: PeopleDialog) {
    setUserId('');
    setReason('');
    setExpiresOn('');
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
      () => timeLockSettingsApi.grant({ user_id: userId, reason: reason.trim(), ...(expiresOn ? { expires_on: expiresOn } : {}) }, post),
      `${person?.name ?? 'They'} can now lock time for this client.`,
    );
  }

  function removePerson(event: FormEvent) {
    event.preventDefault();
    if (dialog?.kind !== 'remove' || !reason.trim()) return;
    const { grant } = dialog;
    void change(() => timeLockSettingsApi.revoke(grant.id, reason.trim(), post), `${grant.user.name} can no longer lock time for this client.`);
  }

  return (
    <section aria-labelledby={headingId} className="space-y-3">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0 space-y-1">
          <h4 id={headingId} className="text-base font-semibold text-neutral-950">Who may lock time</h4>
          <p className="max-w-2xl text-sm text-neutral-600">
            Organization admins always can. Anyone you add can lock and unlock dates, correct locked shifts, and move a pay period’s cutoff, for this client only.
          </p>
        </div>
        <Button type="button" variant="outline" className="shrink-0" disabled={!workspace} onClick={() => open({ kind: 'add' })}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add person</Button>
      </div>
      {saved && <Alert tone="success" role="status">{saved}</Alert>}
      {loadFailed ? (
        <LoadFailure text="The list of people couldn’t be loaded." onRetry={() => setAttempt((value) => value + 1)} />
      ) : !workspace ? <WorkspaceLoader label="Loading who may lock time" minHeightClassName="min-h-32" /> : current.length === 0 ? (
        <p className="text-sm text-neutral-600">Only organization admins can lock this client’s time.</p>
      ) : (
        <ul aria-label="People who may lock time" className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200">
          {current.map((grant) => (
            <li key={grant.id} className="flex flex-col gap-3 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
              <div className="min-w-0">
                <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
                  <span className="min-w-0 break-words">{grant.user.name}</span>
                  <Badge variant="default">{KIND_LABEL[grant.kind]}</Badge>
                  {!grant.in_effect && <Badge variant="warning">Not working now</Badge>}
                </p>
                <p className="mt-0.5 break-words text-sm text-neutral-600">
                  Added by {grant.granted_by} on {formatGuamDate(grant.granted_at)}{grant.expires_on ? ` · last day ${formatDate(grant.expires_on)}` : ''} · {grant.reason}
                </p>
                {!grant.in_effect && <p className="mt-0.5 text-sm text-neutral-600">Their account or their access to this client changed, so they can’t lock time.</p>}
              </div>
              <Button type="button" variant="ghost" className="shrink-0" aria-label={`Remove ${grant.user.name}`} onClick={() => open({ kind: 'remove', grant })}><UserMinus aria-hidden="true" className="mr-2 h-4 w-4" />Remove</Button>
            </li>
          ))}
        </ul>
      )}
      {past.length > 0 && (
        <details className="text-sm">
          <summary className="min-h-11 cursor-pointer py-2.5 font-semibold text-neutral-800">History ({past.length})</summary>
          <ul className="space-y-1.5 pb-1 text-neutral-700">
            {past.map((grant) => (
              <li key={grant.id} className="break-words">
                {grant.user.name} · {grant.status === 'revoked'
                  ? `removed${grant.revoked_by ? ` by ${grant.revoked_by}` : ''} on ${formatGuamDate(grant.revoked_at)}${grant.revocation_reason ? ` · ${grant.revocation_reason}` : ''}`
                  : `ended ${formatDate(grant.expires_on)}`}
              </li>
            ))}
          </ul>
        </details>
      )}

      <Dialog open={dialog?.kind === 'add'} onOpenChange={(next) => { if (!next && !busy) setDialog(null); }} dismissOnEscape={!busy}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>Let someone lock time</DialogTitle>
            <DialogDescription>For this client only. You’ll be asked to confirm it’s you before it saves.</DialogDescription>
          </DialogHeader>
          <form className="space-y-4" onSubmit={addPerson}>
            {failure && <Alert tone="error">{failure}</Alert>}
            {candidates.length === 0 ? (
              <Alert tone="info">Nobody else can be added. Assign a staff member or a client manager to this client first.</Alert>
            ) : (<>
              <Select label="Person" value={userId} disabled={busy} onChange={(event) => setUserId(event.target.value)}>
                <option value="">Choose a person</option>
                {candidates.map((person) => <option key={person.id} value={person.id}>{person.name} ({KIND_LABEL[person.kind]})</option>)}
              </Select>
              <Input label="Reason" required value={reason} maxLength={500} disabled={busy} onChange={(event) => setReason(event.target.value)} />
              <Input type="date" label="Last day (optional)" min={guamToday} value={expiresOn} disabled={busy} helperText="Leave blank to keep it until you remove them." onChange={(event) => setExpiresOn(event.target.value)} />
            </>)}
            <DialogFooter>
              <Button type="button" variant="ghost" disabled={busy} onClick={() => setDialog(null)}>Cancel</Button>
              <Button type="submit" loading={busy} disabled={!userId || !reason.trim()}>Add person</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      <Dialog open={dialog?.kind === 'remove'} onOpenChange={(next) => { if (!next && !busy) setDialog(null); }} dismissOnEscape={!busy}>
        <DialogContent className="w-full max-w-lg">
          <DialogHeader>
            <DialogTitle>{dialog?.kind === 'remove' ? `Stop ${dialog.grant.user.name} from locking time?` : 'Remove this person?'}</DialogTitle>
            <DialogDescription>They can no longer lock or unlock this client’s time or move its cutoff. Dates they locked stay locked.</DialogDescription>
          </DialogHeader>
          <form className="space-y-4" onSubmit={removePerson}>
            {failure && <Alert tone="error">{failure}</Alert>}
            <Input label="Reason" required value={reason} maxLength={500} disabled={busy} onChange={(event) => setReason(event.target.value)} />
            <DialogFooter>
              <Button type="button" variant="ghost" disabled={busy} onClick={() => setDialog(null)}>Cancel</Button>
              <Button type="submit" variant="danger" loading={busy} disabled={!reason.trim()}>Remove</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </section>
  );
}
