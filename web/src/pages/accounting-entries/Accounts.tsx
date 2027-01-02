import { useCallback, useRef, useState, type FormEvent } from 'react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { formatGuamDateTimeShort } from '@/lib/utils';
import type { AccountType, BooksAccount, BooksApi, NewBooksAccount, SavedChoice } from '@/services/books';
import { ChoiceFields } from './AccountPicker';
import { choiceInput, type Answers } from './answers';
import { accountName, choiceNames, errorMessage, field, isStaleBooksConflict, panel, target, typeLabel, useBooksLoad, useBooksSave } from './review';

const effectOfChanging = 'This applies to entries you sign from now on. Signed entries keep the account they were signed with.';

export function Accounts({ api, readOnly }: { api: BooksApi; readOnly: boolean }) {
  const load = useCallback(async (signal: AbortSignal) => {
    const [accounts, choices] = await Promise.all([api.accounts(signal), api.choices(signal)]);
    return { ...accounts, ...choices };
  }, [api]);
  const { data, loading, error, reload } = useBooksLoad(load, 'Could not load accounts. Try again.');
  const [notice, setNotice] = useState('');
  const reportSaved = async (message: string) => {
    setNotice(message);
    await reload();
  };
  return <div className="space-y-4">
    <section className={panel}>
      <h2 className="text-lg font-semibold">Accounts</h2>
      {loading && <p role="status" className="mt-2 text-gray-600">Loading accounts…</p>}
      {error && <div className="mt-2 space-y-2"><p role="alert">{error}</p>
        <Button className={target} onClick={() => void reload()}>Try again</Button></div>}
      {notice && <p className="mt-2 text-green-900" role="status">{notice}</p>}
      {data && (data.accounts.length ? <ul className="mt-2 divide-y divide-gray-200">
        {data.accounts.map((account) => <AccountRow key={account.id} account={account} types={data.types}
          uses={data.choices.filter((choice) => choice.account.id === account.id || choice.expense_account?.id === account.id)}
          api={api} readOnly={readOnly} onSaved={reportSaved} reload={reload} />)}
      </ul> : <p className="mt-2 text-gray-600">No accounts yet. Open a payday to choose or add the accounts it needs.</p>)}
    </section>
    {data && <section className={panel}>
      <h2 className="text-lg font-semibold">Which accounts are used</h2>
      <p className="mt-2 text-sm text-gray-700">{effectOfChanging}</p>
      {!data.choices.length && <p className="mt-2 text-gray-600">No accounts have been chosen yet. Open a payday to choose them.</p>}
      <ul className="mt-2 divide-y divide-gray-200">
        {data.choices.map((choice) => <ChoiceRow key={choice.key} choice={choice} accounts={data.accounts}
          types={data.types} api={api} readOnly={readOnly} onSaved={reportSaved} reload={reload} />)}
      </ul>
    </section>}
  </div>;
}

