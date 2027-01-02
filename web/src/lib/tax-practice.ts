import { ApiError } from '@/services/api';
import { formatDate } from '@/lib/display-date';
import { formatGuamDate } from '@/lib/utils';
import type {
  TaxClientType, TaxConsentPurpose, TaxCopyDeliveryChannel, TaxDocumentCategory, TaxFilingStatus, TaxImportMode, TaxJurisdiction,
  TaxNoticeCategory, TaxOutcomeStatus, TaxPaymentMethod, TaxPaymentStatus, TaxPortalActionKind, TaxPriority, TaxReturnBill, TaxReturnDetail, TaxReturnFilingStatus, TaxReturnType,
  TaxScanStatus, TaxSignatureStatus,
} from '@/services/tax-practice';

export const TAX_HOME_PATH = '/tax';
export const TAX_CLIENTS_PATH = '/tax/clients';
export const taxClientPath = (id: number, tab?: string) => `/tax/clients/${id}${tab ? `/${tab}` : ''}`;
export const TAX_SETUP_PATH = '/settings/tax-practice';
export const TAX_RETURNS_PATH = '/tax/returns';
export const TAX_LETTERS_PATH = '/tax/letters';
export const PAYROLL_LETTERS_PATH = '/app/agency-notices';
export function canOpenPayrollLetters(user?: { role: string; capabilities: readonly string[] } | null): boolean {
  return user?.role !== 'tax_only' && user?.role !== 'client' && user?.capabilities.includes('payroll_operations') === true;
}

export const TAX_LETTER_ROUTING = 'If one letter covers both, log it in both.';

export const LETTER_AGENCIES: Record<string, string> = {
  guam_drt: 'Guam DRT', guam: 'Guam DRT', irs: 'IRS', federal: 'IRS', ssa: 'Social Security', guam_dol: 'Guam DOL', both: 'Guam DRT and IRS', other: 'Other agency',
};
export const TAX_STAGES_PATH = '/tax/stages';
export const TAX_SERVICE_TYPES_PATH = '/tax/service-types';
export const TAX_IMPORT_PATH = '/tax/import';
export const TAX_OPERATIONS_PATH = '/tax/operations';
export const TAX_DAILY_TASKS_PATH = '/tax/daily-tasks';
export const TAX_TRANSMITTALS_PATH = '/tax/transmittals';
export const TAX_SETTINGS_PATH = '/tax/settings';
export const TAX_AUDIT_LOG_PATH = '/tax/audit-logs';
export const PAYROLL_RUN_BOARD_PATH = '/app/client-inbox?view=runs';
export const taxTransmittalPath = (id: number) => `${TAX_TRANSMITTALS_PATH}/${id}`;
/** Opens New transmittal with the client (and return) already chosen. */
export function newTransmittalPath(clientId: number, returnId?: number): string {
  const params = new URLSearchParams({ new: '1', client: String(clientId) });
  if (returnId) params.set('return', String(returnId));
  return `${TAX_TRANSMITTALS_PATH}?${params.toString()}`;
}
export const taxReturnPath = (id: number, tab?: string) => `${TAX_RETURNS_PATH}/${id}${tab ? `/${tab}` : ''}`;
export const taxInvoicePath = (invoiceId: number, bookId: number, organizationId: number) =>
  `/tools/invoices?invoice=${invoiceId}&finance_book_id=${bookId}&organization_id=${organizationId}`;
/** The return's Documents tab with "Ask for a document" open. */
export const askForDocumentPath = (id: number) => `${taxReturnPath(id, 'documents')}?ask=1`;
/** The returns pipeline filtered to one client, optionally opening a new return for them. */
export const clientReturnsPipelinePath = (clientId: number, create?: 'return') =>
  `${TAX_RETURNS_PATH}?client=${clientId}${create ? `&new=${create}` : ''}`;
/**
 * Every Tax Practice sessionStorage key starts with "tax-practice:" (sign-out
 * clears them all) and names the user and organization, so another sign-in
 * or organization on the same computer never sees them.
 */
export interface TaxStorageScope { user_id: number; organization_id: number }

const storageKey = (scope: TaxStorageScope, name: string) => `tax-practice:${scope.user_id}:${scope.organization_id}:${name}`;

/** Where "All clients" returns, so a client page goes back to the same search and filters (UX-05). */
export const clientListReturnKey = (scope: TaxStorageScope) => storageKey(scope, 'client-list-search');

/** The unsaved new-client draft. It never holds a date of birth or bank number. */
export const newClientDraftKey = (scope: TaxStorageScope) => storageKey(scope, 'new-client-draft');

/** Where "All returns" goes back to, so a return page returns to the same filters (UX-05). */
export const returnListReturnKey = (scope: TaxStorageScope) => storageKey(scope, 'return-list-search');

/** The last Tax page that wasn't a return, so a return goes back to where it was opened from. */
export const returnOriginKey = (scope: TaxStorageScope) => storageKey(scope, 'return-origin');

/** The unsaved new-return draft. */

/** Where the unsaved "New return" form is kept: the return, whoever it's for and the papers, never a birth date. */
export const startReturnDraftKey = (scope: TaxStorageScope) => storageKey(scope, 'start-return-draft');

/** The financial book chosen for invoicing tax returns, when the organization has more than one. */
export const invoiceBookKey = (scope: TaxStorageScope) => storageKey(scope, 'invoice-finance-book');

