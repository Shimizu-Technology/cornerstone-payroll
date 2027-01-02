import { formatDate } from '@/lib/display-date';
import { isTestWorkspaceCompany } from '@/lib/company-write-access';
import { financeWriteBlockedMessage } from '@/components/finance/FinanceWriteNotice';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useRef, useState } from 'react';
import { ArrowDownToLine, FileText, Plus, Receipt, Search, Store, Upload, X } from 'lucide-react';
import { useSearchParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { ActionMenu } from '@/components/ui/action-menu';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { controlClassName } from '@/components/ui/field-styles';
import { Textarea } from '@/components/ui/textarea';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { FinanceBookSelector, useFinanceBook } from '@/contexts/FinanceBookContext';
import { expenseVendorsApi, expensesApi, type BlobDownload, type Expense, type ExpenseSummary, type ExpenseVendor } from '@/services/api';

type ExpenseForm = {
  source_key: string;
  expense_vendor_id: string;
  category: string;
  description: string;
  expense_on: string;
  due_on: string;
  total_amount: string;
  currency: string;
  reference_number: string;
};

const today = () => {
  const date = new Date();
  return `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}-${String(date.getDate()).padStart(2, '0')}`;
};
const emptyExpense = (): ExpenseForm => ({
  source_key: `ui:${globalThis.crypto?.randomUUID?.() ?? `${Date.now()}-${Math.random()}`}`,
  expense_vendor_id: '', category: '', description: '', expense_on: today(), due_on: '',
  total_amount: '', currency: 'USD', reference_number: '',
});
const inputClass = controlClassName('mt-1');

function money(value: string | number, currency = 'USD') {
  return new Intl.NumberFormat('en-US', { style: 'currency', currency }).format(Number(value));
}

function downloadBlob(data: BlobDownload, fallback: string) {
  const url = URL.createObjectURL(data.blob);
  const link = document.createElement('a');
  link.href = url;
  link.download = data.filename || fallback;
  document.body.append(link);
  link.click();
  link.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
}

const statusWords: Record<Expense['payment_status'], string> = {
  open: 'Not paid', partial: 'Part paid', paid: 'Paid', overdue: 'Overdue', voided: 'Voided',
};

function StatusLabel({ status }: { status: Expense['payment_status'] }) {
  const colors: Record<Expense['payment_status'], string> = {
    open: 'border-neutral-200 bg-neutral-50 text-neutral-700',
    partial: 'border-amber-200 bg-amber-50 text-amber-800',
    paid: 'border-emerald-200 bg-emerald-50 text-emerald-800',
    overdue: 'border-rose-200 bg-rose-50 text-rose-800',
    voided: 'border-neutral-200 bg-neutral-100 text-neutral-500',
  };
  return <span className={`shrink-0 rounded-full border px-2.5 py-1 text-xs font-semibold ${colors[status]}`}>{statusWords[status]}</span>;
}

export function ExpenseLedger() {
  const { user } = useAuth();
  const { activeOrganizationId, activeCompany } = useCompany();
  const { activeBook } = useFinanceBook();
  const financeReadOnly = isTestWorkspaceCompany(activeCompany);
  const organizationId = activeOrganizationId || user?.organization_id;
  const [expenses, setExpenses] = useState<Expense[]>([]);
  const [summary, setSummary] = useState<ExpenseSummary | null>(null);
  const [vendors, setVendors] = useState<ExpenseVendor[]>([]);
  const [selected, setSelected] = useState<Expense | null>(null);
  const [page, setPage] = useState(1);
  const [totalCount, setTotalCount] = useState(0);
  const [vendorFilter, setVendorFilter] = useState('all');
  const [kindFilter, setKindFilter] = useState<'all' | Expense['entry_kind']>('all');
  const [statusFilter, setStatusFilter] = useState('all');
  const [search, setSearch] = useState('');
  const [debouncedSearch, setDebouncedSearch] = useState('');
  const [searchParams] = useSearchParams();
  // "Add a bill" on Finances overview opens the form straight away.
  const [showExpenseForm, setShowExpenseForm] = useState(() => searchParams.get('add') === 'bill' && !financeReadOnly);
  const [showVendorForm, setShowVendorForm] = useState(false);
  const [form, setForm] = useState<ExpenseForm>(emptyExpense);
  const [alreadyPaid, setAlreadyPaid] = useState(false);
  const [purchasePaidOn, setPurchasePaidOn] = useState(today);
  const [purchaseMethod, setPurchaseMethod] = useState('card');
  const [purchaseReference, setPurchaseReference] = useState('');
  const [purchaseEvidenceNote, setPurchaseEvidenceNote] = useState('');
  const [vendorName, setVendorName] = useState('');
  const [vendorEmail, setVendorEmail] = useState('');
  const [paymentAmount, setPaymentAmount] = useState('');
  const [paymentDate, setPaymentDate] = useState(today);
  const [paymentMethod, setPaymentMethod] = useState('ach');
  const [paymentReference, setPaymentReference] = useState('');
  const [reversePaymentId, setReversePaymentId] = useState<number | null>(null);
  const [reversalReason, setReversalReason] = useState('');
  const [voidReason, setVoidReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [loading, setLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const requestSequence = useRef(0);
  const detailRef = useRef<HTMLElement>(null);

  useEffect(() => {
    const timer = window.setTimeout(() => setDebouncedSearch(search.trim()), 250);
    return () => window.clearTimeout(timer);
  }, [search]);

  const load = useCallback(async (nextPage = 1) => {
    if (!organizationId) return;
    const sequence = ++requestSequence.current;
    try {
      const [expenseData, vendorData] = await Promise.all([
        expensesApi.list({ page: nextPage, per_page: 50, vendor_id: vendorFilter === 'all' ? undefined : Number(vendorFilter),
          kind: kindFilter === 'all' ? undefined : kindFilter,
          q: debouncedSearch || undefined, status: statusFilter === 'all' ? undefined : statusFilter }),
        expenseVendorsApi.list(),
      ]);
      if (sequence !== requestSequence.current) return;
      setExpenses(expenseData.expenses);
      setSummary(expenseData.summary);
      setTotalCount(expenseData.meta.total_count);
      setVendors(vendorData.expense_vendors);
      setPage(nextPage);
      setError(null);
    } catch (loadError) {
      if (sequence === requestSequence.current) setError(loadError instanceof Error ? loadError.message : 'Unable to load expenses');
    } finally {
      if (sequence === requestSequence.current) setLoading(false);
    }
  }, [organizationId, vendorFilter, kindFilter, debouncedSearch, statusFilter, setError]);

  useEffect(() => {
    setExpenses([]);
    setSummary(null);
    setVendors([]);
    setSelected(null);
    setPage(1);
    setLoading(true);
    void load(1);
    return () => { requestSequence.current += 1; };
  }, [organizationId, vendorFilter, kindFilter, debouncedSearch, statusFilter, load]);
  const summaryMoney = (field: 'balance_due' | 'amount_paid') => summary?.currencies.length
    ? summary.currencies.map((entry) => `${summary.currencies.length > 1 ? `${entry.currency} ` : ''}${money(entry[field], entry.currency)}`).join(' · ')
    : money(0);

  const filtered = kindFilter !== 'all' || vendorFilter !== 'all' || statusFilter !== 'all' || Boolean(debouncedSearch);
  const clearFilters = () => { setKindFilter('all'); setVendorFilter('all'); setStatusFilter('all'); setSearch(''); setDebouncedSearch(''); };
  // The figures follow the filters, so say what they cover.
  const figuresCover = !filtered ? 'All vendors' : vendorFilter !== 'all' && kindFilter === 'all' && statusFilter === 'all' && !debouncedSearch
    ? vendors.find((vendor) => String(vendor.id) === vendorFilter)?.name ?? 'This vendor' : 'In this list';
  const run = async (action: () => Promise<void>, readOnlyAction = false) => {
    if (financeReadOnly && !readOnlyAction) { setError(financeWriteBlockedMessage); return; }
    setBusy(true);
    setError(null);
    setNotice(null);
    try { await action(); }
    catch (actionError) { setError(actionError instanceof Error ? actionError.message : 'The action could not be completed'); }
    finally { setBusy(false); }
  };

  const exportList = () => run(async () => downloadBlob(await expensesApi.export({
    vendor_id: vendorFilter === 'all' ? undefined : Number(vendorFilter),
    kind: kindFilter === 'all' ? undefined : kindFilter,
    q: debouncedSearch || undefined,
    status: statusFilter === 'all' ? undefined : statusFilter,
  }), 'expenses.csv'), true);

  const refreshSelected = async (id: number) => {
    const result = await expensesApi.show(id);
    setSelected(result.expense);
    await load(page);
  };

  const saveVendor = () => run(async () => {
    if (!vendorName.trim()) throw new Error('Enter a vendor name');
    const response = await expenseVendorsApi.create({ name: vendorName.trim(), email: vendorEmail.trim() || undefined });
    await load();
    setForm((current) => ({ ...current, expense_vendor_id: String(response.expense_vendor.id) }));
    setVendorName('');
    setVendorEmail('');
    setShowVendorForm(false);
    setShowExpenseForm(true);
    setNotice('Vendor saved. Add the expense details below.');
  });

  const saveExpense = () => run(async () => {
    if (!form.expense_vendor_id || !form.category.trim() || !form.description.trim() || !form.expense_on) {
      throw new Error('Choose a vendor and enter a category, description, and bill or purchase date');
    }
    if (!(Number(form.total_amount) > 0)) throw new Error('Enter an amount greater than zero');
    if (alreadyPaid && !purchaseReference.trim() && !purchaseEvidenceNote.trim()) {
      throw new Error('Add a statement reference or a note about the payment before marking this paid');
    }
    const response = await expensesApi.create({
      expense_vendor_id: Number(form.expense_vendor_id), category: form.category.trim(),
      description: form.description.trim(), expense_on: form.expense_on, due_on: alreadyPaid ? undefined : form.due_on || undefined,
      total_amount: form.total_amount, currency: form.currency, reference_number: form.reference_number.trim() || undefined,
      source_key: form.source_key,
    }, alreadyPaid ? { paid_on: purchasePaidOn, payment_method: purchaseMethod,
      reference_number: purchaseReference.trim() || undefined, notes: purchaseEvidenceNote.trim() || undefined } : undefined);
    await load(1);
    setSelected((await expensesApi.show(response.expense.id)).expense);
    setForm(emptyExpense());
    setAlreadyPaid(false);
    setPurchasePaidOn(today());
    setPurchaseReference('');
    setPurchaseEvidenceNote('');
    setShowExpenseForm(false);
    setNotice(alreadyPaid ? 'Paid purchase recorded. Add its original receipt in the detail panel.'
      : 'Vendor bill recorded. Add its original and record payments when they clear.');
  });

  const openExpense = (id: number) => run(async () => {
    await refreshSelected(id);
    if (window.innerWidth < 1280) {
      window.requestAnimationFrame(() => detailRef.current?.scrollIntoView({ block: 'start',
        behavior: window.matchMedia('(prefers-reduced-motion: reduce)').matches ? 'instant' : 'smooth' }));
    }
  }, true);

  const savePayment = () => run(async () => {
    if (!selected) return;
    await expensesApi.recordPayment(selected.id, {
      amount: paymentAmount, paid_on: paymentDate, payment_method: paymentMethod,
      reference_number: paymentReference.trim() || undefined,
    });
    await refreshSelected(selected.id);
    setPaymentAmount('');
    setPaymentReference('');
    setNotice('Payment recorded with its date and method.');
  });

  const reversePayment = () => run(async () => {
    if (!selected || !reversePaymentId || !reversalReason.trim()) throw new Error('Enter a reversal reason');
    await expensesApi.reversePayment(selected.id, reversePaymentId, reversalReason.trim());
    await refreshSelected(selected.id);
    setReversePaymentId(null);
    setReversalReason('');
    setNotice('Payment reversed; its original record remains in the ledger.');
  });

  const uploadReceipt = (file: File | undefined) => run(async () => {
    if (!selected || !file) return;
    await expensesApi.uploadArtifact(selected.id, file);
    await refreshSelected(selected.id);
    setNotice('Original receipt attached.');
  });

  const voidExpense = () => run(async () => {
    if (!selected || !voidReason.trim()) throw new Error('Enter a void reason');
    await expensesApi.void(selected.id, voidReason.trim());
    await refreshSelected(selected.id);
    setVoidReason('');
    setNotice('Expense voided with its reason retained.');
  });

  return (
    <div className="space-y-6">
      <Header title="Bills & purchases" description="What your firm owes, what it paid, and the original bills and receipts." mobileSticky={false}
        contextLabel="Financial book" contextValue={activeBook.name}
        actions={<div className="flex flex-wrap gap-2">
          <Button disabled={financeReadOnly} onClick={() => setShowExpenseForm((value) => !value)}><Plus className="mr-1.5 h-4 w-4" />Bill or purchase</Button>
          <ActionMenu size="md" menuLabel="More for bills and purchases" ariaLabel="More for bills and purchases" items={[
            { key: 'vendor', label: 'Add a vendor', icon: <Store className="h-4 w-4" />, unavailable: financeReadOnly ? financeWriteBlockedMessage : undefined, onSelect: () => setShowVendorForm(true) },
            { key: 'download', label: 'Download this list', icon: <ArrowDownToLine className="h-4 w-4" />, unavailable: busy ? 'Wait for this page to finish.' : undefined, onSelect: () => void exportList() },
          ]} />
        </div>} />

      <div className="space-y-6 px-4 pb-8 sm:px-6 lg:px-8">
        <FinanceBookSelector compactLabel="Whose bills" disabled={busy || loading} />
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
        {notice && <ActionFeedback tone="success" message={notice} />}

        <Card><CardContent className="p-0">
          <dl className="grid grid-cols-2 sm:grid-cols-3" aria-label="Totals for this list">
            {[
              { label: 'You still owe', value: summaryMoney('balance_due') },
              { label: 'Overdue', value: `${summary?.overdue_count || 0} ${summary?.overdue_count === 1 ? 'bill' : 'bills'}` },
              { label: 'Paid', value: summaryMoney('amount_paid') },
            ].map(({ label, value }) => <div key={label} className="min-w-0 px-4 py-3">
              <dt className="text-sm text-neutral-600">{label}</dt>
              <dd className="mt-0.5 break-words text-lg font-semibold tabular-nums text-neutral-950">{value}<span className="ml-2 text-xs font-normal text-neutral-600">{figuresCover}</span></dd>
            </div>)}
          </dl>
        </CardContent></Card>

        {showVendorForm && <section className="rounded-xl border border-neutral-200 bg-white p-5 shadow-sm" aria-label="Add vendor">
          <div className="mb-4 flex items-center justify-between"><h2 className="text-lg font-semibold text-neutral-950">New vendor</h2><Button type="button" variant="ghost" className="h-11 w-11 shrink-0 !p-0" aria-label="Close vendor form" onClick={() => setShowVendorForm(false)}><X className="h-4 w-4" /></Button></div>
          <div className="grid gap-3 sm:grid-cols-2">
            <label className="text-sm font-medium">Vendor name<Input className="mt-1" value={vendorName} onChange={(event) => setVendorName(event.target.value)} /></label>
            <label className="text-sm font-medium">Email (optional)<Input className="mt-1" type="email" value={vendorEmail} onChange={(event) => setVendorEmail(event.target.value)} /></label>
          </div>
          <Button className="mt-4" onClick={saveVendor} disabled={busy || financeReadOnly}>Save vendor</Button>
        </section>}

        {showExpenseForm && <section className="rounded-xl border border-neutral-200 bg-white p-5 shadow-sm" aria-label="Add expense">
          <div className="mb-4 flex items-center justify-between"><div><h2 className="text-lg font-semibold text-neutral-950">Add a bill or purchase</h2><p className="text-sm text-neutral-600">Do you still have to pay it, or is it already paid?</p></div><Button type="button" variant="ghost" className="h-11 w-11 shrink-0 !p-0" aria-label="Close expense form" onClick={() => setShowExpenseForm(false)}><X className="h-4 w-4" /></Button></div>
          <fieldset className="mb-4 flex flex-wrap gap-4" aria-label="Expense payment state">
            <label className="flex items-center gap-2 text-sm font-medium"><input type="radio" name="expense-entry-kind" checked={!alreadyPaid} onChange={() => setAlreadyPaid(false)} />A bill to pay</label>
            <label className="flex items-center gap-2 text-sm font-medium"><input type="radio" name="expense-entry-kind" checked={alreadyPaid} onChange={() => setAlreadyPaid(true)} />Something already paid</label>
          </fieldset>
          {!vendors.some((vendor) => vendor.active) && !loading && <p className="mb-4 text-sm text-neutral-700">Add the vendor first, then the bill. <button type="button" className="min-h-11 font-semibold text-primary-800 underline underline-offset-4" onClick={() => setShowVendorForm(true)}>Add a vendor</button></p>}
          <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
            <label className="text-sm font-medium">Vendor<select className={inputClass} value={form.expense_vendor_id} onChange={(event) => setForm({ ...form, expense_vendor_id: event.target.value })}><option value="">Choose vendor</option>{vendors.filter((vendor) => vendor.active).map((vendor) => <option key={vendor.id} value={vendor.id}>{vendor.name}</option>)}</select></label>
            <label className="text-sm font-medium">Category<Input className="mt-1" value={form.category} onChange={(event) => setForm({ ...form, category: event.target.value })} placeholder="Software, travel, supplies…" /></label>
            <label className="text-sm font-medium">{alreadyPaid ? 'Purchase date' : 'Bill date'}<Input className="mt-1" type="date" value={form.expense_on} onChange={(event) => setForm({ ...form, expense_on: event.target.value })} /></label>
            {!alreadyPaid && <label className="text-sm font-medium">Due date (optional)<Input className="mt-1" type="date" value={form.due_on} onChange={(event) => setForm({ ...form, due_on: event.target.value })} /></label>}
            <label className="text-sm font-medium">Amount<Input className="mt-1" type="number" min="0.01" step="0.01" value={form.total_amount} onChange={(event) => setForm({ ...form, total_amount: event.target.value })} /></label>
            <label className="text-sm font-medium">Currency<Input className="mt-1" value={form.currency} maxLength={3} onChange={(event) => setForm({ ...form, currency: event.target.value.toUpperCase() })} /></label>
            <label className="text-sm font-medium sm:col-span-2">Vendor bill or reference<Input className="mt-1" value={form.reference_number} onChange={(event) => setForm({ ...form, reference_number: event.target.value })} /></label>
            <label className="text-sm font-medium sm:col-span-2 lg:col-span-4">Description<Textarea className="mt-1" rows={2} value={form.description} onChange={(event) => setForm({ ...form, description: event.target.value })} /></label>
          </div>
          {alreadyPaid && <div className="mt-4 grid gap-4 rounded-xl border border-emerald-200 bg-emerald-50/50 p-4 sm:grid-cols-2 lg:grid-cols-4">
            <div className="sm:col-span-2 lg:col-span-4"><h3 className="text-sm font-semibold text-neutral-950">How it was paid</h3><p className="text-xs text-neutral-600">Only mark it paid when you see it on the bank or card statement. You can attach the receipt after saving.</p></div>
            <label className="text-sm font-medium">Paid on<Input className="mt-1" type="date" value={purchasePaidOn} onChange={(event) => setPurchasePaidOn(event.target.value)} /></label>
            <label className="text-sm font-medium">Method<select className={inputClass} value={purchaseMethod} onChange={(event) => setPurchaseMethod(event.target.value)}><option value="card">Card</option><option value="ach">ACH</option><option value="check">Check</option><option value="wire">Wire</option><option value="cash">Cash</option><option value="other">Other</option></select></label>
            <label className="text-sm font-medium">Statement or transaction reference<Input className="mt-1" value={purchaseReference} onChange={(event) => setPurchaseReference(event.target.value)} /></label>
            <label className="text-sm font-medium">Note about the payment<Input className="mt-1" value={purchaseEvidenceNote} onChange={(event) => setPurchaseEvidenceNote(event.target.value)} /></label>
          </div>}
          <Button className="mt-4" onClick={saveExpense} disabled={busy || financeReadOnly}>{alreadyPaid ? 'Save paid purchase' : 'Save vendor bill'}</Button>
        </section>}

        <div className={`grid items-start gap-6 ${selected || expenses.length > 0 ? 'xl:grid-cols-[minmax(0,1fr)_390px]' : ''}`}>
          <section className="min-w-0 overflow-hidden rounded-xl border border-neutral-200 bg-white shadow-sm" aria-label="Bills and purchases">
            {(filtered || search || expenses.length > 0 || loading) && <div className="grid grid-cols-2 gap-3 border-b border-neutral-200 p-4 lg:grid-cols-3">
              <div className="relative col-span-2 lg:col-span-3"><Search className="pointer-events-none absolute left-3 top-3 h-4 w-4 text-neutral-400" /><Input className="pl-9" placeholder="Search bills and purchases" value={search} onChange={(event) => setSearch(event.target.value)} aria-label="Search bills and purchases" /></div>
              <select className={controlClassName()} value={kindFilter} onChange={(event) => setKindFilter(event.target.value as typeof kindFilter)} aria-label="Filter bills and purchases"><option value="all">Bills & purchases</option><option value="bill">Bills</option><option value="purchase">Purchases</option></select>
              <select className={controlClassName('order-last col-span-2 lg:order-none lg:col-span-1')} value={vendorFilter} onChange={(event) => setVendorFilter(event.target.value)} aria-label="Filter by vendor"><option value="all">All vendors</option>{vendors.map((vendor) => <option key={vendor.id} value={vendor.id}>{vendor.name}</option>)}</select>
              <select className={controlClassName()} value={statusFilter} onChange={(event) => setStatusFilter(event.target.value)} aria-label="Filter expenses by status"><option value="all">All statuses</option><option value="open">Not paid</option><option value="partial">Part paid</option><option value="overdue">Overdue</option><option value="paid">Paid</option></select>
            </div>}
            {loading ? <p className="p-8 text-sm text-neutral-500">Loading bills and purchases…</p> : expenses.length === 0 ? <div className="flex min-h-64 flex-col items-center justify-center p-8 text-center"><Receipt className="h-10 w-10 text-neutral-300" aria-hidden="true" />
              <h2 className="mt-3 font-semibold text-neutral-900">{filtered ? 'Nothing matches' : 'No bills or purchases yet'}</h2>
              <p className="mt-1 max-w-sm text-sm text-neutral-600">{filtered ? 'Clear the search and filters to see the full list.' : 'Add what your firm has to pay, or something it already bought.'}</p>
              {filtered ? <Button className="mt-4" variant="outline" onClick={clearFilters}>Clear search and filters</Button>
                : !showExpenseForm && !showVendorForm && <Button className="mt-4" variant="outline" disabled={financeReadOnly} onClick={() => setShowExpenseForm(true)}>Add a bill</Button>}
            </div> : <>
              <div className="divide-y divide-neutral-100">{expenses.map((expense) => <button key={expense.id} type="button" onClick={() => void openExpense(expense.id)} className={`w-full px-4 py-4 text-left hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-500 ${selected?.id === expense.id ? 'bg-primary-50' : ''}`}>
                <span className="sr-only">Open </span>
                <div className="flex items-start justify-between gap-3"><p className="min-w-0 break-words font-semibold text-neutral-950">{expense.vendor_name}</p><span className="shrink-0 text-right font-semibold tabular-nums text-neutral-950">{Number(expense.balance_due) > 0 ? `Owe ${money(expense.balance_due, expense.currency)}` : money(expense.total_amount, expense.currency)}</span></div>
                <div className="mt-1 flex items-start justify-between gap-3 text-sm text-neutral-600"><p className="min-w-0">{expense.entry_kind === 'bill' ? 'Bill' : 'Purchase'} · {formatDate(expense.expense_on)} · {expense.category}
                  <span className="block">{expense.entry_kind === 'purchase' ? expense.payment_status === 'paid' ? 'Paid when added' : 'Payment reversed' : expense.due_on ? `Due ${formatDate(expense.due_on)}` : 'No due date'}{Number(expense.balance_due) > 0 && Number(expense.balance_due) !== Number(expense.total_amount) ? ` · Total ${money(expense.total_amount, expense.currency)}` : ''}</span></p><StatusLabel status={expense.payment_status} /></div>
              </button>)}</div>
            </>}
            {totalCount > 0 && <div className="flex items-center justify-between gap-3 border-t border-neutral-200 px-4 py-3 text-xs text-neutral-600"><span>{totalCount} {totalCount === 1 ? 'record' : 'records'} · page {page} of {Math.max(1, Math.ceil(totalCount / 50))}</span><div className="flex gap-2"><Button size="sm" variant="outline" disabled={busy || page <= 1} onClick={() => { setLoading(true); void load(page - 1); }}>Previous</Button><Button size="sm" variant="outline" disabled={busy || page * 50 >= totalCount} onClick={() => { setLoading(true); void load(page + 1); }}>Next</Button></div></div>}
          </section>

          {(selected || expenses.length > 0) && <aside ref={detailRef} className={`${selected ? '' : 'hidden xl:block'} scroll-mt-4 rounded-xl border border-neutral-200 bg-white p-5 shadow-sm xl:sticky xl:top-28`} aria-label="Bill or purchase details">
            {!selected ? <div className="py-10 text-center"><Receipt className="mx-auto h-8 w-8 text-neutral-300" /><h2 className="mt-3 font-semibold text-neutral-900">Select a bill or purchase</h2><p className="mt-1 text-sm text-neutral-500">Payment history and original documents appear here.</p></div> : <>
              <div className="flex items-start justify-between gap-3"><div><p className="text-sm font-medium text-neutral-600">{selected.entry_kind === 'bill' ? 'Bill' : 'Purchase'}</p><h2 className="mt-1 text-xl font-bold text-neutral-950">{selected.vendor_name}</h2><p className="mt-1 text-sm text-neutral-500">{selected.description}</p></div><StatusLabel status={selected.payment_status} /></div>
              <dl className="mt-5 grid grid-cols-2 gap-3 border-y border-neutral-200 py-4 text-sm"><div><dt className="text-neutral-500">Total</dt><dd className="font-semibold tabular-nums">{money(selected.total_amount, selected.currency)}</dd></div><div><dt className="text-neutral-500">You still owe</dt><dd className="font-semibold tabular-nums">{money(selected.balance_due, selected.currency)}</dd></div><div><dt className="text-neutral-500">{selected.entry_kind === 'bill' ? 'Bill date' : 'Purchase date'}</dt><dd>{formatDate(selected.expense_on)}</dd></div><div><dt className="text-neutral-500">Due date</dt><dd>{formatDate(selected.due_on) || '—'}</dd></div></dl>

              <div className="mt-5"><h3 className="text-sm font-semibold text-neutral-950">Original documents</h3><ul className="mt-2 space-y-2">{selected.artifacts?.map((artifact) => <li key={artifact.id}><button className="inline-flex items-center gap-2 text-sm text-primary-700 hover:underline" onClick={() => void run(async () => downloadBlob(await expensesApi.downloadArtifact(selected.id, artifact.id), artifact.filename), true)}><FileText className="h-4 w-4" />{artifact.filename}</button></li>)}</ul>{!selected.artifacts?.length && <p className="mt-2 text-xs text-neutral-500">No bill or receipt attached yet.</p>}{!financeReadOnly && !selected.voided_at && <label className="mt-3 inline-flex cursor-pointer items-center gap-2 text-sm font-semibold text-primary-700"><Upload className="h-4 w-4" />Attach PDF or image<input className="sr-only" type="file" accept="application/pdf,image/jpeg,image/png,image/webp" onChange={(event) => { const file = event.target.files?.[0]; if (file) void uploadReceipt(file); event.target.value = ''; }} /></label>}</div>

              <div className="mt-6 border-t border-neutral-200 pt-5"><h3 className="text-sm font-semibold text-neutral-950">Payments</h3><ul className="mt-3 space-y-3">{selected.payments?.map((payment) => <li key={payment.id} className="rounded-lg bg-neutral-50 p-3 text-sm"><div className="flex items-start justify-between gap-2"><div><p className={payment.reversed_at ? 'text-neutral-400 line-through' : 'font-semibold text-neutral-900'}>{money(payment.amount, selected.currency)}</p><p className="text-xs text-neutral-500">{formatDate(payment.paid_on)} · {payment.payment_method}{payment.reference_number ? ` · ${payment.reference_number}` : ''}</p></div>{!payment.reversed_at && !selected.voided_at && <button disabled={financeReadOnly} className="text-xs font-medium text-rose-700 hover:underline" onClick={() => { setReversePaymentId(payment.id); setReversalReason(''); }}>Reverse</button>}</div>{payment.reversed_at && <p className="mt-1 text-xs text-rose-700">Reversed: {payment.reversal_reason}</p>}</li>)}</ul>{!selected.payments?.length && <p className="mt-2 text-xs text-neutral-500">No payment has been recorded.</p>}
                {reversePaymentId && <div className="mt-3 rounded-lg border border-rose-200 p-3"><label className="text-xs font-medium">Reason for reversal<Input className="mt-1" value={reversalReason} onChange={(event) => setReversalReason(event.target.value)} /></label><div className="mt-2 flex gap-2"><Button size="sm" variant="danger" disabled={financeReadOnly || busy} onClick={reversePayment}>Reverse payment</Button><Button size="sm" variant="ghost" onClick={() => setReversePaymentId(null)}>Cancel</Button></div></div>}
                {!selected.voided_at && Number(selected.balance_due) > 0 && <div className="mt-4 grid grid-cols-2 gap-2"><p className="col-span-2 rounded-lg bg-amber-50 px-3 py-2 text-xs leading-5 text-amber-900">Only record a payment when you see it on the bank or card statement. A bill or receipt alone doesn’t prove it was paid.</p><label className="text-xs font-medium">Amount<Input className="mt-1" type="number" min="0.01" step="0.01" max={selected.balance_due} value={paymentAmount} onChange={(event) => setPaymentAmount(event.target.value)} /></label><label className="text-xs font-medium">Paid on<Input className="mt-1" type="date" value={paymentDate} onChange={(event) => setPaymentDate(event.target.value)} /></label><label className="text-xs font-medium">Method<select className={inputClass} value={paymentMethod} onChange={(event) => setPaymentMethod(event.target.value)}>{['ach', 'card', 'check', 'wire', 'cash', 'other'].map((method) => <option key={method} value={method}>{method.toUpperCase()}</option>)}</select></label><label className="text-xs font-medium">Reference<Input className="mt-1" value={paymentReference} onChange={(event) => setPaymentReference(event.target.value)} /></label><Button className="col-span-2 mt-1" disabled={financeReadOnly || busy || !paymentAmount} onClick={savePayment}>Record payment</Button></div>}
              </div>

              {!selected.voided_at && Number(selected.amount_paid) === 0 && <div className="mt-6 border-t border-neutral-200 pt-5"><label className="text-xs font-medium">Void reason<Input className="mt-1" value={voidReason} onChange={(event) => setVoidReason(event.target.value)} /></label><Button className="mt-2" variant="outline" size="sm" disabled={financeReadOnly || busy || !voidReason.trim()} onClick={voidExpense}>Void record</Button></div>}
            </>}
          </aside>}
        </div>
      </div>
    </div>
  );
}
