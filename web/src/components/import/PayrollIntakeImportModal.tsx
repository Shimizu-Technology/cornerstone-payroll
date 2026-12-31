import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useEffect, useMemo, useRef, useState, type ClipboardEvent } from 'react';
import { AlertTriangle, CheckCircle2, ClipboardList, Download, FileText, RefreshCw, UploadCloud, UserPlus } from 'lucide-react';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Card } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { NumericInput } from '@/components/ui/numeric-input';
import { Select } from '@/components/ui/select';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { Textarea } from '@/components/ui/textarea';
import { ApiError, employeesApi, payrollIntakeImportsApi } from '@/services/api';
import type {
  PayrollIntakeApplyResponse,
  PayrollIntakeApplyRowPayload,
  PayrollIntakeDescriptor,
  PayrollIntakeDispositionTarget,
  PayrollIntakeImportData,
  PayrollIntakeRowData,
} from '@/services/api';
import type { ContractorPayType, ContractorType, Employee, EmployeeFormData, EmploymentType, PayFrequency, PayPeriod, PayrollItem } from '@/types';
import { formatCurrency } from '@/lib/utils';
import { roundHours } from '@/lib/periodHours';
import { acceptStringForSlot, templateFormatsForSlot } from '@/lib/importSources';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';

const MAX_INTAKE_FILES = 10;

interface PayrollIntakeImportModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  payPeriodId: number;
  descriptor?: PayrollIntakeDescriptor | null;
  employees: Employee[];
  onEmployeeCreated?: (employee: Employee) => void;
  onSourcePreviewed?: () => void;
  onImportComplete: (payPeriod: PayPeriod & { payroll_items?: PayrollItem[] }) => void;
}

type Step = 'upload' | 'preview' | 'applying' | 'done';
type EditableRow = PayrollIntakeRowData & { include: boolean };
type NewEmployeeWageRateForm = { label: string; rate: string; is_primary: boolean };
type NewEmployeeForm = {
  first_name: string;
  last_name: string;
  employment_type: EmploymentType;
  salary_type: 'annual' | 'per_period' | 'variable';
  contractor_type: ContractorType;
  contractor_pay_type: ContractorPayType;
  pay_frequency: PayFrequency;
  pay_rate: string;
  hire_date: string;
  wage_rates: NewEmployeeWageRateForm[];
};

const toNumber = (value: unknown): number => {
  const parsed = typeof value === 'number' ? value : Number(value);
  return Number.isFinite(parsed) ? parsed : 0;
};

const fullName = (employee: Employee) => `${employee.first_name} ${employee.last_name}`.trim();

const defaultWageRates = (): NewEmployeeWageRateForm[] => [
  { label: 'Primary', rate: '', is_primary: true },
];

const defaultNewEmployeeForm = (sourceName = ''): NewEmployeeForm => {
  const parts = sourceName.trim().split(/\s+/).filter(Boolean);
  const firstName = parts.length <= 1 ? sourceName.trim() : parts[0];
  const lastName = parts.length <= 1 ? '' : parts.slice(1).join(' ');

  return {
    first_name: firstName,
    last_name: lastName,
    employment_type: 'hourly',
    salary_type: 'annual',
    contractor_type: 'individual',
    contractor_pay_type: 'hourly',
    pay_frequency: 'biweekly',
    pay_rate: '',
    hire_date: guamBusinessDate(),
    wage_rates: defaultWageRates(),
  };
};

function severityVariant(severity?: string) {
  if (severity === 'error') return 'danger' as const;
  if (severity === 'warning') return 'warning' as const;
  return 'info' as const;
}

function blockingErrorsFor(row: EditableRow) {
  return (row.errors || []).filter((entry) => entry.code !== 'duplicate_employee_id');
}

function readinessBadge(row: EditableRow, isDuplicate = false) {
  if (row.disposition === 'pending') return <Badge variant="danger">Needs outcome</Badge>;
  if (row.disposition === 'excluded') return <Badge variant="outline">Excluded</Badge>;
  if (row.disposition === 'deferred') return <Badge variant="warning">Deferred</Badge>;
  if (row.disposition === 'informational') return <Badge variant="info">Informational</Badge>;
  if (!row.employee_id) return <Badge variant="danger">Needs match</Badge>;
  if (isDuplicate || blockingErrorsFor(row).length > 0) return <Badge variant="danger">Blocked</Badge>;
  if ((row.warnings || []).length > 0) return <Badge variant="warning">Review</Badge>;
  return <Badge variant="success">Ready</Badge>;
}

function overtimeRuleLabel(mode?: string): string {
  switch (mode) {
    case 'source_reports': return 'Taken from the time report';
    case 'daily_records': return 'Over 40 hours per workweek, using daily or weekly hours';
    case 'total_as_regular_warn_over_80': return 'Weekly split when available, otherwise totals count as regular with a warning over the period limit';
    default: return 'Weekly split (40 hrs/week)';
  }
}

