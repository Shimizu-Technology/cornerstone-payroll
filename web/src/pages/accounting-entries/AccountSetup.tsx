import { useCallback, useRef, useState, type FormEvent, type RefObject } from 'react';
import { Button } from '@/components/ui/button';
import { ApiError } from '@/services/api';
import type { AccountChoiceInput, BooksApi, SetupItem, Treatment } from '@/services/books';
import { ChoiceFields } from './AccountPicker';
import { errorMessage, money, panel, target, useBooksLoad, useBooksSave } from './review';

const groupOrder = ['Wages', 'Taxes withheld', 'Employer taxes', 'Take-home pay', '401(k) and benefits', 'Loans and other deductions'];

function inputFor(item: SetupItem): AccountChoiceInput {
  const treatments = Object.keys(item.treatments) as Treatment[];
  return { key: item.key, expected_id: item.expected_id, treatment: treatments.length === 1 ? treatments[0] : 'use_account' };
}

export function AccountSetup({ api, items, heading, onSaved, onReload }: {
  api: BooksApi;
  items: SetupItem[];
  heading: RefObject<HTMLHeadingElement | null>;
  onSaved: () => Promise<void>;
  onReload: () => Promise<void>;
}) {
  const load = useCallback((signal: AbortSignal) => api.accounts(signal), [api]);
  const accounts = useBooksLoad(load, 'Could not load accounts. Try again.');
  const [draft, setDraft] = useState<Record<string, AccountChoiceInput>>({});
  const [problem, setProblem] = useState<{ key: string | null; message: string; reloadable: boolean; unavailable: boolean } | null>(null);
  const rows = useRef(new Map<string, HTMLDivElement>());
  const { saving, run } = useBooksSave();
  const ordered = groupOrder.flatMap((group) => items.filter((item) => item.group === group));
  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    void run(async () => {
      setProblem(null);
      const input = ordered.map((item) => ({ ...(draft[item.key] ?? inputFor(item)), expected_id: item.expected_id }));
      try {
        await api.saveChoices(input);
      } catch (error) {
        const body = error instanceof ApiError && error.data && typeof error.data === 'object' ? error.data : null;
        const rowIndex = body && 'row' in body && typeof body.row === 'number' ? body.row : -1;
        const key = input[rowIndex]?.key ?? null;
        const unavailable = Boolean(body && 'code' in body && body.code === 'account_unavailable');
        setProblem({ key, message: errorMessage(error, 'Could not save these accounts. Try again.'),
          reloadable: unavailable || (error instanceof ApiError && error.status === 409), unavailable });
        if (key) requestAnimationFrame(() => rows.current.get(key)?.focus());
        return;
      }
      setDraft({});
      await onSaved();
    });
  };

  if (!items.length) return null;
  return <section className={panel}>
    <h3 ref={heading} tabIndex={-1} className="text-lg font-semibold">Accounts to choose</h3>
    {accounts.loading && <p role="status" className="mt-2">Loading your accounts…</p>}
    {accounts.error && <div className="mt-2 space-y-2"><p role="alert">{accounts.error}</p>
      <Button type="button" onClick={() => void accounts.reload()} className={target}>Try again</Button></div>}
    {accounts.data && <form className="mt-3 space-y-5" onSubmit={submit}>
      <fieldset disabled={saving} className="min-w-0 space-y-5">
        <legend className="sr-only">Accounts for this payday</legend>
        {groupOrder.map((group) => {
          const inGroup = ordered.filter((item) => item.group === group);
          return inGroup.length > 0 && <div key={group} className="space-y-2">
            <h4 className="font-medium text-gray-700">{group}</h4>
            {inGroup.map((item) => <div key={item.key} tabIndex={-1} ref={(element) => {
              if (element) rows.current.set(item.key, element);
              else rows.current.delete(item.key);
            }} className="min-w-0 space-y-2 rounded-lg border border-gray-200 p-3">
              <div className="flex flex-wrap justify-between gap-x-3 gap-y-1">
                <span className="min-w-0 break-words font-semibold">{item.label}</span>
                <span className="text-sm tabular-nums text-gray-700">
                  {Object.entries(item.amounts).map(([side, cents]) => `${side === 'debit' ? 'Debit' : 'Credit'} ${money(cents)}`).join(' · ')}
                </span>
              </div>
              {item.messages.map((message) => <p key={message} className="break-words text-sm text-gray-700">{message}</p>)}
              <ChoiceFields accounts={accounts.data!.accounts} types={accounts.data!.types} treatments={item.treatments} label={item.label}
                suggestion={item.suggestion} inferredType={item.new_account_type} input={draft[item.key] ?? inputFor(item)}
                onChange={(change) => setDraft((old) => ({ ...old, [item.key]: change }))} />
              {problem?.key === item.key && <p role="alert" className="break-words text-sm font-medium text-red-800">{problem.message}</p>}
            </div>)}
          </div>;
        })}
      </fieldset>
      {problem && <div className="space-y-2 text-sm">
        <p role={problem.key ? 'status' : 'alert'} className="text-red-800">
          {problem.key ? 'No accounts were saved.' : problem.message}
        </p>
        {problem.reloadable && <Button type="button" variant="secondary" className={target} disabled={saving} onClick={() => {
          void run(async () => {
            await Promise.all([onReload(), accounts.reload()]);
            if (problem.unavailable && problem.key) {
              const key = problem.key;
              setDraft((previous) => {
                const otherRows = { ...previous };
                delete otherRows[key];
                return otherRows;
              });
            }
            setProblem(null);
            heading.current?.focus({ preventScroll: true });
          });
        }}>Reload entry and accounts</Button>}
      </div>}
      <Button type="submit" className={target} loading={saving} loadingLabel="Saving accounts…">Save accounts</Button>
    </form>}
  </section>;
}
