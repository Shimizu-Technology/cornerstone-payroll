import type { ReactNode } from 'react';
import { Info } from 'lucide-react';
import { shortLunchNoteText, type TimekeepingShortLunch } from '@/lib/short-lunch';

/**
 * The manager's note on a short unpaid lunch. Information only: it never blocks approval. `children`
 * is the action next to it (the existing "Mark lunch paid" action, or a way to reach it).
 */
export function ShortLunchNote({
  lunch,
  prefix,
  canMarkPaid = true,
  children,
}: {
  lunch: TimekeepingShortLunch;
  /** Words before the note, such as the day on a weekly view. */
  prefix?: string;
  /** False when this person can't mark it paid; the note then only says what happened. */
  canMarkPaid?: boolean;
  children?: ReactNode;
}) {
  return (
    <div
      data-testid="short-lunch-note"
      data-break-id={lunch.break_id}
      className="flex min-w-0 flex-wrap items-center justify-between gap-x-3 gap-y-1.5 rounded-lg border border-info-200 bg-info-50 px-2.5 py-1.5"
    >
      <p className="flex min-w-0 flex-1 basis-60 items-start gap-1.5 text-xs text-neutral-800">
        <Info aria-hidden="true" className="mt-px size-3.5 shrink-0 text-primary-700" />
        <span className="min-w-0 [overflow-wrap:anywhere]">
          {prefix ? <span className="font-medium">{prefix} · </span> : null}
          {shortLunchNoteText(lunch, canMarkPaid)}
        </span>
      </p>
      {children}
    </div>
  );
}
