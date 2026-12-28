import { useMediaQuery } from '@/employee/useMediaQuery';
import { Fragment, useContext, useEffect, useMemo, useRef, useState, type FormEvent } from 'react';
import { Link } from 'react-router';
import { useKiosksApi } from '@/components/timekeeping/useKiosksApi';
import { ManagementAudience } from '@/components/timekeeping/ManagementAudience';
import { employeePath } from '@/lib/routes';
import { KeyRound, LockOpen, RefreshCw, TriangleAlert } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import {
  timekeepingKiosksApi,
  type AdminKioskWorkerRow,
  type KioskLegacyPinsSummary,
  type KioskPinMode,
  type KioskPinSlip,
  type KioskWorkerAppStatus,
  type TimekeepingKiosksWorkspace,
} from '@/services/timekeeping-kiosks';
import { payRateText, payTypeLabel } from '@/lib/worker-pay-summary';
import {
  LETTER_CODE_WARNING,
  pinOnlyWarning,
  activeCredentialCount,
  apiErrorCode,
  apiErrorNumber,
  errorText,
  formatDate,
  formatTime,
  isCodeTypable,
  isConflict,
  isFuture,
  pinLength,
  pinMax,
  pinRangeText,
  pinsMayHaveChanged,
  pinOnlyLimit,
  pinOnlyWarningAt,
  staffPinProblemText,
  suggestWorkerCode,
  WEAK_PIN_RULE,
  type KioskNotify,
} from './kiosk-admin';
import { useStaffPinCheck } from './useStaffPinCheck';

/** The calls the roster makes itself; the page supplies the ones that also show slips and reload. */
export type KioskWorkersApi = Pick<
  ReturnType<typeof useKiosksApi>,
  'assignWorkerPin' | 'unlockWorkerCredential' | 'disableWorkerCredential' | 'configureWorkerCredential' | 'assignAllWorkerPins' | 'checkWorkerPin'
>;

interface KioskWorkersPanelProps {
  /** Overrides the calls the roster makes. By default they follow the page's audience (`useKiosksApi()`): staff or client endpoints. */
  api?: KioskWorkersApi;
  workspace: TimekeepingKiosksWorkspace;
  notify: KioskNotify;
  reload: () => Promise<void>;
  showSlips: (slips: KioskPinSlip[]) => void;
  /** No longer used by the roster, which gives PINs itself so it can report who was skipped. */
  switchToWorkerCode: () => Promise<boolean>;
  onBusyChange?: (busy: boolean) => void;
  /** False when the page already says why PIN buttons are hidden in a support session. */
  supportSessionNote?: boolean;
}

type RowProblem = { employeeId: string; kind: 'size_limit' | 'error'; text: string };

/** Why some workers got no PIN: PIN only is full. */
function limitSkippedText(skipped: number, limit: number): string {
  return `${skipped} ${skipped === 1 ? 'worker still needs' : 'workers still need'} a PIN, but PIN only is full at ${limit} workers. Switch to worker number + PIN to give ${skipped === 1 ? 'that worker' : 'those workers'} one.`;
}

function unsealedSkippedText(skipped: number): string {
  return `${skipped} ${skipped === 1 ? 'worker is' : 'workers are'} new to time tracking and didn’t get a PIN: this company has earlier payroll that time tracking can’t start with yet. Cornerstone staff can see the pay runs involved under Modules, Phone clock.`;
}

function skippedText(limitSkipped: number, unsealedSkipped: number, limit: number): string {
  return [
    limitSkipped > 0 ? limitSkippedText(limitSkipped, limit) : '',
    unsealedSkipped > 0 ? unsealedSkippedText(unsealedSkipped) : '',
  ].filter(Boolean).join(' ');
}

function pinStatus(worker: AdminKioskWorkerRow): string {
  const credential = worker.credential;
  if (credential?.status !== 'disabled' && credential?.pin_assigned !== true && worker.legacy_pin_waiting) {
    return 'Keeps their AIRE PIN (moves at first sign-in)';
  }
  if (!credential) return 'Needs a PIN';
  if (credential.status === 'disabled') return 'Disabled';
  if (credential.pin_self_set_pending) return 'Waiting for worker to set PIN';
  return credential.pin_assigned === false ? 'Needs a PIN' : 'PIN set';
}

const APP_STATUS_TEXT: Record<KioskWorkerAppStatus, string> = {
  active: 'App: Active',
  invited: 'App: Invited',
  not_invited: 'App: Not invited',
  inactive: 'App: Off',
};

