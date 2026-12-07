import { useId, type ReactNode } from 'react';
import { AlertTriangle, Building2, CalendarClock, Users } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { formatDate } from '@/lib/display-date';
import { cn } from '@/lib/utils';
import type { CapacitySummary } from '@/services/platform-entitlements';

/** The roles PlatformEntitlements::Capacity counts as billable staff seats. */
const BILLABLE_STAFF_NOTE = 'Counts active organization admins, admins, managers, accountants and tax staff.';

/** The seasonal boost ended and today's active staff are above the regular seats. */
function seasonalBoostLapsed(seats: CapacitySummary['staff_seats']): boolean {
  // A zero boost with a leftover date never "ended" anything.
  return !seats.seasonal_boost_active && (seats.seasonal_limit ?? 0) > 0 && Boolean(seats.seasonal_seats_active_until)
    && seats.regular_limit !== null && seats.count > seats.regular_limit;
}

function Meter({ label, count, limit, over }: { label: string; count: number; limit: number | null; over: boolean }) {
  const percent = limit ? Math.min(100, Math.round((count / limit) * 100)) : 0;
  return (
    // Same height with or without a limit, so nothing moves when one is set (UI-07). aria-valuenow stays
    // within aria-valuemax (aria-valuetext gives the real count); with no limit there's no maximum.
    <div className="h-2.5 w-full overflow-hidden rounded-full bg-neutral-200"
      role="meter" aria-label={label} aria-valuemin={0} aria-valuemax={limit ?? undefined} aria-valuenow={limit === null ? count : Math.min(count, limit)}
      aria-valuetext={limit === null ? `${count}, no limit` : `${count} of ${limit}`}>
      {limit !== null && (
        <div className={cn('h-full rounded-full', over ? 'bg-danger-600' : percent >= 90 ? 'bg-warning-500' : 'bg-primary-600')}
          style={{ width: `${percent}%` }} />
      )}
    </div>
  );
}

function CapacityCard({ icon, title, count, limit, over, unit, children }: {
  icon: ReactNode; title: string; count: number; limit: number | null; over: boolean; unit: string; children: ReactNode;
}) {
  const headingId = useId();
  return (
    <section aria-labelledby={headingId} className="min-w-0 rounded-xl border border-neutral-200 p-4">
      <div className="flex min-h-6 items-center gap-2">
        <span aria-hidden="true" className="text-neutral-500">{icon}</span>
        <h3 id={headingId} className="min-w-0 flex-1 text-sm font-semibold text-neutral-900">{title}</h3>
        {over && <Badge variant="danger">Over limit</Badge>}
      </div>
      <p className="mt-3 text-2xl font-semibold tabular-nums text-neutral-950">
        {count}
        <span className="text-base font-medium text-neutral-600">{limit === null ? ` ${unit} · no limit` : ` of ${limit} ${unit}`}</span>
      </p>
      <div className="mt-2"><Meter label={title} count={count} limit={limit} over={over} /></div>
      <div className="mt-3 space-y-1.5 text-sm leading-6 text-neutral-700">{children}</div>
    </section>
  );
}

/** Active live payroll clients and billable staff seats against the organization's limits. */
export function CapacityMeters({ capacity, enforced }: { capacity: CapacitySummary; enforced: boolean }) {
  const clients = capacity.live_payroll_clients;
  const seats = capacity.staff_seats;
  const seasonalUntil = seats.seasonal_seats_active_until;
  const lapsed = seasonalBoostLapsed(seats);
  const blocked = enforced ? 'no one new can be added or promoted to a billable role' : 'the package is advisory, so nothing is blocked';

  return (
    <Card>
      <CardHeader><CardTitle>Capacity</CardTitle></CardHeader>
      <CardContent className="space-y-4">
        {lapsed && (
          <Alert tone="warning" role="status" className="flex gap-3">
            <AlertTriangle aria-hidden="true" className="mt-1 h-4 w-4 flex-none" />
            <div className="min-w-0">
              <p className="font-semibold text-neutral-950">The seasonal seat boost ended on {formatDate(seasonalUntil)} (Guam, ChST).</p>
              <p>
                {seats.count} active billable staff are above the regular limit of {seats.regular_limit}. Everyone keeps their
                access, but {blocked} until staff are deactivated or the limit is raised.
              </p>
            </div>
          </Alert>
        )}
        <div className="grid gap-4 md:grid-cols-2">
          <CapacityCard icon={<Building2 className="h-4 w-4" />} title="Active live payroll clients" unit={clients.count === 1 && clients.limit === null ? 'client' : 'clients'}
            count={clients.count} limit={clients.limit} over={clients.over_limit}>
            <p>Demo, practice and inactive companies aren’t counted.</p>
            {clients.over_limit && <p className="font-medium text-danger-700">Existing clients stay as they are; no more can be added or reactivated.</p>}
          </CapacityCard>
          <CapacityCard icon={<Users className="h-4 w-4" />} title="Active billable staff" unit="seats"
            count={seats.count} limit={seats.capacity} over={seats.over_limit}>
            <p>{BILLABLE_STAFF_NOTE}</p>
            <p>Regular seats: {seats.regular_limit === null ? 'no limit' : seats.regular_limit}</p>
            <div className="flex min-h-7 flex-wrap items-center gap-2">
              <CalendarClock aria-hidden="true" className="h-4 w-4 flex-none text-neutral-500" />
              <span>Seasonal boost: {seats.seasonal_limit ? `+${seats.seasonal_limit} seats` : 'none'}</span>
              {seats.seasonal_limit && seasonalUntil
                ? <Badge variant={seats.seasonal_boost_active ? 'success' : 'outline'}>
                  {seats.seasonal_boost_active ? `Through ${formatDate(seasonalUntil)} · Guam (ChST)` : `Ended ${formatDate(seasonalUntil)} · Guam (ChST)`}
                </Badge>
                : null}
            </div>
            {seats.over_limit && !lapsed && <p className="font-medium text-danger-700">Everyone keeps their access; {blocked}.</p>}
          </CapacityCard>
        </div>
      </CardContent>
    </Card>
  );
}
