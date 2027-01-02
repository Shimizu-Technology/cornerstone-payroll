import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement, type ReactNode } from 'react';
import { Navigate, useNavigate, useOutletContext, useParams, useSearchParams } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { TaxSendBillDialog } from '@/components/tax/TaxBillSharing';
import { TaxNoticeRoutingCue } from '@/components/tax/TaxNoticeRoutingCue';
import { TaxPanelErrorBoundary } from '@/components/tax/TaxPanelErrorBoundary';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { TaxReturnAlsoFor } from '@/components/tax/TaxReturnAlsoFor';
import { TaxReturnBilling } from '@/components/tax/TaxReturnBilling';
import { TaxReturnClientView } from '@/components/tax/TaxReturnClientView';
import { finishedStage, canClose, stagesAhead } from '@/components/tax/returnStages';
import { SignedFormDialog } from '@/components/tax/SignedFormDialog';
import { FilingDialog, RecordFilingDialog, TaxReturnFiling, WaiveSignatureDialog } from '@/components/tax/TaxReturnFiling';
import { TaxReturnFormDialog } from '@/components/tax/TaxReturnFormDialog';
import { ReturnBackLink, TaxReturnHeader } from '@/components/tax/TaxReturnHeader';
import { TaxReturnHistory } from '@/components/tax/TaxReturnHistory';
import { TaxReturnIncomeSources } from '@/components/tax/TaxReturnIncomeSources';
import { TaxReturnMoveDialog } from '@/components/tax/TaxReturnMoveDialog';
import { ReturnMessages, TaxReturnNextStep, type StepForms } from '@/components/tax/TaxReturnNextStep';
import { TaxReturnNotes } from '@/components/tax/TaxReturnNotes';
import { TaxReturnPapers } from '@/components/tax/TaxReturnPapers';
import { TaxReturnProgress } from '@/components/tax/TaxReturnProgress';
import { ReviewDialog } from '@/components/tax/TaxReturnReview';
import { FoldedCards, RETURN_PARTS, useHasRoom, useLandOnPart, type ReturnPart } from '@/components/tax/useReturnPart';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { useReturnMove } from '@/components/tax/useReturnMove';
import { useLiveReturn } from '@/hooks/useLiveReturn';
import { ReadByItself } from '@/hooks/useRefreshMark';
import { useTaxReturnRecord, type TaxReturnRecordState } from '@/hooks/useTaxReturnRecord';
import { useTaxStaffPeople } from '@/hooks/useTaxStaffPeople';
import { billResult, isInReviewStage, taxInvoicePath, validationMessage } from '@/lib/tax-practice';
import { cn } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxDocument, type TaxReturnDetail as TaxReturnRecord, type TaxReturnReview, type TaxWorkflowStage } from '@/services/tax-practice';

/** Two columns from here up, measured on the page itself, so an open sidebar counts. */
const TWO_COLUMNS = 864;

const LEFT = ['documents', 'income', 'notes', 'history'] as const;
const RIGHT = ['fees', 'filing', 'client', 'also'] as const;
const ONE_COLUMN = ['documents', 'fees', 'filing', 'income', 'notes', 'client', 'also', 'history'] as const;
type CardName = typeof ONE_COLUMN[number];
/** Long, and wanted less often: in one column they wait folded under their name. */
const FOLD_IN_ONE_COLUMN: readonly CardName[] = ['client', 'also', 'history'];

/** What a card says when it can't be shown. The cards around it stay. */
const CARD_TROUBLE: Record<CardName, string> = {
  documents: 'The papers couldn’t be shown. Nothing was lost.',
  fees: 'The fee and payments couldn’t be shown. Nothing was lost.',
  filing: 'The review, signature and filing couldn’t be shown. Nothing was lost.',
  income: 'The income sources couldn’t be shown. Nothing was lost.',
  notes: 'The notes couldn’t be shown. Nothing was lost.',
  client: 'What the client can see couldn’t be shown. Nothing was lost.',
  also: 'Their other returns couldn’t be shown. Nothing was lost.',
  history: 'The history couldn’t be shown. Nothing was lost.',
};

