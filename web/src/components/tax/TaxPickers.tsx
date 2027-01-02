import { useCallback, useEffect, useId, useLayoutEffect, useRef, useState, type KeyboardEvent as ReactKeyboardEvent, type ReactElement, type ReactNode, type RefObject } from 'react';
import { createPortal } from 'react-dom';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { taxClientPath } from '@/lib/tax-practice';
import { cn } from '@/lib/utils';
import { Button } from '@/components/ui/button';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { taxPracticeApi, type TaxClientMatch, type TaxClientSummary, type TaxClientType, type TaxPersonReference } from '@/services/tax-practice';

/** "Nobody yet", "Me", the person already chosen, plus any known staff members from the workspace. */
export function PersonSelect({ label, value, current, userId, onChange, people = [], disabled = false, ariaLabel }: {
  label?: string;
  value: string;
  current?: TaxPersonReference | null;
  userId: number;
  onChange: (value: string) => void;
  people?: TaxPersonReference[];
  disabled?: boolean;
  ariaLabel?: string;
}): ReactElement {
  const seen = new Map<number, string>();
  people.forEach((person) => {
    if (person.id && person.id !== userId && !seen.has(person.id)) seen.set(person.id, person.name);
  });
  if (current?.id && current.id !== userId && !seen.has(current.id)) {
    seen.set(current.id, current.name);
  }
  const meRecord = (current?.id === userId ? current : null) ?? people.find((person) => person.id === userId) ?? null;
  const others = Array.from(seen.entries())
    .map(([id, name]) => ({ id, name }))
    .sort((a, b) => a.name.localeCompare(b.name));

  return (
    <Select label={label} aria-label={ariaLabel} value={value} disabled={disabled} onChange={(event) => onChange(event.target.value)}>
      <option value="">Nobody yet</option>
      <option value={userId}>{meRecord ? `${meRecord.name} (Me)` : 'Me'}</option>
      {others.map((person) => <option key={person.id} value={person.id}>{person.name}</option>)}
    </Select>
  );
}

function ClientDetails({ client }: { client: TaxClientSummary }): ReactElement | null {
  const details = [client.business_name !== client.display_name && client.business_name, client.phone].filter(Boolean).join(' · ');
  return details ? <span className="block truncate text-xs font-normal text-neutral-600">{details}</span> : null;
}

/** Room for about five names. With less than this under the box, the list goes to whichever side has more. */
const LIST_ROOM = 224;
const GAP = 4;
const EDGE = 8;

interface ListPlace { host: Element; left: number; width: number; above: boolean; edge: number; room: number; shown: boolean }

/**
 * Where a box's list goes: just under the box and its error line, or just above its label when there's more room
 * there, and never past the edge of what can be seen (a phone's keyboard takes some of it). The side and the room
 * come from the box alone, so the list keeps its place while the names in it change.
 */
function listPlace(box: HTMLElement): ListPlace {
  const rect = box.getBoundingClientRect();
  const view = window.visualViewport;
  const top = view?.offsetTop ?? 0;
  const bottom = top + (view?.height ?? window.innerHeight);
  const below = Math.max(0, bottom - EDGE - rect.bottom - GAP);
  const over = Math.max(0, rect.top - GAP - top - EDGE);
  const above = below < LIST_ROOM && over > below;
  // Scrolled out of its form or off the screen, the box takes its list with it.
  let shown = rect.bottom > top && rect.top < bottom;
  for (let part = box.parentElement; part && shown; part = part.parentElement) {
    if (!/auto|scroll|hidden|clip/.test(getComputedStyle(part).overflowY)) continue;
    const clip = part.getBoundingClientRect();
    shown = rect.bottom > clip.top && rect.top < clip.bottom;
  }
  return {
    host: box.closest('[data-dialog-portal]') ?? document.body, left: rect.left, width: rect.width,
    above, edge: above ? rect.top - GAP : rect.bottom + GAP, room: above ? over : below, shown,
  };
}

