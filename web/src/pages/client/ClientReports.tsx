import { formatDate, formatDateRange } from '@/lib/display-date';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useMemo, useRef, useState, type KeyboardEvent, type ReactElement, type ReactNode } from 'react';
import { useLocation } from 'react-router';
import { clientReportCatalog, type ClientReport } from './clientReportCatalog';
import { ChevronDown } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { NumericInput } from '@/components/ui/numeric-input';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { ReportDownloadMenu, type ReportDownloadFormat } from '@/components/reports/ReportDownloadMenu';
import { PayrollSourceNotice } from '@/components/reports/PayrollSourceNotice';
import { clientPayPeriodsApi, clientReportsApi, clientEmployeesApi, type PayrollHistoryRecord } from '@/services/api';
import { comparePayPeriodsByPeriod, formatCurrency } from '@/lib/utils';
import { guamBusinessDate, guamTaxPeriod } from '@/lib/payrollBusinessDate';
import { useFirmName } from '@/hooks/useFirmName';
import { clientUnconfirmedEmployerNote } from '@/lib/annual-payroll-notes';
import { ANNUAL_TOTALS_ANCHOR, ClientYearPayrollCost } from './ClientYearPayrollCost';
import { payItemSourceLabel, payItemTaxLabel } from '@/lib/payItemWords';
import { ClientStaffW2s } from './ClientStaffW2s';

function clientSourceStatement(firm: string, statement?: string | null): string {
  if (!statement || statement.includes('QuickBooks source values remain authoritative')) {
    return `Payroll from before ${firm} ran your payroll is shown exactly as it was in QuickBooks. Any corrections are listed separately.`;
  }
  return statement;
}

function finiteAmount(value: number | string | null | undefined): number {
  const parsed = Number(value);
  return value == null || !Number.isFinite(parsed) ? 0 : parsed;
}

type ReportChoice = 'year' | 'payday' | 'employee';

// Each choice has its own address, so a link can open it.
const CHOICES: { id: ReportChoice; hash: string; title: string; about: string }[] = [
  { id: 'year', hash: 'one-year', title: 'A year', about: 'What payroll cost, year by year' },
  { id: 'payday', hash: 'one-payday', title: 'One payday', about: 'Everyone on that payroll' },
  { id: 'employee', hash: 'one-employee', title: 'One employee', about: 'All their paychecks' },
];
const TAX_HASH = 'tax-and-accounting';

// The year's cards already had addresses, and other pages link to them.
const choiceFromHash = (hash: string): ReportChoice => CHOICES.find((choice) => `#${choice.hash}` === hash)?.id ?? 'year';

