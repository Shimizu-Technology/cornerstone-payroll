import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Download, FileSpreadsheet } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { CheckboxRow, TaxDialog } from '@/components/tax/TaxFormParts';
import { ClientPicker } from '@/components/tax/TaxPickers';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { saveBlob } from '@/lib/save-blob';
import { addDays, boardDateLabel, DAILY_PRIORITY_LABELS, formatFileSize, validDay } from '@/lib/tax-practice';
import {
  taxWorkApi, type DailyTaskImportSummary, type DailyTaskPriority, type DailyTaskStaffMember,
} from '@/services/tax-practice-work';
import { StaffSelect } from './DailyTaskDialog';
import { DAILY_IMPORT_LIMITS, dailyImportTemplateCsv, dailyProblem, importProblem } from './dailyCopy';

const PRIORITIES: DailyTaskPriority[] = ['low', 'normal', 'high', 'urgent'];

/** Several tasks at once, one per line, all or none. */
export function DailyBulkDialog({ open, day, staffMembers = [], onClose, onCreated }: {
  open: boolean; day: string; staffMembers?: DailyTaskStaffMember[]; onClose: () => void; onCreated: (count: number) => void;
}): ReactElement {
  const context = useTaxPractice();
  const [text, setText] = useState('');
  const [priority, setPriority] = useState<DailyTaskPriority>('normal');
  const [assignedToId, setAssignedToId] = useState('');
  const [clientId, setClientId] = useState<number | null>(null);
  const [clientName, setClientName] = useState('');
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();
  const titles = text.split('\n').map((line) => line.trim()).filter(Boolean);

  useEffect(() => { if (open) setFailure(undefined); }, [open]);

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (titles.length === 0) return setFailure('Write one task per line.');
    if (titles.length > 100) return setFailure(`That’s ${titles.length} tasks. Add up to 100 at a time.`);
    const tooLong = titles.findIndex((title) => title.length > 300);
    if (tooLong >= 0) return setFailure(`Line ${tooLong + 1} is longer than 300 characters. Shorten it and try again.`);
    const sharedAssignee = assignedToId ? Number(assignedToId) : null;
    void run(async () => {
      setFailure(undefined);
      try {
        const response = await taxWorkApi.bulkCreateDailyTasks(
          day,
          titles.map((title) => ({
            title,
            priority,
            assigned_to_id: sharedAssignee,
            tax_client_id: clientId,
          })),
        );
        setText('');
        setAssignedToId('');
        setClientId(null);
        setClientName('');
        onCreated(response.created_count);
      } catch (error) {
        setFailure(dailyProblem(error, 'The tasks couldn’t be added.'));
      }
    });
  }

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title="Add several tasks"
      description={`For ${boardDateLabel(day)}. If any line is refused, none are added.`}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="daily-bulk-form" loading={busy}>{titles.length > 0 ? `Add ${titles.length} task${titles.length === 1 ? '' : 's'}` : 'Add tasks'}</Button>
      </>}
    >
      <form id="daily-bulk-form" noValidate onSubmit={submit} className="space-y-4">
        {failure && <Alert tone="error">{failure}</Alert>}
        <div className="space-y-1.5">
          <label htmlFor="daily-bulk-titles" className={FIELD_LABEL}>Tasks, one per line</label>
          <Textarea id="daily-bulk-titles" rows={6} value={text} onChange={(event) => setText(event.target.value)} />
        </div>
        <div className="grid gap-3 sm:grid-cols-2">
          <Select label="Priority for all of them" value={priority} onChange={(event) => setPriority(event.target.value as DailyTaskPriority)}>
            {PRIORITIES.map((value) => <option key={value} value={value}>{DAILY_PRIORITY_LABELS[value]}</option>)}
          </Select>
          <StaffSelect
            label="Staff (optional)"
            value={assignedToId}
            staffMembers={staffMembers}
            userId={context.user_id}
            onChange={setAssignedToId}
          />
        </div>
        <ClientPicker
          label="Client (optional)"
          value={clientId}
          name={clientName}
          onPick={(client) => { setClientId(client?.id ?? null); setClientName(client?.display_name ?? ''); }}
          emptyHint="No active client matches. Leave it blank for firm work."
        />
      </form>
    </TaxDialog>
  );
}

