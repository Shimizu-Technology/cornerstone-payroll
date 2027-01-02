import type { ReactElement } from 'react';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';

/**
 * For someone in none of this company's review groups. A firm owner or admin
 * (canSeeTeam) sees the live board anyway and gets the way to where reviewers
 * are added; the server never lets anyone add themselves. Everyone else is
 * told who can add them.
 */
export function ReviewerNeeded({ canSeeTeam = false, companyId }: { canSeeTeam?: boolean; companyId?: number }): ReactElement {
  if (!canSeeTeam) {
    return <Alert tone="info">To see who&apos;s working and approve hours here, ask a firm owner or admin to add you as a reviewer.</Alert>;
  }
  return (
    <Alert tone="info">
      <p>
        To approve hours here, ask another owner or admin at your firm to add you.{' '}
        <Link className="flex min-h-11 w-fit items-center font-semibold underline underline-offset-2 sm:inline-flex sm:min-h-0" to={`/companies/${companyId}/timekeeping-assignments#review-groups`}>
          See where reviewers are added
        </Link>
      </p>
    </Alert>
  );
}
