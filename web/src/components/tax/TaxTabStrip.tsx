import { useEffect, useRef, useState, type ReactElement } from 'react';
import { ChevronRight } from 'lucide-react';
import { WorkspaceTabs, type WorkspaceTab } from '@/components/records/WorkspaceTabs';

interface TaxTabStripProps {
  label: string;
  tabs: WorkspaceTab[];
}

/**
 * A record's section tabs. On a phone the strip scrolls sideways; a soft fade
 * and arrow at the right edge say more tabs are off-screen, and go away once
 * the last tab is in view.
 */
export function TaxTabStrip({ label, tabs }: TaxTabStripProps): ReactElement {
  const wrapperRef = useRef<HTMLDivElement>(null);
  const [moreToRight, setMoreToRight] = useState(false);

  useEffect(() => {
    const row = wrapperRef.current?.querySelector('nav');
    if (!row) return undefined;
    const update = (): void => setMoreToRight(row.scrollWidth - row.clientWidth - row.scrollLeft > 4);
    update();
    row.addEventListener('scroll', update, { passive: true });
    window.addEventListener('resize', update);
    return () => {
      row.removeEventListener('scroll', update);
      window.removeEventListener('resize', update);
    };
  }, [tabs.length]);

  return (
    <div ref={wrapperRef} className="relative -mx-4 sm:mx-0 sm:overflow-hidden sm:rounded-2xl sm:border sm:border-neutral-200">
      <WorkspaceTabs label={label} tabs={tabs} />
      {moreToRight && (
        <div
          aria-hidden="true"
          data-testid="tab-strip-more-hint"
          className="pointer-events-none absolute inset-y-0 right-0 flex w-12 items-center justify-end bg-gradient-to-l from-white via-white/80 to-transparent pr-1 sm:hidden"
        >
          <ChevronRight className="h-4 w-4 text-neutral-500" />
        </div>
      )}
    </div>
  );
}
