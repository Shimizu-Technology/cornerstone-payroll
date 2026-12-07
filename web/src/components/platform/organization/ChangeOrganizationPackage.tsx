import { useCallback, useEffect, useId, useMemo, useRef, useState, type FormEvent, type ReactNode } from 'react';
import { ShieldCheck } from 'lucide-react';
import { DowngradeConfirmationModal, REASON_MAX_LENGTH } from '@/components/platform/DowngradeConfirmationModal';
import { useEntitlementChange } from '@/components/platform/useEntitlementChange';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Textarea } from '@/components/ui/textarea';
import { formatDate } from '@/lib/display-date';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { cn } from '@/lib/utils';
import {
  ENFORCEMENT_LABELS, downgradeItemCount, entitlementView, moduleLabel, platformEntitlementsApi,
  type AppliedEntitlement, type EnforcementMode, type OrganizationEntitlement, type OrganizationEntitlementChanges,
  type OrganizationEntitlementView, type PlatformCatalog,
} from '@/services/platform-entitlements';
import { ORGANIZATION_ADDON_KEYS, impliedBy } from './packageModules';

/** Limits as typed; null is No limit (client and staff seats only), so clearing the box never means unlimited. */
interface Draft {
  enabled_module_keys: string[];
  enforcement_mode: EnforcementMode;
  client_limit: string | null;
  staff_seat_limit: string | null;
  seasonal_seat_limit: string;
  seasonal_seats_active_until: string;
}
interface StoredDraft { base: string; draft: Draft; reason: string }
type LimitKey = 'client_limit' | 'staff_seat_limit' | 'seasonal_seat_limit';

const DRAFT_PREFIX = 'organization-package-draft:';
const PREVIEW_DELAY_MS = 350;
// The API's client limit ceiling; seats get the same sane upper bound.
const MAX_LIMIT = 2_147_483_647;

const limitText = (value: number | null | undefined) => (value === null || value === undefined ? null : String(value));

function draftFrom(entitlement: OrganizationEntitlement): Draft {
  return {
    enabled_module_keys: [...entitlement.enabled_module_keys].sort(),
    enforcement_mode: entitlement.enforcement_mode,
    client_limit: limitText(entitlement.limits.client_limit),
    staff_seat_limit: limitText(entitlement.limits.staff_seat_limit),
    seasonal_seat_limit: String(entitlement.limits.seasonal_seat_limit ?? 0),
    seasonal_seats_active_until: entitlement.seasonal_seats_active_until ?? '',
  };
}
const baseKey = (entitlement: OrganizationEntitlement) => JSON.stringify([
  entitlement.version, [...entitlement.enabled_module_keys].sort(), entitlement.enforcement_mode, entitlement.limits,
  entitlement.seasonal_seats_active_until,
]);
const sameDraft = (left: Draft, right: Draft) => JSON.stringify(left) === JSON.stringify(right);
const storageKey = (userId: number, organizationId: number) => `${DRAFT_PREFIX}${userId}:${organizationId}`;

/** A whole number within the API's bounds, or the reason it isn't. null is No limit. */
function limitError(key: LimitKey, value: string | null): string | null {
  if (value === null) return null;
  if (value === '') return key === 'seasonal_seat_limit' ? 'Enter 0 or more seats.' : 'Enter a number, or choose No limit.';
  if (!/^\d+$/.test(value)) return 'Enter a whole number.';
  const number = Number(value);
  if (!Number.isSafeInteger(number) || number > MAX_LIMIT) return 'That number is too large.';
  if (key === 'seasonal_seat_limit') return null;
  if (number < 1) return 'Enter 1 or more, or choose No limit.';
  return null;
}
const toLimit = (value: string | null) => (value === null ? null : Number(value));

/**
 * What the save sends. Assigning a legacy organization sends every setting;
 * an assigned package sends only what changed, so a limit-only save can't
 * overwrite someone else's concurrent enforcement change.
 */
