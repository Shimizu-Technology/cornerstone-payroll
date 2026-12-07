import { useState, type FormEvent, type ReactElement } from 'react';
import {
  KIOSK_DEVICE_TOKEN_STORAGE_KEY,
  kioskApi,
  KioskApiError,
  type KioskClockActionResponse,
} from './kiosk-api';
import { Frame } from './kiosk/Frame';
import { formatClock, t } from './kiosk/i18n';
import { IdleScreen } from './kiosk/IdleScreen';
import { StopScreen } from './kiosk/StopScreen';
import type { KioskState, WorkerNotice } from './kiosk/state';
import { useMonotonicTick } from './kiosk/timers';
import { useKioskController, type KioskController } from './kiosk/useKioskController';
import './kiosk/tokens.css';

// The device token is the only value this tablet keeps in browser storage.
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

export function KioskScreen(): ReactElement {
  const controller = useKioskController({ readToken: readStoredDeviceToken, persistToken: writeStoredDeviceToken });
  const { model } = controller;
  const { state, config } = model;
  const ticking = state.kind === 'idle' || state.kind === 'checking' || state.kind === 'stop';
  const fast = (state.kind === 'idle' && state.wait !== null) || state.kind === 'stop';
  const now = useMonotonicTick(fast ? 250 : 1_000, ticking);
  const device = config.device;
  // Before any server time is known (a first boot that failed), the stop
  // screen's clock falls back to the tablet's time for display only.
  const serverNow = controller.serverNow() ?? (state.kind === 'stop' ? Date.now() : null);

  switch (state.kind) {
    case 'booting':
      return (
        <Frame variant={device ? 'company' : 'generic'} companyName={device?.company_name} siteName={device?.site_name}>
          <main className="k-body" data-kiosk-screen="booting">
            <div className="k-center">
              <span className="k-spin" aria-hidden="true" />
              <h1 tabIndex={-1} role="status">{t('boot.text')}</h1>
            </div>
          </main>
        </Frame>
      );

    case 'setup':
    case 'setupReady':
      return <LegacyPairingScreen onPaired={controller.paired} />;

    case 'stop':
      return (
        <Frame variant={device ? 'company' : 'generic'} companyName={device?.company_name} siteName={device?.site_name}>
          <StopScreen
            reason={state.reason}
            requiresManager={state.requiresManager}
            until={state.until}
            interrupted={state.interrupted}
            phoneClockAllowed={config.phoneClockAllowed}
            siteName={device?.site_name ?? ''}
            serverNow={serverNow}
            timeZone={config.timezone}
            offline={state.reason === 'offline'
              ? {
                busy: state.busy,
                secondsLeft: state.nextRetryAt !== null ? Math.max(0, (state.nextRetryAt - now) / 1000) : null,
                onRetry: controller.retryOffline,
              }
              : undefined}
            focusSeq={model.screenSeq}
            onSetup={controller.openSetup}
          />
        </Frame>
      );

    case 'idle':
    case 'checking':
      return (
        <Frame variant="company" companyName={device?.company_name} siteName={device?.site_name}>
          <IdleScreen
            state={state}
            identification={config.identification}
            shake={model.shake}
            now={now}
            serverNow={serverNow}
            timeZone={config.timezone}
            renewBy={config.renewBy}
            focusSeq={model.screenSeq}
            onDigit={controller.digit}
            onDelete={controller.deleteDigit}
            onErase={controller.erase}
            onContinue={controller.continueEntry}
            onChangeCode={controller.changeCode}
          />
        </Frame>
      );

    case 'worker':
    case 'success':
      return <LegacyWorkerScreen key={state.session?.token ?? 'none'} state={state} controller={controller} />;

    default:
      // countdown, saving, saveFailed and unconfirmed arrive with W2.
      return <LegacyWorkerScreen key="none" state={state} controller={controller} />;
  }
}

// ---------------------------------------------------------------------------
// Bridges until W1b (setup) and W2 (worker screen, countdown, delivery) replace
// them. They keep today's pairing and clock-in/out working on the new reducer
// and controller; error text comes from strings.en.ts, never from the server.
// ---------------------------------------------------------------------------