/** Where the Daily Task Board goes back to: its date and filters (UX-05). */
export const dailyBoardReturnKey = (scope: TaxStorageScope) => storageKey(scope, 'daily-board-search');

/** The unsaved new-task draft for one board date, so a draft never moves to another date. */
export const dailyTaskDraftKey = (scope: TaxStorageScope, day: string) => storageKey(scope, `daily-task-draft:${day}`);

/** The unsaved new-transmittal draft. It names its client, so it never reappears for another one. */
export const newTransmittalDraftKey = (scope: TaxStorageScope) => storageKey(scope, 'new-transmittal-draft');

/** The returns this person put off on Tax Home, for this visit only. */
export const skippedReturnsKey = (scope: TaxStorageScope) => storageKey(scope, 'home-skipped');

/** Where the Board was when a return was opened from it. */
export const boardPlaceKey = (scope: TaxStorageScope) => storageKey(scope, 'returns-board-place');

export type ReturnsView = 'list' | 'board';

// Kept on the computer, so it's still there next time; each person in each firm has their own.
const returnsViewKey = (scope: TaxStorageScope) => storageKey(scope, 'returns-view');

/** Whether this person last chose the List or the Board; undefined until they choose. */
export function readReturnsView(scope: TaxStorageScope): ReturnsView | undefined {
  try {
    const view = globalThis.localStorage?.getItem(returnsViewKey(scope));
    return view === 'list' || view === 'board' ? view : undefined;
  } catch {
    return undefined;
  }
}

export function writeReturnsView(scope: TaxStorageScope, view: ReturnsView): void {
  try {
    globalThis.localStorage?.setItem(returnsViewKey(scope), view);
  } catch {
    // Storage can be unavailable (private mode); the address still says which view it is.
  }
}

export function readTaxSession(key: string): string | null {
  try {
    return globalThis.sessionStorage?.getItem(key) ?? null;
  } catch {
    return null;
  }
}

export function writeTaxSession(key: string, value: string | null): void {
  try {
    if (value === null) globalThis.sessionStorage?.removeItem(key);
    else globalThis.sessionStorage?.setItem(key, value);
  } catch {
    // Storage can be unavailable (private mode); the page still works without it.
  }
}

export function returnListReturnPath(scope: TaxStorageScope): string {
  return `${TAX_RETURNS_PATH}${readTaxSession(returnListReturnKey(scope)) ?? ''}`;
}

/** A list's filters as kept for coming back to it: never the "new" form, never a tax number somebody searched for. */
export function keptListSearch(search: string | URLSearchParams): string {
  const kept = new URLSearchParams(search);
  kept.delete('new');
  if (hasTaxNumber(kept.get('q') ?? '')) kept.delete('q');
  return kept.size ? `?${kept.toString()}` : '';
}

const isReturnPath = (path: string) => /^\/tax\/returns\/\d+(\/|\?|$)/.test(path);

/** Keeps the Tax page someone is on, filters included, unless it is a return itself. */
export function rememberReturnOrigin(scope: TaxStorageScope, path: string): void {
  if (isReturnPath(path)) return;
  const [pathname, search] = path.split('?');
  writeTaxSession(returnOriginKey(scope), `${pathname}${keptListSearch(search ?? '')}`);
}

const ORIGIN_LABELS: [RegExp, string][] = [
  [/^\/tax\/?$/, 'Home'], [/^\/tax\/returns\/?$/, 'Returns'], [/^\/tax\/clients\/\d+/, 'Client'], [/^\/tax\/clients\/?$/, 'Clients'],
  [/^\/tax\/letters\/?$/, 'Letters'],
  [/^\/tax\/daily-tasks/, 'Daily tasks'], [/^\/tax\/transmittals/, 'Transmittals'], [/^\/tax\/audit-logs/, 'Activity log'],
];

/** Where a return's back link goes and what it says: the page it was opened from, or the Returns list as it was last filtered. */
export function returnOrigin(scope: TaxStorageScope): { path: string; label: string } {
  const stored = readTaxSession(returnOriginKey(scope)) ?? '';
  const [pathname] = stored.split('?');
  const label = ORIGIN_LABELS.find(([pattern]) => pattern.test(pathname))?.[1];
  if (!label || label === 'Returns') {
    const path = label ? stored : returnListReturnPath(scope);
    return { path, label: new URLSearchParams(path.split('?')[1]).get('type') === 'notice' ? 'Letters' : 'Returns' };
  }
  return { path: stored, label };
}

export function clientListReturnPath(scope: TaxStorageScope): string {
  try {
    const search = globalThis.sessionStorage?.getItem(clientListReturnKey(scope));
    return `${TAX_CLIENTS_PATH}${search ?? ''}`;
  } catch {
    return TAX_CLIENTS_PATH;
  }
}
export const taxSetupPath = (organizationId?: number | null) =>
  organizationId ? `${TAX_SETUP_PATH}?organization=${organizationId}` : TAX_SETUP_PATH;

export const CLIENT_TYPE_LABELS: Record<TaxClientType, string> = { individual: 'Individual', business: 'Business' };

export const FILING_STATUS_LABELS: Record<TaxFilingStatus, string> = {
  single: 'Single',
  married_filing_jointly: 'Married filing jointly',
  married_filing_separately: 'Married filing separately',
  head_of_household: 'Head of household',
  qualifying_surviving_spouse: 'Qualifying surviving spouse',
};

