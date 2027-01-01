import { useCallback, useEffect, useId, useMemo, useRef, useState, type FormEvent, type KeyboardEvent, type ReactNode, type RefObject } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ArrowLeft, Plus, Search } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { Textarea } from '@/components/ui/textarea';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { useFeedback } from '@/components/ui/action-feedback';
import { PayeePicker, type PickedPayee } from '@/components/checks/PayeePicker';
import {
  MONTH_NAMES,
  PAYMENT_TYPES,
  PERIOD_KINDS,
  PERIOD_KIND_LABELS,
  MEMO_TOKENS,
  defaultTemplatePeriod,
  memoPatternProblem,
  defaultTypeName,
  paymentTypeName,
  renderMemoPattern,
} from '@/components/checks/savedPayeeLabels';
import { useCompany } from '@/contexts/CompanyContext';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { useGuamToday } from '@/lib/useGuamToday';
import { cn, formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  checkPayeesApi,
  checkPaymentTemplatesApi,
  savedPayeeError,
  stalePayeeFromError,
  staleTemplateFromError,
  type CheckPayee,
  type CheckPaymentTemplate,
  type CheckPaymentTemplateInput,
  type CheckPayeeInput,
  type SavedPayeeError,
  type TemplatePeriodKind,
} from '@/services/check-payees';
import type { NonEmployeeCheckType } from '@/types';
import { useWriteGate, type WriteGate } from './savedPayeesWriteGate';

const VIEWS = ['payees', 'templates'] as const;
type View = (typeof VIEWS)[number];
type Lists = { payees: CheckPayee[]; templates: CheckPaymentTemplate[] };

const REFRESH_MS = 30_000;
/** Matches the menu entry, so the page someone opens has the name they chose. */
const PAGE_TITLE = 'Saved payees & templates';
const MEMO_MAX = 200;
const templateCountText = (count: number) => (count === 1 ? '1 template' : `${count} templates`);
const nameKey = (text: string) => text.replace(/\s+/g, ' ').trim().toLowerCase();

/** Which form field a server validation message belongs to, from its leading words. */
function fieldFor(message: string): string {
  if (/^Name\b/.test(message)) return 'name';
  if (/^Memo pattern\b/.test(message)) return 'memo_pattern';
  if (/^(Check payee|Payee)\b/.test(message)) return 'check_payee';
  if (/^Check type\b/.test(message)) return 'check_type';
  if (/^Default check type\b/.test(message)) return 'default_check_type';
  if (/^Payment period type\b/.test(message)) return 'payment_period_type';
  if (/^Default description\b/.test(message)) return 'default_description';
  return 'base';
}

function fieldErrors(problem: SavedPayeeError | null): Record<string, string> {
  if (!problem) return {};
  const fields: Record<string, string[]> = {};
  for (const message of problem.validation) (fields[fieldFor(message)] ??= []).push(message);
  return Object.fromEntries(Object.entries(fields).map(([field, messages]) => [field, messages.join(' ')]));
}

/** A refusal shown in place: the message, and a refresh button when the list is out of date. */
function Refusal({ problem, onRefresh, refreshing = false, fieldsShown = [], focusKey = 0 }: {
  problem: SavedPayeeError | null;
  onRefresh: () => void;
  refreshing?: boolean;
  fieldsShown?: string[];
  /** Bumped to move focus to the message, e.g. after a stale-edit conflict, where the Save button that had focus is held or gone. */
  focusKey?: number;
}) {
  const box = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (focusKey > 0) box.current?.focus();
  }, [focusKey]);
  if (!problem) return null;
  const leftover = problem.validation.length
    ? problem.validation.filter((message) => !fieldsShown.includes(fieldFor(message)))
    : [problem.message];
  if (leftover.length === 0) return null;
  return (
    <div ref={box} tabIndex={-1} role="alert" className="flex flex-wrap items-center gap-x-3 gap-y-2 rounded-xl border border-danger-200 bg-danger-50 px-3 py-2 text-sm text-danger-800 focus:outline-none focus-visible:ring-2 focus-visible:ring-danger-300">
      <span className="min-w-0 flex-1">{leftover.join(' ')}</span>
      {problem.needsRefresh && (
        <Button type="button" variant="outline" loading={refreshing} onClick={onRefresh}>Refresh</Button>
      )}
    </div>
  );
}

/** Another client is another page: nothing (a form, a pending check, lost access) carries over. */
export function SavedPayeesTemplates() {
  const { activeCompanyId } = useCompany();
  return <SavedPayeesPage key={activeCompanyId ?? 'none'} />;
}

/** Puts a saved record into the list it belongs to, never letting an older version overwrite a newer one. */
function upsert<T extends { id: number; lock_version: number }>(items: T[], record: T): T[] {
  return items.some((item) => item.id === record.id)
    ? items.map((item) => (item.id === record.id ? (record.lock_version >= item.lock_version ? record : item) : item))
    : [...items, record];
}

/** Reconciles a freshly loaded list against what is already shown so an older reload never rolls back a newer version. */
function mergeByVersion<T extends { id: number; lock_version: number }>(fetched: T[], current: T[] | undefined): T[] {
  if (!current) return fetched;
  const byId = new Map(current.map((item) => [item.id, item]));
  return fetched.map((incoming) => {
    const existing = byId.get(incoming.id);
    return existing && incoming.lock_version < existing.lock_version ? existing : incoming;
  });
}

function templateMatchesQuery(template: CheckPaymentTemplate, queryKey: string): boolean {
  if (!queryKey) return true;
  return [template.name, template.payee_name, template.memo_pattern ?? '', template.default_description ?? '']
    .some((text) => nameKey(text).includes(queryKey));
}

