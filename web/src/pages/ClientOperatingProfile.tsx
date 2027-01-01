import { formatDate, formatDateRange } from '@/lib/display-date';
import { useCallback, useEffect, useId, useLayoutEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import { ChevronDown, Info, LockKeyhole, RotateCcw } from 'lucide-react';
import { Link, useLocation, useParams, useSearchParams } from 'react-router';
import { LIFECYCLE_MODE_KEY } from '@/services/staff-employee-lifecycle';
import { BlockedLifecycleActivation, LifecyclePreflightSummary } from './employees/LifecycleModePreflight';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useOptionalSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { TimeLockSettings } from '@/components/timekeeping/TimeLockSettings';
import { SelfApprovalSettings } from '@/components/timekeeping/SelfApprovalSettings';
import { CompanyModules } from './CompanyModules';
import { useCompany } from '@/contexts/CompanyContext';
import { isTestWorkspaceCompany } from '@/lib/company-write-access';
import { supportToken } from '@/support/grant';
import { Header } from '@/components/layout/Header';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { ApiError } from '@/services/api';
import {
  operatingProfileApi, type CatalogEntry, type LayeredSetting, type LayeredSettings, type OperatingProfileResponse, type OperatingProfileVersion,
  type SettingValue, type Settings,
} from '@/services/operating-profile';
import { readSettingValue as readValue, settingEdited } from '@/lib/operating-profile-settings';
import { ProvenanceBadge } from '@/components/platform/layered/ProvenanceBadge';
import { ProvenanceChangeDialog } from '@/components/platform/layered/ProvenanceChangeDialog';
import { settingsFor, type ProvenanceChange } from '@/components/platform/layered/provenanceChange';
import { SETTING_VALUE_LABELS, provenanceLabel, settingValueLabel } from '@/components/platform/layered/settingLabels';
import { UnsavedPayrollChangesGuard } from '@/components/routing/UnsavedPayrollChangesGuard';
import { appScroller } from '@/lib/app-scroll';
import {
  hoursSourceSummary, isNoteOnly, orderedSections, profileSectionId, sectionCopy, sectionFromHash, sectionOf, sectionSummary, settingNote, type SettingImpact,
} from '@/lib/operating-profile-sections';
import { useGuamToday } from '@/lib/useGuamToday';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { useSupportSession } from '@/lib/support-session';
import { FIRM_DEFAULTS_TAB, companyCloseoutChecklistPath, employeeAppSwitchPath, organizationPackagePath } from '@/lib/routes';
import { canChangePayrollFileFormats, CLIENT_CAN_DO_ID, CLIENT_PORTAL_MODULE, clientFileSending, payrollFileFormatsNote, payrollFileFormatsPath } from '@/lib/clientFileSending';
import { useOptionalEntitlements } from '@/hooks/useEntitlements';
import type { CompanyListItem } from '@/services/api';

// Choosing Today keeps meaning today if the page stays open past midnight.
const TODAY = 'today';
const workbookOvertimeFields = ['overtime.mode', 'workweek.alignment'];

const settingValueLabels: Record<string, Record<string, string>> = {
  intake_adapter: {
    mosa_revel: 'Revel hours + change workbook',
    spike_email: 'Spike email',
    cornerstone_workbook: 'Cornerstone payroll workbook',
  },
  'withholding.supplemental_method': {
    flat_rate: 'Flat supplemental rate',
    aggregate: 'Aggregate with regular pay',
  },
  hours_source: {
    manual: 'Manual entry',
    connected_app: 'Connected time tracking (AIRE)',
    salaried_only: 'Salaried only',
  },
  'payday.non_business_day_rule': SETTING_VALUE_LABELS['payday.non_business_day_rule'],
  'payday.calendar': SETTING_VALUE_LABELS['payday.calendar'],
  [LIFECYCLE_MODE_KEY]: {
    approval_first: 'Cornerstone approves first',
    client_managed: 'Client manages, Cornerstone verifies',
  },
  // SSA Kind of Employer codes (W-3SS / EFW2).
  'year_end.kind_of_employer': {
    N: 'N — None apply (most private employers)',
    F: 'F — Federal government',
    S: 'S — State or local government',
    T: 'T — Tax-exempt 501(c), not government',
    Y: 'Y — State or local government 501(c)',
  },
};

// Fields whose options are payroll file formats, named the way Edit Client names them.
const FILE_FORMAT_FIELDS = ['hours_source', 'intake_rules_format'];

// Inline links on this page: a full 44px tap target on phones, normal text height from sm up.
const INLINE_LINK = 'inline-flex min-h-11 items-center font-medium text-primary-800 underline underline-offset-4 sm:min-h-0';

function settingLabel(value: string, fieldId?: string) {
  if (fieldId === 'primary_hours_source') return settingLabel(value, 'hours_source');
  const fieldLabel = fieldId ? settingValueLabels[fieldId]?.[value] ?? SETTING_VALUE_LABELS[fieldId]?.[value] ?? (FILE_FORMAT_FIELDS.includes(fieldId) ? settingValueLabels.intake_adapter[value] : undefined) : undefined;
  if (fieldLabel) return fieldLabel;
  if (value === 'intake_adapter') return 'Upload payroll files';
  return value.replaceAll('_', ' ').replace(/^./, (letter) => letter.toUpperCase());
}

/** A setting as a version stores it, before any default. */
function storedValue(field: CatalogEntry, version: OperatingProfileVersion): unknown {
  return field.storage === 'column'
    ? version[field.id as keyof typeof version]
    : field.id.split('.').reduce<unknown>((node, key) => (node as Record<string, unknown> | null)?.[key], version.options);
}

/** What the next save starts from: the newest version, which may be one that hasn't started yet. */
function draftFor(data: OperatingProfileResponse): Settings {
  const version = data.history[0] ?? data.effective;
  // Firm-defaultable settings start from what payroll resolves (layered_settings): a version that
  // inherits a value stores nothing for it, so its options alone would show the platform default and
  // a save would turn the inherited value into an override. A scheduled version keeps its own values,
  // except a setting reset to inherited there, which still has its old value in options: it starts
  // from what it inherits on the version's start date.
  const scheduled = version.effective_on > data.as_of;
  const layered = new Map((data.layered_settings?.settings ?? []).map((setting) => [setting.key, setting.value]));
  const scheduledLayered = new Map((data.scheduled_layered_settings?.settings ?? []).map((setting) => [setting.key, setting.value]));
  const inherits = (key: string) => version.legacy_pinned === false && Array.isArray(version.explicit_override_keys)
    && scheduledLayered.has(key) && !version.explicit_override_keys.includes(key);
  return Object.fromEntries(data.catalog.map((field) => {
    const value = storedValue(field, version);
    if (scheduled && inherits(field.id)) return [field.id, scheduledLayered.get(field.id) as SettingValue];
    if (layered.has(field.id) && !(scheduled && value !== undefined)) return [field.id, layered.get(field.id) as SettingValue];
    return [field.id, (value === undefined ? field.default : value) as SettingValue];
  }));
}

/** What's in effect today, whatever is scheduled to follow it. */
function valuesToday(data: OperatingProfileResponse): Settings {
  const layered = new Map((data.layered_settings?.settings ?? []).map((setting) => [setting.key, setting.value]));
  return Object.fromEntries(data.catalog.map((field) => {
    if (layered.has(field.id)) return [field.id, layered.get(field.id) as SettingValue];
    const value = storedValue(field, data.effective);
    return [field.id, (value === undefined ? field.default : value) as SettingValue];
  }));
}

/** A setting's value the way the page reads it out. */
function settingText(field: CatalogEntry, value: SettingValue): string {
  if (field.type === 'boolean') return value === true ? 'On' : 'Off';
  if (field.type === 'nullable_string_array') {
    if (value === null) return 'Use defaults for this file format';
    return Array.isArray(value) && value.length ? value.join(', ') : 'Allow a single file';
  }
  if (value === null || value === '') return field.type === 'nullable_enum' ? 'None' : 'Not set';
  return field.type === 'enum' || field.type === 'nullable_enum' ? settingLabel(String(value), field.id) : String(value);
}

const DORMANT_PORTAL: Record<string, { flag: 'client_portal_enabled' | 'employee_portal_enabled'; portal: string }> = {
  'client_portal.sensitive_documents_visible': { flag: 'client_portal_enabled', portal: 'client portal' },
  'employee_portal.former_access_years': { flag: 'employee_portal_enabled', portal: 'employee app' },
};

/** Under a firm-defaultable setting: where its value comes from, Reset to inherited, and when a portal preference applies. */
function LayeredSettingMeta({ setting, legacyPinned, edited, canReset, portalOff, onReset }: {
  setting: LayeredSetting; legacyPinned: boolean; edited: boolean; canReset: boolean; portalOff: string | null; onReset: () => void;
}) {
  // A legacy-pinned client's pay settings can show the workbook or adapter layer they came from; those reset one at a time too.
  const resettable = setting.explicit_override || setting.provenance_key === 'legacy_pinned'
    || (legacyPinned && (setting.provenance_key === 'workbook' || setting.provenance_key === 'adapter'));
  const differs = JSON.stringify(setting.value) !== JSON.stringify(setting.inherited_value);
  return (
    <div data-setting-meta={setting.key} className="mt-1.5 space-y-1.5 text-sm">
      <div className="flex flex-wrap items-center gap-2">
        <ProvenanceBadge provenance={setting.provenance_key} label={provenanceLabel(setting)} />
        {resettable && canReset && (
          <Button type="button" variant="ghost" size="sm" className="min-h-11! sm:min-h-0!" aria-label={`Reset ${setting.label} to inherited`} onClick={onReset}>
            <RotateCcw aria-hidden="true" className="mr-1 h-4 w-4" />Reset to inherited
          </Button>
        )}
      </div>
      {resettable && (
        <p className="text-neutral-600">
          {differs ? `Inherited value: ${settingValueLabel(setting.key, setting.inherited_value)}.` : 'Same as the inherited value; resetting keeps it and follows future firm changes.'}
          {setting.pay_calc && differs ? ' Resetting changes pay, so it starts at a draft pay period.' : ''}
        </p>
      )}
      {edited && setting.inherits && <p className="text-neutral-700">Saving makes this a client override; it then stays put when the firm default changes.</p>}
      {portalOff && <p className="text-neutral-700">The {portalOff} is off. You can still set this now; it takes effect once the {portalOff} is turned on.</p>}
    </div>
  );
}

/** How this client's firm-defaultable settings relate to the firm's, with Adopt firm defaults for a legacy-pinned client (UX-04). */
function FirmDefaultsBody({ layered, companyId, canAdopt, onAdopt }: {
  layered: LayeredSettings; companyId: number; canAdopt: boolean; onAdopt: () => void;
}) {
  const auth = useOptionalAuth();
  // The client's own grants, so delegated Client management staff get the checklist link too.
  const canConfigureChecklist = useOptionalSelectedCompanyCapability('manage_client_configuration', companyId);
  const overrides = layered.settings.filter((setting) => setting.explicit_override).length;
  // Name the layers the inherited settings actually come from (firm, plan, workbook, adapter or platform).
  const sources = [...new Set(layered.settings.filter((setting) => !setting.explicit_override).map(provenanceLabel))];
  const sourceText = sources.length ? sources.join(', ') : 'the layers above this client';
  return (
    <div className="space-y-3 text-sm text-neutral-700">
        {layered.legacy_pinned ? (
          <Alert tone="warning" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
            <span>This client is kept at its earlier values (Pinned to client), so the firm’s defaults don’t apply to it yet. Adopting makes every firm-defaultable setting follow the firm.</span>
            {canAdopt && <Button type="button" variant="outline" className="flex-none" onClick={onAdopt}>Adopt firm defaults</Button>}
          </Alert>
        ) : (
          <p>{overrides === 0
            ? `Every firm-defaultable setting is inherited (${sourceText}).`
            : `${overrides} firm-defaultable ${overrides === 1 ? 'setting is' : 'settings are'} this client’s own value (Client override)${overrides < layered.settings.length ? `; the rest are inherited (${sourceText})` : ''}.`}</p>
        )}
        <p>{layered.firm_default
          ? `Firm defaults version ${layered.firm_default.version} has been in effect since ${formatDate(layered.firm_default.effective_on)} · Guam (ChST).`
          : 'The firm hasn’t set any defaults, so inherited settings use the platform defaults.'}</p>
        <p className="flex flex-wrap gap-x-4 gap-y-1">
          {auth?.hasCapability('manage_organization_modules')
            ? <Link className={INLINE_LINK} to={organizationPackagePath(FIRM_DEFAULTS_TAB)}>Firm defaults</Link>
            : <span>An organization admin manages the firm defaults.</span>}
          {canConfigureChecklist && (
            <Link className={INLINE_LINK} to={companyCloseoutChecklistPath(companyId)}>Close-out checklist</Link>
          )}
        </p>
    </div>
  );
}

function PrimaryHoursSourceForm({ sources, editable, companyId, onSaved, onDirtyChange }: {
  sources: NonNullable<OperatingProfileResponse['hours_sources']>;
  editable: boolean;
  companyId: number;
  onSaved: (profile: OperatingProfileResponse) => void;
  onDirtyChange: (dirty: boolean) => void;
}) {
  const [editing, setEditing] = useState(false);
  const [source, setSource] = useState(sources.primary.key);
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [status, setStatus] = useState('');
  const [error, setError] = useState('');
  const options = [...new Set([...sources.available_primary_keys, sources.primary.key])];
  const changing = source !== sources.primary.key;

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!editable || saving || !changing || !reason.trim()) return;

    setSaving(true);
    setError('');
    setStatus('');
    try {
      const updated = await operatingProfileApi.updatePrimaryHoursSource(companyId, {
        primary_hours_source: source, expected_primary_hours_source: sources.primary.key, reason: reason.trim(),
      });
      onSaved(updated);
      setReason('');
      setEditing(false);
      setStatus('Primary hours source saved for new pay runs.');
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'The primary hours source could not be saved.');
    } finally {
      setSaving(false);
    }
  }

  useEffect(() => { onDirtyChange(editing && changing); }, [changing, editing, onDirtyChange]);

  return <div className="space-y-4 text-sm text-neutral-700">
    <p>Changes payroll: each new pay run starts from this source’s hours. Pay runs you already started keep theirs.</p>
    {editing ? (
      <form className="max-w-xl space-y-3" onSubmit={save}>
        <Select label="Primary hours source" className="min-h-11 text-base sm:text-sm" value={source}
          disabled={!editable || saving} onChange={event => { setSource(event.target.value); setStatus(''); }}>
          {options.map(key => <option key={key} value={key}>{settingLabel(key, 'primary_hours_source')}</option>)}
        </Select>
        {changing && <Input label="Reason for changing the primary hours source" maxLength={2000} required
          value={reason} disabled={saving} onChange={event => setReason(event.target.value)} />}
        {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
        <div className="flex flex-wrap gap-2">
          <Button type="submit" className="min-h-11!" disabled={saving || !changing || !reason.trim()}>
            {saving ? 'Saving…' : 'Save primary hours source'}
          </Button>
          <Button type="button" variant="outline" className="min-h-11!" disabled={saving}
            onClick={() => { setEditing(false); setSource(sources.primary.key); setReason(''); setError(''); }}>Cancel</Button>
        </div>
      </form>
    ) : (
      <dl className="grid gap-4 sm:grid-cols-2">
        <ReadRow label="Primary hours source">{settingLabel(sources.primary.key, 'primary_hours_source')}</ReadRow>
        {sources.secondary.length > 0 && <ReadRow label="Also accepted">
          <ul className="list-disc space-y-1 pl-5">{sources.secondary.map(item => <li key={item.key}>{item.label}</li>)}</ul>
        </ReadRow>}
        {sources.portal_format && <ReadRow label="Files the client sends">{sources.portal_format.label}</ReadRow>}
      </dl>
    )}
    {status && <p role="status" className="text-sm text-success-700">{status}</p>}
    {editable && !editing && <Button type="button" variant="outline" className="min-h-11!" aria-label="Edit where hours come from"
      onClick={() => { setEditing(true); setStatus(''); }}>Edit</Button>}
  </div>;
}

