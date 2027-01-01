import { useEffect, useState, type ReactElement } from 'react';
import { Mail } from 'lucide-react';
import { taxPracticeApi, type TaxClientEmailPreview } from '@/services/tax-practice';
import { CheckboxRow } from './TaxFormParts';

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

/** Before a move to a stage that emails the client: what goes out, and a way to skip this one. */
export function ClientEmailNotice({ state, emailClient, onChange, disabled }: {
  state?: EmailPreviewState; emailClient: boolean; onChange: (value: boolean) => void; disabled: boolean;
}): ReactElement {
  const box = 'mt-3 rounded-xl border px-3.5 py-3 text-sm';
  if (!state || !previewReady(state)) {
    return <p className="mt-3 text-sm text-neutral-600" role="status">Checking whether the client will be emailed…</p>;
  }
  const preview = state.preview;
  if (preview && !preview.will_email) {
    return (
      <p className={`${box} border-neutral-200 bg-neutral-50 text-neutral-700`} data-testid="client-email-notice" role="status">
        <Mail aria-hidden="true" className="mr-1.5 inline h-4 w-4 align-[-3px] text-neutral-500" />
        The client won’t be emailed: {preview.skip_label ?? 'email is off for this client'}.
      </p>
    );
  }
  return (
    <div className={`${box} border-primary-200 bg-primary-50/50 text-neutral-800`} data-testid="client-email-notice">
      <p className="font-medium text-neutral-950" role="status">
        <Mail aria-hidden="true" className="mr-1.5 inline h-4 w-4 align-[-3px] text-primary-700" />
        {!emailClient ? 'The client won’t be emailed about this move.'
          : preview?.subject ? <>The client will be emailed: <span className="break-words">‘{preview.subject}’</span></> : 'This stage emails the client.'}
      </p>
      <CheckboxRow
        label="Email the client"
        hint={`It goes out in ${preview?.hold_minutes ?? 5} minutes. If you move the return again before then, only the latest email goes.`}
        checked={emailClient}
        disabled={disabled}
        onChange={onChange}
      />
    </div>
  );
}
