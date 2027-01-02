import { useRef, useState, type FormEvent, type ReactElement } from 'react';
import { FileCheck2, FileUp } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { formatFileSize, guamDayStart, guamToday, signatureComplete, TAX_DOCUMENT_MAX_BYTES } from '@/lib/tax-practice';
import { cn } from '@/lib/utils';
import { taxPracticeApi, type TaxDocument, type TaxReturnDetail, type TaxWorkflowStage } from '@/services/tax-practice';
import { TaxDialog } from './TaxFormParts';
import { findUploaded, SIGNED_FORM_LABEL, uploadProblem } from './taxUploads';
import { noAnswer, useJoinedMove, wasRefused, type JoinedRefusal } from './useJoinedMove';
import { useSingleFlight } from './useSingleFlight';

interface Props {
  taxReturn: TaxReturnDetail;
  /** Where a signed return goes, when there is a stage ahead for it. */
  stage?: TaxWorkflowStage;
  /** The form is on the return already: only the day is left. */
  document?: TaxDocument;
  /** The form went up. */
  onUploaded: (document: TaxDocument) => void;
  onSaved: (saved: TaxReturnDetail, message: string) => void;
  onLatest: (latest: TaxReturnDetail) => void;
  /** The stages read earlier are out of date. */
  onStagesOld?: () => void;
  onSendForReview?: () => void;
  onClose: () => void;
}

/**
 * The client's signed form, all in one: the file, the day they signed, and the
 * move to where it gets filed. The file goes up first, on its own, and is
 * checked for viruses like any other before anyone can open it. Then the
 * signature and the move are one save.
 */