function ReadRow({ label, children }: { label: ReactNode; children: ReactNode }) {
  return <div className="min-w-0">
    <dt className="text-sm text-neutral-600">{label}</dt>
    <dd className="mt-0.5 break-words text-sm font-medium text-neutral-950">{children}</dd>
  </div>;
}

function Help({ field }: { field: CatalogEntry }) {
  const id = useId();
  return (
    <>
      <button
        type="button"
        aria-label={`Help for ${field.label}`}
        popoverTarget={id}
        className="inline-flex size-11 shrink-0 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 focus-visible:ring-2 focus-visible:ring-primary-500"
      >
        <Info aria-hidden="true" size={17} />
      </button>
      <div
        id={id}
        popover="auto"
        role="dialog"
        aria-labelledby={`${id}-heading`}
        className="fixed inset-0 m-auto h-fit max-h-[80dvh] w-[calc(100%-2rem)] max-w-sm overflow-y-auto rounded-2xl border border-neutral-200 bg-white p-5 text-neutral-800 shadow-xl backdrop:bg-neutral-950/20"
      >
        <h3 id={`${id}-heading`} className="font-semibold text-neutral-950">{field.label}</h3>
        {isNoteOnly(field.id) ? <p className="mt-2 text-sm">{settingNote(field.id)}</p> : <>
          <p className="mt-2 text-sm">{field.what}</p>
          <p className="mt-2 text-sm">{field.effect}</p>
          <p className="mt-2 text-sm text-neutral-600"><strong>Example</strong> {field.example}</p>
        </>}
        <Button type="button" variant="outline" className="mt-4" popoverTarget={id} popoverTargetAction="hide">Close help</Button>
      </div>
    </>
  );
}

