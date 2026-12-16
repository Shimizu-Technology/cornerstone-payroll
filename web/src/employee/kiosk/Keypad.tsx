import { useEffect, useRef, type PointerEvent, type ReactElement } from 'react';
import { t } from './i18n';
import { Icon } from './icons';
import { isKeyBounce } from './state';
import { monotonicNow } from './timers';

const DIGITS = ['1', '2', '3', '4', '5', '6', '7', '8', '9'] as const;

function pressOn(event: PointerEvent<HTMLButtonElement>): void {
  event.currentTarget.classList.add('k-pressed');
}
function pressOff(event: PointerEvent<HTMLButtonElement>): void {
  event.currentTarget.classList.remove('k-pressed');
}

/**
 * The on-screen keypad: 1-2-3 on top, then Erase all, 0, Delete (4.2). The
 * system keyboard never opens. A second press of the same key within 150 ms is
 * a glove bounce and counts once; a hardware keyboard types digits, Backspace
 * deletes, Escape erases and Enter means Continue (10, "Keyboard path").
 */
export function Keypad({
  disabled,
  onDigit,
  onDelete,
  onErase,
  onEnter,
  bounceReset,
}: {
  disabled: boolean;
  /** Changes when another control was tapped (Continue, Change): the next key can't be a bounce. */
  bounceReset?: unknown;
  onDigit: (digit: string) => void;
  onDelete: () => void;
  onErase: () => void;
  onEnter?: () => void;
}): ReactElement {
  const lastKey = useRef<{ key: string; at: number } | null>(null);
  useEffect(() => {
    lastKey.current = null;
  }, [bounceReset]);
  const handlers = useRef({ onDigit, onDelete, onErase, onEnter, disabled });
  handlers.current = { onDigit, onDelete, onErase, onEnter, disabled };

  const press = (key: string, action: () => void) => {
    if (handlers.current.disabled) return;
    const now = monotonicNow();
    if (isKeyBounce(lastKey.current, key, now)) return;
    lastKey.current = { key, at: now };
    action();
  };
  const pressRef = useRef(press);
  pressRef.current = press;

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.metaKey || event.ctrlKey || event.altKey) return;
      const target = event.target as HTMLElement | null;
      const tag = target?.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return;
      const h = handlers.current;
      if (/^\d$/.test(event.key)) {
        event.preventDefault();
        if (event.repeat) return;
        pressRef.current(event.key, () => h.onDigit(event.key));
      } else if (event.key === 'Backspace') {
        event.preventDefault();
        if (event.repeat) return;
        pressRef.current('delete', h.onDelete);
      } else if (event.key === 'Escape') {
        event.preventDefault();
        pressRef.current('erase', h.onErase);
      } else if (event.key === 'Enter') {
        // A focused button activates itself; Enter elsewhere means Continue.
        if (h.disabled || tag === 'BUTTON' || tag === 'SUMMARY' || tag === 'A') return;
        event.preventDefault();
        h.onEnter?.();
      }
    };
    document.addEventListener('keydown', onKeyDown);
    return () => document.removeEventListener('keydown', onKeyDown);
  }, []);

  const key = (digit: string) => (
    <button
      key={digit}
      type="button"
      className="k-key"
      aria-label={digit}
      disabled={disabled}
      data-key={digit}
      onPointerDown={pressOn}
      onPointerUp={pressOff}
      onPointerLeave={pressOff}
      onPointerCancel={pressOff}
      onClick={() => press(digit, () => onDigit(digit))}
    >
      {digit}
    </button>
  );

  return (
    <div className="k-keypad" data-kiosk-keypad="">
      {DIGITS.map(key)}
      <button
        type="button"
        className="k-key k-fn"
        aria-label={t('keypad.clearAria')}
        disabled={disabled}
        data-key="erase"
        onPointerDown={pressOn}
        onPointerUp={pressOff}
        onPointerLeave={pressOff}
        onPointerCancel={pressOff}
        onClick={() => press('erase', onErase)}
      >
        <Icon name="erase" /> {t('keypad.clear')}
      </button>
      {key('0')}
      <button
        type="button"
        className="k-key k-fn"
        aria-label={t('keypad.deleteAria')}
        disabled={disabled}
        data-key="delete"
        onPointerDown={pressOn}
        onPointerUp={pressOff}
        onPointerLeave={pressOff}
        onPointerCancel={pressOff}
        onClick={() => press('delete', onDelete)}
      >
        <Icon name="del" /> {t('keypad.delete')}
      </button>
    </div>
  );
}
