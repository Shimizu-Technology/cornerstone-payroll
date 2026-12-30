import { useCallback, useEffect, useId, useRef, useState, type KeyboardEvent } from 'react';
import { Link, useParams } from 'react-router';
import { ArrowDown, ArrowUp, Plus, Trash2, Undo2 } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { FulfillmentStepDefaultsCard } from '@/components/payroll/fulfillment/FulfillmentStepDefaultsCard';
import { BODY_CELL, STICKY_CORNER_CELL, STICKY_HEADER_CELL, STICKY_ROW_HEADER } from '@/components/platform/layered/stickyTable';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Table, TableBody, TableHeader, TableRow } from '@/components/ui/table';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useEntitlements } from '@/hooks/useEntitlements';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { FIRM_CHECKLISTS_TAB, companyOperatingProfilePath, organizationPackagePath } from '@/lib/routes';
import { parsePositiveRouteId } from '@/lib/route-params';
import { readSessionDraft, writeSessionDraft } from '@/lib/session-draft';
import { canWriteCompany, companyReadOnlyMessage } from '@/lib/company-write-access';
import { cn } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  CHECKLIST_LABEL_MAX_LENGTH, COMPANY_ITEM_KEY_PREFIX, categoryLabel, closeoutChecklistsApi, itemKeyFor, signalLabel,
  type CompanyChecklist, type CompanyChecklistItem, type CompanyChecklistItemInput, type CustomItemTemplate,
} from '@/services/closeout-checklists';

const DRAFT_PREFIX = 'company-checklist-draft:';
const MAX_ITEMS = 100;
const control = 'block min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 text-base disabled:bg-neutral-100 disabled:text-neutral-600 focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 sm:min-h-10 sm:text-sm';

/** One checklist line as edited here. A firm item is a company override once changed, until "Use firm default". */
interface Row {
  item_key: string;
  firm: boolean;
  override: boolean;
  label: string;
  category: string;
  enabled: boolean;
  auto_check_signal: string;
  proof_required: boolean;
  due_offset_days_from_payday: number | null;
  default_assignee_id: number | null;
  template: CustomItemTemplate | null;
}
interface StoredDraft { base: string; rows: Row[] }

const storageKey = (userId: number, companyId: number) => `${DRAFT_PREFIX}${userId}:${companyId}`;
const dueOffsetLabel = (days: number) => (days === 0 ? 'Payday' : days > 0 ? `+${days}` : String(days));
const same = (left: unknown, right: unknown) => JSON.stringify(left) === JSON.stringify(right);

function rowFrom(item: CompanyChecklistItem): Row {
  return {
    item_key: item.item_key, firm: item.source !== 'company_custom', override: item.source === 'firm_override', label: item.label,
    category: item.category, enabled: item.enabled, auto_check_signal: item.auto_check_signal, proof_required: item.proof_required,
    due_offset_days_from_payday: item.due_offset_days_from_payday, default_assignee_id: item.default_assignee_id, template: item.firm_template,
  };
}
const baseOf = (data: CompanyChecklist) => JSON.stringify(data.items);
const STALE_REVISION_CODE = 'stale_closeout_checklist_revision';
const isStaleRevision = (problem: unknown) => problem instanceof ApiError && problem.status === 409
  && Boolean(problem.data) && typeof problem.data === 'object' && (problem.data as Record<string, unknown>).code === STALE_REVISION_CODE;

/** A firm item that matches the firm's values exactly is inherited again, not an override. */
function matchesFirm(row: Row): boolean {
  const template = row.template;
  return Boolean(template) && row.label === template!.label && row.category === template!.category && row.enabled === template!.default_enabled
    && row.auto_check_signal === template!.auto_check_signal && row.proof_required === template!.proof_required
    && row.due_offset_days_from_payday === null && row.default_assignee_id === null;
}

/** A firm item back on the firm's values. */
function inherited(row: Row): Row {
  const template = row.template!;
  return { ...row, override: false, label: template.label, category: template.category, enabled: template.default_enabled,
    auto_check_signal: template.auto_check_signal, proof_required: template.proof_required, due_offset_days_from_payday: null, default_assignee_id: null };
}

