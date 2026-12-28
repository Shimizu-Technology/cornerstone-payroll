import { useKiosksApi } from '@/components/timekeeping/useKiosksApi';
import { useEffect, useRef, useState } from 'react';
import { KeyRound, TriangleAlert } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { useSupportSession } from '@/lib/support-session';
import {
  type KioskIdentificationMode,
  type KioskPairingDurationDays,
  type KioskPinMinimum,
  type TimekeepingKiosksWorkspace,
  type UpdateKioskSettingsResponse,
} from '@/services/timekeeping-kiosks';
import {
  PAIRING_DURATION_OPTIONS,
  pinOnlyWarning,
  activeCredentialCount,
  apiErrorCode,
  apiErrorNumber,
  errorText,
  pairingDurationDays,
  pinOnlyLimit,
  pinLength,
  pinMax,
  pinOnlyWarningAt,
  PIN_MINIMUM_OPTIONS,
  WEAK_PIN_RULE,
} from './kiosk-admin';

interface KioskSettingsCardProps {
  workspace: TimekeepingKiosksWorkspace;
  onSaved: (response: UpdateKioskSettingsResponse) => Promise<void> | void;
  // Gives new PINs to workers with a missing or duplicate one and shows the slips.
  onGivePins: () => Promise<boolean>;
  onBusyChange?: (busy: boolean) => void;
  /** The shortest PIN allowed is staff only; a client manager sees it read only. */
  audience?: 'staff' | 'client';
}

type Blocker =
  | { kind: 'blocked'; missing: number; duplicate: number }
  | { kind: 'too_many'; active: number; limit: number };

const modes = (
  digits: string,
  limit: number,
  pinOnlyDefault: boolean,
): Array<{ value: KioskIdentificationMode; label: string; help: string }> => [
  {
    value: 'pin_only',
    label: pinOnlyDefault ? 'PIN only (default)' : 'PIN only',
    help: `Workers type their PIN (${digits}) at the time clock (assigned by Payroll or chosen in the employee app). Default for up to ${limit} workers.`,
  },
  {
    value: 'worker_code_and_pin',
    label: 'Worker number + PIN',
    help: `Workers type their worker number, then a 4–8 digit PIN. Needed above ${limit} workers.`,
  },
];