function changesFor(draft: Draft, initial: Draft, legacy: boolean, today: string): OrganizationEntitlementChanges {
  const changes: OrganizationEntitlementChanges = { effective_on: today };
  const limits: Record<string, number | null> = {};
  for (const key of ['client_limit', 'staff_seat_limit', 'seasonal_seat_limit'] as const) {
    if (legacy || draft[key] !== initial[key]) limits[key] = toLimit(draft[key]);
  }
  if (legacy || JSON.stringify(draft.enabled_module_keys) !== JSON.stringify(initial.enabled_module_keys)) {
    changes.enabled_module_keys = draft.enabled_module_keys;
  }
  if (legacy || draft.enforcement_mode !== initial.enforcement_mode) changes.enforcement_mode = draft.enforcement_mode;
  if (Object.keys(limits).length) changes.limits = limits;
  if (legacy || draft.seasonal_seats_active_until !== initial.seasonal_seats_active_until) {
    changes.seasonal_seats_active_until = draft.seasonal_seats_active_until || null;
  }
  return changes;
}

/** One line on what the change is, naming only what actually changes. */
function summarize(draft: Draft, initial: Draft, catalog: PlatformCatalog | null): string {
  const parts: string[] = [];
  const removed = initial.enabled_module_keys.filter((key) => !draft.enabled_module_keys.includes(key));
  const added = draft.enabled_module_keys.filter((key) => !initial.enabled_module_keys.includes(key));
  if (added.length) parts.push(`adds ${added.map((key) => moduleLabel(key, catalog)).join(', ')}`);
  if (removed.length) parts.push(`removes ${removed.map((key) => moduleLabel(key, catalog)).join(', ')}`);
  if (draft.client_limit !== initial.client_limit) parts.push(`client limit ${draft.client_limit || 'no limit'}`);
  if (draft.staff_seat_limit !== initial.staff_seat_limit) parts.push(`staff seats ${draft.staff_seat_limit || 'no limit'}`);
  if (draft.seasonal_seat_limit !== initial.seasonal_seat_limit) parts.push(`seasonal seats ${draft.seasonal_seat_limit || '0'}`);
  if (draft.seasonal_seats_active_until !== initial.seasonal_seats_active_until) {
    parts.push(draft.seasonal_seats_active_until ? `seasonal seats through ${formatDate(draft.seasonal_seats_active_until)} (Guam, ChST)` : 'no seasonal end date');
  }
  if (draft.enforcement_mode !== initial.enforcement_mode) {
    parts.push(`${ENFORCEMENT_LABELS[initial.enforcement_mode]} to ${ENFORCEMENT_LABELS[draft.enforcement_mode].toLowerCase()}`);
  }
  const line = parts.join('; ');
  return line ? line.charAt(0).toUpperCase() + line.slice(1) : 'Package details change';
}

function readStoredDraft(key: string): StoredDraft | null {
  try {
    const raw = window.sessionStorage.getItem(key);
    return raw ? JSON.parse(raw) as StoredDraft : null;
  } catch { return null; }
}
function writeStoredDraft(key: string, value: StoredDraft | null) {
  try {
    if (value) window.sessionStorage.setItem(key, JSON.stringify(value));
    else window.sessionStorage.removeItem(key);
  } catch { /* Storage can be unavailable; the draft then lives only on this page. */ }
}

function ChoiceCard({ name, value, checked, onChange, type = 'radio', title, detail }: {
  name: string; value: string; checked: boolean; onChange: (checked: boolean) => void; type?: 'radio' | 'checkbox';
  title: string; detail?: ReactNode;
}) {
  const id = useId();
  return (
    <label htmlFor={id} className={cn(
      'flex min-h-11 cursor-pointer items-start gap-3 rounded-xl border p-3 transition-colors',
      checked ? 'border-primary-300 bg-primary-50/60' : 'border-neutral-200 bg-white hover:border-neutral-300',
    )}>
      <input id={id} type={type} name={name} value={value} checked={checked}
        onChange={(event) => onChange(event.target.checked)} className="mt-0.5 h-5 w-5 flex-none accent-primary-700" />
      <span className="min-w-0">
        <span className="block text-sm font-semibold text-neutral-950">{title}</span>
        {detail && <span className="mt-0.5 block text-sm text-neutral-600">{detail}</span>}
      </span>
    </label>
  );
}

