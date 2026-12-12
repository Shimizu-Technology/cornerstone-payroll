import { useRef, useState, type ChangeEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Textarea } from '@/components/ui/textarea';
import { ApiError } from '@/services/api';
import {
  certifiedPayrollApi,
  type RateImportPreview,
  type RateImportRow,
  type WageDeterminationRecord,
} from '@/services/certified-payroll';
import { dollars } from './labels';

interface Props {
  companyId: number;
  projectId: number;
  wageDetermination: WageDeterminationRecord;
  onImported: (summary: string) => void;
  onCancel: () => void;
}

const actionLabels = { add: 'New', update: 'Changed', unchanged: 'No change' } as const;

function rowStatus(row: RateImportRow) {
  if (row.error) return <Badge variant="danger">Needs a fix</Badge>;
  if (!row.action) return null;
  return <Badge variant={row.action === 'add' ? 'success' : row.action === 'update' ? 'info' : 'outline'}>{actionLabels[row.action]}</Badge>;
}

function previewFrom(problem: unknown): RateImportPreview | null {
  if (!(problem instanceof ApiError) || typeof problem.data !== 'object' || problem.data === null) return null;
  const candidate = (problem.data as { import?: RateImportPreview }).import;
  return candidate && Array.isArray(candidate.rows) ? candidate : null;
}

/** Paste or choose CSV rates for one revision, check them row by row, then import them all or none. */
export function WdRateImport({ companyId, projectId, wageDetermination, onImported, onCancel }: Props) {
  const [text, setText] = useState('');
  const [checkedText, setCheckedText] = useState<string | null>(null);
  const [preview, setPreview] = useState<RateImportPreview | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  // Bumped on every edit, so a check that finishes after the text changed is dropped.
  const inputVersion = useRef(0);

  function edit(value: string) {
    inputVersion.current += 1;
    setText(value);
    setError('');
    if (value !== checkedText) setPreview(null);
  }

  async function chooseFile(event: ChangeEvent<HTMLInputElement>) {
    const file = event.target.files?.[0];
    event.target.value = '';
    if (!file) return;
    try {
      edit(await file.text());
    } catch {
      setError('That file could not be read. Choose it again, or paste its rows instead.');
    }
  }

  async function check() {
    const version = inputVersion.current;
    setBusy(true);
    setError('');
    try {
      const result = await certifiedPayrollApi.previewRateImport(companyId, projectId, wageDetermination.id, text);
      if (version !== inputVersion.current) return;
      setPreview(result.import);
      setCheckedText(text);
    } catch (problem) {
      if (version !== inputVersion.current) return;
      setPreview(null);
      setError(problem instanceof Error && problem.message ? problem.message : 'The rates could not be checked.');
    } finally {
      setBusy(false);
    }
  }

  async function importRates() {
    setBusy(true);
    setError('');
    try {
      const result = await certifiedPayrollApi.commitRateImport(companyId, projectId, wageDetermination.id, text);
      const { add, update } = result.import.counts;
      onImported(`Imported rates for ${wageDetermination.label}: ${add} added, ${update} changed.`);
    } catch (problem) {
      const rejected = previewFrom(problem);
      if (rejected) setPreview(rejected);
      setError(problem instanceof Error && problem.message ? problem.message : 'The rates could not be imported.');
      setBusy(false);
    }
  }

  const ready = preview?.can_import === true && checkedText === text;
  const changes = preview ? preview.counts.add + preview.counts.update : 0;

  return (
    <div className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4" role="group" aria-label={`Import rates for ${wageDetermination.label}`}>
      {error && <Alert tone="error">{error}</Alert>}
      <Textarea aria-label={`Rates to import for ${wageDetermination.label}`} rows={8} value={text} onChange={(event) => edit(event.target.value)}
        placeholder={'classification,basic,fringe\nLaborer: Common or General,11.45,0.00\nCarpenter (Form Work Only),17.48,1.25'} />
      <p className="text-sm text-neutral-600">
        One trade per line: its classification code or name, the basic rate, then the fringe rate (0 when left blank). A header row is fine.
        Rows with a trade that isn’t on your classification list are rejected, and nothing is saved until every row is good.
      </p>
      <label className="flex min-h-11 flex-wrap items-center gap-2 text-sm text-neutral-900">
        <span>Or choose a CSV file</span>
        <input type="file" accept=".csv,.tsv,.txt,text/csv,text/plain" aria-label={`Choose a CSV file of rates for ${wageDetermination.label}`}
          onChange={(event) => void chooseFile(event)} />
      </label>
      <div className="flex flex-wrap gap-2">
        <Button type="button" className="min-h-11" onClick={() => void check()} disabled={busy || text.trim() === ''}>Check rates</Button>
        {ready && (
          <Button type="button" className="min-h-11" onClick={() => void importRates()} disabled={busy || changes === 0}>
            {changes === 0 ? 'Nothing to import' : `Import ${changes} ${changes === 1 ? 'rate' : 'rates'}`}
          </Button>
        )}
        <Button type="button" variant="outline" className="min-h-11" onClick={onCancel} disabled={busy}>Close</Button>
      </div>
      {preview && (
        <div className="space-y-2" role="region" aria-label="What the import will do">
          <p className="text-sm text-neutral-700" role="status">
            {preview.errors.length > 0
              ? `${preview.errors.length} ${preview.errors.length === 1 ? 'row needs' : 'rows need'} a fix. Nothing will be saved until every row is good.`
              : `${preview.counts.add} new, ${preview.counts.update} changed, ${preview.counts.unchanged} unchanged.`}
          </p>
          <div className="max-w-full overflow-x-auto">
            <table className="w-full text-left text-sm">
              <thead>
                <tr className="border-b border-neutral-200 text-xs text-neutral-600">
                  <th scope="col" className="py-1 pr-3 font-medium">Line</th>
                  <th scope="col" className="py-1 pr-3 font-medium">Trade</th>
                  <th scope="col" className="py-1 pr-3 font-medium">Basic</th>
                  <th scope="col" className="py-1 pr-3 font-medium">Fringe</th>
                  <th scope="col" className="py-1 font-medium">Result</th>
                </tr>
              </thead>
              <tbody>
                {preview.rows.map((row) => (
                  <tr key={row.line} className="border-b border-neutral-100 align-top">
                    <td className="py-1 pr-3">{row.line}</td>
                    <td className="py-1 pr-3 [overflow-wrap:anywhere]">{row.classification_name || '—'}</td>
                    <td className="py-1 pr-3">
                      {dollars(row.basic_hourly_rate)}
                      {row.action === 'update' && <span className="block text-xs text-neutral-600">was {dollars(row.previous_basic_hourly_rate)}</span>}
                    </td>
                    <td className="py-1 pr-3">
                      {dollars(row.fringe_hourly_rate)}
                      {row.action === 'update' && <span className="block text-xs text-neutral-600">was {dollars(row.previous_fringe_hourly_rate)}</span>}
                    </td>
                    <td className="py-1">
                      {rowStatus(row)}
                      {row.error && <p className="mt-1 text-sm text-danger-700">Line {row.line} {row.error}</p>}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      )}
    </div>
  );
}
