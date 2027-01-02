import { isFlatFeeContractor, payrollResultHours } from './payRunSupport';
import { canCorrectPaycheck } from '@/lib/correctablePaycheck';
import { useState, useRef, useEffect, type ReactNode } from 'react';
import { Link } from 'react-router';
import { MoreHorizontal } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { PayrollRateDetails } from '@/components/payroll/PayrollRateDetails';
import { Card } from '@/components/ui/card';
import { Dialog, DialogContent, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow, TableFooter } from '@/components/ui/table';
import { formatCurrency } from '@/lib/utils';
import { employeeDocumentsPath, employeePath } from '@/lib/routes';
import { priorPeriodHours } from '@/lib/captured-source-worksheet';
import type { Employee, PayrollItem } from '@/types';
import type { PayRunSectionProps } from './usePayRunController';
import { placeResultMenu } from '@/lib/result-menu-placement';
import { payRunPeopleText } from '@/lib/pay-run-people';
import { RaiseNotApplied } from './RaiseNotApplied';
import { retirementLimitCuts } from '@/lib/retirementLimitCut';

type Props = Pick<PayRunSectionProps<'results'>, 'companyId' | 'currentPath' | 'employeeLookup' | 'isCalculated' | 'isCommitted' | 'payPeriod' | 'payrollItems' | 'sortPayrollItems' | 'registerTotals' | 'payrollItemDisplayedHours' | 'setReviewingItem' | 'setEditingItem' | 'setCorrectingItem' | 'setReplacingItem'> & { filters: ReactNode; fullDetail: ReactNode; primaryAction?: ReactNode };
const preferenceKey = 'payroll.results.tax-detail';

export function PayrollResultHours({ item, displayed, includesBaseSalary, employeePayType }: {
  item: PayrollItem;
  displayed: number;
  includesBaseSalary?: boolean;
  employeePayType?: Employee['contractor_pay_type'];
}) {
  if (isFlatFeeContractor(item, employeePayType)) return <span className="text-neutral-600">—</span>;
  const { regular, overtime, holiday, pto } = payrollResultHours(item);
  const isSalary = item.employment_type === 'salary';
  const hasSalaryTimekeeping = Boolean(item.timekeeping_source) || [regular, overtime, holiday, pto].some(value => value !== 0);
  if (isSalary && !hasSalaryTimekeeping) {
    return includesBaseSalary === false
      ? <span className="text-neutral-600" title="Salary hours do not apply to this run">—</span>
      : <span className="whitespace-normal text-xs font-medium text-neutral-600" title="Paid by salary; no hours were recorded for this payroll item">Salary</span>;
  }
  // Contractors earn the contract rate for every hour, including any hours in the overtime column.
  // Overtime can change a nonexempt salaried person's pay, so staff see it apart.
  const showSplit = (item.employment_type === 'hourly' || (isSalary && overtime !== 0)) && (regular + overtime + holiday + pto).toFixed(2) === displayed.toFixed(2);
  const leave = [[holiday, 'holiday'], [pto, 'PTO']].flatMap(([quantity, label]) => {
    const value = Number(quantity);
    return value ? [`${value > 0 ? '+' : '−'}${Math.abs(value)} ${label}`] : [];
  });
  return <><span title={isSalary ? 'Recorded hours for this salaried paycheck' : undefined}>{displayed.toFixed(2)}</span>
    {showSplit && <p className="whitespace-normal text-xs text-neutral-600">{regular.toFixed(2)} reg + {`${overtime.toFixed(2)}\u00a0OT`}</p>}
    {leave.length > 0 && <p className="whitespace-normal text-xs text-neutral-600">{leave.join(' · ')}</p>}
  </>;
}

