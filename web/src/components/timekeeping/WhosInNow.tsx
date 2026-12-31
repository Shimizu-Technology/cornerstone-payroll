import { useInRouterContext } from 'react-router';
import { WhosWorkingBoard } from '@/components/timekeeping/WhosWorkingBoard';
import { Button, ButtonLink } from '@/components/ui/button';
import { useWhosWorking } from '@/hooks/useWhosWorking';
import { notInYetCount, type WhosWorkingBoardData } from '@/services/timekeeping-today';

interface WhosInNowProps {
  /** Must keep the same identity between renders. Give the component a key per company. */
  load: () => Promise<WhosWorkingBoardData>;
  /** Raise it to refresh along with the rest of the page. */
  refreshToken?: number;
}

const NOT_LOADED = "Who's in now didn't load.";

function StaleNote() {
  return <p role="status" className="mt-1 text-sm text-warning-800">The last refresh didn&apos;t go through. Trying again.</p>;
}

/** The full board at the top of a client manager's time review. */
export function WhosInNowSection({ load, refreshToken }: WhosInNowProps) {
  const { data, failed, unavailable, refresh } = useWhosWorking(load, refreshToken);
  if (unavailable) return null;
  if (data) return <WhosWorkingBoard data={data} title="Who's in now" staleNote={failed && <StaleNote />} />;
  return (
    <div className="flex min-h-40 flex-wrap items-center justify-center gap-3 rounded-2xl border border-neutral-200 bg-white p-4 text-sm text-neutral-600">
      <p role="status">{failed ? NOT_LOADED : "Loading who's in now…"}</p>
      {failed && <Button type="button" variant="outline" onClick={() => void refresh()}>Try again</Button>}
    </div>
  );
}

interface WhosInNowStripProps extends WhosInNowProps {
  /** The page with the full board, when this person can open it. */
  todayPath?: string;
}

/** One compact line above Review shifts: the counts and the names, with the full board one tap away. */
export function WhosInNowStrip({ load, refreshToken, todayPath }: WhosInNowStripProps) {
  const inRouter = useInRouterContext();
  const { data, failed, unavailable, refresh } = useWhosWorking(load, refreshToken);
  if (unavailable || (data?.review_groups_assigned === false && !data.whole_team)) return null;

  const onBreak = data?.working.filter((row) => row.status === 'on_break').length ?? 0;
  const working = (data?.working.length ?? 0) - onBreak;
  const notIn = data ? notInYetCount(data) : 0;

  return (
    <section
      aria-label="Who's in now"
      data-testid="whos-in-now-strip"
      className="flex min-h-[5.5rem] sm:min-h-16 items-center justify-between gap-3 rounded-2xl border border-neutral-200 bg-white px-4 py-2.5"
    >
      <div className="min-w-0 flex-1 space-y-0.5 text-sm">
        {data ? (
          <>
            <p className="font-semibold text-neutral-900">
              {working} working · {onBreak} on break
              {notIn > 0 && <span className="text-warning-800"> · {notIn} late or not in</span>}
            </p>
            <p className="truncate text-neutral-600">
              {data.working.length === 0
                ? 'Nobody is clocked in right now.'
                : data.working.map((row) => (row.status === 'on_break' ? `${row.full_name} (break)` : row.full_name)).join(', ')}
            </p>
            {failed && <StaleNote />}
          </>
        ) : (
          <p role="status" className="text-neutral-600">{failed ? NOT_LOADED : "Loading who's in now…"}</p>
        )}
      </div>
      {!data && failed && <Button type="button" variant="outline" onClick={() => void refresh()}>Try again</Button>}
      {data && todayPath && inRouter && <ButtonLink to={todayPath} variant="outline">See everyone</ButtonLink>}
    </section>
  );
}
