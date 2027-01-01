import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Link, useLocation } from 'react-router';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { FileDown, Send } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { useFirmName } from '@/hooks/useFirmName';
import { PaperW4Entry } from '@/components/employees/PaperW4Entry';
import { canOpenEmployeeForm, canWriteClientEmployeeProfile } from '@/lib/company-write-access';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { formatDate } from '@/lib/display-date';
import { currentAppPath, employeePath, w4ReviewsPath, w9ReviewsPath } from '@/lib/routes';
import { saveBlob } from '@/lib/save-blob';
import { formatGuamDate } from '@/lib/utils';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { ApiError } from '@/services/api';
import { newRequestKey } from '@/services/employee-app-rollout-api';
import {
  onboardingFormsApi,
  sendStartFormsBatch,
  type FormsAudience,
  type FormsBatch,
  type FormsBatchPreview,
  type FormsTracker,
  type FormsTrackerRow,
} from '@/services/onboarding-forms-api';
import { SendFormsDialog } from './SendFormsDialog';
import { W4_ROUTE_RECHECK, w4RouteLabel, w4RouteSentence } from './w4-route';
import { w4TurnLine } from './w4-turn';
import { W9BulkReviewDialog } from './W9BulkReviewDialog';

// The forms tracker (onboarding spec v6 §3, §4). Staff and client managers
// run it; client viewers read it. Withholding never changes from here.

type Filter = 'all' | 'w4' | 'w9' | 'missing' | 'elsewhere' | 'never' | 'redo' | 'no_email' | 'open' | 'review' | 'done';

const DONE = new Set(['signed_in_app', 'paper_on_file', 'signed_electronically', 'paper_w9_on_file']);
const MISSING = new Set(['missing', 'missing_no_paper_found', 'missing_exempt_expired', 'missing_tin_on_file', 'missing_no_tin', 'out_of_date']);
const SEARCHABLE: Record<'w4' | 'w9', Set<string>> = {
  w4: new Set(['on_file_elsewhere']),
  w9: new Set(['missing_tin_on_file', 'missing_no_tin', 'out_of_date']),
};
const WORDING: Record<string, string> = {
  please_complete: 'Please complete',
  optional_update: 'May update',
  redo_requested: 'New form requested',
  exempt_renewal: 'Renew exempt',
};
// What the email tells the worker happens if they don't send a new W-4.
const WORDING_NOTE: Record<string, string> = {
  optional_update: ' The email says their current withholding stays the same if they don\'t complete a new one.',
  redo_requested: ' The email says their current withholding stays the same if they don\'t complete a new one.',
  exempt_renewal: ' The email gives the renewal deadline and says that after it, withholding is as if single with no adjustments unless they renew.',
};
// OnboardingForms::Tracker::PENDING_REVIEW
const PENDING_REVIEW = 'Signed, needs your review';
const PENDING_REVIEW_REQUEST = 'Signed, ready to review';
const WAITING_FOR_REVIEW = 'Signed, waiting for review';
// OnboardingForms::BlankFormsPdf::MAX_PEOPLE: the most one packet holds.
const BLANK_FORMS_MAX = 100;
const POLL_MS = 15_000;
const POLL_RUNNING_MS = 3_000;
// W-4 request states (w4_turn) where nothing has reached the worker yet.
const W4_SENDER_TURNS = new Set<NonNullable<FormsTrackerRow['w4_turn']>>(['sending', 'not_delivered', 'not_emailed', 'not_confirmed']);

// "No paper was found" only for people someone searched paper for. The rest,
// usually new hires, just haven't turned in a W-4 yet.
function neverReceivedDetail(counts: FormsTracker['counts'], firm: string): string {
  const total = counts.never_received;
  const searched = Math.min(counts.never_received_searched ?? 0, total);
  const closing = 'Nothing changes automatically.';
  if (searched === total) {
    return `These employees have no W-4 on record, and no paper was found. Staff at ${firm} decide their withholding case by case. ${closing}`;
  }
  if (searched === 0) {
    return `These employees have no W-4 on record yet, for example new hires who haven't turned one in. Send a W-4 invite or record their paper W-4. ${closing}`;
  }
  const searchedLine = searched === 1
    ? `For 1 of them, a search found no paper W-4, and staff at ${firm} decide that withholding case by case.`
    : `For ${searched} of them, a search found no paper W-4, and staff at ${firm} decide their withholding case by case.`;
  const restLine = total - searched === 1
    ? "The other employee hasn't turned one in yet."
    : "The others haven't turned one in yet.";
  return `These employees have no W-4 on record. ${searchedLine} ${restLine} ${closing}`;
}

function statusVariant(row: FormsTrackerRow): 'success' | 'warning' | 'danger' | 'info' | 'default' {
  if (DONE.has(row.status)) return 'success';
  if (row.status === 'missing_no_tin' || row.status === 'missing_no_paper_found' || row.status === 'missing') return 'danger';
  if (MISSING.has(row.status)) return 'warning';
  if (row.status === 'ready_to_review' || row.status === 'exempt_renew') return 'info';
  return 'default';
}

/**
 * A current form is on file, no newer request is still waiting on the worker,
 * and no newer signed form is waiting for staff review (a W-4 keeps the status
 * of the election in effect until its review is applied).
 */
function isDone(row: FormsTrackerRow): boolean {
  return DONE.has(row.status) && !row.awaiting_worker && !awaitingReview(row);
}

/** A signed W-4 or W-9 is waiting for review: open it, there's no paper to find. */
function awaitingReview(row: FormsTrackerRow): boolean {
  return Boolean(row.review_id);
}

/** A W-4 row that can go in a bulk invite now (the checkbox and the selected count agree). */
function isSelectable(row: FormsTrackerRow): boolean {
  return row.form === 'w4' && !row.send_block;
}

/** A contractor's W-9 row that can go in a bulk W-9 invite now: nothing blocks it and no W-9 link is already out or going out. */
function isSelectableW9(row: FormsTrackerRow): boolean {
  return row.form === 'w9' && !row.send_block && !row.open_request_on;
}