export const IMPORT_MODE_LABELS: Record<TaxImportMode, { label: string; detail: string }> = {
  onboarding: { label: 'Add my client list', detail: 'Your practice’s own clients. The usual choice.' },
  sample_onboarding: { label: 'Sample or practice list', detail: 'Made-up clients for training or a demo.' },
  live_migration: {
    label: 'Move clients from another system',
    detail: 'Real client records moved from another tax system. Not allowed in a demo organization.',
  },
};

export const RETURN_TYPE_LABELS: Record<TaxReturnType | string, string> = {
  individual: 'Individual', business: 'Business', amended: 'Amended', prior_year: 'Prior year',
  extension: 'Extension', notice: 'Notice response', other: 'Other',
};

interface ReturnNameParts { tax_year: number; return_type: string; form_type: string | null }

/** The full name of a return, for dialogs, checkboxes and messages. */
export function returnTitle(item: ReturnNameParts): string {
  const name = letterSubject(item);
  return `${item.tax_year} ${RETURN_TYPE_LABELS[item.return_type] ?? 'Return'}${name ? ` · ${item.return_type === 'notice' ? '' : 'Form '}${name}` : ''}`;
}

/** The short name that fits one line of the list, such as "2026 1040". */
export function shortReturnTitle(item: ReturnNameParts): string {
  if (item.return_type === 'notice') return `${item.tax_year} ${letterSubject(item) ?? 'Letter'}`;
  const form = item.form_type && item.form_type !== 'general' ? item.form_type : RETURN_TYPE_LABELS[item.return_type] ?? 'Return';
  return `${item.tax_year} ${form}`;
}

/** A stage's own color, or gray for a return with no stage or a stage with no color. */
export const stageColor = (color?: string | null): string => color ?? '#64748B';

/** A light wash of the stage's own color with text dark enough to read on it, whatever color the firm picked. */
export function stageStyle(color?: string | null): { backgroundColor: string; borderColor: string; color: string } {
  const own = stageColor(color);
  return {
    backgroundColor: `color-mix(in srgb, ${own} 14%, #fff)`,
    borderColor: `color-mix(in srgb, ${own} 35%, #fff)`,
    color: `color-mix(in srgb, ${own} 40%, #020617)`,
  };
}

export const JURISDICTION_LABELS: Record<TaxJurisdiction | string, string> = {
  guam: 'Guam (DRT)', federal: 'Federal (IRS)', both: 'Guam and federal', other: 'Other agency',
};

export function returnAgency(item: { agency_name?: string | null; jurisdiction: string }): string {
  return item.agency_name ?? JURISDICTION_LABELS[item.jurisdiction] ?? 'Agency';
}

/** What a letter is about; nothing for one nobody has described yet. */
export function letterSubject(item: { form_type: string | null }): string | null {
  return item.form_type && !['general', 'Letter to read'].includes(item.form_type) ? item.form_type : null;
}

/** Which letter it is, in one line: "Letter CP2000 · IRS · Proposed changes to your return". */
export function letterLine(item: { form_type: string | null; notice_number?: string | null; agency_name?: string | null; jurisdiction: string }): string {
  return [['Letter', item.notice_number?.trim()].filter(Boolean).join(' '), returnAgency(item), letterSubject(item)].filter(Boolean).join(' · ');
}

export const TAX_DATE_ERROR = 'Enter a date with a year from 1990 to 2100.';
export const validTaxDate = (value: string): boolean => /^(199[0-9]|20[0-9]{2}|2100)-[0-9]{2}-[0-9]{2}$/.test(value);

export const PRIORITY_LABELS: Record<TaxPriority, string> = { normal: 'Normal', high: 'High', urgent: 'Urgent' };

export const RETURN_FILING_STATUS_LABELS: Record<TaxReturnFilingStatus, string> = {
  not_filed: 'Not filed', ready_to_file: 'Ready to file', filed_drt: 'Filed with Guam DRT', filed_irs: 'Filed with the IRS',
  paper_filed: 'Paper filed', accepted: 'Accepted', rejected: 'Rejected',
};
/** Recording one of these needs a signed or waived signature first. */
export const FILED_STATUSES: TaxReturnFilingStatus[] = ['filed_drt', 'filed_irs', 'paper_filed', 'accepted', 'rejected'];

export const SIGNATURE_STATUS_LABELS: Record<TaxSignatureStatus, string> = {
  not_needed: 'Not needed yet', requested: 'Requested', signed: 'Signed', waived: 'Waived',
};

export const signatureComplete = (status?: TaxSignatureStatus | null) => status === 'signed' || status === 'waived';

export const OUTCOME_LABELS: Record<TaxOutcomeStatus, string> = {
  unknown: 'Not known yet', refund: 'Refund', tax_due: 'Tax due', no_balance: 'No balance',
};

export const PAYMENT_STATUS_LABELS: Record<TaxPaymentStatus, string> = {
  unpaid: 'Unpaid', partially_paid: 'Partly paid', paid: 'Paid', waived: 'Fee waived',
};

export const PAYMENT_METHOD_LABELS: Record<TaxPaymentMethod, string> = { cash: 'Cash', check: 'Check', card: 'Card', other: 'Other' };

export const NOTICE_CATEGORY_LABELS: Record<TaxNoticeCategory, string> = {
  income_tax: 'Income tax', guam_grt: 'Guam GRT', other: 'Other tax notice',
};

