import { useCallback, useEffect, useId, useMemo, useRef, useState, type FormEvent, type KeyboardEvent, type ReactNode } from 'react';
import { Link, useParams, useSearchParams } from 'react-router';
import { ArrowLeft, ArrowRight, Info, LockKeyhole, ShieldCheck, ToggleRight } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { DowngradeConfirmationModal, REASON_MAX_LENGTH } from '@/components/platform/DowngradeConfirmationModal';
import { useEntitlementChange } from '@/components/platform/useEntitlementChange';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Textarea } from '@/components/ui/textarea';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useEntitlements } from '@/hooks/useEntitlements';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { formatDate } from '@/lib/display-date';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { ORGANIZATION_PACKAGE_PATH, companyModulesPath, safeInternalReturnPath } from '@/lib/routes';
import { cn } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  COMPANY_ADDON_KEYS, ENFORCEMENT_LABELS, LEGACY_PLAN_LABEL, PAYER_LABELS, PLAN_KEYS, PLAN_LABELS,
  downgradeItemCount, entitlementView, moduleLabel, platformEntitlementsApi,
  type AppliedEntitlement, type CompanyEntitlement, type CompanyEntitlementChanges, type EnforcementMode,
  type PayerType, type PlanKey, type PlatformCatalog, type StaffAuthEntitlements,
} from '@/services/platform-entitlements';

type Tab = 'overview' | 'change';
interface Draft { plan_key: PlanKey; addon_module_keys: string[]; payer_type: PayerType; enforcement_mode: EnforcementMode }
interface StoredDraft { base: string; draft: Draft; reason: string }

const DRAFT_PREFIX = 'company-package-draft:';
const PREVIEW_DELAY_MS = 350;

function draftFrom(entitlement: CompanyEntitlement, catalog: PlatformCatalog | null): Draft {
  return {
    plan_key: entitlement.plan_key ?? catalog?.plans.default_plan_key ?? 'base',
    addon_module_keys: [...entitlement.addon_module_keys].sort(),
    payer_type: entitlement.payer_type ?? 'firm',
    enforcement_mode: entitlement.enforcement_mode,
  };
}
const baseKey = (entitlement: CompanyEntitlement) => JSON.stringify([
  entitlement.version, entitlement.plan_key, [...entitlement.addon_module_keys].sort(), entitlement.payer_type, entitlement.enforcement_mode,
]);
const sameDraft = (left: Draft, right: Draft) => JSON.stringify(left) === JSON.stringify(right);

/**
 * What the save sends. Assigning a legacy client sends every setting; an
 * assigned package sends only what changed, so a payer-only save can't
 * overwrite someone else's concurrent enforcement change.
 */
function changesFor(draft: Draft, initial: Draft, legacy: boolean, today: string): CompanyEntitlementChanges {
  if (legacy) return { ...draft, effective_on: today };
  const changes: CompanyEntitlementChanges = { effective_on: today };
  if (draft.plan_key !== initial.plan_key) changes.plan_key = draft.plan_key;
  if (JSON.stringify(draft.addon_module_keys) !== JSON.stringify(initial.addon_module_keys)) changes.addon_module_keys = draft.addon_module_keys;
  if (draft.payer_type !== initial.payer_type) changes.payer_type = draft.payer_type;
  if (draft.enforcement_mode !== initial.enforcement_mode) changes.enforcement_mode = draft.enforcement_mode;
  return changes;
}

/** One line on what the change is, naming only what actually changes. */
function summarize(entitlement: CompanyEntitlement, draft: Draft, initial: Draft): string {
  const parts: string[] = [];
  if (entitlement.legacy || draft.plan_key !== initial.plan_key) {
    parts.push(`${entitlement.plan_key && !entitlement.legacy ? PLAN_LABELS[entitlement.plan_key] : 'No plan'} to ${PLAN_LABELS[draft.plan_key]}`);
  }
  if (JSON.stringify(draft.addon_module_keys) !== JSON.stringify(initial.addon_module_keys)) parts.push('add-ons change');
  if (draft.payer_type !== initial.payer_type) parts.push(`${PAYER_LABELS[initial.payer_type]} to ${PAYER_LABELS[draft.payer_type].toLowerCase()}`);
  if (draft.enforcement_mode !== initial.enforcement_mode) parts.push(`${ENFORCEMENT_LABELS[initial.enforcement_mode]} to ${ENFORCEMENT_LABELS[draft.enforcement_mode].toLowerCase()}`);
  const line = parts.join('; ');
  return line.charAt(0).toUpperCase() + line.slice(1);
}

