import { useMemo, useRef, useState, type ChangeEvent, type ReactElement } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ArrowLeft, CircleAlert, CircleCheck, Download, FileSpreadsheet, Upload } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { CheckboxRow } from '@/components/tax/TaxFormParts';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { IMPORT_MODE_LABELS, IMPORT_TEMPLATE_COLUMNS, TAX_CLIENTS_PATH, errorCode, importTemplateCsv } from '@/lib/tax-practice';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxImportMode, type TaxImportSummary } from '@/services/tax-practice';

const MAX_BYTES = 1024 * 1024;
const MODES: TaxImportMode[] = ['onboarding', 'sample_onboarding', 'live_migration'];

/** A refused file in plain English: what's wrong and how to fix it. */
function refusalMessage(error: unknown): string {
  const code = errorCode(error);
  const server = error instanceof ApiError ? error.message : '';
  switch (code) {
    case 'csv_missing': return 'No file reached us. Choose the CSV file again, then check it.';
    case 'csv_empty': return 'The file is empty. Add your clients to the spreadsheet, save it as CSV, and choose it again.';
    case 'csv_no_rows': return 'The file has column names but no clients. Add one client per row below the column names, then choose it again.';
    case 'csv_malformed': return `${server.replace(/\.$/, '')}. A quote mark or comma is probably out of place. Open it in your spreadsheet, save it as “CSV UTF-8”, and choose it again.`;
    case 'csv_too_large': return 'The file is larger than 1 MB. Split it into smaller files and import each one.';
    case 'csv_too_many_rows': return 'The file has more than 2,000 clients. Split it into smaller files and import each one.';
    case 'csv_encoding_invalid': return 'The file isn’t a plain CSV. In your spreadsheet, choose Save As, then “CSV UTF-8”, and try again.';
    case 'csv_headers_missing': return 'The first row needs column names: first_name and last_name for individuals, or business_name for businesses. Download the template to see them.';
    case 'csv_headers_unknown': return `${server.replace(/\.$/, '')}. Rename or remove those columns to match the template.`;
    case 'csv_headers_duplicate': return `${server.replace(/\.$/, '')}. Keep one of each column.`;
    case 'live_migration_refused_on_demo': return 'This is a demo organization, so real client records from another system can’t be imported here. Use “Add my client list” or “Sample or practice list”, without the old system’s ID column.';
    case 'legacy_source_id_requires_live_migration': return 'The file has the old system’s ID column, which is only for moving clients from another system. Choose “Move clients from another system”, or remove that column.';
    case 'import_mode_invalid': return 'Choose what kind of list this is, then try again.';
    default: break;
  }
  if (error instanceof ApiError && (error.status === 0 || (error.status === 422 && server))) return server;
  return 'The file couldn’t be checked. Try again in a moment.';
}

type Step = 'choose' | 'review' | 'done';

