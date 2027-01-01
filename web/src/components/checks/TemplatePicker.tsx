import { useCallback, useEffect, useId, useMemo, useRef, useState } from 'react';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { FIELD_LABEL, controlClassName } from '@/components/ui/field-styles';
import {
  checkPaymentTemplatesApi,
  savedPayeeError,
  type CheckPaymentPrefill,
  type CheckPaymentTemplate,
  type PrefillPeriod,
  type TemplatePeriodKind,
} from '@/services/check-payees';
import { MONTH_NAMES, PERIOD_KIND_LABELS, paymentTypeName, periodLabel } from './savedPayeeLabels';

export interface TemplatePickerProps {
  /**
   * Called with the fields a new payment starts with, or null when they no
   * longer apply: the template is cleared, the payee changes to one the
   * template isn't for, the period is incomplete, or the template is refused.
   */
  onPrefill: (prefill: CheckPaymentPrefill | null) => void;
  /** Only offer this payee's templates. */
  payeeId?: number | null;
  disabled?: boolean;
  label?: string;
}

type Problem = { message: string; needsRefresh: boolean };

const isAbort = (err: unknown) => err instanceof Error && err.name === 'AbortError';

/** A period the server can fill in: a 4-digit year, plus the month or quarter the template needs. */
function periodComplete(kind: TemplatePeriodKind | null, period: PrefillPeriod): boolean {
  if (!kind || kind === 'none') return true;
  const yearOk = Boolean(period.tax_year && period.tax_year >= 2000 && period.tax_year <= 2100);
  if (!yearOk) return false;
  if (kind === 'month') return Boolean(period.tax_month);
  if (kind === 'quarter') return Boolean(period.tax_quarter);
  return true;
}

/**
 * "Start from a template": choose one of the client's active templates and
 * the server fills in the payee, type, period and memo. Changing the period
 * asks again, so the memo follows it. Nothing is saved and no check number is
 * reserved; the user still types the date and amount and confirms the number.
 *
 * Only the latest request can fill anything in: a new choice, a payee change
 * or an incomplete period cancels the one in flight.
 */
