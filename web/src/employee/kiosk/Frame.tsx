import type { ReactElement, ReactNode } from 'react';
import { useBrand } from '../contexts';
import { t } from './i18n';
import { Icon } from './icons';
import { useTapGuardHandle } from './tapGuard';

export type FrameVariant = 'company' | 'worker' | 'generic';

function monogram(name: string): string {
  const words = name.trim().split(/\s+/).filter(Boolean);
  if (words.length === 0) return '';
  if (words.length === 1) return words[0].slice(0, 2).toUpperCase();
  return `${words[0][0]}${words[1][0]}`.toUpperCase();
}

/**
 * The header every time clock screen shares (4.1): the company mark, then
 * company · site. Worker screens add This isn't me on the right. An unpaired
 * tablet shows a neutral clock and "Time clock", never a company it doesn't have.
 */
export function Frame({
  variant,
  companyName,
  siteName,
  deviceName,
  onNotMe,
  onManager,
  managerHidden = false,
  children,
}: {
  variant: FrameVariant;
  companyName?: string | null;
  siteName?: string | null;
  deviceName?: string | null;
  onNotMe?: () => void;
  /** The manager's device control, on the PIN screen only: out of the worker's column, in the header. */
  onManager?: () => void;
  /** While a worker is entering a PIN the control steps aside and keeps its space. */
  managerHidden?: boolean;
  children: ReactNode;
}): ReactElement {
  const brand = useBrand();
  // The forward lock's fill and the ready ring are drawn from this (tokens.css, 4.22 §3).
  const { phase } = useTapGuardHandle();
  const company = companyName?.trim() || '';
  const showWorker = variant === 'worker' && typeof onNotMe === 'function';
  const generic = variant === 'generic' || !company;
  // A site named like its company would read "Harbor Finch · Harbor Finch · Tablet": say it once (walkthrough #17).
  const site = siteName?.trim() || '';
  const siteShown = site && site.toLocaleLowerCase() !== company.toLocaleLowerCase() ? site : '';
  const subLabel = [siteShown, deviceName?.trim()].filter(Boolean).join(' · ');
  // The tenant logo only when the employee app found real branding (useBrand, 8.2).
  const logo = !generic && !brand.isFallback && brand.logoUrl ? brand.logoUrl : null;

  return (
    <div className="kiosk" data-kiosk-frame={variant} data-guard-phase={phase}>
      <header className={`k-hdr${showWorker ? ' k-has-btn' : ''}`}>
        {generic ? (
          <>
            <div className="k-mark" aria-hidden="true"><Icon name="clock" /></div>
            <div className="k-hdr-name">{t('hdr.timeClock')}</div>
          </>
        ) : (
          <>
            <div className="k-mark" aria-hidden="true">
              {logo ? <img src={logo} alt="" /> : monogram(company)}
            </div>
            <div className="k-hdr-name">
              <b>{company}</b>
              {subLabel ? <> <span><span className="k-sep">· </span>{subLabel}</span></> : null}
            </div>
          </>
        )}
        {showWorker ? (
          <button
            type="button"
            className="k-btn k-btn-line k-btn-small k-hdr-btn"
            aria-label={t('hdr.notMeAria')}
            onClick={onNotMe}
          >
            <Icon name="x" /> {t('hdr.notMe')}
          </button>
        ) : onManager ? (
          // On the left of the header, clear of where This isn't me was on the worker's screen (4.22).
          <button
            type="button"
            className={`k-btn k-btn-small k-hdr-mgr${managerHidden ? ' k-hdr-mgr-hidden' : ''}`}
            data-kiosk-device-switch=""
            aria-label={t('idle.switchDevice')}
            disabled={managerHidden}
            onClick={onManager}
          >
            <Icon name="tablet" /> <span className="k-hdr-mgr-label">{t('idle.switchMenu')}</span>
          </button>
        ) : null}
      </header>
      {children}
    </div>
  );
}
