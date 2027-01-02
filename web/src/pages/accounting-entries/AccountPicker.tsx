import { useId } from 'react';
import type { AccountType, SetupItem, Treatment } from '@/services/books';
import {
  accountNamed, addAndPick, answerFor, answerTreatment, blanksFor, editAdded, nameTaken, pickAccount, usesOf,
  type AccountLists, type Answers, type Blank, type Question,
} from './answers';
import { accountName, field, money, treatmentLabels, typeLabel } from './review';

interface FieldProps {
  question: Question;
  /** Every question on the page, so a new account typed for one can be picked for another. */
  questions: Question[];
  lists: AccountLists;
  answers: Answers;
  onChange: (answers: Answers) => void;
}

export function ChoiceFields({ overpaid, ...fields }: FieldProps & { overpaid?: SetupItem['overpaid'] }) {
  const { question, lists, answers, onChange } = fields;
  const id = useId();
  const options = Object.keys(question.treatments) as Treatment[];
  const { treatment } = answerFor(question, answers);
  return <div className="grid min-w-0 gap-3">
    {options.length > 1 && <label htmlFor={id} className="grid gap-1 text-sm font-medium">
      {options.includes('company_advance') ? 'Did the company lend this money, or does it go to another lender?'
        : 'Does this pay an existing reimbursement claim, or is it a new expense?'}
      <select id={id} className={field} required value={treatment ?? ''}
        onChange={(event) => onChange(answerTreatment(answers, question.key, (event.target.value || null) as Treatment | null))}>
        <option value="">Choose an answer</option>
        {options.map((option) => <option key={option} value={option}>{treatmentLabels[option]}</option>)}
      </select>
    </label>}
    {blanksFor(question, treatment, lists.types).map((blank) => <AccountPicker key={blank.part} {...fields} blank={blank}
      label={overpaid ? overpaidQuestion(overpaid) : blank.label} />)}
  </div>;
}

function overpaidQuestion({ people, person, cents }: NonNullable<SetupItem['overpaid']>) {
  const who = people === 1 ? `${person ?? 'One person'} was overpaid ${money(cents)}.`
    : `${people} people were overpaid ${money(cents)} in total.`;
  return `${who} Which account tracks money to get back?`;
}

function AccountPicker({ question, questions, lists, answers, onChange, blank, label }: FieldProps & { blank: Blank; label: string }) {
  const id = useId();
  const picked = answerFor(question, answers)[blank.part];
  const saved = lists.accounts.filter((account) => account.active && blank.types.includes(account.account_type));
  const added = answers.added.filter((account) => account.id === picked
    || (account.name.trim() && blank.types.some((type) => type === account.account_type)));
  const suggested = blank.suggestion ? accountNamed(blank.suggestion, blank.types, lists.accounts, answers.added) : null;
  const newName = blank.suggestion && suggested === null && !nameTaken(blank.suggestion, lists.accounts) ? blank.suggestion : '';
  const mark = (account: { id: number | string }) => account.id === suggested ? ' (suggested)' : '';
  return <div className="min-w-0 space-y-2">
    <label htmlFor={id} className="block break-words text-sm font-medium">{label}</label>
    <select id={id} className={field} required value={picked ?? ''} onChange={(event) => {
      const { value } = event.target;
      if (value === 'new') onChange(addAndPick(answers, question, blank, newName));
      else onChange(pickAccount(answers, question, blank.part, answers.added.some((account) => account.id === value) ? value : Number(value) || null));
    }}>
      <option value="">Choose or add an account</option>
      {typeof picked === 'number' && !saved.some((account) => account.id === picked) && <option value={picked} disabled>Choose another account</option>}
      {saved.map((account) => <option key={account.id} value={account.id}>{accountName(account)}{mark(account)}</option>)}
      {added.map((account) => <option key={account.id} value={account.id}>{accountName(account) || 'New account'} · New{mark(account)}</option>)}
      <option value="new">Add a new account{newName && ` · ${newName}`}</option>
    </select>
    {typeof picked === 'string' && <AddedAccountFields id={picked} blank={blank} questions={questions} lists={lists} answers={answers} onChange={onChange} />}
  </div>;
}

function AddedAccountFields({ id, blank, questions, lists, answers, onChange }: Omit<FieldProps, 'question'> & { id: string; blank: Blank }) {
  const account = answers.added.find((item) => item.id === id);
  const uses = usesOf(id, questions, answers, lists.types);
  const [first] = uses;
  if (!account || !first) return null;
  if (first.key !== blank.key || first.part !== blank.part) {
    return <p className="break-words text-sm text-gray-700">Shares the new account in “{first.label}”. Edit it there.</p>;
  }

  const types = lists.types.filter((type) => uses.every((use) => use.types.includes(type)));
  const askType = types.length > 1 && (!blank.decidedType || account.account_type !== blank.decidedType);
  return <div className="grid gap-2 sm:grid-cols-2">
    <label className="grid gap-1 text-sm font-medium">Account name
      <input className={field} value={account.name} maxLength={500} required pattern=".*\S.*"
        onChange={(event) => onChange(editAdded(answers, id, { name: event.target.value }))} />
    </label>
    <label className="grid gap-1 text-sm font-medium">Account number (optional)
      <input className={field} value={account.number} maxLength={50}
        onChange={(event) => onChange(editAdded(answers, id, { number: event.target.value }))} />
    </label>
    {askType && <label className="grid gap-1 text-sm font-medium">Account type
      <select className={field} required value={account.account_type}
        onChange={(event) => onChange(editAdded(answers, id, { account_type: event.target.value as AccountType }))}>
        <option value="">Choose a type</option>
        {types.map((type) => <option key={type} value={type}>{typeLabel(type)}</option>)}
      </select>
    </label>}
  </div>;
}
