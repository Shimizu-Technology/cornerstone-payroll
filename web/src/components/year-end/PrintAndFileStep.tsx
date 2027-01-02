import { useState, type ReactElement } from 'react';
import { ChevronDown, Download, RefreshCw, ShieldAlert } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button, ButtonLink } from '@/components/ui/button';
import { ApiError, yearEndApi } from '@/services/api';
import { saveBlob } from '@/lib/save-blob';
import { yearEndPath } from '@/lib/routes';
import { agencyFilesToUpload, canBeFiled, firmDetailsToAdd, missingFirmDetails, type ActiveYearEndStep, type YearEndChecklist, type YearEndDocument } from '@/lib/year-end';
import { useStillMounted } from './useStillMounted';

const handoutLabels: Record<string, string> = {
  w2_employee_copies: 'W-2s for employees (PDF)',
  form_1099_recipient_copies: '1099s for contractors (PDF)',
};
const agencyLabels: Record<string, string> = {
  w2_efile: 'W-2 e-file',
  form_1099_pub1220: '1099 e-file for GuamTax',
};
const recordLabels: Record<string, string> = {
  w2_drt_copy_1: 'W-2 Copy 1 (PDF)',
  w3ss_totals: 'W-3SS totals (PDF)',
  form_1099_payer_record: '1099 payer copies (PDF)',
  form_1096_totals: '1096 totals (PDF)',
};
/** The year's documents grouped by what staff do with them. */
export function PrintAndFileStep({ checklist, step, onFinalFileDownloaded }: {
  checklist: YearEndChecklist;
  step: ActiveYearEndStep<'print_and_file'>;
  onFinalFileDownloaded?: () => void;
}): ReactElement {
  const handouts = step.data.documents.filter((document) => Object.hasOwn(handoutLabels, document.key));
  const agency = step.data.documents.filter((document) => Object.hasOwn(agencyLabels, document.key));
  const records = step.data.documents.filter((document) => !Object.hasOwn(handoutLabels, document.key) && !Object.hasOwn(agencyLabels, document.key));
  const missingDetails = records.filter((document) => missingFirmDetails(document).length > 0).length;
  const toAdd = firmDetailsToAdd(step.data.documents);
  const canFileSome = agencyFilesToUpload(step.data.documents).ready.length > 0;
  const rows = (documents: YearEndDocument[]) => (
    <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
      {documents.map((document) => (
        <DocumentRow key={`${document.key}:${document.draft}`} document={document} companyId={checklist.company.id}
          onFinalFileDownloaded={onFinalFileDownloaded} />
      ))}
    </ul>
  );

  return (
    <div className="space-y-5">
      {handouts.length > 0 && (
        <section aria-labelledby="year-end-handouts">
          <h3 id="year-end-handouts" className="mb-2 font-semibold text-neutral-950">Give to people</h3>
          {rows(handouts)}
        </section>
      )}
      {(agency.length > 0 || toAdd.length > 0) && (
        <section aria-labelledby="year-end-agency-files" className="space-y-3">
          <h3 id="year-end-agency-files" className="font-semibold text-neutral-950">Send to the agencies</h3>
          {toAdd.length > 0 && (
            <div className="rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm text-warning-900">
              <p className="font-semibold">{canFileSome ? 'Some files still need your firm’s e-file details' : 'Add your firm’s e-file details first'}</p>
              <ul className="mt-1 space-y-1">
                {toAdd.map((group) => <li key={group.files}>{group.files} need: {group.details.join(', ')}.</li>)}
              </ul>
              <ButtonLink to={firmDetailsPath(checklist.tax_year)} variant="outline" size="sm" className="mt-3">Add e-file details</ButtonLink>
            </div>
          )}
          {agency.length > 0 && <UploadSteps agency={agency} checklist={checklist} final={step.data.final} />}
          {agency.length > 0 && rows(agency)}
        </section>
      )}
      {records.length > 0 && (
        <details className="group">
          <summary className="flex min-h-11 cursor-pointer list-none items-center justify-between gap-2 rounded-xl border border-neutral-200 bg-neutral-50 px-4 font-semibold text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 [&::-webkit-details-marker]:hidden">
            <span className="flex flex-wrap items-center gap-2 py-2">
              Keep for your records
              {missingDetails > 0 && <Badge variant="warning">{missingDetails === 1 ? '1 needs firm details' : `${missingDetails} need firm details`}</Badge>}
            </span>
            <ChevronDown className="h-4 w-4 group-open:rotate-180" aria-hidden="true" />
          </summary>
          <div className="mt-2">{rows(records)}</div>
        </details>
      )}
    </div>
  );
}

/** Where the firm's own e-file details are typed: the card at the top of the year-end client list. */
function firmDetailsPath(taxYear: number): string {
  return `${yearEndPath(taxYear)}&efile_details=1#filing-submitter`;
}