/** A setting that isn't changed on this page: the employee app switch's, or one that isn't ready yet. */
function LockedValue({ field, value, companyId }: { field: CatalogEntry; value: SettingValue; companyId: number }) {
  // The switch page needs this capability (App.tsx); without it, say who can change it.
  const canSwitch = useOptionalAuth()?.hasCapability('manage_employee_app_switch') === true;
  if (field.managed_by_employee_app_switch) return (
    <div className="flex min-h-11 flex-wrap items-center gap-x-2 text-sm text-neutral-600">
      <span>{value === true ? 'On' : 'Off'} ·</span>
      {canSwitch
        ? <Link className={INLINE_LINK} to={employeeAppSwitchPath(companyId)}>Change on Turn employee app on or off</Link>
        : <span>Ask an admin with access to the employee app switch to change it.</span>}
    </div>
  );
  return (
    <div className="flex min-h-11 items-center gap-2 text-sm text-neutral-600">
      <LockKeyhole className="size-4 shrink-0" aria-hidden="true" />
      <span>{field.type === 'boolean' ? 'Off' : settingText(field, value)} · Coming soon</span>
    </div>
  );
}

function SettingControl({ field, value, editable, locked, companyId, onChange }: {
  field: CatalogEntry;
  value: SettingValue;
  editable: boolean;
  locked: boolean;
  companyId: number;
  onChange: (value: SettingValue) => void;
}) {
  const id = useId();
  const props = { id, className: 'min-h-11 text-base sm:text-sm', disabled: !editable };
  const text = Array.isArray(value) ? value.join(', ') : String(value ?? '');
  const allowed = field.allowed;
  const sourceMode = value === null ? 'inherit' : Array.isArray(value) && !value.length ? 'single' : 'list';

  return (
    <div className="min-w-0">
      <div className="flex items-center justify-between">
        <Label htmlFor={locked ? undefined : id}>{field.label}{field.id === 'offering' ? ' preset' : ''}</Label>
        <Help field={field} />
      </div>
      {locked ? (
        <LockedValue field={field} value={value} companyId={companyId} />
      ) : field.type === 'nullable_string_array' ? (
        <div className="space-y-2">
          <Select {...props} value={sourceMode} onChange={(event) => {
            const mode = event.target.value;
            onChange(mode === 'inherit' ? null : mode === 'single' ? [] : '');
          }}>
            <option value="inherit">Use defaults for this file format</option>
            <option value="single">Allow a single file</option>
            <option value="list">Require specific source roles</option>
          </Select>
          {sourceMode === 'list' && (
            <Input label="Source roles" className={props.className} disabled={!editable} value={text} required
              pattern={String.raw`.*[^,\s].*`} helperText="Separate source roles with commas."
              onChange={(event) => onChange(event.target.value)} />
          )}
        </div>
      ) : field.type === 'boolean' ? (
        <Select {...props} value={value ? 'on' : 'off'} onChange={(event) => onChange(event.target.value === 'on')}>
          <option value="off">Off</option>
          <option value="on">On</option>
        </Select>
      ) : (field.type === 'enum' || field.type === 'nullable_enum') && Array.isArray(allowed) ? (
        <Select {...props} value={text} onChange={(event) => onChange(event.target.value || null)}>
          {field.type === 'nullable_enum' && <option value="">None</option>}
          {allowed.map((option) => <option key={String(option)} value={String(option)}>{settingLabel(String(option), field.id)}</option>)}
        </Select>
      ) : (
        <Input {...props} value={text} type={field.type === 'integer' ? 'number' : 'text'}
          min={allowed && 'min' in allowed ? allowed.min : undefined}
          max={allowed && 'max' in allowed ? allowed.max : undefined}
          required={field.type === 'integer'}
          onChange={(event) => {
            const input = event.target.value;
            onChange(field.type === 'integer' && input ? event.target.valueAsNumber : field.type === 'integer' ? input : input || null);
          }}
        />
      )}
    </div>
  );
}

const IMPACT: Record<SettingImpact, { label: string; variant: 'warning' | 'outline' | 'default' }> = {
  pay: { label: 'Changes payroll', variant: 'warning' },
  payday: { label: 'Changes paydays', variant: 'warning' },
  access: { label: 'Doesn’t change pay', variant: 'outline' },
  note: { label: 'Notes only', variant: 'default' },
};

/**
 * One part of the page. Closed, it says what's set now; open, it shows the
 * settings. What's inside stays in the page while it's closed, so nothing
 * someone typed is lost when they open another part.
 */
function ProfileSection({ id, title, summary, impact, unsaved = false, open, onToggle, children }: {
  id: string; title: string; summary?: string | null; impact?: SettingImpact | null; unsaved?: boolean;
  open: boolean; onToggle: (id: string) => void; children: ReactNode;
}) {
  const titleId = `${id}-title`;
  const summaryId = `${id}-summary`;
  const bodyId = `${id}-body`;
  return (
    <section id={id} aria-labelledby={titleId} className="scroll-mt-24 border-t border-neutral-200 first:border-t-0 lg:scroll-mt-44">
      <h3>
        <button type="button" data-section-toggle={id} aria-expanded={open} aria-controls={bodyId} aria-labelledby={titleId} aria-describedby={summaryId}
          onClick={() => onToggle(id)}
          className="flex min-h-14 w-full items-start gap-3 px-4 py-4 text-left hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-500 sm:px-6">
          <span className="min-w-0 flex-1">
            <span id={titleId} className="block text-base font-semibold text-neutral-950">{title}</span>
            <span id={summaryId} className="mt-1 block text-sm font-normal text-neutral-600">
              {summary && <span className="block break-words">{summary}</span>}
              {(impact || unsaved) && <span className="mt-2 flex flex-wrap gap-2">
                {impact && <Badge variant={IMPACT[impact].variant}>{IMPACT[impact].label}</Badge>}
                {unsaved && <Badge variant="info">Not saved yet</Badge>}
              </span>}
            </span>
          </span>
          <ChevronDown aria-hidden="true" className={`mt-0.5 size-5 shrink-0 text-neutral-500 ${open ? 'rotate-180' : ''}`} />
        </button>
      </h3>
      <div id={bodyId} hidden={!open} className="px-4 pb-6 pt-1 sm:px-6">{children}</div>
    </section>
  );
}

