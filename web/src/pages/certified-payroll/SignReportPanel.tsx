import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { STEP_UP_INCOMPLETE_MESSAGE } from '@/lib/useStepUpRequest';
import { saveBlob } from '@/lib/save-blob';
import { ApiError } from '@/services/api';
import {
  certifiedPayrollApi,
  readSignResponse,
  sendSignReportRequest,
  sendWetSignatureRequest,
  type CertifiedReportRecord,
  type CertifiedReportSignature,
  type CertifiedSignInput,
  type CertifiedSigningCeremony,
} from '@/services/certified-payroll';

type Method = 'electronic' | 'wet';

const SCAN_TYPES = 'application/pdf,image/png,image/jpeg';
const SCAN_MAX_BYTES = 10 * 1024 * 1024;

function problemMessage(problem: unknown, fallback: string): string {
  if (isReverificationCancelledError(problem)) return STEP_UP_INCOMPLETE_MESSAGE;
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

function signedAtText(value: string): string {
  return new Date(value).toLocaleString('en-US', {
    timeZone: 'Pacific/Guam', month: '2-digit', day: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit',
  });
}

/** Who signed the report, how and when: shown on a signed report. */
export function SignatureSummary({ signature }: { signature: CertifiedReportSignature }): ReactElement {
  return (
    <div className="rounded-lg border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-950 [overflow-wrap:anywhere]">
      <p className="font-medium">
        {signature.signing_method === 'wet' ? 'Signed in ink' : 'Signed electronically'} by {signature.signer_name}, {signature.signer_title}
      </p>
      <p>
        {signedAtText(signature.signed_at)} Guam time · Signature #{signature.id} · Fringe benefits paid in cash and/or to plans (Box 5): {signature.box5_fringe_benefits ? 'Yes' : 'No'}
      </p>
      <p className="font-mono text-xs text-emerald-900">Fingerprint {signature.payload_sha256.slice(0, 12)}</p>
    </div>
  );
}

/**
 * Signing a report ready for signature (CP-1.7). Only the company's
 * certifying official can sign, with a fresh second sign-in step: the API
 * asks for it and Clerk prompts. Two ways: electronically here, or by
 * printing the draft, signing it in ink and uploading the scan.
 */
export function SignReportPanel({ companyId, report, onSigned, onStale }: {
  companyId: number;
  report: CertifiedReportRecord;
  onSigned: (report: CertifiedReportRecord, method: Method) => void;
  /** The report changed or can't take this step; message is the server's reason. */
  onStale: (message: string) => void;
}): ReactElement | null {
  const [ceremony, setCeremony] = useState<CertifiedSigningCeremony | null | undefined>();
  const [loadError, setLoadError] = useState('');
  const [method, setMethod] = useState<Method | null>(null);
  const [draftBusy, setDraftBusy] = useState(false);
  const [draftError, setDraftError] = useState('');
  // Bumped after a refused signing (409): the statement text or designation may have changed, so read the step again.
  const [ceremonyAttempt, setCeremonyAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    // Hide the old statement while its replacement loads.
    setCeremony(undefined);
    certifiedPayrollApi.getSigningCeremony(companyId, report.id, controller.signal)
      .then((result) => { if (!controller.signal.aborted) setCeremony(result.ceremony); })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        setCeremony(null);
        setLoadError(problemMessage(problem, 'The signing step could not be loaded.'));
      });
    return () => controller.abort();
  }, [companyId, report.id, report.version, ceremonyAttempt]);

  async function downloadDraft(): Promise<void> {
    if (draftBusy) return;
    setDraftBusy(true);
    setDraftError('');
    try {
      const { blob, filename } = await certifiedPayrollApi.downloadWetSignaturePdf(companyId, report.id);
      saveBlob(blob, filename || `WH-347_${report.label}_DRAFT_FOR_WET_SIGNATURE.pdf`);
    } catch (problem) {
      setDraftError(problemMessage(problem, 'The draft could not be downloaded.'));
    } finally {
      setDraftBusy(false);
    }
  }

  if (ceremony === undefined) return <p role="status" className="text-sm text-neutral-600">Loading the signing step…</p>;
  if (ceremony === null) return <Alert tone="error">{loadError}</Alert>;

  const official = ceremony.official;
  return (
    <section aria-labelledby={`sign-heading-${report.id}`} className="space-y-3 rounded-lg border border-neutral-200 p-4">
      <h3 id={`sign-heading-${report.id}`} className="font-medium text-neutral-950">Sign the Statement of Compliance</h3>
      {!ceremony.copeland_guard && (
        <Alert tone="warning">Signing is off until the deductions check is installed. Contact support.</Alert>
      )}
      {official ? (
        <p className="text-sm text-neutral-700">
          You are this company's certifying official ({official.title}). Signing asks you to confirm it's you with your second sign-in step.
        </p>
      ) : (
        <p className="text-sm text-neutral-700">
          Only a certifying official can sign. An administrator can name one on the certified payroll projects page.
        </p>
      )}
      {draftError && <Alert tone="error">{draftError}</Alert>}
      {official && ceremony.copeland_guard && (
        <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap">
          <Button className="min-h-11" onClick={() => setMethod('electronic')}>Sign electronically</Button>
          <Button variant="secondary" className="min-h-11" loading={draftBusy} loadingLabel="Preparing PDF…" onClick={() => { void downloadDraft(); }}>
            Download draft to sign in ink
          </Button>
          <Button variant="secondary" className="min-h-11" onClick={() => setMethod('wet')}>Upload ink-signed scan</Button>
        </div>
      )}
      {method && official && (
        <SignDialog
          companyId={companyId} report={report} ceremony={ceremony} officialName={official.name} officialTitle={official.title}
          method={method} onClose={() => setMethod(null)}
          onSigned={(signed) => { setMethod(null); onSigned(signed, method); }}
          onStale={(reason) => { setMethod(null); setCeremonyAttempt((value) => value + 1); onStale(reason); }}
        />
      )}
    </section>
  );
}

