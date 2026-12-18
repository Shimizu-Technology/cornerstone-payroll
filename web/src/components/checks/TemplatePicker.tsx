import { useCallback, useEffect, useId, useMemo, useRef, useState } from 'react';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { NumericInput } from '@/components/ui/numeric-input';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import {
  checkPaymentTemplatesApi,
  savedPayeeError,
  type CheckPaymentPrefill,
  type CheckPaymentTemplate,
  type PrefillPeriod,
} from '@/services/check-payees';
import { MONTH_NAMES, PERIOD_KIND_LABELS, paymentTypeLabel, periodLabel } from './savedPayeeLabels';

export interface TemplatePickerProps {
  /** Called with the fields a new payment starts with, or null when the template is cleared. */
  onPrefill: (prefill: CheckPaymentPrefill | null) => void;
  /** Only offer this payee's templates. */
  payeeId?: number | null;
  disabled?: boolean;
  label?: string;
}

type Problem = { message: string; needsRefresh: boolean };

/**
 * "Start from a template": choose one of the client's active templates and
 * the server fills in the payee, type, period and memo. Changing the period
 * asks again, so the memo follows it. Nothing is saved and no check number is
 * reserved; the user still types the date and amount and confirms the number.
 */
export function TemplatePicker({ onPrefill, payeeId = null, disabled = false, label = 'Start from a template' }: TemplatePickerProps) {
  const selectId = useId();
  const [templates, setTemplates] = useState<CheckPaymentTemplate[] | null>(null);
  const [loadProblem, setLoadProblem] = useState<Problem | null>(null);
  const [templateId, setTemplateId] = useState<number | null>(null);
  const [prefill, setPrefill] = useState<CheckPaymentPrefill | null>(null);
  const [period, setPeriod] = useState<PrefillPeriod>({});
  const [loadingPrefill, setLoadingPrefill] = useState(false);
  const [prefillProblem, setPrefillProblem] = useState<Problem | null>(null);
  const prefillSeq = useRef(0);
  const onPrefillRef = useRef(onPrefill);
  onPrefillRef.current = onPrefill;

  const load = useCallback(async () => {
    setLoadProblem(null);
    try {
      const result = await checkPaymentTemplatesApi.list();
      setTemplates(result.check_payment_templates);
    } catch (err) {
      const problem = savedPayeeError(err, 'Templates could not be loaded.');
      setLoadProblem({ message: problem.message, needsRefresh: true });
    }
  }, []);

  useEffect(() => { void load(); }, [load]);

  const offered = useMemo(
    () => (templates ?? []).filter((template) => template.active && template.payee_active && (!payeeId || template.check_payee_id === payeeId)),
    [templates, payeeId],
  );
  const grouped = useMemo(() => {
    const groups = new Map<string, CheckPaymentTemplate[]>();
    for (const template of offered) groups.set(template.payee_name, [...(groups.get(template.payee_name) ?? []), template]);
    return [...groups.entries()].sort(([a], [b]) => a.localeCompare(b));
  }, [offered]);

  const requestPrefill = useCallback(async (id: number, nextPeriod: PrefillPeriod) => {
    const seq = ++prefillSeq.current;
    setLoadingPrefill(true);
    setPrefillProblem(null);
    try {
      const result = await checkPaymentTemplatesApi.prefill(id, nextPeriod);
      if (seq !== prefillSeq.current) return;
      setPrefill(result.prefill);
      setPeriod({
        tax_year: result.prefill.tax_year ?? undefined,
        tax_month: result.prefill.tax_month ?? undefined,
        tax_quarter: result.prefill.tax_quarter ?? undefined,
      });
      onPrefillRef.current(result.prefill);
    } catch (err) {
      if (seq !== prefillSeq.current) return;
      const problem = savedPayeeError(err, 'The template could not be applied.');
      setPrefillProblem({ message: problem.message, needsRefresh: problem.needsRefresh });
    } finally {
      if (seq === prefillSeq.current) setLoadingPrefill(false);
    }
  }, []);

  const chooseTemplate = (value: string) => {
    const id = Number(value) || null;
    setTemplateId(id);
    setPrefill(null);
    setPeriod({});
    setPrefillProblem(null);
    if (id) void requestPrefill(id, {});
    else {
      prefillSeq.current += 1;
      setLoadingPrefill(false);
      onPrefillRef.current(null);
    }
  };

  const changePeriod = (next: PrefillPeriod) => {
    setPeriod(next);
    if (!templateId) return;
    const yearOk = Boolean(next.tax_year && next.tax_year >= 2000 && next.tax_year <= 2100);
    const complete = yearOk && (prefill?.payment_period_type !== 'month' || next.tax_month)
      && (prefill?.payment_period_type !== 'quarter' || next.tax_quarter);
    if (complete) void requestPrefill(templateId, next);
  };

  const kind = prefill?.payment_period_type ?? 'none';
  const chosen = offered.find((template) => template.id === templateId)
    ?? (templates ?? []).find((template) => template.id === templateId);

  if (templates !== null && offered.length === 0 && !templateId) {
    return (
      <p className="text-sm text-neutral-600">
        {payeeId ? 'No templates for this payee yet.' : 'No payment templates yet.'}
      </p>
    );
  }

  return (
    <div className="space-y-3">
      <Select
        id={selectId}
        label={label}
        value={templateId ? String(templateId) : ''}
        disabled={disabled || templates === null}
        onChange={(event) => chooseTemplate(event.target.value)}
      >
        <option value="">{templates === null ? 'Loading templates…' : 'No template'}</option>
        {grouped.map(([payeeName, items]) => (
          <optgroup key={payeeName} label={payeeName}>
            {items.map((template) => (
              <option key={template.id} value={template.id}>{template.name}</option>
            ))}
          </optgroup>
        ))}
      </Select>

      {loadProblem && (
        <div role="alert" className="flex flex-wrap items-center gap-x-3 gap-y-1 text-sm text-danger-700">
          <span>{loadProblem.message}</span>
          <Button type="button" variant="ghost" size="sm" onClick={() => void load()}>Try again</Button>
        </div>
      )}

      {templateId && kind !== 'none' && prefill && (
        <fieldset disabled={disabled} className="grid min-w-0 gap-3 sm:grid-cols-2">
          <legend className={`${FIELD_LABEL} mb-1.5`}>Period this payment is for</legend>
          {kind === 'month' && (
            <Select
              label="Month"
              value={period.tax_month ? String(period.tax_month) : ''}
              onChange={(event) => changePeriod({ ...period, tax_month: Number(event.target.value) || undefined })}
            >
              {MONTH_NAMES.map((name, index) => <option key={name} value={index + 1}>{name}</option>)}
            </Select>
          )}
          {kind === 'quarter' && (
            <Select
              label="Quarter"
              value={period.tax_quarter ? String(period.tax_quarter) : ''}
              onChange={(event) => changePeriod({ ...period, tax_quarter: Number(event.target.value) || undefined })}
            >
              {[1, 2, 3, 4].map((quarter) => <option key={quarter} value={quarter}>Q{quarter}</option>)}
            </Select>
          )}
          <label className="block space-y-1.5">
            <span className={FIELD_LABEL}>Year</span>
            <NumericInput
              inputMode="numeric"
              maxLength={4}
              value={period.tax_year ?? null}
              restoreOnEmpty
              onValueChange={(year) => changePeriod({ ...period, tax_year: year ?? undefined })}
            />
          </label>
        </fieldset>
      )}

      <div aria-live="polite" className="min-h-5 text-sm">
        {loadingPrefill && <span className="text-neutral-600">Filling in from the template…</span>}
        {!loadingPrefill && prefillProblem && (
          <span role="alert" className="flex flex-wrap items-center gap-x-3 gap-y-1 text-danger-700">
            <span>{prefillProblem.message}</span>
            {prefillProblem.needsRefresh && (
              <Button type="button" variant="ghost" size="sm" onClick={() => { setTemplateId(null); onPrefillRef.current(null); void load(); }}>
                Refresh templates
              </Button>
            )}
          </span>
        )}
        {!loadingPrefill && !prefillProblem && prefill && chosen && (
          <span className="text-neutral-700">
            {paymentTypeLabel(prefill.check_type)} to {prefill.payable_to}
            {prefill.payment_period_type !== 'none' && <> for {periodLabel(prefill)}</>}
            {prefill.memo && <> · Memo “{prefill.memo}”</>}
            {prefill.period_defaulted && prefill.payment_period_type !== 'none' && (
              <> · Set to the last full {PERIOD_KIND_LABELS[prefill.payment_period_type].replace(/ly$/, '').toLowerCase()}; change it if this payment is for another period.</>
            )}
          </span>
        )}
      </div>
    </div>
  );
}
