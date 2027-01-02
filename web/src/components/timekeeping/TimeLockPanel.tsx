import { useState, type ReactElement } from 'react';
import { Card, CardContent, CardHeader } from '@/components/ui/card';
import { PeriodLocksPanel } from '@/components/timekeeping/ShiftReviewExtras';
import { TimekeepingCutoffPanel } from '@/components/timekeeping/TimekeepingCutoffPanel';
import { TIME_LOCK_ANCHOR } from '@/lib/time-lock';
import type { TimekeepingCutoffApi } from '@/services/timekeeping-cutoff';

interface TimeLockPanelProps {
  audience: 'staff' | 'client' | 'supervisor';
  cutoffApi?: TimekeepingCutoffApi;
  /** As `TimekeepingCutoffPanel`: false skips it, omitted falls back for an older API. */
  cutoffEnabled?: boolean;
  /** Locked dates are for staff and client managers, once the list shows the selected company. */
  showLocks: boolean;
  refreshToken?: number;
  onLocksChanged: () => void;
  onDialogOpenChange?: (open: boolean) => void;
  /** Called when this person may not see locked dates, or time tracking is off. Pass a stable function. */
  onLocksUnavailable?: () => void;
  /** False for someone who can lock this company's time but can't open its shifts. */
  canFixShifts?: boolean;
}

/**
 * One place for both ways time closes (W-D): the pay period's cutoff, and dates locked for payroll.
 * Each part hides itself when it doesn't apply, and the card shows only while a part does.
 */
export function TimeLockPanel({
  audience, cutoffApi, cutoffEnabled, showLocks, refreshToken, onLocksChanged, onDialogOpenChange, onLocksUnavailable, canFixShifts,
}: TimeLockPanelProps): ReactElement {
  const [period, setPeriod] = useState<{ start_date: string; end_date: string } | null>(null);
  return (
    <Card role="region" id={TIME_LOCK_ANCHOR} aria-labelledby="time-lock-heading" className="hidden min-w-0 scroll-mt-24 lg:scroll-mt-44 has-[[data-time-lock-part]]:block" data-testid="time-lock-panel">
      <CardHeader>
        <h2 id="time-lock-heading" className="font-display text-lg font-bold tracking-tight text-neutral-950">Time lock</h2>
        {showLocks && (
          <p className="text-sm text-neutral-600">
            The cutoff is when shifts should be approved. Locked dates stop everyday time changes.
          </p>
        )}
      </CardHeader>
      <CardContent className="min-w-0 divide-y divide-neutral-200 *:py-4 *:first:pt-0 *:last:pb-0">
        {cutoffApi && (
          <TimekeepingCutoffPanel cutoffApi={cutoffApi} enabled={cutoffEnabled} refreshToken={refreshToken} onPeriodChange={setPeriod} />
        )}
        {showLocks && audience !== 'supervisor' && (
          <PeriodLocksPanel audience={audience} suggestedPeriod={period} onChanged={onLocksChanged} onDialogOpenChange={onDialogOpenChange} onUnavailable={onLocksUnavailable} canFixShifts={canFixShifts} />
        )}
      </CardContent>
    </Card>
  );
}
