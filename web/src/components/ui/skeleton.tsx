import type { ReactElement, ReactNode } from 'react';
import { LoaderCircle } from 'lucide-react';
import { cn } from '@/lib/utils';

interface SkeletonProps {
  className?: string;
}

/** A grey placeholder bar. Hidden from screen readers; the loading region around it says what is loading. */
export function Skeleton({ className }: SkeletonProps) {
  return (
    <div
      aria-hidden="true"
      className={cn(
        'rounded-lg bg-neutral-100 motion-safe:animate-pulse',
        className
      )}
    />
  );
}

/**
 * Wraps placeholders shaped like the content on its way: one polite status with
 * the label for screen readers, and the bars hidden from them.
 */
export function LoadingRegion({ label, children, className }: { label: string; children: ReactNode; className?: string }): ReactElement {
  return (
    <div role="status" aria-busy="true" aria-live="polite" className={className}>
      <span className="sr-only">{label}</span>
      <div aria-hidden="true">{children}</div>
    </div>
  );
}

export function CardSkeleton() {
  return (
    <div className="rounded-2xl border border-neutral-200/80 bg-white/90 p-6">
      <Skeleton className="mb-4 h-5 w-1/3" />
      <Skeleton className="mb-3 h-9 w-2/3" />
      <Skeleton className="h-4 w-1/2" />
    </div>
  );
}

export function TableRowSkeleton({ columns = 4 }: { columns?: number }) {
  return (
    <tr>
      {Array.from({ length: columns }).map((_, i) => (
        <td key={i} className="px-4 py-3">
          <Skeleton className="h-4 w-full" />
        </td>
      ))}
    </tr>
  );
}

/** Rows of a list or table: a name and detail line on the left, a short value on the right. */
export function ListRowsSkeleton({ rows = 5, className }: { rows?: number; className?: string }): ReactElement {
  return (
    <div className={cn('divide-y divide-neutral-100', className)}>
      {Array.from({ length: rows }, (_, row) => (
        <div key={row} className="flex items-center justify-between gap-4 py-4">
          <div className="min-w-0 flex-1 space-y-2">
            <Skeleton className={cn('h-4', row % 2 ? 'w-2/5' : 'w-1/2')} />
            <Skeleton className="h-3 w-1/3" />
          </div>
          <Skeleton className="h-4 w-16 shrink-0" />
        </div>
      ))}
    </div>
  );
}

/**
 * A page's shell while its code or first data loads: the header band (same
 * padding and border as `Header`) and a card with list rows, so the page
 * doesn't jump when the real content arrives.
 */
export function PageSkeleton({ label = 'Loading page' }: { label?: string }): ReactElement {
  return (
    <LoadingRegion label={label}>
      <div className="border-b border-neutral-200/70 bg-white/85 px-4 py-4 sm:px-6 sm:py-6 lg:px-8">
        <Skeleton className="h-8 w-56 max-w-full sm:h-9" />
        <Skeleton className="mt-3 h-4 w-80 max-w-full" />
      </div>
      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        <div className="grid max-w-xl grid-cols-[2fr_1fr_1fr] gap-2">
          <Skeleton className="h-10" />
          <Skeleton className="h-10" />
          <Skeleton className="h-10" />
        </div>
        <div className="rounded-2xl border border-neutral-200/80 bg-white/90 px-6 py-2">
          <ListRowsSkeleton rows={6} />
        </div>
      </div>
    </LoadingRegion>
  );
}

/**
 * Shown beside content that stays on screen while a newer copy loads. Space is
 * always reserved, so nothing moves when it appears; the live region says
 * "Updating" once.
 */
export function UpdatingIndicator({ active, label = 'Updating…', className }: { active: boolean; label?: string; className?: string }): ReactElement {
  return (
    <span role="status" aria-live="polite" className={cn('inline-flex min-h-6 items-center gap-1.5 text-xs font-semibold text-neutral-600', className)}>
      <span className={cn('inline-flex items-center gap-1.5 transition-opacity duration-150 motion-reduce:transition-none', active ? 'opacity-100' : 'opacity-0')}>
        <LoaderCircle aria-hidden="true" className={cn('h-3.5 w-3.5 text-primary-700', active && 'motion-safe:animate-spin')} />
        {active ? label : <span aria-hidden="true">{label}</span>}
      </span>
    </span>
  );
}
