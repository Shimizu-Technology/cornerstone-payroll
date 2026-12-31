import { useEffect, useState } from 'react';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { clientPayrollSubmissionsApi, type ClientLoanDeduction } from '@/services/payrollSubmissions';

export type ClientLoans = { loans: ClientLoanDeduction[] | null; failed: boolean };

/**
 * Loaded with the form, not when the list is first shown, so nothing on the
 * page moves when it arrives. For logins that can send payroll changes: a
 * view-only login never asks for it (the server refuses one too).
 */
export function useClientLoans(): ClientLoans {
  const viewOnly = useClientViewOnly();
  const [loans, setLoans] = useState<ClientLoanDeduction[] | null>(null);
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    if (viewOnly) return;
    let live = true;
    clientPayrollSubmissionsApi.loans()
      .then(data => { if (live) setLoans([...data].sort((a, b) => a.employee_name.localeCompare(b.employee_name, 'en', { sensitivity: 'base' }))); })
      .catch(() => { if (live) setFailed(true); });
    return () => { live = false; };
  }, [viewOnly]);
  return { loans, failed };
}
