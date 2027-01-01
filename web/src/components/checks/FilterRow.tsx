import { useId, useState, type ReactNode } from 'react';
import { ListFilter } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { cn } from '@/lib/utils';

/** Every control in the row: the full width of the phone's filter panel, its own width on a computer. */
export const FILTER_CONTROL = 'h-11 w-full min-w-0 rounded-xl border border-neutral-300 bg-white px-3 text-base text-neutral-900 shadow-sm focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 lg:h-10 lg:w-auto lg:text-sm lg:pointer-coarse:h-11';

/** A date or other control with its name beside it. */
export function FilterField({ label, children }: { label: string; children: ReactNode }) {
  return (
    <label className="grid gap-1 text-sm text-neutral-700 lg:flex lg:items-center lg:gap-2">
      <span className="whitespace-nowrap">{label}</span>
      {children}
    </label>
  );
}

/**
 * The search and filters above a Payments & check register list. Below the lg
 * breakpoint the search and the actions stay on screen and the filters fold
 * behind one Filter button that says how many are set. From lg up every
 * control shows, wrapping when it needs to.
 */
export function FilterRow({ label, search, activeCount, actions, children }: {
  label: string;
  search: ReactNode;
  /** How many filters differ from how the list opens, the search not counted. */
  activeCount: number;
  /** What isn't a filter: export, refresh. */
  actions?: ReactNode;
  children: ReactNode;
}) {
  const [open, setOpen] = useState(false);
  const panelId = useId();
  return (
    <div role="group" aria-label={label} className="flex flex-wrap items-center gap-2">
      <div className="w-full lg:w-72">{search}</div>
      <Button type="button" variant="outline" className="flex-1 sm:flex-none lg:hidden" aria-expanded={open} aria-controls={panelId} onClick={() => setOpen((value) => !value)}>
        <ListFilter className="mr-1.5 h-4 w-4" aria-hidden="true" /> {activeCount > 0 ? `Filter · ${activeCount} set` : 'Filter'}
      </Button>
      <div id={panelId} className={cn('order-last w-full gap-3 rounded-xl border border-neutral-200 bg-white p-4 sm:grid-cols-2 lg:order-none lg:contents', open ? 'grid' : 'hidden')}>
        {children}
      </div>
      {actions}
    </div>
  );
}
