import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { DemoBadge } from '@/components/ui/demo-badge';
import { formatDate } from '@/lib/display-date';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { clientInboxApi, type InboxCounts, type RunBoardResponse, type RunBoardRow } from '@/services/clientInbox';

/** Paydays this close count as due on the Inbox's first tab. */
export const PAYROLL_DUE_WINDOW_DAYS = 7;

type Client = { id: number; name: string };

interface InboxPayrollWorkProps {
  /** Clients the person can open that have firm payroll tools (payroll.firm_ops) on, marked live or demo. */
  firmOpsClients: (Client & { live: boolean; demo: boolean })[];
  /** Live clients the person can open without them: the Inbox can't see their paydays. */
  otherClients: Client[];
  /** The Client filter, when one is chosen. */
  selectedClientId: string;
  counts: InboxCounts | null;
  /** Whether the Inbox counts (which carry the W-4 forms waiting) are loaded. */
  countsStatus: 'loading' | 'failed' | 'ready';
  /** Goes up when the Inbox's Refresh is pressed, so this card loads again too. */
  refreshToken: number;
  onOpenRuns: (filters: Record<string, string>) => void;
  onOpenW4Reviews: (companyId: number) => void;
}

function addDays(isoDate: string, days: number): string {
  const date = new Date(`${isoDate}T00:00:00Z`);
  date.setUTCDate(date.getUTCDate() + days);
  return date.toISOString().slice(0, 10);
}

function plural(count: number, one: string, many: string): string {
  return `${count} ${count === 1 ? one : many}`;
}

function nameList(clients: Client[]): string {
  const names = clients.map(client => client.name);
  if (names.length <= 3) return names.length === 2 ? names.join(' and ') : names.join(', ');
  return `${names.slice(0, 2).join(', ')} and ${names.length - 2} more`;
}

/** Payroll runs not yet committed whose payday is past or within the due window. */
function duePayrolls(rows: RunBoardRow[], today: string): RunBoardRow[] {
  const limit = addDays(today, PAYROLL_DUE_WINDOW_DAYS);
  return rows.filter(row => !row.fulfillment && row.pay_date !== null && row.pay_date <= limit);
}

/** Clients, not payrolls, still to send files through the portal. */
function clientsAwaitingFiles(rows: RunBoardRow[], open: boolean): number {
  return new Set(rows.filter(row => row.stage === 'awaiting_files' && row.portal_files_enabled && row.files_open === open).map(row => row.company_id)).size;
}

/**
 * Work the Inbox rows don't list, so its first tab never reads as caught up
 * while it waits: payroll due and missing files for clients with firm payroll
 * tools on (from the Payroll runs board), and W-4 forms waiting for staff.
 * For clients without those tools it says plainly what the Inbox can't see.
 * Demo clients are counted only when one is picked in the Client filter, and
 * then marked as a demo, so a demo never makes real clients look covered.
 */