function readStoredDraft(companyId: number): StoredDraft | null {
  try {
    const raw = window.sessionStorage.getItem(DRAFT_PREFIX + companyId);
    return raw ? JSON.parse(raw) as StoredDraft : null;
  } catch { return null; }
}
function writeStoredDraft(companyId: number, value: StoredDraft | null) {
  try {
    if (value) window.sessionStorage.setItem(DRAFT_PREFIX + companyId, JSON.stringify(value));
    else window.sessionStorage.removeItem(DRAFT_PREFIX + companyId);
  } catch { /* Storage can be unavailable; the draft then lives only on this page. */ }
}

/** A read-only package from the /auth/me staff summary, for staff the entitlements API doesn't answer (accountants). */
function fromSummary(summary: StaffAuthEntitlements, companyId: number, companyName: string): CompanyEntitlement {
  // A practice copy holds no entitlements: not legacy, no plan, and no modules at all (not even Core Payroll).
  const practiceCopy = summary.company_legacy === false && !summary.company_plan && (summary.company_modules ?? []).length === 0;
  return {
    company_id: companyId, company_name: companyName, organization_id: summary.organization_id,
    legacy: summary.company_legacy === true, practice_copy: practiceCopy, demo: false, version: null, effective_on: null,
    plan_key: summary.company_plan, plan_label: summary.company_plan ? PLAN_LABELS[summary.company_plan] : null,
    addon_module_keys: summary.company_addons ?? [], payer_type: summary.payer_type,
    enforcement_mode: summary.enforcement_mode ?? 'advisory', organization_enforcement_mode: summary.organization_enforcement_mode,
    limits: {}, module_keys: summary.company_modules ?? [], organization_module_keys: summary.organization_modules,
  };
}

export function CompanyPackage() {
  const { companyId } = useParams();
  return <PackageLoader key={companyId} companyId={Number(companyId)} />;
}

