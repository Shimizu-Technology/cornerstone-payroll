import { useId, useState, type ReactNode } from 'react';
import { ChevronRight } from 'lucide-react';
import { cn } from '@/lib/utils';

export interface ArchivedListSectionProps {
  /** Short section label, e.g. "Revoked", "Archived", or "Inactive". */
  label: string;
  /** Number of archived or inactive records. Returns null when 0 (or less). */
  count: number;
  /** Optional short helper subtitle, e.g. "Kept for audit history". */
  description?: string;
  /** Whether the section starts expanded. Defaults to false (collapsed). */
  defaultOpen?: boolean;
  /** Optional controlled open state. */
  open?: boolean;
  /** Called whenever the disclosure toggles. */
  onOpenChange?: (open: boolean) => void;
  /** Optional test ID applied to the root `<section>`; derived `-toggle` and `-panel` IDs are also set. */
  'data-testid'?: string;
  /** Optional className for the outer `<section>`. */
  className?: string;
  /** Optional className for the expanded content container. */
  contentClassName?: string;
  children: ReactNode;
}

export function ArchivedListSection({
  label,
  count,
  description,
  defaultOpen = false,
  open: controlledOpen,
  onOpenChange,
  'data-testid': testId,
  className,
  contentClassName,
  children,
}: ArchivedListSectionProps) {
  const [uncontrolledOpen, setUncontrolledOpen] = useState(defaultOpen);
  const buttonId = useId();
  const panelId = useId();

  if (count <= 0) {
    return null;
  }

  const isControlled = controlledOpen !== undefined;
  const isOpen = isControlled ? controlledOpen : uncontrolledOpen;

  function handleToggle() {
    const next = !isOpen;
    if (!isControlled) {
      setUncontrolledOpen(next);
    }
    onOpenChange?.(next);
  }

  return (
    <section
      aria-labelledby={buttonId}
      data-testid={testId}
      className={cn(
        'min-w-0 max-w-full rounded-xl border border-neutral-200/90 bg-neutral-50/70',
        className,
      )}
    >
      <button
        id={buttonId}
        type="button"
        aria-expanded={isOpen}
        aria-controls={panelId}
        data-testid={testId ? `${testId}-toggle` : undefined}
        onClick={handleToggle}
        className={cn(
          'flex min-h-11 w-full items-center justify-between gap-3 rounded-xl px-4 py-3 text-left transition-colors hover:bg-neutral-100/80 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2',
          isOpen && 'rounded-b-none',
        )}
      >
        <span className="flex min-w-0 flex-1 items-center gap-3">
          <ChevronRight
            aria-hidden="true"
            className={cn(
              'h-4 w-4 shrink-0 text-neutral-500 transition-transform duration-150 motion-reduce:transition-none',
              isOpen && 'rotate-90',
            )}
          />
          <span className="flex min-w-0 flex-col items-start gap-0.5 sm:flex-row sm:flex-wrap sm:items-center sm:gap-x-2.5 sm:gap-y-0.5">
            <span className="inline-flex min-w-0 max-w-full items-center gap-1.5 text-sm font-semibold text-neutral-800">
              <span className="break-words">{label}</span>{' '}
              <span className="inline-flex shrink-0 items-center rounded-full bg-neutral-200/80 px-2 py-0.5 text-xs font-semibold tabular-nums text-neutral-700">
                ({count})
              </span>
            </span>
            {description && (
              <span className="break-words text-xs font-normal text-neutral-600">
                {description}
              </span>
            )}
          </span>
        </span>
        <span
          aria-hidden="true"
          className="shrink-0 text-xs font-medium text-neutral-500"
        >
          {isOpen ? 'Hide' : 'Show'}
        </span>
      </button>

      <div
        id={panelId}
        role="region"
        aria-labelledby={buttonId}
        hidden={!isOpen}
        data-testid={testId ? `${testId}-panel` : undefined}
        className={cn('border-t border-neutral-200/80 p-4', contentClassName)}
      >
        {isOpen ? children : null}
      </div>
    </section>
  );
}
