import { useEffect, useId, useRef, useState } from 'react';
import { Link } from 'react-router';
import { MoreHorizontal } from 'lucide-react';
import { useCatchUpCompany } from '@/pages/check-catch-up/useCatchUpCompany';

export function CheckCatchUpLink() {
  const company = useCatchUpCompany();
  if (!company) return null;
  return (
    <Link to="/checks-payments/catch-up" className="inline-flex min-h-11 items-center justify-center px-2 text-sm font-semibold text-primary-800 hover:underline">
      Catch up past payments
    </Link>
  );
}

/**
 * The Payments tab's less frequent jobs, under one "More" button beside
 * New payment. Today that is the firm admins' Catch up past payments; anyone
 * else sees no menu.
 */
export function CatchUpMenu() {
  const company = useCatchUpCompany();
  const [open, setOpen] = useState(false);
  const menuId = useId();
  const root = useRef<HTMLDivElement>(null);
  const button = useRef<HTMLButtonElement>(null);
  const firstItem = useRef<HTMLAnchorElement>(null);
  // The menu-button pattern: opening moves focus into the menu; Escape
  // closes it and puts focus back on More. A press outside closes it and
  // leaves focus where that press put it; tabbing out closes it too.
  useEffect(() => {
    if (!open) return;
    firstItem.current?.focus();
    const closeOutside = (event: PointerEvent) => {
      if (!root.current?.contains(event.target as Node)) setOpen(false);
    };
    const closeOnEscape = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return;
      setOpen(false);
      button.current?.focus();
    };
    document.addEventListener('pointerdown', closeOutside);
    document.addEventListener('keydown', closeOnEscape);
    return () => {
      document.removeEventListener('pointerdown', closeOutside);
      document.removeEventListener('keydown', closeOnEscape);
    };
  }, [open]);
  if (!company) return null;
  return (
    <div ref={root} className="relative w-full sm:w-auto"
      onBlur={(event) => { if (open && !root.current?.contains(event.relatedTarget as Node | null) && event.relatedTarget) setOpen(false); }}>
      <button
        ref={button}
        type="button"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuId : undefined}
        onClick={() => setOpen((value) => !value)}
        onKeyDown={(event) => { if (event.key === 'ArrowDown') { event.preventDefault(); setOpen(true); } }}
        className="inline-flex min-h-11 w-full items-center justify-center gap-1.5 rounded-xl border border-neutral-300 bg-white px-3.5 py-2 text-sm font-semibold text-neutral-800 shadow-sm hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:w-auto"
      >
        <MoreHorizontal className="h-4 w-4" aria-hidden="true" /> More
      </button>
      {open && (
        <div id={menuId} role="menu" aria-label="More payment actions"
          className="absolute right-0 z-30 mt-2 w-full min-w-56 rounded-xl border border-neutral-200 bg-white p-1 shadow-lg sm:w-auto">
          <Link ref={firstItem} role="menuitem" to="/checks-payments/catch-up" onClick={() => setOpen(false)}
            className="flex min-h-11 items-center rounded-lg px-3 text-sm font-semibold text-neutral-800 hover:bg-neutral-100 focus-visible:bg-neutral-100 focus-visible:outline-none">
            Catch up past payments
          </Link>
        </div>
      )}
    </div>
  );
}
