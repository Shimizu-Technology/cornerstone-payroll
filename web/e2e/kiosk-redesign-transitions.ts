// Every screen-changing tap in the landing map (kiosk spec 4.22), as data: how to
// reach the screen it's tapped on, the trigger, the screen it opens, and which
// controls the map allows under the tap there (Exit after Continue, Previous jobs
// after More jobs). Shared by the overlap spec and the double/triple-tap matrix.
import type { Page } from '@playwright/test';
import {
  advance,
  enterPin,
  retryIdle,
  screenIs,
  settle,
  signIn,
  step,
  tap,
  waitForUnconfirmed,
  type KioskOptions,
  type MockState,
  type WorkerName,
} from './kiosk-redesign-fixtures';

type Reach = (page: Page, state: MockState) => Promise<void>;

export interface Transition {
  id: string;
  worker: WorkerName;
  options?: Omit<KioskOptions, 'worker' | 'pseudo'>;
  /** Gets the time clock onto `from`, settled or not; the spec settles before the trigger. */
  reach: Reach;
  from: string;
  trigger: string;
  to: string;
  /** What shows once `to` has arrived, when its name alone can't tell (a switch saves on the screen it was confirmed on). */
  ready?: string;
  /** Controls the map allows under the tap on `to`. */
  allowed?: string[];
  /** A manager or offline step: idle's keypad may sit under the tap at every size, covered by the guard (4.22). */
  managerStep?: boolean;
  /** In the double/triple-tap matrix (spec 11.4 #6): an answer-screen or countdown trigger, Back, Cancel or a "… now". */
  taps?: boolean;
  /** Punches the trigger itself sends (the "… now" taps send one). */
  sends?: number;
  /** Something to do right before the trigger (put the network back, etc.). */
  before?: Reach;
}

export const EXIT = '[data-kiosk-exit]';
const PREV = '[data-kiosk-page="prev"]';
const act = (name: string) => `[data-kiosk-action="${name}"]`;
const answer = (name: string) => `[data-kiosk-answer="${name}"]`;

const signedIn: Reach = (page) => signIn(page);
/** Signed in, then a settled tap on `selector`: the screen it opens. */
const afterTap = (selector: string): Reach => async (page) => {
  await signIn(page);
  await step(page, selector);
  await advance(page, 150);
};
/** `reach`, then a settled tap on `selector` and 300 ms more. */
const thenTap = (reach: Reach, selector: string): Reach => async (page, state) => {
  await reach(page, state);
  await step(page, selector);
  await advance(page, 300);
};
const stillHere: Reach = async (page) => {
  await signIn(page);
  await advance(page, 46_000);
  await page.locator('[data-kiosk-still-here]').waitFor();
};
/** The setup screen with a valid ten-character code typed. */
const codeTyped: Reach = async (page) => {
  await screenIs(page, 'setup');
  await page.locator('#k-pair-input').fill('ABCDE23456');
};

