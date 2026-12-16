import { useEffect, useLayoutEffect, useRef, useState, type ReactElement } from 'react';
import { t } from './i18n';

export const REVEAL_MS = 400;
export const SHAKE_MS = 300;
const LONG_CODE_DIGITS = 10;

export type PinDotsMode =
  | { kind: 'pin'; length: number }
  | { kind: 'pinRange'; min: number; max: number }
  | { kind: 'code' };

/**
 * The PIN as masked dots (4.2). The newest digit shows for 400 ms, then turns
 * into a dot. The live region says only how many digits are in: the digits are
 * never spoken or exposed (10). A worker number isn't secret, so the code step
 * shows it plainly, shrinking and wrapping past 10 digits.
 */
export function PinDots({
  mode,
  value,
  ready,
  shake,
}: {
  mode: PinDotsMode;
  value: string;
  ready: boolean;
  /** A counter: each change shakes the dots once (none under reduced motion). */
  shake: number;
}): ReactElement {
  const [revealIndex, setRevealIndex] = useState<number | null>(null);
  const previousLength = useRef(value.length);
  const [shaking, setShaking] = useState(false);
  const lastShake = useRef(shake);

  useLayoutEffect(() => {
    const grew = value.length > previousLength.current;
    previousLength.current = value.length;
    if (mode.kind === 'code' || !grew) {
      setRevealIndex(null);
      return undefined;
    }
    setRevealIndex(value.length - 1);
    const id = window.setTimeout(() => setRevealIndex(null), REVEAL_MS);
    return () => window.clearTimeout(id);
  }, [value, mode.kind]);

  useEffect(() => {
    if (shake === lastShake.current) return undefined;
    lastShake.current = shake;
    setShaking(true);
    const id = window.setTimeout(() => setShaking(false), SHAKE_MS);
    return () => window.clearTimeout(id);
  }, [shake]);

  let live: string;
  let display: ReactElement;
  if (mode.kind === 'code') {
    live = t('live.code', { n: value.length });
    display = (
      <div className={`k-codeval${value.length > LONG_CODE_DIGITS ? ' k-long' : ''}`} data-kiosk-code="">
        {value}
      </div>
    );
  } else {
    const of = mode.kind === 'pin' ? String(mode.length) : `${mode.min} to ${mode.max}`;
    live = ready ? t('live.ready', { n: value.length, of }) : t('live.digits', { n: value.length, of });
    const slots = mode.kind === 'pin' ? mode.length : value.length;
    if (mode.kind === 'pinRange' && value.length === 0) {
      display = <span className="k-hint">{t('idle.pinRange')}</span>;
    } else {
      display = (
        <>
          {Array.from({ length: slots }, (_, i) => {
            const filled = i < value.length;
            if (filled && i === revealIndex) {
              return <span key={i} className="k-dot k-reveal" data-dot="reveal">{value[i]}</span>;
            }
            return <span key={i} className={`k-dot${filled ? ' k-on' : ''}`} data-dot={filled ? 'on' : 'off'} />;
          })}
        </>
      );
    }
  }

  return (
    <>
      <div className={`k-dots${shaking ? ' k-shake' : ''}`} aria-hidden="true" data-kiosk-dots="">
        {display}
      </div>
      <p className="k-sr" role="status" aria-live="polite" data-kiosk-live="">{live}</p>
    </>
  );
}