function matches(row: FormsTrackerRow, filter: Filter): boolean {
  switch (filter) {
    case 'w4': return row.form === 'w4';
    case 'w9': return row.form === 'w9';
    case 'missing': return MISSING.has(row.status);
    case 'elsewhere': return !awaitingReview(row)
      && (row.status === 'on_file_elsewhere' || row.status === 'keyed_scan_missing' || row.status === 'marked_on_file');
    case 'never': return Boolean(row.never_received);
    case 'redo': return Boolean(row.redo_needed);
    case 'no_email': return Boolean(row.no_email);
    // Only requests still waiting on the worker: the request line also keeps
    // finished ones (Paper received, Signed, ready to review, Request cancelled).
    // An open optional or redo request outranks an earlier form on file.
    case 'open': return Boolean(row.awaiting_worker);
    case 'review': return awaitingReview(row);
    case 'done': return isDone(row);
    default: return true;
  }
}

export function FormsTrackerPage(): ReactElement {
  const { isClient } = useAuth();
  const { activeCompany, activeCompanyId } = useCompany();
  const viewOnly = useClientViewOnly() && isClient;
  const audience: FormsAudience = isClient ? 'client' : 'admin';
  if (!activeCompanyId) return <Header title="W-4 and W-9 tracker" description="Choose a company first." />;
  return <CompanyFormsTracker key={`${activeCompanyId}:${audience}`} companyId={activeCompanyId}
    companyName={activeCompany?.name ?? 'this company'} audience={audience} viewOnlyHint={viewOnly} />;
}

