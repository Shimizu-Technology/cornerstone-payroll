import type { PayPeriod, PayrollItem } from '@/types';

type Period = Pick<PayPeriod, 'can_issue_corrective_paycheck' | 'cycle'>;
type Item = Pick<PayrollItem, 'employment_type' | 'voided' | 'payroll_included'>;

/**
 * Whether Correct is offered for this paycheck. One rule for the Correct
 * button in Results, "Fix one person’s pay" in Activity and the header link:
 * a finished regular payroll (the server's can_issue_corrective_paycheck, never
 * a bonus-only or corrective run),
 * an employee (not a contractor), and a paycheck that wasn't voided or
 * reversed, as IssueCorrectivePaycheckService requires.
 */
export function canCorrectPaycheck(payPeriod: Period | null | undefined, item: Item): boolean {
  return !!payPeriod?.can_issue_corrective_paycheck && payPeriod.cycle !== 'supplemental' && item.employment_type !== 'contractor' && !item.voided && item.payroll_included !== false;
}

/** Someone on this payroll can be corrected, so pointing staff at Correct helps. */
export function anyCorrectablePaycheck(payPeriod: Period | null | undefined, items: readonly Item[] | null | undefined): boolean {
  return (items ?? []).some(item => canCorrectPaycheck(payPeriod, item));
}
