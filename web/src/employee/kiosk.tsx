import { useCallback, useEffect, useState, type ReactElement, type ReactNode } from 'react';
import { KIOSK_DEVICE_TOKEN_STORAGE_KEY } from './kiosk-api';
import { BreakTypeScreen } from './kiosk/BreakTypeScreen';
import { CheckScreen } from './kiosk/CheckScreen';
import { CountdownScreen } from './kiosk/CountdownScreen';
import type { IdleBanners } from './kiosk/delivery';
import { Frame } from './kiosk/Frame';
import { formatClock, t } from './kiosk/i18n';
import { IdleScreen } from './kiosk/IdleScreen';
import { MealQuestionScreen } from './kiosk/MealQuestionScreen';
import { Panel } from './kiosk/Panel';
import { SaveFailedScreen } from './kiosk/SaveFailedScreen';
import { SavingScreen } from './kiosk/SavingScreen';
import { SetupReadyScreen } from './kiosk/SetupReadyScreen';
import { SetupScreen } from './kiosk/SetupScreen';
import { SwitchWorkScreen } from './kiosk/SwitchWorkScreen';
import { StoppedEarlierScreen } from './kiosk/StoppedEarlierScreen';
import { ShortShiftScreen } from './kiosk/ShortShiftScreen';
import type { KioskState, WorkerState } from './kiosk/state';
import { StillHereDialog } from './kiosk/StillHereDialog';
import { StopScreen } from './kiosk/StopScreen';
import { SuccessScreen } from './kiosk/SuccessScreen';
import { SwitchDeviceDialog } from './kiosk/SwitchDeviceDialog';
import { TapGuardContext, useTapGuard } from './kiosk/tapGuard';
import { monotonicNow, useMonotonicTick } from './kiosk/timers';
import { UnconfirmedScreen } from './kiosk/UnconfirmedScreen';
import { breakOptionsOf, breakTypesFor, leavingOffered, sessionServerNow, useKioskController, type KioskController } from './kiosk/useKioskController';
import { WorkedLunchButton } from './kiosk/WorkedLunchButton';
import { successContent } from './kiosk/view';
import { WorkerScreen } from './kiosk/WorkerScreen';
import { KioskCutoffNotice } from './kiosk/CutoffNotice';
import { cutoffNoticeKey, rememberCutoffNotice, type CutoffNoticeMemory, type CutoffNoticeOutcome } from './kiosk/cutoffNoticeMemory';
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
  const [switchOpen, setSwitchOpen] = useState(false);
  useEffect(() => {
    if (model.state.kind !== 'idle') setSwitchOpen(false);
  }, [model.state.kind]);
  // The forward lock and the landing guard restart on every screen change, page change, and
  // when a modal dialog (Still here or Switch time clock) opens or closes (4.22).
  const dialogKey = stillHereOpen(model.state) ? 'dialog' : switchOpen ? 'switch' : '';
  const guard = useTapGuard(`${model.screenSeq}:${dialogKey}`);
  return (
    <TapGuardContext.Provider value={guard}>
      <KioskBody controller={controller} switchOpen={switchOpen} onSwitchOpenChange={setSwitchOpen} />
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

function KioskBody({
  controller,
  switchOpen,
  onSwitchOpenChange,
}: {
  controller: KioskController;
  switchOpen: boolean;
  onSwitchOpenChange: (open: boolean) => void;
}): ReactElement {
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
  // What the worker did with the cutoff notice (#879) outlives any one screen: the break and meal
  // questions replace the worker screen, and coming back must not ask again. Keys carry the session
  // token, so the next worker starts clean.
  const [cutoffMemory, setCutoffMemory] = useState<CutoffNoticeMemory>({});
  // Lunches reported as worked (W-B) stay reported however the screens change: the success
  // screen, the next PIN entry and the break screens all read this.
  const [lunchReported, setLunchReported] = useState<Record<string, true>>({});
  const rememberLunchReport = useCallback((breakId: string) => {
    setLunchReported((current) => (current[breakId] ? current : { ...current, [breakId]: true }));
  }, []);
  const sessionToken = state.kind === 'worker' ? state.session.token : null;
  const rememberCutoff = useCallback(
    (key: string, outcome: CutoffNoticeOutcome) => {
      if (sessionToken) setCutoffMemory((current) => rememberCutoffNotice(current, sessionToken, key, outcome));
    },
    [sessionToken],
  );

  switch (state.kind) {
    case 'booting':
      return (
        <Frame variant={device ? 'company' : 'generic'} companyName={device?.company_name} siteName={device?.site_name} deviceName={device?.name}>
          <main className="k-body" data-kiosk-screen="booting">
            <div className="k-center" role="status">
              <span className="k-spin" aria-hidden="true" />
              <h1 tabIndex={-1}>{t('boot.text')}</h1>
            </div>
          </main>
        </Frame>
      );

    case 'setup': {
      // An unpaired tablet has no company yet: a neutral clock and "Time clock" (4.1).
      const hasReturn = state.fromStop !== null || state.fromIdle === true;
      return (
        <Frame
          variant={hasReturn && device ? 'company' : 'generic'}
          companyName={device?.company_name}
          siteName={device?.site_name}
          deviceName={state.fromIdle ? device?.name : undefined}
        >
          <SetupScreen
            fromStop={hasReturn}
            busy={state.busy}
            error={state.error}
            focusSeq={model.screenSeq}
            onConnect={controller.pair}
            onEdit={controller.setupEdit}
            onBack={hasReturn ? controller.setupBack : undefined}
          />
        </Frame>
      );
    }

    case 'setupReady':
      return (
        <Frame variant="company" companyName={state.device.company_name} siteName={state.device.site_name} deviceName={state.device.name}>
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
        <Frame variant={device ? 'company' : 'generic'} companyName={device?.company_name} siteName={device?.site_name} deviceName={device?.name}>
          <StopScreen
            reason={state.reason}
            requiresManager={state.requiresManager}
            managerLock={state.managerLock}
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
        <Frame
          variant="company"
          companyName={device?.company_name}
          siteName={device?.site_name}
          deviceName={device?.name}
          onManager={device ? () => onSwitchOpenChange(true) : undefined}
          managerHidden={state.kind !== 'idle' || state.entry.code !== '' || state.entry.digits !== ''}
        >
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
            dialogOpen={switchOpen}
          />
          {switchOpen && state.kind === 'idle' && device ? (
            <SwitchDeviceDialog
              deviceName={device.name}
              onCancel={() => onSwitchOpenChange(false)}
              onConfirm={() => {
                onSwitchOpenChange(false);
                controller.openSetup();
              }}
            />
          ) : null}
        </Frame>
      );

    case 'worker':
      return (
        <WorkerViews
          state={state}
          controller={controller}
          now={now}
          cutoffMemory={cutoffMemory}
          onCutoffOutcome={rememberCutoff}
          lunchReported={lunchReported}
          onLunchReported={rememberLunchReport}
        />
      );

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
      const reportable = state.lunchReport && state.session && controller.deviceToken ? state.lunchReport : null;
      const lunchReport = reportable && state.session && controller.deviceToken ? (
        <WorkedLunchButton
          deviceToken={controller.deviceToken}
          sessionToken={state.session.token}
          breakId={reportable.breakId}
          sent={Boolean(lunchReported[reportable.breakId])}
          onSent={rememberLunchReport}
          disabled={state.undoing}
        />
      ) : null;
      // Once the worker reported working through this lunch, Undo (back onto lunch) no longer fits.
      const reportedHere = Boolean(reportable && lunchReported[reportable.breakId]);
      return (
        <Frame variant="company" companyName={device?.company_name} siteName={device?.site_name}>
          <SuccessScreen
            content={successContent(state.result, state.pending, name, device?.site_name ?? '', config.timezone, {
              mealReliefQuestion: session?.data.worker.meal_relief_question === true,
            })}
            clearsAt={state.clearsAt}
            windowMs={state.windowMs}
            bumpUntil={state.bumpUntil}
            newShift={state.nextSession !== null}
            canUndo={state.canUndo && !reportedHere}
            undoing={state.undoing}
            undoError={state.undoError}
            now={now}
            focusSeq={model.screenSeq}
            onDone={controller.done}
            onNewShift={controller.newShift}
            onUndo={controller.undo}
            lunchReport={lunchReport}
          />
        </Frame>
      );
    }

    default:
      return <main className="k-body" data-kiosk-screen="pending" />;
  }
}

