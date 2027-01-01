import { useId, useState, type ReactElement, type ReactNode } from 'react';
import { Link } from 'react-router';
import { SlidersHorizontal } from 'lucide-react';
import { cn } from '@/lib/utils';

export interface FilterChipProps {
  label: string;
  active: boolean;
  onClick: () => void;
  count?: number;
  disabled?: boolean;
  /** A stage's own color, shown as a dot before the label. */
  dot?: string;
  /** Red, for chips that mean something is overdue. */
  danger?: boolean;
  /** The count as a plain number instead of a badge, for rows with many chips. */
  plainCount?: boolean;
}

/**
 * A single toggle chip inside a FilterChipRow, sized to meet the 44px mobile
 * touch-target minimum and stay on one line.
 */
export function FilterChip({ label, active, onClick, count, disabled = false, dot, danger = false, plainCount = false }: FilterChipProps): ReactElement {
  return (
    <button
      type="button"
      aria-pressed={active}
      disabled={disabled}
      onClick={onClick}
      className={cn(
        'inline-flex min-h-11 shrink-0 items-center gap-1.5 whitespace-nowrap rounded-full border px-3.5 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 disabled:pointer-events-none disabled:opacity-60 sm:min-h-10 sm:pointer-coarse:min-h-11',
        active && !danger && 'border-primary-700 bg-primary-700 text-white',
        active && danger && 'border-danger-700 bg-danger-700 text-white',
        !active && !danger && 'border-neutral-300 bg-white text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60',
        !active && danger && 'border-danger-200 bg-white text-danger-700 hover:border-danger-300 hover:bg-danger-50',
      )}
    >
      {dot && <span aria-hidden="true" className="h-2.5 w-2.5 shrink-0 rounded-full ring-1 ring-white/70" style={{ backgroundColor: dot }} />}
      <span>{label}</span>
      {count !== undefined && plainCount && (
        <>
          {' '}
          <span className={cn('font-medium tabular-nums', active ? 'text-white/85' : 'text-neutral-600')}>{count}</span>
        </>
      )}
      {count !== undefined && !plainCount && (
        <span
          className={cn(
            'inline-flex h-5 min-w-5 items-center justify-center rounded-full px-1.5 text-xs font-bold',
            active ? 'bg-white/20 text-white' : 'bg-neutral-100 text-neutral-700',
          )}
        >
          {count}
        </span>
      )}
    </button>
  );
}

/** A count that opens its own list: looks like a chip, and is a link. */
export function FilterChipLink({ label, count, to, danger = false }: { label: string; count: number; to: string; danger?: boolean }): ReactElement {
  return (
    <Link
      to={to}
      className={cn(
        'inline-flex min-h-11 shrink-0 items-center gap-1.5 whitespace-nowrap rounded-full border bg-white px-3.5 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10 sm:pointer-coarse:min-h-11',
        danger
          ? 'border-danger-200 text-danger-700 hover:border-danger-300 hover:bg-danger-50'
          : 'border-neutral-300 text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60',
      )}
    >
      <span>{label}</span>{' '}
      <span className={cn('font-medium tabular-nums', danger ? 'text-danger-700' : 'text-neutral-600')}>{count}</span>
    </Link>
  );
}

/** Subtle vertical divider between logical groups of chips on one line. */
export function FilterChipDivider(): ReactElement {
  return <span aria-hidden="true" className="h-5 w-px shrink-0 bg-neutral-200" />;
}

export interface FilterChipRowProps {
  /** Accessible label for the filter chip group. */
  ariaLabel: string;
  /** Chips rendered on a single horizontally scrolling line. */
  children: ReactNode;
  /** Optional collapsible secondary filter controls (stacked vertically on narrow screens). */
  moreFilters?: ReactNode;
  /** Number of active filters currently hidden inside the "More filters" panel. */
  activeMoreCount?: number;
  /** Label for the collapsible panel button. Defaults to "More filters". */
  moreFiltersLabel?: string;
  /** Controlled open state for the collapsible secondary panel. */
  moreOpen?: boolean;
  /** Called when the collapsible secondary panel toggles. */
  onMoreOpenChange?: (open: boolean) => void;
  /** Optional classes for the outer wrapper. */
  className?: string;
  /** The row sits on the page itself, not in a white card: fade its edge without painting white. */
  onPage?: boolean;
  /** Hide the filter bar when printing (defaults to true). */
  hideInPrint?: boolean;
}

/**
 * Reusable single-line horizontally scrolling filter chip bar with an optional
 * collapsible "More filters" panel that stacks vertically with zero sideways
 * overflow at 390px.
 */
export function FilterChipRow({
  ariaLabel,
  children,
  moreFilters,
  activeMoreCount = 0,
  moreFiltersLabel = 'More filters',
  moreOpen,
  onMoreOpenChange,
  className,
  onPage = false,
  hideInPrint = true,
}: FilterChipRowProps): ReactElement {
  const [uncontrolledOpen, setUncontrolledOpen] = useState(false);
  const panelId = useId();
  const isControlled = moreOpen !== undefined;
  const isOpen = isControlled ? moreOpen : uncontrolledOpen;

  function toggleMore(): void {
    const next = !isOpen;
    if (!isControlled) setUncontrolledOpen(next);
    onMoreOpenChange?.(next);
  }

  return (
    <div className={cn('min-w-0', hideInPrint && 'print:hidden', className)}>
      <div className="relative min-w-0">
        <div
          role="group"
          aria-label={ariaLabel}
          data-scroll-row
          className={cn(
            '-m-2 flex flex-nowrap items-center gap-2 overflow-x-auto p-2 whitespace-nowrap [scrollbar-width:none] [&::-webkit-scrollbar]:hidden',
            onPage && 'gap-1.5 pr-8 [mask-image:linear-gradient(90deg,#000_calc(100%-28px),transparent)]',
          )}
        >
          {children}
          {moreFilters && (
            <button
              type="button"
              aria-expanded={isOpen}
              aria-controls={panelId}
              onClick={toggleMore}
              className={cn(
                'inline-flex min-h-11 shrink-0 items-center gap-1.5 whitespace-nowrap rounded-full border px-3.5 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10 sm:pointer-coarse:min-h-11',
                isOpen || activeMoreCount > 0
                  ? 'border-primary-300 bg-primary-50 text-primary-800 hover:bg-primary-100/70'
                  : 'border-neutral-300 bg-white text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60',
              )}
            >
              <SlidersHorizontal aria-hidden="true" className="h-3.5 w-3.5 shrink-0" />
              <span>{moreFiltersLabel}</span>
              {activeMoreCount > 0 && (
                <span
                  aria-label={`${activeMoreCount} active`}
                  className="inline-flex h-5 min-w-5 items-center justify-center rounded-full bg-primary-700 px-1.5 text-xs font-bold text-white"
                >
                  {activeMoreCount}
                </span>
              )}
            </button>
          )}
        </div>
        {!onPage && (
          <div
            aria-hidden="true"
            className="pointer-events-none absolute inset-y-0 right-0 w-6 bg-gradient-to-l from-white to-transparent sm:hidden"
          />
        )}
      </div>
      {moreFilters && isOpen && (
        <div
          id={panelId}
          className="mt-3 flex min-w-0 flex-col gap-3 rounded-xl border border-neutral-200 bg-neutral-50/70 p-3 sm:flex-row sm:flex-wrap sm:items-end"
        >
          {moreFilters}
        </div>
      )}
    </div>
  );
}
