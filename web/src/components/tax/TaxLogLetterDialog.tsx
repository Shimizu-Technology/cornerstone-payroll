import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { useAuth } from '@/contexts/AuthContext';
import { useTaxStaffPeople } from '@/hooks/useTaxStaffPeople';
import {
  canOpenPayrollLetters, errorCode, guamToday, LETTER_AGENCIES, PAYROLL_LETTERS_PATH, TAX_DATE_ERROR, TAX_LETTER_ROUTING, validTaxDate, validationMessage,
} from '@/lib/tax-practice';
import { emptyStartDraft, newClientName, startClientInput, type StartDraft } from '@/lib/tax-new-return';
import { ApiError } from '@/services/api';
import {
  taxPracticeApi, type LetterAgency, type TaxClientMatch, type TaxClientSummary, type TaxNoticeCategory, type TaxReturnSummary,
} from '@/services/tax-practice';
import { CheckboxRow, Segmented, TaxDialog } from './TaxFormParts';
import type { NewReturnClient } from './TaxNewReturnDialog';
import { ClientPicker, KnownClients, PersonSelect } from './TaxPickers';
import { useTaxPractice } from './TaxPracticeContext';
import { useSingleFlight } from './useSingleFlight';

const FORM_ID = 'tax-log-letter-form';

interface Props {
  open: boolean;
  clientId?: number | null;
  client?: NewReturnClient;
  onClose: (saved: boolean) => void;
  /** open: they chose Open letter, after its file didn't upload or it turned out to be saved already. */
  onSaved: (saved: TaxReturnSummary, withFile: boolean, open?: boolean) => void;
  payroll?: { canOpen: boolean; canLog: boolean };
}

interface Details {
  agency: LetterAgency | '';
  category: TaxNoticeCategory;
  number: string;
  subject: string;
  printedOn: string;
  receivedOn: string;
  answerBy: string;
  noAnswerBy: boolean;
  assignedTo: string;
  note: string;
  payrollReference: string;
}

type Field = 'client' | 'first_name' | 'last_name' | 'business_name' | 'agency' | 'subject' | 'printedOn' | 'receivedOn' | 'answerBy';
type Errors = Partial<Record<Field, string>>;

const SERVER_FIELDS: Record<string, Field> = {
  letter_received_on_invalid: 'receivedOn',
  letter_agency_invalid: 'agency',
  letter_subject_invalid: 'subject',
  letter_printed_on_invalid: 'printedOn',
  letter_answer_by_required: 'answerBy',
  letter_answer_by_invalid: 'answerBy',
  tax_client_archived: 'client',
};

export function TaxLogLetterDialog({ open, ...props }: Props): ReactElement | null {
  return open ? <LogLetterForm {...props} /> : null;
}

