import type { ReactElement } from 'react';
import { Card, CardContent } from '@/components/ui/card';
import { AskFirm } from '@/components/client-portal/AskFirm';
import { useCompany } from '@/contexts/CompanyContext';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { formatDate } from '@/lib/display-date';
import { comingW2Year, STAFF_W2_ANCHOR, w2DueOn } from '@/lib/staffW2Due';
import { guamToday } from '@/lib/tax-practice';

/**
 * One plain answer to "where are my staff's W-2s?": who prepares them, when
 * they're due, and where staff see theirs. It opens no staff-only report.
 */
export function ClientStaffW2s({ today = guamToday() }: { today?: string }): ReactElement {
  const firm = useFirmName();
  const Firm = sentenceStart(firm);
  const { activeCompany } = useCompany();
  const year = comingW2Year(today);
  const due = w2DueOn(year);
  const moved = !due.endsWith('-01-31');
  const appOn = activeCompany?.employee_portal_enabled === true;
  return (
    <Card id={STAFF_W2_ANCHOR} className="scroll-mt-24 lg:scroll-mt-44">
      <CardContent className="space-y-3 p-4 text-sm leading-6 text-neutral-700 sm:p-6">
        <h2 className="text-lg font-semibold text-neutral-950">Your staff’s W-2s</h2>
        <dl className="space-y-3">
          <div>
            <dt className="font-semibold text-neutral-900">Who prepares them</dt>
            <dd>{Firm} makes your staff’s W-2GU forms (the Guam W-2) from the payroll it runs for you, unless you agreed to file them yourself.</dd>
          </div>
          <div>
            <dt className="font-semibold text-neutral-900">When they’re due</dt>
            <dd>
              The {year} forms are due to your staff by {formatDate(due, { includeWeekday: true })}.
              {moved ? ' January 31 falls on a weekend this time, so the date moves to the next weekday.' : ''}
            </dd>
          </div>
          <div>
            <dt className="font-semibold text-neutral-900">Where your staff see theirs</dt>
            <dd>{appOn
              ? 'In the employee app, under Tax forms. It shows when theirs is due and how it reaches them, and the form itself once it’s posted there.'
              : 'Your company doesn’t use the employee app, so your staff don’t see theirs online.'}</dd>
          </div>
        </dl>
        <AskFirm question="Questions about W-2s?" subject="Staff W-2s"
          body={`A question about our staff's ${year} W-2s:`} />
      </CardContent>
    </Card>
  );
}
