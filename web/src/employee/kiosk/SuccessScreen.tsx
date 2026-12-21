import type { ReactElement, ReactNode } from 'react';
import { secondsWords, t } from './i18n';
import { Icon } from './icons';
import { BottomRow } from './parts';
import type { StringKey } from './strings.en';
import { useHeadingFocus, type SuccessContent } from './view';

/**
 * Success (4.12): the confirmation in the information zone, the auto-return bar in the action
 * zone, and Done (plus Undo when the action was just saved) in band B.
 */
export function SuccessScreen({
  content,
  clearsAt,
  windowMs,
  bumpUntil,
  newShift,
  canUndo = false,
  undoing = false,
  undoError = null,
  now,
  focusSeq,
  onDone,
  onNewShift,
  onUndo,
  lunchReport = null,
}: {
  content: SuccessContent;
  clearsAt: number;
  /** The auto-return window a tap restarts: the bar's full width. */
  windowMs: number;
  bumpUntil: number | null;
  newShift: boolean;
  canUndo?: boolean;
  undoing?: boolean;
  undoError?: StringKey | null;
  now: number;
  focusSeq: number;
  onDone: () => void;
  onNewShift: () => void;
  onUndo?: () => void;
  /** "Worked during lunch? Tell your manager" after an unpaid lunch (W-B): optional, never a step. */
  lunchReport?: ReactNode;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const leftMs = Math.max(0, clearsAt - now);
  const bump = bumpUntil !== null && now < bumpUntil;
  const done = (
    <button type="button" className="k-btn k-btn-ink" data-lock="fwd" data-kiosk-done="" disabled={undoing} onClick={onDone}>
      <Icon name="check" /> {t('success.done')}
    </button>
  );
  const undoButton = canUndo && onUndo ? (
    // Undo is never forward-locked so a deliberate tap works at once, while keeping the 48px landing guard
    // so an accidental double-tap on the button that just saved never immediately undoes it.
    <button type="button" className="k-btn k-btn-undo" data-kiosk-undo="" disabled={undoing} onClick={onUndo}>
      <Icon name="left" /> {undoing ? t('success.undoing') : t('success.undo')}
    </button>
  ) : null;
  return (
    <main className="k-body k-wk k-res" data-kiosk-screen="success">
      <section className="k-info k-res-info" data-kiosk-zone="info">
        <div className={`k-ok-ring k-bg-${content.tone}`} aria-hidden="true"><Icon name="check" /></div>
        <div role="status"><h1 ref={headingRef} tabIndex={-1} className="k-s-title">{content.title}</h1></div>
        {/* Visible, not screen-reader only: "was it saved?" is the question the worker came with (CU3-N1). */}
        <p className={`k-s-saved k-c-${content.tone}`}><Icon name="check" /> {t('success.saved')}</p>
        <p className="k-s-time" data-kiosk-time="">{content.time}</p>
        {content.sub ? <p className="k-s-sub">{content.sub}</p> : null}
        <p className="k-s-detail">{content.detail}</p>
        {lunchReport}
      </section>
      <section className="k-act" data-kiosk-zone="action">
        <div className={`k-bar${bump ? ' k-bump' : ''}`} aria-hidden="true">
          <i style={{ width: `${Math.min(100, (leftMs / windowMs) * 100)}%` }} />
        </div>
        <p className="k-bar-label" data-kiosk-clears="">
          {undoing
            ? t('success.undoing')
            : bump
              ? t('success.moreTime')
              : t('success.clears', { time: secondsWords(leftMs / 1000) })}
        </p>
        {undoError ? (
          <p className="k-undo-error" role="alert" data-kiosk-undo-error="">{t(undoError)}</p>
        ) : (
          <p className="k-fix-later" data-kiosk-undo-hint={canUndo && content.undoHint ? 'short-lunch' : undefined}>
            {canUndo ? content.undoHint ?? t('success.undoHint') : t('success.fixLater')}
          </p>
        )}
        {newShift ? (
          <BottomRow
            left={(
              <button type="button" className="k-btn k-btn-in" data-lock="fwd" data-kiosk-new-shift="" onClick={onNewShift}>
                <Icon name="right" /> {t('success.newShiftBtn')}
              </button>
            )}
            right={done}
          />
        ) : undoButton ? (
          <BottomRow left={undoButton} right={done} />
        ) : <BottomRow full={done} />}
      </section>
    </main>
  );
}
