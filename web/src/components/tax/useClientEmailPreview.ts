import { useEffect, useState } from 'react';
import { taxPracticeApi, type TaxClientEmailPreview } from '@/services/tax-practice';

export interface EmailPreviewState { stageId: number; preview?: TaxClientEmailPreview; failed?: boolean }

/** What moving the return into a stage that emails the client would send. Asks nothing without a stage. */
export function useClientEmailPreview(returnId: number, stageId?: number): EmailPreviewState | undefined {
  const [state, setState] = useState<EmailPreviewState>();
  useEffect(() => {
    if (!stageId) return undefined;
    const controller = new AbortController();
    setState({ stageId });
    taxPracticeApi.previewClientEmail(returnId, stageId, controller.signal)
      .then((preview) => {
        if (controller.signal.aborted) return;
        // No usable answer: assume the stage emails, so staff still get the skip box.
        setState(preview && typeof preview === 'object' ? { stageId, preview } : { stageId, failed: true });
      })
      .catch(() => { if (!controller.signal.aborted) setState({ stageId, failed: true }); });
    return () => controller.abort();
  }, [returnId, stageId]);
  return state && state.stageId === stageId ? state : undefined;
}

/** Whether there is an answer yet, and whether it says the client gets an email. */
export const previewReady = (state?: EmailPreviewState) => Boolean(state?.preview || state?.failed);
export const willEmailClient = (state?: EmailPreviewState) => Boolean(state?.preview?.will_email || state?.failed);
