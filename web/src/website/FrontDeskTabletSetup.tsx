import { useId, useState, type FormEvent, type ReactElement } from 'react';
import { CheckCircle2, KeyRound } from 'lucide-react';
import { clearFrontDeskCode, normalizeFrontDeskCode, readFrontDeskCode, saveFrontDeskCode } from './front-desk-code';
import type { SiteColors } from './site-data';

/**
 * Front-desk mode only (#1531): office staff paste the tablet code from Tax
 * Practice settings once, so a busy walk-in day isn't held to the anonymous
 * hourly limit. Folded away by default so clients filling in the form don't
 * notice it. The code is never shown again after it's saved.
 */
export function FrontDeskTabletSetup({ colors }: { colors: SiteColors }): ReactElement {
  const id = useId();
  const [saved, setSaved] = useState(() => readFrontDeskCode() !== null);
  const [value, setValue] = useState('');
  const [problem, setProblem] = useState<string | null>(null);

  const save = (event: FormEvent<HTMLFormElement>): void => {
    event.preventDefault();
    const code = normalizeFrontDeskCode(value);
    if (!code) {
      setProblem('Paste the whole tablet code from Tax Practice settings.');
      return;
    }
    if (!saveFrontDeskCode(code)) {
      setProblem('This browser won’t keep the code. Turn off private browsing and try again.');
      return;
    }
    setValue('');
    setProblem(null);
    setSaved(true);
  };

  const remove = (): void => {
    clearFrontDeskCode();
    setSaved(false);
  };

  return (
    <details className="group mt-6 rounded-xl border border-slate-200 bg-white text-sm text-slate-700">
      <summary className="flex min-h-11 cursor-pointer list-none items-center gap-2 px-4 font-semibold text-slate-700 hover:text-slate-900">
        <KeyRound aria-hidden="true" className="h-4 w-4 shrink-0" />
        Office staff: set up this tablet
      </summary>
      <div className="space-y-3 border-t border-slate-200 px-4 py-4">
        {saved ? (
          <>
            <p className="flex items-start gap-2 text-slate-900" role="status">
              <CheckCircle2 aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-emerald-700" />
              <span>This tablet is set up for front-desk intake. It can send up to 300 forms an hour.</span>
            </p>
            <button type="button" onClick={remove} className="inline-flex min-h-11 items-center rounded-lg border border-slate-300 px-4 font-semibold text-slate-900 hover:bg-slate-50">
              Remove tablet code
            </button>
          </>
        ) : (
          <form onSubmit={save} noValidate className="space-y-3">
            <p>
              Without a code, this tablet shares the public limit of 30 forms an hour. A Tax admin can make a code in Tax Practice settings.
            </p>
            <div>
              <label htmlFor={`${id}-code`} className="block font-semibold text-slate-900">Tablet code</label>
              <input
                id={`${id}-code`}
                value={value}
                onChange={(event) => { setValue(event.target.value); setProblem(null); }}
                autoComplete="off"
                autoCapitalize="off"
                spellCheck={false}
                aria-invalid={problem ? true : undefined}
                aria-describedby={problem ? `${id}-problem` : undefined}
                className="mt-1 block min-h-11 w-full min-w-0 rounded-lg border border-slate-300 px-3 font-mono text-base text-slate-900"
              />
              {problem && <p id={`${id}-problem`} className="mt-1 text-red-700">{problem}</p>}
            </div>
            <button type="submit" className="inline-flex min-h-11 w-full items-center justify-center rounded-lg px-5 font-semibold sm:w-auto" style={{ backgroundColor: colors.primary, color: colors.onPrimary }}>
              Save tablet code
            </button>
          </form>
        )}
      </div>
    </details>
  );
}
