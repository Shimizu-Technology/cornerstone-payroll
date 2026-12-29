import { formatDate, formatDateRange } from '@/lib/display-date';
import { Fragment, useEffect, useId, useRef, useState, type FormEvent } from 'react';
import { Info, LockKeyhole, RotateCcw } from 'lucide-react';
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
  operatingProfileApi, type CatalogEntry, type LayeredSetting, type LayeredSettings, type OperatingProfileResponse, type SettingValue, type Settings,
} from '@/services/operating-profile';
import { readSettingValue as readValue, settingEdited } from '@/lib/operating-profile-settings';
import { ProvenanceBadge } from '@/components/platform/layered/ProvenanceBadge';
import { ProvenanceChangeDialog } from '@/components/platform/layered/ProvenanceChangeDialog';
import { settingsFor, type ProvenanceChange } from '@/components/platform/layered/provenanceChange';
import { SETTING_VALUE_LABELS, provenanceLabel, settingValueLabel } from '@/components/platform/layered/settingLabels';
import { useGuamToday } from '@/lib/useGuamToday';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { useSupportSession } from '@/lib/support-session';
import { FIRM_DEFAULTS_TAB, companyCloseoutChecklistPath, employeeAppSwitchPath, organizationPackagePath } from '@/lib/routes';
import { canChangePayrollFileFormats, CLIENT_CAN_DO_ID, CLIENT_PORTAL_MODULE, clientFileSending, payrollFileFormatsNote, payrollFileFormatsPath } from '@/lib/clientFileSending';
import { useOptionalEntitlements } from '@/hooks/useEntitlements';
import type { CompanyListItem } from '@/services/api';

const sectionLabels: Record<string, string> = {
  core: 'Payroll setup',
  intake: 'Payroll intake',
  payday: 'Paydays',
  payroll: 'Payroll withholding',
  client_portal: 'Client portal',
  year_end: 'Year-end filing',
  employee_portal: 'Employee portal',
  platform: 'Platform features',
};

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
  const fieldLabel = fieldId ? settingValueLabels[fieldId]?.[value] ?? (FILE_FORMAT_FIELDS.includes(fieldId) ? settingValueLabels.intake_adapter[value] : undefined) : undefined;
  if (fieldLabel) return fieldLabel;
  if (value === 'intake_adapter') return 'Upload payroll files';
  return value.replaceAll('_', ' ').replace(/^./, (letter) => letter.toUpperCase());
}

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
    const value: unknown = field.storage === 'column'
      ? version[field.id as keyof typeof version]
      : field.id.split('.').reduce<unknown>((node, key) => (node as Record<string, unknown> | null)?.[key], version.options);
    if (scheduled && inherits(field.id)) return [field.id, scheduledLayered.get(field.id) as SettingValue];
    if (layered.has(field.id) && !(scheduled && value !== undefined)) return [field.id, layered.get(field.id) as SettingValue];
    return [field.id, (value === undefined ? field.default : value) as SettingValue];
  }));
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
function FirmDefaultsCard({ id, layered, companyId, canAdopt, onAdopt }: {
  id: string; layered: LayeredSettings; companyId: number; canAdopt: boolean; onAdopt: () => void;
}) {
  const auth = useOptionalAuth();
  // The client's own grants, so delegated Client management staff get the checklist link too.
  const canConfigureChecklist = useOptionalSelectedCompanyCapability('manage_client_configuration', companyId);
  const overrides = layered.settings.filter((setting) => setting.explicit_override).length;
  // Name the layers the inherited settings actually come from (firm, plan, workbook, adapter or platform).
  const sources = [...new Set(layered.settings.filter((setting) => !setting.explicit_override).map(provenanceLabel))];
  const sourceText = sources.length ? sources.join(', ') : 'the layers above this client';
  return (
    <Card id={id} className="scroll-mt-24 lg:scroll-mt-44">
      <CardHeader><CardTitle>Firm defaults</CardTitle></CardHeader>
      <CardContent className="space-y-3 text-sm text-neutral-700">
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
      </CardContent>
    </Card>
  );
}

