import { useId } from 'react';
import type { AccountChoiceInput, AccountType, BooksAccount, Treatment, Treatments } from '@/services/books';
import { field } from './review';

export function accountName(account: { number: string | null; name: string }) {
  return [account.number, account.name].filter(Boolean).join(' · ');
}

export function typeLabel(type: AccountType) {
  return type.charAt(0).toUpperCase() + type.slice(1);
}

const treatmentLabels: Record<Treatment, string> = {
  use_account: 'Use this account',
  company_advance: 'The company lent the money',
  owed_to_lender: 'The money goes to another lender',
  reimbursement_claim: 'It pays an existing reimbursement claim',
  new_expense: 'It goes to a new expense',
  employer_contribution: 'Use a payable account and an expense account',
};

const namesByTreatment: Partial<Record<Treatment, string>> = {
  company_advance: 'Employee advances',
  owed_to_lender: 'Loan payments payable',
  reimbursement_claim: 'Reimbursements payable',
  new_expense: 'Reimbursement expense',
  employer_contribution: 'Employer contributions payable',
};

export function choiceNames(treatment: Treatment) {
  return treatmentLabels[treatment];
}

export function ChoiceFields({ accounts, types, treatments, label, suggestion, inferredType, input, onChange }: {
  accounts: BooksAccount[];
  types: AccountType[];
  treatments: Treatments;
  label: string;
  suggestion?: string | null;
  inferredType?: AccountType | null;
  input: AccountChoiceInput;
  onChange: (input: AccountChoiceInput) => void;
}) {
  const id = useId();
  const options = Object.keys(treatments) as Treatment[];
  const treatment = options.includes(input.treatment) ? input.treatment : null;
  const selectTreatment = (value: string) => {
    onChange({ key: input.key, expected_id: input.expected_id, treatment: value as Treatment });
  };
  const appliesToLoan = options.includes('company_advance');
  const allowed = treatment ? treatments[treatment] : undefined;

  return <div className="grid min-w-0 gap-3">
    {options.length > 1 && <label htmlFor={id} className="grid gap-1 text-sm font-medium">
      {appliesToLoan ? 'Did the company lend this money, or does it go to another lender?'
        : 'Does this pay an existing reimbursement claim, or is it a new expense?'}
      <select id={id} className={field} required value={treatment ?? ''} onChange={(event) => selectTreatment(event.target.value)}>
        <option value="">Choose an answer</option>
        {options.map((option) => <option key={option} value={option}>{treatmentLabels[option]}</option>)}
      </select>
    </label>}
    {treatment && <AccountPicker
      label={treatment === 'employer_contribution' ? `Payable account for ${label}` : `Account for ${label}`}
      accounts={accounts} types={allowed ?? types} inferredType={allowed?.length === 1 ? allowed[0] : inferredType}
      suggestion={namesByTreatment[treatment] || suggestion} picked={input.account_id} newAccount={input.new_account}
      onChange={(account_id, new_account) => onChange({ ...input, account_id, new_account })} />}
    {treatment === 'employer_contribution' && <AccountPicker label={`Expense account for ${label}`} accounts={accounts} types={['expense']}
      inferredType="expense" suggestion="Employer contributions expense" picked={input.expense_account_id} newAccount={input.new_expense_account}
      onChange={(expense_account_id, new_expense_account) => onChange({ ...input, expense_account_id, new_expense_account })} />}
  </div>;
}

type NewAccountDraft = AccountChoiceInput['new_account'];

function AccountPicker({ label, accounts, types, inferredType, suggestion, picked, newAccount, onChange }: {
  label: string;
  accounts: BooksAccount[];
  types: AccountType[];
  inferredType?: AccountType | null;
  suggestion?: string | null;
  picked?: number;
  newAccount?: NewAccountDraft;
  onChange: (id?: number, draft?: NewAccountDraft) => void;
}) {
  const available = accounts.filter((account) => account.active && types.includes(account.account_type));
  const id = useId();
  return <div className="min-w-0 space-y-2">
    <label htmlFor={id} className="block text-sm font-medium">{label}</label>
    <select id={id} className={field} required value={newAccount ? 'new' : picked ?? ''} onChange={(event) => {
      const value = event.target.value;
      if (value === 'new') onChange(undefined, { name: suggestion ?? '', account_type: inferredType ?? '' as AccountType });
      else onChange(value ? Number(value) : undefined);
    }}>
      <option value="">Choose or add an account</option>
      {picked && !available.some((account) => account.id === picked) &&
        <option value={picked} disabled>Choose another account</option>}
      {available.map((account) => <option key={account.id} value={account.id}>{accountName(account)}</option>)}
      <option value="new">Add a new account{suggestion ? ` · ${suggestion}` : ''}</option>
    </select>
    {newAccount && <div className="grid gap-2 sm:grid-cols-2">
      <label className="grid gap-1 text-sm font-medium">Account name
        <input className={field} value={newAccount.name} maxLength={500} required pattern=".*\S.*"
          onChange={(event) => onChange(undefined, { ...newAccount, name: event.target.value })} />
      </label>
      <label className="grid gap-1 text-sm font-medium">Account number (optional)
        <input className={field} value={newAccount.number ?? ''} maxLength={50}
          onChange={(event) => onChange(undefined, { ...newAccount, number: event.target.value })} />
      </label>
      {!inferredType && <label className="grid gap-1 text-sm font-medium">Account type
        <select className={field} required value={newAccount.account_type}
          onChange={(event) => onChange(undefined, { ...newAccount, account_type: event.target.value as AccountType })}>
          <option value="">Choose a type</option>
          {types.map((type) => <option key={type} value={type}>{typeLabel(type)}</option>)}
        </select>
      </label>}
    </div>}
  </div>;
}