function LimitField({ label, value, onChange, error, allowUnlimited, today, min }: {
  label: string; value: string | null; onChange: (value: string | null) => void; error: string | null; allowUnlimited: boolean; today: ReactNode; min: number;
}) {
  const inputId = useId();
  const noteId = useId();
  const errorId = useId();
  const [lastNumber, setLastNumber] = useState(value || String(Math.max(min, 1)));
  const unlimited = allowUnlimited && value === null;
  // Follow the value however it changes (typing, a restored or discarded draft), so No limit off brings back the current number.
  useEffect(() => { if (value) setLastNumber(value); }, [value]);
  return (
    <div className="min-w-0 space-y-1.5">
      <label htmlFor={inputId} className="text-sm font-semibold text-neutral-950">{label}</label>
      <input id={inputId} type="number" inputMode="numeric" min={min} step={1} value={value ?? ''} disabled={unlimited}
        aria-invalid={error ? true : undefined} aria-describedby={error ? `${noteId} ${errorId}` : noteId}
        onChange={(event) => onChange(event.target.value)}
        onWheel={(event) => event.currentTarget.blur()}
        className="min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 text-base tabular-nums disabled:bg-neutral-100 disabled:text-neutral-500 focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 sm:min-h-10" />
      {allowUnlimited && (
        <label className="flex min-h-11 cursor-pointer items-center gap-2 text-sm text-neutral-800 sm:min-h-9">
          <input type="checkbox" checked={unlimited} className="h-5 w-5 accent-primary-700"
            onChange={(event) => onChange(event.target.checked ? null : lastNumber)} />
          No limit
        </label>
      )}
      <p id={noteId} className="text-sm text-neutral-600">{today}</p>
      {/* Space for the message is always there, so a typo never moves the form (UI-07). */}
      <p id={errorId} role={error ? 'alert' : undefined} className="min-h-5 text-sm font-medium text-danger-700">{error}</p>
    </div>
  );
}

