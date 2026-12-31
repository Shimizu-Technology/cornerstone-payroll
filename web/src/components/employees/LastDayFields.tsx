import { useEffect, useRef, type ReactElement } from 'react';
import { Input } from '@/components/ui/input';

const LINK = 'inline-flex min-h-11 items-center text-left text-sm font-semibold text-primary-800 underline';

/**
 * The last day somebody worked, which is also the day their employment ended.
 * Only when the two differ is the second date asked for; null means they don't.
 */
export function LastDayFields({ lastWorkedOn, endedOn, onLastWorkedOn, onEndedOn, min, endedMin, max, lastWorkedError, endedError, lastWorkedRequired = true }: {
  lastWorkedOn: string; endedOn: string | null;
  onLastWorkedOn: (date: string) => void; onEndedOn: (date: string | null) => void;
  min?: string; endedMin?: string; max: string;
  lastWorkedError?: string; endedError?: string; lastWorkedRequired?: boolean;
}): ReactElement {
  const box = useRef<HTMLDivElement>(null);
  const pressed = useRef(false);
  const separate = endedOn !== null;
  // What was pressed is gone, so go to what took its place.
  useEffect(() => {
    if (!pressed.current) return;
    pressed.current = false;
    box.current?.querySelector<HTMLElement>(separate ? 'input[data-ended-on]' : 'button')?.focus();
  }, [separate]);
  const press = (date: string | null): void => { pressed.current = true; onEndedOn(date); };

  return <div ref={box}>
    <Input label="Last day worked" type="date" value={lastWorkedOn} min={min} max={max} error={lastWorkedError} required={lastWorkedRequired} onChange={event => onLastWorkedOn(event.target.value)} />
    {separate ? <div className="mt-4">
      <Input data-ended-on label="Employment ended on" type="date" value={endedOn} min={endedMin} max={max} error={endedError} required
        helperText="Only if it’s after the last day they worked." onChange={event => onEndedOn(event.target.value)} />
      <button type="button" className={LINK} onClick={() => press(null)}>Same as the last day worked</button>
    </div> : <button type="button" className={LINK} onClick={() => press(lastWorkedOn)}>Employment ended on a different date?</button>}
  </div>;
}
