import { useCallback, useEffect, useRef, useState, type ReactElement, type ReactNode } from 'react';
import { useNavigate } from 'react-router';
import { AlertTriangle, CalendarClock, CheckCircle2, Download, ExternalLink, FileText, Link2, Lock, Upload } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { useFeedback } from '@/components/ui/action-feedback';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { formatDate } from '@/lib/display-date';
import { saveBlob } from '@/lib/save-blob';
import { cn, formatGuamDateTime } from '@/lib/utils';
import {
  fulfillmentStepsApi,
  type FulfillmentCustomItem,
  type FulfillmentLiveSignals,
  type FulfillmentProofDocument,
  type FulfillmentStep,
  type FulfillmentStepChanges,
  type FulfillmentStepEvent,
  type FulfillmentStepStatus,
  type FulfillmentView,
  type LinkableProofDocument,
} from '@/services/fulfillmentSteps';

const STATUS_LABELS: Record<FulfillmentStepStatus, string> = {
  not_started: 'Not started',
  in_progress: 'In progress',
  blocked: 'Blocked',
  done: 'Done',
  not_applicable: 'Not applicable',
  cancelled: 'Cancelled',
};

const STATUS_VARIANTS: Record<FulfillmentStepStatus, 'default' | 'info' | 'warning' | 'success' | 'outline'> = {
  not_started: 'default',
  in_progress: 'info',
  blocked: 'warning',
  done: 'success',
  not_applicable: 'outline',
  cancelled: 'outline',
};

const TOUCH = 'min-h-11 sm:min-h-11';
const OFF_NOTE = 'Run deadlines & cycle reminders is off for this client. Steps, history and proof stay readable; changes are turned off.';

type Feedback = { tone: 'success' | 'error'; message: string } | null;

/** A proof file whose safety check failed never counts as proof. */
function proofFailed(document: FulfillmentProofDocument | null): boolean {
  return document?.scan_status === 'infected' || document?.scan_status === 'error';
}

function scanLabel(document: FulfillmentProofDocument): string {
  return proofFailed(document) ? 'Failed safety check — replace proof' : 'Safety check in progress';
}

function personName(person: { id: number; name: string | null } | null): string {
  if (!person) return 'Unassigned';
  return person.name ?? 'Former staff member';
}

function eventLabel(event: FulfillmentStepEvent): string {
  switch (event.event_type) {
    case 'generated': return 'Step created';
    case 'assigned': return event.note === 'Unassigned' ? 'Unassigned' : 'Assignee changed';
    case 'completed': return 'Marked done';
    case 'reopened': return `Reopened to ${STATUS_LABELS[event.to_status ?? 'not_started'].toLowerCase()}`;
    case 'proof_attached': return 'Proof attached';
    case 'proof_replaced': return 'Proof replaced';
    case 'cancelled': return 'Cancelled';
    default:
      if (event.from_status && event.to_status && event.from_status !== event.to_status) {
        return `${STATUS_LABELS[event.from_status]} to ${STATUS_LABELS[event.to_status].toLowerCase()}`;
      }
      return 'Updated';
  }
}

interface FulfillmentChecklistProps {
  companyId: number;
  payPeriodId: number;
  /** Called after any change so a parent (the Run Board) can refresh. */
  onChanged?: () => void;
  /** Opens a deep link; defaults to in-app navigation. */
  onOpenLink?: (path: string) => void;
  onLoaded?: (view: FulfillmentView) => void;
  /** Called when an initial load fails with a real (non-403/404) error. */
  onLoadError?: (failed: boolean) => void;
  /** Quietly hide instead of showing a load error on 403/404 before first load (embedded panel). */
  hideOnUnavailable?: boolean;
}

function httpStatus(error: unknown): number | null {
  if (!error || typeof error !== 'object' || !('status' in error)) return null;
  const status = (error as { status?: unknown }).status;
  return typeof status === 'number' ? status : null;
}

function isFulfillmentView(value: unknown): value is FulfillmentView {
  if (!value || typeof value !== 'object') return false;
  const data = value as Partial<FulfillmentView>;
  return Array.isArray(data.steps) && Array.isArray(data.custom_items) && Boolean(data.progress && typeof data.progress === 'object');
}

