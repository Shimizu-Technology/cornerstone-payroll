import { useEffect, useRef, type ReactNode } from 'react';
import { SignIn, useAuth } from '@clerk/react';
import { Button } from '@/components/ui/button';
import { getApiBaseUrl } from '@/services/api';
import { useSupportView } from './useSupportView';

export function ClientSupportView({ children }: { children: ReactNode }) {
  const { isLoaded, isSignedIn, getToken, sessionId } = useAuth();
  if (!isLoaded) return <p className="p-6" role="status">Loading support view…</p>;
  if (!isSignedIn) return (
    <main className="grid min-h-screen place-content-center gap-4 p-4">
      <h1 className="font-semibold">Sign in with your staff account</h1>
      <SignIn routing="hash" withSignUp={false} forceRedirectUrl="/app" />
    </main>
  );
  return <ClientGrant key={sessionId} getToken={getToken}>{children}</ClientGrant>;
}

export function ClientGrant({ getToken, children }: { getToken: () => Promise<string | null>; children: ReactNode }) {
  const { grant, loadError, endError, ending, end, retry, leave } = useSupportView(getApiBaseUrl(), getToken, '/app');
  const bar = useRef<HTMLElement>(null);

  // On phones the document scrolls and this bar stays pinned above the app's top bar, which sits below it.
  useEffect(() => {
    const node = bar.current;
    if (!node) return;
    const root = document.documentElement;
    const update = () => root.style.setProperty('--support-bar-height', `${node.offsetHeight}px`);
    update();
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(update);
    observer?.observe(node);
    return () => {
      observer?.disconnect();
      root.style.removeProperty('--support-bar-height');
    };
  }, [grant]);

  if (!grant) return (
    <main className="mx-auto max-w-lg space-y-4 p-6">
      <p role="status">{loadError ?? 'Loading support view…'}</p>
      {loadError && <div className="flex flex-wrap gap-2">
        <Button variant="outline" onClick={retry}>Try again</Button>
        <Button onClick={leave}>Return to payroll</Button>
      </div>}
    </main>
  );

  return (
    <div className="app-shell-viewport flex flex-col [&>div:last-child]:flex-1 lg:[&>div:last-child]:min-h-0">
      <section ref={bar} aria-label="View only" className="sticky top-0 z-40 shrink-0 border-b border-amber-300 bg-amber-50 px-4 pb-2 pt-[calc(0.5rem+env(safe-area-inset-top))] text-amber-950 lg:relative lg:pt-2">
        <div className="flex items-center justify-between gap-3">
          <p className="min-w-0 break-words text-sm font-semibold">Viewing as {grant.name}, view only</p>
          <Button variant="outline" className="shrink-0" onClick={() => void end()} disabled={ending}>
            {ending ? 'Ending…' : 'End'}
          </Button>
        </div>
        {endError && <p role="alert" className="mt-1 text-sm">{endError}</p>}
      </section>
      {children}
    </div>
  );
}