function CompanyFormsTracker({ companyId, companyName, audience, viewOnlyHint }: {
  companyId: number; companyName: string; audience: FormsAudience; viewOnlyHint: boolean;
}): ReactElement {
  const api = useMemo(() => onboardingFormsApi(companyId, audience), [companyId, audience]);
  const [tracker, setTracker] = useState<FormsTracker | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [filter, setFilter] = useState<Filter>('all');
  const [query, setQuery] = useState('');
  const [selected, setSelected] = useState<Set<number>>(new Set());
  const [notice, setNotice] = useState<{ tone: 'success' | 'warning' | 'error'; text: string } | null>(null);
  const [dialog, setDialog] = useState<null | { kind: 'send'; row: FormsTrackerRow } | { kind: 'search'; row: FormsTrackerRow } | { kind: 'preview' }
    | { kind: 'w9preview' } | { kind: 'mixed' }>(null);
  const seeded = useRef(false);
  // Only the newest load may update the page: a poll that started before a
  // setting change (or another load) can finish after it.
  const loadSeq = useRef(0);

  const load = useCallback(async (signal?: AbortSignal) => {
    const seq = ++loadSeq.current;
    const { data } = await api.get(signal);
    if (signal?.aborted || seq !== loadSeq.current) return;
    setTracker(data);
    setLoadError(null);
    if (!seeded.current) {
      seeded.current = true;
      // The suggested selection: Missing W-4s, or everyone the company asks for a new form.
      const suggested = data.rows.filter((row) => row.form === 'w4' && row.default_selected).slice(0, data.max_batch_size);
      setSelected(new Set(suggested.map((row) => row.employee_id)));
    }
  }, [api]);

  /**
   * Reload after an action (a send, a setting change, a dialog's refresh). A failed reload keeps the rows on screen and
   * says so with a Try again, instead of rejecting with nobody to hear it.
   */
  const reload = useCallback(() => {
    load().catch((error: unknown) => {
      const why = error instanceof Error ? error.message : 'Something went wrong.';
      setLoadError(`Could not reload the forms tracker: ${why}`);
    });
  }, [load]);

  useEffect(() => {
    const controller = new AbortController();
    load(controller.signal).catch((error: unknown) => {
      if (!controller.signal.aborted) setLoadError(error instanceof Error ? error.message : 'Could not load the forms tracker.');
    });
    return () => controller.abort();
  }, [load]);

  const running = tracker?.batch?.status === 'running';
  useLiveRefresh({ intervalMs: running ? POLL_RUNNING_MS : POLL_MS, onRefresh: load, enabled: Boolean(tracker), paused: dialog !== null });

  const permissions = tracker?.permissions;
  // A client viewer, or a session that can't write (Sign in as, View As): no write controls at all.
  const viewOnly = viewOnlyHint || Boolean(permissions?.view_only);
  const firm = useFirmName();
  const { activeCompany } = useCompany();
  const ownCompany = activeCompany?.id === companyId ? activeCompany : null;
  // The paper W-4 entry needs digital W-4s and an Edit employee that opens as a
  // form (EmployeeForm's own check), in approval-first and client-managed companies.
  const canEnterPaperW4 = !viewOnly && ownCompany?.w4_digital_enabled === true
    && canOpenEmployeeForm(ownCompany, { isClient: audience === 'client', isClientViewer: viewOnly });
  // The photo-or-scan hint links to their documents, which a read-only company can't take either.
  const canUploadPaper = audience !== 'client' || (!viewOnly && !ownCompany?.client_view_only && canWriteClientEmployeeProfile(ownCompany));
  const canSend = Boolean(permissions?.can_send) && !viewOnly;
  const canSendW9 = canSend && Boolean(permissions?.can_send_w9);
  // The server mirrors the review screens' own checks (module switch, client
  // gate and manager setting, staff payroll operations), so Review never 403s.
  const canReview = { w4: Boolean(permissions?.can_review_w4) && !viewOnly, w9: Boolean(permissions?.can_review_w9) && !viewOnly };
  const rows = useMemo(() => tracker?.rows ?? [], [tracker]);
  const shown = useMemo(() => {
    const needle = query.trim().toLowerCase();
    return rows.filter((row) => matches(row, filter) && (!needle || row.name.toLowerCase().includes(needle)));
  }, [rows, filter, query]);

  // Only people who can still be sent to: someone whose row became blocked
  // since (a W-4 arrived for review) is unchecked and no longer counted.
  const selectedW4 = useMemo(() => rows.filter((row) => isSelectable(row) && selected.has(row.employee_id)), [rows, selected]);
  const maxBatch = tracker?.max_batch_size ?? 50;
  const w9Rows = useMemo(() => rows.filter((row) => row.form === 'w9'), [rows]);
  const selectedW9 = useMemo(() => (canSendW9 ? w9Rows.filter((row) => isSelectableW9(row) && selected.has(row.employee_id)) : []),
    [canSendW9, w9Rows, selected]);
  // Selected rows the current filter or search hides. The selection is kept (sending uses it), so the bar says how
  // many of the people it counts aren't on screen.
  const hiddenSelected = useMemo(() => {
    const visible = new Set(shown.map((row) => `${row.form}:${row.employee_id}`));
    return [...selectedW4, ...selectedW9].filter((row) => !visible.has(`${row.form}:${row.employee_id}`)).length;
  }, [shown, selectedW4, selectedW9]);
  // The suggested W-9 selection: contractors still missing one who can get an invite now.
  const suggestedW9 = useMemo(() => w9Rows.filter((row) => isSelectableW9(row) && row.default_selected).slice(0, maxBatch),
    [w9Rows, maxBatch]);
  const w4Sendable = Boolean(tracker && (tracker.app_enabled || tracker.w4_link_enabled));
  // Both kinds picked: one review sends the W-4s, then the W-9s.
  const mixed = selectedW4.length > 0 && selectedW9.length > 0 && w4Sendable && !tracker?.w9_unavailable;

  function toggle(row: FormsTrackerRow) {
    setSelected((current) => {
      const next = new Set(current);
      if (next.has(row.employee_id)) next.delete(row.employee_id);
      else next.add(row.employee_id);
      return next;
    });
  }

  async function printBlankForms(form: 'w4' | 'w9') {
    const ids = rows.filter((row) => row.form === form && selected.has(row.employee_id)).map((row) => row.employee_id);
    const list = ids.length ? ids : shown.filter((row) => row.form === form).map((row) => row.employee_id);
    if (!list.length) return;
    try {
      const { blob, filename } = await api.blankForms(form, list.slice(0, BLANK_FORMS_MAX));
      saveBlob(blob, filename || `blank-${form}-forms.pdf`);
      if (list.length > BLANK_FORMS_MAX) {
        setNotice({ tone: 'warning', text: `This packet has the first ${BLANK_FORMS_MAX} of ${list.length} people, the most one packet holds. `
          + 'Narrow the list with a filter or name search to print the rest.' });
      }
    } catch (error) {
      setNotice({ tone: 'error', text: error instanceof Error ? error.message : 'Could not print blank forms.' });
    }
  }

  const chips: Array<{ value: Filter; label: string; count: number; hide?: boolean }> = tracker ? [
    { value: 'all', label: 'All', count: rows.length },
    { value: 'w4', label: 'W-4', count: tracker.counts.w4 },
    { value: 'w9', label: 'W-9', count: tracker.counts.w9 },
    { value: 'missing', label: 'Missing', count: rows.filter((row) => MISSING.has(row.status)).length },
    { value: 'elsewhere', label: 'Find the paper', count: rows.filter((row) => matches(row, 'elsewhere')).length },
    { value: 'never', label: 'No W-4 ever received', count: tracker.counts.never_received, hide: viewOnly },
    { value: 'redo', label: 'Needs new form', count: tracker.counts.redo_needed, hide: !tracker.setting.redo_all || viewOnly },
    { value: 'no_email', label: 'No email', count: tracker.counts.no_email, hide: viewOnly },
    { value: 'open', label: 'Open request', count: rows.filter((row) => matches(row, 'open')).length, hide: viewOnly },
    // Viewers get no review ids, so this stays hidden and their Done count is unchanged.
    { value: 'review', label: 'Ready to review', count: rows.filter(awaitingReview).length, hide: viewOnly },
    { value: 'done', label: 'Done', count: rows.filter(isDone).length },
  ] : [];

  return (
    <div>
      <Header
        title="W-4 and W-9 tracker"
        description={`Who has a current W-4 or W-9 at ${companyName}, and who still needs one.`}
      />
      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        {loadError && (
          <Alert tone="error" className="flex items-start justify-between gap-3">
            <span>{loadError}</span>
            <button type="button" className="shrink-0 font-semibold underline-offset-2 hover:underline" onClick={reload}>Try again</button>
          </Alert>
        )}
        {!tracker && !loadError && <p className="text-sm text-neutral-600" role="status">Loading forms…</p>}

        {tracker && (
          <>
            {notice && (
              <Alert tone={notice.tone} className="flex items-start justify-between gap-3">
                <span>{notice.text}</span>
                <button type="button" className="shrink-0 font-semibold underline-offset-2 hover:underline" onClick={() => setNotice(null)}>Dismiss</button>
              </Alert>
            )}
            <div className="space-y-3">
              <div
                data-testid="forms-filter-chips"
                data-scroll-row
                role="tablist"
                aria-label="Filter forms"
                className="-mx-4 flex flex-nowrap items-center gap-2 overflow-x-auto whitespace-nowrap px-4 py-0.5 [scroll-snap-type:x_proximity] [scrollbar-width:none] sm:mx-0 sm:px-0 [&::-webkit-scrollbar]:hidden"
              >
                {chips.filter((chip) => !chip.hide).map((chip) => (
                  <button
                    key={chip.value}
                    type="button"
                    role="tab"
                    aria-selected={filter === chip.value}
                    onClick={() => setFilter(chip.value)}
                    className={`inline-flex min-h-11 shrink-0 items-center gap-1.5 rounded-full border px-3.5 text-sm font-medium [scroll-snap-align:start] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 ${
                      filter === chip.value ? 'border-primary-600 bg-primary-600 text-white' : 'border-neutral-300 bg-white text-neutral-800 hover:bg-neutral-50'
                    }`}
                  >
                    {chip.label}
                    <span className={filter === chip.value ? 'text-white/85' : 'text-neutral-500'}>{chip.count}</span>
                  </button>
                ))}
              </div>
              <div className="flex flex-wrap items-center gap-3">
                <label className="sr-only" htmlFor="forms-search">Search by name</label>
                <input
                  id="forms-search"
                  type="search"
                  value={query}
                  onChange={(event) => setQuery(event.target.value)}
                  placeholder="Search by name"
                  className="min-h-11 w-full rounded-lg border border-neutral-300 px-3 text-sm sm:w-64"
                />
                {!viewOnly && (
                  <div className="flex flex-wrap gap-2">
                    <Button variant="outline" size="sm" onClick={() => { void printBlankForms('w4'); }}>
                      <FileDown className="mr-1.5 h-4 w-4" aria-hidden="true" />Print blank W-4s
                    </Button>
                    <Button variant="outline" size="sm" onClick={() => { void printBlankForms('w9'); }}>
                      <FileDown className="mr-1.5 h-4 w-4" aria-hidden="true" />Print blank W-9s
                    </Button>
                  </div>
                )}
              </div>
            </div>

            <Card>
              <CardContent className="p-0">
                {shown.length === 0 ? (
                  <p className="p-6 text-sm text-neutral-600">No one matches this filter.</p>
                ) : (
                  <ul className="divide-y divide-neutral-200" aria-label="Workers and their forms">
                    {shown.map((row) => (
                      <TrackerRow key={`${row.form}:${row.employee_id}`} row={row} companyId={companyId}
                        viewOnly={viewOnly} canSend={canSend} canSendW9={canSendW9} w9Unavailable={tracker.w9_unavailable ?? null}
                        canSearch={Boolean(permissions?.can_record_search) && !viewOnly}
                        canReview={canReview[row.form]}
                        canPrintCodes={Boolean(permissions?.can_print_codes)}
                        audience={audience} firm={firm} canEnterPaperW4={canEnterPaperW4} canUploadPaper={canUploadPaper}
                        selected={selected.has(row.employee_id)} onToggle={() => toggle(row)}
                        onSend={() => setDialog({ kind: 'send', row })} onSearch={() => setDialog({ kind: 'search', row })} />
                    ))}
                  </ul>
                )}
              </CardContent>
            </Card>

            {!viewOnly && !tracker.online_w4_open && (
              <Alert tone="info">
                Online W-4 signing isn't on for this company yet. A W-4 invite sets up the app, and the email says workers
                can give you a paper W-4 until signing opens.
              </Alert>
            )}
            {!viewOnly && !tracker.app_enabled && (tracker.w4_link_enabled ? (
              <Alert tone="info">
                The employee app isn't turned on for this company, so W-4 invites go out as an emailed link. Workers open it,
                confirm a code sent to their email, and sign without an app login.
              </Alert>
            ) : (
              <Alert tone="warning">The employee app isn't turned on for this company, so W-4 invites can't go out. Use paper for now.</Alert>
            ))}

            {canSendW9 && tracker.w9_unavailable && tracker.counts.w9 > 0 && (
              <Alert tone="info">W-9 invites can't go out from here yet. {tracker.w9_unavailable}</Alert>
            )}

            {!viewOnly && (
              <RedoSetting tracker={tracker} canChange={Boolean(permissions?.can_change_setting)} api={api}
                onChanged={(text) => {
                  setNotice({ tone: 'success', text });
                  // The suggested selection follows the setting: pick it again from the fresh rows.
                  seeded.current = false;
                  reload();
                }}
                onError={(text) => setNotice({ tone: 'error', text })} />
            )}

            {!viewOnly && tracker.batch && <BatchCard batch={tracker.batch}
              canCancel={tracker.batch.form_kind === 'w9' ? canSendW9 : canSend} api={api}
              onChanged={() => { reload(); }} onError={(text) => setNotice({ tone: 'error', text })} />}
            {/* The other form's last batch: a mixed send's W-4 results stay here after its W-9 batch starts. */}
            {!viewOnly && tracker.other_batch && <BatchCard batch={tracker.other_batch} canCancel={false} api={api}
              onChanged={() => { reload(); }} onError={(text) => setNotice({ tone: 'error', text })} />}

            {!viewOnly && tracker.counts.never_received > 0 && (
              <Card>
                <CardContent className="space-y-1 py-4">
                  <p className="font-semibold text-neutral-900">No W-4 ever received: {tracker.counts.never_received}</p>
                  <p className="text-sm text-neutral-700">{neverReceivedDetail(tracker.counts, firm)}</p>
                </CardContent>
              </Card>
            )}

            {canSend && (
              <div className="sticky bottom-3 z-10 flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-neutral-200 bg-white/95 p-3 shadow-sm backdrop-blur">
                <p className="text-sm text-neutral-700" aria-live="polite">
                  {selectedW4.length} selected for a W-4 invite{selectedW4.length > maxBatch ? ` (at most ${maxBatch} at a time)` : ''}
                  {canSendW9 && w9Rows.length > 0 && (
                    <span data-testid="w9-selected-count">
                      {' · '}{selectedW9.length} for a W-9 invite{selectedW9.length > maxBatch ? ` (at most ${maxBatch} at a time)` : ''}
                    </span>
                  )}
                  {hiddenSelected > 0 && (
                    <span className="block font-medium text-neutral-900" data-testid="hidden-selected-count">
                      {hiddenSelected === selectedW4.length + selectedW9.length
                        ? `${hiddenSelected === 1 ? 'It isn’t' : `None of them are`} shown in this view.`
                        : `${hiddenSelected} of them ${hiddenSelected === 1 ? 'isn’t' : 'aren’t'} shown in this view.`}{' '}
                      <button type="button" className="font-semibold text-primary-700 underline-offset-2 hover:underline"
                        onClick={() => { setFilter('all'); setQuery(''); }}>Show all</button>
                    </span>
                  )}
                </p>
                {running && <p className="w-full text-sm text-neutral-600 sm:order-last">You can send more once these invites finish.</p>}
                <div className="flex flex-wrap gap-2">
                  {selected.size > 0 && <Button variant="ghost" size="sm" onClick={() => setSelected(new Set())}>Clear</Button>}
                  {mixed ? (
                    <Button size="sm" disabled={selectedW4.length > maxBatch || selectedW9.length > maxBatch || running}
                      onClick={() => setDialog({ kind: 'mixed' })}>
                      <Send className="mr-1.5 h-4 w-4" aria-hidden="true" />Review and send {selectedW4.length + selectedW9.length} invites
                    </Button>
                  ) : (
                  <Button size="sm" disabled={selectedW4.length === 0 || selectedW4.length > maxBatch || running || !w4Sendable}
                    onClick={() => setDialog({ kind: 'preview' })}>
                    <Send className="mr-1.5 h-4 w-4" aria-hidden="true" />Review and send W-4 invites
                  </Button>
                  )}
                  {canSendW9 && w9Rows.length > 0 && selectedW9.length === 0 && suggestedW9.length > 0 && (
                    <Button variant="outline" size="sm" onClick={() => setSelected((current) => {
                      const next = new Set(current);
                      suggestedW9.forEach((row) => next.add(row.employee_id));
                      return next;
                    })}>{tracker.setting.redo_all ? 'Select W-9s to send' : 'Select missing W-9s'} ({suggestedW9.length})</Button>
                  )}
                  {canSendW9 && w9Rows.length > 0 && !mixed && (
                    <Button size="sm" disabled={selectedW9.length === 0 || selectedW9.length > maxBatch || running || Boolean(tracker.w9_unavailable)}
                      onClick={() => setDialog({ kind: 'w9preview' })}>
                      <Send className="mr-1.5 h-4 w-4" aria-hidden="true" />Review and send W-9 invites
                    </Button>
                  )}
                </div>
              </div>
            )}
          </>
        )}

        {dialog?.kind === 'send' && (
          <SendOneDialog row={dialog.row} api={api} onClose={() => setDialog(null)}
            onDone={(text) => { setDialog(null); setNotice({ tone: 'success', text }); reload(); }} />
        )}
        {dialog?.kind === 'search' && (
          <SearchDialog row={dialog.row} api={api} onClose={() => setDialog(null)}
            onDone={(text) => { setDialog(null); setNotice({ tone: 'success', text }); reload(); }} />
        )}
        {dialog?.kind === 'w9preview' && (
          <W9BulkReviewDialog ids={selectedW9.map((row) => row.employee_id)} api={api} companyId={companyId} audience={audience}
            onClose={() => setDialog(null)}
            onStarted={(text) => { setDialog(null); setSelected(new Set()); setNotice({ tone: 'success', text }); reload(); }} />
        )}
        {dialog?.kind === 'mixed' && tracker && (
          <SendFormsDialog w4Ids={selectedW4.map((row) => row.employee_id)} w9Ids={selectedW9.map((row) => row.employee_id)}
            api={api} companyId={companyId} audience={audience} formYear={tracker.w4_form_year}
            onClose={() => { setDialog(null); reload(); }} onRefresh={() => { reload(); }}
            onFinished={(next) => { setDialog(null); setSelected(new Set()); setNotice(next); reload(); }} />
        )}
        {dialog?.kind === 'preview' && tracker && (
          <PreviewDialog ids={selectedW4.map((row) => row.employee_id)} api={api} companyId={companyId} audience={audience}
            formYear={tracker.w4_form_year} onClose={() => setDialog(null)}
            onStarted={(text) => { setDialog(null); setSelected(new Set()); setNotice({ tone: 'success', text }); reload(); }} />
        )}
      </div>
    </div>
  );
}

