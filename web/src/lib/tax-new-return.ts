import {
  askCategory, defaultTaxYear, guamToday, hasTaxNumber, parseDollarsToCents, requestKey, TAX_DATE_ERROR, validTaxDate,
} from '@/lib/tax-practice';
import type {
  TaxClientInput, TaxClientType, TaxJurisdiction, TaxPriority, TaxReturnStartInput, TaxReturnType, TaxWorkflowStage,
} from '@/services/tax-practice';

/** The forms a return usually starts on, with the type and agency each one means. */
export const START_FORMS: readonly { value: string; label: string; type: TaxReturnType; jurisdiction: TaxJurisdiction }[] = [
  { value: '1040', label: '1040', type: 'individual', jurisdiction: 'both' },
  { value: '1120-S', label: '1120-S', type: 'business', jurisdiction: 'both' },
  { value: '1120', label: '1120', type: 'business', jurisdiction: 'both' },
  { value: '1065', label: '1065', type: 'business', jurisdiction: 'both' },
  { value: 'GRT', label: 'GRT', type: 'business', jurisdiction: 'guam' },
];
export const OTHER_FORM = 'other';

/** A letter has its own form (Log a letter), so it isn't one of these. */
export const OTHER_RETURN_TYPES: readonly TaxReturnType[] = ['amended', 'prior_year', 'extension', 'individual', 'business', 'other'];

export const MAX_PAPERS = 20;

export interface StartDraft {
  /** Names this attempt, so a retry after a lost answer never starts the return twice. */
  key: string;
  who: 'new' | 'have';
  tax_client_id: number | null;
  client_name: string;
  /** The chosen client's type, once it's known. */
  chosen_type: TaxClientType | null;
  client_type: TaxClientType;
  first_name: string;
  last_name: string;
  business_name: string;
  mailing_address: string;
  phone: string;
  email: string;
  date_of_birth: string;
  tax_year: string;
  /** One of START_FORMS, OTHER_FORM, or '' until someone chooses. Null follows the client: a person's is 1040. */
  form: string | null;
  other_type: TaxReturnType;
  other_form: string;
  /** Null follows the form and the year. */
  due_on: string | null;
  fee: string;
  assigned_to_id: string;
  reviewed_by_id: string;
  /** Null follows whether papers are asked for; '' is no stage yet. */
  stage_id: string | null;
  /** Null follows the form. */
  jurisdiction: TaxJurisdiction | null;
  priority: TaxPriority;
  notes: string;
  papers: string[];
  paper: string;
  /** Clients with the same name or phone that staff have said are someone else. */
  confirmed_client_ids: number[];
}

/** Nobody is assigned until someone says who prepares it: whoever is assigned, even briefly, can't be its second pair of eyes. */
export function emptyStartDraft(): StartDraft {
  return {
    key: requestKey(), who: 'new', tax_client_id: null, client_name: '', chosen_type: null, client_type: 'individual',
    first_name: '', last_name: '', business_name: '', mailing_address: '', phone: '', email: '', date_of_birth: '',
    tax_year: defaultTaxYear(), form: null, other_type: 'amended', other_form: '', due_on: null, fee: '',
    assigned_to_id: '', reviewed_by_id: '', stage_id: null, jurisdiction: null, priority: 'normal', notes: '',
    papers: [], paper: '', confirmed_client_ids: [],
  };
}

const BUSINESS_WORDS = /\b(llc|l\.l\.c|inc|corp|corporation|company|co|ltd|lp|llp|pllc|pc|dba|enterprises?|services?|restaurant|kitchen|store|shop|market|group)\b\.?/i;

