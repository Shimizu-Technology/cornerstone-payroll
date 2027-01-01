import { useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { ChevronDown, Download, RefreshCw, ShieldAlert } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { ApiError, yearEndApi } from '@/services/api';
import { saveBlob } from '@/lib/save-blob';
import { yearEndPath } from '@/lib/routes';
import type { ActiveYearEndStep, YearEndChecklist, YearEndDocument } from '@/lib/year-end';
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
const fieldLabels: Record<string, string> = {
  ein: 'firm EIN', name: 'firm name', address_line1: 'street address',
  city: 'city', state: 'state or territory', zip: 'ZIP code', contact_name: 'contact name',
  contact_phone: 'contact phone', contact_email: 'contact email', bso_user_id: 'Social Security BSO user ID',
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
  const missingDetails = records.filter((document) => document.missing_transmitter_code || (document.missing_firm_fields ?? []).length > 0).length;
  const rows = (documents: YearEndDocument[], forRecords = false) => (
    <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
      {documents.map((document) => (
        <DocumentRow key={`${document.key}:${document.draft}`} document={document} companyId={checklist.company.id} taxYear={checklist.tax_year}
          forRecords={forRecords} onFinalFileDownloaded={onFinalFileDownloaded} />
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
      {agency.length > 0 && (
        <section aria-labelledby="year-end-agency-files">
          <h3 id="year-end-agency-files" className="mb-2 font-semibold text-neutral-950">Send to the agencies</h3>
          {rows(agency)}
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
          <div className="mt-2">{rows(records, true)}</div>
        </details>
      )}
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

function DocumentRow({ document, companyId, taxYear, forRecords, onFinalFileDownloaded }: {
  document: YearEndDocument;
  companyId: number;
  taxYear: number;
  forRecords: boolean;
  onFinalFileDownloaded?: () => void;
}): ReactElement {
  const stillMounted = useStillMounted();
  const [confirmed, setConfirmed] = useState(false);
  const needsConfirmation = document.draft && !!document.draft_confirmation;
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const headingId = `year-end-document-${document.key}${document.draft ? '-draft' : ''}`;
  const missing = (document.missing_firm_fields ?? []).map((field) => fieldLabels[field] ?? field.replaceAll('_', ' '));
  if (document.missing_transmitter_code) missing.push('Guam DRT transmitter control code (TCC)');
  const available = document.available && missing.length === 0;
  const detailsPath = `${yearEndPath(taxYear)}&efile_details=1#filing-submitter`;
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
            {document.contains_full_tin ? 'Full TINs (SSNs and EINs).' : 'Full SSNs.'} Keep the file and the printout somewhere secure.
          </p>
        )}
        {!document.available && document.unavailable_reason && (
          <p className="mt-2 text-sm text-neutral-700">{document.unavailable_reason}</p>
        )}
        {missing.length > 0 && (
          <p className="mt-2 text-sm text-warning-900">
            Missing firm details: {missing.join(', ')}.{' '}
            <Link className="font-semibold text-primary-800 underline underline-offset-2" to={detailsPath}>Your firm’s e-file details</Link>
          </p>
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
      <Button
        className="w-full shrink-0 sm:w-auto"
        variant={forRecords || document.draft ? 'outline' : 'primary'}
        onClick={() => void download()}
        disabled={!available || (needsConfirmation && !confirmed)}
        loading={loading}
        loadingLabel={document.format === 'pdf' ? 'Preparing PDF…' : 'Preparing file…'}
        aria-describedby={headingId}
      >
        <Download className="mr-1.5 h-4 w-4" aria-hidden="true" />Download {document.draft ? 'draft ' : ''}{fileLabel}
      </Button>
    </li>
  );
}
