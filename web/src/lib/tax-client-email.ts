import type { TaxClientEmail, TaxMoveEmailChoice } from '@/services/tax-practice';

/**
 * What a move of one return sends about the client's email, everywhere: the
 * client is emailed only when somebody saw "Email the client" and left it on.
 * A stage may have started emailing since the page loaded, so every other
 * move says not to, and why it couldn't have gone anyway is recorded first.
 */
export const emailChoice = (emailClient?: boolean): TaxMoveEmailChoice => (emailClient ? {} : { skipClientEmail: true, realSkipReason: true });

/** Whether the stage emails clients now and didn't when the page read it, or the other way round. */
export const stageEmailChanged = (stage: { notify_client: boolean } | undefined, email: TaxClientEmail | null | undefined): boolean => (
  Boolean(email) !== Boolean(stage?.notify_client)
);

/** How long an email waits before it goes, from the server's own times. */
function minutesUntilSent(email: TaxClientEmail): number {
  const wait = email.deliver_after ? Date.parse(email.deliver_after) - Date.parse(email.created_at) : NaN;
  return Number.isFinite(wait) ? Math.max(1, Math.round(wait / 60_000)) : 5;
}

/**
 * What to say about the client's email after a move, from what the server says
 * it did with it. `asked` is whether staff saw the email part before the move.
 * Nothing when they didn't and there was no email to send.
 */
export function clientEmailOutcome(email: TaxClientEmail | null | undefined, asked: boolean): string | undefined {
  if (!email) return asked ? 'The client wasn’t emailed.' : undefined;
  const minutes = minutesUntilSent(email);
  if (email.status === 'pending') return `The client will be emailed in ${minutes} ${minutes === 1 ? 'minute' : 'minutes'}.`;
  if (email.status === 'sent') return 'The client was emailed.';
  if (email.skip_reason && email.skip_reason !== 'staff_skipped' && email.skip_label) {
    return `The client wasn’t emailed: ${email.skip_label.charAt(0).toLowerCase()}${email.skip_label.slice(1).replaceAll('\'', '’')}.`;
  }
  return asked ? 'The client wasn’t emailed.' : 'This stage emails clients now, and the client wasn’t emailed.';
}
