import { useMemo, useState, type ReactNode } from 'react';
import { AttendanceBadge } from '@/components/timekeeping/AttendanceBadge';
import { ForgottenClockOut } from '@/components/timekeeping/ForgottenClockOut';
import { LiveDuration } from '@/components/timekeeping/LiveDuration';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { monotonicNowMs } from '@/lib/live-elapsed';
import { cn } from '@/lib/utils';
import { formatGuamTime, formatShiftRange } from '@/services/timekeeping-schedule';
import {
  breakSecondsAsOf,
  formatBreakLabel,
  formatStaleReason,
  formatWorkingSince,
  isForgottenClockOut,
  notInYetCount,
  type WhosWorkingBoardData,
  type WhosWorkingScheduledRow,
  type WhosWorkingShiftRow,
} from '@/services/timekeeping-today';

/** Names shown per group before "Show all", so a big team never pushes the review work off the page. */
export const BOARD_GROUP_LIMIT = 5;

const NOT_CLOCKED_IN_LABELS = {
  starting: 'Starting now',
  late: 'Late',
  missed: 'Missed',
  upcoming: 'Later today',
} as const;

const GROUP_TONES = {
  working: 'border-success-200 bg-success-50 text-success-800',
  break: 'border-primary-200 bg-primary-50 text-primary-800',
  late: 'border-warning-300 bg-warning-50 text-warning-900',
  quiet: 'border-neutral-200 bg-neutral-50 text-neutral-700',
} as const;

interface BoardGroupProps {
  label: string;
  emptyText: string;
  rows: ReactNode[];
}

function BoardGroup({ label, emptyText, rows }: BoardGroupProps) {
  const [expanded, setExpanded] = useState(false);
  const shown = expanded ? rows : rows.slice(0, BOARD_GROUP_LIMIT);

  return (
    // An empty group is already a 0 in the counts above, so a phone skips it.
    <section aria-label={label} className={cn('min-w-0', rows.length === 0 && 'hidden lg:block')}>
      <h3 className="text-sm font-semibold text-neutral-900">{label}</h3>
      {rows.length === 0 ? (
        <p className="py-2.5 text-sm text-neutral-600">{emptyText}</p>
      ) : (
        <ul className="divide-y divide-neutral-200" aria-label={label}>{shown}</ul>
      )}
      {rows.length > BOARD_GROUP_LIMIT && (
        <Button
          type="button"
          variant="ghost"
          size="md"
          aria-expanded={expanded}
          aria-label={expanded ? `Show fewer: ${label}` : `Show all ${rows.length}: ${label}`}
          onClick={() => setExpanded((current) => !current)}
        >
          {expanded ? 'Show fewer' : `Show all ${rows.length}`}
        </Button>
      )}
    </section>
  );
}

interface ClockedInRowProps {
  row: WhosWorkingShiftRow;
  asOf: string;
  receivedAtMs: number;
  onClockOut?: (row: WhosWorkingShiftRow) => void;
  onFixClockOut?: (row: WhosWorkingShiftRow) => void;
  reviewersPath?: string;
}

