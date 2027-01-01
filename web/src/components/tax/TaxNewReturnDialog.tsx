import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Check, Plus } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import {
  CLIENT_TYPE_LABELS, DOCUMENT_ASK_SUGGESTIONS, errorCode, guamToday, JURISDICTION_LABELS, PRIORITY_LABELS, readTaxSession,
  RETURN_TYPE_LABELS, startReturnDraftKey, taxClientPath, validationMessage, writeTaxSession,
} from '@/lib/tax-practice';
import {
  checkStartDraft, emptyStartDraft, MAX_PAPERS, newClientName, OTHER_FORM, OTHER_RETURN_TYPES, readStartDraft, START_FORMS, startDueDate,
  startForm, startInput, startJurisdiction, startLabel, startPapers, startReturnType, startStage, storedStartDraft,
  type StartDraft, type StartErrors, type StartField,
} from '@/lib/tax-new-return';
import { cn } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  taxPracticeApi, type TaxClientMatch, type TaxClientType, type TaxJurisdiction, type TaxPersonReference, type TaxPriority,
  type TaxReturnSummary, type TaxReturnType, type TaxWorkflowStage,
} from '@/services/tax-practice';
import { Segmented, TaxDialog } from './TaxFormParts';
import { ClientPicker, PersonSelect } from './TaxPickers';
import { useTaxPractice } from './TaxPracticeContext';
import { useSingleFlight } from './useSingleFlight';

const FORM_ID = 'tax-start-return-form';
const PAPER_MAX = 120;
/** What the firm's clients are matched on. */
const IDENTITY: readonly (keyof StartDraft)[] = ['who', 'client_type', 'first_name', 'last_name', 'business_name', 'phone'];
const JURISDICTIONS: TaxJurisdiction[] = ['guam', 'federal', 'both', 'other'];

/** A client chosen before the form opens. */
export interface NewReturnClient { id: number; name: string; type: TaxClientType }

interface TaxNewReturnDialogProps {
  open: boolean;
  stages: TaxWorkflowStage[];
  people?: TaxPersonReference[];
  /** Start with this client (from the client's page). */
  clientId?: number | null;
  /** That client, once it has loaded. */
  client?: NewReturnClient;
  /** Start with someone new, filled in from what was typed to look for them. Keep the same object while the form is open. */
  typed?: Partial<StartDraft>;
  onClose: () => void;
  onStarted: (started: TaxReturnSummary) => void;
}

/** What a refusal carries besides its message. */
function refusal(error: unknown): { matches: TaxClientMatch[]; saved?: TaxReturnSummary } {
  const data = (error instanceof ApiError ? error.data : undefined) as { matches?: unknown; return?: TaxReturnSummary } | undefined;
  return { matches: Array.isArray(data?.matches) ? data.matches as TaxClientMatch[] : [], saved: data?.return };
}

/** The firm already has someone by this name, phone or business: use them, or say it's someone else. */
function KnownClients({ message, matches, name, busy, onUse, onAddAnother }: {
  message: string; matches: TaxClientMatch[]; name: string; busy: boolean; onUse: (match: TaxClientMatch) => void; onAddAnother: () => void;
}): ReactElement {
  return (
    <Alert role="alert" className="space-y-3">
      <p><span className="font-semibold">{message}</span> Nothing was saved yet.</p>
      <ul aria-label="Clients we have" className="space-y-2">
        {matches.map((match) => (
          <li key={match.id} className="flex flex-col gap-2 rounded-xl border border-warning-200 bg-white p-3 sm:flex-row sm:items-center sm:justify-between">
            <span className="min-w-0">
              <span className="block break-words font-semibold text-neutral-950">{match.name}</span>
              <span className="block break-words text-xs text-neutral-600">
                {[match.business_name !== match.name && match.business_name, match.phone, match.archived && 'Archived'].filter(Boolean).join(' · ') || 'No phone saved'}
              </span>
            </span>
            {match.archived ? (
              <Link to={taxClientPath(match.id)} className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-4">
                Open to make active
              </Link>
            ) : (
              <Button type="button" variant="outline" disabled={busy} onClick={() => onUse(match)}>Use this client</Button>
            )}
          </li>
        ))}
      </ul>
      <Button type="button" variant="outline" wrap disabled={busy} onClick={onAddAnother}>It’s someone else. Add another {name}</Button>
    </Alert>
  );
}

