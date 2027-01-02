import { useId, useMemo, useState, type FormEvent } from 'react';
import { Link } from 'react-router';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { cleanEmailInput, pasteCleanEmail } from '@/lib/email-input';
import { extractConflictPayload, extractContactValidation } from '@/lib/employee-contact-editor';
import { clientEmployeesApi, employeesApi } from '@/services/api';
import {
  employeeAppRolloutApi, formatEmployeeAppDate, newRequestKey,
  type InviteBatch, type PersonState, type RolloutPerson,
} from '@/services/employee-app-rollout-api';
import { RowInvite } from './RowInvite';
import { sendingInvite, useRowInvites, type RowInvites } from './useRowInvites';

type Filter = 'all' | 'needs_attention' | PersonState;

const FILTERS: [Filter, string][] = [
  ['all', 'Everyone'],
  ['needs_attention', 'Needs attention'],
  ['not_invited', 'Not invited'],
  ['needs_info', 'Needs info'],
  ['invited', 'Invited'],
  ['set_up', 'Signed up'],
  ['missing_email', 'Missing email'],
  ['locked', 'Locked out'],
  ['turned_off', 'Turned off'],
];

const BADGES: Record<PersonState, { label: string; variant: 'success' | 'warning' | 'danger' | 'info' | 'default' | 'outline' }> = {
  set_up: { label: 'Signed up', variant: 'success' },
  invited: { label: 'Invited', variant: 'info' },
  not_invited: { label: 'Not invited', variant: 'default' },
  needs_info: { label: 'Needs info', variant: 'warning' },
  missing_email: { label: 'Missing email', variant: 'warning' },
  locked: { label: 'Locked out', variant: 'danger' },
  turned_off: { label: 'Turned off', variant: 'outline' },
};

// A state this page doesn't know yet (a newer API with an older page still
// open): a plain badge, no detail line, and no filter count, instead of a crash.
const UNKNOWN_BADGE = { label: 'See their record', variant: 'default' } as const;
// Invite tapped on this row, email not out yet: never "Not invited" beside it.
const SENDING_BADGE = { label: 'Sending the invite', variant: 'info' } as const;

const EMAIL_PROBLEMS: Record<NonNullable<RolloutPerson['email_problem']>, string> = {
  missing: 'No email on file. Add one to invite them.',
  invalid: 'This email isn’t valid. Fix it to invite them.',
  shared_inbox: 'This is a shared inbox. Each person needs their own email.',
  placeholder: 'This doesn’t look like a real email. Add theirs to invite them.',
  placeholder_pattern: 'This doesn’t look like a real email. Check it, then invite them.',
  shared_with_coworker: 'Another worker at this company uses this email. Each person needs their own.',
};

const textLink = 'inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-2 [overflow-wrap:anywhere]';

function detail(person: RolloutPerson, audience: 'admin' | 'client', canManage: boolean, firm: string): string | null {
  const cornerstone = audience === 'client' ? sentenceStart(firm) : 'Staff';
  switch (person.state) {
    case 'missing_email': {
      const problem = person.email_problem ? EMAIL_PROBLEMS[person.email_problem] : null;
      return problem && audience === 'client' && canManage ? `${problem} Or ask ${firm} for a printed code.` : problem;
    }
    case 'needs_info':
      return person.needs_info_reason || 'Some details are missing. Open their record to add them.';
    case 'locked':
      return `Too many wrong sign-up tries. ${canManage ? 'Open their record to unlock it.' : 'A manager can unlock it from their record.'}`;
    case 'turned_off': return 'Their app access is turned off.';
    case 'set_up': return null;
    case 'not_invited':
      return person.email_review_required ? 'This email is also a payroll login. Send their invite from their employee record.' : null;
    case 'invited':
      if (person.reset_pending) return `${cornerstone} is resetting this sign-up.`;
      if (person.invite_delivery === 'code') return `Has a printed sign-up code. ${cornerstone} resends those.`;
      if (!person.invite_expires_at) return 'Invite sent. Waiting for them to set up.';
      return person.invite_expired
        ? `Invite expired ${formatEmployeeAppDate(person.invite_expires_at)}. Resend it.`
        : `Invite sent. Waiting for them to set up. Expires ${formatEmployeeAppDate(person.invite_expires_at)}.`;
    default:
      return null;
  }
}

