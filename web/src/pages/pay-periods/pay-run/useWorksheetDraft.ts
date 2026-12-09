import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ApiError, payPeriodsApi } from '@/services/api';
import type { PayPeriod, PayRunWorksheetDraftPayload, PayRunWorksheetDraftState } from '@/types';
import type { WorksheetDraftState } from '@/services/worksheet-draft-prompt';
import { stableWorksheetJson, worksheetDraftHasEdits } from './worksheetDraft';

export const WORKSHEET_DRAFT_AUTOSAVE_MS = 1200;
const EMPTY_PAYLOAD: PayRunWorksheetDraftPayload = { employees: {}, additional_employee_ids: [] };

export type WorksheetDraftStatus = 'off' | 'idle' | 'unsaved' | 'saving' | 'saved' | 'conflict' | 'error';

export interface WorksheetDraftConflict extends WorksheetDraftState {
  error: string;
}

interface Options {
  payPeriod: PayPeriod | null;
  // payroll.firm_ops is on and this run can still be edited.
  editable: boolean;
  // This tab's Calculate is in flight: autosave waits, and the revision it
  // bumps is this tab's own.
  calculating: boolean;
  payload: PayRunWorksheetDraftPayload;
  onServerState: (state: PayRunWorksheetDraftState) => void;
}

const serverKey = (payPeriod: PayPeriod | null) => payPeriod
  ? `${payPeriod.id}:${payPeriod.worksheet_revision ?? 0}:${payPeriod.worksheet_draft?.lock_version ?? 'none'}` : '';

const stateKey = (id: number, state: PayRunWorksheetDraftState) => `${id}:${state.worksheet_revision}:${state.worksheet_draft?.lock_version ?? 'none'}`;

export function worksheetDraftConflict(error: unknown): WorksheetDraftConflict | null {
  if (!(error instanceof ApiError) || error.status !== 409) return null;
  const data = (error.data || {}) as Record<string, unknown>;
  if (data.code !== 'worksheet_draft_conflict' && data.code !== 'worksheet_draft_pending') return null;
  return {
    error: error.message,
    current_lock_version: (data.current_lock_version as number | null) ?? null,
    current_worksheet_revision: Number(data.current_worksheet_revision ?? 0),
    updated_by_name: (data.updated_by_name as string | null) ?? null,
    updated_at: (data.updated_at as string | null) ?? null,
  };
}

export function isWorksheetDraftPending(error: unknown): boolean {
  return error instanceof ApiError && error.status === 409 && (error.data as Record<string, unknown> | undefined)?.code === 'worksheet_draft_pending';
}

