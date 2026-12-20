import type { ClientDocument } from '@/services/api';

// Mirrors the server's ClientDocumentAccess for the staff upload forms. The
// server decides; this only keeps the form from offering what it would refuse.
const SETTING_PRIVATE = ['employee_onboarding', 'direct_deposit'];

export interface ClientSharing {
  canShare: boolean;
  /** Whether "visible" starts ticked for this category. */
  startsShared: boolean;
  reason: string | null;
}

/** sensitiveVisible is undefined until the list loads; treat that as off. */
export function clientSharing(category: string, sensitiveVisible?: boolean): ClientSharing {
  if (category === 'identity') {
    return { canShare: false, startsShared: false, reason: 'Identity and I-9 files can’t be shared with client users.' };
  }
  if (!SETTING_PRIVATE.includes(category)) return { canShare: true, startsShared: true, reason: null };
  if (sensitiveVisible) {
    return { canShare: true, startsShared: false, reason: 'Tick this only if the client needs this file.' };
  }
  return {
    canShare: false, startsShared: false,
    reason: 'This client’s operating profile hides onboarding and direct deposit files from client users.',
  };
}

/** Says what happened to a staff upload without claiming a staff-only file was shared. */
export function uploadSuccessMessage(count: number, shared: boolean): string {
  const noun = count === 1 ? 'Document' : `${count} documents`;
  return shared ? `${noun} shared successfully` : `${noun} saved. Client users can’t see ${count === 1 ? 'it' : 'them'}.`;
}

export function clientVisibilityLabel(document: Pick<ClientDocument, 'client_visibility' | 'visible_to_client'>): string {
  switch (document.client_visibility) {
    case 'shared': return 'Visible to client';
    case 'uploader_only': return 'Only the client user who uploaded it can see it';
    case 'staff_only': return 'Staff only';
    default: return document.visible_to_client ? 'Visible to client' : 'Staff only';
  }
}
