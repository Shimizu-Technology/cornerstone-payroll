import { Alert } from '@/components/ui/alert';
import { formatGuamInstant } from '@/lib/guam-instant';
import {
  formatSecondsAsHours,
  type TimekeepingHoursAlert,
  type TimekeepingShiftWorkCategory,
} from '@/services/timekeeping-reviews';

// Review panels for p3.02 (#875). The server sends hours_alert and
// work_category only on a demo company, and never to the client portal.

function hoursFromMinutes(minutes: number): string {
  return formatSecondsAsHours(minutes * 60);
}

/** The worker's day and workweek against the company's hours alerts. Hours only; it never changes pay. */
export function HoursAlertSummary({ alert }: { alert: TimekeepingHoursAlert }) {
  const lines = [
    alert.daily && `Day (${alert.work_date}): ${formatSecondsAsHours(alert.daily.worked_seconds)} of ${hoursFromMinutes(alert.daily.threshold_minutes)} alert${alert.daily.exceeded ? ' — passed' : ''}`,
    alert.weekly && `Workweek (${alert.workweek_started_on} to ${alert.workweek_ends_on}): ${formatSecondsAsHours(alert.weekly.worked_seconds)} of ${hoursFromMinutes(alert.weekly.threshold_minutes)} alert${alert.weekly.exceeded ? ' — passed' : ''}`,
  ].filter((line): line is string => Boolean(line));
  const scoped = alert.daily?.scope === 'review_group_scoped' || alert.weekly?.scope === 'review_group_scoped';
  return (
    <Alert tone={alert.triggered ? 'warning' : 'info'}>
      <p className="font-medium">{alert.triggered ? 'Hours alert' : 'Hours against the alerts'}</p>
      <ul>{lines.map((line) => <li key={line}>{line}</li>)}</ul>
      {scoped && <p className="text-xs">Hours shown count only the review groups you are assigned to. Whether an alert passed counts all of the worker&apos;s time.</p>}
      <p className="text-xs">An informational alert: it doesn&apos;t change pay, overtime or the decision.</p>
    </Alert>
  );
}

/** Where the shift's worked time went after mid-shift switches; the segments add up to the shift's worked time. */
export function WorkCategorySegments({ workCategory }: { workCategory: TimekeepingShiftWorkCategory }) {
  const recovered = workCategory.switches.filter((entry) => entry.capture_channel === 'manual_recovery');
  return (
    <div className="space-y-1 rounded-md border p-3">
      <p className="font-medium">Work categories</p>
      <ul className="space-y-1">
        {workCategory.segments.map((segment) => (
          <li key={`${segment.started_at}-${segment.work_category_name}`} className="flex flex-wrap justify-between gap-2">
            <span>
              {segment.work_category_name}: {formatGuamInstant(segment.started_at)} to {segment.ended_at ? formatGuamInstant(segment.ended_at) : 'now'}
            </span>
            <span>{formatSecondsAsHours(segment.worked_seconds)}</span>
          </li>
        ))}
      </ul>
      {recovered.length > 0 && (
        <p className="text-xs text-muted-foreground">
          {recovered.map((entry) => `${entry.actor_name ?? 'A reviewer'} recorded the switch to ${entry.to_work_category_name}: ${entry.reason ?? ''}`).join(' · ')}
        </p>
      )}
    </div>
  );
}
