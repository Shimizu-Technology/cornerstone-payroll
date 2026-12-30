import { useCallback, useEffect, useId, useRef, useState, type KeyboardEvent } from 'react';
import { Link } from 'react-router';
import { Archive, ArrowDown, ArrowUp, Info, Plus, Undo2 } from 'lucide-react';
import { BODY_CELL, STICKY_CORNER_CELL, STICKY_HEADER_CELL, STICKY_ROW_HEADER } from '@/components/platform/layered/stickyTable';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Table, TableBody, TableHeader, TableRow } from '@/components/ui/table';
import { useCompany } from '@/contexts/CompanyContext';
import { isTestWorkspaceCompany } from '@/lib/company-write-access';
import { FIRM_DEFAULTS_TAB, companyCloseoutChecklistPath } from '@/lib/routes';
import { readSessionDraft, writeSessionDraft } from '@/lib/session-draft';
import { cn, formatGuamDateTime } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  CHECKLIST_LABEL_MAX_LENGTH, CORE_STEP_LABELS, MAX_FIRM_TEMPLATES, categoryLabel, closeoutChecklistsApi, newFirmItemKey, signalLabel,
  type ChecklistCategory, type AutoCheckSignal, type CoreStepKey, type CoreStepSettings, type CustomItemTemplate, type OrganizationChecklistDefaults,
} from '@/services/closeout-checklists';
import type { OrganizationPanelProps } from './access';

const DRAFT_PREFIX = 'firm-checklist-draft:';
const CORE_KEYS: CoreStepKey[] = ['prep_tax_checks', 'drop_tax_checks', 'prep_payroll_checks', 'deliver_payroll_checks'];

type CoreDraft = Record<CoreStepKey, CoreStepSettings>;
interface Draft { core: CoreDraft; templates: CustomItemTemplate[] }
/** Pending archives ride along, so a reload keeps the Undo list until the save. */
interface StoredDraft extends Draft { base: string | null; archived?: CustomItemTemplate[] }

const storageKey = (userId: number, organizationId: number) => `${DRAFT_PREFIX}${userId}:${organizationId}`;
const same = (left: unknown, right: unknown) => JSON.stringify(left) === JSON.stringify(right);
const control = 'block min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 text-base disabled:bg-neutral-100 disabled:text-neutral-600 focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 sm:min-h-10 sm:text-sm';

function coreFrom(data: OrganizationChecklistDefaults): CoreDraft {
  const resolved = Object.fromEntries(data.resolved_core_steps.map((step) => [step.step_key, step]));
  return Object.fromEntries(CORE_KEYS.map((key) => {
    const step = resolved[key] ?? data.platform_core_step_defaults[key];
    return [key, { enabled: step.enabled, due_offset_days_from_payday: step.due_offset_days_from_payday, proof_required: step.proof_required }];
  })) as CoreDraft;
}

/** Only the settings that differ from the platform's, so an untouched step keeps following the platform. */
/**
 * The stored defaults after this edit. Settings the user didn't touch keep exactly what is stored (even
 * one that happens to equal the platform value); an edited setting is stored only when it differs from
 * the platform, so it otherwise goes back to following the platform.
 */
function storedCore(draft: CoreDraft, initial: CoreDraft, data: OrganizationChecklistDefaults) {
  const result: OrganizationChecklistDefaults['core_step_defaults'] = {};
  for (const key of CORE_KEYS) {
    const step: Partial<CoreStepSettings> = { ...data.core_step_defaults[key] };
    for (const name of Object.keys(draft[key]) as Array<keyof CoreStepSettings>) {
      if (draft[key][name] === initial[key][name]) continue;
      if (draft[key][name] === data.platform_core_step_defaults[key][name]) delete step[name];
      else (step as Record<string, unknown>)[name] = draft[key][name];
    }
    if (Object.keys(step).length) result[key] = step;
  }
  return result;
}