export function ChangeOrganizationPackage({ organizationId, userId, entitlement, catalog, onCancel, onSaved }: {
  organizationId: number; userId: number; entitlement: OrganizationEntitlement; catalog: PlatformCatalog | null;
  onCancel: () => void; onSaved: (entitlement: OrganizationEntitlement, turnedOff: number) => void;
}) {
  const base = baseKey(entitlement);
  const key = storageKey(userId, organizationId);
  const initial = useMemo(() => draftFrom(entitlement), [entitlement]);
  const [restored] = useState(() => {
    const stored = readStoredDraft(key);
    return stored && stored.base === base ? stored : null;
  });
  const [draft, setDraft] = useState<Draft>(restored?.draft ?? initial);
  const [reason, setReason] = useState(restored?.reason ?? '');
  const [showRestored, setShowRestored] = useState(Boolean(restored));
  const reasonId = useId();
  const dateId = useId();
  const seasonalDateId = useId();
  // Package changes take effect on Guam today only. Re-read at every preview and save, so a form left open past Guam midnight sends the new day.
  const [today, setToday] = useState(guamBusinessDate);
  // Remounts the limit fields on Discard, so nothing they remember outlives the discarded draft.
  const [discardCount, setDiscardCount] = useState(0);
  const edited = !sameDraft(draft, initial);
  const changed = edited || entitlement.legacy;
  const errors: Record<LimitKey, string | null> = {
    client_limit: limitError('client_limit', draft.client_limit),
    staff_seat_limit: limitError('staff_seat_limit', draft.staff_seat_limit),
    seasonal_seat_limit: limitError('seasonal_seat_limit', draft.seasonal_seat_limit),
  };
  const valid = !Object.values(errors).some(Boolean);
  const confirmedCount = useRef(0);
  const previewTimer = useRef<number | undefined>(undefined);
  const savedDraft = useRef(false);

  const changes = useMemo(() => changesFor(draft, initial, entitlement.legacy, today), [draft, initial, entitlement.legacy, today]);
  const previewRequest = useCallback((next: OrganizationEntitlementChanges) =>
    platformEntitlementsApi.previewOrganization(organizationId, next), [organizationId]);
  const sendRequest = useCallback((token: string, write: Parameters<typeof platformEntitlementsApi.sendOrganizationWithToken>[2]) =>
    platformEntitlementsApi.sendOrganizationWithToken(token, organizationId, write), [organizationId]);
  const handleSaved = useCallback((applied: AppliedEntitlement<OrganizationEntitlementView>) => {
    savedDraft.current = true;
    writeStoredDraft(key, null);
    // A saved organization comes back whole (name and companies), unlike a dry run's views.
    onSaved(entitlementView(applied as AppliedEntitlement<OrganizationEntitlement>), confirmedCount.current);
  }, [key, onSaved]);
  const flow = useEntitlementChange<OrganizationEntitlementChanges, OrganizationEntitlementView>({ previewRequest, sendRequest, onSaved: handleSaved });
  const { runPreview, reset } = flow;
  const [editedSinceFailure, setEditedSinceFailure] = useState(false);
  useEffect(() => setEditedSinceFailure(false), [flow.failure]);

  // Keep the draft across reload and Back until it is saved or discarded; it never follows another login or organization.
  useEffect(() => {
    if (savedDraft.current) return;
    writeStoredDraft(key, edited || reason.trim() ? { base, draft, reason } : null);
  }, [base, draft, edited, key, reason]);

  // Live dry-run preview of a valid draft; a pending one is dropped on unmount or edit.
  useEffect(() => {
    if (!changed || !valid) { reset(); return; }
    previewTimer.current = window.setTimeout(() => {
      const now = guamBusinessDate();
      // A new Guam day recomputes the changes, and this effect previews them.
      if (now !== today) setToday(now); else void runPreview(changes);
    }, PREVIEW_DELAY_MS);
    return () => window.clearTimeout(previewTimer.current);
  }, [changed, changes, reset, runPreview, today, valid]);

  function update<K extends keyof Draft>(field: K, value: Draft[K]) {
    setDraft((current) => ({ ...current, [field]: value }));
    setEditedSinceFailure(true);
  }

  function discard() {
    writeStoredDraft(key, null);
    setDraft(initial);
    setReason('');
    setShowRestored(false);
    setDiscardCount((count) => count + 1);
    reset();
  }

  function submit(event: FormEvent) {
    event.preventDefault();
    if (!changed || !valid || !reason.trim() || flow.saving) return;
    // Save previews these exact changes itself; a pending live preview would only race it.
    window.clearTimeout(previewTimer.current);
    confirmedCount.current = 0;
    const now = guamBusinessDate();
    if (now !== today) setToday(now);
    void flow.save(now === today ? changes : changesFor(draft, initial, entitlement.legacy, now), reason.trim());
  }

  const preview = flow.previewFor && JSON.stringify(flow.previewFor) === JSON.stringify(changes) ? flow.preview : null;
  const before = new Set(preview?.current.module_keys ?? entitlement.module_keys);
  const after = preview?.proposed.module_keys;
  const added = after?.filter((moduleKey) => !before.has(moduleKey)) ?? [];
  const removed = after ? [...before].filter((moduleKey) => !after.includes(moduleKey)) : [];
  const turningOff = downgradeItemCount(preview?.conflicts);
  const clientConflict = preview?.conflicts.limit_conflicts.find((item) => item.limit_key === 'client_limit');
  const seatConflict = preview?.conflicts.limit_conflicts.find((item) => item.limit_key === 'staff_seat_limit');
  const proposedSeats = preview?.proposed.capacity.staff_seats;
  // After an edit, Try again would resend the values from before; the stale lock notice goes and Save runs the normal flow.
  const staleLock = flow.failure?.kind === 'lock_conflict' && editedSinceFailure;
  const failure = flow.confirmation || staleLock ? null : flow.failure;
  const addons = catalog?.plans.organization_addons.length
    ? catalog.plans.organization_addons
    : ORGANIZATION_ADDON_KEYS.map((addonKey) => ({ key: addonKey, label: moduleLabel(addonKey) }));
  const capacity = entitlement.capacity;
  const seasonalPast = Boolean(draft.seasonal_seats_active_until) && draft.seasonal_seats_active_until < today;

  return (<>
    <form className="space-y-5" onSubmit={submit} aria-label="Change organization package" noValidate>
      {showRestored && (
        <Alert tone="info" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>We kept your unsaved changes from before.</span>
          {/* Not mid-save: discarding would drop the write a lock conflict needs to retry. */}
          <Button type="button" variant="ghost" size="sm" disabled={flow.saving} onClick={discard}>Discard them</Button>
        </Alert>
      )}
      <fieldset disabled={flow.saving} className="min-w-0 space-y-5">
        <Card>
          <CardHeader><CardTitle>Firm add-ons</CardTitle></CardHeader>
          <CardContent className="grid gap-3 sm:grid-cols-3">
            {addons.map((addon) => {
              const includedBy = impliedBy(addon.key, draft.enabled_module_keys, catalog);
              return <ChoiceCard key={addon.key} type="checkbox" name="enabled_module_keys" value={addon.key} title={addon.label}
                detail={includedBy.length ? `Already included with ${includedBy.map((moduleKey) => moduleLabel(moduleKey, catalog)).join(' and ')}.` : undefined}
                checked={draft.enabled_module_keys.includes(addon.key)}
                onChange={(checked) => update('enabled_module_keys',
                  (checked ? [...draft.enabled_module_keys, addon.key] : draft.enabled_module_keys.filter((item) => item !== addon.key)).sort())} />;
            })}
          </CardContent>
        </Card>

        <Card>
          <CardHeader><CardTitle>Limits</CardTitle></CardHeader>
          <CardContent className="space-y-4">
            <div className="grid gap-4 md:grid-cols-2">
              <LimitField key={`Client limit-${discardCount}`} label="Client limit" value={draft.client_limit} onChange={(value) => update('client_limit', value)}
                error={errors.client_limit} allowUnlimited min={1}
                today={`Today: ${capacity.live_payroll_clients.count} active live payroll ${capacity.live_payroll_clients.count === 1 ? 'client' : 'clients'}. Demo, practice and inactive companies aren’t counted.`} />
              <LimitField key={`Regular staff seats-${discardCount}`} label="Regular staff seats" value={draft.staff_seat_limit} onChange={(value) => update('staff_seat_limit', value)}
                error={errors.staff_seat_limit} allowUnlimited min={1}
                today={`Today: ${capacity.staff_seats.count} active billable staff.`} />
            </div>
            <div className="rounded-xl border border-neutral-200 p-4">
              <p className="text-sm font-semibold text-neutral-950">Seasonal seat boost</p>
              <p className="mt-0.5 text-sm text-neutral-600">Extra staff seats for a busy season, such as tax season. They count only through the date below.</p>
              <div className="mt-3 grid gap-4 md:grid-cols-2">
                <LimitField key={`Extra seasonal seats-${discardCount}`} label="Extra seasonal seats" value={draft.seasonal_seat_limit}
                  error={errors.seasonal_seat_limit} allowUnlimited={false} min={0} today="0 means no seasonal boost."
                  onChange={(value) => update('seasonal_seat_limit', value ?? '')} />
                <div className="min-w-0 space-y-1.5">
                  <label htmlFor={seasonalDateId} className="text-sm font-semibold text-neutral-950">Seasonal seats last through · Guam (ChST)</label>
                  <input id={seasonalDateId} type="date" value={draft.seasonal_seats_active_until}
                    onChange={(event) => update('seasonal_seats_active_until', event.target.value)}
                    className="min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 text-base focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 sm:min-h-10" />
                  <p className="min-h-10 text-sm text-neutral-600">
                    {!draft.seasonal_seats_active_until ? 'No end date: the extra seats don’t count until one is set.'
                      : seasonalPast ? `${formatDate(draft.seasonal_seats_active_until)} has passed, so the extra seats no longer count.`
                        : `The extra seats count through the end of ${formatDate(draft.seasonal_seats_active_until)} on Guam’s calendar.`}
                  </p>
                </div>
              </div>
            </div>
          </CardContent>
        </Card>

        <Card>
          <CardHeader><CardTitle>Package enforcement</CardTitle></CardHeader>
          <CardContent className="grid gap-3 sm:grid-cols-2">
            <ChoiceCard name="enforcement_mode" value="advisory" checked={draft.enforcement_mode === 'advisory'} title="Advisory"
              detail="Firm modules outside the package still work and staff seats aren’t blocked. The client limit still applies." onChange={() => update('enforcement_mode', 'advisory')} />
            <ChoiceCard name="enforcement_mode" value="enforced" checked={draft.enforcement_mode === 'enforced'} title="Enforced"
              detail="Firm modules outside the package can’t be turned on, and staff seat limits block new billable staff. The client limit applies either way." onChange={() => update('enforcement_mode', 'enforced')} />
          </CardContent>
        </Card>

        <Card>
          <CardHeader><CardTitle>What this changes</CardTitle></CardHeader>
          <CardContent aria-live="polite">
            <div className="min-h-12 space-y-2 text-sm leading-6 text-neutral-700">
              {!changed ? <p>No changes yet. Change an add-on, limit, seasonal boost or enforcement above.</p>
                : !valid ? <p>Fix the highlighted limits to see what this changes.</p>
                  : flow.previewError ? <p role="alert" className="text-danger-700">{flow.previewError}</p>
                    : !preview ? <p role="status">Checking what this changes…</p>
                      : <>
                        <p>
                          {added.length > 0 && <>Adds {added.map((moduleKey) => moduleLabel(moduleKey, catalog)).join(', ')}. </>}
                          {removed.length > 0 && <>Removes {removed.map((moduleKey) => moduleLabel(moduleKey, catalog)).join(', ')}. </>}
                          {added.length === 0 && removed.length === 0 && 'The firm modules stay the same. '}
                        </p>
                        {proposedSeats && (
                          <p>Staff seat capacity after saving: {proposedSeats.capacity === null ? 'no limit' : proposedSeats.capacity}
                            {proposedSeats.seasonal_boost_active && proposedSeats.seasonal_limit ? ` (includes ${proposedSeats.seasonal_limit} seasonal)` : ''}.</p>
                        )}
                        {clientConflict && (
                          <p className="font-medium text-warning-900">
                            {clientConflict.current_count} live payroll {clientConflict.current_count === 1 ? 'client is' : 'clients are'} more than the new limit
                            of {clientConflict.proposed_limit}. Existing clients stay; no more can be added or reactivated.
                            {clientConflict.requires_confirmation && ' You’ll confirm this before saving.'}
                          </p>
                        )}
                        {seatConflict && (
                          <p className="font-medium text-warning-900">
                            {seatConflict.current_count} active billable staff are more than the new seat capacity of {seatConflict.proposed_limit}.
                            Everyone keeps their access; while enforced, no one new can be added or promoted to a billable role.
                          </p>
                        )}
                        {turningOff > 0
                          ? <p className="font-medium text-warning-900">Saving turns off {turningOff} {turningOff === 1 ? 'item' : 'items'} in use. You’ll review {turningOff === 1 ? 'it' : 'them'} before anything changes.</p>
                          : <p>Nothing in use is turned off.</p>}
                        {preview.conflicts.firm_ops_usage.length > 0 && (
                          <div>
                            <p>Firm Operations work already started stays as it is:</p>
                            <ul className="list-disc pl-5">{preview.conflicts.firm_ops_usage.map((item) => <li key={item.surface}>{item.message}</li>)}</ul>
                          </div>
                        )}
                        {added.length > 0 && <p>Adding a module doesn’t turn anything on. Turn it on from Organization switches when its checks pass.</p>}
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
              <p className="text-sm text-neutral-600">Package changes take effect right away on Guam’s today. You can save more than one change in a day; each is kept in the history.</p>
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
                ? <Button type="button" loading={flow.saving} loadingLabel="Saving…" disabled={!reason.trim()} onClick={() => void flow.retry(reason.trim())}>Try again</Button>
                : <Button type="submit" loading={flow.saving} loadingLabel="Saving…" disabled={!changed || !valid || !reason.trim()}>Save package</Button>}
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
        subject={entitlement.organization_name}
        changeSummary={summarize(draft, initial, catalog)}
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
