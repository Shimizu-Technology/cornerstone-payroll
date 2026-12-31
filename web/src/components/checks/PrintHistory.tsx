import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Button } from '@/components/ui/button';
import { onFileRecorded } from '@/lib/file-purpose';
import { printHistoryApi, type PrintHistoryData } from '@/services/api';
import { UNMATCHED_NOTE, historyAction, historyLines, historyTime } from './print-history-text';

interface PrintHistoryProps {
  payPeriodId: number;
  companyId: number;
  refreshToken?: number;
}

/** Who last saved or printed this pay run's checks and stubs, with the full list on request. */
export function PrintHistory({ payPeriodId, companyId, refreshToken = 0 }: PrintHistoryProps): ReactElement {
  const run = `${companyId}:${payPeriodId}`;
  const [loaded, setLoaded] = useState<{ run: string; history: PrintHistoryData } | null>(null);
  const [failedRun, setFailedRun] = useState<string | null>(null);
  const request = useRef(0);

  const load = useCallback(async (): Promise<void> => {
    const current = ++request.current;
    try {
      const { print_history: history } = await printHistoryApi.get(payPeriodId, companyId);
      if (current !== request.current) return;
      setLoaded({ run, history });
      setFailedRun(null);
    } catch {
      if (current === request.current) setFailedRun(run);
    }
  }, [companyId, payPeriodId, run]);

  useEffect(() => {
    void load();
    return () => { request.current += 1; };
  }, [load, refreshToken]);
  useEffect(() => onFileRecorded(() => { void load(); }), [load]);

  const history = loaded?.run === run ? loaded.history : null;
  if (failedRun === run) {
    return (
      <div className="flex flex-wrap items-center gap-x-3 gap-y-2 text-sm text-neutral-600">
        <p role="status">The print history didn’t load. Printing still works.</p>
        <Button size="sm" variant="outline" onClick={() => void load()}>Try again</Button>
      </div>
    );
  }
  if (!history) return <p className="text-sm text-neutral-500">Loading print history…</p>;

  return (
    <div className="min-w-0 text-sm text-neutral-600">
      <div className="space-y-1" aria-live="polite">
        {historyLines(history).map((line) => <p key={line} className="wrap-anywhere">{line}</p>)}
      </div>
      {history.entries.length > 0 && (
        <details className="mt-1">
          <summary className="min-h-11 w-fit cursor-pointer py-3 font-semibold text-primary-700 hover:text-primary-900">Print history</summary>
          <p className="pb-2 text-neutral-500">Files opened, saved or sent to a print window. The app can’t tell if paper came out.</p>
          <ul aria-label="Print history" tabIndex={0} className="max-h-96 divide-y divide-neutral-100 overflow-y-auto border-t border-neutral-100">
            {history.entries.map((entry) => (
              <li key={entry.id} className="grid gap-x-4 gap-y-0.5 py-2.5 sm:grid-cols-[minmax(0,1fr)_10rem_minmax(0,11rem)_10rem]">
                <span className="wrap-anywhere font-medium text-neutral-900">{entry.file}</span>
                <span>{historyAction(entry)}</span>
                <span className="wrap-anywhere">{entry.who}{entry.by_client ? ' (client)' : ''}</span>
                <time dateTime={entry.at} className="text-neutral-500 sm:text-right">{historyTime(entry.at)}</time>
              </li>
            ))}
          </ul>
          {history.unmatched_older_files && <p className="pt-2 text-neutral-500">{UNMATCHED_NOTE}</p>}
          {history.more && <p className="pt-2 text-neutral-500">Showing the latest {history.entries.length}. Older entries are in the Activity tab.</p>}
        </details>
      )}
    </div>
  );
}
