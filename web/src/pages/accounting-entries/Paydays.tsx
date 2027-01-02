import { useCallback, useEffect, useState } from 'react';
import { ChevronRight } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { formatDate, formatDateRange } from '@/lib/display-date';
import type { BooksApi, Payday, PaydayStatus } from '@/services/books';
import { entryKey, entryName, money, panel, paydaySummary, statusText, target, useBooksLoad, withRunType } from './review';

export function Paydays({ api, page, setPage, open }: {
  api: BooksApi;
  page: number;
  setPage: (page: number) => void;
  open: (payday: Payday, focus?: string) => void;
}) {
  const load = useCallback((signal: AbortSignal) => api.paydays(page, signal), [api, page]);
  const { data, error, loading, reload } = useBooksLoad(load, 'Could not load paydays. Try again.');
  return (
    <section aria-labelledby="books-paydays-title" className={panel}>
      <h2 id="books-paydays-title" className="text-lg font-semibold">Paydays</h2>
      {loading && <p className="mt-3 text-sm text-gray-600" role="status">Loading paydays…</p>}
      {error && <div className="mt-3 space-y-2">
        <p role="alert">{error}</p><Button onClick={() => void reload()} className={target}>Try again</Button>
      </div>}
      {data && (data.paydays.length ? (
        <PaydayRows api={api} paydays={data.paydays} open={open} />
      ) : <p className="mt-3 text-gray-600">No finished paydays to show. Come back after payroll is final.</p>)}
      {data && (page > 1 || data.has_next_page) && <nav aria-label="Payday pages" className="mt-4 flex flex-wrap items-center gap-2">
        <Button variant="secondary" className={target} disabled={page <= 1} onClick={() => setPage(page - 1)}>Newer paydays</Button>
        <Button variant="secondary" className={target} disabled={!data.has_next_page} onClick={() => setPage(page + 1)}>Older paydays</Button>
        <span className="text-sm text-gray-600">Page {page}</span>
      </nav>}
    </section>
  );
}

// Read rows first. Check their status in small groups so a page doesn't
// send every detailed payroll read to the server at once.
function usePaydayStatuses(api: BooksApi, rows: Payday[], receive: (id: number, status: PaydayStatus | 'error') => void) {
  useEffect(() => {
    const controller = new AbortController();
    const queue = rows.values();
    async function checkNext() {
      for (const row of queue) {
        if (controller.signal.aborted) break;
        try {
          const result = await api.status(row.id, controller.signal);
          if (!controller.signal.aborted) receive(row.id, result);
        } catch {
          if (!controller.signal.aborted) receive(row.id, 'error');
        }
      }
    }
    void Promise.all([checkNext(), checkNext()]);
    return () => controller.abort();
  }, [api, rows, receive]);
}

function PaydayRows({ api, paydays, open }: { api: BooksApi; paydays: Payday[]; open: (payday: Payday, focus?: string) => void }) {
  const [statuses, setStatuses] = useState<Record<number, PaydayStatus | 'error'>>({});
  const receive = useCallback((id: number, status: PaydayStatus | 'error') => {
    setStatuses((old) => ({ ...old, [id]: status }));
  }, []);
  usePaydayStatuses(api, paydays, receive);
  return <ul className="mt-2 divide-y divide-gray-200">
    {paydays.map((payday) => <PaydayRow key={payday.id} payday={payday} status={statuses[payday.id]} open={open} />)}
  </ul>;
}

function PaydayRow({ payday, status, open }: {
  payday: Payday;
  status?: PaydayStatus | 'error';
  open: (payday: Payday, focus?: string) => void;
}) {
  const available = status && status !== 'error' ? status : null;
  const main = available ? paydaySummary(available) : undefined;
  const label = main ? statusText(main) : available?.refused_reason ? "Can't be booked yet"
    : status ? 'Open payday to check its status' : 'Checking status…';
  const reason = main?.reason || (!main && available?.refused_reason);
  return (
    <li className="py-1">
      <button type="button" onClick={() => open(payday)}
        className="grid min-h-11 w-full grid-cols-[minmax(0,1fr)_auto] items-center gap-x-2 gap-y-1 rounded-lg p-3 text-left hover:bg-gray-50 sm:grid-cols-[minmax(0,1.2fr)_minmax(0,1fr)_minmax(0,1.3fr)_auto] sm:gap-x-5">
        <span className="min-w-0">
          <span className="block font-semibold text-primary-800">{withRunType(formatDate(payday.pay_date), payday)}</span>
          <span className="block text-sm text-gray-600">Pay period {formatDateRange(payday.start_date, payday.end_date)}</span>
        </span>
        <span className="text-right text-sm tabular-nums sm:text-left">
          <span className="block font-semibold">{payday.take_home_cents === null ? 'Unavailable' : money(payday.take_home_cents)}</span>
          <span className="text-gray-600">Take-home pay</span>
        </span>
        <span aria-live="polite" className="min-w-0 break-words text-sm">
          <span className="font-medium">{label}</span>
          {reason && <span className="block text-gray-600">{reason}</span>}
        </span>
        <ChevronRight aria-hidden className="h-4 w-4 justify-self-end text-gray-500" />
      </button>
      {available?.entries.filter((entry) => entry.kind !== 'payday').map((entry) => <button key={entryKey(entry)} type="button"
        onClick={() => open(payday, entryKey(entry))}
        className="ml-4 block min-h-11 max-w-[calc(100%-1rem)] rounded-md px-3 py-2 text-left text-sm hover:bg-gray-50">
        <span className="font-medium text-primary-800">{entryName(entry)} · {formatDate(entry.date)}</span>
        <span className="block break-words text-gray-700">{statusText(entry)}{entry.reason && `. ${entry.reason}`}</span>
      </button>)}
    </li>
  );
}
