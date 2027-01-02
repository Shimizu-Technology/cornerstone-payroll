import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { useFeedback } from '@/components/ui/action-feedback';
import { ApiError } from '@/services/api';
import type { AdminKioskCredential, KioskIdentificationMode, KioskPinMode, KioskWorkerAppStatus } from '@/services/timekeeping-kiosks';
import type {
  TimekeepingReviewGroup,
  TimekeepingSchedule,
  TimekeepingSite,
  TimekeepingWorkCategory,
  TimekeepingWorkerAssignment,
} from '@/services/timekeeping-assignments';
import { apiErrorCode, PIN_MAX, staffPinProblemText, suggestWorkerCode, WEAK_PIN_RULE } from '@/pages/timekeeping-kiosks/kiosk-admin';
import { useStaffPinCheck } from '@/pages/timekeeping-kiosks/useStaffPinCheck';
import { employeePayInput, paySummaryLine } from '@/lib/worker-pay-summary';
import type { Employee } from '@/types';
import { staffEmployeeTimeClockApi, type EmployeeTimeClockApi, type EmployeeTimeClockAudience } from './employee-time-clock-api';

interface Props {
  employee: Employee;
  enabled: boolean;
  canEdit: boolean;
  /** Who is looking. `client` has no endpoints of its own until an `api` adapter is passed, so it renders nothing without one. */
  audience?: EmployeeTimeClockAudience;
  /** The calls this card makes. Defaults to the staff `/admin/timekeeping_*` endpoints; keep the object stable between renders. */
  api?: EmployeeTimeClockApi;
}

interface Catalog {
  sites: TimekeepingSite[];
  reviewGroups: TimekeepingReviewGroup[];
  workCategories: TimekeepingWorkCategory[];
  schedules: TimekeepingSchedule[];
  flexibleHoursDefault: boolean;
}

interface AssignmentDraft {
  siteIds: number[];
  primarySiteId: number | null;
  groupId: string;
  categoryIds: number[];
  scheduleId: string;
  flexibleHours: boolean;
}

const EMPTY_CATALOG: Catalog = { sites: [], reviewGroups: [], workCategories: [], schedules: [], flexibleHoursDefault: false };
const HASH = '#time-clock';
const HASH_SCROLL_SETTLE_MS = 4000;
const SCROLL_KEYS = new Set(['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End', ' ', 'Tab']);

