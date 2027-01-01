import { useEffect, useRef, useState, type ReactElement } from 'react';
import { PenLine } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { guamDayStart, guamToday, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnDetail } from '@/services/tax-practice';
import { useSingleFlight } from './useSingleFlight';

/**
 * Shown right after a signed signature form (Form 8879) is added: a person
 * checks the day and marks the return signed. Uploading alone never does.
 */
export function SignedReturnOffer({ filename, returnId, onSigned, onClose }: {
  filename: string; returnId: number;
  /** With what to say about it. */
  onSigned: (saved: TaxReturnDetail, message: string) => void;
  onClose: () => void;
}): ReactElement {
  const [signedOn, setSignedOn] = useState(guamToday());
  const [problem, setProblem] = useState<string>();
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();
  const box = useRef<HTMLDivElement>(null);
  useEffect(() => {
    box.current?.focus({ preventScroll: true });
      }, [filename]);

  function mark(): void {
    if (!signedOn || signedOn > guamToday()) {
      setProblem('Choose the day they signed, today or earlier.');
      return;
    }
    void run(async () => {
      setProblem(undefined);
      setFailure(undefined);
      try {
        const saved = await taxPracticeApi.updateReturn(returnId, { signature_status: 'signed', signed_at: guamDayStart(signedOn) });
        const reviewNeeded = saved.return_type !== 'notice' && Boolean(saved.review && !saved.review.approved_at && !saved.review.before_rule);
        onSigned(saved, `The return is marked signed on ${formatDate(signedOn)}.${reviewNeeded ? ' A reviewer needs to approve it before filing.' : ''}`);
      } catch (error) {
        setFailure(`${validationMessage(error, 'The signature couldn’t be recorded.')} The return isn’t marked as signed.`);
      }
    });
  }

  return (
    <div ref={box} tabIndex={-1} role="group" aria-label="Signed form added" className="rounded-xl focus:outline-none">
        <Alert tone="info" className="space-y-3">
          <p><strong className="font-semibold">{filename} is added.</strong> Is the client’s signature on it? Mark the return signed too.</p>
          <div className="sm:w-60"><Input label="Day they signed" type="date" max={guamToday()} value={signedOn} error={problem} onChange={(event) => setSignedOn(event.target.value)} /></div>
          {failure && <p role="alert" className="font-semibold text-danger-800">{failure}</p>}
          <div className="flex flex-col gap-2 sm:flex-row">
            <Button type="button" loading={busy} onClick={mark}><PenLine aria-hidden="true" className="mr-2 h-4 w-4" />Mark the return signed{signedOn ? ` on ${formatDate(signedOn)}` : ''}</Button>
            <Button type="button" variant="ghost" disabled={busy} onClick={onClose}>Not now</Button>
          </div>
        </Alert>
    </div>
  );
}
