import { useEffect, useRef, type ReactElement, type ReactNode } from 'react';
import type { KioskIdentification } from '../kiosk-api';
import { formatClock, formatLongDate, formatMonthDay, secondsWords, t } from './i18n';
import { Icon } from './icons';
import { Keypad } from './Keypad';
import { Panel } from './Panel';
import { PinDots, type PinDotsMode } from './PinDots';
import { entryReady, PARTIAL_CLEAR_MS, pinMax, pinNeeded, type IdleMessage, type KioskState } from './state';
import { useTapGuardHandle } from './tapGuard';

const DAY_MS = 86_400_000;
/** Renewal notices: a quiet line from 7 days out, an amber panel under 2 days [J]. */
export const RENEW_SOON_DAYS = 7;
export const RENEW_URGENT_DAYS = 2;

type IdleLike = Extract<KioskState, { kind: 'idle' } | { kind: 'checking' }>;

function formatIsoTime(iso: string | null, timeZone: string): string {
  if (!iso) return '';
  const ms = Date.parse(iso);
  return Number.isFinite(ms) ? formatClock(ms, timeZone) : '';
}

/** The idle message panel (4.3, 4.4, 4.14, 4.15). Every word comes from strings.en.ts. */
export function IdleMessagePanel({
  message,
  timeZone,
  codeMode = false,
}: {
  message: IdleMessage;
  timeZone: string;
  codeMode?: boolean;
}): ReactElement | null {
  switch (message.kind) {
    case 'wrong': {
      // The same words for every cause; they never name the part that was wrong (4.3).
      if (codeMode) return <Panel tone="err" title={t('error.wrongCodePin.t')} body={t('error.wrongCodePin.b')} />;
      const warn = message.nextWaitSeconds !== null
        ? ` ${t('error.nextWaits', { secs: secondsWords(message.nextWaitSeconds) })}`
        : '';
      return <Panel tone="err" title={t('error.wrongPin.t')} body={`${t('error.wrongPin.b')}${warn}`} />;
    }
    case 'signInOffline':
      return <Panel tone="err" icon="wifiOff" title={t('error.signInOffline.t')} body={t('error.signInOffline.b')} />;
    case 'signInAgain':
      return <Panel tone="err" title={t('error.signInAgain.t')} body={t('error.signInAgain.b')} />;
    case 'noAccess':
      return <Panel tone="err" title={t('error.noAccess.t')} body={t('error.noAccess.b')} />;
    case 'modeChanged':
      return <Panel tone="info" role="status" title={t('error.modeChanged.t')} body={t('error.modeChanged.b')} />;
    case 'codeLocked': {
      const timeLabel = formatIsoTime(message.until, timeZone);
      return (
        <Panel
          tone="brk"
          icon="lock"
          title={t('lock.codeTitle', { code: message.code })}
          body={timeLabel ? t('lock.codeBody', { time: timeLabel }) : t('lock.codeBodyNoTime')}
        />
      );
    }
    case 'done':
      return <Panel tone="neutral" role="status" size="big" title={t('exit.done.t')} body={t(message.still)} />;
    case 'privacy':
      return <Panel tone="info" role="status" size="big" title={t('exit.privacy.t')} body={t('exit.privacy.b', { still: t(message.still) })} />;
    case 'notMe':
      return <Panel tone="info" role="status" size="big" title={t('exit.notMe.t')} />;
    case 'partialCleared':
      return <Panel tone="info" role="status" title={t('exit.partialCleared.t')} body={t('exit.partialCleared.b', { secs: secondsWords(PARTIAL_CLEAR_MS / 1000) })} />;
    case 'breakNotEnded':
      return <Panel tone="brk" role="status" icon="alert" size="big" title={t('exit.breakNotEnded.t')} body={t('exit.breakNotEnded.b')} />;
    case 'closedMidCount':
      return (
        <Panel
          tone="err"
          role="status"
          size="big"
          title={t(`notSaved.${message.action}`)}
          body={t(message.slept ? 'exit.slept.b' : 'exit.closedMidCount.b')}
        />
      );
    case 'unconfirmed':
      return <Panel tone="err" role="status" size="big" title={t(`unconf.${message.action}`)} body={t('exit.unconfirmed.b')} />;
    case 'keepTrying':
      return <Panel tone="info" role="status" icon="refresh" size="big" title={t(`unconf.${message.action}`)} body={t('exit.keepTrying.b')} />;
    case 'savedLate':
      return (
        <Panel
          tone="ok"
          role="status"
          size="big"
          title={t('exit.savedLate.t', { action: t(`act.${message.action}`) })}
          body={t('exit.savedLate.b')}
        />
      );
    case 'undoAfterSleep':
      // Existing words: what the success screen would have said, now that it has closed (final review, item 1).
      if (message.outcome === 'undone') {
        return <Panel tone="info" role="status" size="big" title={t('notice.undone.t', { action: t(`act.${message.action}`) })} />;
      }
      return <Panel tone="err" role="status" size="big" title={t(message.outcome === 'unknown' ? 'success.undoUnknown' : 'success.undoExpired')} />;
    default:
      return null;
  }
}

