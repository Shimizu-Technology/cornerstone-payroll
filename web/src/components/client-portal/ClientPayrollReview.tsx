import { useEffect, useRef, useState } from 'react';
import { Link } from 'react-router';
import { useRunWithFeedback } from '@/components/ui/run-with-feedback';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Textarea } from '@/components/ui/textarea';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { PdfPreview, type PdfArtifact } from '@/components/documents/PdfPreview';
import { clientPayPeriodsApi } from '@/services/api';
import { formatDate, formatGuam } from '@/lib/payrollSubmissionFormat';
import type { PayPeriod } from '@/types';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { apiErrorCode } from '@/lib/api-error-code';
import { hasOpenChangeRequest } from '@/lib/payrollClientCommitReason';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { useMessageFirmBlock } from '@/hooks/useMessageFirmBlock';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { useSupportSession } from '@/lib/support-session';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { guamToday } from '@/lib/tax-practice';
import { ViewOnlyNotice } from './ViewOnlyNotice';
import { WhoToCall } from './WhoToCall';

// Answers to a take-back that say where the request stands now; the page
// reloads after each so it shows that.
const TAKE_BACK_ANSWERS = new Set(['change_already_started', 'change_request_taken_back', 'payroll_already_approved',
  'payroll_finalized', 'no_change_request']);

const REVIEW_STATUS: Record<string, string> = {
  pending: 'Waiting for approval',
  approved: 'Approved',
  changes_requested: 'Change asked for',
  superseded: 'No longer current',
};

/**
 * The client's draft of a payroll: view it, then approve it or ask for a
 * change. questionHref is where a question about this payday goes (its
 * conversation in Messages); asking one doesn't stop the client approving.
 */
