import { Link } from 'react-router';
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
