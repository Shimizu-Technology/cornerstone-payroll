import { useCallback, useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { CheckCircle2, FileText, Globe, Plus, ShieldCheck, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { FieldGroup, TaxDialog } from '@/components/tax/TaxFormParts';
import { useReturnDraft } from '@/components/tax/useReturnDraft';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { transmittalProblem } from '@/components/tax/transmittals/transmittalCopy';
import { featureUnavailable, guamDateTime } from '@/lib/tax-practice';
import { ApiError } from '@/services/api';
import {
  taxWorkApi,
  type HostingRegionPolicy,
  type InfectedFilePolicy,
  type TaxComplianceTemplate,
  type TaxComplianceTemplateKey,
  type TaxComplianceTemplatesResponse,
  type TaxPracticeSettings as Settings,
  type TaxPracticeSettingsInput,
} from '@/services/tax-practice-work';

const TEMPLATE_KEY_LABELS: Record<TaxComplianceTemplateKey, string> = {
  payroll_entity_link: 'Use consent — Payroll & tax account link',
  advisory_cross_service: 'Use consent — Advisory & cross-service',
  third_party_disclosure: 'Disclosure consent — Third-party recipient',
  portal_third_party_access: 'Disclosure consent — Third-party portal access',
  public_intake_notice: 'Public personal tax intake notice',
  auxiliary_contractor_notice: 'Auxiliary contractor notice (26 CFR §301.7216-2(d)(2))',
};

const REGION_POLICY_LABELS: Record<HostingRegionPolicy, string> = {
  us_only: 'US regions only (recommended for live Form 1040 / Guam DRT data)',
  us_preferred_interim_apac: 'US preferred (interim APAC allowed)',
  custom: 'Custom region policy',
};

const INFECTED_POLICY_LABELS: Record<InfectedFilePolicy, string> = {
  delete_immediately: 'Delete infected bytes immediately (retain metadata & audit log only)',
  quarantine_incident_hold: 'Hold in quarantine for incident investigation (never served)',
};

const COMPONENT_LABELS: Record<string, string> = {
  storage: 'Tax documents storage',
  backup: 'Tax document backups',
  scan: 'Malware scanner',
  database: 'Database',
  compute: 'Web / worker compute',
};

function apiErrors(error: unknown, fallback: string): string[] {
  if (error instanceof ApiError && Array.isArray(error.details?.errors) && error.details.errors.length > 0) {
    return error.details.errors.map(String);
  }
  return [transmittalProblem(error, fallback)];
}

interface ComplianceDraft {
  hosting_region_policy: HostingRegionPolicy;
  expected_storage_region: string;
  expected_backup_region: string;
  expected_scan_region: string;
  expected_database_region: string;
  default_consent_expiry_days: string;
  return_retention_years: string;
  archive_retention_years: string;
  consent_retention_years: string;
  audit_log_retention_years: string;
  intake_unconverted_retention_days: string;
  intake_rejected_retention_days: string;
  public_intake_abandon_hours: string;
  backup_object_lock_days: string;
  infected_file_policy: InfectedFilePolicy;
  contractor_notice_version: string;
}

const fromComplianceSettings = (settings: Settings | undefined): ComplianceDraft => ({
  hosting_region_policy: settings?.hosting_region_policy ?? 'us_only',
  expected_storage_region: settings?.expected_storage_region ?? 'us-west-2',
  expected_backup_region: settings?.expected_backup_region ?? 'us-west-2',
  expected_scan_region: settings?.expected_scan_region ?? 'us-west-2',
  expected_database_region: settings?.expected_database_region ?? 'aws-us-west-2',
  default_consent_expiry_days: String(settings?.default_consent_expiry_days ?? 365),
  return_retention_years: String(settings?.return_retention_years ?? 7),
  archive_retention_years: String(settings?.archive_retention_years ?? 7),
  consent_retention_years: String(settings?.consent_retention_years ?? 7),
  audit_log_retention_years: String(settings?.audit_log_retention_years ?? 7),
  intake_unconverted_retention_days: String(settings?.intake_unconverted_retention_days ?? 90),
  intake_rejected_retention_days: String(settings?.intake_rejected_retention_days ?? 30),
  public_intake_abandon_hours: String(settings?.public_intake_abandon_hours ?? 48),
  backup_object_lock_days: String(settings?.backup_object_lock_days ?? 30),
  infected_file_policy: settings?.infected_file_policy ?? 'delete_immediately',
  contractor_notice_version: settings?.contractor_notice_version ?? '',
});

function parseBoundedInt(raw: string, label: string, min: number, max: number): number | string {
  const parsed = Number(raw);
  if (!Number.isInteger(parsed) || parsed < min || parsed > max) {
    return `${label} must be a whole number from ${min} to ${max}.`;
  }
  return parsed;
}

export function CompliancePolicyForm({
  settings,
  onSaved,
}: {
  settings: Settings;
  onSaved: (settings: Settings) => void;
}): ReactElement {
  const source = useCallback(fromComplianceSettings, []);
  const { draft, edit, settle } = useReturnDraft(settings, source);
  const [failures, setFailures] = useState<string[]>([]);
  const [saved, setSaved] = useState(false);
  const [busy, run] = useSingleFlight();

  const runtime = settings.runtime_regions;

  function saveInput(input: TaxPracticeSettingsInput, { settleAll = true }: { settleAll?: boolean } = {}): void {
    void run(async () => {
      setFailures([]);
      setSaved(false);
      try {
        const next = await taxWorkApi.updateSettings(input);
        if (settleAll) settle();
        onSaved(next);
        setSaved(true);
      } catch (error) {
        setFailures(apiErrors(error, 'Compliance settings couldn’t be saved.'));
      }
    });
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    const numericFields = [
      ['default_consent_expiry_days', 'Default consent expiry (days)', 1, 1095],
      ['return_retention_years', 'Return retention (years)', 3, 15],
      ['archive_retention_years', 'Archive retention (years)', 3, 15],
      ['consent_retention_years', 'Consent retention (years)', 3, 15],
      ['audit_log_retention_years', 'Audit log retention (years)', 6, 15],
      ['intake_unconverted_retention_days', 'Unconverted intake retention (days)', 7, 365],
      ['intake_rejected_retention_days', 'Rejected intake retention (days)', 7, 365],
      ['public_intake_abandon_hours', 'Abandoned intake upload cleanup (hours)', 1, 168],
      ['backup_object_lock_days', 'Backup Object Lock retention (days)', 7, 365],
    ] as const;

    const errors: string[] = [];
    const parsedNumbers: Partial<TaxPracticeSettingsInput> = {};
    for (const [key, label, min, max] of numericFields) {
      const value = parseBoundedInt(draft[key], label, min, max);
      if (typeof value === 'string') errors.push(value);
      else parsedNumbers[key] = value;
    }

    const regionFields = [
      ['expected_storage_region', 'Expected storage region'],
      ['expected_backup_region', 'Expected backup region'],
      ['expected_scan_region', 'Expected scanner region'],
      ['expected_database_region', 'Expected database region'],
    ] as const;
    const regions: Partial<TaxPracticeSettingsInput> = {};
    for (const [key, label] of regionFields) {
      const normalized = draft[key].trim().toLowerCase();
      if (!/^[a-z0-9][a-z0-9-]{0,63}$/.test(normalized)) {
        errors.push(`${label} must be a lowercase region identifier (for example us-west-2).`);
      } else {
        regions[key] = normalized;
      }
    }

    if (errors.length > 0) {
      setFailures(errors);
      return;
    }

    const nextNoticeVersion = draft.contractor_notice_version.trim() || null;
    const noticeVersionChanged = nextNoticeVersion !== (settings.contractor_notice_version ?? null);

    saveInput({
      hosting_region_policy: draft.hosting_region_policy,
      ...regions,
      ...parsedNumbers,
      infected_file_policy: draft.infected_file_policy,
      contractor_notice_version: nextNoticeVersion,
      ...(noticeVersionChanged ? { contractor_notice_acknowledged_at: null } : {}),
    });
  }

  function acknowledgeContractorNotice(): void {
    const version = draft.contractor_notice_version.trim() || '2026.12.1';
    edit({ contractor_notice_version: version });
    saveInput(
      {
        contractor_notice_version: version,
        contractor_notice_acknowledged_at: new Date().toISOString(),
      },
      { settleAll: false },
    );
  }

  return (
    <form
      noValidate
      onSubmit={submit}
      aria-labelledby="tax-compliance-settings-title"
      className="space-y-5 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6"
    >
      <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
        <div>
          <h2 id="tax-compliance-settings-title" className="flex items-center gap-2 text-base font-bold text-neutral-950">
            <Globe aria-hidden="true" className="h-4 w-4" />
            Compliance, region &amp; retention
          </h2>
          <p className="mt-1 text-sm text-neutral-600">
            Editable hosting region targets, retention targets (validated against legal minimums), and virus-check policy. Automated purge jobs and consent-signing pickers use these targets in upcoming releases.
          </p>
        </div>
        {runtime && (
          <Badge variant={runtime.status === 'mismatch' ? 'danger' : runtime.status === 'exempt_demo' ? 'info' : 'success'}>
            {runtime.status === 'mismatch'
              ? 'Region mismatch'
              : runtime.status === 'exempt_demo'
                ? 'Demo exempt'
                : 'Regions aligned'}
          </Badge>
        )}
      </div>

      {failures.length > 0 && (
        <Alert tone="error">
          <ul className="list-disc space-y-1 pl-4">
            {failures.map((message) => <li key={message}>{message}</li>)}
          </ul>
        </Alert>
      )}

      {runtime && (
        <div className="space-y-2 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm">
          <p className="font-semibold text-neutral-900">Where your data is hosted</p>
          {runtime.mismatches.length > 0 && (
            <Alert tone={runtime.demo_exempt ? 'info' : 'warning'}>
              {runtime.demo_exempt
                ? `Advisory (demo org exempt): ${runtime.mismatches.join('; ')}`
                : runtime.mismatches.join('; ')}
            </Alert>
          )}
          <div className="grid gap-2 sm:grid-cols-2">
            {Object.entries(runtime.components).map(([key, item]) => (
              <div key={key} className="flex items-center justify-between rounded-lg border border-neutral-200 bg-white px-3 py-2 text-xs">
                <div>
                  <p className="font-semibold text-neutral-900">{COMPONENT_LABELS[key] ?? key}</p>
                  <p className="text-neutral-600">
                    Live: <span className="font-mono">{item.actual ?? 'unset'}</span>
                    {item.expected ? ` · Expected: ${item.expected}` : ''}
                  </p>
                </div>
                <Badge variant={item.classification === 'us' ? 'success' : item.classification === 'non_us' ? 'warning' : 'default'}>
                  {item.classification === 'us' ? 'US' : item.classification === 'non_us' ? 'Non-US' : 'Unset'}
                </Badge>
              </div>
            ))}
          </div>
        </div>
      )}

      <FieldGroup title="Hosting region policy">
        <div className="space-y-1">
          <Select
            label="Hosting region policy"
            value={draft.hosting_region_policy}
            onChange={(event) => edit({ hosting_region_policy: event.target.value as HostingRegionPolicy })}
          >
            {(Object.keys(REGION_POLICY_LABELS) as HostingRegionPolicy[]).map((value) => (
              <option key={value} value={value}>{REGION_POLICY_LABELS[value]}</option>
            ))}
          </Select>
          <p className="text-xs text-neutral-600">Only a platform owner can change this policy away from US-only.</p>
        </div>
        <div className="grid gap-3 sm:grid-cols-2">
          <Input
            label="Expected storage region"
            maxLength={64}
            value={draft.expected_storage_region}
            onChange={(event) => edit({ expected_storage_region: event.target.value })}
          />
          <Input
            label="Expected backup region"
            maxLength={64}
            value={draft.expected_backup_region}
            onChange={(event) => edit({ expected_backup_region: event.target.value })}
          />
          <Input
            label="Expected scanner region"
            maxLength={64}
            value={draft.expected_scan_region}
            onChange={(event) => edit({ expected_scan_region: event.target.value })}
          />
          <Input
            label="Expected database region"
            maxLength={64}
            value={draft.expected_database_region}
            onChange={(event) => edit({ expected_database_region: event.target.value })}
          />
        </div>
      </FieldGroup>

      <FieldGroup title="Retention, disposal &amp; malware handling">
        <div className="grid gap-3 sm:grid-cols-3">
          <Input
            label="Return retention (years)"
            type="number"
            inputMode="numeric"
            min={3}
            max={15}
            helperText="Minimum 3 years (IRC §6107(b))."
            value={draft.return_retention_years}
            onChange={(event) => edit({ return_retention_years: event.target.value })}
          />
          <Input
            label="Legacy archive retention (years)"
            type="number"
            inputMode="numeric"
            min={3}
            max={15}
            helperText="Minimum 3 years."
            value={draft.archive_retention_years}
            onChange={(event) => edit({ archive_retention_years: event.target.value })}
          />
          <Input
            label="Consent retention (years)"
            type="number"
            inputMode="numeric"
            min={3}
            max={15}
            helperText="Years kept after consent expiry."
            value={draft.consent_retention_years}
            onChange={(event) => edit({ consent_retention_years: event.target.value })}
          />
          <Input
            label="Audit history retention (years)"
            type="number"
            inputMode="numeric"
            min={6}
            max={15}
            helperText="Minimum 6 years (security policy floor)."
            value={draft.audit_log_retention_years}
            onChange={(event) => edit({ audit_log_retention_years: event.target.value })}
          />
          <Input
            label="Default consent expiry (days)"
            type="number"
            inputMode="numeric"
            min={1}
            max={1095}
            helperText="Default 365 days (1–1095)."
            value={draft.default_consent_expiry_days}
            onChange={(event) => edit({ default_consent_expiry_days: event.target.value })}
          />
          <Input
            label="Backup tamper protection (days)"
            type="number"
            inputMode="numeric"
            min={7}
            max={365}
            helperText="Target protection window (7–365 days)."
            value={draft.backup_object_lock_days}
            onChange={(event) => edit({ backup_object_lock_days: event.target.value })}
          />
          <Input
            label="Unconverted intake purge (days)"
            type="number"
            inputMode="numeric"
            min={7}
            max={365}
            value={draft.intake_unconverted_retention_days}
            onChange={(event) => edit({ intake_unconverted_retention_days: event.target.value })}
          />
          <Input
            label="Rejected intake purge (days)"
            type="number"
            inputMode="numeric"
            min={7}
            max={365}
            value={draft.intake_rejected_retention_days}
            onChange={(event) => edit({ intake_rejected_retention_days: event.target.value })}
          />
          <Input
            label="Abandoned intake upload cleanup (hours)"
            type="number"
            inputMode="numeric"
            min={1}
            max={168}
            value={draft.public_intake_abandon_hours}
            onChange={(event) => edit({ public_intake_abandon_hours: event.target.value })}
          />
        </div>
        <Select
          label="Infected file handling"
          value={draft.infected_file_policy}
          onChange={(event) => edit({ infected_file_policy: event.target.value as InfectedFilePolicy })}
        >
          {(Object.keys(INFECTED_POLICY_LABELS) as InfectedFilePolicy[]).map((value) => (
            <option key={value} value={value}>{INFECTED_POLICY_LABELS[value]}</option>
          ))}
        </Select>
      </FieldGroup>

      <FieldGroup title="Auxiliary contractor notice acknowledgement">
        <div className="flex flex-col gap-3 sm:flex-row sm:items-end">
          <div className="flex-1">
            <Input
              label="Contractor notice version"
              maxLength={50}
              placeholder="2026.12.1"
              value={draft.contractor_notice_version}
              onChange={(event) => edit({ contractor_notice_version: event.target.value })}
              helperText={
                settings.contractor_notice_acknowledged_at
                  ? `Acknowledged ${guamDateTime(settings.contractor_notice_acknowledged_at)} (ChST).`
                  : 'Not yet acknowledged for this organization.'
              }
            />
          </div>
          <Button type="button" variant="outline" disabled={busy} onClick={acknowledgeContractorNotice}>
            <CheckCircle2 aria-hidden="true" className="mr-2 h-4 w-4" />
            Record acknowledgement
          </Button>
        </div>
      </FieldGroup>

      <div className="flex flex-col-reverse gap-3 sm:flex-row sm:items-center sm:justify-end">
        <p role="status" className="min-h-5 text-sm text-success-700">{saved ? 'Compliance settings saved.' : ''}</p>
        <Button type="submit" loading={busy}>Save compliance settings</Button>
      </div>
    </form>
  );
}

interface TemplateEditorState {
  mode: 'create' | 'edit';
  draftId: number | null;
  templateKey: TaxComplianceTemplateKey;
  consentKind: 'use' | 'disclosure' | null;
  version: string;
  title: string;
  bodyText: string;
  defaultExpiryDays: string;
  changeNote: string;
}

function suggestNextVersion(baseVersion: string, existingVersions: string[]): string {
  const existing = new Set(existingVersions);
  const match = /^(.*?)(\d+)$/.exec(baseVersion.trim());
  if (match) {
    let n = BigInt(match[2]) + 1n;
    while (existing.has(`${match[1]}${n.toString()}`)) n += 1n;
    return `${match[1]}${n.toString()}`;
  }
  let suffix = 2;
  while (existing.has(`${baseVersion}-v${suffix}`)) suffix += 1;
  return `${baseVersion}-v${suffix}`;
}

export function ComplianceTemplatesPanel({ onUnavailable }: { onUnavailable: () => void }): ReactElement {
  const [data, setData] = useState<TaxComplianceTemplatesResponse>();
  const [selectedKey, setSelectedKey] = useState<TaxComplianceTemplateKey>('payroll_entity_link');
  const [failure, setFailure] = useState<string>();
  const [actionErrors, setActionErrors] = useState<string[]>([]);
  const [notice, setNotice] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [editor, setEditor] = useState<TemplateEditorState | null>(null);
  const [editorErrors, setEditorErrors] = useState<string[]>([]);
  const [publishDialog, setPublishDialog] = useState<{ template: TaxComplianceTemplate; changeNote: string } | null>(null);
  const [publishErrors, setPublishErrors] = useState<string[]>([]);
  const [busy, run] = useSingleFlight();

  const reload = useCallback(() => setAttempt((value) => value + 1), []);

  useEffect(() => {
    const controller = new AbortController();
    setFailure(undefined);
    taxWorkApi.listComplianceTemplates(undefined, controller.signal)
      .then((response) => {
        if (!controller.signal.aborted) setData(response);
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (featureUnavailable(error)) return onUnavailable();
        setFailure(transmittalProblem(error, 'Compliance templates couldn’t be loaded.'));
      });
    return () => controller.abort();
  }, [attempt, onUnavailable]);

  const effective = data?.effective_templates.find((item) => item.template_key === selectedKey);
  const keyHistory = data?.templates.filter((item) => item.template_key === selectedKey) ?? [];

  function openNewDraft(template: TaxComplianceTemplate): void {
    const existingVersions = keyHistory.map((item) => item.version);
    setEditorErrors([]);
    setEditor({
      mode: 'create',
      draftId: null,
      templateKey: template.template_key,
      consentKind: template.consent_kind,
      version: suggestNextVersion(template.version, existingVersions),
      title: template.title,
      bodyText: template.body_text,
      defaultExpiryDays: template.default_expiry_days ? String(template.default_expiry_days) : '',
      changeNote: '',
    });
  }

  function openEditDraft(draft: TaxComplianceTemplate): void {
    setEditorErrors([]);
    setEditor({
      mode: 'edit',
      draftId: draft.id,
      templateKey: draft.template_key,
      consentKind: draft.consent_kind,
      version: draft.version,
      title: draft.title,
      bodyText: draft.body_text,
      defaultExpiryDays: draft.default_expiry_days ? String(draft.default_expiry_days) : '',
      changeNote: draft.change_note ?? '',
    });
  }

  function submitEditor(event: FormEvent): void {
    event.preventDefault();
    if (!editor) return;
    const errors: string[] = [];
    if (!editor.version.trim()) errors.push('Version is required.');
    if (!editor.title.trim()) errors.push('Title is required.');
    if (!editor.bodyText.trim()) errors.push('Template body text is required.');
    let expiryDays: number | null = null;
    if (editor.consentKind) {
      const parsed = parseBoundedInt(editor.defaultExpiryDays, 'Default expiry (days)', 1, 1095);
      if (typeof parsed === 'string') errors.push(parsed);
      else expiryDays = parsed;
    }
    if (errors.length > 0) {
      setEditorErrors(errors);
      return;
    }

    void run(async () => {
      setEditorErrors([]);
      setNotice(undefined);
      try {
        if (editor.mode === 'create') {
          await taxWorkApi.createComplianceTemplate({
            template_key: editor.templateKey,
            version: editor.version.trim(),
            title: editor.title.trim(),
            body_text: editor.bodyText,
            default_expiry_days: expiryDays,
            change_note: editor.changeNote.trim() || null,
          });
          setNotice(`Draft ${editor.version.trim()} created.`);
        } else if (editor.draftId !== null) {
          await taxWorkApi.updateComplianceTemplate(editor.draftId, {
            version: editor.version.trim(),
            title: editor.title.trim(),
            body_text: editor.bodyText,
            default_expiry_days: expiryDays,
            change_note: editor.changeNote.trim() || null,
          });
          setNotice(`Draft ${editor.version.trim()} updated.`);
        }
        setEditor(null);
        reload();
      } catch (error) {
        setEditorErrors(apiErrors(error, 'Draft couldn’t be saved.'));
      }
    });
  }

  function submitPublish(event: FormEvent): void {
    event.preventDefault();
    if (!publishDialog || publishDialog.template.id === null) return;
    const note = publishDialog.changeNote.trim();
    if (!note) {
      setPublishErrors(['Enter a change note explaining what changed in this version.']);
      return;
    }
    void run(async () => {
      setPublishErrors([]);
      setNotice(undefined);
      try {
        await taxWorkApi.publishComplianceTemplate(publishDialog.template.id as number, note);
        setNotice(`Version ${publishDialog.template.version} is now active.`);
        setPublishDialog(null);
        reload();
      } catch (error) {
        setPublishErrors(apiErrors(error, 'Template couldn’t be published.'));
      }
    });
  }

  function deleteDraft(draft: TaxComplianceTemplate): void {
    if (draft.id === null) return;
    if (typeof window !== 'undefined' && !window.confirm(`Delete draft v${draft.version}? This can’t be undone.`)) {
      return;
    }
    void run(async () => {
      setActionErrors([]);
      setNotice(undefined);
      try {
        await taxWorkApi.deleteComplianceTemplate(draft.id as number);
        setNotice(`Draft ${draft.version} deleted.`);
        reload();
      } catch (error) {
        setActionErrors(apiErrors(error, 'Draft couldn’t be deleted.'));
      }
    });
  }

  return (
    <section
      aria-labelledby="tax-compliance-templates-title"
      className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6"
    >
      <div>
        <h2 id="tax-compliance-templates-title" className="flex items-center gap-2 text-base font-bold text-neutral-950">
          <FileText aria-hidden="true" className="h-4 w-4" />
          Versioned compliance templates
        </h2>
        <p className="mt-1 text-sm text-neutral-600">
          IRS client consent forms, public intake notice, and contractor notice. Published versions can’t be edited — create a draft to publish a new version.
        </p>
      </div>

      {notice && <Alert tone="success">{notice}</Alert>}
      {actionErrors.length > 0 && (
        <Alert tone="error">
          <ul className="list-disc space-y-1 pl-4">
            {actionErrors.map((message) => <li key={message}>{message}</li>)}
          </ul>
        </Alert>
      )}

      {failure ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{failure}</span>
          <Button type="button" variant="outline" onClick={reload}>Try again</Button>
        </Alert>
      ) : !data ? (
        <WorkspaceLoader label="Loading compliance templates" />
      ) : (
        <div className="space-y-4">
          <div className="grid gap-2 sm:grid-cols-2">
            {data.effective_templates.map((template) => {
              const selected = template.template_key === selectedKey;
              return (
                <button
                  key={template.template_key}
                  type="button"
                  onClick={() => setSelectedKey(template.template_key)}
                  className={`rounded-xl border p-3 text-left transition ${
                    selected
                      ? 'border-primary-600 bg-primary-50/40 ring-1 ring-primary-600'
                      : 'border-neutral-200 bg-white hover:border-neutral-300'
                  }`}
                >
                  <div className="flex items-start justify-between gap-2">
                    <p className="text-sm font-semibold text-neutral-950">{TEMPLATE_KEY_LABELS[template.template_key]}</p>
                    <Badge variant={template.source === 'organization' ? 'success' : 'info'}>
                      {template.source === 'organization' ? 'Published' : 'Built-in'}
                    </Badge>
                  </div>
                  <p className="mt-1 text-xs text-neutral-600">
                    v{template.version}
                    {template.consent_kind ? ` · ${template.consent_kind.toUpperCase()} consent` : ' · Notice'}
                  </p>
                </button>
              );
            })}
          </div>

          {effective && (
            <div className="space-y-4 rounded-xl border border-neutral-200 bg-neutral-50 p-4">
              <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
                <div className="space-y-1">
                  <h3 className="text-sm font-bold text-neutral-950">{effective.title}</h3>
                  <p className="text-xs text-neutral-600">
                    Active version: <span className="font-semibold">v{effective.version}</span> ({effective.source === 'organization' ? 'Organization published' : 'Built-in default'})
                    {effective.default_expiry_days ? ` · Default expiry: ${effective.default_expiry_days} days` : ''}
                  </p>
                  <p className="font-mono text-xs text-neutral-500 break-all">Document fingerprint: {effective.body_sha256}</p>
                </div>
                <Button type="button" variant="outline" disabled={busy} onClick={() => openNewDraft(effective)}>
                  <Plus aria-hidden="true" className="mr-2 h-4 w-4" />
                  New draft version
                </Button>
              </div>

              <pre className="max-h-72 overflow-y-auto whitespace-pre-wrap rounded-lg border border-neutral-200 bg-white p-3 font-sans text-xs leading-5 text-neutral-800">
                {effective.body_text}
              </pre>

              <div className="space-y-2">
                <h4 className="text-xs font-semibold uppercase tracking-wide text-neutral-600">Organization versions &amp; drafts</h4>
                {keyHistory.length === 0 ? (
                  <p className="text-xs text-neutral-600">Using built-in default v{effective.version}. Create a draft version to customize.</p>
                ) : (
                  <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
                    {keyHistory.map((item) => (
                      <li key={item.id} className="flex flex-col gap-2 px-3 py-2.5 sm:flex-row sm:items-center sm:justify-between">
                        <div className="min-w-0 space-y-0.5 text-xs">
                          <div className="flex flex-wrap items-center gap-1.5">
                            <span className="font-semibold text-neutral-950">v{item.version}</span>
                            <Badge variant={item.status === 'active' ? 'success' : item.status === 'draft' ? 'warning' : 'default'}>
                              {item.status}
                            </Badge>
                            <span className="font-mono text-neutral-500">{item.body_sha256.slice(0, 12)}…</span>
                            {item.effective_at && <span className="text-neutral-500">· Effective {guamDateTime(item.effective_at)}</span>}
                          </div>
                          {item.change_note && <p className="text-neutral-600">{item.change_note}</p>}
                        </div>
                        {item.status === 'draft' && (
                          <div className="flex shrink-0 gap-2">
                            <Button type="button" variant="outline" disabled={busy} onClick={() => openEditDraft(item)}>
                              Edit draft
                            </Button>
                            <Button
                              type="button"
                              disabled={busy}
                              onClick={() => {
                                setPublishErrors([]);
                                setPublishDialog({ template: item, changeNote: item.change_note ?? '' });
                              }}
                            >
                              <ShieldCheck aria-hidden="true" className="mr-1.5 h-4 w-4" />
                              Publish
                            </Button>
                            <Button type="button" variant="ghost" disabled={busy} onClick={() => deleteDraft(item)} aria-label={`Delete draft v${item.version}`}>
                              <Trash2 aria-hidden="true" className="h-4 w-4" />
                            </Button>
                          </div>
                        )}
                      </li>
                    ))}
                  </ul>
                )}
              </div>
            </div>
          )}
        </div>
      )}

      <TaxDialog
        open={editor !== null}
        onOpenChange={(open) => { if (!open) setEditor(null); }}
        busy={busy}
        title={editor?.mode === 'create' ? 'Create compliance template draft' : 'Edit compliance template draft'}
        description={editor ? TEMPLATE_KEY_LABELS[editor.templateKey] : undefined}
        footer={(
          <>
            <Button type="button" variant="ghost" onClick={() => setEditor(null)} disabled={busy}>Cancel</Button>
            <Button type="submit" form="tax-compliance-template-form" loading={busy}>
              {editor?.mode === 'create' ? 'Create draft' : 'Save draft'}
            </Button>
          </>
        )}
      >
        {editor && (
          <form id="tax-compliance-template-form" noValidate onSubmit={submitEditor} className="space-y-4">
            {editorErrors.length > 0 && (
              <Alert tone="error">
                <ul className="list-disc space-y-1 pl-4">
                  {editorErrors.map((message) => <li key={message}>{message}</li>)}
                </ul>
              </Alert>
            )}
            <div className="grid gap-3 sm:grid-cols-2">
              <Input
                label="Version"
                maxLength={50}
                value={editor.version}
                onChange={(event) => setEditor({ ...editor, version: event.target.value })}
              />
              {editor.consentKind && (
                <Input
                  label="Default expiry (days)"
                  type="number"
                  inputMode="numeric"
                  min={1}
                  max={1095}
                  value={editor.defaultExpiryDays}
                  onChange={(event) => setEditor({ ...editor, defaultExpiryDays: event.target.value })}
                />
              )}
            </div>
            <Input
              label="Title"
              maxLength={200}
              value={editor.title}
              onChange={(event) => setEditor({ ...editor, title: event.target.value })}
            />
            <div className="space-y-1.5">
              <label htmlFor="tax-compliance-template-body" className={FIELD_LABEL}>Template text</label>
              <Textarea
                id="tax-compliance-template-body"
                rows={12}
                value={editor.bodyText}
                onChange={(event) => setEditor({ ...editor, bodyText: event.target.value })}
              />
            </div>
            <Input
              label="Change note (required when publishing)"
              maxLength={500}
              value={editor.changeNote}
              onChange={(event) => setEditor({ ...editor, changeNote: event.target.value })}
            />
          </form>
        )}
      </TaxDialog>

      <TaxDialog
        open={publishDialog !== null}
        onOpenChange={(open) => { if (!open) setPublishDialog(null); }}
        busy={busy}
        title={publishDialog ? `Publish version ${publishDialog.template.version}?` : 'Publish version'}
        description="Publishing validates mandatory Rev. Proc. 2013-14 wording, locks this version as immutable, and supersedes any prior active version."
        footer={(
          <>
            <Button type="button" variant="ghost" onClick={() => setPublishDialog(null)} disabled={busy}>Cancel</Button>
            <Button type="submit" form="tax-compliance-publish-form" loading={busy}>Publish version</Button>
          </>
        )}
      >
        {publishDialog && (
          <form id="tax-compliance-publish-form" noValidate onSubmit={submitPublish} className="space-y-4">
            {publishErrors.length > 0 && (
              <Alert tone="error">
                <ul className="list-disc space-y-1 pl-4">
                  {publishErrors.map((message) => <li key={message}>{message}</li>)}
                </ul>
              </Alert>
            )}
            <Input
              label="Change note"
              maxLength={500}
              value={publishDialog.changeNote}
              onChange={(event) => setPublishDialog({ ...publishDialog, changeNote: event.target.value })}
              helperText="Recorded in the immutable template version and Tax audit log."
            />
          </form>
        )}
      </TaxDialog>
    </section>
  );
}