/** A list laid over everything around its box, so a form that scrolls can't cut it off and opening it moves nothing. */
function ListOver({ box, list, children }: { box: RefObject<HTMLElement | null>; list: RefObject<HTMLDivElement | null>; children: ReactNode }): ReactElement | null {
  const [place, setPlace] = useState<ListPlace>();
  const [more, setMore] = useState(false);

  // The box moves when its form scrolls, grows an error line or finishes opening, and when a phone's keyboard comes up.
  useLayoutEffect(() => {
    let frame = 0;
    const follow = () => {
      if (box.current) {
        const next = listPlace(box.current);
        setPlace((now) => (now && (Object.keys(next) as (keyof ListPlace)[]).every((key) => now[key] === next[key]) ? now : next));
      }
      const names = list.current?.querySelector('[data-names]');
      // Without the line that says so, its own height would show names too.
      const line = (names?.nextElementSibling as HTMLElement | null)?.offsetHeight ?? 0;
      setMore(Boolean(names && names.scrollHeight - names.scrollTop - names.clientHeight - line > 1));
      frame = window.requestAnimationFrame(follow);
    };
    follow();
    return () => window.cancelAnimationFrame(frame);
  }, [box, list]);

  if (!place) return null;
  return createPortal(
    <div
      ref={list}
      // Keeps the focus in the search box, so pressing a name or the scroll bar isn't taken for leaving it.
      onMouseDown={(event) => event.preventDefault()}
      className={cn('fixed z-[110] flex flex-col overflow-hidden rounded-xl border border-neutral-300 bg-white shadow-lg', !place.shown && 'invisible')}
      style={{ left: place.left, width: place.width, top: place.edge, maxHeight: place.room, transform: place.above ? 'translateY(-100%)' : undefined }}
    >
      <div data-names tabIndex={-1} className="min-h-0 overflow-y-auto overscroll-contain">{children}</div>
      {more && <p aria-hidden="true" className="shrink-0 border-t border-neutral-200 bg-neutral-50 px-3.5 py-1 text-xs font-medium text-neutral-700">More names below</p>}
    </div>,
    place.host,
  );
}

/**
 * Searches active Tax clients; once one is chosen it shows with a way to
 * change it. The names found lie over the form, and the chosen client takes
 * the same room as the search box, so picking one never moves the boxes below.
 */