/** Copies the chosen tasks to another date. Copying again skips tasks already copied there. */
export function DailyCopyDialog({ open, day, taskIds, onClose, onCopied }: {
  open: boolean; day: string; taskIds: number[]; onClose: () => void;
  onCopied: (result: { target: string; created: number; skipped: number }) => void;
}): ReactElement {
  const [target, setTarget] = useState(addDays(day, 1));
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    if (!open) return;
    setTarget(addDays(day, 1));
    setFailure(undefined);
  }, [open, day]);

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!validDay(target)) return setFailure('Choose a valid date.');
    if (target === day) return setFailure('Choose a different date from the one you’re looking at.');
    void run(async () => {
      setFailure(undefined);
      try {
        const response = await taxWorkApi.copyDailyTasks(taskIds, target);
        onCopied({ target, created: response.created_count, skipped: response.skipped_ids.length });
      } catch (error) {
        setFailure(dailyProblem(error, 'The tasks couldn’t be copied.'));
      }
    });
  }

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title={`Copy ${taskIds.length} task${taskIds.length === 1 ? '' : 's'} to another date`}
      description="Copies start as Not started. A task already copied to that date is skipped, so nothing doubles up."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="daily-copy-form" loading={busy}>Copy tasks</Button>
      </>}
    >
      <form id="daily-copy-form" noValidate onSubmit={submit} className="space-y-4">
        {failure && <Alert tone="error">{failure}</Alert>}
        <Input label="Copy to" type="date" value={target} onChange={(event) => setTarget(event.target.value)} helperText={validDay(target) ? boardDateLabel(target) : undefined} />
      </form>
    </TaxDialog>
  );
}

/**
 * Spreadsheet import: a dry-run preview of every row first, then the import.
 * Formula cells, size and row limits and each row's problems are explained
 * in plain English; nothing is created until the second step.
 */