export function SignedFormDialog({ taxReturn, stage: wanted, document: already, onUploaded, onSaved, onLatest, onStagesOld, onSendForReview, onClose }: Props): ReactElement {
  const [file, setFile] = useState<File>();
  const [uploaded, setUploaded] = useState(already);
  const [signedOn, setSignedOn] = useState(guamToday());
  const [problems, setProblems] = useState<{ file?: string; day?: string }>({});
  const [failure, setFailure] = useState<JoinedRefusal>();
  const [dragging, setDragging] = useState(false);
  const [busy, run] = useSingleFlight();
  const { stage, unreviewed, email, save } = useJoinedMove({ taxReturn, stage: wanted, busy, onLatest, onStagesOld });
  // An upload that was never answered may still have arrived: from then on every try looks for its own file first,
  // the same one chosen again too.
  const unsure = useRef(false);

  function choose(next?: File): void {
    if (!next || busy) return;
    setFailure(undefined);
    const wrong = next.size === 0 ? `${next.name} is empty. Choose the file again.`
      : next.size > TAX_DOCUMENT_MAX_BYTES ? `${next.name} is ${formatFileSize(next.size)}. Files can be up to 50 MB.` : undefined;
    setFile(wrong ? undefined : next);
    setProblems((current) => ({ ...current, file: wrong }));
  }

  async function upload(chosen: File): Promise<TaxDocument | undefined> {
    try {
      const document = (unsure.current ? await findUploaded(taxReturn.id, chosen) : undefined)
        ?? await taxPracticeApi.uploadDocument(taxReturn.id, chosen, { category: 'other', description: SIGNED_FORM_LABEL, client_visible: false });
      setUploaded(document);
      onUploaded(document);
      return document;
    } catch (error) {
      if (noAnswer(error)) unsure.current = true;
      setFailure({ text: noAnswer(error) ? 'We couldn’t tell whether the form was uploaded. Try again: if it’s already here, it won’t go up again.' : uploadProblem(error) });
      return undefined;
    }
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    const found = {
      file: uploaded || file ? undefined : 'Choose the signed form.',
      day: !signedOn || signedOn > guamToday() ? 'Choose the day they signed, today or earlier.' : undefined,
    };
    setProblems(found);
    if (found.file || found.day) return;
    void run(async () => {
      setFailure(undefined);
      const document = uploaded ?? (file && await upload(file));
      if (!document) return;
      const result = await save({ signature_status: 'signed', signed_at: guamDayStart(signedOn) });
      if (wasRefused(result)) setFailure(result);
      else onSaved(result.saved, [`Signed form saved, signed ${formatDate(signedOn)}.`, ...result.notes, ...(unreviewed ? ['A reviewer needs to approve it before it can be filed.'] : [])].join(' '));
    });
  }

  const why = unreviewed ? `Nobody has reviewed this return yet. The form will be saved, but the return can’t move to ${wanted?.name} until it’s approved.`
    : !stage && taxReturn.stage ? `The return stays in ${taxReturn.stage.name}.` : undefined;
  const inputId = `tax-signed-form-${taxReturn.id}`;
  const chosen = uploaded?.filename ?? file?.name;
  return (
    <TaxDialog
      open
      busy={busy}
      onOpenChange={(open) => { if (!open) onClose(); }}
      title="Add the signed form"
      description="The form with the client’s signature, such as Form 8879."
      footer={<>
        <Button type="button" variant="ghost" disabled={busy} onClick={onClose}>{uploaded ? 'Not now' : 'Cancel'}</Button>
        <Button type="submit" wrap form="tax-signed-form" loading={busy} disabled={!email.ready}>{stage ? `Save and move to ${stage.name}` : 'Save the form'}</Button>
      </>}
    >
      <form id="tax-signed-form" noValidate onSubmit={submit} className="space-y-4">
        {failure && (
          <Alert tone="error" className="space-y-3">
            <p>{uploaded && (failure.refused ? 'The form is saved in Papers, but the return isn’t marked signed. ' : 'The form is saved in Papers. ')}{failure.text}</p>
            {failure.reason === 'review' && onSendForReview && <Button type="button" variant="outline" onClick={onSendForReview}>Send for review</Button>}
          </Alert>
        )}
        {signatureComplete(taxReturn.signature_status) && <Alert tone="info">{taxReturn.signature_status === 'signed' ? 'This return is already marked signed.' : 'This return is marked as not needing a signature.'}</Alert>}
        <div
          onDragOver={(event) => { event.preventDefault(); if (!uploaded) setDragging(true); }}
          onDragLeave={(event) => { if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setDragging(false); }}
          onDrop={(event) => { event.preventDefault(); setDragging(false); if (!uploaded) choose(event.dataTransfer.files?.[0]); }}
          className={cn('flex flex-col gap-3 rounded-xl border px-4 py-3 sm:flex-row sm:items-center sm:justify-between',
            dragging ? 'border-primary-400 bg-primary-50/70' : 'border-neutral-300 bg-neutral-50/60')}
        >
          <div className="min-w-0">
            <p className="text-sm font-semibold text-neutral-950 wrap-anywhere">
              {uploaded && <FileCheck2 aria-hidden="true" className="mr-1.5 inline h-4 w-4 align-[-3px] text-success-700" />}{chosen ?? 'The signed form'}
            </p>
            <p className="text-sm text-neutral-600">{uploaded ? 'Saved in Papers' : file ? formatFileSize(file.size) : 'A PDF or a photo, up to 50 MB. It’s checked for viruses before anyone can open it.'}</p>
          </div>
          {!uploaded && <>
            <input id={inputId} type="file" className="sr-only" disabled={busy} aria-describedby={problems.file ? `${inputId}-problem` : undefined}
              onChange={(event) => { choose(event.target.files?.[0]); event.target.value = ''; }} />
            <label
              htmlFor={inputId}
              className="inline-flex min-h-11 shrink-0 cursor-pointer items-center justify-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:bg-primary-50/60 sm:min-h-10 sm:pointer-coarse:min-h-11 [input:focus-visible+&]:ring-2 [input:focus-visible+&]:ring-primary-300 [input:focus-visible+&]:ring-offset-2"
            >
              <FileUp aria-hidden="true" className="mr-2 h-4 w-4" />{file ? 'Choose another file' : 'Choose the file'}
            </label>
          </>}
        </div>
        {problems.file && <p id={`${inputId}-problem`} role="alert" className="text-sm font-medium text-danger-700">{problems.file}</p>}
        <div className="sm:w-60">
          <Input label="Day they signed" type="date" max={guamToday()} value={signedOn} error={problems.day} disabled={busy} onChange={(event) => setSignedOn(event.target.value)} />
        </div>
        {why && <p className="text-sm text-neutral-800">{why}</p>}
        {email.notice}
      </form>
    </TaxDialog>
  );
}
