// Every shape the employee app reads from or sends to /api/v1/employee/*, in
// one file, so wiring the real endpoints is a small diff.
//
// Each section names the controller that serves it. Each parser accepts what
// the API sends, drops entries it can't use, and never throws, so a field the
// API adds or renames later degrades to "hidden" instead of a broken screen.

import { parseScheduleWindow, type ClockScheduleWindow } from './schedule-contracts';
import {
  parseClockRules, parseHoursAlerts, parseWorkCategory, type ClockHoursAlerts, type ClockRulesInfo, type ClockWorkCategory,
} from './clock-rules-contracts';

/** Money arrives as a decimal string ("1234.50"), as EmployeePayStatements::Presenter#money writes it. */
export type Money = string;

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

function text(value: unknown): string | null {
  return typeof value === 'string' && value.trim() !== '' ? value.trim() : null;
}

function bool(value: unknown): boolean {
  return value === true;
}

const ISO_DATE = /^\d{4}-\d{2}-\d{2}/;

/** The calendar day of an ISO date or datetime ("2027-06-30T23:59:59Z" -> "2027-06-30"), or null. */
export function isoDate(value: unknown): string | null {
  return typeof value === 'string' && ISO_DATE.test(value) ? value.slice(0, 10) : null;
}

const GUAM_DAY = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', year: 'numeric', month: '2-digit', day: '2-digit' });

/** The Guam calendar day (YYYY-MM-DD) of an instant: every client is on Guam time. */
export function guamDay(at: Date): string {
  const parts = Object.fromEntries(GUAM_DAY.formatToParts(at).map((part) => [part.type, part.value]));
  return `${parts.year}-${parts.month}-${parts.day}`;
}

/**
 * The Guam day of an API instant, such as former_access_until
 * ("2028-03-01T23:59:59+10:00", end of that Guam day) or a request's
 * submitted_at (UTC); a plain date passes through.
 */
export function accessDay(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  if (/^\d{4}-\d{2}-\d{2}$/.test(value)) return value;
  if (!ISO_DATE.test(value)) return null;
  const at = new Date(value);
  return Number.isNaN(at.getTime()) ? null : guamDay(at);
}

const DECIMAL = /^-?\d+(?:\.\d+)?$/;

function money(value: unknown): Money | null {
  if (typeof value === 'number' && Number.isFinite(value)) return value.toFixed(2);
  return typeof value === 'string' && DECIMAL.test(value.trim()) ? value.trim() : null;
}

/** Ids are opaque strings: payroll items and QuickBooks checks share one list. */
function id(value: unknown): string | null {
  if (typeof value === 'number') return Number.isSafeInteger(value) && value > 0 ? String(value) : null;
  return typeof value === 'string' && /^[A-Za-z0-9_-]{1,64}$/.test(value) ? value : null;
}

function list(value: unknown, key: string): unknown[] {
  if (Array.isArray(value)) return value;
  const items = record(value)?.[key];
  return Array.isArray(items) ? items : [];
}

function oneOf<T extends string>(value: unknown, options: readonly T[]): T | null {
  return typeof value === 'string' && (options as readonly string[]).includes(value) ? value as T : null;
}

// ---------- GET /employee/context ----------
// Served (ContextController, M4-4c):
// { first_name, status: "active" | "former", worker_type: "w2" | "1099",
//   former_access_until: "2028-03-01" | null
//   (the last Guam day of access), next_payday: "2026-12-04" | null,
//   next_payday_expected: boolean,
//   w2_delivery: "mailed" | "handed_out" | null (the company's setting, M4-5),
//   features: { stubs, tax_forms, profile_requests } }
// next_payday comes from the company's next regular run when its date is
// settled (committed, or created on a confirmed schedule). With no run yet, it
// is the date the confirmed pay schedule expects, and next_payday_expected is
// true. Never for a former employee (§8a).

export type W2Delivery = 'mailed' | 'handed_out';

export interface EmployeeContextInfo {
  firstName: string | null;
  payrollFirmName?: string;
  status: 'active' | 'former';
  /** "1099" for a contractor: no taxes withheld, no W-2GU or W-4. parseContext always sets it; missing means W-2. */
  workerType?: 'w2' | '1099';
  formerAccessUntil: string | null;
  /** Shown only when the API knows it from a real upcoming pay period or a confirmed schedule (§8a). */
  nextPayday: string | null;
  /** True while nextPayday comes from the pay schedule and no pay period exists yet. parseContext always sets it; missing means a real date. */
  nextPaydayExpected?: boolean;
  w4Task?: { state: 'open' | 'submitted'; dueOn: string | null };
  /** A W-4 request the employer emailed from the forms tracker, while it is open. */
  w4Request?: { state: 'open' | 'submitted'; wording: W4RequestWording };
  /**
   * A contractor's W-9 (piece 3b): "open" while the company waits for one from
   * them, with whether signing online works here; "signed" while the one they
   * signed waits for review. Absent for employees and in a support view.
   */
  w9Request?: W9RequestInfo;
  /** Per-company W-2 setting (§8a). Null when the company hasn't set it. */
  w2Delivery: W2Delivery | null;
  /** The next W-2GU or 1099-NEC: its tax year and the day it's due to the worker (Jan 31, or the next weekday). */
  taxFormsDue?: { taxYear: number; dueOn: string };
  /** True only for a demo company (D-3). */
  demo?: boolean;
  /** The company's employee_portal.features switches. A missing switch counts as off. */
  features: {
    stubs: boolean;
    taxForms: boolean;
    profileRequests: boolean;
    deliveryConsent: boolean;
    withholding?: boolean;
    w4Drafts?: boolean;
    phoneClock?: boolean;
    /** Email one of your own pay stubs to your verified address as a link (#880). */
    statementEmail?: boolean;
    /** Time off requests (#878): demo companies only, even where the phone clock is open. */
    leaveRequests?: boolean;
    /** Clock rules, hours alerts and work category switches (p3.02): demo companies only, like leaveRequests. */
    clockRules?: boolean;
  };
  /** Present only for a time supervisor who also works here: their team review, same sign-in (#874). */
  supervisorWorkspaceUrl?: string;
  /**
   * The Terms and Privacy Notice in effect, and whether this employee agreed to
   * them. Absent in a support view and before any terms are published.
   */
  terms?: EmployeeTerms & { accepted: boolean; changedDocuments?: ('terms' | 'privacy')[] };
}

export type W9RequestInfo =
  | { state: 'open'; requestedOn: string | null; canSignOnline: boolean }
  | { state: 'signed'; signedOn: string | null };

function parseW9Request(value: unknown): W9RequestInfo | null {
  const body = record(value);
  if (body?.state === 'open') return { state: 'open', requestedOn: isoDate(body.requested_on), canSignOnline: body.can_sign_online === true };
  if (body?.state === 'signed') return { state: 'signed', signedOn: isoDate(body.signed_on) };
  return null;
}

export type W4RequestWording = 'please_complete' | 'optional_update' | 'redo_requested' | 'exempt_renewal';

export function parseContext(data: unknown): EmployeeContextInfo {
  const body = record(data) ?? {};
  const features = record(body.features) ?? {};
  const w4Task = record(body.w4_task);
  const w4State = oneOf(w4Task?.state, ['open', 'submitted'] as const);
  const w4Request = record(body.w4_request);
  const w4RequestState = oneOf(w4Request?.state, ['open', 'submitted'] as const);
  const w4RequestWording = oneOf(w4Request?.wording, ['please_complete', 'optional_update', 'redo_requested', 'exempt_renewal'] as const)
    ?? 'optional_update';
  const supervisorWorkspaceUrl = httpsOrLocalUrl(body.supervisor_workspace_url);
  const payrollFirmName = text(body.payroll_firm_name);
  // Only a contractor has a W-9 (ContextController#open_w9_request).
  const w9Request = body.worker_type === '1099' ? parseW9Request(body.w9_request) : null;
  const due = record(body.tax_forms_due);
  const dueOn = isoDate(due?.due_on);
  const taxFormsDue = dueOn && typeof due?.tax_year === 'number' && Number.isInteger(due.tax_year) ? { taxYear: due.tax_year, dueOn } : null;
  return {
    firstName: text(body.first_name),
    ...(payrollFirmName ? { payrollFirmName } : {}),
    status: body.status === 'former' ? 'former' : 'active',
    workerType: body.worker_type === '1099' ? '1099' : 'w2',
    formerAccessUntil: accessDay(body.former_access_until),
    nextPayday: isoDate(body.next_payday),
    nextPaydayExpected: bool(body.next_payday_expected),
    ...(w4State ? { w4Task: { state: w4State, dueOn: isoDate(w4Task?.due_on) } } : {}),
    ...(w4RequestState ? { w4Request: { state: w4RequestState, wording: w4RequestWording } } : {}),
    ...(w9Request ? { w9Request } : {}),
    w2Delivery: oneOf(body.w2_delivery, ['mailed', 'handed_out'] as const),
    ...(taxFormsDue ? { taxFormsDue } : {}),
    demo: bool(body.demo),
    features: {
      stubs: bool(features.stubs),
      taxForms: bool(features.tax_forms),
      ...(features.withholding === true ? { withholding: true } : {}),
      ...(features.w4_drafts === true ? { w4Drafts: true } : {}),
      ...(features.phone_clock === true ? { phoneClock: true } : {}),
      ...(features.statement_email === true ? { statementEmail: true } : {}),
      ...(features.leave_requests === true ? { leaveRequests: true } : {}),
      ...(features.clock_rules === true ? { clockRules: true } : {}),
      profileRequests: bool(features.profile_requests),
      deliveryConsent: bool(features.delivery_consent),
    },
    ...(supervisorWorkspaceUrl ? { supervisorWorkspaceUrl } : {}),
    ...termsStatus(body.terms),
  };
}

// GET /public/employee_terms (Public::EmployeeTermsController), and the
// terms in GET /employee/context.
export interface EmployeeTerms {
  version: string;
  title: string;
  termsUrl: string;
  privacyUrl: string;
}

function safeDocumentUrl(value: unknown): value is string {
  return typeof value === 'string' && !/[\\\s]/.test(value) && /^(https:\/\/[^/]+|\/[^/])/.test(value);
}

export function parseEmployeeTerms(terms: unknown): EmployeeTerms | null {
  const body = record(terms);
  if (!body) return null;
  const { version, title, terms_url: termsUrl, privacy_url: privacyUrl } = body;
  if (typeof version !== 'string' || !version || typeof title !== 'string' ||
      !safeDocumentUrl(termsUrl) || !safeDocumentUrl(privacyUrl)) return null;
  return { version, title, termsUrl, privacyUrl };
}

function termsStatus(value: unknown): { terms?: EmployeeContextInfo['terms'] } {
  const status = record(value);
  const terms = status && parseEmployeeTerms(status);
  if (!terms) return {};
  const changedDocuments = Array.isArray(status.changed_documents)
    ? status.changed_documents.filter((item): item is 'terms' | 'privacy' => item === 'terms' || item === 'privacy')
    : [];
  return {
    terms: {
      ...terms,
      accepted: status.accepted === true,
      ...(changedDocuments.length > 0 ? { changedDocuments } : {}),
    },
  };
}

