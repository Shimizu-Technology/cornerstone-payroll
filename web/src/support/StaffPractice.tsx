import { useRef, type ReactElement, type ReactNode } from 'react';
import { Button } from '@/components/ui/button';
import { getApiBaseUrl } from '@/services/api';
import { leavePractice, PRACTICE_HOME } from './practice';
import { useBarHeight } from './useBarHeight';
import { usePractice } from './usePractice';

const leave = (): true => {
  leavePractice(PRACTICE_HOME);
  return true;
};

/** A practice tab on the staff site: the bar stays over every page, and the pages go away when the session does. */
export function StaffPractice({ children }: { children: ReactNode }): ReactElement {
  const { details, problem, stopping, stopFailed, stop, retry } = usePractice(getApiBaseUrl(), leave);
  const bar = useRef<HTMLElement>(null);
  useBarHeight(bar, '--support-bar-height', Boolean(details));

  if (!details) return <PracticeStopped problem={problem} onRetry={retry} />;

  return (
    <div className="app-shell-viewport flex flex-col [&>div:last-child]:flex-1 lg:[&>div:last-child]:min-h-0">
      <section ref={bar} aria-label="Practicing" className="sticky top-0 z-40 shrink-0 border-b border-sky-300 bg-sky-50 px-4 pb-2 pt-[calc(0.5rem+env(safe-area-inset-top))] text-sky-950 lg:relative lg:pt-2 print:hidden">
        <div className="flex items-center justify-between gap-3">
          <p className="min-w-0 text-sm [overflow-wrap:anywhere]">
            <span className="font-semibold">Practicing as {details.name} ({details.company_name}).</span> Nothing here is real.
          </p>
          <Button variant="outline" className="shrink-0" onClick={() => void stop()} disabled={stopping}>
            {stopping ? 'Stopping…' : 'Stop practicing'}
          </Button>
        </div>
        {stopFailed && <p role="alert" className="mt-1 text-sm">Couldn’t stop practicing. Check your connection and try again.</p>}
      </section>
      {children}
    </div>
  );
}

/** What fills the tab when there is no session to show. */
export function PracticeStopped({ problem, onRetry }: { problem: 'ended' | 'failed' | null; onRetry: () => void }): ReactElement {
  return (
    <main className="mx-auto max-w-lg space-y-4 p-6">
      <p role="status" className="text-base text-neutral-900">
        {problem === 'ended' ? 'This practice session has ended.' : problem ? 'Couldn’t open this practice session.' : 'Opening…'}
      </p>
      {problem && (
        <div className="flex flex-wrap gap-2">
          {problem === 'failed' && <Button onClick={onRetry}>Try again</Button>}
          <Button variant={problem === 'failed' ? 'outline' : 'primary'} onClick={leave}>Back to Demo access</Button>
        </div>
      )}
    </main>
  );
}