function failureMessage(problem: unknown, action: 'load' | 'save'): string {
  if (problem instanceof ApiError) {
    const data = problem.data && typeof problem.data === 'object' ? problem.data as Record<string, unknown> : {};
    if (problem.status === 401) return 'Your sign-in has ended. Sign in again, then try again.';
    if (problem.status === 403 && data.code === 'contained_company_restricted') {
      return 'A demo or practice company is selected, so organization changes are turned off. Switch to a live client, then try again.';
    }
    if (problem.status === 403) return action === 'load' ? 'The payday checklist isn’t available to your login.' : `${problem.message || 'Your login can’t change these defaults.'} Nothing was saved.`;
    if (problem.status === 429) return 'Too many tries in a short time. Wait a minute, then try again.';
    if (problem.status === 503) {
      return `${problem.message || 'Payroll is briefly paused for maintenance.'}${action === 'save' ? ' Nothing was saved.' : ''} Try again in a few minutes.`;
    }
    if (action === 'save' && problem.status === 422) return `${problem.message} Nothing was saved.`;
  }
  return action === 'load' ? 'The payday checklist could not be loaded. Check your connection and try again.'
    : 'Payroll couldn’t confirm whether the defaults saved. Reload them to see where they stand before trying again.';
}

export function ChecklistDefaultsPanel({ access }: OrganizationPanelProps) {
  const { organizationId } = access;
  const { activeCompany } = useCompany();
  const [data, setData] = useState<OrganizationChecklistDefaults>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [saved, setSaved] = useState<string>();
  // Each save remounts the editor, so a save that changed nothing still starts a fresh draft.
  const [saves, setSaves] = useState(0);
  const liveCompany = activeCompany && activeCompany.organization_id === organizationId && !activeCompany.demo && !isTestWorkspaceCompany(activeCompany)
    ? activeCompany : null;

  useEffect(() => {
    if (!access.canReadFirmDefaults) return;
    const controller = new AbortController();
    closeoutChecklistsApi.getOrganization(organizationId, controller.signal).then(
      (next) => { if (!controller.signal.aborted) setData(next); },
      (problem: unknown) => { if (!controller.signal.aborted) setLoadError(failureMessage(problem, 'load')); },
    );
    return () => controller.abort();
  }, [access.canReadFirmDefaults, organizationId, attempt]);

  const reload = useCallback(() => {
    setData(undefined);
    setLoadError(undefined);
    setSaved(undefined);
    setAttempt((value) => value + 1);
  }, []);

  const companyLink = liveCompany && (
    <Link className="inline-flex min-h-11 items-center font-medium text-primary-800 underline underline-offset-4 sm:min-h-0" to={companyCloseoutChecklistPath(liveCompany.id)}>
      Open {liveCompany.name}’s payday checklist
    </Link>
  );

  if (!access.canReadFirmDefaults) {
    return (
      <Alert tone="info" className="flex gap-3">
        <Info aria-hidden="true" className="mt-1 h-4 w-4 flex-none" />
        <div className="min-w-0 space-y-1">
          <p>{access.role === 'admin'
            ? 'The payday checklist applies to every client, so only organization admins and platform administrators can see and change it. Each client’s own checklist, including its changes to firm items, is on its payday checklist page.'
            : 'Only organization admins and platform administrators can see and change the payday checklist.'}</p>
          {companyLink && <p>{companyLink}.</p>}
        </div>
      </Alert>
    );
  }
  if (loadError) return <div className="space-y-3"><Alert tone="error" role="alert">{loadError}</Alert><Button variant="outline" onClick={reload}>Try again</Button></div>;
  if (!data) return <WorkspaceLoader label="Loading payday checklist" />;

  const { generation } = data;
  return (
    <div className="space-y-5">
      <div className="space-y-2 text-sm leading-6 text-neutral-700">
        <p>
          This checklist includes the four core steps and the firm’s own steps. Clients can rename or turn off steps and add their own.
          Once checklists are on, new or changed steps show up on pay runs you commit after you save. Earlier checklists keep their steps.
        </p>
        <p className="flex flex-wrap gap-x-4 gap-y-1">
          {companyLink}
          <Link className="inline-flex min-h-11 items-center font-medium text-primary-800 underline underline-offset-4 sm:min-h-0" to={`?tab=${FIRM_DEFAULTS_TAB}`}>Firm defaults</Link>
        </p>
      </div>
      {!generation.firm_ops_permitted ? (
        <Alert tone="info">Firm Operations isn’t in the organization’s package, so pay runs don’t get a payday checklist yet. You can still prepare these defaults; a platform administrator can add Firm Operations under Organization package.</Alert>
      ) : !generation.firm_ops_switch_on ? (
        <Alert tone="info" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
          <span>Payday checklists are off. Turn on Firm Operations to add this checklist to the next pay run you commit.</span>
          <Link className="inline-flex min-h-11 items-center font-medium text-primary-800 underline underline-offset-4 sm:min-h-0" to="?tab=switches">Open organization switches</Link>
        </Alert>
      ) : <p className="text-sm font-medium text-success-800">Payday checklists are on.</p>}
      {/* Remounts when access changes too: read only never shows a saved draft, and the draft comes back with access. */}
      <ChecklistDefaultsEditor key={`${data.updated_at ?? 'new'}:${access.canManageFirmDefaults}:${saves}`} data={data} canManage={access.canManageFirmDefaults} userId={access.userId}
        organizationId={organizationId} lockedReason={access.lock?.kind === 'contained' ? 'To change these defaults, switch to a live client first.' : null}
        onSaved={(next) => { setData(next); setSaves((count) => count + 1); setSaved('Payday checklist saved. Pay runs committed from now on use it; pay runs that already have a checklist keep theirs.'); }} />
      {/* Below the editor, beside the Save button the person just pressed. */}
      {saved && <Alert tone="success" role="status">{saved}</Alert>}
    </div>
  );
}

