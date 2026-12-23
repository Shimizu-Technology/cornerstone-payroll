import type { ReactElement, ReactNode } from 'react';
import { waitingForApprovalText } from '../cutoffNoticeText';
import type { KioskBreakOption, KioskBreakType, KioskWorker, KioskWorkCategoryOption } from '../kiosk-api';
import { useMediaQuery } from '../useMediaQuery';
import { t } from './i18n';
import { Icon } from './icons';
import { BottomRow, ExitButton, NoticePanel } from './parts';
import type { WorkerState } from './state';
import { breakName, breakOptionSub, breakOptionTitle, builtInBreakOptions, endedUnpaidBreakSeconds, sinceLine, tilesPerPage, useHeadingFocus, useStopEarlierOffered, workerHoursTotals } from './view';

/** Up to this many breaks sit on the worker screen itself; more open the "which break" screen (4.8). */
export const INLINE_BREAK_LIMIT = 3;

const PHONE = '(max-width: 599px)';
const SHORT_PHONE = '(max-width: 599px) and (max-height: 740px)';
const LANDSCAPE = '(min-width: 600px) and (orientation: landscape)';
/** A phone turned sideways, or any landscape screen 600 px tall or less (tokens.css): two short columns. */
const COMPACT_LANDSCAPE = '(min-width: 600px) and (orientation: landscape) and (max-height: 600px)';
const SHORT_LANDSCAPE = '(min-width: 600px) and (orientation: landscape) and (max-height: 360px)';


export function HoursSummaryBlock({ worker, serverNow }: { worker: KioskWorker; serverNow: number | null }): ReactElement | null {
  const totals = workerHoursTotals(worker, serverNow);
  if (!totals) return null;
  return (
    <div className="k-metrics" data-kiosk-hours="">
      <div className="k-metric">
        <span className="k-metric-lbl">{t('summary.today')}</span>
        <span className="k-metric-val" data-kiosk-today-hours="">{totals.today}</span>
      </div>
      <div className="k-metric">
        <span className="k-metric-lbl">{t('summary.week')}</span>
        <span className="k-metric-val" data-kiosk-week-hours="">{totals.week}</span>
      </div>
    </div>
  );
}

/** `aside` is an optional control on a break chip's own row, so it adds no height. */
export function StatusBlock({ worker, serverNow, timeZone, aside }: { worker: KioskWorker; serverNow: number | null; timeZone: string; aside?: ReactNode }): ReactElement {
  if (worker.status === 'clocked_out') {
    return <div className="k-status k-st-out" data-status="out"><Icon name="circle" /> {t('status.out')}</div>;
  }
  if (worker.status === 'working') {
    return (
      <>
        <div className="k-status k-st-in" data-status="in"><Icon name="play" /> {t('status.in')}</div>
        <p className="k-detail" data-kiosk-since="">{sinceLine(worker.active_shift?.clocked_in_at, serverNow, timeZone, endedUnpaidBreakSeconds(worker))}</p>
      </>
    );
  }
  const activeBreak = worker.active_break;
  const type = activeBreak?.break_type ?? 'unpaid_meal';
  const name = activeBreak && breakName(activeBreak);
  const label = name && name !== t(`type.${type}`)
    ? t('status.customBreak', { name })
    : type === 'paid_rest' ? t('status.rest') : type === 'on_duty_meal' ? t('status.onDutyMeal') : t('status.meal');
  return (
    <>
      <div className="k-status-row">
        <div className="k-status k-st-brk" data-status="break"><Icon name="pause" /> {label}</div>
        {aside}
      </div>
      <p className="k-detail" data-kiosk-since="">{sinceLine(worker.active_break?.started_at, serverNow, timeZone)}</p>
    </>
  );
}