/** One row; `receivedAtMs` is when the answer (made at `asOf`) arrived, so its times count on from there. */
function ClockedInRow({ row, asOf, receivedAtMs, onClockOut: clockOut, onFixClockOut, reviewersPath }: ClockedInRowProps) {
  const onClockOut = row.view_only || row.own_record ? undefined : clockOut;
  const fix = onFixClockOut ?? clockOut;
  const forgotten = isForgottenClockOut(row);
  const place = [row.site_name, row.work_category_name].filter(Boolean).join(' · ');
  // A view-only row says "On break" (its group's name) and nothing about the break.
  const onBreak = row.status === 'on_break' && !row.view_only;
  return (
    <li className="space-y-0.5 py-2 text-sm">
      <div className="flex items-start justify-between gap-2">
        {onClockOut ? (
          <button
            type="button"
            className="-my-2 min-h-11 min-w-0 break-words text-left font-semibold text-primary-800 underline decoration-primary-300 underline-offset-4 hover:decoration-primary-700 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-0 sm:my-0"
            aria-label={`${row.full_name}: clock out`}
            onClick={() => onClockOut(row)}
          >
            {row.full_name}
          </button>
        ) : (
          <span className="min-w-0 break-words font-semibold text-neutral-900">{row.full_name}</span>
        )}
        <span className="shrink-0 font-medium tabular-nums text-neutral-800">
          <span className="sr-only">{onBreak ? 'Break so far ' : 'In for '}</span>
          <LiveDuration
            seconds={onBreak ? breakSecondsAsOf(row, asOf) : row.elapsed_seconds}
            baseAtMs={receivedAtMs}
            identity={onBreak ? `${row.shift_id}:break:${row.on_break_since ?? ''}` : `${row.shift_id}:in:${row.clocked_in_at}`}
            testId="board-live-duration"
          />
        </span>
      </div>
      {onBreak && row.on_break_since && (
        <p className="text-neutral-700">{formatBreakLabel(row.break_type ?? null, row.break_type_label)} since {formatWorkingSince(row.on_break_since, asOf)}</p>
      )}
      <p className="break-words text-neutral-600">
        In since {formatWorkingSince(row.clocked_in_at, asOf)}
        {place && ` · ${place}`}
      </p>
      {((row.stale && !forgotten) || row.attendance) && (
        <div className="flex flex-wrap items-center gap-1.5 pt-0.5">
          {row.stale && !forgotten && <Badge variant="danger" wrap>{formatStaleReason(row.stale_reason ?? null)}</Badge>}
          <AttendanceBadge attendance={row.attendance} />
        </div>
      )}
      {forgotten && (
        <div className="pt-1">
          <ForgottenClockOut row={row} asOf={asOf} onFix={fix && (() => fix(row))} reviewersPath={reviewersPath} />
        </div>
      )}
      {onClockOut && !forgotten && (
        <div className="pt-1">
          <Button type="button" variant="outline" size="sm" onClick={() => onClockOut(row)}>
            Clock out
          </Button>
        </div>
      )}
    </li>
  );
}

function ScheduledRow({ row }: { row: WhosWorkingScheduledRow }) {
  return (
    <li className="flex items-start justify-between gap-2 py-2 text-sm">
      <div className="min-w-0 space-y-0.5">
        <p className="break-words font-semibold text-neutral-900">{row.full_name}</p>
        <p className="text-neutral-600">{formatShiftRange(row.scheduled_shift.starts_at, row.scheduled_shift.ends_at)}</p>
      </div>
      <Badge variant={row.state === 'late' || row.state === 'missed' ? 'warning' : 'outline'} className="shrink-0">
        {NOT_CLOCKED_IN_LABELS[row.state]}
      </Badge>
    </li>
  );
}

interface WhosWorkingBoardProps {
  data: WhosWorkingBoardData;
  title?: string;
  /** A short line under the title when the last refresh failed and the names may be behind. */
  staleNote?: ReactNode;
  id?: string;
  /** Offered to a reviewer who may clock people out here (a time supervisor): the name and a button open it. */
  onClockOut?: (row: WhosWorkingShiftRow) => void;
  /** Fixes a forgotten clock-out only, where the page leaves everyday clock-outs to Who's working. */
  onFixClockOut?: (row: WhosWorkingShiftRow) => void;
  /** Where an owner adds reviewers, offered when nobody can fix someone's clock-out yet. */
  reviewersPath?: string;
}

/** Possible forgotten clock-outs first, so "Show all" never hides one. */
function forgottenFirst(rows: WhosWorkingShiftRow[]): WhosWorkingShiftRow[] {
  return [...rows].sort((a, b) => Number(isForgottenClockOut(b)) - Number(isForgottenClockOut(a)));
}

