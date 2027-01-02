import { useEffect, useRef, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { isFiledNow, stageColor } from '@/lib/tax-practice';
import { cn } from '@/lib/utils';
import type { TaxReturnDetail, TaxWorkflowStage } from '@/services/tax-practice';

const LETTER_STEPS = ['To answer', 'Answer sent', 'Closed'];

function LetterProgress({ at }: { at: number }): ReactElement {
  return (
    <section aria-label="Progress">
      <ol className="flex max-w-xl gap-1">
        {LETTER_STEPS.map((step, index) => (
          <li key={step} aria-current={index === at ? 'step' : undefined} className="min-w-0 flex-1">
            <span aria-hidden="true" className={cn('block h-1 rounded-full', index > at ? 'bg-neutral-200' : index < at ? 'bg-primary-300' : 'bg-primary-700')} />
            <span className={cn('mt-1.5 block truncate text-xs', index === at ? 'font-bold text-neutral-950' : 'font-medium text-neutral-600')}>{step}</span>
          </li>
        ))}
      </ol>
    </section>
  );
}

/** Where the return is among the firm's own stages, in the firm's order. */
export function TaxReturnProgress({ taxReturn, stages, failed, onRetry }: {
  taxReturn: TaxReturnDetail; stages: TaxWorkflowStage[]; failed: boolean; onRetry: () => void;
}): ReactElement {
  const row = useRef<HTMLOListElement>(null);
  const active = stages.filter((stage) => stage.is_active).sort((a, b) => a.position - b.position || a.id - b.id);
  const at = active.findIndex((stage) => stage.id === taxReturn.stage?.id);
  const name = taxReturn.stage?.name;
  const isLetter = taxReturn.return_type === 'notice';

  // With many stages the line scrolls sideways, so this return's own is brought into view (never the page itself).
  useEffect(() => {
    const line = row.current;
    const item = line?.children[at];
    if (!line || !(item instanceof HTMLElement)) return;
    line.scrollLeft = item.offsetLeft - (line.clientWidth - item.clientWidth) / 2;
  }, [at, active.length]);

  if (failed) {
    return (
      <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <span>Stages couldn’t load, so the return can’t be moved right now.</span>
        <Button type="button" variant="outline" onClick={onRetry}>Try again</Button>
      </Alert>
    );
  }
  // A letter is answered and closed. The steps of preparing and filing a return say nothing about it.
  if (isLetter) return <LetterProgress at={taxReturn.stage?.is_terminal ? 2 : isFiledNow(taxReturn) ? 1 : 0} />;
  return (
    <section aria-label="Progress" className="@container min-h-9">
      {active.length > 0 && <>
        <p className={cn('mb-1.5 text-sm font-semibold text-neutral-800', at >= 0 && '@min-[54rem]:sr-only')}>
          {at >= 0 ? `Step ${at + 1} of ${active.length}: ${name}`
            : name ? `In ${name}, a stage your firm has turned off` : 'Not in a stage yet'}
        </p>
        <ol ref={row} className="relative flex gap-1 overflow-x-auto [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
          {active.map((stage, index) => (
            <li key={stage.id} aria-current={index === at ? 'step' : undefined} title={stage.name} className="min-w-3 flex-1 @min-[54rem]:min-w-[5.5rem]">
              <span
                aria-hidden="true"
                className={cn('block h-1 rounded-full', at < 0 || index > at ? 'bg-neutral-200' : index < at ? 'bg-primary-300' : '')}
                style={index === at ? { backgroundColor: stageColor(stage.color) } : undefined}
              />
              <span className={cn('mt-1.5 hidden truncate text-xs @min-[54rem]:block', index === at ? 'font-bold text-neutral-950' : 'font-medium text-neutral-600')}>{stage.name}</span>
            </li>
          ))}
        </ol>
      </>}
    </section>
  );
}