export function ClientPayrollReview({ payPeriod, companyId, onDone, questionHref = '/messages' }: {
  payPeriod: PayPeriod; companyId: number; onDone: () => Promise<void>; questionHref?: string;
}) {
  const firm = useFirmName();
  const Firm = sentenceStart(firm);
  const timeChangedMessage = `Employee time changed after this payroll was prepared. ${Firm} needs to recheck the updated time before you can approve it.`;
  const viewOnly = useClientViewOnly();
  // The decision is the client's own: nobody gives it for them under Sign in as.
  const supportSession = useSupportSession();
  const messageBlocked = useMessageFirmBlock();
  const run = useRunWithFeedback();
  const active = useRef(true);
  useEffect(() => { active.current = true; return () => { active.current = false; }; }, []);
  const [note, setNote] = useState('');
  const [confirmed, setConfirmed] = useState(false);
  // Approve tapped before the box: say what to do and move to the box.
  const [boxNeeded, setBoxNeeded] = useState(false);
  const confirmBox = useRef<HTMLInputElement>(null);
  const [confirmTakeBack, setConfirmTakeBack] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [artifact, setArtifact] = useState<PdfArtifact | null>(null);
  const review = payPeriod.payroll_review;
  const canReview = payPeriod.status === 'approved' && !!review?.published_at;
  const userId = useOptionalAuth()?.user?.id;
  // Approved, not final yet: the firm is finishing it.
  const approved = canReview && review?.status === 'approved';
  const firmApproved = review?.approval_method === 'cornerstone_override';
  // "You approved" only when it was this person, never for the firm's approval.
  const youApproved = approved && !firmApproved && userId != null && review?.approved_by_id === userId;
  const approvedLine = firmApproved
    ? `${Firm} approved this payroll for you.`
    : youApproved
    ? 'You approved this payroll.'
    : `${review?.approved_by_name || 'Someone at your company'} approved this payroll.`;
  // No "before the payday" once the payday is here.
  const paydayAhead = !!payPeriod.pay_date && payPeriod.pay_date > guamToday();
  const finalCopyWhen = `The final copy shows on this page when ${firm} finishes it${paydayAhead ? `, before the ${formatDate(payPeriod.pay_date)} payday` : ''}.`;
  const approvedCopy = youApproved ? 'the copy you approved' : 'the approved copy';
  // The server's flag is already false for a Client viewer; this keeps the
  // controls hidden even if a stale payload says otherwise.
  const decisionOpen = !viewOnly && canReview && review?.status === 'pending' && payPeriod.can_decide_payroll_review === true;
  const canDecide = decisionOpen && !supportSession;
  const openRequest = canReview && hasOpenChangeRequest(review);
  // Taking a request back is the client's own decision too.
  const takeBackOpen = !viewOnly && openRequest && payPeriod.can_take_back_change_request === true;
  const canTakeBack = takeBackOpen && !supportSession;

  const handleFailure = async (cause: unknown, fallback: string) => {
    if (!active.current) return;
    const code = apiErrorCode(cause);
    // Employee time changed after Cornerstone prepared this payroll. Cornerstone
    // rechecks it; reloading here would only show the same preview again.
    if (code === 'payroll_time_changed') {
      setConfirmed(false);
      setError(cause instanceof Error && cause.message ? cause.message : timeChangedMessage);
      return;
    }
    const stale = code === 'stale_payroll_review_revision';
    if (stale) {
      setConfirmed(false); setArtifact(null);
      setError('This payroll was updated. Look over the latest draft.');
      try { await onDone(); } catch { /* Keep the recovery message if reload fails. */ }
    } else setError(cause instanceof Error ? cause.message : fallback);
  };
  useEffect(() => { setConfirmed(false); setBoxNeeded(false); setConfirmTakeBack(false); setArtifact(null); }, [review?.id]);

  const preview = async (view: boolean, allStubs = false) => {
    if (!review) return;
    setBusy(true); setError(null);
    try {
      const file = allStubs
        ? await clientPayPeriodsApi.previewPdf(payPeriod.id, companyId, review.id, 'all_stubs')
        : await clientPayPeriodsApi.previewPdf(payPeriod.id, companyId, review.id);
      const filename = file.filename || `Payroll_PREVIEW_rev${review.revision}.pdf`;
      if (view) setArtifact(approved
        ? { blob: file.blob, filename, title: youApproved ? 'The payroll you approved' : 'The approved payroll', note: `It says PREVIEW until ${firm} finishes it. ${finalCopyWhen}` }
        : { blob: file.blob, filename, title: 'Draft payroll', note: review.published_at ? `Shared ${formatGuam(review.published_at)}. Not final yet.` : 'Not final yet.' });
      else {
        const url = URL.createObjectURL(file.blob);
        const anchor = document.createElement('a'); anchor.href = url; anchor.download = filename;
        document.body.appendChild(anchor); anchor.click(); anchor.remove();
        window.setTimeout(() => URL.revokeObjectURL(url), 1000);
      }
    } catch (cause) { await handleFailure(cause, 'Could not open the draft. Try again.'); }
    finally { setBusy(false); }
  };
  const decide = async (approve: boolean) => {
    if (!review || !canDecide || (approve ? !confirmed : !note.trim())) return;
    setBusy(true); setError(null);
    // The decision is saved before the page reloads; a failed reload is a warning, not a failed decision.
    const outcome = await run(async () => {
      if (approve) await clientPayPeriodsApi.approveReview(payPeriod.id, companyId, {
        revision_id: review.id, acknowledgement: review.acknowledgement, notes: note.trim() || undefined,
      });
      else await clientPayPeriodsApi.requestChanges(payPeriod.id, companyId, { revision_id: review.id, note: note.trim() });
    }, {
      success: approve
        ? `Payroll approved. ${Firm} has your approval.`
        : `Sent. ${Firm} is working on your change.`,
      error: 'Could not send your decision. Your note is still here.',
      silent: () => true,
      refresh: async () => {
        if (!active.current) return;
        setConfirmed(false); setNote(''); await onDone();
      },
    });
    if (!outcome.ok) await handleFailure(outcome.error, 'Could not send your decision. Your note is still here.');
    setBusy(false);
  };
  const takeBack = async (): Promise<void> => {
    if (!review || !canTakeBack) return;
    setBusy(true); setError(null);
    const outcome = await run(async () => {
      await clientPayPeriodsApi.takeBackChangeRequest(payPeriod.id, companyId, { revision_id: review.id });
    }, {
      success: 'Request taken back. You can approve this payroll or ask for a change again.',
      error: 'Could not take back your request. Try again.',
      silent: () => true,
      refresh: async () => {
        if (!active.current) return;
        setConfirmTakeBack(false); await onDone();
      },
    });
    if (!outcome.ok && active.current) {
      setConfirmTakeBack(false);
      // Where the request stands now (the firm started, a newer draft, already
      // taken back, approved or finished): say so and show it.
      const code = apiErrorCode(outcome.error);
      if (code && TAKE_BACK_ANSWERS.has(code)) {
        setError(outcome.error instanceof Error && outcome.error.message ? outcome.error.message : 'Your request changed. See where it stands below.');
        try { await onDone(); } catch { /* Keep the message if reload fails. */ }
      } else await handleFailure(outcome.error, 'Could not take back your request. Try again.');
    }
    setBusy(false);
  };
  if (payPeriod.client_payroll_approval_required === false || (!review?.published_at && !payPeriod.payroll_review_history?.length)) return null;
  const decisionNotificationCopy = review?.notification_status === 'sent'
    ? `${Firm} was notified by email.`
    // A queued email can still be held back, so only the saved decision is promised.
    : `Recorded. ${Firm} has it.`;
  return <Card className="border-primary-200">
    <CardContent className="space-y-4 pt-6 [&_button]:min-h-11">
      <div>
        <h2 className="text-xl font-semibold text-neutral-950">{youApproved ? 'Payroll you approved' : approved ? 'Approved payroll' : 'Draft payroll'}</h2>
        <p className="mt-1 text-sm text-neutral-700">{approved
          ? `${approvedLine} ${Firm} is finishing it. ${finalCopyWhen}`
          : canReview
          ? `${review?.published_at ? `Shared ${formatGuam(review.published_at)}. ` : ''}${canDecide ? 'Look it over, then approve it or ask for a change.' : 'Not final yet.'}`
          : 'This draft is closed. See what happened so far below.'}</p>
      </div>
      {canReview && <>
        <div className="flex flex-wrap gap-3">
          <Button variant="outline" disabled={busy} onClick={() => void preview(true)}>{approved ? `View ${approvedCopy}` : 'View draft'}</Button>
          <Button variant="outline" disabled={busy} onClick={() => void preview(false)}>{approved ? `Download ${approvedCopy}` : 'Download draft'}</Button>
        </div>
        <p className="text-sm text-neutral-600">{approved
          ? `This copy says PREVIEW until ${firm} finishes the payroll. It shows the paper checks, plus pay stubs for people paid by bank deposit.`
          : 'The draft shows the paper checks, plus pay stubs for people paid by bank deposit.'}</p>
        <Button variant="outline" className="h-auto whitespace-normal text-left" disabled={busy} onClick={() => void preview(false, true)}>All pay stubs (including paper-check employees)</Button>
      </>}
      {review?.approval_method === 'cornerstone_override' && <div role="status" className="text-success-800">
        <p className="font-semibold">Approved by {firm} on your behalf</p>
        <p className="whitespace-pre-wrap break-words">{review.override_reason}</p>
        {review.notification_status && <p>{decisionNotificationCopy}</p>}
      </div>}
      {review?.status === 'approved' && review.approval_method !== 'cornerstone_override' && <p role="status" className="font-semibold text-success-800">Approved by {review.approved_by_name}. {decisionNotificationCopy}</p>}
      {review && hasOpenChangeRequest(review) && <div role="status" className="space-y-2 rounded-lg bg-warning-50 p-4 text-warning-950">
        <p className="font-semibold">You asked for a change. {Firm} is working on it. This payroll isn’t approved yet.</p>
        <p className="whitespace-pre-wrap break-words">“{review.change_request_note}”</p>
        <p className="text-sm">Asked by {review.changes_requested_by_name}{review.changes_requested_at ? `, ${formatGuam(review.changes_requested_at)}` : ''}. {decisionNotificationCopy} You don’t need to send your files again. {Firm} will share a new draft for you to look over.</p>
        {canTakeBack && !confirmTakeBack && <Button variant="outline" className="bg-white" disabled={busy} onClick={() => setConfirmTakeBack(true)}>Take back my request</Button>}
        {canTakeBack && confirmTakeBack && <div className="space-y-3 rounded-lg border border-warning-200 bg-white p-4 text-neutral-900">
          <p className="font-semibold">Take back your request?</p>
          <p className="text-sm">{Firm} won’t make this change. This same draft comes back to you, and you can approve it or ask for a change again.</p>
          <div className="flex flex-col gap-3 sm:flex-row">
            <Button disabled={busy} onClick={() => void takeBack()}>Take back my request</Button>
            <Button variant="outline" disabled={busy} onClick={() => setConfirmTakeBack(false)}>Keep my request</Button>
          </div>
        </div>}
      </div>}
      {takeBackOpen && supportSession && <SupportSessionNote className="max-w-3xl" />}
      {viewOnly && openRequest && <ViewOnlyNotice className="max-w-3xl" does="can take back this request" />}
      {canReview && review?.status === 'pending' && !openRequest && payPeriod.waiting_on_firm === true && <div role="status" className="max-w-3xl space-y-1 rounded-lg bg-warning-50 p-4 text-warning-950">
        <p className="font-semibold">{Firm} needs to check this payroll again before you can approve it.</p>
        <p className="text-sm">{Firm} is on it. You don’t need to do anything yet.</p>
      </div>}
      {canDecide && <div className="max-w-3xl space-y-4">
        <label className="block text-sm font-medium" htmlFor="review-note">Note for {firm} (needed to request changes)</label>
        <Textarea id="review-note" value={note} onChange={event => setNote(event.target.value)} maxLength={2000} disabled={busy} />
        {/* The server keeps its own fixed approval wording as the record; this is the plain sentence people agree to. */}
        <label className={`flex items-start gap-3 rounded-lg text-sm leading-6${boxNeeded ? ' bg-warning-50 p-2 ring-2 ring-warning-400' : ''}`}>
          <input ref={confirmBox} type="checkbox" className="mt-1 h-5 w-5 shrink-0" checked={confirmed}
            aria-describedby={boxNeeded ? 'approve-box-needed' : undefined}
            onChange={event => { setConfirmed(event.target.checked); if (event.target.checked) setBoxNeeded(false); }} disabled={busy} />
          <span>I looked over this payroll and approve it.</span>
        </label>
        {boxNeeded && <p id="approve-box-needed" role="alert" className="text-sm font-semibold text-warning-900">Check the box above first, then tap Approve this payroll.</p>}
        <div className="flex flex-col gap-3 sm:flex-row sm:items-center">
          <Button disabled={busy} onClick={() => {
            if (!confirmed) {
              setBoxNeeded(true);
              confirmBox.current?.scrollIntoView?.({ block: 'center' });
              confirmBox.current?.focus();
              return;
            }
            void decide(true);
          }}>Approve this payroll</Button>
          <Button variant="outline" disabled={busy || !note.trim()} onClick={() => void decide(false)}>Request changes</Button>
          {!messageBlocked && <p className="text-sm text-neutral-700">Just have a question? <Link className="font-semibold text-primary-800 underline" to={questionHref}>Send a message</Link>. You can still approve.</p>}
        </div>
        {messageBlocked && <WhoToCall question="Just have a question? You can still approve." />}
      </div>}
      {decisionOpen && supportSession && <SupportSessionNote className="max-w-3xl" />}
      {viewOnly && canReview && review?.status === 'pending' && <div className="max-w-3xl space-y-3">
        <ViewOnlyNotice does="approves this payroll or asks for a change" />
        {messageBlocked
          ? <WhoToCall question="Questions about this draft?" />
          : <p className="text-sm text-neutral-700">Have a question about this draft? <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={questionHref}>Send {firm} a message</Link></p>}
      </div>}
      {error && <ActionFeedback tone="error" message={error} />}
      {!!payPeriod.payroll_review_history?.length && <details>
        <summary className="min-h-11 cursor-pointer py-3 font-semibold">What happened so far</summary>
        <ol className="space-y-4">
          {payPeriod.payroll_review_history.map(entry => <li key={entry.id} className="space-y-1 border-t border-neutral-200 pt-3 text-sm">
            <p className="font-semibold">{entry.published_at ? `Draft shared ${formatGuam(entry.published_at)}` : 'Draft'} · {entry.change_request_withdrawn_at ? 'Request taken back' : REVIEW_STATUS[entry.status] ?? entry.status.replace('_', ' ')}</p>
            {entry.approved_at && <p>{entry.approval_method === 'cornerstone_override' ? `Approved by ${firm} on your behalf` : `Approved by ${entry.approved_by_name}`} · {formatGuam(entry.approved_at)}</p>}
            {entry.override_reason && <p className="whitespace-pre-wrap break-words">{entry.override_reason}</p>}
            {entry.approval_notes && <p className="whitespace-pre-wrap break-words">{entry.approval_notes}</p>}
            {entry.changes_requested_at && <p>Change asked for by {entry.changes_requested_by_name} · {formatGuam(entry.changes_requested_at)}</p>}
            {entry.change_request_note && <p className="whitespace-pre-wrap break-words">{entry.change_request_note}</p>}
            {entry.change_request_withdrawn_at && <p>Taken back by {entry.change_request_withdrawn_by_name} · {formatGuam(entry.change_request_withdrawn_at)}. The same draft came back for approval.</p>}
            {entry.supersession_reason && !entry.change_request_withdrawn_at && <p>{entry.supersession_reason}</p>}
          </li>)}
        </ol>
      </details>}
      <PdfPreview artifact={artifact} onClose={() => setArtifact(null)} />
    </CardContent>
  </Card>;
}
