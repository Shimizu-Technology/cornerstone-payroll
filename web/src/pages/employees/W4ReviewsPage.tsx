import { W4ComparisonGrid } from '@/components/employees/W4WithholdingLetters';
import { useEffect, useRef, useState } from 'react';
import { Link, useParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { PageContainer } from '@/components/layout/PageContainer';
import { PdfPreviewProvider, useMountedPdfPreview } from '@/components/documents/PdfPreview';
import { FullCopyReasonForm } from '@/components/employees/FullCopyReasonForm';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Select } from '@/components/ui/select';
import { formatDate } from '@/lib/display-date';
import { employeesPath, w4ReviewsPath } from '@/lib/routes';
import { saveBlob } from '@/lib/save-blob';
import { formatCurrency } from '@/lib/utils';
import { formatW4RunSummary, w4ReviewFlags, w4ReviewUrgency } from '@/lib/w4-display';
import { guamToday } from '@/lib/tax-practice';
import { ApiError } from '@/services/api';
import { useScanDownload, useStepUpDownload } from '@/lib/useStepUpDownload';
import { w4ReviewsApiFor, type FormReviewAudience, type W4ReviewDetail, type W4ReviewRow, type W4ReviewTarget } from '@/services/w4-reviews';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';

const modeLabels = { paper: 'Paper', self_service: 'Self-service', assisted_in_person: 'Assisted in person' };
const modeLabel = (row: Pick<W4ReviewRow, 'signing_mode' | 'emailed_link'>) => (row.emailed_link ? 'Emailed link' : modeLabels[row.signing_mode]);
const reasonLabels: Record<string, string> = {
  employee_says_false: 'Employee said the information is false',
  identity_doubt: 'Signer identity could not be verified',
  not_current_edition: 'Form edition is out of date',
  lock_in_decrease: 'Form does not increase agency-required withholding',
  lock_in_release_requires_new_form: 'Form predates the agency release',
  other: 'Other',
};

const targetKey = (target: Pick<W4ReviewTarget, 'pay_date' | 'effective_on'>) =>
  `${target.pay_date || 'next'}:${target.effective_on}`;

const message = (error: unknown) => error instanceof Error ? error.message : 'The request could not be completed.';

/** Staff review W-4s through /admin; client managers through /client (onboarding slice 3). */
export function W4ReviewsPage({ audience = 'staff' }: { audience?: FormReviewAudience }) {
  const { companyId, reviewId } = useParams();
  const company = Number(companyId);
  return reviewId
    ? <PdfPreviewProvider key={`${companyId}:${reviewId}`}><Review audience={audience} companyId={company} id={Number(reviewId)} /></PdfPreviewProvider>
    : <Queue key={companyId} audience={audience} companyId={company} />;
}

function Queue({ audience, companyId }: { audience: FormReviewAudience; companyId: number }) {
  const firm = useFirmName();
  const [rows, setRows] = useState<W4ReviewRow[]>();
  const [error, setError] = useState('');
  useEffect(() => {
    const controller = new AbortController();
    void w4ReviewsApiFor(audience).list(companyId, controller.signal).then(({ data }) => {
      if (!controller.signal.aborted) setRows(data);
    }).catch((failure: unknown) => {
      if (!controller.signal.aborted) setError(message(failure));
    });
    return () => controller.abort();
  }, [audience, companyId]);

  return (
    <div>
      <Header
        title="W-4s to review"
        description={audience === 'client'
          ? `Review received forms in apply-by order. ${sentenceStart(firm)} sees every W-4 you apply before payroll.`
          : 'Review received forms in apply-by order.'}
      />
      <PageContainer className="space-y-5">
      <Link className="inline-block text-sm font-medium text-primary-700 underline" to={employeesPath(companyId)}>Back to Employees</Link>
      {error && <Alert tone="error">{error}</Alert>}
      {!rows && !error && <p role="status">Loading W-4 reviews…</p>}
      {rows?.length === 0 && <p className="rounded-xl border border-neutral-200 p-5 text-neutral-700">No W-4s are waiting for review.</p>}
      {rows?.map((row) => (
        <Card key={row.id}>
          <CardContent className="grid gap-4 p-4 sm:grid-cols-[minmax(0,1fr)_auto] sm:p-5">
            <div className="min-w-0">
              <Link className="inline-block break-words font-semibold text-primary-700 underline" to={w4ReviewsPath(companyId, row.id)}>{row.employee_name}</Link>
              <p className="mt-1 text-sm text-neutral-600">{row.company_name} · {modeLabel(row)} · Received {formatDate(row.received_on)}</p>
              {row.changes.length > 0 && <p className="mt-2 text-sm text-neutral-800">{row.changes.map((entry) => `${entry.label}: ${entry.before} → ${entry.after}`).join(' · ')}</p>}
              <Flags row={row} />
            </div>
            <div className="text-sm sm:text-right">
              <p className="font-semibold text-neutral-900">Apply by {row.apply_by?.pay_date ? formatDate(row.apply_by.pay_date) : `payroll paid on or after ${formatDate(row.due_on)}`}</p>
              <UrgencyBadge row={row} />
            </div>
          </CardContent>
        </Card>
      ))}
      </PageContainer>
    </div>
  );
}

