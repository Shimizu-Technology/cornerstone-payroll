import type { ReactElement, ReactNode } from 'react';
import { t } from './i18n';
import { Icon } from './icons';
import { Panel } from './Panel';
import type { WorkerNotice } from './state';


/**
 * Exit with Change nothing beside it (4.6): quieter than a punch button so it isn't
 * mistaken for one, still large and labeled. Never locked, never guarded off.
 */
export function ExitButton({
  onClick,
  sub = t('actions.exitSub'),
  className = '',
}: {
  onClick: () => void;
  sub?: string;
  className?: string;
}): ReactElement {
  return (
    <button type="button" className={`k-btn k-btn-exit ${className}`} data-kiosk-exit="" onClick={onClick}>
      <Icon name="door" />
      <span className="k-btn-col">
        {t('actions.exit')}{' '}
        <span className="k-sub">{sub}</span>
      </span>
    </button>
  );
}

/**
 * Band B (4.22): [Back | Exit], [ (empty) | Exit], [Clock in for a new shift | Done] or one
 * full-width button. Exit and Done always land on idle's disabled Continue.
 */
export function BottomRow({ left, right, full }: { left?: ReactNode; right?: ReactNode; full?: ReactNode }): ReactElement {
  return (
    <div className="k-row-b" data-band="B">
      {full ? <div className="k-slot-full">{full}</div> : (
        <>
          <div className="k-slot-l">{left}</div>
          <div className="k-slot-r">{right}</div>
        </>
      )}
    </div>
  );
}

export function NoticePanel({ notice }: { notice: WorkerNotice }): ReactElement {
  const title = t(notice.titleKey, notice.titleParams);
  const body = [notice.bodyKey ? t(notice.bodyKey, notice.bodyParams) : '', notice.extraKey ? t(notice.extraKey) : '']
    .filter(Boolean)
    .join(' ');
  return (
    <Panel
      tone={notice.tone}
      role={notice.tone === 'err' ? 'alert' : 'status'}
      title={title}
      body={body || undefined}
    />
  );
}

/**
 * The frame every question screen shares (4.9, 4.19 to 4.21, 4.22): the words in the
 * information column, the answers in band Q, and band B at the bottom. Answers never sit
 * where the tap that opened the screen landed.
 */
export function QuestionFrame({
  screen,
  info,
  answers,
  bottom,
  chained = false,
}: {
  screen: string;
  info: ReactNode;
  answers: ReactNode;
  bottom: ReactNode;
  /** The long-break check right after the stale check (W3 styles its one-row layout). */
  chained?: boolean;
}): ReactElement {
  return (
    <main className="k-body k-wk k-wk-q" data-kiosk-screen={screen}>
      <section className="k-info" data-kiosk-zone="info">{info}</section>
      <section className="k-act" aria-label={t('region.answers')} data-kiosk-zone="action">
        <div className={`k-answers${chained ? ' k-chained' : ''}`} data-band="Q" data-chained={chained ? '' : undefined}>
          {answers}
        </div>
        {bottom}
      </section>
    </main>
  );
}

export function CheckEyebrow(): ReactElement {
  return (
    <p className="k-eyebrow k-eyebrow-alert">
      <Icon name="alert" /> {t('check.eyebrow')}
    </p>
  );
}