export const INCOME_SOURCE_LABELS: Record<string, string> = {
  w2: 'W-2 wages', '1099': '1099', '1099_misc': '1099-MISC', '1099_int': '1099-INT (interest)', '1099_div': '1099-DIV (dividends)',
  '1099_nec': '1099-NEC (contract work)', '1099_r': '1099-R (retirement)', '1099_ssa': 'SSA-1099 (Social Security)',
  business: 'Business income', rental: 'Rental income', investment: 'Investment income', retirement: 'Retirement income',
  social_security: 'Social Security', other: 'Other income',
};

export const DOCUMENT_CATEGORY_LABELS: Record<TaxDocumentCategory, string> = {
  w2: 'W-2', '1099_int': '1099-INT (interest)', '1099_div': '1099-DIV (dividends)', '1099': 'Other 1099', id: 'Photo ID', prior_return: 'Prior-year return', draft_return: 'Draft return',
  final_return: 'Final return', tax_notice: 'Tax notice', organizer: 'Organizer', supporting_statement: 'Supporting statement',
  other: 'Other',
};

/** In the order staff pick from ('1099' would otherwise jump to the front of an object's keys). */
export const DOCUMENT_CATEGORIES: readonly TaxDocumentCategory[] = [
  'w2', '1099_int', '1099_div', '1099', 'id', 'prior_return', 'draft_return', 'final_return', 'tax_notice', 'organizer',
  'supporting_statement', 'other',
];

/** What kind of document a name or file name most likely is, so most need no change. */
export function guessDocumentCategory(name: string): TaxDocumentCategory {
  const lower = name.toLowerCase();
  if (/(^|[^a-z0-9])w-?2([^0-9]|$)/.test(lower)) return 'w2';
  if (/1099[-_ ]?int(?![a-z])/.test(lower)) return '1099_int';
  if (/1099[-_ ]?div(?![a-z])/.test(lower)) return '1099_div';
  if (lower.includes('1099')) return '1099';
  return 'other';
}

/** Common things to ask a client for, in the words the client reads. */
export const DOCUMENT_ASK_SUGGESTIONS: readonly { label: string; category: TaxDocumentCategory }[] = [
  { label: 'W-2', category: 'w2' },
  { label: '1099-INT', category: '1099_int' },
  { label: '1099-DIV', category: '1099_div' },
  { label: 'Photo ID', category: 'id' },
  { label: 'Last year’s return', category: 'prior_return' },
  { label: 'Letter from a tax agency', category: 'tax_notice' },
  { label: 'Tax organizer', category: 'organizer' },
];

/** The document type for something staff typed: a suggestion's own, or a guess from the name. */
export function askCategory(label: string): TaxDocumentCategory {
  const typed = label.trim().toLowerCase();
  return DOCUMENT_ASK_SUGGESTIONS.find((item) => item.label.toLowerCase() === typed)?.category ?? guessDocumentCategory(typed);
}

export const SCAN_STATUS_LABELS: Record<TaxScanStatus, { label: string; detail: string; variant: 'success' | 'warning' | 'danger' | 'default' }> = {
  clean: { label: 'Safe to open', detail: 'The virus check found it clean.', variant: 'success' },
  pending: { label: 'Checking for viruses', detail: 'It opens once the virus check finds it clean, usually within a minute.', variant: 'warning' },
  not_scanned: { label: 'Waiting for scan', detail: 'It opens once the virus check finds it clean.', variant: 'warning' },
  infected: { label: 'Blocked: virus found', detail: 'The virus check found a threat, so nobody can open it. Delete it and ask for a clean copy.', variant: 'danger' },
  error: { label: 'Scan failed', detail: 'The virus check couldn’t finish, so it can’t be opened. Delete it and upload it again.', variant: 'danger' },
};

export const PORTAL_ACTION_LABELS: Record<TaxPortalActionKind, string> = {
  none: 'Nothing for the client to do', documents_needed: 'Client sends documents', ready_to_sign: 'Client signs',
  ready_for_pickup: 'Ready for client pickup',
};

export const CONSENT_PURPOSES: Record<TaxConsentPurpose, { kind: 'use' | 'disclosure'; label: string; detail: string; clientWide: boolean }> = {
  payroll_entity_link: {
    kind: 'use', label: 'Link this business to its Payroll company', clientWide: true,
    detail: 'Lets your team see this business’s tax returns next to its payroll. Covers the whole client.',
  },
  advisory_cross_service: {
    kind: 'use', label: 'Use tax information for other work, like bookkeeping', clientWide: false,
    detail: 'Lets your own firm use it for other services, such as bookkeeping, payroll, advice or billing.',
  },
  third_party_disclosure: {
    kind: 'disclosure', label: 'Share tax information with a named third party', clientWide: false,
    detail: 'For example, a lender or another adviser the taxpayer names.',
  },
  portal_third_party_access: {
    kind: 'disclosure', label: 'Let someone else see the return in the client portal', clientWide: false,
    detail: 'For a person without their own legal authority over this return.',
  },
};

export const COPY_DELIVERY_LABELS: Record<TaxCopyDeliveryChannel, string> = {
  email: 'By email', portal: 'In the client portal', in_person: 'In person', mail: 'By mail',
};

/**
 * Whether it is filed now (a letter: answered). The day it was filed stays on
 * a return that was rejected or put back to ready, so the day alone says nothing.
 */
