import { useState, type ReactElement } from 'react';
import { reloadForStaleChunk } from '@/lib/stale-chunk-reload';

export function AppErrorFallback({ error }: { error?: unknown }): ReactElement {
  // A chunk from an earlier deploy failed to load: reload once into the new build.
  const [updating] = useState(() => reloadForStaleChunk(error));

  return (
    <div className="flex min-h-screen items-center justify-center bg-neutral-50 px-4 py-12">
      <div className="max-w-md rounded-[1.35rem] border border-neutral-200 bg-white p-6 text-center shadow-[0_18px_45px_-32px_rgba(15,23,42,0.45)]">
        <p className="text-xs font-bold uppercase tracking-[0.16em] text-primary-700">Cornerstone Payroll</p>
        {updating ? (
          <h1 role="status" className="mt-3 font-display text-2xl font-extrabold tracking-tight text-neutral-950">Updating to the latest version…</h1>
        ) : (
          <>
            <h1 className="mt-3 font-display text-2xl font-extrabold tracking-tight text-neutral-950">Something went wrong</h1>
            <p className="mt-2 text-sm leading-6 text-neutral-500">
              Refresh the page to reload the workspace. If this keeps happening, contact support with the page you were opening.
            </p>
            <button
              type="button"
              onClick={() => window.location.reload()}
              className="mt-5 inline-flex items-center justify-center rounded-full bg-primary-700 px-4 py-2.5 text-sm font-semibold text-white transition hover:bg-primary-800"
            >
              Reload page
            </button>
          </>
        )}
      </div>
    </div>
  );
}
