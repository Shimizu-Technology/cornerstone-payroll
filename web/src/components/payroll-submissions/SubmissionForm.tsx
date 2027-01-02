import { useCallback, useEffect, useId, useRef, useState, type FormEvent, type ReactElement, type Ref } from 'react';
import { flushSync } from 'react-dom';
import { Paperclip, Plus, Trash2, X } from 'lucide-react';
import { useFeedback } from '@/components/ui/action-feedback';
import { formatFileSize } from '@/components/client-portal/portalFiles';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { LabeledTextarea } from '@/components/payroll-submissions/LabeledTextarea';
import { acceptStringForSlot, DEFAULT_MOSA_DESCRIPTOR } from '@/lib/importSources';
import { BlankSheetLinks } from './BlankSheetLinks';
import { useClientLoans } from '@/hooks/useClientLoans';
import { ClientLoansList } from './ClientLoansList';
import { EntryFields } from './EntryFields';
import { RaisesCard, type RaiseJump } from './RaisesCard';
import { enterNeverSends } from '@/lib/enterKey';
import { blankRaise, cleanPay, raiseProblem } from '@/lib/raisePay';
import { hoursMode, incompleteEntry, overtimeHint, rateText, rowFields, sameEntry, type HoursMode } from '@/lib/payrollEntryRow';
import { changeKinds, clientPayrollSubmissionsApi, type ChangeKind, type ChangeRow, type ExtraHoursConfig, type HoursReportCheck, type PeriodDetail, type PickerEmployee, type SubmissionDocument, type SubmissionRevision } from '@/services/payrollSubmissions';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { changeSummary, DEDUCTION_ACTIONS, formatGuam } from '@/lib/payrollSubmissionFormat';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { AskFirm } from '@/components/client-portal/AskFirm';
import { WhoToCall } from '@/components/client-portal/WhoToCall';
import { REPEAT_PAY_MESSAGE } from '@/lib/repeatPay';
import { useMessageFirmBlock } from '@/hooks/useMessageFirmBlock';
import { useCompany } from '@/contexts/CompanyContext';
import { employeesPath } from '@/lib/routes';
import type { PayrollIntakeDescriptor, PayrollIntakeFileSlot } from '@/services/api';

type DraftRow = ChangeRow & { key: string };
// The height of the Send bar an update keeps at the bottom of the screen, until
// it's measured (barRef), and room for it under any box that gets focus.
const PINNED_FORM = '[--send-bar:calc(4rem+max(0.75rem,env(safe-area-inset-bottom)))] [&_:is(input:not([data-new-pay]),select,textarea,button)]:scroll-mb-[calc(var(--send-bar)+1rem)]';
const blankRow = (kind: ChangeKind): DraftRow => ({ key: crypto.randomUUID(), kind, ...(kind === 'new_hire' || kind === 'wage_change' ? { wage_unit: 'hourly' } : {}) });
// Everything in a change, as one string to compare: every field the client
// can set (a field added later included), with blanks left out. Only the
// form's own row key is not part of it.
// The person's only job, or only their regular rate, to start extra hours on;
// nothing when there's a real choice to make.
function onlyChoice(list: PickerEmployee[], employeeId?: number): Partial<ChangeRow> {
  const person = list.find(employee => employee.id === employeeId);
  const jobs = person?.wage_rates || [];
  if (!person || person.hourly === false) return {};
  if (person.regular_extra_hours_rate && !jobs.length) return { rate_source: 'regular', wage_rate_label: 'Regular pay rate' };
  if (jobs.length === 1 && !person.regular_extra_hours_rate) return { employee_wage_rate_id: jobs[0].id, wage_rate_label: jobs[0].label };
  return {};
}
// The problems about changes; changes_link_url is the tips sheet's link.
const isChangeProblem = (key: string): boolean => key.startsWith('changes') && key !== 'changes_link_url' && key !== 'changes_workbook';
const rowContent = (row: ChangeRow): string => JSON.stringify(Object.entries(row)
  .filter(([field, value]) => field !== 'key' && value != null && (Array.isArray(value) ? value.length > 0 : String(value).trim() !== ''))
  .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)));

function resolveExtraHoursConfig(period: PeriodDetail, descriptor: PayrollIntakeDescriptor): ExtraHoursConfig {
  if (period.extra_hours_config) return period.extra_hours_config;
  return {
    mode: 'split',
    overtime_mode: descriptor.overtime_mode || 'source_reports',
    workweeks: [],
  };
}

// The server checks the rate the employee picker showed before accepting hours.
function shownRate(row: ChangeRow, employees: PickerEmployee[]): string | undefined {
  if (row.kind !== 'extra_hours' || row.skipped || row.later) return undefined;
  const employee = employees.find(person => person.id === row.employee_id && person.hourly !== false);
  const rate = row.rate_source === 'regular'
    ? employee?.regular_extra_hours_rate
    : employee?.wage_rates?.find(job => job.id === row.employee_wage_rate_id)?.rate;
  return rate == null || rate === '' ? undefined : String(rate);
}

// What to do about an every-period row that can't be filled in now: the job is
// gone or has no rate, or the owner left or is no longer on a variable salary.
// The server refuses it, so the client takes it off the form.
function unavailableText(row: ChangeRow, employees: PickerEmployee[], firm: string): string {
  const name = employees.find(employee => employee.id === row.employee_id)?.name || row.employee_name || row.label || 'This person';
  const what = row.kind === 'owner_pay' ? `${name}’s every-period pay` : `${row.wage_rate_label ? `The ${row.wage_rate_label} job` : 'The job'} for ${name}’s every-period hours`;
  return `${what} can’t be used now. Take this entry off, and tell ${firm} about ${row.kind === 'owner_pay' ? 'the pay' : 'any hours'} in “Notes for ${firm}” below.`;
}

// What was typed in an entry, as words for the notes, so taking it off drops nothing.
// Only the boxes on screen for its kind of hours count, never an older total kept behind them.
function typedInRow(row: ChangeRow, mode: HoursMode): string {
  const said = (value?: string): string => { const text = (value ?? '').trim(); return Number(text) === 0 ? '' : text; };
  const reg = said(row.regular_hours);
  const ot = said(row.overtime_hours);
  const hours = said(row.hours);
  const split = mode === 'split' && (row.regular_hours !== undefined || row.overtime_hours !== undefined);
  let typed = hours && `${hours} hours${mode === 'workweek' && row.workweek ? `, week ${row.workweek}` : ''}`;
  if (row.kind === 'owner_pay') typed = said(row.amount) && `$${said(row.amount)}`;
  else if (split) typed = [reg && `${reg} regular`, ot && `${ot} overtime`].filter(Boolean).join(' + ') + (reg || ot ? ' hours' : '');
  if (!typed || row.skipped || row.later) return '';
  const who = row.label || [row.employee_name, row.wage_rate_label].filter(Boolean).join(' · ');
  return `${who || 'Every-period entry'}: ${typed}`;
}

// An extra-hours row whose saved job isn't in the employee list now, or has no
// pay rate: why it can't be sent, and what to do instead. Never "reload": that
// brings the same job back.
function missingJobText(row: ChangeRow, employees: PickerEmployee[], firm: string): string {
  const person = employees.find(employee => employee.id === row.employee_id);
  const name = person?.name || row.employee_name || 'This person';
  const job = row.wage_rate_label ? `The ${row.wage_rate_label} job` : 'The job chosen before';
  const notes = `write the hours in “Notes for ${firm}” below`;
  if (!person || person.hourly === false) return `${name} ${person ? 'isn’t paid by the hour now' : 'isn’t on the employee list now'}. Remove this row and ${notes}.`;
  if (row.rate_source === 'regular' && person.wage_rates?.length) return `${name} now has a saved job. Choose the job these hours were worked in, or remove this row and ${notes}.`;
  if (person.regular_extra_hours_rate) return `Choose Regular pay rate for ${name}, or remove this row and ${notes}.`;
  if (!person.wage_rates?.length) return `${name} has no saved job to add hours to. Remove this row and ${notes}; if nothing else changed, answer No above.`;
  const noRate = person.wage_rates.find(rate => rate.id === row.employee_wage_rate_id);
  const rated = person.wage_rates.some(rate => rate.rate != null && rate.rate !== '');
  if (noRate) return `The ${noRate.label} job has no pay rate saved for ${name}. ${rated ? 'Choose another job, or remove' : 'Remove'} this row and ${notes}.`;
  return `${job} is no longer one of ${name}’s jobs. ${rated ? 'Choose one of their current jobs, or remove' : 'Remove'} this row and ${notes}.`;
}

// Only people paid by the hour get their time off added to the paycheck
// (PayrollSubmissions::PaidLeaveRate); for anyone else the firm decides what to pay.
function handledByFirm(person: PickerEmployee | undefined, firm: string): string | null {
  if (!person || (person.hourly !== false && !person.contractor)) return null;
  const why = person.contractor ? 'is a 1099 contractor' : 'is on a salary';
  return `${person.name} ${why}, so these hours don’t add pay to their check. You can still send them: ${firm} will handle this one.`;
}

// The pay rate beside an every-period extra-hours row: the job's rate now,
// and the last send's rate when it has changed since.
function StandingRate({ row, rate, before }: { row: ChangeRow; rate?: string; before?: string }): ReactElement {
  if (!rate) return <p className="text-sm text-neutral-600">Loading the pay rate…</p>;
  const moved = before != null && before !== '' && Number(before) !== Number(rate);
  return <p className="text-sm text-neutral-700">
    {row.wage_rate_label ? `${row.wage_rate_label} · ` : ''}{rateText(rate)}/hr
    {moved && <span className="font-semibold text-warning-800"> · changed since your last send (was {rateText(before)}/hr)</span>}
  </p>;
}

async function fileIdentity(file: File | null): Promise<unknown> {
  if (!file) return null;
  const bytes = await new Promise<ArrayBuffer>((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result as ArrayBuffer);
    reader.onerror = () => reject(new Error('Could not read the selected file. Choose it again.'));
    reader.readAsArrayBuffer(file);
  });
  const hash = await crypto.subtle.digest('SHA-256', new Uint8Array(bytes));
  return [file.name, file.size, Array.from(new Uint8Array(hash), byte => byte.toString(16).padStart(2, '0')).join('')];
}

// The portal's document upload accepts these; anything else is refused before sending.
const OTHER_FILE_EXTENSIONS = ['.pdf', '.png', '.jpg', '.jpeg', '.webp', '.txt', '.csv', '.doc', '.docx', '.xls', '.xlsx'];
const extensionOf = (name: string): string => (/\.[^.]+$/.exec(name)?.[0] || '').toLowerCase();
const sameFile = (a: File, b: File): boolean => a.name === b.name && a.size === b.size && a.lastModified === b.lastModified;
// The server's limits (PayrollSubmissions::FileSet): 10 files and 50 MB per
// send, 8 MB for each payroll source file, 25 MB for any other file.
const MAX_FILES = 10;
const MAX_TOTAL_BYTES = 50 * 1024 * 1024;
const MAX_SOURCE_BYTES = 8 * 1024 * 1024;
const MAX_OTHER_BYTES = 25 * 1024 * 1024;
// Said as letters: "an XLSX", "a PDF".
const article = (kind: string): string => (/^[AEFHILMNORSX]/.test(kind) ? 'an' : 'a');

function otherFileProblem(file: File): string | null {
  if (!OTHER_FILE_EXTENSIONS.includes(extensionOf(file.name))) return `${file.name} can't be sent. Use a PDF, a photo, Word, Excel or a text file.`;
  if (!file.size) return `${file.name} is empty. Choose the file again.`;
  if (file.size > MAX_OTHER_BYTES) return `${file.name} is larger than 25 MB. Choose a smaller file.`;
  return null;
}