export function isFiledNow(item: { filing_status?: string | null }): boolean {
  return item.filing_status !== 'rejected' && (FILED_STATUSES as string[]).includes(item.filing_status ?? '');
}

/** "Filed Feb 3, 2027", or "Answered Feb 3, 2027" for a letter. Empty until it is. */
export function returnFiledText(item: { filed_at?: string | null; filing_status?: string | null; return_type?: string }): string {
  if (!isFiledNow(item)) return '';
  const done = item.return_type === 'notice' ? 'Answered' : 'Filed';
  return item.filed_at ? `${done} ${formatGuamDate(item.filed_at)}` : done;
}

/** A due date is a calendar day in Guam time (noted once per page subtitle). */
export function guamDueLabel(day?: string | null): string {
  const label = formatDate(day);
  return label || 'No due date';
}

export interface WorkflowStageLike {
  id?: number | null;
  name?: string | null;
  slug?: string | null;
  is_terminal?: boolean;
  portal_action_kind?: string | null;
  platform_default_key?: string | null;
  is_review_stage?: boolean;
}

/**
 * Resolve a return's embedded stage reference against the full workflow-stage
 * list by ID so immutable `platform_default_key` and `portal_action_kind` stay
 * intact even when a practice renames a default stage's name and slug.
 */
export function resolveWorkflowStage<T extends WorkflowStageLike>(
  stage: T | null | undefined,
  stagesById?: ReadonlyMap<number, WorkflowStageLike>,
): T | null | undefined {
  if (!stage || stage.id == null || !stagesById) return stage;
  const full = stagesById.get(stage.id);
  if (!full) return stage;
  return {
    ...stage,
    platform_default_key: stage.platform_default_key ?? full.platform_default_key,
    portal_action_kind: stage.portal_action_kind ?? full.portal_action_kind,
  };
}

/** Whether being in a stage means waiting for review. The server says so, as a firm may use a stage of its own for it. */
export function isInReviewStage(
  stage?: WorkflowStageLike | null,
): boolean {
  if (!stage) return false;
  if (stage.is_review_stage !== undefined) return stage.is_review_stage;
  if (stage.slug === 'in_review' || stage.platform_default_key === 'in_review') return true;
  return (stage.name ?? '').trim().toLowerCase() === 'in review';
}

/** What a move from the List or the Board asks first, if anything: who reviews it, and whether the client is emailed. */
type MovingReturn = { return_type: string; reviewed_by?: { id: number | null } | null };
/** A letter never needs a review, so it never asks who does it. */
export const asksForReviewer = (item: MovingReturn, stage: WorkflowStageLike): boolean =>
  isInReviewStage(stage) && item.return_type !== 'notice' && !item.reviewed_by?.id;
export const asksBeforeMove = (item: MovingReturn, stage: WorkflowStageLike & { notify_client: boolean }): boolean =>
  asksForReviewer(item, stage) || stage.notify_client;

/** Whether a return is where it gets approved and nobody has yet. A letter never needs a review. */
export function isWaitingForApproval(item: { return_type: string; review?: { in_review: boolean; approved_by: string | null } | null }): boolean {
  return item.return_type !== 'notice' && item.review?.in_review === true && !item.review.approved_by;
}

/** Whether a workflow stage is the practice's "Ready for Pickup" stage. */
export function isReadyForPickupStage(
  stage?: WorkflowStageLike | null,
): boolean {
  if (!stage) return false;
  if (stage.slug === 'ready_for_pickup' || stage.platform_default_key === 'ready_for_pickup' || stage.portal_action_kind === 'ready_for_pickup') return true;
  return (stage.name ?? '').trim().toLowerCase() === 'ready for pickup';
}

/** Whether a return currently has an unpaid balance due. */
export function hasUnpaidBalance(item: { balance_due_cents?: number | null; payment_status?: string | null }): boolean {
  return (item.balance_due_cents ?? 0) > 0 && item.payment_status !== 'waived';
}

/** Whether a return is currently waiting for a specific user to review it. */
export function isWaitingForReviewer(
  item: { stage?: WorkflowStageLike | null; reviewed_by?: { id: number | null } | null },
  userId: number,
  stagesById?: ReadonlyMap<number, WorkflowStageLike>,
): boolean {
  const stage = resolveWorkflowStage(item.stage, stagesById);
  return !stage?.is_terminal && isInReviewStage(stage) && item.reviewed_by?.id === userId;
}

/** Auto-generate a valid internal stage code from a plain-English stage name. */
export function stageSlugFromName(name: string): string {
  const normalized = name.toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '');
  const prefixed = /^[a-z]/.test(normalized) ? normalized : `stage_${normalized || 'custom'}`;
  return prefixed.slice(0, 60).replace(/_+$/, '') || 'stage';
}

/** Today's calendar date in Guam (ChST), as YYYY-MM-DD. */
export function guamToday(now = new Date()): string {
  return new Intl.DateTimeFormat('en-CA', { timeZone: 'Pacific/Guam', year: 'numeric', month: '2-digit', day: '2-digit' }).format(now);
}

/** The Guam calendar day a moment falls on, as YYYY-MM-DD. */
export const guamDayOf = (timestamp: string): string => guamToday(new Date(timestamp));

/** New returns default to last year from January through April (finishing last year's returns), then this year. */
export function defaultTaxYear(today: string = guamToday()): string {
  const [year, month] = today.split('-').map(Number);
  return String(month <= 4 ? year - 1 : year);
}