function JobTiles({
  categories,
  page,
  size,
  onClockIn,
  onPage,
}: {
  categories: KioskWorkCategoryOption[];
  page: number;
  size: number;
  onClockIn: (id: string, name: string) => void;
  onPage: (delta: 1 | -1) => void;
}): ReactElement {
  const pages = Math.max(1, Math.ceil(categories.length / size));
  const current = Math.min(page, pages - 1);
  const shown = categories.slice(current * size, current * size + size);
  // Every page keeps the full page's height, so the pager and Exit stay put between pages (4.7).
  const fill = pages > 1 ? size - shown.length : 0;
  // Each pager button reserves the size of both labels, so the row is the same height on every page (UI-07).
  const label = (text: string) => (
    <span className="k-pg-label">
      <span>{text}</span>
      <span className="k-pg-size" aria-hidden="true">{t('actions.prevWork')}</span>
      <span className="k-pg-size" aria-hidden="true">{t('actions.moreWork')}</span>
    </span>
  );
  const prev = current > 0 ? (
    <button type="button" className="k-btn k-btn-line k-btn-small" data-lock="fwd" data-kiosk-page="prev" aria-label={t('actions.prevWork')} onClick={() => onPage(-1)}>
      <Icon name="up" /> {label(t('actions.prevWork'))}
    </button>
  ) : <span />;
  const next = current < pages - 1 ? (
    <button type="button" className="k-btn k-btn-line k-btn-small" data-lock="fwd" data-kiosk-page="next" aria-label={t('actions.moreWork')} onClick={() => onPage(1)}>
      <Icon name="down" /> {label(t('actions.moreWork'))}
    </button>
  ) : <span />;
  return (
    <>
      <h2 className="k-section-h">{t('actions.pickWork')}</h2>
      <div className="k-tiles" data-kiosk-tiles="">
        {shown.map((cat) => (
          <button key={cat.id} type="button" className="k-tile k-tile-in" data-lock="fwd" data-kiosk-tile={cat.id} onClick={() => onClockIn(cat.id, cat.name)}>
            <Icon name="right" />
            <span>
              {cat.name}
              <span className="k-sr">,</span>{' '}
              <span className="k-t-sub">{t('actions.tileSub')}</span>
            </span>
          </button>
        ))}
        {Array.from({ length: fill }, (_, i) => (
          // The same element as a tile, so its box is the same to the pixel; invisible, so nothing can tap it.
          <button key={`fill-${i}`} type="button" className="k-tile k-tile-in k-tile-fill" aria-hidden="true" tabIndex={-1} disabled>
            <Icon name="right" />
            <span>
              {shown[0]?.name ?? ''}
              <span className="k-sr">,</span>{' '}
              <span className="k-t-sub">{t('actions.tileSub')}</span>
            </span>
          </button>
        ))}
      </div>
      {pages > 1 ? (
        <div className="k-pager-wrap">
          {/* Previous jobs sits where More jobs was on the page before; More jobs takes the other half (4.22). */}
          <div className="k-pager">{current % 2 === 0 ? <>{prev}{next}</> : <>{next}{prev}</>}</div>
          <p className="k-pg">{t('actions.page', { n: current + 1, of: pages })}</p>
        </div>
      ) : null}
    </>
  );
}

/** Quiet like Exit: it changes nothing about the shift, and its answer goes in the notice slot. */
function PayStubButton({ busy, onClick }: { busy: boolean; onClick: () => void }): ReactElement {
  return (
    <button type="button" className="k-btn k-btn-exit" data-kiosk-action="payStub" disabled={busy} aria-busy={busy} onClick={onClick}>
      <Icon name="info" />
      <span className="k-btn-col">
        {t('actions.payStub')}{' '}
        <span className="k-sub">{t('actions.payStubSub')}</span>
      </span>
    </button>
  );
}

/**
 * The worker screen (4.5 to 4.7): greeting, status chip and the notice slot in the information
 * column; band A holds the actions; band B holds Exit in its right half. Nothing on this screen
 * sits where the tap that opened it landed (4.22).
 */