export function FulfillmentChecklist({ companyId, payPeriodId, onChanged, onOpenLink, onLoaded, onLoadError, hideOnUnavailable = false }: FulfillmentChecklistProps): ReactElement | null {
  const [view, setView] = useState<FulfillmentView | null>(null);
  const [unavailable, setUnavailable] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  // Step results are toasts, like every other save, so nothing here moves (UI-07).
  const { notify, dismiss } = useFeedback();
  // A new attempt withdraws the last error; the new result replaces it.
  const lastError = useRef<string | null>(null);
  const setFeedback = useCallback((feedback: Feedback): void => {
    if (!feedback) {
      if (lastError.current) dismiss({ tone: 'error', message: lastError.current });
      lastError.current = null;
      return;
    }
    lastError.current = feedback.tone === 'error' ? feedback.message : null;
    notify(feedback);
  }, [dismiss, notify]);
  const request = useRef(0);
  const hasView = useRef(false);
  const navigate = useNavigate();
  const loaded = useRef(onLoaded);
  loaded.current = onLoaded;
  const loadErrored = useRef(onLoadError);
  loadErrored.current = onLoadError;

  const load = useCallback(async (): Promise<boolean> => {
    const current = ++request.current;
    setLoadError(null);
    setUnavailable(false);
    try {
      const next = await fulfillmentStepsApi.get(companyId, payPeriodId);
      if (request.current !== current) return false;
      if (!isFulfillmentView(next)) {
        hasView.current = false;
        setView(null);
        setUnavailable(true);
        loadErrored.current?.(false);
        return false;
      }
      hasView.current = true;
      setView(next);
      loadErrored.current?.(false);
      loaded.current?.(next);
      return true;
    } catch (error) {
      if (request.current !== current) return false;
      const status = httpStatus(error);
      if (hideOnUnavailable && !hasView.current && (status === 403 || status === 404)) {
        setUnavailable(true);
        loadErrored.current?.(false);
        return false;
      }
      setLoadError(error instanceof Error ? error.message : 'Could not load fulfillment steps.');
      if (!hasView.current) loadErrored.current?.(true);
      return false;
    }
  }, [companyId, hideOnUnavailable, payPeriodId]);

  useEffect(() => {
    hasView.current = false;
    setView(null);
    setUnavailable(false);
    loadErrored.current?.(false);
    void load();
    return () => { request.current += 1; };
  }, [load]);

  const run = async (key: string, action: () => Promise<FulfillmentView | unknown>, success: string): Promise<boolean> => {
    setBusy(key);
    setFeedback(null);
    // Invalidate any in-flight GET so an older snapshot cannot overwrite this mutation's result.
    const mutationRequest = ++request.current;
    try {
      const result = await action();
      if (isFulfillmentView(result)) {
        if (request.current === mutationRequest) {
          hasView.current = true;
          setLoadError(null);
          setView(result);
          loadErrored.current?.(false);
          loaded.current?.(result);
        }
        setFeedback({ tone: 'success', message: success });
      } else {
        const refreshed = await load();
        setFeedback(refreshed
          ? { tone: 'success', message: success }
          : { tone: 'error', message: `${success} Could not refresh the checklist — reload to see the latest status.` });
      }
      onChanged?.();
      return true;
    } catch (error) {
      const message = error instanceof Error ? error.message : 'That change could not be saved.';
      setFeedback({ tone: 'error', message });
      if (httpStatus(error) === 409) await load();
      return false;
    } finally {
      setBusy(null);
    }
  };

  const updateStep = (step: FulfillmentStep, changes: FulfillmentStepChanges, success: string) =>
    run(`step:${step.id}`, () => fulfillmentStepsApi.update(companyId, payPeriodId, step, changes), success);

  const openLink = (path: string): void => {
    if (onOpenLink) onOpenLink(path);
    else navigate(path);
  };

  if (loadError && !view) {
    return <div role="alert" className="rounded-lg border border-danger-200 bg-white p-4">
      <p className="text-sm text-danger-800">{loadError}</p>
      <Button variant="outline" className={cn('mt-2', TOUCH)} onClick={() => void load()}>Retry</Button>
    </div>;
  }
  if (unavailable && !view) return null;
  if (!view) return <p className="min-h-11 text-sm text-neutral-600" role="status">Loading fulfillment steps…</p>;

  return (
    <div className="min-w-0 space-y-5" data-testid="fulfillment-checklist">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="flex min-w-0 flex-wrap items-center gap-2">
          <Badge variant={view.progress.complete ? 'success' : 'info'}>
            <span data-testid="fulfillment-progress">{view.progress.label}</span>&nbsp;complete
          </Badge>
          {!view.editable && (
            <Badge variant="outline">
              <Lock className="mr-1 h-3 w-3" aria-hidden="true" />
              <span data-testid="fulfillment-read-only">{view.custom_items.some(item => item.editable) ? 'Steps read-only' : 'Read-only'}</span>
            </Badge>
          )}
        </div>
        <Button variant="outline" className={TOUCH} disabled={busy !== null} onClick={() => void load()}>Refresh</Button>
      </div>
      {!view.firm_ops_enabled && <p className="text-sm text-neutral-700">{OFF_NOTE}</p>}
      {loadError && (
        <div role="alert" className="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-danger-200 bg-danger-50/40 px-3 py-2 text-sm text-danger-800">
          <span>{loadError}</span>
          <Button variant="outline" size="sm" className={TOUCH} disabled={busy !== null} onClick={() => void load()}>Retry</Button>
        </div>
      )}


      {view.steps.length === 0 ? (
        <div className="rounded-xl border border-neutral-200 bg-white p-4">
          <p className="text-sm text-neutral-700">
            {view.can_initialize
              ? 'This pay run was committed before fulfillment steps were turned on. Start them to track check prep, drop-off and delivery.'
              : 'This pay run has no fulfillment steps.'}
          </p>
          {view.can_initialize && (
            <Button className={cn('mt-3', TOUCH)} disabled={busy !== null}
              onClick={() => void run('initialize', () => fulfillmentStepsApi.initialize(companyId, payPeriodId), 'Fulfillment steps started.')}>
              Initialize fulfillment steps
            </Button>
          )}
        </div>
      ) : (
        <ol className="space-y-3" aria-label="Fulfillment steps">
          {view.steps.map(step => (
            <li key={step.id}>
              <StepCard step={step} view={view} companyId={companyId} payPeriodId={payPeriodId} busy={busy}
                onUpdate={updateStep} onRun={run} onFeedback={setFeedback} />
            </li>
          ))}
        </ol>
      )}

      {view.custom_items.length > 0 && (
        <section aria-labelledby={`custom-items-${payPeriodId}`} className="space-y-2">
          <h3 id={`custom-items-${payPeriodId}`} className="text-sm font-semibold text-neutral-950">Close-out checklist</h3>
          <ul className="space-y-2">
            {view.custom_items.map(item => (
              <li key={item.id}>
                <CustomItemRow item={item} busy={busy}
                  onSave={(changes, success) => run(`item:${item.id}`, () => fulfillmentStepsApi.updateCustomItem(companyId, payPeriodId, item.id, changes), success)} />
              </li>
            ))}
          </ul>
        </section>
      )}

      <LiveSignalsPanel signals={view.live_signals} onOpenLink={openLink} />
    </div>
  );
}