function SectionGroup({ title, children }: { title: string; children: ReactNode }) {
  const id = useId();
  return (
    <section aria-labelledby={id} className="space-y-2">
      <h2 id={id} className="text-base font-semibold text-neutral-700">{title}</h2>
      <Card className="overflow-clip">{children}</Card>
    </section>
  );
}

function readinessWarnings(values: Settings, connectedSourceActive: boolean, enabledFormats?: string[],
  hoursConfig?: { primary: string; rulesFormat: SettingValue }) {
  const warnings: string[] = [];
  const source = hoursConfig?.primary ?? values.hours_source;
  if (values.offering === 'workforce_suite' && source !== 'connected_app') {
    warnings.push('Workforce suite expects a connected app as the hours source.');
  }
  if ((values.offering === 'workforce_suite' || source === 'connected_app') && !connectedSourceActive) {
    warnings.push('This client has no active connected time source.');
  }
  if (values.offering === 'payroll_portals' && !values.client_portal_enabled) {
    warnings.push('Payroll portals is selected with the client portal off.');
  }
  const format = hoursConfig ? hoursConfig.rulesFormat : values.hours_source === 'intake_adapter' ? values.intake_adapter : null;
  if (!hoursConfig && values.hours_source === 'intake_adapter' && !format) {
    warnings.push('Choose the file format these payroll rules apply to.');
  } else if (typeof format === 'string' && enabledFormats && !enabledFormats.includes(format)) {
    warnings.push(`${settingLabel(format, 'intake_adapter')} is disabled for this client. Choose an enabled file format for these rules or enable it in Edit Client.`);
  }
  return warnings;
}

/**
 * What this client can do, at the top of the page: the switches people look
 * for by name (Dec 29 blind test: "let a client send payroll files").
 */
function ClientCanDo({ company, companyId, portalEnabled, canEditFormats, supportSession }: {
  company: CompanyListItem | undefined; companyId: number; portalEnabled: boolean; canEditFormats: boolean; supportSession: boolean;
}) {
  const { permitsCompanyModule } = useOptionalEntitlements();
  const planAllowsPortal = permitsCompanyModule(CLIENT_PORTAL_MODULE, companyId);
  const files = clientFileSending({ ...company, client_portal_enabled: portalEnabled }, planAllowsPortal);
  const editorNote = canEditFormats || !portalEnabled || !planAllowsPortal || files.on ? undefined : payrollFileFormatsNote(company, supportSession);
  const card = useRef<HTMLDivElement>(null);
  const { hash, key } = useLocation();
  // Page search and Pay period files link here.
  useEffect(() => {
    if (hash !== `#${CLIENT_CAN_DO_ID}`) return;
    card.current?.scrollIntoView?.({ block: 'start' });
    card.current?.focus({ preventScroll: true });
  }, [hash, key]);
  return (
    <Card id={CLIENT_CAN_DO_ID} ref={card} tabIndex={-1} className="scroll-mt-24 lg:scroll-mt-44">
      <CardHeader><CardTitle>What this client can do</CardTitle></CardHeader>
      <CardContent>
        <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div className="min-w-0 space-y-1 text-sm text-neutral-700">
            <h3 className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
              Send payroll files here
              <Badge variant={files.on ? 'success' : 'outline'}>{files.on ? 'On' : 'Off'}</Badge>
            </h3>
            {files.on
              ? <p>The client sends {files.format ? `the ${files.format}` : 'payroll files'} in Pay period files, and you see it in Pay period files and the Inbox.</p>
              : <>
                <ul className="list-disc space-y-1 pl-5">{files.missing.map(step => <li key={step}>{step}</li>)}</ul>
              </>}
            <p>Only a client manager with a portal login can send files. Viewers can see files.</p>
            {editorNote && <p>{editorNote}</p>}
          </div>
          {canEditFormats && portalEnabled && planAllowsPortal && <Link className={`${INLINE_LINK} shrink-0`} to={payrollFileFormatsPath(companyId)}>{files.on ? 'Change payroll file formats' : 'Turn on in Payroll file formats'}</Link>}
        </div>
      </CardContent>
    </Card>
  );
}

function WorkbookSetup({ profile, companyId, date }: { profile: OperatingProfileResponse; companyId: number; date: string | undefined }) {
  const setup = profile.workbook_setup;
  const fileFormats = payrollFileFormatsPath(companyId);
  const draft = date ? setup?.drafts[date] : undefined;
  const enabled = profile.payroll_intake_source_types?.includes('cornerstone_workbook');
  let portalStatus = <><Link className="underline" to={fileFormats}>Choose the hours workbook as the portal format</Link> if clients will upload it.</>;
  if (!profile.effective.client_portal_enabled) {
    portalStatus = <>The client portal is off.</>;
  } else if (setup?.portal_selected) {
    portalStatus = <>Ready: clients see the hours workbook in Pay period files.</>;
  }
  return (
    <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-4">
      <h4 className="font-semibold text-neutral-950">Hours workbook setup</h4>
        <ul className="mt-2 space-y-2 text-sm text-neutral-700">
          <li>{enabled ? 'Ready: staff can import the hours workbook.' : <><Link className="underline" to={fileFormats}>Enable the hours workbook in Edit Client</Link> for staff import.</>}</li>
          <li>{portalStatus}</li>
          <li>{!draft ? 'Select an eligible draft pay period to check its workweek and overtime settings.' : draft.workweek_problem ? <><Link className="underline" to={`/companies/${companyId}/pay-schedule-settings`}>Review the workweek setup</Link> for {formatDate(date)}. {draft.workweek_problem}.</> : `Ready: the saved workweek and overtime settings cover the draft starting ${formatDate(date)}.`}</li>
        </ul>
    </div>
  );
}

type Notice = { section: string; message: string };
const UNSAVED_MESSAGE = 'You have changes on this page that aren’t saved yet. Leave without saving them?';
const MODULES_ID = 'company-modules';
const TIME_LOCK_ID = 'profile-time-lock';
const SELF_APPROVAL_ID = 'profile-self-approval';
const HOURS_ID = 'profile-hours-sources';
const FIRM_DEFAULTS_ID = 'profile-firm-defaults';
const HISTORY_ID = 'profile-version-history';

