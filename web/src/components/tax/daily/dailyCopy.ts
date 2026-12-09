import { ApiError } from '@/services/api';
import { errorCode, RETURN_TYPE_LABELS, validationMessage } from '@/lib/tax-practice';
import type { TaxReturnSummary } from '@/services/tax-practice';

/** CSV and XLSX size limits (PracticeDailyTaskImport::MAX_CSV_BYTES and MAX_XLSX_BYTES) and its row limit. */
export const DAILY_IMPORT_LIMITS = { csvBytes: 1024 * 1024, xlsxBytes: 2 * 1024 * 1024, rows: 500 };

/** A refused Daily Task Board change, in plain English. */
export function dailyProblem(error: unknown, fallback = 'The task couldn’t be saved.'): string {
  switch (errorCode(error)) {
    case 'daily_task_date_full':
      return 'That date already holds the most tasks a day can have (1,000). Move some to another date first.';
    case 'daily_task_order_invalid':
      return 'Tasks on this date changed while you were reordering. The latest order is shown; try again.';
    case 'bulk_tasks_invalid':
      return 'Add between 1 and 100 tasks at a time.';
    case 'copy_tasks_invalid':
      return 'Choose between 1 and 200 tasks to copy.';
    case 'daily_task_copy_conflict':
      return 'Someone copied tasks to that date at the same moment. Refresh and check before copying again.';
    case 'invalid_reference_id':
      return 'A linked client, service or return isn’t valid any more. Choose it again.';
    case 'invalid_date':
      return 'Choose a valid date between 2000 and 2100.';
    case 'invalid_filter':
      return 'One of the filters isn’t valid any more. Clear the filters and try again.';
    default:
      break;
  }
  if (error instanceof ApiError && error.status === 404) return 'That task isn’t on the board any more. Refresh the page.';
  return `${validationMessage(error, fallback)} Nothing was changed.`;
}

/** Why a spreadsheet was refused, with what to do next. */
export function importProblem(error: unknown): string {
  switch (errorCode(error)) {
    case 'file_missing':
      return 'Choose a CSV or Excel (.xlsx) file first.';
    case 'file_too_large':
      return 'The file is too large. CSV files can be up to 1 MB and Excel files up to 2 MB. Split it into smaller files.';
    case 'file_too_many_rows':
      return 'The file has more than 500 task rows. Split it into smaller files.';
    case 'file_too_many_columns':
      return 'The file has more than 50 columns. Keep only the task columns and try again.';
    case 'file_encoding_invalid':
      return 'The CSV file isn’t plain UTF-8 text. In your spreadsheet app, save it as “CSV UTF-8” and try again.';
    case 'file_empty':
    case 'file_no_rows':
      return 'The file has no task rows under its header row.';
    case 'file_headers_missing':
      return 'The first row needs column names, including a “title” column for each task’s name.';
    case 'file_macros_refused':
      return 'Workbooks with macros are refused for safety. Save a copy as a plain .xlsx or CSV file and try again.';
    case 'file_encrypted':
      return 'The workbook is password-protected. Save an unprotected copy and try again.';
    case 'file_malformed':
      return 'The file couldn’t be read. Open it in your spreadsheet app, save it again as CSV or .xlsx, and try again.';
    case 'daily_task_date_full':
      return 'Importing these would put more than 1,000 tasks on that date. Import fewer rows, or choose another date.';
    case 'import_rows_invalid':
      return 'Some rows have problems. Fix them in the file, or choose to skip them, and import again.';
    case 'import_no_valid_rows':
      return 'No row passed the checks, so nothing was imported. Fix the rows listed and try again.';
    default:
      return dailyProblem(error, 'The file couldn’t be imported.');
  }
}

/** A starter CSV with the board's columns and fictional rows. */
export function dailyImportTemplateCsv(): string {
  return [
    'title,description,priority,status,due_on',
    'Call example client about missing W-2,Ask for the second employer’s copy,high,not_started,',
    'Review sample return,,normal,in_review,',
  ].join('\n') + '\n';
}

/** "2026 Individual · Form 1040". */
export function returnLabel(item: Pick<TaxReturnSummary, 'tax_year' | 'return_type' | 'form_type'>): string {
  return `${item.tax_year} ${RETURN_TYPE_LABELS[item.return_type] ?? 'Return'}${item.form_type && item.form_type !== 'general' ? ` · Form ${item.form_type}` : ''}`;
}
