import { useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type KeyboardEvent, type ReactNode } from 'react';
import { Link } from 'react-router';
import { X } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { controlClassName, FIELD_LABEL } from '@/components/ui/field-styles';
import { cn } from '@/lib/utils';
import {
  checkPayeesApi,
  checkPaymentTemplatesApi,
  savedPayeeError,
  type CheckPayee,
  type CheckPaymentTemplate,
} from '@/services/check-payees';
import { PERIOD_KIND_LABELS, paymentTypeName, renderMemoPattern } from './savedPayeeLabels';
import type { SavedPick } from './savedPaymentPrefill';

export interface SavedPaymentPickerProps {
  /** The client whose saved payees and templates are offered. Every request is pinned to it. */
  companyId: number;
  /** The pick the form holds now, shown in the field with a Clear button. */
  applied: { kind: 'payee' | 'template'; id: number; label: string } | null;
  /** Called with a saved payee, or with a template and the fields the server filled in for it. */
  onPick: (pick: SavedPick) => void;
  /** Clear was pressed. The form decides whether to ask first. */
  onClear: () => void;
  disabled?: boolean;
  /** Shown under the field, e.g. what the pick filled in. */
  note?: ReactNode;
}

type Option =
  | { kind: 'template'; template: CheckPaymentTemplate }
  | { kind: 'payee'; payee: CheckPayee };

type Lists = { templates: CheckPaymentTemplate[]; payees: CheckPayee[] };

const squish = (text: string) => text.replace(/\s+/g, ' ').trim();
const key = (text: string) => squish(text).toLowerCase();
const isAbort = (err: unknown) => err instanceof Error && err.name === 'AbortError';
const optionKey = (option: Option) => (option.kind === 'template' ? `t-${option.template.id}` : `p-${option.payee.id}`);

/**
 * "Start from saved": one searchable field over the client's active payment
 * templates and saved payees. A payee fills in the name (and its default type);
 * a template asks the server for its fields (payee, type, period, memo). It
 * reads only: nothing is saved and no check number is reserved.
 */