function slotFileProblem(file: File, slot: PayrollIntakeFileSlot, templateOnly = false): string | null {
  // The hours workbook takes only this period's downloaded Excel template.
  const accept = (templateOnly ? ['.xlsx'] : slot.accept).map(ext => ext.toLowerCase());
  if (accept.length && !accept.includes(extensionOf(file.name))) {
    const kinds = accept.map(ext => ext.slice(1).toUpperCase());
    const listed = kinds.length > 1 ? `${kinds.slice(0, -1).join(', ')} or ${kinds[kinds.length - 1]}` : kinds[0];
    return `${file.name} can't be used here. Choose ${article(kinds[0])} ${listed} file.`;
  }
  if (!file.size) return `${file.name} is empty. Choose the file again.`;
  if (file.size > MAX_SOURCE_BYTES) return `${file.name} is larger than 8 MB. Choose a smaller file.`;
  return null;
}

// The server reports "name: must be one of: pdf, png, …"; say it the way the form does.
function plainFileMessage(message: string): string {
  const refused = /^(.+?): must be one of: .*$/.exec(message);
  return refused ? `${refused[1]} can't be sent. Use a PDF, a photo, Word, Excel or a text file.` : message;
}

function ChosenFile({ file, problems, onRemove, disabled }: { file: File; problems: string[]; onRemove: () => void; disabled?: boolean }): ReactElement {
  return <li data-chosen-file className="min-w-0 space-y-1">
    <div className={`inline-flex min-w-0 max-w-full items-center gap-2 rounded-xl py-1 pl-3 pr-1 text-sm ${problems.length ? 'bg-danger-50 text-danger-900' : 'bg-neutral-100 text-neutral-800'}`}>
      <Paperclip className="h-4 w-4 shrink-0" aria-hidden />
      {/* One line, so a long name never pushes what's below; the full name is in the title and on Remove. */}
      <span className="flex min-w-0 items-baseline" title={file.name}><span data-file-name className="truncate">{file.name}</span><span className="shrink-0 whitespace-pre text-neutral-600"> · {formatFileSize(file.size) || '0 B'}</span></span>
      <button type="button" onClick={onRemove} disabled={disabled} aria-label={`Remove ${file.name}`}
        className="flex h-11 w-11 shrink-0 items-center justify-center rounded-lg hover:bg-white/70 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500 disabled:opacity-50">
        <X className="h-4 w-4" aria-hidden />
      </button>
    </div>
    <FieldError messages={problems} />
  </li>;
}

/**
 * One file slot's picker. While a file from the last send is kept, the
 * browser's own "No file chosen" would say the opposite, so the button
 * and the kept file's name are ours; the native input stays for keyboard,
 * screen readers and tests. It stays mounted, hidden, while a chosen file is
 * shown in its place, so the file stays chosen.
 */
function SlotFileInput({ label, describedBy, accept, keptName, onFile, hidden }: {
  label: string; describedBy?: string; accept: string; keptName: string | null; onFile: (file: File | null) => void;
  /** A file is chosen and shown in its place: out of the Tab order, so focus stays on what people see. */
  hidden?: boolean;
}): ReactElement {
  const id = useId();
  return <div className={keptName ? 'relative flex flex-wrap items-center gap-3' : undefined}>
    <input id={id} aria-label={label} aria-describedby={describedBy} type="file" accept={accept} tabIndex={hidden ? -1 : undefined} onChange={e => onFile(e.target.files?.[0] || null)}
      className={keptName ? 'peer sr-only' : 'block w-full text-sm file:mr-3 file:min-h-11 file:rounded-md file:border file:border-neutral-300 file:bg-white file:px-3 file:font-medium'} />
    {keptName && <><label htmlFor={id} aria-hidden="true" className="inline-flex min-h-11 cursor-pointer items-center rounded-md border border-neutral-300 bg-white px-3 text-sm font-medium peer-focus-visible:ring-2 peer-focus-visible:ring-primary-300">
      Choose a different file
    </label>
    <span className="min-w-0 break-words text-sm text-neutral-700 [overflow-wrap:anywhere]">Kept: {keptName}</span></>}
  </div>;
}

/** A group of fields inside the form, not the fieldset that locks the whole form. */
const GROUP = 'fieldset:not([data-form-lock])';

function FieldError({ messages }: { messages?: string[] }): ReactElement | null {
  if (!messages?.length) return null;
  if (messages.length === 1) return <p role="alert" data-field-error className="mt-1 text-sm text-danger-700">{messages[0]}</p>;
  // A heading line plus one line per problem (the workbook check lists rows).
  const [first, ...rest] = messages;
  return <div role="alert" data-field-error className="mt-1 space-y-1 text-sm text-danger-700">
    <p className="font-medium">{first}</p>
    <ul className="list-disc space-y-1 pl-5 [overflow-wrap:anywhere]">{rest.map((message, index) => <li key={index}>{message}</li>)}</ul>
  </div>;
}

// Said beside the field a Replace opened on, until a new file is chosen there.
// The field names it in aria-describedby, so it is read out when Replace moves focus there.
function ReplacedNote({ id, name, chosen = false }: { id: string; name: string; chosen?: boolean }): ReactElement {
  return <p id={id} className="rounded-lg border border-primary-200 bg-primary-50 p-3 text-sm text-primary-950 [overflow-wrap:anywhere]">
    This replaces {name} once you send it.{chosen ? '' : ' Choose the new file.'}
  </p>;
}

/** The hours report's printed dates aren't this payday's. */
function HoursWarning({ text, ref }: { text: string; ref?: Ref<HTMLParagraphElement> }): ReactElement {
  return <p ref={ref} tabIndex={-1} role="status" className="scroll-mb-[calc(var(--send-bar,0px)+1rem)] break-words rounded-lg border border-warning-200 bg-warning-50 p-3 text-sm text-warning-950 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary-500">{text}</p>;
}

/** One press of Replace on a sent file. seq grows with every press, so pressing it again on the same file still opens it. */
export type ReplaceRequest = { role: string; documentId?: number; seq: number };

/** One press of Edit on a sent change: its place in what was sent last. seq grows with every press, as with Replace. */
export type EditRequest = { index: number; seq: number };

// The hours report whose printed dates the server can read before sending.
const HOURS_REPORT_ROLE = 'revel_payroll';