export function TaxClientImport(): ReactElement {
  const { demo } = useTaxPractice();
  const [params, setParams] = useSearchParams();
  const requestedMode = params.get('mode') as TaxImportMode | null;
  const mode: TaxImportMode = requestedMode && MODES.includes(requestedMode) && !(demo && requestedMode === 'live_migration') ? requestedMode : 'onboarding';
  const [file, setFile] = useState<File>();
  const [fileError, setFileError] = useState<string>();
  const [step, setStep] = useState<Step>('choose');
  const [summary, setSummary] = useState<TaxImportSummary>();
  const [busy, setBusy] = useState<'preview' | 'import' | null>(null);
  const [failure, setFailure] = useState<string>();
  const [skipInvalid, setSkipInvalid] = useState(false);
  const [problemsOnly, setProblemsOnly] = useState(true);
  const running = useRef(false);
  const inputRef = useRef<HTMLInputElement>(null);

  const templateUrl = useMemo(() => `data:text/csv;charset=utf-8,${encodeURIComponent(importTemplateCsv())}`, []);

  function chooseFile(event: ChangeEvent<HTMLInputElement>): void {
    const next = event.target.files?.[0];
    event.target.value = '';
    setFailure(undefined);
    setFileError(undefined);
    if (!next) return;
    if (!/\.csv$/i.test(next.name)) {
      setFileError('Choose a .csv file. In your spreadsheet, choose Save As, then “CSV UTF-8”.');
      return;
    }
    if (next.size > MAX_BYTES) {
      setFileError('The file is larger than 1 MB. Split it into smaller files and import each one.');
      return;
    }
    setFile(next);
    setStep('choose');
    setSummary(undefined);
  }

  async function guarded(kind: 'preview' | 'import', task: () => Promise<void>): Promise<void> {
    if (running.current) return;
    running.current = true;
    setBusy(kind);
    setFailure(undefined);
    try {
      await task();
    } finally {
      running.current = false;
      setBusy(null);
    }
  }

  const preview = () => guarded('preview', async () => {
    if (!file) return;
    try {
      const result = await taxPracticeApi.previewImport(file, mode);
      setSummary(result);
      setSkipInvalid(false);
      setProblemsOnly(result.invalid_rows > 0);
      setStep('review');
    } catch (error) {
      setFailure(refusalMessage(error));
    }
  });

  const runImport = () => guarded('import', async () => {
    if (!file || !summary) return;
    try {
      const result = await taxPracticeApi.runImport(file, mode, skipInvalid);
      setSummary(result);
      setStep('done');
    } catch (error) {
      if (errorCode(error) === 'csv_rows_invalid' && error instanceof ApiError && error.data && typeof error.data === 'object') {
        // Something changed since the check (for example a client added meanwhile): show the new results.
        const next = error.data as TaxImportSummary;
        setSummary(next);
        setProblemsOnly(true);
        setSkipInvalid(false);
        setFailure('Some rows changed since the check, so nothing was imported. Review the rows below, then import again.');
        return;
      }
      setFailure(`${refusalMessage(error)} Nothing was imported.`);
    }
  });

  const startOver = () => {
    setFile(undefined);
    setSummary(undefined);
    setFailure(undefined);
    setStep('choose');
  };

  const rows = summary ? (problemsOnly ? summary.rows.filter((row) => row.status === 'invalid') : summary.rows) : [];
  const importable = summary ? summary.valid_rows : 0;
  const canImport = Boolean(summary && importable > 0 && (summary.invalid_rows === 0 || skipInvalid));

  return (
    <div className="mx-auto max-w-5xl space-y-5">
      <Link to={TAX_CLIENTS_PATH} className="inline-flex min-h-11 items-center gap-1.5 rounded-full pr-3 text-sm font-semibold text-neutral-700 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
        <ArrowLeft aria-hidden="true" className="h-4 w-4" />All clients
      </Link>
      <div>
        <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Import clients from a spreadsheet</h1>
        <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">
          We check every row first and show what needs fixing. Nothing is added until you confirm.
        </p>
      </div>

      <ol className="grid grid-cols-3 gap-2 text-xs font-semibold sm:text-sm" aria-label="Import steps">
        {(['choose', 'review', 'done'] as const).map((item, index) => {
          const current = item === step;
          const past = ['choose', 'review', 'done'].indexOf(step) > index;
          return (
            <li key={item} aria-current={current ? 'step' : undefined}
              className={`rounded-xl border px-3 py-2 ${current ? 'border-primary-700 bg-primary-50 text-primary-800' : past ? 'border-neutral-200 bg-white text-neutral-700' : 'border-neutral-200 bg-white text-neutral-500'}`}>
              {index + 1}. {item === 'choose' ? 'Choose file' : item === 'review' ? 'Check rows' : 'Done'}
            </li>
          );
        })}
      </ol>

      {failure && <Alert tone="error">{failure}</Alert>}

      {step === 'choose' && (
        <section className="space-y-5 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
          <fieldset className="space-y-2">
            <legend className="mb-1 text-sm font-bold text-neutral-950">What kind of list is this?</legend>
            {MODES.map((value) => {
              const disabled = demo && value === 'live_migration';
              return (
                <label key={value} className={`flex min-h-11 items-start gap-3 rounded-xl border px-3 py-3 ${mode === value ? 'border-primary-300 bg-primary-50/60' : 'border-neutral-200'} ${disabled ? 'opacity-60' : 'cursor-pointer'}`}>
                  <input
                    type="radio"
                    name="import-mode"
                    className="mt-0.5 h-5 w-5 shrink-0 text-primary-700"
                    checked={mode === value}
                    disabled={disabled}
                    onChange={() => setParams(value === 'onboarding' ? {} : { mode: value }, { replace: true })}
                  />
                  <span>
                    <span className="block text-sm font-semibold text-neutral-950">{IMPORT_MODE_LABELS[value].label}</span>
                    <span className="block text-xs leading-5 text-neutral-600">
                      {disabled ? 'Not available in a demo organization.' : IMPORT_MODE_LABELS[value].detail}
                    </span>
                  </span>
                </label>
              );
            })}
          </fieldset>

          <div className="space-y-2">
            <p className="text-sm font-bold text-neutral-950">Your file</p>
            <p className="text-sm leading-6 text-neutral-600">
              A CSV file up to 1 MB and 2,000 clients. The first row names the columns.{' '}
              <a href={templateUrl} download="tax-clients-template.csv" className="inline-flex items-center gap-1 font-semibold text-primary-700 underline underline-offset-4">
                <Download aria-hidden="true" className="h-3.5 w-3.5" />Download the template
              </a>
            </p>
            <input ref={inputRef} type="file" accept=".csv,text/csv" className="sr-only" aria-label="Choose a CSV file" onChange={chooseFile} />
            <div className="flex flex-col gap-2 rounded-xl border border-dashed border-neutral-300 p-4 sm:flex-row sm:items-center sm:justify-between">
              <span className="flex min-w-0 items-center gap-2 text-sm text-neutral-700">
                <FileSpreadsheet aria-hidden="true" className="h-5 w-5 shrink-0 text-neutral-500" />
                <span className="truncate">{file ? file.name : 'No file chosen yet'}</span>
              </span>
              <Button type="button" variant="outline" onClick={() => inputRef.current?.click()}>
                <Upload aria-hidden="true" className="mr-2 h-4 w-4" />{file ? 'Choose a different file' : 'Choose a CSV file'}
              </Button>
            </div>
            {fileError && <p role="alert" className="text-sm text-danger-700">{fileError}</p>}
            <details className="text-sm text-neutral-600">
              <summary className="min-h-11 cursor-pointer py-2.5 font-semibold text-neutral-800">Columns you can use</summary>
              <p className="break-words pb-2 font-mono text-xs leading-6">{IMPORT_TEMPLATE_COLUMNS.join(', ')}</p>
              <p className="pb-2">Yes/no columns accept yes or no. Each row needs first_name and last_name, or business_name.</p>
            </details>
          </div>

          <div className="flex flex-col gap-2 sm:flex-row sm:justify-end">
            <Button type="button" disabled={!file} loading={busy === 'preview'} onClick={() => { void preview(); }}>Check the file</Button>
          </div>
        </section>
      )}

      {step === 'review' && summary && (
        <section aria-labelledby="tax-import-review" className="space-y-4">
          <h2 id="tax-import-review" className="sr-only">Check rows</h2>
          <dl className="grid grid-cols-3 gap-2">
            <div className="rounded-2xl border border-neutral-200 bg-white p-3">
              <dt className="text-xs font-semibold text-neutral-600">Rows</dt>
              <dd className="text-2xl font-extrabold tabular-nums text-neutral-950">{summary.total_rows}</dd>
            </div>
            <div className="rounded-2xl border border-success-200 bg-success-50 p-3">
              <dt className="text-xs font-semibold text-success-800">Ready</dt>
              <dd className="text-2xl font-extrabold tabular-nums text-success-800">{summary.valid_rows}</dd>
            </div>
            <div className={`rounded-2xl border p-3 ${summary.invalid_rows > 0 ? 'border-danger-200 bg-danger-50' : 'border-neutral-200 bg-white'}`}>
              <dt className={`text-xs font-semibold ${summary.invalid_rows > 0 ? 'text-danger-700' : 'text-neutral-600'}`}>Need fixes</dt>
              <dd className={`text-2xl font-extrabold tabular-nums ${summary.invalid_rows > 0 ? 'text-danger-700' : 'text-neutral-950'}`}>{summary.invalid_rows}</dd>
            </div>
          </dl>

          {summary.invalid_rows > 0 ? (
            <Alert tone="warning">
              <span className="flex gap-2"><CircleAlert aria-hidden="true" className="mt-1 h-4 w-4 shrink-0" />
                <span>Fix these rows in your spreadsheet and choose the file again, or import only the ready rows.</span></span>
            </Alert>
          ) : summary.total_rows === 0 ? (
            <Alert tone="warning">The file has column names but no clients. Add rows and choose the file again.</Alert>
          ) : (
            <Alert tone="success"><span className="flex gap-2"><CircleCheck aria-hidden="true" className="mt-1 h-4 w-4 shrink-0" />Every row is ready to import.</span></Alert>
          )}

          {summary.rows.length > 0 && (
            <div className="rounded-2xl border border-neutral-200 bg-white">
              {summary.invalid_rows > 0 && (
                <div className="border-b border-neutral-200 px-3 py-1">
                  <CheckboxRow label="Show only rows that need fixes" checked={problemsOnly} onChange={setProblemsOnly} />
                </div>
              )}
              <ul className="divide-y divide-neutral-200 sm:hidden" aria-label="Rows in the file">
                {rows.map((row) => (
                  <li key={row.row_number} className="px-4 py-3">
                    <p className="flex items-start justify-between gap-3 text-sm">
                      <span className="min-w-0 break-words font-semibold text-neutral-950">Row {row.row_number} · {row.display_name ?? 'No name'}</span>
                      {row.status === 'valid' && <Badge variant="success">Ready</Badge>}
                    </p>
                    {row.status === 'invalid' && (
                      <ul className="mt-1 list-disc space-y-1 pl-4 text-sm text-danger-700">
                        {row.errors.map((message) => <li key={message} className="break-words">{message}</li>)}
                      </ul>
                    )}
                  </li>
                ))}
              </ul>
              <Table stickyHeader containerClassName="hidden max-h-[60dvh] sm:block" aria-label="Rows in the file">
                <TableHeader>
                  <TableRow>
                    <TableHead stickyLeft className="z-30 w-20 bg-neutral-50 px-3">Row</TableHead>
                    <TableHead className="bg-neutral-50 px-3">Client</TableHead>
                    <TableHead className="bg-neutral-50 px-3">Result</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody className="bg-white">
                  {rows.map((row) => (
                    <TableRow key={row.row_number} className="bg-white align-top">
                      <TableCell stickyLeft className="bg-white px-3 py-3 tabular-nums">{row.row_number}</TableCell>
                      <TableCell className="px-3 py-3">{row.display_name ?? <span className="text-neutral-500">No name</span>}</TableCell>
                      <TableCell className="min-w-64 whitespace-normal px-3 py-3">
                        {row.status === 'valid' ? <Badge variant="success">Ready</Badge> : (
                          <ul className="list-disc space-y-1 pl-4 text-sm text-danger-700">
                            {row.errors.map((message) => <li key={message}>{message}</li>)}
                          </ul>
                        )}
                      </TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            </div>
          )}

          {summary.invalid_rows > 0 && importable > 0 && (
            <CheckboxRow
              label={summary.invalid_rows === 1 ? 'Skip the 1 row that needs fixes' : `Skip the ${summary.invalid_rows} rows that need fixes`}
              hint={`Only the ${importable} ready ${importable === 1 ? 'client is' : 'clients are'} added. You can import the rest later.`}
              checked={skipInvalid}
              onChange={setSkipInvalid}
            />
          )}

          <div className="flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
            <Button type="button" variant="ghost" onClick={startOver} disabled={busy !== null}>Choose a different file</Button>
            <Button type="button" disabled={!canImport} loading={busy === 'import'} onClick={() => { void runImport(); }}>
              {importable === 1 ? 'Add 1 client' : `Add ${importable} clients`}
            </Button>
          </div>
        </section>
      )}

      {step === 'done' && summary && (
        <section className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-5 text-center">
          <CircleCheck aria-hidden="true" className="mx-auto h-10 w-10 text-success-700" />
          <h2 className="text-lg font-bold text-neutral-950">
            {summary.created_count === 1 ? '1 client added' : `${summary.created_count ?? 0} clients added`}
          </h2>
          {summary.invalid_rows > 0 && (
            <p className="text-sm text-neutral-600">{summary.invalid_rows} {summary.invalid_rows === 1 ? 'row was' : 'rows were'} skipped. Fix them and import them in a new file.</p>
          )}
          <div className="flex flex-col justify-center gap-2 sm:flex-row">
            <Link to={TAX_CLIENTS_PATH} className="inline-flex min-h-11 items-center justify-center rounded-full bg-primary-700 px-4 text-sm font-semibold text-white hover:bg-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2">See your clients</Link>
            <Button type="button" variant="outline" onClick={startOver}>Import another file</Button>
          </div>
        </section>
      )}
    </div>
  );
}
