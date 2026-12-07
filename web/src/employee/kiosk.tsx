import type { ReactElement, ReactNode } from 'react';
import { KIOSK_DEVICE_TOKEN_STORAGE_KEY, type KioskBreakType } from './kiosk-api';
import { CheckScreen } from './kiosk/CheckScreen';
import { CountdownScreen } from './kiosk/CountdownScreen';
import type { IdleBanners } from './kiosk/delivery';
import { Frame } from './kiosk/Frame';
import { formatClock, t } from './kiosk/i18n';
import { IdleScreen } from './kiosk/IdleScreen';
import { Panel } from './kiosk/Panel';
import { BottomRow, ExitButton, QuestionFrame } from './kiosk/parts';
import { useHeadingFocus } from './kiosk/view';
import { SaveFailedScreen } from './kiosk/SaveFailedScreen';
import { SavingScreen } from './kiosk/SavingScreen';
import { SetupReadyScreen } from './kiosk/SetupReadyScreen';
import { SetupScreen } from './kiosk/SetupScreen';
import { ShortShiftScreen } from './kiosk/ShortShiftScreen';
import type { KioskState, WorkerState } from './kiosk/state';
import { StillHereDialog } from './kiosk/StillHereDialog';
import { StopScreen } from './kiosk/StopScreen';
import { SuccessScreen } from './kiosk/SuccessScreen';
import { TapGuardContext, useTapGuard } from './kiosk/tapGuard';
import { monotonicNow, useMonotonicTick } from './kiosk/timers';
import { UnconfirmedScreen } from './kiosk/UnconfirmedScreen';
import { breakTypesFor, leavingOffered, sessionServerNow, useKioskController, type KioskController } from './kiosk/useKioskController';
import { successContent } from './kiosk/view';
import { WorkerScreen } from './kiosk/WorkerScreen';
import { KioskCutoffNotice } from './kiosk/CutoffNotice';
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

function stillHereOpen(state: KioskState): boolean {
  return (state.kind === 'worker' || state.kind === 'saveFailed') && state.stillHere !== null;
}

export function KioskScreen(): ReactElement {
  const controller = useKioskController({ readToken: readStoredDeviceToken, persistToken: writeStoredDeviceToken });
  const { model } = controller;
  // The forward lock and the landing guard restart on every screen change, page change, and
  // when Still here opens or closes (4.22).
  const guard = useTapGuard(`${model.screenSeq}:${stillHereOpen(model.state) ? 'dialog' : ''}`);
  return (
    <TapGuardContext.Provider value={guard}>
      <KioskBody controller={controller} />
    </TapGuardContext.Provider>
  );
}

function tickFor(state: KioskState): number | null {
  switch (state.kind) {
    case 'idle':
      return state.wait !== null ? 250 : 1_000;
    case 'checking':
    case 'worker':
      return stillHereOpen(state) ? 250 : 1_000;
    case 'stop':
    case 'countdown':
    case 'saving':
    case 'saveFailed':
    case 'unconfirmed':
    case 'success':
      return 250;
    default:
      return null;
  }
}

/** The idle banners (4.2): couldn't save, then still sending or saved. They name no one. */
function idleBanner(banners: IdleBanners, timeZone: string): ReactNode {
  const time = (ms: number | null) => (ms !== null ? formatClock(ms, timeZone) : '');
  const panels: ReactNode[] = [];
  if (banners.fail) {
    panels.push(<Panel key="fail" tone="err" role="status" size="small" title={t('idle.failBanner', { time: time(banners.fail.atServerMs) })} />);
  }
  if (banners.sending) {
    panels.push(
      <Panel
        key="sending"
        tone="info"
        role="status"
        size="small"
        icon="refresh"
        title={t('idle.sendingBanner', { action: t(`act.${banners.sending.kind}`), time: time(banners.sending.atServerMs) })}
      />,
    );
  } else if (banners.saved) {
    panels.push(
      <Panel
        key="saved"
        tone="ok"
        role="status"
        size="small"
        title={t('idle.savedBanner', { action: t(`act.${banners.saved.kind}`), time: time(banners.saved.atServerMs) })}
      />,
    );
  }
  return panels.length > 0 ? <div className="k-banners" data-kiosk-banners="">{panels}</div> : null;
}

