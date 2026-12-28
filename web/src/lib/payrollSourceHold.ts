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

export const SOURCE_HOLD_OTHER_CHECKS = 'Other checks on this pay run wait as well, because a print package covers the whole pay run.';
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
