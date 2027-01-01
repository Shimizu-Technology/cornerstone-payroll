import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Camera, ChevronDown } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { formatBytes, PORTAL_CATEGORY_LABELS, PORTAL_UPLOAD_ACCEPT, portalApiCode, sentNews, type PortalSaid } from '@/lib/tax-portal';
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

/** What every form on the page shares: whose papers, whether a file may be sent now, and what is said about the last one. */
export interface PortalUploads {
  link: TaxPortalLink;
  taxReturn: TaxPortalReturn;
  /** Another file is on its way, so nothing here can be changed or sent. */
  locked: boolean;
  /** Why the last file sent from this form wasn't taken. */
  failure?: string;
  /** Told when the client chooses a file, which ends what was said about the last one. */
  onPick: () => void;
  /** Told when a file starts being sent, and when that has finished either way. */
  onBusyChange: (busy: boolean) => void;
  /** The saved file, with what to tell the client about it. */
  onUploaded: (result: TaxPortalUploadResult, news: PortalSaid) => void;
  onFailed: (problem: UploadProblem) => void;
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
 * The page sends one file at a time and says what became of it, so that much
 * is the page's (PortalUploads). A note belongs to the file it was typed for
 * and goes when that file does.
 */
export function PortalUploadForm({ link, taxReturn, request, requests = [], startLabel, primary = true, locked, failure, onPick, onUploaded, onFailed, onBusyChange, onHoldChange }: PortalUploads & {
  request?: TaxPortalDocumentRequest;
  requests?: TaxPortalDocumentRequest[];
  /** What the one button says: "Send W-2". */
  startLabel: string;
  primary?: boolean;
  /** Told whether there is a chosen file here, which would be lost with the form. Pass the same function each time. */
  onHoldChange?: (holding: boolean) => void;
}): ReactElement {
  const formRef = useRef<HTMLFormElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const [picked, setPicked] = useState<{ file: File; note: string; rounds: Map<number, number> } | null>(null);
  const [what, setWhat] = useState('');
  const [busy, setBusy] = useState(false);
  const [askedAgain, setAskedAgain] = useState(false);
  // What's wrong before anything is sent. What the server said is `failure`.
  const [problem, setProblem] = useState<string>();
  // Choosing a file swaps the buttons, so the next thing to do takes the focus the old button had.
  const [moveFocus, setMoveFocus] = useState(0);

  // Something chosen in "What is it?" may stop being asked for while the page is open.
  const chosenRequest = request ?? requests.find((item) => what === `${REQUEST_VALUE}${item.id}`);
  const choice = what.startsWith(REQUEST_VALUE) && !chosenRequest ? '' : what;
  // The round the file was chosen for; a request that has come up since is taken as it is now.
  const round = chosenRequest && (picked?.rounds.get(chosenRequest.id) ?? chosenRequest.ask_round);
  if (!busy && picked && round !== chosenRequest?.ask_round) {
    setPicked(null);
    setAskedAgain(true);
  }
  const off = busy || locked;

  useEffect(() => {
    const here = document.activeElement === document.body || formRef.current?.contains(document.activeElement);
    if (moveFocus > 0 && here) formRef.current?.querySelector<HTMLElement>('[data-next]')?.focus({ preventScroll: true });
  }, [moveFocus]);

  const holding = picked !== null;
  useEffect(() => {
    onHoldChange?.(holding);
    return () => onHoldChange?.(false);
  }, [holding, onHoldChange]);

  const pick = (file: File | undefined) => {
    setProblem(undefined);
    if (!file) return;
    onPick();
    setAskedAgain(false);
    setMoveFocus((value) => value + 1);
    if (file.size > TAX_PORTAL_UPLOAD_MAX_BYTES) {
      setPicked(null);
      setProblem(`${file.name} is too big (${formatBytes(file.size)}). Files can be up to 50 MB. Take a photo of it, or choose a smaller file.`);
      return;
    }
    if (file.size === 0) {
      setPicked(null);
      setProblem(`${file.name} is empty. Choose another file.`);
      return;
    }
    setPicked({ file, note: '', rounds: new Map((request ? [request] : requests).map((item) => [item.id, item.ask_round])) });
  };

  const choose = () => {
    if (!inputRef.current) return;
    // Emptied first, so choosing the same file again counts as choosing it.
    inputRef.current.value = '';
    inputRef.current.click();
  };

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (off || !picked) return;
    if (!chosenRequest && !choice) return setProblem('Choose what this is first.');
    setBusy(true);
    onBusyChange(true);
    setProblem(undefined);
    try {
      const result = await taxPortalApi.upload(link.id, taxReturn.id, {
        file: picked.file, category: chosenRequest?.category ?? choice, description: picked.note.trim() || undefined,
        ...(chosenRequest ? { request: { id: chosenRequest.id, ask_round: round ?? chosenRequest.ask_round } } : {}),
      });
      setPicked(null);
      setWhat('');
      onUploaded(result, sentNews(result, chosenRequest));
    } catch (error) {
      onFailed(uploadProblem(error));
      // A file the server won't take can't be sent again, so the next thing to do is pick another.
      if (portalApiCode(error) === 'tax_document_file_invalid') {
        setPicked(null);
        setMoveFocus((value) => value + 1);
      }
    } finally {
      setBusy(false);
      onBusyChange(false);
    }
  };

  const wrong = problem ?? failure;
  return (
    <form ref={formRef} noValidate aria-label={startLabel} onSubmit={(event) => { void submit(event); }} className="flex flex-col gap-3">
      <input ref={inputRef} type="file" accept={PORTAL_UPLOAD_ACCEPT} className="sr-only" tabIndex={-1} aria-hidden="true" onChange={(event) => pick(event.target.files?.[0])} />
      {askedAgain && <Alert tone="warning">We asked for this again after you chose a file. Check what we need, then choose the file to send.</Alert>}
      {wrong && !askedAgain && <Alert tone="error" className="[overflow-wrap:anywhere]">{wrong}</Alert>}
      {!picked ? (
        <Button type="button" size="lg" wrap variant={primary ? 'primary' : 'outline'} className="w-full px-4" disabled={locked} data-next onClick={choose}>
          <span className="min-w-0 break-words"><Camera aria-hidden="true" className="mr-2 inline h-5 w-5 align-[-0.25em]" />{startLabel}</span>
        </Button>
      ) : (
        <>
          <p className="text-base text-neutral-800 [overflow-wrap:anywhere]">Ready to send: <span className="font-semibold text-neutral-950">{picked.file.name}</span> ({formatBytes(picked.file.size)})</p>
          {!request && (
            <Select label="What is it?" value={choice} disabled={off} data-next onChange={(event) => { setWhat(event.target.value); setProblem(undefined); }}>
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
              <Input label="Note for our office" value={picked.note} maxLength={500} disabled={off} onChange={(event) => setPicked({ ...picked, note: event.target.value })} />
            </div>
          </details>
          <div className="grid gap-2 sm:grid-cols-2">
            <Button type="submit" size="lg" className="w-full" disabled={locked} loading={busy} loadingLabel="Sending…" data-next={request ? '' : undefined}>Send it</Button>
            <Button type="button" size="lg" variant="outline" wrap className="w-full" disabled={off} onClick={choose}>Choose a different one</Button>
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
