import { useEffect, useRef, type ReactElement } from 'react';
import type { KioskDeviceInfo } from '../kiosk-api';
import { formatFullDate, t } from './i18n';
import { Icon, type IconName } from './icons';
import type { StringKey } from './strings.en';

const ROWS: { icon: IconName; title: StringKey; body: StringKey[] }[] = [
  { icon: 'tablet', title: 'ready.ipadT', body: ['ready.ipadB'] },
  { icon: 'tablet', title: 'ready.androidT', body: ['ready.androidB'] },
  { icon: 'ruler', title: 'ready.placeT', body: ['ready.placeB1', 'ready.placeB2', 'ready.placeB3'] },
  { icon: 'power', title: 'ready.powerT', body: ['ready.powerB'] },
  { icon: 'hand', title: 'ready.glovesT', body: ['ready.glovesB'] },
];

/**
 * Time clock ready (4.18), shown once after pairing works. Site and company come first, so a
 * manager can catch a code made for the wrong site. The body scrolls, so opening every row
 * never hides Start the time clock.
 */
export function SetupReadyScreen({
  device,
  renewBy,
  timeZone,
  focusSeq,
  onStart,
}: {
  device: KioskDeviceInfo;
  /** device.expires_at, from pair. */
  renewBy: string | null;
  timeZone: string;
  focusSeq: number;
  onStart: () => void;
}): ReactElement {
  const headingRef = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    headingRef.current?.focus({ preventScroll: true });
  }, [focusSeq]);

  const expiresMs = renewBy ? Date.parse(renewBy) : Number.NaN;

  return (
    <main className="k-body k-scroll k-mgr" data-kiosk-screen="setupReady">
      <section className="k-mgr-info">
        <h1 ref={headingRef} tabIndex={-1} className="k-mgr-h k-ready-badge">
          <Icon name="check" /> {t('ready.title')}
        </h1>
        <p className="k-ready-site">{device.site_name} · {device.company_name}</p>
        {Number.isFinite(expiresMs)
          ? <p className="k-muted k-ready-expires">{t('ready.expires', { date: formatFullDate(expiresMs, timeZone) })}</p>
          : null}
      </section>
      <section className="k-mgr-act">
        <h2 className="k-section-h">{t('ready.lockTitle')}</h2>
        {ROWS.map((row) => (
          <details key={row.title} data-ready-row={row.title}>
            <summary><Icon name={row.icon} /> {t(row.title)}</summary>
            <div className="k-d-body">
              {row.body.map((key) => <p key={key}>{t(key)}</p>)}
            </div>
          </details>
        ))}
        <button type="button" className="k-btn k-btn-ink k-ready-start" data-lock="fwd" onClick={onStart}>
          {t('ready.start')} <Icon name="right" />
        </button>
      </section>
    </main>
  );
}
