import { useMemo, useState } from 'react';
import { useSearchParams } from 'react-router';
import { PageContainer } from '@/components/layout/PageContainer';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useSupportSession } from '@/lib/support-session';
import { booksApi, type PaydayRun } from '@/services/books';
import { supportToken } from '@/support/grant';
import { Paydays } from './Paydays';
import { PaydayReview } from './PaydayReview';
import { Accounts } from './Accounts';
import { QuickBooksExport } from './QuickBooksExport';
import { panel } from './review';

type BooksView = 'paydays' | 'export' | 'accounts';

function ClientEntries({ companyId, signer, support, view, changeView }: {
  companyId: number;
  signer: string;
  support: boolean;
  view: BooksView;
  changeView: (view: BooksView) => void;
}) {
  const api = useMemo(() => booksApi(companyId), [companyId]);
  const [page, setPage] = useState(1);
  const [selection, setSelection] = useState<{ payday: PaydayRun; focus?: string } | null>(null);
  const open = (payday: PaydayRun, focus?: string) => setSelection({ payday, focus });
  const readOnly = Boolean(supportToken);
  return (
    <>
      <nav aria-label="Accounting entries views" className="flex gap-2 overflow-x-auto whitespace-nowrap border-b border-gray-200 [scrollbar-width:none]">
        {([
          ['paydays', 'Paydays'],
          ['export', 'QuickBooks file'],
          ['accounts', 'Accounts'],
        ] as const).map(([key, label]) => {
          const current = view === key;
          return <button key={key} type="button" aria-current={current ? 'page' : undefined}
            onClick={() => changeView(key)}
            className={`min-h-11 shrink-0 snap-start rounded-t-md border-b-2 px-4 font-medium ${current ? 'border-primary-600 text-primary-800' : 'border-transparent text-gray-700 hover:bg-gray-100'}`}>
            {label}
          </button>;
        })}
      </nav>
      {(support || readOnly) && <p className="rounded-md bg-blue-50 p-3 text-sm text-blue-950">{readOnly
        ? 'You’re using View as. You can look at entries and accounts. Exit View as to make changes.'
        : 'You’re using Sign in as. You can edit accounts here. Exit Sign in as to sign, withdraw, or download an entry for QuickBooks.'}</p>}
      {view === 'accounts' ? <Accounts api={api} readOnly={readOnly} />
        : view === 'export' ? <QuickBooksExport api={api} support={support} readOnly={readOnly} />
          : selection
            ? <PaydayReview key={selection.payday.id} api={api} selection={selection} signer={signer} support={support || readOnly}
                readOnly={readOnly} open={open} openExport={() => changeView('export')} onBack={() => setSelection(null)} />
            : <Paydays key={page} api={api} page={page} setPage={setPage} open={open} />}
    </>
  );
}

export default function AccountingEntries() {
  const { activeCompany, activeCompanyId, loading } = useCompany();
  const { user } = useAuth();
  const support = useSupportSession();
  const [params, setParams] = useSearchParams();
  const ready = activeCompany && activeCompany.id === activeCompanyId && user;
  const rawView = params.get('view');
  const view: BooksView = rawView === 'accounts' ? 'accounts' : rawView === 'export' ? 'export' : 'paydays';
  return (
    <PageContainer className="mx-auto w-full max-w-5xl space-y-5">
      <header>
        <h1 className="text-2xl font-bold text-gray-950 sm:text-3xl">Accounting entries</h1>
        {ready && <p className="mt-1 break-words text-sm text-gray-600">{activeCompany.name}</p>}
      </header>
      {loading ? <p role="status">Loading the selected client…</p>
        : ready ? <ClientEntries key={`${user.id}-${activeCompanyId}`} companyId={activeCompany.id} signer={user.name} support={support}
            view={view} changeView={(next) => setParams(next === 'paydays' ? {} : { view: next }, { replace: true })} />
          : <p className={panel}>Choose a client to see their accounting entries.</p>}
    </PageContainer>
  );
}
