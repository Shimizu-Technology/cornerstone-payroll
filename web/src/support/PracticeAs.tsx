import { useEffect, useRef, useState, type ReactElement } from 'react';
import { ExternalLink } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import api, { ApiError } from '@/services/api';

interface PracticePerson {
  id: string;
  type: 'client' | 'employee';
  name: string;
  detail: string | null;
  available: boolean;
  reason: string | null;
}

interface PracticePeople {
  company: { id: number; name: string };
  managers: PracticePerson[];
  employees: PracticePerson[];
  contractors: PracticePerson[];
  /** Why nobody can be opened in the employee app, when that's so. */
  employee_app_note: string | null;
}

interface StartedPractice { pass: string; employee_url: string | null }

const GROUPS = [['managers', 'Managers'], ['employees', 'Employees'], ['contractors', 'Contractors']] as const;
// PracticePeople::LIMIT on the server.
const GROUP_LIMIT = 50;
export const PRACTICE_AS_ANCHOR = 'practice-as';

function problemText(error: unknown, fallback: string): string {
  if (!(error instanceof ApiError)) return fallback;
  const code = (error.data as { code?: unknown } | null)?.code;
  // A bare refusal is the server asking for the super admin's own second step.
  if (error.status === 403 && !code) return 'Sign in with your two-step code first, then try again.';
  return error.message || fallback;
}

/** Opens one of a demo company's people in a new tab, with no sign-in code (docs/runbooks/PRACTICE_AS.md). */
export function PracticeAs({ companyId, companyName }: { companyId: number; companyName: string }): ReactElement {
  const [people, setPeople] = useState<PracticePeople | null>(null);
  const [query, setQuery] = useState('');
  const [loadError, setLoadError] = useState<string | null>(null);
  const [openError, setOpenError] = useState<string | null>(null);
  const [opening, setOpening] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);
  const search = useRef<HTMLInputElement>(null);

  // The site search lands here.
  useEffect(() => {
    if (window.location.hash === `#${PRACTICE_AS_ANCHOR}`) search.current?.focus();
  }, []);

  useEffect(() => {
    const abort = new AbortController();
    const timer = window.setTimeout(() => {
      api.get<PracticePeople>('/auth/practice_session/targets', { q: query.trim() }, { companyId, signal: abort.signal })
        .then((next) => { if (!abort.signal.aborted) { setPeople(next); setLoadError(null); } })
        .catch((error) => { if (!abort.signal.aborted) setLoadError(problemText(error, 'Couldn’t load the people at this company.')); });
    }, query ? 200 : 0);
    return () => { abort.abort(); window.clearTimeout(timer); };
  }, [companyId, query, attempt]);

  const open = async (person: PracticePerson): Promise<void> => {
    if (opening) return;
    setOpenError(null);
    // Opened during the click, or the browser would block it.
    const tab = window.open('', '_blank');
    if (!tab) {
      setOpenError('Your browser blocked the new tab. Allow pop-ups for this site, then try again.');
      return;
    }
    setOpening(`${person.type}:${person.id}`);
    try {
      tab.opener = null;
      const started = await api.post<StartedPractice>('/auth/practice_session', { target_type: person.type, target_id: person.id }, { companyId });
      const destination = new URL(started.employee_url || '/app', window.location.origin);
      // In the fragment, the pass never reaches a server log or a referrer.
      destination.hash = new URLSearchParams({ practice: started.pass }).toString();
      tab.location.replace(destination.toString());
    } catch (error) {
      tab.close();
      setOpenError(problemText(error, 'Couldn’t open this person. Try again.'));
    } finally {
      setOpening(null);
    }
  };

  const nobody = people && GROUPS.every(([key]) => people[key].length === 0);

  return (
    <section id={PRACTICE_AS_ANCHOR} aria-labelledby="practice-as-heading" className="scroll-mt-20 space-y-4 rounded-lg border border-neutral-200 bg-white p-4">
      <div>
        <h3 id="practice-as-heading" className="font-semibold text-neutral-900">Practice as…</h3>
        <p className="mt-1 text-sm text-neutral-600">
          Open {companyName} as one of its people, in a new tab, without a sign-in code. Everything they can do works, and none of it is real.
        </p>
      </div>
      <Input ref={search} type="search" label="Find a person" autoComplete="off" className="min-h-11" value={query}
        onChange={(event) => setQuery(event.target.value)} />
      {openError && <p role="alert" className="rounded-lg bg-danger-50 p-3 text-sm text-danger-800">{openError}</p>}
      {loadError ? (
        <div role="alert" className="flex flex-wrap items-center gap-3 text-sm text-danger-800">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => { setLoadError(null); setAttempt((count) => count + 1); }}>Try again</Button>
        </div>
      ) : !people ? (
        <p role="status" className="text-sm text-neutral-600">Loading people…</p>
      ) : (
        <div className="space-y-4">
          {nobody && <p role="status" className="text-sm text-neutral-600">{query.trim() ? 'No one matches that name.' : 'No one works here yet.'}</p>}
          {people.employee_app_note && !nobody && <p className="text-sm text-neutral-700">{people.employee_app_note}</p>}
          {GROUPS.map(([key, title]) => people[key].length > 0 && (
            <div key={key}>
              <h4 id={`practice-${key}`} className="text-sm font-semibold text-neutral-700">{title}</h4>
              <ul aria-labelledby={`practice-${key}`} className="mt-1 divide-y divide-neutral-200 border-y border-neutral-200">
                {people[key].map((person) => (
                  <li key={person.id}>
                    <PersonRow person={person} opening={opening === `${person.type}:${person.id}`} disabled={opening !== null} onOpen={() => void open(person)} />
                  </li>
                ))}
              </ul>
              {people[key].length >= GROUP_LIMIT && <p className="mt-2 text-sm text-neutral-600">Showing the first {GROUP_LIMIT}. Search to find someone else.</p>}
            </div>
          ))}
        </div>
      )}
    </section>
  );
}

function PersonRow({ person, opening, disabled, onOpen }: { person: PracticePerson; opening: boolean; disabled: boolean; onOpen: () => void }): ReactElement {
  const row = 'flex min-h-11 w-full items-center justify-between gap-3 px-2 py-2 text-left text-sm';
  if (!person.available) return (
    <p className={`${row} text-neutral-500`}>
      <span className="min-w-0 [overflow-wrap:anywhere]">{person.name}</span>
      {person.reason && <span className="shrink-0 text-right max-sm:max-w-[50%]">{person.reason}</span>}
    </p>
  );
  return (
    <button type="button" onClick={onOpen} disabled={disabled}
      className={`${row} rounded-md text-neutral-900 transition-colors hover:bg-neutral-50 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary-700 disabled:opacity-60`}>
      <span className="min-w-0 font-medium [overflow-wrap:anywhere]">{person.name}<span className="sr-only"> (opens in a new tab)</span></span>
      <span className="flex shrink-0 items-center gap-2 text-neutral-600">
        {opening ? 'Opening…' : person.detail}
        <ExternalLink aria-hidden="true" className="size-4" />
      </span>
    </button>
  );
}
