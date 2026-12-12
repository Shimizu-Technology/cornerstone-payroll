import { useCallback, useEffect, useRef, useState } from 'react';

/** How long a front-desk kiosk keeps a finished intake on screen before clearing it (#991). */
export const KIOSK_RESET_SECONDS = 15;

/**
 * Counts down from 15 seconds while active and not paused, then calls
 * onExpire once. restart() starts the 15 seconds again (after an upload
 * finishes, say). The interval is cleared on pause, when it ends, and on
 * unmount, so a cleared kiosk never keeps a timer running.
 */
export function useKioskCountdown(active: boolean, paused: boolean, onExpire: () => void): { secondsLeft: number; restart: () => void } {
  const [secondsLeft, setSecondsLeft] = useState(KIOSK_RESET_SECONDS);
  const expire = useRef(onExpire);
  useEffect(() => { expire.current = onExpire; }, [onExpire]);

  const [wasActive, setWasActive] = useState(active);
  if (wasActive !== active) {
    setWasActive(active);
    setSecondsLeft(KIOSK_RESET_SECONDS);
  }

  useEffect(() => {
    if (!active || paused) return;
    const timer = globalThis.setInterval(() => setSecondsLeft((value) => Math.max(0, value - 1)), 1000);
    return () => globalThis.clearInterval(timer);
  }, [active, paused]);

  useEffect(() => {
    if (active && !paused && secondsLeft === 0) expire.current();
  }, [active, paused, secondsLeft]);

  const restart = useCallback(() => setSecondsLeft(KIOSK_RESET_SECONDS), []);
  return { secondsLeft, restart };
}