/** Every worker view, with This isn't me in the header and Still here over it (4.1, 4.13). */
function WorkerViews({
  state,
  controller,
  now,
  cutoffMemory,
  onCutoffOutcome,
  lunchReported,
  onLunchReported,
}: {
  state: WorkerState;
  controller: KioskController;
  now: number;
  cutoffMemory: CutoffNoticeMemory;
  onCutoffOutcome: (key: string, outcome: CutoffNoticeOutcome) => void;
  lunchReported: Record<string, true>;
  onLunchReported: (breakId: string) => void;
}): ReactElement {
  const { model } = controller;
  const { config } = model;
  const device = config.device;
  const serverNow = sessionServerNow(state.session, config.serverClock, now);
  const focusSeq = model.screenSeq;
  const cutoff = state.session.data.cutoff_notice;
  const cutoffNotice = cutoff && controller.deviceToken ? (
    <KioskCutoffNotice
      key={`${cutoff.notice_id}:${cutoff.stage}`}
      notice={cutoff}
      deviceToken={controller.deviceToken}
      sessionToken={state.session.token}
      outcome={cutoffMemory[cutoffNoticeKey(state.session.token, cutoff)]}
      onOutcome={onCutoffOutcome}
    />
  ) : null;
  // The next PIN entry also offers the newest recent lunch (W-B v2.1), in the notice slot, never band A.
  const worker = state.session.data.worker;
  const recentLunch = worker.status !== 'on_break' ? (worker.reportable_lunches ?? [])[0] ?? null : null;
  const recentLunchStart = recentLunch ? Date.parse(recentLunch.started_at) : Number.NaN;
  const lunchReport = recentLunch && controller.deviceToken ? (
    <div className="k-notice" data-kiosk-recent-lunch="">
      <WorkedLunchButton
        key={recentLunch.break_id}
        deviceToken={controller.deviceToken}
        sessionToken={state.session.token}
        breakId={recentLunch.break_id}
        sub={Number.isFinite(recentLunchStart) ? t('actions.workedLunchSub', { time: formatClock(recentLunchStart, config.timezone) }) : null}
        sent={Boolean(lunchReported[recentLunch.break_id])}
        onSent={onLunchReported}
      />
    </div>
  ) : null;
  const breakOptions = breakOptionsOf(worker, config.breakTypes);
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
          onStoppedEarlier={state.view === 'shiftCheck' ? controller.openStoppedEarlier : undefined}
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
          onStoppedEarlier={controller.openStoppedEarlier}
          onBack={controller.back}
          onExit={controller.exit}
        />
      );
      break;
    case 'breakType':
      view = (
        <BreakTypeScreen
          lengths={state.session.data.worker}
          types={breakTypesFor(state.session.data.worker, config.breakTypes)}
          options={breakOptions}
          focusSeq={focusSeq}
          onChoose={controller.chooseBreakType}
          onBack={controller.back}
          onExit={controller.exit}
        />
      );
      break;
    case 'switchWork':
      view = (
        <SwitchWorkScreen
          worker={state.session.data.worker}
          serverNow={controller.serverNow}
          timeZone={config.timezone}
          focusSeq={focusSeq}
          busy={controller.switchBusy}
          notice={state.notice}
          switched={state.switched ?? null}
          onSwitch={controller.switchWork}
          onBack={controller.back}
          onDone={controller.exit}
          onExit={controller.exit}
        />
      );
      break;
    case 'stoppedEarlier':
      view = (
        <StoppedEarlierScreen
          worker={state.session.data.worker}
          serverNow={controller.serverNow}
          timeZone={config.timezone}
          focusSeq={focusSeq}
          busy={controller.stoppedEarlierBusy}
          notice={state.notice}
          saved={state.stoppedEarly ?? null}
          onSave={controller.saveStoppedEarlier}
          onBack={controller.back}
          onDone={controller.exit}
          onExit={controller.exit}
        />
      );
      break;
    case 'mealQuestion':
      view = (
        <MealQuestionScreen
          state={state}
          serverNow={serverNow}
          focusSeq={focusSeq}
          onAnswer={controller.answerMeal}
          onBack={controller.back}
          onExit={controller.exit}
        />
      );
      break;
    default:
      view = (
        <WorkerScreen
          state={state}
          serverNow={serverNow}
          timeZone={config.timezone}
          breakTypes={breakTypesFor(state.session.data.worker, config.breakTypes)}
          breakOptions={breakOptions}
          lunchReport={lunchReport}
          leaving={leavingOffered(state.session.data.worker)}
          focusSeq={focusSeq}
          onClockIn={controller.clockIn}
          onClockOut={controller.clockOut}
          onStartBreak={controller.startBreak}
          onStartBreakType={controller.chooseBreakType}
          onEndBreak={controller.endBreak}
          onLeaving={controller.reportLeaving}
          onPage={controller.page}
          onExit={controller.exit}
          onPayStub={state.session.data.worker.pay_stub_requests ? controller.requestPayStub : undefined}
          payStubBusy={controller.payStubBusy}
          onSwitchWork={state.session.data.worker.work_switch ? controller.openSwitchWork : undefined}
          onStoppedEarlier={controller.openStoppedEarlier}
          cutoffNotice={cutoffNotice}
        />
      );
  }
  return (
    <Frame variant="worker" companyName={device?.company_name} siteName={device?.site_name} deviceName={device?.name} onNotMe={controller.notMe}>
      {view}
      {state.stillHere ? (
        <StillHereDialog
          until={state.stillHere.until}
          now={now}
          limit={state.stillHere.limit}
          context={state.view === 'mealQuestion' ? 'meal' : state.stoppedEarly ? 'stopped' : state.switched ? 'saved' : 'default'}
          onYes={controller.stillHereYes}
          onExit={controller.stillHereExit}
        />
      ) : null}
    </Frame>
  );
}
