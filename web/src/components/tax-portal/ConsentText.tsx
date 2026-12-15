import type { ReactElement } from 'react';

/**
 * A §7216 consent's text exactly as the firm wrote it (Rev. Proc. 2013-14):
 * every word shown, never cut short or hidden behind a "more" control, at no
 * less than 12-point type, as plain text (never HTML).
 */
export function ConsentText({ text, label }: { text: string; label: string }): ReactElement {
  return (
    <section
      aria-label={label}
      data-testid="consent-text"
      className="whitespace-pre-wrap break-words rounded-2xl border border-neutral-300 bg-white p-4 leading-7 text-neutral-950 [overflow-wrap:anywhere] sm:p-6"
      style={{ fontSize: 'max(1rem, 12pt)' }}
    >
      {text}
    </section>
  );
}
