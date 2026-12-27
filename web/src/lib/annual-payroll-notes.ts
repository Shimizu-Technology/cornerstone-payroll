/**
 * Staff words for the annual summary's paychecks whose employer contribution
 * copies can't be settled (AnnualPayrollSummary counts each possible copy once).
 */
export function unconfirmedEmployerNote(count: number): string {
  const paychecks = count === 1 ? '1 legacy paycheck has' : `${count} legacy paychecks have`;
  return `${paychecks} ambiguous employer contribution history: each possible copy is counted once. Reconcile its components before relying on this total.`;
}
