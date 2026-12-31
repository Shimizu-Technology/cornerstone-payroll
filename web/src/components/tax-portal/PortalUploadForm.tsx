import { useEffect, useId, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Camera, FileUp } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { formatBytes, PORTAL_CATEGORY_LABELS, PORTAL_UPLOAD_ACCEPT, portalApiCode, sentMessage } from '@/lib/tax-portal';
import { ApiError } from '@/services/api';
import {
  TAX_PORTAL_UPLOAD_CATEGORIES, TAX_PORTAL_UPLOAD_MAX_BYTES, taxPortalApi, type TaxPortalDocumentRequest, type TaxPortalLink,
  type TaxPortalReturn, type TaxPortalUploadResult,
} from '@/services/tax-portal';

const REQUEST_VALUE = 'request:';

function uploadProblem(error: unknown): string {
  switch (portalApiCode(error)) {
    case 'documents_upload_disabled': return 'This return isn’t taking documents right now. Nothing was uploaded.';
    case 'portal_view_only_link': return 'Your access is view and download only, so you can’t upload. Nothing was uploaded.';
    case 'document_request_not_found': return 'Your tax preparer isn’t asking for this any more. Nothing was uploaded. To send it anyway, use Send a document below.';
    case 'tax_document_file_invalid': return `${error instanceof Error ? error.message : 'That file can’t be used'}. Try a PDF or a photo.`;
    case 'tax_document_file_required': return 'Choose a file to upload.';
    default:
      if (error instanceof ApiError && error.status === 503) return 'Uploads are briefly unavailable. Nothing was uploaded; try again in a few minutes.';
      if (error instanceof ApiError && error.status === 0) return error.message;
      return 'The file couldn’t be uploaded. Nothing was saved; try again.';
  }
}

/**
 * Sends one file. With `request` it's for that one thing and asks nothing
 * else; without, the client says what it is, and anything still asked for
 * (`requests`) is first in that list, so the file is matched to it.
 *
 * A file answers a request as it stood when the file was chosen. If staff ask
 * for it again after that, the file is dropped and the client is told why, so
 * the page never sends an old picture as the answer to the new ask.
 */