function LegacyPairingScreen({ onPaired }: { onPaired: (token: string) => void }): ReactElement {
  const [pairingCode, setPairingCode] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<{ title: string; body: string } | null>(null);

  async function handlePair(event: FormEvent) {
    event.preventDefault();
    if (!pairingCode.trim()) return;
    setBusy(true);
    setError(null);
    try {
      const result = await kioskApi.pair(pairingCode.trim());
      setPairingCode('');
      onPaired(result.device_token);
    } catch (err) {
      setError(err instanceof KioskApiError && err.code === 'pairing_code_expired'
        ? { title: t('setup.codeExpired.t'), body: t('setup.codeExpired.b') }
        : { title: t('setup.codeInvalid.t'), body: t('setup.codeInvalid.b') });
    } finally {
      setBusy(false);
    }
  }

  return (
    <main className="mx-auto flex min-h-screen max-w-lg flex-col justify-center p-6">
      <section className="rounded-xl border border-slate-200 bg-white p-6 shadow-sm">
        <p className="text-xs font-semibold uppercase tracking-wide text-slate-500">{t('hdr.timeClock')}</p>
        <h1 className="mt-1 text-2xl font-bold text-slate-900">Pair this kiosk</h1>
        <p className="mt-2 text-sm text-slate-600">{t('setup.step3')}</p>

        {error && (
          <div role="alert" className="mt-4 rounded-lg border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-800">
            <b>{error.title}</b> {error.body}
          </div>
        )}

        <form onSubmit={(e) => { void handlePair(e); }} className="mt-5 space-y-4">
          <div>
            <label htmlFor="kiosk-pairing-code" className="block text-sm font-medium text-slate-700">
              {t('setup.codeLabel')}
            </label>
            <input
              id="kiosk-pairing-code"
              type="text"
              autoComplete="off"
              spellCheck={false}
              value={pairingCode}
              onChange={(e) => setPairingCode(e.target.value)}
              className="mt-1 w-full rounded-lg border border-slate-300 px-3 py-2.5 font-mono text-lg uppercase tracking-widest"
            />
          </div>
          <button
            type="submit"
            disabled={busy || !pairingCode.trim()}
            className="w-full rounded-lg bg-slate-900 px-4 py-3 text-base font-semibold text-white disabled:opacity-50"
          >
            {busy ? 'Pairing…' : 'Pair kiosk'}
          </button>
        </form>
      </section>
    </main>
  );
}

function noticeText(notice: WorkerNotice): string {
  const title = t(notice.titleKey, notice.titleParams);
  return notice.bodyKey ? `${title} ${t(notice.bodyKey, notice.bodyParams)}` : title;
}

