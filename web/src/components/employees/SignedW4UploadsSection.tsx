import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { CheckCircle2, Download, FileUp, Info, RefreshCw, ShieldCheck } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { formatDate, formatGuamDateTime } from '@/lib/utils';
import { useScanDownload } from '@/lib/useStepUpDownload';
import { ApiError } from '@/services/api';
import {
  formatFileSize,
  SIGNED_FORM_ACCEPT,
  signedFormUploadsApi,
  validateSignedFormFileClientSide,
  type SignedFormUpload,
  type SignedFormUploadListMeta,
} from '@/services/signed-form-uploads';
import type { W4SummaryAudience, W4SummaryElection } from '@/services/w4-summary';

// W-4s entered without a paper scan kept the source they were entered with. The source says how the
// W-4 was entered, not when: client changes are still saved this way after paper entry exists.
const NO_SCAN_ENTRY_LABELS = new Map<string, string>([
  ['staff', 'staff edit'],
  ['client_direct', 'client change'],
  ['client_approved', 'client change'],
  ['employee_creation', 'new hire'],
]);
const PAPER_ELIGIBLE_W4_SOURCES = new Set(['paper', ...NO_SCAN_ENTRY_LABELS.keys()]);

function enteredWithoutScanLabel(source: string | null | undefined): string {
  const how = source ? NO_SCAN_ENTRY_LABELS.get(source) : undefined;
  return how ? `Entered without a paper scan (${how})` : 'Entered without a paper scan';
}

interface SignedW4UploadsSectionProps {
  companyId: number;
  employeeId: number;
  audience: W4SummaryAudience;
  guamToday: string;
  elections: W4SummaryElection[];
}

