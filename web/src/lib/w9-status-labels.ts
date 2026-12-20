import type { W9InviteDeliveryStatus, W9InviteSummary, W9ReviewRow } from '@/services/w9-digital';

export const statusLabels: Record<W9ReviewRow['status'], string> = {
  pending: 'Pending review',
  applied: 'W-9 applied',
  applied_for_pending_tin: 'Applied For — TIN pending',
  rejected: 'W-9 marked invalid',
  superseded: 'Superseded',
  quarantined: 'Reached the wrong person',
};

export const inviteStatusLabels: Record<W9InviteSummary['status'], string> = {
  pending: 'Pending',
  completed: 'Signed',
  revoked: 'Revoked',
  expired: 'Expired',
};

export const inviteDeliveryStatusLabels: Record<W9InviteDeliveryStatus, string> = {
  unknown: 'Email · Delivery unknown',
  sent: 'Email · Sent',
  captured: 'Email · Captured',
  skipped: 'Email · Not sent',
  failed: 'Email · Send failed',
  delivered: 'Email · Delivered',
  delayed: 'Email · Delivery delayed',
  bounced: 'Email · Bounced',
  complained: 'Email · Marked as spam',
};

export type W9BadgeVariant = 'default' | 'success' | 'warning' | 'danger' | 'info' | 'outline';

export function inviteStatusBadgeVariant(status: W9InviteSummary['status']): W9BadgeVariant {
  switch (status) {
    case 'completed':
      return 'success';
    case 'pending':
      return 'info';
    case 'expired':
      return 'warning';
    default:
      return 'default';
  }
}

export function inviteDeliveryBadgeVariant(status?: string): W9BadgeVariant {
  switch (status) {
    case 'delivered':
      return 'success';
    case 'delayed':
      return 'warning';
    case 'bounced':
    case 'complained':
    case 'failed':
      return 'danger';
    case 'sent':
      return 'info';
    default:
      return 'default';
  }
}

export function inviteDeliveryLabel(status?: string): string {
  if (!status) return inviteDeliveryStatusLabels.unknown;
  return (inviteDeliveryStatusLabels as Record<string, string>)[status] ?? inviteDeliveryStatusLabels.unknown;
}
