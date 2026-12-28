import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { useFeedback } from '@/components/ui/action-feedback';
import { KeyRound, LockKeyhole, PauseCircle } from 'lucide-react';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { ApiError } from '@/services/api';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import type { KioskPauses, KioskPinHelp, KioskPinHelpApi, KioskPinHelpWorker } from '@/services/timekeeping-kiosk-pins';

const GUAM_TIME = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', hour: 'numeric', minute: '2-digit' });

function lockedUntilLabel(iso: string): string {
  const date = new Date(iso);
  return Number.isNaN(date.getTime()) ? 'Locked' : `Locked until ${GUAM_TIME.format(date)}`;
}

/** "246810" reads as "246 810" on the slip; a 4-digit PIN stays whole. */
function spacedPin(pin: string): string {
  return pin.length === 6 ? `${pin.slice(0, 3)} ${pin.slice(3)}` : pin;
}

const SUPPORT_SESSION_CODES = new Set(['impersonated', 'impersonation_forbidden', 'view_as_forbidden']);

function failureMessage(error: unknown, fallback: string): string {
  if (error instanceof ApiError && error.data && typeof error.data === 'object') {
    const code = (error.data as Record<string, unknown>).code;
    if (code === 'pin_unavailable') return "That PIN can't be used. Pick a different one.";
    if (code === 'employee_portal_required') return 'This worker needs an active employee portal account before they can set their own PIN. Generate or type a PIN instead.';
    // A support session's refusal says what to do (exit Sign in as): keep the server's words.
    if (SUPPORT_SESSION_CODES.has(String(code)) && error.message) return error.message;
  }
  if (error instanceof ApiError && error.status === 404) return 'This worker is no longer in your list. Refresh to see the current list.';
  if (error instanceof ApiError && error.status === 403) return 'Your access to this company changed. Refresh the page.';
  return error instanceof Error && error.message ? error.message : fallback;
}

/** Null when no time clock is paused. A pause that needs a manager says who unlocks it. */
function pauseMessage(pauses: KioskPauses, audience: 'staff' | 'supervisor' | 'client'): string | null {
  if (pauses.manager_locked) {
    const what = 'A manager locked every time clock.';
    if (audience === 'client') return `${what} Unlock all time clocks in the Devices tab reopens them.`;
    return audience === 'supervisor'
      ? `${what} It stays locked until a Payroll administrator unlocks it. Tell your administrator.`
      : `${what} It stays locked until Payroll unlocks all time clocks.`;
  }
  if (!pauses.company_paused && pauses.paused_device_count === 0) return null;
  const what = pauses.company_paused
    ? 'Every time clock is paused after too many wrong PINs.'
    : pauses.paused_device_count === 1
      ? 'A time clock is paused after too many wrong PINs.'
      : `${pauses.paused_device_count} time clocks are paused after too many wrong PINs.`;
  if (!pauses.requires_manager) return `${what} It reopens by itself when its timer ends.`;
  if (audience === 'client') return `${what} Unlock it in the Devices tab.`;
  return audience === 'supervisor'
    ? `${what} It stays paused until a Payroll administrator unlocks it. Tell your administrator.`
    : `${what} It stays paused until Payroll unlocks the time clock.`;
}

type Dialogue =
  | { step: 'confirm'; worker: KioskPinHelpWorker }
  | { step: 'issued'; worker: KioskPinHelpWorker; pin: string };

/**
 * Time clock PIN help (#877) for staff and company-scoped time supervisors:
 * the locked-number alert, then each active kiosk worker the viewer may
 * help, with Unlock (when locked) and New PIN. The API decides who is listed
 * and refuses anyone else; a new PIN is shown once, here, and never again.
 */
