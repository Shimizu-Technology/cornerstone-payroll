import type { PortalInviteReason, TaxPortalStatus } from '@/services/tax-portal-invites';

export const PORTAL_STATUS_LABELS: Record<TaxPortalStatus, string> = {
  not_invited: 'Not invited',
  invited: 'Invited',
  expired: 'Invite expired',
  joined: 'Joined',
};

export const PORTAL_STATUS_CHOICES: { value: TaxPortalStatus; label: string }[] = [
  { value: 'not_invited', label: 'Not invited' },
  { value: 'invited', label: 'Invited' },
  { value: 'expired', label: 'Invite expired' },
  { value: 'joined', label: 'Joined' },
];

export function readPortalStatus(value: string | null): TaxPortalStatus | null {
  return PORTAL_STATUS_CHOICES.some((choice) => choice.value === value) ? value as TaxPortalStatus : null;
}

/** Why a client was skipped or couldn't be sent, in plain words. */
export const PORTAL_INVITE_REASON_TEXT: Record<PortalInviteReason, string> = {
  no_email: 'No email on file',
  has_access: 'Already on the portal',
  invite_pending: 'Invite still waiting',
  already_sent: 'Already invited since this started',
  archived: 'Archived client',
  internal: 'Your firm’s own client',
  not_found: 'Client not found',
  invite_refused: 'Invite not allowed for this client',
  email_held: 'Client emails are on hold',
  email_skipped: 'Email not sent',
  email_failed: 'Email didn’t go through',
  email_rate_limited: 'Email service was busy',
  stopped: 'Sending stopped first',
  error: 'Something went wrong',
  link_changed: 'Invite was replaced or cancelled',
};

export const PORTAL_INVITE_STOP_TEXT: Record<string, string> = {
  starter_not_admin: 'The person who started it no longer has Tax admin access.',
  portal_off: 'The tax portal was turned off.',
  email_held: 'Client emails were put on hold.',
  email_not_configured: 'Portal email stopped working.',
  superseded: 'A newer group of invites started.',
  stalled: 'It stopped making progress.',
};
