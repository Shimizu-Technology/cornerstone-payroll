import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Download, RefreshCw, ShieldAlert } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { ApiError, apiClient, yearEndApi, type filingSubmitterApi } from '@/services/api';
import { saveBlob } from '@/lib/save-blob';
import { yearEndPath } from '@/lib/routes';
import type { ActiveYearEndStep, YearEndChecklist, YearEndDocument } from '@/lib/year-end';
import { useStillMounted } from './useStillMounted';

const fieldsNeededFor1099 = new Set(['ein', 'name', 'address_line1', 'city', 'state', 'zip', 'contact_name', 'contact_phone']);

/** The year's documents to print, keep or send, one row each. */
export function PrintAndFileStep({ checklist, step, onFinalFileDownloaded }: {
  checklist: YearEndChecklist;
  step: ActiveYearEndStep<'print_and_file'>;
  /** A final e-file was saved: the filing section's list of final files is out of date. */
  onFinalFileDownloaded?: () => void;
}): ReactElement {
  const companyId = checklist.company.id;
  const has1099Draft = step.data.documents.some((document) => document.key === 'form_1099_pub1220' && document.draft && document.available);
  const [profile, setProfile] = useState<{ companyId: number; missing: boolean } | null>(null);
  useEffect(() => {
    if (!has1099Draft) return;
    const controller = new AbortController();
    void apiClient.get<Awaited<ReturnType<typeof filingSubmitterApi.get>>>('/admin/filing_submitter', undefined, { companyId, signal: controller.signal })
      .then(({ exists, missing_fields }) => {
        if (!controller.signal.aborted) {
          setProfile({ companyId, missing: exists === false || missing_fields?.some((field) => fieldsNeededFor1099.has(field)) === true });
        }
      })
      .catch(() => {
        if (!controller.signal.aborted) setProfile({ companyId, missing: false });
      });
    return () => controller.abort();
    // A fresh checklist checks again: someone may have finished the details since.
  }, [checklist, companyId, has1099Draft]);

  // The step summary says when these are drafts; each row carries a badge.
  return (
    <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
      {step.data.documents.map((document) => (
        <DocumentRow key={`${document.key}:${document.draft}`} document={document} companyId={companyId} taxYear={checklist.tax_year}
          draftProfileMissing={document.key === 'form_1099_pub1220' && document.draft && profile?.companyId === companyId && profile.missing}
          onFinalFileDownloaded={onFinalFileDownloaded} />
      ))}
    </ul>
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

function DocumentRow({ document, companyId, taxYear, draftProfileMissing, onFinalFileDownloaded }: {
  document: YearEndDocument;
  companyId: number;
  taxYear: number;
  draftProfileMissing: boolean;
  onFinalFileDownloaded?: () => void;
}): ReactElement {
  const stillMounted = useStillMounted();
  const [confirmed, setConfirmed] = useState(false);
  const needsConfirmation = document.draft && !!document.draft_confirmation;
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const headingId = `year-end-document-${document.key}${document.draft ? '-draft' : ''}`;
  const available = document.available && !draftProfileMissing;
  const is1099Draft = document.key === 'form_1099_pub1220' && document.draft;
  const detailsPath = `${yearEndPath(taxYear)}&efile_details=1#filing-submitter`;
  let description = document.description;
  if (draftProfileMissing) {
    description = 'Finish your firm’s e-file details first.';
  } else if (is1099Draft && document.available) {
    description = 'Review a test file once your firm’s e-file details are ready.';
  }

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
          <h3 id={headingId} className="font-semibold text-neutral-950">{document.title}</h3>
          {document.draft && (available || draftProfileMissing) && <Badge variant="warning">Draft</Badge>}
        </div>
        <p className="mt-1 text-sm text-neutral-800">{description}</p>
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
        {document.missing_transmitter_code && (
          <p className="mt-2 text-sm text-warning-900">
            The final file needs your transmitter control code (TCC) from Guam DRT. An organization admin can add it under{' '}
            <Link className="font-semibold underline underline-offset-2" to={detailsPath}>Your firm’s e-file details</Link>.
          </p>
        )}
        {draftProfileMissing && <Link className="mt-2 inline-block text-sm font-semibold underline underline-offset-2" to={detailsPath}>Your firm’s e-file details</Link>}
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
        variant={document.draft ? 'outline' : 'primary'}
        onClick={() => void download()}
        disabled={!available || (needsConfirmation && !confirmed)}
        loading={loading}
        loadingLabel={document.format === 'pdf' ? 'Preparing PDF…' : 'Preparing file…'}
        aria-describedby={headingId}
      >
        <Download className="mr-1.5 h-4 w-4" aria-hidden="true" />{document.draft ? 'Download draft' : document.format === 'pdf' ? 'Download PDF' : 'Download e-file'}
      </Button>
    </li>
  );
}