function httpsOrLocalUrl(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  try {
    const url = new URL(value);
    const local = url.hostname === 'localhost' || url.hostname === '127.0.0.1';
    return url.protocol === 'https:' || (local && url.protocol === 'http:') ? url.toString() : null;
  } catch {
    return null;
  }
}

// ---------- GET /employee/statements?year=&page= ----------
// Served (StatementsController, EmployeeStatements::Presenter, M4-4c):
// { statements: [...], years: [2026, 2025], next_page: 2 | null }, 20 a page,
// newest first. Payroll rows are EmployeePayStatements::Presenter#summary
// (what AIRE reads) plus source: "payroll", pdf_available, original_pdf,
// corrected, posted_at and previous; their id is the posted stub's id ("123").
// QuickBooks rows ("From QuickBooks records") have id "qb-123", source
// "quickbooks", payment.status null (no payment evidence), adjustment_note,
// and pdf_available/original_pdf when Cornerstone's original stub was posted.
// previous is { id, pay_date, check_date, net_pay, total_hours } for a regular
// check whose previous regular check is known, even on another page; null
// when there is none to compare with.

export type StatementSource = 'payroll' | 'quickbooks';
export type PaymentMethod = 'direct_deposit' | 'paper_check';
export type PaymentStatus = 'issued' | 'prepared' | 'pending' | 'voided';

export interface StatementPayment {
  method: PaymentMethod | null;
  /** null: no payment evidence is recorded (QuickBooks checks), or an unknown value. */
  status: PaymentStatus | null;
  issuedOn: string | null;
  checkNumberLast4: string | null;
}

/** The regular check before this one, for "vs last check". */
export interface PreviousCheck {
  id: string;
  payDate: string;
  netPay: Money | null;
  totalHours: string | null;
}

export interface StatementSummary {
  id: string;
  source: StatementSource;
  /** The date printed on the check: its check date, else the pay period's pay date. */
  payDate: string;
  /** The year the API lists the check under: its pay period's pay date (W-2GU's year). */
  taxYear: number;
  periodStart: string | null;
  periodEnd: string | null;
  /** "regular", "bonus", "adjustment"…: only regular checks are compared with the one before. */
  runPurpose: string | null;
  grossPay: Money | null;
  netPay: Money | null;
  totalHours: string | null;
  payment: StatementPayment;
  withdrawn?: boolean;
  notice?: string | null;
  /** A frozen PDF can be downloaded (payroll checks once posted). */
  pdfAvailable: boolean;
  /** QuickBooks checks only: Cornerstone's original stub was posted for this check. */
  originalPdf: boolean;
  /** A corrected revision replaced the first one posted. */
  corrected: boolean;
  /**
   * The API's previous regular check. null: nothing to compare with.
   * undefined: the response didn't say, so the list decides (format.ts).
   */
  previous?: PreviousCheck | null;
}

function parsePrevious(value: unknown): PreviousCheck | null {
  const row = record(value);
  const previousId = id(row?.id);
  const payDate = isoDate(row?.check_date) ?? isoDate(row?.pay_date);
  return row && previousId && payDate
    ? { id: previousId, payDate, netPay: money(row.net_pay), totalHours: money(row.total_hours) } : null;
}

function parsePayment(value: unknown): StatementPayment {
  const payment = record(value) ?? {};
  return {
    method: oneOf(payment.method, ['direct_deposit', 'paper_check'] as const),
    status: oneOf(payment.status, ['issued', 'prepared', 'pending', 'voided'] as const),
    issuedOn: isoDate(payment.issued_on),
    checkNumberLast4: text(payment.check_number_last4),
  };
}

export function parseStatementSummary(value: unknown): StatementSummary | null {
  const row = record(value);
  if (!row) return null;
  const period = record(row.pay_period) ?? {};
  const statementId = id(row.id);
  // QuickBooks rows (EmployeeDocuments::QuickbooksHistory) say pay_date at the top level.
  const payDate = isoDate(row.check_date) ?? isoDate(period.pay_date) ?? isoDate(row.pay_date);
  if (!statementId || !payDate) return null;
  const source = row.source === 'quickbooks' ? 'quickbooks' : 'payroll';
  return {
    id: statementId,
    source,
    payDate,
    taxYear: Number((isoDate(period.pay_date) ?? isoDate(row.pay_date) ?? payDate).slice(0, 4)),
    periodStart: isoDate(period.start_date) ?? isoDate(row.period_start),
    periodEnd: isoDate(period.end_date) ?? isoDate(row.period_end),
    runPurpose: text(period.run_purpose),
    ...(row.status === 'withdrawn' ? { withdrawn: true } : {}),
    ...(typeof row.notice === 'string' ? { notice: row.notice } : {}),
    grossPay: money(row.gross_pay),
    netPay: money(row.net_pay),
    totalHours: money(row.total_hours ?? row.hours_total),
    payment: parsePayment(row.payment),
    pdfAvailable: source === 'payroll' && row.pdf_available !== false,
    originalPdf: source === 'quickbooks' && bool(row.original_pdf),
    corrected: bool(row.corrected),
    ...('previous' in row ? { previous: parsePrevious(row.previous) } : {}),
  };
}

export interface StatementPage {
  statements: StatementSummary[];
  years: number[];
  nextPage: number | null;
}

export function parseStatementPage(data: unknown): StatementPage {
  const body = record(data) ?? {};
  const statements = list(data, 'statements').flatMap((row) => parseStatementSummary(row) ?? []);
  const years = Array.isArray(body.years)
    ? body.years.filter((year): year is number => Number.isInteger(year) && year > 1900 && year < 3000)
    : [];
  const nextPage = Number.isInteger(body.next_page) && (body.next_page as number) > 0 ? body.next_page as number : null;
  return { statements, years, nextPage };
}

// ---------- GET /employee/statements/:id ----------
// Served: the summary above plus EmployeePayStatements::Presenter#detail's
// earnings (label, hours, rate, amount, ytd, kind), taxes (plus kind and
// display_label, e.g. "guam_income_tax" / "Guam income tax"), deductions,
// other_pay, ytd { gross, net }, note, and earlier_versions: the revisions a
// current stub replaced, [{ id, status: "replaced", posted_at, payment_line, corrected }],
// each downloadable as it was issued from /employee/statements/:id/pdf.
// A replaced revision's id opens the current version. QuickBooks rows show
// their imported breakdown, or only adjusted totals with a note when an
// adjustment was recorded; they have no YTD.
//
// GET /employee/statements/:id/pdf: the frozen PDF as posted, Cache-Control: no-store.

export interface EarningLine {
  label: string;
  hours: string | null;
  rate: Money | null;
  amount: Money | null;
  ytd: Money | null;
  /** "regular", "overtime", "tips"… from PayStubGenerator#statement_earning_kind. */
  kind: string | null;
  /** Set where the rate is the paycheck's own salary (a year) or contract fee: PayStubGenerator#statement_earnings. */
  payBasis?: 'salary' | 'contractor' | null;
}

export interface AmountLine {
  label: string;
  amount: Money | null;
  ytd: Money | null;
}

export type TaxKind = 'guam_income_tax' | 'additional_guam_income_tax' | 'social_security' | 'medicare' | 'additional_medicare';

export interface TaxLine extends AmountLine {
  /** null for a tax the presenter doesn't name (shown by its printed label). */
  kind: TaxKind | null;
  /** The plain label, e.g. "Guam income tax" for "Federal/Guam Income Tax". */
  displayLabel: string | null;
}

/** A replaced revision, downloadable as it was issued. */
export interface EarlierVersion {
  id: string;
  status: 'replaced';
  corrected: boolean;
  postedAt: string | null;
  paymentLine: string | null;
  ytdChanged: boolean;
}

export interface LoanNote {
  employeeLoanId: number | null;
  loanName: string;
  deductionLabel: string | null;
  kind: 'deduction' | 'statement';
  lines: string[];
}

export interface StatementDetail extends StatementSummary {
  ytdChanged: boolean;
  earnings: EarningLine[];
  taxes: TaxLine[];
  deductions: AmountLine[];
  otherPay: AmountLine[];
  /** Paid by the employer on top of pay, as the PDF prints them; never part of take-home pay. */
  employerContributions: AmountLine[];
  /** Scheduled loan carry/short/skipped notes from frozen calculation lines. */
  loanNotes: LoanNote[];
  ytdGross: Money | null;
  ytdNet: Money | null;
  /** Set while an earlier paycheck's place in the year-to-date is being reviewed. */
  ytdNote: string | null;
  /**
   * The last later payday in this stub's year that paid this person: its pay
   * isn't in these year totals, though the year's W-2GU or 1099-NEC counts it.
   * Null when this stub is the year's last.
   */
  laterPaydayOn: string | null;
  /** QuickBooks checks with recorded adjustments: "Includes recorded payroll adjustments." */
  note: string | null;
  /** Newest first; empty unless this stub is a corrected revision. */
  earlierVersions: EarlierVersion[];
}

function taxLines(value: unknown): TaxLine[] {
  return (Array.isArray(value) ? value : []).flatMap((item) => {
    const line = record(item);
    const label = text(line?.label);
    return line && label ? [{
      label, amount: money(line.amount), ytd: money(line.ytd),
      kind: oneOf(line.kind, ['guam_income_tax', 'additional_guam_income_tax', 'social_security', 'medicare', 'additional_medicare'] as const),
      displayLabel: text(line.display_label),
    }] : [];
  });
}

function earlierVersions(value: unknown): EarlierVersion[] {
  return (Array.isArray(value) ? value : []).flatMap((item) => {
    const version = record(item);
    const versionId = id(version?.id);
    if (!version || !versionId || version.status !== 'replaced') return [];
    const postedAt = text(version.posted_at);
    return [{
      id: versionId, status: 'replaced' as const,
      postedAt: postedAt && !Number.isNaN(Date.parse(postedAt)) ? postedAt : null,
      paymentLine: text(version.payment_line),
      corrected: bool(version.corrected),
      ytdChanged: bool(version.ytd_changed),
    }];
  });
}

function amountLines(value: unknown): AmountLine[] {
  return (Array.isArray(value) ? value : []).flatMap((item) => {
    const line = record(item);
    const label = text(line?.label);
    return line && label ? [{ label, amount: money(line.amount), ytd: money(line.ytd) }] : [];
  });
}

function loanNotes(value: unknown): LoanNote[] {
  return (Array.isArray(value) ? value : []).flatMap((item) => {
    const entry = record(item);
    const loanName = text(entry?.loan_name);
    const kind = oneOf(entry?.kind, ['deduction', 'statement'] as const);
    const lines = (Array.isArray(entry?.lines) ? entry.lines : [])
      .map((line) => text(line))
      .filter((line): line is string => Boolean(line));
    if (!entry || !loanName || !kind || lines.length === 0) return [];
    const rawLoanId = Number(entry.employee_loan_id);
    return [{
      employeeLoanId: Number.isInteger(rawLoanId) && rawLoanId > 0 ? rawLoanId : null,
      loanName,
      deductionLabel: text(entry.deduction_label),
      kind,
      lines,
    }];
  });
}