function SignDialog({ companyId, report, ceremony, officialName, officialTitle, method, onClose, onSigned, onStale }: {
  companyId: number;
  report: CertifiedReportRecord;
  ceremony: CertifiedSigningCeremony;
  officialName: string;
  officialTitle: string;
  method: Method;
  onClose: () => void;
  onSigned: (report: CertifiedReportRecord) => void;
  onStale: (message: string) => void;
}): ReactElement {
  const [typedName, setTypedName] = useState('');
  const [title, setTitle] = useState(officialTitle);
  const [box5, setBox5] = useState<'' | 'yes' | 'no'>(ceremony.box5_required ? 'yes' : '');
  const [attested, setAttested] = useState(false);
  const [file, setFile] = useState<File | null>(null);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);

  const sendSign = useOptionalStepUpRequest((token: string, body: CertifiedSignInput) =>
    sendSignReportRequest(token, companyId, report.id, body), { notifyMfaRequired: false });
  const sendWet = useOptionalStepUpRequest((token: string, body: CertifiedSignInput, scan: File) =>
    sendWetSignatureRequest(token, companyId, report.id, body, scan), { notifyMfaRequired: false });

  async function submit(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    if (busy) return;
    if (!typedName.trim() || !title.trim()) { setError('Type your full name and title.'); return; }
    if (!box5) { setError('Answer whether fringe benefits were paid in cash and/or to plans (Box 5).'); return; }
    if (!attested) { setError('Check the box to confirm the statement is true.'); return; }
    if (method === 'wet' && !file) { setError('Choose the signed scan to upload.'); return; }
    if (file && file.size > SCAN_MAX_BYTES) { setError('The signed scan must be 10 MB or smaller.'); return; }

    const body: CertifiedSignInput = {
      version: report.version, ceremony_version: ceremony.version, ceremony_digest: ceremony.digest,
      typed_name: typedName.trim(), title: title.trim(), box5: box5 === 'yes', attested,
    };
    setBusy(true);
    setError('');
    try {
      const response = method === 'wet' && file ? await sendWet(body, file) : await sendSign(body);
      const result = await readSignResponse(response);
      onSigned(result.report);
    } catch (problem) {
      if (problem instanceof ApiError && problem.status === 409) { onStale(problemMessage(problem, 'The report changed while you were signing. Review it again before you sign.')); return; }
      setError(problemMessage(problem, 'The report could not be signed.'));
    } finally {
      setBusy(false);
    }
  }

  const boxes = ceremony.default_boxes;
  return (
    <Dialog open onOpenChange={(open) => { if (!open && !busy) onClose(); }}>
      <DialogContent className="w-full sm:max-w-2xl">
        <form className="space-y-4" onSubmit={(event) => { void submit(event); }} noValidate>
          <DialogHeader>
            <DialogTitle>{method === 'wet' ? `Record the ink signature for report ${report.label}` : `Sign report ${report.label}`}</DialogTitle>
            <DialogDescription>
              {method === 'wet'
                ? 'Upload the WH-347 you printed and signed in ink. It is kept exactly as you upload it.'
                : 'Read the statement, then sign. Once signed, the report can no longer be changed.'}
            </DialogDescription>
          </DialogHeader>

          <div className="space-y-3 rounded-lg bg-neutral-50 p-3 text-sm text-neutral-800">
            <p>{ceremony.intro}</p>
            <ol className="list-decimal space-y-2 pl-5">
              {ceremony.boxes.map((text, index) => (
                <li key={text}>
                  {text}
                  {index === 4 && <span className="block text-neutral-600">You answer Box 5 below.</span>}
                  {index !== 4 && boxes[index] === false && <span className="block text-neutral-600">Not marked on this report.</span>}
                </li>
              ))}
            </ol>
            <p className="font-medium">{ceremony.warning}</p>
          </div>

          <fieldset className="space-y-2">
            <legend className="text-sm font-medium text-neutral-950">Were fringe benefits paid in cash and/or to bona fide plans, funds or programs? (Box 5)</legend>
            {ceremony.box5_required && (
              <p className="text-sm text-neutral-600">This payroll pays fringe benefits (cash in lieu or a plan credit), so Box 5 stays marked.</p>
            )}
            <div className="flex flex-wrap gap-4">
              <label className="inline-flex min-h-11 items-center gap-2 text-sm">
                <input type="radio" name="box5" value="yes" checked={box5 === 'yes'} onChange={() => setBox5('yes')} /> Yes
              </label>
              <label className="inline-flex min-h-11 items-center gap-2 text-sm">
                <input type="radio" name="box5" value="no" checked={box5 === 'no'} disabled={ceremony.box5_required} onChange={() => setBox5('no')} /> No
              </label>
            </div>
          </fieldset>

          <div className="grid gap-3 sm:grid-cols-2">
            <Input label="Type your full name" value={typedName} maxLength={ceremony.max_name_length} autoComplete="off"
              helperText={`As it appears on your account: ${officialName}`} onChange={(event) => setTypedName(event.target.value)} />
            <Input label="Your title" value={title} maxLength={ceremony.max_name_length} autoComplete="off"
              onChange={(event) => setTitle(event.target.value)} />
          </div>

          {method === 'wet' && (
            <div className="space-y-1.5">
              <label htmlFor={`scan-${report.id}`} className="text-sm font-medium text-neutral-950">Signed scan (PDF, PNG or JPEG, up to 10 MB)</label>
              <input id={`scan-${report.id}`} type="file" accept={SCAN_TYPES} className="block w-full text-sm"
                onChange={(event) => setFile(event.target.files?.[0] ?? null)} />
            </div>
          )}

          <label className="flex items-start gap-2 text-sm text-neutral-800">
            <input type="checkbox" className="mt-1" checked={attested} onChange={(event) => setAttested(event.target.checked)} />
            <span>{method === 'wet' ? 'I signed the uploaded form myself, and the statement on it is true.' : ceremony.notice}</span>
          </label>

          {error && <Alert tone="error">{error}</Alert>}
          <DialogFooter>
            <Button type="button" variant="secondary" className="min-h-11" disabled={busy} onClick={onClose}>Cancel</Button>
            <Button type="submit" className="min-h-11" loading={busy} loadingLabel="Signing…">
              {method === 'wet' ? 'Record ink signature' : 'Sign'}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
