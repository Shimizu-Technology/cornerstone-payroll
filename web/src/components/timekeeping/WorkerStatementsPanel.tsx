import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Inbox, Send } from 'lucide-react';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';
import { ApiError } from '@/services/api';
import type {
  SendableStatement,
  StatementLinkSummary,
  StatementRequest,
  StatementsApi,
  StatementsHelp,
  StatementWorker,
  WorkerStatements,
} from '@/services/timekeeping-statements';

const GUAM_TIME = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
const DATE = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', month: 'short', day: 'numeric', year: 'numeric' });
const REASON_MAX = 500;

function dateLabel(iso: string | null): string {
  if (!iso) return '';
  const date = new Date(`${iso}T00:00:00Z`);
  return Number.isNaN(date.getTime()) ? iso : DATE.format(date);
}

function askedLabel(iso: string): string {
  const date = new Date(iso);
  return Number.isNaN(date.getTime()) ? 'Asked at the time clock' : `Asked at the time clock ${GUAM_TIME.format(date)}`;
}

function periodLabel(statement: Pick<SendableStatement, 'period_start' | 'period_end'>): string | null {
  if (!statement.period_start || !statement.period_end) return null;
  return `${dateLabel(statement.period_start)} to ${dateLabel(statement.period_end)}`;
}

const LINK_STATE: Record<StatementLinkSummary['state'], { label: string; variant: 'success' | 'warning' | 'danger' | 'info' | 'default' }> = {
  active: { label: 'Active', variant: 'success' },
  pending: { label: 'Sending', variant: 'info' },
  failed: { label: 'Not sent', variant: 'danger' },
  revoked: { label: 'Turned off', variant: 'warning' },
  expired: { label: 'Expired', variant: 'default' },
  used_up: { label: 'Used up', variant: 'default' },
};

function sentLabel(link: StatementLinkSummary): string | null {
  const date = link.sent_at ? new Date(link.sent_at) : null;
  if (!date || Number.isNaN(date.getTime())) return null;
  return `${link.origin === 'self' ? 'Sent by the worker' : 'Sent'} ${GUAM_TIME.format(date)}`;
}

function failureMessage(error: unknown, fallback: string): string {
  if (error instanceof ApiError && error.status === 404) {
    const code = (error.data as { code?: unknown } | undefined)?.code;
    if (code === 'statement_not_found') return "That pay stub isn't available to send anymore. Refresh and choose another.";
    if (code === 'link_not_found') return "That link isn't in this worker's list anymore. Refresh to see the current list.";
    return 'This worker or request is no longer in your list. Refresh to see the current list.';
  }
  if (error instanceof ApiError && error.status === 403 && (error.data as { code?: unknown } | undefined)?.code === 'impersonated') {
    return 'Exit Sign in as to manage pay stub links.';
  }
  return error instanceof Error && error.message ? error.message : fallback;
}

/** Newest first, so the stub the time clock promised is always the first row. */
function newestFirst(statements: SendableStatement[]): SendableStatement[] {
  return [...statements].sort((a, b) => b.pay_date.localeCompare(a.pay_date));
}

/** The inline "turn off this link" form inside the chooser. */
type Revoking = { linkId: string; reason: string; error: string | null };

type Dialogue =
  | {
    step: 'choose';
    worker: StatementWorker;
    requestId: string | null;
    /** Opened from a time clock request: the newest stub stays first and marked, sent or not. */
    askedForLatest: boolean;
    data: WorkerStatements | null;
    error: string | null;
    sent: string | null;
    revoking: Revoking | null;
  }
  | { step: 'dismiss'; request: StatementRequest; reason: string; error: string | null };

/**
 * Pay stub requests and links (#880) for staff and company-scoped time
 * supervisors: kiosk requests waiting for the office, then each worker the
 * viewer may send to. A link always goes to the worker's own email on file;
 * nobody types an address, and nothing here shows pay, the stub or the link.
 */