interface StepCardProps {
  step: FulfillmentStep;
  view: FulfillmentView;
  companyId: number;
  payPeriodId: number;
  busy: string | null;
  onUpdate: (step: FulfillmentStep, changes: FulfillmentStepChanges, success: string) => Promise<boolean>;
  onRun: (key: string, action: () => Promise<FulfillmentView | unknown>, success: string) => Promise<boolean>;
  onFeedback: (feedback: Feedback) => void;
}

function StepCard({ step, view, companyId, payPeriodId, busy, onUpdate, onRun, onFeedback }: StepCardProps): ReactElement {
  const [blocking, setBlocking] = useState(false);
  const [blocker, setBlocker] = useState(step.blocker_reason ?? '');
  const [receipt, setReceipt] = useState(step.proof_note ?? '');
  const [linking, setLinking] = useState(false);
  const [linkable, setLinkable] = useState<LinkableProofDocument[] | null>(null);
  const [linkChoice, setLinkChoice] = useState('');
  const [linkSearch, setLinkSearch] = useState('');
  const [linkError, setLinkError] = useState<string | null>(null);
  const linkRequest = useRef(0);
  const fileInput = useRef<HTMLInputElement>(null);
  const disabled = busy !== null;
  const waiting = step.prerequisite && !step.prerequisite.satisfied;
  const failedProof = proofFailed(step.proof_document);
  const needsProof = step.proof_required && (!step.proof_document || failedProof) && !receipt.trim();

  // A new saved value replaces the draft. This is done while rendering rather than in an effect: a
  // mount effect runs after the card shows and would wipe anything typed before it ran.
  const [savedBlocker, setSavedBlocker] = useState(step.blocker_reason);
  if (step.blocker_reason !== savedBlocker) {
    setSavedBlocker(step.blocker_reason);
    setBlocker(step.blocker_reason ?? '');
  }
  const [savedReceipt, setSavedReceipt] = useState(step.proof_note);
  if (step.proof_note !== savedReceipt) {
    setSavedReceipt(step.proof_note);
    setReceipt(step.proof_note ?? '');
  }

  const loadLinkable = async (search?: string): Promise<void> => {
    const current = ++linkRequest.current;
    setLinkable(null);
    setLinkError(null);
    try {
      const trimmed = search?.trim();
      const response = await fulfillmentStepsApi.linkableDocuments(companyId, payPeriodId, trimmed || undefined);
      if (linkRequest.current !== current) return;
      setLinkable(response.data);
    } catch (error) {
      if (linkRequest.current !== current) return;
      setLinkable([]);
      setLinkError(error instanceof Error ? error.message : 'Could not load staff files.');
    }
  };

  const toggleLinking = async (): Promise<void> => {
    if (linking) {
      linkRequest.current += 1;
      setLinking(false);
      setLinkChoice('');
      setLinkSearch('');
      return;
    }
    setLinking(true);
    setLinkChoice('');
    setLinkSearch('');
    await loadLinkable();
  };

  const download = async (document: FulfillmentProofDocument): Promise<void> => {
    try {
      const file = await fulfillmentStepsApi.downloadProof(companyId, document);
      saveBlob(file.blob, file.filename || document.file_name);
    } catch (error) {
      onFeedback({ tone: 'error', message: error instanceof Error ? error.message : 'Could not download the proof file.' });
    }
  };

  const markDone = (): void => {
    const changes: FulfillmentStepChanges = { status: 'done' };
    if ((step.proof_note ?? '') !== receipt.trim()) changes.proof_note = receipt.trim() || null;
    void onUpdate(step, changes, `${step.label} marked done.`);
  };

  return (
    <article className={cn('rounded-xl border bg-white p-4', step.overdue ? 'border-danger-300' : 'border-neutral-200')}
      aria-label={step.label} data-testid={`fulfillment-step-${step.step_key}`}>
      <div className="flex flex-wrap items-start justify-between gap-2">
        <h4 className="min-w-0 font-semibold text-neutral-950 [overflow-wrap:anywhere]">{step.position}. {step.label}</h4>
        <Badge variant={STATUS_VARIANTS[step.status]}>{STATUS_LABELS[step.status]}</Badge>
      </div>
      <dl className="mt-2 grid grid-cols-1 gap-x-4 gap-y-1 text-sm sm:grid-cols-2">
        <div className="flex gap-1"><dt className="text-neutral-600">Due</dt><dd className="font-medium tabular-nums text-neutral-900">{step.due_on ? formatDate(step.due_on) : '—'}</dd></div>
        <div className="flex min-w-0 gap-1"><dt className="text-neutral-600">Owner</dt><dd className="min-w-0 font-medium text-neutral-900 [overflow-wrap:anywhere]">{personName(step.assigned_to)}</dd></div>
      </dl>
      <div className="mt-2 flex flex-wrap gap-1.5">
        {step.overdue && <Badge variant="danger">Overdue</Badge>}
        {step.proof_required && <Badge variant="outline">Proof required</Badge>}
        {step.calendar_warning && (
          <Badge variant="warning" wrap><CalendarClock className="mr-1 h-3 w-3 shrink-0" aria-hidden="true" />{step.calendar_warning}</Badge>
        )}
      </div>
      {waiting && step.editable && (
        <p className="mt-2 text-sm text-warning-800">Waits for “{step.prerequisite!.label}” to be done.</p>
      )}
      {step.status === 'blocked' && step.blocker_reason && (
        <p className="mt-2 text-sm text-warning-900 [overflow-wrap:anywhere]"><AlertTriangle className="mr-1 inline h-4 w-4" aria-hidden="true" />{step.blocker_reason}</p>
      )}
      {step.completed_at && (
        <p className="mt-2 text-xs text-neutral-600">Done {formatGuamDateTime(step.completed_at)} by {personName(step.completed_by)}</p>
      )}

      {(step.proof_document || step.proof_note) && (
        <div className="mt-3 space-y-1 rounded-lg bg-neutral-50 p-3 text-sm">
          {step.proof_document && (
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="flex min-w-0 items-center gap-1.5 text-neutral-900 [overflow-wrap:anywhere]"><FileText className="h-4 w-4 shrink-0" aria-hidden="true" />{step.proof_document.title}</span>
              {step.proof_document.available
                ? <Button variant="outline" size="sm" className={TOUCH} onClick={() => void download(step.proof_document!)} aria-label={`Download proof for ${step.label}`}><Download className="mr-1 h-4 w-4" aria-hidden="true" />Download</Button>
                : <span className={cn('text-xs', failedProof ? 'font-medium text-danger-700' : 'text-neutral-600')} data-testid={`proof-scan-${step.step_key}`}>{scanLabel(step.proof_document)}</span>}
            </div>
          )}
          {step.proof_note && <p className="text-neutral-800 [overflow-wrap:anywhere]">Receipt reference: {step.proof_note}</p>}
        </div>
      )}

      {step.editable && (
        <div className="mt-3 space-y-3">
          <div className="flex flex-wrap gap-2">
            {(step.status === 'not_started' || step.status === 'blocked') && (
              <Button variant="outline" className={TOUCH} disabled={disabled || Boolean(waiting)}
                onClick={() => void onUpdate(step, { status: 'in_progress' }, `${step.label} started.`)}>Start</Button>
            )}
            {step.status !== 'done' && (
              <Button className={TOUCH} disabled={disabled || Boolean(waiting) || needsProof} onClick={markDone}>
                <CheckCircle2 className="mr-1 h-4 w-4" aria-hidden="true" />Mark done
              </Button>
            )}
            {step.status !== 'done' && step.status !== 'blocked' && (
              <Button variant="outline" className={TOUCH} disabled={disabled} onClick={() => setBlocking(value => !value)} aria-expanded={blocking}>Block</Button>
            )}
            {step.status === 'done' && (
              <Button variant="outline" className={TOUCH} disabled={disabled || Boolean(step.reopen_blocked_by)}
                onClick={() => void onUpdate(step, { status: 'in_progress' }, `${step.label} reopened.`)}>Reopen</Button>
            )}
          </div>
          {step.status === 'done' && step.reopen_blocked_by && (
            <p className="text-xs text-neutral-600">Reopen “{step.reopen_blocked_by}” first.</p>
          )}
          {needsProof && step.status !== 'done' && (
            <p className="text-xs text-neutral-600">
              {failedProof
                ? 'The attached file failed its safety check. Attach a replacement or enter a receipt reference to mark this step done.'
                : 'Attach proof or enter a receipt reference to mark this step done.'}
            </p>
          )}
          {(blocking || step.status === 'blocked') && (
            <div className="space-y-2">
              <label className="block text-sm font-medium text-neutral-800" htmlFor={`blocker-${step.id}`}>Why is this step blocked?</label>
              <Textarea id={`blocker-${step.id}`} value={blocker} maxLength={2000} rows={2} onChange={event => setBlocker(event.target.value)} />
              <Button variant="outline" className={TOUCH} disabled={disabled || !blocker.trim() || blocker.trim() === (step.blocker_reason ?? '')}
                onClick={() => void onUpdate(step, { status: 'blocked', blocker_reason: blocker.trim() }, `${step.label} blocker saved.`).then(ok => { if (ok) setBlocking(false); })}>
                Save blocker
              </Button>
            </div>
          )}
          <div className="grid gap-3 sm:grid-cols-2">
            <label className="text-sm font-medium text-neutral-800">
              Owner
              <Select className={TOUCH} value={step.assigned_to ? String(step.assigned_to.id) : ''} disabled={disabled}
                onChange={event => void onUpdate(step, { assigned_to_id: event.target.value ? Number(event.target.value) : null }, `${step.label} owner updated.`)}>
                <option value="">Unassigned</option>
                {step.assigned_to && !view.eligible_assignees.some(person => person.id === step.assigned_to!.id) && (
                  <option value={step.assigned_to.id}>{personName(step.assigned_to)}</option>
                )}
                {view.eligible_assignees.map(person => <option key={person.id} value={person.id}>{person.name}</option>)}
              </Select>
            </label>
            <div className="text-sm font-medium text-neutral-800">
              <label htmlFor={`receipt-${step.id}`}>Receipt reference</label>
              <div className="mt-1.5 flex gap-2">
                <input id={`receipt-${step.id}`} className={cn('w-full min-w-0 rounded-xl border border-neutral-300 px-3 text-base sm:text-sm', TOUCH)}
                  value={receipt} maxLength={2000} onChange={event => setReceipt(event.target.value)} />
                <Button variant="outline" className={cn('shrink-0', TOUCH)} disabled={disabled || receipt.trim() === (step.proof_note ?? '')}
                  onClick={() => void onUpdate(step, { proof_note: receipt.trim() || null }, 'Receipt reference saved.')}>Save</Button>
              </div>
            </div>
          </div>
          <div className="flex flex-wrap gap-2">
            <input ref={fileInput} type="file" className="sr-only" tabIndex={-1} aria-label={`Proof file for ${step.label}`}
              data-testid={`proof-file-${step.step_key}`}
              onChange={event => {
                const file = event.target.files?.[0];
                event.target.value = '';
                if (file) void onRun(`step:${step.id}`, () => fulfillmentStepsApi.uploadProof(companyId, payPeriodId, step, file), 'Proof uploaded. It stays staff-only.');
              }} />
            <Button variant="outline" className={TOUCH} disabled={disabled} onClick={() => fileInput.current?.click()}>
              <Upload className="mr-1 h-4 w-4" aria-hidden="true" />{step.proof_document ? 'Replace proof' : 'Upload proof'}
            </Button>
            <Button variant="outline" className={TOUCH} disabled={disabled} onClick={() => void toggleLinking()} aria-expanded={linking}>
              <Link2 className="mr-1 h-4 w-4" aria-hidden="true" />Link staff file
            </Button>
          </div>
          {linking && (
            <div className="space-y-2">
              <div className="flex flex-col gap-2 sm:flex-row sm:items-end">
                <label className="min-w-0 flex-1 text-sm font-medium text-neutral-800">
                  Search staff-only files
                  <input className={cn('mt-1.5 w-full rounded-xl border border-neutral-300 px-3 text-base sm:text-sm', TOUCH)}
                    value={linkSearch} placeholder="Filter by title or filename" maxLength={120}
                    onChange={event => setLinkSearch(event.target.value)}
                    onKeyDown={event => { if (event.key === 'Enter') { event.preventDefault(); setLinkChoice(''); void loadLinkable(linkSearch); } }} />
                </label>
                <Button variant="outline" className={TOUCH} disabled={disabled}
                  onClick={() => { setLinkChoice(''); void loadLinkable(linkSearch); }}>
                  Search files
                </Button>
              </div>
              <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap sm:items-end">
                <label className="min-w-0 flex-1 text-sm font-medium text-neutral-800">
                  Staff-only file
                  <Select className={TOUCH} value={linkChoice} onChange={event => setLinkChoice(event.target.value)} disabled={!linkable?.length}>
                    <option value="">{linkError ? 'Files could not be loaded' : linkable ? (linkable.length ? 'Choose a file' : (linkSearch.trim() ? 'No matching staff-only files' : 'No staff-only files yet')) : 'Loading files…'}</option>
                    {(linkable ?? []).map(document => <option key={document.id} value={document.id}>{document.title}</option>)}
                  </Select>
                </label>
                <Button className={TOUCH} disabled={disabled || !linkChoice}
                  onClick={() => void onRun(`step:${step.id}`, () => fulfillmentStepsApi.linkProof(companyId, payPeriodId, step, Number(linkChoice)), 'Proof linked.').then(ok => { if (ok) { setLinking(false); setLinkChoice(''); setLinkSearch(''); } })}>
                  Link file
                </Button>
                {linkError && <p role="alert" className="text-sm text-danger-800 sm:basis-full">{linkError}</p>}
              </div>
            </div>
          )}
        </div>
      )}

      {step.events.length > 0 && (
        <details className="mt-3 text-sm">
          <summary className={cn('flex cursor-pointer items-center font-medium text-primary-700', TOUCH)}>History ({step.events.length})</summary>
          <ol className="mt-1 space-y-1.5 border-l border-neutral-200 pl-3">
            {step.events.map(event => (
              <li key={event.id} className="text-neutral-800 [overflow-wrap:anywhere]">
                <span className="font-medium">{eventLabel(event)}</span>
                <span className="text-neutral-600"> · {formatGuamDateTime(event.occurred_at)} · {event.actor ? personName(event.actor) : 'System'}</span>
                {event.note && event.event_type !== 'assigned' && <span className="block text-neutral-700">{event.note}</span>}
                {event.document && (
                  <span className="flex flex-wrap items-center gap-2 text-xs text-neutral-600">
                    <span className="[overflow-wrap:anywhere]">File: {event.document.file_name}</span>
                    {event.document.available
                      ? <Button variant="ghost" size="sm" className={TOUCH} onClick={() => void download(event.document!)}
                        aria-label={`Download ${event.document.file_name} from history`}><Download className="mr-1 h-4 w-4" aria-hidden="true" />Download</Button>
                      : <span className={proofFailed(event.document) ? 'font-medium text-danger-700' : undefined}>{scanLabel(event.document)}</span>}
                  </span>
                )}
              </li>
            ))}
          </ol>
        </details>
      )}
    </article>
  );
}

