/**
 * Plain words for Tax audit log entries. The server records the endpoint
 * ("api/v1/tax_practice/clients#index"); staff read "Viewed client list".
 * Anything not listed still reads as a short sentence, never the raw path.
 */

type ActionWords = Record<string, string>;

const STANDARD = (singular: string, plural: string = `${singular}s`): ActionWords => ({
  index: `Viewed ${plural}`,
  show: `Opened ${articleFor(singular)} ${singular}`,
  create: `Added ${articleFor(singular)} ${singular}`,
  update: `Updated ${articleFor(singular)} ${singular}`,
  destroy: `Removed ${articleFor(singular)} ${singular}`,
});

function articleFor(noun: string): string {
  return /^[aeiou]/i.test(noun) ? 'an' : 'a';
}

const DESCRIPTIONS: Record<string, ActionWords> = {
  context: { show: 'Opened Tax Practice', admin: 'Opened a Tax admin page' },
  home: { show: 'Viewed Tax Home' },
  staff_members: { index: 'Viewed staff list' },
  clients: {
    ...STANDARD('client'),
    index: 'Viewed client list',
    archive: 'Archived a client',
    unarchive: 'Made a client active again',
    reveal_sensitive: 'Viewed a client’s private details',
    ensure_internal: 'Set up the firm’s own work record',
  },
  client_contacts: STANDARD('client contact'),
  client_dependents: STANDARD('dependent'),
  client_service_types: { ...STANDARD('client service'), index: 'Viewed a client’s services' },
  client_imports: { preview: 'Checked a client import file', create: 'Imported clients' },
  payroll_links: { show: 'Viewed a Payroll link', update: 'Linked a Payroll company', destroy: 'Unlinked a Payroll company' },
  tax_return_consents: {
    index: 'Viewed client consents', show: 'Opened a client consent', create: 'Recorded a client consent', revoke: 'Withdrew a client consent',
  },
  workflow_stages: {
    ...STANDARD('workflow stage'),
    seed_defaults: 'Added the standard workflow stages',
    reorder: 'Reordered workflow stages',
    activate: 'Turned on a workflow stage',
    deactivate: 'Turned off a workflow stage',
  },
  tax_returns: {
    ...STANDARD('return'),
    index: 'Viewed returns list',
    create: 'Started a return',
    options: 'Loaded return choices',
    transition: 'Updated return stage',
    events: 'Viewed a return’s history',
  },
  tax_return_income_sources: STANDARD('income source'),
  tax_return_documents: {
    index: 'Viewed documents',
    show: 'Opened document details',
    create: 'Uploaded document',
    update: 'Updated document details',
    destroy: 'Removed a document',
    download_url: 'Downloaded document',
    rescan: 'Asked for a new virus check',
  },
  tax_document_requests: {
    index: 'Viewed documents asked for',
    create: 'Asked the client for a document',
    receive: 'Marked a document received',
    cancel: 'Marked a document no longer needed',
    ask_again: 'Asked the client again for a document',
    file_refused: 'A client’s file didn’t pass the virus check, so it’s needed again',
    file_deleted: 'Deleted the file for a document asked for, so it’s needed again',
  },
  document_requests: { received: 'Client sent a document they were asked for' },
  tax_return_invoice_links: {
    show: 'Viewed an invoice link', create: 'Linked an invoice', destroy: 'Unlinked an invoice', sync_payment: 'Updated payment from the invoice',
  },
  tax_return_payments: {
    index: 'Viewed payments on a return', create: 'Recorded a payment', remove: 'Removed a payment', paid_before: 'Corrected what was paid before',
  },
  bills: { index: 'Viewed tax bills' },
  portal_share_requests: { index: 'Viewed requests to share a profile', dismiss: 'Closed a request to share a profile' },
  audit_logs: { index: 'Viewed the audit log', export: 'Exported the audit log' },
  service_types: STANDARD('service type'),
  service_tasks: STANDARD('service task'),
  operation_templates: STANDARD('recurring work template'),
  operation_template_tasks: { ...STANDARD('template step'), reorder: 'Reordered template steps' },
  operation_assignments: { ...STANDARD('client assignment'), index: 'Viewed client assignments' },
  operation_cycles: STANDARD('recurring work checklist'),
  operation_tasks: { ...STANDARD('checklist step'), complete: 'Completed a checklist step', reopen: 'Reopened a checklist step' },
  daily_tasks: {
    ...STANDARD('daily task'),
    reorder: 'Reordered daily tasks',
    bulk_create: 'Added several daily tasks',
    copy_to_date: 'Carried over daily tasks',
  },
  daily_task_imports: { preview: 'Checked a daily task import file', create: 'Imported daily tasks' },
  tax_transmittals: {
    ...STANDARD('transmittal'),
    destroy: 'Deleted a draft transmittal',
    transition: 'Changed transmittal status',
    pdf: 'Downloaded transmittal PDF',
  },
  practice_settings: { show: 'Viewed practice settings', update: 'Updated practice settings' },
  practice_notifications: { ...STANDARD('notification'), mark_read: 'Marked a notification read', dismiss: 'Dismissed a notification' },
  tax_staff_access_grants: {
    index: 'Viewed staff access',
    create: 'Changed staff access',
    update: 'Changed staff access',
    invite: 'Invited a staff member',
    revoke: 'Removed staff access',
    update_settings: 'Changed staff access settings',
  },
};