export function KioskPinHelpPanel({ helpApi, audience, refreshKey = 0, supportSessionNote = true }: {
  helpApi: KioskPinHelpApi;
  audience: 'staff' | 'supervisor' | 'client';
  /** False when the page already says why PIN buttons are hidden in a support session. */
  supportSessionNote?: boolean;
  /** Change it to reload the list, e.g. after PINs change elsewhere on the page. */
  refreshKey?: number;
}): ReactElement | null {
  const [help, setHelp] = useState<KioskPinHelp | null>(null);
  const [hidden, setHidden] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const { notify, dismiss } = useFeedback();
  // Sign in as or View As: no unlock or new PIN (the server refuses both).
  const supportSession = useSupportSession();
  // The issued-PIN dialog sends no toast, so it withdraws this panel's last error itself.
  const shownError = useRef<string | null>(null);
  const notifyError = (message: string): void => {
    shownError.current = message;
    notify({ tone: 'error', message });
  };
  const [dialogue, setDialogue] = useState<Dialogue | null>(null);
  const [resetMode, setResetMode] = useState<'generate' | 'custom' | 'worker_self_set'>('generate');
  const [customPin, setCustomPin] = useState('');
  const [resetError, setResetError] = useState<string | null>(null);

  // Only the latest load may update the panel, so a slow first load can't
  // replace the list refreshed after an unlock or reset.
  const loadSeq = useRef(0);
  const load = useCallback(async () => {
    const seq = ++loadSeq.current;
    try {
      const data = await helpApi.getHelp();
      if (seq !== loadSeq.current) return;
      setHelp(data);
      setLoadError(null);
    } catch (error) {
      if (seq !== loadSeq.current) return;
      // The phone clock is off here: the page around this says so already.
      if (error instanceof ApiError && error.status === 404) setHidden(true);
      else setLoadError(failureMessage(error, 'Time clock PINs did not load.'));
    }
  }, [helpApi]);

  useEffect(() => { void load(); }, [load, refreshKey]);
  // A load that finishes after the panel is gone has nothing to update.
  useEffect(() => () => { loadSeq.current += 1; }, []);

  const replaceWorker = (worker: KioskPinHelpWorker): void => {
    setHelp((current) => {
      if (!current) return current;
      const workers = current.workers.map((row) => (row.employee_id === worker.employee_id ? worker : row));
      return { ...current, workers, locked_count: workers.filter((row) => row.locked_until).length };
    });
  };

  const unlock = async (worker: KioskPinHelpWorker): Promise<void> => {
    loadSeq.current += 1;
    setBusy(worker.employee_id);
    try {
      const result = await helpApi.unlock(worker.employee_id);
      replaceWorker(result.worker);
      notify({ tone: 'success', message: `${worker.full_name}'s number is unlocked.` });
    } catch (error) {
      notifyError(failureMessage(error, `Could not unlock ${worker.full_name}'s number.`));
      void load();
    } finally {
      setBusy(null);
    }
  };

  const reset = async (worker: KioskPinHelpWorker): Promise<void> => {
    loadSeq.current += 1;
    setBusy(worker.employee_id);
    setResetError(null);
    try {
      const result = await helpApi.reset(worker.employee_id, { mode: resetMode, ...(resetMode === 'custom' ? { pin: customPin } : {}) });
      replaceWorker(result.worker);
      if (result.pin) {
        if (shownError.current) dismiss({ tone: 'error', message: shownError.current });
        shownError.current = null;
        setDialogue({ step: 'issued', worker: result.worker, pin: result.pin });
      } else {
        setDialogue(null);
        const selfSet = result.mode === 'worker_self_set' || result.worker.pin_self_set_pending;
        notify({ tone: 'success', message: selfSet ? `${worker.full_name} can now set their PIN in the employee app.` : `${worker.full_name} has a new PIN.` });
      }
      setCustomPin('');
    } catch (error) {
      const message = failureMessage(error, `Could not give ${worker.full_name} a new PIN.`);
      const code = error instanceof ApiError && error.data && typeof error.data === 'object' ? (error.data as Record<string, unknown>).code : null;
      if (code === 'employee_portal_required' || code === 'pin_unavailable') setResetError(message);
      else { setDialogue(null); notifyError(message); }
      void load();
    } finally {
      setBusy(null);
    }
  };

  if (hidden) return null;

  const locked = help?.workers.filter((worker) => worker.locked_until) ?? [];
  const pinOnly = help?.identification_mode === 'pin_only';
  const pauseText = help ? pauseMessage(help.kiosk_pauses, audience) : null;
  const intro = audience === 'supervisor'
    ? 'Help your team at the time clock. You see only workers in your review groups, never your own PIN.'
    : 'Unlock a worker who typed too many wrong PINs, or give them a new PIN they can use right away.';

  return (
    <section aria-labelledby="kiosk-pin-help-title" className="space-y-4 rounded-xl border border-neutral-200 bg-white p-5 shadow-sm">
      <div>
        <h2 id="kiosk-pin-help-title" className="text-lg font-semibold text-neutral-900">Time clock PINs</h2>
        <p className="mt-1 text-sm text-neutral-600">{intro}</p>
      </div>

      {locked.length > 0 && (
        <Alert tone="warning" role="alert" className="flex gap-3">
          <LockKeyhole aria-hidden="true" className="mt-0.5 size-5 shrink-0" />
          <div>
            <p className="font-semibold">
              {locked.length === 1 ? '1 worker is locked out of the time clock' : `${locked.length} workers are locked out of the time clock`}
            </p>
            <p>{locked.map((worker) => worker.full_name).join(', ')}. Unlock lets them try their PIN again now. Forgot their PIN? Give them a new one.</p>
          </div>
        </Alert>
      )}

      {pauseText && (
        <Alert tone="warning" role="alert" className="flex gap-3">
          <PauseCircle aria-hidden="true" className="mt-0.5 size-5 shrink-0" />
          <p>{pauseText}</p>
        </Alert>
      )}

      {loadError && <Alert tone="error">{loadError}</Alert>}
      {!help && !loadError && <p role="status" className="text-sm text-neutral-600">Loading time clock PINs…</p>}

      {help && !help.review_groups_assigned && (
        <Alert tone="info">You aren&apos;t a reviewer on any review group here yet, so no workers are listed. Your firm administrator adds you.</Alert>
      )}
      {help && help.review_groups_assigned && help.workers.length === 0 && (
        <p className="text-sm text-neutral-600">No workers have a time clock number yet.</p>
      )}
      {help && supportSession && supportSessionNote && help.workers.length > 0 && <SupportSessionNote />}
      {help && !supportSession && !help.can_reset && help.workers.length > 0 && (
        <p className="text-sm text-neutral-600">The phone clock is paused, so new PINs wait until it reopens. Unlocks still work.</p>
      )}

      {help && help.workers.length > 0 && (
        <ul className="divide-y divide-neutral-100">
          {help.workers.map((worker) => (
            <li key={worker.employee_id} className="flex flex-col gap-2 py-3 sm:flex-row sm:items-center sm:justify-between">
              <div className="min-w-0">
                <p className="break-words font-medium text-neutral-900">{worker.full_name}</p>
                <p className="flex flex-wrap items-center gap-2 text-sm text-neutral-600">
                  {!pinOnly && <span>Number <span className="font-mono">{worker.worker_code}</span></span>}
                  {worker.pin_self_set_pending
                    ? <Badge variant="warning">Waiting for worker to set PIN</Badge>
                    : worker.locked_until
                    ? <Badge variant="danger">{lockedUntilLabel(worker.locked_until)}</Badge>
                    : <Badge variant="success">Can sign in</Badge>}
                </p>
              </div>
              {/* Unlock sits left and New PIN right, so New PIN stays under the finger when Unlock goes away. */}
              <div className="flex w-full shrink-0 justify-end gap-2 sm:w-auto">
                {worker.locked_until && !supportSession && (
                  <Button
                    type="button"
                    variant="secondary"
                    loading={busy === worker.employee_id && dialogue === null}
                    disabled={busy !== null}
                    onClick={() => { void unlock(worker); }}
                    aria-label={`Unlock ${worker.full_name}'s number`}
                  >
                    Unlock
                  </Button>
                )}
                {help.can_reset && !supportSession && (
                  <Button
                    type="button"
                    variant="outline"
                    disabled={busy !== null}
                    onClick={() => { setResetMode('generate'); setCustomPin(''); setResetError(null); setDialogue({ step: 'confirm', worker }); }}
                    aria-label={`Give ${worker.full_name} a new PIN`}
                  >
                    <KeyRound aria-hidden="true" className="mr-1.5 size-4" />New PIN
                  </Button>
                )}
              </div>
            </li>
          ))}
        </ul>
      )}

      {/* The new PIN is shown once, so only Done closes that step: no Escape or backdrop click. */}
      <Dialog
        open={dialogue !== null}
        dismissOnEscape={dialogue?.step !== 'issued'}
        onOpenChange={(open) => { if (!open && busy === null && dialogue?.step !== 'issued') { setDialogue(null); setCustomPin(''); } }}
      >
        {dialogue?.step === 'confirm' && (
          <DialogContent className="w-full max-w-md">
            <DialogHeader>
                    <DialogTitle>Choose a time clock PIN for {dialogue.worker.full_name}</DialogTitle>
              <DialogDescription>
                {pinOnly ? 'Choose how they will get their PIN.' : 'Choose how they will get their new PIN.'}
              </DialogDescription>
            </DialogHeader>
            <fieldset className="space-y-2" disabled={busy !== null}>
              {[['worker_self_set', 'Let them set it in the app'], ['custom', "I'll type one"], ['generate', 'Generate one']].map(([value, label]) => (
                <label key={value} className="flex min-h-11 items-center gap-2 rounded-lg border p-3 text-sm">
                  <input type="radio" name="pin-reset-mode" checked={resetMode === value} onChange={() => { setResetMode(value as typeof resetMode); setResetError(null); }} />{label}
                </label>
              ))}
            </fieldset>
            {resetMode === 'custom' && (
              <div>
                <label htmlFor="pin-reset-custom" className="text-sm font-medium">{pinOnly ? '6-digit PIN' : 'PIN (4–8 digits)'}</label>
                <input id="pin-reset-custom" inputMode="numeric" maxLength={pinOnly ? 6 : 8} value={customPin} onChange={(event) => { setCustomPin(event.target.value.replace(/\D/g, '').slice(0, pinOnly ? 6 : 8)); setResetError(null); }} className="mt-1 w-full rounded-md border px-3 py-2 font-mono" />
              </div>
            )}
            {resetError && <Alert tone="error">{resetError}</Alert>}
            <DialogFooter>
              <Button type="button" variant="ghost" disabled={busy !== null} onClick={() => setDialogue(null)}>Cancel</Button>
              <Button type="button" loading={busy !== null} disabled={resetMode === 'custom' && (pinOnly ? customPin.length !== 6 : customPin.length < 4)} onClick={() => { void reset(dialogue.worker); }}>{resetMode === 'worker_self_set' ? 'Ask worker to set PIN' : resetMode === 'custom' ? 'Save PIN' : 'Generate PIN'}</Button>
            </DialogFooter>
          </DialogContent>
        )}
        {dialogue?.step === 'issued' && (
          <DialogContent className="w-full max-w-md">
            <DialogHeader>
              <DialogTitle>New time clock PIN for {dialogue.worker.full_name}</DialogTitle>
              <DialogDescription>Shown once. Give it to them in person, not by text or email.</DialogDescription>
            </DialogHeader>
            <div className="space-y-2 rounded-xl border border-warning-200 bg-warning-50 p-4 text-neutral-900">
              {!pinOnly && <p className="text-sm">Worker number <span className="font-mono font-semibold">{dialogue.worker.worker_code}</span></p>}
              <p className="font-mono text-3xl font-bold tracking-widest" aria-label={`PIN ${dialogue.pin.split('').join(' ')}`}>{spacedPin(dialogue.pin)}</p>
              <p className="text-sm">
                {pinOnly
                  ? 'Keep it private. They type just this PIN at the time clock, and can change or replace it anytime in the employee app.'
                  : audience === 'client'
                    ? 'Keep it private. They can change it in the employee app. You can reset it here if they forget it.'
                    : 'Keep it private. They can change it in the employee app. If they forget it, ask a manager.'}
              </p>
            </div>
            <DialogFooter>
              <Button type="button" onClick={() => setDialogue(null)}>Done</Button>
            </DialogFooter>
          </DialogContent>
        )}
      </Dialog>
    </section>
  );
}

