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
  /** Open while the typed confirmation (downgrade surfaces, a lower client limit, or both) is showing. */
  confirmation: { changes: Changes; conflicts: EntitlementConflicts; reason: string; refreshed: boolean } | null;
  runPreview: (changes: Changes) => Promise<EntitlementDryRun<View> | null>;
  save: (changes: Changes, reason: string) => Promise<void>;
  confirm: (reason: string) => Promise<void>;
  /** Resend the last write after a lock conflict, with the reason as it reads now. */
  retry: (reason?: string) => Promise<void>;
  cancelConfirmation: () => void;
  reset: () => void;
}

const sameChanges = (left: object | null, right: object) => left !== null && JSON.stringify(left) === JSON.stringify(right);

/** A lower client limit than today's live payroll clients needs its own confirmation flag. */
export function limitNeedsConfirmation(conflicts: EntitlementConflicts | null | undefined): boolean {
  return Boolean(conflicts?.limit_conflicts.some((item) => item.requires_confirmation));
}
/** The change can't save until someone confirms what it turns off or the lower limit. */
export function needsConfirmation(conflicts: EntitlementConflicts | null | undefined): boolean {
  return Boolean(conflicts && ((conflicts.has_blocking_conflicts && downgradeItemCount(conflicts) > 0) || limitNeedsConfirmation(conflicts)));
}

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
  // From Save through the write: a debounced live preview can't replace the one the save is waiting on.
  const savingRef = useRef(false);
  const lastWrite = useRef<{ write: EntitlementWrite<Changes>; changes: Changes } | null>(null);

  // The server shows its own enrollment message, so keep the app-wide sign-in MFA flow out of it.
  const send = useOptionalStepUpRequest(sendRequest, { notifyMfaRequired: false });

  const fetchPreview = useCallback(async (changes: Changes) => {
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

  /** The live preview; skipped while a save owns the preview. */
  const runPreview = useCallback(async (changes: Changes) => (savingRef.current ? null : fetchPreview(changes)), [fetchPreview]);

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
      if ((refused.kind === 'confirmation_required' || refused.kind === 'limit_confirmation_required') && refused.conflicts) {
        setConfirmation({ changes, conflicts: refused.conflicts, reason: write.reason, refreshed: false });
        return;
      }
      if (refused.kind === 'confirmation_stale') {
        // Re-read the affected list rather than trusting the refusal alone.
        const refreshed = await fetchPreview(changes);
        const conflicts = refreshed?.conflicts ?? refused.conflicts;
        setFailure(refused);
        if (conflicts && needsConfirmation(conflicts)) {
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
  }, [fetchPreview, onSaved, send]);

  const save = useCallback(async (changes: Changes, reason: string) => {
    if (savingRef.current) return;
    setFailure(null);
    // Lock the form before the preview so nothing typed meanwhile is silently left out of the save.
    savingRef.current = true;
    setSaving(true);
    try {
      const current = sameChanges(previewFor, changes) && preview ? preview : await fetchPreview(changes);
      if (!current) return;
      if (needsConfirmation(current.conflicts)) {
        setConfirmation({ changes, conflicts: current.conflicts, reason, refreshed: false });
        return;
      }
      await apply({ ...changes, reason }, changes);
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  }, [apply, fetchPreview, preview, previewFor]);

  const confirm = useCallback(async (reason: string) => {
    if (!confirmation) return;
    const { conflicts } = confirmation;
    await apply({
      ...confirmation.changes,
      reason,
      ...(downgradeItemCount(conflicts) > 0 ? { confirm_downgrade: conflicts.confirmation_payload } : {}),
      ...(limitNeedsConfirmation(conflicts) ? { confirm_limit_below_current: true } : {}),
    }, confirmation.changes);
  }, [apply, confirmation]);

  const retry = useCallback(async (reason?: string) => {
    const last = lastWrite.current;
    if (last) await apply(reason === undefined ? last.write : { ...last.write, reason }, last.changes);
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
