import { useEffect, useRef, useState, type ReactNode } from 'react';
import { Link } from 'react-router';
import { ArrowLeft } from 'lucide-react';
import { HelpTip } from '@/components/ui/help-tip';
import { formatDate, formatDateRange, payPeriodStatusConfig } from '@/lib/utils';
import { appScroller, onAppScroll } from '@/lib/app-scroll';
import { FIRM_APPROVED_TEXT, staffClientApprovalStatus } from '@/lib/payrollClientCommitReason';
import type { PayPeriod } from '@/types';

const purposes: Record<string, string> = { regular: 'Regular', off_cycle_tips: 'Off-cycle tips', bonus: 'Bonus', commission: 'Commission', correction: 'Correction', final: 'Final paycheck', adjustment: 'Adjustment' };

export function PayRunRecordHeader({ payRun, client, returnTo, attention, information, actions, totals }: {
  payRun: PayPeriod; client?: string; returnTo: string; attention: ReactNode; information?: ReactNode; actions?: ReactNode; totals?: ReactNode;
}) {
  const header = useRef<HTMLElement>(null);
  const [collapsed, setCollapsed] = useState(false);
  useEffect(() => {
    const update = () => setCollapsed(appScroller(header.current).scrollTop > 80);
    update();
    return onAppScroll(header.current, update);
  }, [payRun.id]);
  const purpose = payRun.correction_status === 'correction' ? 'Correction'
    : payRun.cycle === 'supplemental' && payRun.run_purpose === 'regular' ? 'Off-cycle supplemental'
      : purposes[payRun.run_purpose] || payRun.run_purpose;
  const voided = payRun.correction_status === 'voided';
  const clientApproval = voided ? undefined : staffClientApprovalStatus(payRun);
  const status = voided ? 'Voided' : clientApproval || payPeriodStatusConfig[payRun.status]?.label || payRun.status;
  return <><div className="pointer-events-none sticky top-(--app-sticky-top) z-30 h-0 sm:hidden" aria-hidden={!collapsed}><div className={`border-b border-neutral-200 bg-white px-4 py-3 text-sm font-semibold text-neutral-950 transition-opacity duration-150 ease-out ${collapsed ? 'opacity-100' : 'invisible opacity-0'}`}>{formatDateRange(payRun.start_date, payRun.end_date)} · {status}{clientApproval && ` · ${FIRM_APPROVED_TEXT}`}</div></div><header ref={header} className="border-b border-neutral-200 bg-white px-4 pt-4 sm:px-6 lg:px-8" aria-label="Pay run identity">
    <Link to={returnTo} className="mb-2 inline-flex min-h-11 items-center gap-1 text-sm font-semibold text-neutral-600 hover:text-primary-800 sm:min-h-9"><ArrowLeft className="h-4 w-4" aria-hidden="true" />Back</Link>
    <div className="grid grid-cols-1 gap-3 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-start">
      <div className="min-w-0">
        <h1 className="font-display text-2xl font-extrabold tracking-tight text-neutral-950">{formatDateRange(payRun.start_date, payRun.end_date)}</h1>
        <p className="mt-1 break-words text-sm text-neutral-600">{client && <>{client} · </>}Pay date {formatDate(payRun.pay_date)} · {purpose} · Run #{payRun.id}</p>
        {payRun.pay_date_shift_reason && payRun.scheduled_pay_date && payRun.scheduled_pay_date !== payRun.pay_date && (
          <p className="mt-1 break-words text-xs text-neutral-600">Scheduled for {formatDate(payRun.scheduled_pay_date)}. {payRun.pay_date_shift_reason}</p>
        )}
      </div>
    <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1 text-sm sm:col-span-2 sm:row-start-2" aria-label="Payroll status and attention">
      <span className="inline-flex items-center gap-2 font-semibold text-neutral-950"><span aria-hidden="true" className={`h-2 w-2 rounded-full ${voided ? 'bg-danger-700' : payRun.status === 'committed' ? 'bg-success-700' : 'bg-primary-700'}`} />{status}{payRun.parallel_run && <HelpTip label="parallel comparison">This run is isolated from live payroll actions. It can be calculated and reviewed, but never committed, paid, printed, or filed.</HelpTip>}</span>
      {clientApproval && <span className="text-neutral-700">{FIRM_APPROVED_TEXT}</span>}
      <div className="min-w-0 text-neutral-700">{attention}</div>
      {payRun.admin_rollback && <span className="font-medium text-neutral-700">Admin rollback recorded</span>}
      {payRun.rollback_review_required && <span role="status" className="basis-full font-semibold text-warning-800">Review required: an earlier payroll was rolled back</span>}
    </div>
      {information && <p className="text-sm text-neutral-600 sm:col-span-2">{information}</p>}
      {actions && <div className="flex w-full items-start gap-2 sm:col-start-2 sm:row-start-1 sm:w-auto">{actions}</div>}
    </div>
    <div className="mt-4">{totals}</div>
  </header></>;
}
