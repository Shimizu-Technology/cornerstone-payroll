import { useEffect, useState, type Dispatch, type ReactElement, type SetStateAction } from 'react';
import { CalendarDays, FileCheck2, Info, RefreshCw } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { formatDate } from '@/lib/display-date';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { formatCurrency } from '@/lib/utils';
import { formatW4FilingStatus, formatW4RunSummary, isLegacyW4Form } from '@/lib/w4-display';
import { w4FieldHelp } from '@/lib/w4-field-help';
import {
  DEFAULT_W4_EDITIONS,
  defaultW4EditionYear,
  w4PaperEntryApi,
  type StaffPaperW4Value,
  type W4EditionOption,
  type W4OriginalHolder,
  type W4TimingResponse,
  type W4TimingTarget,
} from '@/services/w4-paper-entry';
import type { EmployeeW4Election, FilingStatus } from '@/types';

const CORRECTABLE_SOURCES = new Set([
  'paper',
  'staff',
  'client_direct',
  'client_approved',
  'employee_creation',
]);

const DEFAULT_EDITIONS = DEFAULT_W4_EDITIONS;

function parseSourceReference(reference?: string | null): { holder: W4OriginalHolder | ''; location: string } {
  const raw = (reference || '').trim();
  if (!raw) return { holder: '', location: '' };
  if (raw === 'Client office') return { holder: 'client_office', location: '' };
  if (raw === 'Cornerstone file') return { holder: 'cornerstone_file', location: '' };
  if (raw.startsWith('Client office:')) {
    return { holder: 'client_office', location: raw.slice('Client office:'.length).trim() };
  }
  if (raw.startsWith('Cornerstone file:')) {
    return { holder: 'cornerstone_file', location: raw.slice('Cornerstone file:'.length).trim() };
  }
  return { holder: '', location: raw };
}

function targetHeadline(target: W4TimingTarget): string {
  if (!target.pay_date) {
    return `Next payroll you create (effective ${formatDate(target.effective_on)})`;
  }
  return `Pay date ${formatDate(target.pay_date)}`;
}

interface StaffPaperW4SectionProps {
  companyId: number;
  employeeId?: number;
  entryMode?: 'staff' | 'client-review' | 'client-direct';
  isEditing: boolean;
  hireDate?: string;
  currentW4?: EmployeeW4Election | null;
  elections?: EmployeeW4Election[];
  editions?: W4EditionOption[];
  value: StaffPaperW4Value;
  onChange: Dispatch<SetStateAction<StaffPaperW4Value>>;
  onTimingChange?: (timing: W4TimingResponse | null) => void;
  errors: Record<string, string[]>;
}

