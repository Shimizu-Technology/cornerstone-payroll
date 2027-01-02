import { useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { ArrowLeft, Pencil, Phone } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import {
  NOTICE_CATEGORY_LABELS, PRIORITY_LABELS, returnAgency, returnFiledText, returnOrigin, returnTitle, TAX_DATE_ERROR, taxClientPath, validTaxDate, validationMessage,
} from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import { taxPracticeApi, type TaxPersonReference, type TaxReturnDetail, type TaxWorkflowStage } from '@/services/tax-practice';
import { FoldButton } from './ReturnCard';
import { DetailItem } from './TaxFormParts';
import { PersonSelect } from './TaxPickers';
import { useTaxPractice } from './TaxPracticeContext';
import { PersonPicker, StatusPicker } from './TaxReturnRows';
import type { ReturnMove } from './useReturnMove';
import { useReturnDraft } from './useReturnDraft';
import { useSingleFlight } from './useSingleFlight';

/** Back to the page the return was opened from. */
export function ReturnBackLink(): ReactElement {
  const { path, label } = returnOrigin(useTaxPractice());
  return (
    <Link to={path} aria-label={`Back to ${label}`} className="-ml-1 inline-flex min-h-11 items-center gap-1.5 rounded-full px-1 pr-3 text-sm font-semibold text-neutral-700 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-9 sm:pointer-coarse:min-h-11">
      <ArrowLeft aria-hidden="true" className="h-4 w-4" />{label}
    </Link>
  );
}

interface Props {
  taxReturn: TaxReturnDetail;
  stages: TaxWorkflowStage[];
  people: TaxPersonReference[];
  move: ReturnMove;
  onSaved: (saved: TaxReturnDetail) => void;
  onEdit: () => void;
}

/** Whose return it is, how to reach them, where it stands and who has it. */
export function TaxReturnHeader({ taxReturn, stages, people, move, onSaved, onEdit }: Props): ReactElement {
  const context = useTaxPractice();
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [told, setTold] = useState<string>();
  const [details, setDetails] = useState(false);
  const isLetter = taxReturn.return_type === 'notice';
  const { client } = taxReturn;
  const late = taxReturn.late && <Badge variant="danger">Late</Badge>;

  function savePerson(field: 'assigned_to_id' | 'reviewed_by_id', value: string): void {
    void run(async () => {
      setFailure(undefined);
      setTold(undefined);
      try {
        const saved = await taxPracticeApi.updateReturn(taxReturn.id, { [field]: value ? Number(value) : null });
        onSaved(saved);
        const name = (field === 'assigned_to_id' ? saved.assigned_to : saved.reviewed_by)?.name ?? 'Nobody';
        setTold(field === 'assigned_to_id' ? `${name} has it now.` : `${name} will review it.`);
      } catch (error) {
        setFailure(`${validationMessage(error, 'That couldn’t be saved.')} Nothing was changed.`);
      }
    });
  }

  return (
    <header className="space-y-2">
      <div className="flex flex-col gap-x-6 gap-y-3 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0 space-y-0.5">
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950">
            <Link to={taxClientPath(taxReturn.tax_client_id)} className="rounded underline-offset-4 wrap-anywhere hover:text-primary-800 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
              {taxReturn.client_display_name ?? 'Tax client'}
            </Link>
          </h1>
          <p className="flex flex-wrap items-center gap-x-2 gap-y-1 text-[0.9375rem] text-neutral-700">
            <span className="wrap-anywhere">{returnTitle(taxReturn)}{isLetter && taxReturn.notice_number && ` · ${taxReturn.notice_number}`}{!isLetter && ` · ${taxReturn.due_on ? `Due ${formatDate(taxReturn.due_on)}` : 'No due date'}`}{!isLetter && returnFiledText(taxReturn) && ` · ${returnFiledText(taxReturn)}`}</span>
            {isLetter && <Badge variant="outline">{returnAgency(taxReturn)}</Badge>}
            {late}
            {taxReturn.priority && taxReturn.priority !== 'normal' && <Badge variant="warning">{PRIORITY_LABELS[taxReturn.priority]} priority</Badge>}
          </p>
          {client && (
            <p className="flex flex-wrap items-center gap-x-4 text-sm text-neutral-700">
              {client.phone ? (
                <a href={`tel:${client.phone.replace(/[^\d+]/g, '')}`} className="inline-flex min-h-11 items-center gap-1.5 rounded font-semibold text-primary-800 underline underline-offset-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-7 sm:pointer-coarse:min-h-11">
                  <Phone aria-hidden="true" className="h-3.5 w-3.5 shrink-0" />{client.phone}
                </a>
              ) : <span>No phone</span>}
              <span className="wrap-anywhere">{client.email ?? 'No email'}</span>
              {client.mailing_address && <span className="wrap-anywhere">{client.mailing_address}</span>}
            </p>
          )}
        </div>
        <div className="grid shrink-0 grid-cols-2 gap-2 sm:w-[21rem]">
          <StatusPicker
            item={taxReturn} stages={stages} busy={move.busy || stages.length === 0}
            onStage={(_, value) => {
              const stage = stages.find((item) => String(item.id) === value);
              if (stage) move.start(stage);
            }}
          />
          <PersonPicker item={taxReturn} people={people} userId={context.user_id} busy={busy} onPerson={(_, value) => savePerson('assigned_to_id', value)} />
          <div className="col-span-2 sm:text-right"><FoldButton label="Details" open={details} onOpenChange={setDetails} /></div>
        </div>
      </div>
      {isLetter && <AnswerBy taxReturn={taxReturn} onSaved={onSaved} />}
      <div aria-live="polite" className="empty:hidden">
        {failure && <Alert tone="error">{failure}</Alert>}
        {told && <p className="text-sm text-success-800">{told}</p>}
      </div>
      {details && (
        <div className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4">
          <dl className="grid grid-cols-2 gap-4 sm:grid-cols-3 lg:grid-cols-4">
            <DetailItem label="Agency" value={returnAgency(taxReturn)} />
            <DetailItem label={isLetter ? "What the letter is about" : "Form"} value={taxReturn.form_type && taxReturn.form_type !== 'general' ? taxReturn.form_type : 'Not set'} />
            <DetailItem label="Priority" value={PRIORITY_LABELS[taxReturn.priority ?? 'normal']} />
            {!isLetter && <DetailItem label="Received" value={taxReturn.received_at ? formatGuamDate(taxReturn.received_at) : 'Not recorded'} />}
            {taxReturn.completed_at && <DetailItem label="Finished" value={formatGuamDate(taxReturn.completed_at)} />}
            {isLetter && <>
              {taxReturn.notice_category && <DetailItem label="Kind of letter" value={NOTICE_CATEGORY_LABELS[taxReturn.notice_category]} />}
              {taxReturn.notice_routing?.letter?.printed_on && <DetailItem label="Date on the letter" value={formatDate(taxReturn.notice_routing.letter.printed_on)} />}
              {taxReturn.notice_received_on && <DetailItem label="Letter came in" value={formatDate(taxReturn.notice_received_on)} />}
              {taxReturn.notice_number && <DetailItem label="Notice number" value={taxReturn.notice_number} />}
              {taxReturn.payroll_notice_reference && <DetailItem label="Payroll notice reference" value={taxReturn.payroll_notice_reference} />}
            </>}
          </dl>
          <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
            {/* A letter never needs a review. */}
            {!isLetter && (
              <div className="sm:w-64">
                <PersonSelect
                  label="Reviewer"
                  value={taxReturn.reviewed_by?.id ? String(taxReturn.reviewed_by.id) : ''}
                  current={taxReturn.reviewed_by} people={people} userId={context.user_id} disabled={busy}
                  onChange={(value) => savePerson('reviewed_by_id', value)}
                />
              </div>
            )}
            <Button type="button" variant="outline" onClick={onEdit}><Pencil aria-hidden="true" className="mr-2 h-4 w-4" />Edit details</Button>
          </div>
          <p className="text-xs text-neutral-600">All dates and times on this page are Guam time.</p>
        </div>
      )}
    </header>
  );
}

const answerByDraft = (taxReturn: TaxReturnDetail) => ({ dueOn: taxReturn.due_on ?? '' });

/** The one date a letter turns on, set right at the top as soon as the letter has been read. */
function AnswerBy({ taxReturn, onSaved }: { taxReturn: TaxReturnDetail; onSaved: (saved: TaxReturnDetail) => void }): ReactElement {
  const { draft, edit, settle } = useReturnDraft(taxReturn, answerByDraft);
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [told, setTold] = useState('');
  const changed = draft.dueOn !== (taxReturn.due_on ?? '');

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (draft.dueOn && !validTaxDate(draft.dueOn)) { setFailure(TAX_DATE_ERROR); return; }
    void run(async () => {
      setFailure(undefined);
      try {
        const saved = await taxPracticeApi.updateReturn(taxReturn.id, { due_on: draft.dueOn || null });
        settle(draft);
        onSaved(saved);
        setTold(saved.due_on ? `Answer by ${formatDate(saved.due_on)}. Saved.` : 'No answer-by date. Saved.');
      } catch (error) {
        setFailure(`${validationMessage(error, 'The date couldn’t be saved.')} Nothing was changed.`);
      }
    });
  }

  return (
    <form noValidate onSubmit={submit} className="flex flex-wrap items-end gap-2">
      <div className="w-44">
        <Input label="Answer by" type="date" value={draft.dueOn} error={failure} onChange={(event) => { setTold(''); setFailure(undefined); edit({ dueOn: event.target.value }); }} />
      </div>
      {changed && <Button type="submit" variant="outline" loading={busy}>Save date</Button>}
      <p role="status" className={told ? 'pb-2.5 text-sm text-success-800' : 'sr-only'}>{told}</p>
    </form>
  );
}
