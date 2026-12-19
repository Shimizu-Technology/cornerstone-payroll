import { useEffect, useRef, type KeyboardEvent, type ReactElement } from 'react';
import { secondsWords, t } from './i18n';
import { Icon } from './icons';
import { milestoneSeconds } from './view';


/**
 * "Still here?" (4.13). On landscape tablets it sits in the information column, which holds no
 * control on any worker screen or on idle; on portrait tablets and phones it's a bottom sheet
 * whose Exit sits over idle's disabled Continue (4.22). No number in the body, so it can never
 * disagree with the counter. Focus stays inside.
 */
export function StillHereDialog({
  until,
  now,
  limit,
  context,
  actionWord,
  onYes,
  onExit,
}: {
  until: number;
  now: number;
  /** At the 15-minute cap: one sentence and one OK button. */
  limit: boolean;
  /** `saved`: over a saved work switch (AP-2); `stopped`: over a saved earlier stop (AP-2b). Neither says nothing was changed. */
  context: 'default' | 'meal' | 'failed' | 'saved' | 'stopped';
  /** "clock-in", for the "we don't know" body. */
  actionWord?: string;
  onYes: () => void;
  onExit: () => void;
}): ReactElement {
  const dialogRef = useRef<HTMLDivElement>(null);
  const firstRef = useRef<HTMLButtonElement>(null);
  const left = Math.max(0, Math.ceil((until - now) / 1000));

  // Closing gives focus back to whatever had it, so a keyboard or switch user isn't dropped at the top of the page.
  // This runs before the focus effect below, while the opener still holds focus.
  useEffect(() => {
    const before = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    return () => {
      if (before?.isConnected) before.focus({ preventScroll: true });
    };
  }, []);

  useEffect(() => {
    firstRef.current?.focus({ preventScroll: true });
  }, [limit]);

  const trap = (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.key !== 'Tab' || !dialogRef.current) return;
    const buttons = [...dialogRef.current.querySelectorAll<HTMLButtonElement>('button:not(:disabled)')];
    if (buttons.length === 0) return;
    const index = buttons.indexOf(document.activeElement as HTMLButtonElement);
    event.preventDefault();
    const next = (index + (event.shiftKey ? -1 : 1) + buttons.length) % buttons.length;
    buttons[next].focus();
  };

  let body: ReactElement;
  if (limit) body = <>{t(context === 'saved' ? 'stillHere.limitSaved' : context === 'stopped' ? 'stillHere.limitStopped' : 'stillHere.limit')}</>;
  else if (context === 'meal') body = <span className="k-warn-line">{t('stillHere.bodyMeal')}</span>;
  else if (context === 'failed') {
    body = <><span className="k-warn-line">{t('stillHere.bodyFailed', { action: actionWord ?? '' })}</span> {t('failed.exitSub')}.</>;
  } else body = <>{t('stillHere.body')}</>;

  return (
    <div className="k-scrim" data-kiosk-still-here="">
      <div
        ref={dialogRef}
        className="k-dialog"
        role="alertdialog"
        aria-modal="true"
        aria-labelledby="k-still-title"
        aria-describedby="k-still-body"
        onKeyDown={trap}
      >
        <h2 id="k-still-title" className="k-q-title">{t(limit ? 'stillHere.limitTitle' : 'stillHere.title')}</h2>
        <p id="k-still-body" className="k-q-body">{body}</p>
        <div className="k-count" aria-hidden="true" data-kiosk-still-count="">{left}</div>
        <p className="k-count-unit" aria-hidden="true">{t('stillHere.unit')}</p>
        <p className="k-sr" role="status">{secondsWords(milestoneSeconds(left))}</p>
        {limit ? (
          <button ref={firstRef} type="button" className="k-btn k-btn-ink" onClick={onExit}>{t('stillHere.ok')}</button>
        ) : (
          <>
            <button ref={firstRef} type="button" className="k-btn k-btn-ink" onClick={onYes}>{t('stillHere.yes')}</button>
            <button type="button" className="k-btn k-btn-line k-dialog-exit" onClick={onExit}>
              <Icon name="door" />
              <span className="k-btn-col">
                {t('actions.exit')}{' '}
                {/* After a saved switch or earlier stop, "Change nothing" would be untrue. */}
                {context === 'saved' || context === 'stopped' ? null : (
                  <span className="k-sub">{t(context === 'failed' ? 'failed.exitSub' : 'actions.exitSub')}</span>
                )}
              </span>
            </button>
          </>
        )}
      </div>
    </div>
  );
}