/** Papers to ask for: the common ones on one scrolling line, and a box for anything else. */
function PaperPicker({ draft, error, busy, onChange }: {
  draft: StartDraft; error?: string; busy: boolean; onChange: (changes: Partial<StartDraft>) => void;
}): ReactElement {
  const common = DOCUMENT_ASK_SUGGESTIONS.map((item) => item.label);
  const labels = [...common, ...draft.papers.filter((paper) => !common.includes(paper))];
  const toggle = (label: string) => onChange({
    papers: draft.papers.includes(label) ? draft.papers.filter((paper) => paper !== label) : [...draft.papers, label],
  });
  const addTyped = () => {
    const typed = draft.paper.trim().toLowerCase();
    if (!typed) return;
    const known = common.find((label) => label.toLowerCase() === typed);
    onChange({ paper: '', papers: known && !draft.papers.includes(known) ? [...draft.papers, known] : startPapers(draft) });
  };
  return (
    <div className="flex min-w-0 flex-col gap-4">
      <div role="group" aria-label="Papers to ask for" data-scroll-row className="-m-1 flex gap-1.5 overflow-x-auto p-1 [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
        {labels.map((label) => {
          const on = draft.papers.includes(label);
          return (
            <button
              key={label}
              type="button"
              aria-pressed={on}
              disabled={busy || (!on && draft.papers.length >= MAX_PAPERS)}
              onClick={() => toggle(label)}
              className={cn(
                'inline-flex min-h-11 max-w-[16rem] shrink-0 items-center gap-1.5 rounded-full border px-4 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:opacity-60',
                on ? 'border-primary-700 bg-primary-700 text-white' : 'border-neutral-300 bg-white text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60',
              )}
            >
              {on && <Check aria-hidden="true" className="h-4 w-4 shrink-0" />}
              <span className="truncate">{label}</span>
            </button>
          );
        })}
      </div>
      <div className="flex items-start gap-2">
        <div className="min-w-0 flex-1">
          <Input
            label="Another paper (optional)"
            placeholder="For example, bank statement for June"
            autoComplete="off"
            maxLength={PAPER_MAX}
            value={draft.paper}
            error={error}
            onChange={(event) => onChange({ paper: event.target.value })}
            onKeyDown={(event) => {
              // Enter adds the paper; it doesn't start the return.
              if (event.key !== 'Enter' || !draft.paper.trim()) return;
              event.preventDefault();
              addTyped();
            }}
          />
        </div>
        <Button type="button" variant="outline" aria-label="Add paper" className="mt-[1.625rem]" disabled={busy || !draft.paper.trim()} onClick={addTyped}>
          <Plus aria-hidden="true" className="h-4 w-4" />
        </Button>
      </div>
    </div>
  );
}

function papersNote(draft: StartDraft): string {
  if (draft.who === 'new' && !draft.email.trim()) return 'These go on the return’s list. There’s no email for this client, so tell them yourself.';
  return `These go on the return’s list. If client emails are on, the client gets one email in about 5 minutes. It names the return, never the papers.${draft.who === 'new' ? ' They can send files online once you invite them to their portal.' : ''}`;
}