export function parseStatementDetail(data: unknown): StatementDetail | null {
  const body = record(data);
  const summary = parseStatementSummary(body);
  if (!body || !summary) return null;
  const ytd = record(body.ytd) ?? {};
  const earnings = (Array.isArray(body.earnings) ? body.earnings : []).flatMap((item) => {
    const line = record(item);
    const label = text(line?.label);
    const payBasis: EarningLine['payBasis'] = line?.pay_basis === 'salary' ? 'salary' : line?.pay_basis === 'contractor' ? 'contractor' : null;
    return line && label ? [{ label, hours: money(line.hours), rate: money(line.rate), amount: money(line.amount), ytd: money(line.ytd), kind: text(line.kind), payBasis }] : [];
  });
  return {
    ...summary,
    earnings,
    taxes: taxLines(body.taxes),
    deductions: amountLines(body.deductions),
    otherPay: amountLines(body.other_pay),
    employerContributions: amountLines(body.employer_contributions),
    loanNotes: loanNotes(body.loan_notes),
    ytdGross: money(ytd.gross),
    ytdNet: money(ytd.net),
    ytdNote: text(body.ytd_note),
    laterPaydayOn: isoDate(body.later_payday_on),
    note: text(body.adjustment_note) ?? text(body.note),
    earlierVersions: earlierVersions(body.earlier_versions),
    ytdChanged: bool(body.ytd_changed),
  };
}

// ---------- GET /employee/tax_forms ----------
// Served (TaxFormsController, M4-5): { tax_forms: [{ id, tax_year,
//   kind: "w2gu" | "form_1099_nec", status: "posted" | "withdrawn", corrected,
//   posted_at, pdf_available, available_through }] }, newest year first. A
// contractor's 1099-NEC Copy B is "form_1099_nec". "posted" can be downloaded;
// "withdrawn" means staff pulled it and a corrected form is being prepared.
// PDF (frozen, no-store): /employee/tax_forms/:id/pdf.

export type TaxFormKind = 'w2gu' | 'form_1099_nec';

// amounts: the main money boxes printed on a posted copy, read by the server
// from that copy's own PDF ({ box1: "48024.00", ... }; a 1099-NEC has box1
// and box4, a box left empty on the form is left out), or null.
export type TaxFormBox = 'box1' | 'box2' | 'box3' | 'box4' | 'box5' | 'box6';
const TAX_FORM_BOXES: TaxFormBox[] = ['box1', 'box2', 'box3', 'box4', 'box5', 'box6'];

export interface TaxForm {
  id: string;
  taxYear: number;
  kind: TaxFormKind;
  status: 'posted' | 'withdrawn';
  corrected: boolean;
  /** The posted copy's own printed amounts, never worked out again; null when there are none to show. */
  amounts: Partial<Record<TaxFormBox, Money>> | null;
}

function taxFormAmounts(value: unknown): TaxForm['amounts'] {
  const boxes = record(value);
  if (!boxes) return null;
  const amounts: Partial<Record<TaxFormBox, Money>> = {};
  for (const box of TAX_FORM_BOXES) {
    const amount = money(boxes[box]);
    if (amount) amounts[box] = amount;
  }
  return amounts.box1 ? amounts : null;
}

export function parseTaxForms(data: unknown): TaxForm[] {
  return list(data, 'tax_forms').flatMap((item) => {
    const form = record(item);
    const formId = id(form?.id);
    const year = form?.tax_year;
    if (!form || !formId || !Number.isInteger(year)) return [];
    if ((form.kind !== 'w2gu' && form.kind !== 'form_1099_nec') || (form.status !== 'posted' && form.status !== 'withdrawn')) return [];
    return [{
      id: formId, taxYear: year as number, kind: form.kind, status: form.status, corrected: bool(form.corrected),
      amounts: form.status === 'posted' ? taxFormAmounts(form.amounts) : null,
    }];
  });
}

// ---------- GET /employee/job ----------
// Served (JobController, EmployeeProfiles::Job): { job: { employer_name,
// department, role, employee_id, worker_type: "w2" | "1099", pay_frequency,
// pay: { type: "hourly", rates: [{ label, rate, change }] } | { type: "salary",
// per_period, annual, change } | { type: "flat_fee", per_period, change },
// start_date, first_hired_on, payment_method, contact_name } | null }. Null
// for a former job. Pay is as of today; `change` is a change scheduled to
// reach the next paycheck ({ rate | per_period, annual, effective_on }), or
// null. effective_on is null when the next check is already calculated at a
// different amount, and then pay_date names that check's payday. first_hired_on is set only after a rehire. No SSN or
// bank numbers.

export type PayFrequency = 'weekly' | 'biweekly' | 'semimonthly' | 'monthly';

export interface JobRate {
  /** The job's name on the wage rate ("Server"), or null for a single profile rate. */
  label: string | null;
  rate: Money;
  /**
   * The rate the next paycheck will use, when it differs from today's: a
   * change starting before its period ends, or (effectiveOn null) the rate
   * an already calculated check pays.
   */
  change: { rate: Money; effectiveOn: string | null; payDate?: string | null } | null;
}

/** A salary or fee the next paycheck will use, when it differs from today's (effectiveOn as for JobRate). */
export interface PeriodPayChange {
  perPeriod: Money;
  annual: Money | null;
  effectiveOn: string | null;
  /** With effectiveOn null: the payday of the calculated check that pays this. */
  payDate?: string | null;
}

export type JobPay =
  | { type: 'hourly'; rates: JobRate[] }
  /** Both null for a salary set each pay period. */
  | { type: 'salary'; perPeriod: Money | null; annual: Money | null; change: PeriodPayChange | null }
  | { type: 'flat_fee'; perPeriod: Money | null; change: PeriodPayChange | null };

export interface EmployeeJob {
  employerName: string | null;
  department: string | null;
  role: string | null;
  /** The number printed as "Employee ID" on pay stubs. */
  employeeId: string | null;
  workerType: 'w2' | '1099';
  payFrequency: PayFrequency | null;
  pay: JobPay | null;
  /** The current stint's start (a rehire date after a rehire). */
  startDate: string | null;
  /** The first hire date, only when a rehire started a later stint. */
  firstHiredOn: string | null;
  paymentMethod: 'direct_deposit' | 'paper_check' | null;
  /** The first Help contact's name, for "Something wrong? Contact ...". */
  contactName: string | null;
}

function rateChange(value: unknown): JobRate['change'] {
  const change = record(value);
  const rate = money(change?.rate);
  return rate ? { rate, effectiveOn: isoDate(change?.effective_on), payDate: isoDate(change?.pay_date) } : null;
}

function periodPayChange(value: unknown): PeriodPayChange | null {
  const change = record(value);
  const perPeriod = money(change?.per_period);
  return perPeriod ? { perPeriod, annual: money(change?.annual), effectiveOn: isoDate(change?.effective_on), payDate: isoDate(change?.pay_date) } : null;
}

function jobPay(value: unknown): JobPay | null {
  const pay = record(value);
  if (pay?.type === 'hourly') {
    const rates = list(pay, 'rates').flatMap((item) => {
      const row = record(item);
      const rate = money(row?.rate);
      return rate ? [{ label: text(row?.label), rate, change: rateChange(row?.change) }] : [];
    });
    return rates.length > 0 ? { type: 'hourly', rates } : null;
  }
  if (pay?.type === 'salary') {
    return { type: 'salary', perPeriod: money(pay.per_period), annual: money(pay.annual), change: periodPayChange(pay.change) };
  }
  if (pay?.type === 'flat_fee') return { type: 'flat_fee', perPeriod: money(pay.per_period), change: periodPayChange(pay.change) };
  return null;
}

export function parseJob(data: unknown): EmployeeJob | null {
  const job = record(record(data)?.job);
  if (!job) return null;
  return {
    employerName: text(job.employer_name),
    department: text(job.department),
    role: text(job.role),
    employeeId: text(job.employee_id),
    workerType: job.worker_type === '1099' ? '1099' : 'w2',
    payFrequency: oneOf(job.pay_frequency, ['weekly', 'biweekly', 'semimonthly', 'monthly'] as const),
    pay: jobPay(job.pay),
    startDate: isoDate(job.start_date),
    firstHiredOn: isoDate(job.first_hired_on),
    paymentMethod: oneOf(job.payment_method, ['direct_deposit', 'paper_check'] as const),
    contactName: text(job.contact_name),
  };
}

// ---------- GET /employee/help ----------
// Served (HelpController, M4-4c): { help_contacts: [{ name, role, phone, email, text_ok }] },
// each CompanyHelpContact#as_help_json (M4-9a), in the order the client set.
// An empty list means none are set yet. The company's main phone comes from
// the public branding response instead.

export interface HelpContact {
  name: string;
  role: string | null;
  phone: string | null;
  email: string | null;
  textOk: boolean;
}

