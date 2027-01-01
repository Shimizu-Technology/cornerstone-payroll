import { Link } from 'react-router';
import { ActionMenu } from '@/components/ui/action-menu';
import { useCatchUpCompany } from '@/pages/check-catch-up/useCatchUpCompany';

export function CheckCatchUpLink() {
  const company = useCatchUpCompany();
  if (!company) return null;
  return (
    <Link to="/checks-payments/catch-up" className="inline-flex min-h-11 items-center justify-center px-2 text-sm font-semibold text-primary-800 hover:underline">
      Catch up past payments
    </Link>
  );
}

/**
 * The Payments tab's less frequent jobs, under one "More" button beside
 * New payment. Today that is the firm admins' Catch up past payments; anyone
 * else sees no menu.
 */
export function CatchUpMenu() {
  const company = useCatchUpCompany();
  if (!company) return null;
  return <ActionMenu size="md" className="w-full sm:w-auto" menuLabel="More payment actions"
    items={[{ key: 'catch-up', label: 'Catch up past payments', to: '/checks-payments/catch-up' }]} />;
}
