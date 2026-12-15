import { useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import type {
  CertifiedPayrollOptions,
  CertifiedPayrollProjectInput,
  CertifiedPayrollProjectRecord,
  ContractorRole,
  ExcessCashFringeOtTreatment,
  SubmissionChannel,
  WeightedOtFloorMode,
} from '@/services/certified-payroll';
import { contractorRoleLabels, excessCashLabels, submissionChannelLabels, weightedOtFloorLabels } from './labels';

interface FormState {
  code: string;
  name: string;
  contractorRole: ContractorRole;
  siteId: string;
  contractNumber: string;
  subcontractNumber: string;
  primeContractorName: string;
  contractingAgencyName: string;
  projectLocation: string;
  startsOn: string;
  primeCompletedOn: string;
  subcontractCompletedOn: string;
  cwhssaApplicable: boolean;
  weightedOtFloorMode: WeightedOtFloorMode;
  excessCashTreatment: ExcessCashFringeOtTreatment;
  ccpwrOffsetsFringe: boolean;
  submissionChannel: SubmissionChannel;
  requiresNoWorkReports: boolean;
  nextSequence: string;
}

function initialState(project: CertifiedPayrollProjectRecord | null, options: CertifiedPayrollOptions): FormState {
  return {
    code: project?.code ?? '',
    name: project?.name ?? '',
    contractorRole: project?.contractor_role ?? 'prime',
    siteId: project?.timekeeping_site_id ? String(project.timekeeping_site_id) : '',
    contractNumber: project?.contract_number ?? '',
    subcontractNumber: project?.subcontract_number ?? '',
    primeContractorName: project?.prime_contractor_name ?? '',
    contractingAgencyName: project?.contracting_agency_name ?? '',
    projectLocation: project?.project_location ?? '',
    startsOn: project?.starts_on ?? '',
    primeCompletedOn: project?.prime_contract_completed_on ?? '',
    subcontractCompletedOn: project?.subcontract_completed_on ?? '',
    cwhssaApplicable: project?.cwhssa_applicable ?? true,
    weightedOtFloorMode: project?.weighted_ot_floor_mode ?? options.defaults.weighted_ot_floor_mode,
    excessCashTreatment: project?.excess_cash_fringe_ot_treatment ?? options.defaults.excess_cash_fringe_ot_treatment,
    ccpwrOffsetsFringe: project?.ccpwr_offsets_fringe ?? options.defaults.ccpwr_offsets_fringe,
    submissionChannel: project?.submission_channel ?? 'wh347_pdf',
    requiresNoWorkReports: project?.requires_no_work_reports ?? false,
    nextSequence: String(project?.next_payroll_sequence_number ?? 1),
  };
}

function toPayload(form: FormState): CertifiedPayrollProjectInput {
  const sub = form.contractorRole === 'subcontractor';
  return {
    code: form.code.trim(),
    name: form.name.trim(),
    contractor_role: form.contractorRole,
    timekeeping_site_id: form.siteId ? Number(form.siteId) : null,
    contract_number: form.contractNumber.trim() || null,
    subcontract_number: sub ? form.subcontractNumber.trim() || null : null,
    prime_contractor_name: form.primeContractorName.trim() || null,
    contracting_agency_name: form.contractingAgencyName.trim() || null,
    project_location: form.projectLocation.trim() || null,
    starts_on: form.startsOn || null,
    prime_contract_completed_on: form.primeCompletedOn || null,
    subcontract_completed_on: sub ? form.subcontractCompletedOn || null : null,
    cwhssa_applicable: form.cwhssaApplicable,
    weighted_ot_floor_mode: form.weightedOtFloorMode,
    excess_cash_fringe_ot_treatment: form.excessCashTreatment,
    ccpwr_offsets_fringe: form.ccpwrOffsetsFringe,
    submission_channel: form.submissionChannel,
    requires_no_work_reports: form.requiresNoWorkReports,
    next_payroll_sequence_number: Number(form.nextSequence),
  };
}

function Checkbox({ label, help, checked, onChange }: { label: string; help?: string; checked: boolean; onChange: (value: boolean) => void }) {
  return (
    <label className="flex min-h-11 items-start gap-3 text-sm text-neutral-900">
      <input type="checkbox" className="mt-1 h-4 w-4" checked={checked} onChange={(event) => onChange(event.target.checked)} />
      <span>
        <span className="font-medium">{label}</span>
        {help && <span className="block text-neutral-600">{help}</span>}
      </span>
    </label>
  );
}

/** Create or edit one project. The two overtime settings start on the conservative choices. */
export function ProjectForm({ project, options, hasH2bLayer, submitLabel, onSubmit, onCancel }: {
  project: CertifiedPayrollProjectRecord | null;
  options: CertifiedPayrollOptions;
  hasH2bLayer: boolean;
  submitLabel: string;
  onSubmit: (payload: CertifiedPayrollProjectInput) => Promise<void>;
  onCancel?: () => void;
}) {
  const [form, setForm] = useState<FormState>(() => initialState(project, options));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const set = <K extends keyof FormState>(key: K, value: FormState[K]) => setForm((current) => ({ ...current, [key]: value }));
  const sub = form.contractorRole === 'subcontractor';

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    // An empty or invalid number must never turn into 1 and reset a project that is already under way.
    const sequence = Number(form.nextSequence);
    if (form.nextSequence.trim() === '' || !Number.isInteger(sequence) || sequence < 1) {
      setError('Enter the next payroll number as a whole number, 1 or higher.');
      return;
    }
    setSaving(true);
    setError('');
    try {
      await onSubmit(toPayload(form));
    } catch (problem) {
      setError(problem instanceof Error && problem.message ? problem.message : 'The project could not be saved.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <form onSubmit={(event) => void submit(event)} className="space-y-5" aria-label={project ? 'Edit project' : 'Add project'}>
      {error && <Alert tone="error">{error}</Alert>}

      <fieldset className="space-y-3">
        <legend className="text-sm font-semibold text-neutral-950">Contract</legend>
        <div className="grid gap-3 sm:grid-cols-2">
          <Input label="Project code" required maxLength={40} value={form.code} onChange={(event) => set('code', event.target.value)}
            helperText="Your short reference, for example the contract or job number." />
          <Input label="Project name" required maxLength={160} value={form.name} onChange={(event) => set('name', event.target.value)} />
          <Select label="Your role on this contract" value={form.contractorRole}
            onChange={(event) => set('contractorRole', event.target.value as ContractorRole)}>
            {(Object.keys(contractorRoleLabels) as ContractorRole[]).map((role) => <option key={role} value={role}>{contractorRoleLabels[role]}</option>)}
          </Select>
          <Input label="Contract number" maxLength={80} value={form.contractNumber} onChange={(event) => set('contractNumber', event.target.value)} />
          {sub && (
            <Input label="Subcontract number" maxLength={80} value={form.subcontractNumber} onChange={(event) => set('subcontractNumber', event.target.value)} />
          )}
          <Input label="Prime contractor" maxLength={160} value={form.primeContractorName} onChange={(event) => set('primeContractorName', event.target.value)} />
          <Input label="Contracting agency" maxLength={160} value={form.contractingAgencyName} onChange={(event) => set('contractingAgencyName', event.target.value)} />
          <Input label="Project location" maxLength={240} value={form.projectLocation} onChange={(event) => set('projectLocation', event.target.value)} />
          <Select label="Clock-in job site (optional)" value={form.siteId} onChange={(event) => set('siteId', event.target.value)}>
            <option value="">None</option>
            {/* A site archived since it was linked stays visible, so the stored link isn't hidden. */}
            {project?.timekeeping_site_id && !options.sites.some((site) => site.id === project.timekeeping_site_id) && (
              <option value={project.timekeeping_site_id}>{project.timekeeping_site_name ?? 'Linked site'} (no longer active)</option>
            )}
            {options.sites.map((site) => <option key={site.id} value={site.id}>{site.name}</option>)}
          </Select>
          <Input label="Start date" type="date" value={form.startsOn} onChange={(event) => set('startsOn', event.target.value)} />
          <Input label="Prime contract completed" type="date" value={form.primeCompletedOn} onChange={(event) => set('primeCompletedOn', event.target.value)}
            helperText="Leave blank until the prime contract is complete. Records are kept until then." />
          {sub && (
            <Input label="Subcontract completed" type="date" value={form.subcontractCompletedOn} onChange={(event) => set('subcontractCompletedOn', event.target.value)} />
          )}
        </div>
      </fieldset>

      <fieldset className="space-y-3">
        <legend className="text-sm font-semibold text-neutral-950">Overtime and reporting</legend>
        <p className="text-sm text-neutral-600">
          These start on the cautious choices. Change them only with your own advice; each change is recorded in the audit history.
        </p>
        <div className="grid gap-3 sm:grid-cols-2">
          <Select label="Overtime rate floor" value={form.weightedOtFloorMode}
            onChange={(event) => set('weightedOtFloorMode', event.target.value as WeightedOtFloorMode)}>
            {(Object.keys(weightedOtFloorLabels) as WeightedOtFloorMode[]).map((mode) => <option key={mode} value={mode}>{weightedOtFloorLabels[mode]}</option>)}
          </Select>
          <Select label="Cash paid in lieu of fringes, for overtime" value={form.excessCashTreatment}
            onChange={(event) => set('excessCashTreatment', event.target.value as ExcessCashFringeOtTreatment)}>
            {(Object.keys(excessCashLabels) as ExcessCashFringeOtTreatment[]).map((mode) => <option key={mode} value={mode}>{excessCashLabels[mode]}</option>)}
          </Select>
          <Select label="How reports are submitted" value={form.submissionChannel}
            onChange={(event) => set('submissionChannel', event.target.value as SubmissionChannel)}>
            {(Object.keys(submissionChannelLabels) as SubmissionChannel[]).map((channel) => <option key={channel} value={channel}>{submissionChannelLabels[channel]}</option>)}
          </Select>
          <Input label="Next payroll number" type="number" min={1} step={1} required value={form.nextSequence}
            onChange={(event) => set('nextSequence', event.target.value)}
            helperText="The number on the next weekly report. Set it when you take over a project that is already under way." />
        </div>
        <Checkbox label="Overtime follows CWHSSA" help="Contract work hours and safety standards (federal projects over $100,000)."
          checked={form.cwhssaApplicable} onChange={(value) => set('cwhssaApplicable', value)} />
        <Checkbox label="Send a “No Work Performed” report for idle weeks" checked={form.requiresNoWorkReports}
          onChange={(value) => set('requiresNoWorkReports', value)} />
        {hasH2bLayer && (
          <Checkbox label="Count H-2B prevailing wage cash toward fringes"
            help="Off unless Guam counsel confirms it. Cash paid only because of the H-2B wage does not cover a wage-determination fringe."
            checked={form.ccpwrOffsetsFringe} onChange={(value) => set('ccpwrOffsetsFringe', value)} />
        )}
      </fieldset>

      <div className="flex flex-wrap gap-2">
        <Button type="submit" className="min-h-11" disabled={saving}>{saving ? 'Saving…' : submitLabel}</Button>
        {onCancel && <Button type="button" variant="outline" className="min-h-11" onClick={onCancel} disabled={saving}>Cancel</Button>}
      </div>
    </form>
  );
}
