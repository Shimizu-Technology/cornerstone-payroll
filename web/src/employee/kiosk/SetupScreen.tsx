import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type ChangeEvent,
  type KeyboardEvent,
  type ReactElement,
  type ReactNode,
} from 'react';
import { t } from './i18n';
import { Icon } from './icons';
import { BAD_CHAR_MS, normalizePairingInput, PAIRING_CODE_LENGTH } from './pairing';
import { Panel } from './Panel';
import type { SetupError } from './state';
import type { StringKey } from './strings.en';

const ERROR_KEYS: Record<SetupError, { title: StringKey; body: StringKey }> = {
  codeExpired: { title: 'setup.codeExpired.t', body: 'setup.codeExpired.b' },
  codeInvalid: { title: 'setup.codeInvalid.t', body: 'setup.codeInvalid.b' },
  siteClosed: { title: 'stop.siteClosed.reason', body: 'stop.siteClosed.mgr' },
  switchedOff: { title: 'stop.switchedOff.reason', body: 'stop.switchedOff.mgr' },
  offline: { title: 'setup.offline.t', body: 'setup.offline.b' },
};

/** Bolds the Payroll names in a setup step, as the spec writes them. */
function withBold(text: string, phrase: string): ReactNode {
  const at = text.indexOf(phrase);
  if (at < 0) return text;
  return <>{text.slice(0, at)}<b>{phrase}</b>{text.slice(at + phrase.length)}</>;
}

/**
 * Set up this time clock (4.17): the Payroll steps, then the pairing code in 10 boxes over one
 * real input. Feedback after a tap never moves Connect (UI-07): the bad-character line always
 * holds the space of its longest message, the busy label keeps the button's fixed height, and
 * the error banner grows into free space above (or, when the body scrolls, the scroll position
 * is corrected so Connect stays where the finger left it).
 */
