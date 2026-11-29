import { ArrowRight, FileText } from 'lucide-react';
import { Link } from 'react-router';
import type { Employee } from '@/types';

export function EmployeeDocumentReadinessNotice({
  readiness, documentsHref,
}: {
  readiness: Employee['document_readiness'];
  documentsHref: string;
}) {
  const needed = readiness && !readiness.ready_for_payroll ? readiness.missing ?? [] : [];
  if (needed.length === 0) return null;

  return (
    <section aria-label="Documents needed for payroll" className="flex flex-col gap-3 rounded-2xl border border-warning-200 bg-warning-50 px-4 py-4 text-sm text-warning-950 sm:flex-row sm:items-center sm:justify-between sm:px-6">
      <div className="flex min-w-0 gap-3">
        <FileText className="mt-0.5 h-5 w-5 shrink-0 text-warning-800" aria-hidden="true" />
        <div className="min-w-0">
          <h2 className="font-semibold">Documents needed for payroll</h2>
          <p className="mt-1 break-words leading-6">{needed.join(', ')}. Staff must verify or waive these checklist items before payroll can be approved.</p>
        </div>
      </div>
      <Link className="inline-flex min-h-11 shrink-0 items-center justify-center gap-1 rounded-full bg-primary-700 px-4 font-semibold text-white hover:bg-primary-800" to={documentsHref}>
        Open documents <ArrowRight className="h-4 w-4" aria-hidden="true" />
      </Link>
    </section>
  );
}