function CustomItemRow({ item, busy, onSave }: { item: FulfillmentCustomItem; busy: string | null; onSave: (changes: { status: 'pending' | 'completed'; proof_notes?: string | null }, success: string) => Promise<boolean> }): ReactElement {
  const [notes, setNotes] = useState(item.proof_notes ?? '');
  // As in the step card: a new saved value replaces the draft, never a mount effect.
  const [savedNotes, setSavedNotes] = useState(item.proof_notes);
  if (item.proof_notes !== savedNotes) {
    setSavedNotes(item.proof_notes);
    setNotes(item.proof_notes ?? '');
  }
  const pending = item.status === 'pending';
  const completeLabel = item.signal_status === 'met' ? 'Confirm complete' : item.signal_status === 'not_met' ? 'Mark complete anyway' : 'Mark complete';
  const needsNotes = item.proof_required && !notes.trim();

  return (
    <div className="rounded-xl border border-neutral-200 bg-white p-3" data-testid={`custom-item-${item.item_key}`}>
      <div className="flex flex-wrap items-start justify-between gap-2">
        <span className="min-w-0 font-medium text-neutral-950 [overflow-wrap:anywhere]">{item.label}</span>
        <Badge variant={item.status === 'completed' ? 'success' : item.status === 'cancelled' ? 'outline' : 'default'}>
          {item.status === 'completed' ? 'Completed' : item.status === 'cancelled' ? 'Cancelled' : 'Pending'}
        </Badge>
      </div>
      {item.signal_hint && (
        <p className={cn('mt-1 text-sm', item.signal_status === 'met' ? 'text-success-800' : 'text-neutral-700')} data-testid={`signal-hint-${item.item_key}`}>
          {item.signal_hint} {pending && (item.signal_status === 'met' ? 'Confirm it yourself to complete this item.' : 'You can still complete it once you have confirmed it another way.')}
        </p>
      )}
      {item.due_on && <p className="mt-1 text-xs text-neutral-600">Due {formatDate(item.due_on)}</p>}
      {item.proof_notes && (!item.editable || !pending) && (
        <p className="mt-1 text-xs text-neutral-700 [overflow-wrap:anywhere]">Proof: {item.proof_notes}</p>
      )}
      {item.editable && (
        <div className="mt-2 space-y-2">
          {pending && item.proof_required && (
            <label className="block text-sm font-medium text-neutral-800">
              Proof notes
              <input className={cn('mt-1.5 w-full rounded-xl border border-neutral-300 px-3 text-base sm:text-sm', TOUCH)} value={notes}
                maxLength={2000} onChange={event => setNotes(event.target.value)} />
            </label>
          )}
          <div className="flex flex-wrap gap-2">
            {pending ? (
              <Button variant="outline" className={TOUCH} disabled={busy !== null || needsNotes}
                onClick={() => void onSave({ status: 'completed', ...(item.proof_required ? { proof_notes: notes.trim() } : {}) }, `${item.label} completed.`)}>
                {completeLabel}
              </Button>
            ) : item.status === 'completed' && (
              <Button variant="outline" className={TOUCH} disabled={busy !== null}
                onClick={() => void onSave({ status: 'pending' }, `${item.label} reopened.`)}>Reopen</Button>
            )}
          </div>
        </div>
      )}
    </div>
  );
}