function PackageLoader({ companyId }: { companyId: number }) {
  const { isSuperAdmin, hasCapability } = useAuth();
  const { activeCompany } = useCompany();
  const { staff, viewAs, describesCompany } = useEntitlements();
  // Accountants granted client management for this client read the API like managers do.
  const delegatedAdministration = useSelectedCompanyCapability('manage_client_administration', companyId);
  const [attempt, setAttempt] = useState(0);
  const [catalog, setCatalog] = useState<PlatformCatalog | null>(null);
  const [state, setState] = useState<{ entitlement: CompanyEntitlement } | { error: string; forbidden: boolean } | null>(null);
  const readsApi = hasCapability('manage_client_administration') || delegatedAdministration;
  const summary = staff && describesCompany(companyId) ? staff : null;

  useEffect(() => {
    const controller = new AbortController();
    void platformEntitlementsApi.catalog(controller.signal)
      .then((data) => { if (!controller.signal.aborted) setCatalog(data); })
      .catch(() => { /* Labels fall back to the built-in names. */ });
    return () => controller.abort();
  }, []);

  useEffect(() => {
    if (!readsApi) return;
    const controller = new AbortController();
    platformEntitlementsApi.company(companyId, controller.signal).then(
      (entitlement) => { if (!controller.signal.aborted) setState({ entitlement }); },
      (problem: unknown) => {
        if (controller.signal.aborted) return;
        const forbidden = problem instanceof ApiError && (problem.status === 403 || problem.status === 404);
        // A 409 explains itself, for example a test workspace whose copy is still being prepared.
        const explained = problem instanceof ApiError && problem.status === 409 && problem.message;
        setState({
          forbidden,
          error: forbidden ? "This client's package isn't available to your login."
            : explained || 'The company package could not be loaded.',
        });
      },
    );
    return () => controller.abort();
  }, [companyId, readsApi, attempt]);

  const header = <Header title="Company package"
    description="The plan, add-ons, who pays, and whether the plan is enforced for this client. Prices are never shown here." />;

  if (!readsApi) {
    if (!summary) {
      return <>{header}<div className="mx-auto max-w-5xl space-y-3 p-4 sm:p-6 lg:p-8">
        <Alert tone="info">Select this client from the client switcher to see its package.</Alert>
      </div></>;
    }
    return <PackageView companyId={companyId} entitlement={fromSummary(summary, companyId, activeCompany?.id === companyId ? activeCompany.name : 'This client')}
      catalog={catalog} canEdit={false} viewAs={viewAs} header={header} onSaved={() => undefined} />;
  }
  if (!state) return <>{header}<WorkspaceLoader label="Loading company package" /></>;
  if ('error' in state) {
    return <>{header}<div className="mx-auto max-w-5xl space-y-3 p-4 sm:p-6 lg:p-8">
      <Alert tone={state.forbidden ? 'info' : 'error'} role="alert">{state.error}</Alert>
      {!state.forbidden && <Button variant="outline" onClick={() => { setState(null); setAttempt((value) => value + 1); }}>Try again</Button>}
    </div></>;
  }
  return <PackageView companyId={companyId} entitlement={state.entitlement} catalog={catalog}
    canEdit={isSuperAdmin && !viewAs && !state.entitlement.practice_copy} viewAs={viewAs} header={header}
    onSaved={(entitlement) => setState({ entitlement })} />;
}

function PackageView({ companyId, entitlement, catalog, canEdit, viewAs, header, onSaved }: {
  companyId: number; entitlement: CompanyEntitlement; catalog: PlatformCatalog | null; canEdit: boolean; viewAs: boolean;
  header: ReactNode; onSaved: (entitlement: CompanyEntitlement) => void;
}) {
  const { refreshUser } = useAuth();
  const [params, setParams] = useSearchParams();
  const tab: Tab = canEdit && params.get('tab') === 'change' ? 'change' : 'overview';
  const [saved, setSaved] = useState('');
  const savedRef = useRef<HTMLDivElement>(null);

  function selectTab(next: Tab) {
    setParams((current) => {
      const updated = new URLSearchParams(current);
      if (next === 'change') updated.set('tab', 'change');
      else updated.delete('tab');
      return updated;
    });
  }

  // Arrow, Home and End keys move between tabs (WAI-ARIA tabs pattern).
  function moveTab(event: KeyboardEvent<HTMLDivElement>) {
    const next: Tab | null = event.key === 'ArrowLeft' || event.key === 'Home' ? 'overview'
      : event.key === 'ArrowRight' || event.key === 'End' ? 'change' : null;
    if (!next) return;
    event.preventDefault();
    selectTab(next);
    document.getElementById(`package-tab-${next}`)?.focus();
  }

  // Opened from Organization package's managed companies: offer the way back, filters and all.
  const returnTo = safeInternalReturnPath(params.get('return_to'), '');
  const backToOrganization = returnTo.split('?')[0] === ORGANIZATION_PACKAGE_PATH ? returnTo : null;

  return (
    <>
      {header}
      <div className="mx-auto max-w-5xl space-y-5 p-4 sm:p-6 lg:p-8">
        {backToOrganization && (
          <Link to={backToOrganization} className="inline-flex min-h-11 items-center gap-1.5 text-sm font-medium text-primary-700 underline-offset-4 hover:underline sm:min-h-0">
            <ArrowLeft aria-hidden="true" className="h-4 w-4" /> Back to organization package
          </Link>
        )}
        {canEdit && (
          <div role="tablist" aria-label="Company package views" onKeyDown={moveTab} className="grid w-full grid-cols-2 rounded-xl border border-neutral-200 bg-neutral-100 p-1 sm:inline-grid sm:w-auto">
            {(['overview', 'change'] as const).map((value) => (
              <button key={value} type="button" role="tab" aria-selected={tab === value} aria-controls={`package-${value}`} id={`package-tab-${value}`}
                tabIndex={tab === value ? 0 : -1}
                onClick={() => selectTab(value)}
                className={cn('min-h-11 rounded-lg px-4 text-sm font-medium transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 sm:min-h-10',
                  tab === value ? 'bg-white text-neutral-950 shadow-xs' : 'text-neutral-600 hover:text-neutral-900')}>
                {value === 'overview' ? 'Overview' : 'Change package'}
              </button>
            ))}
          </div>
        )}
        <div ref={savedRef} tabIndex={-1} className="outline-none">
          {saved && <Alert tone="success" role="status">{saved}</Alert>}
        </div>
        {tab === 'overview'
          ? <div id="package-overview" role={canEdit ? 'tabpanel' : undefined} aria-labelledby={canEdit ? 'package-tab-overview' : undefined} className="space-y-5">
            <PackageOverview companyId={companyId} entitlement={entitlement} catalog={catalog} canEdit={canEdit} viewAs={viewAs}
              onChange={() => { setSaved(''); selectTab('change'); }} />
          </div>
          : <div id="package-change" role="tabpanel" aria-labelledby="package-tab-change">
            <ChangePackage companyId={companyId} entitlement={entitlement} catalog={catalog}
              onCancel={() => selectTab('overview')}
              onSaved={(applied, turnedOff) => {
                onSaved(entitlementView(applied));
                setSaved(turnedOff > 0
                  ? `Package saved. ${turnedOff} ${turnedOff === 1 ? 'item was' : 'items were'} turned off; their records are kept.`
                  : 'Package saved. Nothing was turned on or off.');
                selectTab('overview');
                void refreshUser().catch(() => undefined);
                requestAnimationFrame(() => savedRef.current?.focus());
              }} />
          </div>}
      </div>
    </>
  );
}

