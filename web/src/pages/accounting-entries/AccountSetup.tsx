import { useCallback, useRef, useState, type FormEvent, type RefObject } from 'react';
import { Button } from '@/components/ui/button';
import { ApiError } from '@/services/api';
import type { BooksApi, SetupItem } from '@/services/books';
import { ChoiceFields } from './AccountPicker';
import { StarterList } from './StarterList';
import {
  acceptStarter, answerFor, blanksFor, choiceInput, dropAnswer, noAnswers, starterRows, usesOf,
  type AccountLists, type Answers, type StarterEdits, type StarterRow,
} from './answers';
import { errorMessage, isStaleBooksConflict, money, panel, target, useBooksLoad, useBooksSave } from './review';

const groupOrder = ['Wages', 'Taxes withheld', 'Employer taxes', 'Take-home pay', '401(k) and benefits', 'Untaxed pay to people', 'Loans and other deductions'];

interface Problem {
  key: string | null;
  message: string;
  reloadable: boolean;
  unavailable: boolean;
  /** Only a reload helps: someone else changed this first. */
  stale: boolean;
}

function saveProblem(error: unknown, keys: string[]): Problem {
  const body = error instanceof ApiError && error.data && typeof error.data === 'object' ? error.data : null;
  const row = body && 'row' in body && typeof body.row === 'number' ? body.row : -1;
  const unavailable = Boolean(body && 'code' in body && body.code === 'account_unavailable');
  return {
    key: keys[row] ?? null, message: errorMessage(error, 'Could not save these accounts. Try again.'),
    reloadable: unavailable || (error instanceof ApiError && error.status === 409), unavailable, stale: isStaleBooksConflict(error),
  };
}

function isAnswered(item: SetupItem, answers: Answers, { types }: AccountLists) {
  const answer = answerFor(item, answers);
  return answer.treatment !== null && blanksFor(item, answer.treatment, types).every((blank) => answer[blank.part] !== null);
}

/** Whether a change touched this question, or the new account it uses. */
function rowChanged(item: SetupItem, before: Answers, after: Answers, { types }: AccountLists) {
  return before.rows[item.key] !== after.rows[item.key]
    || after.added.some((account) => !before.added.includes(account) && usesOf(account.id, [item], after, types).length > 0);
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
  const lists = accounts.data;
  const [answers, setAnswers] = useState<Answers>(noAnswers);
  const [problem, setProblem] = useState<Problem | null>(null);
  const [starter, setStarter] = useState(false);
  const [edits, setEdits] = useState<StarterEdits>({});
  const [notice, setNotice] = useState('');
  const rows = useRef(new Map<string, HTMLDivElement>());
  const { saving, run } = useBooksSave();
  const groups = [...new Set([...groupOrder, ...items.map((item) => item.group)])];
  const ordered = groups.flatMap((group) => items.filter((item) => item.group === group));

  const change = (next: Answers) => {
    const failed = ordered.find((item) => item.key === problem?.key);
    if (problem && lists && !problem.stale && (!failed || rowChanged(failed, answers, next, lists))) setProblem(null);
    setAnswers(next);
  };
  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    void run(async () => {
      setProblem(null);
      setNotice('');
      try {
        await api.saveChoices(ordered.map((item) => choiceInput(item, item.expected_id, answers)));
      } catch (error) {
        const failed = saveProblem(error, ordered.map((item) => item.key));
        setProblem(failed);
        if (failed.key) requestAnimationFrame(() => rows.current.get(failed.key!)?.focus());
        return;
      }
      setAnswers(noAnswers);
      await onSaved();
    });
  };
  const reloadAll = () => void run(async () => {
    await Promise.all([onReload(), accounts.reload()]);
    if (problem?.unavailable && problem.key) setAnswers(dropAnswer(answers, problem.key));
    setProblem(null);
    heading.current?.focus({ preventScroll: true });
  });
  const acceptList = (accepted: StarterRow[]) => {
    if (!lists) return;
    const next = acceptStarter(accepted, ordered, answers, lists.accounts);
    const left = ordered.filter((item) => !isAnswered(item, next, lists));
    change(next);
    setStarter(false);
    setNotice(left.length ? `${left.length} ${left.length === 1 ? 'question still needs' : 'questions still need'} your answer. Then press Save accounts.`
      : 'Every question has an account. Check them, then press Save accounts.');
    requestAnimationFrame(() => (left.length ? rows.current.get(left[0].key) : heading.current)?.focus());
  };

  if (!items.length) return null;
  // Worked out again with every answer, so the list never holds a question someone just answered by hand.
  const suggested = lists ? starterRows(ordered, answers, lists, edits) : [];
  const offered = suggested.flatMap((row) => row.blanks).length > 1;
  return <section className={panel}>
    <h3 ref={heading} tabIndex={-1} className="text-lg font-semibold">Accounts to choose</h3>
    {accounts.loading && <p role="status" className="mt-2">Loading your accounts…</p>}
    {accounts.error && <div className="mt-2 space-y-2"><p role="alert">{accounts.error}</p>
      <Button type="button" onClick={() => void accounts.reload()} className={target}>Try again</Button></div>}
    {lists && <>
      {starter ? <StarterList rows={suggested} lists={lists} added={answers.added} onEdit={(row, edit) => setEdits({ ...edits, [row]: { ...edits[row], ...edit } })}
        onUse={acceptList} onClose={() => {
        setStarter(false);
        heading.current?.focus();
      }} /> : offered && <div className="mt-2 flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
        <p className="min-w-0 text-sm text-gray-700">Start with the accounts this payday needs, or choose each one below.</p>
        <Button type="button" variant="secondary" className={target} disabled={saving} onClick={() => {
          setEdits({});
          setStarter(true);
        }}>Use a starter list</Button>
      </div>}
      {notice && <p role="status" className="mt-2 text-sm text-green-900">{notice}</p>}
      <form className="mt-3 space-y-5" onSubmit={submit}>
        <fieldset disabled={saving} className="min-w-0 space-y-5">
          <legend className="sr-only">Accounts for this payday</legend>
          {groups.map((group) => {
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
                <ChoiceFields question={item} questions={ordered} lists={lists} overpaid={item.overpaid} answers={answers} onChange={change} />
                {problem?.key === item.key && <p role="alert" className="break-words text-sm font-medium text-red-800">{problem.message}</p>}
              </div>)}
            </div>;
          })}
        </fieldset>
        {problem && <div className="space-y-2 text-sm">
          <p role={problem.key ? 'status' : 'alert'} className="text-red-800">
            {problem.key ? 'No accounts were saved.' : problem.message}
          </p>
          {problem.reloadable && <Button type="button" variant="secondary" className={target} disabled={saving} onClick={reloadAll}>
            Reload entry and accounts</Button>}
        </div>}
        <Button type="submit" className={target} loading={saving} loadingLabel="Saving accounts…">Save accounts</Button>
      </form>
    </>}
  </section>;
}
