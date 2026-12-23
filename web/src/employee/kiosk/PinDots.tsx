import { useEffect, useRef, useState, type ReactElement } from 'react';
import { t } from './i18n';

export const SHAKE_MS = 300;
const LONG_CODE_DIGITS = 10;

export type PinDotsMode =
  | { kind: 'pin'; length: number }
  | { kind: 'pinRange'; min: number; max: number }
  | { kind: 'code' };

/**
 * The PIN as masked dots (4.2). Every digit is a filled dot from the moment it's
 * typed: this is a shared screen, so no digit is ever shown or written to the page,
 * and there is no way to show the PIN. The key's own pressed state and the dot count
 * tell the worker a tap counted. The live region says only how many digits are in:
 * the digits are never spoken or exposed (10). A worker number isn't secret, so the
 * code step shows it plainly, shrinking and wrapping past 10 digits.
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
  const [shaking, setShaking] = useState(false);
  const lastShake = useRef(shake);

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
      display = <span className="k-hint">{t('idle.pinRange', { min: mode.min, max: mode.max })}</span>;
    } else {
      display = (
        <>
          {Array.from({ length: slots }, (_, i) => {
            const filled = i < value.length;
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
