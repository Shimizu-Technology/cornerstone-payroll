import { useLiveElapsedSeconds, type LiveResolution } from '@/lib/live-elapsed';
import { formatElapsedDuration } from '@/services/timekeeping-today';

interface LiveDurationProps {
  /** Seconds the server reported, as of `baseAtMs`. Null shows nothing. */
  seconds: number | null | undefined;
  /** `monotonicNowMs()` when the server answer with `seconds` arrived. */
  baseAtMs: number;
  /** What this duration is (a shift and whether it is the break), so a new one starts afresh. */
  identity: string;
  /** False holds the number still, for example worked time during an unpaid lunch. */
  running?: boolean;
  resolution?: LiveResolution;
  format?: (seconds: number) => string;
  className?: string;
  testId?: string;
}

/**
 * A running duration ("3h 12m") that counts up between polls. Only this text re-renders on each
 * tick, never the list around it. It is not a live region: a screen reader reads the current value
 * when it gets there and is never interrupted by the count.
 */
export function LiveDuration({
  seconds,
  baseAtMs,
  identity,
  running = true,
  resolution = 'minute',
  format = formatElapsedDuration,
  className,
  testId,
}: LiveDurationProps) {
  const live = useLiveElapsedSeconds({ baseSeconds: seconds, baseAtMs, identity, running, resolution });
  if (live === null) return null;
  return (
    <span className={className} data-testid={testId} data-live-duration="">
      {format(live)}
    </span>
  );
}
