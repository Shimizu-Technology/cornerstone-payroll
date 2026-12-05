import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import {
  generateKioskActionKey,
  isDeviceRevokedOrExpiredCode,
  isSessionInvalidCode,
  KIOSK_DEVICE_TOKEN_STORAGE_KEY,
  kioskApi,
  KioskApiError,
  type KioskClockActionResponse,
  type KioskDeviceInfo,
  type KioskSessionResponse,
} from './kiosk-api';

const AUTO_CLEAR_AFTER_PUNCH_MS = 5000;
const SESSION_EXPIRED_MESSAGE = 'Your kiosk session expired. Sign in again.';

// The exact request a worker submitted, kept only for a retry in the same
// session so a changed choice cannot alter what the server already saw.
interface PendingPunch {
  epoch: number;
  action: 'clock_in' | 'clock_out';
  actionKey: string;
  workCategoryId: string | null;
  assignmentVersion: number;
  shiftId: string | null;
}

// Uses the server's own clock for both instants, so tablet clock drift
// cannot stretch the session. Returns null for a response with no usable
// lifetime or token.
function sessionLifetimeMs(session: KioskSessionResponse): number | null {
  if (typeof session?.session_token !== 'string' || session.session_token.length === 0) return null;
  if (!session.worker || !Array.isArray(session.worker.allowed_work_categories)) return null;
  const issued = Date.parse(session.server_now);
  const expires = Date.parse(session.expires_at);
  const fromServer = expires - issued;
  if (Number.isFinite(fromServer) && fromServer > 0) return fromServer;
  const fromTtl = Number(session.ttl_seconds) * 1000;
  return Number.isFinite(fromTtl) && fromTtl > 0 ? fromTtl : null;
}

// Monotonic, so a wall-clock change on the tablet cannot extend a session.
function monotonicNowMs(): number {
  return performance.now();
}

function readStoredDeviceToken(): string | null {
  try {
    const value = window.localStorage.getItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY);
    return value && value.trim().length > 0 ? value.trim() : null;
  } catch {
    return null;
  }
}

function writeStoredDeviceToken(token: string | null): void {
  try {
    if (token) {
      window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, token);
    } else {
      window.localStorage.removeItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY);
    }
  } catch {
    // Ignore storage failures on locked-down kiosk browsers.
  }
}

function formatKioskTime(iso: string, timeZone: string): string {
  try {
    return new Intl.DateTimeFormat('en-US', {
      timeZone,
      hour: 'numeric',
      minute: '2-digit',
      hour12: true,
    }).format(new Date(iso));
  } catch {
    return iso;
  }
}

