import { clientPeriodState, nothingOwedForPayday, paydayIsFinished } from '@/lib/clientPeriodState';
import { useFeedback } from '@/components/ui/action-feedback';
import { payRunPath } from '@/lib/routes';
import { ApiError } from '@/services/api';
import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Link, useNavigate, useParams, useSearchParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { InboxReturnLink } from '@/components/client-portal/InboxReturnLink';
import { useCompany } from '@/contexts/CompanyContext';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { NoSendByDaysNote } from '@/components/client-portal/NoSendByDaysNote';
import { FileRow, RevisionCard } from '@/components/payroll-submissions/PeriodParts';
import { formatDateRange } from '@/lib/display-date';
import { sameEntry } from '@/lib/payrollEntryRow';
import { hasPortalSubmittableAdapter } from '@/lib/importSources';
import { formatDate, formatGuam, statusVariant } from '@/lib/payrollSubmissionFormat';
import { BlankSheetLinks } from '@/components/payroll-submissions/BlankSheetLinks';
import { SubmissionForm, type EditRequest, type ReplaceRequest } from '@/components/payroll-submissions/SubmissionForm';
import { HandChanges } from '@/components/payroll-submissions/HandChanges';
import { StillNeeded } from '@/components/payroll-submissions/StillNeeded';
import { PortalImportAction } from '@/components/payroll-submissions/PortalImportAction';
import { PeriodConversation } from '@/components/payroll-submissions/PeriodConversation';
import { FirmDeadlineOverrideForm, FirmScheduleDatesList } from '@/components/payroll/FirmSchedule';
import { UnsavedPayrollChangesGuard, type AddressMove } from '@/components/routing/UnsavedPayrollChangesGuard';
import { useOptionalSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { canWriteCompany } from '@/lib/company-write-access';
import { adminPayrollSubmissionsApi, clientPayrollSubmissionsApi, type ChangeRow, type PeriodDetail, type SubmissionDraft } from '@/services/payrollSubmissions';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { useMessageFirmBlock } from '@/hooks/useMessageFirmBlock';
import { WhoToCall } from '@/components/client-portal/WhoToCall';

const UNSAVED_PERIOD_MESSAGE = 'What you typed or chose on this pay period is not saved or sent yet. Leave without saving?';

type Audience = 'client' | 'staff';

// What the client sees right after sending. Says only what the app knows:
// the files went, and the firm confirms receipt later.
function submissionReceipt(detail: PeriodDetail, firm: string, notices: string[] = []): string {
  const sent = detail.submissions.find(row => row.current);
  const changed = sent?.changes.filter(row => !row.skipped && !row.later).length || 0;
  const later = sent?.changes.filter(row => row.later).length || 0;
  const skipped = sent?.changes.filter(row => row.skipped).length || 0;
  const descriptor = detail.intake_descriptor;
  const head = `Sent${sent ? ` ${formatGuam(sent.submitted_at)}` : ''}. ${sentenceStart(firm)} will confirm here when they have your files.`;
  const changes = `${changed ? `${changed} ${changed === 1 ? 'change' : 'changes'}` : 'Nothing else changed'}${skipped ? ` · ${skipped} skipped this payday` : ''}${later ? ` · ${later} still to send` : ''}`;
  if (descriptor?.key === 'cornerstone_workbook' && sent?.documents.some(doc => doc.role !== 'attachment')) {
    // A notice means a check (the workweek) is left for the firm to do by hand.
    const checked = notices.length ? notices.join(' ') : 'Your hours workbook passed the checks.';
    return `${head} ${checked} Need to fix something? Use Replace or Send an update. · ${changes}`;
  }
  if (descriptor && descriptor.key !== 'mosa_revel') {
    const fileLabel = descriptor.label || 'Payroll files';
    const hasFiles = Boolean(sent?.documents.some(doc => doc.role !== 'attachment'));
    return `${head} ${fileLabel} ${hasFiles ? '✓' : 'not included'} · ${changes}`;
  }
  const workbook = sent?.workbook_choice === 'none' ? 'No tips or loans'
    : sent?.changes_link_url ? 'Link sent'
    : sent?.documents.some(doc => doc.role === 'changes_workbook') ? 'Tips & loans Excel file ✓' : 'Tips & loans Excel file not included';
  return `${head} Hours report ✓ · ${workbook} · ${changes}`;
}

function DraftFiles({ draft, api, audience }: { draft: SubmissionDraft; api: typeof clientPayrollSubmissionsApi | typeof adminPayrollSubmissionsApi; audience: Audience }) {
  return <ul className="divide-y divide-neutral-100">
    {draft.paycheck_document && <FileRow label="Draft paychecks" document={draft.paycheck_document} api={api} audience={audience} />}
    {draft.direct_deposit_document && <FileRow label="Draft direct deposits" document={draft.direct_deposit_document} api={api} audience={audience} />}
  </ul>;
}

function StaffActions({ period, onDone, mode = 'draft', busy, setBusy }: { mode?: 'status' | 'draft'; period: PeriodDetail; onDone: (detail: PeriodDetail) => void; busy: boolean; setBusy: (busy: boolean) => void }) {
  const api = adminPayrollSubmissionsApi;
  const { notify } = useFeedback();
  const current = period.submissions.find(s => s.current);
  const can = (action: string) => period.allowed_actions.includes(action as never);
  const run = async (work: () => Promise<{ data: PeriodDetail }>, success: string) => {
    setBusy(true);
    try { onDone((await work()).data); notify({ tone: 'success', message: success }); } catch (err) { notify({ tone: 'error', message: err instanceof Error ? err.message : 'That did not save. Try again.' }); } finally { setBusy(false); }
  };
  return <div className="space-y-4">
    {mode === 'status' && can('acknowledge') && current && <div className="space-y-2">
      <Button type="button" wrap className="max-w-full text-left" disabled={busy} onClick={() => void run(() => api.acknowledge(period.ref, current.id), 'The client can see that you have their files.')}>{`Tell the client we have their files (sent ${formatGuam(current.submitted_at)})`}</Button>
      <p className="text-sm text-neutral-600">This only tells the client. Using the files in the payroll is a separate step.</p>
    </div>}
    {mode === 'status' && can('start_review') && <Button type="button" variant="outline" disabled={busy} onClick={() => void run(() => api.startReview(period.ref), 'Review started. The client sees this period as in review.')}>Start review</Button>}
  </div>;
}

export function PayrollPeriodPage({ audience }: { audience: Audience }): ReactElement {
  const { ref = '', companyId } = useParams();
  const navigate = useNavigate();
  const [searchParams] = useSearchParams();
  const inbox = searchParams.get('inbox');
  const hasInboxReturn = Boolean(inbox && /^\/app\/client-inbox(?:\?|$)/.test(inbox));
  const { activeCompanyId, activeCompany } = useCompany();
  const clientViewOnly = useClientViewOnly();
  const viewOnly = audience === 'client' && clientViewOnly;
  const messageBlocked = useMessageFirmBlock();
  const api = audience === 'client' ? clientPayrollSubmissionsApi : adminPayrollSubmissionsApi;
  const [period, setPeriod] = useState<PeriodDetail | null>(null);
  const [error, setError] = useState<string | null>(null);
  // An open update belongs to one payday and the files it changes; moving to
  // another payday, or newer files arriving, closes it. replace is the latest
  // Replace pressed in it, and edit the latest Edit on a sent change.
  const editingFor = period ? `${period.start_date}_${period.end_date}:${period.submissions.find(s => s.current)?.id ?? ''}` : null;
  const [editing, setEditing] = useState<{ belongsTo: string | null; replace?: ReplaceRequest; edit?: EditRequest } | null>(null);
  // While drawing, not in an effect: an effect runs a moment after the page
  // appears, and would close a form the person had already opened.
  if (editing && editing.belongsTo !== editingFor) setEditing(null);
  const firm = useFirmName();
  const [notice, setNotice] = useState<string | null>(null);
  // While the form sends, the Replace buttons above it are held too.
  const [formBusy, setFormBusy] = useState(false);
  const [answerBusy, setAnswerBusy] = useState(false);
  // After a send the form closes; focus goes to the receipt, or to what was sent.
  const [sentCount, setSentCount] = useState(0);
  const noticeRef = useRef<HTMLParagraphElement>(null);
  const revisionsHeadingRef = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    if (!sentCount) return;
    (noticeRef.current || revisionsHeadingRef.current)?.focus();
  }, [sentCount]);
  const [staffBusy, setStaffBusy] = useState(false);
  const hasConfigurationAccess = useOptionalSelectedCompanyCapability('manage_client_configuration');
  const canSetFirmDates = audience === 'staff' && hasConfigurationAccess && canWriteCompany(activeCompany, 'manage_client_configuration');
  // A company in the address (an emailed link) keeps the page on that company.
  const listPath = audience === 'client'
    ? (companyId ? `/companies/${companyId}/payroll-files` : '/payroll-files')
    : companyId ? `/companies/${companyId}/payroll-submissions` : '/settings/payroll-submissions';

  const addressMove = useRef<AddressMove | null>(null);
  const accept = useCallback((detail: PeriodDetail) => {
    setPeriod(detail);
    // A saved period gets a stable id; keep the address on it so reloads land here.
    if (detail.id && String(detail.id) !== ref) {
      // Still this page: anything typed in it stays, so the guard doesn't ask.
      addressMove.current = { from: `${listPath}/${ref}`, to: `${listPath}/${detail.id}` };
      void navigate(`${listPath}/${detail.id}${window.location.search}`, { replace: true });
      // The guard answers during navigate, so the exception ends with this move.
      addressMove.current = null;
    }
  }, [listPath, navigate, ref]);
  const load = useCallback(async () => {
    try { setError(null); accept((await api.get(ref)).data); } catch (err) { setError(err instanceof Error ? err.message : 'Could not load this pay period'); }
  }, [api, ref, accept]);
  useEffect(() => { void load(); }, [load]);
  // Links from the pay run point at a revision; bring it into view once loaded.
  const loaded = Boolean(period);
  useEffect(() => {
    if (loaded && window.location.hash) document.getElementById(window.location.hash.slice(1))?.scrollIntoView({ block: 'start' });
  }, [loaded]);
  // Whether the firm's message is the last word in this payday's conversation:
  // a question waiting for the client. null until known (or if it can't be
  // read), and the page then never says nothing is owed.
  const threadId = audience === 'client' ? period?.thread_id ?? null : null;
  const [lastWord, setLastWord] = useState<{ threadId: number | null; waiting: boolean | null }>({ threadId: null, waiting: false });
  useEffect(() => {
    if (!loaded || threadId === null) return;
    let live = true;
    Promise.resolve().then(() => clientPayrollSubmissionsApi.threads.get(threadId))
      .then(({ data }) => { if (live) setLastWord({ threadId, waiting: data.status === 'open' && data.latest_message?.author_audience === 'staff' }); })
      .catch(() => { if (live) setLastWord({ threadId, waiting: null }); });
    return () => { live = false; };
  }, [loaded, threadId]);
  const questionWaiting = threadId === null ? false : lastWord.threadId === threadId ? lastWord.waiting : null;
  // Staff mark a period seen only once it is actually shown in the
  // foreground, and only through the latest client update on screen.
  useEffect(() => {
    const id = period?.id;
    const displayed = period?.latest_client_event_id;
    if (audience !== 'staff' || !id || !displayed) return;
    let sent = false;
    const mark = (): void => {
      if (sent || document.visibilityState !== 'visible' || !document.hasFocus()) return;
      sent = true;
      void adminPayrollSubmissionsApi.seen(String(id), displayed).catch((error: unknown) => {
        if (!(error instanceof ApiError && error.isWriteMaintenance)) sent = false;
      });
    };
    mark();
    window.addEventListener('focus', mark);
    document.addEventListener('visibilitychange', mark);
    return () => { window.removeEventListener('focus', mark); document.removeEventListener('visibilitychange', mark); };
  }, [audience, period?.id, period?.latest_client_event_id]);

  // One guard for the page (a router allows one): the import box, a message
  // being written and changed firm dates each say when they hold unsaved input.
  const [unsavedParts, setUnsavedParts] = useState<ReadonlySet<string>>(() => new Set());
  const reportUnsaved = useMemo(() => {
    const report = (part: string) => (unsaved: boolean) => setUnsavedParts(parts => {
      if (parts.has(part) === unsaved) return parts;
      const next = new Set(parts);
      if (unsaved) next.add(part); else next.delete(part);
      return next;
    });
    return { import: report('import'), message: report('message'), dates: report('dates') };
  }, []);

  if (error && !period) return <div><Header title="Pay period" /><div className="p-4 sm:p-6 lg:p-8"><p role="alert" className="rounded-lg border border-danger-200 p-4">{error}</p><Button variant="outline" className="mt-3" onClick={() => void load()}>Try again</Button></div></div>;
  if (!period) return <div><Header title="Pay period" /><p role="status" className="p-6">Loading pay period…</p></div>;

  const current = period.submissions.find(s => s.current);
  const currentDraft = period.drafts.find(d => d.current);
  const otherDrafts = period.drafts.filter(d => d !== currentDraft);
  const canSendFiles = period.accepts_files ?? hasPortalSubmittableAdapter(activeCompany);
  const canSubmit = !viewOnly && canSendFiles && period.allowed_actions.includes('submit');
  // An entry that's now for someone else or another job, or can't be used, isn't on the form as it was sent, so there's nothing to open.
  const canEditLine = (row: ChangeRow): boolean => !row.availability_error
    && (!row.standing_change_id || Boolean(period.standing_changes?.some(entry => sameEntry(entry, row) && !entry.availability_error)));
  const reviewCompanyId = companyId ? Number(companyId) : activeCompanyId;
  const state = clientPeriodState(period, firm);
  // Nothing owed, or the preview is waiting for approval: either way the files are in.
  // A question in Messages doesn't change that, so nothing here waits to hear about one.
  const filesDone = nothingOwedForPayday(period, false)
    || (Boolean(current) && [period.client_state, period.client_payroll_status].includes('pending') && !period.file_requests?.some(request => request.status === 'requested'));
  const headerDescription = audience === 'client'
    ? period.pay_date
      ? `${viewOnly ? 'Review' : 'Send and review'} files for this pay period · ${state.payDateLabel} ${formatDate(period.pay_date)}`
      : `${viewOnly ? 'Review' : 'Send and review'} files for this pay period · Pay date set by ${firm}`
    : period.pay_date
      ? `Pay date ${formatDate(period.pay_date)}`
      : `Pay date set by ${firm}`;
  return (
    <div>
      <UnsavedPayrollChangesGuard dirty={unsavedParts.size > 0} message={UNSAVED_PERIOD_MESSAGE} addressMove={addressMove} />
      <Header title={`Payroll ${formatDateRange(period.start_date, period.end_date) || period.label}`} description={headerDescription} />
      <div className="mx-auto max-w-5xl space-y-5 p-4 sm:p-6 lg:p-8">
        {hasInboxReturn ? <InboxReturnLink /> : <Link to={listPath} className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline">All pay period files</Link>}
        <section aria-labelledby="period-status" className="space-y-3 rounded-xl border border-neutral-200 bg-white p-4">
          <div className="flex flex-wrap items-center gap-2"><h2 id="period-status" className="text-base font-semibold text-neutral-950">Status</h2><Badge variant={statusVariant(period.status)}>{audience === 'client' && (period.client_state || period.client_payroll_status || period.status === 'submitted') ? state.badge : !canSendFiles && period.status === 'waiting_for_files' ? 'Messages and drafts' : period.status === 'submitted' ? 'Sent by the client' : period.status_label}</Badge>
            {audience === 'staff' && period.pay_period_id && <Link className="text-sm font-medium text-primary-800 underline" to={`/companies/${companyId || activeCompanyId}/pay-runs/${period.pay_period_id}`}>Open this payroll</Link>}</div>
          {/* The status reads here, once, as it does on the home page. */}
          {audience === 'client' && state.sentence && <p className="text-sm text-neutral-700">{state.sentence}</p>}
          {/* Its line is kept while the page checks for an unanswered question, so nothing below moves when it's said. */}
          {audience === 'client' && nothingOwedForPayday(period, false) && <p className="min-h-5 text-sm font-semibold text-success-800">{nothingOwedForPayday(period, questionWaiting) && 'You don’t owe us anything for this payday.'}</p>}
          {audience === 'client' && <StillNeeded period={period} canAdd={canSubmit && !formBusy} updating={Boolean(editing)} onBusyChange={setAnswerBusy}
            onSent={(detail, message) => { setNotice(message); accept(detail); setSentCount(count => count + 1); }} />}
          {audience === 'client' && period.review_pay_period_id && reviewCompanyId && (
            <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={payRunPath(reviewCompanyId, period.review_pay_period_id)}>
              {period.client_payroll_status === 'committed' ? 'View payroll' : 'Open payroll preview'}
            </Link>
          )}
          {audience === 'client' && period.status === 'in_review' && period.client_payroll_status === 'committed' && (
            <p className="text-sm text-neutral-700">{period.status_label}</p>
          )}
          {audience === 'staff' && <StaffActions mode="status" busy={staffBusy} setBusy={setStaffBusy} period={period} onDone={detail => { setNotice(null); accept(detail); }} />}
          {notice && <p ref={noticeRef} tabIndex={-1} role="status" className="rounded-lg bg-success-50 p-3 text-sm text-success-800 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary-500">{notice}</p>}
          {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
        </section>

        {audience === 'client' && !period.firm_schedule && !paydayIsFinished(period) && <NoSendByDaysNote filesDone={filesDone} />}
        {period.firm_schedule && <section aria-labelledby="firm-schedule" className="space-y-3 rounded-xl border border-neutral-200 bg-white p-4">
          <h2 id="firm-schedule" className="text-base font-semibold text-neutral-950">Dates for this payday</h2>
          <FirmScheduleDatesList dates={period.firm_schedule} payDateExpected={period.pay_date_expected} />
          {canSetFirmDates && <details className="rounded-lg border border-neutral-200 p-3">
            <summary className="flex min-h-11 cursor-pointer items-center text-sm font-semibold text-primary-800">Change dates for this period</summary>
            <div className="mt-3">
              <FirmDeadlineOverrideForm key={`${period.start_date}_${period.end_date}`} dates={period.firm_schedule} minDate={period.end_date} onUnsavedChange={reportUnsaved.dates}
                onSave={async dates => accept((await adminPayrollSubmissionsApi.firmDeadlines(period.id ? String(period.id) : period.ref, dates)).data)} />
            </div>
          </details>}
        </section>}

        {/* Nothing sent yet: the send form below is the page, with no empty box above it. */}
        {(audience === 'staff' || !canSendFiles || period.submissions.length > 0) && <section aria-labelledby="revisions" className="space-y-3">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <h2 id="revisions" ref={revisionsHeadingRef} tabIndex={-1} className="text-base font-semibold text-neutral-950 focus:outline-none">{audience === 'client' ? 'What you sent' : 'What the client sent'}</h2>
            {audience === 'client' && canSubmit && current && !editing && <Button type="button" variant="outline" disabled={answerBusy} onClick={() => setEditing({ belongsTo: editingFor })}>Send an update</Button>}
          </div>
          {period.submissions.length ? period.submissions.filter(revision => revision.current).map(revision => <RevisionCard key={revision.id} revision={revision} api={api} audience={audience} companyId={companyId ? Number(companyId) : activeCompanyId} descriptor={period.intake_descriptor}
            raisesBelow={audience === 'staff' && period.raises_waiting !== undefined && Boolean(companyId || activeCompanyId)}
            onReplace={audience === 'client' && canSubmit ? (role, documentId) => setEditing(open => ({ ...open, belongsTo: editingFor, replace: { role, documentId, seq: (open?.replace?.seq || 0) + 1 } })) : undefined} replaceDisabled={formBusy || answerBusy}
            onEdit={audience === 'client' && canSubmit ? index => setEditing(open => ({ ...open, belongsTo: editingFor, edit: { index, seq: (open?.edit?.seq || 0) + 1 } })) : undefined} canEdit={canEditLine}
            blankSheets={audience === 'client' && canSubmit && period.intake_descriptor?.files.filter(slot => slot.portal_role).map(slot => <BlankSheetLinks key={slot.role} slot={slot} periodRef={period.ref} payday={period.pay_date || period.end_date} excelOnly={period.intake_descriptor?.key === 'cornerstone_workbook'} />)} />)
            : <p className="text-sm text-neutral-600">{canSendFiles ? 'No files for this period yet.' : audience === 'staff' ? 'Use this page for files and messages. The payroll preview is below.' : 'Review files and payroll previews for this period.'}</p>}
          {/* An update opens right here, under the files it changes. */}
          {audience === 'client' && canSubmit && current && editing && <div className="rounded-xl border border-primary-200 bg-white p-4">
            {/* One form for the whole update: each Replace adds to it, nothing chosen is lost. */}
            <SubmissionForm key={current.id} period={period} current={current} replace={editing.replace} edit={editing.edit} onCancel={() => setEditing(null)} onBusyChange={setFormBusy}
              onSent={(detail, outcome, notices) => { setEditing(null); setNotice(outcome === 'duplicate' ? null : submissionReceipt(detail, firm, notices)); accept(detail); setSentCount(count => count + 1); }} />
          </div>}
        </section>}

        {audience === 'staff' && <section aria-labelledby="next-step" className="space-y-3 rounded-xl border border-neutral-200 bg-white p-4">
          <h2 id="next-step" className="text-base font-semibold">Next step</h2>
          {current && (companyId || activeCompanyId) ? <PortalImportAction key={current.id} period={period} companyId={Number(companyId || activeCompanyId)} onApplied={() => void load()} onStarted={accept} onRaisesDecided={() => void load()} onUnsavedChange={reportUnsaved.import} />
            : <p className="text-sm text-neutral-700">{canSendFiles ? 'Client files are needed before import review.' : 'Open the payroll preview or send a message below.'}</p>}
          {(companyId || activeCompanyId) && <HandChanges period={period} companyId={Number(companyId || activeCompanyId)} onChanged={accept} />}
        </section>}
        {(audience === 'staff' || currentDraft || otherDrafts.length > 0) && <section aria-labelledby="draft-section" className="space-y-3 rounded-xl border border-neutral-200 bg-white p-4">
          <h2 id="draft-section" className="text-base font-semibold">{audience === 'staff' ? 'Payroll preview' : 'Earlier drafts'}</h2>
          {audience === 'staff' && (
            <p className="text-sm text-neutral-700">Check and approve the preview on the payroll itself. These files are marked paid once {firm} commits that payroll.{period.drafts.length > 0 && ' Earlier drafts are kept below.'}</p>
          )}
          {/* With no run, Next step shows this where Start would be. */}
          {audience === 'staff' && period.pay_period_link_error && !(current && (companyId || activeCompanyId) && !period.pay_period_id) && <p role="alert" className="break-words text-sm text-warning-950">{period.pay_period_link_error}</p>}
          {audience === 'staff' && period.review_pay_period_id && <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={`/companies/${companyId || activeCompanyId}/pay-runs/${period.review_pay_period_id}`}>Open the payroll preview</Link>}
          {audience === 'staff' && <StaffActions busy={staffBusy} setBusy={setStaffBusy} period={period} onDone={detail => { setNotice(null); accept(detail); }} />}

        {currentDraft && <div aria-labelledby="draft-review" className="space-y-3">
          <div className="flex flex-wrap items-center gap-2"><h3 id="draft-review" className="text-base font-semibold text-neutral-950">Earlier draft {currentDraft.revision}</h3><Badge variant="outline">History</Badge></div>
          <p className="text-sm text-neutral-700">Posted by {currentDraft.posted_by_name} · {formatGuam(currentDraft.posted_at)}</p>
          {currentDraft.note && <p className="whitespace-pre-wrap break-words text-sm text-neutral-800">{currentDraft.note}</p>}
          <DraftFiles draft={currentDraft} api={api} audience={audience} />
        </div>}
        {otherDrafts.map(draft => <details key={draft.id} className="py-3">
          <summary className="cursor-pointer font-semibold text-neutral-800">Draft {draft.revision} {draft.posted ? <Badge variant="outline" className="ml-2">Replaced</Badge> : <Badge variant="warning" className="ml-2">Staff only, not shared</Badge>}</summary>
          <div className="mt-3"><DraftFiles draft={draft} api={api} audience={audience} /></div>
        </details>)}

        </section>}

        {audience === 'client' && canSubmit && !current && <section className="rounded-xl border border-neutral-200 bg-white p-4">
          <SubmissionForm period={period} onBusyChange={setFormBusy} onSent={(detail, outcome, notices) => { setEditing(null); setNotice(outcome === 'duplicate' ? null : submissionReceipt(detail, firm, notices)); accept(detail); setSentCount(count => count + 1); }} />
        </section>}
        {/* A period that isn't open yet says so, with its date, in Status. */}
        {audience === 'client' && canSendFiles && !canSubmit && !current && (viewOnly || period.open_for_files || period.status === 'paid' || state.key !== 'not_open') && (
          <p className="rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-700">
            {period.status === 'paid'
              ? 'This period is paid.'
              : viewOnly
                ? period.open_for_files
                  ? 'Only client managers can send payroll files.'
                  : `${state.key === 'not_open' ? '' : `Opens for files on ${formatDate(period.opens_on)}. `}Only client managers can send payroll files.`
                : !period.open_for_files
                  ? `This period opens for files on ${formatDate(period.opens_on)}.`
                  : "This period isn't taking files right now."}
          </p>
        )}

        {audience === 'staff' ? (
          <PeriodConversation api={api} periodRef={period.id ? String(period.id) : period.ref} threadId={period.thread_id} onThreadCreated={() => void load()} onUnsavedChange={reportUnsaved.message} />
        ) : (
          <section aria-labelledby="period-conversation-link" className="space-y-2 rounded-xl border border-neutral-200 bg-white p-4">
            <h2 id="period-conversation-link" className="text-base font-semibold text-neutral-950">Messages</h2>
            {/* Where no message can be sent, a conversation that's already there can still be read. */}
            {(!messageBlocked || period.thread_id) && <>
            <p className="text-sm text-neutral-600">Questions, replies, and file requests for this pay period live in Messages.</p>
            <Link
              to={period.thread_id
                ? `/messages?thread_id=${period.thread_id}`
                : `/messages?period_ref=${encodeURIComponent(period.id ? String(period.id) : period.ref)}`}
              className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline"
            >
              {period.thread_id ? 'Open this period’s conversation in Messages' : 'Start this period’s conversation in Messages'}
            </Link>
            </>}
            {messageBlocked && <WhoToCall question="Questions about this pay period?" />}
          </section>
        )}

        {(period.history.length > 0 || period.submissions.length > 1) && <section aria-labelledby="history" className="space-y-3 rounded-xl border border-neutral-200 bg-white p-4">
          <h2 id="history" className="text-base font-semibold text-neutral-950">History</h2>
          {period.submissions.map((revision, index) => revision.current ? null : <RevisionCard key={revision.id} revision={revision} api={api} audience={audience} companyId={companyId ? Number(companyId) : activeCompanyId} descriptor={period.intake_descriptor} replacedAt={period.submissions[index - 1]?.submitted_at} />)}
          <ol className="mt-2 space-y-2">{[...period.history].reverse().map(event => <li key={event.id} className="text-sm text-neutral-800">
            {/* The server's label names one firm; everyone else reads their own firm's name. */}
            <span className="font-medium">{event.to_status === 'submitted' ? 'Sent' : event.to_status_label}</span> · {event.actor_name} ({event.actor_audience === 'staff' ? sentenceStart(firm) : 'client'}) · <time dateTime={event.created_at}>{formatGuam(event.created_at)}</time>
            {event.note && <span className="block whitespace-pre-wrap break-words text-neutral-700">{event.note}</span>}
          </li>)}</ol>
        </section>}
      </div>
    </div>
  );
}