function TrackerRow({ row, companyId, viewOnly, canSend, canSendW9, w9Unavailable, canSearch, canReview, canPrintCodes, audience, firm, canEnterPaperW4, canUploadPaper, selected, onToggle, onSend, onSearch }: {
  row: FormsTrackerRow; companyId: number; viewOnly: boolean; canSend: boolean; canSendW9: boolean; w9Unavailable: string | null;
  canSearch: boolean; canReview: boolean; canPrintCodes: boolean; audience: FormsAudience; firm: string; canEnterPaperW4: boolean;
  canUploadPaper: boolean; selected: boolean; onToggle: () => void; onSend: () => void; onSearch: () => void;
}): ReactElement {
  const selectable = canSend && isSelectable(row);
  const due = row.due_on ? ` ${formatDate(row.due_on)}` : '';
  const formLabel = row.form === 'w4' ? 'W-4' : 'W-9';
  const location = useLocation();
  const reviewing = awaitingReview(row);
  // A W-4 awaiting review reads as that, not as the paper prompt of the election in effect.
  // Someone who can't open the review screen reads that staff have it, not that it's ready for them.
  const reviewLabel = canReview ? PENDING_REVIEW : WAITING_FOR_REVIEW;
  const statusLabel = reviewing && row.form === 'w4' ? reviewLabel : row.status_label;
  // A form waiting for review: the turn line says who has it (and someone who can't open the review screen isn't told to review).
  // A request still sending, or one that didn't reach them, isn't "waiting on them": the turn line says what to do instead.
  // Nor is one whose sign-up is locked, revoked or expired (awaiting, with nobody's turn).
  const notWithThem = row.w4_turn ? W4_SENDER_TURNS.has(row.w4_turn) : row.w4_turn === null && row.awaiting_worker;
  const nextAction = reviewing || notWithThem ? null : row.next_action;
  // A paper W-4 can be entered unless a signed one is waiting for review, the
  // IRS set the withholding, or the W-4 is keyed in and only its scan is missing.
  const paperW4Row = row.form === 'w4' && !reviewing && row.status !== 'set_by_agency' && row.status !== 'keyed_scan_missing';
  const showPaperEntry = paperW4Row && canEnterPaperW4;
  const uploadHref = employeePath(companyId, row.employee_id, 'documents');
  // A client who can't type it in can still send a photo or scan for the firm to enter.
  const showUploadHint = paperW4Row && !canEnterPaperW4 && audience === 'client' && canSend && canUploadPaper && !DONE.has(row.status);
  const searchable = canSearch && !reviewing && SEARCHABLE[row.form].has(row.status);
  const turn = w4TurnLine(row, { audience, firm, canReview, canAct: canSend || showPaperEntry || searchable,
    canSend, done: isDone(row) && !row.redo_needed });
  const reviewHref = row.review_id
    ? (row.form === 'w4' ? w4ReviewsPath(companyId, row.review_id) : w9ReviewsPath(companyId, row.review_id))
    : null;
  return (
    <li className="flex gap-3 px-4 py-3.5" data-testid="forms-row">
      {/* A W-9 row has a checkbox only for someone who may send W-9 invites. */}
      {canSend && (
        <div className="w-5 shrink-0 pt-0.5">
          {row.form === 'w4' && (
            <input
              type="checkbox"
              className="h-5 w-5 rounded border-neutral-300"
              aria-label={`Select ${row.name} for a W-4 invite`}
              checked={selected && selectable}
              disabled={!selectable}
              title={row.send_block ?? undefined}
              onChange={onToggle}
            />
          )}
          {row.form === 'w9' && canSendW9 && (
            <input
              type="checkbox"
              className="h-5 w-5 rounded border-neutral-300"
              aria-label={`Select ${row.name} for a W-9 invite`}
              checked={selected && isSelectableW9(row)}
              disabled={!isSelectableW9(row)}
              title={row.send_block ?? (row.open_request_on ? 'W-9 link already open' : undefined)}
              onChange={onToggle}
            />
          )}
        </div>
      )}
      <div className="min-w-0 flex-1 space-y-1.5">
        <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
          {viewOnly ? <span className="font-semibold text-neutral-900">{row.name}</span> : (
            <Link className="font-semibold text-neutral-900 underline-offset-2 hover:underline" to={employeePath(companyId, row.employee_id)}>{row.name}</Link>
          )}
          <span className="text-xs font-medium uppercase tracking-wide text-neutral-500">{formLabel}</span>
          <Badge variant={reviewing ? 'info' : statusVariant(row)} wrap>{statusLabel}{due}</Badge>
          {row.never_received && <Badge variant="danger" wrap>No W-4 ever received</Badge>}
          {row.redo_needed && !DONE.has(row.status) && <Badge variant="outline" wrap>Needs new form</Badge>}
          {row.redo_needed && DONE.has(row.status) && <Badge variant="outline" wrap>New form requested</Badge>}
        </div>
        {!viewOnly && (
          <div className="space-y-0.5 text-sm text-neutral-700">
            {row.request_line && row.request_line !== statusLabel && !(reviewing && row.form === 'w4' && row.request_line === PENDING_REVIEW_REQUEST) && <p><span className="text-neutral-500">Request:</span> {row.request_line}</p>}
            {turn && <p className="font-medium text-neutral-900" data-testid="forms-row-turn">{turn}</p>}
            {row.search && (
              <p className="text-neutral-600">
                Searched, not found: {row.search.recorded_by} looked for the signed paper {formLabel} on {formatGuamDate(row.search.recorded_at)} and
                didn’t find it ({row.search.reason}). Withholding didn’t change.
              </p>
            )}
            {nextAction && <p className="text-neutral-600">{nextAction}</p>}
            {row.never_received && <p className="text-neutral-600">Staff decide withholding case by case. Nothing changes automatically.</p>}
            {/* "Signed, ready to review" is both the request line and the send block: say it once. */}
            {row.form === 'w4' && row.send_block && row.send_block !== row.request_line && !(reviewing && row.send_block === PENDING_REVIEW_REQUEST) && <p className="text-amber-800">{row.send_block}</p>}
            {/* A W-9 row's reason it can't get an invite, unless it's done or the whole company's reason (shown once above). */}
            {row.form === 'w9' && canSendW9 && row.send_block && !isDone(row) && row.send_block !== row.request_line
              && row.send_block !== w9Unavailable && <p className="text-amber-800">{row.send_block}</p>}
          </div>
        )}
        {!viewOnly && (
          <div className="flex flex-wrap gap-2 pt-1">
            {canSend && row.form === 'w4' && !row.send_block && (!isDone(row) || row.redo_needed) && (
              <Button size="sm" variant="secondary" onClick={onSend}>{row.open_request_on ? 'Send again' : 'Send W-4 invite'}</Button>
            )}
            {canReview && reviewHref && (
              <Link className="inline-flex min-h-9 items-center rounded-full bg-primary-700 px-3.5 text-xs font-semibold text-white hover:bg-primary-800"
                to={reviewHref}>Review {formLabel}</Link>
            )}
            {showPaperEntry && (
              <PaperW4Entry companyId={companyId} employeeId={row.employee_id} employeeName={row.name} canEnter variant="row"
                returnTo={currentAppPath(location.pathname, location.search)} />
            )}
            {searchable && (
              <Button size="sm" variant="outline" onClick={onSearch} aria-describedby={`searched-hint-${row.employee_id}`}>Searched, not found</Button>
            )}
            {canSend && canUploadPaper && !showPaperEntry && !showUploadHint && !DONE.has(row.status) && row.status !== 'ready_to_review' && !reviewing && (
              <Link className="inline-flex min-h-9 items-center rounded-full border border-neutral-300 px-3.5 text-xs font-semibold text-neutral-800 hover:bg-neutral-50"
                to={uploadHref}>Upload paper</Link>
            )}
            {showUploadHint && <PaperW4Entry companyId={companyId} employeeId={row.employee_id} employeeName={row.name} canEnter={false}
              uploadHref={uploadHref} variant="row" />}
            {canSend && row.no_email && row.form === 'w4' && (
              <Link className="inline-flex min-h-9 items-center rounded-full border border-neutral-300 px-3.5 text-xs font-semibold text-neutral-800 hover:bg-neutral-50"
                to={employeePath(companyId, row.employee_id)}>{canPrintCodes ? 'Sign in person or print a code' : 'Sign in person or add email'}</Link>
            )}
          </div>
        )}
        {searchable && (
          <p id={`searched-hint-${row.employee_id}`} className="text-xs text-neutral-500">
            Searched, not found: use it when you looked for their signed paper {formLabel} and it isn’t anywhere.
          </p>
        )}
      </div>
    </li>
  );
}