// Checked before they become tel:, sms: and mailto: links, so a stray value
// can't add a query (?cc=, ?body=) or a second address.
const DIALABLE = /^\+?[\d\s().-]+$/;
const EMAIL_ADDRESS = /^[^\s@<>()[\]\\,;:"?&#%/]+@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)+$/;

function dialable(value: unknown): string | null {
  const phone = text(value);
  if (!phone || !DIALABLE.test(phone)) return null;
  const digits = phone.replace(/\D/g, '').length;
  return digits >= 7 && digits <= 15 ? phone : null;
}

function emailAddress(value: unknown): string | null {
  const email = text(value);
  return email && email.length <= 254 && EMAIL_ADDRESS.test(email) ? email : null;
}

export function parseHelpContacts(data: unknown): HelpContact[] {
  return list(data, 'help_contacts').flatMap((item) => {
    const contact = record(item);
    const name = text(contact?.name);
    if (!contact || !name) return [];
    const phone = dialable(contact.phone);
    const email = emailAddress(contact.email);
    if (!phone && !email) return [];
    return [{ name, role: text(contact.role), phone, email, textOk: Boolean(phone) && bool(contact.text_ok) }];
  });
}

// ---------- GET /employee/profile ----------
// Served by ProfileController (M4-7):
// { legal_name, email, email_verified, phone, phone_confirmed,
//   address: { address_line1, address_line2, city, state, zip },
//   payment_method, emergency_contacts: [{ id, name, relationship, phone }],
//   address_request: { id, status, requested: {...}, submitted_at, decided_at, decision_note } | null,
//   other_request_pending, other_request: { from, address, sent_at } | null }

export interface Address {
  line1: string;
  line2: string;
  city: string;
  state: string;
  zip: string;
}

export interface EmergencyContact {
  id: string;
  name: string;
  relationship: string;
  phone: string;
}

export type AddressRequestStatus = 'pending' | 'approved' | 'rejected' | 'superseded';

export interface AddressRequest {
  id: string;
  status: AddressRequestStatus;
  requested: Address;
  submittedAt: string | null;
  decidedAt: string | null;
  decisionNote: string | null;
}

export interface EmployeeProfile {
  legalName: string | null;
  email: string | null;
  emailVerified: boolean;
  phone: string | null;
  /** Without SMS, a code proves who the employee is, not that they own the phone (M4-3). */
  phoneConfirmed: boolean;
  address: Address | null;
  paymentMethod: PaymentMethod | null;
  emergencyContacts: EmergencyContact[];
  addressRequest: AddressRequest | null;
  /** A client user's change request for this employee is open, so a new one can't start yet (M4-7). */
  otherRequestPending: boolean;
  /** Who asked for that change (a role, never a name) and the day; none of the change itself. */
  otherRequest: { from: 'you' | 'manager' | 'payroll'; address: boolean; sentOn: string | null } | null;
}

function parseAddress(value: unknown): Address | null {
  const address = record(value);
  if (!address) return null;
  const parsed = {
    line1: text(address.address_line1) ?? text(address.line1) ?? '',
    line2: text(address.address_line2) ?? text(address.line2) ?? '',
    city: text(address.city) ?? '',
    state: text(address.state) ?? '',
    zip: text(address.zip) ?? '',
  };
  return parsed.line1 || parsed.city || parsed.zip ? parsed : null;
}

export function parseProfile(data: unknown): EmployeeProfile {
  const body = record(record(data)?.profile) ?? record(data) ?? {};
  const request = record(body.address_request);
  const requested = parseAddress(request?.requested);
  const requestId = id(request?.id);
  const status = oneOf(request?.status, ['pending', 'approved', 'rejected', 'superseded'] as const);
  return {
    legalName: text(body.legal_name),
    email: text(body.email),
    emailVerified: bool(body.email_verified),
    phone: text(body.phone),
    phoneConfirmed: bool(body.phone_confirmed),
    address: parseAddress(body.address),
    paymentMethod: oneOf(body.payment_method, ['direct_deposit', 'paper_check'] as const),
    emergencyContacts: list(body.emergency_contacts, 'emergency_contacts').flatMap((item) => {
      const contact = record(item);
      const contactId = id(contact?.id);
      const name = text(contact?.name);
      return contact && contactId && name
        ? [{ id: contactId, name, relationship: text(contact.relationship) ?? '', phone: text(contact.phone) ?? '' }] : [];
    }),
    addressRequest: request && requestId && status && requested ? {
      id: requestId,
      status,
      requested,
      submittedAt: accessDay(request.submitted_at),
      decidedAt: accessDay(request.decided_at),
      decisionNote: text(request.decision_note),
    } : null,
    otherRequestPending: bool(body.other_request_pending),
    otherRequest: parseOtherRequest(body.other_request),
  };
}

function parseOtherRequest(value: unknown): EmployeeProfile['otherRequest'] {
  const other = record(value);
  const from = oneOf(other?.from, ['you', 'manager', 'payroll'] as const);
  return other && from ? { from, address: bool(other.address), sentOn: accessDay(other.sent_at) } : null;
}

/** The address fields the API takes, named as on the employees table. */
export function addressBody(address: Address): Record<string, string> {
  return { address_line1: address.line1.trim(), address_line2: address.line2.trim(), city: address.city.trim(), state: address.state.trim(), zip: address.zip.trim() };
}

// ---------- Changes (M4-7), all behind step-up (M4-1) ----------
// Each returns the updated profile, except where noted:
//   PATCH  /employee/profile/phone            { phone }
//   POST   /employee/profile/email            { email }  -> 202 { verification_id }; the API emails a code
//   POST   /employee/profile/email/confirm    { verification_id, code }
//   POST   /employee/emergency_contacts       { name, relationship, phone }
//   PATCH  /employee/emergency_contacts/:id   { name, relationship, phone }
//   DELETE /employee/emergency_contacts/:id
//   POST   /employee/address_requests         { address: {...} }
//   PATCH  /employee/address_requests/:id     { address: {...} }
//   DELETE /employee/address_requests/:id
// A step-up refusal is RecentVerification's 403 { clerk_error: { reason: "reverification-error" } }.

export function verificationIdFrom(data: unknown): string | null {
  return id(record(data)?.verification_id);
}

// ---------- Sign-up, claim and reactivation (M4-2, served) ----------
// Every check sends a token (from the invite link's #token) or a printed
// code, plus date of birth and SSN last 4, in the JSON body only: the API
// refuses any of them in the query string (EmployeeLinkCheckParams).
//
// POST /employee/activation, before any session (ActivationsController):
//   { token | code, date_of_birth, ssn_last4, email, use_for_notices, terms_version? }
//   or, where the employer allows phone sign-in, { ..., phone, terms_version? } instead of the email:
//   -> 200 { next: "sign_in_phone", sign_up_url: null, message: null }: sign in with a text code to finish
//   -> 422 { code: "phone_sign_in_off" | "phone_code_only" } only after the invite check passed
//   -> 200 { next: "sign_up", sign_up_url, message: null }
//   -> 200 { next: "sign_in", sign_up_url: null, message }: this email can't start a new
//      account (it may already have one). One answer for every reason, so it never says which.
//   -> 422 { code: "activation_failed" } for every failed check, including a locked invite
//   -> 503 { code: "activation_unavailable" }
// POST /employee/links/claim (AccountController#claim) and
// POST /employee/links/reactivate (ReactivationsController), signed in, behind step-up:
//   { token | code, date_of_birth, ssn_last4 } -> 201 { link: { id, company_name, ... } }
//   -> 404 { code: "claim_failed" } for every failed check, including a locked invite
// A business contractor sends { token | code, ein } (the business's 9-digit EIN) in place of
// date_of_birth and ssn_last4; the API matches it only on a business contractor's invite.
// 5 failed checks lock the invite for 24 hours, but the answer stays the same
// 422 or 404 (no 423), so a lock never says the details were close.
// The API requires the current server-published terms version for acceptance.

export type IdentityCheck = { token?: string; code?: string } & (
  | { dateOfBirth: string; ssnLast4: string; ein?: undefined }
  | { ein: string; dateOfBirth?: undefined; ssnLast4?: undefined }
);

/** A business sends only its EIN; a person only date of birth and SSN last 4. */
export function identityBody(check: IdentityCheck): Record<string, string> {
  const body: Record<string, string> = check.ein !== undefined
    ? { ein: check.ein }
    : { date_of_birth: check.dateOfBirth, ssn_last4: check.ssnLast4 };
  if (check.token) body.token = check.token;
  else if (check.code) body.code = check.code;
  return body;
}

export type ActivationOutcome = { next: 'sign_up'; signUpUrl: string } | { next: 'sign_in' } | { next: 'sign_in_phone' };

/** The Clerk invitation URL the API returns. Only https (or this site, in development) is followed. */
export function signUpUrlFrom(data: unknown, pageOrigin: string): string | null {
  const raw = text(record(data)?.sign_up_url);
  if (!raw) return null;
  try {
    const url = new URL(raw, pageOrigin);
    return url.protocol === 'https:' || url.origin === pageOrigin ? url.toString() : null;
  } catch {
    return null;
  }
}

/** Null when the answer is neither outcome, or a sign-up without a URL this app will open. */
export function parseActivation(data: unknown, pageOrigin: string): ActivationOutcome | null {
  const next = record(data)?.next;
  if (next === 'sign_in') return { next: 'sign_in' };
  if (next === 'sign_in_phone') return { next: 'sign_in_phone' };
  if (next !== 'sign_up') return null;
  const signUpUrl = signUpUrlFrom(data, pageOrigin);
  return signUpUrl ? { next: 'sign_up', signUpUrl } : null;
}

// ---------- Electronic-delivery consent (M4-6) ----------
// Served by DeliveryConsentsController:
//   GET  /employee/delivery_consents
//   POST /employee/delivery_consents                  (step-up; W-2GU also needs PDF access proof)
//   POST /employee/delivery_consents/withdraw         (one tap, no step-up)
//   POST /employee/delivery_consents/keep_paper       (one tap, no step-up; records the answer only)
//   POST /employee/delivery_consents/w2gu_access_proof/pdf

export type DeliveryConsentKind = 'pay_statements' | 'w2gu';
export type DeliveryConsentStatus = 'not_consented' | 'consented' | 'withdrawn';
/** The employee's answer to "Go paperless?": a withdrawal counts as keep paper. */
export type DeliveryAnswer = 'paperless' | 'keep_paper' | 'not_answered';

export interface DeliveryDisclosure {
  version: string;
  title: string;
  text: string;
  digest: string;
  publishedAt: string | null;
  /** True only for staff/dev when disclosure status is draft; false for regular employees. */
  draftMarker: boolean;
}

export interface ActiveDeliveryConsent {
  id: string;
  disclosureVersion: string;
  disclosureDigest: string;
  givenAt: string;
  method: string;
  matchesCurrentDisclosure: boolean;
}

/**
 * The email confirming a withdrawal: being sent, sent, or not sent (reason
 * "email_not_verified" when there's no verified email on file). Null when
 * none is owed.
 */
export interface WithdrawalConfirmation {
  status: 'sending' | 'sent' | 'not_sent';
  reason: string | null;
}

export interface DeliveryConsentItem {
  kind: DeliveryConsentKind;
  status: DeliveryConsentStatus;
  answer: DeliveryAnswer;
  paperChosenAt: string | null;
  activeConsent: ActiveDeliveryConsent | null;
  lastWithdrawnAt: string | null;
  withdrawalConfirmation: WithdrawalConfirmation | null;
  disclosure: DeliveryDisclosure | null;
  requiresAccessProof: boolean;
  emailNoticeLockedOn: boolean;
  paperContinues: boolean;
  electronicOnlyReady: boolean;
}

export interface DeliveryConsentsState {
  paperDeliveryContinues: boolean;
  consents: DeliveryConsentItem[];
}

export interface W2GuAccessProofChallenge {
  accessProofToken: string;
  expiresAt: string;
  filename: string;
  pdfBase64: string;
}

function parseDisclosure(value: unknown): DeliveryDisclosure | null {
  const row = record(value);
  const version = text(row?.version);
  const title = text(row?.title);
  const body = typeof row?.text === 'string' && row.text.trim() !== '' ? row.text : null;
  const digest = text(row?.digest);
  if (!row || !version || !title || !body || !digest) return null;
  return {
    version,
    title,
    text: body,
    digest,
    publishedAt: text(row.published_at),
    draftMarker: bool(row.draft_marker),
  };
}

function parseWithdrawalConfirmation(value: unknown): WithdrawalConfirmation | null {
  const row = record(value);
  const status = oneOf(row?.status, ['sending', 'sent', 'not_sent'] as const);
  if (!row || !status) return null;
  return { status, reason: text(row.reason) };
}

function parseActiveConsent(value: unknown): ActiveDeliveryConsent | null {
  const row = record(value);
  const consentId = id(row?.id);
  const disclosureVersion = text(row?.disclosure_version);
  const disclosureDigest = text(row?.disclosure_digest);
  const givenAt = text(row?.given_at);
  const method = text(row?.method);
  if (!row || !consentId || !disclosureVersion || !disclosureDigest || !givenAt || !method) return null;
  return {
    id: consentId,
    disclosureVersion,
    disclosureDigest,
    givenAt,
    method,
    matchesCurrentDisclosure: bool(row.matches_current_disclosure),
  };
}

export function parseDeliveryConsents(data: unknown): DeliveryConsentsState {
  const body = record(data) ?? {};
  const consents = list(body, 'consents').flatMap((item): DeliveryConsentItem[] => {
    const row = record(item);
    const kind = oneOf(row?.kind, ['pay_statements', 'w2gu'] as const);
    if (!row || !kind) return [];
    const status = oneOf(row.status, ['not_consented', 'consented', 'withdrawn'] as const) ?? 'not_consented';
    const answer = oneOf(row.answer, ['paperless', 'keep_paper', 'not_answered'] as const)
      ?? (status === 'consented' ? 'paperless' : status === 'withdrawn' ? 'keep_paper' : 'not_answered');
    return [{
      kind,
      status,
      answer,
      paperChosenAt: text(row.paper_chosen_at),
      activeConsent: parseActiveConsent(row.active_consent),
      lastWithdrawnAt: text(row.last_withdrawn_at),
      withdrawalConfirmation: parseWithdrawalConfirmation(row.withdrawal_confirmation),
      disclosure: parseDisclosure(row.disclosure),
      requiresAccessProof: kind === 'w2gu' || bool(row.requires_access_proof),
      emailNoticeLockedOn: bool(row.email_notice_locked_on),
      paperContinues: row.paper_continues !== false,
      electronicOnlyReady: bool(row.electronic_only_ready),
    }];
  });
  return {
    paperDeliveryContinues: body.paper_delivery_continues !== false,
    consents,
  };
}

export function parseW2GuAccessProof(data: unknown): W2GuAccessProofChallenge | null {
  const body = record(data);
  const accessProofToken = text(body?.access_proof_token);
  const expiresAt = text(body?.expires_at);
  const filename = text(body?.filename) ?? 'w2gu-pdf-access-check.pdf';
  const pdfBase64 = text(body?.pdf_base64);
  if (!body || !accessProofToken || !expiresAt || !pdfBase64) return null;
  return { accessProofToken, expiresAt, filename, pdfBase64 };
}

// ---------- Phone clock (M6 p1.01 & p1.02) ----------
// Served by ClockController when timekeeping.phone_clock is enabled:
//   GET  /employee/clock
//   POST /employee/clock/in            { action_key }
//   POST /employee/clock/out           { action_key, shift_id? }
//   POST /employee/clock/breaks/start  { action_key, break_type, shift_id?, notes? }
//   POST /employee/clock/breaks/end    { action_key, shift_id?, break_id? }
//   POST /employee/clock/exceptions    { action_key, shift_id, exception_type, reason, evidence_summary, ... }
//   POST /employee/clock/recoveries    { action_key, recovery_kind, recovery_source, reason, ... }

export type ClockShiftStatus = 'working' | 'on_break' | 'completed';
export type ClockStatusKind = 'clocked_out' | 'working' | 'on_break';
export type ClockPunchType = 'clock_in' | 'clock_out';
export type ClockBreakType = 'paid_rest' | 'unpaid_meal' | 'on_duty_meal';
export type ClockExceptionType = 'meal_waiver' | 'split_shift_emergency';
// Records the server writes for a manager to check (kiosk spec 8.14); a worker never submits one.
export type ClockReviewExceptionType = 'long_break_review' | 'stale_shift_review' | 'late_delivery_review';
export type ClockRecordedExceptionType = ClockExceptionType | ClockReviewExceptionType;
export const CLOCK_REVIEW_EXCEPTION_TYPES: readonly ClockReviewExceptionType[] = [
  'long_break_review',
  'stale_shift_review',
  'late_delivery_review',
];

export function isClockReviewException(type: ClockRecordedExceptionType): type is ClockReviewExceptionType {
  return (CLOCK_REVIEW_EXCEPTION_TYPES as readonly string[]).includes(type);
}
export type ClockRecoveryKind = 'outage_shift' | 'missed_clock_out';
export type ClockRecoverySource = 'outage' | 'missed_punch' | 'device_offline' | 'location_blocked';

/**
 * Site location rules (p3.03): what the phone sends with a clock-in while the
 * employer's rules are on. One reading at the punch, never tracked otherwise.
 */
export type ClockLocationReading =
  | { status: 'captured'; latitude: number; longitude: number; accuracyMeters: number }
  | { status: 'refused' }
  | { status: 'unavailable'; reason: 'timeout' | 'position_unavailable' | 'unsupported' };

/** Employee::ClockController#show location_rules; null while the rules are off. */
export interface ClockLocationRules {
  enforcement: 'flag' | 'require';
  unavailableAction: 'block' | 'flag';
  pinnedSiteIds: string[];
  notice: string;
}

/** The stored result of one clock-in location check: never coordinates. */
export interface ClockLocationCheck {
  result: 'inside' | 'outside' | 'refused' | 'unavailable' | 'no_site_pin';
  decision: 'allowed' | 'allowed_flagged' | 'blocked';
  siteName: string | null;
  distanceMeters: number | null;
  radiusMeters: number | null;
}
export type ClockActionType =
  | 'clock_in'
  | 'clock_out'
  | 'break_start'
  | 'break_end'
  | 'record_exception'
  | 'manual_recovery';

export interface ClockPunch {
  id: string;
  punchType: ClockPunchType;
  captureChannel: string;
  occurredAt: string;
  workDate: string;
  workweekStartedOn: string;
  timezone: string;
  locationCheck?: ClockLocationCheck | null;
}

export interface ClockBreak {
  minimumUnpaidMealSeconds?: number;
  id: string;
  breakType: ClockBreakType;
  captureChannel: string;
  status: 'active' | 'completed';
  startedAt: string;
  endedAt: string | null;
  startWorkDate: string;
  endWorkDate: string | null;
  workweekStartedOn: string;
  timezone: string;
  durationSeconds: number | null;
  fullyRelieved: boolean | null;
  paid: boolean;
  qualifyingUnpaidMeal: boolean;
  notes: string | null;
  /** The company's name for this break (W-B1), e.g. "Lunch" or a custom type's name. */
  breakTypeLabel?: string | null;
  /** The company break type it was started as (W-B1); null for a built-in. */
  companyBreakTypeId?: string | null;
  /** "company_policy" when a lunch counted as unpaid with no question asked (W-B1). */
  mealReliefSource?: string | null;
}

export interface ClockBreakTotals {
  paidRestSeconds: number;
  unpaidMealSeconds: number;
  onDutyMealSeconds: number;
  qualifyingUnpaidMealSeconds: number;
  paidBreakSeconds: number;
  unpaidBreakSeconds: number;
  qualifyingUnpaidMealCount: number;
}

export type ClockExceptionAuthorityKind = 'worker_report' | 'employer_attestation';
export type ClockExceptionAuthorizationStatus =
  | 'effective'
  | 'pending_employer_attestation'
  | 'pending_employer_approval'
  | 'ineligible'
  | 'not_applicable';

export interface ClockShiftException {
  id: string;
  exceptionType: ClockRecordedExceptionType;
  authorityKind: ClockExceptionAuthorityKind;
  captureChannel: string;
  relatedShiftId: string | null;
  recordedAt: string;
  workDate: string;
  workweekStartedOn: string;
  timezone: string;
  workerConsented: boolean;
  employerConsented: boolean;
  extraordinaryEmergency: boolean;
  reason: string;
  evidenceSummary: string;
  actorName: string;
  actorLabel: string | null;
  authorizationStatus: ClockExceptionAuthorizationStatus;
  effectiveEligible: boolean;
}

export interface ClockReviewExceptionRef {
  id: string;
  exceptionType: ClockReviewExceptionType;
}

export interface ClockRecoveryEvent {
  id: string;
  recoveryKind: ClockRecoveryKind;
  recoverySource: ClockRecoverySource;
  /** completed_work marks work the worker logged after finishing, not an incident recovery. */
  entryKind?: 'completed_work' | 'recovery';
  reason: string;
  occurredAt: string;
  workDate: string;
  workweekStartedOn: string;
  timezone: string;
  actorName: string;
  changesSummary: {
    summary: string | null;
    before: Record<string, unknown> | null;
    after: Record<string, unknown> | null;
  };
}

export interface ClockPolicySummary {
  elapsedSeconds: number;
  workdayWorkedSeconds: number;
  qualifyingUnpaidMealTaken: boolean;
  onDutyMealTaken: boolean;
  mealRequired: boolean;
  mealWaiverEligible: boolean;
  mealWaiverRecorded: boolean;
  mealWaiverEmployerAttested: boolean;
  mealWaiverPendingEmployerAttestation: boolean;
  mealWaiverEffective: boolean;
  splitShiftDetected: boolean;
  splitShiftSpanSeconds: number | null;
  splitShiftExceeds14Hours: boolean;
  overnightSplitShift: boolean;
  splitShiftEmergencyRecorded: boolean;
  splitShiftEmergencyApproved: boolean;
  splitShiftEmergencyPendingApproval: boolean;
  splitShiftEmergencyEffective: boolean;
  workdayMealWaivers?: Record<string, {
    workDate: string;
    workedSeconds: number;
    mealRequired: boolean;
    mealWaiverEligible: boolean;
    workerReported: boolean;
    employerAttested: boolean;
    pendingEmployerAttestation: boolean;
    effective: boolean;
  }>;
}

export interface ClockWorkChoice {
  id: string;
  shiftId: string;
  punchId: string;
  workerAssignmentId: string;
  assignmentVersion: number;
  siteId: string;
  siteName: string;
  siteStatus: string;
  workCategoryId: string;
  workCategoryName: string;
  workCategoryStatus: string;
  scheduleId: string | null;
  scheduleName: string | null;
  scheduleStatus: string | null;
  reviewGroupId: string | null;
  reviewGroupName: string | null;
  reviewGroupStatus: string | null;
  recordedAt: string;
  workDate: string;
  timezone: string;
}

export interface ClockSiteOption {
  id: string;
  name: string;
  code: string | null;
  timezone: string;
  isPrimary: boolean;
}

export interface ClockWorkCategoryOption {
  id: string;
  name: string;
  code: string | null;
}

export interface ClockWorkChoiceSnapshot {
  assignmentVersion: number;
  effectiveFrom: string;
  effectiveTo: string | null;
  allowedSites: ClockSiteOption[];
  allowedWorkCategories: ClockWorkCategoryOption[];
}

export interface ClockAvailableWorkChoices {
  assignmentVersion: number | null;
  allowedSites: ClockSiteOption[];
  allowedWorkCategories: ClockWorkCategoryOption[];
  history?: ClockWorkChoiceSnapshot[];
}

/** A client, category or task Cornerstone Tax maintains, offered for new time. */
export interface ClockPracticeOption {
  id: string;
  name: string;
  internal: boolean;
}

export interface ClockPracticeTaskOption {
  id: string;
  categoryId: string;
  name: string;
}

export interface ClockPracticeChoices {
  revision: string | null;
  syncedAt: string | null;
  stale: boolean;
  clients: ClockPracticeOption[];
  categories: ClockPracticeOption[];
  tasks: ClockPracticeTaskOption[];
}

/** What a shift was recorded under. Names are the recorded ones; a status other than active means Tax has since archived or merged it. */
export interface ClockPracticeChoice {
  id: string;
  clientId: string;
  clientName: string;
  clientStatus: string | null;
  internal: boolean;
  categoryId: string | null;
  categoryName: string | null;
  categoryStatus: string | null;
  taskId: string | null;
  taskName: string | null;
  taskStatus: string | null;
  workDate: string;
}

/** One mid-shift work category change on a shift in the worker's history. */
export interface ClockShiftCategorySwitch {
  id: string;
  fromWorkCategoryName: string;
  toWorkCategoryId?: string | null;
  toWorkCategoryName: string;
  switchedAt: string;
}

/** Where a finished shift stands with the worker's manager. */
export type ClockShiftReviewStatus = 'pending' | 'approved' | 'denied' | 'needs_correction';

export interface ClockShift {
  id: string;
  status: ClockShiftStatus;
  entrySource: 'phone' | 'manual_recovery' | 'kiosk';
  timezone: string;
  clockedInAt: string;
  clockedOutAt: string | null;
  clockInWorkDate: string;
  clockOutWorkDate: string | null;
  workweekStartedOn: string;
  crossesMidnight: boolean;
  workedSeconds: number | null;
  paidBreakSeconds: number;
  unpaidBreakSeconds: number;
  breakTotals: ClockBreakTotals;
  activeBreak: ClockBreak | null;
  workChoice?: ClockWorkChoice | null;
  /** Mid-shift work category changes, oldest first (the clock-in category is workChoice). */
  workCategorySwitches?: ClockShiftCategorySwitch[];
  practiceChoice?: ClockPracticeChoice | null;
  punches: ClockPunch[];
  breaks: ClockBreak[];
  exceptions: ClockShiftException[];
  recoveries: ClockRecoveryEvent[];
  policySummary: ClockPolicySummary | null;
  /**
   * The reviewer's latest correction (a supervisor edit or an approved change
   * request): how the shift counts now. Null when the shift counts as recorded.
   */
  correction?: ClockShiftCorrection | null;
  /** Only on finished shifts in the recent list; null when the server doesn't say. */
  reviewStatus?: ClockShiftReviewStatus | null;
}

/** A shift's times and totals as a reviewer corrected them. */
export interface ClockShiftCorrection {
  revisionNumber: number;
  clockedInAt: string;
  clockedOutAt: string;
  clockInWorkDate: string;
  clockOutWorkDate: string;
  workedSeconds: number;
  paidBreakSeconds: number;
  unpaidBreakSeconds: number;
}

/**
 * One break the worker can start (W-B): a built-in or a company-defined type.
 * companyBreakTypeId is null for a built-in, which is then started by kind.
 */
export interface ClockBreakOption {
  id: string;
  companyBreakTypeId: string | null;
  builtInKey: ClockBreakType | null;
  name: string;
  kind: ClockBreakType;
  paid: boolean;
  expectedMinutes: number | null;
}

/** A finished unpaid lunch the worker can still say they worked through (W-B). */
export interface ClockReportableLunch {
  breakId: string;
  shiftId: string;
  label: string;
  startedAt: string;
  endedAt: string;
  durationSeconds: number | null;
}

/** The worker's "I worked during lunch" report, waiting for a manager. */
export interface ClockLunchReport {
  id: string;
  shiftId: string;
  breakId: string | null;
  recordedAt: string;
}

export const BUILT_IN_BREAK_NAMES: Record<ClockBreakType, string> = {
  unpaid_meal: 'Lunch',
  paid_rest: 'Short break',
  on_duty_meal: 'On-duty meal',
};

const BREAK_KINDS = ['paid_rest', 'unpaid_meal', 'on_duty_meal'] as const;

/** The built-in options for a list of kinds, in the server's order, when no break_options came. */
export function builtInBreakOptions(
  kinds: readonly ClockBreakType[],
  lengths: { restBreakMinutes?: number } = {},
): ClockBreakOption[] {
  return BREAK_KINDS.filter((kind) => kinds.includes(kind)).map((kind) => ({
    id: `built_in:${kind}`,
    companyBreakTypeId: null,
    builtInKey: kind,
    name: BUILT_IN_BREAK_NAMES[kind],
    kind,
    paid: kind !== 'unpaid_meal',
    expectedMinutes: kind === 'paid_rest' ? (lengths.restBreakMinutes ?? 15) : 30,
  }));
}

/**
 * break_options as the server sends them (W-B1), or the built-ins for
 * break_types when an older server sends none. Rows with an unknown kind or
 * no name are dropped; an explicit empty list stays empty.
 */
export function parseClockBreakOptions(
  value: unknown,
  fallbackKinds: readonly ClockBreakType[],
  lengths: { restBreakMinutes?: number } = {},
): ClockBreakOption[] {
  if (!Array.isArray(value)) return builtInBreakOptions(fallbackKinds, lengths);
  return value.flatMap((item): ClockBreakOption[] => {
    const row = record(item);
    const kind = oneOf(row?.kind, BREAK_KINDS);
    if (!row || !kind) return [];
    const companyBreakTypeId = id(row.company_break_type_id);
    const builtInKey = oneOf(row.built_in_key, BREAK_KINDS);
    const name = text(row.name) ?? (builtInKey ? BUILT_IN_BREAK_NAMES[builtInKey] : BUILT_IN_BREAK_NAMES[kind]);
    const optionId = id(row.id) ?? (companyBreakTypeId ?? `built_in:${kind}`);
    return [{
      id: optionId,
      companyBreakTypeId,
      builtInKey,
      name,
      kind,
      paid: kind === 'unpaid_meal' ? row.paid === true : row.paid !== false,
      expectedMinutes: nonNegativeInt(row.expected_minutes),
    }];
  });
}

export function parseReportableLunches(value: unknown): ClockReportableLunch[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((item): ClockReportableLunch[] => {
    const row = record(item);
    const breakId = id(row?.break_id);
    const shiftId = id(row?.shift_id);
    const startedAt = isoInstant(row?.started_at);
    const endedAt = isoInstant(row?.ended_at);
    if (!row || !breakId || !shiftId || !startedAt || !endedAt) return [];
    return [{ breakId, shiftId, label: text(row.label) ?? 'Lunch', startedAt, endedAt, durationSeconds: nonNegativeInt(row.duration_seconds) }];
  });
}

export function parseLunchReport(data: unknown): ClockLunchReport | null {
  const row = record(record(data)?.lunch_report);
  const reportId = id(row?.id);
  const shiftId = id(row?.shift_id);
  const recordedAt = isoInstant(row?.recorded_at);
  if (!row || !reportId || !shiftId || !recordedAt) return null;
  return { id: reportId, shiftId, breakId: id(row.break_id), recordedAt };
}

export interface PhoneClockState {
  restBreakMinutes?: number;
  breakTypes?: ClockBreakType[];
  /** The breaks the worker can start, built-in or company-defined (W-B). */
  breakOptions?: ClockBreakOption[];
  /** The after-lunch "did you do any work?" question is asked (W-B; off by default). */
  mealReliefQuestion?: boolean;
  /** Finished unpaid lunches the worker can still report working through (W-B). */
  reportableLunches?: ClockReportableLunch[];
  status: ClockStatusKind;
  canClock: boolean;
  /** True only while this company's time cutoff is on (its mode is not off); false/omitted skips GET /employee/clock/cutoff_notice. */
  cutoffControlsEnabled?: boolean;
  timezone: string;
  serverNow: string;
  /** Browser time (ms) when this response was received; pairs with `serverNow` so a cached remount still reads the right offset. */
  observedAtMs: number;
  /**
   * performance.now() when this response was received, when available. Time
   * since then is measured on this monotonic clock, so changing the phone's
   * clock mid-shift can't move a running timer.
   */
  observedAtMonotonicMs?: number;
  localDate: string;
  activeShift: ClockShift | null;
  recentShifts: ClockShift[];
  workChoices?: ClockAvailableWorkChoices;
  scheduleWindow?: ClockScheduleWindow | null;
  practiceChoices?: ClockPracticeChoices | null;
  locationRules?: ClockLocationRules | null;
  /** The company's scheduled clocking rules (p3.02). */
  clockRules?: ClockRulesInfo;
  /** Today's and this workweek's hours against the company's alerts; null when none is set. */
  hoursAlerts?: ClockHoursAlerts | null;
  /** The open shift's current work category and its switches. */
  workCategory?: ClockWorkCategory | null;
}

export interface PhoneClockActionResult {
  action: ClockActionType;
  actionKey: string;
  saved: boolean;
  status: ClockShiftStatus;
  timezone: string;
  punch: ClockPunch | null;
  breakEntry: ClockBreak | null;
  exception: ClockShiftException | null;
  recovery: ClockRecoveryEvent | null;
  shift: ClockShift;
  reviewExceptions: ClockReviewExceptionRef[];
  replayed: boolean;
  /** Undo right after a break start voided that break: it is not a break at all. */
  undone?: boolean;
}

function isoInstant(value: unknown): string | null {
  const raw = text(value);
  if (!raw || !ISO_DATE.test(raw)) return null;
  return Number.isNaN(Date.parse(raw)) ? null : raw;
}

function nonNegativeInt(value: unknown): number | null {
  return typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : null;
}

export function parseClockLocationCheck(value: unknown): ClockLocationCheck | null {
  const row = record(value);
  const result = oneOf(row?.result, ['inside', 'outside', 'refused', 'unavailable', 'no_site_pin'] as const);
  const decision = oneOf(row?.decision, ['allowed', 'allowed_flagged', 'blocked'] as const);
  if (!row || !result || !decision) return null;
  return {
    result,
    decision,
    siteName: text(row.site_name),
    distanceMeters: nonNegativeInt(row.distance_meters),
    radiusMeters: nonNegativeInt(row.radius_meters),
  };
}

export function parseClockLocationRules(value: unknown): ClockLocationRules | null {
  const row = record(value);
  const enforcement = oneOf(row?.enforcement, ['flag', 'require'] as const);
  const unavailableAction = oneOf(row?.unavailable_action, ['block', 'flag'] as const);
  if (!row || !enforcement || !unavailableAction) return null;
  return {
    enforcement,
    unavailableAction,
    pinnedSiteIds: list(row.pinned_site_ids, 'pinned_site_ids').flatMap((item) => id(item) ?? []),
    notice: text(row.notice) ?? 'Your employer checks your location once, when you clock in.',
  };
}

/** The request shape Employee::ClockController#clock_in reads as location. */
export function locationBody(reading: ClockLocationReading): Record<string, unknown> {
  if (reading.status === 'captured') {
    return {
      status: 'captured',
      latitude: reading.latitude,
      longitude: reading.longitude,
      accuracy_meters: reading.accuracyMeters,
    };
  }
  return reading.status === 'unavailable' ? { status: 'unavailable', reason: reading.reason } : { status: 'refused' };
}

export function parseClockPunch(value: unknown): ClockPunch | null {
  const row = record(value);
  const punchId = id(row?.id);
  const punchType = oneOf(row?.punch_type, ['clock_in', 'clock_out'] as const);
  const occurredAt = isoInstant(row?.occurred_at);
  const workDate = isoDate(row?.work_date);
  const workweekStartedOn = isoDate(row?.workweek_started_on);
  const timezone = text(row?.timezone) ?? 'Pacific/Guam';
  if (!row || !punchId || !punchType || !occurredAt || !workDate || !workweekStartedOn) return null;
  return {
    id: punchId,
    punchType,
    captureChannel: text(row.capture_channel) ?? 'phone',
    occurredAt,
    workDate,
    workweekStartedOn,
    timezone,
    locationCheck: parseClockLocationCheck(row.location_check),
  };
}

export function parseClockBreak(value: unknown): ClockBreak | null {
  const row = record(value);
  const breakId = id(row?.id);
  const breakType = oneOf(row?.break_type, ['paid_rest', 'unpaid_meal', 'on_duty_meal'] as const);
  const status = oneOf(row?.status, ['active', 'completed'] as const);
  const startedAt = isoInstant(row?.started_at);
  const startWorkDate = isoDate(row?.start_work_date);
  const workweekStartedOn = isoDate(row?.workweek_started_on);
  const timezone = text(row?.timezone) ?? 'Pacific/Guam';
  if (!row || !breakId || !breakType || !status || !startedAt || !startWorkDate || !workweekStartedOn) return null;
  return {
    id: breakId,
    // 0 from Dec 26, 2026 (a lunch of any length is unpaid); 1800 on a lunch recorded earlier.
    minimumUnpaidMealSeconds: nonNegativeInt(row.minimum_unpaid_meal_seconds) ?? 0,
    breakType,
    captureChannel: text(row.capture_channel) ?? 'phone',
    status,
    startedAt,
    endedAt: isoInstant(row.ended_at),
    startWorkDate,
    endWorkDate: isoDate(row.end_work_date),
    workweekStartedOn,
    timezone,
    durationSeconds: nonNegativeInt(row.duration_seconds),
    fullyRelieved: typeof row.fully_relieved === 'boolean' ? row.fully_relieved : null,
    paid: row.paid !== false,
    qualifyingUnpaidMeal: bool(row.qualifying_unpaid_meal),
    notes: text(row.notes),
    breakTypeLabel: text(row.break_type_label),
    companyBreakTypeId: id(row.company_break_type_id),
    mealReliefSource: text(row.meal_relief_source),
  };
}

export function parseClockBreakTotals(value: unknown, fallbackPaid = 0, fallbackUnpaid = 0): ClockBreakTotals {
  const row = record(value);
  return {
    paidRestSeconds: nonNegativeInt(row?.paid_rest_seconds) ?? 0,
    unpaidMealSeconds: nonNegativeInt(row?.unpaid_meal_seconds) ?? 0,
    onDutyMealSeconds: nonNegativeInt(row?.on_duty_meal_seconds) ?? 0,
    qualifyingUnpaidMealSeconds: nonNegativeInt(row?.qualifying_unpaid_meal_seconds) ?? 0,
    paidBreakSeconds: nonNegativeInt(row?.paid_break_seconds) ?? fallbackPaid,
    unpaidBreakSeconds: nonNegativeInt(row?.unpaid_break_seconds) ?? fallbackUnpaid,
    qualifyingUnpaidMealCount: nonNegativeInt(row?.qualifying_unpaid_meal_count) ?? 0,
  };
}

export function parseClockException(value: unknown): ClockShiftException | null {
  const row = record(value);
  const exceptionId = id(row?.id);
  const exceptionType = oneOf(row?.exception_type, [
    'meal_waiver',
    'split_shift_emergency',
    ...CLOCK_REVIEW_EXCEPTION_TYPES,
  ] as const);
  const recordedAt = isoInstant(row?.recorded_at);
  const workDate = isoDate(row?.work_date);
  const workweekStartedOn = isoDate(row?.workweek_started_on);
  const reason = text(row?.reason);
  const evidenceSummary = text(row?.evidence_summary);
  if (!row || !exceptionId || !exceptionType || !recordedAt || !workDate || !workweekStartedOn || !reason || !evidenceSummary) {
    return null;
  }
  const authorityKind = oneOf(row.authority_kind, ['worker_report', 'employer_attestation'] as const) ?? 'worker_report';
  const authorizationStatus = oneOf(
    row.authorization_status,
    ['effective', 'pending_employer_attestation', 'pending_employer_approval', 'ineligible', 'not_applicable'] as const,
  ) ?? (isClockReviewException(exceptionType)
    ? 'not_applicable'
    : bool(row.effective_eligible) ? 'effective' : exceptionType === 'meal_waiver' ? 'pending_employer_attestation' : 'pending_employer_approval');
  return {
    id: exceptionId,
    exceptionType,
    authorityKind,
    captureChannel: text(row.capture_channel) ?? 'phone',
    relatedShiftId: id(row.related_shift_id),
    recordedAt,
    workDate,
    workweekStartedOn,
    timezone: text(row.timezone) ?? 'Pacific/Guam',
    workerConsented: bool(row.worker_consented),
    employerConsented: bool(row.employer_consented),
    extraordinaryEmergency: bool(row.extraordinary_emergency),
    reason,
    evidenceSummary,
    actorName: text(row.actor_name) ?? text(row.actor_label) ?? 'Recorded user',
    actorLabel: text(row.actor_label),
    authorizationStatus,
    effectiveEligible: bool(row.effective_eligible),
  };
}

/** performance.now(), or null where the browser has no monotonic clock. */
export function monotonicNowMs(): number | null {
  return typeof performance !== 'undefined' && typeof performance.now === 'function' ? performance.now() : null;
}

/**
 * The server's "now": its timestamp from the last read plus the time elapsed
 * since, measured on the monotonic clock so a phone clock changed mid-shift
 * can't move it. Without a monotonic reading it falls back to the device
 * clock's fixed offset from the server.
 */
export function serverNowMs(state: { serverNow: string; observedAtMs: number; observedAtMonotonicMs?: number }): number {
  const server = Date.parse(state.serverNow);
  if (Number.isNaN(server)) return Date.now();
  const monotonic = monotonicNowMs();
  if (monotonic !== null && typeof state.observedAtMonotonicMs === 'number') {
    return server + Math.max(0, monotonic - state.observedAtMonotonicMs);
  }
  return server + (Date.now() - state.observedAtMs);
}

export function parseClockRecovery(value: unknown): ClockRecoveryEvent | null {
  const row = record(value);
  const recoveryId = id(row?.id);
  const recoveryKind = oneOf(row?.recovery_kind, ['outage_shift', 'missed_clock_out'] as const);
  const recoverySource = oneOf(row?.recovery_source, ['outage', 'missed_punch', 'device_offline', 'location_blocked'] as const);
  const reason = text(row?.reason);
  const occurredAt = isoInstant(row?.occurred_at);
  const workDate = isoDate(row?.work_date);
  const workweekStartedOn = isoDate(row?.workweek_started_on);
  if (!row || !recoveryId || !recoveryKind || !recoverySource || !reason || !occurredAt || !workDate || !workweekStartedOn) {
    return null;
  }
  const changes = record(row.changes_summary);
  return {
    id: recoveryId,
    recoveryKind,
    recoverySource,
    entryKind: row.entry_kind === 'completed_work' ? 'completed_work' : 'recovery',
    reason,
    occurredAt,
    workDate,
    workweekStartedOn,
    timezone: text(row.timezone) ?? 'Pacific/Guam',
    actorName: text(row.actor_name) ?? 'Recorded user',
    changesSummary: {
      summary: text(changes?.summary),
      before: record(changes?.before),
      after: record(changes?.after),
    },
  };
}

export function parseClockPolicySummary(value: unknown): ClockPolicySummary | null {
  const row = record(value);
  if (!row) return null;
  const rawWaivers = record(row.workday_meal_waivers);
  let workdayMealWaivers: ClockPolicySummary['workdayMealWaivers'];
  if (rawWaivers) {
    workdayMealWaivers = {};
    for (const [dateKey, entryVal] of Object.entries(rawWaivers)) {
      const entry = record(entryVal);
      if (!entry) continue;
      workdayMealWaivers[dateKey] = {
        workDate: isoDate(entry.work_date) ?? dateKey,
        workedSeconds: nonNegativeInt(entry.worked_seconds) ?? 0,
        mealRequired: bool(entry.meal_required),
        mealWaiverEligible: bool(entry.meal_waiver_eligible),
        workerReported: bool(entry.worker_reported),
        employerAttested: bool(entry.employer_attested),
        pendingEmployerAttestation: bool(entry.pending_employer_attestation),
        effective: bool(entry.effective),
      };
    }
  }
  return {
    elapsedSeconds: nonNegativeInt(row.elapsed_seconds) ?? 0,
    workdayWorkedSeconds: nonNegativeInt(row.workday_worked_seconds) ?? 0,
    qualifyingUnpaidMealTaken: bool(row.qualifying_unpaid_meal_taken),
    onDutyMealTaken: bool(row.on_duty_meal_taken),
    mealRequired: bool(row.meal_required),
    mealWaiverEligible: bool(row.meal_waiver_eligible),
    mealWaiverRecorded: bool(row.meal_waiver_recorded),
    mealWaiverEmployerAttested: bool(row.meal_waiver_employer_attested),
    mealWaiverPendingEmployerAttestation: bool(row.meal_waiver_pending_employer_attestation),
    mealWaiverEffective: bool(row.meal_waiver_effective),
    splitShiftDetected: bool(row.split_shift_detected),
    splitShiftSpanSeconds: nonNegativeInt(row.split_shift_span_seconds),
    splitShiftExceeds14Hours: bool(row.split_shift_exceeds_14_hours),
    overnightSplitShift: bool(row.overnight_split_shift),
    splitShiftEmergencyRecorded: bool(row.split_shift_emergency_recorded),
    splitShiftEmergencyApproved: bool(row.split_shift_emergency_approved),
    splitShiftEmergencyPendingApproval: bool(row.split_shift_emergency_pending_approval),
    splitShiftEmergencyEffective: bool(row.split_shift_emergency_effective),
    ...(workdayMealWaivers ? { workdayMealWaivers } : {}),
  };
}


function parseClockWorkChoice(value: unknown): ClockWorkChoice | null {
  const row = record(value);
  if (!row) return null;
  const choiceId = id(row.id);
  const shiftId = id(row.shift_id);
  const punchId = id(row.punch_id);
  const workerAssignmentId = id(row.worker_assignment_id);
  const assignmentVersion = typeof row.assignment_version === 'number' && Number.isInteger(row.assignment_version) && row.assignment_version >= 1
    ? row.assignment_version
    : null;
  const siteId = id(row.site_id);
  const siteName = text(row.site_name);
  const workCategoryId = id(row.work_category_id);
  const workCategoryName = text(row.work_category_name);
  const recordedAt = isoInstant(row.recorded_at);
  const workDate = isoDate(row.work_date);
  if (!choiceId || !shiftId || !punchId || !workerAssignmentId || assignmentVersion === null || !siteId || !siteName || !workCategoryId || !workCategoryName || !recordedAt || !workDate) {
    return null;
  }
  return {
    id: choiceId,
    shiftId,
    punchId,
    workerAssignmentId,
    assignmentVersion,
    siteId,
    siteName,
    siteStatus: text(row.site_status) ?? 'archived',
    workCategoryId,
    workCategoryName,
    workCategoryStatus: text(row.work_category_status) ?? 'archived',
    scheduleId: id(row.schedule_id),
    scheduleName: text(row.schedule_name),
    scheduleStatus: text(row.schedule_status),
    reviewGroupId: id(row.review_group_id),
    reviewGroupName: text(row.review_group_name),
    reviewGroupStatus: text(row.review_group_status),
    recordedAt,
    workDate,
    timezone: text(row.timezone) ?? 'Pacific/Guam',
  };
}

function parsePracticeOptions(value: unknown, withInternal = true): ClockPracticeOption[] {
  return Array.isArray(value)
    ? value.flatMap((item) => {
      const entry = record(item);
      const optionId = id(entry?.id);
      const name = text(entry?.name);
      return entry && optionId && name ? [{ id: optionId, name, internal: withInternal && entry.internal === true }] : [];
    })
    : [];
}

function parseClockPracticeChoices(value: unknown): ClockPracticeChoices | null {
  const row = record(value);
  if (!row) return null;
  const catalog = record(row.catalog);
  return {
    revision: text(catalog?.revision),
    syncedAt: text(catalog?.synced_at),
    stale: catalog?.stale === true,
    clients: parsePracticeOptions(row.clients),
    categories: parsePracticeOptions(row.categories),
    tasks: Array.isArray(row.tasks)
      ? row.tasks.flatMap((item) => {
        const entry = record(item);
        const taskId = id(entry?.id);
        const categoryId = id(entry?.category_id);
        const name = text(entry?.name);
        return entry && taskId && categoryId && name ? [{ id: taskId, categoryId, name }] : [];
      })
      : [],
  };
}

function parseClockPracticeChoice(value: unknown): ClockPracticeChoice | null {
  const row = record(value);
  if (!row) return null;
  const choiceId = id(row.id);
  const clientId = id(row.client_id);
  const clientName = text(row.client_name);
  const workDate = isoDate(row.work_date);
  if (!choiceId || !clientId || !clientName || !workDate) return null;
  return {
    id: choiceId,
    clientId,
    clientName,
    clientStatus: text(row.client_status),
    internal: row.internal === true,
    categoryId: id(row.category_id),
    categoryName: text(row.category_name),
    categoryStatus: text(row.category_status),
    taskId: id(row.task_id),
    taskName: text(row.task_name),
    taskStatus: text(row.task_status),
    workDate,
  };
}

function parseClockSiteOptions(value: unknown): ClockSiteOption[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((item) => {
    const entry = record(item);
    const siteId = id(entry?.id);
    const name = text(entry?.name);
    if (!entry || !siteId || !name) return [];
    return [{
      id: siteId,
      name,
      code: text(entry.code),
      timezone: text(entry.timezone) ?? 'Pacific/Guam',
      isPrimary: entry.is_primary === true,
    }];
  });
}

function parseClockWorkCategoryOptions(value: unknown): ClockWorkCategoryOption[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((item) => {
    const entry = record(item);
    const categoryId = id(entry?.id);
    const name = text(entry?.name);
    if (!entry || !categoryId || !name) return [];
    return [{
      id: categoryId,
      name,
      code: text(entry.code),
    }];
  });
}

function parseClockAvailableWorkChoices(value: unknown): ClockAvailableWorkChoices | undefined {
  const row = record(value);
  if (!row) return undefined;
  const assignmentVersion = typeof row.assignment_version === 'number' && Number.isInteger(row.assignment_version) && row.assignment_version >= 1
    ? row.assignment_version
    : null;
  const allowedSites = parseClockSiteOptions(row.allowed_sites);
  const allowedWorkCategories = parseClockWorkCategoryOptions(row.allowed_work_categories);
  const history = Array.isArray(row.history)
    ? row.history.flatMap((item): ClockWorkChoiceSnapshot[] => {
      const snap = record(item);
      const version = snap && typeof snap.assignment_version === 'number'
        && Number.isInteger(snap.assignment_version) && snap.assignment_version >= 1
        ? snap.assignment_version
        : null;
      const effectiveFrom = isoInstant(snap?.effective_from);
      if (!snap || version === null || !effectiveFrom) return [];
      return [{
        assignmentVersion: version,
        effectiveFrom,
        effectiveTo: isoInstant(snap.effective_to),
        allowedSites: parseClockSiteOptions(snap.allowed_sites),
        allowedWorkCategories: parseClockWorkCategoryOptions(snap.allowed_work_categories),
      }];
    })
    : undefined;
  return {
    assignmentVersion,
    allowedSites,
    allowedWorkCategories,
    ...(history ? { history } : {}),
  };
}

function parseShiftCategorySwitch(value: unknown): ClockShiftCategorySwitch | null {
  const row = record(value);
  const switchId = id(row?.id);
  const toWorkCategoryName = text(row?.to_work_category_name);
  const switchedAt = isoInstant(row?.switched_at);
  if (!row || !switchId || !toWorkCategoryName || !switchedAt) return null;
  return {
    id: switchId,
    fromWorkCategoryName: text(row.from_work_category_name) ?? 'No work category',
    toWorkCategoryId: id(row.to_work_category_id),
    toWorkCategoryName,
    switchedAt,
  };
}

function parseClockShiftCorrection(value: unknown): ClockShiftCorrection | null {
  const row = record(value);
  if (!row) return null;
  const revisionNumber = nonNegativeInt(row.revision_number);
  const clockedInAt = isoInstant(row.clocked_in_at);
  const clockedOutAt = isoInstant(row.clocked_out_at);
  const clockInWorkDate = isoDate(row.clock_in_work_date);
  const clockOutWorkDate = isoDate(row.clock_out_work_date);
  const workedSeconds = nonNegativeInt(row.worked_seconds);
  if (!revisionNumber || !clockedInAt || !clockedOutAt || !clockInWorkDate || !clockOutWorkDate || workedSeconds === null) return null;
  return {
    revisionNumber,
    clockedInAt,
    clockedOutAt,
    clockInWorkDate,
    clockOutWorkDate,
    workedSeconds,
    paidBreakSeconds: nonNegativeInt(row.paid_break_seconds) ?? 0,
    unpaidBreakSeconds: nonNegativeInt(row.unpaid_break_seconds) ?? 0,
  };
}

export function parseClockShift(value: unknown): ClockShift | null {
  const row = record(value);
  const shiftId = id(row?.id);
  const status = oneOf(row?.status, ['working', 'on_break', 'completed'] as const);
  const clockedInAt = isoInstant(row?.clocked_in_at);
  const clockInWorkDate = isoDate(row?.clock_in_work_date);
  const workweekStartedOn = isoDate(row?.workweek_started_on);
  const timezone = text(row?.timezone) ?? 'Pacific/Guam';
  if (!row || !shiftId || !status || !clockedInAt || !clockInWorkDate || !workweekStartedOn) return null;
  const punches = list(row.punches, 'punches').flatMap((item) => parseClockPunch(item) ?? []);
  const breaks = list(row.breaks, 'breaks').flatMap((item) => parseClockBreak(item) ?? []);
  const exceptions = list(row.exceptions, 'exceptions').flatMap((item) => parseClockException(item) ?? []);
  const recoveries = list(row.recoveries, 'recoveries').flatMap((item) => parseClockRecovery(item) ?? []);
  const paidBreakSeconds = nonNegativeInt(row.paid_break_seconds) ?? 0;
  const unpaidBreakSeconds = nonNegativeInt(row.unpaid_break_seconds) ?? 0;
  return {
    id: shiftId,
    status,
    entrySource: oneOf(row.entry_source, ['manual_recovery', 'kiosk'] as const) ?? 'phone',
    timezone,
    clockedInAt,
    clockedOutAt: isoInstant(row.clocked_out_at),
    clockInWorkDate,
    clockOutWorkDate: isoDate(row.clock_out_work_date),
    workweekStartedOn,
    crossesMidnight: bool(row.crosses_midnight),
    workedSeconds: nonNegativeInt(row.worked_seconds),
    paidBreakSeconds,
    unpaidBreakSeconds,
    breakTotals: parseClockBreakTotals(row.break_totals, paidBreakSeconds, unpaidBreakSeconds),
    activeBreak: parseClockBreak(row.active_break) ?? breaks.find((item) => item.status === 'active') ?? null,
    workChoice: parseClockWorkChoice(row.work_choice),
    workCategorySwitches: list(row.work_category_switches, 'work_category_switches').flatMap((item) => parseShiftCategorySwitch(item) ?? []),
    practiceChoice: parseClockPracticeChoice(row.practice_choice),
    punches,
    breaks,
    exceptions,
    recoveries,
    policySummary: parseClockPolicySummary(row.policy_summary),
    correction: parseClockShiftCorrection(row.correction),
    reviewStatus: oneOf(row.review_status, ['pending', 'approved', 'denied', 'needs_correction'] as const),
  };
}

export function parseClockState(data: unknown): PhoneClockState | null {
  const body = record(data);
  if (!body) return null;
  const status = oneOf(body.status, ['clocked_out', 'working', 'on_break'] as const);
  const serverNow = isoInstant(body.server_now);
  const localDate = isoDate(body.local_date);
  if (!status || !serverNow || !localDate) return null;
  const restBreakMinutes = nonNegativeInt(body.rest_break_minutes) || 15;
  const breakTypes: ClockBreakType[] = Array.isArray(body.break_types)
    ? BREAK_KINDS.filter((type) => list(body.break_types, 'break_types').includes(type))
    : ['unpaid_meal'];
  return {
    status,
    canClock: bool(body.can_clock),
    cutoffControlsEnabled: bool(body.cutoff_controls_enabled),
    restBreakMinutes,
    breakTypes,
    breakOptions: parseClockBreakOptions(body.break_options, breakTypes, { restBreakMinutes }),
    mealReliefQuestion: body.meal_relief_question === true,
    reportableLunches: parseReportableLunches(body.reportable_lunches),
    timezone: text(body.timezone) ?? 'Pacific/Guam',
    serverNow,
    observedAtMs: Date.now(),
    ...(monotonicNowMs() !== null ? { observedAtMonotonicMs: monotonicNowMs()! } : {}),
    localDate,
    activeShift: parseClockShift(body.active_shift),
    recentShifts: list(body.recent_shifts, 'recent_shifts').flatMap((item) => parseClockShift(item) ?? []),
    workChoices: parseClockAvailableWorkChoices(body.work_choices),
    scheduleWindow: parseScheduleWindow(body.schedule_window),
    practiceChoices: parseClockPracticeChoices(body.practice_choices),
    locationRules: parseClockLocationRules(body.location_rules),
    clockRules: parseClockRules(body.clock_rules),
    hoursAlerts: parseHoursAlerts(body.hours_alerts),
    workCategory: parseWorkCategory(body.work_category),
  };
}

export function parseClockActionResult(data: unknown, replayed: boolean): PhoneClockActionResult | null {
  const body = record(data);
  if (!body) return null;
  const action = oneOf(body.action, ['clock_in', 'clock_out', 'break_start', 'break_end', 'record_exception', 'manual_recovery'] as const);
  const actionKey = text(body.action_key);
  const status = oneOf(body.status, ['working', 'on_break', 'completed'] as const);
  const punch = parseClockPunch(body.punch);
  const breakEntry = parseClockBreak(body.break);
  const exception = parseClockException(body.exception);
  const recovery = parseClockRecovery(body.recovery);
  const shift = parseClockShift(body.shift);
  if (!action || !actionKey || !status || !shift) return null;
  if ((action === 'clock_in' || action === 'clock_out') && !punch) return null;
  return {
    action,
    actionKey,
    saved: body.saved !== false,
    status,
    timezone: text(body.timezone) ?? shift.timezone,
    punch,
    breakEntry,
    exception,
    recovery,
    shift,
    reviewExceptions: parseReviewExceptionRefs(body.review_exceptions),
    replayed,
    ...(body.undone === true ? { undone: true } : {}),
  };
}

function parseReviewExceptionRefs(value: unknown): ClockReviewExceptionRef[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((item) => {
    const row = record(item);
    const refId = id(row?.id);
    const exceptionType = oneOf(row?.exception_type, CLOCK_REVIEW_EXCEPTION_TYPES);
    return refId && exceptionType ? [{ id: refId, exceptionType }] : [];
  });
}
