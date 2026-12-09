import { formatGuamDateTime } from '@/lib/utils';
import { useState } from 'react';
import { Textarea } from '@/components/ui/textarea';
import { Button } from '@/components/ui/button';
import { TaxWithholdingEditor } from './TaxWithholdingEditor';
import { taxConfigsApi, type TaxConfig, type TaxConfigBracket } from '@/services/api';

const fields = [
  ['ss_wage_base', 'Social Security wage base', 'money'],
  ['ss_rate', 'Social Security rate', 'percent'],
  ['medicare_rate', 'Medicare rate', 'percent'],
  ['additional_medicare_rate', 'Additional Medicare rate', 'percent'],
  ['additional_medicare_threshold', 'Additional Medicare threshold', 'money'],
  ['supplemental_flat_rate', 'Supplemental flat rate (bonus runs)', 'percent'],
  ['supplemental_mandatory_rate', 'Mandatory supplemental rate', 'percent'],
  ['supplemental_mandatory_threshold', 'Mandatory supplemental threshold', 'money'],
] as const;

export function TaxYearVerification({ config, previous, onSaved, onReload }: {
  config: TaxConfig; previous: TaxConfig | null; onSaved: () => Promise<void>; onReload?: () => Promise<void>;
}) {
  const [sourceNote, setSourceNote] = useState('');
  const [error, setError] = useState('');
  const [saving, setSaving] = useState(false);
  const [editingTables, setEditingTables] = useState(false);
  const [needsReviewRefresh, setNeedsReviewRefresh] = useState(false);
  // Supplemental values arrive as decimal strings.
  const format = (value: number | string, kind: string) => kind === 'percent'
    ? Number(value).toLocaleString('en-US', { style: 'percent', minimumFractionDigits: 2, maximumFractionDigits: 3 })
    : Number(value).toLocaleString('en-US', { style: 'currency', currency: 'USD' });
  const act = async (action: () => Promise<unknown>) => {
    setSaving(true); setError('');
    try { await action(); setSourceNote(''); setEditingTables(false); await onSaved(); }
    catch (cause) {
      const message = cause instanceof Error ? cause.message : 'Could not save. Try again.';
      setError(message);
      if (message.includes('changed after')) setNeedsReviewRefresh(true);
    }
    finally { setSaving(false); }
  };
  const reloadReview = async () => {
    setSaving(true);
    try { await (onReload ?? onSaved)(); setNeedsReviewRefresh(false); setError(''); setEditingTables(false); }
    catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not reload. Try again.'); }
    finally { setSaving(false); }
  };
  const holdMessage = config.verification_hold_message;
  const worksheet = config.tax_year >= 2027;
  const source = config.withholding_source;
  const needsVerification = config.verification_status !== 'verified';
  const canEditTables = !worksheet || (needsVerification && !source);
  return <section aria-label="Tax year verification" className="mb-6 space-y-4 rounded-lg border border-neutral-200 p-4">
    <h3 className="text-lg font-semibold">{config.tax_year} · {holdMessage ? 'Withholding unavailable' : needsVerification ? 'Draft — payroll blocked' : 'Verified'}</h3>
    {holdMessage ? <p role="status" className="text-warning-800">{holdMessage}</p> :
      needsVerification && <p role="status" className="text-warning-800">
        {config.tax_year} tax tables have not been verified. An administrator must verify them before {config.tax_year} payroll can be calculated.
        {' '}Copied values and the active/default flag do not establish verification. Review against sources for this year.
      </p>}
    <p className="break-words text-sm text-neutral-700">{config.source_references || 'No source references recorded.'}</p>
    {source && <dl className="break-words text-sm">
      <dt className="font-medium">Worksheet 1A source</dt>
      <dd><a className="underline" href={source.url}>{source.revision}</a> · Pages {source.pages.join(', ')}</dd>
      <dt className="font-medium">Source PDF SHA-256</dt><dd className="font-mono">{source.sha256}</dd>
      <dt className="font-medium">Manifest SHA-256</dt><dd className="font-mono">{source.manifest_sha256}</dd>
      <dt className="font-medium">Rule dataset SHA-256</dt><dd className="font-mono">{source.dataset_sha256}</dd>
      <dt className="font-medium">Review digest</dt><dd className="font-mono">{config.review_digest}</dd>
    </dl>}
    {worksheet && !config.final_worksheet_1a && <p className="text-sm">Import a reviewed final IRS manifest before verifying these schedules.</p>}
    {worksheet && source && <p className="text-sm">To change imported rules, re-import a reviewed manifest.</p>}
    {!holdMessage && config.verified_at && <p className="text-sm">Verified by {config.verified_by} on {formatGuamDateTime(config.verified_at)}.{!worksheet && ' Editing values requires verification again.'}</p>}
    <div className="overflow-x-auto">
      <table className="w-full text-left text-sm">
        <caption className="mb-2 text-left font-medium">Compare with the prior year</caption>
        <thead><tr><th className="p-2">Value</th><th className="p-2">{previous?.tax_year ?? 'Prior year'}</th><th className="p-2">{config.tax_year}</th></tr></thead>
        <tbody>{fields.map(([key, label, kind]) => <tr key={key} className="border-t border-neutral-200">
          <th className="p-2 font-normal">{label}</th><td className="p-2 tabular-nums">{previous ? format(previous[key], kind) : 'Absent'}</td><td className="p-2 tabular-nums">{format(config[key], kind)}</td>
        </tr>)}</tbody>
      </table>
    </div>
    {['single', 'married', 'head_of_household'].map(status => {
      const oldFiling = previous?.filing_statuses.find(filing => filing.filing_status === status);
      const filing = config.filing_statuses.find(filing => filing.filing_status === status);
      const bracketText = (bracket: TaxConfigBracket | undefined) => {
        if (!bracket) return 'Absent / held';
        const range = `${format(bracket.min_income, 'money')}–${bracket.max_income === null ? 'No limit' : format(bracket.max_income, 'money')}`;
        if (bracket.base_tax == null || bracket.excess_threshold == null) return `${range} at ${format(bracket.rate, 'percent')}`;
        return `${range} · ${format(bracket.base_tax, 'money')} plus ${format(bracket.rate, 'percent')} over ${format(bracket.excess_threshold, 'money')}`;
      };
      const scheduleRows = (key: 'brackets' | 'step2_brackets', label: string) => {
        const count = Math.max(oldFiling?.[key]?.length ?? 0, filing?.[key]?.length ?? 0);
        return <>
          <tr><th colSpan={3} className="p-2 text-left">{label}{count === 0 && ' · absent'}</th></tr>
          {Array.from({ length: count }, (_, index) => <tr key={index}>
            <th className="p-2 font-normal">Bracket {index + 1}</th>
            <td className="p-2">{bracketText(oldFiling?.[key]?.[index])}</td>
            <td className="p-2">{bracketText(filing?.[key]?.[index])}</td>
          </tr>)}
        </>;
      };
      return <details key={status} className="rounded border border-neutral-200 p-3">
        <summary className="cursor-pointer font-medium">{status.replaceAll('_', ' ')} withholding comparison{!filing && ' — absent / held'}</summary>
        <div className="mt-3 overflow-x-auto"><table className="w-full text-left text-sm">
          <thead><tr><th className="p-2">Value</th><th className="p-2">{previous?.tax_year ?? 'Prior year'}</th><th className="p-2">{config.tax_year}</th></tr></thead>
          <tbody><tr><th className="p-2 font-normal">Deduction / adjustment</th><td className="p-2">{oldFiling ? format(oldFiling.standard_deduction, 'money') : 'Absent'}</td><td className="p-2">{filing ? format(filing.standard_deduction, 'money') : 'Absent / held'}</td></tr>
            {scheduleRows('brackets', 'Standard schedule')}
            {worksheet && scheduleRows('step2_brackets', 'Step 2(c) checkbox schedule')}
          </tbody>
        </table></div>
      </details>;
    })}
    <p className="text-sm text-neutral-700">Retirement limits are reviewed separately.</p>
    {canEditTables && <Button variant="outline" disabled={saving} onClick={() => setEditingTables(true)}>Enter withholding tables</Button>}
    {editingTables && canEditTables && <TaxWithholdingEditor config={config} saving={saving}
      onSave={tables => void act(() => taxConfigsApi.replaceWithholding(config.id, tables))}
      onCancel={() => setEditingTables(false)} />}
    {!holdMessage && needsVerification && <form className="space-y-2" onSubmit={event => { event.preventDefault(); void act(() => taxConfigsApi.verify(config.id, sourceNote, config.review_digest ?? '')); }}>
      <label htmlFor="tax-source-note" className="block text-xs font-medium text-neutral-600">Verification source note (required)</label>
      <p className="text-sm">Record the year, publication URLs and what you checked, including all withholding schedules. Verification authorizes live payroll for this year. Recalculate existing drafts after verification, before approval.</p>
      <Textarea id="tax-source-note" required value={sourceNote} onChange={event => setSourceNote(event.target.value)} className="w-full rounded border border-neutral-300 p-2 text-base sm:text-sm" rows={3} />
      <Button type="submit" disabled={saving || needsReviewRefresh || !config.review_digest || (worksheet && !config.final_worksheet_1a) || !sourceNote.trim()}>{saving ? 'Saving…' : `Verify ${config.tax_year} tax tables`}</Button>
    </form>}
    {error && <p role="alert" className="text-danger-700">{error}</p>}
    {needsReviewRefresh && <Button variant="outline" disabled={saving} onClick={() => void reloadReview()}>Reload values for review</Button>}
  </section>;
}
