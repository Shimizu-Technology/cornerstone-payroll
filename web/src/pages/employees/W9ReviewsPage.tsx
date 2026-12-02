import { useEffect, useRef, useState } from 'react';
import { Link, useParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { PdfPreviewProvider, useMountedPdfPreview } from '@/components/documents/PdfPreview';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Select } from '@/components/ui/select';
import { formatDate } from '@/lib/display-date';
import { employeesPath, w9ReviewsPath } from '@/lib/routes';
import { saveBlob } from '@/lib/save-blob';
import { signedFormUploadsApi } from '@/services/signed-form-uploads';
import { w9ReviewsApi, type W9ReviewDetail, type W9ReviewRow } from '@/services/w9-digital';

const sourceLabels: Record<W9ReviewRow['source'], string> = {
  contractor_esigned: 'Contractor e-signed',
  paper_upload: 'Paper W-9 upload',
};

const statusLabels: Record<W9ReviewRow['status'], string> = {
  pending: 'Pending review',
  applied: 'W-9 applied',
  applied_for_pending_tin: 'Applied For — TIN pending',
  rejected: 'W-9 marked invalid',
  superseded: 'Superseded',
};

const reasonLabels: Record<string, string> = {
  tin_mismatch: 'TIN does not match name or entity classification',
  incomplete_or_illegible: 'Form W-9 is incomplete or illegible',
  foreign_payee_w8_required: 'Payee is not a U.S. person (Form W-8 or 8233 required)',
  identity_doubt: 'Signer identity or authorization could not be verified',
  payee_says_false: 'Contractor stated the form is inaccurate or unauthorized',
  other: 'Other',
};

const msg = (err: unknown) => (err instanceof Error ? err.message : 'The request could not be completed.');

export function W9ReviewsPage() {
  const { companyId, reviewId } = useParams();
  const company = Number(companyId);
  return reviewId
    ? <PdfPreviewProvider key={`${companyId}:${reviewId}`}><ReviewDetail companyId={company} id={Number(reviewId)} /></PdfPreviewProvider>
    : <ReviewQueue key={companyId} companyId={company} />;
}

function ReviewQueue({ companyId }: { companyId: number }) {
  const [filter, setFilter] = useState<'pending' | 'applied_for_pending_tin' | 'all'>('pending');
  const [rows, setRows] = useState<W9ReviewRow[]>();
  const [error, setError] = useState('');

  useEffect(() => {
    const controller = new AbortController();
    setRows(undefined);
    setError('');
    void w9ReviewsApi.list(companyId, filter, controller.signal)
      .then(({ data }) => {
        if (!controller.signal.aborted) setRows(data);
      })
      .catch((err: unknown) => {
        if (!controller.signal.aborted) setError(msg(err));
      });
    return () => controller.abort();
  }, [companyId, filter]);

  return (
    <div className="space-y-5">
      <Header title="W-9s to review" description="Review contractor Form W-9 submissions and 60-day Applied For follow-ups." />
      <div className="flex flex-wrap items-center justify-between gap-3">
        <Link className="inline-block text-sm font-medium text-primary-700 underline" to={employeesPath(companyId)}>
          Back to Employees
        </Link>
        <div className="flex flex-wrap gap-2" role="tablist" aria-label="W-9 review filters">
          {([
            ['pending', 'Pending review'],
            ['applied_for_pending_tin', 'Applied For follow-up'],
            ['all', 'All'],
          ] as const).map(([key, label]) => (
            <Button
              key={key}
              type="button"
              size="sm"
              variant={filter === key ? 'primary' : 'outline'}
              onClick={() => setFilter(key)}
            >
              {label}
            </Button>
          ))}
        </div>
      </div>

      {error && <Alert tone="error" role="alert">{error}</Alert>}
      {!rows && !error && <p role="status">Loading W-9 reviews…</p>}
      {rows?.length === 0 && (
        <p className="rounded-xl border border-neutral-200 p-5 text-neutral-700">
          No W-9 submissions match this filter.
        </p>
      )}
      {rows?.map((row) => (
        <Card key={row.id}>
          <CardContent className="grid gap-4 p-4 sm:grid-cols-[minmax(0,1fr)_auto] sm:p-5">
            <div className="min-w-0">
              <Link className="inline-block break-words font-semibold text-primary-700 underline" to={w9ReviewsPath(companyId, row.id)}>
                {row.employee_name}
              </Link>
              <p className="mt-1 text-sm text-neutral-600">
                {row.company_name} · {sourceLabels[row.source]} · Received {formatDate(row.received_on)}
                {row.masked_tin ? ` · TIN ${row.masked_tin}` : ''}
              </p>
              {row.flags.length > 0 && (
                <div className="mt-2 flex flex-wrap gap-2">
                  {row.flags.map((flag) => <Badge key={flag} variant="warning">{flag}</Badge>)}
                </div>
              )}
            </div>
            <div className="text-sm sm:text-right">
              <Badge variant={row.status === 'applied' ? 'success' : row.status === 'rejected' ? 'danger' : 'warning'}>
                {statusLabels[row.status]}
              </Badge>
              {row.tin_follow_up_due_on && (
                <p className="mt-1 text-xs text-neutral-600">60-day due {formatDate(row.tin_follow_up_due_on)}</p>
              )}
            </div>
          </CardContent>
        </Card>
      ))}
    </div>
  );
}