/**
 * A one-line alert for the supervisor's other pages: who is locked out of the
 * time clock, or that a time clock is paused (the PIN-only default has no
 * per-worker locks), with a link to help. Nothing renders while all is well.
 */
export function KioskLockedBanner({ helpApi, to }: { helpApi: KioskPinHelpApi; to: string }): ReactElement | null {
  const [names, setNames] = useState<string[]>([]);
  const [paused, setPaused] = useState(false);
  useEffect(() => {
    let cancelled = false;
    helpApi.getHelp().then(
      (help) => {
        if (cancelled) return;
        setNames(help.workers.filter((worker) => worker.locked_until).map((worker) => worker.full_name));
        setPaused(help.kiosk_pauses.company_paused || help.kiosk_pauses.paused_device_count > 0);
      },
      () => { /* The PIN page reports its own load problems. */ },
    );
    return () => { cancelled = true; };
  }, [helpApi]);
  if (names.length === 0 && !paused) return null;
  const lockedText = names.length === 1 ? `${names[0]} is locked out of the time clock.` : `${names.length} workers are locked out of the time clock.`;
  return (
    <Alert tone="warning" className="mb-4 flex flex-wrap items-center justify-between gap-2">
      <span>
        {names.length > 0 ? lockedText : 'A time clock is paused after too many wrong PINs.'}
        {names.length > 0 && paused ? ' A time clock is also paused.' : ''}
      </span>
      <Link to={to} className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-4">Help them sign in</Link>
    </Alert>
  );
}