function Fact({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="min-w-0">
      <dt className="text-xs font-semibold text-neutral-600">{label}</dt>
      <dd className="mt-1.5 flex min-h-7 flex-col items-start gap-1.5">{children}</dd>
    </div>
  );
}

function PlanBadge({ entitlement }: { entitlement: Pick<CompanyEntitlement, 'legacy' | 'plan_key' | 'practice_copy'> }) {
  if (entitlement.practice_copy) return <Badge variant="outline">Practice copy · no package</Badge>;
  if (entitlement.legacy || !entitlement.plan_key) return <Badge variant="warning">{LEGACY_PLAN_LABEL}</Badge>;
  return <Badge variant="info">{PLAN_LABELS[entitlement.plan_key]}</Badge>;
}

function PackageOverview({ companyId, entitlement, catalog, canEdit, viewAs, onChange }: {
  companyId: number; entitlement: CompanyEntitlement; catalog: PlatformCatalog | null; canEdit: boolean; viewAs: boolean; onChange: () => void;
}) {
  const enforced = entitlement.enforcement_mode === 'enforced';
  const included = entitlement.module_keys;
  const fromOrganization = entitlement.organization_module_keys;
  const description = (key: string) => catalog?.modules.modules.find((item) => item.key === key)?.description;

  return (
    <>
      <Card>
        <CardHeader className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <CardTitle>Current package</CardTitle>
          {canEdit && <Button variant="outline" onClick={onChange}>Change package</Button>}
        </CardHeader>
        <CardContent className="space-y-4">
          <dl className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
            <Fact label="Plan"><PlanBadge entitlement={entitlement} /></Fact>
            <Fact label="Add-ons">
              {entitlement.addon_module_keys.length
                ? entitlement.addon_module_keys.map((key) => <Badge key={key} variant="default">{moduleLabel(key, catalog)}</Badge>)
                : <span className="text-sm text-neutral-700">None</span>}
            </Fact>
            <Fact label="Who pays">
              {entitlement.payer_type ? <Badge variant="default">{PAYER_LABELS[entitlement.payer_type]}</Badge> : <span className="text-sm text-neutral-700">Not set</span>}
            </Fact>
            <Fact label="Plan enforcement">
              <Badge variant={enforced ? 'default' : 'outline'}>
                {enforced && <LockKeyhole aria-hidden="true" className="mr-1 h-3 w-3" />}
                {ENFORCEMENT_LABELS[entitlement.enforcement_mode]}
              </Badge>
            </Fact>
          </dl>
          {entitlement.effective_on && (
            <p className="text-sm text-neutral-600">In effect since {formatDate(entitlement.effective_on)} (Guam, ChST)</p>
          )}
          {entitlement.practice_copy
            ? <Alert tone="info">Practice copies don’t have a package. Modules stay off in practice copies.</Alert>
            : entitlement.legacy
              ? <Alert tone="info">
                This client doesn’t have a plan yet. Nothing is limited: it keeps everything it uses today, and the plan isn’t
                enforced (advisory). {canEdit ? 'Choose Change package to assign one.' : 'A platform administrator can assign one.'}
              </Alert>
              : enforced
                ? <p className="text-sm leading-6 text-neutral-700">Enforced: only modules in this plan can be turned on. Modules already on keep working until someone turns them off.</p>
                : <p className="text-sm leading-6 text-neutral-700">Advisory: modules outside the plan still work. Modules marks the ones that aren’t in the plan.</p>}
        </CardContent>
      </Card>

      {!entitlement.practice_copy && (
        <Card>
          <CardHeader><CardTitle>What’s included</CardTitle></CardHeader>
          <CardContent className="space-y-4">
            <ul className="divide-y divide-neutral-200">
              {included.map((key) => (
                <li key={key} className="py-2.5 first:pt-0 last:pb-0">
                  <p className="text-sm font-medium text-neutral-950">{moduleLabel(key, catalog)}</p>
                  {description(key) && <p className="mt-0.5 text-sm text-neutral-600">{description(key)}</p>}
                </li>
              ))}
            </ul>
            {fromOrganization.length > 0 && (
              <p className="text-sm text-neutral-600">
                From the organization: {fromOrganization.map((key) => moduleLabel(key, catalog)).join(', ')}
              </p>
            )}
          </CardContent>
        </Card>
      )}

      <Card>
        <CardContent className="flex flex-col gap-3 pt-4 sm:flex-row sm:items-center sm:justify-between sm:pt-5">
          <div className="flex min-w-0 gap-3">
            <ToggleRight aria-hidden="true" className="mt-0.5 h-5 w-5 flex-none text-primary-700" />
            <p className="text-sm leading-6 text-neutral-700">
              Modules is where features are turned on and off, after their readiness checks pass. Changing the package
              never turns a module on by itself.
            </p>
          </div>
          <Link to={companyModulesPath(companyId)}
            className="inline-flex min-h-11 flex-none items-center justify-center gap-1.5 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10">
            Open company modules <ArrowRight aria-hidden="true" className="h-4 w-4" />
          </Link>
        </CardContent>
      </Card>

      {!canEdit && (
        <p className="flex gap-2 text-sm leading-6 text-neutral-600">
          <Info aria-hidden="true" className="mt-1 h-4 w-4 flex-none" />
          {viewAs
            ? 'You’re in a support view, so this page is read only.'
            : 'Only a platform administrator can change a client’s package. Ask one if this client needs a different plan or add-on.'}
        </p>
      )}
    </>
  );
}