/** The start of a Guam calendar day, as an ISO timestamp the server reads unambiguously. */
export function guamDayStart(day: string): string {
  return `${day}T00:00:00+10:00`;
}

const MONEY = new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' });

export function formatCents(cents?: number | null): string {
  return MONEY.format((cents ?? 0) / 100);
}

/** "1,234.50" or "$12" to whole cents; null for anything that isn't a non-negative amount with at most two decimals. */
export function parseDollarsToCents(value: string): number | null {
  const text = value.replace(/[$,\s]/g, '');
  if (text === '') return 0;
  if (!/^\d+(\.\d{1,2})?$/.test(text)) return null;
  const [whole, fraction = ''] = text.split('.');
  const cents = Number(whole) * 100 + Number(fraction.padEnd(2, '0'));
  return Number.isSafeInteger(cents) ? cents : null;
}

/** What the client owes on a return: the server's one answer, or the return's own amounts from a server that doesn't send it yet. */
export function billOf(source: {
  bill?: TaxReturnBill; final_fee_cents?: number | null; amount_paid_cents?: number; balance_due_cents?: number; credit_cents?: number; bill_due_on?: string | null;
}): TaxReturnBill {
  return source.bill ?? {
    source: 'return', fee_cents: source.final_fee_cents ?? 0, paid_cents: source.amount_paid_cents ?? 0, credit_cents: 0,
    overpaid_cents: source.credit_cents ?? 0, balance_cents: source.balance_due_cents ?? 0, due_on: source.bill_due_on ?? null,
  };
}

export function billAction(taxReturn: TaxReturnDetail): string | undefined {
  const bill = billOf(taxReturn);
  if (bill.source === 'voided_invoice') return undefined;
  if (taxReturn.linked_invoice_id) return 'Open the invoice';
  if (bill.balance_cents <= 0 || taxReturn.bill_delivery?.blocked_by_invoice) return undefined;
  const last = taxReturn.bill_delivery?.last;
  if (last?.status === 'pending' && !last.changed) return undefined;
  if (taxReturn.bill_delivery?.test_capture) return last ? 'Prepare another test bill' : 'Prepare the test bill';
  return last ? 'Send it again' : 'Send the bill';
}

export const billClientName = (taxReturn: TaxReturnDetail): string =>
  taxReturn.client?.short_name ?? taxReturn.client_display_name ?? 'the client';

export function billResult(taxReturn: TaxReturnDetail): string | undefined {
  const delivery = taxReturn.bill_delivery;
  const last = delivery?.last;
  if (!last) return undefined;
  const name = billClientName(taxReturn);
  const date = formatGuamDate(last.at, { month: 'short', day: 'numeric' });
  const shown = last.method === 'portal' && delivery.portal_shown;
  switch (last.status) {
    case 'sent':
      if (!last.test_capture) return `Bill sent to ${name} on ${date}.`;
      return 'Test email recorded.';
    case 'printed': return `Printed on ${date} to give to ${name}.`;
    case 'pending':
      if (last.test_capture) return shown ? `Shown to ${name}. Test email queued.` : 'Test bill email queued.';
      return shown ? `Shown to ${name}. Email queued.` : `Bill email to ${name} queued.`;
    case 'captured': return shown ? `Shown to ${name}, no email sent. Test email captured.` : 'Test email captured. No email sent to the client.';
    default: {
      const result = shown ? `Shown to ${name}, no email sent.` : 'No bill email sent.';
      const reason = last.skip_label ?? (last.status === 'failed' ? 'The email couldn’t be delivered' : undefined);
      return reason ? `${result} ${reason}.` : result;
    }
  }
}

export const INVOICE_VOIDED = 'This invoice was voided. Unlink it or make a new one.';

/** 32 hex characters naming one attempt, so a retry after a lost answer is recorded once. */
export function requestKey(): string {
  return Array.from(crypto.getRandomValues(new Uint8Array(16)), (byte) => byte.toString(16).padStart(2, '0')).join('');
}

export function centsToDollarsInput(cents?: number | null): string {
  if (!cents) return '';
  return (cents / 100).toFixed(2);
}