// replace: the latest Replace the client pressed. The form stays the same
// form, so files already chosen, notes and answers are kept; it moves to that
// file's field and leaves the old file out of what is sent.
// edit: the latest Edit pressed on a sent change; the form moves to that change.
export function SubmissionForm({ period, current, onSent, onCancel, replace, edit, onBusyChange }: {
  period: PeriodDetail; current?: SubmissionRevision; onSent: (detail: PeriodDetail, outcome: string, notices?: string[]) => void; onCancel?: () => void;
  replace?: ReplaceRequest;
  edit?: EditRequest;
  /** Told when the form locks and unlocks, so the page can hold its own controls (Replace) too. */
  onBusyChange?: (busy: boolean) => void;
}): ReactElement {
  const firm = useFirmName();
  const messageBlocked = useMessageFirmBlock();
  const { activeCompany } = useCompany();
  const clientManagesStaff = activeCompany?.employee_lifecycle_mode === 'client_managed';
  const Firm = sentenceStart(firm);
  const sentAt = current ? formatGuam(current.submitted_at) : '';
  const explicitDescriptor = period.intake_descriptor ?? null;
  const descriptor = explicitDescriptor ?? DEFAULT_MOSA_DESCRIPTOR;
  const kinds = changeKinds(explicitDescriptor?.key);
  const extraHoursConfig = resolveExtraHoursConfig(period, descriptor);
  const singleWorkweek = extraHoursConfig.mode === 'workweek' && extraHoursConfig.workweeks.length === 1;
  const portalSlots = descriptor.files.filter((slot): slot is PayrollIntakeFileSlot & { portal_role: string } => Boolean(slot.portal_role));
  const linkableSlot = portalSlots.find(slot => slot.supports_link) || null;
  // The portal takes only this period's downloaded hours workbook (Excel).
  const templateOnly = descriptor.key === 'cornerstone_workbook';
  const linkableRole = linkableSlot?.portal_role || 'changes_workbook';
  const [employees, setEmployees] = useState<PickerEmployee[]>([]);
  const [employeeState, setEmployeeState] = useState<'loading' | 'ready' | 'error'>('loading');
  const [slotFiles, setSlotFiles] = useState<Record<string, File | null>>({});
  const [attachments, setAttachments] = useState<File[]>([]);
  const [excelSupporting, setExcelSupporting] = useState(false);
  const carryable = current?.documents.filter(d => d.document && (d.role === 'attachment' || portalSlots.some(slot => slot.portal_role === d.role))) || [];
  // Sent files the client pressed Replace on, oldest first.
  const [replacedIds, setReplacedIds] = useState<number[]>([]);
  const [keep, setKeep] = useState<number[]>(carryable.map(d => d.document!.id));
  // Ticking Keep takes a file out of the replaced ones for good: unticking it
  // later doesn't bring back "Replace <file>".
  const replacedDocs = replacedIds.flatMap(id => keep.includes(id) ? [] : carryable.filter(d => d.document?.id === id));
  const replacedFor = (role: string) => replacedDocs.find(d => d.role === role);
  const replacedAttachments = replacedDocs.filter(d => d.role === 'attachment');
  // "Anything else changed?" An update starts from what was sent last time; a first send asks.
  const [anythingElse, setAnythingElse] = useState<'yes' | 'no' | null>(current ? (current.no_changes ? 'no' : 'yes') : null);
  const noChanges = anythingElse === 'no';
  const [askAnythingElse, setAskAnythingElse] = useState(false);
  const anythingElseRef = useRef<HTMLFieldSetElement>(null);
  const [hoursCheck, setHoursCheck] = useState<{ file: File; result: HoursReportCheck } | null>(null);
  const [rows, setRows] = useState<DraftRow[]>(() => {
    const defaults = (period.standing_changes || []).filter(row => !row.availability_error);
    const previous = (current?.changes || []).filter(row => !row.availability_error);
    return [...defaults.map(row => ({ ...previous.find(item => sameEntry(item, row)), ...row })),
      // Configured answers carry forward only through currently available fields.
      ...previous.filter(row => !row.standing_change_id)]
      .map(row => ({ ...row, skipped: row.allow_none === false ? undefined : row.skipped, key: crypto.randomUUID() }));
  });
  // Each change as it came from the last send, to tell it from one typed now.
  const [carriedRows] = useState(() => new Map(rows.map(row => [row.key, rowContent(row)])));
  const [oneOffKeys] = useState(() => rows.filter(row => !row.standing_change_id).map(row => row.key));
  // The row on the form for a change in what was sent, unless it was taken off since.
  const rowSentAt = (index: number): DraftRow | undefined => {
    const line = current?.changes[index];
    if (!line) return undefined;
    if (line.standing_change_id) return rows.find(row => sameEntry(row, line));
    const key = oneOffKeys[current!.changes.slice(0, index).filter(row => !row.standing_change_id && !row.availability_error).length];
    return rows.find(row => row.key === key);
  };
  const [raiseJump, setRaiseJump] = useState<RaiseJump>();
  const loans = useClientLoans();
  const [workbookChoice, setWorkbookChoice] = useState<'attach' | 'link' | 'none' | ''>(
    // A first send starts on Attach, so the file button is there at once.
    current?.workbook_choice || (current?.documents.some(d => d.role === linkableRole) ? 'attach' : current?.changes_link_url ? 'link' : current ? '' : 'attach')
  );
  const [link, setLink] = useState(current?.changes_link_url || '');
  const [notes, setNotes] = useState(current?.notes || '');
  const notesOnlyHint = notes.trim() !== '' && anythingElse !== 'no' && !rows.some(row => !row.skipped && !row.later && !blankRaise(row));
  const [busy, setBusy] = useState(false);
  const [details, setDetails] = useState<Record<string, string[]>>({});
  // Which change each problem in details is about, by its key there. One about
  // the whole list has none, and goes with any edit to the changes.
  const [problemRows, setProblemRows] = useState<Record<string, string>>({});
  // What's wrong with each raise, by its row, shown beside that person.
  const [raiseErrors, setRaiseErrors] = useState<Record<string, string[]>>({});
  // Remounts a file input so a removed file can be chosen again.
  const [inputKeys, setInputKeys] = useState<Record<string, number>>({});
  const { notify, dismiss } = useFeedback();
  const retry = useRef<{ identity: string; key: string } | null>(null);
  const formRef = useRef<HTMLFormElement>(null);
  const hoursWarningRef = useRef<HTMLParagraphElement>(null);
  // The Send bar's real height: larger text or a wrapped line makes it taller.
  const barRef = useCallback((bar: HTMLDivElement | null) => {
    const form = formRef.current ?? bar?.closest('form');
    if (!bar || !form || typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(() => form.style.setProperty('--send-bar', `${Math.ceil(bar.getBoundingClientRect().height)}px`));
    observer.observe(bar, { box: 'border-box' });
    return () => { observer.disconnect(); form.style.removeProperty('--send-bar'); };
  }, []);
  // The press that locked the form, and the latest press.
  const sending = useRef<object | null>(null);
  const press = useRef<object | null>(null);
  const sendingStatusRef = useRef<HTMLParagraphElement>(null);
  const focusBeforeSend = useRef<HTMLElement | null>(null);
  // The form's last error toast, withdrawn once a file it describes is removed.
  const lastError = useRef<string | null>(null);
  // After a blocked send, bring the first problem into view; after a Remove, keep focus nearby.
  const [focusRequest, setFocusRequest] = useState<{ kind: 'problem' } | { kind: 'input'; label: string; scroll?: boolean } | { kind: 'remove'; label: string } | { kind: 'question' } | { kind: 'notes' } | { kind: 'entry'; key: string } | { kind: 'row'; key: string } | { kind: 'heading' } | null>(null);
  const reportError = useCallback((message: string): void => {
    lastError.current = message;
    notify({ tone: 'error', message });
  }, [notify]);
  const withdrawError = (): void => {
    if (lastError.current) dismiss({ tone: 'error', message: lastError.current });
    lastError.current = null;
  };
  const onBusyChangeRef = useRef(onBusyChange);
  onBusyChangeRef.current = onBusyChange;
  useEffect(() => { onBusyChangeRef.current?.(busy); }, [busy]);
  useEffect(() => () => onBusyChangeRef.current?.(false), []);
  // Unlocked with focus still on the status line: back to where it was, or to Send.
  useEffect(() => {
    if (busy || document.activeElement !== sendingStatusRef.current) return;
    const back = focusBeforeSend.current;
    (back?.isConnected && !back.matches(':disabled') ? back : formRef.current?.querySelector<HTMLElement>('button[type="submit"]'))?.focus({ preventScroll: true });
  }, [busy]);
  useEffect(() => {
    const form = formRef.current;
    if (busy || !focusRequest || !form) return;
    if (focusRequest.kind === 'input') {
      const input = Array.from(form.querySelectorAll<HTMLInputElement>('input[type="file"]')).find(item => item.getAttribute('aria-label') === focusRequest.label);
      // A slot that already has a new file shows it in the picker's place: go to its Remove button.
      const shown = input?.tabIndex === -1
        ? Array.from(form.querySelectorAll<HTMLUListElement>('ul[data-chosen-for]')).find(list => list.dataset.chosenFor === focusRequest.label)?.querySelector<HTMLButtonElement>('button')
        : input;
      if (focusRequest.scroll) input?.closest(GROUP)?.scrollIntoView?.({ block: 'center' });
      shown?.focus({ preventScroll: focusRequest.scroll });
    } else if (focusRequest.kind === 'remove') {
      // The chosen file takes the picker's place, so focus goes to its Remove button.
      Array.from(form.querySelectorAll<HTMLUListElement>('ul[data-chosen-for]')).find(list => list.dataset.chosenFor === focusRequest.label)
        ?.querySelector<HTMLButtonElement>('button')?.focus({ preventScroll: true });
    } else if (focusRequest.kind === 'entry') {
      const button = form.querySelector<HTMLButtonElement>(`button[data-take-off="${focusRequest.key}"]`);
      button?.scrollIntoView?.({ block: 'center' });
      button?.focus({ preventScroll: true });
    } else if (focusRequest.kind === 'row') {
      // The first box of a change just added, or of the one Edit was pressed on.
      const row = form.querySelector<HTMLElement>(`[data-change-row="${focusRequest.key}"]`);
      row?.scrollIntoView?.({ block: 'center' });
      row?.querySelector<HTMLElement>('input:not(:disabled), select:not(:disabled)')?.focus({ preventScroll: true });
    } else if (focusRequest.kind === 'heading') {
      const heading = form.querySelector<HTMLElement>('#send-files-title');
      heading?.scrollIntoView?.({ block: 'start' });
      heading?.focus({ preventScroll: true });
    } else if (focusRequest.kind === 'notes') {
      const field = form.querySelector<HTMLTextAreaElement>('textarea[data-firm-notes]');
      field?.scrollIntoView?.({ block: 'center' });
      field?.focus({ preventScroll: true });
    } else if (focusRequest.kind === 'question') {
      // After the prompt is on screen, so a screen reader reads it with the question.
      anythingElseRef.current?.scrollIntoView?.({ block: 'center' });
      anythingElseRef.current?.querySelector<HTMLInputElement>('input[type="radio"]')?.focus({ preventScroll: true });
    } else {
      const problem = form.querySelector<HTMLElement>('[data-field-error]');
      if (problem) {
        const focusable = 'input:not(:disabled), select:not(:disabled), textarea:not(:disabled)';
        // A chosen file's problem goes to its Remove button (the picker is hidden
        // while a file is chosen), and a raise's to that person's pay box; otherwise the field in the same group, or the
        // field just before the message (notes, changes).
        const field = problem.closest('[data-chosen-file]')?.querySelector<HTMLElement>('button')
          ?? problem.closest('[data-raise]')?.querySelector<HTMLElement>(focusable)
          ?? problem.closest(GROUP)?.querySelector<HTMLElement>(focusable)
          ?? problem.previousElementSibling?.querySelector<HTMLElement>(focusable)
          ?? (problem.previousElementSibling?.matches(focusable) ? problem.previousElementSibling as HTMLElement : null);
        problem.scrollIntoView?.({ block: 'center' });
        if (field) field.focus({ preventScroll: true });
        else {
          problem.tabIndex = -1;
          problem.focus({ preventScroll: true });
        }
      }
    }
    // Clear only the request just handled: a Remove clicked before this ran has already queued a newer one.
    setFocusRequest(latest => latest === focusRequest ? null : latest);
  }, [focusRequest, busy]);
  // Validation that stops a send: the message shows by its field, the toast says nothing was sent.
  const block = (problems: Record<string, string[]>, rowKey?: string): void => {
    setDetails(problems);
    setProblemRows(rowKey ? { changes: rowKey } : {});
    reportError(`Your files were not sent. ${Object.values(problems)[0][0]}.`.replace(/\.\.$/, '.'));
    setFocusRequest({ kind: 'problem' });
  };

  // What the last send said for an every-period row, to show a rate that moved since.
  const sentBefore = (row: ChangeRow): ChangeRow | undefined => current?.changes.find(sent => sent.standing_change_id === row.standing_change_id && sent.kind === row.kind);
  // Only the newest request counts: a slow earlier one must not bring an old list back.
  const employeeRequest = useRef(0);
  const loadEmployees = useCallback(async (): Promise<void> => {
    const request = ++employeeRequest.current;
    setEmployeeState('loading');
    try {
      const list = await clientPayrollSubmissionsApi.employees(period.end_date || undefined);
      if (request !== employeeRequest.current) return;
      setEmployees(list);
      setEmployeeState('ready');
    } catch {
      if (request === employeeRequest.current) setEmployeeState('error');
    }
  }, [period.end_date]);
  useEffect(() => { void loadEmployees(); }, [loadEmployees]);

  // Each Replace: leave that sent file out and move to its field. Nothing
  // else in the form changes.
  const replaceSeq = replace?.seq;
  useEffect(() => {
    if (!replace) return;
    const id = replace.documentId;
    if (id != null) {
      setKeep(list => list.filter(item => item !== id));
      setReplacedIds(list => list.includes(id) ? list : [...list, id]);
    }
    if (replace.role === linkableRole) setWorkbookChoice('attach');
    const slot = portalSlots.find(item => item.portal_role === replace.role);
    setFocusRequest({ kind: 'input', label: slot ? slot.portal_label || slot.label : 'Other files', scroll: true });
    // Once per press; the request's other fields come with its seq.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [replaceSeq]);

  // Each Edit: the row it's about, with the changes showing.
  const editSeq = edit?.seq;
  useEffect(() => {
    if (!edit) return;
    const row = rowSentAt(edit.index);
    if (row && !row.standing_change_id) setAnythingElse('yes');
    if (row?.kind === 'wage_change') setRaiseJump(last => ({ key: row.key, seq: (last?.seq || 0) + 1 }));
    else setFocusRequest(row ? { kind: 'row', key: row.key } : { kind: 'heading' });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [editSeq]);
  // "Send an update" opens the form below the button: go to it.
  useEffect(() => {
    if (current && !replace && !edit) setFocusRequest({ kind: 'heading' });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  // Before sending, the server reads the dates printed in the hours report
  // (not its file name) and the form warns when they aren't this payday's.
  // A file the form already refused isn't sent anywhere, the check included.
  const hoursSlot = portalSlots.find(slot => slot.portal_role === HOURS_REPORT_ROLE);
  const chosenReport = descriptor.key === 'mosa_revel' && hoursSlot ? slotFiles[HOURS_REPORT_ROLE] || null : null;
  const hoursReport = chosenReport && hoursSlot && !slotFileProblem(chosenReport, hoursSlot, templateOnly) ? chosenReport : null;
  useEffect(() => {
    if (!hoursReport) { setHoursCheck(null); return; }
    let live = true;
    clientPayrollSubmissionsApi.checkHoursReport(period.ref, hoursReport)
      .then(response => { if (live) setHoursCheck({ file: hoursReport, result: response.data }); })
      // A failed check says nothing; the send still goes through its own checks.
      .catch(() => { if (live) setHoursCheck(null); });
    return () => { live = false; };
  }, [hoursReport, period.ref]);
  const hoursWarning = hoursReport && hoursCheck?.file === hoursReport && hoursCheck.result.matches === false && hoursCheck.result.start_date && hoursCheck.result.end_date
    ? `The hours report you chose (${hoursReport.name}) is for ${formatDateRange(hoursCheck.result.start_date, hoursCheck.result.end_date)}, but ${period.pay_date ? `the ${formatDate(period.pay_date)} payday` : 'this payday'} is for ${formatDateRange(period.start_date, period.end_date)}. Check that you chose the right report. You can still send it.`
    : null;

  const setSlotFile = (portalRole: string, file: File | null): void => {
    setSlotFiles(currentFiles => ({ ...currentFiles, [portalRole]: file }));
    // A new or removed file retires the last send's problems with that file,
    // and the count and size limits, which cover the whole set.
    setDetails(current => Object.fromEntries(Object.entries(current).filter(([key]) => key !== portalRole && key !== 'files')));
  };
  const chooseSlotFile = (portalRole: string, label: string, file: File | null): void => {
    setSlotFile(portalRole, file);
    if (file) setFocusRequest({ kind: 'remove', label });
  };
  const removeSlotFile = (portalRole: string, label: string): void => {
    setSlotFile(portalRole, null);
    setInputKeys(keys => ({ ...keys, [portalRole]: (keys[portalRole] || 0) + 1 }));
    withdrawError();
    setFocusRequest({ kind: 'input', label });
  };
  const addAttachments = (files: File[]): void => {
    const fresh = files.filter(file => !attachments.some(item => sameFile(item, file)));
    // Problems are matched to "Other files" by name, so two different files can't share one.
    const duplicate = fresh.find((file, index) => attachments.some(item => item.name === file.name) || fresh.findIndex(other => other.name === file.name) !== index);
    if (duplicate) reportError(`A file named ${duplicate.name} is already attached. Rename one of them, or remove the first, then add it again.`);
    const accepted = fresh.filter(file => file !== duplicate && !attachments.some(item => item.name === file.name));
    setAttachments(list => [...list, ...accepted.filter((file, index) => accepted.findIndex(other => other.name === file.name) === index)]);
    setExcelSupporting(false);
  };
  const removeAttachment = (file: File, refocus = true): void => {
    setAttachments(list => list.filter(item => item !== file));
    setDetails(current => {
      const remaining = (current.attachment || []).filter(message => !message.startsWith(`${file.name}:`));
      // Count and size limits cover the whole set, so removing a file settles them.
      const rest = Object.fromEntries(Object.entries(current).filter(([key]) => key !== 'attachment' && key !== 'files'));
      return remaining.length ? { ...rest, attachment: remaining } : rest;
    });
    if (refocus) {
      withdrawError();
      setFocusRequest({ kind: 'input', label: 'Other files' });
    }
  };
  const attachmentProblems = (file: File): string[] => {
    const local = otherFileProblem(file);
    if (local) return [local];
    return (details.attachment || []).filter(message => message.startsWith(`${file.name}:`)).map(plainFileMessage);
  };
  const keptDocumentFor = (portalRole: string) => carryable.find(d => d.role === portalRole && keep.includes(d.document!.id));
  const isPortalSlotRequired = (slot: PayrollIntakeFileSlot & { portal_role: string }): boolean => (
    slot.portal_role === 'revel_payroll' || (slot.required_by_default && !slot.waivable)
  );
  const workbook = linkableSlot ? (slotFiles[linkableRole] || null) : null;
  const chosenFiles = [
    ...portalSlots.flatMap(slot => {
      const file = slot.portal_role === linkableSlot?.portal_role && workbookChoice !== 'attach' ? null : slotFiles[slot.portal_role];
      return file ? [file] : [];
    }),
    ...attachments,
  ];
  const setProblems = [
    chosenFiles.length > MAX_FILES ? `Send no more than ${MAX_FILES} files at a time. Remove ${chosenFiles.length - MAX_FILES} and add the rest in a message.` : null,
    chosenFiles.reduce((total, file) => total + file.size, 0) > MAX_TOTAL_BYTES ? 'These files total more than 50 MB. Remove some and add the rest in a message.' : null,
  ].filter((message): message is string => Boolean(message));
  const hasNewWorkbook = Boolean(linkableSlot && workbookChoice === 'attach' && workbook);
  const keptWorkbook = linkableSlot ? keptDocumentFor(linkableRole) : undefined;
  // A change being fixed takes its own problem away; Send checks everything again.
  const clearProblem = (...rowKeys: string[]): void => {
    const settled = Object.keys(details).filter(key => isChangeProblem(key) && (!problemRows[key] || rowKeys.includes(problemRows[key])));
    if (!settled.length) return;
    const left = Object.fromEntries(Object.entries(details).filter(([key]) => !settled.includes(key)));
    setDetails(left);
    if (!Object.keys(left).length && !Object.keys(raiseErrors).length) withdrawError();
  };
  const update = (key: string, patch: Partial<ChangeRow>): void => {
    clearProblem(key);
    setRows(list => list.map(row => row.key === key ? { ...row, ...patch } : row));
  };
  const answerAnythingElse = (answer: 'yes' | 'no'): void => {
    // No hides the one-off changes, so their problems go with them.
    clearProblem(...(answer === 'no' ? rows.filter(row => !row.standing_change_id).map(row => row.key) : []));
    setAnythingElse(answer);
  };
  const raises = rows.filter(row => row.kind === 'wage_change');
  // Changing or removing one raise can settle another's "already on the list".
  const raiseProblemNow = (row: DraftRow): string | null => raiseProblem(row, raises.slice(0, raises.indexOf(row)).filter(other => !blankRaise(other)), employees, carriedRows.get(row.key) === rowContent(row));
  const updateRaise = (key: string, patch: Partial<ChangeRow>): void => { setRaiseErrors({}); update(key, patch); };
  const refuseRaises = (problems: Record<string, string[]>): void => {
    setRaiseErrors(problems);
    const count = Object.keys(problems).length;
    reportError(`Your files were not sent. ${count === 1 ? 'Check the raise marked' : `Check the ${count} raises marked`} in the list, then send again.`);
    setFocusRequest({ kind: 'problem' });
  };
  const extraHoursModeForRow = (row: ChangeRow): HoursMode => {
    const selectedEmployee = employees.find(employee => employee.id === row.employee_id);
    return hoursMode(row.contractor || selectedEmployee?.contractor, extraHoursConfig);
  };
  // An every-period row that can't be used now, by the current list. The server refuses
  // it, even as None this period, but doesn't need it: a fresh form leaves it out too.
  const unavailable = (row: ChangeRow): boolean => {
    if (employeeState !== 'ready') return false;
    if (row.kind === 'extra_hours') return !shownRate({ ...row, skipped: false, later: undefined }, employees);
    const person = employees.find(employee => employee.id === row.employee_id);
    return row.kind === 'owner_pay' && (!person || person.variable_salary === false);
  };
  // Anything typed in it goes to the notes, where the client is taken next.
  const takeOff = (row: DraftRow): void => {
    const typed = typedInRow(row, extraHoursModeForRow(row));
    setRows(list => list.filter(item => item.key !== row.key));
    if (typed) setNotes(text => [text.trimEnd(), typed].filter(Boolean).join('\n'));
    clearProblem(row.key);
    setFocusRequest({ kind: 'notes' });
  };
  // Extra hours for someone with one job (or only their regular rate) start on
  // it; the box still shows the rate, and the server checks it on sending.
  // Send looks again (autoPicked), in case the person's jobs changed since.
  const onlyJob = (row: DraftRow, employeeId?: number): Partial<DraftRow> => row.kind === 'extra_hours' ? onlyChoice(employees, employeeId) : {};
  const autoPicked = useRef(new Set<string>());
  // Send couldn't look at the list again: nothing goes until it can.
  const [recheckFailed, setRecheckFailed] = useState<string | null>(null);
  const recheckRef = useRef<HTMLDivElement>(null);
  useEffect(() => { if (recheckFailed) recheckRef.current?.scrollIntoView?.({ block: 'center' }); }, [recheckFailed]);
  const employeeSelect = (row: DraftRow, label: string): ReactElement => (
    <Select label={label} value={row.employee_id ? String(row.employee_id) : ''} disabled={!!row.standing_change_id} onChange={e => {
      const employeeId = e.target.value ? Number(e.target.value) : undefined;
      const pick = onlyJob(row, employeeId);
      if (Object.keys(pick).length) autoPicked.current.add(row.key); else autoPicked.current.delete(row.key);
      update(row.key, { employee_id: employeeId, employee_wage_rate_id: undefined, rate_source: undefined, wage_rate_label: undefined, ...pick });
    }}>
      <option value="">{employeeState === 'loading' && !employees.length ? 'Loading employees…' : 'Choose employee'}</option>
      {employees.filter(employee => row.kind === 'owner_pay' ? employee.variable_salary !== false : row.kind === 'extra_hours' ? employee.hourly !== false : true).map(employee => <option key={employee.id} value={employee.id}>{employee.name}</option>)}
    </Select>
  );

  // One press opens the row with its first box ready.
  const addRow = (kind: ChangeKind): void => {
    const row = blankRow(kind);
    clearProblem();
    setRows(list => [...list, row]);
    setFocusRequest({ kind: 'row', key: row.key });
  };
  // Raises have their own list, and Owner pay is only for someone whose pay is set each payday.
  const everyPayday = rows.filter(row => row.standing_change_id).map(row => row.label || row.employee_name).filter(Boolean);
  const addable = kinds.filter(({ kind }) => kind !== 'wage_change' && (kind !== 'owner_pay' || employeeState !== 'ready' || employees.some(employee => employee.variable_salary !== false)));

  // The detail keys the form shows beside a field.
  const rendersInline = (key: string): boolean => {
    if (portalSlots.some(slot => slot.portal_role === key)) return key !== linkableSlot?.portal_role || workbookChoice === 'attach';
    if (key === 'workbook_choice') return Boolean(linkableSlot);
    if (key === 'changes_link_url') return Boolean(linkableSlot) && workbookChoice === 'link';
    return key.startsWith('changes') || ['notes', 'attachment', 'files', 'keep_document_ids'].includes(key);
  };

  // Why a file sent last time won't go again, or null when it stays as sent.
  const dropReason = (doc: (typeof carryable)[number]): string | null => {
    const id = doc.document!.id;
    if (linkableSlot && doc.role === linkableRole) {
      if (workbookChoice === 'link') return 'you chose Send a link instead';
      if (workbookChoice === 'none') return `you chose ${linkableSlot.waivable || 'No tips or loans this period'}`;
      if (workbook) return 'the new file you chose replaces it';
      if (workbookChoice !== 'attach') return 'choose Attach the Excel file below to keep it';
    } else if (doc.role !== linkableSlot?.portal_role && slotFiles[doc.role]) return 'the new file you chose replaces it';
    if (!keep.includes(id)) return replacedIds.includes(id) ? 'choose its replacement below' : 'you chose not to send it again';
    return null;
  };
  // Every file in what was sent that won't go again, including files this form
  // can't carry (from an earlier version of the form, or no longer stored).
  const dropped = (current?.documents || []).flatMap((doc): { doc: SubmissionDocument; reason: string | null }[] => {
    if (!carryable.includes(doc)) return [{ doc, reason: null }];
    const reason = dropReason(doc);
    return reason ? [{ doc, reason }] : [];
  });

  // While the form waits for an answer, the whole form is locked (one
  // disabled fieldset), so what's sent is what's on screen. Focus waits on the
  // status line, then goes back to where it was, or to a problem.
  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (sending.current) return;
    const token = {};
    press.current = token;
    const active = document.activeElement;
    focusBeforeSend.current = active instanceof HTMLElement && formRef.current?.contains(active) ? active : null;
    try { await send(); } finally {
      // Only the press that locked the form unlocks it.
      if (sending.current === token) { sending.current = null; setBusy(false); }
    }
  };
  // Called before the first wait (the job re-check or the send itself); a send
  // the form blocks at once never locks.
  const lock = (): void => {
    sending.current = press.current;
    flushSync(() => setBusy(true));
    if (focusBeforeSend.current) sendingStatusRef.current?.focus({ preventScroll: true });
  };
  const send = async (): Promise<void> => {
    setRecheckFailed(null);
    const fileProblems = [
      ...portalSlots.flatMap(slot => {
        const file = slot.portal_role === linkableSlot?.portal_role && workbookChoice !== 'attach' ? null : slotFiles[slot.portal_role];
        return file ? [slotFileProblem(file, slot, templateOnly)] : [];
      }),
      ...attachments.map(otherFileProblem),
    ].filter(Boolean);
    if (fileProblems.length || setProblems.length) {
      reportError(fileProblems.length === 1 && !setProblems.length ? `${fileProblems[0]} Remove it or choose another file, then send again.`
        : setProblems.length && !fileProblems.length ? setProblems[0]
          : 'Some files can\'t be sent. Remove them or choose other files, then send again.');
      setFocusRequest({ kind: 'problem' });
      return;
    }
    setDetails({});
    setRaiseErrors({});
    for (const slot of portalSlots) {
      if (slot.portal_role === linkableSlot?.portal_role) continue;
      if (isPortalSlotRequired(slot) && !slotFiles[slot.portal_role] && !keptDocumentFor(slot.portal_role)) {
        const message = slot.portal_role === 'revel_payroll'
          ? 'Attach the Revel payroll PDF'
          : `Attach the ${slot.portal_label || slot.label}`;
        block({ [slot.portal_role]: [message] });
        return;
      }
    }
    if (linkableSlot) {
      if (!workbookChoice) { block({ workbook_choice: ['Choose: attach the Excel file, send a link, or no tips or loans this period'] }); return; }
      if (workbookChoice === 'attach' && !workbook && !keptWorkbook) {
        const message = linkableRole === 'changes_workbook'
          ? 'Attach the tips & loans Excel file'
          : `Attach the ${linkableSlot.portal_label || linkableSlot.label}`;
        block({ [linkableRole]: [message] });
        return;
      }
      if (workbookChoice === 'link') {
        try { const url = new URL(link.trim()); if (url.protocol !== 'https:' || !url.hostname || link.trim().length > 2000) throw new Error(); }
        catch { block({ changes_link_url: ['Enter a full https:// link'] }); return; }
      }
    }
    if (!anythingElse) {
      // Not an error: the question just needs an answer before sending.
      setAskAnythingElse(true);
      setFocusRequest({ kind: 'question' });
      return;
    }
    if (!noChanges && !rows.some(row => !row.skipped && !row.later && !blankRaise(row))) { block({ changes: ['Add what changed, or answer No to “Anything else changed?”'] }); return; }
    // Answering No hides the changes below it but keeps them; never drop one that has something typed in it.
    // Changes carried from the last send, untouched, are what No takes back.
    // A row counts as filled once anything in it differs from how it started:
    // a carried row from the last send, a new one from a blank row of its kind.
    const touched = (row: DraftRow): boolean => blankRaise(row) ? false : rowContent(row) !== (carriedRows.get(row.key) ?? rowContent(blankRow(row.kind)));
    if (noChanges && raises.some(touched)) {
      block({ changes: ['You answered No to “Anything else changed?”, but there’s a raise on the list. Answer Yes to send it, or remove it'] });
      return;
    }
    const filled = rows.filter(row => !row.standing_change_id && row.kind !== 'wage_change').findIndex(touched);
    if (noChanges && filled >= 0) {
      block({ changes: [`You answered No to “Anything else changed?”, but change ${filled + 1} is filled in. Answer Yes to send it, or remove it`] });
      return;
    }
    if (linkableSlot && !hasNewWorkbook && attachments.some(file => /\.xlsx?$/i.test(file.name)) && !excelSupporting) { block({ attachment: ['Use the Excel file as the tips & loans Excel file or confirm it is supporting material.'] }); return; }
    const sentWorkbook = linkableSlot && workbookChoice === 'attach' ? workbook : null;
    const sentLink = linkableSlot && workbookChoice === 'link' ? link.trim() : '';
    const keepIds = keep.filter(id => {
      const doc = carryable.find(d => d.document?.id === id);
      return Boolean(doc) && !dropReason(doc!);
    });
    const hasExtraHoursInput = (row: ChangeRow): boolean => Boolean(row.hours || row.regular_hours || row.overtime_hours);
    const activeRows = rows.filter(row => !blankRaise(row) && (!noChanges || row.standing_change_id) && (!row.standing_change_id || row.required || row.skipped || row.later || row.amount || hasExtraHoursInput(row)));
    // Said before "complete each entry": an entry that can't be used has its own way out.
    const stuck = activeRows.find(row => row.standing_change_id && unavailable(row));
    if (stuck) {
      block({ changes: [unavailableText(stuck, employees, firm)] }, stuck.key);
      setFocusRequest({ kind: 'entry', key: stuck.key });
      return;
    }
    const unanswered = rows.find(row => row.standing_change_id && ((row.skipped && row.allow_none === false) || (row.required && !row.skipped && !row.later && !row.amount && !hasExtraHoursInput(row))));
    if (unanswered) { block({ changes: ['Complete each required payroll entry, choose I’ll send this later, or choose None this period where allowed.'] }, unanswered.key); return; }
    const asked = activeRows.filter(row => row.kind === 'wage_change');
    const wrongRaises = Object.fromEntries(asked.flatMap((row, index) => {
      const problem = raiseProblem(row, asked.slice(0, index), employees, carriedRows.get(row.key) === rowContent(row));
      return problem ? [[row.key, [problem]]] : [];
    }));
    if (Object.keys(wrongRaises).length) { refuseRaises(wrongRaises); return; }
    const changes = activeRows.map((typed) => {
      const row = typed.kind === 'wage_change' ? { ...typed, new_wage: cleanPay(typed.new_wage) } : typed;
      const fields = rowFields(row, row.kind === 'extra_hours' ? extraHoursModeForRow(row) : undefined, singleWorkweek);
      const shown = shownRate(row, employees);
      return shown ? { ...fields, shown_rate: shown } : fields;
    });
    const invalidRow = activeRows.find(row => incompleteEntry(row, extraHoursModeForRow(row), singleWorkweek));
    if (invalidRow) {
      const message = invalidRow.kind === 'extra_hours' && extraHoursModeForRow(invalidRow) === 'split'
        ? 'Choose an employee and a pay rate, and enter regular hours and/or overtime hours (at least one greater than zero).'
        : invalidRow.kind === 'extra_hours' && extraHoursModeForRow(invalidRow) === 'workweek'
          ? 'Choose an employee, a pay rate and a workweek, and enter hours greater than zero (up to 168 per week).'
          : 'Choose an employee and enter a positive amount or hours, with a pay rate for hours worked. Choose None this period or I’ll send this later for an entry you can’t fill in now.';
      block({ changes: [message] }, invalidRow.key);
      return;
    }
    // Hours go only with the rate the client sees, so Send waits for the people list.
    const hourRows = activeRows.filter(row => row.kind === 'extra_hours' && !row.skipped && !row.later);
    if (hourRows.length && employeeState !== 'ready') {
      block({ changes: [employeeState === 'loading'
        ? 'The pay rates are still loading. Wait a moment, then send'
        : 'The employee list did not load, so the pay rates can’t be shown. Press Try again, then send'] });
      return;
    }
    // A job the form picked by itself goes only if it's still the person's only
    // one: look at the list again, and ask when there's now a choice to make.
    const picked = hourRows.filter(row => autoPicked.current.has(row.key));
    if (picked.length) {
      lock();
      const fresh = await clientPayrollSubmissionsApi.employees(period.end_date || undefined).catch(() => null);
      if (!fresh) {
        setRecheckFailed(employees.find(employee => employee.id === picked[0].employee_id)?.name || 'this person');
        return;
      }
      employeeRequest.current += 1;
      setEmployees(fresh);
      const moved = picked.filter(row => {
        const pick = onlyChoice(fresh, row.employee_id);
        return pick.employee_wage_rate_id !== row.employee_wage_rate_id || pick.rate_source !== row.rate_source;
      });
      if (moved.length) {
        moved.forEach(row => autoPicked.current.delete(row.key));
        setRows(list => list.map(row => moved.some(item => item.key === row.key)
          ? { ...row, employee_wage_rate_id: undefined, rate_source: undefined, wage_rate_label: undefined } : row));
        const name = fresh.find(employee => employee.id === moved[0].employee_id)?.name || 'this person';
        block({ changes: [`${name}’s jobs or pay rates changed since you chose them. Choose which job (and pay rate) their extra hours are for, then send again.`] }, moved[0].key);
        return;
      }
    }
    // A row whose saved job is gone has no rate to show, so it isn't sent at one the client didn't see.
    const unrated = hourRows.find(row => !shownRate(row, employees));
    if (unrated) {
      block({ changes: [missingJobText(unrated, employees, firm)] }, unrated.key);
      return;
    }
    lock();
    try {
      const slotIdentities = await Promise.all(portalSlots.map(async (slot) => [
        slot.portal_role,
        await fileIdentity(slot.portal_role === linkableSlot?.portal_role ? sentWorkbook : (slotFiles[slot.portal_role] || null)),
      ]));
      const identity = JSON.stringify([descriptor.key, slotIdentities, await Promise.all(attachments.map(fileIdentity)), keepIds, linkableSlot ? workbookChoice : null, excelSupporting, noChanges, changes, sentLink, notes, current?.revision]);
      if (retry.current?.identity !== identity) retry.current = { identity, key: crypto.randomUUID() };
      const form = new FormData();
      form.append('intake_source_type', descriptor.key);
      portalSlots.forEach((slot) => {
        const chosen = slot.portal_role === linkableSlot?.portal_role ? sentWorkbook : (slotFiles[slot.portal_role] || null);
        if (chosen) form.append(slot.portal_role, chosen);
      });
      attachments.forEach(file => form.append('attachments[]', file));
      keepIds.forEach(id => form.append('keep_document_ids[]', String(id)));
      if (linkableSlot) {
        form.append('workbook_choice', workbookChoice);
        form.append('excel_attachments_supporting', String(excelSupporting));
      }
      form.append('no_changes', String(noChanges));
      form.append('changes', JSON.stringify(changes));
      if (sentLink) form.append('changes_link_url', sentLink);
      if (notes.trim()) form.append('notes', notes.trim());
      if (current) form.append('based_on_revision', String(current.revision));
      form.append('idempotency_key', retry.current.key);
      const response = await clientPayrollSubmissionsApi.submit(period.ref, form);
      retry.current = null;
      lastError.current = null;
      // Replaces this form's last error toast, if any.
      notify(response.outcome === 'duplicate'
        ? { tone: 'info', message: 'Nothing changed, so nothing new was sent.' }
        : { tone: 'success', message: current ? `Update sent to ${firm}. It replaces what you sent ${sentAt}.` : `Payroll files sent to ${firm}.` });
      onSent(response.data, response.outcome, response.notices);
    } catch (err) {
      const data = (err as { data?: { details?: Record<string, string[]> } }).data;
      const problems = Object.entries(data?.details || {});
      // A raise the server refused is said beside that person; "changes.3" is the third row sent.
      const refusedRow = (key: string): DraftRow | undefined => activeRows[Number(/^changes\.(\d+)$/.exec(key)?.[1]) - 1];
      const refusedRaise = (key: string): DraftRow | undefined => { const row = refusedRow(key); return row?.kind === 'wage_change' ? row : undefined; };
      setProblemRows(Object.fromEntries(problems.flatMap(([key]) => { const row = refusedRow(key); return row ? [[key, row.key]] : []; })));
      setRaiseErrors(Object.fromEntries(problems.flatMap(([key, messages]) => { const row = refusedRaise(key); return row ? [[row.key, messages]] : []; })));
      const returned = Object.fromEntries(problems);
      setDetails(Object.fromEntries(problems.filter(([key]) => !refusedRaise(key))));
      // A change refused (a pay rate that moved since the list loaded, a person
      // no longer listed): load the people again so the form shows what is
      // true now. Every typed row, the notes and the files stay as they are.
      if (Object.keys(returned).some(isChangeProblem)) void loadEmployees();
      // When each problem shows beside its field, the toast only summarizes.
      // Anything the form has no place for (the company, the retry key) is said in full.
      const shownInline = Object.entries(returned).some(([key, messages]) => Array.isArray(messages) && messages.length > 0 && rendersInline(key));
      reportError(shownInline ? 'Your files were not sent. Fix the items marked in the form, then send again.' : err instanceof Error ? err.message : 'Your files were not sent. Try again.');
      if (shownInline) setFocusRequest({ kind: 'problem' });
    }
  };

  // One-off changes from the last send, left as they were: answering No takes them back.
  const takenBack = current && noChanges ? rows.filter(row => !row.standing_change_id && carriedRows.get(row.key) === rowContent(row)) : [];
  // Not while something beside Send has to be read before it's pressed.
  const pinned = Boolean(current) && !takenBack.length && !recheckFailed;
  const changeErrors = Object.entries(details).filter(([key]) => isChangeProblem(key)).flatMap(([, messages]) => messages);
  return (
    <form ref={formRef} onSubmit={submit} onKeyDown={enterNeverSends} aria-labelledby="send-files-title" noValidate className={pinned ? PINNED_FORM : undefined}>
      <fieldset disabled={busy} data-form-lock className="min-w-0 space-y-5">
      <h3 id="send-files-title" tabIndex={-1} className="scroll-mt-28 text-lg font-semibold text-neutral-950 focus:outline-none">{replacedDocs.length === 1 ? `Replace ${replacedDocs[0].file_name}` : replacedDocs.length > 1 ? 'Replace files' : current ? 'Send an update' : 'Send this payday’s files'}</h3>
      {/* "Sent again as it was" only while it's true; otherwise name the files that won't go, on every way in (Replace too). */}
      {current && <p className="text-sm text-neutral-700">What you send now replaces what you sent {sentAt}.{dropped.length === 0 && <> Files you don’t change are sent again as they were.</>}</p>}
      {current && dropped.length > 0 && <ul className="list-disc space-y-1 pl-5 text-sm text-neutral-800" aria-label="Sent files that won’t go again">
        {dropped.map(({ doc, reason }, at) => <li key={doc.document?.id ?? `old-${at}`} className="break-words"><span className="font-medium">{doc.file_name}</span> won’t be sent again{reason ? `: ${reason}` : ''}.</li>)}
      </ul>}
      {/* An update opens on the file boxes, which reads as "send a new PDF"; say first that files are only for a changed file. */}
      {current && replacedDocs.length === 0 && <div data-update-choices className="rounded-lg border border-primary-100 bg-primary-50 p-3 text-sm text-primary-950">
        <p className="font-semibold">Adding hours or another change?</p>
        <button type="button" className="mt-1 inline-flex min-h-11 items-center font-semibold text-primary-800 underline" onClick={() => setFocusRequest({ kind: 'question' })}>Go to the changes</button>
        <p>Choose a file below only if that file changed.</p>
      </div>}

      {portalSlots.map((slot, index) => {
        const label = slot.portal_label || slot.label;
        const hint = slot.portal_hint || slot.hint;
        const kept = keptDocumentFor(slot.portal_role);
        const chosen = slotFiles[slot.portal_role] || null;
        const blankSheet = <BlankSheetLinks slot={slot} periodRef={period.ref} payday={period.pay_date || period.end_date} excelOnly={templateOnly} />;
        if (slot.portal_role === linkableSlot?.portal_role) {
          return (
            <fieldset key={slot.portal_role} className="min-w-0 space-y-3">
              <legend className="text-sm font-semibold text-neutral-900">{index + 1}. {label}</legend>
              {hint && <p className="text-sm text-neutral-600">{hint}</p>}
              {blankSheet}
              {(['attach', 'link', 'none'] as const).map(choice => <label key={choice} className="flex min-h-11 items-center gap-2 text-sm font-medium">
                <input type="radio" name="workbook-choice" checked={workbookChoice === choice} onChange={() => setWorkbookChoice(choice)} />
                {{ attach: 'Attach the Excel file', link: 'Send a link instead', none: slot.waivable || 'No tips or loans this period' }[choice]}
              </label>)}
              <FieldError messages={details.workbook_choice} />
              {workbookChoice === 'attach' && <div role="group" aria-labelledby={`file-to-attach-${slot.portal_role}`} className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                {/* Its own box and name: right under the last choice, it read as part of "No tips or loans". */}
                <p id={`file-to-attach-${slot.portal_role}`} className="text-sm font-semibold text-neutral-900">{label} to attach</p>
                {kept && !chosen && <p className="text-sm text-neutral-700">Keeping {kept.file_name} from what you sent {sentAt}. Choose a file to replace it.</p>}
                {replacedFor(slot.portal_role) && !chosen && <ReplacedNote id={`replaced-${slot.portal_role}`} name={replacedFor(slot.portal_role)!.file_name} />}
                {/* The chosen file takes the picker's line, so nothing below it moves. */}
                <div className="min-h-[3.25rem]">
                  <div className={chosen ? 'sr-only' : undefined} aria-hidden={chosen ? true : undefined}><SlotFileInput hidden={Boolean(chosen)} key={inputKeys[slot.portal_role] || 0} label={label} describedBy={replacedFor(slot.portal_role) && !chosen ? `replaced-${slot.portal_role}` : undefined} accept={acceptStringForSlot(slot)} keptName={chosen ? null : kept?.file_name ?? null} onFile={file => chooseSlotFile(slot.portal_role, label, file)} /></div>
                  {chosen && <ul aria-label={`${label}: chosen file`} data-chosen-for={label}><ChosenFile file={chosen} disabled={busy} onRemove={() => removeSlotFile(slot.portal_role, label)} problems={[slotFileProblem(chosen, slot, templateOnly), ...(details[slot.portal_role] || [])].filter((message): message is string => Boolean(message)).map(plainFileMessage)} /></ul>}
                </div>
                {!chosen && <FieldError messages={details[slot.portal_role]} />}
              </div>}
              {workbookChoice === 'link' && <div>
                <Input label="Link to the Excel file (https://)" type="url" value={link} onChange={e => setLink(e.target.value)} />
                <FieldError messages={details.changes_link_url} />
              </div>}
            </fieldset>
          );
        }
        const required = isPortalSlotRequired(slot);
        return (
          <fieldset key={slot.portal_role} className="min-w-0 space-y-2">
            <legend className="text-sm font-semibold text-neutral-900">
              {index + 1}. {label}{' '}
              {required && <span className="font-normal text-neutral-600">(required)</span>}
              {!required && <span className="font-normal text-neutral-600">(optional)</span>}
            </legend>
            {hint?.split('\n\n').map((paragraph, at) => <p key={at} className="text-sm text-neutral-600">{paragraph}</p>)}
            {blankSheet}
            {kept && !chosen && <p className="text-sm text-neutral-700">Keeping {kept.file_name} from what you sent {sentAt}. Choose a file to replace it.</p>}
            {replacedFor(slot.portal_role) && !chosen && <ReplacedNote id={`replaced-${slot.portal_role}`} name={replacedFor(slot.portal_role)!.file_name} />}
            {/* The chosen file takes the picker's line, so nothing below it moves. */}
            <div className="min-h-[3.25rem]">
              <div className={chosen ? 'sr-only' : undefined} aria-hidden={chosen ? true : undefined}><SlotFileInput hidden={Boolean(chosen)} key={inputKeys[slot.portal_role] || 0} label={label} describedBy={replacedFor(slot.portal_role) && !chosen ? `replaced-${slot.portal_role}` : undefined} accept={templateOnly ? '.xlsx' : acceptStringForSlot(slot, true)} keptName={chosen ? null : kept?.file_name ?? null} onFile={file => chooseSlotFile(slot.portal_role, label, file)} /></div>
              {chosen && <ul aria-label={`${label}: chosen file`} data-chosen-for={label}><ChosenFile file={chosen} disabled={busy} onRemove={() => removeSlotFile(slot.portal_role, label)} problems={[slotFileProblem(chosen, slot, templateOnly), ...(details[slot.portal_role] || [])].filter((message): message is string => Boolean(message)).map(plainFileMessage)} /></ul>}
            </div>
            {!chosen && <FieldError messages={details[slot.portal_role]} />}
          </fieldset>
        );
      })}

      {rows.some(row => row.standing_change_id) && <fieldset className="min-w-0 space-y-3">
        <legend className="text-sm font-semibold text-neutral-900">Payroll entries this period</legend>
        <p className="text-sm text-neutral-600">The pay and hours you give {firm} every payday.</p>
        {rows.filter(row => row.standing_change_id).map(row => {
          const rowLabel = row.label || row.employee_name || '';
          const extraMode = row.kind === 'extra_hours' ? extraHoursModeForRow(row) : null;
          // Hours need the list for their rate; other rows only once the server has refused something.
          const listFailed = employeeState === 'error' && (row.kind === 'extra_hours' || changeErrors.length > 0);
          return <div key={row.key} data-change-row={row.key} className="min-w-0 space-y-2 rounded-lg border border-neutral-200 p-3">
            <p className="break-words font-semibold">{rowLabel}{row.required ? ' (required)' : ' (optional)'}</p>
            {row.help_text && <p className="break-words text-sm text-neutral-600">{row.help_text}</p>}
            {unavailable(row) && <div className="space-y-2">
              <p id={`entry-problem-${row.key}`} role="status" className="break-words text-sm text-warning-800">{unavailableText(row, employees, firm)}</p>
              <Button type="button" size="sm" variant="outline" data-take-off={row.key} aria-describedby={`entry-problem-${row.key}`} onClick={() => takeOff(row)} aria-label={`Take this entry off: ${rowLabel}`}>Take this entry off</Button>
            </div>}
            {/* Stays while "None" or "later" is ticked, and reads the same before the list loads, so the boxes under it never move. */}
            {row.kind === 'extra_hours' && !listFailed && !unavailable(row) && <StandingRate row={row} rate={employeeState === 'ready' ? shownRate({ ...row, skipped: undefined, later: undefined }, employees) : row.wage_rate} before={sentBefore(row)?.wage_rate} />}
            {listFailed && <div role="alert" className="flex flex-col gap-2 text-sm text-danger-800 sm:flex-row sm:items-center sm:justify-between">
              <span>The employee list did not load, so {row.kind === 'extra_hours' ? 'this pay rate can’t be shown' : 'this entry can’t be checked'}.</span>
              <Button type="button" size="sm" variant="outline" onClick={() => void loadEmployees()}>Try again</Button>
            </div>}
            <EntryFields row={row} label={rowLabel} mode={extraMode || 'split'} config={extraHoursConfig} disabled={row.skipped || row.later} onChange={patch => update(row.key, patch)} />
            <div className="flex flex-col sm:flex-row sm:flex-wrap sm:gap-x-6">
              {row.allow_none !== false && <label className="flex min-h-11 items-center gap-2 text-sm"><input type="checkbox" checked={!!row.skipped} onChange={e => update(row.key, { skipped: e.target.checked, later: undefined })} /><span>None this period<span className="sr-only">: {rowLabel}</span></span></label>}
              <label className="flex min-h-11 items-center gap-2 text-sm"><input type="checkbox" checked={!!row.later} onChange={e => update(row.key, { later: e.target.checked || undefined, skipped: undefined })} /><span>I’ll send this later<span className="sr-only">: {rowLabel}</span></span></label>
            </div>
          </div>;
        })}
      </fieldset>}
      <fieldset className="min-w-0 space-y-2">
        <legend className="text-sm font-semibold text-neutral-900">Other files <span className="font-normal text-neutral-600">(optional: new-hire documents, timesheets)</span></legend>
        {carryable.filter(d => d.role === 'attachment').map(d => (
          <label key={d.document!.id} className="flex min-h-11 items-center gap-2 text-sm"><input type="checkbox" className="h-5 w-5" checked={keep.includes(d.document!.id)} onChange={e => { const id = d.document!.id; const checked = e.target.checked; setKeep(list => checked ? [...list, id] : list.filter(item => item !== id)); if (checked) setReplacedIds(list => list.filter(item => item !== id)); }} /><span className="break-words [overflow-wrap:anywhere]">Keep {d.file_name}</span></label>
        ))}
        {replacedAttachments.map(d => <ReplacedNote key={d.document!.id} id={`replaced-file-${d.document!.id}`} name={d.file_name} chosen={attachments.length > 0} />)}
        <input aria-label="Other files" aria-describedby={replacedAttachments.map(d => `replaced-file-${d.document!.id}`).join(' ') || undefined} type="file" multiple accept={OTHER_FILE_EXTENSIONS.join(',')} onChange={e => { addAttachments(Array.from(e.target.files || [])); e.target.value = ''; }} className="block w-full text-sm file:mr-3 file:min-h-11 file:rounded-md file:border file:border-neutral-300 file:bg-white file:px-3 file:font-medium" />
        {linkableSlot && !hasNewWorkbook && attachments.filter(file => /\.xlsx?$/i.test(file.name)).map((file, index) => <div key={`${file.name}-${index}`} className="space-y-2 rounded-lg border border-warning-200 bg-warning-50 p-3">
          <p className="break-words text-sm font-semibold [overflow-wrap:anywhere]">{file.name}: Is this the tips &amp; loans Excel file?</p>
          <Button type="button" variant="outline" className="h-auto min-h-11 max-w-full text-left" onClick={() => { setSlotFile(linkableRole, file); setWorkbookChoice('attach'); removeAttachment(file, false); }}><span className="min-w-0 whitespace-normal [overflow-wrap:anywhere]">{keptWorkbook ? `Use this as the tips & loans Excel file (replaces the one you sent ${sentAt})` : 'Yes, use it as the tips & loans Excel file'}</span></Button>

        </div>)}
        {linkableSlot && !hasNewWorkbook && attachments.some(file => /\.xlsx?$/i.test(file.name)) && <label className="flex min-h-11 items-start gap-2 text-sm"><input type="checkbox" className="mt-1 shrink-0" checked={excelSupporting} onChange={e => setExcelSupporting(e.target.checked)} /><span className="min-w-0">These Excel files are supporting material, not the tips &amp; loans Excel file</span></label>}
        {attachments.length > 0 && <ul className="space-y-2" aria-label="Other files to send">{attachments.map((file, index) => <ChosenFile key={`${file.name}-${index}`} file={file} disabled={busy} problems={attachmentProblems(file)} onRemove={() => removeAttachment(file)} />)}</ul>}
        <FieldError messages={[...setProblems, ...(details.attachment || []).filter(message => !attachments.some(file => message.startsWith(`${file.name}:`))).map(plainFileMessage), ...(details.files || []), ...(details.keep_document_ids || [])]} />
      </fieldset>

      <fieldset ref={anythingElseRef} aria-describedby={askAnythingElse && !anythingElse ? 'anything-else-ask' : undefined}
        // The highlight is drawn around the box, not in it, so answering never moves the answers.
        className={`min-w-0 space-y-3 ${askAnythingElse && !anythingElse ? 'rounded-sm bg-warning-50 outline outline-1 outline-offset-8 outline-warning-400 ring-8 ring-warning-50' : ''}`}>
        {/* Floated so the highlight goes around the question, not through it. */}
        <legend className="float-left w-full text-sm font-semibold text-neutral-900">Anything else changed this payday?</legend>
        <p className="clear-left text-sm text-neutral-600">
          Only what isn’t in {explicitDescriptor?.key === 'mosa_revel' ? 'the Revel report' : 'your files'}{rows.some(row => row.standing_change_id) ? ' or the entries above' : ''}: a raise, time off, a new hire, a deduction.
        </p>
        <p id="anything-else-ask" role="status" className={`text-sm font-medium text-warning-950 ${askAnythingElse ? 'min-h-5' : 'empty:hidden'}`}>{askAnythingElse && !anythingElse ? 'Answer this, then press Send again.' : ''}</p>
        <div className="flex flex-col gap-1 sm:flex-row sm:gap-6">
          <label className="flex min-h-11 items-center gap-2 text-sm font-medium">
            <input type="radio" name="anything-else" aria-describedby={askAnythingElse && !anythingElse ? 'anything-else-ask' : undefined} className="h-5 w-5" checked={anythingElse === 'no'} onChange={() => answerAnythingElse('no')} />
            No, nothing else changed
          </label>
          <label className="flex min-h-11 items-center gap-2 text-sm font-medium">
            <input type="radio" name="anything-else" aria-describedby={askAnythingElse && !anythingElse ? 'anything-else-ask' : undefined} className="h-5 w-5" checked={anythingElse === 'yes'} onChange={() => answerAnythingElse('yes')} />
            Yes, add what changed
          </label>
        </div>
        {anythingElse === 'yes' && <>
          {employeeState === 'error' && <div role="alert" className="flex flex-col gap-2 rounded-lg border border-danger-200 bg-danger-50 p-3 text-sm text-danger-800 sm:flex-row sm:items-center sm:justify-between">
            <span>The employee list did not load, so employees cannot be chosen yet.</span>
            <Button type="button" size="sm" variant="outline" onClick={() => void loadEmployees()}>Try again</Button>
          </div>}
          <RaisesCard rows={raises} employees={employees} employeeState={employeeState} defaultStart={period.start_date || ''} firm={Firm} errors={raiseErrors} jump={raiseJump}
            problemWith={raiseProblemNow}
            onAdd={raise => { setRaiseErrors({}); clearProblem(); setRows(list => [...list, { ...blankRow('wage_change'), ...raise }]); }}
            onUpdate={updateRaise} onRemove={key => { setRaiseErrors({}); clearProblem(key); setRows(list => list.filter(row => row.key !== key)); }} />
          <ul className="space-y-3 empty:hidden">
            {rows.filter(row => !row.standing_change_id && row.kind !== 'wage_change').map((row, index) => {
              const meta = kinds.find(k => k.kind === row.kind)!;
              return <li key={row.key} data-change-row={row.key} className="rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                <div className="mb-2 flex items-start justify-between gap-2"><p className="font-semibold text-neutral-900">{index + 1}. {meta.label}</p>
                  {!row.standing_change_id && <Button type="button" size="sm" variant="ghost" onClick={() => { clearProblem(row.key); setRows(list => list.filter(r => r.key !== row.key)); }} aria-label={`Remove change ${index + 1}, ${meta.label}`}><Trash2 className="h-4 w-4" aria-hidden /></Button>}</div>
                {row.standing_change_id && <div className="mb-3"><p className="text-xs font-semibold text-neutral-700">Every period · {row.employee_name}</p><label className="flex min-h-11 items-center gap-2 text-sm"><input type="checkbox" checked={!!row.skipped} onChange={e => update(row.key, { skipped: e.target.checked })} />Not this period</label></div>}
                {row.availability_error && !row.skipped && <p role="alert" className="mb-2 text-sm text-danger-700">{row.availability_error}</p>}
                <p className="mb-2 text-xs text-neutral-600">{meta.hint}</p>
                {row.kind === 'extra_hours' && !row.standing_change_id && <p className="mb-2 text-xs text-neutral-600">Only people paid by the hour are listed. For someone on a salary or a flat fee, remove this row and write what to pay in “Notes for {firm}” below; if nothing else changed, answer No above. Someone added today who is waiting for {firm}’s approval isn’t listed yet: put their hours on a New hire row.</p>}
                <fieldset disabled={row.skipped} className="grid min-w-0 gap-3 sm:grid-cols-2">
                  {['owner_pay', 'extra_hours', 'paid_leave', 'deduction', 'direct_deposit_addition'].includes(row.kind) && employeeSelect(row, 'Employee')}
                  {row.kind === 'paid_leave' && <Input label="Hours" inputMode="decimal" value={row.hours || ''} onChange={e => update(row.key, { hours: e.target.value })} />}
                  {row.kind === 'extra_hours' && (() => {
                    const chosen = employees.find(employee => employee.id === row.employee_id);
                    const jobs = chosen?.wage_rates || [];
                    const regularRate = chosen?.regular_extra_hours_rate;
                    const selected = row.rate_source === 'regular' ? 'regular' : row.employee_wage_rate_id || '';
                    const gone = employeeState === 'ready' && Boolean(selected) && (selected === 'regular'
                      ? !regularRate : !jobs.some(job => job.id === selected));
                    const problem = employeeState === 'ready' && Boolean(row.employee_id)
                      && (!chosen || chosen.hourly === false || (!jobs.length && !regularRate) || (Boolean(selected) && !shownRate(row, employees)));
                    return <div className="min-w-0 space-y-1">
                      <Select label="Which job (and pay rate)" value={gone ? '' : selected} disabled={!!row.standing_change_id}
                        aria-describedby={problem ? `job-problem-${row.key}` : undefined}
                        onChange={e => {
                          autoPicked.current.delete(row.key);
                          const regular = e.target.value === 'regular';
                          update(row.key, { rate_source: regular ? 'regular' : undefined,
                            employee_wage_rate_id: Number(e.target.value) || undefined,
                            wage_rate_label: regular ? 'Regular pay rate' : jobs.find(job => job.id === Number(e.target.value))?.label });
                        }}>
                        <option value="">{regularRate ? 'Choose a pay rate' : 'Choose a job'}</option>
                        {regularRate && <option value="regular">Regular pay rate · {rateText(regularRate)}/hr</option>}
                        {jobs.map(rate => {
                          const formattedRate = rate.rate == null || rate.rate === '' ? null : `${rateText(rate.rate)}/hr`;
                          return <option key={rate.id} value={rate.id}>{formattedRate ? `${rate.label} · ${formattedRate}` : rate.label}</option>;
                        })}
                      </Select>
                      {problem && <p id={`job-problem-${row.key}`} className="text-sm text-warning-800">{missingJobText(row, employees, firm)}</p>}
                    </div>;
                  })()}
                  {row.kind === 'extra_hours' && (() => {
                    const extraMode = extraHoursModeForRow(row);
                    if (extraMode === 'split') {
                      return <>
                        {row.hours && row.regular_hours === undefined && row.overtime_hours === undefined && (
                          <p className="text-xs text-warning-800 sm:col-span-2">You sent {row.hours} hours last time without saying how many were overtime. Enter regular and/or overtime hours.</p>
                        )}
                        <Input label="Regular hours" inputMode="decimal" aria-describedby={`overtime-hint-${row.key}`} value={row.regular_hours || ''} onChange={e => update(row.key, { regular_hours: e.target.value })} />
                        <Input label="Overtime hours" inputMode="decimal" aria-describedby={`overtime-hint-${row.key}`} value={row.overtime_hours || ''} onChange={e => update(row.key, { overtime_hours: e.target.value })} />
                        <p id={`overtime-hint-${row.key}`} className="text-sm text-neutral-600 sm:col-span-2">{overtimeHint(extraHoursConfig)}</p>
                      </>;
                    }
                    if (extraMode === 'workweek') {
                      return <>
                        <Input label="Hours" inputMode="decimal" value={row.hours || ''} onChange={e => update(row.key, { hours: e.target.value })} />
                        {extraHoursConfig.workweeks.length > 1 ? (
                          <fieldset className="space-y-1">
                            <legend className="text-xs font-medium text-neutral-700">Which workweek?</legend>
                            <div className="flex flex-wrap gap-2">
                              {extraHoursConfig.workweeks.map(week => (
                                <Button key={week.index} type="button" size="sm" variant={row.workweek === week.index ? 'primary' : 'outline'} aria-pressed={row.workweek === week.index} onClick={() => update(row.key, { workweek: week.index })}>
                                  Week {week.index} ({week.label})
                                </Button>
                              ))}
                            </div>
                          </fieldset>
                        ) : extraHoursConfig.workweeks.length === 1 ? (
                          <p className="self-end py-3 text-xs text-neutral-600">Workweek: Week 1 ({extraHoursConfig.workweeks[0].label})</p>
                        ) : null}
                      </>;
                    }
                    return <>
                      <Input label="Hours" inputMode="decimal" value={row.hours || ''} onChange={e => update(row.key, { hours: e.target.value })} />
                      <p className="self-end py-3 text-xs text-neutral-600">1099 contractor · straight time only (no overtime).</p>
                    </>;
                  })()}
                  {row.kind === 'owner_pay' && <>
                    <Input label="Amount ($)" inputMode="decimal" value={row.amount || ''} onChange={e => update(row.key, { amount: e.target.value })} />
                    {row.last_period_amount && <p className="self-end py-3 text-sm text-neutral-600">Last period: {Number(row.last_period_amount).toLocaleString('en-US', { style: 'currency', currency: 'USD' })}</p>}
                    {!row.employee_id && row.basis && <p className="text-sm text-warning-800">Previous revision: ${row.amount} {row.basis}. Choose one owner and enter that person’s own amount.</p>}
                  </>}
                  {row.kind === 'new_hire' && <>
                    <Input label="Name" value={row.name || ''} onChange={e => update(row.key, { name: e.target.value })} />
                    <Input label="Starting wage ($)" inputMode="decimal" value={row.starting_wage || ''} onChange={e => update(row.key, { starting_wage: e.target.value })} />
                    <Select label="Wage type" value={row.wage_unit || 'hourly'} onChange={e => update(row.key, { wage_unit: e.target.value as 'hourly' | 'salary' })}><option value="hourly">Hourly</option><option value="salary">Salary</option></Select>
                    <Input label="Start date (optional)" type="date" value={row.start_date || ''} onChange={e => update(row.key, { start_date: e.target.value })} />
                    {/* Shown to the firm with the new hire; staff put them on payroll once the person is approved. */}
                    <Input label="Hours worked this payday (optional)" inputMode="decimal" value={row.hours || ''} onChange={e => update(row.key, { hours: e.target.value })}
                      helperText={`${firm} adds these to payroll once they approve the new hire.`} />
                  </>}
                  {row.kind === 'deduction' && <>
                    <Select label="Start, keep going or stop?" aria-describedby={row.deduction_action === 'stop' ? `stop-means-${row.key}` : undefined} value={row.deduction_action || ''} onChange={e => update(row.key, { deduction_action: (e.target.value || undefined) as ChangeRow['deduction_action'] })}><option value="">Choose</option>{Object.entries(DEDUCTION_ACTIONS).map(([value, words]) => <option key={value} value={value}>{words}</option>)}</Select>
                    <Input label="Deduction" placeholder="e.g. Auto insurance" value={row.description || ''} onChange={e => update(row.key, { description: e.target.value })} />
                    <Input label="Amount per paycheck ($, optional)" inputMode="decimal" value={row.amount || ''} onChange={e => update(row.key, { amount: e.target.value })} />
                  </>}
                  <div className="sm:col-span-2"><Input label="Note (optional)" value={row.note || ''} onChange={e => update(row.key, { note: e.target.value })} /></div>
                  {/* Last, so what a choice brings up never moves the boxes. */}
                  {row.kind === 'paid_leave' && (() => {
                    const note = handledByFirm(employees.find(employee => employee.id === row.employee_id), firm);
                    return note && <p role="status" className="text-sm text-warning-800 sm:col-span-2">{note}</p>;
                  })()}
                  {/* Retest: "does Stop mean now, or after Thursday?" */}
                  {row.kind === 'deduction' && row.deduction_action === 'stop' && <p id={`stop-means-${row.key}`} className="text-sm text-neutral-700 sm:col-span-2">
                    Stop asks {firm} to take nothing out this payday or after. If it should come out one last time this payday, write “take it this payday, then stop” in the note.
                  </p>}
                </fieldset>
              </li>;
            })}
          </ul>
          <div role="group" aria-labelledby="add-change-title" className="space-y-2">
            <p id="add-change-title" className="text-sm font-semibold text-neutral-900">Add something else</p>
            {/* Two and three to a row, so Owner pay leaving the end of the list never moves what's under it. */}
            <div className="grid grid-cols-2 gap-2 sm:grid-cols-3">
              {addable.map(kind => <Button key={kind.kind} type="button" variant="outline" wrap className="h-full justify-start text-left" onClick={() => addRow(kind.kind)}><Plus className="mr-1.5 h-4 w-4 shrink-0" aria-hidden />{kind.label}</Button>)}
            </div>
          </div>
          <div data-same-every-payday className="flex flex-col gap-2 text-sm text-neutral-700 sm:flex-row sm:items-center sm:justify-between sm:gap-4">
            <p>
              <span className="font-semibold">Same every payday?</span> Ask {firm} to set it up once. Then it’s on this form each payday, ready for the amount.
              {everyPayday.length > 0 && <> Already set up: {everyPayday.join(', ')}. Look under “Payroll entries this period”, above.</>}
            </p>
            <AskFirm className="shrink-0" question="Same every payday?" label="Ask to set it up" {...REPEAT_PAY_MESSAGE} />
          </div>
          {/* Someone leaving isn't a change here; it's the existing request on the person's page. A new tab keeps this form. */}
          <p data-someone-left className="text-sm text-neutral-700">
            <span className="font-semibold">Did someone leave?</span> That isn’t a change on this form. Open them in{' '}
            <a className="font-semibold text-primary-700 underline" href={activeCompany ? employeesPath(activeCompany.id) : '/employees'} target="_blank" rel="noopener noreferrer">Employees (opens in a new tab)</a>{' '}
            {clientManagesStaff
              ? <>and choose <strong>Terminate</strong> to enter their last day. Unused vacation to pay out goes in that form too.</>
              : <>and choose <strong>Someone left</strong> to give {firm} their last day.</>}{' '}
            {/* A waiting raise request, or the manager's own record, has no such button. */}
            {!messageBlocked && <>If you don’t see that button, <a className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline" href="/messages" target="_blank" rel="noopener noreferrer">send {firm} a message (opens in a new tab)</a>.</>}
          </p>
          {messageBlocked && <WhoToCall question="Don’t see that button?" />}
          <ClientLoansList {...loans} />
        </>}
      </fieldset>

      <FieldError messages={changeErrors} />
      <LabeledTextarea label={`Notes for ${firm} (optional)`} value={notes} onChange={e => setNotes(e.target.value)} rows={3} data-firm-notes aria-describedby={notesOnlyHint ? 'notes-only-hint' : undefined} />
      {/* The send needs a No, or a Yes with a change added; a note alone is neither (create_revision.rb). */}
      {notesOnlyHint && <p id="notes-only-hint" className="text-sm text-neutral-700">
        A note alone doesn’t count as a change. Choose “Yes, add what changed” above and add it there.
        If nothing there fits, write it here and choose “No, nothing else changed”: {firm} still gets your note.
      </p>}
      <FieldError messages={details.notes} />

      {takenBack.length > 0 && <div role="status" aria-labelledby="taken-back-title" className="rounded-lg border border-warning-300 bg-warning-50 p-3 text-sm text-warning-950">
        <p id="taken-back-title" className="font-semibold">You answered No, so {takenBack.length === 1 ? 'this change you sent last time is' : `these ${takenBack.length} changes you sent last time are`} taken back:</p>
        <ul className="mt-1 list-disc space-y-1 pl-5" aria-label="Changes taken back">
          {takenBack.map(row => <li key={row.key} className="break-words"><span className="font-medium">{row.label || kinds.find(kind => kind.kind === row.kind)?.label}:</span> {changeSummary(row)}{row.kind === 'extra_hours' && row.wage_rate_label ? ` · ${row.wage_rate_label}` : ''}</li>)}
        </ul>
        <p className="mt-1">To keep {takenBack.length === 1 ? 'it' : 'them'}, answer Yes.</p>
      </div>}
      {recheckFailed && <div ref={recheckRef} role="alert" className="flex flex-col gap-2 rounded-lg border border-danger-200 bg-danger-50 p-3 text-sm text-danger-800 sm:flex-row sm:items-center sm:justify-between">
        <p>We couldn’t check {recheckFailed}’s jobs. Try again.</p>
        <Button type="button" variant="outline" disabled={busy} onClick={() => formRef.current?.requestSubmit()}>Try again</Button>
      </div>}
      {pinned && hoursWarning && <HoursWarning ref={hoursWarningRef} text={hoursWarning} />}
      {/* On an update the change is often far up the form, so Send stays in reach at the bottom of the screen. */}
      <div ref={pinned ? barRef : undefined} data-send-bar={pinned ? '' : undefined} className={pinned ? `sticky bottom-0 z-10 -mx-4 border-t border-neutral-200 bg-white px-4 pb-[max(0.75rem,env(safe-area-inset-bottom))] ${hoursWarning ? '' : 'pt-3'}` : undefined}>
        {/* The whole warning is just above, off the screen until they get there, so the bar says it's there. */}
        {pinned && hoursWarning && <button type="button" className="flex min-h-14 w-full items-center py-2 text-left text-sm font-semibold text-warning-950 underline" onClick={() => {
          hoursWarningRef.current?.scrollIntoView?.({ block: 'center' });
          hoursWarningRef.current?.focus({ preventScroll: true });
        }}>Check the dates on your hours report</button>}
        <div className={pinned ? 'flex flex-wrap gap-2' : 'flex flex-col gap-2 sm:flex-row'}>
          <Button type="submit" disabled={busy}>{busy ? 'Sending…' : current ? 'Send update' : `Send to ${firm}`}</Button>
          {onCancel && <Button type="button" variant="outline" onClick={onCancel} disabled={busy}>Cancel</Button>}
        </div>
      </div>
      {/* Below Send, so neither line moves the choices or Send as it comes and goes. */}
      {!anythingElse && <p className="text-sm text-neutral-600">Before you send, answer “Anything else changed this payday?”</p>}
      {!pinned && hoursWarning && <HoursWarning text={hoursWarning} />}
      </fieldset>
      {/* Holds focus while the form is locked, so it never falls to the page. */}
      <p ref={sendingStatusRef} tabIndex={-1} role="status" className={busy ? 'mt-2 text-sm text-neutral-700 focus:outline-none' : 'sr-only'}>{busy ? 'Sending… The form is locked until it’s done.' : ''}</p>
    </form>
  );
}