export function KioskWorkersPanel({ api, workspace, notify, reload, showSlips, switchToWorkerCode, onBusyChange, supportSessionNote = true }: KioskWorkersPanelProps) {
  const audienceApi = useKiosksApi();
  const kioskApi: KioskWorkersApi = api ?? audienceApi;
  // Only staff can expire AIRE PINs; a client portal sees the count.
  const staffAudience = useContext(ManagementAudience) !== 'client';
  const moduleOpen = workspace.module_open;
  // Sign in as or View As: no PIN is given, changed, unlocked or disabled (the server refuses them).
  const supportSession = useSupportSession();
  const pinActions = !supportSession;
  const pinOnly = workspace.settings?.identification_mode === 'pin_only';
  const now = new Date();

  const [busy, setBusy] = useState<{ employeeId: string; action: 'pin' | 'unlock' | 'disable' } | null>(null);
  // One per row, so tapping another row never collapses an alert above it (UI-07).
  const [problems, setProblems] = useState<Record<string, RowProblem>>({});
  const [resetTarget, setResetTarget] = useState<AdminKioskWorkerRow | null>(null);
  const [pinMode, setPinMode] = useState<KioskPinMode>('generate');
  const [customPin, setCustomPin] = useState('');
  const [switching, setSwitching] = useState(false);

  const [givingPins, setGivingPins] = useState(false);
  const [expireOpen, setExpireOpen] = useState(false);
  const [expiring, setExpiring] = useState(false);
  // The summary an expire returned, shown until the next workspace arrives, so the card is right
  // even if the refresh after it fails.
  const [expiredLegacy, setExpiredLegacy] = useState<{ from: TimekeepingKiosksWorkspace; summary: KioskLegacyPinsSummary } | null>(null);
  const [rotateOpen, setRotateOpen] = useState(false);
  const [rotateCount, setRotateCount] = useState(0);
  const [rotateSlips, setRotateSlips] = useState(0);
  const [rotateInput, setRotateInput] = useState('');
  const [rotateStatus, setRotateStatus] = useState('');
  const [rotating, setRotating] = useState(false);
  // State can lag a second Enter, so these refs are the real in-flight guards.
  const rotatingRef = useRef(false);
  const givingPinsRef = useRef(false);
  const savingWorkerRef = useRef(false);
  const assigningPinRef = useRef(false);

  const [editingWorkerId, setEditingWorkerId] = useState<string | null>(null);
  const [workerCode, setWorkerCode] = useState('');
  const [workerPin, setWorkerPin] = useState('');
  const [savingWorker, setSavingWorker] = useState(false);
  const [editorError, setEditorError] = useState('');

  const isPanelBusy =
    resetTarget !== null
    || rotateOpen
    || editingWorkerId !== null
    || busy !== null
    || switching
    || givingPins
    || rotating
    || savingWorker;
  const onBusyChangeRef = useRef(onBusyChange);
  onBusyChangeRef.current = onBusyChange;
  useEffect(() => {
    onBusyChangeRef.current?.(isPanelBusy);
  }, [isPanelBusy]);
  useEffect(() => () => {
    onBusyChangeRef.current?.(false);
  }, []);

  // PIN only: from the company's shortest allowed PIN up to 8 digits.
  const pinMinimum = pinLength(workspace);
  const pinLongest = pinMax(workspace);
  const pinRange = useMemo(() => ({ min: pinMinimum, max: pinLongest }), [pinMinimum, pinLongest]);
  const pinCheck = useStaffPinCheck(resetTarget && pinMode === 'custom' ? resetTarget.employee_id : null, customPin, pinRange, kioskApi.checkWorkerPin);
  const customPinBlocked = pinMode === 'custom'
    && (customPin.length < pinMinimum || customPin.length > pinLongest || pinCheck.check.state === 'checking' || pinCheck.check.state === 'problem');
  const active = activeCredentialCount(workspace);
  const limit = pinOnlyLimit(workspace);
  const nearLimit = active >= pinOnlyWarningAt(workspace);
  // The server says what "Give PINs" will do (eligible workers only, PIN-only seats left, duplicate PINs), so these
  // counts match the button. Older servers send nothing, and the list works the count out from what it can see.
  const preview = workspace.bulk_pins;
  const skippedForLimit = preview?.skipped_for_limit_count ?? 0;
  const needingPin = preview
    ? preview.repair_count + preview.create_count
    : workspace.workers.filter((worker) => worker.status === 'active' && !worker.legacy_pin_waiting
      && (!worker.credential
        || (worker.credential.status === 'active' && worker.credential.pin_assigned === false && !worker.credential.pin_self_set_pending))).length;
  // Pending self-set credentials are excluded from rotation on the server; it corrects this number if it differs.
  const validPinEstimate = preview
    ? preview.rotate_count
    : workspace.workers.filter((worker) => worker.credential?.status === 'active'
      && worker.credential.pin_assigned !== false
      && !worker.credential.pin_self_set_pending).length;
  // A rotation prints a slip for every eligible worker it changes or gives a first PIN.
  const rotateSlipCount = preview ? preview.rotate_slip_count : validPinEstimate + needingPin;

  function setRowProblem(employeeId: string, next: RowProblem | null) {
    setProblems((current) => {
      const rest = { ...current };
      delete rest[employeeId];
      return next ? { ...rest, [employeeId]: next } : rest;
    });
  }

  async function assignPin(worker: AdminKioskWorkerRow, mode: KioskPinMode = pinMode, pin?: string) {
    if (assigningPinRef.current) return;
    assigningPinRef.current = true;
    setBusy({ employeeId: worker.employee_id, action: 'pin' });
    setRowProblem(worker.employee_id, null);
    try {
      const res = await kioskApi.assignWorkerPin(worker.employee_id, { mode, ...(pin ? { pin } : {}) });
      if (res.pin) showSlips([{
        employee_id: worker.employee_id,
        full_name: worker.full_name,
        worker_code: pinOnly ? null : (res.credential?.worker_code ?? null),
        credential_id: res.credential?.id,
        pin: res.pin,
      }]);
      notify('success', mode === 'worker_self_set'
        ? `${worker.full_name} can now set their PIN in the employee app.`
        : mode === 'generate' ? `PIN saved for ${worker.full_name}. Hand them the slip.` : `PIN saved for ${worker.full_name}.`);
      setCustomPin('');
      setResetTarget(null);
      await reload();
    } catch (err) {
      // A typed PIN the server refused stays in the dialog with the reason, and Save stays off until it changes.
      const pinProblem = mode === 'custom' ? staffPinProblemText(apiErrorCode(err)) : null;
      if (pinProblem) {
        if (pin) pinCheck.refuse(worker.employee_id, pin, pinProblem);
        return;
      }
      setCustomPin('');
      setResetTarget(null);
      if (apiErrorCode(err) === 'pin_only_size_limit') {
        const max = apiErrorNumber(err, 'limit') ?? limit;
        setRowProblem(worker.employee_id, {
          employeeId: worker.employee_id,
          kind: 'size_limit',
          text: `PIN only allows at most ${max} workers, and ${max} already have a PIN. Switch to worker number + PIN to add more. Existing PINs keep working.`,
        });
      } else if (pinsMayHaveChanged(err)) {
        setRowProblem(worker.employee_id, { employeeId: worker.employee_id, kind: 'error', text: 'Couldn’t confirm the result. This PIN may already have changed. Check the list before trying again.' });
        void reload();
      } else {
        const text = apiErrorCode(err) === 'employee_portal_required' ? 'This worker needs an active employee portal account before they can set their own PIN. Generate or type a PIN instead.' : errorText(err, 'Unable to give this worker a PIN.');
        setRowProblem(worker.employee_id, { employeeId: worker.employee_id, kind: 'error', text });
        if (isConflict(err)) void reload();
      }
    } finally {
      assigningPinRef.current = false;
      setBusy(null);
    }
  }

  async function handleSwitch() {
    setSwitching(true);
    try {
      if (await switchToWorkerCode()) setProblems({});
    } finally {
      setSwitching(false);
    }
  }

  async function unlockWorker(worker: AdminKioskWorkerRow) {
    setBusy({ employeeId: worker.employee_id, action: 'unlock' });
    setRowProblem(worker.employee_id, null);
    try {
      await kioskApi.unlockWorkerCredential(worker.employee_id);
      notify('success', `Unlocked ${worker.full_name}'s worker number.`);
      await reload();
    } catch (err) {
      setRowProblem(worker.employee_id, { employeeId: worker.employee_id, kind: 'error', text: errorText(err, 'Unable to unlock this worker number.') });
      if (isConflict(err)) void reload();
    } finally {
      assigningPinRef.current = false;
      setBusy(null);
    }
  }

  async function disableWorker(worker: AdminKioskWorkerRow) {
    setBusy({ employeeId: worker.employee_id, action: 'disable' });
    setRowProblem(worker.employee_id, null);
    try {
      await kioskApi.disableWorkerCredential(worker.employee_id);
      notify('success', 'Disabled worker kiosk credential.');
      await reload();
    } catch (err) {
      setRowProblem(worker.employee_id, { employeeId: worker.employee_id, kind: 'error', text: errorText(err, 'Unable to disable worker kiosk credential.') });
      if (isConflict(err)) void reload();
    } finally {
      assigningPinRef.current = false;
      setBusy(null);
    }
  }

  async function handleGivePins() {
    if (givingPinsRef.current) return;
    givingPinsRef.current = true;
    setGivingPins(true);
    try {
      const res = await kioskApi.assignAllWorkerPins();
      const skipped = skippedText(res.skipped_for_limit_count ?? 0, res.skipped_for_unsealed_payroll_count ?? 0, limit);
      if (res.pins.length > 0) {
        showSlips(res.pins);
        notify('success', `Gave new PINs to ${res.pins.length} ${res.pins.length === 1 ? 'worker' : 'workers'}. Hand out the slips.${skipped ? ` ${skipped}` : ''}`);
      } else if (skipped) {
        notify('info', `No PINs were given. ${skipped}`);
      } else notify('info', 'Every worker with a time clock sign-in already has a PIN.');
      await reload();
    } catch (err) {
      if (pinsMayHaveChanged(err)) {
        notify('error', 'Couldn’t confirm the result. Some PINs may already have changed. Check the Workers list before trying again.');
        void reload();
      } else {
        notify('error', errorText(err, 'Unable to give PINs.'));
      }
    } finally {
      givingPinsRef.current = false;
      setGivingPins(false);
    }
  }

  async function handleExpireLegacyPins() {
    setExpiring(true);
    try {
      const res = await timekeepingKiosksApi.expireLegacyPins();
      setExpireOpen(false);
      setExpiredLegacy({ from: workspace, summary: res.legacy_pins });
      notify('success', res.deleted_count === 1 ? 'Removed 1 AIRE PIN.' : `Removed ${res.deleted_count} AIRE PINs.`);
      // Best effort: the card already shows the returned summary.
      reload().catch(() => undefined);
    } catch (err) {
      notify('error', errorText(err, 'Unable to remove the AIRE PINs.'));
    } finally {
      setExpiring(false);
    }
  }

  function openRotate() {
    setRotateCount(validPinEstimate);
    setRotateSlips(rotateSlipCount);
    setRotateInput('');
    setRotateStatus('');
    setRotateOpen(true);
  }

  async function handleRotate() {
    if (rotatingRef.current) return;
    rotatingRef.current = true;
    setRotating(true);
    setRotateStatus('');
    try {
      const res = await kioskApi.assignAllWorkerPins({ rotate_valid: true, confirm: rotateInput });
      setRotateOpen(false);
      if (res.pins.length > 0) {
        showSlips(res.pins);
        const skipped = skippedText(res.skipped_for_limit_count ?? 0, res.skipped_for_unsealed_payroll_count ?? 0, limit);
        notify('success', `Changed ${res.pins.length} ${res.pins.length === 1 ? 'PIN' : 'PINs'}. Hand out the new slips.${skipped ? ` ${skipped}` : ''}`);
      } else notify('info', 'No worker had a PIN to change.');
      await reload();
    } catch (err) {
      const serverCount = apiErrorNumber(err, 'valid_pin_count');
      if (apiErrorCode(err) === 'rotation_confirmation_mismatch' && serverCount !== null) {
        setRotateCount(serverCount);
        // The server's slip count when it sends one; otherwise the same workers' change applied to what we showed.
        setRotateSlips(apiErrorNumber(err, 'slip_count') ?? Math.max(serverCount, rotateSlips + serverCount - rotateCount));
        setRotateInput('');
        setRotateStatus(`The number of PINs that will change is ${serverCount}. Type ROTATE ${serverCount} to confirm.`);
      } else if (pinsMayHaveChanged(err)) {
        setRotateStatus('Couldn’t confirm the result. Some PINs may already have changed. Close this and check the Workers list before trying again.');
        void reload();
      } else {
        setRotateStatus(errorText(err, 'Unable to change the PINs.'));
        if (isConflict(err)) void reload();
      }
    } finally {
      rotatingRef.current = false;
      setRotating(false);
    }
  }

  function openEditor(worker: AdminKioskWorkerRow) {
    const credential = worker.credential;
    setEditingWorkerId(worker.employee_id);
    setEditorError('');
    // A code with letters can't be typed on the keypad, so suggest a number instead.
    setWorkerCode(credential && isCodeTypable(credential) ? credential.worker_code : suggestWorkerCode(workspace.workers));
    setWorkerPin('');
  }

  async function handleSaveWorkerCredential(event: FormEvent) {
    event.preventDefault();
    if (!editingWorkerId || savingWorkerRef.current) return;
    savingWorkerRef.current = true;
    setSavingWorker(true);
    setEditorError('');
    try {
      await kioskApi.configureWorkerCredential(editingWorkerId, {
        worker_code: workerCode.trim().toUpperCase(),
        pin: workerPin,
      });
      notify('success', 'Saved worker kiosk credential.');
      setEditingWorkerId(null);
      setWorkerCode('');
      setWorkerPin('');
      await reload();
    } catch (err) {
      setEditorError(errorText(err, 'Unable to save worker kiosk credential.'));
    } finally {
      savingWorkerRef.current = false;
      setSavingWorker(false);
    }
  }

  const rotateConfirmText = `ROTATE ${rotateCount}`;
  const legacy = expiredLegacy && expiredLegacy.from === workspace ? expiredLegacy.summary : workspace.legacy_pins;
  const rotationCount = workspace.pin_rotation_count ?? 0;
  const conflictIds = new Set((legacy?.conflict_employee_ids ?? []).map(String));
  const conflictNames = workspace.workers.filter((worker) => conflictIds.has(String(worker.employee_id))).map((worker) => worker.full_name);
  const legacyStored = (legacy?.stored_count ?? 0) > 0;
  const showLegacyCard = Boolean(legacy && (legacyStored || conflictNames.length > 0));
  const editorCodeHasLetters = workerCode.trim() !== '' && !/^\d+$/.test(workerCode.trim());

  // Mount one set of form controls so labels and focus always target the visible editor.
  const mobile = useMediaQuery('(width < 48rem)');
  const rows = workspace.workers.map((worker) => {
    const credential = worker.credential;
    const activeCredential = credential?.status === 'active';
    const locked = !pinOnly && activeCredential && isFuture(credential?.locked_until, now);
    const rowBusy = busy?.employeeId === worker.employee_id ? busy.action : null;
    const rowProblem = problems[worker.employee_id] ?? null;
    const hasPin = activeCredential && credential?.pin_assigned !== false;
    const identity = (
      <>
        <Link
          className="text-primary-700 underline-offset-2 hover:underline"
          to={`${employeePath(workspace.company_id, Number(worker.employee_id))}#time-clock`}
        >{worker.full_name}</Link>
        {worker.status !== 'active' && <span className="block text-xs text-neutral-600 capitalize">{worker.status}</span>}
      </>
    );
    const pay = worker.employment_type ? (
      <>
        <p>{payTypeLabel(worker)}</p>
        <p className="mt-0.5 text-neutral-900 md:text-xs md:text-neutral-600">{payRateText(worker)}</p>
      </>
    ) : '—';
    const sites = (
      <>
        <p>{worker.assigned_sites.length > 0 ? worker.assigned_sites.map((s) => s.name).join(', ') : 'None assigned'}</p>
        {worker.review_group_name && <p className="mt-0.5 text-neutral-900 md:text-xs md:text-neutral-600">Review: {worker.review_group_name}</p>}
      </>
    );
    const number = (
      <>
        <span className="font-mono">{credential?.worker_code ?? '—'}</span>
        {credential && !isCodeTypable(credential) && (
          <p className="mt-1 flex items-start gap-1.5 text-xs text-amber-800">
            <TriangleAlert aria-hidden="true" className="mt-0.5 h-3.5 w-3.5 shrink-0" />
            {LETTER_CODE_WARNING}
          </p>
        )}
      </>
    );
    const status = (
      <>
        <p>{pinOnly ? pinStatus(worker) : credential ? (credential.status === 'active' ? 'Active' : 'Disabled') : 'Not configured'}</p>
        {worker.employee_app_status && (
          <p className="mt-0.5 text-neutral-900 md:text-xs md:text-neutral-600" data-testid={`worker-app-${worker.employee_id}`}>{APP_STATUS_TEXT[worker.employee_app_status]}</p>
        )}
        {locked && credential?.locked_until && (
          <p className="mt-1 text-xs font-medium text-red-700">Locked until {formatTime(credential.locked_until)}</p>
        )}
      </>
    );
    const actions = (
      <>
        {/* 44px tap targets in the desktop table too, not only on the phone cards. */}
        <div className="flex flex-wrap items-start gap-2 md:flex-nowrap [&_button]:min-h-11">
          {pinActions && moduleOpen && pinOnly && (
            <Button
              type="button"
              size="sm"
              variant="outline"
              disabled={busy !== null}
              loading={rowBusy === 'pin'}
              loadingLabel="Working…"
              onClick={() => { setPinMode('generate'); setCustomPin(''); setResetTarget(worker); }}
            >
              {hasPin ? 'Reset PIN' : 'Assign PIN'}
            </Button>
          )}
          {pinActions && moduleOpen && !pinOnly && (
            <Button
              type="button"
              size="sm"
              variant="outline"
              // Switching editors mid-save would let the save clear the other worker's input.
              disabled={savingWorker}
              onClick={() => openEditor(worker)}
            >
              {credential ? 'Update PIN' : 'Set PIN'}
            </Button>
          )}
          {pinActions && locked && (
            <Button
              type="button"
              size="sm"
              variant="outline"
              disabled={busy !== null}
              loading={rowBusy === 'unlock'}
              loadingLabel="Unlocking…"
              onClick={() => { void unlockWorker(worker); }}
            >
              <LockOpen aria-hidden="true" className="mr-1.5 h-3.5 w-3.5" />Unlock
            </Button>
          )}
          {pinActions && activeCredential && (
            <Button
              type="button"
              size="sm"
              variant="outline"
              className="border-amber-300 text-amber-800"
              disabled={busy !== null}
              loading={rowBusy === 'disable'}
              loadingLabel="Disabling…"
              onClick={() => { void disableWorker(worker); }}
            >
              Disable
            </Button>
          )}
        </div>
        {/* Reserved under the buttons so an error never moves them (UI-07). */}
        <p role="status" aria-live="polite" data-testid={`worker-status-${worker.employee_id}`} className="mt-1 min-h-5 text-xs text-red-700">
          {rowProblem?.kind === 'error' ? rowProblem.text : ''}
        </p>
      </>
    );

    const limitAlert = rowProblem?.kind === 'size_limit' && (
      <div role="alert" className="rounded-lg border border-amber-300 bg-amber-50 p-3 text-sm text-amber-950">
        <p>{rowProblem.text}</p>
        <Button type="button" size="sm" className="mt-2" onClick={() => { void handleSwitch(); }} loading={switching} loadingLabel="Switching…">
          Switch to worker number + PIN
        </Button>
      </div>
    );
    const editor = moduleOpen && !pinOnly && editingWorkerId === worker.employee_id && (
      <form
        onSubmit={(e) => { void handleSaveWorkerCredential(e); }}
        className="grid grid-cols-1 gap-3 rounded-lg bg-neutral-50 p-3 sm:grid-cols-3"
      >
        <div>
          <label htmlFor={`worker-code-${worker.employee_id}`} className="block text-xs font-medium text-neutral-700">
            Worker code
          </label>
          <input
            id={`worker-code-${worker.employee_id}`}
            type="text"
            value={workerCode}
            onChange={(e) => setWorkerCode(e.target.value)}
            readOnly={savingWorker}
            autoComplete="off"
            className="mt-1 w-full rounded-md border border-neutral-300 px-2.5 py-1.5 font-mono text-sm uppercase"
          />
          <p className={`mt-1 min-h-8 text-xs ${editorCodeHasLetters ? 'text-amber-800' : 'text-neutral-600'}`}>
            {editorCodeHasLetters ? LETTER_CODE_WARNING : `Numbers only. Suggested: ${suggestWorkerCode(workspace.workers)}`}
          </p>
        </div>
        <div>
          <label htmlFor={`worker-pin-${worker.employee_id}`} className="block text-xs font-medium text-neutral-700">
            PIN (4–8 digits)
          </label>
          <input
            id={`worker-pin-${worker.employee_id}`}
            type="password"
            inputMode="numeric"
            maxLength={8}
            value={workerPin}
            onChange={(e) => setWorkerPin(e.target.value.replace(/\D/g, '').slice(0, 8))}
            placeholder="1234"
            readOnly={savingWorker}
            autoComplete="new-password"
            className="mt-1 w-full rounded-md border border-neutral-300 px-2.5 py-1.5 font-mono text-sm"
          />
        </div>
        <div>
          <div className="flex flex-wrap items-end gap-2 sm:mt-5">
            <Button
              type="submit"
              size="sm"
              disabled={!workerCode.trim() || workerPin.length < 4}
              loading={savingWorker}
              loadingLabel="Saving…"
            >
              Save
            </Button>
            <Button
              type="button"
              size="sm"
              variant="outline"
              disabled={savingWorker}
              onClick={() => { setEditingWorkerId(null); setWorkerPin(''); }}
            >
              Cancel
            </Button>
          </div>
          <p role="status" aria-live="polite" className="mt-1 min-h-5 text-xs text-red-700">{editorError}</p>
        </div>
      </form>
    );

    if (mobile) {
      return (
        <li key={worker.employee_id} className="rounded-lg border border-neutral-200 p-4 text-sm text-neutral-900 [overflow-wrap:anywhere] [&_button]:min-h-11">
          <h3 className="font-semibold">{identity}</h3>
          <dl className="my-4 space-y-3 [&_dt]:text-xs [&_dt]:font-medium [&_dt]:text-neutral-600">
            <div><dt>Pay type &amp; rate</dt><dd>{pay}</dd></div>
            <div><dt>Sites</dt><dd>{sites}</dd></div>
            {!pinOnly && <div><dt>Worker number</dt><dd>{number}</dd></div>}
            <div><dt>PIN &amp; app</dt><dd>{status}</dd></div>
          </dl>
          {actions}
          {limitAlert}
          {editor}
        </li>
      );
    }

    return (
      <Fragment key={worker.employee_id}>
        <tr data-testid={`worker-row-${worker.employee_id}`} className="align-top">
          <th scope="row" className="sticky left-0 z-10 min-w-0 max-w-[14rem] break-words border-b border-neutral-100 bg-white px-3 py-3 text-left font-medium text-neutral-900">
            {identity}
          </th>
          <td className="min-w-0 max-w-[12rem] break-words border-b border-neutral-100 px-3 py-3" data-testid={`worker-pay-${worker.employee_id}`}>{pay}</td>
          <td className="min-w-0 max-w-[14rem] break-words border-b border-neutral-100 px-3 py-3">{sites}</td>
          {!pinOnly && <td className="max-w-xs border-b border-neutral-100 px-3 py-3">{number}</td>}
          <td className="border-b border-neutral-100 px-3 py-3">{status}</td>
          <td className="border-b border-neutral-100 px-3 py-3">{actions}</td>
        </tr>
        {(limitAlert || editor) && (
          <tr>
            <td colSpan={pinOnly ? 5 : 6} className="border-b border-neutral-100 px-3 pb-3">
              {limitAlert}
              {editor}
            </td>
          </tr>
        )}
      </Fragment>
    );
  });

  return (
    <section aria-labelledby="kiosk-workers-heading" className="rounded-xl border border-neutral-200 bg-white p-4 shadow-sm sm:p-5">
      <h2 id="kiosk-workers-heading" className="text-lg font-semibold text-neutral-900">Workers</h2>
      <p className="mt-1 text-sm text-neutral-600">
        {pinOnly
          ? `Workers sign in with their PIN (${pinRangeText(workspace)}). You can generate one, type one, or let them set their own in the employee app. Workers must also be assigned to the time clock’s site.`
          : 'Workers sign in with their worker number, then their PIN. Use numbers only, so the number can be typed on the keypad. Workers must also be assigned to the time clock’s site.'}
      </p>
      {supportSession && supportSessionNote && <SupportSessionNote className="mt-3" />}

      {workspace.workers.some((worker) => worker.status === 'terminated') && (
        <p className="mt-2 text-sm text-neutral-600">Former workers stay here so you can disable old PINs. They appear on the weekly schedule only if they have a shift that week.</p>
      )}

      {pinOnly && (
        <div className="mt-4 rounded-lg bg-neutral-50 p-4">
          <p className="text-sm text-neutral-800" data-testid="workers-pin-count">
            PIN only setup: {active} of {limit} worker slots used.{needingPin > 0 ? ` ${needingPin} ${needingPin === 1 ? 'worker needs' : 'workers need'} a PIN.` : ''}
          </p>
          {nearLimit && (
            <p className="mt-1 flex items-start gap-2 text-sm text-amber-800">
              <TriangleAlert aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
              {pinOnlyWarning(limit)}
            </p>
          )}
          {skippedForLimit > 0 && (
            <p className="mt-1 flex items-start gap-2 text-sm text-amber-800" data-testid="workers-pin-skipped">
              <TriangleAlert aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
              {skippedForLimit} {skippedForLimit === 1 ? 'more worker needs' : 'more workers need'} a PIN, but PIN only is full at {limit} workers. Switch to worker number + PIN to add them.
            </p>
          )}
          {pinActions && moduleOpen && (
            <div className="mt-3 flex flex-col gap-2 sm:flex-row">
              <Button type="button" wrap className="h-auto min-h-11 justify-center py-2 text-left" onClick={() => { void handleGivePins(); }} loading={givingPins} loadingLabel="Giving PINs…">
                <KeyRound aria-hidden="true" className="mr-2 h-4 w-4" />Give PINs to workers who need one
              </Button>
              <Button type="button" variant="outline" onClick={openRotate} disabled={validPinEstimate === 0}>
                <RefreshCw aria-hidden="true" className="mr-2 h-4 w-4" />Rotate all PINs
              </Button>
            </div>
          )}
        </div>
      )}

      {legacy && showLegacyCard && (
        <div className="mt-4 rounded-lg border border-amber-200 bg-amber-50 p-4" data-testid="workers-legacy-pins">
          {conflictNames.length > 0 && (
            <div role="alert" className="mb-3 flex items-start gap-2 rounded-md border border-red-200 bg-red-50 p-3 text-sm text-red-800" data-testid="workers-legacy-pin-conflicts">
              <TriangleAlert aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
              <span>
                {conflictNames.length === 1 ? 'This worker needs' : 'These workers need'} a Payroll PIN: {conflictNames.join(', ')}.
                {' '}Their AIRE PIN is also another worker's PIN, so the time clock refuses it for both of them until you give them a new one.
              </span>
            </div>
          )}
          {/* Only while AIRE rows are stored: after Expire, the key is removed on purpose (runbook step 6). */}
          {legacyStored && (
            <>
              <h3 className="text-sm font-semibold text-neutral-900">AIRE PINs not yet moved: {legacy.waiting_count}</h3>
              {!pinOnly && (
                <p className="mt-1 text-sm text-neutral-700">The time clocks don’t use PIN only right now, so these PINs can’t sign in until they do.</p>
              )}
              <p className="mt-1 text-sm text-neutral-800">
                These workers can sign in with the PIN they used in AIRE. It moves to Payroll the first time they sign in at a time clock{legacy.expires_at ? `, until ${formatDate(legacy.expires_at)}` : ''}.
                Workers who don’t use the time clock can set a PIN in the employee app, or you can give them one here.
              </p>
              {!legacy.key_configured && (
                <p className="mt-1 flex items-start gap-2 text-sm text-amber-800">
                  <TriangleAlert aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
                  AIRE PINs can’t sign in right now: Payroll doesn’t have AIRE’s PIN key. Ask Cornerstone support.
                </p>
              )}
              {legacy.stored_count > legacy.waiting_count && legacy.key_configured && (
                <p className="mt-1 text-sm text-neutral-700">{legacy.stored_count - legacy.waiting_count} more {legacy.stored_count - legacy.waiting_count === 1 ? 'has' : 'have'} expired.</p>
              )}
            </>
          )}
          {pinActions && staffAudience && legacyStored && (
            <Button type="button" variant="outline" className="mt-3" onClick={() => setExpireOpen(true)}>
              Expire AIRE PINs
            </Button>
          )}
        </div>
      )}

      {pinOnly && rotationCount > 0 && (
        <p className="mt-4 flex items-start gap-2 rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-900" data-testid="workers-pin-rotation">
          <TriangleAlert aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
          <span>
            {rotationCount === 1 ? '1 worker should get a new PIN' : `${rotationCount} workers should get a new PIN`}: shorter than {pinMinimum} digits, or carried over from AIRE. They still sign in until you replace it.
          </span>
        </p>
      )}

      <Dialog open={expireOpen} onOpenChange={(next) => { if (!next && !expiring) setExpireOpen(false); }}>
        <DialogContent className="w-full max-w-md">
          <DialogHeader>
            <DialogTitle>Expire AIRE PINs?</DialogTitle>
            <DialogDescription>
              {legacy?.stored_count === 1 ? '1 AIRE PIN' : `${legacy?.stored_count ?? 0} AIRE PINs`} will stop working right away and be deleted. Those workers will need a Payroll PIN. PINs that already moved to Payroll keep working.
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button type="button" variant="outline" disabled={expiring} onClick={() => setExpireOpen(false)}>Cancel</Button>
            <Button type="button" loading={expiring} loadingLabel="Expiring…" onClick={() => { void handleExpireLegacyPins(); }}>
              Expire AIRE PINs
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      {workspace.workers.length === 0 ? (
        <p className="mt-3 text-sm text-neutral-600">No workers found in this company.</p>
      ) : mobile ? (
        <ul aria-label="Workers and their time clock sign-in" className="mt-4 space-y-3 md:hidden">{rows}</ul>
      ) : (
        <div className="mt-4 hidden max-h-[70dvh] overflow-auto rounded-lg border border-neutral-200 md:block" data-testid="workers-table-scroll">
          <table className="hidden w-full min-w-[960px] border-separate border-spacing-0 text-sm text-neutral-900 md:table">
            <caption className="sr-only">Workers and their time clock sign-in</caption>
            <thead>
              <tr>
                {/* Sticky header and first column (UI-03). */}
                <th scope="col" className="sticky left-0 top-0 z-20 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Worker</th>
                <th scope="col" className="sticky top-0 z-10 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Pay type &amp; rate</th>
                <th scope="col" className="sticky top-0 z-10 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Sites</th>
                {!pinOnly && <th scope="col" className="sticky top-0 z-10 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Worker number</th>}
                <th scope="col" className="sticky top-0 z-10 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">PIN &amp; app</th>
                <th scope="col" className="sticky top-0 z-10 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Actions</th>
              </tr>
            </thead>
            <tbody>{rows}</tbody>
          </table>
        </div>
      )}

      <Dialog open={resetTarget !== null} onOpenChange={(next) => { if (!next) { setResetTarget(null); setCustomPin(''); } }}>
        <DialogContent className="w-full max-w-md">
          <DialogHeader>
            <DialogTitle>{resetTarget?.credential ? 'Change' : 'Set'} {resetTarget?.full_name}’s time clock PIN</DialogTitle>
            <DialogDescription>
              Choose how this worker gets a PIN. Generated and typed PINs are shown once.
            </DialogDescription>
          </DialogHeader>
          <fieldset className="space-y-2" disabled={busy !== null}>
            {([
              ['worker_self_set', 'Let them set it in the app'],
              ['custom', "I'll type one"],
              ['generate', 'Generate one'],
            ] as Array<[KioskPinMode, string]>).map(([value, label]) => (
              <label key={value} className="flex min-h-11 items-center gap-2 rounded-lg border p-3 text-sm">
                <input type="radio" name="worker-pin-mode" checked={pinMode === value} onChange={() => setPinMode(value)} />{label}
              </label>
            ))}
          </fieldset>
          {pinMode === 'custom' && (
            <div>
              <label htmlFor="worker-custom-pin" className="text-sm font-medium">PIN ({pinMinimum}–{pinLongest} digits)</label>
              <input
                id="worker-custom-pin"
                inputMode="numeric"
                maxLength={pinLongest}
                value={customPin}
                onChange={(event) => setCustomPin(event.target.value.replace(/\D/g, '').slice(0, pinLongest))}
                readOnly={busy !== null}
                autoComplete="off"
                aria-describedby="worker-custom-pin-status"
                aria-invalid={pinCheck.check.state === 'problem' || undefined}
                className="mt-1 w-full rounded-md border px-3 py-2 font-mono"
              />
              {/* Two lines reserved: the longest reason wraps to two at 390px, so it never moves the buttons (UI-07). */}
              <p
                id="worker-custom-pin-status"
                role="status"
                aria-live="polite"
                data-testid="worker-custom-pin-status"
                className={`mt-1 min-h-10 text-xs ${pinCheck.check.state === 'problem' ? 'text-red-700' : 'text-neutral-600'}`}
              >
                {pinCheck.check.state === 'problem' ? pinCheck.check.message : pinCheck.check.state === 'checking' ? 'Checking that PIN…' : WEAK_PIN_RULE}
              </p>
            </div>
          )}
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" disabled={busy !== null} onClick={() => { setResetTarget(null); setCustomPin(''); }}>Cancel</Button>
            <Button
              type="button"
              loading={busy?.action === 'pin'}
              disabled={busy !== null || customPinBlocked}
              onClick={() => {
                const target = resetTarget;
                if (target) void assignPin(target, pinMode, pinMode === 'custom' ? customPin : undefined);
              }}
            >
              {pinMode === 'worker_self_set' ? 'Ask worker to set PIN' : pinMode === 'custom' ? 'Save PIN' : 'Generate PIN'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={rotateOpen} onOpenChange={(next) => { if (!next && !rotating) setRotateOpen(false); }}>
        <DialogContent className="w-full max-w-md">
          <DialogHeader>
            <DialogTitle>Rotate all PINs?</DialogTitle>
            <DialogDescription>
              Every active worker who isn’t setting their own PIN gets a new PIN, including any who don’t have one yet. {rotateCount} current {rotateCount === 1 ? 'PIN stops' : 'PINs stop'} working right away, and you’ll need to hand out {rotateSlips} new {rotateSlips === 1 ? 'slip' : 'slips'}.{skippedForLimit > 0 ? ` ${skippedForLimit} more ${skippedForLimit === 1 ? 'worker has' : 'workers have'} no PIN and PIN only is full.` : ''}
            </DialogDescription>
          </DialogHeader>
          <form
            className="mt-4"
            onSubmit={(event) => {
              event.preventDefault();
              if (rotateInput === rotateConfirmText) void handleRotate();
            }}
          >
            <label htmlFor="rotate-confirm" className="block text-sm font-medium text-neutral-800">
              Type <span className="font-mono font-semibold">{rotateConfirmText}</span> to confirm
            </label>
            <input
              id="rotate-confirm"
              type="text"
              autoComplete="off"
              value={rotateInput}
              onChange={(event) => setRotateInput(event.target.value)}
              readOnly={rotating}
              className="mt-1 w-full rounded-md border border-neutral-300 px-2.5 py-1.5 font-mono text-sm"
            />
            <DialogFooter className="gap-2">
              <Button type="button" variant="outline" disabled={rotating} onClick={() => setRotateOpen(false)}>Cancel</Button>
              <Button
                type="submit"
                variant="danger"
                disabled={rotateInput !== rotateConfirmText}
                loading={rotating}
                loadingLabel="Rotating…"
              >
                Rotate {rotateCount} {rotateCount === 1 ? 'PIN' : 'PINs'}
              </Button>
            </DialogFooter>
            {/* Below the buttons so a long message never pushes them down (UI-07). */}
            <p role="status" aria-live="polite" data-testid="rotate-status" className="mt-2 min-h-10 text-xs text-red-700">{rotateStatus}</p>
          </form>
        </DialogContent>
      </Dialog>
    </section>
  );
}
