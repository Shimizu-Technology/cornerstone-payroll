import { useEffect, useRef, useState } from 'react';
import { Link, useParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { PageContainer } from '@/components/layout/PageContainer';
import { PdfDocumentView, PdfPreviewProvider, useMountedPdfPreview } from '@/components/documents/PdfPreview';
import { FullCopyReasonForm } from '@/components/employees/FullCopyReasonForm';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { useFeedback } from '@/components/ui/action-feedback';
import { Card, CardContent, CardHeader } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { formatDate } from '@/lib/display-date';
import { employeePath, employeesPath, w9ReviewsPath } from '@/lib/routes';
import { saveBlob } from '@/lib/save-blob';
import { statusLabels } from '@/lib/w9-status-labels';
import { useScanDownload, useStepUpDownload } from '@/lib/useStepUpDownload';
import type { FormReviewAudience } from '@/services/w4-reviews';
import { w9ReviewsApiFor, type W9NameFields, type W9ReviewDetail, type W9ReviewRow } from '@/services/w9-digital';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';

const sourceLabels: Record<W9ReviewRow['source'], string> = {
  contractor_esigned: 'Contractor e-signed',
  paper_upload: 'Paper W-9 upload',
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

const tinMatchLabels: Record<NonNullable<W9ReviewDetail['tin_match_status']>, string> = {
  match: 'IRS TIN check: match',
  mismatch: 'IRS TIN check: mismatch',
  unavailable: 'IRS TIN check: results can’t be read right now',
  not_checked: 'IRS TIN check: not checked',
  no_tin: 'IRS TIN check: no taxpayer ID yet',
};

/** Staff review W-9s through /admin; client managers through /client (onboarding slice 3). */
export function W9ReviewsPage({ audience = 'staff' }: { audience?: FormReviewAudience }) {
  const { companyId, reviewId } = useParams();
  const company = Number(companyId);
  return reviewId
    ? <PdfPreviewProvider key={`${companyId}:${reviewId}`}><ReviewDetail audience={audience} companyId={company} id={Number(reviewId)} /></PdfPreviewProvider>
    : <ReviewQueue key={companyId} audience={audience} companyId={company} />;
}

function ReviewQueue({ audience, companyId }: { audience: FormReviewAudience; companyId: number }) {
  const firm = useFirmName();
  const [filter, setFilter] = useState<'pending' | 'applied_for_pending_tin' | 'all'>('pending');
  const [rows, setRows] = useState<W9ReviewRow[]>();
  const [error, setError] = useState('');

  useEffect(() => {
    const controller = new AbortController();
    setRows(undefined);
    setError('');
    void w9ReviewsApiFor(audience).list(companyId, filter, controller.signal)
      .then(({ data }) => {
        if (!controller.signal.aborted) setRows(data);
      })
      .catch((err: unknown) => {
        if (!controller.signal.aborted) setError(msg(err));
      });
    return () => controller.abort();
  }, [audience, companyId, filter]);

  return (
    <div>
      <Header
        title="W-9s to review"
        description={audience === 'client'
          ? `Check each contractor W-9 and apply it to their record. ${sentenceStart(firm)} sees every change you apply before payroll.`
          : 'Review contractor submissions and follow up on missing taxpayer IDs.'}
      />
      <PageContainer className="space-y-5">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <Link className="inline-block text-sm font-medium text-primary-700 underline" to={employeesPath(companyId)}>
          Back to Employees
        </Link>
        <div className="-m-2 flex min-w-0 flex-nowrap gap-2 overflow-x-auto p-2" role="group" aria-label="W-9 review filters" data-scroll-row>
          {([
            ['pending', 'Pending review'],
            ['applied_for_pending_tin', 'Applied For follow-up'],
            ['all', 'All'],
          ] as const).map(([key, label]) => (
            <Button
              key={key}
              type="button"
              size="sm"
              className="shrink-0"
              variant={filter === key ? 'primary' : 'outline'}
              aria-pressed={filter === key}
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
      </PageContainer>
    </div>
  );
}

function ReviewDetail({ audience, companyId, id }: { audience: FormReviewAudience; companyId: number; id: number }) {
  const firm = useFirmName();
  const reviewsApi = w9ReviewsApiFor(audience);
  const stepUpDownload = useStepUpDownload();
  const scans = useScanDownload(audience === 'client' ? 'client' : 'staff', companyId);
  const [review, setReview] = useState<W9ReviewDetail>();
  const [replaceConfirmed, setReplaceConfirmed] = useState(false);
  const [replaceReason, setReplaceReason] = useState('');
  const [askingCopyReason, setAskingCopyReason] = useState(false);
  const [name, setName] = useState<W9NameFields>();
  const [profileMatches, setProfileMatches] = useState(false);
  const [paperScan, setPaperScan] = useState<{ blob: Blob; filename: string; imageUrl?: string }>();
  const [invalidating, setInvalidating] = useState(false);
  const [reason, setReason] = useState('');
  const [note, setNote] = useState('');
  const [decision, setDecision] = useState<'apply' | 'invalid'>();
  const [applied, setApplied] = useState('');
  const appliedRef = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!applied) return;
    const reduced = window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
    appliedRef.current?.scrollIntoView?.({ block: 'center', behavior: reduced ? 'auto' : 'smooth' });
  }, [applied]);
  const { notify } = useFeedback();
  const [copyBusy, setCopyBusy] = useState(false);
  const [error, setError] = useState('');
  const [confirmingQuarantine, setConfirmingQuarantine] = useState(false);
  const [quarantining, setQuarantining] = useState(false);
  const [quarantined, setQuarantined] = useState<{ employeeId: number }>();
  const inFlight = useRef(false);
  const preview = useMountedPdfPreview();

  useEffect(() => {
    const controller = new AbortController();
    void w9ReviewsApiFor(audience).get(companyId, id, controller.signal)
      .then(({ data }) => {
        if (controller.signal.aborted) return;
        setReview(data);
        setName(data.proposed_name ?? undefined);
        setProfileMatches(false);
      })
      .catch((err: unknown) => {
        if (!controller.signal.aborted) setError(msg(err));
      });
    return () => controller.abort();
  }, [audience, companyId, id]);

  useEffect(() => {
    return () => {
      if (paperScan?.imageUrl) URL.revokeObjectURL(paperScan.imageUrl);
    };
  }, [paperScan]);

  // The profile card beside the scan sticks just below the page's sticky header.
  const [stickyTop, setStickyTop] = useState(16);
  useEffect(() => {
    if (!paperScan) return;
    const header = document.querySelector<HTMLElement>('[data-page-header]');
    if (!header) return;
    const update = () => setStickyTop(Math.ceil(header.getBoundingClientRect().height) + 16);
    update();
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(update);
    observer?.observe(header);
    return () => observer?.disconnect();
  }, [paperScan]);

  async function decide(action: 'apply' | 'invalid') {
    if (inFlight.current || !review) return;
    inFlight.current = true;
    setDecision(action);
    setError('');
    setApplied('');
    try {
      const response = action === 'apply'
        ? await reviewsApi.apply(companyId, id, {
          name,
          profile_matches_scan: review.paper_profile ? profileMatches : undefined,
          profile_version: review.paper_profile?.version,
          tin_replacement: review.tin_replacement
            ? { confirmed: replaceConfirmed, reason: replaceReason.trim(), on_file_version: review.tin_replacement.on_file_version }
            : undefined,
        })
        : await reviewsApi.invalid(companyId, id, reason, note.trim());
      setReview(response.data);
      setInvalidating(false);
      if (action === 'apply') {
        const text = response.data.status === 'applied_for_pending_tin'
          ? `Applied For recorded for ${response.data.employee_name}. Follow up when they receive a taxpayer ID.`
          : `W-9 applied to ${response.data.employee_name}'s record.`;
        setApplied(text);
        notify({ tone: 'success', message: text });
      }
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
        const download = await scans.download(review.employee_id, review.signed_form_upload_id);
        if (!download) return;
        setPaperScan({
          blob: download.blob,
          filename: download.filename || `signed-w9-paper-${review.id}`,
          imageUrl: /^image\/(?:jpeg|png|webp)$/.test(download.blob.type) ? URL.createObjectURL(download.blob) : undefined,
        });
      } else {
        const download = await reviewsApi.maskedCopy(companyId, id);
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

  async function downloadAgencyCopy(copyReason?: string) {
    if (!review) return;
    setCopyBusy(true);
    setError('');
    try {
      const { path, request } = reviewsApi.agencyCopyRequest(id, copyReason);
      const download = await stepUpDownload(companyId, path, request);
      saveBlob(download.blob, download.filename || `form-w9-agency-${review.id}.pdf`);
      setAskingCopyReason(false);
    } catch (err) {
      setError(msg(err));
    } finally {
      setCopyBusy(false);
    }
  }

  async function quarantine() {
    if (inFlight.current || !review) return;
    inFlight.current = true;
    setQuarantining(true);
    setError('');
    try {
      const { data } = await reviewsApi.quarantine(companyId, id);
      setQuarantined({ employeeId: data.employee_id });
      setReview(undefined);
      setPaperScan(undefined);
    } catch (err) {
      setError(msg(err));
    } finally {
      inFlight.current = false;
      setQuarantining(false);
      setConfirmingQuarantine(false);
    }
  }

  const busy = Boolean(decision) || copyBusy || quarantining;
  const canApply = review?.can_apply !== false;
  const replacementReady = !review?.tin_replacement || (replaceConfirmed && Boolean(replaceReason.trim()));

  return (
    <div>
      <Header
        title={review ? `Form W-9 — ${review.employee_name}` : 'Form W-9 review'}
        description={review ? `${review.company_name} · ${sourceLabels[review.source]} · Received ${formatDate(review.received_on)}` : undefined}
      />
      <PageContainer className="space-y-5">
      <Link className="inline-block text-sm font-medium text-primary-700 underline" to={w9ReviewsPath(companyId)}>
        Back to W-9 reviews
      </Link>

      {error && <Alert tone="error" role="alert">{error}</Alert>}
      {!review && !error && !quarantined && <p role="status">Loading W-9 review…</p>}
      {quarantined && (
        <Alert tone="success" role="status" data-testid="w9-quarantine-done">
          This W-9 is closed: nobody can open or apply it. Fix the contractor&apos;s email in their profile, then resend the W-9
          from <Link className="font-medium underline" to={employeePath(companyId, quarantined.employeeId, 'overview')}>their page</Link>.
        </Alert>
      )}

      {review && (
        <div className="space-y-5">
          <div className="flex flex-wrap items-center gap-2">
            <Badge variant={review.status === 'applied' ? 'success' : review.status === 'rejected' ? 'danger' : 'warning'}>
              {statusLabels[review.status]}
            </Badge>
            {review.flags.map((flag) => <Badge key={flag} variant="warning">{flag}</Badge>)}
            {review.tin_match_status && (
              <Badge variant={review.tin_match_status === 'match' ? 'success' : review.tin_match_status === 'mismatch' || review.tin_match_status === 'unavailable' ? 'danger' : 'outline'}>
                {tinMatchLabels[review.tin_match_status]}
              </Badge>
            )}
          </div>

          {review.backup_withholding_item2_struck && (
            <Alert tone="warning" role="alert">
              Part II item 2 was crossed out by the signer. Review IRS backup withholding obligations (IRC §3406) manually; payroll withholding engine is not changed automatically.
            </Alert>
          )}
          {review.applied_for && (
            <Alert tone="warning" role="alert">
              The payee is waiting for a taxpayer ID. Request a new W-9 once they receive it. Applying this form leaves the contractor without a complete W-9 on file.
            </Alert>
          )}

          <Card>
            <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">What changes on contractor record</h2></CardHeader>
            <CardContent className="space-y-2 text-sm">
              {review.comparison.map((row) => (
                <div key={row.label} className="grid grid-cols-1 gap-1 border-b border-neutral-100 pb-2 sm:grid-cols-[180px_minmax(0,1fr)]">
                  <span className="font-medium text-neutral-600">{row.label}</span>
                  <span className="break-words text-neutral-900">{row.before} → <strong>{row.after}</strong></span>
                </div>
              ))}
              {review.applied_for && (
                <p className="text-neutral-700">The taxpayer ID and mailing address on file stay in place until a complete W-9 is applied.</p>
              )}
            </CardContent>
          </Card>

          {review.form && (
            <Card>
              <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Form W-9 (Rev. March 2024) entries</h2></CardHeader>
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
            <CardHeader><h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Documents &amp; decision</h2></CardHeader>
            <CardContent className="space-y-4">
              <div className="flex flex-wrap gap-3">
                {(review.source !== 'paper_upload' || review.can_download_scan !== false) && (
                  <Button type="button" variant="outline" disabled={busy} onClick={() => void openMaskedCopy()}>
                    {review.source === 'paper_upload' ? 'Open signed paper W-9 scan' : 'Open masked W-9 PDF'}
                  </Button>
                )}
                {review.can_download_agency_copy && (
                  <Button
                    type="button"
                    variant="outline"
                    disabled={busy}
                    onClick={() => (audience === 'client' ? setAskingCopyReason(true) : void downloadAgencyCopy())}
                  >
                    Download agency / payer copy (audit-logged)
                  </Button>
                )}
              </div>
              {scans.reasonPrompt}
              {askingCopyReason && (
                <FullCopyReasonForm busy={copyBusy} onCancel={() => setAskingCopyReason(false)} onSubmit={(copyReason) => void downloadAgencyCopy(copyReason)} />
              )}

              {review.paper_profile && (
                <div className={paperScan ? "grid gap-4 lg:grid-cols-[minmax(0,2fr)_minmax(0,1fr)]" : undefined}>
                  {paperScan && (
                    <div className="min-w-0 space-y-2">
                      {paperScan.imageUrl
                        ? <img className="h-auto max-w-full" src={paperScan.imageUrl} alt="Signed paper W-9 scan" />
                        : <PdfDocumentView blob={paperScan.blob} />}
                      <Button type="button" variant="outline" size="sm" onClick={() => saveBlob(paperScan.blob, paperScan.filename)}>
                        Download scan
                      </Button>
                    </div>
                  )}
                  {/* Stays in view beside a long scan, so the TIN can be compared while scrolling. */}
                  <dl className="grid content-start gap-2 rounded-lg bg-neutral-50 p-3 text-sm lg:sticky lg:self-start" style={{ top: stickyTop }}
                    data-testid="w9-paper-profile">
                    <div><dt>Current payee name</dt><dd className="break-words font-medium">{review.paper_profile.name}</dd></div>
                    <div><dt>Current taxpayer ID (masked)</dt><dd className="font-medium">{review.paper_profile.masked_tin || 'Missing'}</dd></div>
                    <div><dt>Current mailing address</dt><dd className="whitespace-pre-line break-words font-medium">{review.paper_profile.address || 'Missing'}</dd></div>
                  </dl>
                </div>
              )}

              {review.status === 'pending' && review.can_review && (
                <div className="space-y-4 border-t border-neutral-200 pt-4">
                  {!canApply && review.apply_blocked_reason && (
                    <Alert tone="info">
                      {review.apply_blocked_reason} You can still open it, or mark it invalid if something is wrong.
                    </Alert>
                  )}
                  {canApply && review.tin_replacement_unavailable && (
                    <Alert tone="warning">
                      Payroll can&apos;t compare this W-9&apos;s taxpayer ID with the one on file right now. If they differ, Apply will stop until it can. Try again later.
                    </Alert>
                  )}
                  {canApply && review.tin_replacement && (
                    <fieldset className="space-y-3 rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm">
                      <legend className="sr-only">Replace the taxpayer ID on file</legend>
                      <p className="font-medium text-neutral-900">
                        This W-9 replaces the taxpayer ID on file ({review.tin_replacement.current_masked_tin}) with {review.tin_replacement.proposed_masked_tin}.
                      </p>
                      <p className="text-neutral-700">The contractor gets an email when it changes. The email doesn&apos;t include either number.</p>
                      <label className="flex items-start gap-2">
                        <input className="mt-1" type="checkbox" checked={replaceConfirmed} disabled={busy} onChange={(e) => setReplaceConfirmed(e.target.checked)} />
                        I checked that the new taxpayer ID is right and should replace the one on file.
                      </label>
                      <div>
                        <label className="mb-1 block font-medium" htmlFor="w9-replace-reason">Reason for the change</label>
                        <textarea
                          id="w9-replace-reason"
                          className="w-full rounded-lg border border-neutral-300 bg-white p-2 text-base sm:text-sm"
                          rows={2}
                          maxLength={500}
                          value={replaceReason}
                          disabled={busy}
                          onChange={(e) => setReplaceReason(e.target.value)}
                        />
                      </div>
                    </fieldset>
                  )}
                  {canApply && review.paper_profile && (
                    <label className="flex items-center gap-2 text-sm">
                      <input type="checkbox" checked={profileMatches} disabled={!paperScan} onChange={(e) => setProfileMatches(e.target.checked)} />
                      I checked the scan and confirmed it matches the contractor profile.
                    </label>
                  )}
                  {canApply && name && (
                    <fieldset className="grid gap-3 sm:grid-cols-2">
                      <legend className="mb-2 text-sm font-medium">Confirm the name fields for Line 1: {review.form?.line1_name}</legend>
                      <Input label="First name" value={name.first_name} onChange={(e) => setName({ ...name, first_name: e.target.value })} />
                      <Input label="Middle name" value={name.middle_name ?? ''} onChange={(e) => setName({ ...name, middle_name: e.target.value })} />
                      <Input label="Last name (include all parts)" value={name.last_name} onChange={(e) => setName({ ...name, last_name: e.target.value })} />
                      <div>
                        <label className="mb-1 block text-sm font-medium" htmlFor="w9-name-suffix">Suffix</label>
                        <Select id="w9-name-suffix" value={name.name_suffix ?? ''} onChange={(e) => setName({ ...name, name_suffix: e.target.value })}>
                          <option value="">None</option>
                          {['JR', 'SR', 'II', 'III', 'IV', 'V', 'VI'].map((suffix) => <option key={suffix}>{suffix}</option>)}
                        </Select>
                      </div>
                    </fieldset>
                  )}
                  <div className="flex flex-wrap gap-3">
                    {canApply && (
                      <Button type="button" disabled={busy || !replacementReady || Boolean(review.paper_profile && (!profileMatches || !review.paper_profile.masked_tin)) || Boolean(name && (!name.first_name.trim() || !name.last_name.trim()))} onClick={() => void decide('apply')}>
                        {decision === 'apply'
                          ? 'Applying…'
                          : review.applied_for
                            ? 'Record Applied For exception'
                            : 'Apply W-9 to contractor'}
                      </Button>
                    )}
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
                          {audience === 'client' ? 'Note' : 'Staff note'} {reason === 'other' ? '(required)' : '(optional)'}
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

              {review.status === 'pending' && review.can_quarantine && (
                <div className="space-y-3 border-t border-neutral-200 pt-4">
                  {!confirmingQuarantine ? (
                    <Button type="button" variant="ghost" className="px-0 text-danger-700" disabled={busy}
                      onClick={() => setConfirmingQuarantine(true)}>
                      This reached the wrong person
                    </Button>
                  ) : (
                    <div className="max-w-lg space-y-3 rounded-xl border border-danger-200 bg-danger-50 p-4 text-sm">
                      <p className="font-medium text-neutral-900">Close this W-9 for everyone?</p>
                      <p className="text-neutral-700">
                        Use this when someone other than the contractor signed it. Nobody can open or apply it afterwards, and
                        {firm} is told. Then fix the email address and send a new W-9.
                      </p>
                      <div className="flex flex-col gap-2 sm:flex-row">
                        <Button type="button" variant="danger" disabled={busy} onClick={() => void quarantine()}>
                          {quarantining ? 'Closing…' : 'Yes, it reached the wrong person'}
                        </Button>
                        <Button type="button" variant="outline" disabled={busy} onClick={() => setConfirmingQuarantine(false)}>
                          Cancel
                        </Button>
                      </div>
                    </div>
                  )}
                </div>
              )}
              {/* Where Apply was, scrolled into view: the decision controls close once it's applied. */}
              {applied && (
                <div ref={appliedRef} className="scroll-mt-40 border-t border-neutral-200 pt-4">
                  <Alert tone="success" role="status" data-testid="w9-applied">{applied}</Alert>
                </div>
              )}
            </CardContent>
          </Card>
        </div>
      )}
      </PageContainer>
    </div>
  );
}
