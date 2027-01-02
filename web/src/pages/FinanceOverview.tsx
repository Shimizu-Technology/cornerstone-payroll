import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useEffect, useState } from 'react';
import { Link } from 'react-router';
import { ChevronRight, Plus, RefreshCw } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { ActionMenu } from '@/components/ui/action-menu';
import { ButtonLink } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { useCompany } from '@/contexts/CompanyContext';
import { isTestWorkspaceCompany } from '@/lib/company-write-access';
import { formatDate } from '@/lib/display-date';
import { FinanceBookSelector, useFinanceBook } from '@/contexts/FinanceBookContext';
import { financeOverviewApi, type FinanceOverview as FinanceOverviewData } from '@/services/api';

function money(value: string, currency: string) {
  return new Intl.NumberFormat('en-US', { style: 'currency', currency }).format(Number(value));
}

function localToday() {
  const date = new Date();
  return `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}-${String(date.getDate()).padStart(2, '0')}`;
}

const plural = (count: number, one: string) => `${count} ${one}${count === 1 ? '' : 's'}`;

const emptyRow: FinanceOverviewData['currencies'][number] = {
  currency: 'USD', receivables: '0', payables: '0', overdue_receivables: '0', overdue_payables: '0',
  payments_received: '0', payments_made: '0', open_invoice_count: 0, open_expense_count: 0, overdue_invoice_count: 0, overdue_expense_count: 0,
};

const places = [
  { to: '/tools/invoices', title: 'Invoices', detail: 'Bill your customers and see who still owes you.' },
  { to: '/tools/expenses', title: 'Bills & purchases', detail: 'What your firm owes and what it paid.' },
  { to: '/tools/finance/agent-access', title: 'Agent access', detail: 'Let an AI assistant read these numbers.' },
];

export function FinanceOverview() {
  const { activeBook } = useFinanceBook();
  const { activeCompany } = useCompany();
  const readOnly = isTestWorkspaceCompany(activeCompany);
  const [overview, setOverview] = useState<FinanceOverviewData | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [refresh, setRefresh] = useState(0);
  const switchingBook = overview !== null && overview.finance_book_id !== activeBook.id;

  useEffect(() => {
    let current = true;
    setLoading(true);
    setError(null);
    setOverview(null);
    void financeOverviewApi.show(localToday()).then((data) => {
      if (!current) return;
      if (data.finance_book_id !== activeBook.id) throw new Error('Financial book changed. Refresh this overview.');
      setOverview(data);
    }).catch((loadError) => {
      if (current) setError(loadError instanceof Error ? loadError.message : 'Unable to load finance overview');
    }).finally(() => { if (current) setLoading(false); });
    return () => { current = false; };
  }, [activeBook.id, refresh, setError]);

  const rows = overview?.currencies.length ? overview.currencies : [emptyRow];
  const nothingYet = overview !== null && overview.currencies.length === 0;

  return <div className="space-y-6">
    <Header title="Finances overview" description="Your firm’s money: what customers owe you and what you owe."
      contextLabel="Financial book" contextValue={activeBook.name}
      actions={<div className="flex flex-wrap gap-2">
        <ButtonLink to="/tools/invoices/new" state={{ fresh: true }} disabled={readOnly || loading}><Plus className="mr-1.5 h-4 w-4" />New invoice</ButtonLink>
        <ActionMenu size="md" menuLabel="More for finances" ariaLabel="More for finances" items={[
          { key: 'refresh', label: 'Refresh these numbers', icon: <RefreshCw className="h-4 w-4" />, unavailable: loading ? 'These numbers are loading now.' : undefined, onSelect: () => setRefresh((value) => value + 1) },
        ]} />
      </div>} />
    <div className="space-y-6 px-4 pb-8 sm:px-6 lg:px-8">
      <FinanceBookSelector compactLabel="Whose finances" disabled={loading} />
      {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
      {loading || switchingBook ? <p role="status" className="text-sm text-neutral-600">Loading this book’s finances…</p>
        : error ? null
        : rows.map((row) => <section key={row.currency} aria-label={`${row.currency} finance summary`} className="space-y-3">
          {rows.length > 1 && <h2 className="font-semibold text-neutral-950">{row.currency}</h2>}
          <Card><CardContent className="p-0"><dl className="grid grid-cols-2 lg:grid-cols-4">
            {[
              { label: 'Owed to you', value: row.receivables, detail: plural(row.open_invoice_count, 'unpaid invoice'), late: row.overdue_invoice_count, lateAmount: row.overdue_receivables },
              { label: 'You owe', value: row.payables, detail: plural(row.open_expense_count, 'unpaid bill'), late: row.overdue_expense_count, lateAmount: row.overdue_payables },
              { label: 'Payments received', value: row.payments_received, detail: 'So far', late: 0, lateAmount: '0' },
              { label: 'Payments made', value: row.payments_made, detail: 'So far', late: 0, lateAmount: '0' },
            ].map(({ label, value, detail, late, lateAmount }) => <div key={label} className="min-w-0 px-4 py-3">
              <dt className="text-sm text-neutral-600">{label}</dt>
              <dd className="mt-0.5 break-words text-lg font-semibold tabular-nums text-neutral-950">{money(value, row.currency)}<span className="block text-xs font-normal text-neutral-600">{detail}</span>
                {late > 0 && <span className="block text-xs font-semibold text-amber-800">{late} overdue, {money(lateAmount, row.currency)}</span>}</dd>
            </div>)}
          </dl></CardContent></Card>
        </section>)}
      {nothingYet && !loading && !switchingBook && !error && <Card><CardContent className="flex flex-col items-center p-8 text-center">
        <h2 className="font-semibold text-neutral-900">Nothing recorded yet</h2>
        <p className="mt-1 max-w-sm text-sm text-neutral-600">Add your first invoice or bill and the totals above will fill in.</p>
        <ButtonLink className="mt-4" variant="outline" to="/tools/expenses?add=bill" disabled={readOnly}>Add a bill</ButtonLink>
      </CardContent></Card>}
      {overview && !switchingBook && !error && !nothingYet && <p className="text-sm text-neutral-600">As of {formatDate(overview.as_of)}. Check these against your bank statement before you count on them.</p>}
      <nav aria-label="Firm finances" className="divide-y divide-neutral-100 overflow-hidden rounded-xl border border-neutral-200 bg-white shadow-sm">
        {places.map(({ to, title, detail }) => <Link key={to} to={to} className="flex min-h-14 items-center justify-between gap-3 px-4 py-3 hover:bg-neutral-50 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary-600">
          <span className="min-w-0"><span className="block text-sm font-semibold text-neutral-950">{title}</span><span className="block text-sm text-neutral-600">{detail}</span></span>
          <ChevronRight className="h-4 w-4 shrink-0 text-neutral-400" aria-hidden="true" />
        </Link>)}
      </nav>
    </div>
  </div>;
}
