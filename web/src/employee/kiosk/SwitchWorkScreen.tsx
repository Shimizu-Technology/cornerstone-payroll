import { useEffect, useState, type ReactElement } from 'react';
import type { KioskWorker } from '../kiosk-api';
import { formatClock, t } from './i18n';
import { Icon } from './icons';
import { BottomRow, ExitButton, NoticePanel, QuestionFrame } from './parts';
import type { SwitchedWork, WorkerNotice } from './state';
import { useMediaQuery } from '../useMediaQuery';
import { switchWaitSeconds, tilesPerPage, useHeadingFocus } from './view';

// The same sizes as the clock-in job tiles (WorkerScreen): the list pages, it never scrolls.
const PHONE = '(max-width: 599px)';
const SHORT_PHONE = '(max-width: 599px) and (max-height: 740px)';
const COMPACT_LANDSCAPE = '(min-width: 600px) and (orientation: landscape) and (max-height: 600px)';
const SHORT_LANDSCAPE = '(min-width: 600px) and (orientation: landscape) and (max-height: 360px)';

/**
 * Switch work mid-shift (AP-2): the worker's other jobs as tiles in band Q, Back and Exit in
 * band B. With only one other job there is nothing to pick, so it asks "Switch to Prep?" with
 * Switch and Cancel side by side in band Q instead, and only Exit in band B. The first minute
 * after clock-in or the last switch, the choices wait with a countdown, as on the phone ("You
 * can switch in a moment"). A saved switch replaces them with the confirmation and a single
 * Done; the worker stays clocked in.
 */