function SavedPayeesPage() {
  const { activeCompanyId } = useCompany();
  const [searchParams, setSearchParams] = useSearchParams();
  const view: View = searchParams.get('view') === 'templates' ? 'templates' : 'payees';
  const [query, setQuery] = useState('');
  const [showInactive, setShowInactive] = useState(false);
  const [payeeFilter, setPayeeFilter] = useState<number | null>(null);
  const [lists, setLists] = useState<Lists | null>(null);
  const publishedListsRef = useRef<Lists | null>(null);
  publishedListsRef.current = lists;
  const queryRef = useRef(query);
  queryRef.current = query;
  const [loadError, setLoadError] = useState<string | null>(null);
  const [rowProblems, setRowProblems] = useState<Record<string, SavedPayeeError>>({});
  // Rows with a deactivate or reactivate whose response was lost, so a later refusal never claims nothing was saved.
  const unconfirmedRowsRef = useRef(new Set<string>());
  // Rows with a deactivate or reactivate in flight. Each row tracks its own, so a second row's action never re-enables the first.
  const [pendingRows, setPendingRows] = useState<ReadonlySet<string>>(() => new Set());
  const pendingRef = useRef(new Set<string>());
  const [payeeDialog, setPayeeDialog] = useState<CheckPayee | 'new' | null>(null);
  const [templateDialog, setTemplateDialog] = useState<CheckPaymentTemplate | 'new' | null>(null);
  const [confirming, setConfirming] = useState<{ kind: 'payee'; record: CheckPayee } | { kind: 'template'; record: CheckPaymentTemplate } | null>(null);
  const [highlight, setHighlight] = useState<string | null>(null);
  const { notify } = useFeedback();
  const loadSeq = useRef(0);
  // The control that opened a form dialog; focus goes back to it when the dialog closes.
  const returnFocus = useRef<HTMLElement | null>(null);
  // Where focus goes when the deactivate confirmation closes: its opener, unless "Show the template" chose the Templates tab.
  const confirmReturnFocus = useRef<HTMLElement | null>(null);
  const [gate, gateState] = useWriteGate();
  const dialogOpen = Boolean(payeeDialog || templateDialog || confirming);
  const dialogOpenRef = useRef(dialogOpen);
  dialogOpenRef.current = dialogOpen;

  /**
   * Loads both lists. Each request reports its access to the gate on its own,
   * and this waits for both to settle before it resolves or rejects. Resolves
   * with what came back, even when a newer load has replaced it on the page.
   */
  const fetchLists = useCallback(async ({ signal }: { signal?: AbortSignal } = {}): Promise<Lists> => {
    const seq = ++loadSeq.current;
    const mark = gate.mark();
    const [payees, templates] = await Promise.allSettled([
      gate.track(checkPayeesApi.list({ includeInactive: true, signal })),
      gate.track(checkPaymentTemplatesApi.list({ includeInactive: true, signal })),
    ]);
    if (payees.status === 'rejected') throw payees.reason;
    if (templates.status === 'rejected') throw templates.reason;
    if (payees.value.can_manage && templates.value.can_manage) gate.restore(mark, dialogOpenRef.current);
    const fetched = { payees: payees.value.check_payees, templates: templates.value.check_payment_templates };
    if (seq !== loadSeq.current) return fetched;
    setLists((current) => {
      const mergedTemplates = mergeByVersion(fetched.templates, current?.templates);
      const mergedPayees = mergeByVersion(fetched.payees, current?.payees);
      if (current) {
        const prevPayees = new Map(current.payees.map((item) => [item.id, item.lock_version]));
        for (const item of mergedPayees) {
          const prevVersion = prevPayees.get(item.id);
          if (prevVersion !== undefined && item.lock_version > prevVersion) {
            unconfirmedRowsRef.current.delete(`payee-${item.id}`);
          }
        }
        const prevTemplates = new Map(current.templates.map((item) => [item.id, item.lock_version]));
        for (const item of mergedTemplates) {
          const prevVersion = prevTemplates.get(item.id);
          if (prevVersion !== undefined && item.lock_version > prevVersion) {
            unconfirmedRowsRef.current.delete(`template-${item.id}`);
          }
        }
      }
      // On reloads, recalculate active_template_count from mergedTemplates so a kept
      // newer payee or template never leaves counts out of sync with the template list.
      const nextPayees = current
        ? (() => {
          const counts = new Map<number, number>();
          for (const item of mergedTemplates) {
            if (item.active) counts.set(item.check_payee_id, (counts.get(item.check_payee_id) ?? 0) + 1);
          }
          return mergedPayees.map((payee) => ({ ...payee, active_template_count: counts.get(payee.id) ?? 0 }));
        })()
        : mergedPayees;
      const next = { payees: nextPayees, templates: mergedTemplates };
      publishedListsRef.current = next;
      return next;
    });
    setLoadError(null);
    return fetched;
  }, [gate]);

  const reload = useCallback(async () => {
    try {
      await fetchLists();
    } catch (err) {
      setLoadError(savedPayeeError(err, 'Saved payees could not be loaded.').message);
    }
  }, [fetchLists]);

  /** For a dialog's Refresh: the dialog shows a failure itself, so this throws instead of setting the page error. */
  const refreshFromDialog = useCallback(() => fetchLists(), [fetchLists]);

  useEffect(() => { void reload(); }, [reload]);

  // Keeps the lists current when someone else adds or changes a payee; never while a form is open.
  useLiveRefresh({ intervalMs: REFRESH_MS, onRefresh: async (signal) => { await fetchLists({ signal }); }, enabled: lists !== null, paused: dialogOpen, resetKey: activeCompanyId });

  const setView = (next: View) => {
    const params = new URLSearchParams(searchParams);
    if (next === 'templates') params.set('view', 'templates');
    else params.delete('view');
    setSearchParams(params, { replace: true });
  };

  const tabsId = useId();
  const tabRefs = useRef<Partial<Record<View, HTMLButtonElement | null>>>({});
  // Tabs pattern: arrows move between tabs (wrapping), Home and End go to the ends; the tab focused is shown.
  const onTabKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    const at = VIEWS.indexOf(view);
    const next = event.key === 'ArrowRight' ? VIEWS[(at + 1) % VIEWS.length]
      : event.key === 'ArrowLeft' ? VIEWS[(at - 1 + VIEWS.length) % VIEWS.length]
        : event.key === 'Home' ? VIEWS[0]
          : event.key === 'End' ? VIEWS[VIEWS.length - 1]
            : null;
    if (!next) return;
    event.preventDefault();
    setView(next);
    tabRefs.current[next]?.focus();
  };

  const key = nameKey(query);
  const payees = useMemo(() => (lists?.payees ?? [])
    .filter((payee) => showInactive || payee.active)
    .filter((payee) => !key || nameKey(payee.name).includes(key)), [lists, showInactive, key]);
  // The payee filter only applies while its payee is one of the choices shown; otherwise it reads "All payees".
  const payeeFilterOptions = useMemo(() => (lists?.payees ?? []).filter((payee) => showInactive || payee.active), [lists, showInactive]);
  const activePayeeFilter = payeeFilter && payeeFilterOptions.some((payee) => payee.id === payeeFilter) ? payeeFilter : null;
  const templates = useMemo(() => (lists?.templates ?? [])
    .filter((template) => showInactive || template.active)
    .filter((template) => !activePayeeFilter || template.check_payee_id === activePayeeFilter)
    .filter((template) => templateMatchesQuery(template, key)), [lists, showInactive, activePayeeFilter, key]);
  const templateGroups = useMemo(() => {
    const groups = new Map<number, { name: string; active: boolean; items: CheckPaymentTemplate[] }>();
    for (const template of templates) {
      const group = groups.get(template.check_payee_id) ?? { name: template.payee_name, active: template.payee_active, items: [] };
      group.items.push(template);
      groups.set(template.check_payee_id, group);
    }
    return [...groups.entries()].sort(([, a], [, b]) => a.name.localeCompare(b.name));
  }, [templates]);
  const activePayeeCount = (lists?.payees ?? []).filter((payee) => payee.active).length;
  const activeTemplateCount = (lists?.templates ?? []).filter((template) => template.active).length;
  const canManage = lists !== null && !gateState.revoked;
  // A list request is out, and its answer could still end access.
  const checking = gateState.pending > 0;

  // Access can end under an open confirmation (a refresh after a 409); a write it no longer allows must not stay one tap away.
  useEffect(() => {
    if (gateState.revoked) setConfirming(null);
  }, [gateState.revoked]);

  const clearRowProblem = (rowKey: string) => setRowProblems((current) => {
    const next = { ...current };
    delete next[rowKey];
    return next;
  });

  // A payee refusal such as "deactivate its templates first" is about templates; once one changes, it may no longer be true.
  const clearPayeeProblems = () => setRowProblems((current) => Object.fromEntries(
    Object.entries(current).filter(([rowKey]) => !rowKey.startsWith('payee-')),
  ));

  // One highlight timer at a time. Unmount clears it, and a save that finishes
  // after unmount doesn't start a new one, so it never updates state after the page is gone.
  const pageMounted = useRef(true);
  const flashTimerRef = useRef<number | null>(null);
  useEffect(() => {
    pageMounted.current = true;
    return () => {
      pageMounted.current = false;
      if (flashTimerRef.current !== null) window.clearTimeout(flashTimerRef.current);
      flashTimerRef.current = null;
    };
  }, []);
  const flash = (rowKey: string) => {
    if (!pageMounted.current) return;
    setHighlight(rowKey);
    if (flashTimerRef.current !== null) window.clearTimeout(flashTimerRef.current);
    flashTimerRef.current = window.setTimeout(() => {
      flashTimerRef.current = null;
      setHighlight((current) => (current === rowKey ? null : current));
    }, 4000);
  };

  const updatePayeeInList = useCallback((payee: CheckPayee) => {
    setLists((current) => {
      if (!current) return current;
      const shown = current.payees.find((item) => item.id === payee.id);
      const next = {
        ...current,
        payees: upsert(current.payees, {
          ...payee,
          active_template_count: payee.active_template_count ?? shown?.active_template_count ?? 0,
        }),
      };
      publishedListsRef.current = next;
      return next;
    });
  }, []);

  const updateTemplateInList = useCallback((template: CheckPaymentTemplate) => {
    setLists((current) => {
      if (!current) return current;
      const previous = current.templates.find((item) => item.id === template.id);
      if (previous && template.lock_version < previous.lock_version) return current;
      const nextTemplates = upsert(current.templates, template);
      const prevPayeeId = previous?.active ? previous.check_payee_id : null;
      const nextPayeeId = template.active ? template.check_payee_id : null;
      if (prevPayeeId === nextPayeeId) {
        const next = { ...current, templates: nextTemplates };
        publishedListsRef.current = next;
        return next;
      }
      const affected = new Set([prevPayeeId, nextPayeeId].filter((id): id is number => id !== null));
      const counts = new Map<number, number>();
      for (const item of nextTemplates) {
        if (item.active) counts.set(item.check_payee_id, (counts.get(item.check_payee_id) ?? 0) + 1);
      }
      const next = {
        payees: current.payees.map((payee) => (affected.has(payee.id) ? { ...payee, active_template_count: counts.get(payee.id) ?? 0 } : payee)),
        templates: nextTemplates,
      };
      publishedListsRef.current = next;
      return next;
    });
  }, []);

  const toggleActive = async (target: { kind: 'payee'; record: CheckPayee } | { kind: 'template'; record: CheckPaymentTemplate }) => {
    const rowKey = `${target.kind}-${target.record.id}`;
    if (pendingRef.current.has(rowKey) || !gate.canWrite()) return;
    const deactivating = target.record.active;
    pendingRef.current.add(rowKey);
    setPendingRows(new Set(pendingRef.current));
    clearRowProblem(rowKey);
    try {
      if (target.kind === 'payee') {
        await (deactivating
          ? checkPayeesApi.deactivate(target.record.id, target.record.lock_version)
          : checkPayeesApi.reactivate(target.record.id, target.record.lock_version));
      } else {
        await (deactivating
          ? checkPaymentTemplatesApi.deactivate(target.record.id, target.record.lock_version)
          : checkPaymentTemplatesApi.reactivate(target.record.id, target.record.lock_version));
      }
      unconfirmedRowsRef.current.delete(rowKey);
      notify({ tone: 'success', message: `${target.record.name} ${deactivating ? 'deactivated. Past payments keep it.' : 'reactivated.'}` });
      setConfirming(null);
      if (target.kind === 'template') clearPayeeProblems();
      await reload();
      flash(rowKey);
    } catch (err) {
      const lost = saveUnconfirmed(err);
      const wasUnconfirmed = unconfirmedRowsRef.current.has(rowKey);
      const label = target.kind === 'payee' ? 'saved payee' : 'payment template';
      const latestPayee = target.kind === 'payee' ? stalePayeeFromError(err) : null;
      const latestTemplate = target.kind === 'template' ? staleTemplateFromError(err) : null;
      if (lost) {
        unconfirmedRowsRef.current.add(rowKey);
        setRowProblems((current) => ({
          ...current,
          [rowKey]: {
            message: `Payroll couldn’t confirm whether ${target.record.name} was ${deactivating ? 'deactivated' : 'reactivated'}. Refresh to check before trying again.`,
            needsRefresh: true,
            validation: [],
          },
        }));
      } else if (latestPayee) {
        if (latestPayee.lock_version > target.record.lock_version) unconfirmedRowsRef.current.delete(rowKey);
        updatePayeeInList(latestPayee);
        if (!latestPayee.active) setShowInactive(true);
        const searchKey = nameKey(queryRef.current);
        if (searchKey && !nameKey(latestPayee.name).includes(searchKey)) setQuery('');
        setRowProblems((current) => ({
          ...current,
          [rowKey]: {
            message: wasUnconfirmed
              ? `Payroll couldn’t confirm whether the earlier change to this ${label} was saved, and this attempt was not applied because the record changed. The row now shows the latest saved version; check it before trying again.`
              : `Someone else changed this ${label} since you opened it. This attempt was not applied. The row now shows the latest saved version; check it and try again.`,
            needsRefresh: true,
            validation: [],
            code: 'stale_object',
          },
        }));
      } else if (latestTemplate) {
        if (latestTemplate.lock_version > target.record.lock_version) unconfirmedRowsRef.current.delete(rowKey);
        updateTemplateInList(latestTemplate);
        if (!latestTemplate.active) setShowInactive(true);
        setPayeeFilter((current) => (current && current !== latestTemplate.check_payee_id ? null : current));
        const searchKey = nameKey(queryRef.current);
        if (searchKey && !templateMatchesQuery(latestTemplate, searchKey)) setQuery('');
        setRowProblems((current) => ({
          ...current,
          [rowKey]: {
            message: wasUnconfirmed
              ? `Payroll couldn’t confirm whether the earlier change to this ${label} was saved, and this attempt was not applied because the record changed. The row now shows the latest saved version; check it before trying again.`
              : `Someone else changed this ${label} since you opened it. This attempt was not applied. The row now shows the latest saved version; check it and try again.`,
            needsRefresh: true,
            validation: [],
            code: 'stale_object',
          },
        }));
      } else {
        const problem = savedPayeeError(err, `${target.record.name} could not be ${deactivating ? 'deactivated' : 'reactivated'}.`);
        setRowProblems((current) => ({
          ...current,
          [rowKey]: wasUnconfirmed
            ? {
              ...problem,
              message: [`Payroll couldn’t confirm whether the earlier change to this ${label} was saved.`, stripNothingSaved(problem.message)]
                .filter(Boolean).join(' '),
            }
            : problem,
        }));
      }
      setConfirming(null);
    } finally {
      pendingRef.current.delete(rowKey);
      setPendingRows(new Set(pendingRef.current));
    }
  };

  const savedPayee = async (payee: CheckPayee, existing: boolean) => {
    unconfirmedRowsRef.current.delete(`payee-${payee.id}`);
    setPayeeDialog(null);
    // A form opened again before the reload returns starts from what was saved.
    // (A save response has no template count, so the row keeps the one it showed.)
    updatePayeeInList(payee);
    notify({
      tone: 'success',
      message: existing ? `“${payee.name}” is already a saved payee, so nothing new was added. It's highlighted below.` : `Saved ${payee.name}.`,
    });
    if (existing) { setQuery(''); setShowInactive(false); }
    await reload();
    flash(`payee-${payee.id}`);
  };

  /**
   * "Add new" from the template form, saved through the page: a payee added
   * there is saved even if the template never is, and even if the form closes
   * before the answer comes back, so the Payees tab shows it now. Another
   * client is another page, so an answer for the last one is ignored.
   */
  const addPayeeFromTemplate = useCallback(async (input: CheckPayeeInput) => {
    const result = await checkPayeesApi.create(input);
    if (pageMounted.current) {
      updatePayeeInList(result.check_payee);
    }
    return result;
  }, [updatePayeeInList]);

  const savedTemplate = async (template: CheckPaymentTemplate) => {
    unconfirmedRowsRef.current.delete(`template-${template.id}`);
    setTemplateDialog(null);
    // A form opened again before the reload returns starts from what was saved.
    updateTemplateInList(template);
    // An edit can move a template to another payee.
    clearPayeeProblems();
    // A payee filter that would hide what was just saved (from a template count link, say) shows all payees again.
    setPayeeFilter((current) => (current && current !== template.check_payee_id ? null : current));
    notify({ tone: 'success', message: `Saved template ${template.name}.` });
    await reload();
    flash(`template-${template.id}`);
  };

  const revealPayee = (payee: CheckPayee): boolean => {
    const displayed = publishedListsRef.current?.payees.find((item) => item.id === payee.id);
    if (!displayed) return false;
    setPayeeDialog(null);
    setQuery('');
    if (!displayed.active) setShowInactive(true);
    flash(`payee-${displayed.id}`);
    return true;
  };

  const revealTemplate = (template: CheckPaymentTemplate): boolean => {
    const displayed = publishedListsRef.current?.templates.find((item) => item.id === template.id);
    if (!displayed) return false;
    setTemplateDialog(null);
    setQuery('');
    setPayeeFilter((current) => (current && current !== displayed.check_payee_id ? null : current));
    if (!displayed.active) setShowInactive(true);
    flash(`template-${displayed.id}`);
    return true;
  };

  const rowActions = (target: { kind: 'payee'; record: CheckPayee } | { kind: 'template'; record: CheckPaymentTemplate }) => {
    if (!canManage) return null;
    const rowKey = `${target.kind}-${target.record.id}`;
    const busy = pendingRows.has(rowKey);
    // Default-size buttons: 44px tall on phones and touch screens.
    return (
      <div className="flex shrink-0 flex-wrap gap-2">
        {target.record.active && (
          <Button
            type="button"
            variant="outline"
            aria-label={`Edit ${target.record.name}`}
            disabled={busy}
            onClick={(event) => {
              returnFocus.current = event.currentTarget;
              if (target.kind === 'payee') setPayeeDialog(target.record);
              else setTemplateDialog(target.record);
            }}
          >
            Edit
          </Button>
        )}
        {target.record.active ? (
          <Button type="button" variant="ghost" aria-label={`Deactivate ${target.record.name}`} loading={busy} onClick={(event) => { confirmReturnFocus.current = event.currentTarget; setConfirming(target); }}>
            Deactivate
          </Button>
        ) : (
          <Button type="button" variant="outline" aria-label={`Reactivate ${target.record.name}`} loading={busy} disabled={checking} onClick={() => void toggleActive(target)}>
            Reactivate
          </Button>
        )}
      </div>
    );
  };

  const confirmingBusy = Boolean(confirming && pendingRows.has(`${confirming.kind}-${confirming.record.id}`));
  // A payee its active templates still use can't be deactivated; the server refuses it, so the dialog never offers it.
  const confirmingInUse = confirming?.kind === 'payee' ? confirming.record.active_template_count ?? 0 : 0;
  const inUseReasonId = useId();

  /** The Templates tab, showing only this payee's templates. */
  const showTemplatesFor = (payee: CheckPayee) => {
    setPayeeFilter(payee.id);
    setView('templates');
    tabRefs.current.templates?.focus();
  };

  const rowShell = (rowKey: string, inactive: boolean, children: ReactNode) => (
    <li
      key={rowKey}
      data-row={rowKey}
      className={cn(
        'space-y-2 px-4 py-4 transition-colors duration-500 motion-reduce:transition-none sm:px-5',
        inactive && 'bg-neutral-50',
        highlight === rowKey && 'bg-primary-50',
      )}
    >
      {children}
      <Refusal problem={rowProblems[rowKey] ?? null} onRefresh={() => { clearRowProblem(rowKey); unconfirmedRowsRef.current.delete(rowKey); void reload(); }} />
    </li>
  );

  return (
    <>
      <Header
        title={PAGE_TITLE}
        description="Names you pay often, and starting points for payments you make every month, quarter or year. Renaming or deactivating one never changes a past payment."
        actions={canManage ? (
          view === 'payees'
            ? <Button type="button" onClick={(event) => { returnFocus.current = event.currentTarget; setPayeeDialog('new'); }}><Plus aria-hidden="true" className="mr-1.5 h-4 w-4" />Add payee</Button>
            : <Button type="button" onClick={(event) => { returnFocus.current = event.currentTarget; setTemplateDialog('new'); }}><Plus aria-hidden="true" className="mr-1.5 h-4 w-4" />Add template</Button>
        ) : undefined}
      />
      <div className="mx-auto min-w-0 max-w-5xl space-y-4 p-4 sm:p-6 lg:p-8">
        <Link to="/checks-payments" className="flex w-fit min-h-11 items-center gap-2 text-sm font-semibold text-primary-800 hover:underline">
          <ArrowLeft aria-hidden="true" className="h-4 w-4" />Payments &amp; check register
        </Link>

        <div role="tablist" aria-label="Show" className="grid grid-cols-2 gap-1 rounded-2xl bg-neutral-100 p-1 sm:inline-grid sm:w-auto" onKeyDown={onTabKeyDown}>
          {VIEWS.map((item) => (
            <button
              key={item}
              ref={(element) => { tabRefs.current[item] = element; }}
              id={`${tabsId}-${item}-tab`}
              type="button"
              role="tab"
              aria-selected={view === item}
              // Only the shown tab's panel exists on the page.
              aria-controls={view === item ? `${tabsId}-${item}-panel` : undefined}
              tabIndex={view === item ? 0 : -1}
              onClick={() => setView(item)}
              className={cn(
                'min-h-11 rounded-xl px-4 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300',
                view === item ? 'bg-white text-neutral-950 shadow-sm' : 'text-neutral-600 hover:text-neutral-900',
              )}
            >
              {item === 'payees' ? 'Payees' : 'Templates'}
              {lists && <span className="ml-1.5 tabular-nums text-neutral-500">{item === 'payees' ? activePayeeCount : activeTemplateCount}</span>}
            </button>
          ))}
        </div>

        <div role="tabpanel" id={`${tabsId}-${view}-panel`} aria-labelledby={`${tabsId}-${view}-tab`} className="space-y-4">
          <div className="-mx-4 flex flex-nowrap items-center gap-2 overflow-x-auto px-4 py-0.5 [scrollbar-width:none] sm:mx-0 sm:px-0 [&::-webkit-scrollbar]:hidden [&>*]:shrink-0">
            <label className="relative block w-64 snap-start sm:w-72">
              <span className="sr-only">{view === 'payees' ? 'Search payees' : 'Search templates'}</span>
              <Search aria-hidden="true" className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" />
              <input
                type="search"
                value={query}
                onChange={(event) => setQuery(event.target.value)}
                placeholder={view === 'payees' ? 'Search payees' : 'Search templates or memos'}
                className="h-11 w-full rounded-xl border border-neutral-300 bg-white pl-9 pr-3 text-base text-neutral-900 shadow-sm placeholder:text-neutral-400 focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 sm:h-10 sm:text-sm"
              />
            </label>
            {view === 'templates' && (
              <label className="block w-56 snap-start">
                <span className="sr-only">Payee</span>
                <select
                  value={activePayeeFilter ?? ''}
                  onChange={(event) => setPayeeFilter(Number(event.target.value) || null)}
                  className="h-11 w-full rounded-xl border border-neutral-300 bg-white px-3 text-base text-neutral-900 shadow-sm focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 sm:h-10 sm:text-sm"
                >
                  <option value="">All payees</option>
                  {payeeFilterOptions.map((payee) => (
                    <option key={payee.id} value={payee.id}>{payee.name}{payee.active ? '' : ' (deactivated)'}</option>
                  ))}
                </select>
              </label>
            )}
            <button
              type="button"
              aria-pressed={showInactive}
              onClick={() => {
                // Hiding deactivated payees drops a filter set to one of them, so the list and the filter agree.
                if (showInactive && payeeFilter && !lists?.payees.find((payee) => payee.id === payeeFilter)?.active) setPayeeFilter(null);
                setShowInactive(!showInactive);
              }}
              className={cn(
                'inline-flex min-h-11 snap-start items-center gap-2 rounded-full border px-4 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10',
                showInactive ? 'border-primary-300 bg-primary-50 text-primary-800' : 'border-neutral-300 bg-white text-neutral-700 hover:border-neutral-400',
              )}
            >
              <span aria-hidden="true" className={cn('h-2.5 w-2.5 rounded-full', showInactive ? 'bg-primary-600' : 'bg-neutral-300')} />
              Show deactivated
            </button>
          </div>

          {!canManage && lists && (
            <p className="text-sm text-neutral-600">You can see these and use them on payments. Changing them needs client check settings access.</p>
          )}

          {loadError && (
            <div role="alert" className="flex flex-wrap items-center gap-3 rounded-xl border border-danger-200 bg-danger-50 px-4 py-3 text-sm text-danger-800">
              <span className="min-w-0 flex-1">{loadError}</span>
              <Button type="button" variant="outline" size="sm" onClick={() => void reload()}>Try again</Button>
            </div>
          )}

          {!lists && !loadError && <p role="status" className="text-sm text-neutral-600">Loading saved payees…</p>}

          {lists && view === 'payees' && (
            <section aria-label="Saved payees" className="overflow-hidden rounded-2xl border border-neutral-200 bg-white">
              {payees.length === 0 ? (
                <p className="px-5 py-8 text-center text-sm text-neutral-600">
                  {lists.payees.length === 0
                    ? 'No saved payees yet. Add the names you pay often, like Treasurer of Guam.'
                    : 'No payees match. Clear the search or show deactivated payees.'}
                </p>
              ) : (
                <ul className="divide-y divide-neutral-200">
                  {payees.map((payee) => rowShell(`payee-${payee.id}`, !payee.active, (
                    <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
                      <div className="min-w-0 space-y-1">
                        <p className="break-words font-semibold text-neutral-950">{payee.name}</p>
                        <div className="flex flex-wrap items-center gap-2 text-sm text-neutral-600">
                          <Badge variant={payee.default_check_type ? 'info' : 'default'}>{defaultTypeName(payee.default_check_type, payee.name)}</Badge>
                          {(payee.active_template_count ?? 0) > 0 ? (
                            <button
                              type="button"
                              aria-label={`Show ${templateCountText(payee.active_template_count ?? 0)} for ${payee.name}`}
                              onClick={() => showTemplatesFor(payee)}
                              className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-2 hover:text-primary-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-0"
                            >
                              {templateCountText(payee.active_template_count ?? 0)}
                            </button>
                          ) : <span>0 templates</span>}
                          {!payee.active && <Badge variant="warning">Deactivated {payee.deactivated_at ? formatGuamDate(payee.deactivated_at) : ''}</Badge>}
                        </div>
                      </div>
                      {rowActions({ kind: 'payee', record: payee })}
                    </div>
                  )))}
                </ul>
              )}
            </section>
          )}

          {lists && view === 'templates' && (
            <section aria-label="Payment templates" className="space-y-4">
              {templateGroups.length === 0 ? (
                <p className="rounded-2xl border border-neutral-200 bg-white px-5 py-8 text-center text-sm text-neutral-600">
                  {lists.templates.length === 0
                    ? (activePayeeCount === 0
                      ? 'No templates yet. Add a saved payee first, then a template for a payment you make every month, quarter or year.'
                      : 'No templates yet. A template fills in the payee, type, period and memo for a payment you make every month, quarter or year.')
                    : 'No templates match. Clear the search, choose all payees or show deactivated templates.'}
                </p>
              ) : templateGroups.map(([payeeId, group]) => (
                <div key={payeeId} className="overflow-hidden rounded-2xl border border-neutral-200 bg-white">
                  <h2 className="flex flex-wrap items-center gap-2 border-b border-neutral-200 bg-neutral-50 px-4 py-3 text-sm font-semibold text-neutral-800 sm:px-5">
                    <span className="break-words">{group.name}</span>
                    {!group.active && <Badge variant="warning">Payee deactivated</Badge>}
                  </h2>
                  <ul className="divide-y divide-neutral-200">
                    {group.items.map((template) => rowShell(`template-${template.id}`, !template.active, (
                      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
                        <div className="min-w-0 space-y-1.5">
                          <div className="flex flex-wrap items-center gap-2">
                            <p className="break-words font-semibold text-neutral-950">{template.name}</p>
                            {!template.active && <Badge variant="warning">Deactivated</Badge>}
                          </div>
                          <div className="flex flex-wrap gap-2">
                            <Badge variant="info">{paymentTypeName(template.check_type, template.payee_name)}</Badge>
                            <Badge>{PERIOD_KIND_LABELS[template.payment_period_type]}</Badge>
                          </div>
                          <dl className="grid gap-x-4 gap-y-1 text-sm sm:grid-cols-[auto_1fr]">
                            <dt className="text-neutral-500">Memo</dt>
                            <dd className="min-w-0 break-words text-neutral-800">
                              {template.memo_pattern ? (
                                <>
                                  <code className="rounded bg-neutral-100 px-1.5 py-0.5 font-mono text-[0.8125rem]">{template.memo_pattern}</code>
                                  {template.memo_example && <span className="text-neutral-600"> → {template.memo_example}</span>}
                                </>
                              ) : <span className="text-neutral-500">None</span>}
                            </dd>
                            <dt className="text-neutral-500">Description</dt>
                            <dd className="min-w-0 whitespace-pre-line break-words text-neutral-800">{template.default_description || <span className="text-neutral-500">None</span>}</dd>
                          </dl>
                        </div>
                        {rowActions({ kind: 'template', record: template })}
                      </div>
                    )))}
                  </ul>
                </div>
              ))}
            </section>
          )}
        </div>
      </div>

      {payeeDialog && (
        <PayeeFormDialog
          payee={payeeDialog === 'new' ? null : payeeDialog}
          allowed={!gateState.revoked}
          checking={checking}
          gate={gate}
          returnFocusRef={returnFocus}
          onClose={(unconfirmed) => {
            if (unconfirmed && payeeDialog !== 'new') unconfirmedRowsRef.current.add(`payee-${payeeDialog.id}`);
            setPayeeDialog(null);
            if (unconfirmed) void reload();
          }}
          onSaved={(payee, existing) => void savedPayee(payee, existing)}
          onLatest={(latest) => {
            updatePayeeInList(latest);
            if (!latest.active) setShowInactive(true);
          }}
          onReveal={revealPayee}
          onRefresh={refreshFromDialog}
        />
      )}
      {templateDialog && (
        <TemplateFormDialog
          template={templateDialog === 'new' ? null : templateDialog}
          allowed={!gateState.revoked}
          checking={checking}
          gate={gate}
          returnFocusRef={returnFocus}
          onClose={(unconfirmed) => {
            if (unconfirmed && templateDialog !== 'new') unconfirmedRowsRef.current.add(`template-${templateDialog.id}`);
            setTemplateDialog(null);
            if (unconfirmed) void reload();
          }}
          onSaved={(template) => void savedTemplate(template)}
          onLatest={(latest) => {
            updateTemplateInList(latest);
            if (!latest.active) setShowInactive(true);
            setPayeeFilter((current) => (current && current !== latest.check_payee_id ? null : current));
          }}
          onReveal={revealTemplate}
          createPayee={addPayeeFromTemplate}
          onRefresh={refreshFromDialog}
        />
      )}
      <Dialog open={Boolean(confirming)} onOpenChange={(open) => { if (!open && !confirmingBusy) setConfirming(null); }} returnFocusRef={confirmReturnFocus}>
        {confirming && (
          // A blocked payee's reason is read with the dialog, since focus starts on the link below it.
          <DialogContent className="w-full sm:max-w-md" aria-describedby={confirmingInUse > 0 ? inUseReasonId : undefined}>
            <DialogHeader>
              <DialogTitle>Deactivate {confirming.record.name}?</DialogTitle>
              <DialogDescription>
                {confirming.kind === 'payee'
                  ? 'It stops appearing when someone picks a payee for a new payment. Past payments keep the name they were made out to. You can reactivate it later.'
                  : 'It stops appearing when someone starts a payment from a template. Past payments are not changed. You can reactivate it later.'}
              </DialogDescription>
            </DialogHeader>
            {confirming.kind === 'payee' && confirmingInUse > 0 && (
              <div className="mt-3 space-y-2 rounded-xl bg-warning-50 px-3 py-2 text-sm text-warning-900">
                <p id={inUseReasonId}>
                  You can’t deactivate this payee yet. {confirmingInUse === 1 ? '1 active template uses' : `${confirmingInUse} active templates use`} it.
                  Deactivate {confirmingInUse === 1 ? 'that template' : 'those templates'} first, then come back to deactivate the payee.
                </p>
                <button
                  type="button"
                  className="inline-flex min-h-11 items-center font-semibold text-warning-950 underline underline-offset-2 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-warning-400 sm:min-h-0"
                  onClick={() => {
                    const payee = confirming.record;
                    // The dialog hands focus back once the page is no longer inert; the Payees row it came from is gone by then.
                    confirmReturnFocus.current = tabRefs.current.templates ?? null;
                    setConfirming(null);
                    showTemplatesFor(payee);
                  }}
                >
                  Show {confirmingInUse === 1 ? 'the template' : `the ${confirmingInUse} templates`}
                </button>
              </div>
            )}
            <DialogFooter className="gap-2">
              <Button type="button" variant="outline" disabled={confirmingBusy} onClick={() => setConfirming(null)}>{confirmingInUse > 0 ? 'Close' : 'Keep it'}</Button>
              <Button
                type="button"
                variant="danger"
                loading={confirmingBusy}
                disabled={checking || confirmingInUse > 0}
                aria-describedby={confirmingInUse > 0 ? inUseReasonId : undefined}
                onClick={() => { if (confirmingInUse === 0) void toggleActive(confirming); }}
              >
                Deactivate
              </Button>
            </DialogFooter>
          </DialogContent>
        )}
      </Dialog>
    </>
  );
}

