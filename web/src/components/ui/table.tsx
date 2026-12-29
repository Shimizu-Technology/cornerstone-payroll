import { forwardRef, useEffect, useRef, type HTMLAttributes, type TdHTMLAttributes, type ThHTMLAttributes } from 'react';
import { cn } from '@/lib/utils';
import { keepFocusedCellInView } from './table-focus';

interface TableProps extends HTMLAttributes<HTMLTableElement> {
  containerClassName?: string;
  stickyHeader?: boolean;
}

interface TableBodyProps extends HTMLAttributes<HTMLTableSectionElement> {
  striped?: boolean;
}

interface StickyCellProps {
  stickyLeft?: boolean;
}

/**
 * Remembers which control a press landed on until the press has done its work,
 * even when it is released outside the table or a menu swallows the release.
 */
function usePressedControl() {
  const press = useRef<{ target: EventTarget; listeners: AbortController } | null>(null);
  const clear = () => {
    press.current?.listeners.abort();
    press.current = null;
  };
  useEffect(() => clear, []);

  const start = (target: EventTarget) => {
    clear();
    const current = { target, listeners: new AbortController() };
    press.current = current;
    const options = { capture: true, signal: current.listeners.signal };
    // A tap can focus the control a moment after it is released.
    const release = () => { setTimeout(() => { if (press.current === current) clear(); }, 500); };
    window.addEventListener('pointerup', release, options);
    window.addEventListener('pointercancel', clear, options);
    window.addEventListener('keydown', clear, options);
  };

  /** Whether this focus came from pressing the control, or its label. */
  const causedFocus = (focused: Element) => {
    const target = press.current?.target;
    clear();
    if (!(target instanceof Element)) return false;
    return focused.contains(target) || target.closest('label')?.control === focused;
  };

  return { start, causedFocus };
}

const Table = forwardRef<HTMLTableElement, TableProps>(
  ({ className, containerClassName, stickyHeader = false, ...props }, ref) => {
    const press = usePressedControl();
    return (
      // A box someone tabs into must never sit under the fixed name column or
      // the fixed titles (hours table, Dec 29 blind test).
      <div
        className={cn('relative isolate max-w-full overflow-auto overscroll-x-contain', containerClassName)}
        onPointerDownCapture={event => press.start(event.target)}
        onFocus={event => {
          // Moving the pressed control before click can make the click miss it.
          if (!press.causedFocus(event.target)) keepFocusedCellInView(event);
        }}
      >
        <table
          ref={ref}
          className={cn(
            'w-full caption-bottom text-sm',
            // Sticky header cells need their own background and bottom edge, or
            // rows scrolling under them show through (Employees list, tester G2).
            stickyHeader && [
              '[&_thead_th]:sticky [&_thead_th]:top-0 [&_thead_th]:z-20',
              // The fixed first title stays above the titles that slide under it.
              '[&_thead_th[data-sticky-left]]:z-30',
              // Only cells that don't set their own background (e.g. a highlighted column).
              "[&_thead_th:not([class*='bg-'])]:bg-neutral-50",
              "[&_thead_th]:after:pointer-events-none [&_thead_th]:after:absolute [&_thead_th]:after:inset-x-0 [&_thead_th]:after:bottom-0 [&_thead_th]:after:h-px [&_thead_th]:after:bg-neutral-200 [&_thead_th]:after:content-['']",
            ],
            className
          )}
          {...props}
        />
      </div>
    );
  }
);
Table.displayName = 'Table';

const TableHeader = forwardRef<HTMLTableSectionElement, HTMLAttributes<HTMLTableSectionElement>>(
  ({ className, ...props }, ref) => (
    <thead ref={ref} className={cn('bg-neutral-50', className)} {...props} />
  )
);
TableHeader.displayName = 'TableHeader';

const TableBody = forwardRef<HTMLTableSectionElement, TableBodyProps>(
  ({ className, striped = false, ...props }, ref) => (
    <tbody
      ref={ref}
      className={cn(
        'divide-y divide-neutral-200',
        striped && '[&_tr:nth-child(odd)]:bg-white [&_tr:nth-child(even)]:bg-neutral-100',
        className
      )}
      {...props}
    />
  )
);
TableBody.displayName = 'TableBody';

const TableFooter = forwardRef<HTMLTableSectionElement, HTMLAttributes<HTMLTableSectionElement>>(
  ({ className, ...props }, ref) => (
    <tfoot
      ref={ref}
      className={cn('bg-neutral-50 font-medium', className)}
      {...props}
    />
  )
);
TableFooter.displayName = 'TableFooter';

const TableRow = forwardRef<HTMLTableRowElement, HTMLAttributes<HTMLTableRowElement>>(
  ({ className, ...props }, ref) => (
    <tr
      ref={ref}
      className={cn('transition-colors hover:bg-neutral-50', className)}
      {...props}
    />
  )
);
TableRow.displayName = 'TableRow';

const TableHead = forwardRef<HTMLTableCellElement, ThHTMLAttributes<HTMLTableCellElement> & StickyCellProps>(
  ({ className, stickyLeft = false, ...props }, ref) => (
    <th
      ref={ref}
      data-sticky-left={stickyLeft ? '' : undefined}
      className={cn(
        'px-6 py-3 text-left text-xs font-medium text-neutral-600',
        stickyLeft && 'sticky left-0 z-50 border-r border-neutral-200 bg-neutral-50 shadow-[12px_0_18px_-14px_rgba(15,23,42,0.55)]',
        className
      )}
      {...props}
    />
  )
);
TableHead.displayName = 'TableHead';

const TableCell = forwardRef<HTMLTableCellElement, TdHTMLAttributes<HTMLTableCellElement> & StickyCellProps>(
  ({ className, stickyLeft = false, ...props }, ref) => (
    <td
      ref={ref}
      data-sticky-left={stickyLeft ? '' : undefined}
      className={cn(
        'px-6 py-4 whitespace-nowrap',
        stickyLeft && 'sticky left-0 z-10 border-r border-neutral-200 bg-inherit shadow-[12px_0_18px_-14px_rgba(15,23,42,0.45)]',
        className
      )}
      {...props}
    />
  )
);
TableCell.displayName = 'TableCell';

export {
  Table,
  TableHeader,
  TableBody,
  TableFooter,
  TableHead,
  TableRow,
  TableCell,
};