export function SavedPaymentPicker({ companyId, applied, onPick, onClear, disabled = false, note }: SavedPaymentPickerProps) {
  const inputId = useId();
  const listId = `${inputId}-options`;
  const [lists, setLists] = useState<Lists | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [query, setQuery] = useState(applied?.label ?? '');
  const [open, setOpen] = useState(false);
  const [active, setActive] = useState(0);
  const [pending, setPending] = useState<string | null>(null);
  const [pickError, setPickError] = useState<{ message: string; needsRefresh: boolean } | null>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  // Set by a pick. The form may ask about it in a dialog (Replace what you
  // typed?), and closing that dialog puts focus back here: that focus must
  // not reopen the list over the fields the pick just filled in. It lasts
  // until the person types, clicks or presses a key here, or moves on to
  // another field; focus coming and going with a dialog doesn't end it.
  const quietFocus = useRef(false);
  const fromElsewhere = (target: EventTarget | null) => target instanceof Element && target.closest('[role="dialog"]') === null;
  const loadSeq = useRef(0);
  const pickSeq = useRef(0);
  const inFlight = useRef<AbortController | null>(null);
  const onPickRef = useRef(onPick);
  onPickRef.current = onPick;
  const listsRef = useRef(lists);
  listsRef.current = lists;
  // The pick the form holds now, for answers that arrive later.
  const appliedRef = useRef(applied);
  appliedRef.current = applied;
  const shownLabel = () => appliedRef.current?.label ?? '';

  const cancelPick = useCallback(() => {
    pickSeq.current += 1;
    inFlight.current?.abort();
    inFlight.current = null;
    setPending(null);
  }, []);

  // Read right after an answer arrives, so a form that was held (saving) or
  // closed in the same moment never takes it, whatever order effects run in.
  const disabledRef = useRef(disabled);
  disabledRef.current = disabled;
  const mounted = useRef(true);

  // Closing the form (or switching clients) drops any answer still on its way.
  // A layout effect, so it runs in the same commit as the click that closed it.
  useLayoutEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      loadSeq.current += 1;
      pickSeq.current += 1;
      inFlight.current?.abort();
    };
  }, []);

  // Another client's lists and answers never apply here.
  const shownCompany = useRef(companyId);
  useLayoutEffect(() => {
    if (shownCompany.current === companyId) return;
    shownCompany.current = companyId;
    cancelPick();
    setLists(null);
    setPickError(null);
    setOpen(false);
    setQuery(appliedRef.current?.label ?? '');
  }, [companyId, cancelPick]);

  // Once the form is held (saving), a template still loading must not change
  // it, and the field goes back to the pick the form holds.
  useLayoutEffect(() => {
    if (!disabled) return;
    cancelPick();
    setOpen(false);
    setQuery(appliedRef.current?.label ?? '');
  }, [disabled, cancelPick]);

  const load = useCallback(async () => {
    const seq = ++loadSeq.current;
    setLoadError(null);
    try {
      const [templates, payees] = await Promise.all([
        checkPaymentTemplatesApi.list({ companyId }),
        checkPayeesApi.list({ companyId }),
      ]);
      if (seq !== loadSeq.current) return;
      // Only active ones can start a new payment, and a template only while its payee is active too.
      setLists({
        templates: templates.check_payment_templates.filter((template) => template.active && template.payee_active)
          .sort((a, b) => a.name.localeCompare(b.name)),
        payees: payees.check_payees.filter((payee) => payee.active).sort((a, b) => a.name.localeCompare(b.name)),
      });
    } catch (err) {
      if (seq !== loadSeq.current) return;
      setLoadError(savedPayeeError(err, 'Saved payees and templates could not be loaded.').message);
    }
  }, [companyId]);

  useEffect(() => { void load(); }, [load]);

  // The field shows the pick the form holds; a cleared pick empties it.
  const appliedKey = applied ? `${applied.kind}-${applied.id}-${applied.label}` : null;
  useEffect(() => {
    setQuery(applied?.label ?? '');
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [appliedKey]);

  const searching = applied ? key(query) !== key(applied.label) : true;
  const options = useMemo<Option[]>(() => {
    if (!lists) return [];
    const q = searching ? key(query) : '';
    const templates = lists.templates.filter((template) => !q || [template.name, template.payee_name, paymentTypeName(template.check_type, template.payee_name)].some((text) => key(text).includes(q)));
    const payees = lists.payees.filter((payee) => !q || key(payee.name).includes(q));
    return [
      ...templates.map((template): Option => ({ kind: 'template', template })),
      ...payees.map((payee): Option => ({ kind: 'payee', payee })),
    ];
  }, [lists, query, searching]);

  // Opening the list or a new search starts on the chosen option, else the first.
  const appliedKind = applied?.kind;
  const appliedId = applied?.id;
  useLayoutEffect(() => {
    if (!open) return;
    const chosen = appliedKind ? options.findIndex((option) => option.kind === appliedKind && (option.kind === 'template' ? option.template.id : option.payee.id) === appliedId) : -1;
    setActive(chosen >= 0 ? chosen : 0);
  }, [open, options, appliedKind, appliedId]);

  useEffect(() => {
    if (!open || active < 0) return;
    const element = document.getElementById(`${listId}-${active}`);
    if (element && typeof element.scrollIntoView === 'function') element.scrollIntoView({ block: 'nearest' });
  }, [open, active, listId]);

  const busy = pending !== null;

  const pickTemplate = async (template: CheckPaymentTemplate) => {
    cancelPick();
    const seq = pickSeq.current;
    const controller = new AbortController();
    inFlight.current = controller;
    setPending(template.name);
    try {
      const result = await checkPaymentTemplatesApi.prefill(template.id, {}, { signal: controller.signal, companyId });
      if (seq !== pickSeq.current || controller.signal.aborted || !mounted.current) return;
      if (disabledRef.current) {
        setQuery(shownLabel());
        return;
      }
      // The answer must be for this template as it is listed now: its payee,
      // type, period kind and memo pattern. Otherwise it changed since the list
      // loaded, and the memo couldn't follow the period correctly.
      const listed = listsRef.current?.templates.find((item) => item.id === template.id);
      const answer = result.prefill;
      const matches = Boolean(listed)
        && answer.check_payment_template_id === template.id
        && answer.check_payee_id === listed!.check_payee_id
        && answer.check_type === listed!.check_type
        && answer.payment_period_type === listed!.payment_period_type
        && (answer.memo || null) === (listed!.memo_pattern ? renderMemoPattern(listed!.memo_pattern, answer) || null : null);
      if (!listed || !matches) {
        setPickError({
          message: 'This template changed since the list loaded, so nothing was filled in. Refresh the list and choose again.',
          needsRefresh: true,
        });
        setQuery(shownLabel());
        return;
      }
      onPickRef.current({ kind: 'template', template: listed, prefill: result.prefill });
      // The field shows the template once the form holds it (the form may ask first).
      setQuery(shownLabel());
    } catch (err) {
      if (seq !== pickSeq.current || isAbort(err)) return;
      const problem = savedPayeeError(err, 'The template could not be applied.');
      setPickError({ message: `Nothing was filled in. ${problem.message}`, needsRefresh: problem.needsRefresh });
      setQuery(shownLabel());
    } finally {
      if (seq === pickSeq.current) {
        inFlight.current = null;
        setPending(null);
      }
    }
  };

  const pick = (option: Option | undefined) => {
    if (!option) return;
    quietFocus.current = true;
    setOpen(false);
    setPickError(null);
    if (option.kind === 'payee') {
      cancelPick();
      onPickRef.current({ kind: 'payee', payee: option.payee });
      // The form may ask first; the field shows the pick once the form holds it.
      setQuery(shownLabel());
      return;
    }
    setQuery(option.template.name);
    void pickTemplate(option.template);
  };

  const onKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    quietFocus.current = false;
    // While a template loads the field keeps focus and ignores picking keys;
    // browser shortcuts still work.
    if (busy) {
      if (event.key === 'Enter' && !event.metaKey && !event.ctrlKey && !event.altKey) event.preventDefault();
      return;
    }
    if (event.key === 'ArrowDown') {
      event.preventDefault();
      if (!open) setOpen(true);
      else setActive((current) => Math.max(0, Math.min(current + 1, options.length - 1)));
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      if (!open) setOpen(true);
      else setActive((current) => Math.max(current - 1, 0));
    } else if (event.key === 'Home' && open) {
      event.preventDefault();
      setActive(0);
    } else if (event.key === 'End' && open) {
      event.preventDefault();
      setActive(Math.max(options.length - 1, 0));
    } else if (event.key === 'Enter' && open) {
      event.preventDefault();
      if (options.length > 0 && active >= 0) pick(options[Math.min(active, options.length - 1)]);
      else setOpen(false);
    } else if (event.key === 'Escape' && open) {
      event.preventDefault();
      setOpen(false);
      setQuery(shownLabel());
    }
  };

  const activeOption = open && active >= 0 ? options[active] : undefined;
  const templateCount = options.filter((option) => option.kind === 'template').length;
  const empty = lists !== null && lists.templates.length === 0 && lists.payees.length === 0;
  const describedBy = [
    pickError ? `${inputId}-error` : null,
    loadError ? `${inputId}-load-error` : null,
    `${inputId}-hint`,
  ].filter(Boolean).join(' ');

  const renderOption = (option: Option, index: number) => (
    <div
      key={optionKey(option)}
      id={`${listId}-${index}`}
      role="option"
      aria-selected={index === active}
      onMouseDown={(event) => event.preventDefault()}
      onMouseEnter={() => setActive(index)}
      onClick={() => pick(option)}
      className={cn(
        'flex min-h-11 cursor-pointer flex-col justify-center gap-0.5 rounded-lg px-3 py-2 text-sm',
        index === active ? 'bg-primary-50 text-primary-900' : 'text-neutral-800',
      )}
    >
      {option.kind === 'template' ? (
        <>
          <span className="break-words font-medium">{option.template.name}</span>
          <span className="break-words text-xs text-neutral-600">
            {option.template.payee_name} · {paymentTypeName(option.template.check_type, option.template.payee_name)}
            {option.template.payment_period_type !== 'none' && <> · {PERIOD_KIND_LABELS[option.template.payment_period_type]}</>}
            {option.template.memo_example && <> · Memo “{option.template.memo_example}”</>}
          </span>
        </>
      ) : (
        <>
          <span className="break-words font-medium">{option.payee.name}</span>
          <span className="text-xs text-neutral-600">
            {option.payee.default_check_type ? `Payee · ${paymentTypeName(option.payee.default_check_type, option.payee.name)}` : 'Payee'}
          </span>
        </>
      )}
    </div>
  );

  return (
    <div className="relative space-y-1.5">
      <label htmlFor={inputId} className={FIELD_LABEL}>Start from a saved payee or template</label>
      <div className="flex gap-2">
        <div className="relative min-w-0 flex-1">
          <input
            ref={inputRef}
            id={inputId}
            type="text"
            role="combobox"
            autoComplete="off"
            aria-autocomplete="list"
            aria-expanded={open}
            aria-controls={listId}
            aria-activedescendant={activeOption ? `${listId}-${active}` : undefined}
            aria-describedby={describedBy}
            aria-busy={busy || undefined}
            // Held rather than disabled while a template loads, so focus stays in the field.
            aria-disabled={busy || undefined}
            readOnly={busy}
            disabled={disabled}
            placeholder={lists === null && !loadError ? 'Loading saved payees and templates…' : 'Search saved payees and templates'}
            value={query}
            className={controlClassName()}
            onFocus={(event) => {
              // Tabbing in from another field opens the list; focus handed back by a dialog, or after a pick, doesn't.
              if (quietFocus.current && fromElsewhere(event.relatedTarget)) quietFocus.current = false;
              if (!quietFocus.current && !busy) setOpen(true);
            }}
            onClick={() => { quietFocus.current = false; if (!busy) setOpen(true); }}
            onBlur={(event) => {
              // Focus leaving for the form's question keeps the pick's quiet
              // return; leaving anywhere else ends it.
              if (fromElsewhere(event.relatedTarget)) quietFocus.current = false;
              setOpen(false);
              if (!busy) setQuery(shownLabel());
            }}
            onKeyDown={onKeyDown}
            onChange={(event) => {
              if (busy) return;
              quietFocus.current = false;
              setQuery(event.target.value);
              setOpen(true);
              setPickError(null);
            }}
          />
          {open && (
            <div
              id={listId}
              role="listbox"
              aria-label="Saved payees and templates"
              className="absolute left-0 right-0 z-30 mt-1 max-h-72 overflow-y-auto rounded-xl border border-neutral-200 bg-white p-1 shadow-lg"
            >
              {lists === null && !loadError && <div role="presentation" className="px-3 py-2 text-sm text-neutral-600">Loading…</div>}
              {loadError && <div role="presentation" className="px-3 py-2 text-sm text-neutral-600">The list didn’t load. Use Try again below.</div>}
              {empty && (
                <div role="presentation" className="px-3 py-2 text-sm text-neutral-600">
                  No saved payees or templates yet.
                </div>
              )}
              {lists !== null && !empty && options.length === 0 && (
                <div role="presentation" className="px-3 py-2 text-sm text-neutral-600">Nothing saved matches “{squish(query)}”.</div>
              )}
              {templateCount > 0 && (
                <div role="group" aria-labelledby={`${listId}-templates`}>
                  <div id={`${listId}-templates`} role="presentation" className="px-3 pb-1 pt-2 text-xs font-semibold uppercase tracking-wide text-neutral-500">Templates</div>
                  {options.slice(0, templateCount).map((option, index) => renderOption(option, index))}
                </div>
              )}
              {options.length > templateCount && (
                <div role="group" aria-labelledby={`${listId}-payees`}>
                  <div id={`${listId}-payees`} role="presentation" className="px-3 pb-1 pt-2 text-xs font-semibold uppercase tracking-wide text-neutral-500">Saved payees</div>
                  {options.slice(templateCount).map((option, index) => renderOption(option, templateCount + index))}
                </div>
              )}
            </div>
          )}
        </div>
        {applied && (
          <Button
            type="button"
            variant="outline"
            className="min-h-11 shrink-0"
            disabled={disabled || busy}
            aria-label={`Clear ${applied.label}`}
            onClick={() => { cancelPick(); setPickError(null); onClear(); }}
          >
            <X aria-hidden="true" className="mr-1 h-4 w-4" /> Clear
          </Button>
        )}
      </div>
      <div aria-live="polite" className="text-sm">
        {busy && <p className="text-neutral-600">Filling in from “{pending}”…</p>}
      </div>
      {pickError && (
        <div id={`${inputId}-error`} role="alert" className="flex flex-wrap items-center gap-x-3 gap-y-1 text-sm text-danger-700">
          <span>{pickError.message}</span>
          {pickError.needsRefresh && (
            <Button type="button" variant="ghost" size="sm" onClick={() => { setPickError(null); setLists(null); void load(); }}>Refresh list</Button>
          )}
        </div>
      )}
      {loadError && (
        <div id={`${inputId}-load-error`} role="alert" className="flex flex-wrap items-center gap-x-3 gap-y-1 text-sm text-danger-700">
          <span>{loadError}</span>
          <Button type="button" variant="ghost" size="sm" onClick={() => { setLists(null); void load(); }}>Try again</Button>
        </div>
      )}
      {note && !busy && <div className="text-sm text-neutral-700" role="status">{note}</div>}
      <p id={`${inputId}-hint`} className="text-sm text-neutral-500">
        {empty
          ? <>Add them on <Link to="/checks-payments/saved-payees" className="font-medium text-blue-700 underline underline-offset-2">Saved payees &amp; templates</Link>.</>
          : 'Fills in the form. Every field stays editable, and nothing is saved until you create the payment.'}
      </p>
    </div>
  );
}
