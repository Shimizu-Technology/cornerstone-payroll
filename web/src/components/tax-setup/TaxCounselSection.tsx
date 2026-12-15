import { useCallback, useEffect, useId, useRef, useState, type ReactElement } from 'react';
import { Scale } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { ConfirmDialog, TaxDialog } from '@/components/tax/TaxFormParts';
import { formatGuamDate } from '@/lib/utils';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { taxPracticeAdminApi, type ComplianceClearanceList } from '@/services/tax-practice-admin';
import { readStepUpResponse, stepUpThrownMessage } from './stepUp';

const REASON_MAX = 2000;

/**
 * Platform admins only: the counsel clearance a live (non-demo) organization
 * needs before any Tax Practice switch turns on. Recording or revoking it
 * asks the admin to confirm it's them.
 */
export function TaxCounselSection({ organizationId, onChanged }: { organizationId: number; onChanged?: () => void }): ReactElement {
  const reasonId = useId();
  const [list, setList] = useState<ComplianceClearanceList>();
  const [loadError, setLoadError] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [dialog, setDialog] = useState<'record' | 'revoke' | null>(null);
  const [reason, setReason] = useState('');
  const [reference, setReference] = useState('');
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState<string>();
  const [saved, setSaved] = useState<string>();
  const running = useRef(false);

  const sendCreate = useOptionalStepUpRequest(useCallback((token: string, input: { reason: string; reference_note?: string }) =>
    taxPracticeAdminApi.sendClearanceCreateWithToken(token, organizationId, input), [organizationId]), { notifyMfaRequired: false });
  const sendRevoke = useOptionalStepUpRequest(useCallback((token: string, clearanceId: number, text: string) =>
    taxPracticeAdminApi.sendClearanceRevokeWithToken(token, organizationId, clearanceId, text), [organizationId]), { notifyMfaRequired: false });

  useEffect(() => {
    const controller = new AbortController();
    setLoadError(false);
    taxPracticeAdminApi.clearances(organizationId, controller.signal)
      .then(setList)
      .catch(() => { if (!controller.signal.aborted) setLoadError(true); });
    return () => controller.abort();
  }, [organizationId, attempt]);

  const active = list?.data.find((clearance) => clearance.active && clearance.kind === 'tax_practice_counsel');

  function open(kind: 'record' | 'revoke'): void {
    setFailure(undefined);
    setSaved(undefined);
    setReason('');
    setReference('');
    setDialog(kind);
  }

  async function guarded(task: () => Promise<Response>, fallback: string, done: string): Promise<void> {
    if (running.current) return;
    if (!reason.trim()) {
      setFailure(dialog === 'record' ? 'Describe what counsel cleared. It’s kept with the record.' : 'Enter why you’re revoking it.');
      return;
    }
    running.current = true;
    setBusy(true);
    setFailure(undefined);
    try {
      const result = await readStepUpResponse<unknown>(await task(), fallback);
      if (!result.ok) {
        setFailure(result.failure.message);
        if (result.failure.status === 409) setAttempt((value) => value + 1);
        return;
      }
      setDialog(null);
      setSaved(done);
      setAttempt((value) => value + 1);
      onChanged?.();
    } catch (error) {
      setFailure(stepUpThrownMessage(error, fallback));
    } finally {
      running.current = false;
      setBusy(false);
    }
  }

  return (
    <section aria-labelledby="tax-counsel-title" className="space-y-3">
      <div>
        <h2 id="tax-counsel-title" className="flex items-center gap-2 text-lg font-bold text-neutral-950">
          <Scale aria-hidden="true" className="h-4 w-4 text-primary-700" />Counsel clearance
        </h2>
        <p className="max-w-2xl text-sm text-neutral-600">Platform administrators only. A live organization can’t turn on any part of Tax Practice until counsel’s clearance is recorded here.</p>
      </div>
      {saved && <Alert tone="success" role="status">{saved}</Alert>}
      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>The clearance record couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !list ? <WorkspaceLoader label="Loading counsel clearance" minHeightClassName="min-h-32" /> : list.demo ? (
        <Alert tone="info">{list.organization_name} is a demo organization, so it doesn’t need counsel clearance.</Alert>
      ) : (
        <div className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
          {active ? (
            <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
              <div className="min-w-0 text-sm text-neutral-700">
                <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950"><Badge variant="success">Cleared</Badge>Recorded {formatGuamDate(active.granted_at)}{active.granted_by ? ` by ${active.granted_by}` : ''}</p>
                <p className="mt-1 whitespace-pre-line break-words">{active.reason}</p>
                {active.reference_note && <p className="mt-1 break-words text-neutral-600">Reference: {active.reference_note}</p>}
              </div>
              <Button type="button" variant="outline" onClick={() => open('revoke')}>Revoke clearance</Button>
            </div>
          ) : (
            <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
              <p className="flex flex-wrap items-center gap-2 text-sm text-neutral-700"><Badge variant="warning">Not cleared</Badge>No counsel clearance is on file for {list.organization_name}.</p>
              <Button type="button" onClick={() => open('record')}>Record clearance</Button>
            </div>
          )}
          {list.data.some((clearance) => !clearance.active) && (
            <details className="text-sm">
              <summary className="min-h-11 cursor-pointer py-2.5 font-semibold text-neutral-800">Earlier clearances</summary>
              <ul className="space-y-1.5 pb-1 text-neutral-700">
                {list.data.filter((clearance) => !clearance.active).map((clearance) => (
                  <li key={clearance.id}>
                    Recorded {formatGuamDate(clearance.granted_at)} · revoked {formatGuamDate(clearance.revoked_at)}{clearance.revoke_reason ? ` · ${clearance.revoke_reason}` : ''}
                  </li>
                ))}
              </ul>
            </details>
          )}
        </div>
      )}

      <TaxDialog
        open={dialog === 'record'}
        onOpenChange={(next) => { if (!next) setDialog(null); }}
        busy={busy}
        title="Record counsel clearance"
        description="Record this only after counsel has cleared this organization to use Tax Practice with real clients. You’ll be asked to confirm it’s you."
        footer={<>
          <Button type="button" variant="ghost" onClick={() => setDialog(null)} disabled={busy}>Cancel</Button>
          <Button type="button" loading={busy} onClick={() => {
            void guarded(() => sendCreate({ reason: reason.trim(), ...(reference.trim() ? { reference_note: reference.trim() } : {}) }),
              'The clearance couldn’t be recorded.', 'Counsel clearance is recorded.');
          }}>Record clearance</Button>
        </>}
      >
        <div className="space-y-4">
          {failure && <Alert tone="error">{failure}</Alert>}
          <div className="space-y-1.5">
            <label htmlFor={reasonId} className={FIELD_LABEL}>What counsel cleared</label>
            <Textarea id={reasonId} rows={3} maxLength={REASON_MAX} value={reason} onChange={(event) => setReason(event.target.value)} />
          </div>
          <Input label="Reference (optional)" helperText="For example the date of counsel’s letter. Don’t paste the letter itself." maxLength={500} value={reference} onChange={(event) => setReference(event.target.value)} />
        </div>
      </TaxDialog>

      <ConfirmDialog
        open={dialog === 'revoke'}
        title="Revoke counsel clearance?"
        description="Tax Practice switches that are off can’t be turned on until a new clearance is recorded. Switches already on stay on; turn them off separately if needed."
        confirmLabel="Revoke clearance"
        danger
        busy={busy}
        error={failure}
        onCancel={() => setDialog(null)}
        onConfirm={() => {
          if (!active) return;
          void guarded(() => sendRevoke(active.id, reason.trim()), 'The clearance couldn’t be revoked.', 'Counsel clearance is revoked.');
        }}
      >
        <Input label="Reason" maxLength={REASON_MAX} value={reason} onChange={(event) => setReason(event.target.value)} />
      </ConfirmDialog>
    </section>
  );
}