export function StaffPaperW4Section({
  companyId,
  employeeId,
  entryMode = 'staff',
  isEditing,
  hireDate,
  currentW4,
  elections = [],
  editions: propEditions,
  value,
  onChange,
  onTimingChange,
  errors,
}: StaffPaperW4SectionProps): ReactElement {
  const awaitingReview = entryMode === 'client-review';
  const staffEntry = entryMode === 'staff';
  const firm = useFirmName();
  const legacyCurrent = isLegacyW4Form(currentW4?.w4_form_version);
  const guamToday = guamBusinessDate();
  const [timing, setTiming] = useState<W4TimingResponse | null>(null);
  const [timingLoading, setTimingLoading] = useState(false);
  const [timingError, setTimingError] = useState<string | null>(null);
  const [timingAttempt, setTimingAttempt] = useState(0);

  const availableEditions = timing?.editions?.length
    ? timing.editions
    : propEditions?.length
      ? propEditions
      : DEFAULT_EDITIONS;
  const selectedEdition = availableEditions.find((edition) => edition.year === value.w4_form_version)
    ?? availableEditions[availableEditions.length - 1];
  const availableEditionYears = availableEditions.map((edition) => edition.year).join(',');
  // Until someone picks an edition, keep the current Guam year's edition, including after the
  // edition list arrives or the parent form resets its draft. The choice lives in the draft, so
  // it survives this section remounting (for example after switching employment type and back).
  const editionChosen = value.w4_edition_chosen;

  useEffect(() => {
    if (editionChosen) return;
    const defaultYear = defaultW4EditionYear(availableEditions, guamToday);
    onChange((current) => {
      if (current.w4_edition_chosen || current.w4_corrects_election_id || current.w4_form_version === defaultYear) {
        return current;
      }
      const followsEdition = current.withholding_exempt && current.exempt_tax_year === current.w4_form_version;
      return {
        ...current,
        w4_form_version: defaultYear,
        exempt_tax_year: followsEdition ? defaultYear : current.exempt_tax_year,
      };
    });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [availableEditionYears, editionChosen, guamToday, value.w4_form_version]);

  const getFieldError = (field: string): string | undefined => errors[field]?.[0];

  const update = (patch: Partial<StaffPaperW4Value>) => {
    onChange((current) => ({ ...current, ...patch }));
  };

  useEffect(() => {
    if (!value.active || awaitingReview) {
      setTiming(null);
      setTimingLoading(false);
      setTimingError(null);
      onTimingChange?.(null);
      return;
    }
    if (!value.received_on) {
      setTiming(null);
      setTimingLoading(false);
      setTimingError(null);
      onTimingChange?.(null);
      onChange((current) => (current.w4_effective_on ? { ...current, w4_effective_on: '' } : current));
      return;
    }
    if (value.w4_signed_on && value.received_on < value.w4_signed_on) {
      setTiming(null);
      setTimingLoading(false);
      setTimingError("Date received can't be before the date the W-4 was signed.");
      onTimingChange?.(null);
      onChange((current) => (current.w4_effective_on ? { ...current, w4_effective_on: '' } : current));
      return;
    }

    const controller = new AbortController();
    setTimingLoading(true);
    setTimingError(null);

    void w4PaperEntryApi
      .timing({
        companyId,
        audience: staffEntry ? 'admin' : 'client',
        employeeId,
        receivedOn: value.received_on,
        signedOn: value.w4_signed_on || undefined,
        formYear: value.w4_form_version,
        hireDate: !isEditing ? hireDate || undefined : undefined,
        withholdingExempt: value.withholding_exempt,
        exemptTaxYear: value.withholding_exempt ? (value.exempt_tax_year ?? value.w4_form_version) : undefined,
        correctsElectionId: value.w4_corrects_election_id,
        signal: controller.signal,
      })
      .then(({ data }) => {
        if (controller.signal.aborted) return;
        setTiming(data);
        setTimingLoading(false);
        onTimingChange?.(data);

        const validDates = data.targets.map((target) => target.effective_on);
        onChange((current) => {
          if (data.conflict || validDates.length === 0) {
            return current.w4_effective_on ? { ...current, w4_effective_on: '' } : current;
          }
          if (validDates.includes(current.w4_effective_on)) {
            return current;
          }
          const nextEffective = data.default_effective_on && validDates.includes(data.default_effective_on)
            ? data.default_effective_on
            : validDates[0];
          return { ...current, w4_effective_on: nextEffective };
        });
      })
      .catch((caught: unknown) => {
        if (controller.signal.aborted) return;
        setTiming(null);
        setTimingLoading(false);
        setTimingError(caught instanceof Error ? caught.message : 'Could not load eligible pay dates.');
        onTimingChange?.(null);
        onChange((current) => (current.w4_effective_on ? { ...current, w4_effective_on: '' } : current));
      });

    return () => controller.abort();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [
    companyId,
    employeeId,
    awaitingReview,
    staffEntry,
    isEditing,
    hireDate,
    value.active,
    value.received_on,
    value.w4_signed_on,
    value.w4_form_version,
    value.withholding_exempt,
    value.exempt_tax_year,
    value.w4_corrects_election_id,
    timingAttempt,
  ]);

  const handleToggleExempt = (checked: boolean) => {
    if (checked) {
      update({
        withholding_exempt: true,
        exempt_tax_year: value.w4_form_version,
        nonresident_alien: false,
        filing_status: 'single',
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: '0',
        w4_step4a_other_income: '0',
        w4_step4b_deductions: '0',
        additional_withholding: '0',
      });
    } else {
      update({
        withholding_exempt: false,
        exempt_tax_year: null,
      });
    }
  };

  const handleToggleNra = (checked: boolean) => {
    if (checked) {
      const nextStatus: FilingStatus =
        value.filing_status === 'single' || value.filing_status === 'married_separate'
          ? value.filing_status
          : 'single';
      update({
        nonresident_alien: true,
        withholding_exempt: false,
        exempt_tax_year: null,
        filing_status: nextStatus,
      });
    } else {
      update({ nonresident_alien: false });
    }
  };

  const handleEditionChange = (nextYear: number) => {
    update({
      w4_edition_chosen: true,
      w4_form_version: nextYear,
      exempt_tax_year: value.withholding_exempt ? nextYear : null,
    });
  };

  const startCorrection = (election: EmployeeW4Election) => {
    const parsedRef = parseSourceReference(election.w4_source_reference);
    const editionYear = availableEditions.some((item) => item.year === election.w4_form_version)
      ? election.w4_form_version
      : availableEditions[availableEditions.length - 1].year;
    onChange({
      active: true,
      received_on: election.received_on || guamToday,
      w4_signed_on: election.w4_signed_on || '',
      w4_form_version: editionYear,
      w4_edition_chosen: true,
      withholding_exempt: Boolean(election.withholding_exempt),
      exempt_tax_year: election.withholding_exempt ? (election.exempt_tax_year ?? editionYear) : null,
      nonresident_alien: Boolean(election.nonresident_alien),
      filing_status: election.withholding_exempt ? 'single' : election.filing_status,
      w4_step2_multiple_jobs: Boolean(election.w4_step2_multiple_jobs),
      w4_dependent_credit: String(Number(election.w4_dependent_credit) || 0),
      w4_step4a_other_income: String(Number(election.w4_step4a_other_income) || 0),
      w4_step4b_deductions: String(Number(election.w4_step4b_deductions) || 0),
      additional_withholding: String(Number(election.additional_withholding) || 0),
      w4_original_holder: parsedRef.holder,
      w4_original_location: parsedRef.location,
      w4_effective_on: '',
      w4_change_reason: '',
      w4_corrects_election_id: election.id,
    });
  };

  return (
    <div className="space-y-5" data-testid="staff-paper-w4-section">
      {isEditing && currentW4 && (
        <div className="rounded-2xl border border-primary-100 bg-primary-50/60 p-4">
          <div className="flex flex-wrap items-start justify-between gap-2">
            <div className="min-w-0">
              <p className="text-sm font-semibold text-primary-950">
                {currentW4.source === 'default_withholding'
                  ? 'Approved default withholding'
                  : currentW4.source === 'system_exempt_lapse'
                    ? 'Lapsed exempt withholding (Single)'
                    : 'Current employee election'}
              </p>
              <p className="mt-1 text-sm text-primary-800 [overflow-wrap:anywhere]">
                Effective {formatDate(currentW4.effective_on)} · Form {currentW4.w4_form_version}
                {currentW4.received_on ? ` · Received ${formatDate(currentW4.received_on)}` : ''}
              </p>
            </div>
            <div className="flex flex-wrap gap-1.5">
              {currentW4.withholding_exempt && (
                <Badge variant="warning">Exempt ({currentW4.exempt_tax_year ?? currentW4.w4_form_version})</Badge>
              )}
              {currentW4.nonresident_alien && <Badge variant="warning">Nonresident alien</Badge>}
              <Badge variant="default">{elections.length || 1} recorded</Badge>
            </div>
          </div>
          <dl className="mt-3 grid grid-cols-1 gap-x-4 gap-y-2 text-sm text-primary-950 sm:grid-cols-2 lg:grid-cols-3">
            <div>
              <dt className="text-xs text-primary-700">Filing status</dt>
              <dd className="font-medium">
                {formatW4FilingStatus(currentW4.filing_status, currentW4.withholding_exempt, currentW4.w4_form_version)}
              </dd>
            </div>
            {/* A 2019 or older W-4 has numbered lines: allowances on line 5 and the extra amount on line 6, no Step 3. */}
            {legacyCurrent ? (
              <div>
                <dt className="text-xs text-primary-700">Line 5 allowances</dt>
                <dd className="font-medium tabular-nums">{currentW4.allowances ?? 0}</dd>
              </div>
            ) : (
              <div>
                <dt className="text-xs text-primary-700">Step 3 credit</dt>
                <dd className="font-medium tabular-nums">{formatCurrency(Number(currentW4.w4_dependent_credit) || 0)}</dd>
              </div>
            )}
            <div>
              <dt className="text-xs text-primary-700">{legacyCurrent ? 'Line 6 extra' : 'Step 4(c) extra'}</dt>
              <dd className="font-medium tabular-nums">{formatCurrency(Number(currentW4.additional_withholding) || 0)}</dd>
            </div>
          </dl>
          {currentW4.w4_source_reference && (
            <p className="mt-2 text-xs text-primary-800 [overflow-wrap:anywhere]">
              Original stored: {currentW4.w4_source_reference}
            </p>
          )}
        </div>
      )}

      <div className="rounded-2xl border border-neutral-200 bg-neutral-50/70 p-4">
        <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <label className="flex min-h-11 cursor-pointer items-center gap-3 text-sm font-semibold text-neutral-950">
            <input
              type="checkbox"
              name="w4_paper_entry"
              aria-invalid={!value.active && Boolean(getFieldError('w4_effective_on'))}
              aria-describedby={!value.active && getFieldError('w4_effective_on') ? 'w4-paper-entry-error' : undefined}
              checked={value.active}
              onChange={(event) =>
                update({
                  active: event.target.checked,
                  w4_corrects_election_id: event.target.checked ? value.w4_corrects_election_id : null,
                })
              }
              className="h-5 w-5 shrink-0 rounded border-neutral-300 text-primary-600 focus:ring-primary-500"
            />
            <span>
              {value.w4_corrects_election_id
                ? `Correct paper W-4 election #${value.w4_corrects_election_id}`
                : isEditing
                  ? 'Record a new paper Form W-4'
                  : 'Record a paper Form W-4 with this hire'}
            </span>
          </label>
          {value.w4_corrects_election_id && (
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="min-h-10"
              onClick={() => update({ w4_corrects_election_id: null })}
            >
              Switch to new paper W-4
            </Button>
          )}
        </div>
        {!value.active && (
          <p className="mt-1 text-xs leading-5 text-neutral-600">
            Leave unchecked when editing other employee details. {awaitingReview ? 'Check this box to submit a signed paper Form W-4 for review.' : 'Check this box to enter a signed paper Form W-4 with its receipt date and payroll timing.'}
          </p>
        )}
        {!value.active && getFieldError('w4_effective_on') && (
          <p id="w4-paper-entry-error" className="mt-1 text-sm text-danger-600">{getFieldError('w4_effective_on')}</p>
        )}
      </div>

      {value.active && (
        <div className="space-y-5 rounded-2xl border border-primary-200 bg-white p-4 sm:p-5">
          {value.w4_corrects_election_id && (
            <Alert tone="info" role="status">
              Recording a correction row referencing paper W-4 election #{value.w4_corrects_election_id}. The prior row remains in append-only history.
            </Alert>
          )}

          {/* Receipt & Form Edition */}
          <div>
            <h4 className="mb-2 text-sm font-semibold text-neutral-900">Paper W-4 receipt and form edition</h4>
            <div className="grid grid-cols-1 gap-4 md:grid-cols-3">
              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w4-paper-signed-on">
                  Date signed <span className="text-danger-600">*</span>
                </label>
                <Input
                  id="w4-paper-signed-on"
                  name="w4_signed_on"
                  type="date"
                  max={guamToday}
                  value={value.w4_signed_on}
                  onChange={(event) => update({ w4_signed_on: event.target.value })}
                  error={getFieldError('w4_signed_on')}
                  helperText={staffEntry ? undefined : w4FieldHelp.signed_on}
                  required
                />
              </div>

              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w4-paper-received-on">
                  Date received <span className="text-danger-600">*</span>
                </label>
                <Input
                  id="w4-paper-received-on"
                  name="received_on"
                  type="date"
                  min={value.w4_signed_on || undefined}
                  max={guamToday}
                  value={value.received_on}
                  onChange={(event) => update({ received_on: event.target.value })}
                  error={getFieldError('received_on')}
                  helperText={staffEntry ? 'Guam date the employer received the paper form.' : w4FieldHelp.received_on}
                  required
                />
              </div>

              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w4-paper-form-year">
                  Form edition year <span className="text-danger-600">*</span>
                </label>
                <Select
                  id="w4-paper-form-year"
                  name="w4_form_version"
                  value={String(value.w4_form_version)}
                  onChange={(event) => handleEditionChange(Number(event.target.value))}
                  aria-invalid={Boolean(getFieldError('w4_form_version'))}
                >
                  {availableEditions.map((edition) => (
                    <option key={edition.year} value={edition.year}>
                      Form W-4 ({edition.year})
                    </option>
                  ))}
                </Select>
                {!staffEntry && <p className="mt-1 text-xs text-neutral-500">{w4FieldHelp.form_year}</p>}
                {getFieldError('w4_form_version') && (
                  <p className="mt-1 text-sm text-danger-600">{getFieldError('w4_form_version')}</p>
                )}
              </div>
            </div>
          </div>

          {/* Exempt & Nonresident Alien */}
          <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
            <div className="rounded-xl border border-neutral-200 bg-neutral-50/70 p-3.5">
              <label className="flex min-h-10 cursor-pointer items-start gap-3">
                <input
                  type="checkbox"
                  name="withholding_exempt"
                  checked={value.withholding_exempt}
                  disabled={value.nonresident_alien}
                  onChange={(event) => handleToggleExempt(event.target.checked)}
                  className="mt-1 h-4 w-4 shrink-0 rounded border-neutral-300 text-primary-600 focus:ring-primary-500 disabled:opacity-50"
                />
                <span className="min-w-0 text-sm">
                  <span className="block font-semibold text-neutral-900">Exempt from income tax withholding</span>
                  <span className="mt-0.5 block text-xs leading-5 text-neutral-600">
                    Zero Guam income tax withheld; Social Security and Medicare continue. Clears and locks Steps 1(c)–4.
                  </span>
                </span>
              </label>
              {value.withholding_exempt && (
                <div className="mt-3 border-t border-neutral-200 pt-3">
                  <label className="mb-1 block text-xs font-semibold text-neutral-700" htmlFor="w4-paper-exempt-year">
                    Exempt tax year
                  </label>
                  <Input
                    id="w4-paper-exempt-year"
                    name="exempt_tax_year"
                    type="number"
                    readOnly
                    value={String(value.exempt_tax_year ?? value.w4_form_version)}
                    error={getFieldError('exempt_tax_year')}
                    helperText={
                      selectedEdition
                        ? `Expires ${formatDate(selectedEdition.exempt_renewal_deadline)}. Auto-lapses the day after if not renewed.`
                        : undefined
                    }
                  />
                </div>
              )}
              {getFieldError('withholding_exempt') && (
                <p className="mt-2 text-sm text-danger-600">{getFieldError('withholding_exempt')}</p>
              )}
            </div>

            <div className="rounded-xl border border-neutral-200 bg-neutral-50/70 p-3.5">
              <label className="flex min-h-10 cursor-pointer items-start gap-3">
                <input
                  type="checkbox"
                  name="nonresident_alien"
                  checked={value.nonresident_alien}
                  disabled={value.withholding_exempt}
                  onChange={(event) => handleToggleNra(event.target.checked)}
                  className="mt-1 h-4 w-4 shrink-0 rounded border-neutral-300 text-primary-600 focus:ring-primary-500 disabled:opacity-50"
                />
                <span className="min-w-0 text-sm">
                  <span className="block font-semibold text-neutral-900">Nonresident alien (Notice 1392)</span>
                  <span className="mt-0.5 block text-xs leading-5 text-neutral-600">
                    Cannot claim exempt. Filing status must be Single or Married filing separately.
                  </span>
                </span>
              </label>
              {value.nonresident_alien && (
                <p className="mt-3 flex items-start gap-2 rounded-lg border border-amber-200 bg-amber-50 px-3 py-2 text-xs leading-5 text-amber-950">
                  <Info className="mt-0.5 h-4 w-4 shrink-0 text-amber-700" aria-hidden="true" />
                  <span>{sentenceStart(firm)} figures withholding by hand (Pub 15-T) and enters the item override before payroll approval.</span>
                </p>
              )}
              {getFieldError('nonresident_alien') && (
                <p className="mt-2 text-sm text-danger-600">{getFieldError('nonresident_alien')}</p>
              )}
            </div>
          </div>

          {/* Steps 1(c) - 4 */}
          <div className={value.withholding_exempt ? 'opacity-60' : undefined}>
            <h4 className="mb-2 text-sm font-semibold text-neutral-900">
              Steps 1(c)–4 withholding selections
              {value.withholding_exempt && (
                <span className="ml-2 text-xs font-normal text-neutral-600">(cleared and locked while Exempt is checked)</span>
              )}
            </h4>
            <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w4-paper-filing-status">
                  Step 1(c) Filing status <span className="text-danger-600">*</span>
                </label>
                <Select
                  id="w4-paper-filing-status"
                  name="filing_status"
                  disabled={value.withholding_exempt}
                  value={value.withholding_exempt ? 'single' : value.filing_status}
                  onChange={(event) => update({ filing_status: event.target.value as FilingStatus })}
                  aria-invalid={Boolean(getFieldError('filing_status'))}
                >
                  <option value="single">Single</option>
                  <option value="married_separate">Married filing separately</option>
                  {!value.nonresident_alien && <option value="married">Married filing jointly</option>}
                  {!value.nonresident_alien && <option value="head_of_household">Head of household</option>}
                </Select>
                {value.withholding_exempt ? (
                  <p className="mt-1 text-xs text-neutral-500">Stored as Single placeholder per IRS Form W-4 instructions.</p>
                ) : !staffEntry && <p className="mt-1 text-xs text-neutral-500">{w4FieldHelp.filing_status}</p>}
                {getFieldError('filing_status') && (
                  <p className="mt-1 text-sm text-danger-600">{getFieldError('filing_status')}</p>
                )}
              </div>

              <div className="flex items-center rounded-xl border border-neutral-200 bg-neutral-50 px-3.5 py-2.5">
                <label className="flex min-h-10 cursor-pointer items-center gap-3 text-sm text-neutral-800">
                  <input
                    type="checkbox"
                    name="w4_step2_multiple_jobs"
                    disabled={value.withholding_exempt}
                    checked={!value.withholding_exempt && value.w4_step2_multiple_jobs}
                    onChange={(event) => update({ w4_step2_multiple_jobs: event.target.checked })}
                    className="h-4 w-4 shrink-0 rounded border-neutral-300 text-primary-600 focus:ring-primary-500 disabled:opacity-50"
                  />
                  <span>Step 2(c) Multiple jobs or spouse works
                    {!staffEntry && <span className="mt-0.5 block text-xs text-neutral-500">{w4FieldHelp.multiple_jobs}</span>}
                  </span>
                </label>
              </div>
            </div>

            <div className="mt-4 grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-4">
              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w4-paper-step3">
                  Step 3 Credits ($)
                </label>
                <Input
                  id="w4-paper-step3"
                  name="w4_dependent_credit"
                  type="text"
                  inputMode="decimal"
                  disabled={value.withholding_exempt}
                  value={value.withholding_exempt ? '0' : value.w4_dependent_credit}
                  onChange={(event) => update({ w4_dependent_credit: event.target.value })}
                  error={getFieldError('w4_dependent_credit')}
                  helperText={staffEntry ? undefined : w4FieldHelp.dependent_credit}
                />
              </div>
              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w4-paper-step4a">
                  Step 4(a) Other income ($)
                </label>
                <Input
                  id="w4-paper-step4a"
                  name="w4_step4a_other_income"
                  type="text"
                  inputMode="decimal"
                  disabled={value.withholding_exempt}
                  value={value.withholding_exempt ? '0' : value.w4_step4a_other_income}
                  onChange={(event) => update({ w4_step4a_other_income: event.target.value })}
                  error={getFieldError('w4_step4a_other_income')}
                  helperText={staffEntry ? undefined : w4FieldHelp.other_income}
                />
              </div>
              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w4-paper-step4b">
                  Step 4(b) Deductions ($)
                </label>
                <Input
                  id="w4-paper-step4b"
                  name="w4_step4b_deductions"
                  type="text"
                  inputMode="decimal"
                  disabled={value.withholding_exempt}
                  value={value.withholding_exempt ? '0' : value.w4_step4b_deductions}
                  onChange={(event) => update({ w4_step4b_deductions: event.target.value })}
                  error={getFieldError('w4_step4b_deductions')}
                  helperText={staffEntry ? undefined : w4FieldHelp.deductions}
                />
              </div>
              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w4-paper-step4c">
                  Step 4(c) Extra withholding ($)
                </label>
                <Input
                  id="w4-paper-step4c"
                  name="additional_withholding"
                  type="text"
                  inputMode="decimal"
                  disabled={value.withholding_exempt}
                  value={value.withholding_exempt ? '0' : value.additional_withholding}
                  onChange={(event) => update({ additional_withholding: event.target.value })}
                  error={getFieldError('additional_withholding')}
                  helperText={staffEntry ? undefined : w4FieldHelp.extra_withholding}
                />
              </div>
            </div>
          </div>

          {/* Original storage location */}
          <div>
            <h4 className="mb-2 text-sm font-semibold text-neutral-900">Where the signed paper is kept</h4>
            <p className="mb-3 text-xs leading-5 text-neutral-600">
              The employer keeps the signed paper W-4 in case the IRS asks for it. Say who has it and where.
            </p>
            <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w4-paper-original-holder">
                  Who keeps the signed paper <span className="text-danger-600">*</span>
                </label>
                <Select
                  id="w4-paper-original-holder"
                  name="w4_original_holder"
                  value={value.w4_original_holder}
                  onChange={(event) => update({ w4_original_holder: event.target.value as W4OriginalHolder | '' })}
                  aria-invalid={Boolean(getFieldError('w4_original_holder'))}
                  required
                >
                  <option value="">Choose who keeps it…</option>
                  {/* The stored values stay client_office and cornerstone_file; only the words changed. */}
                  <option value="client_office">{staffEntry ? 'The business, at its office' : 'We do, at our office'}</option>
                  <option value="cornerstone_file">{staffEntry ? 'We do, in our files' : `${sentenceStart(firm)}, in their files`}</option>
                </Select>
                {getFieldError('w4_original_holder') && (
                  <p className="mt-1 text-sm text-danger-600">{getFieldError('w4_original_holder')}</p>
                )}
              </div>

              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-700" htmlFor="w4-paper-original-location">
                  Where it’s kept {staffEntry ? <span className="text-danger-600">*</span> : '(optional)'}
                </label>
                <Input
                  id="w4-paper-original-location"
                  name="w4_original_location"
                  maxLength={180}
                  value={value.w4_original_location}
                  onChange={(event) => update({ w4_original_location: event.target.value })}
                  placeholder="Example: HR binder, drawer 2 (no SSNs or ID numbers)"
                  error={getFieldError('w4_original_location')}
                  helperText="Do not enter Social Security numbers or document numbers."
                  required={staffEntry}
                />
              </div>
            </div>
          </div>

          {entryMode === 'client-direct' && (
            <Alert tone="info">
              {/* Client-managed saves also open a w4_change verification item (ClientEmployeeUpdateService). */}
              Payroll uses this W-4 from the payroll you pick below. {sentenceStart(firm)} also gets it as an
              “Employee update to verify” and checks it before finishing that payroll. You don’t need to do anything else.
            </Alert>
          )}

          {/* W4Timing Pay-Date Choices (never a raw date picker for effective_on) */}
          {awaitingReview ? (
            <Alert tone="info">
              <span className="block">{sentenceStart(firm)} will check this W-4 and choose the first payroll it applies to. Until then, the W-4 on file stays in use.</span>
              {/* Why another request can appear: only other changes on this page make one (ClientEmployeeUpdateService). */}
              <span className="mt-1 block">
                Saving sends it to {firm} as a W-4 to check. If you also change other details on this page, such as pay,
                those go to them separately as an employee update.
              </span>
            </Alert>
          ) : <div className="rounded-2xl border border-amber-200 bg-amber-50 p-4" data-testid="w4-timing-picker">
            <div className="flex flex-wrap items-start justify-between gap-2">
              <div className="min-w-0">
                <p className="flex items-center gap-2 text-sm font-semibold text-amber-950">
                  <CalendarDays className="h-4 w-4 shrink-0 text-amber-700" aria-hidden="true" />
                  Effective payroll <span className="text-danger-600">*</span>
                </p>
                <p className="mt-1 text-xs leading-5 text-amber-900">
                  Payroll selects W-4 elections by pay date. All runs paid on the chosen date move together.
                </p>
              </div>
              {timing && (
                <Badge variant="outline" className="bg-white text-amber-950">
                  Due by {formatDate(timing.due_on)}
                </Badge>
              )}
            </div>

            {timingLoading && (
              <p role="status" className="mt-3 text-sm text-amber-900">
                Checking eligible pay dates…
              </p>
            )}

            {timingError && (
              <div className="mt-3 space-y-2">
                <Alert tone="error" role="alert">{timingError}</Alert>
                <Button type="button" variant="outline" size="sm" onClick={() => setTimingAttempt((n) => n + 1)}>
                  <RefreshCw className="mr-1.5 h-4 w-4" aria-hidden="true" />
                  Retry pay dates
                </Button>
              </div>
            )}

            {!timingLoading && !timingError && timing && (
              <div className="mt-3 space-y-3">
                <p className="text-xs font-medium text-amber-950">
                  {timing.prospective_correction
                    ? 'Applies prospectively after already-closed payrolls. Existing committed paychecks are unchanged; use corrective payroll if past withholding needs adjustment.'
                    : timing.apply_by?.pay_date
                      ? `By law this W-4 applies no later than the ${formatDate(timing.apply_by.pay_date)} payroll.`
                      : `By law this W-4 applies no later than the first payroll paid on or after ${formatDate(timing.due_on)}.`}
                </p>

                {timing.conflict ? (
                  <Alert tone="error" role="alert">
                    <div className="space-y-1">
                      <p className="font-semibold">Closed payroll conflicts with the legal apply-by date</p>
                      <p className="text-sm">{timing.conflict.message}</p>
                    </div>
                  </Alert>
                ) : (
                  <fieldset className="space-y-2" aria-label="Effective payroll choices">
                    {timing.targets.map((target) => {
                      const selected = value.w4_effective_on === target.effective_on;
                      return (
                        <label
                          key={`${target.pay_date ?? 'next'}:${target.effective_on}`}
                          className={`flex min-h-11 cursor-pointer items-start gap-3 rounded-xl bg-white px-3.5 py-3 text-sm ring-1 transition ${
                            selected ? 'ring-2 ring-primary-600' : 'ring-amber-200 hover:ring-amber-300'
                          }`}
                        >
                          <input
                            type="radio"
                            name="w4_effective_on"
                            value={target.effective_on}
                            checked={selected}
                            onChange={() => update({ w4_effective_on: target.effective_on })}
                            className="mt-1 h-4 w-4 shrink-0 text-primary-600 focus:ring-primary-500"
                          />
                          <span className="min-w-0 flex-1 space-y-1">
                            <span className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
                              <span>{targetHeadline(target)}</span>
                              {target.recalculation_needed && (
                                <Badge variant="warning">Recalculation needed</Badge>
                              )}
                              {timing.default_effective_on === target.effective_on && (
                                <Badge variant="outline">Default</Badge>
                              )}
                            </span>
                            {target.runs.length > 0 ? (
                              <ul className="space-y-0.5 text-xs text-neutral-600">
                                {target.runs.map((run, index) => (
                                  <li key={`${run.id ?? 'pred'}-${index}`} className="[overflow-wrap:anywhere]">
                                    {formatW4RunSummary(run)}
                                  </li>
                                ))}
                              </ul>
                            ) : (
                              <p className="text-xs text-neutral-600">
                                {target.must_pay_on_or_before
                                  ? `Governs the next payroll you create paid on or after ${formatDate(target.effective_on)} and on or before ${formatDate(target.must_pay_on_or_before)} (this exempt claim expires after ${formatDate(target.must_pay_on_or_before)}).`
                                  : `Governs the next payroll you create paid on or after ${formatDate(target.effective_on)}.`}
                              </p>
                            )}
                          </span>
                        </label>
                      );
                    })}
                  </fieldset>
                )}
              </div>
            )}

            {getFieldError('w4_effective_on') && (
              <p className="mt-2 text-sm text-danger-600" role="alert">{getFieldError('w4_effective_on')}</p>
            )}
          </div>}

          {/* Reason */}
          {staffEntry && <div>
            <label htmlFor="w4-paper-change-reason" className="mb-1 block text-sm font-semibold text-neutral-900">
              {value.w4_corrects_election_id ? 'Reason for this correction' : 'Reason for this W-4 entry'}
              {(isEditing || value.w4_corrects_election_id) && <span className="text-danger-600"> *</span>}
            </label>
            <Input
              id="w4-paper-change-reason"
              name="w4_change_reason"
              value={value.w4_change_reason}
              onChange={(event) => update({ w4_change_reason: event.target.value })}
              placeholder={
                value.w4_corrects_election_id
                  ? 'Example: Corrected filing status typo from paper form'
                  : 'Example: Received a signed paper Form W-4 from the employee'
              }
              error={getFieldError('w4_change_reason')}
              required={isEditing || Boolean(value.w4_corrects_election_id)}
            />
          </div>}
        </div>
      )}

      {isEditing && elections.length > 0 && (
        <details className="rounded-2xl border border-neutral-200 bg-neutral-50 p-4">
          <summary className="cursor-pointer text-sm font-semibold text-neutral-900">
            View W-4 election history ({elections.length})
          </summary>
          <div className="mt-4 space-y-3">
            {elections.map((election) => {
              const canCorrect = staffEntry && CORRECTABLE_SOURCES.has(election.source);
              return (
                <div key={election.id} className="rounded-xl border border-neutral-200 bg-white px-4 py-3 text-sm">
                  <div className="flex flex-wrap items-start justify-between gap-2">
                    <div className="min-w-0">
                      <span className="font-semibold text-neutral-900">
                        Effective {formatDate(election.effective_on)}
                      </span>
                      <div className="mt-1 flex flex-wrap gap-1.5">
                        <Badge variant="outline">{election.source.replaceAll('_', ' ')}</Badge>
                        {election.withholding_exempt && (
                          <Badge variant="warning">Exempt ({election.exempt_tax_year ?? election.w4_form_version})</Badge>
                        )}
                        {election.nonresident_alien && <Badge variant="warning">Nonresident alien</Badge>}
                      </div>
                    </div>
                    {canCorrect && (
                      <Button
                        type="button"
                        variant="outline"
                        size="sm"
                        className="min-h-10 shrink-0"
                        onClick={() => startCorrection(election)}
                      >
                        <FileCheck2 className="mr-1.5 h-4 w-4" aria-hidden="true" />
                        Correct paper entry
                      </Button>
                    )}
                  </div>
                  <p className="mt-2 text-xs text-neutral-600 [overflow-wrap:anywhere]">
                    Signed: {election.w4_signed_on ? formatDate(election.w4_signed_on) : 'not recorded'}
                    {election.received_on ? ` · Received: ${formatDate(election.received_on)}` : ''}
                    {election.w4_source_reference ? ` · Original: ${election.w4_source_reference}` : ''}
                  </p>
                  <p className="mt-1 text-xs text-neutral-700">
                    {election.withholding_exempt
                      ? `Exempt (${election.exempt_tax_year ?? election.w4_form_version})`
                      : isLegacyW4Form(election.w4_form_version)
                        ? `${formatW4FilingStatus(election.filing_status, false, election.w4_form_version)} · Extra ${formatCurrency(Number(election.additional_withholding) || 0)}`
                        : `${formatW4FilingStatus(election.filing_status)} · Step 3 ${formatCurrency(Number(election.w4_dependent_credit) || 0)} · Extra ${formatCurrency(Number(election.additional_withholding) || 0)}`}
                    {' · '}Form {election.w4_form_version}
                  </p>
                  {election.reason && (
                    <p className="mt-1.5 text-xs leading-5 text-neutral-500 [overflow-wrap:anywhere]">
                      {election.reason}
                      {election.created_by_name ? ` · Recorded by ${election.created_by_name}` : ''}
                    </p>
                  )}
                </div>
              );
            })}
          </div>
        </details>
      )}
    </div>
  );
}