/**
 * The PATCH list: changed firm items carry only what differs from the firm (so later firm edits still flow
 * through), company items carry everything, and untouched firm items are left out to keep inheriting.
 */
function itemsFor(rows: Row[]): CompanyChecklistItemInput[] {
  const differs = (row: Row, key: keyof CustomItemTemplate & keyof Row) => row.template && row[key] !== row.template[key];
  let companyIndex = 0;
  return rows.flatMap((row) => {
    if (row.firm) {
      if (!row.override) return [];
      return [{
        item_key: row.item_key, enabled: row.enabled,
        label: differs(row, 'label') ? row.label.trim() : null,
        category: differs(row, 'category') ? row.category : null,
        auto_check_signal: differs(row, 'auto_check_signal') ? row.auto_check_signal : null,
        proof_required: differs(row, 'proof_required') ? row.proof_required : null,
        due_offset_days_from_payday: row.due_offset_days_from_payday, default_assignee_id: row.default_assignee_id,
      }];
    }
    const position = companyIndex;
    companyIndex += 1;
    return [{
      item_key: row.item_key, enabled: row.enabled, label: row.label.trim(), category: row.category, auto_check_signal: row.auto_check_signal,
      proof_required: row.proof_required, due_offset_days_from_payday: row.due_offset_days_from_payday, default_assignee_id: row.default_assignee_id, position,
    }];
  });
}

function failureMessage(problem: unknown, action: 'load' | 'save'): string {
  if (problem instanceof ApiError) {
    const data = problem.data && typeof problem.data === 'object' ? problem.data as Record<string, unknown> : {};
    if (problem.status === 401) return 'Your sign-in has ended. Sign in again, then try again.';
    if (problem.status === 403 && data.code === 'view_as_forbidden') return 'Support views can’t change a client’s checklist. Nothing was changed.';
    if (problem.status === 403 || problem.status === 404) {
      return action === 'load' ? 'This client’s close-out checklist isn’t available to your login.' : `${problem.message || 'Your login can’t change this checklist.'} Nothing was saved.`;
    }
    if (problem.status === 409) return `${problem.message || 'This client changed since the page loaded.'} Nothing was saved.`;
    if (problem.status === 429) return 'Too many tries in a short time. Wait a minute, then try again.';
    if (problem.status === 503) {
      return `${problem.message || 'Payroll is briefly paused for maintenance.'}${action === 'save' ? ' Nothing was saved.' : ''} Try again in a few minutes.`;
    }
    if (action === 'save' && problem.status === 422) return `${problem.message} Nothing was saved.`;
  }
  return action === 'load' ? 'The close-out checklist could not be loaded. Check your connection and try again.'
    : 'Payroll couldn’t confirm whether the checklist saved. Reload it to see where it stands before trying again.';
}

export function CompanyCloseoutChecklist() {
  const { companyId: param } = useParams();
  const companyId = parsePositiveRouteId(param) ?? 0;
  // Keyed by client, so switching clients never shows the previous client's checklist, banner or error.
  return <CompanyChecklistLoader key={companyId} companyId={companyId} />;
}