/** New return: whoever it's for, the return, its fee and the papers to ask for, in one save. */
export function TaxNewReturnDialog({ open, stages, people = [], clientId, client, typed, onClose, onStarted }: TaxNewReturnDialogProps): ReactElement {
  const context = useTaxPractice();
  const draftKey = startReturnDraftKey(context);
  const userId = context.user_id;
  const today = guamToday();
  const [draft, setDraft] = useState<StartDraft>(() => emptyStartDraft());
  const [restored, setRestored] = useState(false);
  const [errors, setErrors] = useState<StartErrors>({});
  const [failure, setFailure] = useState<string>();
  const [known, setKnown] = useState<{ message: string; matches: TaxClientMatch[] }>();
  const [saved, setSaved] = useState<TaxReturnSummary>();
  const [busy, run] = useSingleFlight();
  const formRef = useRef<HTMLFormElement>(null);
  // The stages being loaded for a save, dropped when the form goes away first.
  const stageLoad = useRef<AbortController>(null);
  // Goes up with each refused save, to move the cursor to the first problem.
  const [refusals, setRefusals] = useState(0);

  useEffect(() => {
    if (!open) return;
    setErrors({});
    setFailure(undefined);
    setKnown(undefined);
    setSaved(undefined);
    if (typed && Object.keys(typed).length > 0) {
      // They just looked for this person, so an older unfinished form isn't about them.
      setRestored(false);
      setDraft({ ...emptyStartDraft(), ...typed });
      return;
    }
    let stored = readStartDraft(readTaxSession(draftKey));
    // What was typed for someone else never carries over to this client.
    if (stored && clientId && (stored.who !== 'have' || stored.tax_client_id !== clientId)) {
      writeTaxSession(draftKey, null);
      stored = null;
    }
    setRestored(Boolean(stored));
    setDraft(stored ?? { ...emptyStartDraft(), ...(clientId ? { who: 'have' as const, tax_client_id: clientId } : {}) });
  }, [open, draftKey, clientId, typed]);

  useEffect(() => (open ? () => stageLoad.current?.abort() : undefined), [open]);

  // The client's name arrives after the form opens when it starts from the client's page.
  useEffect(() => {
    if (!open || !client) return;
    setDraft((current) => (current.tax_client_id === client.id ? { ...current, client_name: client.name, chosen_type: client.type } : current));
  }, [open, client]);

  useEffect(() => {
    if (refusals === 0) return;
    const form = formRef.current;
    const first = form?.querySelector<HTMLElement>('[aria-invalid="true"]') ?? form?.querySelector<HTMLElement>('[data-start-problem]');
    first?.focus({ preventScroll: true });
    first?.scrollIntoView?.({ block: 'center' });
  }, [refusals]);

  const update = (changes: Partial<StartDraft>) => {
    const fixed = Object.keys(changes) as (keyof StartDraft)[];
    // Saying "someone else" was about the person typed then.
    const otherPerson = fixed.some((field) => IDENTITY.includes(field));
    const next = { ...draft, ...(otherPerson ? { confirmed_client_ids: [] } : {}), ...changes };
    writeTaxSession(draftKey, storedStartDraft(next));
    setDraft(next);
    setErrors((current) => {
      const left = { ...current };
      fixed.forEach((field) => { delete left[field === 'tax_client_id' ? 'client' : field as StartField]; });
      // A duplicate is named on the form, and a different year, type or client settles it too.
      if (fixed.some((field) => ['tax_year', 'tax_client_id', 'other_type', 'other_form'].includes(field))) delete left.form;
      if (fixed.includes('papers')) delete left.paper;
      return left;
    });
    if (otherPerson) setKnown(undefined);
    return next;
  };

  const refuse = (found: StartErrors, message?: string) => {
    setErrors(found);
    setFailure(message);
    setRefusals((count) => count + 1);
  };

  function handleRefusal(error: unknown, sent: StartDraft): void {
    const { matches, saved: already } = refusal(error);
    const subject = sent.who === 'have' ? sent.client_name || 'This client' : newClientName(sent);
    const form = startForm(sent) === OTHER_FORM ? sent.other_form.trim() : startForm(sent);
    switch (errorCode(error)) {
      case 'tax_client_exists':
        setKnown({ message: error instanceof ApiError ? error.message : 'We already have this client.', matches });
        return refuse({});
      case 'start_already_saved':
        setSaved(already);
        return refuse({}, 'This return was already started with what you typed the first time. Open it to change the rest.');
      case 'tax_return_duplicate':
        return refuse({
          form: `${subject} already has a ${sent.tax_year} ${RETURN_TYPE_LABELS[startReturnType(sent)].toLowerCase()} return${form ? ` on Form ${form}` : ''}. Change the year or form.`,
        });
      case 'tax_client_archived':
        return refuse({}, 'This client is archived. Make them active on their page before adding a return. Nothing was saved.');
      default: {
        if (!(error instanceof ApiError) || error.status === 0 || error.status >= 500) {
          return refuse({}, 'We couldn’t tell whether that saved. Try again: it won’t be added twice.');
        }
        const message = error.status === 404 && sent.who === 'have'
          ? 'Something you chose isn’t there any more. Check the client, the stage and who it’s assigned to.'
          : validationMessage(error, 'The return couldn’t be started.').replace(/\.?$/, '.');
        return refuse({}, `${message} Nothing was saved.`);
      }
    }
  }

  function save(sending: StartDraft): void {
    void run(async () => {
      setFailure(undefined);
      setSaved(undefined);
      const found = checkStartDraft(sending, today);
      if (Object.keys(found).length > 0) return refuse(found);
      setErrors({});
      // The key outlives a reload, even when nothing was typed.
      writeTaxSession(draftKey, storedStartDraft(sending));
      let known = stages;
      if (known.length === 0 && sending.stage_id === null) {
        // The page's list hasn't loaded, or couldn't. Without it the return would start in no stage.
        const leaving = new AbortController();
        stageLoad.current = leaving;
        try {
          known = await taxPracticeApi.listWorkflowStages(leaving.signal);
        } catch {
          if (leaving.signal.aborted) return;
          return refuse({}, 'We couldn’t load your stages, so nothing was saved. Check your connection and try again.');
        }
        // They went back before anything was sent, so nothing is started.
        if (leaving.signal.aborted) return;
      }
      try {
        const started = await taxPracticeApi.startReturn(startInput(sending, known, today));
        writeTaxSession(draftKey, null);
        onStarted(started.return);
      } catch (error) {
        handleRefusal(error, sending);
      }
    });
  }

  const submit = (event: FormEvent) => {
    event.preventDefault();
    setKnown(undefined);
    save(draft);
  };
  const discard = () => {
    writeTaxSession(draftKey, null);
    onClose();
  };
  const openSaved = (started: TaxReturnSummary) => {
    writeTaxSession(draftKey, null);
    onStarted(started);
  };

  const isNew = draft.who === 'new';
  const person = draft.client_type === 'individual';
  const form = startForm(draft);
  const papers = startPapers(draft);
  const stage = startStage(draft, stages);
  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      wide
      title="New return"
      footer={<>
        <Button type="button" variant="ghost" onClick={discard} disabled={busy}>Cancel</Button>
        <Button type="submit" form={FORM_ID} loading={busy} loadingLabel="Starting…">{startLabel(draft)}</Button>
      </>}
    >
      <form ref={formRef} id={FORM_ID} noValidate onSubmit={submit} className="space-y-5">
        {restored && <Alert tone="info">We kept the return you were starting. Pick up where you left off, or cancel to discard it.</Alert>}
        {failure && (
          <Alert tone="error" data-start-problem tabIndex={-1} className="focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-danger-300">
            {failure}
            {saved && <Button type="button" variant="outline" className="mt-3 flex" onClick={() => openSaved(saved)}>Open the return</Button>}
          </Alert>
        )}
        {known && (
          <div data-start-problem tabIndex={-1} className="rounded-xl focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
            <KnownClients
              message={known.message}
              matches={known.matches}
              name={newClientName(draft)}
              busy={busy}
              onUse={(match) => update({ who: 'have', tax_client_id: match.id, client_name: match.name, chosen_type: match.client_type })}
              onAddAnother={() => {
                // Only the people shown here; anyone new to the list is asked about again.
                const ids = [...new Set([...draft.confirmed_client_ids, ...known.matches.map((match) => match.id)])];
                setKnown(undefined);
                save(update({ confirmed_client_ids: ids }));
              }}
            />
          </div>
        )}

        <Segmented<'new' | 'have'>
          label="Who is it for?"
          value={draft.who}
          disabled={busy}
          options={[{ value: 'new', label: 'Someone new' }, { value: 'have', label: 'A client we have' }]}
          onChange={(who) => update({ who })}
        />
        {!isNew ? (
          <ClientPicker
            value={draft.tax_client_id}
            name={draft.client_name}
            error={errors.client}
            showDetails
            emptyHint="No active client matches. Choose Someone new to add them."
            onPick={(picked) => update({
              tax_client_id: picked?.id ?? null, client_name: picked?.display_name ?? '', chosen_type: picked?.client_type ?? null,
            })}
          />
        ) : (
          <div className="space-y-3">
            <Segmented<TaxClientType>
              label="Client type"
              hideLabel
              value={draft.client_type}
              disabled={busy}
              options={(['individual', 'business'] as const).map((value) => ({ value, label: CLIENT_TYPE_LABELS[value] }))}
              onChange={(value) => update({ client_type: value })}
            />
            <div className="grid gap-3 sm:grid-cols-2">
              {person ? <>
                <Input label="First name" autoComplete="off" maxLength={100} value={draft.first_name} error={errors.first_name} onChange={(event) => update({ first_name: event.target.value })} />
                <Input label="Last name" autoComplete="off" maxLength={100} value={draft.last_name} error={errors.last_name} onChange={(event) => update({ last_name: event.target.value })} />
              </> : (
                <div className="sm:col-span-2">
                  <Input label="Business name" autoComplete="off" maxLength={200} value={draft.business_name} error={errors.business_name} onChange={(event) => update({ business_name: event.target.value })} />
                </div>
              )}
              <div className="sm:col-span-2">
                <Input label="Address (optional)" placeholder="Street, village" autoComplete="off" value={draft.mailing_address} onChange={(event) => update({ mailing_address: event.target.value })} />
              </div>
              <Input label="Phone (optional)" type="tel" autoComplete="off" maxLength={200} value={draft.phone} onChange={(event) => update({ phone: event.target.value })} />
              <Input label="Email (optional)" type="email" autoComplete="off" value={draft.email} error={errors.email} onChange={(event) => update({ email: event.target.value })} />
              {person && <>
                <Input label="Birth date (optional)" type="date" max={today} value={draft.date_of_birth} error={errors.date_of_birth} onChange={(event) => update({ date_of_birth: event.target.value })} />
                <Input label="Business name (optional)" autoComplete="off" maxLength={200} value={draft.business_name} onChange={(event) => update({ business_name: event.target.value })} />
              </>}
            </div>
            <p className="text-sm text-neutral-600">Social Security numbers stay in your tax software, not here.</p>
          </div>
        )}

        <fieldset className="space-y-3 border-t border-neutral-200 pt-4">
          <legend className="float-left mb-3 w-full text-sm font-bold text-neutral-950">The return</legend>
          <div className="clear-both grid grid-cols-2 gap-3">
            <Input label="Tax year" inputMode="numeric" maxLength={4} value={draft.tax_year} error={errors.tax_year} onChange={(event) => update({ tax_year: event.target.value.replace(/\D/g, '') })} />
            <Select label="Form" value={form} error={errors.form} onChange={(event) => update({ form: event.target.value })}>
              {form === '' && <option value="" disabled>Choose the form</option>}
              {START_FORMS.map((item) => <option key={item.value} value={item.value}>{item.label}</option>)}
              <option value={OTHER_FORM}>Something else</option>
            </Select>
            {form === OTHER_FORM && <>
              <Select label="Type" value={draft.other_type} onChange={(event) => update({ other_type: event.target.value as TaxReturnType })}>
                {OTHER_RETURN_TYPES.map((value) => <option key={value} value={value}>{RETURN_TYPE_LABELS[value]}</option>)}
              </Select>
              <Input label="Form name (optional)" placeholder="For example 1040-X" autoComplete="off" value={draft.other_form} onChange={(event) => update({ other_form: event.target.value })} />
            </>}
            <Input label="Due date" type="date" value={startDueDate(draft, today)} onChange={(event) => update({ due_on: event.target.value })} />
            <Input label="Our fee (optional)" inputMode="decimal" placeholder="0.00" autoComplete="off" value={draft.fee} error={errors.fee} onChange={(event) => update({ fee: event.target.value })} />
            <div className="col-span-2">
              <PersonSelect label="Assigned to" value={draft.assigned_to_id} people={people} userId={userId} onChange={(value) => update({ assigned_to_id: value })} />
            </div>
          </div>
        </fieldset>

        <fieldset className="min-w-0 space-y-3 border-t border-neutral-200 pt-4">
          <legend className="float-left mb-3 w-full text-sm font-bold text-neutral-950">Papers to ask for</legend>
          <div className="clear-both min-w-0">
            <PaperPicker draft={draft} error={errors.paper} busy={busy} onChange={update} />
          </div>
          {papers.length > 0 && <p data-testid="start-papers-note" className="text-sm text-neutral-600">{papersNote(draft)}</p>}
        </fieldset>

        <details className="border-t border-neutral-200 pt-2">
          <summary className="flex min-h-11 cursor-pointer items-center gap-1 text-sm font-semibold text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
            More choices
            <span className="truncate font-normal text-neutral-600">{stage ? `· Starts in ${stage.name}` : '· No stage yet'}</span>
          </summary>
          <div className="space-y-3 pb-1 pt-2">
            <div className="grid gap-3 sm:grid-cols-2">
              <Select label="Starting stage" value={stage ? String(stage.id) : ''} onChange={(event) => update({ stage_id: event.target.value })}>
                <option value="">No stage yet</option>
                {stages.filter((item) => item.is_active).map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}
              </Select>
              <PersonSelect label="Reviewer" value={draft.reviewed_by_id} people={people} userId={userId} onChange={(value) => update({ reviewed_by_id: value })} />
              <Select label="Agency" value={startJurisdiction(draft)} onChange={(event) => update({ jurisdiction: event.target.value as TaxJurisdiction })}>
                {JURISDICTIONS.map((value) => <option key={value} value={value}>{JURISDICTION_LABELS[value]}</option>)}
              </Select>
            </div>
            <Segmented<TaxPriority>
              label="Priority"
              value={draft.priority}
              options={(['normal', 'high', 'urgent'] as const).map((value) => ({ value, label: PRIORITY_LABELS[value] }))}
              onChange={(value) => update({ priority: value })}
            />
            <div className="space-y-1.5">
              <label htmlFor={`${FORM_ID}-notes`} className={FIELD_LABEL}>Notes for your team (optional)</label>
              <Textarea id={`${FORM_ID}-notes`} rows={3} value={draft.notes} onChange={(event) => update({ notes: event.target.value })} />
            </div>
          </div>
        </details>
      </form>
    </TaxDialog>
  );
}