/** Red only once the apply-by date is close or past; before that the next payroll is information. */
function UrgencyBadge({ row }: { row: W4ReviewRow }) {
  const urgency = w4ReviewUrgency(row, guamToday());
  if (!urgency) return null;
  return <Badge variant={urgency.variant} className="mt-1">{urgency.label}</Badge>;
}

// `locked` follows the selected payroll so the badge agrees with the lock-in grid.
function Flags({ row, locked }: { row: W4ReviewRow; locked?: boolean }) {
  const flags = w4ReviewFlags(row.flags, locked);
  if (!flags.length) return null;
  return <div className="mt-2 flex flex-wrap gap-2">{flags.map((flag) => <Badge key={flag} variant="warning">{flag}</Badge>)}</div>;
}

function Review({ audience, companyId, id }: { audience: FormReviewAudience; companyId: number; id: number }) {
  const firm = useFirmName();
  const reviewsApi = w4ReviewsApiFor(audience);
  const stepUpDownload = useStepUpDownload();
  const scans = useScanDownload(audience === 'client' ? 'client' : 'staff', companyId);
  const [review, setReview] = useState<W4ReviewDetail>();
  const [askingCopyReason, setAskingCopyReason] = useState(false);
  const [selectedKey, setSelectedKey] = useState('');
  const [confirmed, setConfirmed] = useState(false);
  const [invalidating, setInvalidating] = useState(false);
  const [reason, setReason] = useState('');
  const [note, setNote] = useState('');
  const [decision, setDecision] = useState<'apply' | 'invalid'>();
  const [copyBusy, setCopyBusy] = useState(false);
  const inFlight = useRef(false);
  const busy = Boolean(decision) || copyBusy;
  const [error, setError] = useState('');
  const [reload, setReload] = useState(0);
  const preview = useMountedPdfPreview();

  useEffect(() => {
    const controller = new AbortController();
    void w4ReviewsApiFor(audience).get(companyId, id, controller.signal).then(({ data }) => {
      if (controller.signal.aborted) return;
      setReview(data);
      const first = data.timing.targets.find((target) => target.effective_on === data.timing.default_effective_on
        && target.pay_date === data.timing.default_pay_date) || data.timing.targets[0];
      setSelectedKey(first ? targetKey(first) : '');
      setConfirmed(false);
    }).catch((failure: unknown) => {
      if (!controller.signal.aborted) setError(message(failure));
    });
    return () => controller.abort();
  }, [audience, companyId, id, reload]);

  const target = review?.status === 'pending'
    ? review.timing.targets.find((choice) => targetKey(choice) === selectedKey)
    : undefined;
  const lockInGrid = target ? target.lock_in_grid : review?.lock_in_grid;

  async function decide(action: 'apply' | 'invalid') {
    if (inFlight.current || (action === 'apply' && !target)) return;
    inFlight.current = true;
    setError('');
    setDecision(action);
    try {
      const { data } = action === 'apply' && target
        ? await reviewsApi.apply(companyId, id, target, confirmed)
        : await reviewsApi.invalid(companyId, id, reason, note.trim());
      setReview(data);
      setInvalidating(false);
    } catch (failure) {
      setError(message(failure));
      if (failure instanceof ApiError && failure.status === 409) setReload((value) => value + 1);
    } finally {
      inFlight.current = false;
      setDecision(undefined);
    }
  }

  async function openCopy(copy: 'masked' | 'agency', uploadId?: number, copyReason?: string) {
    if (!review || inFlight.current) return;
    inFlight.current = true;
    setError('');
    setCopyBusy(true);
    try {
      if (uploadId) {
        const result = await scans.download(review.employee_id, uploadId);
        if (result) saveBlob(result.blob, result.filename || 'signed-form-w4');
      } else if (copy === 'agency') {
        const { path, request } = reviewsApi.agencyCopyRequest(id, copyReason);
        const result = await stepUpDownload(companyId, path, request);
        saveBlob(result.blob, result.filename || 'form-w4-tax-agency.pdf');
        setAskingCopyReason(false);
      } else {
        const result = await reviewsApi.maskedCopy(companyId, id);
        preview({ blob: result.blob, filename: result.filename || 'form-w4-masked.pdf', title: 'Masked Form W-4' });
      }
    } catch (failure) {
      setError(message(failure));
    } finally {
      inFlight.current = false;
      setCopyBusy(false);
    }
  }

  const statusCopy = review?.status === 'approved' ? 'W-4 applied'
    : review?.status === 'rejected' ? 'W-4 marked invalid'
      : review?.status === 'superseded' ? 'This W-4 was replaced by a newer submission.' : '';

  return (
    <div>
      <Header title={review?.employee_name || 'Review Form W-4'} description={review?.company_name} />
      <PageContainer className="space-y-5">
      <Link className="inline-block text-sm font-medium text-primary-700 underline" to={w4ReviewsPath(companyId)}>Back to W-4 reviews</Link>
      {error && <Alert tone="error">{error}</Alert>}
      {!review && !error && <p role="status">Loading W-4 review…</p>}
      {statusCopy && <p role="status" className="rounded-xl border border-neutral-200 bg-neutral-50 p-4 font-semibold">{statusCopy}</p>}
      {review && <>
        <Card>
          <CardHeader><CardTitle>Form W-4 ({review.form_year})</CardTitle></CardHeader>
          <CardContent>
            <p className="text-sm text-neutral-700">{modeLabel(review)} · Signed {formatDate(review.signed_on)} · Received {formatDate(review.received_on)}</p>
            {review.assisted_details && (
              <div className="mt-3 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-800">
                <p className="font-semibold text-neutral-900">Assisted in-person verification</p>
                <p className="mt-1">
                  Facilitated by {review.assisted_details.facilitator_name || 'Unknown'} ({review.assisted_details.facilitator_role === 'cornerstone_staff' ? `Staff at ${firm}` : 'Client manager'})
                  {' · '}ID checked: {review.assisted_details.assisted_id_type_label || review.assisted_details.assisted_id_type}
                </p>
              </div>
            )}
            {review.status === 'pending' && !review.can_review && review.assisted_details && (
              <Alert tone="info" className="mt-3">
                You facilitated this assisted W-4 signing, so a different reviewer at {firm} must review and apply it.
              </Alert>
            )}
            {review.status === 'pending' && review.can_review && review.can_apply === false && review.apply_blocked_reason && (
              <Alert tone="info" className="mt-3">
                {review.apply_blocked_reason} You can still open it, or mark it invalid if something is wrong.
              </Alert>
            )}
            {review.original_location && <p className="mt-2 break-words text-sm text-neutral-700">{review.original_location}</p>}
            <Flags row={review} locked={Boolean(lockInGrid)} />
            {review.rejection && <p className="mt-2 break-words text-sm">{reasonLabels[review.rejection.reason]}{review.rejection.note && ` · ${review.rejection.note}`}</p>}
            <div className="mt-4 flex flex-wrap gap-2">
              <Button variant="outline" disabled={busy} onClick={() => void openCopy('masked')}>View masked W-4</Button>
              {review.can_download_scan !== false && review.scan_upload_ids.map((scan, index) => (
                <Button key={scan} variant="outline" disabled={busy} onClick={() => void openCopy('masked', scan)}>
                  Download signed original{review.scan_upload_ids.length > 1 && ` ${index + 1}`}
                </Button>
              ))}
              {review.can_download_agency_copy && (
                <Button variant="outline" disabled={busy} onClick={() => (audience === 'client' ? setAskingCopyReason(true) : void openCopy('agency'))}>
                  Copy for tax agency
                </Button>
              )}
            </div>
            {scans.reasonPrompt && <div className="mt-4">{scans.reasonPrompt}</div>}
            {askingCopyReason && (
              <div className="mt-4">
                <FullCopyReasonForm busy={copyBusy} onCancel={() => setAskingCopyReason(false)} onSubmit={(copyReason) => void openCopy('agency', undefined, copyReason)} />
              </div>
            )}
          </CardContent>
        </Card>
        {review.status === 'pending' && (
          <Card>
            <CardHeader><CardTitle>Payroll timing</CardTitle></CardHeader>
            <CardContent className="space-y-4">
              <p className="text-sm text-neutral-700">Apply by {review.apply_by?.pay_date ? formatDate(review.apply_by.pay_date) : `payroll paid on or after ${formatDate(review.due_on)}`}.</p>
              {lockInGrid && <W4ComparisonGrid grid={lockInGrid} candidate="Submitted W-4" />}
              {review.timing.conflict && <Alert tone="warning">{review.timing.conflict.message}</Alert>}
              {review.timing.targets.length === 0 && !review.timing.conflict && (
                <Alert tone="warning" role="alert">{review.timing.unavailable_reason || 'There is no eligible payroll for this form. Check the pay dates or ask for a corrected W-4.'}</Alert>
              )}
              {review.timing.targets.length > 0 && <fieldset className="space-y-2" disabled={busy}>
                <legend className="mb-2 text-sm font-semibold">Starting payroll</legend>
                {review.timing.targets.map((choice) => (
                  <label key={targetKey(choice)} className="flex cursor-pointer items-start gap-3 rounded-xl border border-neutral-200 p-3 text-sm">
                    <input className="mt-1" type="radio" name="starting-payroll" checked={selectedKey === targetKey(choice)}
                      onChange={() => { setSelectedKey(targetKey(choice)); setConfirmed(false); }} />
                    <span className="min-w-0">
                      <strong>{choice.pay_date ? formatDate(choice.pay_date) : 'Next payroll you create'}</strong>
                      {choice.runs.map((run) => <span className="block text-neutral-700" key={run.id ?? `${run.start_date}:${run.run_purpose}`}>
                        {formatW4RunSummary(run)}
                      </span>)}
                      {choice.recalculation_needed && <span className="block font-medium text-amber-800">Recalculation needed</span>}
                      {choice.late && <span className="block font-medium text-amber-800">Late application after committed payroll</span>}
                    </span>
                  </label>
                ))}
              </fieldset>}
            </CardContent>
          </Card>
        )}
        <Card>
          <CardHeader><CardTitle>Withholding comparison</CardTitle></CardHeader>
          <CardContent className="space-y-3">
            <p className="text-sm text-neutral-700">Current withholding → Submitted W-4</p>
            <dl className="grid gap-2 text-sm sm:grid-cols-2">
              {(target?.changes ?? review.comparison ?? review.changes).map((change) => <div key={change.label} className="rounded-lg bg-neutral-50 p-3">
                <dt className="font-medium">{change.label}</dt>
                <dd>{change.before} → {change.after}</dd>
              </div>)}
            </dl>
            {target && ('unavailable' in target.withholding_preview
              ? <p className="text-sm text-neutral-700">{target.withholding_preview.unavailable}</p>
              : <p className="text-sm text-neutral-700">Estimated tax per check {formatCurrency(target.withholding_preview.before)} → {formatCurrency(target.withholding_preview.after)} on {formatCurrency(target.withholding_preview.gross)} gross pay.</p>)}
            {target?.needs_confirmation && review.can_review && (
              <label className="flex gap-2 text-sm"><input type="checkbox" checked={confirmed} disabled={busy} onChange={(event) => setConfirmed(event.target.checked)} />
                Withholding changed after receipt. I reviewed the current election and the submitted W-4.</label>
            )}
          </CardContent>
        </Card>
        {review.can_review && <Card><CardContent className="space-y-4 p-4 sm:p-6">
          {invalidating ? (
            <form className="space-y-3" onSubmit={(event) => { event.preventDefault(); void decide('invalid'); }}>
              <Select id="w4-invalid-reason" label="Reason" value={reason} onChange={(event) => setReason(event.target.value)} required
                options={[ { value: '', label: 'Choose a reason' }, ...Object.entries(reasonLabels)
                  .map(([value, label]) => ({ value, label })) ]} />
              <label className="block text-sm font-medium" htmlFor="w4-invalid-note">{audience === 'client' ? 'Note' : 'Staff note'} {reason === 'other' ? '(required)' : '(optional)'}</label>
              <textarea id="w4-invalid-note" className="w-full rounded-lg border border-neutral-300 p-2" value={note} onChange={(event) => setNote(event.target.value)}
                maxLength={500} required={reason === 'other'} />
              <div className="flex flex-wrap gap-2">
                <Button type="submit" variant="danger" disabled={busy || !reason || (reason === 'other' && !note.trim())}>{decision === 'invalid' ? 'Saving…' : 'Confirm invalid'}</Button>
                <Button type="button" variant="outline" disabled={busy} onClick={() => setInvalidating(false)}>Cancel</Button>
              </div>
            </form>
          ) : (
            <div className="flex flex-wrap gap-2">
              {review.can_apply !== false && (
                <Button disabled={busy || !target || (target.needs_confirmation && !confirmed)} onClick={() => void decide('apply')}>
                  {decision === 'apply' ? 'Applying…' : target ? `Apply starting ${target.pay_date ? formatDate(target.pay_date) : 'next payroll'}` : 'Apply W-4'}
                </Button>
              )}
              <Button variant="outline" disabled={busy} onClick={() => setInvalidating(true)}>Treat as invalid</Button>
            </div>
          )}
        </CardContent></Card>}
      </>}
      </PageContainer>
    </div>
  );
}