function ReviewDetail({ companyId, id }: { companyId: number; id: number }) {
  const [review, setReview] = useState<W9ReviewDetail>();
  const [invalidating, setInvalidating] = useState(false);
  const [reason, setReason] = useState('');
  const [note, setNote] = useState('');
  const [decision, setDecision] = useState<'apply' | 'invalid'>();
  const [copyBusy, setCopyBusy] = useState(false);
  const [error, setError] = useState('');
  const inFlight = useRef(false);
  const preview = useMountedPdfPreview();

  useEffect(() => {
    const controller = new AbortController();
    void w9ReviewsApi.get(companyId, id, controller.signal)
      .then(({ data }) => {
        if (!controller.signal.aborted) setReview(data);
      })
      .catch((err: unknown) => {
        if (!controller.signal.aborted) setError(msg(err));
      });
    return () => controller.abort();
  }, [companyId, id]);

  async function decide(action: 'apply' | 'invalid') {
    if (inFlight.current || !review) return;
    inFlight.current = true;
    setDecision(action);
    setError('');
    try {
      const response = action === 'apply'
        ? await w9ReviewsApi.apply(companyId, id)
        : await w9ReviewsApi.invalid(companyId, id, reason, note.trim());
      setReview(response.data);
      setInvalidating(false);
    } catch (err) {
      setError(msg(err));
    } finally {
      inFlight.current = false;
      setDecision(undefined);
    }
  }

  async function openMaskedCopy() {
    if (!review) return;
    setCopyBusy(true);
    setError('');
    try {
      if (review.source === 'paper_upload' && review.signed_form_upload_id) {
        const download = await signedFormUploadsApi.download({
          companyId,
          employeeId: review.employee_id,
          uploadId: review.signed_form_upload_id,
          audience: 'admin',
        });
        saveBlob(download.blob, download.filename || `signed-w9-paper-${review.id}.pdf`);
      } else {
        const download = await w9ReviewsApi.maskedCopy(companyId, id);
        preview({
          title: `Form W-9 (masked) — ${review.employee_name}`,
          filename: download.filename || `form-w9-masked-${review.id}.pdf`,
          blob: download.blob,
        });
      }
    } catch (err) {
      setError(msg(err));
    } finally {
      setCopyBusy(false);
    }
  }

  async function downloadAgencyCopy() {
    if (!review) return;
    setCopyBusy(true);
    setError('');
    try {
      const download = await w9ReviewsApi.agencyCopy(companyId, id);
      saveBlob(download.blob, download.filename || `form-w9-agency-${review.id}.pdf`);
    } catch (err) {
      setError(msg(err));
    } finally {
      setCopyBusy(false);
    }
  }

  const busy = Boolean(decision) || copyBusy;

  return (
    <div className="space-y-5">
      <Header
        title={review ? `Form W-9 — ${review.employee_name}` : 'Form W-9 review'}
        description={review ? `${review.company_name} · ${sourceLabels[review.source]} · Received ${formatDate(review.received_on)}` : undefined}
      />
      <Link className="inline-block text-sm font-medium text-primary-700 underline" to={w9ReviewsPath(companyId)}>
        Back to W-9 reviews
      </Link>

      {error && <Alert tone="error" role="alert">{error}</Alert>}
      {!review && !error && <p role="status">Loading W-9 review…</p>}

      {review && (
        <div className="space-y-5">
          <div className="flex flex-wrap items-center gap-2">
            <Badge variant={review.status === 'applied' ? 'success' : review.status === 'rejected' ? 'danger' : 'warning'}>
              {statusLabels[review.status]}
            </Badge>
            {review.flags.map((flag) => <Badge key={flag} variant="warning">{flag}</Badge>)}
          </div>

          {review.backup_withholding_item2_struck && (
            <Alert tone="warning" role="alert">
              Part II item 2 was crossed out by the signer. Review IRS backup withholding obligations (IRC §3406) manually; payroll withholding engine is not changed automatically.
            </Alert>
          )}
          {review.applied_for && (
            <Alert tone="warning" role="alert">
              Payee selected <strong>Applied For</strong>. Applying this submission records a 60-day TIN follow-up watch and sets <code>W-9 on file = false</code> (re-raising PAYEE_W9_MISSING if a W-9 was previously on file) until a new complete W-9 arrives.
            </Alert>
          )}

          <Card>
            <CardHeader><CardTitle>What changes on contractor record</CardTitle></CardHeader>
            <CardContent className="space-y-2 text-sm">
              {review.comparison.map((row) => (
                <div key={row.label} className="grid grid-cols-1 gap-1 border-b border-neutral-100 pb-2 sm:grid-cols-[180px_minmax(0,1fr)]">
                  <span className="font-medium text-neutral-600">{row.label}</span>
                  <span className="break-words text-neutral-900">{row.before} → <strong>{row.after}</strong></span>
                </div>
              ))}
            </CardContent>
          </Card>

          {review.form && (
            <Card>
              <CardHeader><CardTitle>Form W-9 (Rev. March 2024) entries</CardTitle></CardHeader>
              <CardContent className="grid grid-cols-1 gap-3 text-sm sm:grid-cols-2">
                <div><span className="text-neutral-500 block">Line 1 name</span><span className="break-words font-medium">{review.form.line1_name}</span></div>
                <div><span className="text-neutral-500 block">Line 2 business / DBA</span><span className="break-words font-medium">{review.form.line2_business_name || '—'}</span></div>
                <div><span className="text-neutral-500 block">Line 3a classification</span><span className="font-medium">{review.form.line3a_tax_classification_label}{review.form.line3a_llc_tax_code ? ` (${review.form.line3a_llc_tax_code})` : ''}{review.form.line3a_other_description ? `: ${review.form.line3a_other_description}` : ''}</span></div>
                <div><span className="text-neutral-500 block">Line 3b foreign partners</span><span className="font-medium">{review.form.line3b_foreign_partners ? 'Yes' : 'No'}</span></div>
                <div><span className="text-neutral-500 block">Part I TIN (masked)</span><span className="font-medium">{review.form.tin_type.toUpperCase()} · {review.form.masked_tin || 'Applied For'}</span></div>
                <div><span className="text-neutral-500 block">Signed by</span><span className="break-words font-medium">{review.typed_name}{review.signer_title ? ` (${review.signer_title})` : ''}</span></div>
              </CardContent>
            </Card>
          )}

          <Card>
            <CardHeader><CardTitle>Documents &amp; decision</CardTitle></CardHeader>
            <CardContent className="space-y-4">
              <div className="flex flex-wrap gap-3">
                <Button type="button" variant="outline" disabled={busy} onClick={() => void openMaskedCopy()}>
                  {review.source === 'paper_upload' ? 'Download paper W-9 scan' : 'Open masked W-9 PDF'}
                </Button>
                {review.can_download_agency_copy && (
                  <Button type="button" variant="outline" disabled={busy} onClick={() => void downloadAgencyCopy()}>
                    Download agency / payer copy (audit-logged)
                  </Button>
                )}
              </div>

              {review.status === 'pending' && review.can_review && (
                <div className="space-y-4 border-t border-neutral-200 pt-4">
                  <div className="flex flex-wrap gap-3">
                    <Button type="button" disabled={busy} onClick={() => void decide('apply')}>
                      {decision === 'apply'
                        ? 'Applying…'
                        : review.applied_for
                          ? 'Record Applied For exception'
                          : 'Apply W-9 to contractor'}
                    </Button>
                    <Button type="button" variant="outline" disabled={busy} onClick={() => setInvalidating((v) => !v)}>
                      Treat as invalid
                    </Button>
                  </div>

                  {invalidating && (
                    <form
                      className="max-w-lg space-y-3 rounded-xl border border-neutral-200 p-4"
                      onSubmit={(e) => { e.preventDefault(); void decide('invalid'); }}
                    >
                      <div>
                        <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w9-invalid-reason">
                          Reason
                        </label>
                        <Select id="w9-invalid-reason" required value={reason} onChange={(e) => setReason(e.target.value)}>
                          <option value="">Select reason…</option>
                          {Object.entries(reasonLabels).map(([code, label]) => (
                            <option key={code} value={code}>{label}</option>
                          ))}
                        </Select>
                      </div>
                      <div>
                        <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w9-invalid-note">
                          Staff note {reason === 'other' ? '(required)' : '(optional)'}
                        </label>
                        <textarea
                          id="w9-invalid-note"
                          className="w-full rounded-lg border border-neutral-300 p-2 text-sm"
                          rows={3}
                          maxLength={500}
                          value={note}
                          onChange={(e) => setNote(e.target.value)}
                          required={reason === 'other'}
                        />
                      </div>
                      <Button type="submit" variant="danger" disabled={busy || !reason || (reason === 'other' && !note.trim())}>
                        {decision === 'invalid' ? 'Saving…' : 'Confirm invalid'}
                      </Button>
                    </form>
                  )}
                </div>
              )}
            </CardContent>
          </Card>
        </div>
      )}
    </div>
  );
}
