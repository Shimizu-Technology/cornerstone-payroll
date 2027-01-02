import { apiErrorCode } from '@/lib/api-error-code';
import { payRunPath } from '@/lib/routes';
import type { PayrollSourceFreshness } from '@/types';

// The payment holds that PayrollSourceFreshness puts on a committed pay run
// under the W-F hold rule, and the plain words each one shows (design
// TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21, section 4).
//
// These two holds exist only while PAYROLL_SOURCE_HOLD_RULE is on. With it
// off, the API never sends them, so every screen keeps today's words.

export type PayrollSourceHoldCode = 'payroll_source_unconfirmed' | 'payroll_source_missing_seal';

// The server's exact sentences (PayrollSourceFreshness UNCONFIRMED_RELEASE_MESSAGE
// and MISSING_SEAL_RELEASE_MESSAGE), for a response from an API older than
// hold_code / source_payment_hold_code.
const SERVER_MESSAGES: Record<string, PayrollSourceHoldCode> = {
  "Time clock hours were recorded for dates this payroll covers, but they weren't part of it when it was committed. An Organization Admin needs to check whether those hours were already paid before payment is released.":
    'payroll_source_unconfirmed',
  "This payroll was paid from time clock hours, but its saved time record is missing. Contact support with this pay run's pay date. Admins can't clear this one.":
    'payroll_source_missing_seal',
};

// The code decides whenever the API sent one (null included: then it isn't a
// W-F hold). Only a response without the field falls back to the sentence.
export function payrollSourceHoldCode(message?: string | null, code?: string | null): PayrollSourceHoldCode | undefined {
  if (code !== undefined) return code === 'payroll_source_unconfirmed' || code === 'payroll_source_missing_seal' ? code : undefined;
  return message ? SERVER_MESSAGES[message] : undefined;
}

// Under the rule, an approved run whose time came in after approval can't be
// committed or client-approved until it's approved again.
export const TIME_AFTER_APPROVAL_CODE = 'payroll_source_time_after_approval';
export const TIME_AFTER_APPROVAL = 'Time was recorded for this payroll after it was approved. Unapprove it, recalculate, and approve it again.';

export const SOURCE_HOLD_TITLE = 'Printing is paused for this payroll';

export const SOURCE_HOLD_BODY: Record<PayrollSourceHoldCode, string> = {
  payroll_source_unconfirmed: "Time clock hours were recorded for dates this payroll covers, but they weren't part of it when it was committed. "
    + 'Someone needs to check whether those hours were already paid. Nothing is wrong with the checks themselves, and no amounts have changed.',
  payroll_source_missing_seal: "This payroll was paid from time clock hours, but its saved time record is missing. Contact support with this pay run's pay date. "
    + "Admins can't clear this one.",
};

export const REVIEW_TIME_ACTION = 'Review time for this payroll';
export const OPEN_PAY_RUN_ACTION = 'Open the pay run';

export const UNCONFIRMED_NEXT_STEP_ADMIN = 'Review the hours and mark each worker as already paid or still owed. It takes your second sign-in step.';
export const UNCONFIRMED_NEXT_STEP_OTHERS = `Ask an Organization Admin to open this pay run and choose ${REVIEW_TIME_ACTION}. `
  + "Don't write replacement checks by hand: the hours could be paid twice.";

export const SOURCE_HOLD_OTHER_CHECKS = 'Other checks on this pay run wait as well, because the print file covers the whole pay run.';
export const SOURCE_HOLD_ROW_NOTE = "Waiting on this payroll's time review. See the note at the top.";

export const CONFIRM_TITLE = 'Were these hours already paid?';
export const DECISION_LABELS = {
  already_paid: 'Already paid in this payroll',
  still_owed: 'Still owed',
} as const;
export type PayrollTimeDecision = keyof typeof DECISION_LABELS;

export const OWED_NEXT_STEP = 'Next, choose the payroll that will pay them. Printing starts again after that.';
export const CONFIRM_SUCCESS = 'Time confirmed. You can print these checks.';
export const ALREADY_LATE = 'This time is already late. Choose the earliest payroll you can.';

// "Time changed after commit" on a run whose time was confirmed. A
// confirmation is recorded only with the rule on, so the words never show
// with it off.
export const CONFIRMED_RUN_CHANGED_BODY = 'Someone changed time after this payroll was committed. The amounts on these checks stay the same. '
  + 'The change has to be assigned to a later payroll before these checks can be printed.';