function RedoSetting({ tracker, canChange, api, onChanged, onError }: {
  tracker: FormsTracker; canChange: boolean; api: ReturnType<typeof onboardingFormsApi>;
  onChanged: (text: string) => void; onError: (text: string) => void;
}): ReactElement {
  const [saving, setSaving] = useState(false);
  const on = tracker.setting.redo_all;
  async function change() {
    setSaving(true);
    try {
      await api.updateSetting(!on);
      onChanged(on ? 'No longer asking everyone for a new form.' : 'Asking everyone for a new form. They are selected below.');
    } catch (error) {
      onError(error instanceof Error ? error.message : 'Could not change this setting.');
    } finally {
      setSaving(false);
    }
  }
  return (
    <Card>
      <CardContent className="flex flex-col gap-3 py-4 sm:flex-row sm:items-start sm:justify-between">
        <div className="space-y-1">
          <p className="font-semibold text-neutral-900">Ask everyone for a new form {on ? <Badge variant="info">On</Badge> : <Badge>Off</Badge>}</p>
          <p className="text-sm text-neutral-700">
            Selects every worker who hasn't completed a form{on && tracker.setting.redo_all_since ? ` since ${formatGuamDate(tracker.setting.redo_all_since)}` : ''}.
            Employees are asked for a new {tracker.w4_form_year ? `${tracker.w4_form_year} ` : ''}Form W-4. If they don't complete one,
            their current withholding stays the same. Contractors must give you a W-9.
          </p>
        </div>
        {canChange && (
          <Button variant={on ? 'outline' : 'secondary'} size="sm" disabled={saving} onClick={() => { void change(); }}>
            {on ? 'Turn off' : 'Turn on'}
          </Button>
        )}
      </CardContent>
    </Card>
  );
}