function CompanyChecklistLoader({ companyId }: { companyId: number }) {
  const { user, hasCapability } = useAuth();
  const { activeCompany, activeCompanyId, loading } = useCompany();
  // The client in the URL becomes the selected one first (CompanyScopedRoute), so access is read for the right client.
  const companyLoading = loading || activeCompanyId !== companyId;
  const { viewAs } = useEntitlements();
  const canConfigure = useSelectedCompanyCapability('manage_client_configuration', companyId);
  const [data, setData] = useState<CompanyChecklist>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [saved, setSaved] = useState<string>();
  // Each save or refresh remounts the editor, so one that changed nothing still starts a fresh draft.
  const [saves, setSaves] = useState(0);

  useEffect(() => {
    if (!companyId || companyLoading) return;
    const controller = new AbortController();
    closeoutChecklistsApi.getCompany(companyId, controller.signal).then(
      (next) => { if (!controller.signal.aborted) { setData(next); setLoadError(undefined); } },
      (problem: unknown) => { if (!controller.signal.aborted) setLoadError(failureMessage(problem, 'load')); },
    );
    return () => controller.abort();
  }, [attempt, companyId, companyLoading]);

  const reload = useCallback(() => {
    setData(undefined);
    setLoadError(undefined);
    setSaved(undefined);
    setAttempt((value) => value + 1);
  }, []);
  // After a save conflict: reload the checklist in place, so the page (and an unsaved core steps edit) stays put.
  // The loader is keyed by client, so this only ever reloads the client it was opened for.
  const refresh = useCallback(async () => {
    const next = await closeoutChecklistsApi.getCompany(companyId);
    setData(next);
    setSaved(undefined);
    setSaves((count) => count + 1);
  }, [companyId]);

  const header = <Header title="Payday checklist" contextValue={data?.company_name ?? (activeCompany?.id === companyId ? activeCompany.name : undefined)} contextLabel="Client"
    description="The core steps and custom items each committed pay run gets for this client." />;

  // Until the client list loads, whether this login may change the checklist isn't known yet.
  if (companyLoading || (!data && !loadError)) return <>{header}<WorkspaceLoader label="Loading close-out checklist" /></>;
  if (loadError || !data) {
    return <>{header}<div className="mx-auto max-w-5xl space-y-3 p-4 sm:p-6 lg:p-8">
      <Alert tone="error" role="alert">{loadError}</Alert><Button variant="outline" onClick={reload}>Try again</Button>
    </div></>;
  }

  // A read-only, expired, sealed or archived test workspace can be reviewed but not changed.
  const canWrite = activeCompany?.id !== companyId || canWriteCompany(activeCompany, 'manage_client_configuration');
  const canEdit = canConfigure && !viewAs && canWrite;
  return (
    <>
      {header}
      <div className="mx-auto max-w-5xl min-w-0 space-y-5 p-4 sm:p-6 lg:p-8">
        <div className="space-y-2 text-sm leading-6 text-neutral-700">
          <p>
            Firm items follow the firm’s defaults until you change them here. Items you add belong to this client only and never replace a firm
            item, including ones the firm adds later. Changes apply to pay runs committed afterwards.
          </p>
          <p className="flex flex-wrap gap-x-4 gap-y-1">
            {hasCapability('manage_organization_modules')
              ? <Link className="inline-flex min-h-11 items-center font-medium text-primary-800 underline underline-offset-4 sm:min-h-0" to={organizationPackagePath(FIRM_CHECKLISTS_TAB)}>Firm checklists</Link>
              : <span>An organization admin manages the firm’s items.</span>}
            <Link className="inline-flex min-h-11 items-center font-medium text-primary-800 underline underline-offset-4 sm:min-h-0" to={companyOperatingProfilePath(companyId)}>How this client runs</Link>
          </p>
        </div>
        {!data.generation.active && (
          <Alert tone="info">Pay runs don’t get a close-out checklist yet: Firm Operations has to be in the organization’s package and its switch turned on. You can still prepare this client’s items.</Alert>
        )}
        {viewAs && <Alert tone="info">This is a support view, so the checklist is read only.</Alert>}
        {!viewAs && !canConfigure && <Alert tone="info">You can review this checklist. Changing it needs Client configuration access for this client.</Alert>}
        {!viewAs && canConfigure && !canWrite && <Alert tone="info">{companyReadOnlyMessage(activeCompany)}</Alert>}
        {/* Core fulfillment steps appear above custom checklist items, mirroring Firm checklists. */}
        {canConfigure && <FulfillmentStepDefaultsCard key={companyId} companyId={companyId} canEdit={canEdit} />}
        {/* Remounts when access changes too: read only never shows a saved draft, and the draft comes back with access. */}
        <ChecklistEditor key={`${baseOf(data)}:${canEdit}:${saves}`} data={data} canEdit={canEdit} userId={user?.id ?? 0} companyId={companyId}
          onRefresh={refresh}
          onSaved={(next) => {
            setData(next);
            setSaves((count) => count + 1);
            setSaved('Close-out checklist saved. Pay runs committed from now on use it; pay runs that already have a checklist keep theirs.');
          }} />
        {/* Below the editor, beside the Save button the person just pressed. */}
        {saved && <Alert tone="success" role="status">{saved}</Alert>}
      </div>
    </>
  );
}