/** The uploads happen on the agencies' own sites, so the order is spelled out here. */
function UploadSteps({ agency, checklist, final }: { agency: YearEndDocument[]; checklist: YearEndChecklist; final: boolean }): ReactElement | null {
  // A practice copy files nothing.
  if (checklist.company.test_workspace) return null;
  // Only the files this client files: not one that isn't needed or isn't offered here.
  const w2 = agency.some((document) => document.key === 'w2_efile' && canBeFiled(document));
  const form1099 = agency.some((document) => document.key === 'form_1099_pub1220' && canBeFiled(document));
  if (!w2 && !form1099) return null;
  return (
    <div className="text-sm text-neutral-800">
      <p className="font-semibold">{final ? 'How to file' : 'How to file, once the forms are marked ready'}</p>
      <ol className="mt-1 list-decimal space-y-1 pl-5">
        {w2 && <li>Download the W-2 e-file and check it in AccuWage, Social Security’s free checking tool.</li>}
        {w2 && <li>Upload that same file in two places: Social Security’s Business Services Online (BSO) and GuamTax.com.</li>}
        {form1099 && <li>Download the 1099 e-file and upload it to GuamTax.com. It goes to Guam DRT, not the IRS.</li>}
        <li><a href="#file-and-confirm" className="font-semibold text-primary-800 underline underline-offset-2">Save each receipt in step {checklist.steps.length + 1}</a>, so everyone can see it was filed.</li>
      </ol>
    </div>
  );
}

// A 409 means the data changed while the file was made, and the server's
// message already says to download again; the generic "reload the record"
// advice added to other conflicts doesn't fit a download.
function downloadError(err: unknown): string {
  if (err instanceof ApiError && err.status === 409) {
    const server = (err.data as { error?: unknown } | undefined)?.error;
    if (typeof server === 'string' && server) return server;
  }
  return err instanceof Error && err.message ? err.message : 'The file could not be downloaded.';
}

function DocumentRow({ document, companyId, onFinalFileDownloaded }: {
  document: YearEndDocument;
  companyId: number;
  onFinalFileDownloaded?: () => void;
}): ReactElement {
  const stillMounted = useStillMounted();
  const [confirmed, setConfirmed] = useState(false);
  const needsConfirmation = document.draft && !!document.draft_confirmation;
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const headingId = `year-end-document-${document.key}${document.draft ? '-draft' : ''}`;
  const missing = missingFirmDetails(document);
  const available = document.available && missing.length === 0;
  const fileLabel = handoutLabels[document.key] ?? agencyLabels[document.key] ?? recordLabels[document.key] ?? document.title;

  async function download() {
    if (loading || !available || (needsConfirmation && !confirmed)) return;
    setLoading(true);
    setError(null);
    try {
      const file = await yearEndApi.downloadDocument(document.download, companyId);
      if (!stillMounted()) return;
      saveBlob(file.blob, file.filename || `${document.key}.${document.format}`);
      if (!document.draft && document.format === 'txt') onFinalFileDownloaded?.();
    } catch (err) {
      if (stillMounted()) setError(downloadError(err));
    } finally {
      if (stillMounted()) setLoading(false);
    }
  }

  return (
    <li className="flex flex-col gap-3 p-4 sm:flex-row sm:items-start sm:justify-between sm:gap-6" aria-labelledby={headingId}>
      <div className="min-w-0 flex-1">
        <div className="flex flex-wrap items-center gap-2">
          <h4 id={headingId} className="font-semibold text-neutral-950">{document.title}</h4>
          {document.draft && (available || missing.length > 0) && <Badge variant="warning">Draft</Badge>}
        </div>
        <p className="mt-1 text-sm text-neutral-800">{document.description}</p>
        <p className="mt-1 text-sm leading-6 text-neutral-600">{document.detail}</p>
        {(document.contains_full_ssn || document.contains_full_tin) && (
          <p className="mt-2 flex gap-1.5 text-sm text-neutral-700">
            <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0 text-warning-700" aria-hidden="true" />
            <span><strong className="font-semibold">Do not email this file.</strong> It has full {document.contains_full_tin ? 'tax ID numbers (SSNs and EINs)' : 'Social Security numbers'}. Keep the file and the printout somewhere secure.</span>
          </p>
        )}
        {!document.available && document.unavailable_reason && (
          <p className="mt-2 text-sm text-neutral-700">{document.unavailable_reason}</p>
        )}
        {available && needsConfirmation && (
          <label className="mt-3 flex min-h-11 items-start gap-2 text-sm text-neutral-700">
            <input type="checkbox" className="mt-1" checked={confirmed} disabled={loading} onChange={(event) => setConfirmed(event.target.checked)} />
            {document.draft_confirmation}
          </label>
        )}
        {error && (
          <div role="alert" className="mt-3 rounded-lg border border-danger-200 bg-danger-50 p-3 text-sm text-danger-800">
            <p className="whitespace-pre-line">{error}</p>
            <Button size="sm" variant="outline" className="mt-2 w-full sm:w-auto" onClick={() => void download()} disabled={loading}>
              <RefreshCw className="mr-1.5 h-4 w-4" aria-hidden="true" />Try again
            </Button>
          </div>
        )}
      </div>
      {missing.length > 0 ? (
        // No dead button: what's missing and the way to add it are said once, above.
        <p className="shrink-0 text-sm font-medium text-warning-900 sm:max-w-48 sm:text-right">Needs your firm’s e-file details</p>
      ) : <Button
        className="w-full shrink-0 sm:w-auto"
        variant="outline"
        onClick={() => void download()}
        disabled={!available || (needsConfirmation && !confirmed)}
        loading={loading}
        loadingLabel={document.format === 'pdf' ? 'Preparing PDF…' : 'Preparing file…'}
        aria-describedby={headingId}
      >
        <Download className="mr-1.5 h-4 w-4" aria-hidden="true" />Download {document.draft ? 'draft ' : ''}{fileLabel}
      </Button>}
    </li>
  );
}
