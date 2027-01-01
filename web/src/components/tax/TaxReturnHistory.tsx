import { useEffect, useState, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { useRefreshMark } from '@/hooks/useRefreshMark';
import { guamDateTime } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnDetail, type TaxWorkflowEvent } from '@/services/tax-practice';
import { ReturnCard } from './ReturnCard';

const LATEST = 4;

/** Turns an event type like "stage_changed" into "Stage changed" when the server sent no description. */
function eventLabel(event: TaxWorkflowEvent): string {
  if (event.description) return event.description;
  const text = event.event_type.replace(/_/g, ' ');
  return text.charAt(0).toUpperCase() + text.slice(1);
}

/**
 * The return's append-only history, newest first. The latest few came with
 * the return; the whole of it is asked for only when someone wants to see it.
 */
export function TaxReturnHistory({ taxReturn, showAll, onShowAll }: {
  taxReturn: TaxReturnDetail; showAll: boolean; onShowAll: () => void;
}): ReactElement {
  const [all, setAll] = useState<TaxWorkflowEvent[]>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  // Opening it again is somebody asking, however the page last read itself.
  const [opened, setOpened] = useState({ showAll, times: 0 });
  if (opened.showAll !== showAll) setOpened({ showAll, times: opened.times + (showAll ? 1 : 0) });
  const byItself = useRefreshMark(all !== undefined, `${attempt}:${opened.times}`);
  const returnId = taxReturn.id;
  const known = taxReturn.events ?? [];
  const newestId = known[known.length - 1]?.id;

  useEffect(() => {
    if (!showAll) return undefined;
    const controller = new AbortController();
    setFailed(false);
    taxPracticeApi.listReturnEvents(returnId, controller.signal, byItself())
      .then((next) => { if (!controller.signal.aborted) setAll(next); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [returnId, showAll, attempt, newestId, byItself]);

  const events = [...(showAll ? all ?? known : known)].reverse();
  const shown = showAll ? events : events.slice(0, LATEST);
  return (
    <ReturnCard part="history" title="History" badge={known.length === 0 && !showAll ? <span className="text-sm text-neutral-600">No changes yet</span> : undefined}>
      {shown.length > 0 && (
        <ol aria-label="History, newest first" className="mt-1 divide-y divide-neutral-200">
          {shown.map((event) => (
            <li key={event.id} className="py-2">
              <span className="block text-sm text-neutral-950 wrap-anywhere">{eventLabel(event)}</span>
              {(event.old_value || event.new_value) && (!event.description || (event.event_type === 'notice_updated' && event.old_value != null)) && (
                <span className="block text-sm text-neutral-700 wrap-anywhere">{event.old_value ?? 'blank'} → {event.new_value ?? 'blank'}</span>
              )}
              <span className="block text-xs text-neutral-600">
                {guamDateTime(event.occurred_at)}{event.actor_name ? ` · ${event.actor_name}` : event.actor_type === 'system' ? ' · Automatic' : ''}
              </span>
            </li>
          ))}
        </ol>
      )}
      {showAll && !all && !failed && <WorkspaceLoader label="Loading history" minHeightClassName="min-h-12" />}
      {failed && (
        <Alert tone="error" className="mt-2 flex flex-col gap-3 @md:flex-row @md:items-center @md:justify-between">
          <span>The history couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      )}
      {showAll && all && <p className="pt-1 text-xs text-neutral-600">Every change to this return, newest first. The history can’t be edited or deleted. All dates and times are Guam time.</p>}
      {!showAll && known.length > LATEST && <Button type="button" variant="ghost" size="sm" className="-ml-3" onClick={onShowAll}>Show all</Button>}
    </ReturnCard>
  );
}
