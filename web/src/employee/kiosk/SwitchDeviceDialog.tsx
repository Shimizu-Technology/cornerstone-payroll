import { useEffect, useRef, type KeyboardEvent, type ReactElement } from 'react';
import { t } from './i18n';
import { Icon } from './icons';

/**
 * Confirmation dialog for disconnecting this browser from its currently paired time clock
 * so a manager can enter a new pairing code without clearing browser storage manually.
 */
export function SwitchDeviceDialog({
  deviceName,
  onCancel,
  onConfirm,
}: {
  deviceName: string;
  onCancel: () => void;
  onConfirm: () => void;
}): ReactElement {
  const dialogRef = useRef<HTMLDivElement>(null);
  const cancelRef = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    const before = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    return () => {
      if (before?.isConnected) before.focus({ preventScroll: true });
    };
  }, []);

  useEffect(() => {
    cancelRef.current?.focus({ preventScroll: true });
  }, []);

  const handleKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.key === 'Escape') {
      event.preventDefault();
      onCancel();
      return;
    }
    if (event.key !== 'Tab' || !dialogRef.current) return;
    const buttons = [...dialogRef.current.querySelectorAll<HTMLButtonElement>('button:not(:disabled)')];
    if (buttons.length === 0) return;
    const index = buttons.indexOf(document.activeElement as HTMLButtonElement);
    event.preventDefault();
    const next = (index + (event.shiftKey ? -1 : 1) + buttons.length) % buttons.length;
    buttons[next].focus();
  };

  return (
    <div className="k-scrim" data-kiosk-switch-dialog="">
      <div
        ref={dialogRef}
        className="k-dialog"
        role="alertdialog"
        aria-modal="true"
        aria-labelledby="k-switch-title"
        aria-describedby="k-switch-body"
        onKeyDown={handleKeyDown}
      >
        <h2 id="k-switch-title" className="k-q-title">{t('idle.switchTitle')}</h2>
        <p id="k-switch-body" className="k-q-body">{t('idle.switchBody', { name: deviceName })}</p>
        <button ref={cancelRef} type="button" className="k-btn k-btn-ink" data-guard="off" onClick={onCancel}>
          {t('idle.switchCancel')}
        </button>
        <button type="button" className="k-btn k-btn-line" data-lock="fwd" data-kiosk-confirm-unpair="" onClick={onConfirm}>
          <Icon name="tablet" /> {t('idle.switchConfirm')}
        </button>
      </div>
    </div>
  );
}
