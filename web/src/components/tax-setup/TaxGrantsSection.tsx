import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Plus, UserMinus } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { ConfirmDialog, TaxDialog } from '@/components/tax/TaxFormParts';
import { useAuth } from '@/contexts/AuthContext';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { roleLabel } from '@/lib/role-labels';
import { formatGuamDate } from '@/lib/utils';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { usersApi } from '@/services/api';
import { taxPracticeAdminApi } from '@/services/tax-practice-admin';
import type { TaxStaffAccessGrantRecord, TaxStaffRole, User } from '@/types';
import { readStepUpResponse, stepUpThrownMessage } from './stepUp';

const INELIGIBLE_ROLES = new Set(['client', 'employee', 'portal_employee', 'time_supervisor', 'website_editor', 'tax_client']);
const TAX_ROLE_LABELS: Record<TaxStaffRole, string> = { employee: 'Tax staff', admin: 'Tax admin' };
const TAX_ROLE_HINTS: Record<TaxStaffRole, string> = {
  employee: 'Works with clients, returns and documents.',
  admin: 'Also manages services, client imports and workflow stages.',
};

type Dialog =
  | { kind: 'add' }
  | { kind: 'role'; grant: TaxStaffAccessGrantRecord }
  | { kind: 'revoke'; grant: TaxStaffAccessGrantRecord }
  | null;

/**
 * Who can open Tax Practice. Everyone needs their own grant, admins
 * included, and every change asks the admin making it to confirm it's them.
 */
