import { useEffect, useRef, useState, type ReactElement, type ReactNode } from 'react';
import { ArrowRight, Banknote, Check, CornerUpLeft, FileInput, FileQuestion, PenLine, Send, UserRound } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { billOf, isInReviewStage, isWaitingForApproval, signatureComplete, validationMessage } from '@/lib/tax-practice';
import { cn } from '@/lib/utils';
import { taxPracticeApi, type TaxPersonReference, type TaxReturnDetail, type TaxWorkflowStage } from '@/services/tax-practice';
import { billAction } from './TaxBillSharing';
import { PersonSelect } from './TaxPickers';
import { useTaxPractice } from './TaxPracticeContext';
import type { ReturnMove } from './useReturnMove';
import { useSingleFlight } from './useSingleFlight';

/** The forms the next step can open. Each is the one its card uses. */
export interface StepForms {
  ask: () => void;
  /** Left out until something is known to be waiting. */
  receive?: () => void;
  addSignedForm: () => void;
  waiveSignature: () => void;
  recordFiling: () => void;
  recordPayment: () => void;
  openInvoice: () => void;
  sendBill: () => void;
  review: (action: 'approve' | 'send_back') => void;
  /** Takes staff to the picker at the top that says who has the return. */
  choosePreparer: () => void;
}

interface Props {
  taxReturn: TaxReturnDetail;
  stages: TaxWorkflowStage[];
  people: TaxPersonReference[];
  move: ReturnMove;
  forms: StepForms;
  onSaved: (saved: TaxReturnDetail) => void;
}

interface Action { label: string; icon?: typeof Check; run: () => void; tone?: 'success' }
interface StepActions { main?: Action; others: Action[]; reviewer?: 'send' | 'change' }

const inOrder = (a: TaxWorkflowStage, b: TaxWorkflowStage) => a.position - b.position || a.id - b.id;

/** The firm's stages this page moves a return to, found by what each one is for, never by its name. */
function stagesFor(taxReturn: TaxReturnDetail, stages: TaxWorkflowStage[]) {
  const active = stages.filter((stage) => stage.is_active).sort(inOrder);
  const current = active.find((stage) => stage.id === taxReturn.stage?.id);
  const byKey = (key: string) => active.find((stage) => stage.platform_default_key === key);
  const review = active.find(isInReviewStage);
  // With the usual stage turned off: the firm's next one that asks nothing of the client and comes before any check.
  const prepare = byKey('in_preparation') ?? active.find((stage) => (!current || inOrder(stage, current) > 0)
    && stage.portal_action_kind === 'none' && !stage.is_terminal && !stage.requires_review_before_entry && stage.id !== review?.id);
  const terminal = active.filter((stage) => stage.is_terminal);
  /** A later stage the work has already reached, so the firm's line and the client's email can catch up. */
  const ahead = (key: string) => {
    const stage = byKey(key);
    return stage && !taxReturn.stage?.is_terminal && (!current || inOrder(stage, current) > 0) ? stage : undefined;
  };
  return { prepare, review, done: terminal.find((stage) => stage.platform_default_key === 'complete') ?? terminal[0], ahead };
}

/** Steps that already are about the review, so they name who has it, or can't until someone prepared it. */
const REVIEW_STEPS = ['review', 'with_reviewer', 'set_preparer'];

/**
 * The step's buttons, and the review's. A firm without a review stage has its returns approved from the stage they
 * are prepared in, where the step is still about preparing: what the server allows is offered there too.
 */
function actionsFor(taxReturn: TaxReturnDetail, stages: TaxWorkflowStage[], move: ReturnMove, forms: StepForms): StepActions {
  const actions = stepActions(taxReturn, stages, move, forms);
  if (!isWaitingForApproval(taxReturn)) return actions;
  const { review, next_step: step } = taxReturn;
  const offered: Action[] = [
    ...(review?.can_approve && step?.key !== 'review' ? [{ label: 'Approve', icon: Check, run: () => forms.review('approve') }] : []),
    ...(review?.can_send_back ? [{ label: 'Send back', icon: CornerUpLeft, run: () => forms.review('send_back') }] : []),
  ];
  return {
    ...actions,
    reviewer: actions.reviewer ?? (REVIEW_STEPS.includes(step?.key ?? '') ? undefined : 'change'),
    others: [...offered, ...actions.others],
  };
}

