import type { W9ReviewRow } from '@/services/w9-digital';

export const statusLabels: Record<W9ReviewRow['status'], string> = {
  pending: 'Pending review',
  applied: 'W-9 applied',
  applied_for_pending_tin: 'Applied For — TIN pending',
  rejected: 'W-9 marked invalid',
  superseded: 'Superseded',
};
