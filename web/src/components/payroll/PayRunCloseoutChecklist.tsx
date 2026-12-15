import { Component, useEffect, useId, useState, type ReactNode } from 'react';
import { useFeedback } from '@/components/ui/action-feedback';
import { Link } from 'react-router';
import { Ban, CheckCircle2, Circle, Info } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Textarea } from '@/components/ui/textarea';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useOptionalSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { canWriteCompany, companyReadOnlyMessage } from '@/lib/company-write-access';
import { formatDate } from '@/lib/display-date';
import { companyCloseoutChecklistPath } from '@/lib/routes';
import { formatGuamDateTime } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { categoryLabel, closeoutChecklistsApi, type RunChecklist, type RunChecklistItem } from '@/services/closeout-checklists';
import { supportToken } from '@/support/grant';

const STATUS: Record<RunChecklistItem['status'], { label: string; variant: 'default' | 'success' | 'warning' }> = {
  pending: { label: 'Open', variant: 'warning' },
  completed: { label: 'Done', variant: 'success' },
  cancelled: { label: 'Cancelled', variant: 'default' },
};

const UNCERTAIN = 'Payroll couldn’t confirm whether this saved. Reload the pay run to check before trying again.';

/** Only a refusal payroll answered (a 4xx, or maintenance) means nothing was saved; a lost connection or server error might have saved. */
function saveError(problem: unknown): string {
  if (!(problem instanceof ApiError) || problem.status === 0 || (problem.status >= 500 && problem.status !== 503)) return UNCERTAIN;
  if (problem.status === 401) return 'Your sign-in has ended, so nothing was saved. Sign in again, then try again.';
  if (problem.status === 403) return `${problem.message || 'Your login can’t change this checklist.'} Nothing was saved.`;
  if (problem.status === 503) return `${problem.message || 'Payroll is briefly paused for maintenance.'} Nothing was saved. Try again in a few minutes.`;
  return `${problem.message || 'This item could not be changed.'} Nothing was saved.`;
}

/**
 * The custom close-out items a committed pay run got: operators check them
 * off (with proof notes where needed) and reopen them. Status hints only
 * report what the records show. A voided or reopened run keeps its items as
 * a read-only record, with open ones cancelled.
 */
export function PayRunCloseoutChecklist(props: { companyId: number; payPeriodId: number; voided: boolean }) {
  // Whatever the checklist runs into, the pay run around it keeps working.
  return <ChecklistBoundary><CloseoutChecklistCard {...props} /></ChecklistBoundary>;
}

class ChecklistBoundary extends Component<{ children: ReactNode }, { failed: boolean }> {
  state = { failed: false };

  static getDerivedStateFromError() {
    return { failed: true };
  }

  render() {
    return this.state.failed
      ? <Alert tone="error" role="alert">The close-out checklist couldn’t be shown. The rest of this pay run is unaffected; reload the page to try again.</Alert>
      : this.props.children;
  }
}

/** Only a list of items counts; anything else is treated as a run with no checklist. */
function normalized(value: unknown, payPeriodId: number): RunChecklist {
  const data = value && typeof value === 'object' ? value as Partial<RunChecklist> : {};
  return { pay_period_id: payPeriodId, editable: data.editable === true, items: Array.isArray(data.items) ? data.items : [] };
}