/**
 * Idle, which is also the attract screen (4.2): the server's clock, the prompt,
 * the dots and every message in the information column; the keypad, Continue
 * and the help line at the bottom of their own column on every layout. A
 * message never moves or resizes a key or Continue (4.2 "Messages never move
 * the keypad"; UI-07).
 */
export function IdleScreen({
  state,
  identification,
  shake,
  now,
  serverNow,
  timeZone,
  renewBy,
  banner,
  focusSeq,
  onDigit,
  onDelete,
  onErase,
  onContinue,
  onChangeCode,
  dialogOpen = false,
}: {
  state: IdleLike;
  identification: KioskIdentification;
  shake: number;
  /** Monotonic now, for the wait countdown. */
  now: number;
  /** The server's current time in ms, or null before the first status. */
  serverNow: number | null;
  timeZone: string;
  renewBy: string | null;
  /** W2's still-sending, saved and couldn't-save banners. They give way to worker messages. */
  banner?: ReactNode;
  focusSeq: number;
  onDigit: (digit: string) => void;
  onDelete: () => void;
  onErase: () => void;
  onContinue: () => void;
  onChangeCode: () => void;
  dialogOpen?: boolean;
}): ReactElement {
  const headingRef = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    headingRef.current?.focus({ preventScroll: true });
  }, [focusSeq]);
  // Enter means Continue, so it waits for the forward lock like a tap (4.22 §6).
  const guard = useTapGuardHandle();

  const { entry } = state;
  const busy = state.kind === 'checking';
  const slow = state.kind === 'checking' && state.slow;
  const waitLeftMs = state.kind === 'idle' && state.wait !== null ? Math.max(0, state.wait - now) : 0;
  const waiting = waitLeftMs > 0;
  const message = state.kind === 'idle' ? state.message : null;
  const codeMode = identification.mode !== 'pin_only';
  const isCode = entry.step === 'code';
  const ready = entryReady(entry, identification);
  const value = isCode ? entry.code : entry.digits;
  const waitWords = secondsWords(waitLeftMs / 1000);

  // Wrap the ticking countdown in aria-live="off" inside the role="status"
  // panel so screen readers announce the wait once without chattering every second (10).
  let messagePanel: ReactNode = null;
  if (waiting) {
    messagePanel = (
      <Panel
        tone="brk"
        role="status"
        ariaLive="polite"
        icon="pause"
        title={<span aria-live="off">{t('lock.waitTitle', { time: waitWords })}</span>}
        body={t('lock.waitBody')}
      />
    );
  } else if (slow) {
    messagePanel = <Panel tone="info" role="status" title={t('idle.slow')} />;
  } else if (message) {
    messagePanel = <IdleMessagePanel message={message} timeZone={timeZone} codeMode={codeMode} />;
  }
  const hasMsg = messagePanel !== null;

  // Both renewal notices are for managers, so they hide while any worker message shows (4.2, R2-NSF4).
  let renew: ReactNode = null;
  if (!hasMsg && renewBy && serverNow !== null) {
    const renewMs = Date.parse(renewBy);
    const daysLeft = (renewMs - serverNow) / DAY_MS;
    if (Number.isFinite(daysLeft) && daysLeft < RENEW_URGENT_DAYS) {
      renew = (
        <div className="k-msg" data-kiosk-renew="urgent">
          <Panel
            tone="brk"
            role="status"
            icon="alert"
            title={t('idle.renewUrgent.t', { date: formatMonthDay(renewMs, timeZone) })}
            body={t('idle.renewUrgent.b')}
          />
        </div>
      );
    } else if (Number.isFinite(daysLeft) && daysLeft < RENEW_SOON_DAYS && !banner) {
      renew = (
        <p className="k-renew-soon" data-kiosk-renew="soon">{t('idle.renewSoon', { date: formatMonthDay(renewMs, timeZone) })}</p>
      );
    }
  }

  // PIN only shows a fixed row of dots when every PIN is the same length; otherwise the
  // server's range (the company minimum, or 4 while AIRE PINs wait, up to 8).
  const pinLow = pinNeeded(identification);
  const pinHigh = pinMax(identification);
  const dotsMode: PinDotsMode = isCode
    ? { kind: 'code' }
    : identification.mode === 'pin_only' && pinLow === pinHigh
      ? { kind: 'pin', length: identification.pin_length }
      : { kind: 'pinRange', min: pinLow, max: pinHigh };

  let continueLabel: ReactNode = <><span>{t('idle.continue')}</span><Icon name="right" /></>;
  if (busy) continueLabel = <><span className="k-spin" aria-hidden="true" /><span>{t('idle.checking')}</span></>;
  else if (waiting) continueLabel = <><Icon name="pause" /><span>{t('lock.waitBtn', { time: waitWords })}</span></>;

  const showSub = isCode || !codeMode;
  const bodyClass = `k-body k-idle${hasMsg ? ' k-has-msg' : ''}${renew || banner ? ' k-has-renew' : ''}`;

  return (
    <main className={bodyClass} data-kiosk-screen="idle">
      <section className="k-info k-idle-top" data-kiosk-zone="info">
        <div className="k-clock">{serverNow !== null ? formatClock(serverNow, timeZone) : ''}</div>
        <div className="k-date">{serverNow !== null ? formatLongDate(serverNow, timeZone) : ''}</div>
        <h1 ref={headingRef} tabIndex={-1} className="k-prompt">
          {isCode ? t('idle.promptCode') : t('idle.promptPin')}
        </h1>
        {showSub ? (
          ready && !hasMsg
            ? <p className="k-prompt-sub k-go">{t('idle.nowContinue')}</p>
            : <p className="k-prompt-sub">{t('idle.promptSub')}</p>
        ) : null}
        {!isCode && codeMode ? (
          <div className="k-chip-code">
            <span>{t('idle.codeChip', { code: entry.code })}</span>
            <button type="button" className="k-btn k-btn-line k-btn-small" disabled={busy} onClick={onChangeCode}>
              {t('idle.changeCode')}
            </button>
          </div>
        ) : null}
        <PinDots mode={dotsMode} value={value} ready={ready} shake={shake} />
        {messagePanel ? <div className="k-msg" data-kiosk-message="">{messagePanel}</div> : null}
        {renew}
        {!hasMsg && banner ? <div className="k-msg">{banner}</div> : null}
      </section>
      <section className="k-act-idle" aria-label={t('keypad.label')} data-kiosk-zone="keypad">
        <Keypad
          disabled={busy || waiting || dialogOpen}
          onDigit={onDigit}
          onDelete={onDelete}
          onErase={onErase}
          onEnter={() => { if (!guard.isLocked()) onContinue(); }}
          bounceReset={entry.step}
        />
        <button
          type="button"
          className="k-btn k-btn-ink k-continue"
          data-lock="fwd"
          data-kiosk-continue=""
          disabled={!ready || busy || waiting}
          onClick={onContinue}
        >
          {continueLabel}
        </button>
        <p className="k-help">{t('idle.forgot')}</p>
      </section>
    </main>
  );
}