function nodePrecedes(node: Node, target: Node): boolean {
  if (node === target || target.contains(node)) return false;
  return (node.compareDocumentPosition(target) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0;
}

function mutationAffectsAbove(records: MutationRecord[], card: HTMLElement, parent: HTMLElement): boolean {
  return records.some((record) => {
    if (record.target !== parent) return nodePrecedes(record.target, card);
    for (const node of record.addedNodes) {
      if (nodePrecedes(node, card)) return true;
    }
    if (record.removedNodes.length > 0) {
      return record.nextSibling === card || (record.nextSibling !== null && nodePrecedes(record.nextSibling, card));
    }
    return false;
  });
}

/** Which saved revision of the assignment this is; any change by anyone creates a new one. */
function assignmentStamp(assignment: TimekeepingWorkerAssignment | null): string {
  return assignment ? `${assignment.id}:${assignment.version}` : 'none';
}

function isHiddenFailure(failure: unknown): boolean {
  return failure instanceof ApiError && (failure.status === 403 || failure.status === 404);
}

function draftFrom(assignment: TimekeepingWorkerAssignment | null, catalog: Catalog): AssignmentDraft {
  const activeIds = (rows: Array<{ id: number }>): Set<number> => new Set(rows.map((row) => row.id));
  const siteIdSet = activeIds(catalog.sites);
  const categoryIdSet = activeIds(catalog.workCategories);
  const assigned = (assignment?.sites ?? []).filter((site) => siteIdSet.has(site.id));
  // The only active site is the obvious first choice for a worker with none yet.
  const siteIds = assigned.length > 0 ? assigned.map((site) => site.id) : catalog.sites.length === 1 ? [catalog.sites[0].id] : [];
  const primary = assigned.find((site) => site.is_primary)?.id ?? siteIds[0] ?? null;
  return {
    siteIds,
    primarySiteId: primary,
    groupId: assignment?.review_group && catalog.reviewGroups.some((group) => group.id === assignment.review_group?.id) ? String(assignment.review_group.id) : '',
    categoryIds: (assignment?.work_categories ?? []).filter((category) => categoryIdSet.has(category.id)).map((category) => category.id),
    scheduleId: assignment?.schedule && catalog.schedules.some((schedule) => schedule.id === assignment.schedule?.id) ? String(assignment.schedule.id) : '',
    // A worker with no setup yet starts on the company's default; a saved choice always stays.
    flexibleHours: assignment ? assignment.flexible_hours === true : catalog.flexibleHoursDefault,
  };
}

// From the kiosk roster's employee_app_status, which the server works out with the same test the
// "Let them set it in the app" choice applies, so this line and that choice always agree.
function appReadiness(status: KioskWorkerAppStatus | null): { label: string; detail: string } | null {
  switch (status) {
    case null:
      return null;
    case 'active':
      return { label: 'Active', detail: 'They can set or change their own PIN in the employee app under My info → Time clock PIN.' };
    case 'invited':
      return { label: 'Invited, not signed up yet', detail: 'They can set their own PIN once they finish signing up. Until then, type or generate one.' };
    case 'inactive':
      return { label: 'Not available for a self-set PIN', detail: 'Their app sign-in is off, locked or not allowed right now, so type or generate a PIN for them.' };
    default:
      return { label: 'Not invited', detail: 'Kiosk only for now. Invite them in the Employee app card above to let them set their own PIN.' };
  }
}

/**
 * The Employee page's time hub: how this person clocks in (PIN, employee app), where they
 * work (sites, primary site), who reviews their time, and their schedule. It mounts no API
 * calls unless the company grants clock access.
 */
export function EmployeeTimeClockCard({ employee, enabled, canEdit, audience = 'staff', api }: Props): ReactElement | null {
  const adapter = api ?? (audience === 'staff' ? staffEmployeeTimeClockApi : null);
  const [mode, setMode] = useState<KioskIdentificationMode>('pin_only');
  // The company's shortest PIN-only PIN; PINs may be longer, up to PIN_MAX.
  const [pinMinimum, setPinMinimum] = useState(6);
  const pinRange = useMemo(() => ({ min: pinMinimum, max: PIN_MAX }), [pinMinimum]);
  const [credential, setCredential] = useState<AdminKioskCredential | null>(null);
  const [catalog, setCatalog] = useState<Catalog>(EMPTY_CATALOG);
  const [assignment, setAssignment] = useState<TimekeepingWorkerAssignment | null>(null);
  const [draft, setDraft] = useState<AssignmentDraft | null>(null);
  const [editingAssignment, setEditingAssignment] = useState(false);
  const [appStatus, setAppStatus] = useState<KioskWorkerAppStatus | null>(null);
  const [pinChoice, setPinChoice] = useState<KioskPinMode>('worker_self_set');
  const [workerCode, setWorkerCode] = useState('');
  const [pin, setPin] = useState('');
  const [loading, setLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [saveError, setSaveError] = useState<string | null>(null);
  const [assignmentError, setAssignmentError] = useState<string | null>(null);
  // Asks the manager to look again before saving: what they were editing changed underneath them.
  const [assignmentNotice, setAssignmentNotice] = useState<string | null>(null);
  const [issuedPin, setIssuedPin] = useState<{ pin: string; workerCode: string | null } | null>(null);
  const [moduleOn, setModuleOn] = useState<boolean | null>(null);
  const [hidden, setHidden] = useState(false);
  const [reloadSeq, setReloadSeq] = useState(0);
  const cardRef = useRef<HTMLDivElement>(null);
  const scrolledKeyRef = useRef<string | null>(null);
  const { notify } = useFeedback();
  const pinCheck = useStaffPinCheck(mode === 'pin_only' && pinChoice === 'custom' ? String(employee.id) : null, pin, pinRange, adapter?.checkWorkerPin);

  const load = useCallback(async (isLive: () => boolean): Promise<void> => {
    if (!adapter) return;
    setLoading(true);
    setLoadError(null);
    try {
      const active = await adapter.isModuleOn(employee.company_id);
      if (!isLive()) return;
      setModuleOn(active);
      if (!active) return;
      // Paused companies keep kiosk safety access, but assignments would return 404.
      const clientKiosks = adapter.audience === 'client' ? await adapter.getKioskWorkspace() : null;
      if (!isLive()) return;
      if (clientKiosks && !clientKiosks.module_open) {
        setModuleOn(false);
        return;
      }
      const [kiosks, assignments] = await Promise.all([
        clientKiosks ?? adapter.getKioskWorkspace(),
        adapter.getAssignmentsWorkspace(),
      ]);
      if (!isLive()) return;
      const worker = kiosks.workers.find((row) => Number(row.employee_id) === employee.id);
      const current = assignments.workers.find((row) => row.employee_id === employee.id)?.assignment ?? null;
      const nextCatalog: Catalog = {
        sites: assignments.sites.filter((site) => site.status === 'active'),
        reviewGroups: assignments.review_groups.filter((group) => group.status === 'active'),
        workCategories: assignments.work_categories.filter((category) => category.status === 'active'),
        schedules: assignments.schedules.filter((schedule) => schedule.status === 'active'),
        flexibleHoursDefault: assignments.flexible_hours_default === true,
      };
      const nextMode = kiosks.settings?.identification_mode ?? 'pin_only';
      const nextCredential = worker?.credential ?? null;
      setMode(nextMode);
      setPinMinimum(kiosks.settings?.pin_length ?? 6);
      setCredential(nextCredential);
      setAssignment(current);
      setCatalog(nextCatalog);
      setDraft(draftFrom(current, nextCatalog));
      // A worker with no site yet goes straight to choosing one.
      setEditingAssignment((open) => open || ((current?.sites.length ?? 0) === 0 && nextCatalog.sites.length > 0));
      setAppStatus(worker?.employee_app_status ?? null);
      setWorkerCode(nextCredential?.worker_code ?? suggestWorkerCode(kiosks.workers));
      setPinChoice((choice) => {
        if (choice === 'generate' && nextMode === 'pin_only') return choice;
        if (choice === 'custom') return choice;
        return worker?.employee_app_status === 'active' ? 'worker_self_set' : 'custom';
      });
    } catch (failure: unknown) {
      if (!isLive()) return;
      if (isHiddenFailure(failure)) setHidden(true);
      else setLoadError(failure instanceof Error ? failure.message : 'Time clock details could not be loaded.');
    } finally {
      if (isLive()) setLoading(false);
    }
  }, [adapter, employee.company_id, employee.id]);

  useEffect(() => {
    if (!enabled || employee.status !== 'active' || !adapter) return;
    let live = true;
    void load(() => live);
    return () => { live = false; };
  }, [adapter, enabled, employee.status, load, reloadSeq]);

  const visible = Boolean(adapter) && enabled && employee.status === 'active' && !hidden && moduleOn === true && !loading && !loadError;
  const scrollKey = `${employee.company_id}:${employee.id}`;
  // Links like /companies/1/employees/5#time-clock land here once the card has loaded.
  // Async sibling cards above #time-clock (e.g. Onboarding, Other HR tasks, Employee app) can
  // mount or grow after the initial scrollIntoView, so re-align during a brief settle window
  // until the user manually scrolls or interacts.
  useEffect(() => {
    if (!visible || reloadSeq > 0 || scrolledKeyRef.current === scrollKey || window.location.hash !== HASH) return;
    const card = cardRef.current;
    if (!card) return;

    const main = card.closest('main');
    const parent = card.parentElement;
    const getHeader = () => main?.querySelector<HTMLElement>('[data-page-header]') ?? null;
    const getScrollPos = () => ({ winY: window.scrollY, mainY: main ? main.scrollTop : 0 });

    let stopped = false;
    let alignFrame: number | null = null;
    let clearExpectedFrame: number | null = null;
    let expectedScroll: { winY: number; mainY: number } | null = null;
    let settleTimer = 0;

    function align(initial: boolean) {
      if (stopped || window.location.hash !== HASH || !card) return;
      // The sticky desktop header can grow when a name or department wraps.
      const header = getHeader();
      if (header && getComputedStyle(header).position === 'sticky') {
        card.style.scrollMarginTop = `max(8rem, ${header.offsetHeight + 12}px)`;
      }
      const before = getScrollPos();
      card.scrollIntoView?.({ block: 'start' });
      const after = getScrollPos();
      if (after.winY !== before.winY || after.mainY !== before.mainY) {
        expectedScroll = after;
        if (clearExpectedFrame !== null) window.cancelAnimationFrame(clearExpectedFrame);
        clearExpectedFrame = window.requestAnimationFrame(() => {
          clearExpectedFrame = null;
          expectedScroll = null;
        });
      }
      if (initial) card.focus({ preventScroll: true });
    }

    function scheduleAlign() {
      if (stopped || alignFrame !== null) return;
      alignFrame = window.requestAnimationFrame(() => {
        alignFrame = null;
        align(false);
      });
    }

    const observedHeights = new Map<Element, number>();
    const resizeObserver = typeof ResizeObserver === 'function'
      ? new ResizeObserver((entries) => {
          if (stopped) return;
          let changed = false;
          for (const entry of entries) {
            const nextHeight = entry.borderBoxSize?.[0]?.blockSize ?? entry.contentRect.height;
            const prevHeight = observedHeights.get(entry.target);
            observedHeights.set(entry.target, nextHeight);
            if (prevHeight !== undefined && Math.abs(nextHeight - prevHeight) > 0.5) {
              changed = true;
            }
          }
          if (changed) scheduleAlign();
        })
      : null;

    function observeTarget(el: Element) {
      if (!resizeObserver || observedHeights.has(el)) return;
      observedHeights.set(el, el.getBoundingClientRect().height);
      resizeObserver.observe(el);
    }

    function syncObservedSiblings() {
      if (!resizeObserver || !parent || !card) return;
      const header = getHeader();
      if (header) observeTarget(header);
      for (const child of parent.children) {
        if (child === card) break;
        observeTarget(child);
      }
    }

    const mutationObserver = parent && typeof MutationObserver === 'function'
      ? new MutationObserver((records) => {
          if (stopped) return;
          syncObservedSiblings();
          if (mutationAffectsAbove(records, card, parent)) scheduleAlign();
        })
      : null;

    function handleScroll() {
      if (expectedScroll) {
        const current = getScrollPos();
        if (Math.abs(current.winY - expectedScroll.winY) <= 1 && Math.abs(current.mainY - expectedScroll.mainY) <= 1) {
          expectedScroll = null;
          if (clearExpectedFrame !== null) {
            window.cancelAnimationFrame(clearExpectedFrame);
            clearExpectedFrame = null;
          }
          return;
        }
      }
      finish();
    }

    function handleKeyDown(event: KeyboardEvent) {
      if (SCROLL_KEYS.has(event.key)) finish();
    }

    function handleHashChange() {
      if (window.location.hash !== HASH) finish();
    }

    function teardown() {
      stopped = true;
      if (alignFrame !== null) {
        window.cancelAnimationFrame(alignFrame);
        alignFrame = null;
      }
      if (clearExpectedFrame !== null) {
        window.cancelAnimationFrame(clearExpectedFrame);
        clearExpectedFrame = null;
      }
      window.clearTimeout(settleTimer);
      mutationObserver?.disconnect();
      resizeObserver?.disconnect();
      window.removeEventListener('wheel', finish);
      window.removeEventListener('touchstart', finish);
      window.removeEventListener('touchmove', finish);
      window.removeEventListener('pointerdown', finish);
      window.removeEventListener('keydown', handleKeyDown);
      window.removeEventListener('hashchange', handleHashChange);
      window.removeEventListener('scroll', handleScroll);
      main?.removeEventListener('scroll', handleScroll);
    }

    function finish() {
      scrolledKeyRef.current = scrollKey;
      teardown();
    }

    settleTimer = window.setTimeout(finish, HASH_SCROLL_SETTLE_MS);

    align(true);
    syncObservedSiblings();
    if (parent) mutationObserver?.observe(parent, { childList: true, subtree: true });

    window.addEventListener('wheel', finish, { passive: true });
    window.addEventListener('touchstart', finish, { passive: true });
    window.addEventListener('touchmove', finish, { passive: true });
    window.addEventListener('pointerdown', finish, { passive: true });
    window.addEventListener('keydown', handleKeyDown);
    window.addEventListener('hashchange', handleHashChange);
    window.addEventListener('scroll', handleScroll, { passive: true });
    main?.addEventListener('scroll', handleScroll, { passive: true });

    return teardown;
  }, [visible, reloadSeq, scrollKey]);

  if (!adapter || !enabled || employee.status !== 'active' || hidden || moduleOn === false) return null;
  if (moduleOn === null && !loadError) return null;

  const pinOnly = mode === 'pin_only';

  const workerName = [employee.first_name, employee.last_name].filter(Boolean).join(' ');
  const readiness = appReadiness(appStatus);
  const sitesText = assignment?.sites.length
    ? assignment.sites.map((site) => (site.is_primary && assignment.sites.length > 1 ? `${site.name} (primary)` : site.name)).join(', ')
    : 'Not assigned';
  const categoriesText = assignment?.work_categories.length ? assignment.work_categories.map((category) => category.name).join(', ') : 'None chosen';
  const scheduleText = assignment?.flexible_hours
    ? 'Flexible hours'
    : assignment?.schedule ? assignment.schedule.name : 'No set schedule';
  const siteNameById = new Map(catalog.sites.map((site) => [site.id, site.name]));

  const savePin = async (): Promise<void> => {
    if (saving) return;
    setSaving(true);
    setSaveError(null);
    setIssuedPin(null);
    try {
      if (!pinOnly && pinChoice === 'custom') {
        const cleanCode = workerCode.trim().toUpperCase();
        const result = await adapter.configureWorkerCredential(String(employee.id), {
          worker_code: cleanCode,
          pin,
        });
        setCredential(result.credential);
        setWorkerCode(result.credential.worker_code);
        setIssuedPin({ pin, workerCode: result.credential.worker_code });
        notify({ tone: 'success', message: `PIN saved for ${workerName}.` });
      } else {
        const result = await adapter.assignWorkerPin(String(employee.id), {
          mode: pinChoice,
          ...(pinChoice === 'custom' ? { pin } : {}),
        });
        setCredential(result.credential);
        setWorkerCode(result.credential.worker_code);
        if (result.pin) {
          setIssuedPin({ pin: result.pin, workerCode: pinOnly ? null : result.credential.worker_code });
        }
        notify({
          tone: 'success',
          message: pinChoice === 'worker_self_set' ? `${workerName} can now set their PIN in the employee app.` : `PIN saved for ${workerName}.`,
        });
      }
      setPin('');
    } catch (failure) {
      const code = apiErrorCode(failure);
      // A typed PIN the server refused shows its reason under the PIN, and Save stays off until it changes.
      const pinProblem = pinOnly && pinChoice === 'custom' ? staffPinProblemText(code) : null;
      if (pinProblem) pinCheck.refuse(String(employee.id), pin, pinProblem);
      else setSaveError(
        code === 'employee_portal_required'
          ? 'This worker needs an active employee portal account before they can set their own PIN. Generate or type a PIN instead.'
          : failure instanceof Error ? failure.message : 'Could not save the time clock PIN.',
      );
    } finally {
      setSaving(false);
    }
  };

  const saveAssignment = async (): Promise<void> => {
    if (!draft || saving) return;
    setSaving(true);
    setAssignmentError(null);
    setAssignmentNotice(null);
    try {
      // Read the latest right before saving, so we never save over another operator's change
      // or send something that was archived while this form was open.
      const fresh = await adapter.getAssignmentsWorkspace();
      const freshCatalog: Catalog = {
        sites: fresh.sites.filter((site) => site.status === 'active'),
        reviewGroups: fresh.review_groups.filter((group) => group.status === 'active'),
        workCategories: fresh.work_categories.filter((category) => category.status === 'active'),
        schedules: fresh.schedules.filter((schedule) => schedule.status === 'active'),
        flexibleHoursDefault: fresh.flexible_hours_default === true,
      };
      const freshAssignment = fresh.workers.find((row) => row.employee_id === employee.id)?.assignment ?? null;
      if (assignmentStamp(freshAssignment) !== assignmentStamp(assignment)) {
        setAssignment(freshAssignment);
        setCatalog(freshCatalog);
        setDraft(draftFrom(freshAssignment, freshCatalog));
        setAssignmentNotice(`Someone else changed ${workerName}’s sites or schedule while you were editing. The form now shows the latest setup. Review it, then click Save again.`);
        return;
      }

      const has = (rows: Array<{ id: number }>, id: number): boolean => rows.some((row) => row.id === id);
      const gone: string[] = [];
      const nameOf = (rows: Array<{ id: number; name: string }>, id: number): string => rows.find((row) => row.id === id)?.name ?? `#${id}`;
      const siteIds = draft.siteIds.filter((id) => has(freshCatalog.sites, id) || !gone.push(nameOf(catalog.sites, id)));
      const categoryIds = draft.categoryIds.filter((id) => has(freshCatalog.workCategories, id) || !gone.push(nameOf(catalog.workCategories, id)));
      const groupId = draft.groupId && !has(freshCatalog.reviewGroups, Number(draft.groupId)) ? (gone.push(nameOf(catalog.reviewGroups, Number(draft.groupId))), '') : draft.groupId;
      const scheduleId = draft.scheduleId && !has(freshCatalog.schedules, Number(draft.scheduleId)) ? (gone.push(nameOf(catalog.schedules, Number(draft.scheduleId))), '') : draft.scheduleId;
      if (gone.length > 0) {
        const primarySiteId = draft.primarySiteId !== null && siteIds.includes(draft.primarySiteId) ? draft.primarySiteId : (siteIds[0] ?? null);
        setCatalog(freshCatalog);
        setDraft({ ...draft, siteIds, primarySiteId, categoryIds, groupId, scheduleId });
        setAssignmentNotice(`${gone.join(', ')} ${gone.length === 1 ? 'is' : 'are'} no longer active, so ${gone.length === 1 ? 'it was' : 'they were'} taken out of the form. Confirm your choices, then click Save again.`);
        return;
      }

      const saved = await adapter.assignWorker(employee.id, {
        schedule_id: scheduleId ? Number(scheduleId) : null,
        review_group_id: groupId ? Number(groupId) : null,
        site_ids: siteIds,
        primary_site_id: draft.primarySiteId !== null && siteIds.includes(draft.primarySiteId) ? draft.primarySiteId : (siteIds[0] ?? null),
        work_category_ids: categoryIds,
        flexible_hours: draft.flexibleHours,
      });
      setAssignment(saved.assignment);
      setCatalog(freshCatalog);
      setDraft(draftFrom(saved.assignment, freshCatalog));
      setEditingAssignment(false);
      notify({ tone: 'success', message: `Sites and schedule saved for ${workerName}.` });
    } catch (failure) {
      setAssignmentError(failure instanceof Error ? failure.message : 'Could not update this worker’s sites and schedule.');
    } finally {
      setSaving(false);
    }
  };

  const disableCredential = async (): Promise<void> => {
    if (!credential || saving) return;
    setSaving(true);
    setSaveError(null);
    try {
      await adapter.disableWorkerCredential(String(employee.id));
      setCredential({ ...credential, status: 'disabled' });
    } catch (failure) {
      setSaveError(failure instanceof Error ? failure.message : 'Could not disable this time clock credential.');
    } finally {
      setSaving(false);
    }
  };

  const unlockCredential = async (): Promise<void> => {
    if (!credential || saving) return;
    setSaving(true);
    setSaveError(null);
    try {
      await adapter.unlockWorkerCredential(String(employee.id));
      setCredential({ ...credential, locked_until: null });
    } catch (failure) {
      setSaveError(failure instanceof Error ? failure.message : 'Could not unlock this time clock credential.');
    } finally {
      setSaving(false);
    }
  };

  const credentialStatus = !credential
    ? 'Needs a PIN'
    : credential.status === 'disabled'
      ? 'Disabled'
      : credential.pin_self_set_pending
        ? 'Waiting for worker to set PIN'
        : credential.pin_assigned === false
          ? 'Needs a PIN'
          : 'Set up';

  const pinChoices: Array<[KioskPinMode, string]> = pinOnly
    ? [
        ['worker_self_set', 'Let them set it in the app'],
        ['custom', "I'll type one"],
        ['generate', 'Generate one'],
      ]
    : [
        ['worker_self_set', 'Let them set it in the app'],
        ['custom', "I'll type one"],
      ];

  const customPinInvalid = pinOnly
    ? pin.length < pinMinimum || pin.length > PIN_MAX || pinCheck.check.state === 'checking' || pinCheck.check.state === 'problem'
    : (pin.length < 4 || pin.length > 8 || workerCode.trim() === '');

  const toggleSite = (siteId: number): void => {
    setDraft((current) => {
      if (!current) return current;
      const siteIds = current.siteIds.includes(siteId) ? current.siteIds.filter((id) => id !== siteId) : [...current.siteIds, siteId];
      const primarySiteId = current.primarySiteId !== null && siteIds.includes(current.primarySiteId) ? current.primarySiteId : (siteIds[0] ?? null);
      return { ...current, siteIds, primarySiteId };
    });
  };
  const toggleCategory = (categoryId: number): void => {
    setDraft((current) => current && ({
      ...current,
      categoryIds: current.categoryIds.includes(categoryId) ? current.categoryIds.filter((id) => id !== categoryId) : [...current.categoryIds, categoryId],
    }));
  };

  const links: Array<[string | null, string]> = [
    [adapter.links.review, 'Review shifts'],
    [adapter.links.workers, 'Time clocks → Workers'],
    [adapter.links.assignments, 'Timekeeping assignments'],
  ];

  return (
    <Card id="time-clock" ref={cardRef} tabIndex={-1} className="scroll-mt-24 lg:scroll-mt-32 focus:outline-none">
      <CardHeader>
        <CardTitle>Time clock</CardTitle>
        <CardDescription>How {workerName || 'this person'} clocks in, where they work and who reviews their time.</CardDescription>
      </CardHeader>
      <CardContent className="space-y-6">
        {loading ? (
          <p role="status" className="text-sm text-neutral-600">Loading time clock setup…</p>
        ) : loadError ? (
          <div className="space-y-2">
            <p role="alert" className="text-sm text-red-700">{loadError}</p>
            <Button type="button" variant="outline" onClick={() => setReloadSeq((seq) => seq + 1)}>
              Try again
            </Button>
          </div>
        ) : (
          <>
            <section aria-labelledby={`time-clock-method-${employee.id}`} className="space-y-2">
              <h3 id={`time-clock-method-${employee.id}`} className="text-sm font-semibold text-neutral-900">How they clock in</h3>
              {employee.employment_type && (
                <p className="min-w-0 break-words text-sm text-neutral-700">
                  <span className="font-medium">Paid:</span> {paySummaryLine(employeePayInput(employee))}
                </p>
              )}
              <div className="flex flex-wrap items-center gap-2 text-sm">
                <span className="font-medium">Shared time clock:</span>
                {credentialStatus === 'Waiting for worker to set PIN'
                  ? <span className="rounded-full bg-amber-100 px-2 py-2 text-xs font-medium text-amber-900">Waiting for worker to set PIN</span>
                  : <span>{credentialStatus}</span>}
                {!pinOnly && credential?.worker_code && (
                  <span className="text-neutral-700">· Worker number <span className="font-mono font-semibold">{credential.worker_code}</span></span>
                )}
              </div>
              {readiness && (
                <p className="min-w-0 text-sm text-neutral-700" data-testid="time-clock-app-readiness">
                  <span className="font-medium">Employee app:</span> {readiness.label}. {readiness.detail}
                </p>
              )}
            </section>

            <section aria-labelledby={`time-clock-where-${employee.id}`} className="space-y-3">
              <h3 id={`time-clock-where-${employee.id}`} className="text-sm font-semibold text-neutral-900">Sites, review and schedule</h3>
              <dl className="grid min-w-0 gap-x-4 gap-y-1 text-sm sm:grid-cols-[10rem_minmax(0,1fr)]">
                <dt className="font-medium text-neutral-700">Sites</dt>
                <dd className="min-w-0 break-words text-neutral-800">{sitesText}</dd>
                <dt className="font-medium text-neutral-700">Review group</dt>
                <dd className="min-w-0 break-words text-neutral-800">{assignment?.review_group?.name ?? 'None'}</dd>
                <dt className="font-medium text-neutral-700">Work categories</dt>
                <dd className="min-w-0 break-words text-neutral-800">{categoriesText}</dd>
                <dt className="font-medium text-neutral-700">Schedule</dt>
                <dd className="min-w-0 break-words text-neutral-800">{scheduleText}</dd>
              </dl>
              {canEdit && draft && !editingAssignment && (
                <Button type="button" variant="outline" disabled={saving} onClick={() => { setDraft(draftFrom(assignment, catalog)); setAssignmentError(null); setAssignmentNotice(null); setEditingAssignment(true); }}>
                  Edit sites and schedule
                </Button>
              )}
              {canEdit && draft && editingAssignment && (
                <form
                  className="space-y-4 rounded-lg border border-neutral-200 p-4"
                  onSubmit={(event) => { event.preventDefault(); void saveAssignment(); }}
                >
                  {catalog.sites.length === 0 ? (
                    <p className="text-sm text-neutral-600">No active sites yet. Add one under Timekeeping assignments first.</p>
                  ) : (
                    <fieldset className="space-y-1" disabled={saving}>
                      <legend className="text-sm font-medium">Sites they can clock in at</legend>
                      {catalog.sites.map((site) => (
                        <label key={site.id} className="flex min-h-11 min-w-0 items-center gap-2 text-sm">
                          <input type="checkbox" checked={draft.siteIds.includes(site.id)} onChange={() => toggleSite(site.id)} />
                          <span className="min-w-0 break-words">{site.name}</span>
                        </label>
                      ))}
                    </fieldset>
                  )}
                  {draft.siteIds.length > 1 && (
                    <div>
                      <label htmlFor={`employee-primary-site-${employee.id}`} className="text-sm font-medium">Primary site</label>
                      <select
                        id={`employee-primary-site-${employee.id}`}
                        value={draft.primarySiteId ?? ''}
                        disabled={saving}
                        onChange={(event) => setDraft((current) => current && ({ ...current, primarySiteId: Number(event.target.value) }))}
                        className="mt-1 w-full rounded-md border px-4 py-2 text-sm"
                      >
                        {draft.siteIds.map((id) => <option key={id} value={id}>{siteNameById.get(id) ?? `Site ${id}`}</option>)}
                      </select>
                    </div>
                  )}
                  <div className="grid gap-4 sm:grid-cols-2">
                    <div>
                      <label htmlFor={`employee-review-group-${employee.id}`} className="text-sm font-medium">Review group</label>
                      <select
                        id={`employee-review-group-${employee.id}`}
                        value={draft.groupId}
                        disabled={saving}
                        onChange={(event) => setDraft((current) => current && ({ ...current, groupId: event.target.value }))}
                        className="mt-1 w-full rounded-md border px-4 py-2 text-sm"
                      >
                        <option value="">No review group</option>
                        {catalog.reviewGroups.map((group) => <option key={group.id} value={group.id}>{group.name}</option>)}
                      </select>
                    </div>
                    <div>
                      <label htmlFor={`employee-schedule-${employee.id}`} className="text-sm font-medium">Schedule</label>
                      <select
                        id={`employee-schedule-${employee.id}`}
                        value={draft.scheduleId}
                        disabled={saving}
                        onChange={(event) => setDraft((current) => current && ({ ...current, scheduleId: event.target.value }))}
                        className="mt-1 w-full rounded-md border px-4 py-2 text-sm"
                      >
                        <option value="">No schedule</option>
                        {catalog.schedules.map((schedule) => <option key={schedule.id} value={schedule.id}>{schedule.name}</option>)}
                      </select>
                    </div>
                  </div>
                  <label className="flex min-h-11 items-start gap-3 text-sm">
                    <input
                      type="checkbox"
                      className="mt-1 h-4 w-4"
                      checked={draft.flexibleHours}
                      disabled={saving}
                      onChange={(event) => setDraft((current) => current && ({ ...current, flexibleHours: event.target.checked }))}
                    />
                    <span className="min-w-0">
                      <span className="block font-medium">Flexible hours</span>
                      <span className="block text-neutral-600">They don&apos;t work to a set schedule, so a shift that isn&apos;t on it needs no extra check.</span>
                    </span>
                  </label>
                  {catalog.workCategories.length > 0 && (
                    <fieldset className="space-y-1" disabled={saving}>
                      <legend className="text-sm font-medium">Work categories they can choose</legend>
                      {catalog.workCategories.map((category) => (
                        <label key={category.id} className="flex min-h-11 min-w-0 items-center gap-2 text-sm">
                          <input type="checkbox" checked={draft.categoryIds.includes(category.id)} onChange={() => toggleCategory(category.id)} />
                          <span className="min-w-0 break-words">{category.name}</span>
                        </label>
                      ))}
                    </fieldset>
                  )}
                  {assignmentNotice && <p role="status" className="rounded-md bg-amber-50 p-3 text-sm text-amber-900">{assignmentNotice}</p>}
                  {assignmentError && <p role="alert" className="text-sm text-red-700">{assignmentError}</p>}
                  <div className="flex flex-wrap gap-2">
                    <Button type="submit" disabled={saving || draft.siteIds.length === 0}>{saving ? 'Saving…' : 'Save sites and schedule'}</Button>
                    {(assignment?.sites.length ?? 0) > 0 && (
                      <Button type="button" variant="ghost" disabled={saving} onClick={() => { setEditingAssignment(false); setDraft(draftFrom(assignment, catalog)); setAssignmentError(null); setAssignmentNotice(null); }}>
                        Cancel
                      </Button>
                    )}
                  </div>
                </form>
              )}
            </section>

            {canEdit && (
              <section aria-labelledby={`time-clock-pin-${employee.id}`} className="space-y-3">
                <h3 id={`time-clock-pin-${employee.id}`} className="text-sm font-semibold text-neutral-900">Kiosk PIN</h3>
                <fieldset className="space-y-2" disabled={saving}>
                  <legend className="sr-only">PIN choice</legend>
                  {pinChoices.map(([value, label]) => (
                    <label key={value} className="flex min-h-11 items-center gap-2 rounded-lg border p-4 text-sm has-disabled:bg-neutral-50 has-disabled:text-neutral-600">
                      <input
                        type="radio"
                        name={`pin-mode-${employee.id}`}
                        disabled={value === 'worker_self_set' && appStatus !== 'active'}
                        checked={pinChoice === value}
                        onChange={() => { setPinChoice(value); setSaveError(null); }}
                      />
                      {label}
                    </label>
                  ))}
                </fieldset>
                {pinChoice === 'custom' && !pinOnly && (
                  <div>
                    <label htmlFor={`employee-worker-code-${employee.id}`} className="text-sm font-medium">Worker number</label>
                    <input
                      id={`employee-worker-code-${employee.id}`}
                      type="text"
                      value={workerCode}
                      onChange={(event) => { setWorkerCode(event.target.value); setSaveError(null); }}
                      className="mt-1 w-full rounded-md border px-4 py-2 font-mono text-sm uppercase"
                    />
                  </div>
                )}
                {pinChoice === 'custom' && (
                  <div>
                    <label htmlFor={`employee-pin-${employee.id}`} className="text-sm font-medium">
                      {pinOnly ? `PIN (${pinMinimum}–${PIN_MAX} digits)` : 'PIN (4–8 digits)'}
                    </label>
                    <input
                      id={`employee-pin-${employee.id}`}
                      inputMode="numeric"
                      maxLength={PIN_MAX}
                      value={pin}
                      onChange={(event) => { setPin(event.target.value.replace(/\D/g, '').slice(0, PIN_MAX)); setSaveError(null); }}
                      readOnly={saving}
                      autoComplete="off"
                      aria-describedby={pinOnly ? `employee-pin-status-${employee.id}` : undefined}
                      aria-invalid={pinCheck.check.state === 'problem' || undefined}
                      className="mt-1 w-full rounded-md border px-4 py-2 font-mono"
                    />
                    {pinOnly && (
                      <p
                        id={`employee-pin-status-${employee.id}`}
                        role="status"
                        aria-live="polite"
                        className={`mt-1 min-h-10 text-xs ${pinCheck.check.state === 'problem' ? 'text-red-700' : 'text-neutral-600'}`}
                      >
                        {pinCheck.check.state === 'problem' ? pinCheck.check.message : pinCheck.check.state === 'checking' ? 'Checking that PIN…' : WEAK_PIN_RULE}
                      </p>
                    )}
                  </div>
                )}
                {saveError && <p role="alert" className="text-sm text-red-700">{saveError}</p>}
                <Button type="button" disabled={saving || (pinChoice === 'custom' && customPinInvalid)} onClick={() => { void savePin(); }}>
                  {saving ? 'Saving…' : pinChoice === 'worker_self_set' ? 'Ask worker to set PIN' : pinChoice === 'custom' ? 'Save PIN' : 'Generate PIN'}
                </Button>
                {issuedPin && (
                  <div className="rounded-lg border-2 border-emerald-700 bg-emerald-50 p-4">
                    <p className="font-semibold">Shown once — hand this PIN to {employee.first_name} now.</p>
                    {issuedPin.workerCode && (
                      <p className="mt-2 text-sm text-neutral-800">
                        Worker number <span className="font-mono font-semibold">{issuedPin.workerCode}</span>
                      </p>
                    )}
                    <p className="my-2 break-all font-mono text-2xl font-bold tracking-widest">{issuedPin.pin}</p>
                    <div className="flex flex-wrap gap-2">
                      <Button type="button" variant="outline" onClick={() => { void navigator.clipboard?.writeText(issuedPin.pin); }}>Copy PIN</Button>
                      <Button type="button" variant="ghost" onClick={() => setIssuedPin(null)}>Done — I saved it</Button>
                    </div>
                  </div>
                )}
                {credential?.status === 'active' && (
                  <div className="flex flex-wrap gap-2">
                    <Button type="button" variant="outline" disabled={saving} onClick={() => { void disableCredential(); }}>Disable</Button>
                    {credential.locked_until && (
                      <Button type="button" variant="outline" disabled={saving} onClick={() => { void unlockCredential(); }}>Unlock</Button>
                    )}
                  </div>
                )}
              </section>
            )}

            <nav aria-label="Time clock shortcuts" className="flex flex-wrap gap-x-4 gap-y-2 text-sm">
              {links.filter((entry): entry is [string, string] => entry[0] !== null).map(([to, label]) => (
                <Link key={to} className="text-primary-700 underline" to={to}>{label}</Link>
              ))}
            </nav>
          </>
        )}
      </CardContent>
    </Card>
  );
}
