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
  useEffect(() => {
    if (!open) return;
    const close = (event: Event) => {
      if (event instanceof KeyboardEvent ? event.key === 'Escape' : !root.current?.contains(event.target as Node)) setOpen(false);
    };
    document.addEventListener('pointerdown', close);
    document.addEventListener('keydown', close);
    return () => {
      document.removeEventListener('pointerdown', close);
      document.removeEventListener('keydown', close);
    };
  }, [open]);
  if (!company) return null;
  return (
    <div ref={root} className="relative w-full sm:w-auto">
      <button
        type="button"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuId : undefined}
        onClick={() => setOpen((value) => !value)}
        className="inline-flex min-h-11 w-full items-center justify-center gap-1.5 rounded-xl border border-neutral-300 bg-white px-3.5 py-2 text-sm font-semibold text-neutral-800 shadow-sm hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:w-auto"
      >
        <MoreHorizontal className="h-4 w-4" aria-hidden="true" /> More
      </button>
      {open && (
        <div id={menuId} role="menu" aria-label="More payment actions"
          className="absolute right-0 z-30 mt-2 w-full min-w-56 rounded-xl border border-neutral-200 bg-white p-1 shadow-lg sm:w-auto">
          <Link role="menuitem" to="/checks-payments/catch-up" onClick={() => setOpen(false)}
            className="flex min-h-11 items-center rounded-lg px-3 text-sm font-semibold text-neutral-800 hover:bg-neutral-100 focus-visible:bg-neutral-100 focus-visible:outline-none">
            Catch up past payments
          </Link>
        </div>
      )}
    </div>
  );
}
