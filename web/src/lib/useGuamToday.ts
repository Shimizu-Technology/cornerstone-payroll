import { useEffect, useState } from 'react';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';

/** Milliseconds until the next Guam midnight (Guam has no daylight saving: always UTC+10). */
function untilGuamMidnight(now = Date.now()): number {
  const guam = now + 10 * 60 * 60 * 1000;
  const day = 24 * 60 * 60 * 1000;
  return day - (guam % day) + 250;
}

/**
 * Guam today (YYYY-MM-DD), kept current: it rolls over at Guam midnight and
 * is re-read whenever the tab comes back into view, so a form left open
 * overnight never offers yesterday as "today".
 */
export function useGuamToday(): string {
  const [today, setToday] = useState(guamBusinessDate);
  useEffect(() => {
    let timer: number | undefined;
    const refresh = () => {
      setToday(guamBusinessDate());
      window.clearTimeout(timer);
      timer = window.setTimeout(refresh, untilGuamMidnight());
    };
    // Guam midnight may have passed between the first render and this effect: catch up now, then schedule the next one.
    refresh();
    const onVisible = () => { if (document.visibilityState === 'visible') refresh(); };
    document.addEventListener('visibilitychange', onVisible);
    window.addEventListener('focus', refresh);
    return () => {
      window.clearTimeout(timer);
      document.removeEventListener('visibilitychange', onVisible);
      window.removeEventListener('focus', refresh);
    };
  }, []);
  return today;
}
