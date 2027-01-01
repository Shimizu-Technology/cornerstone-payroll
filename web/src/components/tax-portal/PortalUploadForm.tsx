import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Camera, ChevronDown } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { formatBytes, PORTAL_CATEGORY_LABELS, PORTAL_UPLOAD_ACCEPT, portalApiCode, sentNews, type SentNews } from '@/lib/tax-portal';
import { ApiError } from '@/services/api';
import {
  TAX_PORTAL_UPLOAD_CATEGORIES, TAX_PORTAL_UPLOAD_MAX_BYTES, taxPortalApi, type TaxPortalDocumentRequest, type TaxPortalLink,
  type TaxPortalReturn, type TaxPortalUploadResult,
} from '@/services/tax-portal';

const REQUEST_VALUE = 'request:';

/** Why a file wasn't sent, and what to do next, which only helps while the paper is still needed. */
export interface UploadProblem { what: string; next?: string }

function uploadProblem(error: unknown): UploadProblem {
  switch (portalApiCode(error)) {
    case 'documents_upload_disabled': return { what: 'You can’t send papers here right now, so nothing was sent.', next: 'Bring it to our office instead.' };
    case 'portal_view_only_link': return { what: 'Only the taxpayer can send papers, so nothing was sent.' };
    case 'document_request_not_found': return { what: 'Nothing was sent.', next: 'We don’t need this any more. To send it anyway, use “Send another paper” below.' };
    case 'tax_document_file_invalid': return { what: `${error instanceof Error ? error.message.replace(/\.$/, '') : 'That file can’t be used'}. Nothing was sent.`, next: 'Choose a PDF or take a photo.' };
    case 'tax_document_file_required': return { what: 'Choose a file to send.' };
    default:
      if (error instanceof ApiError && error.status === 503) return { what: 'We can’t take files for a moment, so nothing was sent.', next: 'Try again in a few minutes.' };
      if (error instanceof ApiError && error.status === 0) return { what: error.message };
      return { what: 'The file couldn’t be sent.', next: 'Try again.' };
  }
}

/**
 * Sends one file. One button opens the phone's camera or files; then the
 * client sees which file it is and sends it, or picks a different one, because
 * they can't take a file back. With `request` it's for that one paper and asks
 * nothing else; without, the client says what it is, and anything still asked
 * for (`requests`) is first in that list, so the file is matched to it.
 *
 * A file answers a request as it stood when the file was chosen. If staff ask
 * for it again after that, the file is dropped and the client is told why, so
 * the page never sends an old picture as the answer to the new ask.
 *
 * A file that is chosen, on its way or refused is lost with the form, so
 * whoever shows the form keeps it on the page for as long as onHoldChange says.
 */
