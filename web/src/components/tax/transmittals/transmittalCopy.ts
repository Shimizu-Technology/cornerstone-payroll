import { ApiError } from '@/services/api';
import { errorCode, validationMessage } from '@/lib/tax-practice';

/** A refused transmittal, settings or notification change, in plain English. */
export function transmittalProblem(error: unknown, fallback = 'The change couldn’t be saved.'): string {
  switch (errorCode(error)) {
    case 'transmittal_not_editable':
      return 'This transmittal has been sent, so it’s kept exactly as it was handed over. Create a new one for anything else.';
    case 'use_transition':
      return 'Use Mark as sent or Mark as acknowledged to change its status.';
    case 'invalid_status_transition':
      return 'A transmittal moves forward only: draft, then sent, then acknowledged. Add at least one item before marking it sent.';
    case 'transmittal_has_notifications':
      return 'This transmittal has notifications, so it can’t be deleted.';
    case 'transmittal_numbering_exhausted':
      return 'This year’s transmittal numbers are used up. A Tax admin can change the number prefix in Tax Practice settings.';
    case 'transmittal_number_conflict':
      return 'Someone created a transmittal at the same moment and took that number. Try again.';
    case 'transmittal_items_invalid':
      return 'One of the items isn’t in a form the server accepts. Check each item’s name, quantity and amount.';
    case 'transmittal_pdf_unrenderable':
      return 'The PDF couldn’t be laid out. Shorten the longest items or notes and try again.';
    case 'tax_client_archived':
      return 'That client is archived. Make the client active first, then create the transmittal.';
    case 'tax_practice_settings_invalid':
      return `${validationMessage(error, 'The Tax Practice settings need fixing.')} A Tax admin can fix them in Tax Practice settings.`;
    case 'demo_recipient_refused':
      return 'A demo organization can only record email to approved test addresses. Use an in-app or by-hand notification instead.';
    case 'invalid_reference_id':
      return 'The linked client or return isn’t valid any more. Choose it again.';
    case 'tax_admin_required':
      return 'Only Tax admins can change Tax Practice settings and notifications.';
    case 'tax_audit_unavailable':
      return 'The download couldn’t be recorded in the audit log, so it was held back. Nothing is lost; try again shortly.';
    case 'invalid_filter':
      return 'One of the filters isn’t valid any more. Clear the filters and try again.';
    default:
      break;
  }
  if (error instanceof ApiError && error.status === 404) return 'That transmittal isn’t in your practice any more. Refresh the page.';
  return `${validationMessage(error, fallback)} Nothing was changed.`;
}
