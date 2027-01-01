import { useEffect, useId, useMemo, useRef, useState, type KeyboardEvent, type ReactElement } from 'react';
import { Link, useNavigate } from 'react-router';
import { Plus, Search } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { NO_TAX_NUMBERS, useTaxFind } from '@/hooks/useTaxFind';
import { letterLine, shortReturnTitle, stageStyle, taxClientPath, taxReturnPath } from '@/lib/tax-practice';
import { cn } from '@/lib/utils';
import type { TaxClientSummary, TaxReturnSummary, TaxStageReference } from '@/services/tax-practice';

interface FoundRow {
  id: string;
  href: string;
  name: string;
  /** Beside the name: the phone number, or which return or letter it is. */
  aside: string;
  /** What their open return needs next, or that there isn't one. */
  next: string;
  stage?: TaxStageReference | null;
  late?: boolean;
}

const returnName = (item: TaxReturnSummary): string => (item.return_type === 'notice' ? letterLine(item) : shortReturnTitle(item));

function clientRow(client: TaxClientSummary): FoundRow {
  const open = client.open_return;
  const more = (client.open_return_count ?? 0) - 1;
  return {
    id: `client-${client.id}`, href: taxClientPath(client.id), name: client.display_name,
    aside: [client.phone ?? 'No phone saved', client.archived && 'Archived'].filter(Boolean).join(' · '),
    next: open
      ? `${returnName(open)}: ${open.next_step?.text ?? 'Open'}${more > 0 ? ` (and ${more} more open)` : ''}`
      : client.latest_return ? 'Nothing open' : 'No returns yet',
    stage: open?.stage, late: open?.late,
  };
}

function returnRow(item: TaxReturnSummary): FoundRow {
  return {
    id: `return-${item.id}`, href: taxReturnPath(item.id), name: item.client_display_name ?? 'Tax client',
    aside: returnName(item), next: item.next_step?.text ?? '', stage: item.stage, late: item.late,
  };
}

/**
 * "Who are you helping?": the same search as Find (⌘K), with each person's
 * phone, what their open return needs next and its stage. Arrows move, Enter
 * opens the first one, and someone we don't have can be added with what was
 * typed already filled in.
 */