export function formatFileSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} bytes`;
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

/** Staff uploads to the Tax Documents Vault: 50 MB per file (TaxReturnDocument::MAX_BYTES). */
export const TAX_DOCUMENT_MAX_BYTES = 50 * 1024 * 1024;

/** Columns the importer accepts, in template order. */
export const IMPORT_TEMPLATE_COLUMNS = [
  'client_type', 'first_name', 'last_name', 'business_name', 'email', 'phone', 'mailing_address', 'filing_status',
  'notification_preference', 'spouse_name', 'has_tax_returns', 'is_new_client', 'has_prior_year_return',
  'has_crypto_transactions', 'denied_eic_actc', 'denied_eic_actc_year', 'changes_from_prior_year', 'other_income', 'comments',
];

/** A template with one fictional example row per client type. */
export function importTemplateCsv(): string {
  const rows = [
    IMPORT_TEMPLATE_COLUMNS,
    ['individual', 'Sample', 'Taxpayer', '', 'sample.taxpayer@example.com', '671-555-0100', '123 Example Street', 'single', 'email', '', 'yes', 'yes', 'no', 'no', 'no', '', '', '', ''],
    ['business', '', '', 'Example Trading LLC', 'office@example.com', '671-555-0101', 'PO Box 100', '', 'email', '', 'yes', 'yes', 'no', 'no', 'no', '', '', '', ''],
  ];
  return rows.map((row) => row.join(',')).join('\n') + '\n';
}

export function errorCode(error: unknown): string | undefined {
  if (!(error instanceof ApiError)) return undefined;
  const data = error.data;
  return data && typeof data === 'object' && typeof (data as { code?: unknown }).code === 'string'
    ? (data as { code: string }).code
    : undefined;
}

/** Field validation messages the Tax API returns with a 422, joined into one sentence. */
export function validationMessage(error: unknown, fallback: string): string {
  if (!(error instanceof ApiError)) return fallback;
  const data = error.data;
  const errors = data && typeof data === 'object' ? (data as { errors?: unknown }).errors : undefined;
  if (Array.isArray(errors) && errors.length > 0) return `${errors.map(String).join('. ')}.`.replace(/\.\.$/, '.');
  return error.message || fallback;
}

export type TaxAccessState =
  | 'support_view' | 'grant_required' | 'workspace_off' | 'second_factor' | 'sign_in_again'
  | 'organization' | 'unavailable' | 'admin_required' | 'signed_out' | 'error';

export interface TaxAccessProblem {
  state: TaxAccessState;
  title: string;
  detail: string;
  /** Whether trying again could help. */
  retry: boolean;
}

/** Why the Tax Practice workspace refused this session, and what to do next, in plain English. */
export function taxAccessProblem(error: unknown): TaxAccessProblem {
  const code = errorCode(error);
  const status = error instanceof ApiError ? error.status : 0;
  switch (code) {
    case 'tax_view_as_prohibited':
      return supportViewProblem;
    case 'tax_grant_required':
      return {
        state: 'grant_required',
        title: 'You don’t have Tax Practice access yet',
        detail: 'Every Tax Practice user needs their own Tax access, even organization and platform admins. Ask an organization admin to give you Tax access in Tax Practice setup.',
        retry: false,
      };
    case 'tax_workspace_off':
      return {
        state: 'workspace_off',
        title: 'Tax Practice isn’t turned on for your organization',
        detail: 'Your Tax access is ready, but the Tax Practice workspace is switched off. An organization admin can turn it on in Tax Practice setup once every readiness check passes.',
        retry: false,
      };
    case 'mfa_required':
    case 'mfa_enrollment_required':
      return {
        state: 'second_factor',
        title: 'Tax Practice needs two-step sign-in',
        detail: code === 'mfa_enrollment_required'
          ? 'Set up two-step sign-in on your account, then sign in again to open Tax Practice.'
          : 'Sign out and sign in again with your second step to open Tax Practice.',
        retry: false,
      };
    case 'sign_in_again':
    case 'session_revoked':
      return {
        state: 'sign_in_again',
        title: 'Sign in again to open Tax Practice',
        detail: 'This sign-in started before a change to your account, so it can’t open Tax Practice. Sign out, then sign in again.',
        retry: false,
      };
    case 'organization_forbidden':
      return {
        state: 'organization',
        title: 'This organization isn’t available',
        detail: 'Tax Practice can only open your own organization while it’s active. Ask an organization admin if this looks wrong.',
        retry: false,
      };
    case 'tax_isolation_unavailable':
      return {
        state: 'unavailable',
        title: 'Tax Practice is briefly unavailable',
        detail: 'We couldn’t confirm the safeguards for Tax records just now. Nothing is lost. Try again in a few minutes.',
        retry: true,
      };
    case 'tax_admin_required':
      return {
        state: 'admin_required',
        title: 'This page is for Tax admins',
        detail: 'Your Tax access is for staff work. Ask a Tax admin for help, or go back to Tax Home.',
        retry: false,
      };
    default:
      break;
  }
  if (status === 401) {
    return { state: 'signed_out', title: 'Your sign-in has ended', detail: 'Sign in again to open Tax Practice.', retry: false };
  }
  if (status === 503) {
    return {
      state: 'unavailable', title: 'Tax Practice is briefly unavailable',
      detail: 'Nothing is lost. Try again in a few minutes.', retry: true,
    };
  }
  return {
    state: 'error', title: 'Tax Practice couldn’t load',
    detail: 'Check your connection and try again.', retry: true,
  };
}

/** The same explanation for a refusal the web already knows from /auth/me, without asking the Tax API. */
export function localTaxAccessProblem(code: 'tax_grant_required' | 'tax_workspace_off'): TaxAccessProblem {
  return taxAccessProblem(new ApiError('', 403, undefined, { code }));
}

export const supportViewProblem: TaxAccessProblem = {
  state: 'support_view',
  title: 'Support views can’t open Tax Practice',
  detail: 'Tax records are protected by federal tax privacy rules, so nobody can open them while viewing as another person. Leave the support view and sign in as yourself to use Tax Practice.',
  retry: false,
};

/** "****-**-**" stays masked; any other value is a date to show. */
export function maskedOr(value: string | null | undefined, empty = 'Not on file'): string {
  return value ? value : empty;
}

/**
 * A list endpoint answered 404 with no refusal code: the server doesn't have
 * that feature yet (an older release), as opposed to a logged Tax refusal.
 */
export function featureUnavailable(error: unknown): boolean {
  return error instanceof ApiError && error.status === 404 && errorCode(error) === undefined;
}

/** A Guam calendar day (YYYY-MM-DD) moved by whole days. */
export function addDays(day: string, days: number): string {
  const [year, month, date] = day.split('-').map(Number);
  const moved = new Date(Date.UTC(year, month - 1, date + days));
  return moved.toISOString().slice(0, 10);
}

/** A YYYY-MM-DD between 2000 and 2100, the range the Tax API accepts. */
export function validDay(value: string | null | undefined): value is string {
  if (!value || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  const year = Number(value.slice(0, 4));
  return year >= 2000 && year <= 2100 && addDays(value, 0) === value;
}

const GUAM_DATE_TIME = new Intl.DateTimeFormat('en-US', {
  timeZone: 'Pacific/Guam', month: 'short', day: 'numeric', year: 'numeric', hour: 'numeric', minute: '2-digit',
});

/** A timestamp in Guam time, without repeating the timezone abbreviation on every row. */
export function guamDateTime(value?: string | null): string {
  if (!value) return '';
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? '' : GUAM_DATE_TIME.format(date).replace(/\s/g, ' ');
}

const BOARD_DATE = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', weekday: 'long', month: 'short', day: 'numeric', year: 'numeric' });

/** A board date in full, for headings: "Tuesday, Dec 8, 2026". */
export function boardDateLabel(day: string): string {
  return validDay(day) ? BOARD_DATE.format(new Date(`${day}T00:00:00Z`)) : '';
}

export const OPERATION_CATEGORY_LABELS: Record<string, string> = {
  bookkeeping: 'Bookkeeping', compliance: 'Compliance', general: 'General', custom: 'Custom', payroll: 'Payroll (history)',
};

export const RECURRENCE_LABELS: Record<string, string> = {
  weekly: 'Weekly', biweekly: 'Every two weeks', monthly: 'Monthly', quarterly: 'Quarterly', annually: 'Yearly',
  custom: 'Every few days (custom)',
};

export const OPERATION_TASK_STATUS_LABELS: Record<string, string> = {
  not_started: 'Not started', in_progress: 'In progress', blocked: 'Blocked', done: 'Done',
};

export const CYCLE_STATUS_LABELS: Record<string, string> = { active: 'In progress', completed: 'Complete', cancelled: 'Cancelled' };

export const DAILY_STATUS_LABELS: Record<string, string> = {
  not_started: 'Not started', in_progress: 'In progress', in_review: 'In review', pending_info: 'Waiting on information',
  ready_to_file: 'Ready to file', ready_for_signature: 'Ready for signature', filed_with_drt: 'Filed with Guam DRT',
  filed_with_irs: 'Filed with the IRS', completed: 'Completed', other: 'Other',
};

export const DAILY_PRIORITY_LABELS: Record<string, string> = { low: 'Low', normal: 'Normal', high: 'High', urgent: 'Urgent' };

export const TRANSMITTAL_STATUS_LABELS: Record<string, string> = { draft: 'Draft', sent: 'Sent', acknowledged: 'Acknowledged' };

export const TRANSMITTAL_ITEM_KIND_LABELS: Record<string, string> = {
  document: 'Document', tax_form: 'Tax form', check: 'Check', payment: 'Payment', other: 'Other item',
};

export const NOTIFICATION_KIND_LABELS: Record<string, string> = {
  general: 'General', transmittal_sent: 'Transmittal sent', transmittal_acknowledged: 'Transmittal acknowledged',
  return_update: 'Return update', document_request: 'Document request', reminder: 'Reminder',
};

export const NOTIFICATION_STATUS_LABELS: Record<string, string> = {
  pending: 'Waiting', sent: 'Sent', failed: 'Failed', read: 'Read', dismissed: 'Dismissed', skipped: 'Not sent',
};

export const NOTIFICATION_CHANNEL_LABELS: Record<string, string> = { in_app: 'In Tax Practice', email: 'Email', manual: 'Handled by hand' };

export const AUDIT_CATEGORY_LABELS: Record<string, string> = {
  read: 'Viewed', download: 'Downloaded', upload: 'Uploaded', export: 'Exported', mutation: 'Changed', security: 'Access check',
  system_scope: 'System access',
};

export const AUDIT_OUTCOME_LABELS: Record<string, string> = { success: 'Allowed', denied: 'Refused', error: 'Failed' };

/** Said once wherever staff look for a place to type the number. */
export const SSN_NOT_KEPT = 'Don’t type Social Security numbers here. They stay in your tax software.';

const DIGIT_RUN = /\d(?:[\s.\u2010-\u2015\u2212-]*\d)*/g;
// 123-45-6789 or 12-3456789 as far as it has been typed (no phone number is written that way), inside a longer run of digits.
const TAX_NUMBER_SHAPE = /(?<!\d)(?:\d{3}[\s.\u2010-\u2015\u2212-]+\d{2}[\s.\u2010-\u2015\u2212-]+(?:\d{4}(?!\d)|\d{1,3}$)|\d{2}[\s.\u2010-\u2015\u2212-]+(?:\d{7}(?!\d)|\d{5,6}$)|\d{9}(?!\d))/;

/**
 * Whether text has an SSN, ITIN or EIN in it, however it's spaced: nine digits
 * in a row, or one of their shapes beside other numbers. Phone numbers have 7,
 * 10 or 11 digits. Such text is never sent in a web address or kept.
 */
export function hasTaxNumber(text: string): boolean {
  return (text.normalize('NFKC').match(DIGIT_RUN) ?? []).some((run) => run.replace(/\D/g, '').length === 9 || TAX_NUMBER_SHAPE.test(run));
}
