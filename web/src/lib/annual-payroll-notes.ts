/**
 * Staff words for the annual summary's paychecks whose employer contribution
 * copies can't be settled (AnnualPayrollSummary counts each possible copy once).
 */
export function unconfirmedEmployerNote(count: number): string {
  const one = count === 1;
  const paychecks = one ? '1 legacy paycheck has' : `${count} legacy paychecks have`;
  return `${paychecks} ambiguous employer contribution history: each possible copy is counted once. Reconcile ${one ? 'its' : 'their'} components before relying on this total.`;
}

/**
 * Client words for the same paychecks, under the year's cost: "Ask {firm}
 * before using this number."
 */
export function clientUnconfirmedEmployerNote(count: number, firm: string): string {
  const paychecks = count === 1 ? '1 older paycheck has' : `${count} older paychecks have`;
  return `${paychecks} employer amounts we couldn't confirm. Ask ${firm} before using this number.`;
}