function SignalRow({ label, children, link, onOpenLink }: { label: string; children: ReactNode; link?: string; onOpenLink: (path: string) => void }): ReactElement {
  return (
    <div className="flex flex-wrap items-center justify-between gap-2 py-2">
      <div className="min-w-0">
        <p className="text-sm font-medium text-neutral-900">{label}</p>
        <div className="text-sm text-neutral-700 [overflow-wrap:anywhere]">{children}</div>
      </div>
      {link && (
        <Button variant="ghost" className={TOUCH} onClick={() => onOpenLink(link)} aria-label={`Open ${label}`}>
          Open<ExternalLink className="ml-1 h-4 w-4" aria-hidden="true" />
        </Button>
      )}
    </div>
  );
}

function LiveSignalsPanel({ signals, onOpenLink }: { signals: FulfillmentLiveSignals; onOpenLink: (path: string) => void }): ReactElement {
  const tax = signals.tax_checks;
  const paper = signals.payroll_checks;
  return (
    <section aria-label="Live Payroll status" className="rounded-xl border border-neutral-200 bg-neutral-50 p-3" data-testid="fulfillment-live-signals">
      <h3 className="text-sm font-semibold text-neutral-950">Live Payroll status</h3>
      <p className="text-xs text-neutral-600">Read from Payroll’s own records. These never complete a step for you.</p>
      <div className="divide-y divide-neutral-200">
        <SignalRow label="FIT/GRT and tax deposit checks" link={tax.link} onOpenLink={onOpenLink}>
          {tax.count === 0 ? 'No tax checks linked to this run' : `${tax.count} ${tax.count === 1 ? 'check' : 'checks'} · ${tax.printed_count} printed · ${tax.paid_count} paid`}
          {tax.items.length > 0 && (
            <ul className="mt-1 space-y-0.5 text-xs text-neutral-600">
              {tax.items.map(check => (
                <li key={check.id}>
                  {check.payable_to || (check.fit_deposit ? 'FIT deposit' : check.check_type.replaceAll('_', ' '))}
                  {check.check_number ? ` (#${check.check_number})` : ''} — {check.status.replaceAll('_', ' ')}
                </li>
              ))}
            </ul>
          )}
        </SignalRow>
        <SignalRow label="Guam Form 500" link={signals.form_500.link} onOpenLink={onOpenLink}>
          {signals.form_500.status ? `Status: ${signals.form_500.status}${signals.form_500.payment_date ? ` · paid ${formatDate(signals.form_500.payment_date)}` : ''}` : 'Not started'}
        </SignalRow>
        <SignalRow label="Paper paychecks" link={paper.link} onOpenLink={onOpenLink}>
          {paper.paper_count === 0
            ? 'No paper paychecks on this run'
            : `${paper.paper_count} paper · ${paper.printed_count} printed · ${paper.delivered_count} delivered`}
          {paper.wage_delivery_attested_on && <span className="block">Delivery attested {formatDate(paper.wage_delivery_attested_on)}</span>}
        </SignalRow>
        {signals.auto_checks.map(check => (
          <SignalRow key={check.signal} label={check.label} onOpenLink={onOpenLink}>
            <span className={check.signal_status === 'met' ? 'text-success-800' : undefined} data-testid={`auto-check-${check.signal}`}>{check.signal_hint}</span>
          </SignalRow>
        ))}
      </div>
    </section>
  );
}