function ChecklistDefaultsEditor({ data, canManage, userId, organizationId, lockedReason, onSaved }: {
  data: OrganizationChecklistDefaults; canManage: boolean; userId: number; organizationId: number; lockedReason: string | null;
  onSaved: (data: OrganizationChecklistDefaults) => void;
}) {
  const key = storageKey(userId, organizationId);
  const [initial] = useState<Draft>(() => ({ core: coreFrom(data), templates: data.custom_item_templates }));
  const [restored] = useState(() => (canManage ? readSessionDraft<StoredDraft>(key) : null));
  const [draft, setDraft] = useState<Draft>(() => (restored ? { core: restored.core, templates: restored.templates } : initial));
  const [archived, setArchived] = useState<CustomItemTemplate[]>(restored?.archived ?? []);
  const [restoredNotice, setRestoredNotice] = useState(Boolean(restored));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string>();
  const savedDraft = useRef(false);
  const mounted = useRef(true);
  useEffect(() => { mounted.current = true; return () => { mounted.current = false; }; }, []);
  const coreCaption = useId();
  const itemsCaption = useId();

  const coreChanged = !same(draft.core, initial.core);
  const templatesChanged = !same(draft.templates, initial.templates);
  const edited = coreChanged || templatesChanged;
  const labelErrors = draft.templates.map((template) => (template.label.trim().length < 1 || template.label.trim().length > CHECKLIST_LABEL_MAX_LENGTH
    ? `Give this item a name of 1 to ${CHECKLIST_LABEL_MAX_LENGTH} characters.` : null));
  const valid = !labelErrors.some(Boolean);
  const editable = canManage && !saving;

  useEffect(() => {
    if (savedDraft.current || !canManage) return;
    writeSessionDraft<StoredDraft>(key, edited ? { ...draft, archived, base: data.updated_at } : null);
  }, [archived, canManage, data.updated_at, draft, edited, key]);

  function setCore(step: CoreStepKey, change: Partial<CoreStepSettings>) {
    setDraft((current) => ({ ...current, core: { ...current.core, [step]: { ...current.core[step], ...change } } }));
    setError(undefined);
  }
  function setTemplate(index: number, change: Partial<CustomItemTemplate>) {
    setDraft((current) => ({ ...current, templates: current.templates.map((template, at) => (at === index ? { ...template, ...change } : template)) }));
    setError(undefined);
  }
  function move(index: number, by: -1 | 1) {
    setDraft((current) => {
      const templates = [...current.templates];
      const [item] = templates.splice(index, 1);
      templates.splice(index + by, 0, item);
      return { ...current, templates };
    });
  }
  function archive(index: number) {
    setArchived((current) => [...current, draft.templates[index]]);
    setDraft((current) => ({ ...current, templates: current.templates.filter((_, at) => at !== index) }));
  }
  function restore(template: CustomItemTemplate) {
    if (draft.templates.length >= MAX_FIRM_TEMPLATES) return;
    setArchived((current) => current.filter((item) => item.item_key !== template.item_key));
    setDraft((current) => ({ ...current, templates: [...current.templates, template] }));
  }
  function add(template: Omit<CustomItemTemplate, 'item_key'>) {
    setDraft((current) => ({
      ...current,
      templates: [...current.templates, { ...template, item_key: newFirmItemKey(template.label, [...current.templates, ...archived].map((item) => item.item_key)) }],
    }));
    setError(undefined);
  }
  function discard() {
    writeSessionDraft(key, null);
    setDraft(initial);
    setArchived([]);
    setRestoredNotice(false);
    setError(undefined);
  }

  async function save() {
    if (!edited || !valid || saving) return;
    setSaving(true);
    setError(undefined);
    try {
      const next = await closeoutChecklistsApi.updateOrganization(organizationId, {
        ...(coreChanged ? { core_step_defaults: storedCore(draft.core, initial.core, data) } : {}),
        ...(templatesChanged ? { custom_item_templates: draft.templates.map((template) => ({ ...template, label: template.label.trim() })) } : {}),
      });
      if (!mounted.current) return;
      savedDraft.current = true;
      writeSessionDraft(key, null);
      onSaved(next);
    } catch (problem) {
      if (mounted.current) setError(failureMessage(problem, 'save'));
    } finally {
      if (mounted.current) setSaving(false);
    }
  }

  return (
    <div className="space-y-5">
      {restoredNotice && (
        <Alert tone={restored?.base === data.updated_at ? 'info' : 'warning'} className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{restored?.base === data.updated_at ? 'We kept your unsaved changes from before.' : 'We kept your unsaved changes, but someone changed these defaults since. Check them before saving.'}</span>
          <Button type="button" variant="ghost" size="sm" disabled={saving} onClick={discard}>Discard them</Button>
        </Alert>
      )}
      {!canManage && lockedReason && <Alert tone="info">{lockedReason}</Alert>}

      <Card>
        <CardHeader><CardTitle>Core steps</CardTitle></CardHeader>
        <CardContent className="space-y-3">
          <p id={coreCaption} className="text-sm text-neutral-600">Due dates count days from payday (negative means before payday). A client’s own step settings override these.</p>
          <Table aria-describedby={coreCaption} containerClassName="max-h-[24rem] rounded-xl border border-neutral-200">
            <TableHeader>
              <TableRow className="hover:bg-transparent">
                <th scope="col" className={STICKY_CORNER_CELL}>Step</th>
                {['Included', 'Due (days from payday)', 'Proof required', 'Source'].map((label) => <th key={label} scope="col" className={STICKY_HEADER_CELL}>{label}</th>)}
              </TableRow>
            </TableHeader>
            <TableBody>
              {CORE_KEYS.map((step) => {
                const settings = draft.core[step];
                const fromFirm = !same(settings, data.platform_core_step_defaults[step]);
                const label = CORE_STEP_LABELS[step];
                return (
                  <TableRow key={step} className="bg-white">
                    <th scope="row" className={cn(STICKY_ROW_HEADER, 'min-w-[9rem] whitespace-normal')}>{label}</th>
                    <td className={BODY_CELL}>
                      {canManage
                        ? <input type="checkbox" aria-label={`Include ${label}`} checked={settings.enabled} disabled={!editable} className="h-5 w-5 accent-primary-700"
                          onChange={(event) => setCore(step, { enabled: event.target.checked })} />
                        : settings.enabled ? 'Yes' : 'No'}
                    </td>
                    <td className={BODY_CELL}>
                      {canManage
                        ? <select aria-label={`Due days from payday for ${label}`} disabled={!editable} className={cn(control, 'w-28')}
                          value={settings.due_offset_days_from_payday} onChange={(event) => setCore(step, { due_offset_days_from_payday: Number(event.target.value) })}>
                          {Array.from({ length: data.catalog.due_offset_range[1] - data.catalog.due_offset_range[0] + 1 }, (_, index) => data.catalog.due_offset_range[0] + index)
                            .map((days) => <option key={days} value={days}>{days === 0 ? 'Payday' : days > 0 ? `+${days}` : String(days)}</option>)}
                        </select>
                        : settings.due_offset_days_from_payday === 0 ? 'Payday'
                          : settings.due_offset_days_from_payday > 0 ? `+${settings.due_offset_days_from_payday}` : settings.due_offset_days_from_payday}
                    </td>
                    <td className={BODY_CELL}>
                      {canManage
                        ? <input type="checkbox" aria-label={`Proof required for ${label}`} checked={settings.proof_required} disabled={!editable} className="h-5 w-5 accent-primary-700"
                          onChange={(event) => setCore(step, { proof_required: event.target.checked })} />
                        : settings.proof_required ? 'Yes' : 'No'}
                    </td>
                    <td className={BODY_CELL}><Badge variant={fromFirm ? 'info' : 'default'}>{fromFirm ? 'Firm default' : 'Platform default'}</Badge></td>
                  </TableRow>
                );
              })}
            </TableBody>
          </Table>
        </CardContent>
      </Card>

      <Card>
        <CardHeader><CardTitle>Firm custom items</CardTitle></CardHeader>
        <CardContent className="space-y-3">
          <p id={itemsCaption} className="text-sm text-neutral-600">
            Added to each committed pay run after the core steps, in this order. A status hint only shows what the records say; it never checks an item off.
          </p>
          {draft.templates.length === 0
            ? <div className="rounded-xl border border-dashed border-neutral-300 p-6 text-center text-sm text-neutral-700">
              No firm items yet. {canManage ? 'Add one below, for example “Confirm EFTPS deposit”.' : 'An organization admin can add them.'}
            </div>
            : <Table aria-describedby={itemsCaption} containerClassName="max-h-[30rem] rounded-xl border border-neutral-200">
              <TableHeader>
                <TableRow className="hover:bg-transparent">
                  <th scope="col" className={STICKY_CORNER_CELL}>Item</th>
                  {['Category', 'On new pay runs', 'Status hint', 'Proof required', ...(canManage ? ['Order and archive'] : [])].map((label) => (
                    <th key={label} scope="col" className={STICKY_HEADER_CELL}>{label}</th>
                  ))}
                </TableRow>
              </TableHeader>
              <TableBody>
                {draft.templates.map((template, index) => (
                  <TableRow key={template.item_key} className="bg-white">
                    <th scope="row" className={cn(STICKY_ROW_HEADER, 'min-w-[11rem] max-w-[14rem] whitespace-normal sm:max-w-[20rem]')}>
                      {canManage ? (
                        <>
                          <input aria-label={`Name of firm item ${index + 1}`} value={template.label} maxLength={CHECKLIST_LABEL_MAX_LENGTH} disabled={!editable}
                            aria-invalid={labelErrors[index] ? true : undefined} className={control} onChange={(event) => setTemplate(index, { label: event.target.value })} />
                          {labelErrors[index] && <p role="alert" className="mt-1 text-xs font-medium text-danger-700">{labelErrors[index]}</p>}
                        </>
                      ) : <span className="break-words">{template.label}</span>}
                    </th>
                    <td className={BODY_CELL}>
                      {canManage
                        ? <select aria-label={`Category for ${template.label || `item ${index + 1}`}`} disabled={!editable} className={cn(control, 'min-w-[11rem]')} value={template.category}
                          onChange={(event) => setTemplate(index, { category: event.target.value as ChecklistCategory })}>
                          {data.catalog.categories.map((category) => <option key={category} value={category}>{categoryLabel(category)}</option>)}
                        </select>
                        : categoryLabel(template.category)}
                    </td>
                    <td className={BODY_CELL}>
                      {canManage
                        ? <input type="checkbox" aria-label={`Add ${template.label || `item ${index + 1}`} to new pay runs`} checked={template.default_enabled} disabled={!editable}
                          className="h-5 w-5 accent-primary-700" onChange={(event) => setTemplate(index, { default_enabled: event.target.checked })} />
                        : template.default_enabled ? 'Yes' : 'Off by default'}
                    </td>
                    <td className={BODY_CELL}>
                      {canManage
                        ? <select aria-label={`Status hint for ${template.label || `item ${index + 1}`}`} disabled={!editable} className={cn(control, 'min-w-[13rem]')} value={template.auto_check_signal}
                          onChange={(event) => setTemplate(index, { auto_check_signal: event.target.value as AutoCheckSignal })}>
                          {data.catalog.auto_check_signals.map((signal) => <option key={signal} value={signal}>{signalLabel(signal)}</option>)}
                        </select>
                        : signalLabel(template.auto_check_signal)}
                    </td>
                    <td className={BODY_CELL}>
                      {canManage
                        ? <input type="checkbox" aria-label={`Proof required for ${template.label || `item ${index + 1}`}`} checked={template.proof_required} disabled={!editable}
                          className="h-5 w-5 accent-primary-700" onChange={(event) => setTemplate(index, { proof_required: event.target.checked })} />
                        : template.proof_required ? 'Yes' : 'No'}
                    </td>
                    {canManage && (
                      <td className={cn(BODY_CELL, 'whitespace-nowrap')}>
                        <div className="flex gap-1">
                          <Button type="button" variant="ghost" size="sm" aria-label={`Move ${template.label || `item ${index + 1}`} up`} disabled={!editable || index === 0} onClick={() => move(index, -1)}>
                            <ArrowUp aria-hidden="true" className="h-4 w-4" />
                          </Button>
                          <Button type="button" variant="ghost" size="sm" aria-label={`Move ${template.label || `item ${index + 1}`} down`} disabled={!editable || index === draft.templates.length - 1} onClick={() => move(index, 1)}>
                            <ArrowDown aria-hidden="true" className="h-4 w-4" />
                          </Button>
                          <Button type="button" variant="ghost" size="sm" aria-label={`Archive ${template.label || `item ${index + 1}`}`} disabled={!editable} onClick={() => archive(index)}>
                            <Archive aria-hidden="true" className="h-4 w-4" />
                          </Button>
                        </div>
                      </td>
                    )}
                  </TableRow>
                ))}
              </TableBody>
            </Table>}
          {archived.length > 0 && (
            <div className="space-y-1 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-700">
              <p>Archived when you save: new pay runs and client checklists stop getting these. Pay runs that already have them keep them.</p>
              {draft.templates.length >= MAX_FIRM_TEMPLATES && (
                <p className="font-medium">The firm checklist is full ({MAX_FIRM_TEMPLATES} items). Archive another item to undo one of these.</p>
              )}
              <ul className="space-y-1">
                {archived.map((template) => (
                  <li key={template.item_key} className="flex flex-wrap items-center gap-2">
                    <span className="break-words font-medium">{template.label}</span>
                    <Button type="button" variant="ghost" size="sm" disabled={saving || draft.templates.length >= MAX_FIRM_TEMPLATES} aria-label={`Undo archiving ${template.label || template.item_key}`} onClick={() => restore(template)}>
                      <Undo2 aria-hidden="true" className="mr-1 h-4 w-4" />Undo
                    </Button>
                  </li>
                ))}
              </ul>
            </div>
          )}
          {canManage && <AddFirmItem disabled={!editable || draft.templates.length >= MAX_FIRM_TEMPLATES} full={draft.templates.length >= MAX_FIRM_TEMPLATES}
            categories={data.catalog.categories} signals={data.catalog.auto_check_signals} onAdd={add} />}
        </CardContent>
      </Card>

      {canManage && (
        <div className="space-y-3">
          <div className="flex flex-col gap-2 sm:flex-row">
            <Button type="button" loading={saving} loadingLabel="Saving…" disabled={!edited || !valid} onClick={() => void save()}>Save checklist defaults</Button>
            <Button type="button" variant="outline" disabled={saving || !edited} onClick={discard}>Discard changes</Button>
          </div>
          {error && <Alert tone="error" role="alert">{error}</Alert>}
          {data.updated_at && <p className="text-sm text-neutral-600">Last changed {formatGuamDateTime(data.updated_at, { second: undefined })}{data.updated_by_name ? ` by ${data.updated_by_name}` : ''} (Guam time, ChST).</p>}
        </div>
      )}
    </div>
  );
}

