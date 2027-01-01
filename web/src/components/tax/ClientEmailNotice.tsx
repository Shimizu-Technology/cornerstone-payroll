import type { ReactElement } from 'react';
import { Mail } from 'lucide-react';
import { CheckboxRow } from './TaxFormParts';
import { previewReady, type EmailPreviewState } from './useClientEmailPreview';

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
        {/* No reason from the server means the stage itself stopped emailing since this page loaded. */}
        The client won’t be emailed: {preview.skip_label ?? 'this stage doesn’t email clients any more'}.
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
