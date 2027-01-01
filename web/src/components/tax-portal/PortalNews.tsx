import { useEffect, useRef, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';

/**
 * What became of the file the client just sent, or nothing. The button they
 * pressed is gone by then, so the message takes the focus it had. Pass a new
 * object for each file, so two with the same name are both read out.
 */
export function PortalNews({ news }: { news?: { tone: 'success' | 'warning' | 'error'; text: string } }): ReactElement {
  const ref = useRef<HTMLDivElement>(null);
  const failed = news?.tone === 'error';
  useEffect(() => {
    // A problem can move here long after the tap, when its card goes: then it only picks up a focus nothing else has.
    if (news && (!failed || document.activeElement === document.body)) ref.current?.focus();
  }, [news, failed]);
  return (
    <div ref={ref} tabIndex={-1} aria-live="polite" className="rounded-xl empty:hidden focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
      {news && <Alert tone={news.tone} role="none" className="[overflow-wrap:anywhere]">{news.text}</Alert>}
    </div>
  );
}
