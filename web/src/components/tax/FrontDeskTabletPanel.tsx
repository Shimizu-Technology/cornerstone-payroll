import { useState, type ReactElement } from 'react';
import { Copy, Tablet } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { transmittalProblem } from '@/components/tax/transmittals/transmittalCopy';
import { formatGuamDate } from '@/lib/utils';
import { taxWorkApi, type FrontDeskCode } from '@/services/tax-practice-work';

/**
 * Front-desk tablet (#1531). The public intake form allows 30 forms an hour
 * from one connection; a tablet with this code gets 300. The code is shown
 * once, right after it's made, and the server keeps no copy.
 */
export function FrontDeskTabletPanel(): ReactElement {
  const [code, setCode] = useState<FrontDeskCode>();
  const [problem, setProblem] = useState<string>();
  const [copied, setCopied] = useState<'copied' | 'failed' | null>(null);
  const [pending, run] = useSingleFlight();

  const create = (): void => {
    void run(async () => {
      setProblem(undefined);
      setCopied(null);
      try {
        setCode(await taxWorkApi.createFrontDeskCode());
      } catch (error: unknown) {
        setProblem(transmittalProblem(error, 'The tablet code couldn’t be made. Try again.'));
      }
    });
  };

  const copy = async (): Promise<void> => {
    if (!code) return;
    try {
      await navigator.clipboard.writeText(code.code);
      setCopied('copied');
    } catch {
      setCopied('failed');
    }
  };

  return (
    <section aria-labelledby="tax-front-desk-title" className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
      <div>
        <h2 id="tax-front-desk-title" className="flex items-center gap-2 text-base font-bold text-neutral-950"><Tablet aria-hidden="true" className="h-4 w-4" />Front-desk tablet</h2>
        <p className="mt-1 max-w-2xl text-sm leading-6 text-neutral-600">
          Using a tablet for walk-in intake? Give it a code so a busy day isn’t held to the public limit of 30 forms an hour. With a code, the tablet can send up to 300.
        </p>
      </div>
      <ol className="list-decimal space-y-1 pl-5 text-sm leading-6 text-neutral-800">
        <li>Make a code here.</li>
        <li>On the tablet, open your intake page in front-desk mode (add <span className="font-mono">?mode=kiosk</span> to the address).</li>
        <li>Tap <span className="font-semibold">Office staff: set up this tablet</span> at the bottom and paste the code.</li>
      </ol>
      <div aria-live="polite">{problem && <Alert tone="error">{problem}</Alert>}</div>
      {code ? (
        <div className="space-y-3 text-sm leading-6 text-neutral-800">
          <p>Copy it now. It won’t be shown again, and it works until {formatGuamDate(code.expires_at)}.</p>
          <label htmlFor="tax-front-desk-code" className={FIELD_LABEL}>Tablet code</label>
          <input
            id="tax-front-desk-code"
            readOnly
            value={code.code}
            onFocus={(event) => event.currentTarget.select()}
            className="min-h-11 w-full min-w-0 rounded-xl border border-neutral-300 bg-neutral-50 px-3 font-mono text-sm"
          />
          <div className="flex flex-col gap-2 sm:flex-row">
            <Button type="button" variant="outline" onClick={() => { void copy(); }}>
              <Copy aria-hidden="true" className="mr-2 h-4 w-4" />Copy code
            </Button>
            <Button type="button" variant="outline" onClick={create} disabled={pending}>Make another code</Button>
          </div>
          {copied === 'copied' && <p role="status" className="text-success-800">Copied.</p>}
          {copied === 'failed' && <p role="status" className="text-neutral-700">Couldn’t copy. Select the code and copy it yourself.</p>}
        </div>
      ) : (
        <Button type="button" onClick={create} disabled={pending}>{pending ? 'Making a code…' : 'Make a tablet code'}</Button>
      )}
    </section>
  );
}
