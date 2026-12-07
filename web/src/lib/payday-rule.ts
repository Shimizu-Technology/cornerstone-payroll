import type { PaydayDecision } from '@/services/api';

// Whether saving this pay date needs staff to confirm it: a pay date in another
// calendar year than the scheduled one (it changes the wages' tax year), or a
// date the payday rule only proposed. The API refuses the save without it.
export function paydayNeedsConfirmation(decision: PaydayDecision | null, payDate: string): boolean {
  if (!decision || !payDate) return false;
  if (payDate.slice(0, 4) !== decision.scheduled_on.slice(0, 4)) return true;
  return decision.status === 'needs_decision' && payDate === decision.pay_on && decision.pay_on !== decision.scheduled_on;
}
