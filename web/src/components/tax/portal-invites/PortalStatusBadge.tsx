import type { ReactElement } from 'react';
import { Badge } from '@/components/ui/badge';
import { PORTAL_STATUS_LABELS } from '@/lib/tax-portal-invites';
import { formatGuamDate } from '@/lib/utils';
import type { TaxClientPortalSummary } from '@/services/tax-portal-invites';

const VARIANTS = { not_invited: 'default', invited: 'info', expired: 'warning', joined: 'success' } as const;

/** A client's portal status, with the invite date when there is one ("Invited Dec 20"). */
export function PortalStatusBadge({ portal }: { portal?: TaxClientPortalSummary | null }): ReactElement {
  if (!portal) return <span className="text-neutral-400">—</span>;
  const date = portal.status === 'invited' || portal.status === 'expired' ? formatGuamDate(portal.invited_at, { year: undefined }) : '';
  return <Badge variant={VARIANTS[portal.status]}>{PORTAL_STATUS_LABELS[portal.status]}{date ? ` ${date}` : ''}</Badge>;
}
