import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Link, Navigate, useOutletContext, useParams, useSearchParams } from 'react-router';
import { ArrowLeft, Banknote, FileSignature, FileText, FolderLock, History, Pencil, UserCheck, UserRound, Wallet } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import type { WorkspaceTab } from '@/components/records/WorkspaceTabs';
import { HandOverDocumentsLink } from '@/components/tax/HandOverDocumentsLink';
import { SignedReturnOffer } from '@/components/tax/SignedReturnOffer';
import { TaxConsentManager } from '@/components/tax/TaxConsentManager';
import { TaxDocumentRequests } from '@/components/tax/TaxDocumentRequests';
import { TaxDocumentVault } from '@/components/tax/TaxDocumentVault';
import { TaxNoticeRoutingCue } from '@/components/tax/TaxNoticeRoutingCue';
import { TaxPanelErrorBoundary } from '@/components/tax/TaxPanelErrorBoundary';
import { TaxPreparerPacketButton } from '@/components/tax/TaxPreparerPacketButton';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { TaxReturnBilling } from '@/components/tax/TaxReturnBilling';
import { TaxReturnClientEmails } from '@/components/tax/TaxReturnClientEmails';
import { TaxReturnFormDialog } from '@/components/tax/TaxReturnFormDialog';
import { TaxReturnHistory } from '@/components/tax/TaxReturnHistory';
import { TaxReturnReview } from '@/components/tax/TaxReturnReview';
import { TaxReturnIncomeSources } from '@/components/tax/TaxReturnIncomeSources';
import { TaxTabStrip } from '@/components/tax/TaxTabStrip';
import { TaxReturnFacts, TaxReturnFilingPanel, TaxReturnOutcomePanel, TaxReturnStagePanel } from '@/components/tax/TaxReturnOverview';
import { useTaxStaffPeople } from '@/hooks/useTaxStaffPeople';
import {
  guamDueLabel, JURISDICTION_LABELS, NOTICE_CATEGORY_LABELS, PAYMENT_STATUS_LABELS, PRIORITY_LABELS, RETURN_TYPE_LABELS,
  returnListReturnPath, signatureComplete, taxClientPath, taxReturnPath,
} from '@/lib/tax-practice';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxDocumentRequest, type TaxReturnDetail as TaxReturnRecord, type TaxWorkflowStage } from '@/services/tax-practice';

const TABS = ['overview', 'income', 'fees', 'documents', 'consents', 'history'] as const;
type Tab = typeof TABS[number];