function AccountRow({ account, types, uses, api, readOnly, onSaved, reload }: {
  account: BooksAccount;
  types: AccountType[];
  uses: SavedChoice[];
  api: BooksApi;
  readOnly: boolean;
  onSaved: (message: string) => Promise<void>;
  reload: () => Promise<void>;
}) {
  const [mode, setMode] = useState<'edit' | 'retire' | 'restore' | null>(null);
  const [draft, setDraft] = useState<NewBooksAccount>(accountDraft(account));
  const [error, setError] = useState('');
  const [conflict, setConflict] = useState(false);
  const { saving, run } = useBooksSave();
  const row = useRef<HTMLParagraphElement>(null);
  const start = (next: typeof mode) => {
    setDraft(accountDraft(account));
    setMode(next);
    setError('');
    setConflict(false);
  };
  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (conflict) return;
    void run(async () => {
      setError('');
      try {
        await api.updateAccount(account, mode === 'edit' ? draft : { active: mode === 'restore' });
        setMode(null);
        await onSaved(mode === 'edit' ? 'Account saved.' : mode === 'restore' ? 'Account brought back.' : 'Account retired.');
      } catch (problem) {
        setError(errorMessage(problem, 'Could not update this account. Try again.'));
        if (isStaleBooksConflict(problem)) {
          setConflict(true);
          await reload();
        }
      }
    });
  };
  return <li className="flex flex-col gap-2 py-3 sm:flex-row sm:justify-between sm:gap-4">
    <div className="min-w-0 space-y-1 break-words">
      <p ref={row} tabIndex={-1} className="font-semibold">{accountName(account)}</p>
      <p className="text-sm text-gray-700">{typeLabel(account.account_type)}{!account.active && ' · Retired'}</p>
      <p className="text-sm text-gray-700">{uses.length ? `Used for ${uses.map((choice) => choice.label).join(', ')}` : 'No current choices use this account.'}</p>
    </div>
    {!readOnly && <div className="flex flex-wrap items-start gap-2">
      <Button variant="secondary" className={target} aria-label={`Edit ${account.name}`} onClick={() => start('edit')}>Edit</Button>
      <Button variant="secondary" className={target} aria-label={`${account.active ? 'Retire' : 'Bring back'} ${account.name}`}
        onClick={() => start(account.active ? 'retire' : 'restore')}>{account.active ? 'Retire' : 'Bring back'}</Button>
    </div>}
    <Dialog open={mode !== null} onOpenChange={(open) => { if (!open && !saving) setMode(null); }} dismissOnEscape={!saving} returnFocusRef={row}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{mode === 'edit' ? 'Edit account' : mode === 'retire' ? 'Retire this account?' : 'Bring back this account?'}</DialogTitle>
          <DialogDescription className="break-words">{mode === 'edit' ? effectOfChanging
            : mode === 'retire' ? `${account.name} will stay on signed entries. Choose a different account if it’s needed for another entry.`
              : `${account.name} will be available to choose again.`}</DialogDescription>
        </DialogHeader>
        <form onSubmit={submit} className="mt-4 space-y-3">
          {mode === 'edit' && <>
            <label className="grid gap-1 text-sm font-medium">Account name
              <input className={field} required pattern=".*\S.*" maxLength={500} value={draft.name}
                onChange={(event) => setDraft({ ...draft, name: event.target.value })} />
            </label>
            <label className="grid gap-1 text-sm font-medium">Account number (optional)
              <input className={field} maxLength={50} value={draft.number ?? ''} onChange={(event) => setDraft({ ...draft, number: event.target.value })} />
            </label>
            <label className="grid gap-1 text-sm font-medium">Account type
              <select className={field} value={draft.account_type} onChange={(event) => setDraft({ ...draft, account_type: event.target.value as AccountType })}>
                {types.map((type) => <option key={type} value={type}>{typeLabel(type)}</option>)}
              </select>
            </label>
          </>}
          {error && <p role="alert" className="break-words text-sm text-red-800">{error}</p>}
          {conflict && <p className="text-sm">Close this window and reopen it to see the latest account details.</p>}
          <DialogFooter className="gap-2">
            <Button type="button" variant="secondary" className={target} onClick={() => setMode(null)} disabled={saving}>Cancel</Button>
            <Button type="submit" className={target} loading={saving} disabled={conflict}>{mode === 'edit' ? 'Save account' : mode === 'retire' ? 'Retire account' : 'Bring back account'}</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  </li>;
}

function accountDraft(account: BooksAccount): NewBooksAccount {
  return { name: account.name, number: account.number ?? '', account_type: account.account_type };
}

