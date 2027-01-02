import { useContext, useEffect, useRef, useState, type ReactElement, type ReactNode } from 'react';
import { ChevronDown } from 'lucide-react';
import { cn } from '@/lib/utils';
import { FoldedCards, returnPartHeadingId } from './useReturnPart';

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
  // On a phone the longer cards wait folded, so the next step and the papers are not pages apart from the rest.
  const folds = useContext(FoldedCards);
  const foldable = folds?.parts.includes(part) ?? false;
  const asked = folds?.asked === part;
  const [open, setOpen] = useState(asked);
  const [wasAsked, setWasAsked] = useState(asked);
  if (asked !== wasAsked) {
    setWasAsked(asked);
    if (asked) setOpen(true);
  }
  const folded = foldable && !open;
  return (
    <section aria-labelledby={headingId} className="@container rounded-2xl border border-neutral-200 bg-white px-4 py-3.5">
      <div className="flex flex-wrap items-center justify-between gap-x-3 gap-y-1.5">
        <div className="flex min-h-9 min-w-0 flex-wrap items-center gap-x-2.5 gap-y-1">
          <h2 id={headingId} tabIndex={-1} className="break-words rounded font-display text-[1.0625rem] font-bold text-neutral-950 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">{title}</h2>
          {badge}
        </div>
        {actions && !folded && <div className="flex flex-wrap items-center gap-2">{actions}</div>}
        {foldable && <FoldButton label={<>{open ? 'Hide' : 'Show'}<span className="sr-only"> {title}</span></>} open={open} onOpenChange={setOpen} />}
      </div>
      {/* The same box whether it folds or not, so finding room for two columns never draws it again and loses the focus. */}
      <div hidden={folded}>{children}</div>
    </section>
  );
}

/** A label on the left and its value on the right, one line each. */
export function FactRow({ label, children }: { label: string; children: ReactNode }): ReactElement {
  return (
    <div className="flex items-baseline justify-between gap-4 py-1 text-sm">
      <dt className="max-w-[65%] shrink-0 text-neutral-600 wrap-anywhere">{label}</dt>
      <dd className="min-w-0 text-right font-semibold text-neutral-950 wrap-anywhere">{children}</dd>
    </div>
  );
}

/** Opens and folds what it names. */
export function FoldButton({ label, open, onOpenChange }: { label: ReactNode; open: boolean; onOpenChange: (open: boolean) => void }): ReactElement {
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

/** How long a part must stay on the screen before it counts as seen, so one that is only passing by, or about to be pushed down, doesn't. */
const SEEN_MS = 300;

/**
 * Holds back a part that needs its own request until it is really on the
 * screen, or until `now` says someone asked for it. Reading it is written
 * down, so it is never loaded just in case. The button is for a keyboard or a
 * screen reader that gets here without scrolling.
 */
export function WhenSeen({ now = false, label, onSeen, children }: {
  now?: boolean; label: string;
  /** Runs once, as the part is let in. */
  onSeen?: () => void;
  children: ReactNode;
}): ReactElement {
  const [seen, setSeen] = useState(() => now || typeof IntersectionObserver === 'undefined');
  const spot = useRef<HTMLDivElement>(null);
  if (now && !seen) setSeen(true);
  useEffect(() => {
    if (seen || !spot.current) return undefined;
    let timer: number | undefined;
    let onScreen = false;
    let printing = false;
    // A tab opened in the background, or a page laid out for the printer, has parts "on the screen" that nobody is looking at.
    const look = (): void => {
      window.clearTimeout(timer);
      if (onScreen && !printing && !document.hidden) timer = window.setTimeout(() => setSeen(true), SEEN_MS);
    };
    const beforePrint = (): void => { printing = true; look(); };
    const afterPrint = (): void => { printing = false; look(); };
    // The top margin is the phone's own bar: what is under it can't be seen.
    const observer = new IntersectionObserver((entries) => {
      onScreen = (entries.at(-1)?.intersectionRatio ?? 0) >= 0.75;
      look();
    }, { rootMargin: '-72px 0px 0px', threshold: [0, 0.75] });
    observer.observe(spot.current);
    document.addEventListener('visibilitychange', look);
    window.addEventListener('beforeprint', beforePrint);
    window.addEventListener('afterprint', afterPrint);
    return () => {
      window.clearTimeout(timer);
      observer.disconnect();
      document.removeEventListener('visibilitychange', look);
      window.removeEventListener('beforeprint', beforePrint);
      window.removeEventListener('afterprint', afterPrint);
    };
  }, [seen]);
  const tell = useRef(onSeen);
  useEffect(() => { if (seen) tell.current?.(); }, [seen]);
  if (seen) return <>{children}</>;
  return <div ref={spot} className="py-1"><FoldButton label={label} open={false} onOpenChange={() => setSeen(true)} /></div>;
}