/** The button or two for each step. A step this page doesn't know gets its words and no button. */
function stepActions(taxReturn: TaxReturnDetail, stages: TaxWorkflowStage[], move: ReturnMove, forms: StepForms): StepActions {
  const to = stagesFor(taxReturn, stages);
  const isLetter = taxReturn.return_type === 'notice';
  const go = (label: string, stage: TaxWorkflowStage | undefined, icon?: typeof Check): Action[] =>
    (stage && stage.id !== taxReturn.stage?.id ? [{ label, icon, run: () => move.start(stage) }] : []);
  const catchUp = (key: string) => { const stage = to.ahead(key); return go(`Move to ${stage?.name}`, stage); };
  const ask = (label: string): Action => ({ label, icon: FileQuestion, run: forms.ask });
  const filing: Action = { label: isLetter ? 'Record the answer' : 'Record the filing', icon: Check, run: forms.recordFiling };
  const pay: Action = taxReturn.linked_invoice_id
    ? { label: 'Go to the invoice', icon: Banknote, run: forms.openInvoice }
    : { label: 'Record a payment', icon: Banknote, run: forms.recordPayment };
  const bill = billAction(taxReturn) === 'Send the bill'
    ? [{ label: 'Send the bill', icon: Send, run: forms.sendBill }]
    : [];
  const collect = [...bill, ...(bill.length && taxReturn.linked_invoice_id ? [] : [pay])];
  const first = ([main, ...others]: Action[], rest: Action[] = []): StepActions => ({ main, others: [...others, ...rest] });

  switch (taxReturn.next_step?.key) {
    case 'check_papers':
      return { main: ask('Ask for papers'), others: go('Papers are all in', to.prepare) };
    case 'wait_papers': {
      const start = isLetter ? [] : go('Start without it', to.prepare);
      return first([...(forms.receive ? [{ label: 'It’s here', icon: FileInput, run: forms.receive }] : []), ...start]);
    }
    case 'start':
      return first([...go('Start preparing', to.prepare, ArrowRight), ask('Ask for something else')]);
    case 'set_preparer':
      return { main: { label: 'Choose who prepared it', icon: UserRound, run: forms.choosePreparer }, others: [] };
    case 'prepare':
    case 'fix':
    case 'needs_review':
      // A letter is never sent for review.
      if (isLetter) return { main: filing, others: [ask('Ask for a paper')] };
      return { reviewer: to.review && to.review.id !== taxReturn.stage?.id ? 'send' : undefined, others: [ask('Ask for a paper')] };
    case 'review':
      return {
        main: { label: 'Approve', icon: Check, tone: 'success', run: () => forms.review('approve') },
        others: [],
      };
    case 'with_reviewer':
      return { reviewer: 'change', others: [] };
    case 'sign':
      return { main: { label: 'Add the signed form', icon: PenLine, run: forms.addSignedForm }, others: [{ label: 'Signature not needed', run: forms.waiveSignature }] };
    case 'file':
      return { main: filing, others: catchUp('filing') };
    case 'fix_filing':
    case 'record_filing':
      return { main: filing, others: [] };
    case 'pickup_owing':
      return first(collect, [...catchUp('ready_for_pickup'), ...go('Close it, they’ll pay later', to.done)]);
    case 'pickup':
      return first([...go('They picked up, close it', to.done, Check)], catchUp('ready_for_pickup'));
    case 'letter':
      return { main: filing, others: [ask('Ask for a paper')] };
    case 'letter_pickup':
      return first(billOf(taxReturn).balance_cents > 0 ? [...collect, ...go('Close it, they’ll pay later', to.done)] : go('They picked up, close it', to.done, Check));
    case 'letter_close':
      return first(go('Close it', to.done, Check), billOf(taxReturn).balance_cents > 0 ? collect : []);
    case 'finished':
      return first(billOf(taxReturn).balance_cents > 0 ? collect : []);
    default:
      return { others: [] };
  }
}

/** What this return needs next, and the button that does it. After a save it shows the step after that by itself. */
export function TaxReturnNextStep({ taxReturn, stages, people, move, forms, onSaved }: Props): ReactElement {
  const heading = useRef<HTMLHeadingElement>(null);
  const step = taxReturn.next_step;
  const actions = actionsFor(taxReturn, stages, move, forms);
  const done = step?.waiting_on === 'done';

  // The button that was pressed goes away with its step. Left on nothing, the focus comes back here, to what's next.
  const seen = useRef(step?.text);
  useEffect(() => {
    if (seen.current === step?.text) return undefined;
    seen.current = step?.text;
    const timer = window.setTimeout(() => {
      const focused = document.activeElement;
      if (!focused || focused === document.body) heading.current?.focus({ preventScroll: true });
    }, 250);
    return () => window.clearTimeout(timer);
  }, [step?.text]);

  return (
    <section aria-label="Next step" className={cn('rounded-2xl border border-l-[5px] bg-white px-4 py-4 sm:px-5', done ? 'border-neutral-200 border-l-success-600' : 'border-primary-200 border-l-primary-700')}>
      <div className="flex flex-col gap-4 lg:flex-row lg:items-center lg:justify-between lg:gap-8">
        <div className="min-w-0">
          <p className="text-[0.8125rem] font-semibold text-neutral-600">{done ? 'Done' : 'Next step'}</p>
          <h2 ref={heading} tabIndex={-1} className="rounded font-display text-xl font-bold leading-snug tracking-tight text-neutral-950 wrap-anywhere focus:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
            {step?.text ?? taxReturn.stage?.name ?? 'Not in a stage yet'}
          </h2>
          {step?.detail && <p className="mt-0.5 text-[0.9375rem] leading-6 text-neutral-700 wrap-anywhere">{step.detail}</p>}
        </div>
        <div className="flex shrink-0 flex-col gap-2 sm:flex-row sm:flex-wrap sm:items-end">
          {actions.reviewer && <ReviewerStep key={taxReturn.reviewed_by?.id ?? 'none'} use={actions.reviewer} {...{ taxReturn, stages, people, move, onSaved }} />}
          {actions.main && <StepButton key={actions.main.label} action={actions.main} main disabled={move.busy} loading={move.busy && !move.asking} />}
          {actions.others.map((action) => <StepButton key={action.label} action={action} disabled={move.busy} />)}
        </div>
      </div>
    </section>
  );
}

