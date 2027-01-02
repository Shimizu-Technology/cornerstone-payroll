import { PAYMENT_STATUS_LABELS, RETURN_FILING_STATUS_LABELS } from '@/lib/tax-practice';
import type { TaxPaymentStatus, TaxReturnFilingStatus, TaxWorkflowEvent } from '@/services/tax-practice';

const SIGNATURE: Record<string, string> = {
  requested: 'Signature asked for', signed: 'Marked as signed', waived: 'Signature marked as not needed', not_needed: 'Signature set back to not yet',
};

/** What each group of fields is called, for the lines the server writes as "Filing updated: filing_status, filed_at". */
const GROUPS: Record<string, string> = {
  filing_updated: 'Filing', tax_outcome_updated: 'Result', payment_updated: 'Fee and payments', portal_updated: 'What the client can see',
  notice_updated: 'Letter details', note_updated: 'Notes', details_updated: 'Return details',
};

const FIELDS: Record<string, string> = {
  filing_status: 'filing status', filed_at: 'day it was filed', drt_confirmation: 'Guam DRT confirmation number', irs_confirmation: 'IRS confirmation number',
  tax_outcome_status: 'refund or amount due', tax_outcome_amount_cents: 'amount', tax_outcome_notes: 'notes on the result',
  base_fee_cents: 'base fee', fee_line_items: 'what the fee is for', discount_amount_cents: 'discount', discount_reason: 'reason for the discount',
  amount_paid_cents: 'amount paid', payment_status: 'paid or not', paid_at: 'day it was paid', payment_notes: 'payment notes', linked_invoice_id: 'invoice',
  portal_visible: 'whether they see it', documents_enabled: 'whether they can send files', bill_shared: 'whether they see the bill', bill_due_on: 'pay-by date',
  notice_category: 'kind of letter', notice_number: 'letter number', notice_received_on: 'day it came in', payroll_notice_reference: 'payroll letter reference',
  related_tax_return_id: 'return it’s about', notes: 'notes', return_type: 'type', form_type: 'form', tax_year: 'tax year', jurisdiction: 'agency',
  priority: 'priority', due_on: 'due date', received_at: 'day it was received',
};

const LIST = new Intl.ListFormat('en-US', { type: 'conjunction' });

/**
 * One line of a return's history in plain words. What's stored never changes:
 * this only rewords the lines the server builds from field names. A line it
 * doesn't know, or one a person wrote, shows as it is.
 */
export function returnHistoryText(event: Pick<TaxWorkflowEvent, 'event_type' | 'description' | 'new_value'>, letter = false): string {
  const { event_type: type, description, new_value: value } = event;
  if (!description) {
    const text = type.replace(/_/g, ' ');
    return text.charAt(0).toUpperCase() + text.slice(1);
  }
  if (letter && type === 'return_created' && description === 'Return created') return 'Letter logged';
  const signature = type === 'signature_updated' && /^Signature [a-z_]* ?to ([a-z_]+)$/.exec(description)?.[1];
  if (signature && SIGNATURE[signature]) return SIGNATURE[signature];

  const fields = GROUPS[type] && /^[A-Z][a-z ]+ updated: ([a-z_]+(?:, [a-z_]+)*)$/.exec(description)?.[1]?.split(', ');
  if (!fields) return description;
  const filing = type === 'filing_updated' && value ? RETURN_FILING_STATUS_LABELS[value as TaxReturnFilingStatus] : undefined;
  if (filing) return `Marked as ${filing.replace(/^[A-Z](?=[a-z])/, (letterOf) => letterOf.toLowerCase())}`;
  const paid = type === 'payment_updated' && value ? PAYMENT_STATUS_LABELS[value as TaxPaymentStatus] : undefined;
  if (paid && fields.includes('payment_status')) return `Fee and payments changed: now ${paid.toLowerCase()}`;
  const names = fields.map((field) => FIELDS[field] ?? field.replace(/_/g, ' '));
  if (names.length === 1 && names[0] === GROUPS[type].toLowerCase()) return `${GROUPS[type]} changed`;
  return `${GROUPS[type]} changed: ${LIST.format(names)}`;
}