export function SignedW4UploadsSection({
  companyId,
  employeeId,
  audience,
  guamToday,
  elections,
}: SignedW4UploadsSectionProps): ReactElement {
  const paperElections = useMemo(
    () => elections.filter((election) => PAPER_ELIGIBLE_W4_SOURCES.has(election.source)),
    [elections],
  );

  const { download: downloadScan, reasonPrompt: scanReasonPrompt } = useScanDownload(
    audience === 'client' ? 'client' : 'staff',
    companyId,
  );
  const [uploads, setUploads] = useState<SignedFormUpload[]>([]);
  const [meta, setMeta] = useState<SignedFormUploadListMeta | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);

  const [selectedElectionId, setSelectedElectionId] = useState<string>(() =>
    paperElections[0] ? String(paperElections[0].id) : '',
  );
  const [replacesUpload, setReplacesUpload] = useState<SignedFormUpload | null>(null);
  const [selectedFile, setSelectedFile] = useState<File | null>(null);
  // Blank when the election has no recorded receipt date: staff enter the real one, never today's.
  const [receivedOn, setReceivedOn] = useState<string>(() => paperElections[0]?.received_on ?? '');
  const [notes, setNotes] = useState('');
  const [legibilityConfirmed, setLegibilityConfirmed] = useState(false);

  const [uploading, setUploading] = useState(false);
  const [uploadError, setUploadError] = useState<string | null>(null);
  const [uploadSuccess, setUploadSuccess] = useState<string | null>(null);

  const [downloadingId, setDownloadingId] = useState<number | null>(null);
  const [downloadError, setDownloadError] = useState<string | null>(null);

  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const selectedElection = paperElections.find((election) => String(election.id) === selectedElectionId);
  const selectedElectionNoScanLabel =
    selectedElection && NO_SCAN_ENTRY_LABELS.has(selectedElection.source)
      ? enteredWithoutScanLabel(selectedElection.source)
      : null;
  const receiptDateNeeded = !replacesUpload && Boolean(selectedElection) && !selectedElection?.received_on;

  useEffect(() => {
    if (paperElections.length === 0) {
      setSelectedElectionId('');
      return;
    }
    const stillValid = paperElections.some((election) => String(election.id) === selectedElectionId);
    if (!stillValid) {
      const first = paperElections[0];
      setSelectedElectionId(String(first.id));
      setReceivedOn(first.received_on ?? '');
    }
  }, [paperElections, selectedElectionId]);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setLoadError(null);
    void signedFormUploadsApi
      .list({
        employeeId,
        audience,
        companyId,
        formKind: 'w4',
        signal: controller.signal,
      })
      .then((response) => {
        if (!controller.signal.aborted) {
          setUploads(response.data);
          setMeta(response.meta);
          setLoading(false);
        }
      })
      .catch((caught: unknown) => {
        if (!controller.signal.aborted) {
          setLoadError(
            caught instanceof Error
              ? caught.message
              : 'Uploaded signed paper W-4 copies could not be loaded.',
          );
          setLoading(false);
        }
      });
    return () => controller.abort();
  }, [audience, companyId, employeeId, attempt]);

  const handleElectionChange = (nextElectionId: string) => {
    setSelectedElectionId(nextElectionId);
    setReplacesUpload(null);
    const chosen = paperElections.find((election) => String(election.id) === nextElectionId);
    setReceivedOn(chosen?.received_on ?? '');
  };

  const handleStartReplacement = (upload: SignedFormUpload) => {
    setReplacesUpload(upload);
    if (upload.employee_w4_election_id) {
      setSelectedElectionId(String(upload.employee_w4_election_id));
    }
    setReceivedOn(upload.received_on);
    setUploadError(null);
    setUploadSuccess(null);
    fileInputRef.current?.focus();
  };

  const handleFileChange = (file: File | null) => {
    setSelectedFile(file);
    setUploadError(null);
    setUploadSuccess(null);
    if (file) {
      const clientError = validateSignedFormFileClientSide(file);
      if (clientError) {
        setUploadError(clientError);
      }
    }
  };

  const handleSubmit = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    setUploadError(null);
    setUploadSuccess(null);

    const fileError = validateSignedFormFileClientSide(selectedFile);
    if (fileError || !selectedFile) {
      setUploadError(fileError || 'Choose a PDF, PNG, JPEG, or WebP file to upload.');
      return;
    }

    const electionId = Number(selectedElectionId);
    if (!Number.isFinite(electionId) || electionId <= 0) {
      setUploadError('Select the W-4 election this signed scan supports.');
      return;
    }

    if (!receivedOn) {
      setUploadError('Enter the date the signed paper W-4 was received.');
      return;
    }

    if (!legibilityConfirmed) {
      setUploadError('Confirm that this copy is complete and legible before uploading.');
      return;
    }

    setUploading(true);
    try {
      const response = await signedFormUploadsApi.uploadW4({
        employeeId,
        audience,
        companyId,
        file: selectedFile,
        receivedOn,
        legibilityConfirmed: true,
        employeeW4ElectionId: electionId,
        replacesUploadId: replacesUpload?.id ?? null,
        formYear: paperElections.find((election) => election.id === electionId)?.w4_form_version ?? null,
        notes,
      });

      const created = response.data;
      setUploads((current) => [
        created,
        ...current.map((item) =>
          created.replaces_upload_id && item.id === created.replaces_upload_id
            ? { ...item, replaced_by_upload_id: created.id }
            : item,
        ),
      ]);
      setSelectedFile(null);
      setReplacesUpload(null);
      setNotes('');
      setLegibilityConfirmed(false);
      if (fileInputRef.current) {
        fileInputRef.current.value = '';
      }
      setUploadSuccess(
        `Uploaded ${created.original_filename}. Keep the signed paper original on file.`,
      );
    } catch (caught: unknown) {
      if (caught instanceof ApiError) {
        setUploadError(caught.message);
      } else {
        setUploadError(caught instanceof Error ? caught.message : 'Signed W-4 upload failed.');
      }
    } finally {
      setUploading(false);
    }
  };

  const handleDownload = useCallback(
    async (upload: SignedFormUpload) => {
      setDownloadingId(upload.id);
      setDownloadError(null);
      try {
        const result = await downloadScan(employeeId, upload.id);
        if (!result) return;
        const url = URL.createObjectURL(result.blob);
        const anchor = window.document.createElement('a');
        anchor.href = url;
        anchor.download = result.filename || upload.original_filename;
        window.document.body.appendChild(anchor);
        anchor.click();
        anchor.remove();
        URL.revokeObjectURL(url);
      } catch (caught: unknown) {
        setDownloadError(
          caught instanceof Error ? caught.message : 'Could not download this signed W-4 copy.',
        );
      } finally {
        setDownloadingId(null);
      }
    },
    [downloadScan, employeeId],
  );

  const canUpload = meta?.can_upload === true;
  const canDownload = meta?.can_download === true;

  return (
    <section
      aria-label="Uploaded signed paper W-4 copies"
      className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4"
    >
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div className="min-w-0">
          <h4 className="flex items-center gap-2 text-sm font-semibold text-neutral-950">
            <FileUp className="h-4 w-4 shrink-0 text-primary-700" aria-hidden="true" />
            Uploaded signed paper W-4 copies
          </h4>
          <p className="mt-1 text-xs leading-5 text-neutral-600">
            Supplemental reference copies stored in private, append-only storage.{' '}
            <strong className="font-semibold text-neutral-800">
              The employer must keep the original signed paper Form W-4
            </strong>{' '}
            for at least 4 years after the tax is due or paid. Uploaded copies cannot be edited or deleted.
          </p>
        </div>
        <Badge variant="outline" className="shrink-0">
          Supplemental copy
        </Badge>
      </div>

      {loading && (
        <p role="status" className="text-sm text-neutral-600">
          Loading uploaded signed W-4 copies…
        </p>
      )}

      {!loading && loadError && (
        <div className="space-y-2">
          <Alert tone="error" role="alert">
            {loadError}
          </Alert>
          <Button
            type="button"
            variant="outline"
            size="sm"
            className="min-h-11 sm:min-h-9"
            onClick={() => setAttempt((count) => count + 1)}
          >
            <RefreshCw className="mr-1.5 h-4 w-4" aria-hidden="true" />
            Retry loading uploads
          </Button>
        </div>
      )}

      {!loading && !loadError && (
        <>
          {downloadError && (
            <Alert tone="error" role="alert">
              {downloadError}
            </Alert>
          )}
          {scanReasonPrompt}

          {uploads.length > 0 ? (
            <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
              {uploads.map((upload) => (
                <li
                  key={upload.id}
                  className="flex flex-col gap-3 px-3.5 py-3 sm:flex-row sm:items-start sm:justify-between"
                >
                  <div className="min-w-0 space-y-1">
                    <div className="flex flex-wrap items-center gap-2">
                      <p className="text-sm font-semibold text-neutral-950 [overflow-wrap:anywhere]">
                        {upload.original_filename}
                      </p>
                      {upload.replaced_by_upload_id ? (
                        <Badge variant="outline">Superseded by newer scan</Badge>
                      ) : (
                        <Badge variant="success">Current scan</Badge>
                      )}
                      {upload.replaces_upload_id && (
                        <Badge variant="outline">Clearer replacement</Badge>
                      )}
                      {upload.linked_to_legacy_source && (
                        <Badge variant="outline">{enteredWithoutScanLabel(upload.election_source)}</Badge>
                      )}
                    </div>
                    <p className="text-xs text-neutral-600 [overflow-wrap:anywhere]">
                      Received {formatDate(upload.received_on)}
                      {upload.form_year ? ` · Form ${upload.form_year}` : ''}
                      {upload.election_effective_on
                        ? ` · Linked election effective ${formatDate(upload.election_effective_on)}`
                        : ''}
                    </p>
                    <p className="text-xs text-neutral-500 [overflow-wrap:anywhere]">
                      {formatFileSize(upload.byte_size)} · Uploaded {formatGuamDateTime(upload.created_at)}
                      {upload.uploaded_by_name ? ` by ${upload.uploaded_by_name}` : ''}
                    </p>
                    <p className="flex items-center gap-1.5 text-xs text-emerald-800">
                      <CheckCircle2 className="h-3.5 w-3.5 shrink-0" aria-hidden="true" />
                      Completeness &amp; legibility confirmed {formatGuamDateTime(upload.legibility_confirmed_at)}
                    </p>
                    {upload.notes && (
                      <p className="text-xs text-neutral-700 [overflow-wrap:anywhere]">Note: {upload.notes}</p>
                    )}
                    {!canDownload && (
                      <p className="flex items-center gap-1.5 text-xs text-neutral-500">
                        <Info className="h-3.5 w-3.5 shrink-0" aria-hidden="true" />
                        View-only access shows upload metadata only.
                      </p>
                    )}
                  </div>

                  <div className="flex flex-col gap-2 sm:shrink-0 sm:flex-row sm:items-center">
                    {upload.can_download && (
                      <Button
                        type="button"
                        variant="outline"
                        size="sm"
                        className="min-h-11 w-full sm:min-h-9 sm:w-auto"
                        disabled={downloadingId !== null}
                        aria-label={`Download ${upload.original_filename}`}
                        onClick={() => void handleDownload(upload)}
                      >
                        <Download className="mr-1.5 h-4 w-4" aria-hidden="true" />
                        {downloadingId === upload.id ? 'Downloading…' : 'Download'}
                      </Button>
                    )}
                    {canUpload && !upload.replaced_by_upload_id && (
                      <Button
                        type="button"
                        variant="outline"
                        size="sm"
                        className="min-h-11 w-full sm:min-h-9 sm:w-auto"
                        disabled={uploading}
                        onClick={() => handleStartReplacement(upload)}
                      >
                        Upload clearer scan
                      </Button>
                    )}
                  </div>
                </li>
              ))}
            </ul>
          ) : (
            <p className="rounded-xl border border-dashed border-neutral-300 bg-neutral-50 px-3.5 py-3 text-sm text-neutral-600">
              No signed paper W-4 scan has been uploaded yet.
            </p>
          )}

          {canUpload && paperElections.length === 0 && (
            <p className="rounded-xl border border-amber-200 bg-amber-50 px-3.5 py-3 text-xs leading-5 text-amber-950">
              Record a paper Form W-4 election for this employee first, then attach the signed scan here as a supplemental copy.
            </p>
          )}

          {canUpload && paperElections.length > 0 && (
            <form
              onSubmit={(event) => void handleSubmit(event)}
              aria-label="Upload signed paper W-4 copy"
              aria-busy={uploading}
              className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50/70 p-3.5"
            >
              <div className="flex flex-wrap items-center justify-between gap-2">
                <p className="text-sm font-semibold text-neutral-950">
                  {replacesUpload
                    ? `Upload clearer scan replacing ${replacesUpload.original_filename}`
                    : 'Upload signed paper W-4 copy'}
                </p>
                {replacesUpload && (
                  <Button
                    type="button"
                    variant="outline"
                    size="sm"
                    className="min-h-11 sm:min-h-8"
                    disabled={uploading}
                    onClick={() => setReplacesUpload(null)}
                  >
                    Cancel replacement
                  </Button>
                )}
              </div>

              {replacesUpload && (
                <p className="text-xs text-neutral-600">
                  The earlier scan stays retained in append-only history and will be marked superseded.
                </p>
              )}

              <fieldset disabled={uploading} className="space-y-3">
                <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                  <Select
                    label="Linked W-4 election"
                    value={selectedElectionId}
                    disabled={Boolean(replacesUpload)}
                    onChange={(event) => handleElectionChange(event.target.value)}
                    options={paperElections.map((election) => ({
                      value: String(election.id),
                      label: `Effective ${formatDate(election.effective_on)} · ${election.source_label}${
                        NO_SCAN_ENTRY_LABELS.has(election.source) ? ` · ${enteredWithoutScanLabel(election.source)}` : ''
                      } (Form ${election.w4_form_version})`,
                    }))}
                  />
                  <Input
                    type="date"
                    label="Date signed form received"
                    value={receivedOn}
                    max={guamToday}
                    required
                    helperText={
                      receiptDateNeeded
                        ? 'No receipt date is recorded for this W-4. Enter the date it was actually received.'
                        : undefined
                    }
                    onChange={(event) => setReceivedOn(event.target.value)}
                  />
                </div>

                {selectedElectionNoScanLabel && (
                  <p className="flex items-start gap-1.5 text-xs leading-5 text-neutral-600">
                    <Info className="mt-0.5 h-3.5 w-3.5 shrink-0" aria-hidden="true" />
                    {selectedElectionNoScanLabel}. The scan is attached to it as it stands; the election itself
                    does not change.
                  </p>
                )}

                <div className="space-y-1.5">
                  <label
                    htmlFor={`signed-w4-file-${employeeId}`}
                    className="block text-sm font-medium text-neutral-900"
                  >
                    Signed W-4 scan or PDF
                  </label>
                  <input
                    ref={fileInputRef}
                    id={`signed-w4-file-${employeeId}`}
                    name="file"
                    type="file"
                    accept={SIGNED_FORM_ACCEPT}
                    onChange={(event) => handleFileChange(event.target.files?.[0] ?? null)}
                    className="block min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-sm text-neutral-900 file:mr-3 file:rounded-md file:border-0 file:bg-primary-50 file:px-3 file:py-1.5 file:text-xs file:font-semibold file:text-primary-800 hover:file:bg-primary-100"
                  />
                  <p className="text-xs text-neutral-600">
                    PDF, PNG, JPEG, or WebP only · 10 MB maximum.
                    {selectedFile ? ` Selected: ${selectedFile.name} (${formatFileSize(selectedFile.size)}).` : ''}
                  </p>
                </div>

                <Input
                  type="text"
                  label="Notes (optional)"
                  value={notes}
                  maxLength={500}
                  placeholder="e.g., Front and back scanned in HR binder"
                  helperText="Do not include Social Security numbers or document numbers."
                  onChange={(event) => setNotes(event.target.value)}
                />

                <label className="flex min-h-11 cursor-pointer items-start gap-3 rounded-lg border border-neutral-200 bg-white px-3 py-2.5 text-sm text-neutral-900">
                  <input
                    type="checkbox"
                    checked={legibilityConfirmed}
                    onChange={(event) => {
                      setLegibilityConfirmed(event.target.checked);
                      if (event.target.checked) setUploadError(null);
                    }}
                    className="mt-1 h-4 w-4 shrink-0 rounded border-neutral-400 text-primary-700 focus:ring-primary-600"
                  />
                  <span className="leading-5">
                    I confirm this copy is complete and legible — all pages, entries, and signatures are visible.
                  </span>
                </label>

                {uploading && (
                  <p role="status" className="flex items-center gap-2 text-sm font-medium text-primary-800">
                    <ShieldCheck className="h-4 w-4 shrink-0 animate-pulse" aria-hidden="true" />
                    Validating and uploading signed copy…
                  </p>
                )}

                {uploadError && (
                  <Alert tone="error" role="alert">
                    {uploadError}
                  </Alert>
                )}

                {uploadSuccess && (
                  <Alert tone="success" role="status">
                    {uploadSuccess}
                  </Alert>
                )}

                <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
                  <p className="text-xs text-neutral-600">
                    Paper remains the official employer record.
                  </p>
                  <Button
                    type="submit"
                    className="min-h-11 w-full sm:min-h-9 sm:w-auto"
                    disabled={uploading || !selectedFile || !legibilityConfirmed}
                  >
                    <FileUp className="mr-1.5 h-4 w-4" aria-hidden="true" />
                    {uploading ? 'Uploading…' : 'Upload signed copy'}
                  </Button>
                </div>
              </fieldset>
            </form>
          )}
        </>
      )}
    </section>
  );
}
