import { useEffect, useId, useState, type ReactElement } from 'react';
import { FileStack } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { HelpTip } from '@/components/ui/help-tip';
import { saveBlob } from '@/lib/save-blob';
import { ApiError } from '@/services/api';
import { taxPracticeApi } from '@/services/tax-practice';

export const PREPARER_PACKET_TIP =
  'One PDF of this return’s documents in a standard order (ID, W-2s, 1099s, 1098s, 1095s, prior-year return, other) behind a cover page. Drop it into your tax software’s scan import or open it on a second screen.';
export const NO_DOCUMENTS_REASON = 'Upload a document to this return first.';

// Refusals whose message is written for staff: too large (422), a document removed mid-build (409), another
// packet being made (429).
const REFUSAL_STATUSES = new Set([409, 422, 429]);

/**
 * Downloads the return's Preparer packet. Disabled, with the reason shown, when the return has no documents;
 * a refusal (say, too large) is shown under the button.
 */
export function TaxPreparerPacketButton({ returnId, documentCount }: { returnId: number; documentCount?: number | null }): ReactElement {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string>();
  const reasonId = useId();
  const empty = documentCount === 0;
  const message = empty ? NO_DOCUMENTS_REASON : error;

  // A refusal belongs to the return it was shown for.
  useEffect(() => { setError(undefined); }, [returnId]);

  const download = async () => {
    setBusy(true);
    setError(undefined);
    try {
      const { blob, filename } = await taxPracticeApi.downloadPreparerPacket(returnId);
      saveBlob(blob, filename ?? `preparer-packet-return-${returnId}.pdf`);
    } catch (caught: unknown) {
      setError(caught instanceof ApiError && REFUSAL_STATUSES.has(caught.status) && caught.message
        ? caught.message
        : 'The papers couldn’t be put together. Try again, or download them one at a time.');
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="flex flex-col items-stretch gap-1 sm:items-end">
      <div className="flex items-center gap-1">
        <Button
          type="button"
          variant="outline"
          className="w-full sm:w-auto"
          disabled={empty}
          loading={busy}
          loadingLabel="Putting them together…"
          aria-describedby={message ? reasonId : undefined}
          title={empty ? NO_DOCUMENTS_REASON : 'One PDF of this return’s documents for your tax software'}
          onClick={() => { void download(); }}
        >
          <FileStack aria-hidden="true" className="mr-2 h-4 w-4" />Download all papers
        </Button>
        <HelpTip label="downloading all papers" buttonClassName="h-11 w-11 shrink-0 sm:h-6 sm:w-6">{PREPARER_PACKET_TIP}</HelpTip>
      </div>
      {message && (
        <p id={reasonId} role={empty ? undefined : 'alert'} className={`max-w-xs text-xs ${empty ? 'text-neutral-600' : 'text-danger-700'} sm:text-right`}>
          {message}
        </p>
      )}
    </div>
  );
}