/** The firm's stages, shared by the picker, the next step and the progress line. */
function useStages(): { stages: TaxWorkflowStage[]; failed: boolean; retry: () => void } {
  const [stages, setStages] = useState<TaxWorkflowStage[]>([]);
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    taxPracticeApi.listWorkflowStages(controller.signal)
      .then((next) => { if (!controller.signal.aborted) setStages(next); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [attempt]);
  return { stages, failed, retry: () => setAttempt((value) => value + 1) };
}

/** One return on one page: whose it is, what it needs next, and everything about it below. */
export function TaxReturnDetail(): ReactElement {
  const { returnId: rawId, tab } = useParams();
  const setLetterReturnId = useOutletContext<((id: number | null) => void) | null>();
  const returnId = Number(rawId);
  const valid = Number.isSafeInteger(returnId) && returnId > 0;
  const record = useTaxReturnRecord(returnId, valid);
  const stages = useStages();
  const { taxReturn, loadError, reload } = record;
  const isLetter = taxReturn?.return_type === 'notice';

  useEffect(() => {
    if (!isLetter || !setLetterReturnId) return undefined;
    setLetterReturnId(returnId);
    return () => setLetterReturnId(null);
  }, [isLetter, returnId, setLetterReturnId]);

  if (!valid) return <Navigate to="/tax/returns" replace />;
  if (!taxReturn && loadError) {
    return (
      <div className="mx-auto max-w-6xl space-y-4">
        <ReturnBackLink />
        <Alert tone={loadError.missing ? 'warning' : 'error'} className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError.message}</span>
          {!loadError.missing && <Button type="button" variant="outline" onClick={reload}>Try again</Button>}
        </Alert>
      </div>
    );
  }
  if (!taxReturn) return <WorkspaceLoader label="Loading return" />;
  const part = (RETURN_PARTS as readonly string[]).includes(tab ?? '') ? tab as ReturnPart : undefined;
  // Keyed by the return, so nothing from the last one carries over.
  return <ReturnPage key={taxReturn.id} taxReturn={taxReturn} record={record} stages={stages} part={part} />;
}

interface ReturnPageProps {
  taxReturn: TaxReturnRecord;
  record: TaxReturnRecordState;
  stages: ReturnType<typeof useStages>;
  part?: ReturnPart;
}