export function TaxReturnDetail(): ReactElement {
  const { returnId: rawId, tab: rawTab } = useParams();
  const setLetterReturnId = useOutletContext<((id: number | null) => void) | null>();
  const context = useTaxPractice();
  const returnId = Number(rawId);
  const [params, setParams] = useSearchParams();
  const editingDueDate = params.get('edit') === 'due-date';
  const editing = params.get('edit') === '1' || editingDueDate;
  const [loaded, setLoaded] = useState<TaxReturnRecord>();
  // Only the return the URL names, so nothing from the last return shows while the next one loads.
  const taxReturn = loaded?.id === returnId ? loaded : undefined;
  const isNotice = taxReturn?.return_type === 'notice';
  useEffect(() => {
    if (!isNotice || !setLetterReturnId) return;
    setLetterReturnId(returnId);
    return () => setLetterReturnId(null);
  }, [isNotice, returnId, setLetterReturnId]);
  const [loadError, setLoadError] = useState<{ message: string; missing: boolean }>();
  const [attempt, setAttempt] = useState(0);
  const [stages, setStages] = useState<TaxWorkflowStage[]>([]);
  const [stagesFailed, setStagesFailed] = useState(false);
  const [stagesAttempt, setStagesAttempt] = useState(0);
  const [notice, setNotice] = useState<string>();
  const [signedForm, setSignedForm] = useState<{ returnId: number; filename: string }>();
  const valid = Number.isSafeInteger(returnId) && returnId > 0;
  const staffPeople = useTaxStaffPeople(context, { extras: [taxReturn?.assigned_to, taxReturn?.reviewed_by] });

  useEffect(() => {
    if (!valid) return;
    const controller = new AbortController();
    setLoadError(undefined);
    taxPracticeApi.getReturn(returnId, controller.signal)
      // A late answer for a return the user has left is dropped (the abort may not reach a finished request).
      .then((next) => { if (!controller.signal.aborted) setLoaded(next); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        const missing = error instanceof ApiError && error.status === 404;
        setLoadError({
          missing,
          message: missing ? 'This return isn’t in your practice, or the link is out of date.' : 'This return couldn’t be loaded. Check your connection and try again.',
        });
      });
    return () => controller.abort();
  }, [returnId, valid, attempt]);

  useEffect(() => { setNotice(undefined); }, [returnId]);

  useEffect(() => {
    const controller = new AbortController();
    setStagesFailed(false);
    taxPracticeApi.listWorkflowStages(controller.signal)
      .then((next) => { if (!controller.signal.aborted) setStages(next); })
      .catch(() => { if (!controller.signal.aborted) setStagesFailed(true); });
    return () => controller.abort();
  }, [stagesAttempt]);

  // A save answers with the whole return; one from a return the user has since left is dropped. Its document_count
  // is a snapshot from when the save ran, so the count this page keeps (from the load and the Documents tab's uploads
  // and deletes) wins: a slow save landing after an upload must not take the count back and disable the packet button.
  const saved = useCallback((next: TaxReturnRecord) => {
    setLoaded((current) => {
      if (!current) return next;
      if (current.id !== next.id) return current;
      return { ...next, document_count: current.document_count ?? next.document_count };
    });
  }, []);
  const reload = useCallback(() => setAttempt((value) => value + 1), []);
  // The Documents tab's two lists keep each other current: a file the client sent shows in the vault, and a file
  // deleted there shows on the request it answered.
  const [clientFiles, setClientFiles] = useState(0);
  const [vaultDeletes, setVaultDeletes] = useState(0);
  // Deleting a file says what it asks the client for again; if staff have that in another file, they choose it above.
  const [lastAsked, setLastAsked] = useState<{ returnId: number; requests: TaxDocumentRequest[]; clientSees: boolean }>();
  const requestsLoaded = useCallback((requests: TaxDocumentRequest[], clientSees: boolean) => setLastAsked({ returnId, requests, clientSees }), [returnId]);
  const asked = lastAsked?.returnId === returnId ? lastAsked : undefined;
  const [receiveId, setReceiveId] = useState<number>();
  const receiveOpened = useCallback(() => setReceiveId(undefined), []);
  const clientSentFile = useCallback(() => setClientFiles((value) => value + 1), []);

  // A file the client sent changes only the document count here. The rest of the page stays as it is, so nothing being
  // typed (Edit details, say) is lost; an answer older than an upload or delete made here meanwhile is asked for again.
  const countChanges = useRef(0);
  const [countCheck, setCountCheck] = useState(0);
  useEffect(() => {
    if (clientFiles === 0) return undefined;
    const controller = new AbortController();
    const started = countChanges.current;
    taxPracticeApi.getReturn(returnId, controller.signal)
      .then((next) => {
        if (controller.signal.aborted) return;
        if (countChanges.current !== started) setCountCheck((value) => value + 1);
        else setLoaded((current) => (current?.id === next.id ? { ...current, document_count: next.document_count } : current));
      })
      // The file itself still shows in both lists.
      .catch(() => undefined);
    return () => controller.abort();
  }, [returnId, clientFiles, countCheck]);

  if (!valid) return <Navigate to="/tax/returns" replace />;
  const tab: Tab = (TABS as readonly string[]).includes(rawTab ?? '') ? rawTab as Tab : 'overview';
  const backLink = (
    <Link to={returnListReturnPath(context)} className="inline-flex min-h-11 items-center gap-1.5 rounded-full pr-3 text-sm font-semibold text-neutral-700 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
      <ArrowLeft aria-hidden="true" className="h-4 w-4" />All returns
    </Link>
  );

  if (loadError && !taxReturn) {
    return (
      <div className="mx-auto max-w-5xl space-y-4">
        {backLink}
        <Alert tone={loadError.missing ? 'warning' : 'error'} className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError.message}</span>
          {!loadError.missing && <Button type="button" variant="outline" onClick={reload}>Try again</Button>}
        </Alert>
      </div>
    );
  }
  if (!taxReturn) return <WorkspaceLoader label="Loading return" />;

  const tabs: WorkspaceTab[] = [
    { id: 'overview', label: 'Overview', href: taxReturnPath(taxReturn.id), icon: FileText, end: true },
    { id: 'income', label: 'Income sources', href: taxReturnPath(taxReturn.id, 'income'), icon: Banknote, count: taxReturn.income_sources.length },
    { id: 'fees', label: 'Fees and payments', href: taxReturnPath(taxReturn.id, 'fees'), icon: Wallet },
    { id: 'documents', label: 'Documents', href: taxReturnPath(taxReturn.id, 'documents'), icon: FolderLock },
    { id: 'consents', label: 'Client consents', href: taxReturnPath(taxReturn.id, 'consents'), icon: FileSignature },
    { id: 'history', label: 'History', href: taxReturnPath(taxReturn.id, 'history'), icon: History },
  ];
  const headingForm = taxReturn.return_type === 'notice' ? taxReturn.notice_routing?.letter?.subject : taxReturn.form_type;
  const title = `${taxReturn.tax_year} ${RETURN_TYPE_LABELS[taxReturn.return_type] ?? 'return'}${headingForm && headingForm !== 'general' ? ` · Form ${headingForm}` : ''}`;

  return (
    <div className="mx-auto max-w-5xl space-y-5">
      {backLink}
      <div className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0">
          <Link to={taxClientPath(taxReturn.tax_client_id, 'returns')} className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline-offset-4 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-0">
            {taxReturn.client_display_name ?? 'Tax client'}
          </Link>
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">
            <span className="break-words">{title}</span>
          </h1>
          <div className="mt-2 flex flex-wrap items-center gap-2">
            {taxReturn.late && <Badge variant="danger">Late</Badge>}
            <Badge variant={taxReturn.stage?.is_terminal ? 'success' : 'info'}>{taxReturn.stage?.name ?? 'No stage yet'}</Badge>
            <Badge variant="outline">{JURISDICTION_LABELS[taxReturn.jurisdiction] ?? 'Agency'}</Badge>
            {isNotice && taxReturn.notice_category && <Badge variant="outline">{NOTICE_CATEGORY_LABELS[taxReturn.notice_category]} notice</Badge>}
            {taxReturn.priority && taxReturn.priority !== 'normal' && <Badge variant="warning">{PRIORITY_LABELS[taxReturn.priority]} priority</Badge>}
            {taxReturn.payment_status && <Badge variant={taxReturn.payment_status === 'paid' || taxReturn.payment_status === 'waived' ? 'success' : 'outline'}>{PAYMENT_STATUS_LABELS[taxReturn.payment_status]}</Badge>}
          </div>
          <p className="mt-2 text-sm text-neutral-700">Due {guamDueLabel(taxReturn.due_on)} · All dates and times are Guam time.</p>
        </div>
        <div className="flex flex-col gap-2 sm:flex-row sm:items-start">
          <TaxPreparerPacketButton returnId={taxReturn.id} documentCount={taxReturn.document_count} />
          <HandOverDocumentsLink clientId={taxReturn.tax_client_id} returnId={taxReturn.id} />
          <Button type="button" variant="outline" onClick={() => setParams({ edit: '1' })}>
            <Pencil aria-hidden="true" className="mr-2 h-4 w-4" />Edit details
          </Button>
        </div>
      </div>

      <dl aria-label="Return team" data-testid="return-team-strip" className="grid grid-cols-2 gap-2 rounded-2xl border border-neutral-200 bg-white p-3 sm:flex sm:gap-8 sm:px-5">
        <div className="flex min-w-0 items-center gap-2">
          <UserRound aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-500" />
          <div className="min-w-0">
            <dt className="text-xs font-semibold text-neutral-600">Preparer</dt>
            <dd className="truncate text-sm font-bold text-neutral-950">{taxReturn.assigned_to?.name ?? 'Nobody yet'}</dd>
          </div>
        </div>
        <div className="flex min-w-0 items-center gap-2">
          <UserCheck aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-500" />
          <div className="min-w-0">
            <dt className="text-xs font-semibold text-neutral-600">Reviewer</dt>
            <dd className="truncate text-sm font-bold text-neutral-950">{taxReturn.reviewed_by?.name ?? 'Nobody yet'}</dd>
          </div>
        </div>
      </dl>

      {isNotice && <TaxNoticeRoutingCue routing={taxReturn.notice_routing} where="page" />}
      {notice && <Alert tone="success" role="status">{notice}</Alert>}
      {loadError && <Alert tone="error">The latest changes couldn’t be loaded. What you see may be out of date.</Alert>}

      <TaxTabStrip label="Return sections" tabs={tabs} />

      {/* Every panel is keyed by the return, so nothing from the last return carries over. */}
      <TaxPanelErrorBoundary resetKey={`${taxReturn.id}:${tab}`} onRetry={reload}>
      {tab === 'overview' && (
        <div key={taxReturn.id} className="space-y-5">
          <TaxReturnReview taxReturn={taxReturn} onSaved={saved} onReload={reload} />
          <TaxReturnStagePanel
            taxReturn={taxReturn}
            stages={stages}
            people={staffPeople}
            stagesFailed={stagesFailed}
            onRetryStages={() => setStagesAttempt((value) => value + 1)}
            onSaved={saved}
          />
          {/* Its own boundary: a problem in the email history never hides the Stage panel above it. */}
          <TaxPanelErrorBoundary
            resetKey={`${taxReturn.id}:${taxReturn.stage?.id ?? 'none'}:${taxReturn.updated_at ?? ''}`}
            title="Client emails couldn’t be shown. Nothing was lost."
          >
            <TaxReturnClientEmails
              key={`${taxReturn.id}:${taxReturn.stage?.id ?? 'none'}:${taxReturn.updated_at ?? ''}`}
              returnId={taxReturn.id}
              clientHref={taxClientPath(taxReturn.tax_client_id)}
            />
          </TaxPanelErrorBoundary>
          <TaxReturnFilingPanel taxReturn={taxReturn} onSaved={saved} />
          <TaxReturnOutcomePanel taxReturn={taxReturn} onSaved={saved} />
          <TaxReturnFacts taxReturn={taxReturn} people={staffPeople} onSaved={saved} />
          {isNotice && (taxReturn.notice_number || taxReturn.payroll_notice_reference) && (
            <section aria-label="Notice details" className="rounded-2xl border border-neutral-200 bg-white p-4 text-sm text-neutral-800 sm:p-5">
              {taxReturn.notice_number && <p><span className="font-semibold">Notice number:</span> {taxReturn.notice_number}</p>}
              {taxReturn.payroll_notice_reference && <p><span className="font-semibold">Payroll notice reference:</span> {taxReturn.payroll_notice_reference}</p>}
            </section>
          )}
        </div>
      )}
      {tab === 'income' && (
        <TaxReturnIncomeSources
          key={taxReturn.id}
          returnId={taxReturn.id}
          sources={taxReturn.income_sources}
          onChange={(income_sources) => setLoaded((current) => (current?.id === taxReturn.id ? { ...current, income_sources } : current))}
        />
      )}
      {tab === 'fees' && (
        <TaxReturnBilling key={taxReturn.id} taxReturn={taxReturn} onSaved={saved} onReload={reload} />
      )}
      {tab === 'documents' && (
        <div className="space-y-8" key={taxReturn.id}>
          <TaxPanelErrorBoundary resetKey={`${taxReturn.id}:requests`} title="What you asked the client for couldn’t be shown. Nothing was lost.">
            <TaxDocumentRequests
              returnId={taxReturn.id}
              asking={params.get('ask') === '1'}
              onAskingChange={(asking) => setParams(asking ? { ask: '1' } : {}, { replace: true })}
              onClientFile={clientSentFile}
              onRequests={requestsLoaded}
              receiveId={receiveId}
              onReceiveOpened={receiveOpened}
              onReturnSaved={saved}
              refreshKey={vaultDeletes}
            />
          </TaxPanelErrorBoundary>
          <TaxDocumentVault
            returnId={taxReturn.id}
            refreshKey={clientFiles}
            requests={asked?.requests}
            clientSeesRequests={asked?.clientSees}
            onHaveAnotherFile={setReceiveId}
            onDocumentsChanged={(delta) => {
              countChanges.current += 1;
              if (delta < 0) setVaultDeletes((value) => value + 1);
              setLoaded((current) => (current?.id === taxReturn.id
                ? { ...current, document_count: Math.max(0, (current.document_count ?? 0) + delta) }
                : current));
            }}
            onSignedForm={(document) => {
              if (signatureComplete(taxReturn.signature_status)) return false;
              setSignedForm({ returnId: taxReturn.id, filename: document.filename });
              return true;
            }}
          >
            {signedForm?.returnId === taxReturn.id && (
              <SignedReturnOffer filename={signedForm.filename} returnId={taxReturn.id} onSaved={saved} onClose={() => setSignedForm(undefined)} />
            )}
          </TaxDocumentVault>
          {isNotice && (
            <div className="flex flex-col gap-2 rounded-2xl border border-neutral-200 bg-white p-4 sm:flex-row sm:items-center sm:justify-between">
              <p className="text-sm text-neutral-700">After reading the letter, enter its response due date.</p>
              <Button type="button" variant="outline" onClick={() => setParams({ edit: 'due-date' })}>Edit notice due date</Button>
            </div>
          )}
        </div>
      )}
      {tab === 'consents' && (
        <TaxConsentManager key={taxReturn.id} clientId={taxReturn.tax_client_id} returnId={taxReturn.id} returnYear={taxReturn.tax_year} />
      )}
      {tab === 'history' && <TaxReturnHistory key={`${taxReturn.id}:${taxReturn.updated_at ?? ''}`} returnId={taxReturn.id} />}
      </TaxPanelErrorBoundary>

      <TaxReturnFormDialog
        open={editing}
        focusDueDate={editingDueDate}
        taxReturn={taxReturn}
        people={staffPeople}
        onClose={() => setParams({}, { replace: true })}
        onSaved={(next) => { saved(next); setNotice('Changes saved.'); setParams({}, { replace: true }); }}
      />
    </div>
  );
}
