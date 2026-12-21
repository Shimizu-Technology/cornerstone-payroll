import type { ReactElement } from 'react';
import { Link, Navigate, useParams } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';
import { WebsiteWorkspace } from '@/pages/website/WebsiteAdmin';
import { supportToken } from '@/support/grant';

export function WebsiteEditorWorkspace(): ReactElement {
  const { user, signOut } = useAuth();
  const { companyId } = useParams();
  const ids = user?.website_company_ids ?? [];
  const id = Number(companyId);
  if (ids.length && !ids.includes(id)) return <Navigate replace to={'/companies/' + ids[0] + '/website'} />;
  return <main className="mx-auto max-w-7xl space-y-6 p-4 sm:p-8">
    <header className="flex min-w-0 items-center justify-between gap-3 border-b border-neutral-200 pb-4">
      <nav aria-label="Main" data-scroll-row className="flex min-w-0 items-center gap-5 overflow-x-auto whitespace-nowrap py-2">
        {ids.map(value => <Link key={value} aria-current={id === value ? 'page' : undefined} className="shrink-0 font-semibold underline-offset-4 aria-[current=page]:underline"
          to={'/companies/' + value + '/website'}>
          {user?.website_companies?.find(company => company.id === value)?.name ?? 'Website'}
        </Link>)}
      </nav>
      <Button variant="outline" className="shrink-0" onClick={() => void signOut()}>Sign out</Button>
    </header>
    {ids.includes(id) && !supportToken
      ? <WebsiteWorkspace key={id} scope={{ kind: 'company', companyId: id }} readOnly={false} canManageSwitch={false} />
      : <Alert tone="info">No company website is available for this login.</Alert>}
  </main>;
}