function CloseoutChecklistCard({ companyId, payPeriodId, voided }: { companyId: number; payPeriodId: number; voided: boolean }) {
  const auth = useOptionalAuth();
  const { activeCompany } = useCompany();
  // A support view is read only (the API refuses its writes too).
  const viewAs = Boolean(supportToken);
  const [list, setList] = useState<RunChecklist>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  // A read-only, expired or sealed test workspace keeps its checklist for review only.
  const workspaceReadOnly = activeCompany?.id === companyId && !canWriteCompany(activeCompany);
  const canOperate = auth?.hasCapability('payroll_operations') === true && !viewAs && !workspaceReadOnly;
  // The client's own grants, so delegated Client management staff get the link too.
  const canConfigure = useOptionalSelectedCompanyCapability('manage_client_configuration', companyId);

  useEffect(() => {
    const controller = new AbortController();
    closeoutChecklistsApi.getRun(companyId, payPeriodId, controller.signal).then(
      (next: unknown) => { if (!controller.signal.aborted) { setList(normalized(next, payPeriodId)); setLoadError(undefined); } },
      (problem: unknown) => {
        if (controller.signal.aborted) return;
        // Not available to this login or this run: nothing to show, rather than an error on every pay run.
        if (problem instanceof ApiError && (problem.status === 403 || problem.status === 404)) setList(normalized(null, payPeriodId));
        else setLoadError('The close-out checklist could not be loaded.');
      },
    );
    return () => controller.abort();
  }, [companyId, payPeriodId, attempt]);

  if (loadError) {
    return <Alert tone="error" role="alert" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
      <span>{loadError}</span><Button type="button" variant="outline" size="sm" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
    </Alert>;
  }
  // Nothing to show until it loads, and nothing at all for a run that got no custom items.
  if (!list || list.items.length === 0) return null;

  const done = list.items.filter((item) => item.status === 'completed').length;
  const cancelled = list.items.filter((item) => item.status === 'cancelled').length;
  const active = list.items.length - cancelled;
  const replace = (item: RunChecklistItem) => setList((current) => current && { ...current, items: current.items.map((entry) => (entry.id === item.id ? item : entry)) });

  return (
    <Card id="closeout-checklist">
      <CardHeader className="flex flex-col gap-1 sm:flex-row sm:items-center sm:justify-between">
        <CardTitle>Close-out checklist</CardTitle>
        <p className="text-sm text-neutral-700" aria-live="polite">
          {active > 0 ? `${done} of ${active} done` : 'No open items'}{cancelled ? ` · ${cancelled} cancelled` : ''}
        </p>
      </CardHeader>
      <CardContent className="space-y-3">
        {voided ? (
          <Alert tone="info">This pay run was voided, so its checklist is read only. Items that were still open were cancelled; completed items stay as a record.</Alert>
        ) : !list.editable ? (
          <Alert tone="info">This pay run was reopened, so items that were still open were cancelled. Completed items stay as a record, and committing it again adds a new checklist.</Alert>
        ) : !canOperate ? (
          <Alert tone="info">{viewAs ? 'This is a support view, so the checklist is read only.'
            : workspaceReadOnly ? companyReadOnlyMessage(activeCompany)
              : 'You can review this checklist. Checking items off needs Payroll operations access.'}</Alert>
        ) : null}
        <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
          {list.items.map((item) => (
            <ChecklistRow key={item.id} item={item} canOperate={canOperate} companyId={companyId} payPeriodId={payPeriodId} onSaved={replace} />
          ))}
        </ul>
        <p className="text-sm text-neutral-600">
          Status hints only show what the records say; they never check an item off. Times are Guam time (ChST).
          {canConfigure && <> <Link className="font-medium text-primary-800 underline underline-offset-4" to={companyCloseoutChecklistPath(companyId)}>Change this client’s checklist</Link> for future pay runs.</>}
        </p>
      </CardContent>
    </Card>
  );
}