function ChoiceCard({ name, value, checked, onChange, type = 'radio', title, detail, disabled }: {
  name: string; value: string; checked: boolean; onChange: (checked: boolean) => void; type?: 'radio' | 'checkbox';
  title: string; detail?: ReactNode; disabled?: boolean;
}) {
  const id = useId();
  return (
    <label htmlFor={id} className={cn(
      'flex min-h-11 cursor-pointer items-start gap-3 rounded-xl border p-3 transition-colors',
      checked ? 'border-primary-300 bg-primary-50/60' : 'border-neutral-200 bg-white hover:border-neutral-300',
      disabled && 'cursor-not-allowed opacity-60',
    )}>
      <input id={id} type={type} name={name} value={value} checked={checked} disabled={disabled}
        onChange={(event) => onChange(event.target.checked)} className="mt-0.5 h-5 w-5 flex-none accent-primary-700" />
      <span className="min-w-0">
        <span className="block text-sm font-semibold text-neutral-950">{title}</span>
        {detail && <span className="mt-0.5 block text-sm text-neutral-600">{detail}</span>}
      </span>
    </label>
  );
}

function ChangePackage({ companyId, entitlement, catalog, onCancel, onSaved }: {
  companyId: number; entitlement: CompanyEntitlement; catalog: PlatformCatalog | null;
  onCancel: () => void; onSaved: (applied: AppliedEntitlement<CompanyEntitlement>, turnedOff: number) => void;
}) {
  const base = baseKey(entitlement);
  const initial = useMemo(() => draftFrom(entitlement, catalog), [entitlement, catalog]);
  const [restored] = useState(() => {
    const stored = readStoredDraft(companyId);
    return stored && stored.base === base ? stored : null;
  });
  const [draft, setDraft] = useState<Draft>(restored?.draft ?? initial);
  const [reason, setReason] = useState(restored?.reason ?? '');
  const [showRestored, setShowRestored] = useState(Boolean(restored));
  const reasonId = useId();
  const dateId = useId();
  // Package changes take effect on Guam today only.
  const today = guamBusinessDate();
  const edited = !sameDraft(draft, initial);
  // A legacy client can be assigned the preselected defaults without editing anything.
  const changed = edited || entitlement.legacy;
  const confirmedCount = useRef(0);
  const previewTimer = useRef<number | undefined>(undefined);

  const changes = useMemo(() => changesFor(draft, initial, entitlement.legacy, today), [draft, initial, entitlement.legacy, today]);
  const previewRequest = useCallback((next: CompanyEntitlementChanges) => platformEntitlementsApi.previewCompany(companyId, next), [companyId]);
  const sendRequest = useCallback((token: string, write: Parameters<typeof platformEntitlementsApi.sendCompanyWithToken>[2]) =>
    platformEntitlementsApi.sendCompanyWithToken(token, companyId, write), [companyId]);
  const savedDraft = useRef(false);
  const handleSaved = useCallback((applied: AppliedEntitlement<CompanyEntitlement>) => {
    savedDraft.current = true;
    writeStoredDraft(companyId, null);
    onSaved(applied, confirmedCount.current);
  }, [companyId, onSaved]);
  const flow = useEntitlementChange<CompanyEntitlementChanges, CompanyEntitlement>({ previewRequest, sendRequest, onSaved: handleSaved });
  const { runPreview, reset } = flow;

  // Keep the draft across reload, back and sign-in until it is saved or discarded.
  // Only real edits count: opening a legacy client must not leave a draft behind.
  useEffect(() => {
    if (savedDraft.current) return;
    writeStoredDraft(companyId, edited || reason.trim() ? { base, draft, reason } : null);
  }, [base, companyId, draft, edited, reason]);

  // Live dry-run preview of the draft.
  useEffect(() => {
    if (!changed) { reset(); return; }
    previewTimer.current = window.setTimeout(() => { void runPreview(changes); }, PREVIEW_DELAY_MS);
    return () => window.clearTimeout(previewTimer.current);
  }, [changed, changes, reset, runPreview]);

  function discard() {
    writeStoredDraft(companyId, null);
    setDraft(initial);
    setReason('');
    setShowRestored(false);
    reset();
  }

  function submit(event: FormEvent) {
    event.preventDefault();
    if (!changed || !reason.trim() || flow.saving) return;
    // Save previews these exact changes itself; a pending live preview would only race it.
    window.clearTimeout(previewTimer.current);
    confirmedCount.current = 0;
    void flow.save(changes, reason.trim());
  }

  const preview = flow.previewFor && JSON.stringify(flow.previewFor) === JSON.stringify(changes) ? flow.preview : null;
  const before = new Set(preview?.current.module_keys ?? entitlement.module_keys);
  const after = preview?.proposed.module_keys;
  const added = after?.filter((key) => !before.has(key)) ?? [];
  const removed = after ? [...before].filter((key) => !after.includes(key)) : [];
  const turningOff = downgradeItemCount(preview?.conflicts);
  const plans = catalog?.plans.plans ?? PLAN_KEYS.map((key) => ({ key, label: PLAN_LABELS[key], module_keys: [] as string[] }));
  const addons = catalog?.plans.company_addons ?? COMPANY_ADDON_KEYS.map((key) => ({ key, label: moduleLabel(key) }));
  const failure = flow.confirmation ? null : flow.failure;
  const planDetail = (moduleKeys: string[]) => moduleKeys.length ? moduleKeys.map((key) => moduleLabel(key, catalog)).join(' + ') : undefined;

  return (<>
    <form className="space-y-5" onSubmit={submit} aria-label="Change package">
      {showRestored && (
        <Alert tone="info" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>We kept your unsaved changes from before.</span>
          <Button type="button" variant="ghost" size="sm" onClick={discard}>Discard them</Button>
        </Alert>
      )}
      <fieldset disabled={flow.saving} className="min-w-0 space-y-5">
        <Card>
          <CardHeader><CardTitle>Plan</CardTitle></CardHeader>
          <CardContent className="grid gap-3 sm:grid-cols-3">
            {plans.map((plan) => (
              <ChoiceCard key={plan.key} name="plan_key" value={plan.key} checked={draft.plan_key === plan.key} title={plan.label}
                detail={planDetail(plan.module_keys)} onChange={() => setDraft((current) => ({ ...current, plan_key: plan.key }))} />
            ))}
          </CardContent>
        </Card>

        <Card>
          <CardHeader><CardTitle>Add-ons</CardTitle></CardHeader>
          <CardContent className="grid gap-3 sm:grid-cols-3">
            {addons.map((addon) => {
              const placeholder = catalog?.modules.modules.find((item) => item.key === addon.key)?.placeholder ?? addon.key === 'company.certified_payroll';
              return <ChoiceCard key={addon.key} type="checkbox" name="addon_module_keys" value={addon.key} title={addon.label}
                detail={placeholder ? 'Reserved. No features use it yet.' : undefined}
                checked={draft.addon_module_keys.includes(addon.key)}
                onChange={(checked) => setDraft((current) => ({
                  ...current,
                  addon_module_keys: (checked ? [...current.addon_module_keys, addon.key] : current.addon_module_keys.filter((key) => key !== addon.key)).sort(),
                }))} />;
            })}
          </CardContent>
        </Card>

        <div className="grid gap-5 lg:grid-cols-2">
          <Card>
            <CardHeader><CardTitle>Who pays</CardTitle></CardHeader>
            <CardContent className="grid gap-3 sm:grid-cols-2">
              {(['firm', 'client'] as const).map((value) => (
                <ChoiceCard key={value} name="payer_type" value={value} checked={draft.payer_type === value} title={PAYER_LABELS[value]}
                  onChange={() => setDraft((current) => ({ ...current, payer_type: value }))} />
              ))}
            </CardContent>
          </Card>
          <Card>
            <CardHeader><CardTitle>Plan enforcement</CardTitle></CardHeader>
            <CardContent className="grid gap-3 sm:grid-cols-2">
              <ChoiceCard name="enforcement_mode" value="advisory" checked={draft.enforcement_mode === 'advisory'} title="Advisory"
                detail="Modules outside the plan still work." onChange={() => setDraft((current) => ({ ...current, enforcement_mode: 'advisory' }))} />
              <ChoiceCard name="enforcement_mode" value="enforced" checked={draft.enforcement_mode === 'enforced'} title="Enforced"
                detail="Only modules in the plan can be turned on." onChange={() => setDraft((current) => ({ ...current, enforcement_mode: 'enforced' }))} />
            </CardContent>
          </Card>
        </div>

        <Card>
          <CardHeader><CardTitle>What this changes</CardTitle></CardHeader>
          <CardContent className="space-y-3" aria-live="polite">
            <div className="min-h-12 space-y-2 text-sm leading-6 text-neutral-700">
              {!changed ? <p>No changes yet. Pick a different plan, add-on, payer or enforcement above.</p>
                : flow.previewError ? <p role="alert" className="text-danger-700">{flow.previewError}</p>
                  : !preview ? <p role="status">Checking what this changes…</p>
                    : <>
                      <p>
                        {added.length > 0 && <>Adds {added.map((key) => moduleLabel(key, catalog)).join(', ')}. </>}
                        {removed.length > 0 && <>Removes {removed.map((key) => moduleLabel(key, catalog)).join(', ')}. </>}
                        {added.length === 0 && removed.length === 0 && 'The included modules stay the same. '}
                      </p>
                      {turningOff > 0
                        ? <p className="font-medium text-warning-900">Saving turns off {turningOff} {turningOff === 1 ? 'item' : 'items'} in use. You’ll review {turningOff === 1 ? 'it' : 'them'} before anything changes.</p>
                        : <p>Nothing in use is turned off.</p>}
                      {added.length > 0 && <p>Adding a module doesn’t turn anything on. Turn features on from Modules when their checks pass.</p>}
                    </>}
            </div>
          </CardContent>
        </Card>

        <Card>
          <CardHeader><CardTitle>Save package</CardTitle></CardHeader>
          <CardContent className="space-y-4">
            <div className="space-y-1">
              <p id={dateId} className="text-sm font-semibold text-neutral-950">Effective date · Guam (ChST)</p>
              <p className="text-sm text-neutral-700" aria-describedby={dateId}>Today, {formatDate(today, { includeWeekday: true })}</p>
              <p className="text-sm text-neutral-600">Package changes take effect right away on Guam’s today. Earlier or later dates aren’t available.</p>
            </div>
            <div className="space-y-1.5">
              <label htmlFor={reasonId} className="text-sm font-semibold">Reason for this change</label>
              <Textarea id={reasonId} required maxLength={REASON_MAX_LENGTH} className="text-base" value={reason}
                onChange={(event) => setReason(event.target.value)} />
            </div>
            <p className="flex gap-2 text-sm text-neutral-600">
              <ShieldCheck aria-hidden="true" className="mt-0.5 h-4 w-4 flex-none" />
              You’ll confirm it’s you with your second sign-in step before the change is saved.
            </p>
            <div className="flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
              <Button type="button" variant="ghost" onClick={() => { discard(); onCancel(); }}>Discard changes</Button>
              {failure?.kind === 'lock_conflict'
                ? <Button type="button" loading={flow.saving} disabled={!reason.trim()} onClick={() => void flow.retry(reason.trim())}>Try again</Button>
                : <Button type="submit" loading={flow.saving} disabled={!changed || !reason.trim()}>Save package</Button>}
            </div>
            {/* Below the buttons, so a refusal never moves the button that was just pressed (UI-07). */}
            {failure && <Alert tone={failure.kind === 'lock_conflict' ? 'warning' : 'error'} role="alert">{failure.message}</Alert>}
          </CardContent>
        </Card>
      </fieldset>
    </form>

    {/* Outside the form: the modal's own form would otherwise bubble its submit through the portal. */}
    {flow.confirmation && (
        <DowngradeConfirmationModal
          subject={entitlement.company_name}
          changeSummary={summarize(entitlement, draft, initial)}
          conflicts={flow.confirmation.conflicts}
          initialReason={flow.confirmation.reason}
          refreshed={flow.confirmation.refreshed}
          busy={flow.saving || flow.previewing}
          failure={flow.failure}
          onCancel={flow.cancelConfirmation}
          onRetry={(retryReason) => { setReason(retryReason); void flow.retry(retryReason); }}
          onConfirm={(confirmedReason) => {
            confirmedCount.current = downgradeItemCount(flow.confirmation?.conflicts);
            setReason(confirmedReason);
            void flow.confirm(confirmedReason);
          }} />
    )}
  </>);
}