function BatchCard({ batch, canCancel, api, onChanged, onError }: {
  batch: FormsBatch; canCancel: boolean; api: ReturnType<typeof onboardingFormsApi>; onChanged: () => void; onError: (text: string) => void;
}): ReactElement {
  const [cancelling, setCancelling] = useState(false);
  const { counts } = batch;
  const problems = batch.results.filter((result) => ['failed', 'skipped'].includes(result.status));
  const stillOpen = batch.results.filter((result) => result.status === 'revoke_failed');
  const closing = batch.results.filter((result) => result.status === 'revoke_pending');
  async function cancel() {
    setCancelling(true);
    try {
      await api.cancelBatch(batch.id);
      onChanged();
    } catch (error) {
      onError(error instanceof Error ? error.message : 'Could not cancel this batch.');
    } finally {
      setCancelling(false);
    }
  }
  const formLabel = batch.form_kind === 'w9' ? 'W-9' : 'W-4';
  const title = batch.status === 'running' ? `Sending ${formLabel} invites` : batch.status === 'cancelled' ? `${formLabel} invites cancelled` : `${formLabel} invites sent`;
  return (
    <Card>
      <CardContent className="space-y-2 py-4" aria-live="polite">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <p className="font-semibold text-neutral-900">{title}</p>
          {canCancel && batch.status === 'running' && (
            <Button size="sm" variant="outline" disabled={cancelling} onClick={() => { void cancel(); }}>Cancel batch</Button>
          )}
        </div>
        <p className="text-sm text-neutral-700">
          {counts.sent} of {counts.selected} sent{counts.queued ? `, ${counts.queued} waiting` : ''}
          {counts.skipped + counts.failed ? `, ${counts.skipped + counts.failed} not sent` : ''}
          {counts.revoked ? `, ${counts.revoked} revoked` : ''}. {counts.excluded} left out. Started by {batch.started_by}.
        </p>
        {closing.length > 0 && (
          <Alert tone="warning">
            Closing {closing.length === 1 ? '1 invite' : `${closing.length} invites`} after the cancel:{' '}
            {closing.map((row) => row.name).join(', ')}. This retries on its own until {closing.length === 1 ? "it's" : "they're"} closed.
          </Alert>
        )}
        {stillOpen.length > 0 && (
          <Alert tone="warning">
            {stillOpen.length === 1 ? '1 invite' : `${stillOpen.length} invites`} couldn't be revoked after the cancel and may
            still be open: {stillOpen.map((row) => row.name).join(', ')}.{' '}
            {batch.form_kind === 'w9'
              ? `Send a new one from the employee page to replace ${stillOpen.length === 1 ? 'it' : 'them'}.`
              : `Revoke ${stillOpen.length === 1 ? 'it' : 'them'} from the employee page.`}
          </Alert>
        )}
        {(problems.length > 0 || batch.excluded.length > 0) && (
          <details className="text-sm text-neutral-700">
            <summary className="cursor-pointer font-medium">Who wasn't sent an invite</summary>
            <ul className="mt-2 space-y-1">
              {[...problems.map((row) => ({ id: row.employee_id, name: row.name, reason: row.message ?? row.status })),
                ...batch.excluded.map((row) => ({ id: row.employee_id, name: row.name, reason: row.reason }))].map((row) => (
                <li key={row.id}><span className="font-medium">{row.name}</span>: {row.reason}</li>
              ))}
            </ul>
          </details>
        )}
      </CardContent>
    </Card>
  );
}