const GENERIC_VERBS: Record<string, string> = {
  index: 'Viewed', show: 'Opened', create: 'Added', update: 'Updated', destroy: 'Removed', export: 'Exported',
};

function sentenceCase(text: string): string {
  return text ? `${text.charAt(0).toUpperCase()}${text.slice(1)}` : text;
}

/** "api/v1/tax_practice/clients#index" → "Viewed client list"; unknown ones still read as words. */
export function describeTaxAuditAction(action: string): string {
  const [path = '', verb = ''] = action.split('#');
  const controller = path.split('/').filter(Boolean).pop() ?? '';
  const controllerMap = Object.hasOwn(DESCRIPTIONS, controller) ? DESCRIPTIONS[controller] : undefined;
  const known = controllerMap && Object.hasOwn(controllerMap, verb) ? controllerMap[verb] : undefined;
  if (typeof known === 'string') return known;
  const noun = controller.replace(/^tax_return_/, 'return ').replace(/^tax_/, '').replace(/_/g, ' ').trim();
  const verbWord = Object.hasOwn(GENERIC_VERBS, verb) ? GENERIC_VERBS[verb] : undefined;
  const otherVerb = verb.replace(/_/g, ' ').trim();
  if (!noun) return verbWord ?? (otherVerb ? sentenceCase(otherVerb) : 'Tax Practice activity');
  if (verbWord) return `${verbWord} ${noun}`;
  return otherVerb ? `${sentenceCase(noun)}: ${otherVerb}` : sentenceCase(noun);
}

/** The server's "Areas" a Tax admin can narrow the log to, by plain name. */
export const TAX_AUDIT_AREAS: { label: string; prefix: string }[] = [
  { label: 'Clients', prefix: 'api/v1/tax_practice/clients' },
  { label: 'Returns and notices', prefix: 'api/v1/tax_practice/tax_returns' },
  { label: 'Documents', prefix: 'api/v1/tax_practice/tax_return_documents' },
  { label: 'Documents asked for', prefix: 'api/v1/tax_practice/tax_document_requests' },
  { label: 'Client consents', prefix: 'api/v1/tax_practice/tax_return_consents' },
  { label: 'Daily tasks', prefix: 'api/v1/tax_practice/daily_tasks' },
  { label: 'Recurring work', prefix: 'api/v1/tax_practice/operation_' },
  { label: 'Transmittals', prefix: 'api/v1/tax_practice/tax_transmittals' },
  { label: 'Practice settings', prefix: 'api/v1/tax_practice/practice_settings' },
  { label: 'Audit log', prefix: 'api/v1/tax_practice/audit_logs' },
];
