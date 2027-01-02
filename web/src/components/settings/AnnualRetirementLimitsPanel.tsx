import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { ExternalLink, Pencil, Plus } from 'lucide-react';
import { useAuth } from '@/contexts/AuthContext';
import { annualRetirementLimitsApi, ApiError } from '@/services/api';
import type { AnnualRetirementLimit, AnnualRetirementLimitInput } from '@/types';
import { guamTaxPeriod } from '@/lib/payrollBusinessDate';
import { Button } from '@/components/ui/button';
import { controlClassName } from '@/components/ui/field-styles';
import { NumericInput } from '@/components/ui/numeric-input';

const amountFields = [
  { key: 'elective_deferral_limit', label: 'Most a worker can put in', help: 'Under age 50. Regular and Roth 401(k) together.' },
  { key: 'catch_up_limit', label: 'Extra from age 50', help: 'On top of the limit, when the plan allows it. The IRS calls this catch-up.' },
  { key: 'enhanced_catch_up_limit', label: 'Extra for ages 60–63', help: 'Used instead of the age 50 amount.' },
  { key: 'roth_catch_up_wage_threshold', label: 'Pay last year that makes the extra Roth only', help: 'A worker paid more than this by the employer last year must put the extra in as Roth.' },
  { key: 'annual_additions_limit', label: 'Most the worker and employer can put in together', help: 'Doesn’t count the extra from age 50. The IRS calls this annual additions.' },
  { key: 'compensation_limit', label: 'Most pay an employer match can count', help: 'Workers can keep putting money in after their pay passes this.' },
] as const;

type AmountKey = typeof amountFields[number]['key'];
type Draft = Record<AmountKey, number | null> & {
  tax_year: number | null;
  source_name: string;
  source_url: string;
  reason: string;
};
type Editor = { id: number | null; draft: Draft };

const currency = (value: number) => new Intl.NumberFormat('en-US', {
  style: 'currency', currency: 'USD', maximumFractionDigits: 0,
}).format(Number(value));

function safeSourceUrl(value: string): string | null {
  try {
    const url = new URL(value);
    return ['https:', 'http:'].includes(url.protocol) ? url.href : null;
  } catch {
    return null;
  }
}

function errorMessage(error: unknown, fallback: string) {
  if (error instanceof ApiError) {
    const details = Object.entries(error.fieldErrors).flatMap(([field, messages]) =>
      messages.map((message) => `${field.replaceAll('_', ' ')}: ${message}`));
    return details.length ? `${error.message}. ${details.join('; ')}` : error.message;
  }
  return error instanceof Error ? error.message : fallback;
}

