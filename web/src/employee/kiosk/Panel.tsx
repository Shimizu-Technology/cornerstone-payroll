import type { ReactElement, ReactNode } from 'react';
import { Icon, type IconName } from './icons';

export type PanelTone = 'err' | 'brk' | 'info' | 'ok' | 'neutral';

const DEFAULT_ICON: Record<PanelTone, IconName> = {
  err: 'alert',
  brk: 'pause',
  info: 'info',
  ok: 'check',
  // Exit says nothing happened: an information icon, never a check (4.14).
  neutral: 'info',
};

/** A message panel: icon, bold title, optional body. Status is never told by color alone. */
export function Panel({
  tone,
  title,
  body,
  role = 'alert',
  ariaLive,
  icon,
  size,
}: {
  tone: PanelTone;
  title: ReactNode;
  body?: ReactNode;
  role?: 'alert' | 'status';
  ariaLive?: 'off' | 'polite' | 'assertive';
  icon?: IconName;
  size?: 'big' | 'small';
}): ReactElement {
  const sizeClass = size === 'big' ? ' k-p-big' : size === 'small' ? ' k-p-small' : '';
  return (
    <div className={`k-panel k-p-${tone}${sizeClass}`} role={role} aria-live={ariaLive} data-tone={tone}>
      <Icon name={icon ?? DEFAULT_ICON[tone]} />
      <div>
        <b>{title}</b>
        {body ? <p>{body}</p> : null}
      </div>
    </div>
  );
}