type FormDialogProps = {
  /** False once any response has said the user can't make changes: the form stays locked until it closes. */
  allowed: boolean;
  /** A request that could end access is out; the save waits for it. */
  checking: boolean;
  /** The page's gate. A save reads it at the moment it's asked for. */
  gate: WriteGate;
  returnFocusRef: RefObject<HTMLElement | null>;
  /** Closes the form. `unconfirmed`: a save from it got no answer, so the page reloads to show what was saved. */
  onClose: (unconfirmed: boolean) => void;
  /** Reloads the lists and resolves with them; rejects when that fails, so the dialog can say so. */
  onRefresh: () => Promise<Lists>;
};

/**
 * Refresh from inside a form: the result (or why it failed) shows in the form, not behind it.
 * `refresh` resolves with the fresh lists, null when the refresh failed, or
 * undefined when one was already out (that one reports instead).
 */
function useDialogRefresh(onRefresh: FormDialogProps['onRefresh'], setProblem: (problem: SavedPayeeError | null) => void) {
  const [refreshing, setRefreshing] = useState(false);
  const refreshingRef = useRef(false);
  const refresh = async (): Promise<Lists | null | undefined> => {
    if (refreshingRef.current) return undefined;
    refreshingRef.current = true;
    setRefreshing(true);
    try {
      const fresh = await onRefresh();
      setProblem(null);
      return fresh;
    } catch (err) {
      const failed = savedPayeeError(err, 'The list could not be refreshed. Check your connection and try again.');
      setProblem({ message: `Refresh failed: ${failed.message}`, needsRefresh: true, validation: [] });
      return null;
    } finally {
      refreshingRef.current = false;
      setRefreshing(false);
    }
  };
  return { refreshing, refresh };
}