function YearLimits({ limit, inUse = false, onEdit, editing }: { limit: AnnualRetirementLimit; inUse?: boolean; onEdit?: () => void; editing: boolean }) {
  const sourceUrl = safeSourceUrl(limit.source_url);
  const base = Number(limit.elective_deferral_limit);
  return <div className="mt-4">
    <div className="flex items-center justify-between gap-3">
      <h3 className="text-base font-semibold text-neutral-950">{inUse ? `Most a worker can put in during ${limit.tax_year}` : `Most a worker could put in during ${limit.tax_year}`}</h3>
      {onEdit && <Button variant="ghost" size="sm" disabled={editing} onClick={onEdit} aria-label={`Edit ${limit.tax_year} retirement limits`}>
        <Pencil aria-hidden="true" className="mr-1 h-4 w-4" />Edit
      </Button>}
    </div>
    <dl className="mt-3 grid gap-4 sm:grid-cols-3">
      {[
        { label: 'Under age 50', total: base, catchUp: 0 },
        { label: 'Ages 50–59 and 64+', total: base + Number(limit.catch_up_limit), catchUp: Number(limit.catch_up_limit) },
        { label: 'Ages 60–63', total: base + Number(limit.enhanced_catch_up_limit), catchUp: Number(limit.enhanced_catch_up_limit) },
      ].map((tier) => <div key={tier.label}>
        <dt className="text-sm text-neutral-600">{tier.label}</dt>
        <dd className="text-xl font-semibold tabular-nums text-neutral-950">{currency(tier.total)}</dd>
        {tier.catchUp > 0 && <dd className="text-sm text-neutral-600">{currency(base)} plus {currency(tier.catchUp)} extra for their age</dd>}
      </div>)}
    </dl>
    <p className="mt-3 text-sm text-neutral-600">Goes by the age a worker reaches by December 31. Regular and Roth 401(k) count together.</p>
    <p className="mt-2 break-words text-sm text-neutral-600">Source: {sourceUrl ? <a href={sourceUrl} target="_blank" rel="noopener noreferrer" className="font-medium text-primary-800 underline underline-offset-2">{limit.source_name}<ExternalLink aria-hidden="true" className="ml-1 inline h-3 w-3" /><span className="sr-only"> (opens in a new tab)</span></a> : limit.source_name || 'Source not recorded'}</p>
    <details className="mt-2">
      <summary className="min-h-11 cursor-pointer py-2 text-sm font-medium text-primary-800">Employer and Roth limits</summary>
      <dl className="mt-2 grid gap-4 text-sm sm:grid-cols-3">
        <div><dt className="text-neutral-600">Worker and employer together</dt><dd className="font-semibold">{currency(limit.annual_additions_limit)}</dd><dd className="mt-1 text-neutral-600">Doesn’t count the extra from age 50. Never more than the worker’s own pay.</dd></div>
        <div><dt className="text-neutral-600">Pay an employer match can count</dt><dd className="font-semibold">{currency(limit.compensation_limit)}</dd><dd className="mt-1 text-neutral-600">Workers can keep putting money in after their pay passes this.</dd></div>
        <div><dt className="text-neutral-600">Extra must be Roth above</dt><dd className="font-semibold">{currency(limit.roth_catch_up_wage_threshold)}</dd><dd className="mt-1 text-neutral-600">For workers the employer paid more than this in {limit.tax_year - 1}.</dd></div>
      </dl>
    </details>
  </div>;
}