function AddFirmItem({ disabled, full, categories, signals, onAdd }: {
  disabled: boolean; full: boolean; categories: ChecklistCategory[]; signals: AutoCheckSignal[];
  onAdd: (template: Omit<CustomItemTemplate, 'item_key'>) => void;
}) {
  const [label, setLabel] = useState('');
  // No category is picked for them: a new item asks which one it is.
  const [category, setCategory] = useState<ChecklistCategory | ''>('');
  const [signal, setSignal] = useState<AutoCheckSignal>('none');
  const [proof, setProof] = useState(false);
  const labelId = useId();
  const categoryId = useId();
  const signalId = useId();
  const trimmed = label.trim();

  function submit() {
    if (disabled || !trimmed || !category || trimmed.length > CHECKLIST_LABEL_MAX_LENGTH) return;
    onAdd({ label: trimmed, category, default_enabled: true, auto_check_signal: signal, proof_required: proof });
    setLabel('');
    setCategory('');
    setSignal('none');
    setProof(false);
  }
  function onKeyDown(event: KeyboardEvent<HTMLInputElement>) {
    if (event.key === 'Enter') { event.preventDefault(); submit(); }
  }

  return (
    <div role="group" aria-label="Add a firm item" className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50/60 p-3">
      <h4 className="text-sm font-semibold text-neutral-900">Add a firm item</h4>
      {full && <p className="text-sm text-neutral-700">The firm checklist holds up to {MAX_FIRM_TEMPLATES} items. Archive one to add another.</p>}
      <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
        <div className="min-w-0 space-y-1.5 sm:col-span-2 lg:col-span-1">
          <label htmlFor={labelId} className="text-sm font-medium text-neutral-900">Item name</label>
          <input id={labelId} value={label} maxLength={CHECKLIST_LABEL_MAX_LENGTH} disabled={disabled} placeholder="Confirm EFTPS deposit" className={control}
            onChange={(event) => setLabel(event.target.value)} onKeyDown={onKeyDown} />
        </div>
        <div className="min-w-0 space-y-1.5">
          <label htmlFor={categoryId} className="text-sm font-medium text-neutral-900">Category</label>
          <select id={categoryId} value={category} disabled={disabled} className={control} onChange={(event) => setCategory(event.target.value as ChecklistCategory)}>
            <option value="" disabled>Choose a category</option>
            {categories.map((value) => <option key={value} value={value}>{categoryLabel(value)}</option>)}
          </select>
        </div>
        <div className="min-w-0 space-y-1.5">
          <label htmlFor={signalId} className="text-sm font-medium text-neutral-900">Status hint</label>
          <select id={signalId} value={signal} disabled={disabled} className={control} onChange={(event) => setSignal(event.target.value as AutoCheckSignal)}>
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
