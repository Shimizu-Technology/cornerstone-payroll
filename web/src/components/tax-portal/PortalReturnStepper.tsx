import type { ReactElement } from 'react';
import { Check } from 'lucide-react';
import { cn } from '@/lib/utils';
import type { TaxPortalStep } from '@/services/tax-portal';

const STATE_TEXT: Record<TaxPortalStep['state'], string> = { complete: 'done', current: 'current step', upcoming: 'not started' };

/** Where the return is: the firm's active stages in order. Vertical on a phone, a row from `sm`. */
export function PortalReturnStepper({ steps }: { steps: TaxPortalStep[] }): ReactElement | null {
  if (steps.length === 0) return null;
  return (
    <ol aria-label="Return progress" className="flex flex-col gap-2 sm:flex-row sm:gap-0">
      {steps.map((step, index) => (
        <li
          key={step.id}
          aria-current={step.state === 'current' ? 'step' : undefined}
          className="flex min-w-0 items-center gap-3 sm:flex-1 sm:flex-col sm:items-start sm:gap-2"
        >
          <div className="flex items-center sm:w-full">
            <span
              aria-hidden="true"
              className={cn(
                'flex h-8 w-8 shrink-0 items-center justify-center rounded-full border-2 text-sm font-bold',
                step.state === 'complete' && 'border-success-700 bg-success-700 text-white',
                step.state === 'current' && 'border-primary-700 bg-white text-primary-800',
                step.state === 'upcoming' && 'border-neutral-300 bg-white text-neutral-600',
              )}
            >
              {step.state === 'complete' ? <Check className="h-4 w-4" /> : index + 1}
            </span>
            {index < steps.length - 1 && (
              <span aria-hidden="true" className={cn('hidden h-0.5 flex-1 sm:block', step.state === 'complete' ? 'bg-success-700' : 'bg-neutral-200')} />
            )}
          </div>
          <span className={cn('min-w-0 text-sm sm:pr-2', step.state === 'current' ? 'font-bold text-neutral-950' : 'text-neutral-700')}>
            {step.name}
            <span className="sr-only">, {STATE_TEXT[step.state]}</span>
          </span>
        </li>
      ))}
    </ol>
  );
}