const unconfirmedText = (kind: 'payee' | 'template') => `Payroll couldn’t confirm whether the ${kind} was saved.`;

/**
 * An edit's save got no answer, so it may have saved. An edit always sends
 * every field the form shows, so saving again stores what the form shows
 * (or reloads the latest version if it changed); Cancel reloads the list.
 */
function unconfirmedEditProblem(kind: 'payee' | 'template', addedPayeeName: string | null = null): SavedPayeeError {
  const added = addedPayeeName ? `“${addedPayeeName}” was added to saved payees.` : null;
  return {
    message: [added, `${unconfirmedText(kind)} Save again to save it as shown here, or Cancel to check the list.`].filter(Boolean).join(' '),
    needsRefresh: false,
    validation: [],
  };
}

/** A create got no answer, so it may have saved: offer Refresh to check in place, and Cancel reloads the list. */
function unconfirmedCreateProblem(kind: 'payee' | 'template', addedPayeeName: string | null = null): SavedPayeeError {
  const added = addedPayeeName ? `“${addedPayeeName}” was added to saved payees.` : null;
  return {
    message: [added, unconfirmedText(kind), 'Refresh to check before trying again.'].filter(Boolean).join(' '),
    needsRefresh: true,
    validation: [],
  };
}

/** Strips "Nothing was saved" claims when an earlier save from this form may have succeeded. */
function stripNothingSaved(message: string): string {
  return message
    .replace(/\s*Nothing was saved\.\s*/gi, ' ')
    .replace(/\s*Your changes were not saved\.\s*/gi, ' ')
    .replace(/\s+/g, ' ')
    .trim();
}