export function InboxPayrollWork({ firmOpsClients, otherClients, selectedClientId, counts, countsStatus, refreshToken, onOpenRuns, onOpenW4Reviews }: InboxPayrollWorkProps): ReactElement | null {
  const [board, setBoard] = useState<RunBoardResponse | null>(null);
  const [failed, setFailed] = useState(false);
  const version = useRef(0);
  const boardAvailable = firmOpsClients.length > 0;

  const load = useCallback(async (): Promise<void> => {
    const request = ++version.current;
    try {
      const response = await clientInboxApi.runBoard();
      if (version.current !== request) return;
      setBoard(response);
      setFailed(false);
    } catch {
      if (version.current === request) setFailed(true);
    }
  }, []);

  useEffect(() => {
    const requests = version;
    if (!boardAvailable) { setBoard(null); return; }
    void load();
    const refresh = () => { if (document.visibilityState !== 'hidden') void load(); };
    window.addEventListener('portal-work-changed', refresh);
    window.addEventListener('focus', refresh);
    const timer = setInterval(refresh, 60_000);
    return () => {
      ++requests.current;
      window.removeEventListener('portal-work-changed', refresh);
      window.removeEventListener('focus', refresh);
      clearInterval(timer);
    };
  }, [boardAvailable, load, refreshToken]);

  const inClient = (companyId: number) => !selectedClientId || String(companyId) === selectedClientId;
  const liveToolClients = firmOpsClients.filter(client => client.live && !client.demo);
  const selected = selectedClientId ? firmOpsClients.find(client => String(client.id) === selectedClientId) : undefined;
  const selectedDemo = selected?.demo ? selected : undefined;
  // With every client shown, the card speaks for live clients only; a picked client speaks for itself.
  const covered = selectedClientId ? selected !== undefined : liveToolClients.length > 0;
  const rows = (board?.enabled ? board.data : []).filter(row => inClient(row.company_id) && (selectedDemo !== undefined || !row.is_demo));
  // The server has the last word: the client list may still say a client has the tools after they were turned off.
  const boardCovers = Boolean(board?.enabled) && (selectedDemo !== undefined || (board?.meta.live_company_count ?? 0) > 0);
  const due = duePayrolls(rows, guamBusinessDate());
  const overdue = rows.filter(row => row.overdue).length;
  const filesNow = clientsAwaitingFiles(rows, true);
  const filesLater = clientsAwaitingFiles(rows, false);
  const approval = rows.filter(row => row.stage === 'awaiting_approval').length;
  const w4 = (counts?.w4_forms_waiting_by_company ?? []).filter(entry => inClient(entry.company_id));
  const w4Total = w4.reduce((sum, entry) => sum + entry.count, 0);
  const uncovered = otherClients.filter(client => inClient(client.id));
  // W-4 counts are for live clients only; say when they aren't in yet.
  const liveInView = !selectedDemo && (uncovered.length > 0 || liveToolClients.some(client => inClient(client.id)));
  const w4Pending = liveInView && countsStatus !== 'ready';

  if (!covered && w4Total === 0 && uncovered.length === 0 && !w4Pending) return null;

  const demo = selectedDemo ? 'Demo: ' : '';
  // Name the clients when only some are left out, or one is picked.
  const named = Boolean(selectedClientId) || liveToolClients.length > 0;
  const payrollItems: { key: string; text: string; filters: Record<string, string>; tone: string }[] = [];
  if (overdue) payrollItems.push({ key: 'overdue', text: `${demo}${plural(overdue, 'payroll run is', 'payroll runs are')} late`, filters: { blocker: 'overdue' }, tone: 'text-danger-800' });
  if (due.length) payrollItems.push({ key: 'due', text: `${demo}${plural(due.length, 'payroll is', 'payrolls are')} due by ${formatDate(addDays(guamBusinessDate(), PAYROLL_DUE_WINDOW_DAYS))}`, filters: {}, tone: 'text-neutral-950' });
  if (filesNow) payrollItems.push({ key: 'files', text: `${demo}${plural(filesNow, 'client hasn’t', 'clients haven’t')} sent files for this payday`, filters: { stage: 'awaiting_files_now' }, tone: 'text-warning-800' });
  if (approval) payrollItems.push({ key: 'approval', text: `${demo}${plural(approval, 'payroll waits', 'payrolls wait')} for approval`, filters: { stage: 'awaiting_approval' }, tone: 'text-primary-800' });

  return <Card aria-labelledby="inbox-payroll-work-title">
    <CardContent className="space-y-4 pt-6">
      <h2 id="inbox-payroll-work-title" className="text-base font-semibold text-neutral-950">Payroll work</h2>
      {boardAvailable && covered && (
        <div className="space-y-2">
          {selectedDemo && (
            <p className="flex flex-wrap items-center gap-1.5 text-sm text-neutral-700" data-testid="inbox-demo-note">
              <DemoBadge /><span className="[overflow-wrap:anywhere]">{selectedDemo.name} is a demo client, so these counts are sample data, not a real client’s.</span>
            </p>
          )}
          {failed && <p role="alert" className="text-sm text-danger-800">Payroll runs didn’t load. Open Payroll runs to see them.</p>}
          {!board && !failed && <p role="status" className="text-sm text-neutral-600">Loading payroll runs…</p>}
          {board && !failed && (payrollItems.length ? (
            <ul className="space-y-1">
              {payrollItems.map(item => <li key={item.key}>
                <button type="button" onClick={() => onOpenRuns(item.filters)} className={`min-h-11 text-left text-sm font-medium underline underline-offset-2 sm:min-h-0 ${item.tone}`}>{item.text}</button>
              </li>)}
            </ul>
          ) : !boardCovers ? (
            <p className="text-sm text-neutral-700">Payroll runs aren’t on for {selected ? selected.name : 'your clients'} right now, so paydays and missing files don’t show here.</p>
          ) : (
            <p className="text-sm text-neutral-700">{demo}{demo ? 'no' : 'No'} payroll is late or due in the next {PAYROLL_DUE_WINDOW_DAYS} days{filesLater ? `. ${plural(filesLater, 'client', 'clients')} still to send files for later paydays` : ''}.</p>
          ))}
          {board && !failed && payrollItems.length > 0 && filesLater > 0 && (
            <p className="text-xs text-neutral-600">{demo}{plural(filesLater, 'client', 'clients')} still to send files for later paydays.</p>
          )}
          <Button variant="outline" className="min-h-11" onClick={() => onOpenRuns({})}>Open Payroll runs</Button>
        </div>
      )}
      {w4Pending && (countsStatus === 'failed'
        ? <p className="text-sm text-danger-800">W-4 forms waiting for review didn’t load. Use Refresh to try again.</p>
        : <p role="status" className="text-sm text-neutral-600">Checking for W-4 forms waiting for review…</p>)}
      {!w4Pending && w4Total > 0 && (
        <div className="space-y-1">
          <p className="text-sm font-medium text-neutral-950">{plural(w4Total, 'W-4 form waits', 'W-4 forms wait')} for staff review</p>
          <ul className="flex flex-wrap gap-x-4 gap-y-1">
            {w4.map(entry => <li key={entry.company_id}>
              <button type="button" onClick={() => onOpenW4Reviews(entry.company_id)} className="min-h-11 text-left text-sm text-primary-800 underline underline-offset-2 [overflow-wrap:anywhere] sm:min-h-0">
                {entry.company_name}: {entry.count}
              </button>
            </li>)}
          </ul>
        </div>
      )}
      {uncovered.length > 0 && (
        <p className="text-sm leading-6 text-neutral-700" data-testid="inbox-coverage-note">
          {named ? `For ${nameList(uncovered)}, this` : 'This'} page shows messages, uploads, change requests, pay period files, file requests and payroll reviews. It can’t see {named ? 'their' : 'your clients’'} paydays or missing files, so check each client’s Pay periods. Those show here for clients with firm payroll tools on, which an admin turns on under How this client runs.
        </p>
      )}
    </CardContent>
  </Card>;
}