export function ClientReports() {
  const firm = useFirmName();
  const [employees, setEmployees] = useState<{ id: number; first_name: string; last_name: string }[]>([]);
  const [employeeError, setEmployeeError] = useState<string | null>(null);
  const [employeesLoading, setEmployeesLoading] = useState(true);
  const [employeeId, setEmployeeId] = useState('');
  const today = guamBusinessDate();
  const [reportYear, setReportYear] = useState(() => Number(guamTaxPeriod().tax_year));
  const [quarter, setQuarter] = useState(() => guamTaxPeriod().tax_quarter);
  const [taxScope, setTaxScope] = useState<{ year: number; quarter: string; statement: string | null }>();
  const taxScopeNote = taxScope?.year === reportYear && taxScope.quarter === quarter ? taxScope.statement : null;
  const currentYear = Number(today.slice(0, 4));
  const [payPeriods, setPayPeriods] = useState<PayrollHistoryRecord[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [selectedPayPeriodId, setSelectedPayPeriodId] = useState<string>('');
  const [payrollRegister, setPayrollRegister] = useState<Awaited<ReturnType<typeof clientReportsApi.payrollRegister>>['report'] | null>(null);
  const [ytdSummary, setYtdSummary] = useState<Awaited<ReturnType<typeof clientReportsApi.ytdSummary>>['report'] | null>(null);
  const [annualSummary, setAnnualSummary] = useState<Awaited<ReturnType<typeof clientReportsApi.annualPayrollSummary>>['report'] | null>(null);
  const [annualYear, setAnnualYear] = useState<number | null>(null);
  const [annualFailed, setAnnualFailed] = useState(false);
  const [startDate, setStartDate] = useState(`${currentYear}-01-01`);
  const [endDate, setEndDate] = useState(today);
  const [includeZeroPay, setIncludeZeroPay] = useState(true);
  const ytdRequestSequence = useRef(0);
  const [exporting, setExporting] = useState<string | null>(null);
  // One person's history covers the year so far; the payday dates are their own.
  const [employeeStart, setEmployeeStart] = useState(`${currentYear}-01-01`);
  const [employeeEnd, setEmployeeEnd] = useState(today);
  const { choice, choose, taxOpen, setTaxOpen } = useReportChoice();

  const payPeriodOptions = useMemo(
    () => payPeriods.map((payPeriod) => ({ value: String(payPeriod.id), label: formatDateRange(payPeriod.start_date, payPeriod.end_date) })),
    [payPeriods]
  );

  const loadBaseData = useCallback(async () => {
    try {
      setLoading(true);
      setError(null);
      // Older finished runs can sit past the first page, behind newer drafts.
      const periods = [];
      for (let page = 1; ; page += 1) {
        const response = await clientPayPeriodsApi.list({ page, per_page: 100 });
        periods.push(...response.pay_periods);
        const meta = response.meta;
        if (!meta?.total_pages || response.pay_periods.length === 0 || (meta.current_page ?? page) >= meta.total_pages) break;
      }
      const sorted = periods
        .filter((payPeriod) => payPeriod.record_type === 'native' && (payPeriod.status === 'committed' || payPeriod.test_workspace_role === 'baseline'))
        .sort((a, b) => comparePayPeriodsByPeriod(a, b, 'desc'));
      setPayPeriods(sorted);
      if (sorted[0]) {
        setSelectedPayPeriodId(String(sorted[0].id));
        // Start on dates that have a payday in them, not a new year's first day.
        if (sorted[0].pay_date) {
          setStartDate(sorted[0].pay_date);
          setEndDate(sorted[0].pay_date);
        }
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load reports');
    } finally {
      setLoading(false);
    }
  }, [setError]);

  const loadEmployees = useCallback(async () => {
    setEmployeesLoading(true);
    setEmployeeError(null);
    try {
      const workers = [];
      let page = 1;
      let totalPages = 1;
      do {
        const result = await clientEmployeesApi.list({ per_page: 500, page });
        workers.push(...result.data);
        totalPages = result.meta?.total_pages ?? 1;
        page += 1;
      } while (page <= totalPages);
      setEmployees(workers);
    } catch (err) {
      setEmployeeError(err instanceof Error ? err.message : 'Failed to load employees');
    } finally {
      setEmployeesLoading(false);
    }
  }, []);

  const loadPayrollRegister = useCallback(async () => {
    setPayrollRegister(null);
    try {
      const response = await clientReportsApi.payrollRegister(Number(selectedPayPeriodId));
      setPayrollRegister(response.report ?? null);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load payroll register');
    }
  }, [selectedPayPeriodId, setError]);

  const loadYtdSummary = useCallback(async () => {
    const requestSequence = ++ytdRequestSequence.current;
    setYtdSummary(null);
    setError(null);
    try {
      const response = await clientReportsApi.ytdSummary({ start_date: startDate, end_date: endDate, include_zero_pay: includeZeroPay });
      if (requestSequence === ytdRequestSequence.current) setYtdSummary(response.report ?? null);
    } catch (err) {
      if (requestSequence === ytdRequestSequence.current) setError(err instanceof Error ? err.message : 'Failed to load report data');
    }
  }, [setError, startDate, endDate, includeZeroPay]);

  const loadAnnualSummary = useCallback(async () => {
    try {
      const response = await clientReportsApi.annualPayrollSummary();
      setAnnualSummary(response.report ?? null);
      setAnnualYear(response.current_year ?? null);
    } catch (err) {
      setAnnualFailed(true);
      setError(err instanceof Error ? err.message : 'Failed to load annual payroll totals');
    }
  }, [setError]);

  useEffect(() => {
    void loadBaseData();
    void loadEmployees();
  }, [loadBaseData, loadEmployees]);

  useEffect(() => {
    if (!selectedPayPeriodId) return;
    void loadPayrollRegister();
  }, [loadPayrollRegister, selectedPayPeriodId]);

  useEffect(() => {
    if (loading) return undefined;
    void loadYtdSummary();
    return () => { ytdRequestSequence.current += 1; };
  }, [loadYtdSummary, loading]);

  useEffect(() => {
    void loadAnnualSummary();
  }, [loadAnnualSummary]);

  useEffect(() => {
    let current = true;
    void clientReportsApi.taxSummary({ year: reportYear, quarter })
      .then(({ report }) => {
        if (current) setTaxScope({ year: reportYear, quarter, statement: report?.source?.statement ?? null });
      })
      .catch(() => {
        if (current) setTaxScope(undefined);
      });
    return () => { current = false; };
  }, [reportYear, quarter]);

  const downloadBlob = (blob: Blob, filename: string) => {
    const url = URL.createObjectURL(blob);
    const anchor = document.createElement('a');
    anchor.href = url;
    anchor.download = filename;
    document.body.appendChild(anchor);
    anchor.click();
    anchor.remove();
    window.setTimeout(() => URL.revokeObjectURL(url), 100);
  };

  const exportReport = async (
    key: string,
    fallbackFilename: string,
    loader: () => Promise<{ blob: Blob; filename?: string }>
  ) => {
    try {
      setExporting(key);
      setError(null);
      const file = await loader();
      downloadBlob(file.blob, file.filename || fallbackFilename);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to export report');
    } finally {
      setExporting(null);
    }
  };

  const payrollRegisterFormats: ReportDownloadFormat[] = selectedPayPeriodId ? [
    {
      key: 'register-pdf',
      label: 'PDF',
      description: 'Print-ready payroll register',
      kind: 'pdf',
      loading: exporting === 'register-pdf',
      onSelect: () => exportReport(
        'register-pdf',
        `payroll_register_${selectedPayPeriodId}.pdf`,
        () => clientReportsApi.payrollRegisterPdf(Number(selectedPayPeriodId))
      ),
    },
    {
      key: 'register-xlsx',
      label: 'Excel workbook',
      description: 'Formatted workbook for analysis',
      kind: 'spreadsheet',
      loading: exporting === 'register-xlsx',
      onSelect: () => exportReport(
        'register-xlsx',
        `payroll_register_${selectedPayPeriodId}.xlsx`,
        () => clientReportsApi.payrollRegisterXlsx(Number(selectedPayPeriodId))
      ),
    },
    {
      key: 'register-csv',
      label: 'CSV data',
      description: 'Portable payroll-register rows',
      kind: 'data',
      loading: exporting === 'register-csv',
      onSelect: () => exportReport(
        'register-csv',
        `payroll_register_${selectedPayPeriodId}.csv`,
        () => clientReportsApi.payrollRegisterCsv(Number(selectedPayPeriodId))
      ),
    },
  ] : [];

  const summaryPeriod = { start_date: startDate, end_date: endDate, include_zero_pay: includeZeroPay };
  const summaryFormats: ReportDownloadFormat[] = [
    {
      key: 'summary-pdf',
      label: 'PDF',
      description: 'Print-ready payroll summary',
      kind: 'pdf',
      loading: exporting === 'summary-pdf',
      onSelect: () => exportReport(
        'summary-pdf',
        `payroll_summary_${startDate}_${endDate}.pdf`,
        () => clientReportsApi.ytdSummaryPdf(summaryPeriod)
      ),
    },
    {
      key: 'summary-xlsx',
      label: 'Excel workbook',
      description: 'Formatted period workbook',
      kind: 'spreadsheet',
      loading: exporting === 'summary-xlsx',
      onSelect: () => exportReport(
        'summary-xlsx',
        `payroll_summary_${startDate}_${endDate}.xlsx`,
        () => clientReportsApi.ytdSummaryXlsx(summaryPeriod)
      ),
    },
    {
      key: 'summary-csv',
      label: 'CSV data',
      description: 'Portable employee summary rows',
      kind: 'data',
      loading: exporting === 'summary-csv',
      onSelect: () => exportReport(
        'summary-csv',
        `payroll_summary_${startDate}_${endDate}.csv`,
        () => clientReportsApi.ytdSummaryCsv(summaryPeriod)
      ),
    },
  ];

  const annualSummaryFormats: ReportDownloadFormat[] = [
    {
      key: 'annual-pdf',
      label: 'PDF',
      description: 'Shareable year-by-year summary',
      kind: 'pdf',
      loading: exporting === 'annual-pdf',
      onSelect: () => exportReport('annual-pdf', 'annual_payroll_summary.pdf', clientReportsApi.annualPayrollSummaryPdf),
    },
    {
      key: 'annual-xlsx',
      label: 'Excel workbook',
      description: 'Annual totals and source detail',
      kind: 'spreadsheet',
      loading: exporting === 'annual-xlsx',
      onSelect: () => exportReport('annual-xlsx', 'annual_payroll_summary.xlsx', clientReportsApi.annualPayrollSummaryXlsx),
    },
    {
      key: 'annual-csv',
      label: 'CSV data',
      description: 'One row per payroll year',
      kind: 'data',
      loading: exporting === 'annual-csv',
      onSelect: () => exportReport('annual-csv', 'annual_payroll_summary.csv', clientReportsApi.annualPayrollSummaryCsv),
    },
  ];

  const annualSourceLabel = (row: NonNullable<typeof annualSummary>['years'][number]) => [
    row.cornerstone_payroll_count > 0
      ? `${row.cornerstone_payroll_count} payroll${row.cornerstone_payroll_count === 1 ? '' : 's'} run by ${firm}`
      : null,
    row.quickbooks_payroll_count > 0
      ? `${row.quickbooks_payroll_count} QuickBooks payroll${row.quickbooks_payroll_count === 1 ? '' : 's'}`
      : null,
    row.opening_summary_count > 0
      ? `${row.opening_summary_count} QuickBooks opening summar${row.opening_summary_count === 1 ? 'y' : 'ies'}`
      : null,
    row.adjustment_count > 0
      ? `${row.adjustment_count} ledger adjustment${row.adjustment_count === 1 ? '' : 's'}`
      : null,
  ].filter(Boolean).join(' · ');

  // Outside the loading gate, so "See every year" always has somewhere to go.
  const annualTotalsCard = (
    <Card id={ANNUAL_TOTALS_ANCHOR} className="scroll-mt-24">
      <CardHeader>
        <CardTitle>Annual payroll totals</CardTitle>
        <CardDescription>Every year, from payrolls {firm} ran and any records from before.</CardDescription>
      </CardHeader>
      <CardContent className="space-y-4 p-4">
        {annualSummary && (
          <>
            <div className="rounded-xl border border-blue-200 bg-blue-50 px-4 py-4 text-sm leading-6 text-blue-900">
              <p className="font-semibold">Payroll from before {firm}</p>
              <p className="mt-2">{clientSourceStatement(firm, annualSummary.source_statement)}</p>
            </div>
            <dl className="grid grid-cols-2 gap-3 md:grid-cols-4">
              <Metric label="Pay before taxes, all years" value={formatCurrency(annualSummary.totals.gross_pay)} />
              <Metric label="Take-home pay, all years" value={formatCurrency(annualSummary.totals.net_pay)} />
              <Metric label="Taxes and benefits you paid" value={formatCurrency(finiteAmount(annualSummary.totals.employer_taxes) + finiteAmount(annualSummary.totals.employer_contributions))} />
              <Metric label="Total payroll cost, all years" value={formatCurrency(annualSummary.totals.total_payroll_cost)} />
            </dl>
            <div className="space-y-3 lg:hidden">
              {annualSummary.years.map((row) => (
                <MobileRecordCard key={row.year}>
                  <p className="text-lg font-semibold text-neutral-950">{row.year}</p>
                  <p className="mt-1 text-xs leading-5 text-neutral-600">{annualSourceLabel(row)}</p>
                  {row.excluded_unlinked_paycheck_count > 0 && <p className="mt-2 text-xs text-amber-800">{row.excluded_unlinked_paycheck_count} earlier {row.excluded_unlinked_paycheck_count === 1 ? 'paycheck' : 'paychecks'} not matched to a person and not counted ({formatCurrency(row.excluded_unlinked_gross_pay)} before taxes, {formatCurrency(row.excluded_unlinked_net_pay)} take-home)</p>}
                  {(row.unconfirmed_employer_paycheck_count ?? 0) > 0 && <p className="mt-2 text-xs font-medium text-amber-800">{clientUnconfirmedEmployerNote(row.unconfirmed_employer_paycheck_count ?? 0, firm)}</p>}
                  <div className="mt-4 grid grid-cols-2 gap-3">
                    <MobileField label="Pay before taxes" value={formatCurrency(row.gross_pay)} />
                    <MobileField label="Employee taxes" value={formatCurrency(row.employee_taxes)} />
                    <MobileField label="Deductions" value={formatCurrency(finiteAmount(row.pretax_deductions) + finiteAmount(row.after_tax_deductions))} />
                    <MobileField label="Take-home pay" value={formatCurrency(row.net_pay)} />
                    <MobileField label="Total cost" value={formatCurrency(row.total_payroll_cost)} />
                  </div>
                </MobileRecordCard>
              ))}
              {annualSummary.years.length === 0 && <p className="py-8 text-center text-sm text-neutral-500">No finished paydays yet.</p>}
            </div>
            <div className="hidden lg:block">
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>Year</TableHead>
                  <TableHead className="text-right">Pay before taxes</TableHead>
                  <TableHead className="text-right">Employee taxes</TableHead>
                  <TableHead className="text-right">Deductions</TableHead>
                  <TableHead className="text-right">Take-home pay</TableHead>
                  <TableHead className="text-right">Total cost</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody striped>
                {annualSummary.years.map((row) => (
                  <TableRow key={row.year}>
                    <TableCell>
                      <p className="font-semibold text-gray-900">{row.year}</p>
                      <p className="mt-2 text-xs text-gray-500">{annualSourceLabel(row)}</p>
                      {row.excluded_unlinked_paycheck_count > 0 && (
                        <p className="mt-2 text-xs font-semibold text-amber-700">
                          {row.excluded_unlinked_paycheck_count} earlier {row.excluded_unlinked_paycheck_count === 1 ? 'paycheck' : 'paychecks'} not matched to a person and not counted ({formatCurrency(row.excluded_unlinked_gross_pay)} before taxes, {formatCurrency(row.excluded_unlinked_net_pay)} take-home)
                        </p>
                      )}
                      {(row.unconfirmed_employer_paycheck_count ?? 0) > 0 && (
                        <p className="mt-2 max-w-xs whitespace-normal text-xs font-semibold text-amber-700">{clientUnconfirmedEmployerNote(row.unconfirmed_employer_paycheck_count ?? 0, firm)}</p>
                      )}
                    </TableCell>
                    <TableCell className="text-right tabular-nums">{formatCurrency(row.gross_pay)}</TableCell>
                    <TableCell className="text-right tabular-nums">{formatCurrency(row.employee_taxes)}</TableCell>
                    <TableCell className="text-right tabular-nums">{formatCurrency(finiteAmount(row.pretax_deductions) + finiteAmount(row.after_tax_deductions))}</TableCell>
                    <TableCell className="text-right font-semibold tabular-nums">{formatCurrency(row.net_pay)}</TableCell>
                    <TableCell className="text-right font-semibold tabular-nums">{formatCurrency(row.total_payroll_cost)}</TableCell>
                  </TableRow>
                ))}
                {annualSummary.years.length === 0 && (
                  <TableRow>
                    <TableCell colSpan={6} className="py-10 text-center text-gray-500">
                      No finished paydays yet.
                    </TableCell>
                  </TableRow>
                )}
              </TableBody>
            </Table>
            </div>
          </>
        )}
      </CardContent>
    </Card>
  );

  const fileFor = (report: ClientReport): Record<string, string | number> => {
    if (report.scope === 'period') return { pay_period_id: selectedPayPeriodId };
    if (report.scope === 'employee') return { employee_id: employeeId, start_date: employeeStart, end_date: employeeEnd };
    if (report.scope === 'date') return { as_of_date: endDate };
    return { year: reportYear, quarter };
  };

  // What to choose before a report can be downloaded, so a grey button always says why.
  const missingChoice = (report: ClientReport): string | null => {
    if (report.scope === 'period' && !selectedPayPeriodId) return 'Choose a payday first.';
    if (report.scope === 'employee' && !employeeId) return 'Choose an employee first.';
    return null;
  };

  const reportRows = (place: ClientReport['place']) => clientReportCatalog.filter((report) => report.place === place).map((report) => {
    const missing = missingChoice(report);
    return (
      <ReportRow
        key={report.key}
        title={report.title}
        about={report.about}
        note={missing ?? (taxScopeNote && (report.key === 'tax_summary' || report.key === 'employer_liability') ? taxScopeNote : null)}
      >
        <ReportDownloadMenu
          buttonLabel="Download"
          ariaLabel={`Download ${report.title}`}
          disabled={exporting !== null || missing !== null}
          formats={('pdfOnly' in report ? ['pdf'] : ['pdf', 'xlsx']).map((format) => ({
            key: `${report.key}-${format}`,
            label: format === 'pdf' ? 'PDF' : 'Excel workbook',
            description: report.title,
            kind: format === 'pdf' ? 'pdf' as const : 'spreadsheet' as const,
            loading: exporting === `${report.key}-${format}`,
            onSelect: () => exportReport(`${report.key}-${format}`, `${report.key}.${format}`, () => clientReportsApi.download(report.key, format, fileFor(report))),
          }))}
        />
      </ReportRow>
    );
  });

  const registerTotals: [string, number | null | undefined, boolean?][] = payrollRegister ? [
    ['Pay before taxes', payrollRegister.summary.total_gross, true],
    ['Take-home pay', payrollRegister.summary.total_net, true],
    ['Total taken out', payrollRegister.summary.total_deductions, true],
    ['Other pay', payrollRegister.summary.total_custom_earnings],
    ['Pay items added', (payrollRegister.summary.total_payroll_field_taxable_additions ?? 0) + (payrollRegister.summary.total_payroll_field_non_taxable_additions ?? 0)],
    ['Other deductions', payrollRegister.summary.total_custom_deductions],
    ['Pay items taken out', (payrollRegister.summary.total_payroll_field_pre_tax_deductions ?? 0) + (payrollRegister.summary.total_payroll_field_post_tax_deductions ?? 0)],
    ['Paid by the business', payrollRegister.summary.total_payroll_field_employer_contributions],
  ] : [];

  const people = ytdSummary?.employees ?? [];
  const noPaydays = ytdSummary !== null && people.every((employee) => !finiteAmount(employee.gross_pay) && !finiteAmount(employee.net_pay)
    && !finiteAmount(employee.combined_hours) && !finiteAmount(employee.total_deductions)) && !ytdSummary.payroll_fields?.totals.length;
  // Everything a person can have. One with nothing in it for anybody is left off the page; the download has them all.
  const personColumns = PERSON_COLUMNS.filter((column) => column.always || people.some((employee) => column.value(employee) !== 0));
  const hiddenColumns = PERSON_COLUMNS.length - personColumns.length;
  const totals = ytdSummary?.company_totals;
  const rangeTotals: [string, number, 'hours' | 'money'][] = totals ? [
    ['Hours', finiteAmount(totals.combined_hours), 'hours'],
    ['Overtime hours', finiteAmount(totals.total_overtime_hours), 'hours'],
    ['Health insurance', finiteAmount(totals.health_insurance_deductions), 'money'],
    ['Loan repayments from earlier records', finiteAmount(totals.historical_loan_deductions_unclassified), 'money'],
    ['After-tax 401(k) that earlier records list as before tax', finiteAmount(totals.source_labeled_after_tax_401k_in_pretax_bucket), 'money'],
  ] : [];

  return (
    <div>
      <Header title="Reports" description="Totals and downloads from your finished paydays." />

      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}

        <ReportChoices choice={choice} onChoose={choose} />

        <ChoicePanel id="year" choice={choice}>
          <ClientYearPayrollCost
            years={annualSummary?.years ?? null}
            currentYear={annualYear ?? currentYear}
            failed={annualFailed}
            download={<ReportDownloadMenu formats={annualSummaryFormats} buttonLabel="Download yearly totals" disabled={!annualSummary || exporting !== null} ariaLabel="Download yearly payroll totals" />}
          />
          {annualTotalsCard}
          <ClientStaffW2s settled={annualSummary !== null || annualFailed} />
        </ChoicePanel>

        <ChoicePanel id="payday" choice={choice}>
          {loading ? <p role="status" className="py-12 text-center text-sm text-neutral-600">Loading paydays...</p> : <>
            <Card>
              <CardHeader>
                <CardTitle>One payday</CardTitle>
                <CardDescription>Finished payrolls that {firm} ran. For a payday from before, open it from Pay periods.</CardDescription>
              </CardHeader>
              <CardContent className="space-y-5 p-4 sm:p-6">
                <label className="block max-w-md space-y-1 text-sm font-medium text-neutral-700">
                  <span>Pay period</span>
                  <Select aria-label="Pay period" className="w-full" value={selectedPayPeriodId} onChange={(e) => setSelectedPayPeriodId(e.target.value)}>
                    <option value="">{payPeriodOptions.length ? 'Choose a payday' : 'No finished paydays yet'}</option>
                    {payPeriodOptions.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
                  </Select>
                </label>
                {payrollRegister && (
                  <dl className="grid grid-cols-2 gap-3 md:grid-cols-4">
                    <Metric label="Employees" value={String(payrollRegister.summary.employee_count)} />
                    {registerTotals.filter(([, amount, always]) => always || finiteAmount(amount) !== 0).map(([label, amount]) => (
                      <Metric key={label} label={label} value={formatCurrency(finiteAmount(amount))} />
                    ))}
                  </dl>
                )}
                <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
                  <ReportRow title="Payroll register" about="The full record of this payday: everyone’s pay, taxes and deductions." note={selectedPayPeriodId ? null : 'Choose a payday first.'}>
                    <ReportDownloadMenu
                      formats={selectedPayPeriodId ? payrollRegisterFormats : [{ key: 'register-none', label: 'PDF', kind: 'pdf', onSelect: () => undefined }]}
                      buttonLabel="Download"
                      disabled={!selectedPayPeriodId || exporting !== null}
                      ariaLabel="Download payroll register"
                    />
                  </ReportRow>
                  {reportRows('payday')}
                </ul>
              </CardContent>
            </Card>

            <Card>
              <CardHeader>
                <CardTitle>Everyone’s totals between two dates</CardTitle>
                <CardDescription>Starts on your last finished payday. Choose earlier dates to add more paydays together.</CardDescription>
              </CardHeader>
              <CardContent className="space-y-4 p-4 sm:p-6">
                <div className="grid gap-3 sm:flex sm:flex-wrap sm:items-end">
                  <DateField label="First pay date" ariaLabel="Client report start date" value={startDate} onChange={setStartDate} />
                  <DateField label="Last pay date" ariaLabel="Client report end date" value={endDate} onChange={setEndDate} />
                  <label className="flex min-h-11 items-center gap-2 text-sm text-neutral-700">
                    <input type="checkbox" checked={includeZeroPay} onChange={(e) => setIncludeZeroPay(e.target.checked)} className="h-5 w-5 accent-primary" />
                    Show people who weren’t paid
                  </label>
                </div>
                <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
                  <ReportRow title="Everyone’s totals" about="One line for each person, for the dates above.">
                    <ReportDownloadMenu formats={summaryFormats} buttonLabel="Download" disabled={exporting !== null} ariaLabel="Download everyone’s totals" />
                  </ReportRow>
                  {reportRows('range')}
                </ul>
                <PayrollSourceNotice
                  summary={ytdSummary?.source_summary ? { ...ytdSummary.source_summary, source_statement: clientSourceStatement(firm, ytdSummary.source_summary.source_statement) } : null}
                  mentionFieldScope
                  firm={firm}
                />
                {ytdSummary?.historical_deductions?.source_bucket_totals.length ? (
                  <p role="note" className="text-sm text-amber-900">{ytdSummary.historical_deductions.classification_note}</p>
                ) : null}
                {rangeTotals.some(([, amount]) => amount !== 0) && (
                  <dl className="grid grid-cols-2 gap-3 lg:grid-cols-4">
                    {rangeTotals.filter(([, amount]) => amount !== 0).map(([label, amount, kind]) => (
                      <Metric key={label} label={label} value={kind === 'hours' ? amount.toFixed(2) : formatCurrency(amount)} />
                    ))}
                  </dl>
                )}
                {ytdSummary?.employee_visibility && !ytdSummary.employee_visibility.include_zero_pay && (
                  <p className="text-sm text-neutral-600">
                    {ytdSummary.employee_visibility.active_zero_pay_count} active {ytdSummary.employee_visibility.active_zero_pay_count === 1 ? 'employee who wasn’t paid is' : 'employees who weren’t paid are'} not listed. The totals still count everyone.
                  </p>
                )}
                {!ytdSummary ? null : noPaydays ? (
                  <p className="rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-6 text-center text-sm text-neutral-700">
                    No paydays between these dates.{payPeriods[0]?.pay_date ? ` Your last finished payday was ${formatDate(payPeriods[0].pay_date)}.` : ''}
                  </p>
                ) : <>
                  <div className="space-y-3 lg:hidden" aria-label="Employee payroll summary">
                    {people.map((employee) => (
                      <MobileRecordCard key={employee.employee_id}>
                        <div className="flex flex-wrap items-start justify-between gap-2">
                          <p className="min-w-0 font-semibold text-neutral-950">{employee.name}</p>
                          <div><p className="text-xs font-semibold text-neutral-600">Take-home pay</p><p className="font-semibold tabular-nums text-neutral-950">{formatCurrency(employee.net_pay)}</p></div>
                        </div>
                        <div className="mt-4 grid grid-cols-2 gap-3">
                          {PERSON_COLUMNS.filter((column) => column.label !== 'Take-home pay' && (column.always || column.value(employee) !== 0)).map((column) => (
                            <MobileField key={column.label} label={column.label} value={columnText(column, employee)} />
                          ))}
                        </div>
                      </MobileRecordCard>
                    ))}
                  </div>
                  <div className="hidden lg:block">
                    <Table stickyHeader containerClassName="max-h-[26rem]">
                      <TableHeader>
                        <TableRow>
                          <TableHead>Employee</TableHead>
                          {personColumns.map((column) => <TableHead key={column.label} className="text-right">{column.label}</TableHead>)}
                        </TableRow>
                      </TableHeader>
                      <TableBody striped>
                        {people.map((employee) => (
                          <TableRow key={employee.employee_id}>
                            <TableCell className="font-medium text-neutral-900">{employee.name}</TableCell>
                            {personColumns.map((column) => <TableCell key={column.label} className="text-right tabular-nums">{columnText(column, employee)}</TableCell>)}
                          </TableRow>
                        ))}
                      </TableBody>
                    </Table>
                  </div>
                  {hiddenColumns > 0 && <p className="text-sm text-neutral-600">Amounts that are zero for these dates aren’t shown. The download lists every one.</p>}
                </>}
                {(ytdSummary?.payroll_fields?.totals.length ?? 0) > 0 && (
                  <Fold title="Extra pay and deductions, one by one" about="Each added pay item or deduction, and how it was taxed.">
                    <p className="text-sm text-neutral-600">These come from finished paydays {firm} ran. Payroll from before is in the totals above, but without this detail.</p>
                    <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200">
                      {ytdSummary!.payroll_fields.totals.map((field, index) => (
                        <li key={`${field.label}-${index}`} className="flex flex-wrap items-start justify-between gap-2 px-4 py-3 text-sm">
                          <span className="min-w-0">
                            <span className="block font-medium text-neutral-900">{field.label}</span>
                            <span className="mt-1 block text-neutral-600">{payItemTaxLabel(field.tax_treatment)} · {field.employer_paid ? 'the business paid it' : 'on the employee’s paycheck'} · {field.employee_count ?? 0} {field.employee_count === 1 ? 'person' : 'people'}</span>
                          </span>
                          <span className="font-semibold tabular-nums">{formatCurrency(field.amount)}</span>
                        </li>
                      ))}
                    </ul>
                    {(ytdSummary?.payroll_fields?.entries?.length ?? 0) > 0 && <>
                      <div className="space-y-3 lg:hidden" aria-label="Extra pay and deductions by person">
                        {ytdSummary!.payroll_fields.entries!.map((entry, index) => (
                          <MobileRecordCard key={`${entry.payroll_item_id}-${entry.label}-${index}`}>
                            <div className="flex flex-wrap items-start justify-between gap-2">
                              <p className="min-w-0 font-semibold text-neutral-950">{entry.employee_name || '—'}</p>
                              <p className="font-semibold tabular-nums text-neutral-950">{formatCurrency(entry.amount)}</p>
                            </div>
                            <div className="mt-3 grid grid-cols-2 gap-3">
                              <MobileField label="Pay date" value={formatDate(entry.pay_date) || '—'} />
                              <MobileField label="Pay item" value={entry.label} />
                              <MobileField label="Taxes" value={payItemTaxLabel(entry.tax_treatment)} />
                              <MobileField label="Where it came from" value={payItemSourceLabel(entry.source)} />
                            </div>
                          </MobileRecordCard>
                        ))}
                      </div>
                      <div className="hidden lg:block">
                        <Table stickyHeader containerClassName="max-h-[22rem] rounded-lg border border-neutral-200">
                          <TableHeader>
                            <TableRow>
                              <TableHead>Pay date</TableHead>
                              <TableHead>Employee</TableHead>
                              <TableHead>Pay item</TableHead>
                              <TableHead>Taxes</TableHead>
                              <TableHead>Where it came from</TableHead>
                              <TableHead className="text-right">Amount</TableHead>
                            </TableRow>
                          </TableHeader>
                          <TableBody striped>
                            {ytdSummary!.payroll_fields.entries!.map((entry, index) => (
                              <TableRow key={`${entry.payroll_item_id}-${entry.label}-${index}`}>
                                <TableCell>{formatDate(entry.pay_date) || '—'}</TableCell>
                                <TableCell className="font-medium text-neutral-900">{entry.employee_name || '—'}</TableCell>
                                <TableCell>{entry.label}</TableCell>
                                <TableCell>{payItemTaxLabel(entry.tax_treatment)}</TableCell>
                                <TableCell>{payItemSourceLabel(entry.source)}</TableCell>
                                <TableCell className="text-right font-medium tabular-nums">{formatCurrency(entry.amount)}</TableCell>
                              </TableRow>
                            ))}
                          </TableBody>
                        </Table>
                      </div>
                    </>}
                  </Fold>
                )}
              </CardContent>
            </Card>
          </>}
        </ChoicePanel>

        <ChoicePanel id="employee" choice={choice}>
          <Card>
            <CardHeader>
              <CardTitle>One employee</CardTitle>
              <CardDescription>Everything one person was paid between two dates.</CardDescription>
            </CardHeader>
            <CardContent className="space-y-5 p-4 sm:p-6">
              <div className="grid gap-3 sm:flex sm:flex-wrap sm:items-end">
                <label className="block space-y-1 text-sm font-medium text-neutral-700 sm:min-w-72">
                  <span>Employee</span>
                  <Select disabled={employeesLoading || !!employeeError} aria-label="Report employee" value={employeeId} onChange={e => setEmployeeId(e.target.value)}>
                    <option value="">{employeesLoading ? 'Loading employees...' : 'Choose an employee'}</option>
                    {employees.map(e => <option key={e.id} value={e.id}>{e.first_name} {e.last_name}</option>)}
                  </Select>
                </label>
                <DateField label="First pay date" ariaLabel="Employee report start date" value={employeeStart} onChange={setEmployeeStart} />
                <DateField label="Last pay date" ariaLabel="Employee report end date" value={employeeEnd} onChange={setEmployeeEnd} />
              </div>
              {employeeError && <div role="alert" className="space-y-2 text-sm text-danger-700">
                <p>Employee reports are unavailable: {employeeError}</p>
                <Button variant="outline" onClick={() => void loadEmployees()}>Retry loading employees</Button>
              </div>}
              <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">{reportRows('employee')}</ul>
            </CardContent>
          </Card>
        </ChoicePanel>

        <Fold id={TAX_HASH} title="Tax and accounting reports" about="Form 941, Guam W-1, SWICA and other quarterly files your accountant may ask for." open={taxOpen} onToggle={setTaxOpen}>
          <div className="grid gap-3 sm:max-w-md sm:grid-cols-2">
            <label className="space-y-1 text-sm font-medium text-neutral-700">
              <span>Tax year</span>
              <NumericInput aria-label="Tax year" inputMode="numeric" min={1} value={reportYear} restoreOnEmpty onValueChange={year => setReportYear(year ?? reportYear)} />
            </label>
            <label className="space-y-1 text-sm font-medium text-neutral-700">
              <span>Quarter</span>
              <Select aria-label="Quarter" value={quarter} onChange={e => setQuarter(e.target.value)}>
                {QUARTERS.map(([value, label]) => <option key={value} value={value}>{label}</option>)}
              </Select>
            </label>
          </div>
          <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200 bg-white">{reportRows('tax')}</ul>
        </Fold>
      </div>
    </div>
  );
}

const QUARTERS = [['1', 'January to March'], ['2', 'April to June'], ['3', 'July to September'], ['4', 'October to December']] as const;

type SummaryEmployee = NonNullable<Awaited<ReturnType<typeof clientReportsApi.ytdSummary>>['report']>['employees'][number];
interface PersonColumn { label: string; value: (employee: SummaryEmployee) => number; hours?: boolean; always?: boolean }

const PERSON_COLUMNS: PersonColumn[] = [
  { label: 'Take-home pay', value: (employee) => finiteAmount(employee.net_pay), always: true },
  { label: 'Pay before taxes', value: (employee) => finiteAmount(employee.gross_pay), always: true },
  { label: 'Total taken out', value: (employee) => finiteAmount(employee.total_deductions), always: true },
  { label: 'Guam income tax', value: (employee) => finiteAmount(employee.withholding_tax), always: true },
  { label: 'Hours', value: (employee) => finiteAmount(employee.combined_hours), hours: true },
  { label: 'Overtime hours', value: (employee) => finiteAmount(employee.total_overtime_hours), hours: true },
  { label: 'Other pay', value: (employee) => finiteAmount(employee.custom_earnings_total) },
  { label: 'Pay items added', value: (employee) => finiteAmount(employee.payroll_field_taxable_additions_total) + finiteAmount(employee.payroll_field_non_taxable_additions_total) },
  { label: 'Other deductions', value: (employee) => finiteAmount(employee.custom_deductions_total) },
  { label: 'Pay items taken out', value: (employee) => finiteAmount(employee.payroll_field_pre_tax_deductions_total) + finiteAmount(employee.payroll_field_post_tax_deductions_total) },
  { label: 'Health insurance', value: (employee) => finiteAmount(employee.health_insurance_deductions) },
  { label: 'Loan repayments from earlier records', value: (employee) => finiteAmount(employee.historical_loan_deductions_unclassified) },
  { label: 'Paid by the business', value: (employee) => finiteAmount(employee.payroll_field_employer_contributions_total) },
];

const columnText = (column: PersonColumn, employee: SummaryEmployee): string => column.hours ? column.value(employee).toFixed(2) : formatCurrency(column.value(employee));

/** The open choice, kept in the address. Replacing it there, not navigating, leaves the page where it is. */
function useReportChoice() {
  const location = useLocation();
  const visit = location.key + location.hash;
  const [choice, setChoice] = useState(() => choiceFromHash(location.hash));
  const [taxOpen, setTaxOpen] = useState(() => location.hash === `#${TAX_HASH}`);
  const [seenVisit, setSeenVisit] = useState(visit);
  // A link followed from this page or another opens what it points at.
  if (visit !== seenVisit) {
    setSeenVisit(visit);
    if (location.hash === `#${TAX_HASH}`) setTaxOpen(true);
    else if (location.hash) setChoice(choiceFromHash(location.hash));
  }
  const choose = (next: ReportChoice): void => {
    setChoice(next);
    const hash = CHOICES.find((option) => option.id === next)!.hash;
    window.history.replaceState(window.history.state, '', `${window.location.pathname}${window.location.search}#${hash}`);
  };
  return { choice, choose, taxOpen, setTaxOpen };
}

function ReportChoices({ choice, onChoose }: { choice: ReportChoice; onChoose: (choice: ReportChoice) => void }): ReactElement {
  const buttons = useRef<(HTMLButtonElement | null)[]>([]);
  const move = (event: KeyboardEvent, index: number): void => {
    const next = { ArrowRight: index + 1, ArrowDown: index + 1, ArrowLeft: index - 1, ArrowUp: index - 1, Home: 0, End: CHOICES.length - 1 }[event.key];
    if (next === undefined) return;
    event.preventDefault();
    const target = (next + CHOICES.length) % CHOICES.length;
    onChoose(CHOICES[target].id);
    buttons.current[target]?.focus({ preventScroll: true });
  };
  return (
    <div className="space-y-3">
      <h2 id="report-choices" className="text-lg font-semibold text-neutral-950">What do you want to see?</h2>
      <div role="tablist" aria-labelledby="report-choices" className="grid gap-2 sm:grid-cols-3">
        {CHOICES.map((option, index) => (
          <button
            key={option.id}
            ref={(button) => { buttons.current[index] = button; }}
            type="button"
            role="tab"
            id={`report-tab-${option.id}`}
            aria-selected={choice === option.id}
            aria-controls={option.hash}
            tabIndex={choice === option.id ? 0 : -1}
            onClick={() => onChoose(option.id)}
            onKeyDown={(event) => move(event, index)}
            className={`min-h-11 rounded-xl border-2 px-4 py-3 text-left transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 ${choice === option.id ? 'border-primary-700 bg-primary-50' : 'border-neutral-200 bg-white hover:border-neutral-400'}`}
          >
            <span className="block font-semibold text-neutral-950">{option.title}</span>
            <span className="block text-sm text-neutral-600">{option.about}</span>
          </button>
        ))}
      </div>
    </div>
  );
}

function ChoicePanel({ id, choice, children }: { id: ReportChoice; choice: ReportChoice; children: ReactNode }): ReactElement {
  const option = CHOICES.find((candidate) => candidate.id === id)!;
  return (
    <div role="tabpanel" id={option.hash} aria-labelledby={`report-tab-${id}`} hidden={choice !== id} className="scroll-mt-24 space-y-6">
      {children}
    </div>
  );
}

function ReportRow({ title, about, note, children }: { title: string; about: string; note?: string | null; children: ReactNode }): ReactElement {
  return (
    <li className="flex flex-col gap-3 p-4 sm:flex-row sm:items-center sm:justify-between">
      <div className="min-w-0">
        <p className="font-medium text-neutral-950">{title}</p>
        <p className="text-sm text-neutral-600">{about}</p>
        {note && <p className="mt-1 text-sm font-medium text-neutral-800">{note}</p>}
      </div>
      <div className="shrink-0">{children}</div>
    </li>
  );
}

function Fold({ id, title, about, open, onToggle, children }: { id?: string; title: string; about: string; open?: boolean; onToggle?: (open: boolean) => void; children: ReactNode }): ReactElement {
  return (
    <details id={id} open={open} onToggle={(event) => onToggle?.(event.currentTarget.open)} className="group scroll-mt-24 rounded-2xl border border-neutral-200 bg-white">
      <summary className="flex min-h-11 cursor-pointer list-none items-center justify-between gap-3 rounded-2xl px-4 py-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:px-6">
        <span className="min-w-0">
          <span className="block font-semibold text-neutral-950">{title}</span>
          <span className="block text-sm text-neutral-600">{about}</span>
        </span>
        <ChevronDown className="h-5 w-5 shrink-0 transition-transform group-open:rotate-180" aria-hidden="true" />
      </summary>
      <div className="space-y-4 border-t border-neutral-200 p-4 sm:p-6">{children}</div>
    </details>
  );
}

function DateField({ label, ariaLabel, value, onChange }: { label: string; ariaLabel: string; value: string; onChange: (value: string) => void }): ReactElement {
  return (
    <label className="block space-y-1 text-sm font-medium text-neutral-700">
      <span>{label}</span>
      <input aria-label={ariaLabel} type="date" value={value} onChange={(event) => onChange(event.target.value)} className="block h-11 w-full min-w-0 rounded-md border border-neutral-300 px-3 text-sm sm:w-44" />
    </label>
  );
}

function Metric({ label, value }: { label: string; value: string }) {
  return (
    <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-3 sm:p-4">
      <dt className="text-sm font-medium text-neutral-600">{label}</dt>
      <dd className="mt-1 break-words text-lg font-semibold tabular-nums text-neutral-900 sm:text-xl">{value}</dd>
    </div>
  );
}