/**
 * Only an answer from the server (a 4xx, or maintenance) means a save was
 * refused. A lost connection or a server error may have saved it.
 */
function saveUnconfirmed(error: unknown): boolean {
  if (!(error instanceof ApiError) || error.status === 0) return true;
  return error.status >= 500 && !error.isWriteMaintenance;
}

/** `unconfirmed`: a save from this form got no answer, so it may have saved; this never says nothing was saved. */
function NoLongerAllowed({ kind, addedPayeeName, unconfirmed = false }: { kind: 'payee' | 'template'; addedPayeeName?: string | null; unconfirmed?: boolean }) {
  const added = addedPayeeName ? `“${addedPayeeName}” was added to saved payees.` : null;
  return (
    <p role="alert" className="rounded-xl border border-warning-200 bg-warning-50 px-3 py-2 text-sm text-warning-900">
      You no longer have access to change saved payees for this client, so this form can’t be saved.{' '}
      {unconfirmed
        ? [added, `${unconfirmedText(kind)} Close this and check the ${kind === 'payee' ? 'Payees' : 'Templates'} list before trying again.`].filter(Boolean).join(' ')
        : addedPayeeName ? `“${addedPayeeName}” was added to saved payees, but the template was not saved.` : 'Nothing was saved.'}
    </p>
  );
}

/**
 * A refused retry after an earlier unconfirmed save must never say
 * "Nothing was saved" or "the template was not saved": keep the
 * "couldn't confirm" wording so the earlier attempt isn't hidden.
 */