export function TemplatePicker({ onPrefill, payeeId = null, disabled = false, label = 'Start from a template' }: TemplatePickerProps) {
  const selectId = useId();
  const [templates, setTemplates] = useState<CheckPaymentTemplate[] | null>(null);
  const [loadProblem, setLoadProblem] = useState<Problem | null>(null);
  const [templateId, setTemplateId] = useState<number | null>(null);
  const [kind, setKind] = useState<TemplatePeriodKind | null>(null);
  const [prefill, setPrefill] = useState<CheckPaymentPrefill | null>(null);
  const [period, setPeriod] = useState<PrefillPeriod>({});
  // What the Year field shows. It follows the year the server fills in until
  // the user types in it, even while it has focus.
  const [yearDraft, setYearDraft] = useState('');
  const yearEdited = useRef(false);
  const [loadingPrefill, setLoadingPrefill] = useState(false);
  const [prefillProblem, setPrefillProblem] = useState<Problem | null>(null);
  const prefillSeq = useRef(0);
  const inFlight = useRef<AbortController | null>(null);
  // Whether the parent is holding a prefill from us, so a clear is only sent when it changes something.
  const delivered = useRef(false);
  const onPrefillRef = useRef(onPrefill);
  onPrefillRef.current = onPrefill;
  // The payee chosen now, so a response that arrives later is checked against it.
  const payeeIdRef = useRef(payeeId);
  payeeIdRef.current = payeeId;
  // The latest template list, so a response is checked against the payee its template is listed under now.
  const templatesRef = useRef(templates);
  templatesRef.current = templates;

  const deliver = useCallback((next: CheckPaymentPrefill | null) => {
    if (!next && !delivered.current) return;
    delivered.current = Boolean(next);
    onPrefillRef.current(next);
  }, []);

  const cancelPending = useCallback(() => {
    prefillSeq.current += 1;
    inFlight.current?.abort();
    inFlight.current = null;
    setLoadingPrefill(false);
  }, []);

  // Unmounting cancels too: a response that still resolves must not reach the old form.
  useEffect(() => () => {
    prefillSeq.current += 1;
    inFlight.current?.abort();
    inFlight.current = null;
  }, []);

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

  const resetSelection = useCallback(() => {
    cancelPending();
    setTemplateId(null);
    setKind(null);
    setPrefill(null);
    setPeriod({});
    setYearDraft('');
    yearEdited.current = false;
    setPrefillProblem(null);
    deliver(null);
  }, [cancelPending, deliver]);

  // A payee change (or a refresh that drops the template) makes the chosen template no longer apply.
  useEffect(() => {
    if (!templateId || templates === null) return;
    if (!offered.some((template) => template.id === templateId)) resetSelection();
  }, [offered, templateId, templates, resetSelection]);

  const requestPrefill = useCallback(async (id: number, nextPeriod: PrefillPeriod) => {
    cancelPending();
    const seq = prefillSeq.current;
    const controller = new AbortController();
    inFlight.current = controller;
    setLoadingPrefill(true);
    setPrefillProblem(null);
    try {
      const result = await checkPaymentTemplatesApi.prefill(id, nextPeriod, { signal: controller.signal });
      if (seq !== prefillSeq.current || controller.signal.aborted) return;
      // The payee the template is listed under and any payee filter must both match the response.
      const listed = (templatesRef.current ?? []).find((template) => template.id === id);
      const chosenPayee = payeeIdRef.current;
      const wrongPayee = !listed
        || result.prefill.check_payment_template_id !== id
        || result.prefill.check_payee_id !== listed.check_payee_id
        || Boolean(chosenPayee && result.prefill.check_payee_id !== chosenPayee);
      if (wrongPayee) {
        // The template now belongs to another payee: never fill this payment in for someone else.
        setPrefill(null);
        setPrefillProblem({
          message: 'This template is now for a different payee, so nothing was filled in. Refresh the templates or choose another one.',
          needsRefresh: true,
        });
        deliver(null);
        return;
      }
      setPrefill(result.prefill);
      setKind(result.prefill.payment_period_type);
      setPeriod({
        tax_year: result.prefill.tax_year ?? undefined,
        tax_month: result.prefill.tax_month ?? undefined,
        tax_quarter: result.prefill.tax_quarter ?? undefined,
      });
      if (!yearEdited.current) setYearDraft(result.prefill.tax_year ? String(result.prefill.tax_year) : '');
      deliver(result.prefill);
    } catch (err) {
      if (seq !== prefillSeq.current || isAbort(err)) return;
      const problem = savedPayeeError(err, 'The template could not be applied.');
      setPrefill(null);
      setPrefillProblem({ message: problem.message, needsRefresh: problem.needsRefresh });
      deliver(null);
    } finally {
      if (seq === prefillSeq.current) {
        setLoadingPrefill(false);
        inFlight.current = null;
      }
    }
  }, [cancelPending, deliver]);

  const chooseTemplate = (value: string) => {
    const id = Number(value) || null;
    if (!id) { resetSelection(); return; }
    cancelPending();
    setTemplateId(id);
    setKind((templates ?? []).find((template) => template.id === id)?.payment_period_type ?? null);
    setPrefill(null);
    setPeriod({});
    setYearDraft('');
    yearEdited.current = false;
    setPrefillProblem(null);
    // The previous template's fields no longer apply.
    deliver(null);
    void requestPrefill(id, {});
  };

  const changePeriod = (next: PrefillPeriod) => {
    setPeriod(next);
    if (!templateId) return;
    // The old period's memo no longer applies, even while the new one is being asked for.
    cancelPending();
    setPrefill(null);
    setPrefillProblem(null);
    deliver(null);
    // A blank or half-typed year waits for the user; nothing is asked for and nothing is restored.
    if (periodComplete(kind, next)) void requestPrefill(templateId, next);
  };

  const shownKind = kind ?? 'none';
  const waitingForPeriod = Boolean(templateId) && shownKind !== 'none' && !loadingPrefill && !prefill && !prefillProblem;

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

      {templateId && shownKind !== 'none' && (
        <fieldset disabled={disabled} className="grid min-w-0 gap-3 sm:grid-cols-2">
          <legend className={`${FIELD_LABEL} mb-1.5`}>Period this payment is for</legend>
          {shownKind === 'month' && (
            <Select
              label="Month"
              value={period.tax_month ? String(period.tax_month) : ''}
              onChange={(event) => changePeriod({ ...period, tax_month: Number(event.target.value) || undefined })}
            >
              {/* Empty until the server or the user sets it, so the field never shows a month that isn't chosen. */}
              <option value="">Choose a month</option>
              {MONTH_NAMES.map((name, index) => <option key={name} value={index + 1}>{name}</option>)}
            </Select>
          )}
          {shownKind === 'quarter' && (
            <Select
              label="Quarter"
              value={period.tax_quarter ? String(period.tax_quarter) : ''}
              onChange={(event) => changePeriod({ ...period, tax_quarter: Number(event.target.value) || undefined })}
            >
              <option value="">Choose a quarter</option>
              {[1, 2, 3, 4].map((quarter) => <option key={quarter} value={quarter}>Q{quarter}</option>)}
            </Select>
          )}
          <label className="block space-y-1.5">
            <span className={FIELD_LABEL}>Year</span>
            <input
              type="text"
              inputMode="numeric"
              autoComplete="off"
              maxLength={4}
              value={yearDraft}
              className={controlClassName()}
              // Each keystroke is the year; leaving the field changes nothing. A cleared year stays cleared and counts as incomplete.
              onChange={(event) => {
                const next = event.target.value;
                if (!/^\d{0,4}$/.test(next)) return;
                yearEdited.current = true;
                setYearDraft(next);
                changePeriod({ ...period, tax_year: next ? Number(next) : undefined });
              }}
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
              <Button type="button" variant="ghost" size="sm" onClick={() => { resetSelection(); void load(); }}>
                Refresh templates
              </Button>
            )}
          </span>
        )}
        {waitingForPeriod && (
          <span className="text-neutral-600">
            Enter {shownKind === 'month' ? 'the month and ' : shownKind === 'quarter' ? 'the quarter and ' : ''}a 4-digit year to fill in the memo.
          </span>
        )}
        {!loadingPrefill && !prefillProblem && prefill && (
          <span className="text-neutral-700">
            {paymentTypeName(prefill.check_type, prefill.payable_to)} to {prefill.payable_to}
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