function ReturnPage({ taxReturn, record, stages: { stages, failed: stagesFailed, retry: retryStages }, part }: ReturnPageProps): ReactElement {
  const { loadError, reload, refresh, saved, documentsChanged } = record;
  const [params, setParams] = useSearchParams();
  const navigate = useNavigate();
  const context = useTaxPractice();
  const people = useTaxStaffPeople(context, { extras: [taxReturn.assigned_to, taxReturn.reviewed_by] });
  const move = useReturnMove({ taxReturn, onSaved: saved, onStagesOld: retryStages });
  const [adding, setAdding] = useState(false);
  const [receiving, setReceiving] = useState(false);
  const [waiting, setWaiting] = useState(0);
  const [filing, setFiling] = useState<'record' | 'change'>();
  const [waiving, setWaiving] = useState(false);
  // The client's signed form: its file, or one that just went up with the other papers.
  const [signing, setSigning] = useState<{ document?: TaxDocument }>();
  const [added, setAdded] = useState<TaxDocument>();
  // The review as it was when its button was pressed: the answer is for that version, even if the page gets a newer one.
  const [reviewing, setReviewing] = useState<{ action: 'approve' | 'send_back'; review: TaxReturnReview }>();
  const [recordingPayment, setRecordingPayment] = useState(false);
  const [invoiceAsked, setInvoiceAsked] = useState(0);
  const [sendingBill, setSendingBill] = useState(false);
  const [billConfirmed, setBillConfirmed] = useState(false);
  const [, openLinkedBill] = useSingleFlight();
  const [wholeHistory, setWholeHistory] = useState(false);
  // What staff do here may put an email in line for the client.
  const [changes, setChanges] = useState(0);

  const page = useRef<HTMLDivElement>(null);
  const wide = useHasRoom(page, TWO_COLUMNS, true);
  useLandOnPart(page, taxReturn.id, part);
  const { outOfDate, tryAgain } = useLiveReturn({
    page, taxReturn, record,
    // What was said about a stage it has left is old news.
    onChanged: (next) => { if (next.stage?.id !== taxReturn.stage?.id) move.say(undefined); },
  });

  const changedElsewhere = useCallback(() => { setChanges((value) => value + 1); refresh(); }, [refresh]);
  const receivingDone = useCallback(() => setReceiving(false), []);
  const say = (text: string) => move.say({ tone: 'success', text });
  const setAsking = (asking: boolean) => setParams(asking ? { ask: '1' } : {}, { replace: true });
  const goToInvoice = () => setInvoiceAsked((value) => value + 1);
  const sendBill = () => {
    if (!taxReturn.linked_invoice_id) {
      setSendingBill(true);
      return;
    }
    void openLinkedBill(async () => {
      try {
        const invoice = await taxPracticeApi.getInvoiceLink(taxReturn.id);
        if (invoice.invoice_id && invoice.finance_book_id) {
          navigate(taxInvoicePath(invoice.invoice_id, invoice.finance_book_id, context.organization_id),
            { state: { taxInvoice: { invoiceId: invoice.invoice_id, returnId: taxReturn.id } } });
          return;
        }
        move.say({ tone: 'error', text: 'The linked invoice couldn’t be opened. Check the bill on this return.' });
        refresh();
      } catch (error) {
        const text = error instanceof ApiError && error.status === 403
          ? 'You need access to firm billing to open the invoice.'
          : validationMessage(error, 'The linked invoice couldn’t be opened.');
        move.say({ tone: 'error', text });
      }
      goToInvoice();
    });
  };
  const billSaved = (next: Partial<TaxReturnRecord>) => {
    record.patch(next);
    changedElsewhere();
    setSendingBill(false);
    setBillConfirmed(true);
  };
  const savedWith = (next: TaxReturnRecord, text: string) => { saved(next); say(text); };
  const openReview = (action: 'approve' | 'send_back') => {
    move.say(undefined);
    if (taxReturn.review) setReviewing({ action, review: taxReturn.review });
  };
  const reviewStage = stages.find((stage) => stage.is_active && isInReviewStage(stage) && stage.id !== taxReturn.stage?.id);
  const sendForReview = reviewStage && (() => { setFiling(undefined); setWaiving(false); setSigning(undefined); move.start(reviewStage); });
  const ahead = stagesAhead(taxReturn, stages);
  // A move refused for its signature goes where it was going.
  const signedTo = move.blocked?.reason === 'signature' ? move.blocked.stage : ahead.toFile;
  const done = finishedStage(stages);

  const forms: StepForms = {
    ask: () => setAsking(true),
    receive: waiting > 0 ? () => setReceiving(true) : undefined,
    addSignedForm: () => setSigning({}),
    waiveSignature: () => setWaiving(true),
    recordFiling: () => setFiling('record'),
    recordPayment: () => setRecordingPayment(true),
    openInvoice: goToInvoice,
    sendBill,
    review: openReview,
    choosePreparer: () => {
      const picker = document.querySelector<HTMLSelectElement>(`[data-return-picker="person-${taxReturn.id}"]`);
      picker?.focus();
      // Opens the list where the browser allows it; the focus is enough where it doesn't.
      try { picker?.showPicker?.(); } catch { /* still focused */ }
    },
  };

  const name = taxReturn.client?.short_name ?? taxReturn.client_display_name ?? 'the client';
  const lastBill = taxReturn.bill_delivery?.last;
  const billConfirmation = billConfirmed ? billResult(taxReturn) : undefined;
  const editingDueDate = params.get('edit') === 'due-date';
  const closeEdit = () => setParams({}, { replace: true });

  const cards: Record<CardName, ReactNode> = {
    documents: (
      <TaxReturnPapers
        taxReturn={taxReturn}
        asking={params.get('ask') === '1'} onAskingChange={setAsking}
        adding={adding} onAddingChange={setAdding}
        receiving={receiving} onReceivingDone={receivingDone} onWaiting={setWaiting}
        onSaved={saved} onSignedForm={(document) => setSigning({ document })} added={added} onDocumentsChanged={documentsChanged} onChanged={changedElsewhere}
      />
    ),
    fees: (
      <TaxReturnBilling
        taxReturn={taxReturn} onSaved={saved} onReload={reload} onSendBill={sendBill}
        recording={recordingPayment} onRecordingChange={setRecordingPayment}
        closing={{ stage: canClose(taxReturn, done) ? done : undefined, recordFiling: forms.recordFiling, addSignedForm: forms.addSignedForm, sendForReview, onStagesOld: retryStages }}
        billNow={part === 'fees'} invoiceAsked={invoiceAsked} onGoToInvoice={goToInvoice}
        onRecorded={(text) => { say(text); return true; }}
      />
    ),
    filing: <TaxReturnFiling taxReturn={taxReturn} onSaved={savedWith} onEditFiling={() => setFiling('change')} onSendBack={() => openReview('send_back')} />,
    income: (
      <TaxReturnIncomeSources
        returnId={taxReturn.id} sources={taxReturn.income_sources}
        onChange={(income_sources) => record.patch({ income_sources })}
      />
    ),
    notes: <TaxReturnNotes taxReturn={taxReturn} onSaved={saved} />,
    client: (
      <TaxReturnClientView
        taxReturn={taxReturn} name={name} consentsNow={part === 'consents'}
        emailsKey={`${taxReturn.stage?.id ?? 'none'}:${taxReturn.updated_at ?? ''}:${changes}:${taxReturn.client_emails_version ?? ''}:${lastBill?.status ?? ''}`}
        onSaved={saved} onChanged={refresh}
      />
    ),
    also: <TaxReturnAlsoFor taxReturn={taxReturn} name={name} />,
    history: <TaxReturnHistory taxReturn={taxReturn} showAll={wholeHistory || part === 'history'} onShowAll={() => setWholeHistory(true)} />,
  };
  const isLetter = taxReturn.return_type === 'notice';
  // A letter has no income of its own, so that card only shows when one somehow has some.
  const order = (wide ? [...LEFT, ...RIGHT] : [...ONE_COLUMN]).filter((card) => card !== 'income' || !isLetter || taxReturn.income_sources.length > 0);
  // Where the width can't be measured nothing folds.
  const folded = useMemo(() => (wide || typeof ResizeObserver === 'undefined' ? null : { parts: FOLD_IN_ONE_COLUMN, asked: part === 'consents' ? 'client' : part }), [wide, part]);

  return (
    <ReadByItself.Provider value={record.byItself}>
    <div ref={page} className="mx-auto max-w-6xl space-y-4">
      <div>
        <ReturnBackLink />
        <TaxReturnHeader taxReturn={taxReturn} stages={stages} people={people} move={move} onSaved={saved} onEdit={() => setParams({ edit: '1' })} />
      </div>
      <TaxReturnNextStep taxReturn={taxReturn} stages={stages} people={people} move={move} forms={forms} onSaved={saved} />
      <ReturnMessages taxReturn={taxReturn} stages={stages} move={move} forms={forms}>
        {(loadError || outOfDate) && (
          <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
            <span>The latest changes couldn’t be loaded. What you see may be out of date.</span>
            <Button type="button" variant="outline" onClick={tryAgain}>Try again</Button>
          </Alert>
        )}
      </ReturnMessages>
      {billConfirmation && <Alert tone="info" role="status">{billConfirmation}</Alert>}
      {sendingBill && <TaxSendBillDialog taxReturn={taxReturn} onSaved={billSaved} onClose={() => setSendingBill(false)} />}
      <TaxReturnProgress taxReturn={taxReturn} stages={stages} failed={stagesFailed} onRetry={retryStages} />
      {taxReturn.return_type === 'notice' && <TaxNoticeRoutingCue routing={taxReturn.notice_routing} where="page" />}

      {/* One list in reading order for the width it has. Keyed, so a card that changes columns keeps what's typed in it. */}
      <div className="flow-root">
        <FoldedCards.Provider value={folded}>
        {order.map((card) => (
          <div key={card} data-return-card={card} className={cn('mb-4', wide && ((LEFT as readonly string[]).includes(card) ? 'float-left clear-left w-[calc(100%-21rem)]' : 'ml-[calc(100%-20rem)]'))}>
            <TaxPanelErrorBoundary title={CARD_TROUBLE[card]} onRetry={reload}>{cards[card]}</TaxPanelErrorBoundary>
          </div>
        ))}
        </FoldedCards.Provider>
      </div>

      <TaxReturnMoveDialog taxReturn={taxReturn} move={move} people={people} />
      {filing === 'record' && taxReturn.return_type !== 'notice' ? (
        <RecordFilingDialog
          taxReturn={taxReturn} stage={ahead.toPickup} onLatest={saved} onStagesOld={retryStages} onSendForReview={sendForReview}
          onClose={() => setFiling(undefined)}
          onSaved={(next, text) => { setFiling(undefined); savedWith(next, text); }}
        />
      ) : filing && (
        <FilingDialog
          taxReturn={taxReturn} recording={filing === 'record'} onLatest={saved} onSendForReview={sendForReview}
          onClose={() => setFiling(undefined)}
          onSaved={(next, text) => { setFiling(undefined); savedWith(next, text); }}
        />
      )}
      {waiving && (
        <WaiveSignatureDialog
          taxReturn={taxReturn} stage={signedTo} onLatest={saved} onStagesOld={retryStages} onSendForReview={sendForReview}
          onClose={() => setWaiving(false)}
          onSaved={(next, text) => { setWaiving(false); savedWith(next, text); }}
        />
      )}
      {signing && (
        <SignedFormDialog
          taxReturn={taxReturn} stage={signedTo} document={signing.document} onLatest={saved} onStagesOld={retryStages} onSendForReview={sendForReview}
          onUploaded={(document) => { setAdded(document); documentsChanged(1); }}
          onClose={() => setSigning(undefined)}
          onSaved={(next, text) => { setSigning(undefined); savedWith(next, text); }}
        />
      )}
      {reviewing && (
        <ReviewDialog
          taxReturn={taxReturn} review={reviewing.review} action={reviewing.action}
          onClose={() => setReviewing(undefined)} onReload={reload} onStagesOld={retryStages}
          onSaved={(next, text) => { setReviewing(undefined); savedWith(next, text); }}
        />
      )}
      <TaxReturnFormDialog
        open={params.get('edit') === '1' || editingDueDate}
        focusDueDate={editingDueDate}
        taxReturn={taxReturn}
        people={people}
        onClose={closeEdit}
        onLatest={saved}
        onSaved={(next) => { savedWith(next, 'Changes saved.'); closeEdit(); }}
      />
    </div>
    </ReadByItself.Provider>
  );
}