export function KioskSettingsCard({ workspace, onSaved, onGivePins, onBusyChange, audience = 'staff' }: KioskSettingsCardProps) {
  // Sign in as or View As: no PINs are given (the server refuses it).
  const supportSession = useSupportSession();
  const canSetMinimum = audience === 'staff';
  const timekeepingKiosksApi = useKiosksApi();
  const settings = workspace.settings;
  const moduleOpen = workspace.module_open;
  const [mode, setMode] = useState<KioskIdentificationMode>(settings?.identification_mode ?? 'pin_only');
  const [pairingDuration, setPairingDuration] = useState<KioskPairingDurationDays>(pairingDurationDays(workspace));
  const savedMinimum = pinLength(workspace) as KioskPinMinimum;
  const [pinMinimum, setPinMinimum] = useState<KioskPinMinimum>(savedMinimum);
  const [saving, setSaving] = useState(false);
  const [givingPins, setGivingPins] = useState(false);
  const [status, setStatus] = useState<{ tone: 'success' | 'error'; text: string } | null>(null);
  const [blocker, setBlocker] = useState<Blocker | null>(null);

  // A refresh after another change brings the saved values back in. It keys on
  // the values, not the object, so reloading unchanged settings (after Give PINs)
  // leaves the admin's pending choice alone.
  const savedMode = settings?.identification_mode;
  const savedDuration = pairingDurationDays(workspace);
  const prevSavedRef = useRef({ mode: savedMode, duration: savedDuration, minimum: savedMinimum });
  useEffect(() => {
    if (savedMode === undefined) return;
    if (
      prevSavedRef.current.mode === savedMode
      && prevSavedRef.current.duration === savedDuration
      && prevSavedRef.current.minimum === savedMinimum
    ) {
      return;
    }
    prevSavedRef.current = { mode: savedMode, duration: savedDuration, minimum: savedMinimum };
    setMode(savedMode);
    setPairingDuration(savedDuration);
    setPinMinimum(savedMinimum);
  }, [savedMode, savedDuration, savedMinimum]);

  const limit = pinOnlyLimit(workspace);
  const active = activeCredentialCount(workspace);
  const modeOptions = modes(`${pinMinimum} to ${pinMax(workspace)} digits`, limit, active <= limit);
  const nearLimit = active >= pinOnlyWarningAt(workspace);
  // A worker whose AIRE PIN is waiting gets a Payroll PIN at their first sign-in, so they need no setup
  // (Give PINs skips them on the server too).
  const activeWorkers = workspace.workers.filter((worker) => worker.status === 'active' && !worker.legacy_pin_waiting);
  // Matches assign_all_worker_pins! on the server: active credentials missing a PIN-only digest, excluding pending self-set.
  const bulkAssignableCount = activeWorkers.filter((worker) => worker.credential?.status === 'active'
    && worker.credential.pin_assigned === false
    && !worker.credential.pin_self_set_pending).length;
  const individualSetupCount = activeWorkers.filter((worker) => !worker.credential || worker.credential.status !== 'active').length;
  const pendingSelfSetCount = activeWorkers.filter((worker) => worker.credential?.status === 'active' && worker.credential.pin_self_set_pending).length;

  const dirty = settings
    ? (
      mode !== settings.identification_mode
      || pairingDuration !== savedDuration
      || pinMinimum !== savedMinimum
    )
    : false;
  const isPanelBusy = dirty || saving || givingPins;
  const onBusyChangeRef = useRef(onBusyChange);
  onBusyChangeRef.current = onBusyChange;
  useEffect(() => {
    onBusyChangeRef.current?.(isPanelBusy);
  }, [isPanelBusy]);
  useEffect(() => () => {
    onBusyChangeRef.current?.(false);
  }, []);

  if (!settings) {
    return (
      <section aria-labelledby="kiosk-settings-heading" className="rounded-xl border border-neutral-200 bg-white p-5 shadow-sm">
        <h2 id="kiosk-settings-heading" className="text-lg font-semibold text-neutral-900">Sign-in settings</h2>
        <p className="mt-2 text-sm text-neutral-600">
          Sign-in settings aren’t available yet. Time clocks default to PIN only for up to {limit} workers.
        </p>
      </section>
    );
  }

  async function handleSave() {
    setSaving(true);
    setStatus(null);
    setBlocker(null);
    try {
      const response = await timekeepingKiosksApi.updateSettings({
        identification_mode: mode,
        pairing_duration_days: pairingDuration,
        ...(pinMinimum !== savedMinimum ? { pin_length: pinMinimum } : {}),
      });
      setStatus({
        tone: 'success',
        text: 'Settings saved. Sign-in rules apply at the next sign-in; setup length applies to new setups and renewals.',
      });
      await onSaved(response);
    } catch (err) {
      const code = apiErrorCode(err);
      if (code === 'pin_only_blocked') {
        setBlocker({
          kind: 'blocked',
          missing: apiErrorNumber(err, 'missing_digest_count') ?? 0,
          duplicate: apiErrorNumber(err, 'duplicate_digest_count') ?? 0,
        });
        setStatus({ tone: 'error', text: 'Not saved. Some workers need a new PIN first.' });
      } else if (code === 'pin_only_too_many_workers') {
        setBlocker({
          kind: 'too_many',
          active: apiErrorNumber(err, 'active_count') ?? active,
          limit: apiErrorNumber(err, 'limit') ?? limit,
        });
        setStatus({ tone: 'error', text: 'Not saved. Too many workers for PIN only.' });
      } else {
        setStatus({ tone: 'error', text: errorText(err, 'Unable to save the sign-in settings.') });
      }
    } finally {
      setSaving(false);
    }
  }

  async function handleGivePins() {
    setGivingPins(true);
    try {
      if (await onGivePins()) {
        setBlocker(null);
        setStatus({ tone: 'success', text: 'New PINs given. Save again to switch to PIN only.' });
      }
    } finally {
      setGivingPins(false);
    }
  }

  return (
    <section aria-labelledby="kiosk-settings-heading" className="rounded-xl border border-neutral-200 bg-white p-5 shadow-sm">
      <h2 id="kiosk-settings-heading" className="text-lg font-semibold text-neutral-900">Sign-in settings</h2>
      <p className="mt-1 text-sm text-neutral-600">How workers sign in at every time clock in this company and how long each setup stays connected.</p>

      <fieldset className="mt-4" disabled={!moduleOpen || saving || supportSession}>
        <legend className="text-sm font-medium text-neutral-800">How workers sign in</legend>
        <div className="mt-2 grid gap-3 sm:grid-cols-2">
          {modeOptions.map((option) => (
            <label
              key={option.value}
              className={`flex cursor-pointer items-start gap-3 rounded-lg border p-3 ${mode === option.value ? 'border-primary-500 bg-primary-50/60' : 'border-neutral-200'}`}
            >
              <input
                type="radio"
                name="kiosk-identification-mode"
                value={option.value}
                checked={mode === option.value}
                onChange={() => setMode(option.value)}
                className="mt-1"
              />
              <span>
                <span className="block text-sm font-semibold text-neutral-900">{option.label}</span>
                <span className="block text-xs text-neutral-600">{option.help}</span>
              </span>
            </label>
          ))}
        </div>
      </fieldset>

      <div className="mt-3 text-sm text-neutral-700">
        <p data-testid="pin-only-count">
          PIN only setup: {active} of {limit} worker slots used.
        </p>
        {mode === 'pin_only' && nearLimit && (
          <p className="mt-1 flex items-start gap-2 text-amber-800">
            <TriangleAlert aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
            {pinOnlyWarning(limit)}
          </p>
        )}
      </div>

      {mode === 'pin_only' && (bulkAssignableCount > 0 || individualSetupCount > 0 || pendingSelfSetCount > 0) && (
        <div role="status" className="mt-4 space-y-2 rounded-lg border-2 border-amber-400 bg-amber-50 p-4 text-sm text-amber-950">
          {bulkAssignableCount > 0 && (
            <>
              <p className="font-semibold">
                {bulkAssignableCount} active {bulkAssignableCount === 1 ? 'worker still needs' : 'workers still need'} a PIN before this sign-in setup is ready.
              </p>
              {moduleOpen && !supportSession && (
                <Button type="button" onClick={() => { void handleGivePins(); }} loading={givingPins} loadingLabel="Giving PINs…">
                  <KeyRound aria-hidden="true" className="mr-2 h-4 w-4" />Give PINs to workers who need one
                </Button>
              )}
            </>
          )}
          {individualSetupCount > 0 && (
            <p>
              {individualSetupCount} active {individualSetupCount === 1 ? 'worker does' : 'workers do'} not have a time clock login yet. Set them up individually on the Workers tab.
            </p>
          )}
          {pendingSelfSetCount > 0 && (
            <p>
              {pendingSelfSetCount} {pendingSelfSetCount === 1 ? 'worker is' : 'workers are'} waiting to set their own PIN in the employee app.
            </p>
          )}
        </div>
      )}

      {mode === 'pin_only' && (
        <fieldset className="mt-5" disabled={!moduleOpen || saving || !canSetMinimum || supportSession} data-testid="pin-minimum">
          <legend className="text-sm font-medium text-neutral-800">Shortest PIN allowed</legend>
          <div className="mt-2 flex flex-wrap gap-2">
            {PIN_MINIMUM_OPTIONS.map((option) => (
              <label
                key={option}
                className={`flex min-h-11 cursor-pointer items-center gap-2 rounded-lg border px-3 ${pinMinimum === option ? 'border-primary-500 bg-primary-50/60' : 'border-neutral-200'}`}
              >
                <input
                  type="radio"
                  name="kiosk-pin-minimum"
                  value={option}
                  checked={pinMinimum === option}
                  onChange={() => setPinMinimum(option)}
                />
                <span className="text-sm font-semibold text-neutral-900">{option} digits</span>
              </label>
            ))}
          </div>
          {!canSetMinimum && (
            <p className="mt-2 text-xs text-neutral-600">Cornerstone staff set this. Ask them if it needs to change.</p>
          )}
          <p className="mt-2 text-xs text-neutral-600">
            Workers can pick a longer one, up to {pinMax(workspace)}. {WEAK_PIN_RULE} Raising this later doesn’t lock anyone out: shorter PINs keep working and the Workers tab counts them so you can replace them.
          </p>
          {pinMinimum < 6 && (
            <p className="mt-1 text-xs text-neutral-600">
              With PINs shorter than 6 digits, time clocks pause sooner after wrong PINs and every pause emails kiosk admins.
            </p>
          )}
        </fieldset>
      )}

      <fieldset className="mt-5" disabled={!moduleOpen || saving || supportSession}>
        <legend className="text-sm font-medium text-neutral-800">How long a time clock stays connected</legend>
        <div className="mt-2 grid gap-2 sm:grid-cols-2">
          {PAIRING_DURATION_OPTIONS.map((option) => (
            <label
              key={option.value}
              className={`flex min-h-11 cursor-pointer items-start gap-2 rounded-lg border p-3 ${pairingDuration === option.value ? 'border-primary-500 bg-primary-50/60' : 'border-neutral-200'}`}
            >
              <input
                type="radio"
                name="kiosk-pairing-duration-days"
                value={option.value}
                checked={pairingDuration === option.value}
                onChange={() => setPairingDuration(option.value)}
                className="mt-1"
              />
              <span>
                <span className="block text-sm font-semibold text-neutral-900">{option.label}</span>
                <span className="block text-xs text-neutral-600">{option.help}</span>
              </span>
            </label>
          ))}
        </div>
        <p className="mt-2 text-xs text-neutral-600">
          Applies to newly paired and renewed time clocks. Existing paired tablets keep their current end date until renewed. Managers get renewal reminders before a tablet expires and can renew with one click up to 1 year from original pairing, after which the tablet is set up again with a new code.
        </p>
      </fieldset>

      <div className="mt-5">
        {!moduleOpen && (
          <p className="mb-2 text-sm text-neutral-600">Turn phone clock back on to change these settings.</p>
        )}
        {/* Sign in as: sign-in settings are read only here (the server refuses a change). */}
        {!supportSession && (
          <Button
            type="button"
            className="min-h-11"
            onClick={() => { void handleSave(); }}
            disabled={!moduleOpen || !dirty}
            loading={saving}
            loadingLabel="Saving…"
          >
            Save settings
          </Button>
        )}
        {/* Reserved under the button so the result never moves it (UI-07). */}
        <p
          role="status"
          aria-live="polite"
          data-testid="settings-status"
          className={`mt-2 min-h-5 text-sm ${status?.tone === 'error' ? 'text-red-700' : 'text-emerald-700'}`}
        >
          {status?.text}
        </p>
      </div>

      {blocker?.kind === 'blocked' && (
        <div role="alert" className="mt-2 rounded-lg border border-amber-300 bg-amber-50 p-4 text-sm text-amber-950">
          <p className="font-semibold">Some workers need a new PIN before the switch</p>
          <p className="mt-1">
            {[
              blocker.missing > 0 ? `${blocker.missing} ${blocker.missing === 1 ? 'worker has' : 'workers have'} no PIN yet` : null,
              blocker.duplicate > 0 ? `${blocker.duplicate} ${blocker.duplicate === 1 ? 'worker shares' : 'workers share'} a PIN with someone else` : null,
            ].filter(Boolean).join(', and ')}
            . Give them PINs, hand out the slips, then save again.
          </p>
          {moduleOpen && !supportSession && bulkAssignableCount === 0 && (
            <Button type="button" className="mt-3" onClick={() => { void handleGivePins(); }} loading={givingPins} loadingLabel="Giving PINs…">
              <KeyRound aria-hidden="true" className="mr-2 h-4 w-4" />Give PINs to workers who need one
            </Button>
          )}
        </div>
      )}

      {blocker?.kind === 'too_many' && (
        <div role="alert" className="mt-2 rounded-lg border border-red-200 bg-red-50 p-4 text-sm text-red-900">
          <p className="font-semibold">Too many workers for PIN only</p>
          <p className="mt-1">
            PIN only works for up to {blocker.limit} workers, because more workers make a guessed PIN too likely. You have {blocker.active} workers set up for the time clock, so keep worker number + PIN.
          </p>
        </div>
      )}
    </section>
  );
}