function ChecklistEditor({ data, canEdit, userId, companyId, onSaved, onRefresh }: {
  data: CompanyChecklist; canEdit: boolean; userId: number; companyId: number; onSaved: (data: CompanyChecklist) => void; onRefresh: () => Promise<void>;
}) {
  const key = storageKey(userId, companyId);
  const base = baseOf(data);
  const [initial] = useState(() => data.items.map(rowFrom));
  const [restored] = useState(() => {
    const stored = canEdit ? readSessionDraft<StoredDraft>(key) : null;
    return stored && stored.base === base ? stored : null;
  });
  const [rows, setRows] = useState<Row[]>(restored?.rows ?? initial);
  const [restoredNotice, setRestoredNotice] = useState(Boolean(restored));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string>();
  // Someone else saved this client's checklist after it loaded; saving again would overwrite their change.
  const [stale, setStale] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const savedDraft = useRef(false);
  const mounted = useRef(true);
  const captionId = useId();
  useEffect(() => { mounted.current = true; return () => { mounted.current = false; }; }, []);

  const edited = !same(rows, initial);
  const labelErrors = rows.map((row) => (row.label.trim().length < 1 || row.label.trim().length > CHECKLIST_LABEL_MAX_LENGTH
    ? `Give this item a name of 1 to ${CHECKLIST_LABEL_MAX_LENGTH} characters.` : null));
  const valid = !labelErrors.some(Boolean);
  const editable = canEdit && !saving && !stale;
  const companyRows = rows.filter((row) => !row.firm);
  const [minOffset, maxOffset] = data.catalog.due_offset_range;
  const dueOffsets = Array.from({ length: maxOffset - minOffset + 1 }, (_, index) => minOffset + index);

  useEffect(() => {
    if (savedDraft.current || !canEdit) return;
    writeSessionDraft<StoredDraft>(key, edited ? { base, rows } : null);
  }, [base, canEdit, edited, key, rows]);

  function change(index: number, next: Partial<Row>) {
    setRows((current) => current.map((row, at) => {
      if (at !== index) return row;
      const updated = { ...row, ...next };
      // Changing a firm item makes it an override; changing it back to the firm's values makes it inherited again.
      return { ...updated, override: row.firm ? !matchesFirm(updated) : false };
    }));
    setError(undefined);
  }
  function revertToFirm(index: number) {
    setRows((current) => current.map((row, at) => (at === index ? inherited(row) : row)));
  }
  function move(index: number, by: -1 | 1) {
    setRows((current) => {
      const next = [...current];
      const [row] = next.splice(index, 1);
      next.splice(index + by, 0, row);
      return next;
    });
  }
  function remove(index: number) {
    setRows((current) => current.filter((_, at) => at !== index));
  }
  function add(item: Pick<Row, 'label' | 'category' | 'auto_check_signal' | 'proof_required'>) {
    setRows((current) => [...current, {
      ...item, item_key: itemKeyFor(item.label, current.map((row) => row.item_key), COMPANY_ITEM_KEY_PREFIX), firm: false, override: false,
      enabled: true, due_offset_days_from_payday: null, default_assignee_id: null, template: null,
    }]);
    setError(undefined);
  }
  function discard() {
    writeSessionDraft(key, null);
    setRows(initial);
    setRestoredNotice(false);
    setError(undefined);
  }

  async function refresh() {
    if (refreshing) return;
    setRefreshing(true);
    setError(undefined);
    try {
      // A successful refresh remounts this editor with the latest checklist.
      await onRefresh();
    } catch (problem) {
      if (!mounted.current) return;
      setError(failureMessage(problem, 'load'));
      setRefreshing(false);
    }
  }

  async function save() {
    if (!edited || !valid || saving || stale) return;
    setSaving(true);
    setError(undefined);
    try {
      const next = await closeoutChecklistsApi.updateCompany(companyId, itemsFor(rows), data.revision);
      if (!mounted.current) return;
      savedDraft.current = true;
      writeSessionDraft(key, null);
      onSaved(next);
    } catch (problem) {
      if (!mounted.current) return;
      if (isStaleRevision(problem)) setStale(true);
      else setError(failureMessage(problem, 'save'));
    } finally {
      if (mounted.current) setSaving(false);
    }
  }

  return (
    <div className="space-y-5">
      {restoredNotice && (
        <Alert tone="info" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>We kept your unsaved changes from before.</span>
          <Button type="button" variant="ghost" size="sm" disabled={saving || stale} onClick={discard}>Discard them</Button>
        </Alert>
      )}
      <Card>
        <CardHeader><CardTitle>Checklist items</CardTitle></CardHeader>
        <CardContent className="space-y-3">
          <p id={captionId} className="text-sm text-neutral-600">Each committed pay run lists these after the core steps, in this order. Turned-off items are skipped.</p>
          {rows.length === 0
            ? <div className="rounded-xl border border-dashed border-neutral-300 p-6 text-center text-sm text-neutral-700">
              No custom items yet. The firm hasn’t added any{canEdit ? ', and you can add this client’s own below, for example “401(k) remittance”.' : '.'}
            </div>
            : <Table aria-describedby={captionId} containerClassName="max-h-[34rem] rounded-xl border border-neutral-200">
              <TableHeader>
                <TableRow className="hover:bg-transparent">
                  <th scope="col" className={STICKY_CORNER_CELL}>Item</th>
                  {['Source', 'On pay runs', 'Category', 'Status hint', 'Proof required', 'Due (days from payday)', ...(canEdit ? ['Actions'] : [])].map((label) => (
                    <th key={label} scope="col" className={STICKY_HEADER_CELL}>{label}</th>
                  ))}
                </TableRow>
              </TableHeader>
              <TableBody>
                {rows.map((row, index) => {
                  const name = row.label || `item ${index + 1}`;
                  const companyIndex = companyRows.indexOf(row);
                  return (
                    <TableRow key={row.item_key} className="bg-white">
                      <th scope="row" className={cn(STICKY_ROW_HEADER, 'min-w-[11rem] max-w-[14rem] whitespace-normal sm:max-w-[20rem]')}>
                        {canEdit ? (
                          <>
                            <input aria-label={`Name of ${row.firm ? 'firm' : 'client'} item ${index + 1}`} value={row.label} maxLength={CHECKLIST_LABEL_MAX_LENGTH}
                              disabled={!editable} aria-invalid={labelErrors[index] ? true : undefined} className={control}
                              onChange={(event) => change(index, { label: event.target.value })} />
                            {labelErrors[index] && <p role="alert" className="mt-1 text-xs font-medium text-danger-700">{labelErrors[index]}</p>}
                            {row.firm && row.override && row.template && row.label !== row.template.label && (
                              <p className="mt-1 text-xs font-normal text-neutral-600">Firm name: {row.template.label}</p>
                            )}
                          </>
                        ) : <span className="break-words">{row.label}</span>}
                      </th>
                      <td className={BODY_CELL}>
                        {!row.firm ? <Badge variant="outline">Client item</Badge>
                          : row.override ? <Badge variant="success">Company override</Badge> : <Badge variant="info">Firm default</Badge>}
                      </td>
                      <td className={BODY_CELL}>
                        {canEdit
                          ? <input type="checkbox" aria-label={`Include ${name} on pay runs`} checked={row.enabled} disabled={!editable} className="h-5 w-5 accent-primary-700"
                            onChange={(event) => change(index, { enabled: event.target.checked })} />
                          : row.enabled ? 'Yes' : 'Off'}
                      </td>
                      <td className={BODY_CELL}>
                        {canEdit
                          ? <select aria-label={`Category for ${name}`} disabled={!editable} className={cn(control, 'min-w-[11rem]')} value={row.category}
                            onChange={(event) => change(index, { category: event.target.value })}>
                            {data.catalog.categories.map((category) => <option key={category} value={category}>{categoryLabel(category)}</option>)}
                          </select>
                          : categoryLabel(row.category)}
                      </td>
                      <td className={BODY_CELL}>
                        {canEdit
                          ? <select aria-label={`Status hint for ${name}`} disabled={!editable} className={cn(control, 'min-w-[13rem]')} value={row.auto_check_signal}
                            onChange={(event) => change(index, { auto_check_signal: event.target.value })}>
                            {data.catalog.auto_check_signals.map((signal) => <option key={signal} value={signal}>{signalLabel(signal)}</option>)}
                          </select>
                          : signalLabel(row.auto_check_signal)}
                      </td>
                      <td className={BODY_CELL}>
                        {canEdit
                          ? <input type="checkbox" aria-label={`Proof required for ${name}`} checked={row.proof_required} disabled={!editable} className="h-5 w-5 accent-primary-700"
                            onChange={(event) => change(index, { proof_required: event.target.checked })} />
                          : row.proof_required ? 'Yes' : 'No'}
                      </td>
                      <td className={BODY_CELL}>
                        {canEdit
                          ? <select aria-label={`Due days from payday for ${name}`} disabled={!editable} className={cn(control, 'w-32')}
                            value={row.due_offset_days_from_payday ?? ''}
                            onChange={(event) => change(index, { due_offset_days_from_payday: event.target.value === '' ? null : Number(event.target.value) })}>
                            <option value="">No due date</option>
                            {dueOffsets.map((days) => <option key={days} value={days}>{dueOffsetLabel(days)}</option>)}
                          </select>
                          : row.due_offset_days_from_payday === null ? 'No due date' : dueOffsetLabel(row.due_offset_days_from_payday)}
                      </td>
                      {canEdit && (
                        <td className={cn(BODY_CELL, 'whitespace-nowrap')}>
                          {row.firm ? (
                            row.override
                              ? <Button type="button" variant="ghost" size="sm" disabled={!editable} onClick={() => revertToFirm(index)}>
                                <Undo2 aria-hidden="true" className="mr-1 h-4 w-4" />Use firm default
                              </Button>
                              : <span className="text-neutral-600">Inherited</span>
                          ) : (
                            <div className="flex gap-1">
                              <Button type="button" variant="ghost" size="sm" aria-label={`Move ${name} up`} disabled={!editable || companyIndex <= 0} onClick={() => move(index, -1)}>
                                <ArrowUp aria-hidden="true" className="h-4 w-4" />
                              </Button>
                              <Button type="button" variant="ghost" size="sm" aria-label={`Move ${name} down`} disabled={!editable || companyIndex === companyRows.length - 1} onClick={() => move(index, 1)}>
                                <ArrowDown aria-hidden="true" className="h-4 w-4" />
                              </Button>
                              <Button type="button" variant="ghost" size="sm" aria-label={`Remove ${name}`} disabled={!editable} onClick={() => remove(index)}>
                                <Trash2 aria-hidden="true" className="h-4 w-4" />
                              </Button>
                            </div>
                          )}
                        </td>
                      )}
                    </TableRow>
                  );
                })}
              </TableBody>
            </Table>}
          {canEdit && <AddClientItem disabled={!editable || rows.length >= MAX_ITEMS} full={rows.length >= MAX_ITEMS} categories={data.catalog.categories} signals={data.catalog.auto_check_signals} onAdd={add} />}
        </CardContent>
      </Card>
      {canEdit && (
        <div className="space-y-3">
          <div className="flex flex-col gap-2 sm:flex-row">
            <Button type="button" loading={saving} loadingLabel="Saving…" disabled={!edited || !valid || stale} onClick={() => void save()}>Save checklist</Button>
            <Button type="button" variant="outline" disabled={saving || stale || !edited} onClick={discard}>Discard changes</Button>
          </div>
          {stale && (
            <Alert tone="warning" role="alert" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
              <span>Someone else changed this client’s close-out checklist after you opened it, so nothing was saved. Refresh to see the latest checklist, then make your changes again.</span>
              <Button type="button" variant="outline" className="shrink-0" loading={refreshing} loadingLabel="Refreshing…" onClick={() => void refresh()}>Refresh checklist</Button>
            </Alert>
          )}
          {error && <Alert tone="error" role="alert">{error}</Alert>}
        </div>
      )}
    </div>
  );
}

