import { Link } from 'react-router';
import { useEffect, useRef, useState } from 'react';
import { taxYearReadinessApi, type TaxYearReadiness } from '@/services/api';

/** onSettled: called once the check has answered, so a page can hold content below until this warning has its height. */
export function TaxYearWarning({ companyId, payDate, showSettingsLink = false, onSettled }: { companyId: number | null; payDate?: string; showSettingsLink?: boolean; onSettled?: () => void }) {
  const [readiness, setReadiness] = useState<TaxYearReadiness | null>(null);
  const [failed, setFailed] = useState(false);
  const settled = useRef(onSettled);
  useEffect(() => { settled.current = onSettled; });
  useEffect(() => {
    let current = true;
    taxYearReadinessApi.get().then(value => { if (current) { setReadiness(value); setFailed(false); } })
      .catch(() => { if (current) setFailed(true); })
      .finally(() => { if (current) settled.current?.(); });
    return () => { current = false; };
  }, [companyId]);
  const year = payDate ? Number(payDate.slice(0, 4)) : null;
  const yearWarning = readiness?.warnings.find(warning => warning.tax_year === year);
  const messages = year
    ? readiness && !readiness.verified_years.includes(year)
      ? [yearWarning?.message ?? `${year} tax tables have not been verified. Payroll calculation is on hold.`] : []
    : readiness?.warnings.map(warning => warning.message) ?? [];
  if (failed) messages.push('Tax-year readiness could not be checked. Payroll calculation will require verified tables for the pay date.');
  if (!messages.length) return null;
  return <div role="status" className="mb-4 space-y-2 rounded-lg border border-warning-200 bg-warning-50 p-4 text-sm text-warning-800">
    {messages.map(message => <p key={message}>{message}</p>)}
    {showSettingsLink && <Link to="/settings/tax-config" className="font-semibold underline">Open Tax Configuration</Link>}
    <p>You can still save a draft pay period.</p>
  </div>;
}