export function SetupScreen({
  fromStop,
  busy,
  error,
  focusSeq,
  onConnect,
  onEdit,
  onBack,
}: {
  /** Opened from a stop screen's For managers: no workers line, and a Back button (4.16). */
  fromStop: boolean;
  busy: boolean;
  error: SetupError | null;
  focusSeq: number;
  onConnect: (code: string) => void;
  onEdit: () => void;
  onBack?: () => void;
}): ReactElement {
  const [code, setCode] = useState('');
  const [bad, setBad] = useState<{ char: string } | null>(null);
  const [keyboardPad, setKeyboardPad] = useState(0);
  const mainRef = useRef<HTMLElement>(null);
  const headingRef = useRef<HTMLHeadingElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const connectRef = useRef<HTMLButtonElement>(null);
  const connectTopRef = useRef<number | null>(null);

  useEffect(() => {
    headingRef.current?.focus({ preventScroll: true });
  }, [focusSeq]);

  // A new object per bad character, so each one restarts the 8 s.
  useEffect(() => {
    if (!bad) return undefined;
    const id = window.setTimeout(() => setBad(null), BAD_CHAR_MS);
    return () => window.clearTimeout(id);
  }, [bad]);

  // An expired code is no use: the manager makes a new one. A code that didn't work stays, so
  // they can check each character as the banner asks.
  useEffect(() => {
    if (error === 'codeExpired') setCode('');
  }, [error]);

  const rememberConnect = useCallback(() => {
    connectTopRef.current = connectRef.current?.getBoundingClientRect().top ?? null;
  }, []);

  // Keep Connect where it was when the banner comes or goes (UI-07). Without a scroll there's
  // nothing to correct: on one column the steps sit on an auto margin and absorb the change.
  useLayoutEffect(() => {
    const body = mainRef.current;
    const button = connectRef.current;
    const before = connectTopRef.current;
    if (body && button && before !== null) {
      const moved = button.getBoundingClientRect().top - before;
      if (moved !== 0) body.scrollTop += moved;
    }
    rememberConnect();
  }, [error, rememberConnect]);

  // The system keyboard must never hide Connect: add bottom scroll room matching
  // the visual-viewport inset (so even a non-overflowing 1024×672 iPad can scroll)
  // and scroll Connect into view when focused or when the keyboard opens (CU3-N11).
  const showConnect = useCallback(() => {
    const viewport = window.visualViewport;
    if (viewport) {
      const inset = Math.max(0, Math.round(window.innerHeight - viewport.height - viewport.offsetTop));
      setKeyboardPad(inset);
    }
    if (document.activeElement !== inputRef.current) {
      rememberConnect();
      return;
    }
    connectRef.current?.scrollIntoView?.({ block: 'nearest' });
    rememberConnect();
  }, [rememberConnect]);
  useEffect(() => {
    const viewport = window.visualViewport;
    // iOS pans the visual viewport (scroll) as well as shrinking it (resize) when the keyboard opens.
    viewport?.addEventListener('resize', showConnect);
    viewport?.addEventListener('scroll', showConnect);
    // A rotation moves Connect without a scroll; keep the remembered spot current.
    window.addEventListener('resize', rememberConnect);
    return () => {
      viewport?.removeEventListener('resize', showConnect);
      viewport?.removeEventListener('scroll', showConnect);
      window.removeEventListener('resize', rememberConnect);
    };
  }, [showConnect, rememberConnect]);

  // The page itself never scrolls (tokens.css), but iOS can leave it panned once the keyboard
  // closes: put it back, and drop the keyboard's scroll room.
  const settleAfterKeyboard = useCallback(() => {
    setKeyboardPad(0);
    window.scrollTo(0, 0);
  }, []);

  const complete = code.length === PAIRING_CODE_LENGTH;
  const showBad = bad !== null && !complete;

  function handleChange(event: ChangeEvent<HTMLInputElement>) {
    const next = normalizePairingInput(event.target.value);
    setCode(next.code);
    if (next.code.length === PAIRING_CODE_LENGTH) setBad(null);
    else if (next.bad) setBad({ char: next.bad });
    if (error && next.code !== code) {
      rememberConnect();
      onEdit();
    }
  }

  function submit() {
    if (busy || !complete) return;
    rememberConnect();
    onConnect(code);
  }

  function handleKeyDown(event: KeyboardEvent<HTMLInputElement>) {
    if (event.key !== 'Enter') return;
    event.preventDefault();
    submit();
  }

  const banner = error ? ERROR_KEYS[error] : null;
  const cells: ReactElement[] = [];
  for (let i = 0; i < PAIRING_CODE_LENGTH; i += 1) {
    if (i === 5) cells.push(<span key="dash" className="k-dash" aria-hidden="true" />);
    cells.push(
      <span key={i} className={`k-cell${i === code.length ? ' k-next' : ''}`} aria-hidden="true" data-cell={i}>
        {code[i] ?? ''}
      </span>,
    );
  }

  return (
    <main
      ref={mainRef}
      className="k-body k-scroll k-mgr k-mgr-end"
      style={keyboardPad > 0 ? { paddingBottom: `calc(var(--k-pad) + ${keyboardPad}px)` } : undefined}
      data-kiosk-screen="setup"
      onScroll={rememberConnect}
    >
      <section className="k-mgr-info">
        {banner ? (
          <div className="k-setup-banner" data-setup-error={error}>
            <Panel tone="err" title={t(banner.title)} body={t(banner.body)} />
          </div>
        ) : null}
        <h1 ref={headingRef} tabIndex={-1} className="k-mgr-h">{t('setup.title')}</h1>
        <ol className="k-steps">
          <li><span className="k-step-text">{withBold(t('setup.step1'), 'Time-clock kiosks')}</span></li>
          <li><span className="k-step-text">{withBold(t('setup.step2'), 'Create pairing code')}</span></li>
          <li><span className="k-step-text">{t('setup.step3')}</span></li>
        </ol>
        {fromStop ? null : <p className="k-muted k-setup-workers">{t('setup.workers')}</p>}
      </section>
      <section className="k-mgr-act">
        <label className="k-field-label" htmlFor="k-pair-input">{t('setup.codeLabel')}</label>
        <p className="k-hint" id="k-pair-help">{t('setup.codeHelp')}</p>
        <div className="k-codebox" data-kiosk-codebox="">
          {cells}
          <input
            ref={inputRef}
            id="k-pair-input"
            type="text"
            inputMode="text"
            autoCapitalize="characters"
            autoComplete="off"
            autoCorrect="off"
            spellCheck={false}
            aria-label={t('setup.codeAria')}
            aria-describedby="k-pair-help k-pair-bad"
            value={code}
            readOnly={busy}
            onChange={handleChange}
            onKeyDown={handleKeyDown}
            onFocus={showConnect}
            onBlur={settleAfterKeyboard}
          />
        </div>
        {/* The hidden copy holds the space of the full message, so it appearing never moves Connect. */}
        <div className="k-badchar">
          <span className="k-badchar-size" aria-hidden="true">{t('setup.badChar', { char: 'O' })}</span>
          <p id="k-pair-bad" className="k-badchar-msg" role="status" data-kiosk-badchar="">
            {showBad ? t('setup.badChar', { char: bad.char }) : ''}
          </p>
        </div>
        <button
          ref={connectRef}
          type="button"
          className="k-btn k-btn-ink k-connect"
          data-lock="fwd"
          disabled={busy || !complete}
          onClick={submit}
        >
          {busy ? <><span className="k-spin" aria-hidden="true" /> {t('setup.connecting')}</> : t('setup.connect')}
        </button>
        {onBack ? (
          <button type="button" className="k-btn k-btn-line k-btn-small k-setup-back" disabled={busy} onClick={onBack}>
            <Icon name="left" /> {t('common.back')}
          </button>
        ) : null}
      </section>
    </main>
  );
}