function StepButton({ action, main = false, disabled, loading }: { action: Action; main?: boolean; disabled: boolean; loading?: boolean }): ReactElement {
  const Icon = action.icon;
  return (
    <Button type="button" wrap variant={main ? action.tone ?? 'primary' : 'outline'} disabled={disabled} loading={loading} onClick={action.run}>
      {Icon && <Icon aria-hidden="true" className="mr-2 h-4 w-4 shrink-0" />}{action.label}
    </Button>
  );
}

/** Sending for review names the reviewer in the same place; while it waits, the same picker changes who has it. */
function ReviewerStep({ use, taxReturn, stages, people, move, onSaved }: Omit<Props, 'forms'> & { use: 'send' | 'change' }): ReactElement {
  const context = useTaxPractice();
  const [reviewer, setReviewer] = useState(taxReturn.reviewed_by?.id ? String(taxReturn.reviewed_by.id) : '');
  const [busy, run] = useSingleFlight();

  function choose(value: string): void {
    setReviewer(value);
    if (use === 'send') return;
    void run(async () => {
      try {
        const saved = await taxPracticeApi.updateReturn(taxReturn.id, { reviewed_by_id: value ? Number(value) : null });
        onSaved(saved);
        move.say({ tone: 'success', text: saved.reviewed_by ? `${saved.reviewed_by.name} will review it.` : 'Nobody is set to review it now.' });
      } catch (error) {
        setReviewer(taxReturn.reviewed_by?.id ? String(taxReturn.reviewed_by.id) : '');
        move.say({ tone: 'error', text: `${validationMessage(error, 'The reviewer couldn’t be saved.')} Nothing was changed.` });
      }
    });
  }

  const stage = stagesFor(taxReturn, stages).review;
  return <>
    <div className="sm:w-52">
      <PersonSelect label="Who reviews it" value={reviewer} current={taxReturn.reviewed_by} people={people} userId={context.user_id} disabled={busy || move.busy} onChange={choose} />
    </div>
    {use === 'send' && stage && (
      <Button type="button" loading={move.busy && !move.asking} onClick={() => move.start(stage, { reviewerId: reviewer ? Number(reviewer) : null })}>
        <Send aria-hidden="true" className="mr-2 h-4 w-4" />Send for review
      </Button>
    )}
  </>;
}

/** What came of the last thing done here, and the way out when the server refused it. */
export function ReturnMessages({ taxReturn, stages, move, forms, children }: Omit<Props, 'people' | 'onSaved'> & { children?: ReactNode }): ReactElement {
  const { blocked, message } = move;
  const review = stagesFor(taxReturn, stages).review;
  const signed = signatureComplete(taxReturn.signature_status);
  return (
    <div aria-live="polite" className="space-y-3 empty:hidden">
      {message && <Alert tone={message.tone} className="py-2.5">{message.text}</Alert>}
      {blocked && blocked.reason === 'signature' && signed && (
        <Alert tone="success" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{taxReturn.signature_status === 'signed' ? 'The return is marked signed.' : 'The signature is marked as not needed.'} You can move it on now.</span>
          <Button type="button" variant="outline" disabled={move.busy} onClick={() => move.start(blocked.stage)}>Move to {blocked.stage.name}</Button>
        </Alert>
      )}
      {blocked && !(blocked.reason === 'signature' && signed) && (
        <Alert tone="warning" className="space-y-3">
          <p>{blocked.text}</p>
          <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap">
            {blocked.reason === 'signature' ? <>
              <Button type="button" variant="outline" disabled={move.busy} onClick={forms.addSignedForm}>Add the signed form</Button>
              <Button type="button" variant="outline" loading={move.busy} onClick={() => move.markSignature('signed')}>Mark as signed</Button>
              <Button type="button" variant="ghost" disabled={move.busy} onClick={forms.waiveSignature}>Signature not needed</Button>
            </> : review && review.id !== taxReturn.stage?.id && (
              <Button type="button" variant="outline" disabled={move.busy} onClick={() => move.start(review)}>Send for review</Button>
            )}
          </div>
        </Alert>
      )}
      {children}
    </div>
  );
}