type Pending = { operation: InviteBatch['operation']; ids: number[]; scope: 'everyone' | 'selected'; key: string };

export function InviteList({ people, companyId, audience, enabled, canManage, groupRunning, groupUnconfirmed, reloading = false, group, goneGroupId, onGroupRead, onGroupGone, recordPath, refresh, onStarted }: {
  people: RolloutPerson[];
  companyId: number;
  audience: 'admin' | 'client';
  enabled: boolean;
  canManage: boolean;
  groupRunning: boolean;
  /** The running group couldn't be read for a while, so nothing here says it's still going out. */
  groupUnconfirmed?: boolean;
  /** Who can be invited is loading again: inviting waits for it. */
  reloading?: boolean;
  /** The group in the progress panel as last read, and one the server no longer has; a row that reads one says so back. */
  group?: InviteBatch | null;
  goneGroupId?: number | null;
  onGroupRead?: (batch: InviteBatch) => void;
  onGroupGone?: (batchId: number) => void;
  recordPath: (employeeId: number) => string;
  refresh: () => void;
  onStarted: (batch: InviteBatch) => void;
}) {
  const searchId = useId();
  const [filter, setFilter] = useState<Filter>('all');
  const [query, setQuery] = useState('');
  const [selected, setSelected] = useState<number[]>([]);
  // What the confirm step asks about. It stays set while the dialog closes,
  // so the closing dialog keeps its words.
  const [pending, setPending] = useState<Pending | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [starting, setStarting] = useState(false);
  const [startError, setStartError] = useState('');
  const [editing, setEditing] = useState<number | null>(null);
  const [notice, setNotice] = useState<{ id: number; text: string } | null>(null);
  const firm = useFirmName();
  const canAct = canManage && enabled;
  const paused = groupRunning || reloading;
  // One result per person; each finished invite reloads who can be invited.
  const rowInvites = useRowInvites({
    companyId, audience, group, goneGroupId, onStarted, onRead: onGroupRead, onGone: onGroupGone, onFinished: refresh,
  });

  const counts = useMemo(() => {
    const result = Object.fromEntries(FILTERS.map(([key]) => [key, 0])) as Record<Filter, number>;
    for (const person of people) {
      result.all += 1;
      if (Object.hasOwn(BADGES, person.state)) result[person.state] += 1;
      if (person.needs_attention) result.needs_attention += 1;
    }
    return result;
  }, [people]);
  const invitable = people.filter((person) => person.can_invite);
  const resendable = people.filter((person) => person.can_resend);
  const missingEmail = people.filter((person) => person.state === 'missing_email').length;
  const needle = query.trim().toLowerCase();
  const shown = people.filter((person) => (filter === 'all' || (filter === 'needs_attention' ? person.needs_attention : person.state === filter))
    && `${person.name} ${person.email || ''}`.toLowerCase().includes(needle));
  const selectedIds = selected.filter((id) => invitable.some((person) => person.id === id));
  const shownInvitable = shown.filter((person) => person.can_invite);

  function confirm(operation: InviteBatch['operation'], ids: number[], scope: Pending['scope']) {
    setStartError('');
    setPending({ operation, ids, scope, key: newRequestKey() });
    setConfirming(true);
  }

  async function start() {
    if (!pending || !confirming || starting) return;
    setStarting(true);
    setStartError('');
    try {
      const { data } = await employeeAppRolloutApi(companyId, audience).startGroup(pending.operation, pending.ids, pending.key);
      setConfirming(false);
      setSelected([]);
      onStarted(data);
    } catch (caught) {
      setStartError(caught instanceof Error ? caught.message : 'Could not start these invites. Try again.');
    } finally {
      setStarting(false);
    }
  }

  const count = pending?.ids.length ?? 0;
  const resend = pending?.operation === 'resend';
  const peopleCount = (n: number) => (n === 1 ? '1 person' : `${n} people`);

  return (
    <div className="space-y-4">
      {canAct && (
        <div className="space-y-2">
          <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap">
            <Button type="button" wrap disabled={paused || invitable.length === 0}
              onClick={() => confirm('invite', invitable.map((person) => person.id), 'everyone')}>
              Invite everyone not yet invited ({invitable.length})
            </Button>
            <Button type="button" variant="outline" wrap disabled={paused || resendable.length === 0}
              onClick={() => confirm('resend', resendable.map((person) => person.id), 'everyone')}>
              Resend to everyone still pending ({resendable.length})
            </Button>
          </div>
          {!groupRunning && invitable.length > 0 && <p className="text-sm text-neutral-600">You see how many people get an email before anything is sent.</p>}
          {groupRunning && <p className="text-sm text-neutral-600">{groupUnconfirmed
            ? 'These buttons stay off until we can confirm the invites above.'
            : 'Invites are going out now. These buttons come back when they finish.'}</p>}
        </div>
      )}

      <div className="-mx-4 flex flex-nowrap gap-2 overflow-x-auto px-4 py-1 [scrollbar-width:none] sm:mx-0 sm:px-0 [&::-webkit-scrollbar]:hidden"
        role="group" aria-label="Show only" data-scroll-row>
        {FILTERS.map(([key, label]) => (
          <button key={key} type="button" aria-pressed={filter === key} onClick={() => setFilter(key)}
            className={`inline-flex min-h-11 shrink-0 items-center gap-2 whitespace-nowrap rounded-full border px-4 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 ${filter === key
              ? 'border-primary-700 bg-primary-700 text-white'
              : 'border-neutral-300 bg-white text-neutral-800 hover:border-primary-300'}`}>
            {label} <span className={`tabular-nums ${filter === key ? 'text-white' : 'text-neutral-600'}`}>{counts[key]}</span>
          </button>
        ))}
      </div>

      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div className="space-y-1 sm:w-80">
          <label htmlFor={searchId} className="text-sm font-semibold">Find employees</label>
          <Input id={searchId} type="search" className="text-base" value={query} onChange={(event) => setQuery(event.target.value)} autoComplete="off" />
        </div>
        {canAct && shownInvitable.length > 0 && (
          <div className="flex flex-wrap items-center gap-2">
            <Button type="button" variant="outline" size="sm" disabled={shownInvitable.every((person) => selectedIds.includes(person.id))}
              onClick={() => setSelected(Array.from(new Set([...selectedIds, ...shownInvitable.map((person) => person.id)])))}>
              Select all shown ({shownInvitable.length})
            </Button>
          </div>
        )}
      </div>

      {shown.length === 0 ? (
        <p className="rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-700">
          {people.length === 0 ? 'No active employees yet.' : 'No employees match.'}
        </p>
      ) : (
        <ul aria-label="Employees" className="divide-y divide-neutral-100 rounded-xl border border-neutral-200 bg-white">
          {shown.map((person) => (
            <PersonRow key={person.id} person={person} audience={audience} companyId={companyId} canAct={canAct} canEdit={canManage}
              firm={firm} paused={paused} rowInvites={rowInvites}
              selectable={canAct && invitable.length > 0}
              checked={selectedIds.includes(person.id)} recordPath={recordPath}
              onToggle={() => setSelected((previous) => previous.includes(person.id) ? previous.filter((id) => id !== person.id) : [...previous, person.id])}
              editing={editing === person.id} onEdit={(open) => { setEditing(open ? person.id : null); if (open) setNotice(null); }}
              notice={notice?.id === person.id ? notice.text : null}
              onSaved={(text) => { setEditing(null); setNotice({ id: person.id, text }); refresh(); }} />
          ))}
        </ul>
      )}

      {/* Shown once someone is picked, and kept in view at the bottom of the screen while the list scrolls. */}
      {canAct && selectedIds.length > 0 && (
        <div data-testid="invite-selected-bar"
          className="sticky bottom-(--app-sticky-bottom) z-10 -mx-4 flex flex-wrap items-center gap-3 border-t border-neutral-200 bg-white px-4 py-3 shadow-[0_-4px_12px_rgba(0,0,0,0.06)] sm:mx-0 sm:rounded-xl sm:border">
          <Button type="button" disabled={paused} onClick={() => confirm('invite', selectedIds, 'selected')}>
            Invite selected ({selectedIds.length})
          </Button>
          <Button type="button" variant="ghost" onClick={() => setSelected([])}>Clear</Button>
        </div>
      )}

      <Dialog open={confirming} onOpenChange={(open) => { if (!open && !starting) setConfirming(false); }}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>{resend ? `Resend ${count === 1 ? 'the invite' : `${count} invites`}?` : `Invite ${peopleCount(count)}?`}</DialogTitle>
            <DialogDescription>
              {resend
                ? `${peopleCount(count)} will get a new email to set up the app. Their earlier invite link stops working.`
                : `${peopleCount(count)} will get an email at the address on file with a link to set up the app.`}
              {' '}They go out in the background, and you can leave this page.
            </DialogDescription>
          </DialogHeader>
          {!resend && pending?.scope === 'everyone' && missingEmail > 0 && (
            <p className="text-sm text-neutral-700">
              {peopleCount(missingEmail)} {missingEmail === 1 ? 'doesn’t' : 'don’t'} have a usable email. {audience === 'client'
                ? `Ask ${firm} for printed sign-up codes, or add or fix their email first.`
                : 'Print sign-up codes from their records, or add or fix their email first.'}
            </p>
          )}
          {startError && <p role="alert" className="text-sm text-danger-700">{startError}</p>}
          <DialogFooter>
            <Button type="button" variant="outline" disabled={starting} onClick={() => setConfirming(false)}>Cancel</Button>
            <Button type="button" loading={starting} onClick={() => void start()}>
              {resend ? `Resend ${count === 1 ? 'invite' : `${count} invites`}` : `Send ${count === 1 ? 'invite' : `${count} invites`}`}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}

function PersonRow({ person, audience, companyId, canAct, canEdit, firm, paused, rowInvites, selectable, checked, recordPath, onToggle, editing, onEdit, notice, onSaved }: {
  person: RolloutPerson;
  audience: 'admin' | 'client';
  companyId: number;
  canAct: boolean;
  canEdit: boolean;
  firm: string;
  paused: boolean;
  rowInvites: RowInvites;
  selectable: boolean;
  checked: boolean;
  recordPath: (employeeId: number) => string;
  onToggle: () => void;
  editing: boolean;
  onEdit: (open: boolean) => void;
  notice: string | null;
  onSaved: (text: string) => void;
}) {
  const badge = sendingInvite(rowInvites, person.id)
    ? SENDING_BADGE
    : (Object.hasOwn(BADGES, person.state) ? BADGES[person.state] : undefined) ?? UNKNOWN_BADGE;
  const note = detail(person, audience, canEdit, firm);
  return (
    <li className={`flex gap-1 py-1 pr-3 ${selectable ? '' : 'pl-3'} ${checked ? 'bg-primary-50' : ''}`}>
      {selectable && (
        <div className="flex w-11 shrink-0 justify-center">
          {canAct && person.can_invite && (
            <label className="flex size-11 cursor-pointer items-center justify-center">
              <input type="checkbox" className="size-4 accent-primary-700" checked={checked} onChange={onToggle} aria-label={`Select ${person.name}`} />
            </label>
          )}
        </div>
      )}
      <div className="min-w-0 flex-1 sm:grid sm:grid-cols-[minmax(10rem,14rem)_1fr_auto] sm:items-start sm:gap-x-4">
        <div className="flex flex-wrap items-center justify-between gap-x-3 sm:contents">
          <Link className={`${textLink} sm:col-start-1 sm:row-start-1`} to={recordPath(person.id)}>{person.name}</Link>
          <Badge variant={badge.variant} className="sm:col-start-3 sm:row-start-1 sm:mt-2.5">{badge.label}</Badge>
        </div>
        {!editing && (
          <div className="flex flex-wrap items-center gap-x-3 text-sm sm:col-start-2 sm:row-start-1">
            <span className={`min-w-0 [overflow-wrap:anywhere] ${person.email ? 'text-neutral-700' : 'text-neutral-500'}`}>{person.email || 'No email'}</span>
            {canEdit && (
              <button type="button" className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-2"
                aria-label={`${person.email ? 'Edit' : 'Add'} email for ${person.name}`} onClick={() => onEdit(true)}>
                {person.email ? 'Edit email' : 'Add email'}
              </button>
            )}
          </div>
        )}
        {note && !editing && <p className="text-sm text-neutral-600 sm:col-start-2">{note}</p>}
        {notice && !editing && <p role="status" className="text-sm text-success-800 sm:col-start-2">{notice}</p>}
        {/* Once Invite is tapped the row keeps its result, though the reload drops can_invite. */}
        {((canAct && person.can_invite) || rowInvites.used(person.id)) && !editing && (
          <div className="pb-1 sm:col-start-2">
            <RowInvite personId={person.id} personName={person.name} invites={rowInvites} disabled={paused} />
          </div>
        )}
        {editing && <EmailEditor person={person} audience={audience} companyId={companyId} firm={firm} onCancel={() => onEdit(false)} onSaved={onSaved} />}
      </div>
    </li>
  );
}

function EmailEditor({ person, audience, companyId, firm, onCancel, onSaved }: {
  person: RolloutPerson;
  audience: 'admin' | 'client';
  companyId: number;
  firm: string;
  onCancel: () => void;
  onSaved: (text: string) => void;
}) {
  const inputId = useId();
  const [value, setValue] = useState(person.email ?? '');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [samePersonRequired, setSamePersonRequired] = useState(false);
  const [samePerson, setSamePerson] = useState(false);

  // A same-person confirmation covers only the address it was given for.
  function change(next: string) {
    setValue(next);
    setSamePerson(false);
    setSamePersonRequired(false);
  }

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const email = cleanEmailInput(value).trim();
    if (saving) return;
    if (email === (person.email ?? '').trim()) { onCancel(); return; }
    setSaving(true);
    setError('');
    // The same endpoint and stale-edit guard as Contact details, so every
    // email rule (and the own-record review) applies here too.
    const payload = {
      email,
      row_revision: person.contact_revision ?? undefined,
      baseline_values: { email: person.email ?? '' },
      response_view: 'contact' as const,
      ...(samePerson ? { confirm_same_person_email: true } : {}),
    };
    try {
      const response = audience === 'client'
        ? await clientEmployeesApi.update(person.id, payload)
        : await employeesApi.update(person.id, payload, companyId);
      const request = 'change_request' in response ? response.change_request : null;
      onSaved(request ? `Sent to ${firm} to review. The current email stays until they approve it.` : 'Email saved.');
    } catch (caught) {
      const conflict = extractConflictPayload(caught);
      if (conflict) {
        setError('Someone else just changed this person’s contact details. Cancel and try again to see the latest.');
      } else {
        const validation = extractContactValidation(caught);
        setSamePersonRequired(validation.samePersonRequired);
        setError(validation.fieldErrors.email?.join(' ') || validation.message);
      }
    } finally {
      setSaving(false);
    }
  }

  return (
    <form className="mt-1 space-y-2 pb-1 sm:col-span-2 sm:col-start-2" onSubmit={(event) => void save(event)}>
      {person.own_record && (
        <p className="rounded-lg border border-neutral-200 bg-neutral-50 p-2 text-sm text-neutral-800">
          This is your own employee record. {sentenceStart(firm)} reviews changes to your own email before they save, so nobody changes their own record without a second look.
        </p>
      )}
      <div className="space-y-1">
        <label htmlFor={inputId} className="text-sm font-semibold">Email for {person.name}</label>
        <Input id={inputId} type="email" inputMode="email" autoComplete="off" className="text-base sm:max-w-md" value={value} autoFocus
          aria-invalid={error ? true : undefined}
          onChange={(event) => change(event.target.value)}
          onPaste={(event) => pasteCleanEmail(event, change)} />
        {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
      </div>
      {samePersonRequired && (
        <label className="flex min-h-11 items-start gap-2 text-sm text-neutral-800">
          <input type="checkbox" className="mt-1 size-4 accent-primary-700" checked={samePerson} onChange={(event) => setSamePerson(event.target.checked)} />
          <span>This email belongs to {person.name}. Their payroll login uses it too.</span>
        </label>
      )}
      <div className="flex flex-wrap gap-2">
        <Button type="submit" size="sm" loading={saving} disabled={samePersonRequired && !samePerson}>
          {person.own_record ? `Send to ${firm}` : 'Save email'}
        </Button>
        <Button type="button" size="sm" variant="ghost" disabled={saving} onClick={onCancel}>Cancel</Button>
      </div>
    </form>
  );
}
