import type { ReactElement } from 'react';

export function PageLoader(): ReactElement {
  return (
    <div className="flex min-h-[320px] items-center justify-center px-6 py-12">
      <div className="inline-flex items-center gap-3 rounded-full border border-neutral-200 bg-white/85 px-4 py-2 text-sm font-medium text-neutral-600 shadow-sm shadow-neutral-200/70">
        <span className="h-4 w-4 animate-spin rounded-full border-2 border-primary-200 border-t-primary-600" aria-hidden="true" />
        Loading workspace
      </div>
    </div>
  );
}