// Every hold the rule puts on a committed payroll. Time that changed after
// commit holds payment with the rule off as well, and keeps its old words
// there, so a screen asks for these only once it knows the rule is on.
export type PaymentHoldCode = PayrollSourceHoldCode | 'payroll_source_changed';

export function paymentHoldCode(code?: string | null): PaymentHoldCode | undefined {
  return code === 'payroll_source_changed' ? code : payrollSourceHoldCode(null, code ?? null);
}

/** The hold on a committed payroll from its time check, or undefined with the rule off. */
export function paymentHoldOn(freshness?: PayrollSourceFreshness | null): PaymentHoldCode | undefined {
  if (!freshness?.applies || freshness.hold_rule !== 'on' || freshness.release_allowed !== false) return undefined;
  return paymentHoldCode(freshness.code);
}

/** The hold a refusal names. The server names it, with its payroll, only while the rule is on. */
export function paymentHoldFromError(error: unknown): { code: PaymentHoldCode; payPeriodId: number } | undefined {
  const code = paymentHoldCode(apiErrorCode(error));
  const payPeriodId = (error as { data?: { pay_period_id?: unknown } } | null)?.data?.pay_period_id;
  return code && typeof payPeriodId === 'number' ? { code, payPeriodId } : undefined;
}

export const HOLD_SECTION_ID = 'payroll-source-freshness';
/** The pay run's own time check, where a hold is explained and cleared. */
export function paymentHoldPath(companyId: number, payPeriodId: number): string {
  return `${payRunPath(companyId, payPeriodId, 'work')}#${HOLD_SECTION_ID}`;
}

/** What is on hold, why, and the next step, for a screen away from the pay run. */
export function paymentHoldWords(code: PaymentHoldCode, canConfirmTime: boolean): string {
  if (code === 'payroll_source_changed') return CONFIRMED_RUN_CHANGED_BODY;
  if (code === 'payroll_source_missing_seal') return SOURCE_HOLD_BODY[code];
  return `${SOURCE_HOLD_BODY[code]} ${canConfirmTime ? UNCONFIRMED_NEXT_STEP_ADMIN : UNCONFIRMED_NEXT_STEP_OTHERS}`;
}

/** A tax or other payment can't be marked printed or paid during a hold. */
export const ALREADY_SENT_PAYMENT = 'If you already sent this payment, record it once the hold is cleared.';

export const REPLACE_DURING_HOLD = "This payroll is on hold. You can fix the amount now. The new check can't be printed until the hold is cleared.";

export const VOIDED_NOTHING_TO_CONFIRM = "This payroll was voided, so there is no time to confirm and nothing to print.";
export const NOTHING_LEFT_TO_CONFIRM = 'There is no time left to confirm. This payroll isn\'t on hold.';

const REGISTER_NOT_PRINTED: Record<PaymentHoldCode, string> = {
  payroll_source_unconfirmed: "Time clock hours came in after this payroll was committed, so it can't print yet. An Organization Admin checks whether they were already paid.",
  payroll_source_changed: "Someone changed time after this payroll was committed, so it can't print yet. The change has to be assigned to a later payroll first.",
  payroll_source_missing_seal: "This payroll's saved time record is missing, so it can't print yet. Contact support with the pay date.",
};

const KEEP_THE_PAPER = "Keep this paper check and don't hand it out until the hold is cleared.";
const REGISTER_PRINTED: Record<PaymentHoldCode, string> = {
  payroll_source_unconfirmed: `Time clock hours came in after this payroll was committed. ${KEEP_THE_PAPER} An Organization Admin checks whether they were already paid.`,
  payroll_source_changed: `Someone changed time after this payroll was committed. ${KEEP_THE_PAPER} The change has to be assigned to a later payroll first.`,
  payroll_source_missing_seal: `This payroll's saved time record is missing. ${KEEP_THE_PAPER} Contact support with the pay date.`,
};

/** The check register's line on a held check: why, what to do with one already on paper, and who can clear it. */
export function registerHoldReason(code: PaymentHoldCode, issueState?: string | null): string {
  return (issueState === 'printed' ? REGISTER_PRINTED : REGISTER_NOT_PRINTED)[code];
}
