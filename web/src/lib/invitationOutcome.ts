import type { InvitationDeliveryResponse } from '@/services/api';

// No email left: the person can't sign in until someone resends.
export function invitationNotSent(response: InvitationDeliveryResponse): boolean {
  return response.invitation_delivery_status === 'failed' || response.invitation_delivery_status === 'skipped';
}

function formatInvitationDetail(error?: string | null): string {
  const trimmed = error?.trim().replace(/\.+$/, '');
  return trimmed ? `: ${trimmed}` : '';
}

export function invitationOutcomeMessage(response: InvitationDeliveryResponse, retryLocation = 'the user list'): string {
  switch (response.invitation_delivery_status) {
    case 'captured': return 'Captured in staging (not sent).';
    case 'queued': return 'Invitation queued for email delivery.';
    case 'submitted': return 'Invitation submitted to the email provider.';
    case 'failed': return `Invitation email failed${formatInvitationDetail(response.invitation_error)}. You can retry from ${retryLocation}.`;
    case 'skipped': return `Invitation email not sent${formatInvitationDetail(response.invitation_error)}. Resend it from ${retryLocation} once email is set up.`;
    case 'not_requested': return '';
    default: return 'Invitation delivery status is unavailable. Check the user before retrying.';
  }
}