// Debounced autosave of the hours worksheet draft (B-06). Every save carries
// the draft lock_version and run worksheet_revision this tab last saw; a 409
// stops autosave until staff reload the saved values.
export function useWorksheetDraft({ payPeriod, editable, calculating, payload, onServerState }: Options) {
  const enabled = Boolean(payPeriod?.worksheet_draft_enabled) && editable;
  const payloadJson = useMemo(() => stableWorksheetJson(payload), [payload]);
  const [status, setStatus] = useState<WorksheetDraftStatus>('idle');
  const [savedAt, setSavedAt] = useState<string | null>(null);
  const [conflict, setConflict] = useState<WorksheetDraftConflict | null>(null);
  const [saveError, setSaveError] = useState<string | null>(null);
  const [inFlightJson, setInFlightJson] = useState<string | null>(null);
  const [saveEpoch, setSaveEpoch] = useState(0);

  const versionsRef = useRef<{ lock: number | null; revision: number }>({ lock: null, revision: 0 });
  const lastSavedJsonRef = useRef<string | null>(null);
  const reloadedRef = useRef(true);
  // What the server holds after a reload; undefined means "what is on screen".
  const reloadedJsonRef = useRef<string | undefined>(undefined);
  const ownKeyRef = useRef<string | null>(null);
  const seenKeyRef = useRef('');
  const timerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const inFlightRef = useRef<Promise<void> | null>(null);
  const payloadJsonRef = useRef(payloadJson);
  payloadJsonRef.current = payloadJson;
  const payPeriodIdRef = useRef(payPeriod?.id);
  payPeriodIdRef.current = payPeriod?.id;
  const conflictRef = useRef(conflict);
  conflictRef.current = conflict;
  const calculatingRef = useRef(calculating);
  calculatingRef.current = calculating;

  const cancelTimer = () => {
    if (timerRef.current) clearTimeout(timerRef.current);
    timerRef.current = null;
  };

  // The controller calls this after it rebuilds the worksheet from the server,
  // passing the saved draft payload (null for none) when payroll.firm_ops is on.
  // Edits on screen that differ from it autosave.
  const markReloaded = useCallback((serverPayload?: PayRunWorksheetDraftPayload | null) => {
    reloadedRef.current = true;
    reloadedJsonRef.current = serverPayload === undefined ? undefined : stableWorksheetJson(serverPayload ?? EMPTY_PAYLOAD);
    setConflict(null);
    setSaveError(null);
  }, []);

  const key = serverKey(payPeriod);
  useEffect(() => {
    if (!payPeriod) return;
    const changed = seenKeyRef.current !== key;
    seenKeyRef.current = key;
    const nextVersions = { lock: payPeriod.worksheet_draft?.lock_version ?? null, revision: payPeriod.worksheet_revision ?? 0 };
    if (reloadedRef.current) {
      versionsRef.current = nextVersions;
      reloadedRef.current = false;
      const nextSavedJson = reloadedJsonRef.current ?? payloadJson;
      lastSavedJsonRef.current = nextSavedJson;
      reloadedJsonRef.current = undefined;
      setSavedAt(payPeriod.worksheet_draft?.updated_at ?? null);
      setStatus(payloadJson !== nextSavedJson ? 'unsaved' : payPeriod.worksheet_draft ? 'saved' : 'idle');
      if (payloadJson !== nextSavedJson) setSaveEpoch((epoch) => epoch + 1);
      return;
    }
    if (!changed) return;
    // While this tab's own calculation is in flight the new revision is its
    // own; the controller marks the reload once the worksheet is rebuilt.
    if (calculatingRef.current) return;
    if (ownKeyRef.current === key) {
      versionsRef.current = nextVersions;
      return;
    }
    if (!enabled) {
      versionsRef.current = nextVersions;
      lastSavedJsonRef.current = payloadJson;
      return;
    }
    const serverPayloadJson = stableWorksheetJson(payPeriod.worksheet_draft?.payload ?? EMPTY_PAYLOAD);
    const localMatchesRemote = serverPayloadJson === payloadJson && nextVersions.revision === versionsRef.current.revision;
    if (localMatchesRemote) {
      versionsRef.current = nextVersions;
      lastSavedJsonRef.current = payloadJson;
      return;
    }
    // Never adopt remote versions when the worksheet on screen was not rebuilt
    // from the remote payload: keep the earlier versions so autosave/Save
    // cannot silently overwrite another operator's draft, and prompt Reload.
    cancelTimer();
    setConflict({
      error: 'This worksheet changed after you opened it. Reload the saved values before editing.',
      current_lock_version: payPeriod.worksheet_draft?.lock_version ?? null,
      current_worksheet_revision: payPeriod.worksheet_revision ?? 0,
      updated_by_name: payPeriod.worksheet_draft?.updated_by_name ?? null,
      updated_at: payPeriod.worksheet_draft?.updated_at ?? null,
    });
  }, [enabled, key, payPeriod, payloadJson]);

  const save = useCallback(async (): Promise<void> => {
    const periodId = payPeriodIdRef.current;
    if (!periodId || conflictRef.current) return;
    if (inFlightRef.current) {
      await inFlightRef.current;
      return save();
    }
    const sentJson = payloadJsonRef.current;
    if (sentJson === lastSavedJsonRef.current) return;
    const request = (async () => {
      setInFlightJson(sentJson);
      setStatus('saving');
      setSaveError(null);
      try {
        const state = await payPeriodsApi.saveWorksheetDraft(periodId, {
          payload: JSON.parse(sentJson) as PayRunWorksheetDraftPayload,
          expected_lock_version: versionsRef.current.lock,
          expected_worksheet_revision: versionsRef.current.revision,
        });
        if (payPeriodIdRef.current !== periodId) return;
        versionsRef.current = { lock: state.worksheet_draft?.lock_version ?? null, revision: state.worksheet_revision };
        lastSavedJsonRef.current = sentJson;
        ownKeyRef.current = stateKey(periodId, state);
        setSavedAt(state.worksheet_draft?.updated_at ?? new Date().toISOString());
        setStatus(payloadJsonRef.current === sentJson ? 'saved' : 'unsaved');
        setSaveEpoch((epoch) => epoch + 1);
        onServerState(state);
      } catch (error) {
        if (payPeriodIdRef.current !== periodId) return;
        const draftConflict = worksheetDraftConflict(error);
        if (draftConflict) {
          setConflict(draftConflict);
          setStatus('conflict');
        } else if (error instanceof ApiError && error.status === 403) {
          setStatus('off');
        } else {
          setSaveError(error instanceof Error ? error.message : 'The worksheet draft could not be saved.');
          setStatus('error');
        }
      } finally {
        setInFlightJson((current) => (current === sentJson ? null : current));
      }
    })();
    inFlightRef.current = request;
    try {
      await request;
    } finally {
      if (inFlightRef.current === request) inFlightRef.current = null;
    }
  }, [onServerState]);

  useEffect(() => {
    cancelTimer();
    if (!enabled || calculating || conflict || reloadedRef.current || lastSavedJsonRef.current === null) return;
    if (payloadJson === lastSavedJsonRef.current) return;
    setStatus((current) => (current === 'saving' ? current : 'unsaved'));
    timerRef.current = setTimeout(() => { void save(); }, WORKSHEET_DRAFT_AUTOSAVE_MS);
    return cancelTimer;
  }, [calculating, conflict, enabled, payloadJson, save, saveEpoch]);

  useEffect(() => () => cancelTimer(), []);

  // Before Calculate: stop the pending autosave and wait for one in flight,
  // so the versions sent with the calculation are current.
  const flush = useCallback(async () => {
    cancelTimer();
    if (inFlightRef.current) await inFlightRef.current;
  }, []);

  const saveNow = useCallback(async () => {
    cancelTimer();
    await save();
  }, [save]);

  const discard = useCallback(async (): Promise<boolean> => {
    const periodId = payPeriodIdRef.current;
    if (!periodId) return false;
    await flush();
    setStatus('saving');
    try {
      const state = await payPeriodsApi.discardWorksheetDraft(periodId, {
        expected_lock_version: versionsRef.current.lock,
        expected_worksheet_revision: versionsRef.current.revision,
      });
      // The user left this run while the request was out.
      if (payPeriodIdRef.current !== periodId) return false;
      versionsRef.current = { lock: null, revision: state.worksheet_revision };
      ownKeyRef.current = stateKey(periodId, state);
      onServerState(state);
      return true;
    } catch (error) {
      if (payPeriodIdRef.current !== periodId) return false;
      const draftConflict = worksheetDraftConflict(error);
      if (draftConflict) {
        setConflict(draftConflict);
        setStatus('conflict');
      } else {
        setSaveError(error instanceof Error ? error.message : 'The worksheet draft could not be discarded.');
        setStatus('error');
      }
      return false;
    }
  }, [flush, onServerState]);

  const expectedVersions = useCallback(() => (enabled
    ? { expected_draft_lock_version: versionsRef.current.lock, expected_worksheet_revision: versionsRef.current.revision }
    : {}), [enabled]);

  const reportConflict = useCallback((next: WorksheetDraftConflict) => {
    cancelTimer();
    setConflict(next);
    setStatus('conflict');
  }, []);

  const getLastSavedPayload = useCallback((): PayRunWorksheetDraftPayload => {
    if (!lastSavedJsonRef.current) return EMPTY_PAYLOAD;
    try {
      return JSON.parse(lastSavedJsonRef.current) as PayRunWorksheetDraftPayload;
    } catch {
      return EMPTY_PAYLOAD;
    }
  }, []);

  const unsaved = enabled && lastSavedJsonRef.current !== null && (
    payloadJson !== lastSavedJsonRef.current || (inFlightJson !== null && inFlightJson !== payloadJson)
  );
  return {
    enabled,
    status: !enabled ? 'off' as const : conflict ? 'conflict' as const : status,
    savedAt,
    conflict,
    saveError,
    unsaved,
    // Saved or staged edits that Calculate has not used yet.
    pending: enabled && (Boolean(payPeriod?.worksheet_draft?.pending) || worksheetDraftHasEdits(payload)),
    markReloaded,
    flush,
    saveNow,
    discard,
    expectedVersions,
    reportConflict,
    getLastSavedPayload,
  };
}

export type WorksheetDraftController = ReturnType<typeof useWorksheetDraft>;
