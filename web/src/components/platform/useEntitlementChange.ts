import { useCallback, useRef, useState } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { ApiError } from '@/services/api';
import {
  ENTITLEMENT_UNCONFIRMED, downgradeItemCount, entitlementFailure,
  type AppliedEntitlement, type EntitlementConflicts, type EntitlementDryRun, type EntitlementFailure, type EntitlementWrite,
} from '@/services/platform-entitlements';

export interface EntitlementChangeOptions<Changes extends object, View> {
  /** PATCH with dry_run: true. */
  previewRequest: (changes: Changes) => Promise<EntitlementDryRun<View>>;
  /** The raw PATCH, so the fresh second-factor prompt can retry it with a new token. */
  sendRequest: (token: string, write: EntitlementWrite<Changes>) => Promise<Response>;
  onSaved: (applied: AppliedEntitlement<View>) => void;
}

export interface EntitlementChange<Changes extends object, View> {
  preview: EntitlementDryRun<View> | null;
  /** The changes the current preview answers for. */
  previewFor: Changes | null;
  previewing: boolean;
  previewError: string;
  saving: boolean;
  failure: EntitlementFailure | null;
  /** Open while the typed downgrade confirmation is showing. */
  confirmation: { changes: Changes; conflicts: EntitlementConflicts; reason: string; refreshed: boolean } | null;
  runPreview: (changes: Changes) => Promise<EntitlementDryRun<View> | null>;
  save: (changes: Changes, reason: string) => Promise<void>;
  confirm: (reason: string) => Promise<void>;
  retry: () => Promise<void>;
  cancelConfirmation: () => void;
  reset: () => void;
}

const sameChanges = (left: object | null, right: object) => left !== null && JSON.stringify(left) === JSON.stringify(right);

/**
 * The shared save flow for platform entitlement writes (company and
 * organization): live dry-run preview, the unconditional fresh second-factor
 * check, the typed four-surface downgrade confirmation, a refreshed preview
 * when the confirmed list went stale, and retry after a lock conflict.
 */
export function useEntitlementChange<Changes extends object, View>({
  previewRequest, sendRequest, onSaved,
}: EntitlementChangeOptions<Changes, View>): EntitlementChange<Changes, View> {
  const [preview, setPreview] = useState<EntitlementDryRun<View> | null>(null);
  const [previewFor, setPreviewFor] = useState<Changes | null>(null);
  const [previewing, setPreviewing] = useState(false);
  const [previewError, setPreviewError] = useState('');
  const [saving, setSaving] = useState(false);
  const [failure, setFailure] = useState<EntitlementFailure | null>(null);
  const [confirmation, setConfirmation] = useState<EntitlementChange<Changes, View>['confirmation']>(null);
  const previewSequence = useRef(0);
  const lastWrite = useRef<{ write: EntitlementWrite<Changes>; changes: Changes } | null>(null);

  // The server shows its own enrollment message, so keep the app-wide sign-in MFA flow out of it.
  const send = useOptionalStepUpRequest(sendRequest, { notifyMfaRequired: false });

  const runPreview = useCallback(async (changes: Changes) => {
    const sequence = previewSequence.current + 1;
    previewSequence.current = sequence;
    setPreviewing(true);
    setPreviewError('');
    try {
      const result = await previewRequest(changes);
      if (sequence !== previewSequence.current) return null;
      setPreview(result);
      setPreviewFor(changes);
      return result;
    } catch (problem) {
      if (sequence !== previewSequence.current) return null;
      setPreview(null);
      setPreviewFor(null);
      setPreviewError(problem instanceof Error && problem.message ? problem.message : 'The preview could not be loaded. Try again.');
      return null;
    } finally {
      if (sequence === previewSequence.current) setPreviewing(false);
    }
  }, [previewRequest]);

  const apply = useCallback(async (write: EntitlementWrite<Changes>, changes: Changes) => {
    lastWrite.current = { write, changes };
    setSaving(true);
    setFailure(null);
    try {
      const response = await send(write);
      const body: unknown = await response.json().catch(() => null);
      if (response.ok) {
        setConfirmation(null);
        setPreview(null);
        setPreviewFor(null);
        lastWrite.current = null;
        onSaved(body as AppliedEntitlement<View>);
        return;
      }
      const refused = entitlementFailure(response.status, body);
      if (refused.kind === 'confirmation_required' && refused.conflicts) {
        setConfirmation({ changes, conflicts: refused.conflicts, reason: write.reason, refreshed: false });
        return;
      }
      if (refused.kind === 'confirmation_stale') {
        // Re-read the affected list rather than trusting the refusal alone.
        const refreshed = await runPreview(changes);
        const conflicts = refreshed?.conflicts ?? refused.conflicts;
        setFailure(refused);
        if (conflicts && downgradeItemCount(conflicts) > 0) {
          setConfirmation({ changes, conflicts, reason: write.reason, refreshed: true });
        } else {
          setConfirmation(null);
          setFailure({ ...refused, message: 'What this change turns off has changed, and nothing needs confirming now. Review the preview and save again.' });
        }
        return;
      }
      setFailure(refused);
    } catch (problem) {
      if (isReverificationCancelledError(problem)) {
        setFailure({ kind: 'step_up', code: 'step_up_cancelled', message: 'Sign-in check cancelled. Nothing was changed.' });
      } else if (problem instanceof ApiError && problem.status === 403) {
        setFailure({ kind: 'forbidden', message: problem.message });
      } else {
        setFailure({ kind: 'unconfirmed', message: ENTITLEMENT_UNCONFIRMED });
      }
    } finally {
      setSaving(false);
    }
  }, [onSaved, runPreview, send]);

  const save = useCallback(async (changes: Changes, reason: string) => {
    setFailure(null);
    const current = sameChanges(previewFor, changes) && preview ? preview : await runPreview(changes);
    if (!current) return;
    if (current.conflicts.has_blocking_conflicts && downgradeItemCount(current.conflicts) > 0) {
      setConfirmation({ changes, conflicts: current.conflicts, reason, refreshed: false });
      return;
    }
    await apply({ ...changes, reason }, changes);
  }, [apply, preview, previewFor, runPreview]);

  const confirm = useCallback(async (reason: string) => {
    if (!confirmation) return;
    await apply({ ...confirmation.changes, reason, confirm_downgrade: confirmation.conflicts.confirmation_payload }, confirmation.changes);
  }, [apply, confirmation]);

  const retry = useCallback(async () => {
    const last = lastWrite.current;
    if (last) await apply(last.write, last.changes);
  }, [apply]);

  const cancelConfirmation = useCallback(() => {
    setConfirmation(null);
    setFailure(null);
  }, []);

  const reset = useCallback(() => {
    previewSequence.current += 1;
    setPreview(null);
    setPreviewFor(null);
    setPreviewing(false);
    setPreviewError('');
    setFailure(null);
    setConfirmation(null);
    lastWrite.current = null;
  }, []);

  return {
    preview, previewFor, previewing, previewError, saving, failure, confirmation,
    runPreview, save, confirm, retry, cancelConfirmation, reset,
  };
}