export function PayrollIntakeImportModal({
  open,
  onOpenChange,
  payPeriodId,
  descriptor,
  employees,
  onEmployeeCreated,
  onSourcePreviewed,
  onImportComplete,
}: PayrollIntakeImportModalProps) {
  const sourceType = descriptor?.key || 'spike_email';
  const acceptsPastedText = descriptor ? descriptor.accepts_pasted_text : sourceType === 'spike_email';
  const isEmployeeIdMatch = descriptor?.employee_match === 'employee_id';
  const primaryFileSlot = descriptor?.files?.[0] || null;
  const templateFormats = templateFormatsForSlot(primaryFileSlot);
  const fileAccept = primaryFileSlot ? acceptStringForSlot(primaryFileSlot) : 'image/*,.pdf';
  const modalTitle = sourceType === 'spike_email'
    ? 'Spike Payroll Intake'
    : sourceType === 'cornerstone_workbook'
      ? 'Cornerstone Workbook Intake'
      : `${descriptor?.label || 'Payroll'} Intake`;
  const modalDescription = sourceType === 'spike_email'
    ? 'Paste the Spike payroll email or upload screenshots. Review every extracted row before applying taxable paid-out tips.'
    : sourceType === 'cornerstone_workbook'
      ? 'Download this pay period’s pre-filled Excel or CSV workbook, then upload the completed file to preview and apply.'
      : `Upload or paste source payroll data for ${descriptor?.source_label || descriptor?.label || sourceType} and review every row before applying.`;
  const [step, setStep] = useState<Step>('upload');
  const [pastedText, setPastedText] = useState('');
  const [files, setFiles] = useState<File[]>([]);
  const tooManyFiles = files.length > MAX_INTAKE_FILES;
  const hasIntakeInput = Boolean(pastedText.trim() || files.length);
  const [loading, setLoading] = useState(false);
  const [downloadingFormat, setDownloadingFormat] = useState<'xlsx' | 'csv' | null>(null);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [importData, setImportData] = useState<PayrollIntakeImportData | null>(null);
  const [rows, setRows] = useState<EditableRow[]>([]);
  const [acknowledgeWarnings, setAcknowledgeWarnings] = useState(false);
  const [forceOverwrite, setForceOverwrite] = useState(false);
  // Rows whose hours were typed over and are high but possible: staff confirm exactly those hours.
  const [highHoursQuestion, setHighHoursQuestion] = useState<{ rowId: number; name: string; question: string; hours: { regular: number; overtime: number; holiday?: number } }[] | null>(null);
  const [doneSummary, setDoneSummary] = useState<{
    applied: number;
    skipped: number;
    skippedItems: { name: string; reason: string }[];
    errors: string[];
  } | null>(null);
  const [localEmployees, setLocalEmployees] = useState<Employee[]>(employees);
  const [createEmployeeRow, setCreateEmployeeRow] = useState<EditableRow | null>(null);
  const [newEmployeeForm, setNewEmployeeForm] = useState<NewEmployeeForm>(() => defaultNewEmployeeForm());
  const [creatingEmployee, setCreatingEmployee] = useState(false);
  const [createEmployeeError, setCreateEmployeeError, createEmployeeErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [currentPackage, setCurrentPackage] = useState<PayrollIntakeImportData | null>(null);
  const [dispositionTargets, setDispositionTargets] = useState<PayrollIntakeDispositionTarget[]>([]);
  const [replacementConfirmed, setReplacementConfirmed] = useState(false);
  const [replacementReason, setReplacementReason] = useState('');
  const fileInputRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    setLocalEmployees(employees);
  }, [employees]);

  // A closed window keeps no open hours question.
  useEffect(() => {
    if (!open) setHighHoursQuestion(null);
  }, [open]);

  useEffect(() => {
    if (!open) return;

    let active = true;
    payrollIntakeImportsApi.list(payPeriodId).then((response) => {
      if (!active) return;
      setCurrentPackage(response.imports.find((entry) => entry.source_type === sourceType && entry.current) || null);
      setDispositionTargets(response.disposition_targets || []);
    }).catch((err) => {
      if (active) setError(err instanceof Error ? err.message : 'Could not load the files already imported');
    });
    return () => { active = false; };
  }, [open, payPeriodId, sourceType, setError]);

  const employeeOptions = useMemo(() => (
    [...localEmployees]
      .sort((a, b) => fullName(a).localeCompare(fullName(b)))
      .map((employee) => ({ value: String(employee.id), label: fullName(employee) }))
  ), [localEmployees]);

  const totals = useMemo(() => rows.reduce((acc, row) => {
    if (row.disposition !== 'included') return acc;
    acc.regular += toNumber(row.regular_hours);
    acc.overtime += toNumber(row.overtime_hours);
    acc.reportedTips += toNumber(row.reported_tips);
    acc.paidOutTips += toNumber(row.tips_paid_out);
    return acc;
  }, { regular: 0, overtime: 0, reportedTips: 0, paidOutTips: 0 }), [rows]);

  const includedRows = rows.filter((row) => row.disposition === 'included');
  const duplicateEmployeeIds = useMemo(() => {
    const counts = new Map<number, number>();
    rows.forEach((row) => {
      if (row.disposition !== 'included' || !row.employee_id) return;
      counts.set(row.employee_id, (counts.get(row.employee_id) || 0) + 1);
    });
    return new Set(Array.from(counts.entries()).filter(([, count]) => count > 1).map(([employeeId]) => employeeId));
  }, [rows]);
  const hasWarnings = includedRows.some((row) => (row.warnings || []).length > 0) || (importData?.warnings || []).length > 0;
  const hasBlockingRowErrors = includedRows.some((row) => blockingErrorsFor(row).length > 0);
  const hasBlockingMissingMatches = includedRows.some((row) => !row.employee_id);
  const hasDuplicateEmployeeMappings = duplicateEmployeeIds.size > 0;
  const hasIncompleteDispositions = rows.some((row) => (
    row.disposition === 'pending'
      || (['excluded', 'deferred', 'informational'].includes(row.disposition) && !row.disposition_reason?.trim())
      || (row.disposition === 'deferred' && !row.target_pay_period_id)
  ));
  const canApply = rows.length > 0 && !hasIncompleteDispositions && !hasBlockingMissingMatches && !hasDuplicateEmployeeMappings && !hasBlockingRowErrors && (!hasWarnings || acknowledgeWarnings);
  const replacementReady = !replacementConfirmed || replacementReason.trim().length > 0;

  const reviewPackage = (sourcePackage: PayrollIntakeImportData) => {
    setImportData(sourcePackage);
    setRows(sourcePackage.rows.map((row) => {
      const disposition = row.disposition !== 'pending'
        ? row.disposition
        : row.employee_id && (row.errors || []).length === 0 ? 'included' : 'pending';
      return { ...row, disposition, include: disposition === 'included' };
    }));
    setAcknowledgeWarnings(false);
    setStep('preview');
  };

  const reset = () => {
    setStep('upload');
    setPastedText('');
    setFiles([]);
    setLoading(false);
    setError(null);
    setImportData(null);
    setRows([]);
    setAcknowledgeWarnings(false);
    setForceOverwrite(false);
    setDoneSummary(null);
    setCreateEmployeeRow(null);
    setCreateEmployeeError(null);
    setCreatingEmployee(false);
    setCurrentPackage(null);
    setDispositionTargets([]);
    setReplacementConfirmed(false);
    setReplacementReason('');
    setHighHoursQuestion(null);
  };

  const handleClose = () => {
    if (loading || step === 'applying' || creatingEmployee) return;
    reset();
    onOpenChange(false);
  };

  const addFiles = (nextFiles: FileList | File[]) => {
    const incoming = Array.from(nextFiles);
    if (incoming.length === 0) return;
    if (primaryFileSlot?.max === 1) {
      setFiles([incoming[0]]);
      return;
    }
    setFiles((current) => {
      const existingKeys = new Set(current.map((file) => `${file.name}:${file.size}:${file.lastModified}`));
      return [...current, ...incoming.filter((file) => !existingKeys.has(`${file.name}:${file.size}:${file.lastModified}`))];
    });
  };

  const handlePaste = (event: ClipboardEvent<HTMLTextAreaElement>) => {
    const pastedFiles = Array.from(event.clipboardData.files || []).filter((file) => file.type.startsWith('image/'));
    if (pastedFiles.length > 0) addFiles(pastedFiles);
  };

  const handleDownloadTemplate = async (format: 'xlsx' | 'csv') => {
    try {
      setDownloadingFormat(format);
      setError(null);
      const { blob, filename } = await payrollIntakeImportsApi.downloadTemplate(payPeriodId, format, sourceType);
      const url = URL.createObjectURL(blob);
      const anchor = document.createElement('a');
      anchor.href = url;
      anchor.download = filename || `cornerstone-workbook.${format}`;
      document.body.appendChild(anchor);
      anchor.click();
      anchor.remove();
      URL.revokeObjectURL(url);
    } catch (err) {
      setError(err instanceof Error ? err.message : `Failed to download ${format.toUpperCase()} template`);
    } finally {
      setDownloadingFormat(null);
    }
  };

  const handlePreview = async () => {
    if (tooManyFiles || !hasIntakeInput) return;

    try {
      setLoading(true);
      setError(null);
      const response = await payrollIntakeImportsApi.preview(payPeriodId, {
        source_type: sourceType,
        pasted_text: pastedText,
        files,
        supersedes_package_id: currentPackage && replacementConfirmed ? currentPackage.package_id : undefined,
        supersession_reason: currentPackage && replacementConfirmed ? replacementReason.trim() : undefined,
      });
      setDispositionTargets(response.disposition_targets || []);
      setCurrentPackage(response.import.current ? response.import : currentPackage);
      reviewPackage(response.import);
      onSourcePreviewed?.();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to preview payroll intake');
    } finally {
      setLoading(false);
    }
  };

  const updateRow = (rowId: number, patch: Partial<EditableRow>) => {
    setRows((current) => current.map((row) => (row.id === rowId ? normalizeRow({ ...row, ...patch }) : row)));
  };

  const updateWeekTips = (rowId: number, key: 'week1_tips' | 'week2_tips', value: number) => {
    setRows((current) => current.map((row) => {
      if (row.id !== rowId) return row;

      const next = { ...row, [key]: Math.max(0, value) };
      const totalTips = toNumber(next.week1_tips) + toNumber(next.week2_tips);
      return normalizeRow({ ...next, reported_tips: totalTips, tips_paid_out: totalTips });
    }));
  };

  const isSourceReportedOvertime = (row: EditableRow) => {
    const resolved = row.source_payload?.resolved_overtime_mode;
    const mode = typeof resolved === 'string' && resolved ? resolved : descriptor?.overtime_mode;
    return mode === 'source_reports';
  };

  const updateWeekHours = (rowId: number, key: 'week1_hours' | 'week2_hours', value: number): void => {
    setRows((current) => current.map((row) => {
      if (row.id !== rowId) return row;

      const next = { ...row, [key]: Math.max(0, value) };
      if (isSourceReportedOvertime(row)) {
        return normalizeRow(next);
      }
      const week1 = toNumber(next.week1_hours);
      const week2 = toNumber(next.week2_hours);
      const regularHours = Math.min(week1, 40) + Math.min(week2, 40);
      const overtimeHours = Math.max(week1 - 40, 0) + Math.max(week2 - 40, 0);
      const sourceTotal = toNumber(row.extracted_total_hours);
      const weeklyTotalMatches = Math.abs((week1 + week2) - sourceTotal) <= 0.01;
      const errors = (row.errors || []).filter((entry) => (
        !['weekly_hours_required', 'incomplete_weekly_hours'].includes(entry.code) || !weeklyTotalMatches
      ));
      return normalizeRow({ ...next, regular_hours: regularHours, overtime_hours: overtimeHours, errors });
    }));
  };

  const updateReportedTips = (rowId: number, value: number) => {
    const nextReported = Math.max(0, value);
    setRows((current) => current.map((row) => (
      row.id === rowId ? { ...row, reported_tips: nextReported } : row
    )));
  };

  const commitReportedTips = (rowId: number) => {
    setRows((current) => current.map((row) => {
      if (row.id !== rowId) return row;
      const nextReported = Math.max(0, toNumber(row.reported_tips));
      const nextPaidOut = Math.min(Math.max(0, toNumber(row.tips_paid_out)), nextReported);
      return normalizeRow({ ...row, reported_tips: nextReported, tips_paid_out: nextPaidOut });
    }));
  };

  const updatePaidOutTips = (rowId: number, value: number) => {
    const nextPaidOut = Math.max(0, value);
    if (sourceType === 'cornerstone_workbook') {
      setRows((current) => current.map((row) => {
        if (row.id !== rowId) return row;
        return normalizeRow({
          ...row,
          tips_paid_out: nextPaidOut,
          reported_tips: Math.max(toNumber(row.reported_tips), nextPaidOut),
        });
      }));
      return;
    }
    updateRow(rowId, { reported_tips: nextPaidOut, tips_paid_out: nextPaidOut });
  };

  const normalizeRow = (row: EditableRow): EditableRow => {
    const paidOut = Math.max(0, toNumber(row.tips_paid_out));
    const reportedTips = Math.max(0, toNumber(row.reported_tips), paidOut);
    const errors = row.employee_id
      ? (row.errors || []).filter((warning) => warning.code !== 'unmatched_employee')
      : row.errors;
    return { ...row, tips_paid_out: paidOut, reported_tips: reportedTips, errors };
  };

  const openCreateEmployee = (row: EditableRow) => {
    setCreateEmployeeRow(row);
    setNewEmployeeForm(defaultNewEmployeeForm(row.source_employee_name));
    setCreateEmployeeError(null);
  };

  const hourlyRateMode = newEmployeeForm.employment_type === 'hourly' ||
    (newEmployeeForm.employment_type === 'contractor' && newEmployeeForm.contractor_pay_type === 'hourly');

  const updateWageRate = (index: number, patch: Partial<NewEmployeeWageRateForm>) => {
    setNewEmployeeForm((current) => {
      const wageRates = current.wage_rates.map((rate, candidateIndex) => {
        if (candidateIndex !== index) return rate;
        return { ...rate, ...patch };
      });

      if (patch.is_primary) {
        wageRates.forEach((rate, candidateIndex) => {
          rate.is_primary = candidateIndex === index;
        });
      }

      return { ...current, wage_rates: wageRates };
    });
  };

  const addWageRate = () => {
    setNewEmployeeForm((current) => ({
      ...current,
      wage_rates: [
        ...current.wage_rates,
        { label: `Rate ${current.wage_rates.length + 1}`, rate: '', is_primary: current.wage_rates.length === 0 },
      ],
    }));
  };

  const removeWageRate = (index: number) => {
    setNewEmployeeForm((current) => {
      const wageRates = current.wage_rates.filter((_, candidateIndex) => candidateIndex !== index);
      if (wageRates.length === 0) wageRates.push({ label: 'Primary', rate: '', is_primary: true });
      if (!wageRates.some((rate) => rate.is_primary)) wageRates[0].is_primary = true;
      return { ...current, wage_rates: wageRates };
    });
  };

  const handleCreateEmployee = async () => {
    if (!importData || !createEmployeeRow) return;

    const cleanedWageRates = newEmployeeForm.wage_rates
      .map((rate) => ({ ...rate, label: rate.label.trim(), numericRate: Number(rate.rate) }))
      .filter((rate) => rate.label || rate.rate.trim());
    const primaryRate = hourlyRateMode ? cleanedWageRates.find((rate) => rate.is_primary) || cleanedWageRates[0] : null;
    const payRate = hourlyRateMode ? Number(primaryRate?.numericRate) : Number(newEmployeeForm.pay_rate);

    if (!newEmployeeForm.first_name.trim() || !newEmployeeForm.last_name.trim()) {
      setCreateEmployeeError('First and last name are required.');
      return;
    }
    if (hourlyRateMode && cleanedWageRates.length === 0) {
      setCreateEmployeeError('Add at least one wage rate.');
      return;
    }
    if (hourlyRateMode && cleanedWageRates.some((rate) => !rate.label || !Number.isFinite(rate.numericRate) || rate.numericRate < 0)) {
      setCreateEmployeeError('Each wage rate needs a label and a valid rate.');
      return;
    }
    if (!hourlyRateMode && (!Number.isFinite(payRate) || payRate < 0)) {
      setCreateEmployeeError('Enter a valid pay amount.');
      return;
    }
    if (!newEmployeeForm.hire_date) {
      setCreateEmployeeError('Hire date is required.');
      return;
    }

    const payload: EmployeeFormData & { company_id: number } = {
      company_id: importData.company_id,
      first_name: newEmployeeForm.first_name.trim(),
      last_name: newEmployeeForm.last_name.trim(),
      hire_date: newEmployeeForm.hire_date,
      employment_type: newEmployeeForm.employment_type,
      salary_type: newEmployeeForm.employment_type === 'salary' ? newEmployeeForm.salary_type : 'annual',
      contractor_type: newEmployeeForm.contractor_type,
      contractor_pay_type: newEmployeeForm.contractor_pay_type,
      pay_rate: Number.isFinite(payRate) ? payRate : 0,
      wage_rates: hourlyRateMode ? cleanedWageRates.map((rate) => ({
        label: rate.label,
        rate: rate.numericRate,
        is_primary: rate === primaryRate,
        active: true,
      })) : undefined,
      pay_frequency: newEmployeeForm.pay_frequency,
      payment_delivery_method: null,
      filing_status: 'single',
      allowances: 0,
      additional_withholding: 0,
      w4_dependent_credit: 0,
      w4_step2_multiple_jobs: false,
      w4_step4a_other_income: 0,
      w4_step4b_deductions: 0,
      w4_form_version: 2020,
      w4_effective_on: null,
      retirement_rate: 0,
      roth_retirement_rate: 0,
    };

    try {
      setCreatingEmployee(true);
      setCreateEmployeeError(null);
      const { data: employee } = await employeesApi.create(payload);
      setLocalEmployees((current) => [...current.filter((candidate) => candidate.id !== employee.id), employee]);
      onEmployeeCreated?.(employee);
      updateRow(createEmployeeRow.id, { employee_id: employee.id, disposition: 'included', include: true });
      setCreateEmployeeRow(null);
    } catch (err) {
      setCreateEmployeeError(err instanceof Error ? err.message : 'Failed to create employee');
    } finally {
      setCreatingEmployee(false);
    }
  };

  const showExtendedWorkbookColumns = sourceType === 'cornerstone_workbook'
    || rows.some((row) => toNumber(row.pto_hours) > 0 || toNumber(row.holiday_hours) > 0 || toNumber(row.bonus) > 0 || toNumber(row.loan_deduction) > 0 || (row.payroll_components || []).length > 0);

  const buildApplyRows = (): PayrollIntakeApplyRowPayload[] => rows.map((row) => ({
    id: row.id,
    include: row.disposition === 'included',
    disposition: row.disposition,
    disposition_reason: row.disposition_reason,
    target_pay_period_id: row.target_pay_period_id,
    employee_id: row.employee_id,
    week1_hours: toNumber(row.week1_hours),
    week2_hours: toNumber(row.week2_hours),
    regular_hours: toNumber(row.regular_hours),
    overtime_hours: toNumber(row.overtime_hours),
    ...(row.pto_hours !== undefined ? { pto_hours: toNumber(row.pto_hours) } : {}),
    ...(row.holiday_hours !== undefined ? { holiday_hours: toNumber(row.holiday_hours) } : {}),
    ...(row.bonus !== undefined && row.bonus !== null ? { bonus: toNumber(row.bonus) } : {}),
    week1_tips: toNumber(row.week1_tips),
    week2_tips: toNumber(row.week2_tips),
    reported_tips: Math.max(toNumber(row.reported_tips), toNumber(row.tips_paid_out)),
    tips_paid_out: toNumber(row.tips_paid_out),
    loan_deduction: toNumber(row.loan_deduction),
    acknowledge_warnings: acknowledgeWarnings,
  }));

  const handleApply = async (highHoursConfirmations?: Record<string, { regular: number; overtime: number; holiday?: number }>) => {
    if (!importData || !canApply) return;

    const applyRows = buildApplyRows();
    try {
      setStep('applying');
      setError(null);
      const response = await payrollIntakeImportsApi.apply(payPeriodId, importData.id, {
        rows: applyRows,
        acknowledge_warnings: acknowledgeWarnings,
        force_overwrite: forceOverwrite,
        ...(highHoursConfirmations ? { high_hours_confirmations: highHoursConfirmations } : {}),
      });
      setDoneSummary({
        applied: response.results.applied.length,
        skipped: response.results.skipped.length,
        skippedItems: response.results.skipped
          .filter((entry) => entry.code === 'employee_readiness_incomplete')
          .map((entry) => ({
            name:
              entry.name
              || entry.source_employee_name
              || (entry.row_id !== undefined ? `Row #${entry.row_id}` : entry.employee_id !== undefined ? `Employee #${entry.employee_id}` : 'Employee'),
            reason: entry.reason,
          })),
        errors: response.results.errors.map((entry) => entry.error),
      });
      setImportData(response.import);
      setStep('done');
      onImportComplete(response.pay_period);
    } catch (err) {
      // Only high hours typed over a row are left: ask about exactly those hours.
      const rowErrors = err instanceof ApiError ? (err.data as PayrollIntakeApplyResponse | undefined)?.results?.errors : undefined;
      const questions = rowErrors?.length && rowErrors.every(entry => entry.code === 'high_hours') ? rowErrors.flatMap(entry => {
        const row = applyRows.find(candidate => candidate.id === entry.row_id);
        const fileRow = rows.find(candidate => candidate.id === entry.row_id);
        // The hours that will be paid, to the hundredth: what was typed, with the file's holiday hours when none were sent.
        return row && entry.question ? [{ rowId: row.id, name: entry.name || entry.source_employee_name || 'This employee', question: entry.question,
          hours: { regular: roundHours(row.regular_hours), overtime: roundHours(row.overtime_hours),
            holiday: roundHours(toNumber(row.holiday_hours ?? fileRow?.source_payload?.holiday_hours)) } }] : [];
      }) : [];
      if (questions.length && questions.length === rowErrors?.length) setHighHoursQuestion(questions);
      else setError(err instanceof Error ? err.message : 'Failed to apply payroll intake');
      setStep('preview');
    }
  };

  const confirmHighHours = () => {
    const confirmed = Object.fromEntries((highHoursQuestion || []).map(row => [String(row.rowId), row.hours]));
    setHighHoursQuestion(null);
    void handleApply(confirmed);
  };

  return (
    <>
      <Dialog
        open={open}
        onOpenChange={(nextOpen): void => {
          if (nextOpen) {
            onOpenChange(true);
            return;
          }
          handleClose();
        }}
        dismissOnEscape={!loading && step !== 'applying' && !creatingEmployee}
      >
      <DialogContent className="dialog-top dialog-wide max-w-7xl max-h-[calc(100dvh-5rem)] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>{modalTitle}</DialogTitle>
          <DialogDescription>
            {modalDescription}
          </DialogDescription>
        </DialogHeader>

        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />
        )}

        {step === 'upload' && (
          <div className="space-y-5">
            {currentPackage && (
              <div className="rounded-3xl border border-warning-200 bg-warning-50 p-5 text-warning-950">
                <div className="flex items-start gap-3">
                  <RefreshCw className="mt-0.5 h-5 w-5 shrink-0" aria-hidden="true" />
                  <div className="flex-1">
                    <p className="font-semibold">Import version {currentPackage.package_revision} is the one in use now</p>
                    <p className="mt-1 text-sm leading-6 text-warning-800">
                      {['previewed', 'reviewed'].includes(currentPackage.status)
                        ? 'Continue the saved review, or upload a corrected source and document what changed.'
                        : 'This source was already applied. Upload again only when the client sent a correction.'}
                    </p>
                    {['previewed', 'reviewed'].includes(currentPackage.status) && (
                      <Button type="button" variant="outline" size="sm" className="mt-3 border-warning-300 bg-white" onClick={() => reviewPackage(currentPackage)}>
                        Continue import version {currentPackage.package_revision}
                      </Button>
                    )}
                    <label className="mt-3 flex items-start gap-2 text-sm font-medium">
                      <input type="checkbox" checked={replacementConfirmed} onChange={(event) => setReplacementConfirmed(event.target.checked)} className="mt-0.5 rounded border-warning-300" />
                      <span>This corrected file replaces import version {currentPackage.package_revision}.</span>
                    </label>
                    {replacementConfirmed && (
                      <Input
                        label="What changed?"
                        value={replacementReason}
                        onChange={(event) => setReplacementReason(event.target.value)}
                        placeholder="Example: Client corrected Riley’s Week 2 hours."
                        className="mt-3 bg-white"
                      />
                    )}
                  </div>
                </div>
              </div>
            )}
            <div className="grid gap-5 lg:grid-cols-[minmax(0,1.1fr)_360px]">
            <div className="space-y-4">
              {acceptsPastedText && (
                <div>
                  <label htmlFor="payroll-intake-source-text" className="mb-2 block text-sm font-semibold text-neutral-800">
                    Paste email body or copied table
                  </label>
                  <Textarea
                    id="payroll-intake-source-text"
                    value={pastedText}
                    onChange={(event) => setPastedText(event.target.value)}
                    onPaste={handlePaste}
                    placeholder="Paste the Spike email here. If you paste a screenshot from the clipboard, it will attach below."
                    className="min-h-[260px] rounded-2xl border-neutral-300 bg-white font-mono text-xs leading-6 shadow-sm"
                  />
                </div>
              )}

              {templateFormats.length > 0 && (
                <div className="rounded-3xl border border-primary-200 bg-primary-50/50 p-5">
                  <h3 className="text-sm font-semibold text-neutral-950">Download this period’s pre-filled template</h3>
                  <p className="mt-1 text-xs leading-5 text-neutral-600">
                    Pre-filled with every active employee’s Cornerstone Employee ID and name. Includes columns for hours, PTO, holiday, tips, bonuses, one-time items, and loans.
                  </p>
                  <div className="mt-3 flex flex-wrap gap-2">
                    {templateFormats.map((format) => (
                      <Button
                        key={format}
                        type="button"
                        variant="outline"
                        size="sm"
                        className="bg-white"
                        disabled={downloadingFormat !== null}
                        onClick={() => void handleDownloadTemplate(format)}
                      >
                        <Download className="mr-1.5 h-4 w-4" aria-hidden="true" />
                        {downloadingFormat === format
                          ? `Downloading ${format.toUpperCase()}…`
                          : format === 'xlsx'
                            ? 'Download Excel template (.xlsx)'
                            : 'Download CSV template (.csv)'}
                      </Button>
                    ))}
                  </div>
                </div>
              )}

              <div
                className="rounded-3xl border-2 border-dashed border-neutral-300 bg-neutral-50/70 p-6 text-center transition-colors hover:border-primary-300 hover:bg-primary-50/40"
                onDragOver={(event) => event.preventDefault()}
                onDrop={(event) => {
                  event.preventDefault();
                  addFiles(event.dataTransfer.files);
                }}
              >
                <UploadCloud className="mx-auto h-8 w-8 text-primary-700" aria-hidden="true" />
                <p className="mt-3 text-sm font-semibold text-neutral-900">
                  {primaryFileSlot ? `Upload ${primaryFileSlot.label}` : 'Drop screenshots or PDFs here'}
                </p>
                <p className="mt-1 text-xs text-neutral-500">
                  {primaryFileSlot?.hint || 'Images use the vision extractor only when pasted text is not enough.'}
                </p>
                <input
                  ref={fileInputRef}
                  type="file"
                  accept={fileAccept}
                  multiple={!primaryFileSlot || (primaryFileSlot.max ?? 1) > 1}
                  className="hidden"
                  onChange={(event) => {
                    if (!event.target.files) return;
                    addFiles(event.target.files);
                  }}
                />
                <Button variant="outline" className="mt-4" onClick={() => fileInputRef.current?.click()}>
                  {primaryFileSlot?.max === 1 ? 'Select Workbook File' : 'Select Files'}
                </Button>
              </div>
            </div>

            <div className="space-y-4">
              <Card className="rounded-3xl border border-neutral-200 bg-white p-5 shadow-sm">
                <div className="flex items-start gap-3">
                  <ClipboardList className="mt-0.5 h-5 w-5 text-primary-700" aria-hidden="true" />
                  <div>
                    <h3 className="font-semibold text-neutral-950">
                      {sourceType === 'spike_email' ? 'Spike tip policy' : `${descriptor?.label || 'Intake'} rules`}
                    </h3>
                    <p className="mt-2 text-sm leading-6 text-neutral-600">
                      {sourceType === 'spike_email'
                        ? 'Daily paid tips are imported as both reported taxable tips and tips paid out, so payroll taxes and W-2GU reporting stay correct without paying tips twice.'
                        : `${isEmployeeIdMatch ? 'Rows match strictly by Cornerstone Employee ID (never by name). ' : ''}Overtime: ${overtimeRuleLabel(descriptor?.overtime_mode)}. Default tips: ${descriptor?.tips_default === 'already_paid_out' ? 'already paid out' : 'paid in check'}.`}
                    </p>
                  </div>
                </div>
              </Card>

              <Card className="rounded-3xl border border-neutral-200 bg-white p-5 shadow-sm">
                <div className="mb-3 flex items-center gap-2">
                  <FileText className="h-5 w-5 text-neutral-700" aria-hidden="true" />
                  <h3 className="font-semibold text-neutral-950">Attached source files</h3>
                </div>
                {tooManyFiles && (
                  <p role="alert" className="mb-2 text-sm text-danger-700">Remove files until {MAX_INTAKE_FILES} or fewer are attached. You can preview the rest afterwards.</p>
                )}
                {files.length === 0 ? (
                  <p className="text-sm text-neutral-500">
                    {primaryFileSlot ? `No ${primaryFileSlot.label.toLowerCase()} selected.` : 'No screenshots or PDFs attached.'}
                  </p>
                ) : (
                  <ul className="space-y-2 text-sm text-neutral-700">
                    {files.map((file) => (
                      <li key={`${file.name}:${file.size}:${file.lastModified}`} className="flex items-center justify-between gap-3 rounded-2xl bg-neutral-50 px-3 py-2">
                        <span className="truncate">{file.name}</span>
                        <button type="button" className="text-xs font-semibold text-danger-600 hover:text-danger-700" onClick={() => setFiles((current) => current.filter((candidate) => candidate !== file))}>
                          Remove
                        </button>
                      </li>
                    ))}
                  </ul>
                )}
              </Card>
            </div>
          </div>
          </div>
        )}

        {step === 'preview' && importData && (
          <div className="space-y-5">
            <div className={`grid gap-3 sm:grid-cols-2 ${showExtendedWorkbookColumns ? 'xl:grid-cols-5' : 'xl:grid-cols-4'}`}>
              <SummaryCard label="Import version" value={String(importData.package_revision)} />
              <SummaryCard label="Included rows" value={String(includedRows.length)} />
              <SummaryCard label="Hours" value={`${totals.regular.toFixed(2)} regular / ${totals.overtime.toFixed(2)} OT`} />
              {showExtendedWorkbookColumns && (
                <SummaryCard label="Reported tips" value={formatCurrency(totals.reportedTips)} />
              )}
              <SummaryCard label="Paid-out tips" value={formatCurrency(totals.paidOutTips)} />
            </div>

            <div className="flex flex-wrap items-center gap-x-4 gap-y-2 rounded-2xl border border-success-200 bg-success-50 px-4 py-3 text-sm text-success-900">
              <span className="inline-flex items-center gap-2 font-semibold">
                <CheckCircle2 className="h-4 w-4" aria-hidden="true" />
                {importData.documents.filter((document) => document.verification_status === 'verified').length} file{importData.documents.length === 1 ? '' : 's'} saved and checked
              </span>
              <span className="text-xs text-success-800">Reference {importData.package_id.slice(0, 8)} · file format {importData.package_schema_version}</span>
            </div>

            {(importData.warnings || []).length > 0 && (
              <div className="rounded-2xl border border-warning-200 bg-warning-50 px-4 py-3 text-sm text-warning-800">
                <p className="font-semibold">Import-level warnings</p>
                <ul className="mt-2 list-disc space-y-1 pl-5">
                  {importData.warnings.map((warning, index) => <li key={`${warning.code}-${index}`}>{warning.message}</li>)}
                </ul>
              </div>
            )}

            <div className="space-y-3 sm:hidden" aria-label="Payroll intake source rows">
              {rows.map((row) => (
                <section key={row.id} className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4" aria-label={`Source row for ${row.source_employee_name}`}>
                  <div className="flex items-start justify-between gap-3"><div className="min-w-0"><p className="font-semibold text-neutral-950">{row.source_employee_name}</p>{row.match_confidence != null && <p className="mt-1 text-xs text-neutral-500">Match confidence {Math.round(row.match_confidence * 100)}%</p>}</div>{readinessBadge(row, Boolean(row.employee_id && duplicateEmployeeIds.has(row.employee_id)))}</div>
                  <label className="block text-sm font-medium text-neutral-700">Outcome
                    <Select className="mt-1 w-full" aria-label={`Outcome for ${row.source_employee_name}`} value={row.disposition} onChange={(event) => {
                      const disposition = event.target.value as EditableRow['disposition'];
                      updateRow(row.id, { disposition, include: disposition === 'included', disposition_reason: disposition === 'included' ? null : row.disposition_reason, target_pay_period_id: disposition === 'deferred' ? row.target_pay_period_id : null });
                    }}>
                      <option value="pending">Choose outcome</option><option value="included">Include in this payroll</option><option value="excluded">Exclude from payroll</option><option value="deferred">Move to a future payroll</option><option value="informational">Informational only</option>
                    </Select>
                  </label>
                  {row.disposition === 'included' && <div className="grid gap-2"><label className="block text-sm font-medium text-neutral-700">Matched employee
                    <Select className="mt-1 w-full" value={row.employee_id ? String(row.employee_id) : ''} onChange={(event) => updateRow(row.id, { employee_id: event.target.value ? Number(event.target.value) : null })}>
                      <option value="">Select employee</option>{employeeOptions.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
                    </Select>
                  </label><Button type="button" variant="outline" size="sm" onClick={() => openCreateEmployee(row)}><UserPlus className="mr-1.5 h-3.5 w-3.5" aria-hidden="true" />New employee</Button></div>}
                  {['excluded', 'deferred', 'informational'].includes(row.disposition) && <div className="space-y-2"><Input aria-label={`Reason for ${row.source_employee_name}`} value={row.disposition_reason || ''} onChange={(event) => updateRow(row.id, { disposition_reason: event.target.value })} placeholder="Required reason" />{row.disposition === 'deferred' && <Select className="w-full" aria-label={`Future payroll for ${row.source_employee_name}`} value={row.target_pay_period_id ? String(row.target_pay_period_id) : ''} onChange={(event) => updateRow(row.id, { target_pay_period_id: event.target.value ? Number(event.target.value) : null })}><option value="">Choose future payroll</option>{dispositionTargets.map((target) => <option key={target.id} value={target.id}>{target.label}</option>)}</Select>}</div>}
                  <div className="grid grid-cols-2 gap-3">
                    <label className="text-xs font-medium text-neutral-600">Week 1 hours<NumericInput className="mt-1 w-full" value={row.week1_hours} onValueChange={(value) => updateWeekHours(row.id, 'week1_hours', value ?? 0)} min={0} roundOnBlur={roundHours} /></label>
                    <label className="text-xs font-medium text-neutral-600">Week 2 hours<NumericInput className="mt-1 w-full" value={row.week2_hours} onValueChange={(value) => updateWeekHours(row.id, 'week2_hours', value ?? 0)} min={0} roundOnBlur={roundHours} /></label>
                    {sourceType === 'cornerstone_workbook' ? (
                      <>
                        <label className="text-xs font-medium text-neutral-600">Reported tips<NumericInput className="mt-1 w-full" value={row.reported_tips} onValueChange={(value) => updateReportedTips(row.id, value ?? 0)} onBlur={() => commitReportedTips(row.id)} min={0} fixedDecimalsOnBlur={2} /></label>
                        <label className="text-xs font-medium text-neutral-600">Paid-out tips<NumericInput className="mt-1 w-full" value={row.tips_paid_out} onValueChange={(value) => updatePaidOutTips(row.id, value ?? 0)} min={0} fixedDecimalsOnBlur={2} /></label>
                      </>
                    ) : (
                      <>
                        <label className="text-xs font-medium text-neutral-600">Week 1 tips<NumericInput className="mt-1 w-full" value={row.week1_tips} onValueChange={(value) => updateWeekTips(row.id, 'week1_tips', value ?? 0)} min={0} fixedDecimalsOnBlur={2} /></label>
                        <label className="text-xs font-medium text-neutral-600">Week 2 tips<NumericInput className="mt-1 w-full" value={row.week2_tips} onValueChange={(value) => updateWeekTips(row.id, 'week2_tips', value ?? 0)} min={0} fixedDecimalsOnBlur={2} /></label>
                        <label className="col-span-2 text-xs font-medium text-neutral-600">Paid-out tips<NumericInput className="mt-1 w-full" value={row.tips_paid_out} onValueChange={(value) => updatePaidOutTips(row.id, value ?? 0)} min={0} fixedDecimalsOnBlur={2} /></label>
                      </>
                    )}
                  </div>
                  <p className="text-xs text-neutral-500">{toNumber(row.regular_hours).toFixed(2)} regular · {toNumber(row.overtime_hours).toFixed(2)} OT</p>
                  {showExtendedWorkbookColumns && (
                    <dl className="grid grid-cols-2 gap-x-3 gap-y-1.5 rounded-xl bg-neutral-50 px-3 py-2 text-xs text-neutral-700">
                      <div><dt className="text-neutral-500">PTO</dt><dd className="font-mono font-medium">{toNumber(row.pto_hours).toFixed(2)} hrs</dd></div>
                      <div><dt className="text-neutral-500">Holiday</dt><dd className="font-mono font-medium">{toNumber(row.holiday_hours).toFixed(2)} hrs</dd></div>
                      <div><dt className="text-neutral-500">Bonus</dt><dd className="font-mono font-medium">{formatCurrency(toNumber(row.bonus))}</dd></div>
                      <div><dt className="text-neutral-500">Loan</dt><dd className="font-mono font-medium">{formatCurrency(toNumber(row.loan_deduction))}</dd></div>
                      <div className="col-span-2">
                        <dt className="text-neutral-500">One-Time</dt>
                        <dd className="font-mono font-medium">
                          {(row.payroll_components || []).length > 0
                            ? (row.payroll_components || []).map((item) => `${item.label}: ${formatCurrency(toNumber(item.amount))}`).join(', ')
                            : '—'}
                        </dd>
                      </div>
                    </dl>
                  )}
                  {[...(row.errors || []), ...(row.warnings || [])].map((warning, index) => <Badge key={`${warning.code}-${index}`} variant={severityVariant(warning.severity)} wrap className="mr-1 text-left">{warning.message}</Badge>)}
                </section>
              ))}
            </div>
            <div className="hidden overflow-x-auto rounded-3xl border border-neutral-200 bg-white shadow-sm sm:block">
              <Table className="min-w-[1380px]">
                <TableHeader>
                  <TableRow>
                    <TableHead className="min-w-[150px]">Outcome</TableHead>
                    <TableHead className="min-w-[220px]">Source / Employee</TableHead>
                    <TableHead className="min-w-[120px] text-right">Week 1</TableHead>
                    <TableHead className="min-w-[120px] text-right">Week 2</TableHead>
                    <TableHead className="min-w-[130px] text-right">Regular</TableHead>
                    <TableHead className="min-w-[120px] text-right">OT</TableHead>
                    {showExtendedWorkbookColumns && (
                      <>
                        <TableHead className="min-w-[100px] text-right">PTO</TableHead>
                        <TableHead className="min-w-[100px] text-right">Holiday</TableHead>
                      </>
                    )}
                    {sourceType === 'cornerstone_workbook' ? (
                      <>
                        <TableHead className="min-w-[140px] text-right">Reported Tips</TableHead>
                        <TableHead className="min-w-[140px] text-right">Paid-Out Tips</TableHead>
                      </>
                    ) : (
                      <>
                        <TableHead className="min-w-[130px] text-right">W1 Tips</TableHead>
                        <TableHead className="min-w-[130px] text-right">W2 Tips</TableHead>
                        <TableHead className="min-w-[150px] text-right">Paid-Out Tips</TableHead>
                      </>
                    )}
                    {showExtendedWorkbookColumns && (
                      <>
                        <TableHead className="min-w-[110px] text-right">Bonus</TableHead>
                        <TableHead className="min-w-[140px] text-right">One-Time</TableHead>
                        <TableHead className="min-w-[110px] text-right">Loan</TableHead>
                      </>
                    )}
                    <TableHead className="min-w-[100px]">Status</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {rows.map((row) => (
                    <TableRow key={row.id} className={row.disposition !== 'included' ? 'bg-neutral-50/70' : ''}>
                      <TableCell>
                        <Select
                          aria-label={`Outcome for ${row.source_employee_name}`}
                          value={row.disposition}
                          onChange={(event) => {
                            const disposition = event.target.value as EditableRow['disposition'];
                            updateRow(row.id, {
                              disposition,
                              include: disposition === 'included',
                              disposition_reason: disposition === 'included' ? null : row.disposition_reason,
                              target_pay_period_id: disposition === 'deferred' ? row.target_pay_period_id : null,
                            });
                          }}
                        >
                          <option value="pending">Choose outcome</option>
                          <option value="included">Include in this payroll</option>
                          <option value="excluded">Exclude from payroll</option>
                          <option value="deferred">Move to a future payroll</option>
                          <option value="informational">Informational only</option>
                        </Select>
                      </TableCell>
                      <TableCell>
                        <div className="space-y-2">
                          <div>
                            <p className="font-semibold text-neutral-950">{row.source_employee_name}</p>
                            {row.match_confidence != null && (
                              <p className="text-xs text-neutral-500">Match confidence {Math.round(row.match_confidence * 100)}%</p>
                            )}
                          </div>
                          {row.disposition === 'included' && (
                            <div className="flex min-w-[320px] items-center gap-2">
                              <Select
                                value={row.employee_id ? String(row.employee_id) : ''}
                                onChange={(event) => updateRow(row.id, { employee_id: event.target.value ? Number(event.target.value) : null })}
                                className="min-w-[230px] flex-1"
                              >
                                <option value="">Select employee</option>
                                {employeeOptions.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
                              </Select>
                              <Button type="button" variant="outline" size="sm" className="shrink-0" onClick={() => openCreateEmployee(row)}>
                                <UserPlus className="mr-1.5 h-3.5 w-3.5" aria-hidden="true" />
                                New
                              </Button>
                            </div>
                          )}
                          {['excluded', 'deferred', 'informational'].includes(row.disposition) && (
                            <div className="space-y-2">
                              <Input
                                aria-label={`Reason for ${row.source_employee_name}`}
                                value={row.disposition_reason || ''}
                                onChange={(event) => updateRow(row.id, { disposition_reason: event.target.value })}
                                placeholder="Required reason"
                              />
                              {row.disposition === 'deferred' && (
                                <Select
                                  aria-label={`Future payroll for ${row.source_employee_name}`}
                                  value={row.target_pay_period_id ? String(row.target_pay_period_id) : ''}
                                  onChange={(event) => updateRow(row.id, { target_pay_period_id: event.target.value ? Number(event.target.value) : null })}
                                >
                                  <option value="">Choose future payroll</option>
                                  {dispositionTargets.map((target) => <option key={target.id} value={target.id}>{target.label}</option>)}
                                </Select>
                              )}
                            </div>
                          )}
                          {[...(row.errors || []), ...(row.warnings || [])].map((warning, index) => (
                            <Badge key={`${warning.code}-${index}`} variant={severityVariant(warning.severity)} wrap className="mr-1 text-left">
                              {warning.message}
                            </Badge>
                          ))}
                        </div>
                      </TableCell>
                      <NumericCell value={row.week1_hours} onChange={(value) => updateWeekHours(row.id, 'week1_hours', value ?? 0)} hours />
                      <NumericCell value={row.week2_hours} onChange={(value) => updateWeekHours(row.id, 'week2_hours', value ?? 0)} hours />
                      <TableCell className="text-right font-mono">{toNumber(row.regular_hours).toFixed(2)}</TableCell>
                      <TableCell className="text-right font-mono">{toNumber(row.overtime_hours).toFixed(2)}</TableCell>
                      {showExtendedWorkbookColumns && (
                        <>
                          <TableCell className="text-right font-mono">{toNumber(row.pto_hours).toFixed(2)}</TableCell>
                          <TableCell className="text-right font-mono">{toNumber(row.holiday_hours).toFixed(2)}</TableCell>
                        </>
                      )}
                      {sourceType === 'cornerstone_workbook' ? (
                        <>
                          <NumericCell value={row.reported_tips} onChange={(value) => updateReportedTips(row.id, value ?? 0)} onBlur={() => commitReportedTips(row.id)} money />
                          <NumericCell value={row.tips_paid_out} onChange={(value) => updatePaidOutTips(row.id, value ?? 0)} money />
                        </>
                      ) : (
                        <>
                          <NumericCell value={row.week1_tips} onChange={(value) => updateWeekTips(row.id, 'week1_tips', value ?? 0)} money />
                          <NumericCell value={row.week2_tips} onChange={(value) => updateWeekTips(row.id, 'week2_tips', value ?? 0)} money />
                          <NumericCell value={row.tips_paid_out} onChange={(value) => updatePaidOutTips(row.id, value ?? 0)} money />
                        </>
                      )}
                      {showExtendedWorkbookColumns && (
                        <>
                          <TableCell className="text-right font-mono">{formatCurrency(toNumber(row.bonus))}</TableCell>
                          <TableCell className="text-right font-mono">
                            {(row.payroll_components || []).length > 0
                              ? (row.payroll_components || []).map((item) => `${item.label}: ${formatCurrency(toNumber(item.amount))}`).join(', ')
                              : '—'}
                          </TableCell>
                          <TableCell className="text-right font-mono">{formatCurrency(toNumber(row.loan_deduction))}</TableCell>
                        </>
                      )}
                      <TableCell>{readinessBadge(row, Boolean(row.employee_id && duplicateEmployeeIds.has(row.employee_id)))}</TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            </div>

            {hasWarnings && (
              <label className="flex items-start gap-3 rounded-2xl border border-warning-200 bg-warning-50 px-4 py-3 text-sm text-warning-900">
                <input
                  type="checkbox"
                  checked={acknowledgeWarnings}
                  onChange={(event) => setAcknowledgeWarnings(event.target.checked)}
                  className="mt-0.5 rounded border-warning-300"
                />
                <span>I reviewed the highlighted warnings and confirmed the rows are ready to apply.</span>
              </label>
            )}

            <label className="flex items-start gap-3 rounded-2xl border border-neutral-200 bg-neutral-50 px-4 py-3 text-sm text-neutral-700">
              <input
                type="checkbox"
                checked={forceOverwrite}
                onChange={(event) => setForceOverwrite(event.target.checked)}
                className="mt-0.5 rounded border-neutral-300"
              />
              <span>Allow overwrite of existing manual/non-Spike payroll items for included employees.</span>
            </label>
          </div>
        )}

        {step === 'applying' && (
          <div className="flex flex-col items-center justify-center py-14 text-center">
            <div className="h-10 w-10 animate-spin rounded-full border-4 border-primary-100 border-t-primary-700" />
            <p className="mt-4 font-semibold text-neutral-900">Applying reviewed payroll intake...</p>
            <p className="mt-1 text-sm text-neutral-500">Calculating wages, taxes, and paid-out tip offsets.</p>
          </div>
        )}

        {step === 'done' && doneSummary && (
          <div className="space-y-4 py-4">
            <div className="flex items-start gap-3 rounded-3xl border border-success-200 bg-success-50 p-5 text-success-800">
              <CheckCircle2 className="mt-0.5 h-5 w-5" aria-hidden="true" />
              <div>
                <p className="font-semibold">Payroll intake applied</p>
                <p className="mt-1 text-sm">Applied {doneSummary.applied} row{doneSummary.applied === 1 ? '' : 's'} and skipped {doneSummary.skipped}.</p>
              </div>
            </div>
            {doneSummary.skippedItems.length > 0 && (
              <div role="status" className="rounded-2xl border border-warning-200 bg-warning-50 p-4 text-sm text-warning-950">
                <p className="font-semibold">Skipped rows ({doneSummary.skippedItems.length})</p>
                <ul className="mt-2 list-disc space-y-1 pl-5">
                  {doneSummary.skippedItems.map((entry, idx) => (
                    <li key={idx}><span className="font-medium">{entry.name}:</span> {entry.reason}</li>
                  ))}
                </ul>
              </div>
            )}
            {doneSummary.errors.length > 0 && (
              <div className="rounded-2xl border border-danger-200 bg-danger-50 p-4 text-sm text-danger-700">
                {doneSummary.errors.join(', ')}
              </div>
            )}
          </div>
        )}

        <DialogFooter>
          {step === 'upload' && (
            <>
              <Button variant="outline" onClick={handleClose} disabled={loading}>Cancel</Button>
              <Button onClick={handlePreview} disabled={loading || !replacementReady || tooManyFiles || !hasIntakeInput}>
                {loading ? 'Extracting...' : 'Preview Intake'}
              </Button>
            </>
          )}
          {step === 'preview' && (
            <>
              <Button variant="outline" onClick={() => setStep('upload')}>Back</Button>
              {!canApply && (hasIncompleteDispositions || hasBlockingMissingMatches || hasDuplicateEmployeeMappings || hasBlockingRowErrors) && (
                <span className="mr-auto flex items-center gap-2 text-sm text-danger-600">
                  <AlertTriangle className="h-4 w-4" aria-hidden="true" />
                  {hasIncompleteDispositions
                    ? 'Choose and complete an outcome for every source row.'
                    : hasBlockingMissingMatches
                      ? 'Match all included rows.'
                    : hasDuplicateEmployeeMappings
                      ? 'Each included row must map to a different employee.'
                      : 'Resolve all blocked row errors before applying.'}
                </span>
              )}
              <Button onClick={() => void handleApply()} disabled={!canApply}>Apply Reviewed Rows</Button>
            </>
          )}
          {step === 'done' && <Button onClick={handleClose}>Close</Button>}
        </DialogFooter>
      </DialogContent>
      </Dialog>

      <Dialog open={open && Boolean(highHoursQuestion)} onOpenChange={(nextOpen) => { if (!nextOpen) setHighHoursQuestion(null); }}>
        <DialogContent className="sm:max-w-md">
          <DialogHeader>
            <DialogTitle>Check these hours</DialogTitle>
            <DialogDescription>These hours were typed over the file. They are possible but much higher than usual. Apply them only if they are right.</DialogDescription>
          </DialogHeader>
          <ul className="space-y-2 text-sm text-neutral-800">
            {highHoursQuestion?.map(row => <li key={row.rowId} className="rounded-lg border border-warning-200 bg-warning-50 p-3">
              <span className="font-semibold">{row.name}</span>
              <span className="mt-1 block text-warning-950">{row.question}</span>
            </li>)}
          </ul>
          <DialogFooter>
            <Button type="button" variant="outline" onClick={() => setHighHoursQuestion(null)}>Go back and fix</Button>
            <Button type="button" onClick={confirmHighHours}>These hours are right</Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog
        open={Boolean(createEmployeeRow)}
        onOpenChange={(nextOpen): void => {
          if (!nextOpen && !creatingEmployee) setCreateEmployeeRow(null);
        }}
        dismissOnEscape={!creatingEmployee}
      >
        <DialogContent className="max-w-2xl rounded-3xl">
          <DialogHeader>
            <DialogTitle>Create employee</DialogTitle>
            <DialogDescription>
              Add this Spike employee to Cornerstone, then the intake row will be mapped automatically.
            </DialogDescription>
          </DialogHeader>

          {createEmployeeError && (
            <ActionFeedback retryKey={createEmployeeErrorFeedbackAttempt} tone="error" message={createEmployeeError} />
          )}

          <div className="grid gap-4 sm:grid-cols-2">
            <Input
              label="First name"
              value={newEmployeeForm.first_name}
              onChange={(event) => setNewEmployeeForm((current) => ({ ...current, first_name: event.target.value }))}
            />
            <Input
              label="Last name"
              value={newEmployeeForm.last_name}
              onChange={(event) => setNewEmployeeForm((current) => ({ ...current, last_name: event.target.value }))}
            />
            <div className="space-y-1.5">
              <label className="block text-sm font-medium text-neutral-700">Worker type</label>
              <Select
                value={newEmployeeForm.employment_type}
                onChange={(event) => setNewEmployeeForm((current) => ({
                  ...current,
                  employment_type: event.target.value as EmploymentType,
                  wage_rates: event.target.value === 'salary' ? current.wage_rates : (current.wage_rates.length ? current.wage_rates : defaultWageRates()),
                }))}
              >
                <option value="hourly">W-2 hourly</option>
                <option value="salary">W-2 salary</option>
                <option value="contractor">Contractor</option>
              </Select>
            </div>
            <Input
              label="Hire date"
              type="date"
              value={newEmployeeForm.hire_date}
              onChange={(event) => setNewEmployeeForm((current) => ({ ...current, hire_date: event.target.value }))}
            />

            {newEmployeeForm.employment_type === 'salary' && (
              <>
                <div className="space-y-1.5">
                  <label className="block text-sm font-medium text-neutral-700">Salary type</label>
                  <Select
                    value={newEmployeeForm.salary_type}
                    onChange={(event) => setNewEmployeeForm((current) => ({ ...current, salary_type: event.target.value as NewEmployeeForm['salary_type'] }))}
                  >
                    <option value="annual">Annual salary</option>
                    <option value="per_period">Per-period salary</option>
                    <option value="variable">Variable each pay period</option>
                  </Select>
                </div>
                <Input
                  label={newEmployeeForm.salary_type === 'annual' ? 'Annual salary' : 'Period pay amount'}
                  type="number"
                  min="0"
                  step="0.01"
                  value={newEmployeeForm.pay_rate}
                  onChange={(event) => setNewEmployeeForm((current) => ({ ...current, pay_rate: event.target.value }))}
                />
              </>
            )}

            {newEmployeeForm.employment_type === 'contractor' && (
              <>
                <div className="space-y-1.5">
                  <label className="block text-sm font-medium text-neutral-700">Contractor type</label>
                  <Select
                    value={newEmployeeForm.contractor_type}
                    onChange={(event) => setNewEmployeeForm((current) => ({ ...current, contractor_type: event.target.value as ContractorType }))}
                  >
                    <option value="individual">Individual</option>
                    <option value="business">Business</option>
                  </Select>
                </div>
                <div className="space-y-1.5">
                  <label className="block text-sm font-medium text-neutral-700">Contractor pay type</label>
                  <Select
                    value={newEmployeeForm.contractor_pay_type}
                    onChange={(event) => setNewEmployeeForm((current) => ({ ...current, contractor_pay_type: event.target.value as ContractorPayType }))}
                  >
                    <option value="hourly">Hourly</option>
                    <option value="flat_fee">Flat fee</option>
                  </Select>
                </div>
              </>
            )}

            {newEmployeeForm.employment_type !== 'contractor' && (
              <div className="space-y-1.5">
                <label className="block text-sm font-medium text-neutral-700">Pay frequency</label>
                <Select
                  value={newEmployeeForm.pay_frequency}
                  onChange={(event) => setNewEmployeeForm((current) => ({ ...current, pay_frequency: event.target.value as PayFrequency }))}
                >
                  <option value="weekly">Weekly</option>
                  <option value="biweekly">Biweekly</option>
                  <option value="semimonthly">Semi-monthly</option>
                  <option value="monthly">Monthly</option>
                </Select>
              </div>
            )}

            {newEmployeeForm.employment_type === 'contractor' && newEmployeeForm.contractor_pay_type === 'flat_fee' && (
              <Input
                label="Default flat fee"
                type="number"
                min="0"
                step="0.01"
                value={newEmployeeForm.pay_rate}
                onChange={(event) => setNewEmployeeForm((current) => ({ ...current, pay_rate: event.target.value }))}
              />
            )}
          </div>

          {hourlyRateMode && (
            <div className="space-y-3 rounded-3xl border border-neutral-200 bg-neutral-50 p-4">
              <div className="flex items-center justify-between gap-3">
                <div>
                  <p className="text-sm font-semibold text-neutral-950">Wage rates</p>
                  <p className="text-xs text-neutral-500">The primary rate is used for this import unless you later split hours by rate.</p>
                </div>
                <Button type="button" variant="outline" size="sm" onClick={addWageRate}>Add rate</Button>
              </div>
              {newEmployeeForm.wage_rates.map((rate, index) => (
                <div key={index} className="grid gap-2 sm:grid-cols-[minmax(0,1fr)_130px_80px_72px] sm:items-end">
                  <Input
                    label={index === 0 ? 'Label' : undefined}
                    value={rate.label}
                    onChange={(event) => updateWageRate(index, { label: event.target.value })}
                  />
                  <Input
                    label={index === 0 ? 'Rate' : undefined}
                    type="number"
                    min="0"
                    step="0.01"
                    value={rate.rate}
                    onChange={(event) => updateWageRate(index, { rate: event.target.value })}
                  />
                  <label className="flex items-center gap-2 rounded-xl border border-neutral-200 bg-white px-3 py-2.5 text-sm text-neutral-700">
                    <input
                      type="radio"
                      checked={rate.is_primary}
                      onChange={() => updateWageRate(index, { is_primary: true })}
                    />
                    Primary
                  </label>
                  <Button type="button" variant="ghost" size="sm" onClick={() => removeWageRate(index)} disabled={newEmployeeForm.wage_rates.length === 1}>
                    Remove
                  </Button>
                </div>
              ))}
            </div>
          )}

          <div className="rounded-2xl border border-warning-200 bg-warning-50 px-4 py-3 text-sm leading-6 text-warning-900">
            New records are created with single/0 withholding defaults and no address. Finish the full employee profile later before final payroll approval.
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" onClick={() => setCreateEmployeeRow(null)} disabled={creatingEmployee}>Cancel</Button>
            <Button type="button" onClick={handleCreateEmployee} disabled={creatingEmployee}>
              {creatingEmployee ? 'Creating...' : 'Create and map employee'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}

function SummaryCard({ label, value }: { label: string; value: string }) {
  return (
    <Card className="rounded-3xl border border-neutral-200 bg-white p-4 shadow-sm">
      <p className="text-xs font-semibold uppercase tracking-[0.18em] text-neutral-500">{label}</p>
      <p className="mt-2 text-lg font-semibold text-neutral-950">{value}</p>
    </Card>
  );
}

// hours: rounded to the hundredth when you leave the box, as the server pays them.
function NumericCell({ value, onChange, onBlur, money = false, hours = false }: { value: number; onChange: (value: number | null) => void; onBlur?: () => void; money?: boolean; hours?: boolean }) {
  return (
    <TableCell className="min-w-[124px] text-right">
      <NumericInput
        value={value}
        onValueChange={onChange}
        onBlur={onBlur}
        min={0}
        roundOnBlur={hours ? roundHours : undefined}
        fixedDecimalsOnBlur={money ? 2 : 2}
        className="h-11 min-h-0 rounded-2xl px-3 py-2 text-right text-sm tabular-nums"
      />
    </TableCell>
  );
}