export function SwitchWorkScreen({
  worker,
  serverNow,
  timeZone,
  focusSeq,
  busy,
  notice,
  switched,
  onSwitch,
  onBack,
  onDone,
  onExit,
}: {
  worker: KioskWorker;
  serverNow: () => number | null;
  timeZone: string;
  focusSeq: number;
  busy: boolean;
  notice: WorkerNotice | null;
  switched: SwitchedWork | null;
  onSwitch: (categoryId: string, categoryName: string) => void;
  onBack: () => void;
  onDone: () => void;
  onExit: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const phone = useMediaQuery(PHONE);
  const shortPhone = useMediaQuery(SHORT_PHONE);
  const compact = useMediaQuery(COMPACT_LANDSCAPE);
  const shortLandscape = useMediaQuery(SHORT_LANDSCAPE);
  const [page, setPage] = useState(0);
  const [wait, setWait] = useState(() => switchWaitSeconds(worker, serverNow()));
  const [nowMs, setNowMs] = useState<number | null>(() => serverNow());
  useEffect(() => {
    const tick = () => {
      const now = serverNow();
      setWait(switchWaitSeconds(worker, now));
      setNowMs(now);
    };
    tick();
    if (switched) return undefined;
    const id = globalThis.setInterval(tick, 1000);
    return () => globalThis.clearInterval(id);
  }, [worker, serverNow, switched]);

  if (switched) {
    const at = Date.parse(switched.at);
    return (
      <QuestionFrame
        screen="switchWork"
        info={(
          <div data-kiosk-switched="">
            <h1 ref={headingRef} tabIndex={-1} className="k-q-title">
              <Icon name="check" /> {t('switch.done.t', { cat: switched.name })}
            </h1>
            <p className="k-q-body">{t('switch.done.b', { time: Number.isFinite(at) ? formatClock(at, timeZone) : '' })}</p>
          </div>
        )}
        answers={null}
        bottom={(
          <BottomRow
            full={(
              <button type="button" className="k-btn k-btn-in" data-kiosk-switch-done="" onClick={onDone}>
                <Icon name="check" /> {t('common.done')}
              </button>
            )}
          />
        )}
      />
    );
  }

  const current = worker.work_switch?.current_work_category ?? null;
  const choices = worker.allowed_work_categories.filter((cat) => cat.id !== current?.id);
  const waiting = wait > 0;
  const status = (shownNotice: WorkerNotice | null) => (
    <>
      {waiting ? (
        <div className="k-notice" data-kiosk-switch-wait="" role="status">
          <NoticePanel notice={{ tone: 'info', titleKey: 'switch.wait.t', bodyKey: 'switch.wait.b' }} />
          <p className="k-q-help">{t('switch.waitIn', { s: wait })}</p>
        </div>
      ) : shownNotice ? (
        <div className="k-notice" data-kiosk-notice=""><NoticePanel notice={shownNotice} /></div>
      ) : null}
      {busy ? <p className="k-q-help" role="status">{t('switch.busy')}</p> : null}
    </>
  );

  if (choices.length === 1) {
    const onlyChoice = choices[0];
    const cat = onlyChoice.name;
    const time = nowMs === null ? null : formatClock(nowMs, timeZone);
    const currentName = current?.name?.trim();
    const body = currentName
      ? time === null ? t('switch.confirm.bNoTime', { current: currentName, cat }) : t('switch.confirm.b', { current: currentName, time, cat })
      : time === null ? t('switch.confirm.bNoneNoTime', { cat }) : t('switch.confirm.bNone', { time, cat });
    // There is no list of jobs here, so "Tap the same job again" names the button instead.
    const confirmNotice: WorkerNotice | null = notice?.titleKey === 'notice.switchUnconfirmed.t'
      ? { ...notice, bodyKey: 'switch.confirm.unconfirmed' }
      : notice;
    return (
      <QuestionFrame
        screen="switchWork"
        info={(
          <>
            <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('switch.confirm.t', { cat })}</h1>
            <p className="k-q-body" data-kiosk-switch-confirm="">{body}</p>
            {phone ? null : status(confirmNotice)}
          </>
        )}
        answers={(
          <>
            <button
              type="button"
              className="k-btn k-btn-in"
              data-lock="fwd"
              data-kiosk-switch-tile={onlyChoice.id}
              data-kiosk-answer="switch"
              disabled={waiting || busy}
              aria-busy={busy}
              onClick={() => onSwitch(onlyChoice.id, onlyChoice.name)}
            >
              <Icon name="check" /> {t('switch.confirm.go')}
            </button>
            {/* Cancel undoes the step, so it's never locked (4.22 §4). */}
            <button type="button" className="k-btn k-btn-line k-tall" data-kiosk-back="" data-kiosk-answer="cancel" disabled={busy} onClick={onBack}>
              <Icon name="left" /> {t('common.cancel')}
            </button>
          </>
        )}
        // On a phone the wait and notices go under the buttons, so the buttons never move (UI-07).
        bottom={(
          <>
            {phone ? status(confirmNotice) : null}
            <BottomRow right={<ExitButton onClick={onExit} />} />
          </>
        )}
      />
    );
  }

  const size = tilesPerPage({
    phone,
    shortPhone,
    compact: shortLandscape ? 'short' : compact,
    leaving: false,
    // The "Now: …" line always takes a notice's room on a phone.
    notice: true,
  });
  const pages = Math.max(1, Math.ceil(choices.length / size));
  const pageNow = Math.min(page, pages - 1);
  const shown = choices.slice(pageNow * size, pageNow * size + size);
  // A short last page keeps the full page's height, so the pager, Back and Exit stay put (4.7).
  const fill = pages > 1 ? size - shown.length : 0;
  const pagerLabel = (text: string) => (
    <span className="k-pg-label">
      <span>{text}</span>
      <span className="k-pg-size" aria-hidden="true">{t('actions.prevWork')}</span>
      <span className="k-pg-size" aria-hidden="true">{t('actions.moreWork')}</span>
    </span>
  );
  const prev = pageNow > 0 ? (
    <button type="button" className="k-btn k-btn-line k-btn-small" data-lock="fwd" data-kiosk-page="prev" aria-label={t('actions.prevWork')} onClick={() => setPage(pageNow - 1)}>
      <Icon name="up" /> {pagerLabel(t('actions.prevWork'))}
    </button>
  ) : <span />;
  const next = pageNow < pages - 1 ? (
    <button type="button" className="k-btn k-btn-line k-btn-small" data-lock="fwd" data-kiosk-page="next" aria-label={t('actions.moreWork')} onClick={() => setPage(pageNow + 1)}>
      <Icon name="down" /> {pagerLabel(t('actions.moreWork'))}
    </button>
  ) : <span />;
  return (
    <QuestionFrame
      screen="switchWork"
      info={(
        <>
          <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('switch.title')}</h1>
          <p className="k-q-body" data-kiosk-switch-current="">
            {current ? t('switch.current', { cat: current.name }) : t('switch.currentNone')}
          </p>
          {status(notice)}
        </>
      )}
      answers={(
        <>
        <div className="k-tiles k-switch-tiles" data-kiosk-switch-tiles="">
          {shown.map((cat) => (
            <button
              key={cat.id}
              type="button"
              className="k-tile k-tile-line"
              data-lock="fwd"
              data-kiosk-switch-tile={cat.id}
              disabled={waiting || busy}
              aria-busy={busy}
              onClick={() => onSwitch(cat.id, cat.name)}
            >
              <Icon name="right" />
              <span>
                {cat.name}
                <span className="k-sr">,</span>{' '}
                <span className="k-t-sub">{t('switch.tileSub')}</span>
              </span>
            </button>
          ))}
          {Array.from({ length: fill }, (_, i) => (
            <button key={`fill-${i}`} type="button" className="k-tile k-tile-line k-tile-fill" aria-hidden="true" tabIndex={-1} disabled>
              <Icon name="right" />
              <span>
                {shown[0]?.name ?? ''}
                <span className="k-sr">,</span>{' '}
                <span className="k-t-sub">{t('switch.tileSub')}</span>
              </span>
            </button>
          ))}
        </div>
        {pages > 1 ? (
          <div className="k-pager-wrap">
            <div className="k-pager">{pageNow % 2 === 0 ? <>{prev}{next}</> : <>{next}{prev}</>}</div>
            <p className="k-pg">{t('actions.page', { n: pageNow + 1, of: pages })}</p>
          </div>
        ) : null}
        </>
      )}
      bottom={(
        <BottomRow
          left={(
            <button type="button" className="k-btn k-btn-exit" data-kiosk-back="" disabled={busy} onClick={onBack}>
              <Icon name="left" /> {t('common.back')}
            </button>
          )}
          right={<ExitButton onClick={onExit} />}
        />
      )}
    />
  );
}