function ProfileForm({ data, companyId, reload }: { data: OperatingProfileResponse; companyId: number; reload: () => void }) {
  const auth = useOptionalAuth();
  // Sign in as: the profile (client and employee portals, phone sign-in, lifecycle mode) and the
  // client's modules are read only here; the server refuses a change.
  const supportSession = useSupportSession();
  // A delegated accountant can hold Client management for this company only.
  const companyClientAdministration = useOptionalSelectedCompanyCapability('manage_client_administration', companyId);
  // The company whose grants endpoint refused (403): its section stays hidden. Keyed by company, so it resets on a switch.
  const [selfApprovalForbiddenFor, setSelfApprovalForbiddenFor] = useState<number | null>(null);
  const [profile, setProfile] = useState(data);
  const [params] = useSearchParams();
  const { refreshCompanies, activeCompany, companies } = useCompany();
  const thisCompany = (companies ?? []).find(company => company.id === companyId) ?? (activeCompany?.id === companyId ? activeCompany : undefined);
  const canEditFormats = canChangePayrollFileFormats(thisCompany, supportSession, Boolean(auth?.isAdmin || auth?.hasCapability('manage_client_configuration')));
  const baseline = draftFor(profile);
  const inEffect = valuesToday(profile);
  const [draft, setDraft] = useState(() => draftFor(data));
  const [workbookOvertimeEdits, setWorkbookOvertimeEdits] = useState<Settings>({});
  // Sections in edit mode. Opening another section leaves them, and what was typed, as they are.
  const [editing, setEditing] = useState<Record<string, boolean>>({});
  const [starts, setStarts] = useState<Record<string, string>>({});
  const [reasons, setReasons] = useState<Record<string, string>>({});
  const [hoursSourceDirty, setHoursSourceDirty] = useState(false);
  const [presetNote, setPresetNote] = useState('');
  const [notice, setNotice] = useState<Notice | null>(null);
  const noticeBox = useRef<HTMLDivElement>(null);
  const [error, setError] = useState<{ section: string; message: string; stale: boolean } | null>(null);
  const [saving, setSaving] = useState(false);
  const [provenanceChange, setProvenanceChange] = useState<ProvenanceChange | null>(null);
  const [modulesSummary, setModulesSummary] = useState<string | null>(null);
  const [timeLockSummary, setTimeLockSummary] = useState<string | null>(null);
  const [selfApprovalSummary, setSelfApprovalSummary] = useState<string | null>(null);
  const { openId, toggle, list } = useOpenSection();

  const rulesFormatKey = 'intake_rules_format';
  const rulesFormat = (settings: Settings) => {
    const format = settings[rulesFormatKey];
    return format === 'inherit' || format === undefined ? settings.intake_adapter : format;
  };
  const visibleCatalog = profile.catalog
    .filter(field => !field.deprecated && !field.id.startsWith('client_portal.review_first.'))
    .filter(field => profile.hours_sources ? !['hours_source', 'intake_adapter'].includes(field.id) : field.id !== rulesFormatKey)
    .map(field => field.id === rulesFormatKey && Array.isArray(field.allowed)
      ? { ...field, allowed: field.allowed.filter((value): value is string => typeof value === 'string' && value !== 'inherit') }
      : field);
  const editable = (id: string) => !supportSession && visibleCatalog.some(field => field.id === id) && profile.editable_keys.includes(id) && !profile.locked_keys.includes(id);
  const preflight = profile.employee_lifecycle_preflight;
  const adapterField = visibleCatalog.find((field) => field.id === 'intake_adapter');
  const adapters = Array.isArray(adapterField?.allowed) ? adapterField.allowed.map(String) : [];
  // The page can stay open past Guam midnight, so today isn't always the date it loaded on.
  const guamToday = useGuamToday();
  const today = guamToday > profile.as_of ? guamToday : profile.as_of;
  const earliestDate = profile.available_effective_dates[0];
  const chosenDate = (section: string) => starts[section] === TODAY ? today : starts[section] ?? '';
  const switchingToWorkbook = rulesFormat(draft) === 'cornerstone_workbook' && rulesFormat(baseline) !== rulesFormat(draft);
  const workbookDefaults = switchingToWorkbook ? profile.workbook_overtime_defaults?.[chosenDate('intake') || earliestDate] : undefined;
  const formValues = { ...draft, ...workbookOvertimeEdits };
  if (workbookDefaults) {
    const overtimeMode = workbookOvertimeEdits['overtime.mode'] ?? workbookDefaults.overtime_mode;
    const defaultAlignment = overtimeMode === workbookDefaults.overtime_mode
      ? workbookDefaults.workweek_alignment
      : overtimeMode === 'source_reports' ? 'warn_if_offset' : 'aligned';
    formValues['overtime.mode'] = overtimeMode;
    formValues['workweek.alignment'] = workbookOvertimeEdits['workweek.alignment'] ?? defaultAlignment;
  }
  const changes: Settings = {};
  for (const field of visibleCatalog) {
    // These settings apply to a new source even when the values match the old profile.
    const workbookSetting = workbookDefaults && workbookOvertimeFields.includes(field.id);
    if (editable(field.id) && (workbookSetting || settingEdited(field, formValues[field.id], baseline[field.id]))) {
      changes[field.id] = readValue(field, formValues[field.id]);
    }
  }
  const warnings = readinessWarnings(formValues, profile.connected_source_active, profile.payroll_intake_source_types,
    profile.hours_sources && { primary: profile.hours_sources.primary.key, rulesFormat: rulesFormat(formValues) });
  if (workbookDefaults && formValues['overtime.mode'] !== 'source_reports') {
    warnings.push('This pay period’s workbook needs source-reported overtime. Set Overtime calculation mode to Source reports before importing.');
  }
  const fieldsIn = (section: string) => visibleCatalog.filter((field) => sectionOf(field) === section && !(adapters.length && field.id === 'intake_adapter'));
  const sections = orderedSections(visibleCatalog).filter((section) => fieldsIn(section).length > 0);
  const changesIn = (section: string): Settings => {
    const ids = new Set(visibleCatalog.filter((field) => sectionOf(field) === section).map((field) => field.id));
    return Object.fromEntries(Object.entries(changes).filter(([key]) => ids.has(key)));
  };
  const hasEdits = visibleCatalog.some((field) => editable(field.id));
  const latest = profile.history[0];
  const layered = profile.layered_settings;
  // While a scheduled version is being edited, each setting's layer, inherited value and Reset describe that version
  // from its start date; the firm defaults summary and Adopt stay on today's. These values were loaded as of as_of.
  const editingScheduled = Boolean(latest) && latest.effective_on > profile.as_of;
  const fieldLayered = (editingScheduled && profile.scheduled_layered_settings) || layered;
  const layeredByKey = new Map((fieldLayered?.settings ?? []).map((setting) => [setting.key, setting]));
  const layeredToday = new Map((layered?.settings ?? []).map((setting) => [setting.key, setting]));
  const canAdopt = !supportSession && Boolean(layered?.settings.length) && layered!.settings.every((setting) => profile.editable_keys.includes(setting.key));
  const showModules = auth?.hasCapability('payroll_operations') === true;
  // The server refuses these settings in a support view and on a practice copy.
  const practiceCopy = activeCompany?.id === companyId && isTestWorkspaceCompany(activeCompany) && activeCompany?.demo !== true;
  const showTimeLock = auth?.hasCapability('manage_time_tracking_lock') === true && !supportToken && !practiceCopy;
  // Who reviews time and whether approvers may approve their own: Client management.
  const showSelfApproval = (auth?.hasCapability('manage_client_administration') === true || companyClientAdministration) && !supportToken && !practiceCopy && selfApprovalForbiddenFor !== companyId;

  function say(section: string, message: string) {
    setNotice({ section, message });
    requestAnimationFrame(() => noticeBox.current?.focus());
  }

  /** The draft on a new version of the profile: edits nobody saved yet stay, except the settings that were just saved. */
  function rebase(updated: OperatingProfileResponse, saved: Set<string>) {
    setDraft((current) => {
      const next = draftFor(updated);
      for (const field of updated.catalog) {
        if (saved.has(field.id) || !updated.editable_keys.includes(field.id) || updated.locked_keys.includes(field.id)) continue;
        if (settingEdited(field, current[field.id], baseline[field.id])) next[field.id] = current[field.id];
      }
      return next;
    });
  }

  /** A reset or adoption saved: show the new profile, keeping any other unsaved edits in the form. */
  function provenanceSaved(updated: OperatingProfileResponse, message: string) {
    const touched = new Set(provenanceChange && fieldLayered ? settingsFor(provenanceChange, fieldLayered.settings).map((setting) => setting.key) : []);
    setProfile(updated);
    rebase(updated, touched);
    // A reset or adoption of the overtime pair replaces any unsaved workbook overtime edit, so a later save can't put it back.
    setWorkbookOvertimeEdits((current) => Object.fromEntries(Object.entries(current).filter(([key]) => !touched.has(key))));
    setProvenanceChange(null);
    setError(null);
    say(openId, message);
  }

  function updateDraft(next: Settings) {
    if (rulesFormat(next) !== rulesFormat(draft)) {
      if (editable('intake.required_sources')) next['intake.required_sources'] = null;
      setWorkbookOvertimeEdits({});
    }
    setDraft(next);
  }

  function changeSetting(field: CatalogEntry, value: SettingValue) {
    setNotice(null);
    if (field.id === 'hours_source' && adapters.length) {
      const adapter = typeof value === 'string' && adapters.includes(value) ? value : null;
      updateDraft({ ...draft, hours_source: adapter ? 'intake_adapter' : value, intake_adapter: adapter });
      return;
    }
    if (switchingToWorkbook && workbookOvertimeFields.includes(field.id)) {
      setWorkbookOvertimeEdits(current => ({ ...current, [field.id]: value }));
      return;
    }
    if (field.id !== 'offering' || typeof value !== 'string') {
      const next = { ...draft, [field.id]: value };
      if (field.id === 'hours_source' && value !== 'intake_adapter' && editable('intake_adapter')) next.intake_adapter = null;
      updateDraft(next);
      return;
    }

    const preset = profile.offering_presets[value] ?? {};
    const next: Settings = { ...draft, offering: value };
    const skipped: string[] = [];
    for (const [key, presetValue] of Object.entries(preset)) {
      if (editable(key)) next[key] = presetValue;
      // A setting this page doesn't show isn't one the person could have changed here.
      else if (draft[key] !== presetValue && visibleCatalog.some((item) => item.id === key)) skipped.push(profile.catalog.find((item) => item.id === key)?.label ?? key);
    }
    updateDraft(next);
    // Each part saves on its own, so a setting the preset filled in elsewhere is opened for editing there and named here.
    const elsewhere = [...new Set(visibleCatalog
      .filter((item) => sectionOf(item) !== sectionOf(field) && editable(item.id) && settingEdited(item, next[item.id], baseline[item.id]))
      .filter((item) => item.id in preset).map(sectionOf))];
    setEditing((current) => ({ ...current, ...Object.fromEntries(elsewhere.map((section) => [section, true])) }));
    setPresetNote([
      skipped.length ? `Preset applied. Kept ${skipped.join(', ')} because your access does not allow those changes.` : 'Preset applied. It isn’t saved yet.',
      elsewhere.length && `It also filled in settings under ${elsewhere.map((section) => `“${sectionCopy(section).title}”`).join(' and ')}. Save there too.`,
    ].filter(Boolean).join(' '));
  }

  function closeEditor(section: string) {
    setEditing((current) => ({ ...current, [section]: false }));
    setStarts((current) => ({ ...current, [section]: '' }));
    setReasons((current) => ({ ...current, [section]: '' }));
    setError((current) => current?.section === section ? null : current);
    if (section === 'intake') setWorkbookOvertimeEdits({});
    if (section === 'client_portal') setPresetNote('');
  }

  /** Cancel puts back this section's settings and leaves every other section's edits alone. */
  function cancel(section: string) {
    setDraft((current) => ({
      ...current,
      ...Object.fromEntries(profile.catalog.filter((field) => sectionOf(field) === section).map((field) => [field.id, baseline[field.id]])),
    }));
    closeEditor(section);
  }

  async function save(section: string, effectiveOn: string) {
    const sectionChanges = changesIn(section);
    if (saving || !effectiveOn || !Object.keys(sectionChanges).length) return;
    setSaving(true);
    setError(null);
    try {
      const response = await operatingProfileApi.update(companyId, {
        effective_on: effectiveOn, reason: (reasons[section] ?? '').trim(), lock_version: profile.lock_version, changes: sectionChanges,
      });
      setProfile(response);
      rebase(response, new Set(Object.keys(sectionChanges)));
      closeEditor(section);
      say(profileSectionId(section), `Saved. Starts ${formatDate(response.saved.effective_on)}.`);
      if (sectionChanges[LIFECYCLE_MODE_KEY] !== undefined) void refreshCompanies();
    } catch (problem) {
      setError({ section, message: problem instanceof Error ? problem.message : 'These settings could not be saved.', stale: problem instanceof ApiError && problem.status === 409 });
    } finally {
      setSaving(false);
    }
  }

  const hoursSourceChoice = (settings: Settings) => settings.hours_source === 'intake_adapter' ? settings.intake_adapter : settings.hours_source;
  const noticeFor = (id: string) => notice?.section === id && (
    <div ref={noticeBox} tabIndex={-1} className="mb-4"><Alert tone="success" role="status">{notice.message}</Alert></div>
  );
  const row = (id: string) => ({ id, open: openId === id, onToggle: toggle });
  const payrollSections = ['intake', 'payday', 'payroll'];

  function settingsSection(section: string) {
    const copy = sectionCopy(section);
    const fields = fieldsIn(section);
    const id = profileSectionId(section);
    const sectionChanges = changesIn(section);
    const canEdit = fields.some((field) => editable(field.id));
    const format = rulesFormat(inEffect);
    const scheduledChanges = editingScheduled ? fields.filter((field) => settingEdited(field, baseline[field.id], inEffect[field.id])) : [];
    const asDropdown = (field: CatalogEntry): CatalogEntry => field.id === 'hours_source' && adapters.length ? {
      ...field,
      allowed: [
        ...(Array.isArray(field.allowed) ? field.allowed.map(String).filter((source) => source !== 'intake_adapter') : []),
        ...adapters,
      ],
    } : field;
    const valueIn = (field: CatalogEntry, settings: Settings): SettingValue =>
      field.id === 'hours_source' && adapters.length ? hoursSourceChoice(settings) : field.id === rulesFormatKey ? rulesFormat(settings) : settings[field.id];
    const withField = (field: CatalogEntry) => <>
      {field.id === LIFECYCLE_MODE_KEY && preflight && <LifecyclePreflightSummary checks={preflight} companyId={companyId} />}
      {field.id === 'offering' && presetNote && <p role="status" className="mt-2 text-sm text-neutral-600">{presetNote}</p>}
    </>;
    return (
      <ProfileSection key={id} {...row(id)} title={copy.title} impact={copy.impact} unsaved={Object.keys(sectionChanges).length > 0}
        summary={sectionSummary(section, inEffect, typeof format === 'string' ? settingLabel(format, 'intake_adapter') : null,
          preflight?.lifecycle_mode_activation_status === 'active')}>
        {noticeFor(id)}
        <div className="space-y-4">
          <p className="max-w-3xl text-sm text-neutral-700">{copy.about}{section === 'year_end' && canEditClient && <>{' '}<Link className={INLINE_LINK} to={editClientPath}>Open Edit Client</Link></>}</p>
          {section === 'intake' && canEditFormats && <p className="text-sm text-neutral-700">To enable file imports or change what the client uploads, use Payroll file formats in <Link className={INLINE_LINK} to={payrollFileFormatsPath(companyId)}>Edit Client</Link>.</p>}
          {scheduledChanges.length > 0 && <Alert tone="info">
            A change is already set to start {formatDate(latest.effective_on)}:
            <ul className="mt-1 list-disc pl-5">{scheduledChanges.map((field) => <li key={field.id}>{field.label}: {settingText(asDropdown(field), valueIn(field, baseline))}</li>)}</ul>
          </Alert>}
          {editing[section] ? (
            <SectionEditor id={id} title={copy.title} changes={sectionChanges} saving={saving} profile={profile} today={today}
              chosenDate={chosenDate(section)} onDate={(value) => setStarts((current) => ({ ...current, [section]: value }))}
              reason={reasons[section] ?? ''} onReason={(value) => setReasons((current) => ({ ...current, [section]: value }))}
              modeBlocked={sectionChanges[LIFECYCLE_MODE_KEY] === 'client_managed' && preflight?.ready !== true}
              overtimeBlocked={section === 'intake' && formValues['workweek.alignment'] === 'warn_if_offset' && formValues['overtime.mode'] !== 'source_reports'}
              error={error?.section === section ? error : null} reload={reload}
              onSave={(effectiveOn) => void save(section, effectiveOn)} onCancel={() => cancel(section)}>
              {fields.map((field) => (
                <div key={field.id} className="min-w-0">
                  <SettingControl field={asDropdown(field)} value={valueIn(field, formValues)}
                    editable={editable(field.id) && (field.id !== 'hours_source' || !adapters.length || editable('intake_adapter'))}
                    locked={profile.locked_keys.includes(field.id)} companyId={companyId} onChange={(value) => changeSetting(field, value)} />
                  {settingNote(field.id) && <p className="mt-1.5 text-sm text-neutral-600">{settingNote(field.id)}</p>}
                  {layeredByKey.has(field.id) && (
                    <LayeredSettingMeta setting={layeredByKey.get(field.id)!} legacyPinned={fieldLayered?.legacy_pinned === true} canReset={editable(field.id)}
                      edited={settingEdited(field, formValues[field.id], baseline[field.id])}
                      portalOff={DORMANT_PORTAL[field.id] && !formValues[DORMANT_PORTAL[field.id].flag] ? DORMANT_PORTAL[field.id].portal : null}
                      onReset={() => setProvenanceChange({ kind: 'reset', key: field.id })} />
                  )}
                  {withField(field)}
                </div>
              ))}
            </SectionEditor>
          ) : <>
            <dl className="grid gap-x-6 gap-y-4 sm:grid-cols-2">
              {fields.map((field) => (
                <div key={field.id} className="min-w-0" data-setting={field.id}>
                  <dt className="flex items-center justify-between gap-2 text-sm text-neutral-600">{field.label}<Help field={field} /></dt>
                  <dd className="break-words text-sm font-medium text-neutral-950">
                    {profile.locked_keys.includes(field.id)
                      ? <LockedValue field={field} value={inEffect[field.id]} companyId={companyId} />
                      : settingText(asDropdown(field), valueIn(field, inEffect))}
                    {layeredToday.has(field.id) && <span className="mt-1 block"><ProvenanceBadge provenance={layeredToday.get(field.id)!.provenance_key} label={provenanceLabel(layeredToday.get(field.id)!)} /></span>}
                    {/* The year-end part says once, above, that its contact is only notes. */}
                    {!(section === 'year_end' && isNoteOnly(field.id)) && settingNote(field.id) && <span className="mt-1 block font-normal text-neutral-600">{settingNote(field.id)}</span>}
                    {withField(field)}
                  </dd>
                </div>
              ))}
            </dl>
            {canEdit && <Button type="button" variant="outline" className="min-h-11!" aria-label={`Edit ${copy.title}`}
              onClick={() => { setNotice(null); setEditing((current) => ({ ...current, [section]: true })); }}>Edit</Button>}
          </>}
          {section === 'intake' && (profile.hours_sources?.primary.key === 'cornerstone_workbook' || rulesFormat(draft) === 'cornerstone_workbook' || profile.workbook_setup?.portal_selected) &&
            <WorkbookSetup profile={profile} companyId={companyId} date={chosenDate(section) || profile.workbook_setup?.earliest_draft_date || undefined} />}
        </div>
      </ProfileSection>
    );
  }

  const editClientPath = `/settings/clients?edit=${companyId}`;
  const canEditClient = !supportSession && Boolean(auth?.isAdmin || auth?.hasCapability('manage_client_configuration'));
  const firmOverrides = layered?.settings.filter((setting) => setting.explicit_override).length ?? 0;

  return (
    <>
      <UnsavedPayrollChangesGuard dirty={Object.keys(changes).length > 0 || hoursSourceDirty} message={UNSAVED_MESSAGE} />
      <Header title="How this client runs" mobileSticky={false}
        description="What’s set up for this client. Open a part to see it or change it; each part saves on its own." />
      <div ref={list} className="mx-auto max-w-5xl space-y-6 p-4 sm:p-6 lg:p-8">
        <BlockedLifecycleActivation profile={profile} companyId={companyId} disabled={saving} inboxReturn={params.get('inbox')} onUpdated={(updated) => {
          setProfile(updated);
          void refreshCompanies();
          rebase(updated, new Set([LIFECYCLE_MODE_KEY]));
          setError(null);
          const activationStatus = updated.employee_lifecycle_preflight?.lifecycle_mode_activation_status;
          say('page', activationStatus === 'active' ? 'Client-managed mode is active.'
            : activationStatus === 'scheduled' ? 'The blocked switch was reverted. A later switch is still scheduled.'
              : 'The scheduled switch was reverted.');
        }} />
        {noticeFor('page')}
        {!hasEdits && !supportSession && <Alert tone="info">You can see these settings but not change them.</Alert>}
        {supportSession && <SupportSessionNote />}
        {warnings.length > 0 && <Alert tone="warning" aria-live="polite">
          <h2 className="font-semibold">Check these</h2>
          <ul className="list-disc space-y-1 pl-5">{warnings.map((warning) => <li key={warning}>{warning}</li>)}</ul>
        </Alert>}
        <ClientCanDo company={thisCompany} companyId={companyId} portalEnabled={profile.effective.client_portal_enabled} canEditFormats={canEditFormats} supportSession={supportSession} />
        {provenanceChange && fieldLayered && <ProvenanceChangeDialog change={provenanceChange} profile={profile} companyId={companyId}
          layered={provenanceChange.kind === 'reset' ? fieldLayered : layered}
          onClose={() => setProvenanceChange(null)} onDone={provenanceSaved} />}
        <SectionGroup title="Running payroll">
          {profile.hours_sources && (
            <ProfileSection {...row(HOURS_ID)} title="Where hours come from" impact="pay" unsaved={hoursSourceDirty}
              summary={hoursSourceSummary(profile.hours_sources)}>
              <PrimaryHoursSourceForm sources={profile.hours_sources} onDirtyChange={setHoursSourceDirty}
                editable={!supportSession && profile.editable_keys.includes('hours_source')} companyId={companyId}
                onSaved={updated => setProfile(current => ({ ...current, hours_sources: updated.hours_sources }))} />
            </ProfileSection>
          )}
          {sections.filter((section) => payrollSections.includes(section)).map(settingsSection)}
        </SectionGroup>
        {sections.some((section) => !payrollSections.includes(section)) && <SectionGroup title="What people can see and do">
          {sections.filter((section) => !payrollSections.includes(section)).map(settingsSection)}
        </SectionGroup>}
        {auth && (showModules || showTimeLock || showSelfApproval) && <SectionGroup title="Extra features and time">
          {showModules && <ProfileSection {...row(MODULES_ID)} title="Modules" summary={modulesSummary ?? 'Features you can turn on or off for this client.'}>
            <CompanyModules companyId={companyId} canManage={auth.isAdmin && auth.hasCapability('manage_organization')} supportSessionNote={false} embedded onSummary={setModulesSummary} />
          </ProfileSection>}
          {showTimeLock && <ProfileSection {...row(TIME_LOCK_ID)} title="Time lock" summary={timeLockSummary ?? 'When time has to be approved, and who can lock it.'}>
            <TimeLockSettings key={companyId} embedded onSummary={setTimeLockSummary} />
          </ProfileSection>}
          {showSelfApproval && <ProfileSection {...row(SELF_APPROVAL_ID)} title="Approvers can approve their own time" impact="access" summary={selfApprovalSummary}>
            <SelfApprovalSettings key={companyId} embedded onSummary={setSelfApprovalSummary} onForbidden={() => setSelfApprovalForbiddenFor(companyId)} />
          </ProfileSection>}
        </SectionGroup>}
        {(layered || profile.history.length > 0) && <SectionGroup title="Firm defaults and past changes">
          {layered && <ProfileSection {...row(FIRM_DEFAULTS_ID)} title="Firm defaults"
            summary={layered.legacy_pinned ? 'This client keeps its own earlier settings, so the firm’s defaults don’t reach it.'
              : firmOverrides ? `${firmOverrides} ${firmOverrides === 1 ? 'setting is' : 'settings are'} this client’s own. The rest follow the defaults.` : 'This client follows the defaults.'}>
            {noticeFor(FIRM_DEFAULTS_ID)}
            <FirmDefaultsBody layered={layered} companyId={companyId} canAdopt={canAdopt} onAdopt={() => setProvenanceChange({ kind: 'adopt' })} />
          </ProfileSection>}
          {profile.history.length > 0 && <ProfileSection {...row(HISTORY_ID)} title="Past changes"
            summary={editingScheduled ? `The newest change starts ${formatDate(latest.effective_on)}.` : `These settings have been in effect since ${formatDate(latest.effective_on)}.`}>
            <ol className="divide-y divide-neutral-200">
              {profile.history.map((version) => (
                <li key={version.version} className="py-3 first:pt-0 last:pb-0">
                  <p className="text-sm font-semibold text-neutral-950">{version.ends_on ? formatDateRange(version.effective_on, version.ends_on) : `${formatDate(version.effective_on)} onwards`}</p>
                  {version.reason && <p className="mt-1 break-words text-sm text-neutral-700">{version.reason}</p>}
                  <p className="mt-1 text-sm text-neutral-600">Version {version.version}</p>
                </li>
              ))}
            </ol>
          </ProfileSection>}
        </SectionGroup>}
      </div>
    </>
  );
}