function PrimaryHoursSourceForm({ id, sources, editable, companyId, onSaved }: {
  id: string;
  sources: NonNullable<OperatingProfileResponse['hours_sources']>;
  editable: boolean;
  companyId: number;
  onSaved: (profile: OperatingProfileResponse) => void;
}) {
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
      setStatus('Primary hours source saved for new pay runs.');
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'The primary hours source could not be saved.');
    } finally {
      setSaving(false);
    }
  }

  return <Card id={id} className="scroll-mt-24 lg:scroll-mt-44">
    <CardHeader><CardTitle>Hours sources</CardTitle></CardHeader>
    <CardContent className="grid gap-5 sm:grid-cols-2">
      <form className="space-y-3" onSubmit={save}>
        <Select label="Primary hours source" className="min-h-11 text-base sm:text-sm" value={source}
          disabled={!editable || saving} onChange={event => { setSource(event.target.value); setStatus(''); }}>
          {options.map(key => <option key={key} value={key}>{settingLabel(key, 'primary_hours_source')}</option>)}
        </Select>
        <p className="text-sm text-neutral-600">Existing pay runs keep their primary source.</p>
        {changing && <Input label="Reason for changing the primary hours source" maxLength={2000} required
          value={reason} disabled={saving} onChange={event => setReason(event.target.value)} />}
        {changing && <Button type="submit" disabled={saving || !reason.trim()}>
          {saving ? 'Saving…' : 'Save primary hours source'}
        </Button>}
        {status && <p role="status" className="text-sm text-success-700">{status}</p>}
        {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
      </form>
      <div className="text-sm text-neutral-700">
        {sources.secondary.length > 0 && <>
          <h3 className="font-medium">Secondary sources</h3>
          <ul className="mt-1 list-disc space-y-1 pl-5">
            {sources.secondary.map(item => <li key={item.key}>{item.label}</li>)}
          </ul>
        </>}
        {sources.portal_format && <p className="mt-2">Client portal uploads use {sources.portal_format.label}.</p>}
      </div>
    </CardContent>
  </Card>;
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
        <p className="mt-2 text-sm">{field.what}</p>
        <p className="mt-2 text-sm">{field.effect}</p>
        <p className="mt-2 text-sm text-neutral-600"><strong>Example</strong> {field.example}</p>
        <Button type="button" variant="outline" className="mt-4" popoverTarget={id} popoverTargetAction="hide">Close help</Button>
      </div>
    </>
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
  // The switch page needs this capability (App.tsx); without it, say who can change it.
  const canSwitch = useOptionalAuth()?.hasCapability('manage_employee_app_switch') === true;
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
      {locked && field.managed_by_employee_app_switch ? (
        <div className="flex min-h-11 flex-wrap items-center gap-x-2 text-sm text-neutral-600">
          <span>{value === true ? 'On' : 'Off'} ·</span>
          {canSwitch
            ? <Link className={INLINE_LINK} to={employeeAppSwitchPath(companyId)}>Change on Turn employee app on or off</Link>
            : <span>Ask an admin with access to the employee app switch to change it.</span>}
        </div>
      ) : locked ? (
        <div className="flex min-h-11 items-center gap-2 text-sm text-neutral-600">
          <LockKeyhole className="size-4 shrink-0" aria-hidden="true" />
          <span>{field.type === 'boolean' ? 'Off' : field.type === 'enum' ? settingLabel(text, field.id) : text} · Coming soon</span>
        </div>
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

/** Links to each part of this long page, so a phone doesn't have to scroll past every section to reach the last one. */
function SectionJumpLinks({ links }: { links: { id: string; label: string }[] }) {
  if (links.length < 2) return null;
  return (
    <nav aria-label="Sections on this page">
      <ul className="flex flex-wrap gap-2">
        {links.map((link) => (
          <li key={link.id}>
            <a href={`#${link.id}`}
              className="inline-flex min-h-11 items-center rounded-full border border-neutral-200 bg-white px-3.5 text-sm font-medium text-neutral-700 hover:border-primary-300 hover:text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-9">
              {link.label}
            </a>
          </li>
        ))}
      </ul>
    </nav>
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
    <Card>
      <CardHeader><CardTitle>Hours workbook setup</CardTitle></CardHeader>
      <CardContent>
        <ul className="space-y-2 text-sm text-neutral-700">
          <li>{enabled ? 'Ready: staff can import the hours workbook.' : <><Link className="underline" to={fileFormats}>Enable the hours workbook in Edit Client</Link> for staff import.</>}</li>
          <li>{portalStatus}</li>
          <li>{!draft ? 'Select an eligible draft pay period to check its workweek and overtime settings.' : draft.workweek_problem ? <><Link className="underline" to={`/companies/${companyId}/pay-schedule-settings`}>Review the workweek setup</Link> for {formatDate(date)}. {draft.workweek_problem}.</> : `Ready: the saved workweek and overtime settings cover the draft starting ${formatDate(date)}.`}</li>
        </ul>
      </CardContent>
    </Card>
  );
}

function ProfileForm({ data, companyId, reload }: { data: OperatingProfileResponse; companyId: number; reload: () => void }) {
  const auth = useOptionalAuth();
  // Sign in as: the profile (client and employee portals, phone sign-in, lifecycle mode) and the
  // client's modules are read only here; the server refuses a change.
  const supportSession = useSupportSession();
  // A delegated accountant can hold Client management for this company only.
  const companyClientAdministration = useOptionalSelectedCompanyCapability('manage_client_administration', companyId);
  // The company whose grants endpoint refused (403): its card and jump link stay hidden. Keyed by company, so it resets on a switch.
  const [selfApprovalForbiddenFor, setSelfApprovalForbiddenFor] = useState<number | null>(null);
  const [profile, setProfile] = useState(data);
  const [params] = useSearchParams();
  const { refreshCompanies, activeCompany, companies } = useCompany();
  const thisCompany = (companies ?? []).find(company => company.id === companyId) ?? (activeCompany?.id === companyId ? activeCompany : undefined);
  const canEditFormats = canChangePayrollFileFormats(thisCompany, supportSession, Boolean(auth?.isAdmin || auth?.hasCapability('manage_client_configuration')));
  const baseline = draftFor(profile);
  const [draft, setDraft] = useState(() => draftFor(data));
  const [workbookOvertimeEdits, setWorkbookOvertimeEdits] = useState<Settings>({});
  const [dateChoice, setDateChoice] = useState('');
  const [reason, setReason] = useState('');
  const reasonId = useId();
  const dateHelpId = useId();
  const savedNotice = useRef<HTMLDivElement>(null);
  const [presetNote, setPresetNote] = useState('');
  const [saved, setSaved] = useState('');
  const [error, setError] = useState<{ message: string; stale: boolean } | null>(null);
  const [saving, setSaving] = useState(false);
  const [provenanceChange, setProvenanceChange] = useState<ProvenanceChange | null>(null);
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
  const earliestDate = profile.available_effective_dates[0];
  const adapterField = visibleCatalog.find((field) => field.id === 'intake_adapter');
  const adapters = Array.isArray(adapterField?.allowed) ? adapterField.allowed.map(String) : [];
  const hoursSourceSelection = draft.hours_source === 'intake_adapter' ? draft.intake_adapter : draft.hours_source;
  // The page can stay open past Guam midnight, so today isn't always the date it loaded on.
  const guamToday = useGuamToday();
  const today = guamToday > profile.as_of ? guamToday : profile.as_of;
  const effectiveOn = dateChoice === TODAY ? today : dateChoice;
  const switchingToWorkbook = rulesFormat(draft) === 'cornerstone_workbook' && rulesFormat(baseline) !== rulesFormat(draft);
  const workbookDefaults = switchingToWorkbook ? profile.workbook_overtime_defaults?.[effectiveOn || earliestDate] : undefined;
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
  const sectionOrder = [...new Set([...Object.keys(sectionLabels), ...profile.catalog.map((field) => field.section)])];
  const sections = sectionOrder.map((section) => ({
    id: section,
    fields: visibleCatalog.filter((field) => field.section === section && (!(adapters.length && field.id === 'intake_adapter'))),
  })).filter((section) => section.fields.length > 0);
  const hasEdits = visibleCatalog.some((field) => editable(field.id));
  const latest = profile.history[0];
  // Changes start with a draft pay period, except the few settings pay never reads, saved on their own.
  const todayForward = profile.today_forward_keys ?? [];
  const changedKeys = Object.keys(changes);
  const canStartToday = changedKeys.length > 0 && changedKeys.every((key) => todayForward.includes(key));
  const mixedWithToday = !canStartToday && changedKeys.some((key) => todayForward.includes(key));
  const effectiveDates = canStartToday
    ? [today, ...profile.available_effective_dates.filter((date) => date !== today)] : profile.available_effective_dates;
  const startsOn = effectiveDates.includes(effectiveOn) ? effectiveOn : canStartToday ? today : '';
  // With no draft open, say so only once there's a change to save.
  const draftHelp = earliestDate ? `Earliest available draft period starts ${formatDate(earliestDate)}.`
    : Object.keys(changes).length ? 'These changes need a draft pay period to start in, and none is available yet. Create the next pay period, then save.' : '';
  const scheduled = profile.history.filter((version) => version.effective_on > today);
  const scheduledHelp = scheduled.length > 1 ? ' The versions already scheduled get them too.'
    : scheduled.length ? ` The version scheduled for ${formatDate(scheduled[0].effective_on)} gets them too.` : '';
  const dateHelp = canStartToday
    ? `These settings don’t affect pay, so they can start today.${startsOn === today ? scheduledHelp : ''}`
    : [mixedWithToday && 'Phone sign-in, former employee access and the year-end contact can start today if you save them on their own.', draftHelp].filter(Boolean).join(' ');
  const modeBlocked = changes[LIFECYCLE_MODE_KEY] === 'client_managed' && preflight?.ready !== true;
  const overtimeBlocked = formValues['workweek.alignment'] === 'warn_if_offset' && formValues['overtime.mode'] !== 'source_reports';
  const saveBlocked = modeBlocked || overtimeBlocked;
  const correctionDate = latest?.version > 1 && latest.effective_on > today ? latest.effective_on : null;
  const layered = profile.layered_settings;
  // While a scheduled version is being edited, each setting's layer, inherited value and Reset describe that version
  // from its start date; the firm defaults summary and Adopt stay on today's. These values were loaded as of as_of.
  const editingScheduled = Boolean(latest) && latest.effective_on > profile.as_of;
  const fieldLayered = (editingScheduled && profile.scheduled_layered_settings) || layered;
  const layeredByKey = new Map((fieldLayered?.settings ?? []).map((setting) => [setting.key, setting]));
  const canAdopt = !supportSession && Boolean(layered?.settings.length) && layered!.settings.every((setting) => profile.editable_keys.includes(setting.key));
  const showModules = auth?.hasCapability('payroll_operations') === true;
  // The server refuses these settings in a support view and on a practice copy.
  const practiceCopy = activeCompany?.id === companyId && isTestWorkspaceCompany(activeCompany) && activeCompany?.demo !== true;
  const showTimeLock = auth?.hasCapability('manage_time_tracking_lock') === true && !supportToken && !practiceCopy;
  // Who reviews time and whether approvers may approve their own: Client management.
  const showSelfApproval = (auth?.hasCapability('manage_client_administration') === true || companyClientAdministration) && !supportToken && !practiceCopy && selfApprovalForbiddenFor !== companyId;
  const jumpLinks = [
    { id: CLIENT_CAN_DO_ID, label: 'What this client can do' },
    ...(layered ? [{ id: 'profile-firm-defaults', label: 'Firm defaults' }] : []),
    ...(profile.hours_sources ? [{ id: 'profile-hours-sources', label: 'Hours sources' }] : []),
    ...sections.map(({ id }) => ({ id: `profile-section-${id}`, label: sectionLabels[id] ?? settingLabel(id) })),
    ...(showModules ? [{ id: 'profile-modules', label: 'Modules' }] : []),
    ...(showTimeLock ? [{ id: 'profile-time-lock', label: 'Time lock' }] : []),
    ...(showSelfApproval ? [{ id: 'profile-self-approval', label: 'Own time approval' }] : []),
    ...(profile.history.length > 0 ? [{ id: 'profile-version-history', label: 'Version history' }] : []),
  ];

  /** A reset or adoption saved: show the new profile, keeping any other unsaved edits in the form. */
  function provenanceSaved(updated: OperatingProfileResponse, message: string) {
    const touched = new Set(provenanceChange && fieldLayered ? settingsFor(provenanceChange, fieldLayered.settings).map((setting) => setting.key) : []);
    setProfile(updated);
    setDraft((current) => {
      const next = draftFor(updated);
      for (const field of updated.catalog) {
        if (touched.has(field.id)) continue;
        if (settingEdited(field, current[field.id], baseline[field.id])) next[field.id] = current[field.id];
      }
      return next;
    });
    // A reset or adoption of the overtime pair replaces any unsaved workbook overtime edit, so a later save can't put it back.
    setWorkbookOvertimeEdits((current) => Object.fromEntries(Object.entries(current).filter(([key]) => !touched.has(key))));
    setProvenanceChange(null);
    setError(null);
    setSaved(message);
    requestAnimationFrame(() => savedNotice.current?.focus());
  }

  function updateDraft(next: Settings) {
    if (rulesFormat(next) !== rulesFormat(draft)) {
      if (editable('intake.required_sources')) next['intake.required_sources'] = null;
      setWorkbookOvertimeEdits({});
    }
    setDraft(next);
  }

  function changeSetting(field: CatalogEntry, value: SettingValue) {
    setSaved('');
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
      else if (draft[key] !== presetValue) skipped.push(profile.catalog.find((item) => item.id === key)?.label ?? key);
    }
    updateDraft(next);
    setPresetNote(skipped.length ? `Preset applied. Kept ${skipped.join(', ')} because your access does not allow those changes.` : 'Preset applied to your draft.');
  }

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (saving || saveBlocked || error?.stale || !startsOn || !Object.keys(changes).length) return;
    setSaving(true);
    setError(null);
    try {
      const response = await operatingProfileApi.update(companyId, {
        effective_on: startsOn, reason: reason.trim(), lock_version: profile.lock_version, changes,
      });
      setProfile(response);
      setDraft(draftFor(response));
      setWorkbookOvertimeEdits({});
      setSaved(`Version ${response.saved.version} ${startsOn === correctionDate ? 'corrected' : 'saved'}, effective ${formatDate(response.saved.effective_on)}.`);
      requestAnimationFrame(() => savedNotice.current?.focus());
      setDateChoice('');
      setReason('');
      setPresetNote('');
      if (changes[LIFECYCLE_MODE_KEY] !== undefined) void refreshCompanies();
    } catch (problem) {
      setError({ message: problem instanceof Error ? problem.message : 'The operating profile could not be saved.', stale: problem instanceof ApiError && problem.status === 409 });
    } finally {
      setSaving(false);
    }
  }

  return (
    <>
      <Header title="How this client runs" mobileSticky={false}
        description="Configure this client’s payroll workflow, portal access, and filing defaults." />
      <div className="mx-auto max-w-5xl space-y-5 p-4 sm:p-6 lg:p-8">
        <SectionJumpLinks links={jumpLinks} />
        <ClientCanDo company={thisCompany} companyId={companyId} portalEnabled={profile.effective.client_portal_enabled} canEditFormats={canEditFormats} supportSession={supportSession} />
        {canEditFormats && <p className="text-sm text-neutral-700">To enable file imports or change what the client uploads, use Payroll file formats in <Link className={INLINE_LINK} to={payrollFileFormatsPath(companyId)}>Edit Client</Link>.</p>}
        <div className="flex flex-wrap items-center gap-2">
          <Badge variant="info">{profile.effective.persisted ? `Active version ${profile.effective.version}` : 'Default payroll settings'}</Badge>
          {editingScheduled && <Badge variant="outline">Editing scheduled version {latest.version}</Badge>}
        </div>
        <BlockedLifecycleActivation profile={profile} companyId={companyId} disabled={saving} inboxReturn={params.get('inbox')} onUpdated={(updated) => {
          setProfile(updated);
          void refreshCompanies();
          setDraft(current => {
            const next = draftFor(updated);
            for (const field of updated.catalog) {
              if (field.id === LIFECYCLE_MODE_KEY) continue;
              if (!updated.editable_keys.includes(field.id) || updated.locked_keys.includes(field.id)) continue;
              if (settingEdited(field, current[field.id], baseline[field.id])) {
                next[field.id] = current[field.id];
              }
            }
            return next;
          });
          setError(null);
          const activationStatus = updated.employee_lifecycle_preflight?.lifecycle_mode_activation_status;
          setSaved(activationStatus === 'active' ? 'Client-managed mode is active.'
            : activationStatus === 'scheduled' ? 'The blocked switch was reverted. A later switch is still scheduled.'
              : 'The scheduled switch was reverted.');
          requestAnimationFrame(() => savedNotice.current?.focus());
        }} />
        {saved && <div ref={savedNotice} tabIndex={-1}><Alert tone="success" role="status">{saved}</Alert></div>}
        {!hasEdits && <Alert tone="info">You have read-only access to this operating profile.</Alert>}
        <Card>
          <CardHeader><CardTitle>Readiness</CardTitle></CardHeader>
          <CardContent aria-live="polite">
            {warnings.length > 0
              ? <ul className="list-disc space-y-1 pl-5 text-sm text-neutral-700">{warnings.map((warning) => <li key={warning}>{warning}</li>)}</ul>
              : <p className="text-sm text-neutral-600">No configuration gaps detected.</p>}
          </CardContent>
        </Card>
        {supportSession && <SupportSessionNote />}
        {layered && <FirmDefaultsCard id="profile-firm-defaults" layered={layered} companyId={companyId} canAdopt={canAdopt} onAdopt={() => setProvenanceChange({ kind: 'adopt' })} />}
        {provenanceChange && fieldLayered && <ProvenanceChangeDialog change={provenanceChange} profile={profile} companyId={companyId}
          layered={provenanceChange.kind === 'reset' ? fieldLayered : layered}
          onClose={() => setProvenanceChange(null)} onDone={provenanceSaved} />}
        {profile.hours_sources && <PrimaryHoursSourceForm id="profile-hours-sources" sources={profile.hours_sources}
          editable={!supportSession && profile.editable_keys.includes('hours_source')} companyId={companyId}
          onSaved={updated => setProfile(current => ({ ...current, hours_sources: updated.hours_sources }))} />}
        <form className="space-y-5" onSubmit={save}>
          <fieldset disabled={saving} className="min-w-0 space-y-5">
            {sections.map(({ id, fields }) => (
              <Fragment key={id}>
                <Card id={`profile-section-${id}`} className="scroll-mt-24 lg:scroll-mt-44">
                  <CardHeader><CardTitle>{sectionLabels[id] ?? settingLabel(id)}</CardTitle></CardHeader>
                  <CardContent className="grid gap-x-6 gap-y-3 sm:grid-cols-2">
                    {fields.map((field) => (
                      <div key={field.id} className="min-w-0">
                        {field.id === 'hours_source' && adapters.length ? (
                          <SettingControl
                            field={{
                              ...field,
                              allowed: [
                                ...(Array.isArray(field.allowed) ? field.allowed.map(String).filter((source) => source !== 'intake_adapter') : []),
                                ...adapters,
                              ],
                            }}
                            value={hoursSourceSelection}
                            editable={editable(field.id) && editable('intake_adapter')}
                            locked={profile.locked_keys.includes(field.id)} companyId={companyId}
                            onChange={(value) => changeSetting(field, value)}
                          />
                        ) : <SettingControl field={field} value={field.id === rulesFormatKey ? rulesFormat(draft) : formValues[field.id]} editable={editable(field.id)}
                          locked={profile.locked_keys.includes(field.id)} companyId={companyId} onChange={(value) => changeSetting(field, value)} />}
                        {layeredByKey.has(field.id) && (
                          <LayeredSettingMeta setting={layeredByKey.get(field.id)!} legacyPinned={fieldLayered?.legacy_pinned === true} canReset={editable(field.id)}
                            edited={settingEdited(field, formValues[field.id], baseline[field.id])}
                            portalOff={DORMANT_PORTAL[field.id] && !formValues[DORMANT_PORTAL[field.id].flag] ? DORMANT_PORTAL[field.id].portal : null}
                            onReset={() => setProvenanceChange({ kind: 'reset', key: field.id })} />
                        )}
                        {field.id === LIFECYCLE_MODE_KEY && preflight && <LifecyclePreflightSummary checks={preflight} companyId={companyId} />}
                        {field.id === 'offering' && presetNote && <p role="status" className="mt-2 text-sm text-neutral-600">{presetNote}</p>}
                      </div>
                    ))}
                  </CardContent>
                </Card>
                {id === 'core' && (profile.hours_sources?.primary.key === 'cornerstone_workbook' || rulesFormat(draft) === 'cornerstone_workbook' || profile.workbook_setup?.portal_selected) &&
                  <WorkbookSetup profile={profile} companyId={companyId} date={effectiveOn || profile.workbook_setup?.earliest_draft_date || undefined} />}
              </Fragment>
            ))}
            {hasEdits && (
              <Card>
                <CardHeader><CardTitle>Save operating profile</CardTitle></CardHeader>
                <CardContent className="space-y-4">
                  <Select label="Effective date" required value={startsOn} className="min-h-11 text-base sm:max-w-xs sm:text-sm"
                    disabled={!effectiveDates.length} aria-describedby={dateHelp ? dateHelpId : undefined}
                    placeholder="Select a draft pay period" onChange={(event) => setDateChoice(canStartToday && event.target.value === today ? TODAY : event.target.value)}>
                    {effectiveDates.map((date) => (
                      <option key={date} value={date}>{canStartToday && date === today ? `Today (${date})` : date}{date === correctionDate ? ' (correct scheduled version)' : ''}</option>
                    ))}
                  </Select>
                  {dateHelp && <p id={dateHelpId} className="text-sm text-neutral-600">{dateHelp}</p>}
                  <div className="space-y-1.5">
                    <Label htmlFor={reasonId}>Reason for change</Label>
                    <Textarea id={reasonId} className="text-base!" required value={reason} onChange={(event) => setReason(event.target.value)} />
                  </div>
                  {modeBlocked && <Alert tone="warning">Resolve the employee lifecycle preflight checks above before saving this mode change.</Alert>}
                  {overtimeBlocked && <Alert tone="warning" role="status">Warn if offset requires Source reports. Set Overtime calculation mode to Source reports, or set Workweek alignment policy to Aligned.</Alert>}
                  {error && <Alert tone="error" role="alert">{error.message}</Alert>}
                  {error?.stale
                    ? <Button type="button" variant="outline" onClick={reload}>Reload and discard draft</Button>
                    : <Button type="submit" className="min-h-11! w-full sm:w-auto" disabled={saving || saveBlocked || !reason.trim() || !startsOn || !Object.keys(changes).length}>
                      {saving ? 'Saving…' : 'Save operating profile'}
                    </Button>}
                </CardContent>
              </Card>
            )}
          </fieldset>
        </form>
        {auth && showModules && (
          <div id="profile-modules" className="scroll-mt-24 lg:scroll-mt-44">
            <CompanyModules companyId={companyId} canManage={auth.isAdmin && auth.hasCapability('manage_organization')} supportSessionNote={false} />
          </div>
        )}
        {showTimeLock && (
          <div id="profile-time-lock" className="scroll-mt-24 lg:scroll-mt-44">
            <TimeLockSettings key={companyId} />
          </div>
        )}
        {showSelfApproval && (
          <div id="profile-self-approval" className="scroll-mt-24 lg:scroll-mt-44">
            <SelfApprovalSettings key={companyId} onForbidden={() => setSelfApprovalForbiddenFor(companyId)} />
          </div>
        )}
        {profile.history.length > 0 && (
          <Card id="profile-version-history" className="scroll-mt-24 lg:scroll-mt-44">
            <CardHeader><CardTitle>Version history</CardTitle></CardHeader>
            <CardContent>
              <ol className="divide-y divide-neutral-200">
                {profile.history.map((version) => (
                  <li key={version.version} className="py-3 first:pt-0 last:pb-0">
                    <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1">
                      <strong className="text-sm text-neutral-950">Version {version.version}</strong>
                      <span className="text-sm text-neutral-600">{version.ends_on ? formatDateRange(version.effective_on, version.ends_on) : `${formatDate(version.effective_on)} onwards`}</span>
                    </div>
                    {version.reason && <p className="mt-1 break-words text-sm text-neutral-700">{version.reason}</p>}
                  </li>
                ))}
              </ol>
            </CardContent>
          </Card>
        )}
      </div>
    </>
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