function ChecklistRow({ item, canOperate, companyId, payPeriodId, onSaved }: {
  item: RunChecklistItem; canOperate: boolean; companyId: number; payPeriodId: number; onSaved: (item: RunChecklistItem) => void;
}) {
  const [completing, setCompleting] = useState(false);
  const [notes, setNotes] = useState(item.proof_notes ?? '');
  const [saving, setSaving] = useState(false);
  const { notify } = useFeedback();
  const notesId = useId();
  const headingId = useId();
  const status = STATUS[item.status];
  const actionable = canOperate && item.editable;
  const needsNotes = item.proof_required && !notes.trim();

  async function send(next: 'completed' | 'pending') {
    if (saving) return;
    setSaving(true);
    try {
      const { item: updated } = await closeoutChecklistsApi.updateRunItem(companyId, payPeriodId, item.id,
        next === 'completed' ? { status: 'completed', proof_notes: notes.trim() || null } : { status: 'pending' });
      setCompleting(false);
      onSaved(updated);
      notify({ tone: 'success', message: next === 'completed' ? `Marked done: ${item.label}` : `Reopened: ${item.label}` });
    } catch (problem) {
      notify({ tone: 'error', message: saveError(problem) });
    } finally {
      setSaving(false);
    }
  }

  return (
    <li aria-labelledby={headingId} className="space-y-2 p-3 sm:p-4">
      <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
        <div className="flex min-w-0 gap-2">
          {item.status === 'completed' ? <CheckCircle2 aria-hidden="true" className="mt-0.5 h-5 w-5 flex-none text-success-700" />
            : item.status === 'cancelled' ? <Ban aria-hidden="true" className="mt-0.5 h-5 w-5 flex-none text-neutral-500" />
              : <Circle aria-hidden="true" className="mt-0.5 h-5 w-5 flex-none text-warning-700" />}
          <div className="min-w-0 space-y-1">
            <div className="flex flex-wrap items-center gap-2">
              <h4 id={headingId} className={item.status === 'cancelled' ? 'break-words font-medium text-neutral-600 line-through' : 'break-words font-medium text-neutral-950'}>{item.label}</h4>
              <Badge variant={status.variant}>{status.label}</Badge>
              {item.proof_required && <Badge variant="outline">Proof required</Badge>}
            </div>
            <p className="break-words text-sm text-neutral-600">
              {[categoryLabel(item.category), item.due_on && `Due ${formatDate(item.due_on)}`, item.assignee && `Assigned to ${item.assignee.name}`].filter(Boolean).join(' · ')}
            </p>
            {item.signal_status !== 'not_applicable' && item.signal_hint && (
              <p className={item.signal_status === 'met' ? 'flex gap-1.5 text-sm text-success-800' : 'flex gap-1.5 text-sm text-neutral-700'}>
                {item.signal_status === 'met' ? <CheckCircle2 aria-hidden="true" className="mt-0.5 h-4 w-4 flex-none" /> : <Info aria-hidden="true" className="mt-0.5 h-4 w-4 flex-none" />}
                <span><span className="sr-only">Status hint: </span>{item.signal_hint}</span>
              </p>
            )}
            {item.status === 'completed' && (
              <p className="break-words text-sm text-neutral-700">
                Done{item.completed_by_name ? ` by ${item.completed_by_name}` : ''}{item.completed_at ? ` · ${formatGuamDateTime(item.completed_at, { second: undefined })}` : ''}
              </p>
            )}
            {item.status === 'cancelled' && <p className="text-sm text-neutral-600">Cancelled when the pay run was voided or reopened; it can’t be changed.</p>}
            {item.proof_notes && <p className="whitespace-pre-wrap break-words text-sm text-neutral-800"><span className="font-medium">Proof notes:</span> {item.proof_notes}</p>}
          </div>
        </div>
        {actionable && (
          <div className="flex flex-none">
            {item.status === 'pending'
              ? <Button type="button" variant="outline" size="sm" className="w-full sm:w-28" aria-expanded={completing} disabled={saving}
                aria-label={completing ? `Cancel marking ${item.label} done` : `Mark ${item.label} done`} onClick={() => { setCompleting(!completing); }}>
                {completing ? 'Cancel' : 'Mark done'}
              </Button>
              : <Button type="button" variant="outline" size="sm" className="w-full sm:w-28" loading={saving} loadingLabel="Saving…"
                aria-label={`Reopen ${item.label}`} onClick={() => void send('pending')}>Reopen</Button>}
          </div>
        )}
      </div>
      {completing && actionable && item.status === 'pending' && (
        <div className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50/60 p-3">
          <label htmlFor={notesId} className="text-sm font-semibold text-neutral-950">{item.proof_required ? 'Proof notes (required)' : 'Proof notes (optional)'}</label>
          <Textarea id={notesId} value={notes} disabled={saving} maxLength={2000} className="text-base" placeholder="For example, the EFTPS confirmation number"
            onChange={(event) => setNotes(event.target.value)} />
          <Button type="button" size="sm" loading={saving} loadingLabel="Saving…" disabled={needsNotes} onClick={() => void send('completed')}>Confirm done</Button>
          {needsNotes && <p className="text-sm text-neutral-700">This item needs proof: describe the confirmation before marking it done.</p>}
        </div>
      )}
    </li>
  );
}