const capital = (words: string) => words.replace(/(^|[\s'-])(\p{Ll})/gu, (_, before: string, letter: string) => before + letter.toUpperCase())
  .replace(/\b(llc|llp|pllc|lp|dba)\b/gi, (word) => word.toUpperCase());

/**
 * What someone typed to look for a client, as the start of a new one: a phone
 * number, an email, a business, or a name as "First Last" or "Last, First".
 * One word alone is the last name, since that's what Home suggests typing.
 * Nothing is kept from text with a tax number in it.
 */
export function typedClient(typed: string): Partial<StartDraft> {
  const text = typed.trim().replace(/\s+/g, ' ');
  if (!text || hasTaxNumber(typed)) return {};
  if (/^[+()\d.\s-]+$/.test(text)) return /\d{4}/.test(text.replace(/\D/g, '')) ? { phone: text } : {};
  if (/^\S+@\S+$/.test(text)) return { email: text };
  // A letter number (CP2000) isn't anybody's name.
  if (/^[a-z]{1,4}[\s-]?\d+[a-z]?$/i.test(text)) return {};
  const name = text === text.toLowerCase() ? capital(text) : text;
  if (BUSINESS_WORDS.test(name) || /\d|&/.test(name)) return { client_type: 'business', business_name: name };
  if (name.includes(',')) {
    const [last, ...first] = name.split(',');
    return { first_name: first.join(' ').trim(), last_name: last.trim() };
  }
  const words = name.split(' ');
  return words.length === 1 ? { last_name: name } : { first_name: words.slice(0, -1).join(' '), last_name: words[words.length - 1] };
}

/** What's kept across a reload: everything typed except the birth date. */
export function storedStartDraft(draft: StartDraft): string {
  return JSON.stringify({ ...draft, date_of_birth: undefined });
}

export function readStartDraft(raw: string | null): StartDraft | null {
  if (!raw) return null;
  try {
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
    return { ...emptyStartDraft(), ...(parsed as Partial<StartDraft>), date_of_birth: '' };
  } catch {
    return null;
  }
}

/** The form as it stands: 1040 for a person. A business could file any of several, and a client not chosen or read yet could be one. */
export function startForm(draft: StartDraft): string {
  if (draft.form !== null) return draft.form;
  return (draft.who === 'new' ? draft.client_type : draft.chosen_type) === 'individual' ? '1040' : '';
}

export function startReturnType(draft: StartDraft): TaxReturnType {
  return START_FORMS.find((form) => form.value === startForm(draft))?.type ?? draft.other_type;
}

export function startJurisdiction(draft: StartDraft): TaxJurisdiction {
  return draft.jurisdiction ?? START_FORMS.find((form) => form.value === startForm(draft))?.jurisdiction ?? 'both';
}

const USUAL_DUE: Record<string, string> = { '1040': '04-15', '1120': '04-15', '1120-S': '03-15', '1065': '03-15' };

/**
 * A calendar-year return's usual due date. Blank for other forms, once it has
 * passed, and where it lands on a weekend or beside the April 16 holiday in
 * Washington, because the agency moves it and staff should enter the real one.
 */
export function usualDueDate(form: string, taxYear: string, today: string = guamToday()): string {
  if (!USUAL_DUE[form] || !/^\d{4}$/.test(taxYear)) return '';
  const day = `${Number(taxYear) + 1}-${USUAL_DUE[form]}`;
  if (!validTaxDate(day)) return '';
  const weekday = new Date(`${day}T00:00:00Z`).getUTCDay();
  const moves = weekday === 0 || weekday === 6 || (weekday === 5 && USUAL_DUE[form] === '04-15');
  return moves || day < today ? '' : day;
}

export function startDueDate(draft: StartDraft, today?: string): string {
  return draft.due_on ?? usualDueDate(startForm(draft), draft.tax_year, today);
}

/** Papers ticked, plus one still being typed. */
export function startPapers(draft: StartDraft): string[] {
  const typed = draft.paper.trim();
  return typed && !draft.papers.some((paper) => paper.toLowerCase() === typed.toLowerCase()) ? [...draft.papers, typed] : draft.papers;
}

/** Where the return starts: waiting on the client when papers are asked for, otherwise the firm's first open stage. */
export function startStage(draft: StartDraft, stages: TaxWorkflowStage[]): TaxWorkflowStage | undefined {
  const active = stages.filter((stage) => stage.is_active);
  if (draft.stage_id !== null) return active.find((stage) => String(stage.id) === draft.stage_id);
  const open = active
    .filter((stage) => !stage.is_terminal && !stage.requires_signature_before_entry && !stage.requires_review_before_entry
      && !stage.requests_signature_on_entry)
    .sort((a, b) => a.position - b.position);
  return (startPapers(draft).length > 0 ? open.find((stage) => stage.portal_action_kind === 'documents_needed') : undefined)
    ?? open.find((stage) => stage.portal_action_kind === 'none') ?? open[0];
}

/** The new client's name, as staff say it. */
export function newClientName(draft: StartDraft): string {
  return (draft.client_type === 'business' ? draft.business_name : `${draft.first_name.trim()} ${draft.last_name}`).trim();
}

/** "Add Mina and start", or "Start the return" for a client we have. */
export function startLabel(draft: StartDraft): string {
  const name = (draft.client_type === 'business' ? draft.business_name : draft.first_name).trim();
  if (draft.who === 'have' || !name) return 'Start the return';
  return `Add ${name.length > 24 ? `${name.slice(0, 23).trim()}…` : name} and start`;
}

export type StartField =
  | 'client' | 'first_name' | 'last_name' | 'business_name' | 'email' | 'date_of_birth' | 'tax_year' | 'due_on' | 'form' | 'fee' | 'paper';
export type StartErrors = Partial<Record<StartField, string>>;

export function checkStartDraft(draft: StartDraft, today: string = guamToday()): StartErrors {
  const errors: StartErrors = {};
  if (draft.who === 'have') {
    if (!draft.tax_client_id) errors.client = 'Choose the client this return is for.';
  } else {
    if (draft.client_type === 'business') {
      if (!draft.business_name.trim()) errors.business_name = 'Enter the business name.';
    } else {
      if (!draft.first_name.trim()) errors.first_name = 'Enter a first name.';
      if (!draft.last_name.trim()) errors.last_name = 'Enter a last name.';
      if (draft.date_of_birth > today) errors.date_of_birth = 'Enter a birth date in the past.';
    }
    if (draft.email.trim() && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(draft.email.trim())) errors.email = 'Enter an email like name@example.com.';
  }
  const year = Number(draft.tax_year);
  if (!Number.isInteger(year) || year < 1990 || year > 2100) errors.tax_year = 'Enter a four-digit tax year.';
  if (draft.due_on && !validTaxDate(draft.due_on)) errors.due_on = TAX_DATE_ERROR;
  if (!startForm(draft) && !errors.client) errors.form = 'Choose the form.';
  if (parseDollarsToCents(draft.fee) === null) errors.fee = 'Enter an amount like 175 or 175.00.';
  if (startPapers(draft).length > MAX_PAPERS) errors.paper = `You can ask for up to ${MAX_PAPERS} papers here. Ask for the rest on the return.`;
  return errors;
}

const text = (value: string) => value.trim() || null;
const optionalId = (value: string) => (value ? Number(value) : null);

export function startClientInput(draft: StartDraft): TaxClientInput {
  const names: TaxClientInput = draft.client_type === 'individual'
    ? {
      first_name: text(draft.first_name), last_name: text(draft.last_name), business_name: text(draft.business_name),
      date_of_birth: draft.date_of_birth || null,
    }
    : { business_name: text(draft.business_name) };
  return {
    client_type: draft.client_type, ...names, email: text(draft.email), phone: text(draft.phone),
    mailing_address: text(draft.mailing_address), notification_preference: 'email', is_new_client: true,
  };
}

/** The whole job as one request. */
export function startInput(draft: StartDraft, stages: TaxWorkflowStage[], today?: string): TaxReturnStartInput {
  const form = startForm(draft);
  const fee = parseDollarsToCents(draft.fee) ?? 0;
  return {
    request_key: draft.key,
    ...(draft.who === 'have'
      ? { tax_client_id: draft.tax_client_id as number }
      : { client: startClientInput(draft), confirmed_client_ids: draft.confirmed_client_ids }),
    tax_return: {
      tax_year: Number(draft.tax_year), return_type: startReturnType(draft),
      form_type: form === OTHER_FORM ? text(draft.other_form) : form,
      jurisdiction: startJurisdiction(draft), priority: draft.priority, due_on: startDueDate(draft, today) || null,
      base_fee_cents: fee, assigned_to_id: optionalId(draft.assigned_to_id), reviewed_by_id: optionalId(draft.reviewed_by_id),
      notes: text(draft.notes), tax_workflow_stage_id: startStage(draft, stages)?.id ?? null,
    },
    requests: startPapers(draft).map((label) => ({ label, category: askCategory(label) })),
  };
}