export function WorkerScreen({
  state,
  serverNow,
  timeZone,
  breakTypes,
  leaving,
  focusSeq,
  onClockIn,
  onClockOut,
  onStartBreak,
  onStartBreakType,
  onEndBreak,
  onLeaving,
  onPage,
  onExit,
  onPayStub,
  payStubBusy = false,
  onSwitchWork,
  onStoppedEarlier,
  cutoffNotice = null,
  breakOptions,
  lunchReport = null,
}: {
  state: WorkerState;
  serverNow: number | null;
  timeZone: string;
  breakTypes: KioskBreakType[];
  /** The company's break options (W-B1); without them, the built-ins for breakTypes. */
  breakOptions?: KioskBreakOption[];
  /** "Worked during lunch? Tell your manager" for a recent lunch (W-B v2.1): in the notice slot, never band A. */
  lunchReport?: ReactNode;
  /** "I'm going home now" is offered (4.6). */
  leaving: boolean;
  focusSeq: number;
  onClockIn: (categoryId: string | null, categoryName: string | null) => void;
  onClockOut: () => void;
  onStartBreak?: () => void;
  /** A built-in is passed by kind (unchanged); a company type as its option (W-B1). */
  onStartBreakType?: (choice: KioskBreakType | KioskBreakOption) => void;
  onEndBreak: (clockOut: boolean) => void;
  onLeaving: () => void;
  onPage: (delta: 1 | -1) => void;
  onExit: () => void;
  /** "Send me my pay stub" (#880), when the company offers it. */
  onPayStub?: () => void;
  payStubBusy?: boolean;
  /** "Switch work" (AP-2), when the worker is working with two or more jobs and the server offers it. */
  onSwitchWork?: () => void;
  /** "I stopped earlier" (AP-2b): while clocked in or on a break, record the real, earlier stop time. */
  onStoppedEarlier?: () => void;
  /** The cutoff notice (#879): in the information column where notices sit above band A, below it on portrait tablets, so it never moves band A. */
  cutoffNotice?: ReactNode;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const phone = useMediaQuery(PHONE);
  const shortPhone = useMediaQuery(SHORT_PHONE);
  const landscape = useMediaQuery(LANDSCAPE);
  const compact = useMediaQuery(COMPACT_LANDSCAPE);
  const shortLandscape = useMediaQuery(SHORT_LANDSCAPE);
  const worker = state.session.data.worker;
  const onLunch = worker.active_break?.break_type === 'unpaid_meal';
  const waiting = state.session.data.waiting_for_approval;
  const approval = waiting && waiting.count > 0
    ? <p className="k-notice k-detail" data-kiosk-approval="" role="status">{waitingForApprovalText(waiting)}</p>
    : null;
  const notice = state.notice ? <NoticePanel notice={state.notice} /> : null;
  // With three options on a sideways phone, Clock out and Rest share
  // the first row so the pay text and Exit both stay in view.
  const options = breakOptions ?? builtInBreakOptions(breakTypes, worker);
  const inlineBreaks = options.length <= INLINE_BREAK_LIMIT;
  const threeBreaks = worker.status === 'working' && options.length === 3;
  const splitRow = compact && threeBreaks;
  // Switch work (AP-2) is a row in band A; on a sideways phone, where band A has no room for
  // another row, it takes band B's empty left half beside Exit instead.
  const switchOffered = worker.status === 'working' && Boolean(onSwitchWork && worker.work_switch);
  const switchInBandB = switchOffered && compact && !onPayStub;
  const busy = worker.status !== 'clocked_out';
  // Notices sit in the information column on landscape tablets and above band A on phones
  // (where margin-top: auto absorbs the notice height); under band A on portrait tablets (4.5).
  const noticeAbove = landscape || phone;

  // "I stopped earlier" (AP-2b) is the other way to clock out, so it shares that button's row as
  // the smaller, outlined choice, once there is an earlier minute to pick.
  const canStopEarlier = useStopEarlierOffered(worker, serverNow);
  const earlyOffered = busy && Boolean(onStoppedEarlier && worker.active_shift) && canStopEarlier;
  // A small or sideways phone has no room to share that row with the go-home button's second line or
  // above three break options. On a break an upright one puts it beside the status chip, clear of
  // Back on the meal question (4.22). Otherwise it takes band B's empty left half, but not with a
  // notice: Undo, which leaves one, was there.
  const onBreak = worker.status === 'on_break';
  const earlyByStatus = onBreak && shortPhone && !notice && !cutoffNotice && !approval;
  const earlyInBandB = !earlyByStatus && (onBreak || threeBreaks) && (compact || shortPhone)
    && !onPayStub && !switchInBandB;
  const earlyPaired = !earlyByStatus && !earlyInBandB;
  const earlyButton = earlyOffered ? (
    <button
      type="button"
      className={earlyInBandB ? 'k-btn k-btn-exit' : 'k-btn k-btn-line k-btn-small k-early-open'}
      data-lock="fwd"
      data-kiosk-action="stoppedEarlier"
      onClick={onStoppedEarlier}
    >
      <Icon name="clock" /> {t('actions.stoppedEarlier')}
    </button>
  ) : null;
  const withEarlyStop = (clockOut: ReactElement): ReactElement => (
    earlyButton && earlyPaired ? <div className="k-out-pair">{clockOut}{earlyButton}</div> : clockOut
  );

  const currentJob = worker.work_switch?.current_work_category ?? null;
  // With one other job the button says which, so the next screen holds no surprise.
  const otherJobs = worker.allowed_work_categories.filter((cat) => cat.id !== currentJob?.id);
  const switchButton = switchOffered && onSwitchWork ? (
    <button
      type="button"
      className={switchInBandB ? 'k-btn k-btn-exit' : 'k-btn k-btn-line'}
      data-lock="fwd"
      data-kiosk-action="switchWork"
      onClick={onSwitchWork}
    >
      <Icon name="refresh" />
      <span className="k-btn-col">
        {otherJobs.length === 1 ? t('actions.switchWorkTo', { cat: otherJobs[0].name }) : t('actions.switchWork')}
        <span className="k-sr">,</span>{' '}
        <span className="k-sub">{currentJob ? t('switch.current', { cat: currentJob.name }) : t('actions.switchWorkSub')}</span>
      </span>
    </button>
  ) : null;

  let actions: ReactNode;
  if (worker.status === 'clocked_out') {
    const cats = worker.allowed_work_categories;
    const leave = leaving ? (
      <button type="button" className="k-btn k-btn-out" data-lock="fwd" data-kiosk-action="leaving" onClick={onLeaving}>
        <Icon name="out" />
        <span className="k-btn-col">
          {t('actions.leaving')}
          <span className="k-sr">,</span>{' '}<span className="k-sub">{t('actions.leavingSub')}</span>
        </span>
      </button>
    ) : null;
    if (cats.length >= 2) {
      const size = tilesPerPage({
        phone,
        shortPhone,
        compact: shortLandscape ? 'short' : compact,
        leaving,
        notice: approval !== null || notice !== null || cutoffNotice !== null || lunchReport !== null,
      });
      actions = <>{leave}<JobTiles categories={cats} page={state.page} size={size} onClockIn={onClockIn} onPage={onPage} /></>;
    } else {
      const only = cats[0] ?? null;
      actions = (
        <>
          {leave}
          <button
            type="button"
            className="k-btn k-btn-in"
            data-lock="fwd"
            data-kiosk-action="clockIn"
            onClick={() => onClockIn(only?.id ?? null, only?.name ?? null)}
          >
            <Icon name="right" />
            <span className="k-btn-col">
              {t('actions.clockIn')}
              {only ? <><span className="k-sr">,</span>{' '}<span className="k-sub">{t('actions.workingAs', { cat: only.name })}</span></> : null}
            </span>
          </button>
        </>
      );
    }
  } else if (worker.status === 'working') {
    const chooseBreak = (option: KioskBreakOption) => {
      // A built-in keeps the kind-only start older servers take; a company type sends its id.
      if (onStartBreakType) onStartBreakType(option.company_break_type_id ? option : option.kind);
      else onStartBreak?.();
    };
    actions = (
      <>
        {withEarlyStop((
          <button type="button" className="k-btn k-btn-out" data-lock="fwd" data-kiosk-action="clockOut" onClick={onClockOut}>
            <Icon name="out" /> {t('actions.clockOut')}
          </button>
        ))}
        {options.length > 0 && inlineBreaks ? (
          <div style={shortPhone && threeBreaks ? { gap: 4 } : undefined} className={options.length > 1 ? 'k-break-row' : 'k-break-single'} data-kiosk-break-buttons="">
            {options.map((option, index) => (
              <button
                key={option.id}
                type="button"
                className="k-btn k-btn-brk"
                data-lock="fwd"
                data-kiosk-action={option.kind === 'paid_rest' ? 'startRestBreak' : option.kind === 'on_duty_meal' ? 'startOnDutyMeal' : 'startMealBreak'}
                style={splitRow && (earlyOffered && earlyPaired ? index === 1 : index !== 0) ? { gridColumn: '1 / -1' } : undefined}
                data-kiosk-break-type={option.kind}
                data-kiosk-break-option={option.id}
                onClick={() => chooseBreak(option)}
              >
                <Icon name={option.kind === 'paid_rest' ? 'cup' : 'meal'} />
                <span className="k-btn-col">
                  {breakOptionTitle(option)}
                  <span className="k-sr">,</span>{' '}
                  <span className="k-sub">{breakOptionSub(option, worker)}</span>
                </span>
              </button>
            ))}
          </div>
        ) : null}
        {options.length > 0 && !inlineBreaks ? (
          <div className="k-break-single" data-kiosk-break-buttons="">
            <button type="button" className="k-btn k-btn-brk" data-lock="fwd" data-kiosk-action="startBreak" onClick={() => onStartBreak?.()}>
              <Icon name="pause" />
              <span className="k-btn-col">
                {t('actions.moreBreaks')}
                <span className="k-sr">,</span>{' '}
                <span className="k-sub">{t('actions.moreBreaksSub', { count: options.length })}</span>
              </span>
            </button>
          </div>
        ) : null}
        {switchOffered && !switchInBandB ? switchButton : null}
      </>
    );
  } else {
    // Two different first words, so a reader who stops after one still picks right (CU2-S9).
    actions = (
      <>
        <button type="button" className="k-btn k-btn-in" data-lock="fwd" data-kiosk-action="endBreak" onClick={() => onEndBreak(false)}>
          <Icon name="right" />
          <span className="k-btn-col">
            {t('actions.endBreak')}
            <span className="k-sr">,</span>{' '}<span className="k-sub">{t(onLunch ? 'actions.endLunchSub' : 'actions.endBreakSub')}</span>
          </span>
        </button>
        {withEarlyStop((
          <button type="button" className="k-btn k-btn-out" data-lock="fwd" data-kiosk-action="endBreakOut" onClick={() => onEndBreak(true)}>
            <Icon name="out" />
            <span className="k-btn-col">
              {t('actions.endBreakOut')}
              <span className="k-sr">,</span>{' '}<span className="k-sub">{t(onLunch ? 'actions.endLunchOutSub' : 'actions.endBreakOutSub')}</span>
            </span>
          </button>
        ))}
      </>
    );
  }

  return (
    <main className={`k-body k-wk k-wk-actions${busy ? ' k-wk-busy' : ''}`} data-kiosk-screen="worker" data-view="actions">
      <section className="k-info" data-kiosk-zone="info">
        <h1 ref={headingRef} tabIndex={-1} className="k-hi">{t('worker.hi', { name: worker.display_name })}</h1>
        <StatusBlock worker={worker} serverNow={serverNow} timeZone={timeZone} aside={earlyByStatus ? earlyButton : undefined} />
        {!((!landscape || compact) && !busy && leaving) ? <HoursSummaryBlock worker={worker} serverNow={serverNow} /> : null}
        {notice && noticeAbove ? <div className="k-notice" data-kiosk-notice="">{notice}</div> : null}
        {noticeAbove ? approval : null}
        {noticeAbove ? cutoffNotice : null}
        {noticeAbove ? lunchReport : null}
      </section>
      <section className="k-act" aria-label={t('region.actions')} data-kiosk-zone="action">
        <div className="k-band-a" data-band="A" style={splitRow ? { gridTemplateColumns: 'repeat(2, minmax(0, 1fr))', gridAutoFlow: 'row dense' } : undefined}>{actions}</div>
        {notice && !noticeAbove ? <div className="k-notice k-notice-act" data-kiosk-notice="">{notice}</div> : null}
        {!noticeAbove ? approval : null}
        {!noticeAbove && cutoffNotice ? <div className="k-notice-act" data-kiosk-cutoff-zone="act">{cutoffNotice}</div> : null}
        {!noticeAbove && lunchReport ? <div className="k-notice-act" data-kiosk-lunch-report-zone="act">{lunchReport}</div> : null}
        <div className="k-a-lift" aria-hidden="true" />
        {/* Band B's empty left half, so the actions above never move for it (4.22, UI-07). */}
        <BottomRow
          left={onPayStub ? <PayStubButton busy={payStubBusy} onClick={onPayStub} /> : switchInBandB ? switchButton : earlyInBandB && !notice ? earlyButton : undefined}
          right={<ExitButton onClick={onExit} />}
        />
      </section>
    </main>
  );
}
