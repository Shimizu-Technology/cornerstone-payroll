import { useEffect, useState, type ReactElement } from 'react';
import { History } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { guamDateTime } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxWorkflowEvent } from '@/services/tax-practice';

/** Turns an event type like "stage_changed" into "Stage changed" when the server sent no description. */
function eventLabel(event: TaxWorkflowEvent): string {
  if (event.description) return event.description;
  const text = event.event_type.replace(/_/g, ' ');
  return text.charAt(0).toUpperCase() + text.slice(1);
}

/**
 * The return's append-only history: every stage move, field change, income
 * source and invoice link, newest last. Nothing here can be edited or removed.
 */
export function TaxReturnHistory({ returnId }: { returnId: number }): ReactElement {
  const [events, setEvents] = useState<TaxWorkflowEvent[]>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    taxPracticeApi.listReturnEvents(returnId, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setEvents(next); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [returnId, attempt]);

  if (failed) {
    return (
      <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <span>The history couldn’t be loaded.</span>
        <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
      </Alert>
    );
  }
  if (!events) return <WorkspaceLoader label="Loading history" minHeightClassName="min-h-40" />;

  return (
    <section aria-labelledby="tax-history-title" className="space-y-3">
      <div>
        <h2 id="tax-history-title" className="text-base font-bold text-neutral-950">History</h2>
        <p className="text-sm text-neutral-600">Every change to this return, oldest first. The history can’t be edited or deleted. All dates and times are Guam time.</p>
      </div>
      {events.length === 0 ? (
        <p className="rounded-xl border border-dashed border-neutral-300 px-4 py-6 text-center text-sm text-neutral-600">No changes recorded yet.</p>
      ) : (
        <ol className="space-y-0 rounded-2xl border border-neutral-200 bg-white p-4">
          {events.map((event, index) => (
            <li key={event.id} className="relative flex gap-3 pb-4 last:pb-0">
              {index < events.length - 1 && <span aria-hidden="true" className="absolute left-[0.6875rem] top-6 h-[calc(100%-1rem)] w-px bg-neutral-200" />}
              <span className="mt-0.5 flex h-6 w-6 shrink-0 items-center justify-center rounded-full bg-primary-50 text-primary-700">
                <History aria-hidden="true" className="h-3.5 w-3.5" />
              </span>
              <span className="min-w-0">
                <span className="block break-words text-sm font-semibold text-neutral-950">{eventLabel(event)}</span>
                {(event.old_value || event.new_value) && !event.description && (
                  <span className="block break-words text-sm text-neutral-700">{event.old_value ?? 'blank'} → {event.new_value ?? 'blank'}</span>
                )}
                <span className="block text-xs text-neutral-600">
                  {guamDateTime(event.occurred_at)}{event.actor_name ? ` · ${event.actor_name}` : event.actor_type === 'system' ? ' · Automatic' : ''}
                </span>
              </span>
            </li>
          ))}
        </ol>
      )}
    </section>
  );
}