function LogLetterForm({ clientId, client, onClose, onSaved, payroll }: Omit<Props, 'open'>): ReactElement {
  const context = useTaxPractice();
  const people = useTaxStaffPeople(context, { skipReturnsFetch: true });
  const { user } = useAuth();
  const canUsePayroll = user?.organization_id === context.organization_id && canOpenPayrollLetters(user);
  const canOpenPayroll = payroll?.canOpen ?? canUsePayroll;
  const canLogPayroll = payroll?.canLog ?? canUsePayroll;
  const [route, setRoute] = useState<'tax' | 'payroll'>('tax');
  const [who, setWho] = useState<StartDraft>(() => ({
    ...emptyStartDraft(), who: 'have', tax_client_id: clientId ?? client?.id ?? null, client_name: client?.name ?? '',
  }));
  const [details, setDetails] = useState<Details>(() => ({
    agency: '', category: 'income_tax', number: '', subject: '', printedOn: '', receivedOn: guamToday(),
    answerBy: '', noAnswerBy: false, assignedTo: '', note: '', payrollReference: '',
  }));
  const [file, setFile] = useState<File>();
  const [errors, setErrors] = useState<Errors>({});
  const [failure, setFailure] = useState<string>();
  const [known, setKnown] = useState<{ message: string; matches: TaxClientMatch[] }>();
  const [saved, setSaved] = useState<TaxReturnSummary>();
  const [busy, run] = useSingleFlight();
  const form = useRef<HTMLFormElement>(null);
  const formProblem = useRef<HTMLDivElement>(null);
  const [focusRequest, setFocusRequest] = useState(0);
  const lastFocused = useRef(0);

  useEffect(() => {
    if (client?.id === clientId && client?.name) {
      setWho((current) => current.tax_client_id === clientId ? { ...current, client_name: client.name } : current);
    }
  }, [client, clientId]);

  useEffect(() => {
    if (busy || lastFocused.current === focusRequest) return;
    lastFocused.current = focusRequest;
    const field = form.current?.querySelector<HTMLElement>('[aria-invalid="true"]') ?? formProblem.current;
    field?.focus({ preventScroll: true });
    field?.scrollIntoView?.({ block: 'center' });
  }, [busy, focusRequest]);

  function change<K extends keyof Details>(field: K, value: Details[K]) {
    setDetails((current) => ({ ...current, [field]: value }));
    setErrors((current) => ({ ...current, [field]: undefined }));
    if (field === 'noAnswerBy') setErrors((current) => ({ ...current, answerBy: undefined }));
  }

  function changeWho(patch: Partial<StartDraft>) {
    setWho((current) => ({ ...current, confirmed_client_ids: [], ...patch }));
    setKnown(undefined);
    setErrors((current) => ({ ...current, client: undefined, first_name: undefined, last_name: undefined, business_name: undefined }));
  }

  function chooseClient(picked: TaxClientSummary | null) {
    changeWho({ who: 'have', tax_client_id: picked?.id ?? null, client_name: picked?.display_name ?? '' });
  }

  function refuse(found: Errors, message?: string) {
    setErrors(found);
    setFailure(message);
    setFocusRequest((current) => current + 1);
  }

  async function attach(letter: TaxReturnSummary, chosen: File | undefined) {
    try {
      if (chosen) await taxPracticeApi.uploadDocument(letter.id, chosen, { category: 'tax_notice', client_visible: false });
    } catch (error) {
      refuse({}, `Letter saved. The file didn’t upload. ${validationMessage(error, 'Try again or open the letter to add the file later.')}`);
      return;
    }
    onSaved(letter, Boolean(chosen));
  }

  function save(person: StartDraft) {
    void run(async () => {
      setFailure(undefined);
      if (saved) {
        await attach(saved, file);
        return;
      }
      const found: Errors = {};
      if (person.who === 'have' && !person.tax_client_id) found.client = 'Choose the client this letter is for.';
      if (person.who === 'new' && person.client_type === 'individual') {
        if (!person.first_name.trim()) found.first_name = 'Enter a first name.';
        if (!person.last_name.trim()) found.last_name = 'Enter a last name.';
      }
      if (person.who === 'new' && person.client_type === 'business' && !person.business_name.trim()) found.business_name = 'Enter the business name.';
      if (!details.agency) found.agency = 'Choose who sent the letter.';
      if (!details.subject.trim()) found.subject = 'Enter what the letter is about.';
      if (!details.receivedOn) found.receivedOn = 'Enter the day it came in.';
      if (!details.answerBy && !details.noAnswerBy) found.answerBy = 'Enter the answer-by date, or tick “No date on the letter”.';
      for (const key of ['printedOn', 'receivedOn', 'answerBy'] as const) {
        if (key === 'answerBy' && details.noAnswerBy) continue;
        const date = details[key];
        if (date && !validTaxDate(date)) found[key] = TAX_DATE_ERROR;
      }
      if (Object.keys(found).length) {
        refuse(found);
        return;
      }
      const { agency } = details;
      if (!agency) return;
      let letter: TaxReturnSummary;
      try {
        const started = await taxPracticeApi.startReturn({
          request_key: person.key,
          ...(person.who === 'new'
            ? { client: startClientInput(person), confirmed_client_ids: person.confirmed_client_ids }
            : { tax_client_id: person.tax_client_id ?? undefined }),
          tax_return: {
            return_type: 'notice',
            tax_year: Number((details.printedOn || details.receivedOn).slice(0, 4)),
            notice_category: details.category,
            notice_number: details.number.trim() || null,
            notice_received_on: details.receivedOn,
            due_on: details.noAnswerBy ? null : details.answerBy,
            assigned_to_id: Number(details.assignedTo) || null,
            notes: details.note.trim() || null,
            payroll_notice_reference: details.payrollReference.trim() || null,
          },
          letter: {
            agency, subject: details.subject.trim(), printed_on: details.printedOn || null, no_answer_by: details.noAnswerBy,
          },
        });
        letter = started.return;
      } catch (error) {
        const code = errorCode(error) ?? '';
        const data = error instanceof ApiError ? error.data as { matches?: TaxClientMatch[]; return?: TaxReturnSummary } | undefined : undefined;
        if (code === 'tax_client_exists' && data?.matches?.length) {
          setKnown({ message: validationMessage(error, 'A client with that name or phone is already here.'), matches: data.matches });
          setFocusRequest((current) => current + 1);
          return;
        }
        if (code === 'start_already_saved' && data?.return) {
          setSaved(data.return);
          refuse({}, 'The letter was saved before your last changes. Choose Open letter, then Edit details to make your changes.');
          return;
        }
        const message = validationMessage(error, 'The letter couldn’t be saved. Check your connection and try again.');
        const field = SERVER_FIELDS[code] ?? (error instanceof ApiError && error.status === 404 ? 'client' : undefined);
        if (field) refuse({ [field]: message });
        else refuse({}, message);
        return;
      }
      setSaved(letter);
      await attach(letter, file);
    });
  }

  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (route === 'tax') save(who);
  };
  const locked = busy || Boolean(saved);
  const changedClient = who.who === 'new';
  const close = () => onClose(Boolean(saved));

  return (
    <TaxDialog
      open
      onOpenChange={(next) => { if (!next) close(); }}
      busy={busy}
      wide
      title="Log a letter"
      footer={<>
        <Button type="button" variant="ghost" onClick={close} disabled={busy}>{saved ? 'Close' : 'Cancel'}</Button>
        {saved && <Button type="button" variant="outline" onClick={() => onSaved(saved, false, true)} disabled={busy}>Open letter</Button>}
        {route === 'tax' && (!saved || file) && <Button type="submit" form={FORM_ID} loading={busy}>{saved ? 'Try again' : 'Log the letter'}</Button>}
      </>}
    >
      <form ref={form} id={FORM_ID} noValidate onSubmit={submit} className="space-y-4">
        <Segmented
          label="What is it about?"
          value={route}
          options={[{ value: 'tax', label: 'Income tax or GRT' }, { value: 'payroll', label: 'Payroll' }]}
          onChange={setRoute}
          disabled={locked}
        />
        <p className="text-sm text-neutral-600">{TAX_LETTER_ROUTING}</p>
        {route === 'payroll' ? (
          <div className="space-y-3">
            <p className="text-sm text-neutral-700">
              Letters about payroll, like 941, W-1, W-2 or Guam DOL, go under Tax agency letters.
              {!canOpenPayroll && ' Ask someone with payroll access to log it.'}
              {canOpenPayroll && !canLogPayroll && ' Logging is off for the payroll clients you can see.'}
            </p>
            {canLogPayroll && <Link to={`${PAYROLL_LETTERS_PATH}?new=1`} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4">Open payroll letter form</Link>}
          </div>
        ) : (
          <>
            {(failure || known) && (
              <div ref={formProblem} tabIndex={-1} className="space-y-2">
                {failure && <Alert tone="error" role="alert">{failure}</Alert>}
                {known && <KnownClients
                  message={known.message} matches={known.matches} name={newClientName(who)} busy={busy}
                  onUse={(match) => {
                    const next = { ...who, who: 'have' as const, tax_client_id: match.id, client_name: match.name };
                    changeWho(next);
                    save(next);
                  }}
                  onAddAnother={() => {
                    const next = { ...who, confirmed_client_ids: [...new Set([...who.confirmed_client_ids, ...known.matches.map((match) => match.id)])] };
                    setWho(next);
                    setKnown(undefined);
                    save(next);
                  }}
                />}
              </div>
            )}
            <fieldset disabled={locked} className="min-w-0 space-y-3">
              <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between sm:gap-2.5">
                <div className="min-w-0 sm:flex-1">
                  {changedClient ? <p className={FIELD_LABEL}>New client</p> : <ClientPicker
                    value={who.tax_client_id} name={who.client_name} error={errors.client}
                    onPick={chooseClient} showDetails wrapName emptyHint="No active client matches."
                  />}
                </div>
                {/* Stays when a client is chosen, so choosing one never moves the boxes below. */}
                <Button type="button" variant="outline" className={changedClient ? '' : 'sm:mt-[1.625rem]'}
                  onClick={() => changeWho({ who: changedClient ? 'have' : 'new', tax_client_id: null, client_name: '' })}>
                  {changedClient ? 'Find a client' : 'Someone new'}
                </Button>
              </div>
              {changedClient && (
                <div className="grid min-w-0 gap-3 sm:grid-cols-2">
                  <Select label="Client type" value={who.client_type} onChange={(event) => changeWho({ client_type: event.target.value as StartDraft['client_type'], business_name: '' })}>
                    <option value="individual">Person</option>
                    <option value="business">Business</option>
                  </Select>
                  {who.client_type === 'business'
                    ? <Input label="Business name" value={who.business_name} error={errors.business_name} onChange={(event) => changeWho({ business_name: event.target.value })} />
                    : <>
                      <Input label="First name" value={who.first_name} error={errors.first_name} onChange={(event) => changeWho({ first_name: event.target.value })} />
                      <Input label="Last name" value={who.last_name} error={errors.last_name} onChange={(event) => changeWho({ last_name: event.target.value })} />
                    </>}
                  <Input label="Phone (optional)" type="tel" value={who.phone} onChange={(event) => changeWho({ phone: event.target.value })} />
                </div>
              )}
              <div className="grid min-w-0 gap-3 sm:grid-cols-2">
                <div className="min-w-0">
                  <Input label="Answer by" type="date" value={details.noAnswerBy ? '' : details.answerBy} error={errors.answerBy}
                    helperText="The date printed on the letter." disabled={details.noAnswerBy} onChange={(event) => change('answerBy', event.target.value)} />
                  <CheckboxRow label="No date on the letter" hint="It goes first on the Letters list until someone finds the date."
                    checked={details.noAnswerBy} onChange={(value) => change('noAnswerBy', value)} />
                </div>
                <Select label="Who sent it" value={details.agency} error={errors.agency} onChange={(event) => change('agency', event.target.value as LetterAgency | '')}>
                  <option value="" disabled>Choose one</option>
                  {(['guam_drt', 'irs', 'ssa', 'other'] as const).map((agency) => <option key={agency} value={agency}>{LETTER_AGENCIES[agency]}</option>)}
                </Select>
                <div className="sm:col-span-2"><Input label="What the letter is about" maxLength={200} value={details.subject} error={errors.subject}
                  onChange={(event) => change('subject', event.target.value)} /></div>
                <Input label="Letter number (optional)" maxLength={100} value={details.number} onChange={(event) => change('number', event.target.value)} />
                <Input label="Date the letter was written (optional)" type="date" value={details.printedOn} error={errors.printedOn} onChange={(event) => change('printedOn', event.target.value)} />
                <Input label="Day it came in" type="date" value={details.receivedOn} error={errors.receivedOn} onChange={(event) => change('receivedOn', event.target.value)} />
                <PersonSelect label="Who has it?" people={people} userId={context.user_id} value={details.assignedTo} onChange={(value) => change('assignedTo', value)} />
                <Select label="Tax type" value={details.category} onChange={(event) => change('category', event.target.value as TaxNoticeCategory)}>
                  <option value="income_tax">Income tax</option><option value="guam_grt">Guam GRT</option><option value="other">Other</option>
                </Select>
                <Input label="Payroll letter reference (optional)" maxLength={200} value={details.payrollReference} onChange={(event) => change('payrollReference', event.target.value)} />
              </div>
              <div className="space-y-1.5">
                <label htmlFor={`${FORM_ID}-note`} className={FIELD_LABEL}>Note (optional)</label>
                <Textarea id={`${FORM_ID}-note`} rows={2} maxLength={10000} value={details.note} onChange={(event) => change('note', event.target.value)} />
              </div>
            </fieldset>
            <Input label="Scan or photo (optional)" type="file" accept=".pdf,image/*" disabled={busy}
              className="h-auto min-h-11 max-w-full py-2" onChange={(event) => setFile(event.target.files?.[0])} />
          </>
        )}
      </form>
    </TaxDialog>
  );
}
