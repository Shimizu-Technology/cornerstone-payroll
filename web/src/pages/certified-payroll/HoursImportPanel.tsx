import { useRef, useState, type ChangeEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Textarea } from '@/components/ui/textarea';
import { ApiError } from '@/services/api';
import {
  certifiedPayrollApi,
  type CertifiedHoursResponse,
  type HoursImportPreview,
  type HoursImportRow,
  type HoursPayPeriod,
} from '@/services/certified-payroll';

interface Props {
  companyId: number;
  period: HoursPayPeriod;
  onImported: (result: CertifiedHoursResponse, summary: string) => void;
  onCancel: () => void;
}

const EXAMPLE = 'employee,work_date,project,classification,hours,sequence,start_time\n'
  + 'Joaquin Cruz,2026-06-10,PROJ-A,LAB,4,1,07:00\n'
  + 'Joaquin Cruz,2026-06-10,PROJ-A,CARP,4,2,11:00\n'
  + 'Joaquin Cruz,2026-06-13,,,4,,';

function previewFrom(problem: unknown): HoursImportPreview | null {
  if (!(problem instanceof ApiError) || typeof problem.data !== 'object' || problem.data === null) return null;
  const candidate = (problem.data as { import?: HoursImportPreview }).import;
  return candidate && Array.isArray(candidate.rows) ? candidate : null;
}

function sentence(text: string): string {
  return text.charAt(0).toUpperCase() + text.slice(1);
}

function rowStatus(row: HoursImportRow) {
  if (row.errors.length > 0) return <Badge variant="danger">Needs a fix</Badge>;
  if (row.warnings.length > 0) return <Badge variant="warning">Rate missing</Badge>;
  return <Badge variant="success">Ready</Badge>;
}

/** Paste or choose a CSV of certified hours, check it line by line, then save it all or none. */
export function HoursImportPanel({ companyId, period, onImported, onCancel }: Props) {
  const [text, setText] = useState('');
  const [checkedText, setCheckedText] = useState<string | null>(null);
  const [preview, setPreview] = useState<HoursImportPreview | null>(null);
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
      const result = await certifiedPayrollApi.previewHoursImport(companyId, period.id, text);
      if (version !== inputVersion.current) return;
      setPreview(result.import);
      setCheckedText(text);
    } catch (problem) {
      if (version !== inputVersion.current) return;
      setPreview(null);
      setError(problem instanceof Error && problem.message ? problem.message : 'The hours could not be checked.');
    } finally {
      setBusy(false);
    }
  }

  async function save() {
    setBusy(true);
    setError('');
    try {
      const result = await certifiedPayrollApi.commitHoursImport(companyId, period.id, text);
      const { lines, employees } = result.import.counts;
      onImported(result, `Imported ${lines} ${lines === 1 ? 'line' : 'lines'} of hours for ${employees} ${employees === 1 ? 'worker' : 'workers'}.`);
    } catch (problem) {
      const rejected = previewFrom(problem);
      if (rejected) setPreview(rejected);
      setError(problem instanceof Error && problem.message ? problem.message : 'The hours could not be imported.');
      setBusy(false);
    }
  }

  const ready = preview?.can_import === true && checkedText === text;

  return (
    <Card>
      <CardHeader><CardTitle>Import hours from a CSV</CardTitle></CardHeader>
      <CardContent className="space-y-3">
        {error && <Alert tone="error">{error}</Alert>}
        <Textarea aria-label="Hours to import" rows={8} value={text} onChange={(event) => edit(event.target.value)} placeholder={EXAMPLE} />
        <p className="text-sm text-neutral-600">
          Start with a header row. Columns: employee (payroll ID or full name), work_date, project (code; blank for private work),
          classification, hours, and sequence and start_time where needed. When a worker has more than one line on a day, give each
          line a sequence (1, 2, …) in the order the work was done. Importing replaces the hours of every worker in the file on this
          pay period, and nothing is saved until every line is good.
        </p>
        <label className="flex min-h-11 flex-wrap items-center gap-2 text-sm text-neutral-900">
          <span>Or choose a CSV file</span>
          <input type="file" accept=".csv,.tsv,.txt,text/csv,text/plain" aria-label="Choose a CSV file of hours" onChange={(event) => void chooseFile(event)} />
        </label>
        <div className="flex flex-wrap gap-2">
          <Button type="button" className="min-h-11" onClick={() => void check()} disabled={busy || text.trim() === ''}>Check hours</Button>
          {ready && (
            <Button type="button" className="min-h-11" onClick={() => void save()} disabled={busy}>
              {`Import ${preview.counts.lines} ${preview.counts.lines === 1 ? 'line' : 'lines'}`}
            </Button>
          )}
          <Button type="button" variant="outline" className="min-h-11" onClick={onCancel} disabled={busy}>Close</Button>
        </div>

        {preview && (
          <div className="space-y-2" role="region" aria-label="What the import will do">
            {preview.errors.map((text) => <Alert key={text} tone="error">{text}</Alert>)}
            <p className="text-sm text-neutral-700" role="status">
              {preview.line_errors.length > 0
                ? `${preview.line_errors.length} ${preview.line_errors.length === 1 ? 'problem needs' : 'problems need'} a fix. Nothing will be saved until every line is good.`
                : `${preview.counts.lines} lines for ${preview.counts.employees} ${preview.counts.employees === 1 ? 'worker' : 'workers'}.`
                  + (preview.counts.existing_entries > 0 ? ` They replace ${preview.counts.existing_entries} saved lines for those workers.` : '')}
            </p>
            <div className="max-w-full overflow-x-auto">
              <table className="w-full text-left text-sm">
                <thead>
                  <tr className="border-b border-neutral-200 text-xs text-neutral-600">
                    <th scope="col" className="py-1 pr-3 font-medium">Line</th>
                    <th scope="col" className="py-1 pr-3 font-medium">Worker</th>
                    <th scope="col" className="py-1 pr-3 font-medium">Date</th>
                    <th scope="col" className="py-1 pr-3 font-medium">Order</th>
                    <th scope="col" className="py-1 pr-3 font-medium">Project</th>
                    <th scope="col" className="py-1 pr-3 font-medium">Classification</th>
                    <th scope="col" className="py-1 pr-3 font-medium">Hours</th>
                    <th scope="col" className="py-1 font-medium">Result</th>
                  </tr>
                </thead>
                <tbody>
                  {preview.rows.map((row) => (
                    <tr key={row.line} className="border-b border-neutral-100 align-top">
                      <td className="py-1 pr-3">{row.line}</td>
                      <td className="py-1 pr-3 [overflow-wrap:anywhere]">{row.employee_name || '—'}</td>
                      <td className="py-1 pr-3 whitespace-nowrap">{row.work_date || '—'}</td>
                      <td className="py-1 pr-3">{row.sequence_in_day ?? '—'}{row.start_time ? ` · ${row.start_time}` : ''}</td>
                      <td className="py-1 pr-3">{row.project_code || 'Private'}</td>
                      <td className="py-1 pr-3 [overflow-wrap:anywhere]">{row.classification_name || '—'}</td>
                      <td className="py-1 pr-3 tabular-nums">{row.hours_worked || '—'}</td>
                      <td className="py-1">
                        {rowStatus(row)}
                        {row.errors.map((text) => <p key={text} className="mt-1 text-sm text-danger-700">Line {row.line} {text}</p>)}
                        {row.warnings.map((text) => <p key={text} className="mt-1 text-sm text-warning-800">{sentence(text)}</p>)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        )}
      </CardContent>
    </Card>
  );
}