function SendOneDialog({ row, api, onClose, onDone }: {
  row: FormsTrackerRow; api: ReturnType<typeof onboardingFormsApi>; onClose: () => void; onDone: (text: string) => void;
}): ReactElement {
  const [sending, setSending] = useState(false);
  // While the send is pending the dialog stays: its result belongs to it.
  const busy = sending;
  const [error, setError] = useState<string | null>(null);
  async function send() {
    setSending(true);
    setError(null);
    try {
      const { data } = await api.sendW4Invite(row.employee_id);
      onDone(data.status === 'sent' ? `W-4 invite sent to ${row.name}.` : `W-4 invite for ${row.name} wasn't emailed (${data.email_status}).`);
    } catch (caught) {
      setError(caught instanceof Error ? caught.message : 'Could not send this invite.');
      setSending(false);
    }
  }
  return (
    <Dialog open onOpenChange={(open) => { if (!open && !busy) onClose(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Send W-4 invite to {row.name}?</DialogTitle>
          <DialogDescription>
            It goes to the email on file, {row.masked_email}.{' '}
            {row.w4_route === 'link'
              ? 'It is a one-time link to their W-4. They confirm a code sent to that email and sign, no login needed.'
              : row.w4_route === 'app' ? 'It opens their W-4 in the employee app.' : 'It asks them to complete their W-4.'}
            {row.open_request_on ? ' Their earlier link stops working.' : ''}
          </DialogDescription>
        </DialogHeader>
        <p className="text-sm text-neutral-700">Wording: {WORDING[row.wording ?? 'optional_update']}.
          {WORDING_NOTE[row.wording ?? 'optional_update'] ?? ''}</p>
        {error && <Alert tone="error">{error}</Alert>}
        <DialogFooter>
          <Button variant="ghost" disabled={busy} onClick={onClose}>Cancel</Button>
          <Button disabled={sending} onClick={() => { void send(); }}>{sending ? 'Sending…' : 'Send invite'}</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function SearchDialog({ row, api, onClose, onDone }: {
  row: FormsTrackerRow; api: ReturnType<typeof onboardingFormsApi>; onClose: () => void; onDone: (text: string) => void;
}): ReactElement {
  const firm = useFirmName();
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  // While the save is pending the dialog stays: its result belongs to it.
  const busy = saving;
  const [error, setError] = useState<string | null>(null);
  const form = row.form === 'w4' ? 'W-4' : 'W-9';
  async function save() {
    if (!reason.trim()) {
      setError('Say where you looked.');
      return;
    }
    setSaving(true);
    setError(null);
    try {
      await api.recordSearch(row.employee_id, row.form, reason.trim());
      onDone(`Recorded: ${row.name}'s paper ${form} wasn't found.`);
    } catch (caught) {
      setError(caught instanceof Error ? caught.message : 'Could not save this.');
      setSaving(false);
    }
  }
  return (
    <Dialog open onOpenChange={(open) => { if (!open && !busy) onClose(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Searched, not found: {row.name}</DialogTitle>
          <DialogDescription>
            Record that you looked for the signed paper {form} and didn't find it. Their withholding doesn't change.
            {row.form === 'w4' ? ` Staff at ${firm} decide case by case what happens next.` : ''}
          </DialogDescription>
        </DialogHeader>
        <label className="block space-y-1 text-sm">
          <span className="font-medium text-neutral-800">Where did you look?</span>
          <textarea className="min-h-24 w-full rounded-lg border border-neutral-300 p-2" maxLength={500} value={reason}
            onChange={(event) => setReason(event.target.value)} placeholder="For example: the office files and the prior payroll company's box" />
        </label>
        <p className="text-xs text-neutral-500">Don't include a Social Security number or other taxpayer ID.</p>
        {error && <Alert tone="error">{error}</Alert>}
        <DialogFooter>
          <Button variant="ghost" disabled={busy} onClick={onClose}>Cancel</Button>
          <Button disabled={saving} onClick={() => { void save(); }}>{saving ? 'Saving…' : 'Record'}</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function PreviewDialog({ ids, api, companyId, audience, formYear, onClose, onStarted }: {
  ids: number[]; api: ReturnType<typeof onboardingFormsApi>; companyId: number; audience: FormsAudience; formYear: number | null;
  onClose: () => void; onStarted: (text: string) => void;
}): ReactElement {
  const firm = useFirmName();
  const [preview, setPreview] = useState<FormsBatchPreview | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [sending, setSending] = useState(false);
  const requestKey = useRef(newRequestKey());
  const sendWithStepUp = useOptionalStepUpRequest(
    (token: string, body: { employee_ids: number[]; request_key: string }) => sendStartFormsBatch(token, companyId, audience, body),
    { notifyMfaRequired: false },
  );

  useEffect(() => {
    let current = true;
    api.preview(ids).then(({ data }) => { if (current) setPreview(data); }, (caught: unknown) => {
      if (current) setError(caught instanceof Error ? caught.message : 'Could not prepare the preview.');
    });
    return () => { current = false; };
  }, [api, ids]);

  const routeSentence = preview ? w4RouteSentence(preview.recipients.map((row) => row.route)) : null;

  async function send() {
    if (!preview) return;
    setSending(true);
    setError(null);
    try {
      const response = await sendWithStepUp({ employee_ids: preview.recipients.map((row) => row.employee_id), request_key: requestKey.current });
      const body: unknown = await response.json().catch(() => null);
      if (!response.ok) {
        setError(stepUpErrorMessage(body, 'Could not start the invites.'));
        setSending(false);
        return;
      }
      onStarted(`Sending ${preview.recipients.length} W-4 invites. This page updates as they go out.`);
    } catch (caught) {
      setError(isReverificationCancelledError(caught) ? 'Sign-in check cancelled. Nothing was sent.'
        : caught instanceof ApiError || caught instanceof Error ? caught.message : 'Could not start the invites.');
      setSending(false);
    }
  }

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !sending) onClose(); }}>
      <DialogContent className="max-h-[85vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Review W-4 invites</DialogTitle>
          <DialogDescription>
            Each invite goes to the email on file and opens the {formYear ? `${formYear} ` : ''}W-4.
            {routeSentence ? ` ${routeSentence} ${W4_ROUTE_RECHECK}` : ''}
            {' '}You'll confirm it's you before they go out.
          </DialogDescription>
        </DialogHeader>
        {!preview && !error && <p className="text-sm text-neutral-600" role="status">Checking who can get an invite…</p>}
        {preview && (
          <div className="space-y-4 text-sm">
            <section>
              <h3 className="font-semibold text-neutral-900">Will be sent ({preview.recipients.length})</h3>
              {preview.recipients.length === 0 ? <p className="text-neutral-600">Nobody in this selection can get an invite now.</p> : (
                <ul className="mt-1 divide-y divide-neutral-100">
                  {preview.recipients.map((row) => (
                    <li key={row.employee_id} className="flex flex-wrap justify-between gap-2 py-1.5">
                      <span className="font-medium">{row.name}</span>
                      <span className="text-neutral-600">
                        {row.masked_email} · {WORDING[row.wording ?? 'optional_update']}{w4RouteLabel(row.route) ? ` · ${w4RouteLabel(row.route)}` : ''}
                      </span>
                    </li>
                  ))}
                </ul>
              )}
            </section>
            {preview.excluded.length > 0 && (
              <section>
                <h3 className="font-semibold text-neutral-900">Left out ({preview.excluded.length})</h3>
                <ul className="mt-1 divide-y divide-neutral-100">
                  {preview.excluded.map((row) => (
                    <li key={row.employee_id} className="flex flex-wrap justify-between gap-2 py-1.5">
                      <span className="font-medium">{row.name}</span><span className="text-neutral-600">{row.reason}</span>
                    </li>
                  ))}
                </ul>
              </section>
            )}
            <p className="text-neutral-600">
              {preview.daily_remaining} more invites can go out today. Approving the W-4s that come back stays with staff at {firm}.
            </p>
          </div>
        )}
        {error && <Alert tone="error">{error}</Alert>}
        <DialogFooter>
          <Button variant="ghost" disabled={sending} onClick={onClose}>Cancel</Button>
          <Button disabled={!preview || preview.recipients.length === 0 || sending} onClick={() => { void send(); }}>
            {sending ? 'Starting…' : `Send ${preview?.recipients.length ?? ''} invites`}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