/** Who's clocked in right now: three counts that read at a glance, then the names behind each one. */
export function WhosWorkingBoard({ data, title = "Who's working", staleNote, id = 'whos-working', onClockOut, onFixClockOut, reviewersPath }: WhosWorkingBoardProps) {
  const working = forgottenFirst(data.working.filter((row) => row.status !== 'on_break'));
  const onBreak = forgottenFirst(data.working.filter((row) => row.status === 'on_break'));
  const notInYet = data.scheduled_not_clocked_in.filter((row) => row.state !== 'upcoming');
  const later = data.scheduled_not_clocked_in.filter((row) => row.state === 'upcoming');
  const notIn = notInYetCount(data);
  // Who's late or not in is for reviewers. Without a group there's nothing to say, not "everyone is in".
  const showsNotIn = data.review_groups_assigned !== false;
  // Each poll is a new answer: its elapsed times are as of now, and the rows count on from here.
  // eslint-disable-next-line react-hooks/exhaustive-deps -- a new `data` is the new reading
  const receivedAtMs = useMemo(() => monotonicNowMs(), [data]);

  const counts = [
    { label: 'Working now', value: working.length, tone: working.length > 0 ? GROUP_TONES.working : GROUP_TONES.quiet },
    { label: 'On break', value: onBreak.length, tone: onBreak.length > 0 ? GROUP_TONES.break : GROUP_TONES.quiet },
    ...(showsNotIn ? [{ label: 'Late or not in', value: notIn, tone: notIn > 0 ? GROUP_TONES.late : GROUP_TONES.quiet }] : []),
  ];

  return (
    <Card id={id} data-testid="whos-working-board" className="scroll-mt-4">
      <CardHeader>
        <CardTitle as="h2">{title}</CardTitle>
        <p className="mt-1 text-sm text-neutral-600">
          Updated {formatGuamTime(data.as_of)}, Guam time. Refreshes by itself.
        </p>
        {staleNote}
        {onClockOut && data.working.length > 0 && (
          <p className="mt-1 text-sm text-neutral-600">Someone forgot to clock out? Tap their name to clock them out at the time they stopped.</p>
        )}
      </CardHeader>
      <CardContent className="space-y-4">
        {data.review_groups_assigned === false && !data.whole_team ? (
          <p className="text-sm text-neutral-600">Names show here once you&apos;re a reviewer.</p>
        ) : (
          <>
            <dl className={cn('grid gap-2 lg:gap-6', showsNotIn ? 'grid-cols-3' : 'grid-cols-2')}>
              {counts.map((count) => (
                <div key={count.label} className={cn('flex flex-col-reverse justify-end rounded-xl border px-3 py-2', count.tone)}>
                  <dt className="text-xs font-medium">{count.label}</dt>
                  <dd className="text-2xl font-bold tabular-nums">{count.value}</dd>
                </div>
              ))}
            </dl>
            {data.working.length === 0 && (
              <p className="text-sm text-neutral-600 lg:hidden">Nobody is clocked in right now.</p>
            )}
            {data.whole_team && showsNotIn && (
              <p className="text-sm text-neutral-600">Late or not in only counts people whose time you review.</p>
            )}
            <div className={cn('grid grid-cols-1 gap-4 lg:gap-6', showsNotIn ? 'lg:grid-cols-3' : 'lg:grid-cols-2')}>
              <BoardGroup
                label="Working now"
                emptyText="Nobody is working right now."
                rows={working.map((row) => <ClockedInRow key={row.shift_id} row={row} asOf={data.as_of} receivedAtMs={receivedAtMs} onClockOut={onClockOut} onFixClockOut={onFixClockOut} reviewersPath={reviewersPath} />)}
              />
              <BoardGroup
                label="On break"
                emptyText="Nobody is on break."
                rows={onBreak.map((row) => <ClockedInRow key={row.shift_id} row={row} asOf={data.as_of} receivedAtMs={receivedAtMs} onClockOut={onClockOut} onFixClockOut={onFixClockOut} reviewersPath={reviewersPath} />)}
              />
              {showsNotIn && <BoardGroup
                label="Late or not in"
                emptyText="Everyone scheduled by now is in."
                rows={notInYet.map((row) => <ScheduledRow key={row.scheduled_shift.id} row={row} />)}
              />}
            </div>
            {later.length > 0 && (
              <p className="border-t border-neutral-200 pt-3 text-sm text-neutral-600">
                <span className="font-semibold text-neutral-800">Later today:</span>{' '}
                {later.slice(0, BOARD_GROUP_LIMIT)
                  .map((row) => `${row.full_name} (${formatGuamTime(row.scheduled_shift.starts_at)})`)
                  .join(', ')}
                {later.length > BOARD_GROUP_LIMIT && ` and ${later.length - BOARD_GROUP_LIMIT} more`}
              </p>
            )}
          </>
        )}
      </CardContent>
    </Card>
  );
}
