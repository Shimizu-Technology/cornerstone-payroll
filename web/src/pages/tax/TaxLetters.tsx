import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Link, useNavigate, useSearchParams } from 'react-router';
import { Mail, Pencil, Plus } from 'lucide-react';
import { FilterChip, FilterChipRow } from '@/components/tax/FilterChipRow';
import { CheckboxRow, TaxDialog } from '@/components/tax/TaxFormParts';
import { TaxLogLetterDialog } from '@/components/tax/TaxLogLetterDialog';
import type { NewReturnClient } from '@/components/tax/TaxNewReturnDialog';
import { PersonSelect } from '@/components/tax/TaxPickers';
import { SearchNote } from '@/components/tax/SearchNote';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { useListSearch } from '@/hooks/useListSearch';
import { useTaxStaffPeople } from '@/hooks/useTaxStaffPeople';
import { LETTER_AGENCIES, PAYROLL_LETTERS_PATH, TAX_DATE_ERROR, taxReturnPath, validTaxDate, validationMessage } from '@/lib/tax-practice';
import { cn } from '@/lib/utils';
import {
  taxPracticeApi, type TaxLetter, type TaxLetterPage, type TaxLetterTab, type TaxReturnInput,
} from '@/services/tax-practice';

const TABS: { id: TaxLetterTab; label: string }[] = [
  { id: 'to_answer', label: 'To answer' }, { id: 'mine', label: 'Mine' }, { id: 'answered', label: 'Answered' },
];
const SHORT_DATE = new Intl.DateTimeFormat('en-US', { month: 'short', day: 'numeric', timeZone: 'UTC' });
const rowKey = (letter: TaxLetter) => `${letter.kind}:${letter.id}`;

function answerBy(letter: TaxLetter, today: string): { date: string; urgency?: string } {
  if (letter.answered) return { date: 'Answered' };
  if (!letter.due_on) return { date: 'No date yet', urgency: 'Find the answer-by date' };

  const due = new Date(`${letter.due_on}T00:00:00Z`);
  if (!Number.isFinite(due.getTime())) return { date: `By ${letter.due_on}` };
  const days = Math.round((due.getTime() - Date.parse(`${today}T00:00:00Z`)) / 86_400_000);
  const date = `By ${SHORT_DATE.format(due)}`;
  const span = `${Math.abs(days)} ${Math.abs(days) === 1 ? 'day' : 'days'}`;
  if (days < 0) return { date, urgency: `${span} late` };
  if (days === 0) return { date, urgency: 'Due today' };
  return { date, ...(days <= 7 && { urgency: `${span} left` }) };
}

function DueDateDialog({ letter, onClose, onSave, busy, error }: {
  letter: TaxLetter;
  onClose: () => void;
  onSave: (date: string | null) => void;
  busy: boolean;
  error?: string;
}): ReactElement {
  const [date, setDate] = useState(letter.due_on ?? '');
  const [noDate, setNoDate] = useState(false);
  const [dateError, setDateError] = useState<string>();
  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (date && !noDate && !validTaxDate(date)) { setDateError(TAX_DATE_ERROR); return; }
    if (date || noDate) onSave(noDate ? null : date);
  };
  return (
    <TaxDialog open title="Answer by" description={letter.client_name} busy={busy}
      onOpenChange={(next) => { if (!next) onClose(); }}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="letter-answer-by" loading={busy} disabled={!date && !noDate}>Save date</Button>
      </>}>
      <form id="letter-answer-by" noValidate onSubmit={submit} className="space-y-3">
        {error && <Alert tone="error">{error}</Alert>}
        <Input label="Answer by" type="date" value={noDate ? '' : date} error={dateError} helperText="Check the date printed on the letter."
          disabled={noDate || busy} onChange={(event) => { setDateError(undefined); setDate(event.target.value); }} />
        <CheckboxRow label="No date on the letter" hint="It goes first on the Letters list until someone finds the date." checked={noDate} onChange={(value) => { setDateError(undefined); setNoDate(value); }} disabled={busy} />
      </form>
    </TaxDialog>
  );
}

