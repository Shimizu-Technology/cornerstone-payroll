import type { ReactElement } from 'react';
import { t } from './i18n';
import { useHeadingFocus } from './view';
import { SLOW_NOTE_MS, type ActionKind } from './state';

/** The whole screen becomes the saving state, readable from a distance (4.11). No exits here. */
export function SavingScreen({
  kind,
  attemptAt,
  now,
  focusSeq,
}: {
  kind: ActionKind;
  attemptAt: number;
  now: number;
  focusSeq: number;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  return (
    <main className="k-body" data-kiosk-screen="saving">
      <div className="k-center">
        <span className="k-spin k-spin-big" aria-hidden="true" />
        <div role="status"><h1 ref={headingRef} tabIndex={-1} className="k-s-title">{t(`saving.t.${kind}`)}</h1></div>
        <p className="k-s-sub">{t('saving.b')}</p>
        <p className="k-s-detail" role="status">{now - attemptAt >= SLOW_NOTE_MS ? t('saving.slow') : ''}</p>
      </div>
    </main>
  );
}