export function TaxFindBox({ onSomeoneNew }: { onSomeoneNew: (typed: string) => void }): ReactElement {
  const context = useTaxPractice();
  const navigate = useNavigate();
  const listId = useId();
  const [typed, setTyped] = useState('');
  const [activeId, setActiveId] = useState<string>();
  // Enter pressed before the answer came: open the first one for that same text when it does.
  const openFor = useRef<string | null>(null);
  const activeRow = useRef<HTMLAnchorElement | null>(null);
  const query = typed.trim();
  const { answer, searching, taxNumber, retry } = useTaxFind({
    typed, enabled: true, organization: context.organization_id, userId: context.user_id, withOpenReturn: true,
  });
  // Someone already listed doesn't show again for each of their returns; a letter number finds the letter itself.
  const rows = useMemo<FoundRow[]>(() => {
    if (!answer || answer.failed) return [];
    const listed = new Set(answer.clients.map((client) => client.id));
    return [...answer.clients.map(clientRow), ...answer.returns.filter((item) => !listed.has(item.tax_client_id)).map(returnRow)];
  }, [answer]);
  const activeIndex = Math.max(0, rows.findIndex((row) => row.id === activeId));

  useEffect(() => {
    if (!answer || openFor.current !== answer.query) return;
    openFor.current = null;
    if (rows[0]) navigate(rows[0].href);
  }, [answer, rows, navigate]);

  useEffect(() => {
    if (activeId) activeRow.current?.scrollIntoView?.({ block: 'nearest' });
  }, [activeId]);

  function onKeyDown(event: KeyboardEvent<HTMLInputElement>): void {
    if (event.nativeEvent.isComposing) return;
    if ((event.key === 'ArrowDown' || event.key === 'ArrowUp') && rows.length > 0) {
      event.preventDefault();
      const next = rows[Math.min(rows.length - 1, Math.max(0, activeIndex + (event.key === 'ArrowDown' ? 1 : -1)))];
      setActiveId(next.id);
    } else if (event.key === 'Enter' && query) {
      event.preventDefault();
      if (rows[activeIndex]) navigate(rows[activeIndex].href);
      else if (searching) openFor.current = query.slice(0, 100);
    } else if (event.key === 'Escape' && typed) {
      event.preventDefault();
      change('');
    }
  }

  function change(value: string): void {
    openFor.current = null;
    setActiveId(undefined);
    setTyped(value);
  }

  const nobody = answer !== null && !answer.failed && rows.length === 0;
  return (
    <div>
      <div className="relative">
        <Search aria-hidden="true" className="pointer-events-none absolute left-4 top-1/2 h-5 w-5 -translate-y-1/2 text-neutral-500" />
        <input
          type="search"
          role="combobox"
          aria-label="Who are you helping?"
          aria-expanded={rows.length > 0}
          aria-controls={rows.length > 0 ? listId : undefined}
          aria-activedescendant={rows.length > 0 ? `${listId}-${rows[activeIndex].id}` : undefined}
          aria-autocomplete="list"
          autoComplete="off"
          autoCorrect="off"
          spellCheck={false}
          enterKeyHint="search"
          placeholder="Name, phone or letter number"
          className="min-h-14 w-full rounded-2xl border border-neutral-300 bg-white py-3 pl-12 pr-4 text-lg text-neutral-950 shadow-sm placeholder:text-neutral-500 hover:border-neutral-400 focus:border-primary-500 focus:outline-none focus:ring-2 focus:ring-primary-200"
          value={typed}
          onChange={(event) => change(event.target.value)}
          onKeyDown={onKeyDown}
          // They've moved on, so an answer that comes late doesn't open anything.
          onBlur={() => { openFor.current = null; }}
        />
      </div>
      {/* Always here, so a screen reader hears the first answer too. */}
      <div className={query ? 'mt-2 overflow-hidden rounded-2xl border border-neutral-200 bg-white' : undefined}>
        {rows.length > 0 && (
          <div id={listId} role="listbox" aria-label="Clients and letters" className="divide-y divide-neutral-200">
            {rows.map((row, index) => (
              <Link
                key={row.id}
                id={`${listId}-${row.id}`}
                ref={index === activeIndex ? activeRow : undefined}
                role="option"
                aria-selected={index === activeIndex}
                tabIndex={-1}
                to={row.href}
                className={cn('flex min-h-14 items-center justify-between gap-3 px-4 py-2 hover:bg-neutral-50', index === activeIndex && 'bg-primary-50 hover:bg-primary-50')}
              >
                <span className="min-w-0">
                  <span className="block wrap-anywhere">
                    <span className="font-semibold text-neutral-950">{row.name}</span>{' '}
                    <span className="text-sm text-neutral-600">{row.aside}</span>
                  </span>
                  <span className="block wrap-anywhere text-sm text-neutral-700">
                    {row.late && <span className="font-semibold text-danger-700">Late. </span>}{row.next}
                  </span>
                </span>
                {row.stage && (
                  <span className="max-w-[40%] shrink-0 truncate rounded-full border px-2.5 py-0.5 text-xs font-semibold" style={stageStyle(row.stage.color)}>
                    {row.stage.name}
                  </span>
                )}
              </Link>
            ))}
          </div>
        )}
        <div role="status" className={cn('px-4 text-sm text-neutral-700', !query || rows.length > 0 ? 'sr-only' : 'py-3')}>
          {searching && 'Searching…'}
          {taxNumber && <p>{NO_TAX_NUMBERS}</p>}
          {rows.length > 0 && `${rows.length} found. Enter opens the first one.`}
          {nobody && <p className="wrap-anywhere">Nobody matches “{query}”. Try the last name, or the end of their phone number.</p>}
          {answer?.failed && <p>Search isn’t working right now. Check your connection and try again.</p>}
        </div>
        {nobody && (
          <div className="px-4 pb-4">
            <Button type="button" variant="outline" wrap onClick={() => onSomeoneNew(typed)}>
              <Plus aria-hidden="true" className="mr-2 h-4 w-4 shrink-0" />Add “{query.length > 40 ? `${query.slice(0, 39)}…` : query}” as someone new
            </Button>
          </div>
        )}
        {answer?.failed && <div className="px-4 pb-4"><Button type="button" variant="outline" onClick={retry}>Try again</Button></div>}
      </div>
    </div>
  );
}
