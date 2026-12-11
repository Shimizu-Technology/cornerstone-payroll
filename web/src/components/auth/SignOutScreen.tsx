import type { ReactElement } from 'react';
import { Button } from '@/components/ui/button';
import { signOutNavigation, type SignOutStatus } from '@/contexts/AuthContext';
import { useSignOutToLogin } from '@/hooks/useSignOutToLogin';

/**
 * Stands in for the workspace while a sign-out runs, until AuthContext opens
 * the next page, so nothing routes to /login (or remembers a return page) in
 * place. If Clerk refuses or doesn't answer in time, it offers a retry or a
 * reload: Clerk keeps its session unloaded after a refused sign-out, so the
 * workspace can't just reappear. 'reloading' covers a back-forward cache
 * restore until the reload lands. Tax, supervisor and notice screens see this
 * too, so the copy names no workspace.
 */
export function SignOutScreen({ status }: { status: Exclude<SignOutStatus, 'idle'> }): ReactElement {
  const signOutToLogin = useSignOutToLogin();
  return (
    <main className="grid min-h-dvh place-items-center bg-neutral-50 px-4 py-10">
      {status !== 'failed' ? (
        <p role="status" className="inline-flex items-center gap-2 rounded-full border border-neutral-200 bg-white px-4 py-2 text-sm font-medium text-neutral-700 shadow-sm">
          <span className="h-4 w-4 animate-spin rounded-full border-2 border-primary-200 border-t-primary-600" aria-hidden="true" />
          {status === 'reloading' ? 'Loading…' : 'Signing out…'}
        </p>
      ) : (
        <div className="w-full max-w-md space-y-4 rounded-2xl border border-neutral-200 bg-white p-6 shadow-sm sm:p-8">
          <div role="alert" className="space-y-2">
            <h1 className="text-xl font-semibold text-neutral-950">We couldn&rsquo;t sign you out.</h1>
            <p className="text-sm text-neutral-700">Check your internet connection, then try again.</p>
          </div>
          <div className="flex flex-col gap-2 sm:flex-row">
            <Button type="button" onClick={() => { void signOutToLogin(); }}>Try again</Button>
            <Button type="button" variant="outline" onClick={signOutNavigation.reload}>Reload page</Button>
          </div>
        </div>
      )}
    </main>
  );
}