export const TRANSITIONS: Transition[] = [
  // ----- Setup and Time clock ready (W1b) -----
  { id: 'connect→setupReady', worker: 'out', options: { unpaired: true }, reach: codeTyped, from: 'setup', trigger: '.k-connect', to: 'setupReady', managerStep: true },
  {
    id: 'start→idle', worker: 'out', options: { unpaired: true },
    reach: async (page, state) => { await codeTyped(page, state); await step(page, '.k-connect', 'setupReady'); },
    from: 'setupReady', trigger: '.k-ready-start', to: 'idle', managerStep: true,
  },
  {
    id: 'tryAgain(offline)→idle', worker: 'out', options: { statusDown: true },
    reach: async (page) => { await screenIs(page, 'stop'); },
    before: async (_page, state) => { state.statusDown = false; },
    from: 'stop', trigger: 'main[data-kiosk-screen="stop"] .k-btn-ink', to: 'idle', managerStep: true,
  },
  // ----- Idle → worker -----
  { id: 'continue→actions', worker: 'out', reach: (page) => enterPin(page), from: 'idle', trigger: '[data-kiosk-continue]', to: 'worker', allowed: [EXIT], taps: true },
  { id: 'continue→shiftCheck', worker: 'stale', reach: (page) => enterPin(page), from: 'idle', trigger: '[data-kiosk-continue]', to: 'shiftCheck', allowed: [EXIT], taps: true },
  { id: 'continue→breakCheck', worker: 'longBreak', reach: (page) => enterPin(page), from: 'idle', trigger: '[data-kiosk-continue]', to: 'breakCheck', allowed: [EXIT], taps: true },
  { id: 'continue→lost clock-in', worker: 'lost', reach: (page) => enterPin(page), from: 'idle', trigger: '[data-kiosk-continue]', to: 'worker', allowed: [EXIT], taps: true },
  // ----- Worker → question screens -----
  { id: 'clockOut(short)→shortCheck', worker: 'short', reach: signedIn, from: 'worker', trigger: act('clockOut'), to: 'shortCheck', taps: true },
  { id: 'backToWork(meal)→mealQuestion', worker: 'meal', reach: signedIn, from: 'worker', trigger: act('endBreak'), to: 'mealQuestion', taps: true },
  { id: 'goHome(meal)→mealQuestion', worker: 'meal', reach: signedIn, from: 'worker', trigger: act('endBreakOut'), to: 'mealQuestion', taps: true },
  // ----- Check answers, Back, Go back -----
  { id: 'stillWorking→actions', worker: 'stale', reach: signedIn, from: 'shiftCheck', trigger: answer('still_working'), to: 'worker', taps: true },
  { id: 'stillOnBreak→actions', worker: 'longBreak', reach: signedIn, from: 'breakCheck', trigger: answer('still_on_break'), to: 'worker', taps: true },
  { id: 'forgotBreak→actions', worker: 'longBreak', reach: signedIn, from: 'breakCheck', trigger: answer('forgot_break_end'), to: 'worker', taps: true },
  { id: 'goBack(short)→actions', worker: 'short', reach: afterTap(act('clockOut')), from: 'shortCheck', trigger: answer('back'), to: 'worker', taps: true },
  { id: 'back(mealQuestion)→actions', worker: 'meal', reach: afterTap(act('endBreak')), from: 'mealQuestion', trigger: '[data-kiosk-back]', to: 'worker', taps: true },
  // ----- Switch work with one other job: the confirmation -----
  { id: 'switchTo(one job)→confirm', worker: 'twoJobsEarly', reach: signedIn, from: 'worker', trigger: act('switchWork'), to: 'switchWork', taps: true },
  { id: 'cancel(switch)→actions', worker: 'twoJobsEarly', reach: afterTap(act('switchWork')), from: 'switchWork', trigger: answer('cancel'), to: 'worker', taps: true },
  { id: 'switch→switched', worker: 'twoJobsEarly', reach: afterTap(act('switchWork')), from: 'switchWork', trigger: answer('switch'), to: 'switchWork', ready: '[data-kiosk-switched]' },
  // ----- Job pager -----
  { id: 'moreJobs→page 2', worker: 'out', reach: signedIn, from: 'worker', trigger: '[data-kiosk-page="next"]', to: 'worker', allowed: [PREV], taps: true },
  // ----- Immediate durable saves (Item 5) -----
  { id: 'clockIn→success', worker: 'outOne', reach: signedIn, from: 'worker', trigger: act('clockIn'), to: 'success', sends: 1 },
  { id: 'tile→success', worker: 'out', reach: signedIn, from: 'worker', trigger: '[data-kiosk-tile]', to: 'success', sends: 1, taps: true },
  { id: 'clockOut→success', worker: 'working', reach: signedIn, from: 'worker', trigger: act('clockOut'), to: 'success', sends: 1, taps: true },
  { id: 'clockOut→saving', worker: 'working', options: { holdPunches: true }, reach: signedIn, from: 'worker', trigger: act('clockOut'), to: 'saving', sends: 1 },
  { id: 'clockOut→saveFailed', worker: 'working', options: { netDown: true }, reach: signedIn, from: 'worker', trigger: act('clockOut'), to: 'saveFailed', sends: 1 },
  { id: 'startRestBreak→success', worker: 'working', reach: signedIn, from: 'worker', trigger: act('startRestBreak'), to: 'success', sends: 1, taps: true },
  { id: 'startMealBreak→success', worker: 'working', reach: signedIn, from: 'worker', trigger: act('startMealBreak'), to: 'success', sends: 1, taps: true },
  { id: 'startBreak(one type)→success', worker: 'workingOneBreak', reach: signedIn, from: 'worker', trigger: act('startRestBreak'), to: 'success', sends: 1 },
  { id: 'backToWork→success', worker: 'rest', reach: signedIn, from: 'worker', trigger: act('endBreak'), to: 'success', sends: 1 },
  { id: 'backToWork(422 over 30)→mealQuestion', worker: 'meal28', options: { mealRefuse: true }, reach: signedIn, from: 'worker', trigger: act('endBreak'), to: 'mealQuestion', sends: 1 },
  { id: 'goHome→success', worker: 'rest', reach: signedIn, from: 'worker', trigger: act('endBreakOut'), to: 'success', sends: 1 },
  { id: 'leaving→success', worker: 'lost', reach: signedIn, from: 'worker', trigger: act('leaving'), to: 'success', sends: 1, taps: true },
  { id: 'clockOutAnyway→success', worker: 'short', reach: afterTap(act('clockOut')), from: 'shortCheck', trigger: answer('anyway'), to: 'success', sends: 1, taps: true },
  { id: 'forgotOut→success', worker: 'stale', reach: signedIn, from: 'shiftCheck', trigger: answer('forgot_clock_out'), to: 'success', sends: 1, taps: true },
  { id: 'forgotOut(on break)→success', worker: 'staleLongBreak', reach: signedIn, from: 'shiftCheck', trigger: answer('forgot_clock_out'), to: 'success', sends: 1 },
  { id: 'mealNo(back to work)→success', worker: 'meal', reach: afterTap(act('endBreak')), from: 'mealQuestion', trigger: answer('no-work'), to: 'success', sends: 1, taps: true },
  { id: 'mealYes(back to work)→success', worker: 'meal', reach: afterTap(act('endBreak')), from: 'mealQuestion', trigger: answer('some-work'), to: 'success', sends: 1, taps: true },
  { id: 'mealNo(go home)→success', worker: 'meal', reach: afterTap(act('endBreakOut')), from: 'mealQuestion', trigger: answer('no-work'), to: 'success', sends: 1, taps: true },
  { id: 'mealYes(go home)→success', worker: 'meal', reach: afterTap(act('endBreakOut')), from: 'mealQuestion', trigger: answer('some-work'), to: 'success', sends: 1, taps: true },
  { id: 'long still → goHome→success', worker: 'longBreak', reach: afterTap(answer('still_on_break')), from: 'worker', trigger: act('endBreakOut'), to: 'success', sends: 1, taps: true },
  { id: 'long forgot → backToWork→success', worker: 'longBreak', reach: afterTap(answer('forgot_break_end')), from: 'worker', trigger: act('endBreak'), to: 'success', sends: 1 },
  // ----- The chained check (stale shift, then a long break) -----
  { id: 'stillWorking(long break)→chained check', worker: 'staleLongBreak', reach: signedIn, from: 'shiftCheck', trigger: answer('still_working'), to: 'breakCheck', taps: true },
  { id: 'chained stillOnBreak→actions', worker: 'staleLongBreak', reach: afterTap(answer('still_working')), from: 'breakCheck', trigger: answer('still_on_break'), to: 'worker', taps: true },
  { id: 'chained forgotBreak→actions', worker: 'staleLongBreak', reach: afterTap(answer('still_working')), from: 'breakCheck', trigger: answer('forgot_break_end'), to: 'worker', taps: true },
  { id: 'chained still → goHome→success', worker: 'staleLongBreak', reach: thenTap(afterTap(answer('still_working')), answer('still_on_break')), from: 'worker', trigger: act('endBreakOut'), to: 'success', sends: 1 },
  { id: 'chained forgot → backToWork→success', worker: 'staleLongBreak', reach: thenTap(afterTap(answer('still_working')), answer('forgot_break_end')), from: 'worker', trigger: act('endBreak'), to: 'success', sends: 1 },
  // ----- Success Undo (audited post-save reversal) -----
  { id: 'undo→actions', worker: 'working', reach: afterTap(act('clockOut')), from: 'success', trigger: '[data-kiosk-undo]', to: 'worker', taps: true },
  { id: 'undo(break start)→actions', worker: 'working', reach: afterTap(act('startMealBreak')), from: 'success', trigger: '[data-kiosk-undo]', to: 'worker' },
  { id: 'undo(meal go home)→actions', worker: 'meal', reach: thenTap(afterTap(act('endBreakOut')), answer('no-work')), from: 'success', trigger: '[data-kiosk-undo]', to: 'worker' },
  // ----- Results and exits -----
  {
    id: 'tryNow(saveFailed)→success', worker: 'working', options: { netDown: true },
    reach: afterTap(act('clockOut')),
    before: async (page, state) => { await retryIdle(page); state.netDown = false; },
    from: 'saveFailed', trigger: act('retry'), to: 'success', sends: 1,
  },
  { id: 'done→idle', worker: 'working', reach: afterTap(act('clockOut')), from: 'success', trigger: '[data-kiosk-done]', to: 'idle', taps: true },
  { id: 'done(break success)→idle', worker: 'meal', reach: thenTap(afterTap(act('endBreakOut')), answer('no-work')), from: 'success', trigger: '[data-kiosk-done]', to: 'idle' },
  { id: 'newShift→actions', worker: 'stale', reach: afterTap(answer('forgot_clock_out')), from: 'success', trigger: '[data-kiosk-new-shift]', to: 'worker' },
  { id: 'exit→idle', worker: 'working', reach: signedIn, from: 'worker', trigger: EXIT, to: 'idle', taps: true },
  { id: 'notMe→idle', worker: 'working', reach: signedIn, from: 'worker', trigger: '.k-hdr-btn', to: 'idle' },
  { id: 'exit(mealQuestion)→idle', worker: 'meal', reach: afterTap(act('endBreakOut')), from: 'mealQuestion', trigger: EXIT, to: 'idle' },
  { id: 'exit(chained check)→idle', worker: 'staleLongBreak', reach: afterTap(answer('still_working')), from: 'breakCheck', trigger: EXIT, to: 'idle' },
  { id: 'failedExit→idle', worker: 'working', options: { netDown: true }, reach: afterTap(act('clockOut')), from: 'saveFailed', trigger: EXIT, to: 'idle' },
  {
    id: 'unconfirmedExit→idle', worker: 'working', options: { netDown: true, grantSeconds: 22 },
    reach: async (page, state) => {
      await afterTap(act('clockOut'))(page, state);
      await waitForUnconfirmed(page);
    },
    from: 'unconfirmed', trigger: EXIT, to: 'idle',
  },
  // ----- Still here? -----
  { id: 'stillHereExit→idle', worker: 'working', reach: stillHere, from: 'worker', trigger: '.k-dialog .k-dialog-exit', to: 'idle' },
  { id: 'stillHereYes→worker', worker: 'working', reach: stillHere, from: 'worker', trigger: '.k-dialog .k-btn-ink', to: 'worker', taps: true },
];

/** Reaches `t.from`, settles, and runs `t.before`: ready for the trigger tap. */
export async function reachTrigger(page: Page, state: MockState, t: Transition): Promise<void> {
  await t.reach(page, state);
  await screenIs(page, t.from);
  await settle(page);
  await t.before?.(page, state);
}

export { tap };