function KioskBody({ controller }: { controller: KioskController }): ReactElement {
  const { model } = controller;
  const { state, config } = model;
  const interval = tickFor(state);
  // The tick only re-renders; times are read fresh, so a screen that just changed never shows a stale second.
  useMonotonicTick(interval ?? 1_000, interval !== null);
  const now = monotonicNow();
  const device = config.device;
  // Never fall back to the tablet's wall clock (7.1): if no server time is
  // known yet, StopScreen omits the untrusted clock time.
  const serverNow = controller.serverNow();

  switch (state.kind) {
    case 'booting':
      return (
        <Frame variant={device ? 'company' : 'generic'} companyName={device?.company_name} siteName={device?.site_name}>
          <main className="k-body" data-kiosk-screen="booting">
            <div className="k-center" role="status">
              <span className="k-spin" aria-hidden="true" />
              <h1 tabIndex={-1}>{t('boot.text')}</h1>
            </div>
          </main>
        </Frame>
      );

    case 'setup':
      // An unpaired tablet has no company yet: a neutral clock and "Time clock" (4.1).
      return (
        <Frame
          variant={state.fromStop && device ? 'company' : 'generic'}
          companyName={device?.company_name}
          siteName={device?.site_name}
        >
          <SetupScreen
            fromStop={state.fromStop !== null}
            busy={state.busy}
            error={state.error}
            focusSeq={model.screenSeq}
            onConnect={controller.pair}
            onEdit={controller.setupEdit}
            onBack={state.fromStop ? controller.setupBack : undefined}
          />
        </Frame>
      );

    case 'setupReady':
      return (
        <Frame variant="company" companyName={state.device.company_name} siteName={state.device.site_name}>
          <SetupReadyScreen
            device={state.device}
            renewBy={config.renewBy}
            timeZone={config.timezone}
            focusSeq={model.screenSeq}
            onStart={controller.startClock}
          />
        </Frame>
      );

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
            banner={idleBanner(controller.banners, config.timezone)}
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
      return <WorkerViews state={state} controller={controller} now={now} />;

    case 'countdown':
      return (
        <Frame variant="company" companyName={device?.company_name} siteName={device?.site_name}>
          <CountdownScreen
            pending={state.pending}
            session={state.session}
            commitAt={state.commitAt}
            now={now}
            serverNow={sessionServerNow(state.session, config.serverClock, now)}
            siteName={device?.site_name ?? state.session.data.site.name}
            timeZone={config.timezone}
            focusSeq={model.screenSeq}
            onCancel={controller.cancelCountdown}
            onNow={controller.commitNow}
          />
        </Frame>
      );

    case 'saving':
      return (
        <Frame variant="company" companyName={device?.company_name} siteName={device?.site_name}>
          <SavingScreen kind={state.pending.kind} attemptAt={state.attemptAt} now={now} focusSeq={model.screenSeq} />
        </Frame>
      );

    case 'saveFailed':
      return (
        <Frame variant="company" companyName={device?.company_name} siteName={device?.site_name}>
          <SaveFailedScreen
            pending={state.pending}
            inFlight={state.inFlight}
            nextAt={state.nextAt}
            now={now}
            timeZone={config.timezone}
            focusSeq={model.screenSeq}
            onRetry={controller.retryNow}
            onExit={controller.failedExit}
          />
          {state.stillHere ? (
            <StillHereDialog
              until={state.stillHere.until}
              now={now}
              limit={state.stillHere.limit}
              context="failed"
              actionWord={t(`act.${state.pending.kind}`)}
              onYes={controller.stillHereYes}
              onExit={controller.stillHereExit}
            />
          ) : null}
        </Frame>
      );

    case 'unconfirmed':
      return (
        <Frame variant="company" companyName={device?.company_name} siteName={device?.site_name}>
          <UnconfirmedScreen
            pending={state.pending}
            clearsAt={state.clearsAt}
            now={now}
            timeZone={config.timezone}
            focusSeq={model.screenSeq}
            onExit={controller.unconfirmedExit}
          />
        </Frame>
      );

    case 'success': {
      const session = state.session ?? state.nextSession;
      const name = session?.data.worker.display_name ?? '';
      return (
        <Frame variant="company" companyName={device?.company_name} siteName={device?.site_name}>
          <SuccessScreen
            content={successContent(state.result, state.pending, name, device?.site_name ?? '', config.timezone)}
            clearsAt={state.clearsAt}
            bumpUntil={state.bumpUntil}
            newShift={state.nextSession !== null}
            now={now}
            focusSeq={model.screenSeq}
            onDone={controller.done}
            onNewShift={controller.newShift}
          />
        </Frame>
      );
    }

    default:
      return <main className="k-body" data-kiosk-screen="pending" />;
  }
}