export function DailyImportDialog({ open, day, onClose, onImported }: {
  open: boolean; day: string; onClose: () => void; onImported: (count: number) => void;
}): ReactElement {
  const [file, setFile] = useState<File | null>(null);
  const [preview, setPreview] = useState<DailyTaskImportSummary>();
  const [skipInvalid, setSkipInvalid] = useState(false);
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();
  const input = useRef<HTMLInputElement>(null);

  useEffect(() => {
    if (!open) return;
    setFile(null);
    setPreview(undefined);
    setSkipInvalid(false);
    setFailure(undefined);
    if (input.current) input.current.value = '';
  }, [open, day]);

  function choose(next: File | null): void {
    setPreview(undefined);
    setSkipInvalid(false);
    setFailure(undefined);
    if (!next) return setFile(null);
    const xlsx = /\.xlsx$/i.test(next.name);
    if (!xlsx && !/\.csv$/i.test(next.name)) {
      setFile(null);
      return setFailure('Choose a CSV or Excel (.xlsx) file. Older .xls files need saving as .xlsx first.');
    }
    const limit = xlsx ? DAILY_IMPORT_LIMITS.xlsxBytes : DAILY_IMPORT_LIMITS.csvBytes;
    if (next.size > limit) {
      setFile(null);
      return setFailure(`That file is ${formatFileSize(next.size)}. ${xlsx ? 'Excel files can be up to 2 MB' : 'CSV files can be up to 1 MB'}; split it into smaller files.`);
    }
    setFile(next);
  }

  function check(): void {
    if (!file) return setFailure('Choose a file first.');
    void run(async () => {
      setFailure(undefined);
      try {
        setPreview(await taxWorkApi.previewDailyTaskImport(file, day));
      } catch (error) {
        setFailure(importProblem(error));
      }
    });
  }

  function importRows(): void {
    if (!file || !preview) return;
    void run(async () => {
      setFailure(undefined);
      try {
        const result = await taxWorkApi.runDailyTaskImport(file, day, skipInvalid);
        onImported(result.created_count ?? 0);
      } catch (error) {
        setFailure(importProblem(error));
      }
    });
  }

  const blocked = preview ? preview.valid_rows === 0 || (preview.invalid_rows > 0 && !skipInvalid) : true;

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      wide
      title="Import tasks from a spreadsheet"
      description={`Into ${boardDateLabel(day)}. Check the file first; nothing is added until you import.`}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        {preview ? (
          <Button type="button" loading={busy} disabled={blocked} onClick={importRows}>
            Import {preview.invalid_rows > 0 && skipInvalid ? preview.valid_rows : preview.total_rows} task{(preview.invalid_rows > 0 && skipInvalid ? preview.valid_rows : preview.total_rows) === 1 ? '' : 's'}
          </Button>
        ) : (
          <Button type="button" loading={busy} disabled={!file} onClick={check}>Check file</Button>
        )}
      </>}
    >
      <div className="space-y-4">
        {failure && <Alert tone="error">{failure}</Alert>}
        <div className="space-y-2 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm leading-6 text-neutral-700">
          <p>
            A CSV or Excel file (.xlsx) with a header row and a <span className="font-semibold">title</span> column. Optional columns: description, priority, status, due_on.
            Up to 500 rows; CSV up to 1 MB, Excel up to 2 MB. Formulas aren’t imported, so paste values instead.
          </p>
          <Button type="button" variant="outline" onClick={() => saveBlob(new Blob([dailyImportTemplateCsv()], { type: 'text/csv' }), 'daily-tasks-template.csv')}>
            <Download aria-hidden="true" className="mr-2 h-4 w-4" />Download a template
          </Button>
        </div>
        <div className="space-y-1.5">
          <label htmlFor="daily-import-file" className={FIELD_LABEL}>Spreadsheet</label>
          <input
            ref={input}
            id="daily-import-file"
            type="file"
            accept=".csv,.xlsx,text/csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            className="block min-h-11 w-full rounded-xl border border-neutral-300 bg-white px-3 py-2 text-sm file:mr-3 file:min-h-9 file:rounded-full file:border-0 file:bg-primary-50 file:px-3 file:font-semibold file:text-primary-800"
            onChange={(event) => choose(event.target.files?.[0] ?? null)}
          />
          {file && <p className="flex items-center gap-1.5 text-sm text-neutral-600"><FileSpreadsheet aria-hidden="true" className="h-4 w-4" />{file.name} · {formatFileSize(file.size)}</p>}
        </div>
        {preview && (
          <section aria-label="Import check" className="space-y-3">
            <p className="text-sm font-semibold text-neutral-950">
              {preview.total_rows} row{preview.total_rows === 1 ? '' : 's'}: {preview.valid_rows} ready{preview.invalid_rows > 0 ? `, ${preview.invalid_rows} with problems` : ''}.
            </p>
            {preview.ignored_columns && preview.ignored_columns.length > 0 && (
              <p className="text-sm text-neutral-600">These columns aren’t used and will be ignored: {preview.ignored_columns.join(', ')}.</p>
            )}
            <ul aria-label="Rows in the file" className="max-h-72 divide-y divide-neutral-200 overflow-y-auto rounded-xl border border-neutral-200">
              {preview.rows.map((row) => (
                <li key={row.row_number} className="px-3 py-2 text-sm">
                  <p className="flex items-start justify-between gap-2">
                    <span className="min-w-0 break-words"><span className="text-neutral-500">Row {row.row_number}:</span> <span className="font-semibold text-neutral-900">{row.title || 'No title'}</span></span>
                    <Badge variant={row.status === 'valid' ? 'success' : 'danger'}>{row.status === 'valid' ? 'Ready' : 'Problem'}</Badge>
                  </p>
                  {row.errors.length > 0 && <p className="mt-1 text-danger-700">{row.errors.join('. ')}.</p>}
                </li>
              ))}
            </ul>
            {preview.invalid_rows > 0 && preview.valid_rows > 0 && (
              <CheckboxRow
                label={`Skip the ${preview.invalid_rows} row${preview.invalid_rows === 1 ? '' : 's'} with problems and import the rest`}
                hint="Or fix them in the file and choose it again."
                checked={skipInvalid}
                onChange={setSkipInvalid}
              />
            )}
            {preview.valid_rows === 0 && <Alert tone="warning">No row is ready to import. Fix the problems above in the file and choose it again.</Alert>}
            <Button type="button" variant="ghost" disabled={busy} onClick={() => { setPreview(undefined); setFile(null); if (input.current) input.current.value = ''; }}>Choose another file</Button>
          </section>
        )}
      </div>
    </TaxDialog>
  );
}
