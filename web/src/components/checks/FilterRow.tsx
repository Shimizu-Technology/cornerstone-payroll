import type { ReactNode } from 'react';

/**
 * The filters above a Payments & check register list. Below the lg breakpoint they
 * sit on one line that scrolls sideways (hidden scrollbar, snap, and a fade
 * on the right edge as the cue that more controls follow). From lg up they
 * wrap, so every control is visible on a desktop screen.
 */
export function FilterRow({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div
      role="group"
      aria-label={label}
      data-scroll-row
      className={[
        '-mx-4 flex snap-x flex-nowrap items-end gap-2 overflow-x-auto px-4 py-0.5 pr-10 sm:mx-0 sm:px-0 sm:pr-10',
        '[mask-image:linear-gradient(to_right,#000_calc(100%-2.5rem),transparent)] [scrollbar-width:none] [&::-webkit-scrollbar]:hidden',
        '[&>*]:shrink-0 [&>*]:snap-start',
        'lg:flex-wrap lg:overflow-visible lg:pr-0 lg:[mask-image:none]',
      ].join(' ')}
    >
      {children}
    </div>
  );
}