function ChoiceRow({ choice, accounts, types, api, readOnly, onSaved, reload }: {
  choice: SavedChoice;
  accounts: BooksAccount[];
  types: AccountType[];
  api: BooksApi;
  readOnly: boolean;
  onSaved: (message: string) => Promise<void>;
  reload: () => Promise<void>;
}) {
  const [open, setOpen] = useState(false);
  const [historyOpen, setHistoryOpen] = useState(false);
  const [draft, setDraft] = useState<Answers>(choiceDraft(choice));
  const [error, setError] = useState('');
  const [conflict, setConflict] = useState(false);
  const { saving, run } = useBooksSave();
  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (conflict) return;
    void run(async () => {
      setError('');
      try {
        await api.saveChoices([choiceInput(choice, choice.id, draft)]);
        setOpen(false);
        await onSaved('Account choice saved.');
      } catch (problem) {
        setError(errorMessage(problem, 'Could not change this account. Try again.'));
        if (isStaleBooksConflict(problem)) {
          setConflict(true);
          await reload();
        }
      }
    });
  };
  const openEdit = () => {
    setDraft(choiceDraft(choice));
    setError('');
    setConflict(false);
    setOpen(true);
  };
  return <li className="min-w-0 space-y-2 py-3">
    <p className="break-words font-semibold">{choice.label}</p>
    <ChoiceAttribution choice={choice} />
    {!readOnly && <Button variant="secondary" className={target} aria-label={`Change account for ${choice.label}`} onClick={openEdit}>Change account</Button>}
    <details onToggle={(event) => setHistoryOpen(event.currentTarget.open)}>
      <summary className="min-h-11 cursor-pointer py-3 text-sm font-medium">Choice history</summary>
      {historyOpen && <ChoiceHistory key={choice.id} api={api} choiceKey={choice.key} />}
    </details>
    <Dialog open={open} onOpenChange={(next) => { if (!saving) setOpen(next); }} dismissOnEscape={!saving}>
      <DialogContent>
        <DialogHeader><DialogTitle>Change account</DialogTitle>
          <DialogDescription className="break-words">{choice.label}. {effectOfChanging}</DialogDescription>
        </DialogHeader>
        <form onSubmit={submit} className="mt-4 space-y-3">
          <ChoiceFields question={choice} questions={[choice]} lists={{ accounts, types }} answers={draft} onChange={(next) => {
            setDraft(next);
            if (!conflict) setError('');
          }} />
          {error && <p role="alert" className="break-words text-sm text-red-800">{error}</p>}
          {conflict && <p className="text-sm">Close this window and reopen it to see the latest choice.</p>}
          <DialogFooter className="gap-2">
            <Button type="button" variant="secondary" className={target} onClick={() => setOpen(false)} disabled={saving}>Cancel</Button>
            <Button type="submit" className={target} loading={saving} disabled={conflict}>Save choice</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  </li>;
}

function choiceDraft(choice: SavedChoice): Answers {
  return { rows: { [choice.key]: { treatment: choice.treatment, account: choice.account.id, expense: choice.expense_account?.id ?? null } }, added: [] };
}

function ChoiceAttribution({ choice }: { choice: SavedChoice }) {
  return <div className="space-y-1 break-words text-sm text-gray-700">
    <p>{accountName(choice.account)}{choice.expense_account && ` · ${accountName(choice.expense_account)}`}</p>
    {choice.treatment !== 'use_account' && <p>{choiceNames(choice.treatment)}</p>}
    <p>Chosen by {choice.chosen_by} · {formatGuamDateTimeShort(choice.chosen_at)}</p>
  </div>;
}

function ChoiceHistory({ api, choiceKey }: { api: BooksApi; choiceKey: string }) {
  const load = useCallback((signal: AbortSignal) => api.history(choiceKey, signal), [api, choiceKey]);
  const { data, error, loading, reload } = useBooksLoad(load, 'Could not load the choice history. Try again.');
  if (loading) return <p role="status">Loading choice history…</p>;
  if (error) return <div className="space-y-2"><p role="alert">{error}</p>
    <Button className={target} onClick={() => void reload()}>Try again</Button></div>;
  if (!data?.choices.length) return <p className="text-sm text-gray-600">No choices saved for this item.</p>;
  return <ol className="space-y-2 border-l border-gray-200 pl-3">
    {data.choices.map((choice) => <li key={choice.id}><ChoiceAttribution choice={choice} /></li>)}
  </ol>;
}