export function PortalUploadForm({ link, taxReturn, request, requests = [], startLabel, primary = true, locked = false, onPick, onUploaded, onFailed, onBusyChange, onHoldChange }: {
  link: TaxPortalLink;
  taxReturn: TaxPortalReturn;
  request?: TaxPortalDocumentRequest;
  requests?: TaxPortalDocumentRequest[];
  /** What the one button says: "Send W-2". */
  startLabel: string;
  primary?: boolean;
  /** Another file is on its way. */
  locked?: boolean;
  /** Told when the client chooses a file, which ends what was said about the last one. */
  onPick: () => void;
  /** The saved file, with what to tell the client about it. */
  onUploaded: (result: TaxPortalUploadResult, news: SentNews) => void;
  /** Told why a file wasn't sent, which the form says too while it is on the page. */
  onFailed?: (problem: UploadProblem) => void;
  /** Told when a file starts being sent, and when that has finished either way. */
  onBusyChange?: (busy: boolean) => void;
  /** Told whether the form holds a file, or what became of one. */
  onHoldChange?: (holding: boolean) => void;
}): ReactElement {
  const formRef = useRef<HTMLFormElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const [picked, setPicked] = useState<{ file: File; rounds: Map<number, number> } | null>(null);
  const [what, setWhat] = useState('');
  const [description, setDescription] = useState('');
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<string>();
  // Choosing a file swaps the buttons, so the next thing to do takes the focus the old button had.
  const [moveFocus, setMoveFocus] = useState(0);

  // Something chosen in "What is it?" may stop being asked for while the page is open.
  const chosenRequest = request ?? requests.find((item) => what === `${REQUEST_VALUE}${item.id}`);
  const choice = what.startsWith(REQUEST_VALUE) && !chosenRequest ? '' : what;
  // The round the file was chosen for; a request that has come up since is taken as it is now.
  const round = chosenRequest && (picked?.rounds.get(chosenRequest.id) ?? chosenRequest.ask_round);
  const askedAgain = !busy && picked !== null && round !== chosenRequest?.ask_round;
  const file = askedAgain ? null : picked?.file ?? null;

  useEffect(() => {
    if (moveFocus > 0) formRef.current?.querySelector<HTMLElement>('[data-next]')?.focus({ preventScroll: true });
  }, [moveFocus]);

  const holding = busy || picked !== null || problem !== undefined;
  useEffect(() => { onHoldChange?.(holding); }, [holding, onHoldChange]);

  const pick = (chosen: File | undefined) => {
    setProblem(undefined);
    if (!chosen) return;
    onPick();
    setMoveFocus((value) => value + 1);
    if (chosen.size > TAX_PORTAL_UPLOAD_MAX_BYTES) {
      setPicked(null);
      setProblem(`${chosen.name} is too big (${formatBytes(chosen.size)}). Files can be up to 50 MB. Take a photo of it, or choose a smaller file.`);
      return;
    }
    if (chosen.size === 0) {
      setPicked(null);
      setProblem(`${chosen.name} is empty. Choose another file.`);
      return;
    }
    setPicked({ file: chosen, rounds: new Map((request ? [request] : requests).map((item) => [item.id, item.ask_round])) });
  };

  const choose = () => {
    if (!inputRef.current) return;
    // Emptied first, so choosing the same file again counts as choosing it.
    inputRef.current.value = '';
    inputRef.current.click();
  };

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (busy || !file) return;
    if (!chosenRequest && !choice) return setProblem('Choose what this is first.');
    setBusy(true);
    onBusyChange?.(true);
    setProblem(undefined);
    try {
      const result = await taxPortalApi.upload(link.id, taxReturn.id, {
        file, category: chosenRequest?.category ?? choice, description: description.trim() || undefined,
        ...(chosenRequest ? { request: { id: chosenRequest.id, ask_round: round ?? chosenRequest.ask_round } } : {}),
      });
      setPicked(null);
      setWhat('');
      setDescription('');
      onUploaded(result, sentNews(result, chosenRequest));
    } catch (error) {
      const why = uploadProblem(error);
      setProblem([why.what, why.next].filter(Boolean).join(' '));
      onFailed?.(why);
      // A file the server won't take can't be sent again, so the next thing to do is pick another.
      if (portalApiCode(error) === 'tax_document_file_invalid') {
        setPicked(null);
        setMoveFocus((value) => value + 1);
      }
    } finally {
      setBusy(false);
      onBusyChange?.(false);
    }
  };

  return (
    <form ref={formRef} noValidate aria-label={startLabel} onSubmit={(event) => { void submit(event); }} className="flex flex-col gap-3">
      <input ref={inputRef} type="file" accept={PORTAL_UPLOAD_ACCEPT} className="sr-only" tabIndex={-1} aria-hidden="true" onChange={(event) => pick(event.target.files?.[0])} />
      {askedAgain && <Alert tone="warning">We asked for this again after you chose a file. Check what we need, then choose the file to send.</Alert>}
      {problem && !askedAgain && <Alert tone="error" className="[overflow-wrap:anywhere]">{problem}</Alert>}
      {!file ? (
        <Button type="button" size="lg" wrap variant={primary ? 'primary' : 'outline'} className="w-full px-4" disabled={locked} data-next onClick={choose}>
          <span className="min-w-0 break-words"><Camera aria-hidden="true" className="mr-2 inline h-5 w-5 align-[-0.25em]" />{startLabel}</span>
        </Button>
      ) : (
        <>
          <p className="text-base text-neutral-800 [overflow-wrap:anywhere]">Ready to send: <span className="font-semibold text-neutral-950">{file.name}</span> ({formatBytes(file.size)})</p>
          {!request && (
            <Select label="What is it?" value={choice} disabled={busy} data-next onChange={(event) => { setWhat(event.target.value); setProblem(undefined); }}>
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
          )}
          <details className="group">
            <summary className="inline-flex min-h-11 cursor-pointer list-none items-center gap-1.5 rounded-xl pr-3 text-base font-semibold text-neutral-700 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 [&::-webkit-details-marker]:hidden">
              <ChevronDown aria-hidden="true" className="h-5 w-5 shrink-0 -rotate-90 transition-transform group-open:rotate-0 motion-reduce:transition-none" />
              Add a note
            </summary>
            <div className="pt-1">
              <Input label="Note for our office" value={description} maxLength={500} disabled={busy} onChange={(event) => setDescription(event.target.value)} />
            </div>
          </details>
          <div className="grid gap-2 sm:grid-cols-2">
            <Button type="submit" size="lg" className="w-full" disabled={locked} loading={busy} loadingLabel="Sending…" data-next={request ? '' : undefined}>Send it</Button>
            <Button type="button" size="lg" variant="outline" wrap className="w-full" disabled={busy} onClick={choose}>Choose a different one</Button>
          </div>
        </>
      )}
      <p role="status" className={busy ? 'text-sm text-neutral-700' : 'sr-only'}>{busy ? 'Sending your file. Keep this page open until it’s done.' : ''}</p>
    </form>
  );
}

function categoryOptions(): ReactElement[] {
  return TAX_PORTAL_UPLOAD_CATEGORIES.map((value) => <option key={value} value={value}>{PORTAL_CATEGORY_LABELS[value]}</option>);
}