export function ClientPicker({ value, name, onPick, error, label = 'Client', emptyHint = 'No active client matches. Add the client first, then create the return.', clientType, eligible, showDetails = false, wrapName = false }: {
  value: number | null; name: string; onPick: (client: TaxClientSummary | null) => void; error?: string; label?: string; emptyHint?: string;
  /** Only this kind of client. */
  clientType?: TaxClientType;
  /** Leaves out clients that can't be chosen here (the server still checks). */
  eligible?: (client: TaxClientSummary) => boolean;
  /** Adds each client's business and phone, to tell two people with one name apart. */
  showDetails?: boolean;
  wrapName?: boolean;
}): ReactElement {
  const [query, setQuery] = useState('');
  const [results, setResults] = useState<TaxClientSummary[]>();
  const [failed, setFailed] = useState(false);
  const [listOpen, setListOpen] = useState(false);
  /** The name the arrow keys are on. */
  const [marked, setMarked] = useState(-1);
  const box = useRef<HTMLDivElement>(null);
  const list = useRef<HTMLDivElement>(null);
  const listId = useId();
  /** The box and its names: one thing to the person, though the names sit elsewhere on the page. */
  const inside = useCallback((node: EventTarget | null) => Boolean(box.current?.contains(node as Node) || list.current?.contains(node as Node)), []);
  // The button or box somebody just used is gone after a pick or a change, so what took its place gets the focus.
  const moveFocus = useRef(false);

  useEffect(() => {
    if (value) return;
    const controller = new AbortController();
    const timer = globalThis.setTimeout(() => {
      setFailed(false);
      taxPracticeApi.listClients({ q: query.trim(), archived: 'active', client_type: clientType, per_page: 8 }, controller.signal)
        .then((page) => {
          // An older search can answer after a newer one has begun. Its names aren't for what's in the box.
          if (controller.signal.aborted) return;
          setResults(eligible ? page.items.filter(eligible) : page.items);
          setMarked(-1);
        })
        .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    }, query ? 250 : 0);
    return () => { globalThis.clearTimeout(timer); controller.abort(); };
  }, [query, value, clientType, eligible]);

  useEffect(() => {
    if (!listOpen) return;
    const away = (event: PointerEvent) => { if (!inside(event.target)) setListOpen(false); };
    // Escape puts the names away first and leaves the form open. A dialog listens on the document, so this listens before it.
    const escape = (event: KeyboardEvent) => {
      if (event.key !== 'Escape' || !inside(event.target)) return;
      event.preventDefault();
      event.stopPropagation();
      setListOpen(false);
    };
    document.addEventListener('pointerdown', away);
    window.addEventListener('keydown', escape, true);
    return () => {
      document.removeEventListener('pointerdown', away);
      window.removeEventListener('keydown', escape, true);
    };
  }, [listOpen, inside]);

  useEffect(() => { if (!listOpen) setMarked(-1); }, [listOpen]);
  useEffect(() => {
    if (marked >= 0) list.current?.querySelector('[aria-selected="true"]')?.scrollIntoView?.({ block: 'nearest' });
  }, [marked]);

  // On a short screen the line that says what is wrong can be under the form's buttons.
  useEffect(() => { if (error) box.current?.scrollIntoView?.({ block: 'nearest' }); }, [error]);

  useEffect(() => {
    if (!moveFocus.current) return;
    moveFocus.current = false;
    box.current?.querySelector<HTMLElement>('input, button')?.focus({ preventScroll: true });
  }, [value]);

  function pick(client: TaxClientSummary | null): void {
    moveFocus.current = true;
    setListOpen(false);
    // The next search starts from nothing, not from the last one's words and names.
    setQuery('');
    setResults(undefined);
    setFailed(false);
    onPick(client);
  }

  if (value) {
    return (
      <div ref={box} className="space-y-1.5">
        <span className={FIELD_LABEL}>{label}</span>
        <div className="flex min-h-11 items-center justify-between gap-3 rounded-xl border border-neutral-300 bg-neutral-50 pl-3.5 sm:min-h-10 sm:pointer-coarse:min-h-11">
          <span className={cn('min-w-0 text-sm font-semibold text-neutral-950', wrapName ? 'py-1 [overflow-wrap:anywhere]' : 'truncate')}>{name || 'Chosen client'}</span>
          <Button type="button" variant="ghost" className="-my-px shrink-0" onClick={() => pick(null)}>Change</Button>
        </div>
      </div>
    );
  }

  const names = failed ? [] : results ?? [];
  const namesOpen = listOpen && names.length > 0;
  const optionId = (client: TaxClientSummary) => `${listId}-${client.id}`;

  function onKey(event: ReactKeyboardEvent<HTMLInputElement>): void {
    if (event.nativeEvent.isComposing) return;
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      event.preventDefault();
      setListOpen(true);
      if (names.length === 0) return;
      const down = event.key === 'ArrowDown';
      setMarked((now) => (now < 0 ? (down ? 0 : names.length - 1) : (now + (down ? 1 : -1) + names.length) % names.length));
    } else if (event.key === 'Enter' && listOpen) {
      const client = names[marked];
      if (client) pick(client);
      // Half a name typed isn't a client yet, so Enter doesn't send the form without one.
      if (client || query.trim()) event.preventDefault();
    }
  }

  return (
    // The list sits outside the form on the page, so aria-owns keeps it in the form for a screen reader.
    <div ref={box} aria-owns={namesOpen ? listId : undefined} onBlur={(event) => { if (event.relatedTarget && !inside(event.relatedTarget)) setListOpen(false); }}>
      <Input
        label={label} type="search" placeholder="Name, business or phone" autoComplete="off" value={query} error={error}
        role="combobox" aria-autocomplete="list" aria-expanded={namesOpen} aria-controls={namesOpen ? listId : undefined}
        aria-activedescendant={namesOpen && names[marked] ? optionId(names[marked]) : undefined}
        onFocus={() => setListOpen(true)} onClick={() => setListOpen(true)} onKeyDown={onKey}
        // Enter can't take a name marked before these letters were typed.
        onChange={(event) => { setQuery(event.target.value); setListOpen(true); setMarked(-1); }}
      />
      {listOpen && (failed || results) && (
        <ListOver box={box} list={list}>
          {failed ? (
            <p role="status" className="px-3.5 py-3 text-sm text-danger-700">Clients couldn’t be searched. Check your connection and type again.</p>
          ) : names.length === 0 ? (
            <p role="status" className="px-3.5 py-3 text-sm text-neutral-700">{emptyHint}</p>
          ) : (
            <ul id={listId} role="listbox" aria-label="Matching clients" className="divide-y divide-neutral-200">
              {names.map((client, index) => (
                <li
                  key={client.id} id={optionId(client)} role="option" aria-selected={index === marked} onClick={() => pick(client)}
                  className={cn('flex min-h-11 cursor-pointer items-center px-3.5 text-left text-sm font-semibold text-neutral-900 hover:bg-primary-50/60', index === marked && 'bg-primary-100 hover:bg-primary-100')}
                >
                  <span className="min-w-0 py-1.5">
                    <span className="block truncate">{client.display_name}</span>
                    {showDetails && <ClientDetails client={client} />}
                  </span>
                </li>
              ))}
            </ul>
          )}
        </ListOver>
      )}
    </div>
  );
}

/** The firm already has someone by this name, phone or business: use them, or say it's someone else. */
export function KnownClients({ message, matches, name, busy, onUse, onAddAnother }: {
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