/** Every worker view, with This isn't me in the header and Still here over it (4.1, 4.13). */
function WorkerViews({ state, controller, now }: { state: WorkerState; controller: KioskController; now: number }): ReactElement {
  const { model } = controller;
  const { config } = model;
  const device = config.device;
  const serverNow = sessionServerNow(state.session, config.serverClock, now);
  const focusSeq = model.screenSeq;
  const cutoff = state.session.data.cutoff_notice;
  const cutoffNotice = cutoff && controller.deviceToken ? (
    <KioskCutoffNotice key={`${cutoff.notice_id}:${cutoff.stage}`} notice={cutoff} deviceToken={controller.deviceToken} sessionToken={state.session.token} />
  ) : null;
  let view: ReactElement;
  switch (state.view) {
    case 'shiftCheck':
    case 'breakCheck':
      view = (
        <CheckScreen
          state={state}
          serverNow={serverNow}
          timeZone={config.timezone}
          focusSeq={focusSeq}
          onAnswer={controller.answerCheck}
          onExit={controller.exit}
        />
      );
      break;
    case 'shortCheck':
      view = (
        <ShortShiftScreen
          state={state}
          serverNow={serverNow}
          focusSeq={focusSeq}
          onAnyway={controller.clockOutAnyway}
          onBack={controller.back}
          onExit={controller.exit}
        />
      );
      break;
    case 'breakType':
      view = <BreakTypeStep types={breakTypesFor(state.session.data.worker, config.breakTypes)} focusSeq={focusSeq} controller={controller} />;
      break;
    case 'mealQuestion':
      view = <MealQuestionStep over30={state.over30} focusSeq={focusSeq} controller={controller} />;
      break;
    default:
      view = (
        <WorkerScreen
          state={state}
          serverNow={serverNow}
          timeZone={config.timezone}
          breakTypes={breakTypesFor(state.session.data.worker, config.breakTypes)}
          leaving={leavingOffered(state.session.data.worker)}
          focusSeq={focusSeq}
          onClockIn={controller.clockIn}
          onClockOut={controller.clockOut}
          onStartBreak={controller.startBreak}
          onEndBreak={controller.endBreak}
          onLeaving={controller.reportLeaving}
          onPage={controller.page}
          onExit={controller.exit}
          cutoffNotice={cutoffNotice}
        />
      );
  }
  return (
    <Frame variant="worker" companyName={device?.company_name} siteName={device?.site_name} onNotMe={controller.notMe}>
      {view}
      {state.stillHere ? (
        <StillHereDialog
          until={state.stillHere.until}
          now={now}
          limit={state.stillHere.limit}
          context={state.view === 'mealQuestion' ? 'meal' : 'default'}
          onYes={controller.stillHereYes}
          onExit={controller.stillHereExit}
        />
      ) : null}
    </Frame>
  );
}

// ---------------------------------------------------------------------------
// Interim break steps, so no W2 flow dead-ends. PR W3 replaces both with
// BreakTypeScreen and MealQuestionScreen (pay words on the tiles, the meal
// question's not-ended line and over-30 eyebrow, phone side-by-side answers).
// They already use the band-Q frame, so the landing map holds meanwhile.
// ---------------------------------------------------------------------------

function BreakTypeStep({ types, focusSeq, controller }: { types: KioskBreakType[]; focusSeq: number; controller: KioskController }): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  return (
    <QuestionFrame
      screen="breakType"
      info={<h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('break.whichTitle')}</h1>}
      answers={types.map((type) => (
        <button key={type} type="button" className="k-btn k-answer" data-lock="fwd" data-kiosk-answer={type} onClick={() => controller.chooseBreakType(type)}>
          {t(`type.${type}`)}
        </button>
      ))}
      bottom={(
        <BottomRow
          left={<button type="button" className="k-btn k-btn-exit k-btn-small" onClick={controller.back}>{t('common.back')}</button>}
          right={<ExitButton onClick={controller.exit} />}
        />
      )}
    />
  );
}

function MealQuestionStep({ over30, focusSeq, controller }: { over30: boolean; focusSeq: number; controller: KioskController }): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  return (
    <QuestionFrame
      screen="mealQuestion"
      info={(
        <>
          <p className="k-not-ended" role="status">{t('meal.notEnded')}</p>
          {over30 ? <p className="k-eyebrow k-eyebrow-alert" role="alert">{t('meal.over30')}</p> : null}
          <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('meal.question')}</h1>
          <p className="k-pay-line">{t('meal.payLine')}</p>
          <p className="k-q-help">{t('meal.help')}</p>
        </>
      )}
      answers={(
        <>
          <button type="button" className="k-btn k-answer" data-lock="fwd" data-kiosk-answer="no-work" onClick={() => controller.answerMeal(true)}>
            {t('meal.no')}
          </button>
          <button type="button" className="k-btn k-answer" data-lock="fwd" data-kiosk-answer="some-work" onClick={() => controller.answerMeal(false)}>
            {t('meal.yes')}
          </button>
        </>
      )}
      bottom={(
        <BottomRow
          left={<button type="button" className="k-btn k-btn-exit k-btn-small" onClick={controller.back}>{t('common.back')}</button>}
          right={<ExitButton onClick={controller.exit} />}
        />
      )}
    />
  );
}
