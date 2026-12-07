import { Eye, FlaskConical } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { useCompany } from '@/contexts/CompanyContext';
import type { OrganizationLock } from './access';

/**
 * The page-wide explanation when organization changes are turned off for this
 * session, with the one thing that turns them back on (UX-01, UX-02, AUTH-06).
 */
export function OrganizationLockNotice({ lock }: { lock: OrganizationLock }) {
  const { switchCompany } = useCompany();

  if (lock.kind === 'view_as') {
    return (
      <Alert tone="info" role="status" className="flex gap-3">
        <Eye aria-hidden="true" className="mt-1 h-4 w-4 flex-none" />
        <div className="min-w-0 space-y-1">
          <p className="font-semibold text-neutral-950">Organization settings aren’t available in a support view.</p>
          <p>A support view shows what the client sees, so it can’t open or change an organization’s package or switches. End the support view from the banner at the top of the page, then sign in as yourself to review them.</p>
        </div>
      </Alert>
    );
  }

  const { liveCompany } = lock;
  return (
    <Alert tone="warning" role="status" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div className="flex min-w-0 gap-3">
        <FlaskConical aria-hidden="true" className="mt-1 h-4 w-4 flex-none" />
        <div className="min-w-0 space-y-1">
          <p className="break-words font-semibold text-neutral-950">{lock.companyName} is a demo or practice company, so organization changes are turned off.</p>
          <p>Organization settings are shared by every live client. You can review them here; to change them, switch to a live client first.</p>
        </div>
      </div>
      {liveCompany
        ? <Button type="button" variant="outline" className="flex-none" onClick={() => switchCompany(liveCompany.id)}>
          <span className="max-w-[16rem] truncate">Switch to {liveCompany.name}</span>
        </Button>
        : <p className="flex-none text-sm font-medium">Pick a live client from the client switcher.</p>}
    </Alert>
  );
}
