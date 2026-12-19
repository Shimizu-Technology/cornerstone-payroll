import { Link } from 'react-router';
import { formatDate } from '@/lib/display-date';
import { formatGuamDate, formatGuamDateTime } from '@/lib/utils';
import type { NonEmployeeCheck } from '@/types';
import { confirmedByLabel } from '@/pages/check-catch-up/catchUps';
import { NonEmployeeCheckHistory } from './NonEmployeeCheckHistory';
import { OUTSIDE_APP, paymentLinkPath } from './paymentStatus';

const METHOD_LABELS: Record<string, string> = {
  check: 'Paper check', ach: 'ACH', eftps: 'EFTPS', wire: 'Wire', card: 'Card', cash: 'Cash', other: 'Other',
};

/** 2026-06-30 as 06/30/2026. */
function slashDate(value?: string | null) {
  const match = value?.match(/^(\d{4})-(\d{2})-(\d{2})/);
  return match ? `${match[2]}/${match[3]}/${match[1]}` : '';
}

function money(value: number | string) {
  return Number(value).toLocaleString(undefined, { style: 'currency', currency: 'USD' });
}

/** Why the payment exists: the pay run it came from, or the tax period it pays. */
function paymentReason(check: NonEmployeeCheck, periodLabel: string) {
  if (check.pay_period) {
    return { text: `Pay run PPE ${slashDate(check.pay_period.end_date)}, payday ${slashDate(check.pay_period.pay_date)}`, payPeriodId: check.pay_period.id };
  }
  if (check.pay_period_id) return { text: 'From a pay run', payPeriodId: check.pay_period_id };
  if (check.payment_period_type === 'none') return { text: 'Entered by hand, no tax period', payPeriodId: null };
  return { text: `Tax period ${periodLabel}`, payPeriodId: null };
}

/**
 * Everything about one payment, shown when its row is opened: why it exists,
 * who it's to, the amounts and references, when it was printed and paid and
 * by whom, and its edit history.
 */
export function PaymentDetails({ check, periodLabel }: { check: NonEmployeeCheck; periodLabel: string }) {
  const reason = paymentReason(check, periodLabel);
  const lines = check.line_items || [];
  return (
    <div className="space-y-4 border-t border-neutral-200 bg-neutral-50 px-4 py-4 text-sm">
      <dl className="grid gap-x-6 gap-y-3 sm:grid-cols-2 xl:grid-cols-3">
        <Fact label="Why it exists">
          {reason.payPeriodId
            ? <Link to={`/pay-periods/${reason.payPeriodId}`} className="font-medium text-primary-800 underline underline-offset-2">{reason.text}</Link>
            : reason.text}
          {check.auto_generated_type === 'fit_deposit' && <span className="block text-neutral-600">FIT deposit made from payroll</span>}
          {check.liability_payment && <span className="block text-neutral-600">Pays {money(check.liability_allocated_amount || 0)} of taxes owed</span>}
        </Fact>
        <Fact label="Payee">{check.payable_to}</Fact>
        <Fact label="Amount">{money(check.amount)}</Fact>
        <Fact label="How it’s paid">
          {METHOD_LABELS[check.payment_method] || check.payment_method}
          {check.payment_method === 'check' && (check.check_number ? ` · #${check.check_number}` : ' · no check number')}
        </Fact>
        <Fact label="Payment date">{check.payment_date ? formatDate(check.payment_date) : 'Not set'}</Fact>
        {check.due_date && <Fact label="Due">{formatDate(check.due_date)}</Fact>}
        <Fact label="Memo">{check.memo || 'None'}</Fact>
        <Fact label="Reference">{check.reference_number || 'None'}</Fact>
        <Fact label="Confirmation">{check.confirmation_number || 'None'}</Fact>
        {check.description && <Fact label="Description" wide>{check.description}</Fact>}
        <Fact label="Created">{check.created_by_name ? `${check.created_by_name}, ` : ''}{formatGuamDate(check.created_at)}</Fact>
        <Fact label="Printed">
          {check.printed_at
            ? check.printed_by_name
              ? `${formatGuamDate(check.printed_at)} by ${check.printed_by_name}`
              : `Printed ${formatGuamDate(check.printed_at)} (staff member not recorded)`
            : check.issued_outside_app ? 'Not printed here' : 'Not printed'}
          {check.print_count > 1 && <span className="block text-neutral-600">Printed {check.print_count} times</span>}
        </Fact>
        <Fact label="Paid">
          {check.paid_at ? `${check.payment_date ? formatDate(check.payment_date) : formatGuamDate(check.paid_at)}` : 'Not paid yet'}
          {check.issued_outside_app && <span className="block text-neutral-600">{OUTSIDE_APP.label}</span>}
        </Fact>
        {check.paid_at && (
          <Fact label="Recorded by">
            {check.paid_by_name || 'Not recorded'}, {formatGuamDateTime(check.paid_at)}
            {check.catch_up && <span className="block text-neutral-600">Confirmed by {confirmedByLabel(check.catch_up.confirmed_by)} through Catch up past payments</span>}
          </Fact>
        )}
        {check.paid_at && (
          <Fact label="Payer">{check.payer ? `${check.payer.name} (${check.payer.label})` : 'Payer not recorded'}</Fact>
        )}
        {check.voided && (
          <Fact label="Voided">{check.voided_at ? formatGuamDate(check.voided_at) : 'Voided'}{check.void_reason ? `: ${check.void_reason}` : ''}</Fact>
        )}
        {check.supersession && (
          <Fact label="Superseded" wide>
            Linked {formatGuamDate(check.supersession.linked_at)} to payroll check #{check.supersession.payroll_check_number}. {check.supersession.reason}
          </Fact>
        )}
      </dl>

      {lines.length > 0 && (
        <section aria-label="Voucher lines">
          <h4 className="text-xs font-semibold text-neutral-600">Voucher lines</h4>
          <ul className="mt-2 divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
            {lines.map((line, index) => (
              <li key={line.id ?? index} className="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1 px-3 py-2">
                <span className="min-w-0 [overflow-wrap:anywhere]">
                  {line.description || 'Line'}
                  {line.service_period && <span className="text-neutral-500"> · {line.service_period}</span>}
                  {line.reference_number && <span className="text-neutral-500"> · Ref {line.reference_number}</span>}
                </span>
                <span className="font-medium tabular-nums">{money(line.amount)}</span>
              </li>
            ))}
          </ul>
        </section>
      )}

      <section aria-label="Edit history">
        <h4 className="text-xs font-semibold text-neutral-600">Edit history</h4>
        {check.edit_count
          ? <div className="mt-2 rounded-lg border border-neutral-200 bg-white"><NonEmployeeCheckHistory key={`${check.id}-${check.updated_at}`} checkId={check.id} /></div>
          : <p className="mt-1 text-neutral-600">Not edited since it was created.</p>}
      </section>

      <p className="text-xs text-neutral-500">
        Link to this payment: <Link to={paymentLinkPath(check.id)} className="font-medium text-primary-800 underline underline-offset-2">{`Payment ${check.check_number ? `#${check.check_number}` : check.id}`}</Link>
      </p>
    </div>
  );
}

function Fact({ label, wide, children }: { label: string; wide?: boolean; children: React.ReactNode }) {
  return (
    <div className={wide ? 'sm:col-span-2 xl:col-span-3' : undefined}>
      <dt className="text-xs font-semibold text-neutral-600">{label}</dt>
      <dd className="mt-0.5 text-neutral-900 [overflow-wrap:anywhere]">{children}</dd>
    </div>
  );
}
