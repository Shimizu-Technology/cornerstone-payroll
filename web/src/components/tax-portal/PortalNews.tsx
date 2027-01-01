import { useEffect, useRef, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import type { PortalSaid } from '@/lib/tax-portal';

/**
 * What became of the file the client just sent, or nothing. The button they
 * pressed is usually gone by then, so the message takes the focus it had, but
 * never takes it from somewhere they have gone since. Pass a new object for
 * each file, so two with the same name are both said.
 */
export function PortalNews({ news, next }: { news?: PortalSaid; next?: string }): ReactElement {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (news && document.activeElement === document.body) ref.current?.focus();
  }, [news]);
  return (
    <div ref={ref} tabIndex={-1} aria-live="polite" className="rounded-xl empty:hidden focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
      {news && <Alert tone={news.tone} role="none" className="[overflow-wrap:anywhere]">{news.text}{next && ` ${next}`}</Alert>}
    </div>
  );
}