/** One section open at a time, named in the address so a link can open it. */
function useOpenSection() {
  const location = useLocation();
  const list = useRef<HTMLDivElement>(null);
  // The address bar knows the open part even when the router doesn't (toggle below), so a reload of the settings reopens it.
  const [openId, setOpenId] = useState(() => sectionFromHash(location.hash || window.location.hash));
  const [seenVisit, setSeenVisit] = useState(location.key + location.hash);
  const visit = location.key + location.hash;
  // A link to a section, from here or another page, opens it.
  if (visit !== seenVisit) {
    setSeenVisit(visit);
    if (location.hash) setOpenId(sectionFromHash(location.hash));
  }
  const header = (id: string) => [...list.current?.querySelectorAll<HTMLElement>('[data-section-toggle]') ?? []].find((button) => button.dataset.sectionToggle === id);

  useEffect(() => {
    if (!location.hash) return;
    const button = header(sectionFromHash(location.hash));
    // The section, not the button: its scroll margin keeps the title clear of the sticky page header.
    button?.closest('section')?.scrollIntoView?.({ block: 'start' });
    button?.focus({ preventScroll: true });
  }, [location.hash, location.key]);

  // Closing the section above would push the pressed one out from under the pointer: keep it where it was.
  const pressed = useRef<{ id: string; top: number } | null>(null);
  useLayoutEffect(() => {
    const before = pressed.current;
    pressed.current = null;
    const top = before && header(before.id)?.getBoundingClientRect().top;
    if (before && top != null && top !== before.top) appScroller().scrollTop += top - before.top;
  }, [openId]);

  const toggle = useCallback((id: string) => {
    const top = header(id)?.getBoundingClientRect().top;
    pressed.current = top == null ? null : { id, top };
    setOpenId((current) => {
      const next = current === id ? '' : id;
      // Not a router move, which would scroll the page to the section.
      window.history.replaceState(window.history.state, '', `${window.location.pathname}${window.location.search}${next ? `#${next}` : ''}`);
      return next;
    });
  }, []);

  return { openId, toggle, list };
}

/** One section's form: its settings, when they start and why, and a Save that sends only them. */
function SectionEditor({ id, title, changes, saving, profile, today, chosenDate, onDate, reason, onReason, modeBlocked, overtimeBlocked, error, reload, onSave, onCancel, children }: {
  id: string; title: string; changes: Settings; saving: boolean; profile: OperatingProfileResponse; today: string;
  chosenDate: string; onDate: (value: string) => void; reason: string; onReason: (value: string) => void;
  modeBlocked: boolean; overtimeBlocked: boolean; error: { message: string; stale: boolean } | null;
  reload: () => void; onSave: (effectiveOn: string) => void; onCancel: () => void; children: ReactNode;
}) {
  const reasonId = useId();
  const dateHelpId = useId();
  const form = useRef<HTMLFormElement>(null);
  // Edit was replaced by this form, so move there instead of leaving focus nowhere.
  useEffect(() => { form.current?.focus({ preventScroll: true }); }, []);

  // Changes start with a draft pay period, except the few settings pay never reads, saved on their own.
  const todayForward = profile.today_forward_keys ?? [];
  const changedKeys = Object.keys(changes);
  const canStartToday = changedKeys.length > 0 && changedKeys.every((key) => todayForward.includes(key));
  const mixedWithToday = !canStartToday && changedKeys.some((key) => todayForward.includes(key));
  const effectiveDates = canStartToday
    ? [today, ...profile.available_effective_dates.filter((date) => date !== today)] : profile.available_effective_dates;
  const startsOn = effectiveDates.includes(chosenDate) ? chosenDate : canStartToday ? today : '';
  const earliestDate = profile.available_effective_dates[0];
  const latest = profile.history[0];
  const correctionDate = latest?.version > 1 && latest.effective_on > today ? latest.effective_on : null;
  // With no draft open, say so only once there's a change to save.
  const draftHelp = earliestDate ? `Earliest available draft period starts ${formatDate(earliestDate)}.`
    : changedKeys.length ? 'These changes need a draft pay period to start in, and none is available yet. Create the next pay period, then save.' : '';
  const scheduled = profile.history.filter((version) => version.effective_on > today);
  const scheduledHelp = scheduled.length > 1 ? ' The versions already scheduled get them too.'
    : scheduled.length ? ` The version scheduled for ${formatDate(scheduled[0].effective_on)} gets them too.` : '';
  const dateHelp = canStartToday
    ? `These settings don’t affect pay, so they can start today.${startsOn === today ? scheduledHelp : ''}`
    : [mixedWithToday && 'Phone sign-in, former employee access and the year-end contact can start today if you save them on their own.', draftHelp].filter(Boolean).join(' ');
  const blocked = modeBlocked || overtimeBlocked;

  return (
    <form ref={form} tabIndex={-1} aria-label={`Edit ${title}`} className="space-y-5 focus-visible:outline-none" data-section-form={id}
      onSubmit={(event) => { event.preventDefault(); if (!blocked && !error?.stale && reason.trim()) onSave(startsOn); }}>
      <fieldset disabled={saving} className="min-w-0 space-y-5">
        <div className="grid gap-x-6 gap-y-3 sm:grid-cols-2">{children}</div>
        <div className="space-y-4 border-t border-neutral-200 pt-4">
          <Select label="Starts on" required value={startsOn} className="min-h-11 text-base sm:max-w-xs sm:text-sm"
            disabled={!effectiveDates.length} aria-describedby={dateHelp ? dateHelpId : undefined}
            placeholder="Select a draft pay period" onChange={(event) => onDate(canStartToday && event.target.value === today ? TODAY : event.target.value)}>
            {effectiveDates.map((date) => (
              <option key={date} value={date}>{canStartToday && date === today ? `Today (${formatDate(date)})` : formatDate(date)}{date === correctionDate ? ' (correct scheduled version)' : ''}</option>
            ))}
          </Select>
          {dateHelp && <p id={dateHelpId} className="text-sm text-neutral-600">{dateHelp}</p>}
          <div className="space-y-1.5">
            <Label htmlFor={reasonId}>Reason for change</Label>
            <Textarea id={reasonId} className="text-base!" required value={reason} onChange={(event) => onReason(event.target.value)} />
          </div>
          {modeBlocked && <Alert tone="warning">Resolve the employee lifecycle preflight checks above before saving this mode change.</Alert>}
          {overtimeBlocked && <Alert tone="warning" role="status">Warn if offset requires Source reports. Set Overtime calculation mode to Source reports, or set Workweek alignment policy to Aligned.</Alert>}
          {error && <Alert tone="error" role="alert">{error.message}</Alert>}
          <div className="flex flex-col gap-2 sm:flex-row">
            {error?.stale
              ? <Button type="button" variant="outline" className="min-h-11!" onClick={reload}>Reload and discard draft</Button>
              : <Button type="submit" className="min-h-11!" disabled={saving || blocked || !reason.trim() || !startsOn || !changedKeys.length}>
                {saving ? 'Saving…' : 'Save changes'}
              </Button>}
            <Button type="button" variant="outline" className="min-h-11!" onClick={onCancel}>Cancel</Button>
          </div>
        </div>
      </fieldset>
    </form>
  );
}

function ProfileLoader({ companyId }: { companyId: number }) {
  const [attempt, setAttempt] = useState(0);
  const [result, setResult] = useState<{ data: OperatingProfileResponse } | { error: string } | null>(null);
  function reload() {
    setResult(null);
    setAttempt((current) => current + 1);
  }

  useEffect(() => {
    const controller = new AbortController();
    operatingProfileApi.get(companyId, controller.signal).then(
      (data) => { if (!controller.signal.aborted) setResult({ data }); },
      (problem: unknown) => {
        if (!controller.signal.aborted) setResult({ error: problem instanceof Error ? problem.message : 'Unable to load the operating profile.' });
      },
    );
    return () => controller.abort();
  }, [companyId, attempt]);

  if (!result) return <WorkspaceLoader label="Loading operating profile" />;
  if ('error' in result) {
    return <div className="space-y-3 p-4"><Alert tone="error" role="alert">{result.error}</Alert><Button onClick={reload}>Try again</Button></div>;
  }
  return <ProfileForm data={result.data} companyId={companyId} reload={reload} />;
}

export function ClientOperatingProfile() {
  const { companyId } = useParams();
  return <ProfileLoader key={companyId} companyId={Number(companyId)} />;
}
