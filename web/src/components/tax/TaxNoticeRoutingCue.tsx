import type { ReactElement } from 'react';
import { Signpost } from 'lucide-react';
import type { TaxNoticeRouting } from '@/services/tax-practice';

/** The employer payroll forms the server names (TaxReturn::NOTICE_ROUTING), used until a return supplies them. */
const DEFAULT_PAYROLL_FORMS = ['941', 'W-1', 'SSA', 'W-2'];

/**
 * Shown on every Notice Response, and while one is being created, so each
 * agency letter is logged once, in the right module: employer payroll
 * notices go to Payroll's Agency Notices; income-tax and Guam GRT notices
 * stay in Tax Practice.
 */
export function TaxNoticeRoutingCue({ routing, compact = false }: { routing?: TaxNoticeRouting; compact?: boolean }): ReactElement {
  const forms = routing?.payroll_agency_notice_forms?.length ? routing.payroll_agency_notice_forms : DEFAULT_PAYROLL_FORMS;
  const destination = routing?.payroll_destination ?? 'Payroll Agency Notices';
  return (
    <section
      aria-label="Where this notice belongs"
      className="rounded-2xl border border-warning-300 bg-warning-50 p-4 text-sm leading-6 text-warning-950"
    >
      <p className="flex items-start gap-2 font-bold">
        <Signpost aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
        Is this an employer payroll notice? Log it in {destination}, not here.
      </p>
      <p className="mt-1">
        Letters about Forms {forms.join(', ')} and Guam Department of Labor notices belong in {destination}.
        Income-tax and Guam GRT notices stay here in Tax Practice.
      </p>
      {!compact && (
        <p className="mt-1">
          If one letter covers both, log the payroll part in {destination} and enter its reference below as the
          “Payroll notice reference”.
        </p>
      )}
    </section>
  );
}