export function TaxLetters(): ReactElement {
  const context = useTaxPractice();
  const navigate = useNavigate();
  const people = useTaxStaffPeople(context, { skipReturnsFetch: true });
  const [params, setParams] = useSearchParams();
  const tab = TABS.find(({ id }) => id === params.get('tab'))?.id ?? 'to_answer';
  const client = params.get('client') ?? '';
  const [preselected, setPreselected] = useState<NewReturnClient>();
  const [query, setQuery] = useState('');
  const [cursors, setCursors] = useState<string[]>([]);
  const searchFor = useCallback((next: string) => { setCursors([]); setQuery(next); }, []);
  const search = useListSearch(query, searchFor, 250);
  const cursorScope = useRef({ tab, client });
  const currentScope = cursorScope.current.tab === tab && cursorScope.current.client === client;
  const after = currentScope ? cursors.at(-1) : undefined;
  const requestKey = JSON.stringify([context.organization_id, tab, client, query, after]);
  const heading = useRef<HTMLHeadingElement>(null);
  const list = useRef<HTMLUListElement>(null);
  const pendingFocus = useRef<{ key: string; requestKey: string; index: number; control: 'owner' | 'date' }>(null);
  const [loaded, setLoaded] = useState<{ requestKey: string; page: TaxLetterPage }>();
  const result = loaded?.requestKey === requestKey ? loaded.page : undefined;
  const [loading, setLoading] = useState(true);
  const [loadFailed, setLoadFailed] = useState(false);
  const [refresh, setRefresh] = useState(0);
  const [editing, setEditing] = useState<TaxLetter>();
  const [savingId, setSavingId] = useState<number>();
  const [saveError, setSaveError] = useState<string>();
  const [feedback, setFeedback] = useState<string>();

  const setParam = (name: string, value?: string) => {
    const next = new URLSearchParams(params);
    if (value) next.set(name, value);
    else next.delete(name);
    setParams(next, { replace: true });
  };
  const log = () => setParam('new', '1');
  const close = (saved: boolean) => {
    setParam('new');
    if (saved) setRefresh((value) => value + 1);
  };

  useEffect(() => {
    if (currentScope) return;
    cursorScope.current = { tab, client };
    setCursors([]);
  }, [client, currentScope, tab]);

  useEffect(() => {
    const controller = new AbortController();
    setLoadFailed(false);
    setLoading(true);
    taxPracticeApi.listLetters({ tab, client: client || undefined, q: query || undefined, after }, controller.signal)
      .then((page) => { if (!controller.signal.aborted) setLoaded({ requestKey, page }); })
      .catch(() => {
        if (!controller.signal.aborted) setLoadFailed(true);
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [after, client, query, refresh, requestKey, tab]);

  useEffect(() => {
    if (!client || !/^\d+$/.test(client)) return;
    const controller = new AbortController();
    taxPracticeApi.getClient(Number(client), controller.signal).then((value) => {
      if (!controller.signal.aborted) setPreselected({ id: value.id, name: value.display_name, type: value.client_type });
    }).catch(() => undefined);
    return () => controller.abort();
  }, [client]);

  useEffect(() => {
    if (loading || !pendingFocus.current) return;
    const { key, index, control, requestKey: savedRequestKey } = pendingFocus.current;
    pendingFocus.current = null;
    if (requestKey !== savedRequestKey) return;
    const rows = Array.from(list.current?.querySelectorAll<HTMLLIElement>('li') ?? []);
    const row = rows.find((item) => item.dataset.letterKey === key);
    const sameControl = row?.querySelector<HTMLElement>(control === 'owner' ? 'select' : 'button');
    (sameControl ?? rows[Math.min(index, rows.length - 1)]?.querySelector('a') ?? heading.current)?.focus();
  }, [loading, requestKey, result]);

  async function update(letter: TaxLetter, changes: TaxReturnInput) {
    if (savingId !== undefined) return;
    setSavingId(letter.id);
    setSaveError(undefined);
    setFeedback(undefined);
    try {
      await taxPracticeApi.updateReturn(letter.id, changes);
      setEditing(undefined);
      setFeedback(changes.due_on === undefined ? 'Assignment saved.' : 'Answer-by date saved.');
      const key = rowKey(letter);
      pendingFocus.current = {
        key, requestKey, index: Math.max(0, (result?.letters ?? []).findIndex((row) => rowKey(row) === key)),
        control: changes.due_on === undefined ? 'owner' : 'date',
      };
      setLoading(true);
      setRefresh((value) => value + 1);
    } catch (error) {
      setSaveError(validationMessage(error, 'The letter couldn’t be updated. Try again.'));
    } finally {
      setSavingId(undefined);
    }
  }

  const clientName = preselected?.id === Number(client) ? preselected : undefined;
  const letterRows = result?.letters ?? [];

  return (
    <div className="mx-auto w-full min-w-0 max-w-6xl space-y-4">
      <header className="flex flex-wrap items-center justify-between gap-3">
        <h1 ref={heading} tabIndex={-1} className="font-display text-[1.65rem] font-extrabold tracking-tight text-neutral-950 sm:text-3xl">Letters</h1>
        <Button onClick={log}><Plus className="mr-1.5 h-4 w-4" aria-hidden="true" />Log a letter</Button>
        {result?.meta.can_open_payroll && (
          <p className="-my-2 w-full text-sm text-neutral-700">
            Letters about a payroll client’s paycheck taxes are kept in <Link to={PAYROLL_LETTERS_PATH} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4">Tax agency letters</Link>.
          </p>
        )}
      </header>
      {client && (
        <Alert tone="info" className="flex flex-wrap items-center justify-between gap-2">
          <span className="min-w-0 break-words">Showing letters for {clientName?.name ?? 'one client'}</span>
          <Button type="button" variant="outline" onClick={() => { setCursors([]); setParam('client'); }}>Show every client</Button>
        </Alert>
      )}
      <div className="grid min-w-0 gap-3 lg:flex lg:items-center">
        <FilterChipRow ariaLabel="Filter letters" className="lg:max-w-[55%]">
          {TABS.map(({ id, label }) => <FilterChip key={id} label={label} active={id === tab}
            count={result?.counts[id]} onClick={() => { setCursors([]); setParam('tab', id === 'to_answer' ? undefined : id); }} />)}
        </FilterChipRow>
        <div className="min-w-0 flex-1 lg:max-w-sm">
          <Input aria-label="Search letters" type="search" placeholder="Client name, letter number or subject"
            value={search.text} onChange={(event) => search.setText(event.target.value)} />
          <SearchNote show={search.taxNumber} className="mt-1" />
        </div>
      </div>
      <div className="sr-only" role="status">{feedback}</div>
      {saveError && !editing && <Alert tone="error">{saveError}</Alert>}
      {loadFailed && (
        <Alert tone="error" className="flex flex-wrap items-center justify-between gap-3">
          Letters couldn’t be loaded.
          <Button type="button" variant="outline" onClick={() => setRefresh((value) => value + 1)}>Try again</Button>
        </Alert>
      )}
      {!result && loading ? (
        <WorkspaceLoader label="Loading letters" minHeightClassName="min-h-40" />
      ) : result && letterRows.length === 0 ? (
        <div className="space-y-3 rounded-2xl border border-dashed border-neutral-300 bg-white p-5 text-sm text-neutral-700">
          {tab === 'answered' && !query ? <>
            <p>No answered letters yet. A letter comes here once it’s marked as answered.</p>
            <Button variant="outline" onClick={() => setParam('tab')}>Show letters to answer ({result.counts.to_answer})</Button>
          </> : <>
            <p>{query ? 'No letters match that search.' : 'Letters from tax agencies appear here with who has them and when to answer.'}</p>
            <Button variant="outline" onClick={log}>Log a letter</Button>
          </>}
        </div>
      ) : result && (
        <ul ref={list} aria-label="Letters" aria-busy={loading} className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
          {letterRows.map((row) => {
            const due = answerBy(row, result?.meta.today ?? '');
            const payroll = row.kind === 'payroll';
            const name = row.client_name;
            return (
              <li key={rowKey(row)} data-letter-key={rowKey(row)} className="relative grid min-w-0 gap-1.5 px-3 py-2.5 first:rounded-t-2xl last:rounded-b-2xl hover:bg-neutral-50 lg:grid-cols-[minmax(0,1fr)_minmax(0,12rem)_minmax(0,10rem)] lg:items-center">
                <Link to={payroll ? `${PAYROLL_LETTERS_PATH}?notice=${row.id}` : taxReturnPath(row.id)}
                  className="flex min-h-11 min-w-0 items-start gap-2.5 rounded-md py-1 text-left after:absolute after:inset-0 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                  <Mail aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-neutral-500" />
                  <span className="min-w-0 flex-1">
                    <span className="block text-sm font-bold text-neutral-950 [overflow-wrap:anywhere]">{name}</span>
                    <span className="flex min-w-0 flex-wrap items-center gap-x-1.5 text-sm text-neutral-600 [overflow-wrap:anywhere]">
                      {LETTER_AGENCIES[row.agency] ?? row.agency}{row.number && <span className="min-w-0">· {row.number}</span>}
                      {payroll && <Badge variant="default">Payroll</Badge>}
                    </span>
                    <span className="block truncate text-sm text-neutral-600" title={row.subject}>{row.subject}</span>
                  </span>
                </Link>
                <div className="ml-6 grid min-w-0 grid-cols-2 items-center gap-2 lg:contents">
                  {payroll ? (
                    <span className={cn('min-w-0 break-words text-sm', row.assignee_name ? 'text-neutral-700' : 'font-semibold text-warning-900')}>
                      {row.assignee_name ?? 'Nobody yet'}
                    </span>
                  ) : (
                    <div className={cn('relative z-10 min-w-0', !row.assigned_to_id && '[&_select]:border-warning-300 [&_select]:bg-warning-50 [&_select]:font-semibold')}>
                      <PersonSelect ariaLabel={`Who has it for ${name}`} value={row.assigned_to_id ? String(row.assigned_to_id) : ''}
                        current={row.assigned_to_id && row.assignee_name ? { id: row.assigned_to_id, name: row.assignee_name } : null}
                        userId={context.user_id} people={people}
                        onChange={(value) => { void update(row, { assigned_to_id: Number(value) || null }); }} />
                    </div>
                  )}
                  {payroll ? (
                    <span className="min-w-0 text-sm font-medium text-neutral-800">
                      {due.date}{due.urgency && <span className="block font-bold text-danger-800">{due.urgency}</span>}
                    </span>
                  ) : (
                    <button type="button" aria-label={`Change answer-by date for ${name}: ${[due.date, due.urgency].filter(Boolean).join(', ')}`}
                      onClick={() => { setSaveError(undefined); setEditing(row); }}
                      className="relative z-10 min-h-11 min-w-0 rounded-md px-2 py-1 text-left text-sm font-medium text-neutral-800 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                      <span className="flex items-center gap-1.5">{due.date}<Pencil aria-hidden="true" className="h-3.5 w-3.5 shrink-0 text-neutral-500" /></span>
                      {due.urgency && <span className="block font-bold text-danger-800">{due.urgency}</span>}
                    </button>
                  )}
                </div>
              </li>
            );
          })}
        </ul>
      )}
      {(cursors.length > 0 || result?.meta.after) && (
        <nav aria-label="Letters pages" className="flex justify-end gap-2">
          <Button variant="outline" disabled={loading || !cursors.length} onClick={() => setCursors((values) => values.slice(0, -1))}>Previous</Button>
          <Button variant="outline" disabled={loading || !result?.meta.after} onClick={() => {
            if (result?.meta.after) setCursors((values) => [...values, result.meta.after as string]);
          }}>Next</Button>
        </nav>
      )}
      <TaxLogLetterDialog open={params.get('new') === '1'} clientId={client ? Number(client) : null} client={clientName}
        payroll={result && { canOpen: result.meta.can_open_payroll, canLog: result.meta.can_log_payroll }}
        onClose={close} onSaved={(saved, withFile) => navigate(taxReturnPath(saved.id, withFile ? 'documents' : undefined), { replace: true })} />
      {editing && <DueDateDialog letter={editing} busy={savingId !== undefined} error={saveError}
        onClose={() => { setEditing(undefined); setSaveError(undefined); }}
        onSave={(date) => { void update(editing, { due_on: date }); }} />}
    </div>
  );
}
