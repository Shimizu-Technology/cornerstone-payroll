import { useEffect, useId, useRef, type ReactElement } from 'react';
import { useLocation, useNavigationType } from 'react-router';
import { Card, CardContent } from '@/components/ui/card';
import { AskFirm } from '@/components/client-portal/AskFirm';
import { useCompany } from '@/contexts/CompanyContext';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { hasSavedPlace } from '@/components/layout/useRouteScroll';
import { formatDate } from '@/lib/display-date';
import { STAFF_W2_ANCHOR, staffW2Year, w2DueOn } from '@/lib/staffW2Due';
import { guamToday } from '@/lib/tax-practice';

/**
 * One plain answer to "where are my staff's W-2s?": who prepares them, when
 * they're due, and where staff see theirs. It opens no staff-only report, and
 * its words stay true whoever files and whatever the employee app shows.
 */
const TOOK_OVER = ['wheel', 'touchmove', 'pointerdown', 'keydown'] as const;

export function ClientStaffW2s({ today = guamToday(), settled = true }: {
  today?: string;
  /** False while the cards above are still loading: they push this one down when they fill in. */
  settled?: boolean;
}): ReactElement {
  const firm = useFirmName();
  const Firm = sentenceStart(firm);
  const { activeCompany } = useCompany();
  const { year, past } = staffW2Year(today);
  const due = w2DueOn(year);
  const moved = !due.endsWith('-01-31');
  const headingId = useId();
  // Search opens Reports at this card: bring keyboard focus here too.
  const cardRef = useRef<HTMLDivElement>(null);
  // Opened before the totals above have loaded, it comes back to the card once
  // they're in, unless the person has started using the page, or Back returned
  // them to where they left it.
  const location = useLocation();
  const navigationType = useNavigationType();
  const visit = useRef<{ key: string; leaveAlone: boolean } | null>(null);
  useEffect(() => {
    if (location.hash !== `#${STAFF_W2_ANCHOR}`) return undefined;
    if (visit.current?.key !== location.key) {
      visit.current = { key: location.key, leaveAlone: navigationType === 'POP' && hasSavedPlace(location) };
    }
    const here = visit.current;
    if (here.leaveAlone) return undefined;
    cardRef.current?.scrollIntoView?.({ block: 'start' });
    cardRef.current?.focus({ preventScroll: true });
    if (settled) {
      here.leaveAlone = true;
      return undefined;
    }
    const tookOver = (): void => { here.leaveAlone = true; };
    TOOK_OVER.forEach(name => window.addEventListener(name, tookOver, { capture: true, passive: true }));
    return () => TOOK_OVER.forEach(name => window.removeEventListener(name, tookOver, true));
  }, [location, navigationType, settled]);
  return (
    <Card ref={cardRef} id={STAFF_W2_ANCHOR} tabIndex={-1} aria-labelledby={headingId} className="scroll-mt-24 lg:scroll-mt-44">
      <CardContent className="space-y-4 p-4 text-sm leading-6 text-neutral-700 sm:p-6">
        <h2 id={headingId} className="text-lg font-semibold text-neutral-950">Your staff’s W-2s</h2>
        <dl className="space-y-4">
          <div>
            <dt className="font-semibold text-neutral-900">Who prepares them</dt>
            <dd>{Firm} prepares them from the payroll it runs for you, unless you agreed on something else. W-2s are made only for a year when you had W-2 employees. Contractors get a 1099-NEC instead. Not sure? Ask {firm}.</dd>
          </div>
          <div>
            <dt className="font-semibold text-neutral-900">When they’re due</dt>
            <dd>
              The {year} forms {past ? 'were' : 'are'} due to your staff by {formatDate(due, { includeWeekday: true })}.
              {moved && (past
                ? ' January 31 fell on a weekend that year, so the date moved to the next weekday.'
                : ' January 31 falls on a weekend this time, so the date moves to the next weekday.')}
            </dd>
          </div>
          {activeCompany && (
            <div>
              <dt className="font-semibold text-neutral-900">Where your staff see theirs</dt>
              <dd>{activeCompany.employee_portal_enabled === true
                ? `In the employee app, under Tax forms, if your company shows tax forms there. If not, ask ${firm} how they reach your staff.`
                : `Your company doesn’t use the employee app, so your staff don’t see theirs online. Ask ${firm} how they reach your staff.`}</dd>
            </div>
          )}
        </dl>
        <AskFirm question="Questions about W-2s?" subject="Staff W-2s"
          body={`A question about our staff's ${year} W-2s:`} />
      </CardContent>
    </Card>
  );
}