function refusedAfterUnconfirmed(
  kind: 'payee' | 'template',
  problem: SavedPayeeError,
  addedPayeeName: string | null = null,
): SavedPayeeError {
  const added = addedPayeeName ? `“${addedPayeeName}” was added to saved payees.` : null;
  if (problem.validation.length) {
    const reminder = [added, unconfirmedText(kind), 'Refresh to check before trying again.'].filter(Boolean).join(' ');
    return {
      ...problem,
      message: [reminder, ...problem.validation].join(' '),
      needsRefresh: true,
      validation: [...problem.validation, reminder],
    };
  }
  const rest = stripNothingSaved(problem.message);
  return {
    ...problem,
    message: [added, unconfirmedText(kind), rest].filter(Boolean).join(' '),
  };
}

/** Message shown in an edit form when a 409 stale_object loads the latest saved record. */
function staleRecordProblem(
  kind: 'payee' | 'template',
  active: boolean,
  { unconfirmed, addedPayeeName = null }: { unconfirmed: boolean; addedPayeeName?: string | null },
): SavedPayeeError {
  const label = kind === 'payee' ? 'saved payee' : 'payment template';
  const listName = kind === 'payee' ? 'Payees' : 'Templates';
  const added = addedPayeeName ? `“${addedPayeeName}” was added to saved payees.` : null;
  if (unconfirmed) {
    const detail = active
      ? `This ${label} changed since you opened it; the form now shows the latest saved version. Review it before saving again.`
      : `This ${label} was deactivated since you opened it; the form now shows the latest saved version. Close this and check the ${listName} list if you still need it.`;
    return { message: [added, unconfirmedText(kind), detail].filter(Boolean).join(' '), needsRefresh: false, validation: [], code: 'stale_object' };
  }
  if (addedPayeeName) {
    const detail = active
      ? `Someone else changed this ${label} since you opened it. The form now shows the latest saved version; review it and save again.`
      : `Someone else deactivated this ${label} since you opened it. The form now shows the latest saved version; close this and reactivate it from the ${listName} list if you still need it.`;
    return {
      message: `“${addedPayeeName}” was added to saved payees, but the template was not saved. ${detail}`,
      needsRefresh: false,
      validation: [],
      code: 'stale_object',
    };
  }
  const message = active
    ? `Someone else changed this ${label} since you opened it. Nothing was saved. The form now shows the latest saved version; review it and save again.`
    : `Someone else deactivated this ${label} since you opened it. Nothing was saved. The form now shows the latest saved version; close this and reactivate it from the ${listName} list if you still need it.`;
  return { message, needsRefresh: false, validation: [], code: 'stale_object' };
}

/**
 * A template save that didn't succeed. A refusal after a payee was added from
 * the same form says the payee is saved, so "Nothing was saved" would be
 * wrong. A lost answer never says the template wasn't saved: it might have been.
 */
function templateNotSaved(problem: SavedPayeeError, addedPayeeName: string | null, unconfirmed: boolean): SavedPayeeError {
  if (unconfirmed) return unconfirmedCreateProblem('template', addedPayeeName);
  if (!addedPayeeName || problem.validation.length) return problem;
  const rest = stripNothingSaved(problem.message);
  return { ...problem, message: `“${addedPayeeName}” was added to saved payees, but the template was not saved. ${rest}`.trim() };
}

function PayeeFormDialog({ payee, allowed, checking, gate, returnFocusRef, onClose, onSaved, onLatest, onReveal, onRefresh }: FormDialogProps & {
  payee: CheckPayee | null;
  onSaved: (payee: CheckPayee, existing: boolean) => void;
  onLatest: (payee: CheckPayee) => void;
  onReveal: (payee: CheckPayee) => boolean;
}) {
  const [currentPayee, setCurrentPayee] = useState<CheckPayee | null>(payee);
  const [name, setName] = useState(payee?.name ?? '');
  const [type, setType] = useState<NonEmployeeCheckType | ''>(payee?.default_check_type ?? '');
  const [saving, setSaving] = useState(false);
  const [problem, setProblem] = useState<SavedPayeeError | null>(null);
  // Bumped after a stale-edit conflict, so focus goes to the conflict message.
  const [conflictFocus, setConflictFocus] = useState(0);
  // A save from this form got no answer, so it may have saved. It stays set: a later refusal doesn't undo that one.
  const [unconfirmed, setUnconfirmed] = useState(false);
  const unconfirmedRef = useRef(false);
  // Every create name whose response was lost, so changing the name before refreshing never hides an earlier saved record.
  const unconfirmedNamesRef = useRef<string[]>([]);
  const [refreshCheck, setRefreshCheck] = useState<{ matches: CheckPayee[]; missing: string[] } | null>(null);
  const savingRef = useRef(false);
  const { refreshing, refresh } = useDialogRefresh(onRefresh, setProblem);
  const close = () => onClose(unconfirmedRef.current);
  const errors = fieldErrors(problem);
  const editable = allowed && (!currentPayee || currentPayee.active);
  const locked = saving || !editable;

  const refreshPayee = async () => {
    setRefreshCheck(null);
    const fresh = await refresh();
    if (!fresh || currentPayee || unconfirmedNamesRef.current.length === 0) return;
    const targets = unconfirmedNamesRef.current;
    const matches = targets
      .map((target) => fresh.payees.find((item) => nameKey(item.name) === nameKey(target)))
      .filter((item): item is CheckPayee => Boolean(item));
    const missing = targets.filter((target) => !matches.some((item) => nameKey(item.name) === nameKey(target)));
    setRefreshCheck({ matches, missing });
  };

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (savingRef.current || !editable || !gate.canWrite()) return;
    if (!name.trim()) { setProblem({ message: 'Name can’t be blank', needsRefresh: false, validation: ['Name can’t be blank'] }); return; }
    // An edit sends every field shown, changed or not, plus its lock_version: the server stores exactly what the form shows, and refuses a stale version.
    const input: CheckPayeeInput = { name, default_check_type: type || null };
    savingRef.current = true;
    setSaving(true);
    setProblem(null);
    setRefreshCheck(null);
    try {
      if (currentPayee) {
        const result = await checkPayeesApi.update(currentPayee.id, { ...input, lock_version: currentPayee.lock_version });
        onSaved(result.check_payee, false);
      } else {
        const result = await checkPayeesApi.create(input);
        onSaved(result.check_payee, result.existing);
      }
    } catch (err) {
      const lost = saveUnconfirmed(err);
      if (lost) {
        unconfirmedRef.current = true;
        setUnconfirmed(true);
        if (!currentPayee) {
          const submitted = name.replace(/\s+/g, ' ').trim();
          if (!unconfirmedNamesRef.current.some((item) => nameKey(item) === nameKey(submitted))) {
            unconfirmedNamesRef.current = [...unconfirmedNamesRef.current, submitted];
          }
        }
        setProblem(currentPayee ? unconfirmedEditProblem('payee') : unconfirmedCreateProblem('payee'));
        return;
      }
      const latest = currentPayee ? stalePayeeFromError(err) : null;
      if (latest && currentPayee && latest.id === currentPayee.id) {
        onLatest(latest);
        setCurrentPayee(latest);
        setName(latest.name);
        setType(latest.default_check_type ?? '');
        setProblem(staleRecordProblem('payee', latest.active, { unconfirmed: unconfirmedRef.current }));
        setConflictFocus((value) => value + 1);
        return;
      }
      const base = savedPayeeError(err, 'The payee could not be saved.');
      setProblem(unconfirmedRef.current ? refusedAfterUnconfirmed('payee', base) : base);
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  };

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !saving) close(); }} returnFocusRef={returnFocusRef}>
      <DialogContent className="w-full sm:max-w-lg">
        <form onSubmit={(event) => void submit(event)} className="space-y-4" noValidate>
          <DialogHeader>
            <DialogTitle>{currentPayee ? `Edit ${currentPayee.name}` : 'Add a saved payee'}</DialogTitle>
            <DialogDescription>
              {currentPayee
                ? 'A new name is used on payments made from now on. Past payments keep the name they were made out to.'
                : 'Staff can pick this name in “Payable to” on new payments.'}
            </DialogDescription>
          </DialogHeader>
          <Input label="Name" value={name} maxLength={255} autoFocus onChange={(event) => setName(event.target.value)} error={errors.name} disabled={locked} />
          <Select label="Default payment type" value={type} onChange={(event) => setType(event.target.value as NonEmployeeCheckType | '')} error={errors.default_check_type} disabled={locked}>
            <option value="">No default</option>
            {PAYMENT_TYPES.map((item) => <option key={item} value={item}>{paymentTypeName(item, name)}</option>)}
          </Select>
          {!allowed && <NoLongerAllowed kind="payee" unconfirmed={unconfirmed} />}
          {refreshCheck && (
            <div role="status" className="space-y-2 rounded-xl border border-primary-200 bg-primary-50 px-3 py-2 text-sm text-primary-950">
              {refreshCheck.matches.map((match) => (
                <div key={match.id} className="flex flex-wrap items-center gap-x-3 gap-y-2">
                  <div className="min-w-0 flex-1 space-y-0.5">
                    <p className="font-semibold">
                      “{match.name}” is already saved in Payees{match.active ? '' : ' (deactivated)'}.
                    </p>
                    <p className="text-primary-900">
                      Default payment type: {defaultTypeName(match.default_check_type, match.name)}.
                    </p>
                  </div>
                  <Button
                    type="button"
                    variant="outline"
                    size="sm"
                    onClick={() => {
                      if (!onReveal(match)) {
                        setProblem({ message: 'The list could not be updated with this record. Refresh again before showing it in the list.', needsRefresh: true, validation: [] });
                      }
                    }}
                  >
                    Show in list
                  </Button>
                </div>
              ))}
              {refreshCheck.missing.length > 0 && (
                <p>
                  {refreshCheck.matches.length > 0 ? 'No' : 'Refreshed: no'} saved payee named{' '}
                  {refreshCheck.missing.map((item) => `“${item}”`).join(' or ')} was found.
                  {refreshCheck.matches.length === 0 && allowed ? ' You can try adding it again.' : ''}
                </p>
              )}
            </div>
          )}
          <Refusal problem={problem} onRefresh={() => void refreshPayee()} refreshing={refreshing} fieldsShown={['name', 'default_check_type']} focusKey={conflictFocus} />
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" disabled={saving} onClick={close}>{editable ? 'Cancel' : 'Close'}</Button>
            {editable && <Button type="submit" loading={saving} disabled={checking}>{currentPayee ? 'Save changes' : 'Add payee'}</Button>}
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