/** year: the tax year payrolls use today. Its limits come first, or a plain warning that they're missing. */
export function AnnualRetirementLimitsPanel({ year = Number(guamTaxPeriod().tax_year) }: { year?: number }) {
  const { isSuperAdmin } = useAuth();
  const [serverCanManage, setServerCanManage] = useState(false);
  const canManage = isSuperAdmin && serverCanManage;
  const [limits, setLimits] = useState<AnnualRetirementLimit[]>([]);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [saveError, setSaveError, saveErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [success, setSuccess] = useState<string | null>(null);
  const [editor, setEditor] = useState<Editor | null>(null);
  const [saving, setSaving] = useState(false);
  const firstInput = useRef<HTMLInputElement>(null);
  const editorHeading = useRef<HTMLHeadingElement>(null);
  const addButton = useRef<HTMLButtonElement>(null);

  const loadLimits = useCallback(async () => {
    setLoading(true);
    setLoadError(null);
    try {
      const response = await annualRetirementLimitsApi.list();
      setLimits(response.data);
      setServerCanManage(response.can_manage ?? true);
    } catch (error) {
      setLoadError(errorMessage(error, 'Could not load retirement limits. Please try again.'));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => { void loadLimits(); }, [loadLimits]);
  useEffect(() => {
    editorHeading.current?.focus();
  }, [editor?.id]);

  const startEditor = (record?: AnnualRetirementLimit) => {
    setSaveError(null);
    setSuccess(null);
    setEditor({
      id: record?.id ?? null,
      draft: record ? {
        tax_year: Number(record.tax_year),
        elective_deferral_limit: record.elective_deferral_limit == null ? null : Number(record.elective_deferral_limit),
        catch_up_limit: record.catch_up_limit == null ? null : Number(record.catch_up_limit),
        enhanced_catch_up_limit: record.enhanced_catch_up_limit == null ? null : Number(record.enhanced_catch_up_limit),
        roth_catch_up_wage_threshold: record.roth_catch_up_wage_threshold == null ? null : Number(record.roth_catch_up_wage_threshold),
        annual_additions_limit: record.annual_additions_limit == null ? null : Number(record.annual_additions_limit),
        compensation_limit: record.compensation_limit == null ? null : Number(record.compensation_limit),
        source_name: record.source_name, source_url: record.source_url, reason: '',
      } : {
        tax_year: limits.some((limit) => Number(limit.tax_year) === year) ? Math.max(year, ...limits.map((limit) => Number(limit.tax_year))) + 1 : year,
        elective_deferral_limit: null,
        catch_up_limit: null,
        enhanced_catch_up_limit: null,
        roth_catch_up_wage_threshold: null,
        annual_additions_limit: null,
        compensation_limit: null,
        source_name: '', source_url: '', reason: '',
      },
    });
  };

  const updateDraft = <K extends keyof Draft>(field: K, value: Draft[K]) => {
    setEditor((current) => current ? { ...current, draft: { ...current.draft, [field]: value } } : null);
  };

  const closeEditor = () => {
    setEditor(null);
    setSaveError(null);
    addButton.current?.focus();
  };

  const save = async (event: FormEvent) => {
    event.preventDefault();
    if (!editor || !canManage || saving) return;
    const { draft, id } = editor;
    const validYear = draft.tax_year !== null && Number.isInteger(draft.tax_year) && draft.tax_year >= 2020 && draft.tax_year <= 2100;
    if (!validYear || amountFields.some(({ key }) => draft[key] === null || !Number.isFinite(draft[key]) || Number(draft[key]) < 0)) {
      setSaveError('Enter a whole tax year from 2020 to 2100 and all six verified limit amounts.');
      firstInput.current?.focus();
      return;
    }
    if (!draft.source_name.trim() || !safeSourceUrl(draft.source_url.trim()) || !draft.reason.trim()) {
      setSaveError('Enter the source name, a complete http or https source URL, and the reason for this change.');
      return;
    }
    setSaving(true);
    setSaveError(null);
    try {
      const payload = { ...draft, source_name: draft.source_name.trim(), source_url: draft.source_url.trim(), reason: draft.reason.trim() } as AnnualRetirementLimitInput;
      const response = id === null
        ? await annualRetirementLimitsApi.create(payload)
        : await annualRetirementLimitsApi.update(id, payload);
      setLimits((current) => [...current.filter((limit) => limit.id !== response.data.id), response.data]);
      setEditor(null);
      setSuccess(`${response.data.tax_year} retirement limits saved. The source and reason were recorded.`);
      addButton.current?.focus();
    } catch (error) {
      setSaveError(errorMessage(error, 'Could not save retirement limits. Your entries are still here; please try again.'));
    } finally {
      setSaving(false);
    }
  };

  const inUse = limits.find((limit) => Number(limit.tax_year) === year);
  const others = limits.filter((limit) => limit !== inUse).sort((a, b) => b.tax_year - a.tax_year);

  return (
    <section aria-labelledby="annual-retirement-limits-title" className="rounded-xl border border-neutral-200 bg-white p-4 shadow-sm sm:p-6">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div>
          <h2 id="annual-retirement-limits-title" className="text-xl font-semibold text-neutral-950">401(k) limits for {year}</h2>
          <p className="mt-1 text-sm text-neutral-600">The most a worker can put into a 401(k) in the year, set by the IRS and the same for every client. A client’s own plan can allow less.</p>
        </div>
        {canManage && <Button ref={addButton} variant="outline" onClick={() => startEditor()} disabled={loading || !!loadError || !!editor} className="self-start">
          <Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add a year’s limits
        </Button>}
      </div>
      {success && <ActionFeedback tone="success" message={success} />}
      {loading && <p role="status" className="mt-4 text-sm text-neutral-600">Loading retirement limits…</p>}
      {loadError && <div role="alert" className="mt-4 rounded-lg bg-danger-50 p-3 text-sm text-danger-800">
        <p>{loadError}</p><Button variant="outline" className="mt-3" onClick={() => void loadLimits()}>Retry retirement limits</Button>
      </div>}
      {!loading && !loadError && !inUse && <div role="alert" className="mt-4 rounded-lg border border-danger-300 bg-danger-50 p-4 text-sm text-danger-900">
        <p className="font-semibold">The {year} limits haven’t been added.</p>
        <p className="mt-1">A payroll paid in {year} with 401(k) can’t be worked out until they are. {canManage ? 'Add them from the IRS notice.' : 'Ask Shimizu Technology to add them.'}</p>
      </div>}
      {inUse && <YearLimits limit={inUse} inUse onEdit={canManage ? () => startEditor(inUse) : undefined} editing={!!editor} />}
      {others.map((limit) => <details key={limit.id} className="mt-4 border-t border-neutral-200 pt-3">
        <summary className="min-h-11 cursor-pointer py-2 text-sm font-semibold text-primary-800">{limit.tax_year} limits</summary>
        <YearLimits limit={limit} onEdit={canManage ? () => startEditor(limit) : undefined} editing={!!editor} />
      </details>)}
      {!canManage && <p className="mt-4 text-xs text-neutral-600">Shimizu Technology updates these for every firm when the IRS announces them.</p>}
      {editor && canManage && <form onSubmit={(event) => void save(event)} className="mt-6 border-t border-neutral-200 pt-5" aria-labelledby="retirement-limit-editor-title">
        <h3 ref={editorHeading} tabIndex={-1} id="retirement-limit-editor-title" className="text-lg font-semibold text-neutral-950">{editor.id === null ? 'Add a year’s 401(k) limits' : `Edit ${editor.draft.tax_year} retirement limits`}</h3>
        <p className="mt-1 text-sm text-neutral-600">Copy these from the IRS notice for the year. They apply to every client.</p>
        {saveError && <ActionFeedback retryKey={saveErrorFeedbackAttempt} tone="error" message={saveError} />}
        <fieldset disabled={saving} className="mt-4 grid min-w-0 gap-4 sm:grid-cols-2 lg:grid-cols-3">
          <div>
            <label htmlFor="retirement-limit-year" className="text-sm font-medium text-neutral-800">Tax year</label>
            <NumericInput ref={firstInput} id="retirement-limit-year" value={editor.draft.tax_year} onValueChange={(value) => updateDraft('tax_year', value)} emptyValue={null} notifyEmptyOnChange required inputMode="numeric" disabled={editor.id !== null} className="mt-1" />
          </div>
          {amountFields.map(({ key, label, help }) => <div key={key}>
            <label htmlFor={`retirement-limit-${key}`} className="text-sm font-medium text-neutral-800">{label}</label>
            <NumericInput id={`retirement-limit-${key}`} value={editor.draft[key]} onValueChange={(value) => updateDraft(key, value)} emptyValue={null} notifyEmptyOnChange min={0} required aria-describedby={`retirement-limit-${key}-help`} className="mt-1" />
            <p id={`retirement-limit-${key}-help`} className="mt-1 text-xs text-neutral-600">{help}</p>
          </div>)}
          <div className="sm:col-span-2 lg:col-span-3 grid gap-4 sm:grid-cols-2">
            <label className="text-sm font-medium text-neutral-800">Source name<input value={editor.draft.source_name} onChange={(event) => updateDraft('source_name', event.target.value)} required className={controlClassName('mt-1 font-normal')} placeholder="IRS announcement or notice" /></label>
            <label className="text-sm font-medium text-neutral-800">Source URL<input type="url" value={editor.draft.source_url} onChange={(event) => updateDraft('source_url', event.target.value)} required className={controlClassName('mt-1 font-normal')} placeholder="https://www.irs.gov/…" /></label>
            <label className="text-sm font-medium text-neutral-800 sm:col-span-2">Reason for change<textarea value={editor.draft.reason} onChange={(event) => updateDraft('reason', event.target.value)} required rows={2} className="mt-1 block w-full rounded-xl border border-neutral-300 px-3.5 py-2.5 font-normal focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300" placeholder="Verified annual limits against the linked IRS publication" /></label>
          </div>
        </fieldset>
        <div className="mt-5 flex flex-col-reverse gap-3 sm:flex-row sm:justify-end">
          <Button type="button" variant="outline" disabled={saving} onClick={closeEditor}>Cancel</Button>
          <Button type="submit" loading={saving} loadingLabel="Saving retirement limits…">Save retirement limits</Button>
        </div>
      </form>}
    </section>
  );
}
