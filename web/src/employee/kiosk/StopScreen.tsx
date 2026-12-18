import { useEffect, useRef, type ReactElement } from 'react';
import { formatClock, formatLongDate, secondsWords, t } from './i18n';
import { Icon } from './icons';
import { Panel } from './Panel';
import type { ActionKind, StopReason } from './state';
import type { StringKey } from './strings.en';

/** The setup button sits inside For managers only where setting up again can help (4.16). */
function stopOffersSetup(reason: StopReason): boolean {
  return reason === 'expired' || reason === 'revoked' || reason === 'siteClosed';
}

function reasonKeys(reason: StopReason, requiresManager: boolean, managerLock: boolean): { reason: StringKey; mgr: StringKey } {
  if (reason === 'paused' && managerLock) return { reason: 'stop.managerLock.reason', mgr: 'stop.managerLock.mgr' };
  if (reason === 'paused') {
    return requiresManager
      ? { reason: 'stop.pausedHold.reason', mgr: 'stop.pausedHold.mgr' }
      : { reason: 'stop.paused.reason', mgr: 'stop.paused.mgr' };
  }
  return { reason: `stop.${reason}.reason`, mgr: `stop.${reason}.mgr` };
}

/**
 * Every state where the time clock can't take punches: offline, paused, setup
 * ended, turned off, switched off, site closed (4.16, revision 5 copy). The
 * clock and the worker's instruction come first; manager steps sit behind
 * For managers. The pairing form is never shown to workers here.
 */
export function StopScreen({
  reason,
  requiresManager,
  managerLock = false,
  until,
  interrupted,
  phoneClockAllowed,
  siteName,
  serverNow,
  timeZone,
  offline,
  focusSeq,
  onSetup,
}: {
  reason: StopReason;
  requiresManager: boolean;
  /** A manager's Lock all (AP-2): "locked by a manager", never "wrong PINs". */
  managerLock?: boolean;
  /** paused_until (ISO) for a timed pause. */
  until: string | null;
  interrupted: ActionKind | null;
  phoneClockAllowed: boolean;
  siteName: string;
  /** The server's current time in ms; when offline, the last server time plus monotonic time. */
  serverNow: number | null;
  timeZone: string;
  offline?: { busy: boolean; secondsLeft: number | null; onRetry: () => void };
  focusSeq: number;
  onSetup?: () => void;
}): ReactElement {
  const headingRef = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    headingRef.current?.focus({ preventScroll: true });
  }, [focusSeq]);

  const paused = reason === 'paused';
  const keys = reasonKeys(reason, requiresManager, managerLock);
  const clock = serverNow !== null ? formatClock(serverNow, timeZone) : '';
  const untilMs = until ? Date.parse(until) : Number.NaN;
  const untilLabel = Number.isFinite(untilMs) ? formatClock(untilMs, timeZone) : '';
  const tone = paused ? 'brk' : 'err';
  const showPhone = (reason === 'offline' || paused) && phoneClockAllowed;

  return (
    <main className="k-body k-scroll" data-kiosk-screen="stop" data-stop-reason={reason} data-manager-lock={paused && managerLock ? '' : undefined}>
      <div className="k-stop">
        <div className="k-stop-clock">
          <div className="k-clock" data-kiosk-clock="">{clock}</div>
          <div className="k-date">{serverNow !== null ? formatLongDate(serverNow, timeZone) : ''}</div>
        </div>
        <div className={`k-card ${paused ? 'k-warn' : 'k-err'}`}>
          {/* Two blocks that are one column except on a sideways phone, where what to do sits left and
              why, Try again and For managers right, so opening For managers never moves what's above it. */}
          <div className="k-stop-words">
            {interrupted ? <Panel tone="err" size="big" title={t(`notSaved.${interrupted}`)} /> : null}
            <h1 ref={headingRef} tabIndex={-1} className="k-title">
              <span className={`k-big-icon k-tone-${tone}`}>
                <Icon name={reason === 'offline' ? 'wifiOff' : paused ? 'pause' : 'power'} />
              </span>
              {paused ? t(managerLock ? 'stop.lockedTitle' : 'stop.pausedTitle') : t('stop.workerTitle')}
            </h1>
            {paused ? <p className="k-worker-do">{t('stop.pausedLine')}</p> : null}
            <p className="k-worker-do">{clock ? t('stop.workerDo', { time: clock }) : t('stop.workerDoNoTime')}</p>
            <p className="k-reason">{t('stop.photo')}</p>
          </div>
          <div className="k-stop-act">
            <p className="k-reason">
              {paused && !managerLock && !requiresManager && !untilLabel
                ? t('stop.pausedNoTime.reason')
                : t(keys.reason, { time: untilLabel })}
            </p>
            {showPhone ? <p className="k-reason"><b>{t('stop.phoneOk')}</b></p> : null}
            {reason === 'offline' && offline ? (
              <>
                <button type="button" className="k-btn k-btn-ink" disabled={offline.busy} onClick={offline.onRetry}>
                  {offline.busy
                    ? <><span className="k-spin" aria-hidden="true" /> {t('offline.checking')}</>
                    : <><Icon name="refresh" /> {t('offline.retry')}</>}
                </button>
                <p className="k-muted" role="status">
                  {!offline.busy && offline.secondsLeft !== null ? t('offline.auto', { secs: secondsWords(offline.secondsLeft) }) : ''}
                </p>
              </>
            ) : null}
            <details>
              <summary><Icon name="lock" /> {t('stop.forManagers')}</summary>
              <div className="k-d-body">
                <p>{t(keys.mgr, { site: siteName })}</p>
                {stopOffersSetup(reason) && onSetup ? (
                  <button type="button" className="k-btn k-btn-line k-btn-small" onClick={onSetup}>
                    <Icon name="tablet" /> {t('stop.setupAgain')}
                  </button>
                ) : null}
              </div>
            </details>
          </div>
        </div>
      </div>
    </main>
  );
}
