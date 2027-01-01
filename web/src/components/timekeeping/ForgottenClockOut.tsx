import type { ReactElement } from 'react';
import { useInRouterContext } from 'react-router';
import { Button, ButtonLink } from '@/components/ui/button';
import { formatShiftStarted, whoCanFixClockOut, type WhosWorkingShiftRow } from '@/services/timekeeping-today';

interface ForgottenClockOutProps {
  row: Pick<WhosWorkingShiftRow, 'full_name' | 'clocked_in_at' | 'view_only' | 'own_record' | 'ask_names'>;
  /** When the server answered: "yesterday" is counted from here, in Guam time. */
  asOf: string;
  /** Opens the clock-out window. Left out where this page can't clock anyone out. */
  onFix?: () => void;
  /** Where an owner adds someone to approve this person's time, when nobody does yet. */
  reviewersPath?: string;
}

/**
 * A shift open too long (isForgottenClockOut), said the same way everywhere a manager sees who's
 * working: when it started, what probably happened, and the fix, or who to ask for it.
 */
export function ForgottenClockOut({ row, asOf, onFix, reviewersPath }: ForgottenClockOutProps): ReactElement {
  const inRouter = useInRouterContext();
  const ask = whoCanFixClockOut(row);
  const nobody = row.view_only && (row.ask_names ?? []).length === 0;
  return (
    <div data-testid="forgotten-clock-out" className="space-y-2 rounded-lg border border-danger-200 bg-danger-50 px-3 py-2 text-sm text-danger-800">
      <p><span className="font-semibold">{formatShiftStarted(row.clocked_in_at, asOf)}</span> May have forgotten to clock out.</p>
      {ask && <p>{ask}</p>}
      {nobody && reviewersPath && inRouter && <ButtonLink to={reviewersPath} variant="outline" size="sm">Choose who approves their time</ButtonLink>}
      {!ask && onFix && (
        <Button type="button" variant="outline" size="sm" aria-label={`Fix clock-out for ${row.full_name}`} onClick={onFix}>
          Fix clock-out
        </Button>
      )}
    </div>
  );
}