export function KioskScreen(): ReactElement {
  const [deviceToken, setDeviceToken] = useState<string | null>(() => readStoredDeviceToken());
  const [device, setDevice] = useState<KioskDeviceInfo | null>(null);
  const [booting, setBooting] = useState<boolean>(() => Boolean(readStoredDeviceToken()));
  const [pairingCode, setPairingCode] = useState('');
  const [pairingBusy, setPairingBusy] = useState(false);
  // Bumped to retry a status check that failed without rejecting the token.
  const [statusAttempt, setStatusAttempt] = useState(0);

  const [workerCode, setWorkerCode] = useState('');
  const [pin, setPin] = useState('');
  const [signInBusy, setSignInBusy] = useState(false);

  // Worker session stays strictly in component memory — never written to browser storage.
  const [session, setSession] = useState<KioskSessionResponse | null>(null);
  const [selectedCategoryId, setSelectedCategoryId] = useState<string>('');
  const [punchBusy, setPunchBusy] = useState(false);
  const [retryPending, setRetryPending] = useState(false);
  const [confirmation, setConfirmation] = useState<KioskClockActionResponse | null>(null);
  const [errorMessage, setErrorMessage] = useState<string | null>(null);

  // Bumped whenever a worker session is cleared or replaced. A response or
  // timer from an older epoch must never touch the current screen.
  const epochRef = useRef(0);
  const pendingPunchRef = useRef<PendingPunch | null>(null);
  const clearTimerRef = useRef<number | null>(null);
  const expiryTimerRef = useRef<number | null>(null);

  const cancelTimers = useCallback(() => {
    if (clearTimerRef.current !== null) {
      window.clearTimeout(clearTimerRef.current);
      clearTimerRef.current = null;
    }
    if (expiryTimerRef.current !== null) {
      window.clearTimeout(expiryTimerRef.current);
      expiryTimerRef.current = null;
    }
  }, []);

  const wipeWorkerDisplay = useCallback(() => {
    epochRef.current += 1;
    cancelTimers();
    pendingPunchRef.current = null;
    setRetryPending(false);
    setPunchBusy(false);
    setSession(null);
    setSelectedCategoryId('');
    setConfirmation(null);
    setWorkerCode('');
    setPin('');
  }, [cancelTimers]);

  const unpairDevice = useCallback((message?: string) => {
    wipeWorkerDisplay();
    writeStoredDeviceToken(null);
    setDeviceToken(null);
    setDevice(null);
    setPairingCode('');
    setErrorMessage(message ?? null);
  }, [wipeWorkerDisplay]);

  const endAndClearSession = useCallback(async (activeToken: string | null, activeSession: KioskSessionResponse | null) => {
    wipeWorkerDisplay();
    setErrorMessage(null);
    const clearedEpoch = epochRef.current;
    if (activeToken && activeSession?.session_token) {
      try {
        await kioskApi.endSession(activeToken, activeSession.session_token);
      } catch (err) {
        // Another worker may have signed in since; leave their screen alone.
        if (epochRef.current !== clearedEpoch) return;
        if (err instanceof KioskApiError && isDeviceRevokedOrExpiredCode(err.code)) {
          unpairDevice(err.message);
        }
      }
    }
  }, [unpairDevice, wipeWorkerDisplay]);

  useEffect(() => {
    if (!deviceToken) {
      setBooting(false);
      return;
    }
    let cancelled = false;
    setBooting(true);
    kioskApi.status(deviceToken)
      .then((res) => {
        if (cancelled) return;
        setDevice(res.device);
        setErrorMessage(null);
      })
      .catch((err: unknown) => {
        if (cancelled) return;
        if (err instanceof KioskApiError && isDeviceRevokedOrExpiredCode(err.code)) {
          unpairDevice(err.message);
        } else {
          setErrorMessage(err instanceof Error ? err.message : 'Unable to reach kiosk service.');
        }
      })
      .finally(() => {
        if (!cancelled) setBooting(false);
      });
    return () => { cancelled = true; };
  }, [deviceToken, statusAttempt, unpairDevice]);

  useEffect(() => () => cancelTimers(), [cancelTimers]);

  async function handlePair(event: FormEvent) {
    event.preventDefault();
    if (!pairingCode.trim()) return;
    setPairingBusy(true);
    setErrorMessage(null);
    try {
      const result = await kioskApi.pair(pairingCode.trim());
      writeStoredDeviceToken(result.device_token);
      setDeviceToken(result.device_token);
      setDevice(result.device);
      setPairingCode('');
    } catch (err) {
      setErrorMessage(err instanceof Error ? err.message : 'Pairing failed.');
    } finally {
      setPairingBusy(false);
    }
  }

  async function handleStartSession(event: FormEvent) {
    event.preventDefault();
    if (!deviceToken) return;
    const startEpoch = epochRef.current;
    const activeToken = deviceToken;
    // The server may have issued the session at any point after this, so the
    // whole round trip counts against its lifetime.
    const requestStartedAt = monotonicNowMs();
    setSignInBusy(true);
    setErrorMessage(null);
    try {
      const res = await kioskApi.startSession(activeToken, workerCode.trim(), pin);
      const closeUnseen = () => {
        if (typeof res?.session_token === 'string' && res.session_token.length > 0) {
          void kioskApi.endSession(activeToken, res.session_token).catch(() => undefined);
        }
      };
      if (epochRef.current !== startEpoch) {
        // The screen was cleared while this sign-in was in flight; close it unseen.
        closeUnseen();
        return;
      }
      const lifetimeMs = sessionLifetimeMs(res);
      const remainingMs = lifetimeMs === null ? 0 : requestStartedAt + lifetimeMs - monotonicNowMs();
      if (remainingMs <= 0) {
        // Expired or unusable on arrival: never render this worker's data.
        closeUnseen();
        wipeWorkerDisplay();
        setErrorMessage(lifetimeMs === null ? 'Unable to verify PIN.' : SESSION_EXPIRED_MESSAGE);
        return;
      }
      wipeWorkerDisplay();
      const sessionEpoch = epochRef.current;
      setSession(res);
      setSelectedCategoryId(res.worker.allowed_work_categories[0]?.id ?? '');
      expiryTimerRef.current = window.setTimeout(() => {
        if (epochRef.current !== sessionEpoch) return;
        wipeWorkerDisplay();
        setErrorMessage(SESSION_EXPIRED_MESSAGE);
      }, remainingMs);
    } catch (err) {
      if (epochRef.current !== startEpoch) return;
      setPin('');
      if (err instanceof KioskApiError && isDeviceRevokedOrExpiredCode(err.code)) {
        unpairDevice(err.message);
      } else {
        setErrorMessage(err instanceof Error ? err.message : 'Unable to verify PIN.');
      }
    } finally {
      setSignInBusy(false);
    }
  }

  async function handleClockAction(action: 'clock_in' | 'clock_out') {
    if (!deviceToken || !session) return;
    const epoch = epochRef.current;
    const activeToken = deviceToken;
    const activeSession = session;

    let pending = pendingPunchRef.current;
    if (!pending || pending.epoch !== epoch || pending.action !== action) {
      pending = {
        epoch,
        action,
        actionKey: generateKioskActionKey(action === 'clock_in' ? 'kiosk-in' : 'kiosk-out'),
        workCategoryId: selectedCategoryId || null,
        assignmentVersion: activeSession.worker.assignment_version,
        shiftId: activeSession.worker.active_shift?.id ?? null,
      };
      pendingPunchRef.current = pending;
    }
    const submitted = pending;

    setPunchBusy(true);
    setErrorMessage(null);
    try {
      const result = submitted.action === 'clock_in'
        ? await kioskApi.clockIn(activeToken, activeSession.session_token, {
            actionKey: submitted.actionKey,
            workCategoryId: submitted.workCategoryId,
            assignmentVersion: submitted.assignmentVersion,
          })
        : await kioskApi.clockOut(activeToken, activeSession.session_token, {
            actionKey: submitted.actionKey,
            shiftId: submitted.shiftId,
          });
      if (epochRef.current !== epoch) return;

      pendingPunchRef.current = null;
      setRetryPending(false);
      setConfirmation(result);
      if (clearTimerRef.current !== null) window.clearTimeout(clearTimerRef.current);
      clearTimerRef.current = window.setTimeout(() => {
        if (epochRef.current !== epoch) return;
        void endAndClearSession(activeToken, activeSession);
      }, AUTO_CLEAR_AFTER_PUNCH_MS);
    } catch (err) {
      if (epochRef.current !== epoch) return;
      if (err instanceof KioskApiError) {
        if (isDeviceRevokedOrExpiredCode(err.code)) {
          unpairDevice(err.message);
          return;
        }
        if (isSessionInvalidCode(err.code)) {
          wipeWorkerDisplay();
          setErrorMessage(err.message);
          return;
        }
        // The server answered with a final refusal; a new attempt gets a new key.
        if (err.status < 500) {
          pendingPunchRef.current = null;
          setRetryPending(false);
        } else {
          setRetryPending(true);
        }
        setErrorMessage(err.message);
      } else {
        setRetryPending(true);
        setErrorMessage(err instanceof Error ? err.message : 'Unable to record punch. Try again.');
      }
    } finally {
      if (epochRef.current === epoch) setPunchBusy(false);
    }
  }

  if (booting) {
    return (
      <main className="mx-auto flex min-h-screen max-w-lg flex-col justify-center p-6">
        <p role="status" className="text-center text-base">Checking kiosk pairing…</p>
      </main>
    );
  }

  // A stored pairing whose status check failed without being rejected: retry
  // it rather than asking for a new pairing code.
  if (deviceToken && !device) {
    return (
      <main className="mx-auto flex min-h-screen max-w-lg flex-col justify-center p-6">
        <section className="rounded-xl border border-slate-200 bg-white p-6 shadow-sm">
          <p className="text-xs font-semibold uppercase tracking-wide text-slate-500">Shared Site Kiosk</p>
          <h1 className="mt-1 text-2xl font-bold text-slate-900">Kiosk can&apos;t connect</h1>
          <p className="mt-2 text-sm text-slate-600">
            This kiosk is still paired. Check the connection and try again.
          </p>
          {errorMessage && (
            <div role="alert" className="mt-4 rounded-lg border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-800">
              {errorMessage}
            </div>
          )}
          <button
            type="button"
            onClick={() => setStatusAttempt((attempt) => attempt + 1)}
            className="mt-5 w-full rounded-lg bg-slate-900 px-4 py-3 text-base font-semibold text-white"
          >
            Try again
          </button>
        </section>
      </main>
    );
  }

  // 1. Unpaired tablet screen
  if (!deviceToken || !device) {
    return (
      <main className="mx-auto flex min-h-screen max-w-lg flex-col justify-center p-6">
        <section className="rounded-xl border border-slate-200 bg-white p-6 shadow-sm">
          <p className="text-xs font-semibold uppercase tracking-wide text-slate-500">Shared Site Kiosk</p>
          <h1 className="mt-1 text-2xl font-bold text-slate-900">Pair this kiosk</h1>
          <p className="mt-2 text-sm text-slate-600">
            Enter the one-time pairing code created by a site manager in Payroll.
          </p>

          {errorMessage && (
            <div role="alert" className="mt-4 rounded-lg border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-800">
              {errorMessage}
            </div>
          )}

          <form onSubmit={(e) => { void handlePair(e); }} className="mt-5 space-y-4">
            <div>
              <label htmlFor="kiosk-pairing-code" className="block text-sm font-medium text-slate-700">
                Pairing code
              </label>
              <input
                id="kiosk-pairing-code"
                type="text"
                autoComplete="off"
                spellCheck={false}
                placeholder="K7M9P-2Q4WX"
                value={pairingCode}
                onChange={(e) => setPairingCode(e.target.value)}
                className="mt-1 w-full rounded-lg border border-slate-300 px-3 py-2.5 font-mono text-lg uppercase tracking-widest"
              />
            </div>
            <button
              type="submit"
              disabled={pairingBusy || !pairingCode.trim()}
              className="w-full rounded-lg bg-slate-900 px-4 py-3 text-base font-semibold text-white disabled:opacity-50"
            >
              {pairingBusy ? 'Pairing…' : 'Pair kiosk'}
            </button>
          </form>
        </section>
      </main>
    );
  }

  // 2. Active private worker session (shows ONLY this worker's own session)
  if (session) {
    const canClockIn = session.worker.status === 'clocked_out';
    const canClockOut = session.worker.status === 'working';
    const onBreak = session.worker.status === 'on_break';

    return (
      <main className="mx-auto flex min-h-screen max-w-lg flex-col justify-center p-6">
        <section className="rounded-xl border border-slate-200 bg-white p-6 shadow-sm">
          <div className="flex items-start justify-between gap-4 border-b border-slate-100 pb-4">
            <div>
              <p className="text-xs font-semibold uppercase tracking-wide text-slate-500">
                {device.company_name} · {device.site_name}
              </p>
              <h1 className="mt-1 text-2xl font-bold text-slate-900">
                {session.worker.display_name}
              </h1>
            </div>
            <button
              type="button"
              onClick={() => { void endAndClearSession(deviceToken, session); }}
              className="rounded-lg border border-slate-300 px-3 py-1.5 text-sm font-medium text-slate-700"
            >
              Clear screen
            </button>
          </div>

          {errorMessage && (
            <div role="alert" className="mt-4 rounded-lg border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-800">
              {errorMessage}
            </div>
          )}

          {confirmation ? (
            <div role="status" className="mt-5 space-y-4 rounded-lg border border-emerald-200 bg-emerald-50 p-4">
              <p className="text-lg font-semibold text-emerald-900">
                {confirmation.action === 'clock_in' ? 'Clocked in' : 'Clocked out'} at{' '}
                {formatKioskTime(confirmation.punch.occurred_at, confirmation.timezone)}
              </p>
              <p className="text-sm text-emerald-800">
                Site: {confirmation.site.name}. This screen will clear automatically for the next worker.
              </p>
              <button
                type="button"
                onClick={() => { void endAndClearSession(deviceToken, session); }}
                className="w-full rounded-lg bg-emerald-700 px-4 py-3 text-base font-semibold text-white"
              >
                Done — Clear screen
              </button>
            </div>
          ) : (
            <div className="mt-5 space-y-5">
              <div className="rounded-lg bg-slate-50 p-4">
                <p className="text-xs font-medium uppercase tracking-wide text-slate-500">Current status</p>
                <p className="mt-1 text-lg font-semibold text-slate-900">
                  {canClockIn ? 'Clocked out' : onBreak ? 'On break' : 'Clocked in'}
                </p>
                {session.worker.active_shift && (
                  <p className="mt-1 text-sm text-slate-600">
                    Shift started at {formatKioskTime(session.worker.active_shift.clocked_in_at, session.worker.active_shift.timezone)}
                  </p>
                )}
              </div>

              {canClockIn && session.worker.allowed_work_categories.length > 0 && (
                <div>
                  <label htmlFor="kiosk-work-category" className="block text-sm font-medium text-slate-700">
                    Work category
                  </label>
                  <select
                    id="kiosk-work-category"
                    value={selectedCategoryId}
                    disabled={punchBusy || retryPending}
                    onChange={(e) => setSelectedCategoryId(e.target.value)}
                    className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-3 py-2.5 text-base"
                  >
                    <option value="">No category selected</option>
                    {session.worker.allowed_work_categories.map((cat) => (
                      <option key={cat.id} value={cat.id}>
                        {cat.name}
                      </option>
                    ))}
                  </select>
                  {retryPending && (
                    <p className="mt-1 text-xs text-slate-600">
                      Trying again sends the same clock-in you already submitted.
                    </p>
                  )}
                </div>
              )}

              {onBreak && (
                <p role="status" className="rounded-lg border border-amber-200 bg-amber-50 px-3 py-2 text-sm text-amber-900">
                  Your shift is currently on break. End your break before clocking out.
                </p>
              )}

              <div className="flex flex-col gap-3">
                {canClockIn && (
                  <button
                    type="button"
                    disabled={punchBusy}
                    onClick={() => { void handleClockAction('clock_in'); }}
                    className="w-full rounded-lg bg-emerald-700 px-4 py-4 text-lg font-semibold text-white disabled:opacity-50"
                  >
                    {punchBusy ? 'Saving clock-in…' : 'Clock in'}
                  </button>
                )}
                {canClockOut && (
                  <button
                    type="button"
                    disabled={punchBusy}
                    onClick={() => { void handleClockAction('clock_out'); }}
                    className="w-full rounded-lg bg-slate-900 px-4 py-4 text-lg font-semibold text-white disabled:opacity-50"
                  >
                    {punchBusy ? 'Saving clock-out…' : 'Clock out'}
                  </button>
                )}
                <button
                  type="button"
                  onClick={() => { void endAndClearSession(deviceToken, session); }}
                  className="w-full rounded-lg border border-slate-300 px-4 py-2.5 text-sm font-medium text-slate-700"
                >
                  Cancel
                </button>
              </div>
            </div>
          )}
        </section>
      </main>
    );
  }

  // 3. Paired idle screen — NO worker names, NO worker list, NO other worker data.
  return (
    <main className="mx-auto flex min-h-screen max-w-lg flex-col justify-center p-6">
      <section className="rounded-xl border border-slate-200 bg-white p-6 shadow-sm">
        <div className="border-b border-slate-100 pb-4">
          <p className="text-xs font-semibold uppercase tracking-wide text-slate-500">
            {device.company_name} · {device.site_name}
          </p>
          <h1 className="mt-1 text-2xl font-bold text-slate-900">{device.name}</h1>
          <p className="mt-1 text-sm text-slate-600">
            Enter your worker code and PIN to clock in or out.
          </p>
        </div>

        {errorMessage && (
          <div role="alert" className="mt-4 rounded-lg border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-800">
            {errorMessage}
          </div>
        )}

        <form onSubmit={(e) => { void handleStartSession(e); }} className="mt-5 space-y-4">
          <div>
            <label htmlFor="kiosk-worker-code" className="block text-sm font-medium text-slate-700">
              Worker code
            </label>
            <input
              id="kiosk-worker-code"
              type="text"
              autoComplete="off"
              spellCheck={false}
              value={workerCode}
              onChange={(e) => setWorkerCode(e.target.value)}
              placeholder="e.g. W101"
              className="mt-1 w-full rounded-lg border border-slate-300 px-3 py-2.5 font-mono text-lg uppercase"
            />
          </div>

          <div>
            <label htmlFor="kiosk-pin" className="block text-sm font-medium text-slate-700">
              PIN
            </label>
            <input
              id="kiosk-pin"
              type="password"
              inputMode="numeric"
              autoComplete="off"
              maxLength={8}
              value={pin}
              onChange={(e) => setPin(e.target.value.replace(/\D/g, '').slice(0, 8))}
              placeholder="4–8 digits"
              className="mt-1 w-full rounded-lg border border-slate-300 px-3 py-2.5 font-mono text-lg tracking-widest"
            />
          </div>

          <button
            type="submit"
            disabled={signInBusy || !workerCode.trim() || pin.length < 4}
            className="w-full rounded-lg bg-slate-900 px-4 py-3 text-base font-semibold text-white disabled:opacity-50"
          >
            {signInBusy ? 'Checking PIN…' : 'Continue'}
          </button>
        </form>
      </section>
    </main>
  );
}
