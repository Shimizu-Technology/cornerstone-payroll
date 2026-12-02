import { useRef, useState } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { W4ScanFields } from './W4ScanFields';
import { signedFormUploadsApi, validateSignedFormFileClientSide } from '@/services/signed-form-uploads';

export function W4RequestScanUpload({ employeeId, requestId, companyId, receivedOn }: {
  employeeId: number;
  requestId: number;
  companyId: number;
  receivedOn: string;
}) {
  const [file, setFile] = useState<File | null>(null);
  const [confirmed, setConfirmed] = useState(false);
  const [busy, setBusy] = useState(false);
  const inFlight = useRef(false);
  const [error, setError] = useState('');
  const [uploaded, setUploaded] = useState(false);

  async function upload() {
    if (inFlight.current) return;

    const invalid = validateSignedFormFileClientSide(file);
    if (invalid || !file || !confirmed) {
      setError(invalid || 'Confirm that the signed form is legible.');
      return;
    }

    inFlight.current = true;
    setBusy(true);
    setError('');
    try {
      await signedFormUploadsApi.uploadW4({ audience: 'client', companyId, employeeId, employeeChangeRequestId: requestId,
        file, legibilityConfirmed: confirmed, receivedOn });
      setUploaded(true);
    } catch (failure) {
      setError(failure instanceof Error ? failure.message : 'The signed form could not be uploaded.');
    } finally {
      inFlight.current = false;
      setBusy(false);
    }
  }

  return uploaded
    ? <Alert tone="success">Signed original attached.</Alert>
    : <div className="space-y-3 rounded-xl border border-neutral-200 p-3">
        <W4ScanFields selected={Boolean(file)} confirmed={confirmed} disabled={busy}
          onFile={(value) => { setFile(value); setConfirmed(false); }} onConfirm={setConfirmed} />
        {error && <Alert tone="error">{error}</Alert>}
        <Button type="button" variant="outline" onClick={() => void upload()} disabled={!file || !confirmed || busy}>
          {busy ? 'Saving…' : 'Attach signed original'}
        </Button>
      </div>;
}
