import { Alert } from '@/components/ui/alert';
import { SUPPORT_SESSION_ACCESS_NOTE } from '@/lib/support-session';

/** Why a page's invite, PIN, key or access buttons are missing: shown once per page. */
export function SupportSessionNote({ className }: { className?: string }) {
  return <Alert tone="info" role="note" className={className}>{SUPPORT_SESSION_ACCESS_NOTE}</Alert>;
}