export function TaxGrantsSection({ organizationId }: { organizationId: number }): ReactElement {
  const { user, refreshUser } = useAuth();
  const [grants, setGrants] = useState<TaxStaffAccessGrantRecord[]>();
  // Sign in as or View As: no Tax access is given, changed or removed (the server refuses it).
  const supportSession = useSupportSession();
  const [people, setPeople] = useState<User[]>([]);
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [dialog, setDialog] = useState<Dialog>(null);
  const [userId, setUserId] = useState('');
  const [taxRole, setTaxRole] = useState<TaxStaffRole>('employee');
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState<string>();
  const [saved, setSaved] = useState<string>();
  const running = useRef(false);

  const sendCreate = useOptionalStepUpRequest(useCallback((token: string, input: { user_id: number; tax_role: TaxStaffRole }) =>
    taxPracticeAdminApi.sendGrantCreateWithToken(token, organizationId, input), [organizationId]), { notifyMfaRequired: false });
  const sendUpdate = useOptionalStepUpRequest(useCallback((token: string, grantId: number, input: { tax_role: TaxStaffRole; expected_updated_at?: string | null }) =>
    taxPracticeAdminApi.sendGrantUpdateWithToken(token, organizationId, grantId, input), [organizationId]), { notifyMfaRequired: false });
  const sendRevoke = useOptionalStepUpRequest(useCallback((token: string, grantId: number, text: string) =>
    taxPracticeAdminApi.sendGrantRevokeWithToken(token, organizationId, grantId, text), [organizationId]), { notifyMfaRequired: false });

  useEffect(() => {
    const controller = new AbortController();
    setLoadError(undefined);
    Promise.all([taxPracticeAdminApi.grants(organizationId, controller.signal), usersApi.list()])
      .then(([nextGrants, users]) => {
        if (controller.signal.aborted) return;
        setGrants(nextGrants);
        setPeople(users.data.filter((person) => person.organization_id === organizationId && person.active !== false));
      })
      .catch(() => { if (!controller.signal.aborted) setLoadError('Tax access couldn’t be loaded. Check your connection and try again.'); });
    return () => controller.abort();
  }, [organizationId, attempt]);

  const active = (grants ?? []).filter((grant) => grant.status === 'active');
  const past = (grants ?? []).filter((grant) => grant.status !== 'active');
  const eligible = people.filter((person) => !INELIGIBLE_ROLES.has(person.role) && !active.some((grant) => grant.user_id === person.id));

  function open(next: Dialog): void {
    setFailure(undefined);
    setSaved(undefined);
    setUserId('');
    setReason('');
    setTaxRole(next?.kind === 'role' ? next.grant.tax_role : 'employee');
    setDialog(next);
  }

  async function guarded(task: () => Promise<Response>, fallback: string, done: string, targetUserId?: number): Promise<void> {
    if (running.current) return;
    running.current = true;
    setBusy(true);
    setFailure(undefined);
    try {
      const result = await readStepUpResponse<unknown>(await task(), fallback);
      if (!result.ok) {
        setFailure(result.failure.code === 'stale_tax_staff_access_grant'
          ? 'Someone changed this person’s Tax access since the page loaded. Close this, check the list, and try again.'
          : result.failure.message);
        if (result.failure.code === 'stale_tax_staff_access_grant') setAttempt((value) => value + 1);
        return;
      }
      setDialog(null);
      setSaved(done);
      setAttempt((value) => value + 1);
      // A change to your own Tax access updates your navigation right away.
      if (targetUserId === user?.id) void refreshUser().catch(() => undefined);
    } catch (error) {
      setFailure(stepUpThrownMessage(error, fallback));
    } finally {
      running.current = false;
      setBusy(false);
    }
  }

  const name = (grant: TaxStaffAccessGrantRecord) => grant.user_name || grant.user_email || 'This person';

  return (
    <section aria-labelledby="tax-grants-title" className="space-y-3">
      <div className="flex flex-col gap-2 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h2 id="tax-grants-title" className="text-lg font-bold text-neutral-950">Who has Tax access</h2>
          <p className="max-w-2xl text-sm text-neutral-600">Everyone needs their own Tax access, organization and platform admins included. Each change asks you to confirm it’s you.</p>
        </div>
        {!supportSession && <Button type="button" variant="outline" disabled={!grants} onClick={() => open({ kind: 'add' })}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Give Tax access</Button>}
      </div>
      {supportSession && <SupportSessionNote />}
      {saved && <Alert tone="success" role="status">{saved}</Alert>}
      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !grants ? <WorkspaceLoader label="Loading Tax access" minHeightClassName="min-h-32" /> : active.length === 0 ? (
        <p className="rounded-xl border border-dashed border-neutral-300 bg-white px-4 py-6 text-center text-sm text-neutral-600">Nobody has Tax access yet.</p>
      ) : (
        <ul className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
          {active.map((grant) => (
            <li key={grant.id} className="flex flex-col gap-3 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
              <div className="min-w-0">
                <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
                  <span className="break-words">{name(grant)}</span>
                  <Badge variant={grant.tax_role === 'admin' ? 'info' : 'default'}>{TAX_ROLE_LABELS[grant.tax_role]}</Badge>
                </p>
                <p className="mt-0.5 break-words text-sm text-neutral-600">
                  {[grant.user_email, grant.user_role ? roleLabel(grant.user_role) : null, grant.granted_at ? `since ${formatGuamDate(grant.granted_at)}` : null]
                    .filter(Boolean).join(' · ')}
                </p>
              </div>
              {!supportSession && <div className="flex shrink-0 flex-col gap-2 sm:flex-row">
                <Button type="button" variant="secondary" onClick={() => open({ kind: 'role', grant })}>Change role</Button>
                <Button type="button" variant="ghost" onClick={() => open({ kind: 'revoke', grant })}><UserMinus aria-hidden="true" className="mr-2 h-4 w-4" />Remove access</Button>
              </div>}
            </li>
          ))}
        </ul>
      )}
      {past.length > 0 && (
        <details className="text-sm">
          <summary className="min-h-11 cursor-pointer py-2.5 font-semibold text-neutral-800">Removed access ({past.length})</summary>
          <ul className="space-y-1.5 pb-1 text-neutral-700">
            {past.map((grant) => (
              <li key={grant.id}>
                {name(grant)} · removed {formatGuamDate(grant.revoked_at)}{grant.revocation_reason ? ` · ${grant.revocation_reason}` : ''}
              </li>
            ))}
          </ul>
        </details>
      )}

      <TaxDialog
        open={dialog?.kind === 'add' || dialog?.kind === 'role'}
        onOpenChange={(next) => { if (!next) setDialog(null); }}
        busy={busy}
        title={dialog?.kind === 'role' ? `Change ${name(dialog.grant)}’s Tax role` : 'Give Tax access'}
        description="You’ll be asked to confirm it’s you before the change saves."
        footer={<>
          <Button type="button" variant="ghost" onClick={() => setDialog(null)} disabled={busy}>Cancel</Button>
          <Button
            type="button"
            loading={busy}
            disabled={dialog?.kind === 'add' ? !userId : dialog?.kind === 'role' && dialog.grant.tax_role === taxRole}
            onClick={() => {
              if (dialog?.kind === 'add') {
                const person = people.find((item) => item.id === Number(userId));
                void guarded(() => sendCreate({ user_id: Number(userId), tax_role: taxRole }), 'Tax access couldn’t be given.',
                  `${person?.name ?? 'They'} now has Tax access.`, Number(userId));
              } else if (dialog?.kind === 'role') {
                void guarded(() => sendUpdate(dialog.grant.id, { tax_role: taxRole, expected_updated_at: dialog.grant.updated_at }),
                  'The Tax role couldn’t be changed.', `${name(dialog.grant)} is now ${TAX_ROLE_LABELS[taxRole].toLowerCase()}.`, dialog.grant.user_id);
              }
            }}
          >
            {dialog?.kind === 'role' ? 'Save role' : 'Give access'}
          </Button>
        </>}
      >
        <div className="space-y-4">
          {failure && <Alert tone="error">{failure}</Alert>}
          {dialog?.kind === 'add' && (eligible.length > 0 ? (
            <Select label="Person" value={userId} onChange={(event) => setUserId(event.target.value)}>
              <option value="">Choose someone in this organization</option>
              {eligible.map((person) => <option key={person.id} value={person.id}>{person.name} ({roleLabel(person.role)})</option>)}
            </Select>
          ) : (
            <Alert tone="info">
              Everyone in this organization who can have Tax access already has it. To add someone who only works on taxes,
              invite them as Tax-only staff in <Link to="/settings/users" className="font-semibold underline underline-offset-4">User Management</Link>.
            </Alert>
          ))}
          <fieldset className="space-y-2">
            <legend className="mb-1 text-sm font-bold text-neutral-950">Tax role</legend>
            {(['employee', 'admin'] as const).map((value) => (
              <label key={value} className={`flex min-h-11 cursor-pointer items-start gap-3 rounded-xl border px-3 py-3 ${taxRole === value ? 'border-primary-300 bg-primary-50/60' : 'border-neutral-200'}`}>
                <input type="radio" name="tax-role" className="mt-0.5 h-5 w-5 shrink-0 text-primary-700" checked={taxRole === value} onChange={() => setTaxRole(value)} />
                <span>
                  <span className="block text-sm font-semibold text-neutral-950">{TAX_ROLE_LABELS[value]}</span>
                  <span className="block text-xs leading-5 text-neutral-600">{TAX_ROLE_HINTS[value]}</span>
                </span>
              </label>
            ))}
          </fieldset>
        </div>
      </TaxDialog>

      <ConfirmDialog
        open={dialog?.kind === 'revoke'}
        title={dialog?.kind === 'revoke' ? `Remove ${name(dialog.grant)}’s Tax access?` : 'Remove Tax access?'}
        description="They can no longer open Tax Practice. Their payroll access doesn’t change, and the work they did stays in each client’s history."
        confirmLabel="Remove access"
        danger
        busy={busy}
        error={failure}
        onCancel={() => setDialog(null)}
        onConfirm={() => {
          if (dialog?.kind !== 'revoke') return;
          void guarded(() => sendRevoke(dialog.grant.id, reason.trim()), 'Tax access couldn’t be removed.', `${name(dialog.grant)} no longer has Tax access.`,
            dialog.grant.user_id);
        }}
      >
        <Input label="Reason (optional)" value={reason} maxLength={500} onChange={(event) => setReason(event.target.value)} />
      </ConfirmDialog>
    </section>
  );
}
