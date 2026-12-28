import type { ReactElement } from 'react';
import { clientPeriodState, type ClientPeriodFacts } from '@/lib/clientPeriodState';
import { formatDate } from '@/lib/display-date';
import { useFirmName } from '@/hooks/useFirmName';

/** Where a client's next payroll stands: its pay date, its status, and what that means. */
export function OpenPeriodStatus({ period }: { period: ClientPeriodFacts & { pay_date?: string | null } }): ReactElement {
  const state = clientPeriodState(period, useFirmName());
  return (
    <>
      <p className="text-sm">{period.pay_date ? `${state.payDateLabel} ${formatDate(period.pay_date)}` : 'Pay date to be set'} · {state.badge}</p>
      {state.sentence && <p className="text-sm">{state.sentence}{state.key === 'not_started' ? ' The pay date is set when they do.' : ''}</p>}
    </>
  );
}
