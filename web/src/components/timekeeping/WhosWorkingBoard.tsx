import { RefreshCw } from 'lucide-react';
import { AttendanceBadge } from '@/components/timekeeping/AttendanceBadge';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { formatGuamTime, formatShiftRange } from '@/services/timekeeping-schedule';
import {
  formatBreakLabel,
  formatElapsedDuration,
  formatStaleReason,
  type WhosWorkingBoardData,
} from '@/services/timekeeping-today';

const NOT_CLOCKED_IN_LABELS = {
  starting: 'Starting now',
  late: 'Late, not clocked in',
  missed: 'Missed',
  upcoming: 'Upcoming',
} as const;

interface WhosWorkingBoardProps {
  data: WhosWorkingBoardData;
  refreshing?: boolean;
  onRefresh?: () => void;
  id?: string;
}

export function WhosWorkingBoard({ data, refreshing = false, onRefresh, id = 'whos-working' }: WhosWorkingBoardProps) {
  const totalClockedIn = data.summary.total_clocked_in ?? data.working.length;
  const staleCount = data.summary.stale_count ?? data.working.filter((row) => row.stale).length;

  return (
    <Card id={id}>
      <CardHeader>
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div>
            <CardTitle>Who&apos;s working</CardTitle>
            <p className="mt-1 text-sm text-neutral-600">
              Updated {formatGuamTime(data.as_of)} (Guam time) · {data.summary.working_count} working ·{' '}
              {data.summary.on_break_count} on break
              {staleCount > 0 ? ` · ${staleCount} stale` : ''}
            </p>
          </div>
          {onRefresh && (
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="min-h-11 sm:min-h-9"
              disabled={refreshing}
              onClick={onRefresh}
            >
              <RefreshCw className={`mr-1.5 h-4 w-4 ${refreshing ? 'animate-spin' : ''}`} aria-hidden="true" />
              {refreshing ? 'Refreshing…' : 'Refresh'}
            </Button>
          )}
        </div>
      </CardHeader>
      <CardContent className="space-y-4">
        {data.review_groups_assigned === false ? (
          <p className="text-sm text-neutral-600">
            You are not assigned to a timekeeping review group for this company yet, so live team shifts are hidden.
          </p>
        ) : totalClockedIn === 0 ? (
          <p className="text-sm text-neutral-600">Nobody in your authorized scope is clocked in right now.</p>
        ) : (
          <ul className="divide-y divide-neutral-200" aria-label="Staff currently clocked in">
            {data.working.map((row) => {
              const locationParts = [row.site_name, row.work_category_name].filter(Boolean);
              return (
                <li
                  key={row.shift_id}
                  className="flex flex-wrap items-start justify-between gap-3 py-3 text-sm"
                >
                  <div className="min-w-0 space-y-1">
                    <div className="flex flex-wrap items-center gap-2">
                      <span className="font-semibold text-neutral-900">{row.full_name}</span>
                      <Badge variant={row.status === 'on_break' ? 'info' : 'success'}>
                        {row.status === 'on_break' ? 'On break' : 'Working'}
                      </Badge>
                      {row.stale && (
                        <Badge variant="danger">{formatStaleReason(row.stale_reason)}</Badge>
                      )}
                      <AttendanceBadge attendance={row.attendance} />
                    </div>
                    <p className="text-neutral-600">
                      Clocked in {formatGuamTime(row.clocked_in_at)} · Elapsed{' '}
                      <span className="font-medium text-neutral-800">{formatElapsedDuration(row.elapsed_seconds)}</span>
                      {locationParts.length > 0 && ` · ${locationParts.join(' · ')}`}
                    </p>
                    {row.status === 'on_break' && row.on_break_since && (
                      <p className="text-xs text-primary-700">
                        {formatBreakLabel(row.break_type)} since {formatGuamTime(row.on_break_since)} · Break elapsed{' '}
                        <span className="font-medium">{formatElapsedDuration(row.break_elapsed_seconds)}</span>
                      </p>
                    )}
                  </div>
                </li>
              );
            })}
          </ul>
        )}

        {data.scheduled_not_clocked_in.length > 0 && (
          <div className="border-t border-neutral-200 pt-3">
            <h3 className="mb-2 text-sm font-semibold text-neutral-900">Scheduled today, not clocked in</h3>
            <ul className="divide-y divide-neutral-100">
              {data.scheduled_not_clocked_in.map((row) => (
                <li key={row.scheduled_shift.id} className="flex flex-wrap items-center justify-between gap-2 py-2 text-sm">
                  <span>
                    <span className="font-medium text-neutral-900">{row.full_name}</span>{' '}
                    <span className="text-neutral-600">
                      {formatShiftRange(row.scheduled_shift.starts_at, row.scheduled_shift.ends_at)}
                    </span>
                  </span>
                  <Badge variant={row.state === 'upcoming' || row.state === 'starting' ? 'outline' : 'warning'}>
                    {NOT_CLOCKED_IN_LABELS[row.state]}
                  </Badge>
                </li>
              ))}
            </ul>
          </div>
        )}
      </CardContent>
    </Card>
  );
}