function TemplateFormDialog({ template, allowed, checking, gate, returnFocusRef, onClose, onSaved, onLatest, onReveal, createPayee, onRefresh }: FormDialogProps & {
  template: CheckPaymentTemplate | null;
  onSaved: (template: CheckPaymentTemplate) => void;
  onLatest: (template: CheckPaymentTemplate) => void;
  onReveal: (template: CheckPaymentTemplate) => boolean;
  /** Saves a payee "Add new" from this form; it stays saved whatever happens to the template or the form. */
  createPayee: (input: CheckPayeeInput) => Promise<{ check_payee: CheckPayee; existing: boolean }>;
}) {
  const today = useGuamToday();
  const descriptionId = useId();
  const [currentTemplate, setCurrentTemplate] = useState<CheckPaymentTemplate | null>(template);
  const [name, setName] = useState(template?.name ?? '');
  const [payee, setPayee] = useState<PickedPayee | null>(template ? { id: template.check_payee_id, name: template.payee_name } : null);
  const [type, setType] = useState<NonEmployeeCheckType>(template?.check_type ?? 'grt');
  // A ref, not state: the payee picker can pick a payee after an add that
  // started before the type was changed, and must see that change.
  const typeTouched = useRef(Boolean(template));
  const [kind, setKind] = useState<TemplatePeriodKind>(template?.payment_period_type ?? 'month');
  const [memo, setMemo] = useState(template?.memo_pattern ?? '');
  const [description, setDescription] = useState(template?.default_description ?? '');
  // A payee added from this form and the type it was saved with. Saving the template never changes it.
  const [addedPayee, setAddedPayee] = useState<{ id: number; name: string; type: NonEmployeeCheckType | null } | null>(null);
  const [saving, setSaving] = useState(false);
  const [problem, setProblem] = useState<SavedPayeeError | null>(null);
  // Bumped after a stale-edit conflict, so focus goes to the conflict message.
  const [conflictFocus, setConflictFocus] = useState(0);
  // A save from this form got no answer, so it may have saved. It stays set: a later refusal doesn't undo that one.
  const [unconfirmed, setUnconfirmed] = useState(false);
  const unconfirmedRef = useRef(false);
  // Every create name whose response was lost, so changing the name before refreshing never hides an earlier saved record.
  const unconfirmedNamesRef = useRef<string[]>([]);
  const [refreshCheck, setRefreshCheck] = useState<{ matches: CheckPaymentTemplate[]; missing: string[] } | null>(null);
  // The saved payees from the form's last successful refresh: the one list the chosen payee is checked against.
  const [checkedPayees, setCheckedPayees] = useState<CheckPayee[] | undefined>(undefined);
  // A refresh failed, so the chosen payee couldn't be checked: no save until one succeeds.
  const [payeeUnchecked, setPayeeUnchecked] = useState(false);
  const savingRef = useRef(false);
  const memoRef = useRef<HTMLInputElement>(null);
  // Where the cursor was when the memo field last lost focus; null until someone has been in it.
  const memoCaret = useRef<{ start: number; end: number } | null>(null);
  const { refreshing, refresh } = useDialogRefresh(onRefresh, setProblem);
  const close = () => onClose(unconfirmedRef.current);
  // The placeholders this period fills, in the order people write them.
  const memoTokens = Object.keys(MEMO_TOKENS).filter((token) => MEMO_TOKENS[token].includes(kind));
  /**
   * Puts a placeholder where the cursor is, or was when the field lost focus,
   * then puts the cursor after it. Before anyone has been in the field, or when
   * all of it is selected (tabbing in selects it), it goes at the end.
   */
  const insertToken = (token: string) => {
    const field = memoRef.current;
    const live = field && document.activeElement === field && field.selectionStart !== null && field.selectionEnd !== null
      ? { start: field.selectionStart, end: field.selectionEnd }
      : memoCaret.current;
    const usable = live && live.end <= memo.length && !(live.start === 0 && live.end === memo.length && memo.length > 0);
    const start = usable ? live.start : memo.length;
    const end = usable ? live.end : memo.length;
    const before = memo.slice(0, start);
    const after = memo.slice(end);
    // A space on each side unless one is already there, so "GRT" + {Month} reads "GRT {Month}"; without them when only that fits.
    const padded = `${before && !/\s$/.test(before) ? ' ' : ''}${token}${after && !/^\s/.test(after) ? ' ' : ''}`;
    const text = (before + padded + after).length <= MEMO_MAX ? padded : token;
    const next = before + text + after;
    if (next.length > MEMO_MAX) return;
    setMemo(next);
    const caret = before.length + text.length;
    memoCaret.current = { start: caret, end: caret };
    window.requestAnimationFrame(() => {
      memoRef.current?.focus();
      memoRef.current?.setSelectionRange(caret, caret);
    });
  };
  const refreshAll = async () => {
    setRefreshCheck(null);
    const fresh = await refresh();
    if (fresh === undefined) return;
    if (fresh === null) { setPayeeUnchecked(true); return; }
    setPayeeUnchecked(false);
    setCheckedPayees(fresh.payees);
    if (!currentTemplate && unconfirmedNamesRef.current.length > 0) {
      const targets = unconfirmedNamesRef.current;
      const matches = targets
        .map((target) => fresh.templates.find((item) => nameKey(item.name) === nameKey(target)))
        .filter((item): item is CheckPaymentTemplate => Boolean(item));
      const missing = targets.filter((target) => !matches.some((item) => nameKey(item.name) === nameKey(target)));
      setRefreshCheck({ matches, missing });
    }
  };
  const errors = fieldErrors(problem);
  const editable = allowed && (!currentTemplate || currentTemplate.active);
  const locked = saving || !editable;
  const memoHint = memo.trim() ? memoPatternProblem(memo, kind) : null;
  const example = memo.trim() && !memoHint ? renderMemoPattern(memo, defaultTemplatePeriod(kind, today)) : null;
  const addedPayeeTypeDiffers = Boolean(addedPayee && payee && addedPayee.id === payee.id && addedPayee.type !== type);

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (savingRef.current || !editable || payeeUnchecked || !gate.canWrite()) return;
    const missing = [!name.trim() && 'Name can’t be blank', !payee && 'Check payee must be one of this client’s saved payees'].filter(Boolean) as string[];
    if (missing.length) { setProblem({ message: missing.join(' '), needsRefresh: false, validation: missing }); return; }
    // An edit sends every field shown, changed or not (the payee too), plus its lock_version: the server stores
    // what the form shows and refuses a stale version.
    const input: CheckPaymentTemplateInput = {
      name,
      check_payee_id: payee!.id,
      check_type: type,
      payment_period_type: kind,
      memo_pattern: memo,
      default_description: description,
    };
    savingRef.current = true;
    setSaving(true);
    setProblem(null);
    setRefreshCheck(null);
    try {
      const result = currentTemplate
        ? await checkPaymentTemplatesApi.update(currentTemplate.id, { ...input, lock_version: currentTemplate.lock_version })
        : await checkPaymentTemplatesApi.create(input);
      onSaved(result.check_payment_template);
    } catch (err) {
      const lost = saveUnconfirmed(err);
      if (lost) {
        unconfirmedRef.current = true;
        setUnconfirmed(true);
        if (!currentTemplate) {
          const submitted = name.replace(/\s+/g, ' ').trim();
          if (!unconfirmedNamesRef.current.some((item) => nameKey(item) === nameKey(submitted))) {
            unconfirmedNamesRef.current = [...unconfirmedNamesRef.current, submitted];
          }
        }
        setProblem(currentTemplate
          ? unconfirmedEditProblem('template', addedPayee?.name ?? null)
          : unconfirmedCreateProblem('template', addedPayee?.name ?? null));
        return;
      }
      const latest = currentTemplate ? staleTemplateFromError(err) : null;
      if (latest && currentTemplate && latest.id === currentTemplate.id) {
        onLatest(latest);
        setCurrentTemplate(latest);
        setName(latest.name);
        setPayee({ id: latest.check_payee_id, name: latest.payee_name });
        setType(latest.check_type);
        setKind(latest.payment_period_type);
        setMemo(latest.memo_pattern ?? '');
        setDescription(latest.default_description ?? '');
        setProblem(staleRecordProblem('template', latest.active, { unconfirmed: unconfirmedRef.current, addedPayeeName: addedPayee?.name ?? null }));
        setConflictFocus((value) => value + 1);
        return;
      }
      const base = savedPayeeError(err, 'The template could not be saved.');
      setProblem(unconfirmedRef.current
        ? refusedAfterUnconfirmed('template', base, addedPayee?.name ?? null)
        : templateNotSaved(base, addedPayee?.name ?? null, false));
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  };

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !saving) close(); }} returnFocusRef={returnFocusRef}>
      <DialogContent className="w-full sm:max-w-xl">
        <form onSubmit={(event) => void submit(event)} className="space-y-4" noValidate>
          <DialogHeader>
            <DialogTitle>{currentTemplate ? `Edit ${currentTemplate.name}` : 'Add a payment template'}</DialogTitle>
            <DialogDescription>
              Choosing this template on a new payment fills in the payee, type, period and memo. Staff still type the date and amount and confirm the check number.
            </DialogDescription>
          </DialogHeader>
          <Input label="Template name" value={name} maxLength={255} placeholder="GRT monthly" onChange={(event) => setName(event.target.value)} error={errors.name} disabled={locked} />
          <PayeePicker
            key={currentTemplate ? `${currentTemplate.id}-${currentTemplate.lock_version}` : 'new'}
            label="Payee"
            value={payee}
            onChange={(next) => {
              setPayee(next);
              // Never overwrites a type the operator chose, even one chosen while this pick was on its way.
              if (next?.default_check_type && !typeTouched.current) setType(next.default_check_type);
            }}
            // A payee added here is saved with the type chosen now; saving the template never changes it.
            newPayeeCheckType={type}
            // Saved through the page, which lists the payee even if this form has closed by then.
            createPayee={createPayee}
            onAdded={(added, existing) => {
              if (!existing) setAddedPayee({ id: added.id, name: added.name, type: added.default_check_type ?? null });
            }}
            checkedPayees={checkedPayees}
            // A refused add asks for a refresh: reload the page's lists, so lost access locks this form and the chosen payee is re-checked.
            onRefresh={() => void refreshAll()}
            // Its own payee list requests hold the save too, and can lock the form.
            trackList={gate.track}
            // "Add new" is a write: it waits on the same gate as the save.
            canAddNew={gate.canWrite}
            error={errors.check_payee}
            disabled={locked}
          />
          {payeeUnchecked && allowed && (
            <div role="alert" className="flex flex-wrap items-center gap-x-3 gap-y-2 rounded-xl border border-danger-200 bg-danger-50 px-3 py-2 text-sm text-danger-800">
              <span className="min-w-0 flex-1">Couldn’t check the payee, so this can’t be saved yet.</span>
              <Button type="button" variant="outline" loading={refreshing} onClick={() => void refreshAll()}>Retry</Button>
            </div>
          )}
          {addedPayeeTypeDiffers && (
            <p className="text-sm text-neutral-600">
              {payee!.name} keeps the default type it was added with ({addedPayee!.type ? paymentTypeName(addedPayee!.type, payee!.name) : 'none'}). Change it on the Payees tab if needed.
            </p>
          )}
          <div className="grid gap-4 sm:grid-cols-2">
            <Select label="Payment type" value={type} error={errors.check_type} disabled={locked} onChange={(event) => { setType(event.target.value as NonEmployeeCheckType); typeTouched.current = true; }}>
              {PAYMENT_TYPES.map((item) => <option key={item} value={item}>{paymentTypeName(item, payee?.name)}</option>)}
            </Select>
            <Select label="Period" value={kind} error={errors.payment_period_type} disabled={locked} onChange={(event) => setKind(event.target.value as TemplatePeriodKind)}>
              {PERIOD_KINDS.map((item) => <option key={item} value={item}>{PERIOD_KIND_LABELS[item]}</option>)}
            </Select>
          </div>
          <Input
            ref={memoRef}
            label="Memo pattern"
            value={memo}
            maxLength={MEMO_MAX}
            placeholder={kind === 'month' ? '{Month} {Year} GRT' : kind === 'quarter' ? '{Quarter} {Year} estimated tax' : kind === 'year' ? '{Year} annual filing' : 'Monthly service'}
            onChange={(event) => setMemo(event.target.value)}
            onBlur={(event) => {
              const { selectionStart, selectionEnd } = event.currentTarget;
              if (selectionStart !== null && selectionEnd !== null) memoCaret.current = { start: selectionStart, end: selectionEnd };
            }}
            error={errors.memo_pattern ?? memoHint ?? undefined}
            helperText={example
              ? `Example for ${kind === 'month' ? `${MONTH_NAMES[(defaultTemplatePeriod(kind, today).tax_month ?? 1) - 1]}` : 'the last full period'}: ${example}`
              : `Placeholders: ${kind === 'month' ? '{Month}, {Year}' : kind === 'quarter' ? '{Quarter}, {Year}' : kind === 'year' ? '{Year}' : 'none for a no-period template'}. Optional.`}
            disabled={locked}
          />
          {memoTokens.length > 0 && (
            <div role="group" aria-label="Insert a placeholder in the memo" className="-mt-2 flex flex-wrap items-center gap-2">
              <span aria-hidden="true" className="text-sm text-neutral-600">Insert:</span>
              {memoTokens.map((token) => (
                <button
                  key={token}
                  type="button"
                  aria-label={`Insert ${token}`}
                  disabled={locked || memo.length + token.length > MEMO_MAX}
                  onClick={() => insertToken(token)}
                  className="inline-flex min-h-11 items-center rounded-full border border-neutral-300 bg-white px-3 font-mono text-[0.8125rem] text-neutral-800 transition-colors hover:border-primary-400 hover:bg-primary-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:cursor-not-allowed disabled:opacity-50 sm:min-h-9"
                >
                  {token}
                </button>
              ))}
            </div>
          )}
          <div className="space-y-1.5">
            <label htmlFor={descriptionId} className={FIELD_LABEL}>Default description</label>
            <Textarea
              id={descriptionId}
              value={description}
              rows={3}
              placeholder="Optional. Goes in the payment's description."
              onChange={(event) => setDescription(event.target.value)}
              aria-invalid={errors.default_description ? 'true' : 'false'}
              aria-describedby={errors.default_description ? `${descriptionId}-error` : undefined}
              disabled={locked}
            />
            {errors.default_description && <p id={`${descriptionId}-error`} className="text-sm text-danger-600">{errors.default_description}</p>}
          </div>
          {!allowed && <NoLongerAllowed kind="template" addedPayeeName={addedPayee?.name} unconfirmed={unconfirmed} />}
          {refreshCheck && (
            <div role="status" className="space-y-2 rounded-xl border border-primary-200 bg-primary-50 px-3 py-2 text-sm text-primary-950">
              {refreshCheck.matches.map((match) => (
                <div key={match.id} className="flex flex-wrap items-center gap-x-3 gap-y-2">
                  <div className="min-w-0 flex-1 space-y-0.5">
                    <p className="font-semibold">
                      “{match.name}” is already saved in Templates{match.active ? '' : ' (deactivated)'}.
                    </p>
                    <p className="text-primary-900">
                      Payee: {match.payee_name} · {paymentTypeName(match.check_type, match.payee_name)} · {PERIOD_KIND_LABELS[match.payment_period_type]}
                      {match.memo_pattern ? ` · Memo: ${match.memo_pattern}` : ''}
                    </p>
                    {match.default_description && (
                      <p className="text-primary-900">Description: {match.default_description}</p>
                    )}
                  </div>
                  <Button
                    type="button"
                    variant="outline"
                    size="sm"
                    onClick={() => {
                      if (!onReveal(match)) {
                        setProblem({ message: 'The list could not be updated with this record. Refresh again before showing it in the list.', needsRefresh: true, validation: [] });
                      }
                    }}
                  >
                    Show in list
                  </Button>
                </div>
              ))}
              {refreshCheck.missing.length > 0 && (
                <p>
                  {refreshCheck.matches.length > 0 ? 'No' : 'Refreshed: no'} saved template named{' '}
                  {refreshCheck.missing.map((item) => `“${item}”`).join(' or ')} was found.
                  {refreshCheck.matches.length === 0 && allowed ? ' You can try adding it again.' : ''}
                </p>
              )}
            </div>
          )}
          <Refusal
            problem={problem}
            onRefresh={() => void refreshAll()}
            refreshing={refreshing}
            fieldsShown={['name', 'check_payee', 'check_type', 'payment_period_type', 'memo_pattern', 'default_description']}
            focusKey={conflictFocus}
          />
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" disabled={saving} onClick={close}>{editable ? 'Cancel' : 'Close'}</Button>
            {editable && <Button type="submit" loading={saving} disabled={checking || payeeUnchecked}>{currentTemplate ? 'Save changes' : 'Add template'}</Button>}
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

export default SavedPayeesTemplates;