export function WorkerStatementsPanel({ statementsApi, audience }: {
  statementsApi: StatementsApi;
  audience: 'staff' | 'supervisor';
}): ReactElement | null {
  const [help, setHelp] = useState<StatementsHelp | null>(null);
  const [hidden, setHidden] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const [dialogue, setDialogue] = useState<Dialogue | null>(null);

  // Only the latest load may update the panel.
  const loadSeq = useRef(0);
  const load = useCallback(async () => {
    const seq = ++loadSeq.current;
    try {
      const data = await statementsApi.getHelp();
      if (seq !== loadSeq.current) return;
      setHelp(data);
      setLoadError(null);
    } catch (error) {
      if (seq !== loadSeq.current) return;
      // Switched off here: the page around this says so already.
      if (error instanceof ApiError && error.status === 404) setHidden(true);
      else setLoadError(failureMessage(error, 'Pay stub requests did not load.'));
    }
  }, [statementsApi]);

  useEffect(() => { void load(); }, [load]);
  useEffect(() => () => { loadSeq.current += 1; }, []);

  // One chooser at a time: bumped on every open and close, so a late answer
  // for one worker can never land in another worker's chooser.
  const chooserSeq = useRef(0);
  const closeDialogue = (): void => {
    chooserSeq.current += 1;
    setDialogue(null);
  };

  const openChooser = async (worker: StatementWorker, requestId: string | null): Promise<void> => {
    setActionError(null);
    const seq = ++chooserSeq.current;
    setDialogue({ step: 'choose', worker, requestId, askedForLatest: requestId !== null, data: null, error: null, sent: null, revoking: null });
    try {
      const data = await statementsApi.getWorker(worker.employee_id);
      if (seq !== chooserSeq.current) return;
      setDialogue((current) => (current?.step === 'choose' && current.worker.employee_id === worker.employee_id ? { ...current, data } : current));
    } catch (error) {
      if (seq !== chooserSeq.current) return;
      const message = failureMessage(error, `${worker.full_name}'s pay stubs did not load.`);
      setDialogue((current) => (current?.step === 'choose' ? { ...current, error: message } : current));
    }
  };

  const send = async (statement: SendableStatement): Promise<void> => {
    if (dialogue?.step !== 'choose') return;
    const { worker, requestId } = dialogue;
    const seq = chooserSeq.current;
    setBusy(statement.id);
    try {
      await statementsApi.send(worker.employee_id, { statementId: statement.id, requestId: requestId ?? undefined });
      const data = await statementsApi.getWorker(worker.employee_id).catch(() => null);
      if (seq !== chooserSeq.current) {
        void load();
        return;
      }
      setDialogue((current) => (current?.step === 'choose' ? {
        ...current,
        // A fulfilled request is closed, so later sends from here are ordinary ones.
        requestId: null,
        data: data ?? current.data,
        error: null,
        sent: `Sent the ${dateLabel(statement.pay_date)} pay stub to ${worker.full_name}'s email on file.`,
      } : current));
      void load();
    } catch (error) {
      if (seq !== chooserSeq.current) return;
      const message = failureMessage(error, `Could not send ${worker.full_name}'s pay stub.`);
      setDialogue((current) => (current?.step === 'choose' ? { ...current, error: message, sent: null } : current));
    } finally {
      setBusy(null);
    }
  };

  const setRevoking = (revoking: Revoking | null): void => {
    setDialogue((current) => (current?.step === 'choose' ? { ...current, revoking } : current));
  };

  // Turns off one active link. The row shows "Turned off" from the answer at
  // once; nothing about the stub, the address or the link itself is shown.
  const revoke = async (link: StatementLinkSummary): Promise<void> => {
    if (dialogue?.step !== 'choose' || dialogue.revoking?.linkId !== link.id) return;
    const { worker, revoking } = dialogue;
    const reason = revoking.reason.trim();
    if (!reason) {
      setRevoking({ ...revoking, error: "Say why you're turning off this link." });
      return;
    }
    const seq = chooserSeq.current;
    setBusy(`link-${link.id}`);
    try {
      const result = await statementsApi.revoke(link.id, reason);
      if (seq !== chooserSeq.current) return;
      setDialogue((current) => (current?.step === 'choose' && current.data ? {
        ...current,
        revoking: null,
        error: null,
        sent: `Turned off the ${dateLabel(link.pay_date)} link for ${worker.full_name}. It no longer opens.`,
        data: {
          ...current.data,
          recent_links: current.data.recent_links.map((row) => (row.id === result.link.id ? result.link : row)),
        },
      } : current));
    } catch (error) {
      if (seq !== chooserSeq.current) return;
      const message = failureMessage(error, 'Could not turn off the link.');
      setDialogue((current) => (current?.step === 'choose' && current.revoking ? { ...current, revoking: { ...current.revoking, error: message } } : current));
    } finally {
      setBusy(null);
    }
  };

  const dismiss = async (): Promise<void> => {
    if (dialogue?.step !== 'dismiss') return;
    const reason = dialogue.reason.trim();
    if (!reason) {
      setDialogue({ ...dialogue, error: "Say why you're closing this request." });
      return;
    }
    setBusy(dialogue.request.id);
    try {
      await statementsApi.dismiss(dialogue.request.id, reason);
      closeDialogue();
      void load();
    } catch (error) {
      setDialogue({ ...dialogue, error: failureMessage(error, 'Could not close the request.') });
    } finally {
      setBusy(null);
    }
  };

  if (hidden) return (
    <p className="text-sm text-neutral-500">Pay stub sending is not available for this company right now.</p>
  );

  const limits = help?.limits;
  const intro = audience === 'supervisor'
    ? 'Send a team member a link to their pay stub. It goes only to the email on their record, and you never see the stub or the pay on it.'
    : 'Send a worker a link to their pay stub at the email on their record, or close a request from the time clock.';

  return (
    <section aria-labelledby="worker-statements-title" className="space-y-4 rounded-xl border border-neutral-200 bg-white p-5 shadow-sm">
      <div>
        <h2 id="worker-statements-title" className="text-lg font-semibold text-neutral-900">Pay stubs</h2>
        <p className="mt-1 text-sm text-neutral-600">{intro}</p>
        {limits && (
          <p className="mt-1 text-sm text-neutral-600">
            Each link works {limits.uses_per_link} times for {limits.link_hours} hours. A worker can get {limits.sends_per_worker_per_day} links a day.
          </p>
        )}
      </div>

      {help && help.requests.length > 0 && (
        <Alert tone="warning" role="alert" className="flex gap-3">
          <Inbox aria-hidden="true" className="mt-0.5 size-5 shrink-0" />
          <p className="font-semibold">
            {help.requests.length === 1 ? '1 worker asked for a pay stub at the time clock' : `${help.requests.length} workers asked for a pay stub at the time clock`}
          </p>
        </Alert>
      )}

      {loadError && <Alert tone="error">{loadError}</Alert>}
      {actionError && <Alert tone="error">{actionError}</Alert>}
      {!help && !loadError && <p role="status" className="text-sm text-neutral-600">Loading pay stub requests…</p>}
      {help && !help.review_groups_assigned && (
        <Alert tone="info">No workers are listed yet. Your firm administrator can assign you a team to help.</Alert>
      )}

      {help && help.requests.length > 0 && (
        <div>
          <h3 className="text-sm font-semibold text-neutral-900">Requests from the time clock</h3>
          <ul className="divide-y divide-neutral-100">
            {help.requests.map((request) => {
              const worker = help.workers.find((row) => row.employee_id === request.employee_id);
              return (
                <li key={request.id} className="flex flex-col gap-2 py-3 sm:flex-row sm:items-center sm:justify-between">
                  <div className="min-w-0">
                    <p className="break-words font-medium text-neutral-900">{request.full_name}</p>
                    <p className="text-sm font-medium text-neutral-800">Asked for: latest pay stub</p>
                    <p className="text-sm text-neutral-600">{askedLabel(request.requested_at)}</p>
                  </div>
                  {/* Close sits left and Send right, so Send stays under the finger as rows change. */}
                  <div className="flex w-full shrink-0 justify-end gap-2 sm:w-auto">
                    <Button
                      type="button"
                      variant="ghost"
                      disabled={busy !== null}
                      onClick={() => setDialogue({ step: 'dismiss', request, reason: '', error: null })}
                      aria-label={`Close ${request.full_name}'s request`}
                    >
                      Close
                    </Button>
                    <Button
                      type="button"
                      variant="secondary"
                      disabled={busy !== null || !worker || !worker.email_on_file}
                      onClick={() => { if (worker) void openChooser(worker, request.id); }}
                      aria-label={`Send ${request.full_name} a pay stub`}
                    >
                      <Send aria-hidden="true" className="mr-1.5 size-4" />Send
                    </Button>
                  </div>
                </li>
              );
            })}
          </ul>
        </div>
      )}

      {help && help.review_groups_assigned && help.workers.length === 0 && (
        <p className="text-sm text-neutral-600">No current workers to send pay stubs to.</p>
      )}
      {help && help.workers.length > 0 && (
        <div>
          <h3 className="text-sm font-semibold text-neutral-900">Workers</h3>
          <ul className="divide-y divide-neutral-100">
            {help.workers.map((worker) => (
              <li key={worker.employee_id} className="flex flex-col gap-2 py-3 sm:flex-row sm:items-center sm:justify-between">
                <div className="min-w-0">
                  <p className="break-words font-medium text-neutral-900">{worker.full_name}</p>
                  <p className="flex flex-wrap items-center gap-2 text-sm text-neutral-600">
                    {worker.email_on_file
                      ? <Badge variant="success">Email on file</Badge>
                      : <Badge variant="warning">No email on file</Badge>}
                    {worker.open_request_id && <Badge variant="info">Asked for: latest pay stub</Badge>}
                  </p>
                </div>
                <div className="flex w-full shrink-0 justify-end sm:w-auto">
                  <Button
                    type="button"
                    variant="outline"
                    disabled={busy !== null || !worker.email_on_file}
                    onClick={() => { void openChooser(worker, worker.open_request_id); }}
                    aria-label={`Choose a pay stub for ${worker.full_name}`}
                  >
                    Choose pay stub
                  </Button>
                </div>
              </li>
            ))}
          </ul>
          {help.workers.some((worker) => !worker.email_on_file) && (
            <p className="text-sm text-neutral-600">
              {audience === 'supervisor'
                ? 'A worker without an email on file needs Payroll to add one to their record first.'
                : "Add an email to a worker's record before sending them a pay stub."}
            </p>
          )}
        </div>
      )}

      <Dialog open={dialogue !== null} onOpenChange={(open) => { if (!open && busy === null) closeDialogue(); }}>
        {dialogue?.step === 'choose' && (
          <DialogContent className="w-full max-w-lg">
            <DialogHeader>
              <DialogTitle>Send {dialogue.worker.full_name} a pay stub</DialogTitle>
              <DialogDescription>
                The link goes to the email on their record. You won&apos;t see the stub or the email address.
              </DialogDescription>
            </DialogHeader>
            {/* One reserved line for the outcome, so the list below never moves when a send finishes (UI-07). */}
            <p role="status" aria-live="polite" className={`min-h-5 text-sm ${dialogue.error ? 'text-danger-700' : 'text-success-700'}`}>
              {dialogue.error ?? dialogue.sent ?? ''}
            </p>
            {!dialogue.data && !dialogue.error && <p className="text-sm text-neutral-600">Loading pay stubs…</p>}
            {dialogue.data && dialogue.data.statements.length === 0 && (
              <p className="text-sm text-neutral-600">No pay stubs are ready to send yet.</p>
            )}
            {dialogue.data && dialogue.data.statements.length > 0 && (
              <>
                <p className="text-sm text-neutral-600">
                  {dialogue.data.sends_left_today === 1 ? '1 more link today.' : `${dialogue.data.sends_left_today} more links today.`}
                </p>
                <ul className="max-h-80 divide-y divide-neutral-100 overflow-y-auto" aria-label="Pay stubs">
                  {newestFirst(dialogue.data.statements).map((statement, index) => {
                    const asked = dialogue.askedForLatest && index === 0;
                    return (
                    <li
                      key={statement.id}
                      className={`flex items-center justify-between gap-3 py-2 ${asked ? 'rounded-lg border border-primary-300 bg-primary-50 px-3' : dialogue.askedForLatest ? 'px-3' : ''}`}
                    >
                      <div className="min-w-0">
                        {asked && <Badge variant="info">Asked for: latest pay stub</Badge>}
                        <p className="font-medium text-neutral-900">Paid {dateLabel(statement.pay_date)}</p>
                        <p className="text-sm text-neutral-600">
                          {[periodLabel(statement), statement.sent_today > 0 ? `Sent ${statement.sent_today} today` : null].filter(Boolean).join(' · ')}
                        </p>
                      </div>
                      <Button
                        type="button"
                        variant={asked ? 'primary' : 'secondary'}
                        className="shrink-0"
                        loading={busy === statement.id}
                        disabled={busy !== null || !statement.can_send || dialogue.data?.sends_left_today === 0}
                        onClick={() => { void send(statement); }}
                        aria-label={`Send the ${dateLabel(statement.pay_date)} pay stub`}
                      >
                        Send
                      </Button>
                    </li>
                    );
                  })}
                </ul>
              </>
            )}
            {dialogue.data && dialogue.data.recent_links.length > 0 && (
              <div>
                <h3 className="text-sm font-semibold text-neutral-900">Recent links</h3>
                <ul className="divide-y divide-neutral-100" aria-label="Recent links">
                  {dialogue.data.recent_links.map((link) => {
                    const state = LINK_STATE[link.state] ?? LINK_STATE.expired;
                    const confirming = dialogue.revoking?.linkId === link.id ? dialogue.revoking : null;
                    return (
                      <li key={link.id} className="py-2">
                        <div className="flex flex-wrap items-center justify-between gap-2">
                          <div className="min-w-0">
                            <p className="flex flex-wrap items-center gap-2 font-medium text-neutral-900">
                              Paid {dateLabel(link.pay_date)}
                              <Badge variant={state.variant}>{state.label}</Badge>
                            </p>
                            {sentLabel(link) && <p className="text-sm text-neutral-600">{sentLabel(link)}</p>}
                          </div>
                          {link.state === 'active' && !confirming && (
                            <Button
                              type="button"
                              variant="ghost"
                              className="shrink-0"
                              disabled={busy !== null}
                              onClick={() => setRevoking({ linkId: link.id, reason: '', error: null })}
                              aria-label={`Turn off this link for ${dateLabel(link.pay_date)}`}
                            >
                              Turn off this link
                            </Button>
                          )}
                        </div>
                        {confirming && (
                          <div className="mt-2 space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                            <p className="text-sm text-neutral-700">Turn off this link? It will stop working right away. You can send the worker a new one.</p>
                            <label className="block text-sm font-medium text-neutral-800" htmlFor={`statement-revoke-reason-${link.id}`}>
                              Why turn it off?
                            </label>
                            <Textarea
                              id={`statement-revoke-reason-${link.id}`}
                              value={confirming.reason}
                              maxLength={REASON_MAX}
                              rows={2}
                              onChange={(event) => setRevoking({ ...confirming, reason: event.target.value, error: null })}
                              placeholder="For example: sent to the wrong person"
                            />
                            <p role="status" aria-live="polite" className="min-h-5 text-sm text-danger-700">{confirming.error ?? ''}</p>
                            <div className="flex flex-wrap justify-end gap-2">
                              <Button type="button" variant="ghost" disabled={busy !== null} onClick={() => setRevoking(null)}>Keep link</Button>
                              <Button
                                type="button"
                                variant="danger"
                                loading={busy === `link-${link.id}`}
                                disabled={busy !== null && busy !== `link-${link.id}`}
                                onClick={() => { void revoke(link); }}
                              >
                                Turn off this link
                              </Button>
                            </div>
                          </div>
                        )}
                      </li>
                    );
                  })}
                </ul>
              </div>
            )}
            <DialogFooter>
              <Button type="button" variant="ghost" disabled={busy !== null} onClick={closeDialogue}>Done</Button>
            </DialogFooter>
          </DialogContent>
        )}
        {dialogue?.step === 'dismiss' && (
          <DialogContent className="w-full max-w-md">
            <DialogHeader>
              <DialogTitle>Close {dialogue.request.full_name}&apos;s request?</DialogTitle>
              <DialogDescription>Nothing is sent. Your reason is kept with the request.</DialogDescription>
            </DialogHeader>
            <label className="block text-sm font-medium text-neutral-800" htmlFor="statement-dismiss-reason">Reason</label>
            <Textarea
              id="statement-dismiss-reason"
              value={dialogue.reason}
              maxLength={REASON_MAX}
              rows={3}
              onChange={(event) => setDialogue({ ...dialogue, reason: event.target.value, error: null })}
              placeholder="For example: gave them a printed copy"
            />
            <p role="status" aria-live="polite" className="min-h-5 text-sm text-danger-700">{dialogue.error ?? ''}</p>
            <DialogFooter>
              <Button type="button" variant="ghost" disabled={busy !== null} onClick={closeDialogue}>Cancel</Button>
              <Button type="button" loading={busy === dialogue.request.id} onClick={() => { void dismiss(); }}>Close request</Button>
            </DialogFooter>
          </DialogContent>
        )}
      </Dialog>
    </section>
  );
}

/** A one-line alert for the other pages: pay stub requests are waiting. */
export function StatementRequestsBanner({ statementsApi, to }: { statementsApi: StatementsApi; to: string }): ReactElement | null {
  const [count, setCount] = useState(0);
  useEffect(() => {
    let cancelled = false;
    statementsApi.getHelp().then(
      (help) => { if (!cancelled) setCount(help.requests.length); },
      () => { /* The pay stubs page reports its own load problems. */ },
    );
    return () => { cancelled = true; };
  }, [statementsApi]);
  if (count === 0) return null;
  return (
    <Alert tone="warning" className="mb-4 flex flex-wrap items-center justify-between gap-2">
      <span>{count === 1 ? '1 worker asked for a pay stub at the time clock.' : `${count} workers asked for a pay stub at the time clock.`}</span>
      <Link to={to} className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-4">Send pay stubs</Link>
    </Alert>
  );
}