function LegacyWorkerScreen({ state, controller }: { state: KioskState; controller: KioskController }): ReactElement {
  const device = controller.model.config.device;
  const session = state.kind === 'worker' || state.kind === 'success' ? state.session : null;
  const [selectedCategoryId, setSelectedCategoryId] = useState<string>(
    () => session?.data.worker.allowed_work_categories[0]?.id ?? '',
  );
  if (!session) {
    return <main className="k-body" data-kiosk-screen="pending" />;
  }
  const worker = session.data.worker;
  const busy = state.kind === 'worker' && state.busy;
  const retryPending = state.kind === 'worker' && state.retryPending;
  const notice = state.kind === 'worker' ? state.notice : null;
  const confirmation = state.kind === 'success' ? state.result as KioskClockActionResponse : null;
  const canClockIn = worker.status === 'clocked_out';
  const canClockOut = worker.status === 'working';
  const onBreak = worker.status === 'on_break';

  return (
    <main className="mx-auto flex min-h-screen max-w-lg flex-col justify-center p-6">
      <section className="rounded-xl border border-slate-200 bg-white p-6 shadow-sm">
        <div className="flex items-start justify-between gap-4 border-b border-slate-100 pb-4">
          <div>
            <p className="text-xs font-semibold uppercase tracking-wide text-slate-500">
              {device?.company_name} · {device?.site_name}
            </p>
            <h1 className="mt-1 text-2xl font-bold text-slate-900">{worker.display_name}</h1>
          </div>
          <button
            type="button"
            onClick={controller.notMe}
            className="rounded-lg border border-slate-300 px-3 py-1.5 text-sm font-medium text-slate-700"
          >
            Clear screen
          </button>
        </div>

        {notice && (
          <div role="alert" className="mt-4 rounded-lg border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-800">
            {noticeText(notice)}
          </div>
        )}

        {confirmation ? (
          <div role="status" className="mt-5 space-y-4 rounded-lg border border-emerald-200 bg-emerald-50 p-4">
            <p className="text-lg font-semibold text-emerald-900">
              {confirmation.action === 'clock_in' ? 'Clocked in' : 'Clocked out'} at{' '}
              {formatClock(Date.parse(confirmation.punch.occurred_at), confirmation.timezone)}
            </p>
            <p className="text-sm text-emerald-800">
              Site: {confirmation.site.name}. This screen will clear automatically for the next worker.
            </p>
            <button
              type="button"
              onClick={controller.done}
              className="w-full rounded-lg bg-emerald-700 px-4 py-3 text-base font-semibold text-white"
            >
              Done — Clear screen
            </button>
          </div>
        ) : (
          <div className="mt-5 space-y-5">
            <div className="rounded-lg bg-slate-50 p-4">
              <p className="text-lg font-semibold text-slate-900">
                {canClockIn ? t('status.out') : onBreak ? t(worker.active_break?.break_type === 'paid_rest' ? 'status.rest' : 'status.meal') : t('status.in')}
              </p>
              {worker.active_shift && (
                <p className="mt-1 text-sm text-slate-600">
                  Shift started at {formatClock(Date.parse(worker.active_shift.clocked_in_at), worker.active_shift.timezone)}
                </p>
              )}
            </div>

            {canClockIn && worker.allowed_work_categories.length > 0 && (
              <div>
                <label htmlFor="kiosk-work-category" className="block text-sm font-medium text-slate-700">
                  Work category
                </label>
                <select
                  id="kiosk-work-category"
                  value={selectedCategoryId}
                  disabled={busy || retryPending}
                  onChange={(e) => setSelectedCategoryId(e.target.value)}
                  className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-3 py-2.5 text-base"
                >
                  <option value="">No category selected</option>
                  {worker.allowed_work_categories.map((cat) => (
                    <option key={cat.id} value={cat.id}>{cat.name}</option>
                  ))}
                </select>
                {retryPending && (
                  <p className="mt-1 text-xs text-slate-600">
                    Trying again sends the same clock-in you already submitted.
                  </p>
                )}
              </div>
            )}

            <div className="flex flex-col gap-3">
              {canClockIn && (
                <button
                  type="button"
                  disabled={busy}
                  onClick={() => controller.punch('clock_in', { workCategoryId: selectedCategoryId || null })}
                  className="w-full rounded-lg bg-emerald-700 px-4 py-4 text-lg font-semibold text-white disabled:opacity-50"
                >
                  {busy ? t('saving.t.clock_in') : t('actions.clockIn')}
                </button>
              )}
              {canClockOut && (
                <button
                  type="button"
                  disabled={busy}
                  onClick={() => controller.punch('clock_out', { workCategoryId: null })}
                  className="w-full rounded-lg bg-slate-900 px-4 py-4 text-lg font-semibold text-white disabled:opacity-50"
                >
                  {busy ? t('saving.t.clock_out') : t('actions.clockOut')}
                </button>
              )}
              <button
                type="button"
                onClick={controller.exit}
                className="w-full rounded-lg border border-slate-300 px-4 py-2.5 text-sm font-medium text-slate-700"
              >
                {t('common.cancel')}
              </button>
            </div>
          </div>
        )}
      </section>
    </main>
  );
}
