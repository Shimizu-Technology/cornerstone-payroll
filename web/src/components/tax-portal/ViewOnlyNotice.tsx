import type { ReactElement } from 'react';
import { Eye } from 'lucide-react';
import { Alert } from '@/components/ui/alert';

/** A view-only link (Form 8821, or the taxpayer's consent to share) sees what it may see and nothing it could change. */
export function ViewOnlyNotice(): ReactElement {
  return (
    <Alert tone="info" className="flex gap-3">
      <Eye aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0" />
      <span>Your access is view and download only. Only the taxpayer can sign, revoke or change who has access.</span>
    </Alert>
  );
}