function AddClientItem({ disabled, full, categories, signals, onAdd }: {
  disabled: boolean; full: boolean; categories: string[]; signals: string[];
  onAdd: (item: Pick<Row, 'label' | 'category' | 'auto_check_signal' | 'proof_required'>) => void;
}) {
  const [label, setLabel] = useState('');
  // No category is picked for them: a new item asks which one it is.
  const [category, setCategory] = useState('');
  const [signal, setSignal] = useState('none');
  const [proof, setProof] = useState(false);
  const labelId = useId();
  const categoryId = useId();
  const signalId = useId();
  const trimmed = label.trim();

  function submit() {
    if (disabled || !trimmed || !category) return;
    onAdd({ label: trimmed, category, auto_check_signal: signal, proof_required: proof });
    setLabel('');
    setCategory('');
    setSignal('none');
    setProof(false);
  }
  function onKeyDown(event: KeyboardEvent<HTMLInputElement>) {
    if (event.key === 'Enter') { event.preventDefault(); submit(); }
  }

  return (
    <div role="group" aria-label="Add a client item" className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50/60 p-3">
      <h4 className="text-sm font-semibold text-neutral-900">Add an item for this client</h4>
      {full && <p className="text-sm text-neutral-700">A client checklist holds up to {MAX_ITEMS} items. Remove one to add another.</p>}
      <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
        <div className="min-w-0 space-y-1.5 sm:col-span-2 lg:col-span-1">
          <label htmlFor={labelId} className="text-sm font-medium text-neutral-900">Item name</label>
          <input id={labelId} value={label} maxLength={CHECKLIST_LABEL_MAX_LENGTH} disabled={disabled} placeholder="401(k) remittance" className={control}
            onChange={(event) => setLabel(event.target.value)} onKeyDown={onKeyDown} />
        </div>
        <div className="min-w-0 space-y-1.5">
          <label htmlFor={categoryId} className="text-sm font-medium text-neutral-900">Category</label>
          <select id={categoryId} value={category} disabled={disabled} className={control} onChange={(event) => setCategory(event.target.value)}>
            <option value="" disabled>Choose a category</option>
            {categories.map((value) => <option key={value} value={value}>{categoryLabel(value)}</option>)}
          </select>
        </div>
        <div className="min-w-0 space-y-1.5">
          <label htmlFor={signalId} className="text-sm font-medium text-neutral-900">Status hint</label>
          <select id={signalId} value={signal} disabled={disabled} className={control} onChange={(event) => setSignal(event.target.value)}>
            {signals.map((value) => <option key={value} value={value}>{signalLabel(value)}</option>)}
          </select>
        </div>
        <label className="flex min-h-11 cursor-pointer items-center gap-2 self-end text-sm font-medium text-neutral-900 sm:min-h-10">
          <input type="checkbox" checked={proof} disabled={disabled} className="h-5 w-5 accent-primary-700" onChange={(event) => setProof(event.target.checked)} />
          Proof required
        </label>
      </div>
      <Button type="button" variant="outline" disabled={disabled || !trimmed || !category} onClick={submit}>
        <Plus aria-hidden="true" className="mr-1 h-4 w-4" />Add item
      </Button>
    </div>
  );
}
