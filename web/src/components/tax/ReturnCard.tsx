import { useEffect, useRef, useState, type ReactElement, type ReactNode } from 'react';
import { ChevronDown } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { cn } from '@/lib/utils';
import { returnPartHeadingId } from './useReturnPart';

interface ReturnCardProps {
  /** Names the card for the page's addresses and for screen readers. */
  part: string;
  title: string;
  /** Beside the title: a badge with the one thing to know. */
  badge?: ReactNode;
  /** The card's buttons, in line with the title when there's room. */
  actions?: ReactNode;
  children?: ReactNode;
}

/** One part of a return. Its heading can take the focus, so an address can open the page right there. */
export function ReturnCard({ part, title, badge, actions, children }: ReturnCardProps): ReactElement {
  const headingId = returnPartHeadingId(part);
  return (
    <section aria-labelledby={headingId} className="@container rounded-2xl border border-neutral-200 bg-white px-4 py-3.5">
      <div className="flex flex-wrap items-center justify-between gap-x-3 gap-y-1.5">
        <div className="flex min-h-9 min-w-0 flex-wrap items-center gap-x-2.5 gap-y-1">
          <h2 id={headingId} tabIndex={-1} className="break-words rounded font-display text-[1.0625rem] font-bold text-neutral-950 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">{title}</h2>
          {badge}
        </div>
        {actions && <div className="flex flex-wrap items-center gap-2">{actions}</div>}
      </div>
      {children}
    </section>
  );
}

/** A label on the left and its value on the right, one line each. */
export function FactRow({ label, children }: { label: string; children: ReactNode }): ReactElement {
  return (
    <div className="flex items-baseline justify-between gap-4 py-1 text-sm">
      <dt className="shrink-0 text-neutral-600">{label}</dt>
      <dd className="min-w-0 text-right font-semibold text-neutral-950 wrap-anywhere">{children}</dd>
    </div>
  );
}

/** Opens and folds what it names. */
export function FoldButton({ label, open, onOpenChange }: { label: string; open: boolean; onOpenChange: (open: boolean) => void }): ReactElement {
  return (
    <button
      type="button"
      aria-expanded={open}
      onClick={() => onOpenChange(!open)}
      className="-ml-1 inline-flex min-h-11 items-center gap-1.5 rounded-lg px-1 text-left text-sm font-semibold text-primary-800 underline-offset-4 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-9 sm:pointer-coarse:min-h-11"
    >
      {label}
      <ChevronDown aria-hidden="true" className={cn('h-4 w-4 shrink-0 transition-transform motion-reduce:transition-none', open && 'rotate-180')} />
    </button>
  );
}

/** Something longer, one press away. Once opened it stays in place while folded, so nothing typed in it is lost. */
export function Fold({ label, openLabel = label, open, onOpenChange, children }: {
  label: string; openLabel?: string; open: boolean; onOpenChange: (open: boolean) => void; children: ReactNode;
}): ReactElement {
  const [opened, setOpened] = useState(open);
  if (open && !opened) setOpened(true);
  return (
    <div>
      <FoldButton label={open ? openLabel : label} open={open} onOpenChange={onOpenChange} />
      {opened && <div hidden={!open} className="pb-1 pt-1">{children}</div>}
    </div>
  );
}

/**
 * Holds back a part that needs its own request until it is close to the
 * screen, or until `now` says someone asked for it. The button is for a
 * keyboard or a screen reader that gets here without scrolling.
 */
export function WhenNear({ now = false, label, onNear, children }: {
  now?: boolean; label: string;
  /** Runs once, as the part is let in. */
  onNear?: () => void;
  children: ReactNode;
}): ReactElement {
  const [near, setNear] = useState(() => now || typeof IntersectionObserver === 'undefined');
  const spot = useRef<HTMLDivElement>(null);
  if (now && !near) setNear(true);
  useEffect(() => {
    if (near || !spot.current) return undefined;
    // scrollMargin reaches past the page's own scroller on a wide screen; browsers without it load on sight.
    const observer = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting)) setNear(true);
    }, { rootMargin: '200px 0px', scrollMargin: '200px 0px' } as IntersectionObserverInit);
    observer.observe(spot.current);
    return () => observer.disconnect();
  }, [near]);
  const tell = useRef(onNear);
  useEffect(() => { if (near) tell.current?.(); }, [near]);
  if (near) return <>{children}</>;
  return <div ref={spot} className="py-1"><Button type="button" variant="ghost" size="sm" className="-ml-3" onClick={() => setNear(true)}>{label}</Button></div>;
}