export function PortalUploadForm({ link, taxReturn, request, requests = [], onUploaded, onCancel, onBusyChange }: {
  link: TaxPortalLink;
  taxReturn: TaxPortalReturn;
  request?: TaxPortalDocumentRequest;
  requests?: TaxPortalDocumentRequest[];
  onUploaded: (result: TaxPortalUploadResult) => void;
  onCancel?: () => void;
  /** Told when a file starts being sent, and when that has finished either way. */
  onBusyChange?: (busy: boolean) => void;
}): ReactElement {
  const formId = useId();
  const fileRef = useRef<HTMLInputElement>(null);
  const cameraRef = useRef<HTMLInputElement>(null);
  const chooseRef = useRef<HTMLButtonElement>(null);
  const [picked, setPicked] = useState<{ file: File; rounds: Map<number, number> } | null>(null);
  const [what, setWhat] = useState('');
  const [description, setDescription] = useState('');
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<string>();
  const [done, setDone] = useState<string>();
  const inline = Boolean(request);

  // Opened from "Send this": the next step is choosing the file.
  useEffect(() => { if (inline) chooseRef.current?.focus({ preventScroll: true }); }, [inline]);

  // Something chosen in "What is it?" may stop being asked for while the page is open.
  const chosenRequest = request ?? requests.find((item) => what === `${REQUEST_VALUE}${item.id}`);
  const choice = what.startsWith(REQUEST_VALUE) && !chosenRequest ? '' : what;
  // The round the file was chosen for; a request that has come up since is taken as it is now.
  const round = chosenRequest && (picked?.rounds.get(chosenRequest.id) ?? chosenRequest.ask_round);
  const askedAgain = !busy && picked !== null && round !== chosenRequest?.ask_round;
  const file = askedAgain ? null : picked?.file ?? null;

  const pick = (chosen: File | undefined) => {
    setDone(undefined);
    setProblem(undefined);
    if (!chosen) return;
    if (chosen.size > TAX_PORTAL_UPLOAD_MAX_BYTES) {
      setPicked(null);
      setProblem(`${chosen.name} is ${formatBytes(chosen.size)}. Files can be up to 50 MB.`);
      return;
    }
    if (chosen.size === 0) {
      setPicked(null);
      setProblem(`${chosen.name} is empty. Choose another file.`);
      return;
    }
    setPicked({ file: chosen, rounds: new Map((request ? [request] : requests).map((item) => [item.id, item.ask_round])) });
  };

  // Emptied first, so choosing the same file again counts as choosing it.
  const choose = (input: HTMLInputElement | null) => {
    if (!input) return;
    input.value = '';
    input.click();
  };

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (busy || askedAgain) return;
    if (!file) return setProblem('Choose a file or take a photo first.');
    if (!chosenRequest && !choice) return setProblem('Choose what kind of document this is.');
    setBusy(true);
    onBusyChange?.(true);
    setProblem(undefined);
    try {
      const result = await taxPortalApi.upload(link.id, taxReturn.id, {
        file, category: chosenRequest?.category ?? choice, description: description.trim() || undefined,
        ...(chosenRequest ? { request: { id: chosenRequest.id, ask_round: round ?? chosenRequest.ask_round } } : {}),
      });
      setDone(sentMessage(result, chosenRequest?.label).text);
      setPicked(null);
      setWhat('');
      setDescription('');
      if (fileRef.current) fileRef.current.value = '';
      if (cameraRef.current) cameraRef.current.value = '';
      onUploaded(result);
    } catch (error) {
      setProblem(uploadProblem(error));
    } finally {
      setBusy(false);
      onBusyChange?.(false);
    }
  };

  const note = <Input label="Note for your tax preparer (optional)" value={description} maxLength={500} onChange={(event) => setDescription(event.target.value)} />;
  return (
    <form
      noValidate
      aria-labelledby={`${formId}-title`}
      onSubmit={(event) => { void submit(event); }}
      className={inline ? 'space-y-4 border-t border-neutral-200 pt-4' : 'space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5'}
    >
      <div>
        <h3 id={`${formId}-title`} className={inline ? 'break-words text-sm font-bold text-neutral-950 [overflow-wrap:anywhere]' : 'text-base font-bold text-neutral-950'}>
          {request ? `Send “${request.label}”` : 'Send a document'}
        </h3>
        <p className="mt-1 text-sm text-neutral-600">PDFs, photos, Word or Excel files, up to 50 MB each.</p>
      </div>
      <div className="grid gap-3 sm:grid-cols-2">
        <Button ref={chooseRef} type="button" variant="outline" className="w-full" onClick={() => choose(fileRef.current)} disabled={busy}>
          <FileUp aria-hidden="true" className="mr-2 h-4 w-4" />Choose a file
        </Button>
        <Button type="button" variant="outline" className="w-full" onClick={() => choose(cameraRef.current)} disabled={busy}>
          <Camera aria-hidden="true" className="mr-2 h-4 w-4" />Take a photo
        </Button>
        <input ref={fileRef} type="file" accept={PORTAL_UPLOAD_ACCEPT} className="sr-only" tabIndex={-1} aria-label="Choose a file" onChange={(event) => pick(event.target.files?.[0])} />
        <input ref={cameraRef} type="file" accept="image/jpeg,image/png,image/webp" capture="environment" className="sr-only" tabIndex={-1} aria-label="Take a photo" onChange={(event) => pick(event.target.files?.[0])} />
      </div>
      {file && <p className="break-words text-sm text-neutral-800 [overflow-wrap:anywhere]">Ready to send: <span className="font-semibold">{file.name}</span> ({formatBytes(file.size)})</p>}
      {inline ? note : (
        <div className="grid gap-3 sm:grid-cols-2">
          <Select label="What is it?" value={choice} onChange={(event) => setWhat(event.target.value)}>
            <option value="" disabled>Choose one</option>
            {requests.length > 0 && (
              <optgroup label="What we asked for">
                {requests.map((item) => <option key={item.id} value={`${REQUEST_VALUE}${item.id}`}>{item.label}</option>)}
              </optgroup>
            )}
            {requests.length > 0
              ? <optgroup label="Something else">{categoryOptions()}</optgroup>
              : categoryOptions()}
          </Select>
          {note}
        </div>
      )}
      {askedAgain && <Alert tone="warning">Your tax preparer asked for this again after you chose a file. Check what they need, then choose the file to send.</Alert>}
      {problem && !askedAgain && <Alert tone="error">{problem}</Alert>}
      {done && <Alert tone="success">{done}</Alert>}
      <div className="flex flex-col gap-2 sm:flex-row">
        <Button type="submit" className="w-full sm:w-auto" loading={busy} loadingLabel="Sending…">Send document</Button>
        {onCancel && <Button type="button" variant="ghost" className="w-full sm:w-auto" disabled={busy} onClick={onCancel}>Not now</Button>}
      </div>
    </form>
  );
}

function categoryOptions(): ReactElement[] {
  return TAX_PORTAL_UPLOAD_CATEGORIES.map((value) => <option key={value} value={value}>{PORTAL_CATEGORY_LABELS[value]}</option>);
}
