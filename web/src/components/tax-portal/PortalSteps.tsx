import type { ReactElement } from 'react';
import { cn } from '@/lib/utils';
import type { TaxPortalStep } from '@/services/tax-portal';

const STEP_LABELS: Record<TaxPortalStep['key'], string> = { papers: 'Papers', preparing: 'Preparing', signing: 'Signing', done: 'Done' };
const STATE_TEXT: Record<TaxPortalStep['state'], string> = { complete: 'finished', current: 'we’re here now', upcoming: 'not yet', not_needed: 'Not needed' };

/** Papers, Preparing, Signing, Done, on one line. It only folds when someone's text is very large. A signature nobody had to give says so, in words. */
export function PortalSteps({ steps }: { steps: TaxPortalStep[] }): ReactElement {
  return (
    <ol aria-label="Where your return is" className="grid grid-cols-[repeat(auto-fit,minmax(min(100%,3.5rem),1fr))] gap-x-1.5 gap-y-3 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      {steps.map(({ key, state }) => {
        const behind = state === 'complete' || state === 'not_needed';
        return (
          <li key={key} aria-current={state === 'current' ? 'step' : undefined} className="min-w-0 space-y-2">
            <span aria-hidden="true" className={cn('block h-1.5 rounded-full', behind ? 'bg-success-700' : state === 'current' ? 'bg-primary-700' : 'bg-neutral-200')} />
            <span className={cn('block text-xs sm:text-sm', state === 'current' ? 'font-bold text-primary-800' : state === 'complete' ? 'font-semibold text-success-800' : 'font-medium text-neutral-600')}>
              {STEP_LABELS[key]}<span className="sr-only">, </span>
              <span className={state === 'not_needed' ? 'block font-medium text-neutral-600' : 'sr-only'}>{STATE_TEXT[state]}</span>
            </span>
          </li>
        );
      })}
    </ol>
  );
}