export function PayRunResultsView(props: Props) {
  const { companyId, currentPath, employeeLookup, isCalculated, isCommitted, payPeriod, payrollItems, sortPayrollItems, registerTotals, payrollItemDisplayedHours, setReviewingItem, setEditingItem, setCorrectingItem, setReplacingItem, filters, fullDetail } = props;
  const [showTaxDetail, setShowTaxDetail] = useState(() => { try { return localStorage.getItem(preferenceKey) === 'true'; } catch { return false; } });
  const [filtersOpen, setFiltersOpen] = useState(false);
  const root = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const openMenus = () => root.current?.querySelectorAll<HTMLDetailsElement>('details[data-result-menu][open]') ?? [];
    const closeOutside = (event: Event) => openMenus().forEach(menu => { if (!menu.contains(event.target as Node)) menu.open = false; });
    // Focusing a trigger or an action with the keyboard can scroll its row after
    // the menu opens. Keep the fixed panel aligned while its trigger is in view.
    const viewport = window.visualViewport;
    let frame: number | undefined;
    const reposition = (event: Event) => {
      if (event.target instanceof Element && event.target.closest('[data-result-menu-panel]')) return;
      if (frame !== undefined) return;
      frame = requestAnimationFrame(() => {
        frame = undefined;
        openMenus().forEach(placeResultMenu);
      });
    };
    document.addEventListener('pointerdown', closeOutside);
    document.addEventListener('scroll', reposition, true);
    window.addEventListener('resize', reposition);
    viewport?.addEventListener('scroll', reposition);
    viewport?.addEventListener('resize', reposition);
    return () => {
      document.removeEventListener('pointerdown', closeOutside);
      document.removeEventListener('scroll', reposition, true);
      window.removeEventListener('resize', reposition);
      viewport?.removeEventListener('scroll', reposition);
      viewport?.removeEventListener('resize', reposition);
      if (frame !== undefined) cancelAnimationFrame(frame);
    };
  }, []);
  const money = (value: unknown) => formatCurrency(Number(value) || 0);
  const rowMenu = (item: PayrollItem): ReactNode => <details data-result-menu className="relative shrink-0" onToggle={event => placeResultMenu(event.currentTarget)} onKeyDown={event => { if (event.key === 'Escape') { event.preventDefault(); event.currentTarget.removeAttribute('open'); event.currentTarget.querySelector('summary')?.focus(); } }}>
    <summary aria-label={`More actions for ${item.employee_name}`} className="inline-flex min-h-11 min-w-11 cursor-pointer list-none items-center justify-center rounded-full border border-neutral-200 text-neutral-700 [&::-webkit-details-marker]:hidden"><MoreHorizontal className="h-4 w-4" aria-hidden="true" /></summary>
    <div data-result-menu-panel className="absolute right-0 z-50 flex w-48 flex-col gap-1 overflow-y-auto rounded-xl border border-neutral-200 bg-white p-2 shadow-lg" onClick={event => { if ((event.target as HTMLElement).closest('button,a')) { const menu = event.currentTarget.parentElement; menu?.removeAttribute('open'); menu?.querySelector('summary')?.focus(); } }}>
      <Link className="min-h-11 px-3 py-2 text-left text-sm text-primary-700" to={employeePath(companyId, item.employee_id, 'overview', { returnTo: currentPath })}>Employee profile</Link>
      {isCalculated && <Button variant="ghost" onClick={() => setEditingItem(item)}>Edit payroll</Button>}
      {isCommitted && item.employment_type !== 'contractor' && payPeriod.cycle !== 'supplemental' && !item.voided && item.check_number && <Button variant="ghost" onClick={() => setReplacingItem(item)}>Replace check</Button>}
    </div>
  </details>;
  // Out of the menu, so someone who came to fix a paycheck sees where to start.
  const canCorrect = (item: PayrollItem) => isCommitted && canCorrectPaycheck(payPeriod, item);
  const correctable = sortPayrollItems.some(canCorrect);
  const documentsNeeded = new Map((payPeriod.new_hire_document_gaps || []).map(gap => [gap.employee_id, gap.missing.length]));
  const documentFlag = (item: PayrollItem): ReactNode => {
    const count = documentsNeeded.get(item.employee_id);
    if (!count) return null;
    return <Link className="font-semibold text-warning-800 underline" to={employeeDocumentsPath(companyId, item.employee_id, { returnTo: currentPath })} aria-label={`${count} document${count === 1 ? '' : 's'} needed for ${item.employee_name}: open documents`}>{count} document{count === 1 ? '' : 's'} needed</Link>;
  };
  const otherFlags = (item: PayrollItem) => [item.voided ? 'Voided' : '', ...(isCommitted ? [] : retirementLimitCuts(item).map(cut => `${cut.label} cut to ${formatCurrency(cut.applied)} by the yearly limit`)), item.correction_pay_basis_hold ? 'Pay setup held' : '', item.withholding_tax_override != null ? 'Guam income tax override' : '', Number(item.withholding_tax_adjustment) ? 'Guam income tax adjustment' : '', item.employment_type === 'contractor' ? '1099' : '', item.time_tracking_provenance ? 'Time tracking linked' : '', priorPeriodHours(item) !== 0 ? `${priorPeriodHours(item).toFixed(2)} prior-period hrs` : '', (item.wage_rate_hours || []).length > 1 ? 'Multiple rates' : '', Number(item.net_pay) < 0 ? 'Negative net' : ''].filter(Boolean).join(' · ');
  const flags = (item: PayrollItem): ReactNode => {
    const documents = documentFlag(item);
    const others = otherFlags(item);
    const raise = payPeriod.client_raises_waiting?.some(entry => entry.employee_id === item.employee_id)
      ? <RaiseNotApplied payPeriod={payPeriod} companyId={companyId} employeeId={item.employee_id} name={item.employee_name} /> : null;
    if (!documents && !raise) return others || '—';
    return <>{raise}{raise && documents && ' · '}{documents}{others && ` · ${others}`}</>;
  };
  return <Card ref={root} className="min-w-0 overflow-visible">
    <div className="flex flex-wrap items-center justify-between gap-2 border-b border-neutral-200 px-3 py-2 sm:px-4">
      <div className="flex flex-wrap items-center gap-3"><h3 className="font-semibold text-neutral-950">Employee payroll</h3>{props.primaryAction}</div>
      <div className="flex flex-wrap items-center gap-3">
        <Button variant="outline" size="sm" className="min-h-11 sm:hidden" onClick={() => setFiltersOpen(true)}>Filters</Button>
        <label className="inline-flex min-h-11 cursor-pointer items-center gap-2 text-sm text-neutral-700"><input type="checkbox" className="h-4 w-4 accent-primary-700" checked={showTaxDetail} onChange={event => { const value = event.target.checked; setShowTaxDetail(value); try { localStorage.setItem(preferenceKey, String(value)); } catch { /* Preference storage is optional. */ } }} />Show tax detail</label>
      </div>
    </div>
    <div className="hidden border-b border-neutral-200 p-3 sm:block">{filters}</div>
    <Dialog open={filtersOpen} onOpenChange={setFiltersOpen}><DialogContent className="max-w-lg"><DialogHeader><DialogTitle>Filters</DialogTitle></DialogHeader><div className="space-y-3">{filters}</div><Button onClick={() => setFiltersOpen(false)}>Show results</Button></DialogContent></Dialog>
    {correctable && <p className="border-b border-neutral-200 px-3 py-2 text-sm text-neutral-700 sm:px-4">Someone paid the wrong amount? Find them here and choose <strong>Correct</strong>. You’ll see what changes before anything is saved.</p>}
    <div hidden={!showTaxDetail}>{fullDetail}</div>
    <div hidden={showTaxDetail}>
      <div className="hidden sm:block">
        <Table aria-label="Employee payroll results" stickyHeader className="table-fixed tabular-nums text-neutral-950 [&_th]:px-2 [&_td]:px-2 [&_td]:py-3">
          <TableHeader><TableRow><TableHead className="w-[21%]">Employee</TableHead><TableHead className="w-[15%] text-right">Hours</TableHead><TableHead className="w-[10%] text-right">Gross</TableHead><TableHead className="w-[11%] text-right">Deductions</TableHead><TableHead className="w-[10%] text-right">Net</TableHead><TableHead className={correctable ? 'w-[13%]' : 'w-[18%]'}>Flags</TableHead><TableHead className={correctable ? 'w-[20%] text-right' : 'w-[15%]'}>{correctable ? 'Actions' : 'Details'}</TableHead></TableRow></TableHeader>
          <TableBody>{sortPayrollItems.map(item => <TableRow key={item.id} tabIndex={0} className="cursor-pointer focus-visible:outline-2 focus-visible:outline-primary-700" onClick={event => { if (!(event.target as HTMLElement).closest('button,a,details')) setReviewingItem(item); }} onKeyDown={event => { if (event.target === event.currentTarget && ['Enter', ' '].includes(event.key)) { event.preventDefault(); setReviewingItem(item); } }}>
            <TableCell className="whitespace-normal break-words"><p className="whitespace-normal break-words font-semibold">{item.employee_name}</p><p className="whitespace-normal break-words text-xs text-neutral-600">{item.department_name || item.employment_type}</p><PayrollRateDetails rate={item.pay_rate_explanation} /></TableCell>
            <TableCell className="text-right"><PayrollResultHours item={item} displayed={payrollItemDisplayedHours(item)} includesBaseSalary={payPeriod.includes_base_salary} employeePayType={employeeLookup.get(item.employee_id)?.contractor_pay_type} /></TableCell>
            <TableCell className="text-right">{money(item.gross_pay)}</TableCell><TableCell className="text-right">{money(item.total_deductions)}</TableCell><TableCell className="text-right font-semibold">{money(item.net_pay)}</TableCell><TableCell className="text-xs text-neutral-700"><p className="min-w-0 max-w-full whitespace-normal [overflow-wrap:anywhere]">{flags(item)}</p></TableCell>
            <TableCell><div className="flex min-w-0 items-center justify-end gap-1"><button type="button" aria-label="Details: open payroll item" className="min-h-11 shrink-0 text-sm font-semibold text-primary-700 underline" onClick={() => setReviewingItem(item)}>Details</button>{canCorrect(item) && <button type="button" aria-label={`Correct ${item.employee_name}’s pay`} className="min-h-11 shrink-0 px-2 text-sm font-semibold text-primary-700 underline" onClick={() => setCorrectingItem(item)}>Correct</button>}{rowMenu(item)}</div></TableCell>
          </TableRow>)}</TableBody>
          <TableFooter><TableRow><TableCell>{sortPayrollItems.length === payrollItems.length ? 'Totals' : 'Filtered totals'} <span className="block text-xs font-normal">{payRunPeopleText(sortPayrollItems)}</span></TableCell><TableCell className="text-right">{registerTotals.hours.toFixed(2)}</TableCell><TableCell className="text-right">{money(registerTotals.gross)}</TableCell><TableCell className="text-right">{money(registerTotals.deductions)}</TableCell><TableCell className="text-right">{money(registerTotals.net)}</TableCell><TableCell colSpan={2} /></TableRow></TableFooter>
        </Table>
      </div>
      <div className="divide-y divide-neutral-200 sm:hidden" aria-label="Employee payroll results">
        {sortPayrollItems.map(item => <section key={item.id} aria-label={`Payroll result for ${item.employee_name}`} className="space-y-3 p-3">
          <div className="flex items-start justify-between gap-3"><button className="min-h-11 min-w-0 break-words text-left font-semibold text-primary-800" onClick={() => setReviewingItem(item)}>{item.employee_name}<span className="block text-xs font-normal text-neutral-600">{item.department_name || item.employment_type}</span></button><div className="max-w-[50%] shrink-0 break-words text-right"><p className="text-xs text-neutral-600">Net pay</p><p className="text-lg font-semibold tabular-nums text-neutral-950">{money(item.net_pay)}</p></div></div>
          <PayrollRateDetails rate={item.pay_rate_explanation} />
          <dl className="grid grid-cols-3 gap-2 text-sm tabular-nums"><div><dt className="text-xs text-neutral-600">Hours</dt><dd><PayrollResultHours item={item} displayed={payrollItemDisplayedHours(item)} includesBaseSalary={payPeriod.includes_base_salary} employeePayType={employeeLookup.get(item.employee_id)?.contractor_pay_type} /></dd></div><div><dt className="text-xs text-neutral-600">Gross</dt><dd>{money(item.gross_pay)}</dd></div><div><dt className="text-xs text-neutral-600">Deductions</dt><dd>{money(item.total_deductions)}</dd></div></dl>
          <div className="flex items-center justify-between gap-2"><p className="min-w-0 flex-1 whitespace-normal text-xs text-neutral-700 [overflow-wrap:anywhere]">{flags(item) === '—' ? '' : flags(item)}</p><div className="flex shrink-0 items-center gap-2"><Button variant="outline" size="sm" onClick={() => setReviewingItem(item)}>Details</Button>{canCorrect(item) && <Button variant="outline" size="sm" aria-label={`Correct ${item.employee_name}’s pay`} onClick={() => setCorrectingItem(item)}>Correct</Button>}{rowMenu(item)}</div></div>
        </section>)}
      </div>
      {sortPayrollItems.length === 0 && <p className="p-4 text-sm text-neutral-600">No employees match these filters.</p>}
    </div>
  </Card>;
}
