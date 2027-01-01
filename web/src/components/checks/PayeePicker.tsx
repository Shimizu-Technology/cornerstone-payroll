import { useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type KeyboardEvent } from 'react';
import { Check, Plus } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { controlClassName, FIELD_LABEL } from '@/components/ui/field-styles';
import { cn } from '@/lib/utils';
import { checkPayeesApi, savedPayeeError, type CheckPayee, type CheckPayeeInput } from '@/services/check-payees';
import type { NonEmployeeCheckType } from '@/types';
import { paymentTypeName } from './savedPayeeLabels';

export interface PickedPayee {
  id: number;
  name: string;
  default_check_type?: NonEmployeeCheckType | null;
}

export interface PayeePickerProps {
  value: PickedPayee | null;
  /** Called with the chosen payee, or null when the typed name no longer matches it. */
  onChange: (payee: PickedPayee | null) => void;
  label?: string;
  disabled?: boolean;
  /** Offer "Add new" for a name that isn't saved yet. Default true. */
  allowAddNew?: boolean;
  /** The type a payee added here defaults to. */
  newPayeeCheckType?: NonEmployeeCheckType | null;
  /** Called after "Add new" saves (or finds) a payee, before onChange picks it. Only while the picker is on screen. */
  onAdded?: (payee: CheckPayee, existing: boolean) => void;
  /**
   * Saves "Add new". Defaults to the saved-payees API. A page passes its own to
   * hear about a payee that saves after the form holding this picker has closed.
   */
  createPayee?: (input: CheckPayeeInput) => Promise<{ check_payee: CheckPayee; existing: boolean }>;
  /**
   * The saved payees from the surrounding form's latest successful refresh.
   * Each new list replaces the one the picker shows, and the chosen payee is
   * checked against it: the form's list is the one source for that check, so
   * a picker request that failed can never leave a stale payee chosen.
   */
  checkedPayees?: CheckPayee[];
  /**
   * Called when the user asks to refresh after a refused "Add new", so the
   * surrounding form reloads too and learns whether the user can still save.
   * A form that passes this re-checks the chosen payee itself, through
   * `checkedPayees`.
   */
  onRefresh?: () => void;
  /**
   * Wraps each saved-payee list request, so a form that saves with this picker
   * can hold its save while one is out and lock once one says
   * `can_manage: false`. It hears every request, even one that outlives the picker.
   */
  trackList?: <T extends { can_manage: boolean }>(request: Promise<T>) => Promise<T>;
  /** Read when "Add new" is chosen, and to show it held: false waits (e.g. while the form re-checks access). */
  canAddNew?: () => boolean;
  /** Shown under the field, e.g. why a payee is required. */
  helperText?: string;
  /** An error from the surrounding form, shown under the field. */
  error?: string;
  id?: string;
}

const squish = (text: string) => text.replace(/\s+/g, ' ').trim();
const nameKey = (text: string) => squish(text).toLowerCase();

type Option = { kind: 'payee'; payee: CheckPayee } | { kind: 'add'; name: string };

/**
 * A searchable "Payable to" field backed by the client's saved payees, with
 * "Add new" for a name that isn't saved yet. Naming a saved payee again
 * selects that payee instead of adding a second one.
 */
export function PayeePicker({
  value,
  onChange,
  label = 'Payable to',
  disabled = false,
  allowAddNew = true,
  newPayeeCheckType = null,
  onAdded,
  createPayee = checkPayeesApi.create,
  checkedPayees,
  onRefresh,
  trackList,
  canAddNew,
  helperText,
  error,
  id,
}: PayeePickerProps) {
  const generatedId = useId();
  const inputId = id ?? generatedId;
  const listId = `${inputId}-options`;
  const [query, setQuery] = useState(value?.name ?? '');
  const [open, setOpen] = useState(false);
  const [active, setActive] = useState(0);
  const [payees, setPayees] = useState<CheckPayee[] | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [adding, setAdding] = useState(false);
  const [addError, setAddError] = useState<{ message: string; needsRefresh: boolean } | null>(null);
  const [note, setNote] = useState<string | null>(null);
  const loadSeq = useRef(0);
  // A list request whose answer is still wanted, so opening the list doesn't ask twice.
  const loading = useRef(false);
  const inputRef = useRef<HTMLInputElement>(null);
  // The value this field last asked the parent for, so a clear it caused while
  // typing isn't mistaken for a parent reset.
  const requested = useRef<{ value: PickedPayee | null } | null>(null);
  // Async work (a list load, "Add new") reports through these, so it reaches
  // the parent's current handlers rather than the ones from when it started.
  const onChangeRef = useRef(onChange);
  onChangeRef.current = onChange;
  const onAddedRef = useRef(onAdded);
  onAddedRef.current = onAdded;
  const trackListRef = useRef(trackList);
  trackListRef.current = trackList;
  const canAddNewRef = useRef(canAddNew);
  canAddNewRef.current = canAddNew;
  // The payee chosen now, so a list that loads later is checked against it.
  const valueRef = useRef(value);
  valueRef.current = value;
  const addingRef = useRef(false);
  const mounted = useRef(true);
  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);

  const emit = (next: PickedPayee | null) => {
    requested.current = { value: next };
    onChangeRef.current(next);
  };

  // A parent that changes the chosen payee (a template, a reset) moves the text with it.
  const valueId = value?.id;
  const valueName = value?.name;
  useEffect(() => {
    const asked = requested.current;
    requested.current = null;
    if (valueName !== undefined) { setQuery(valueName); return; }
    // Cleared because the typed name moved away from the payee: keep the typing.
    if (asked && asked.value === null) return;
    // Cleared by the parent (a reset): the old name must not stay in the field.
    setQuery('');
    setNote(null);
    setAddError(null);
  }, [valueId, valueName]);

  // Escape closes the open list first and keeps the draft; an enclosing dialog
  // listens on the document while capturing, so this has to run before it.
  useEffect(() => {
    if (!open) return undefined;
    const onEscape = (event: globalThis.KeyboardEvent) => {
      if (event.key !== 'Escape' || event.target !== inputRef.current) return;
      event.preventDefault();
      event.stopPropagation();
      setOpen(false);
    };
    window.addEventListener('keydown', onEscape, true);
    return () => window.removeEventListener('keydown', onEscape, true);
  }, [open]);

  /**
   * The chosen payee as the list now has it. Someone may have renamed or
   * deactivated it since it was picked, and another payee may have its old
   * name: a payment must never go to a record the name no longer means.
   */
  const reconcile = (fresh: CheckPayee[]) => {
    const chosen = valueRef.current;
    if (!chosen) return;
    const current = fresh.find((payee) => payee.id === chosen.id);
    if (current && current.name === chosen.name) return;
    if (current && nameKey(current.name) === nameKey(chosen.name)) {
      // Only spacing or capitals changed: it is the same payee by the same name.
      emit({ id: current.id, name: current.name, default_check_type: current.default_check_type ?? null });
      return;
    }
    setQuery('');
    setAddError(null);
    setNote(current
      ? `“${chosen.name}” was renamed to “${current.name}” since you chose it. Choose the payee again.`
      : `“${chosen.name}” is no longer an active saved payee. Choose the payee again.`);
    emit(null);
  };
  const reconcileRef = useRef(reconcile);
  reconcileRef.current = reconcile;

  /** `recheck`: a refresh, so the chosen payee is checked against what comes back. */
  const load = useCallback(async ({ recheck = false }: { recheck?: boolean } = {}) => {
    const seq = ++loadSeq.current;
    loading.current = true;
    setLoadError(null);
    const request = checkPayeesApi.list();
    try {
      // Every response goes to the form's tracker, even one a newer load supersedes.
      const result = await (trackListRef.current ? trackListRef.current(request) : request);
      if (seq !== loadSeq.current || !mounted.current) return;
      // Only active payees can be picked for a new payment.
      const active = result.check_payees.filter((payee) => payee.active);
      setPayees(active);
      if (recheck) reconcileRef.current(active);
    } catch (err) {
      if (seq === loadSeq.current) setLoadError(savedPayeeError(err, 'Saved payees could not be loaded.').message);
    } finally {
      if (seq === loadSeq.current) loading.current = false;
    }
  }, []);

  useEffect(() => {
    if (open && payees === null && !loading.current) void load();
  }, [open, payees, load]);

  // A refresh of the surrounding form replaces the list and checks the chosen payee against it.
  const lastChecked = useRef(checkedPayees);
  useEffect(() => {
    if (!checkedPayees || checkedPayees === lastChecked.current) return;
    lastChecked.current = checkedPayees;
    // Anything this picker asked for itself is older than this list.
    loadSeq.current += 1;
    loading.current = false;
    setLoadError(null);
    const active = checkedPayees.filter((payee) => payee.active);
    setPayees(active);
    reconcileRef.current(active);
  }, [checkedPayees]);

  const options = useMemo<Option[]>(() => {
    const key = nameKey(query);
    const matches = (payees ?? []).filter((payee) => !key || nameKey(payee.name).includes(key));
    const list: Option[] = matches.map((payee) => ({ kind: 'payee', payee }));
    const exact = (payees ?? []).some((payee) => nameKey(payee.name) === key);
    if (allowAddNew && key && !exact && payees !== null) list.push({ kind: 'add', name: squish(query) });
    return list;
  }, [payees, query, allowAddNew]);

  // The option the list starts on: the payee already chosen, else the one the
  // typed name matches exactly, else the first. With a chosen payee that isn't
  // listed (its name only part of another's), none is active, so Enter keeps it.
  const preferred = useMemo(() => {
    if (value) {
      const chosen = options.findIndex((option) => option.kind === 'payee' && option.payee.id === value.id);
      if (chosen >= 0) return chosen;
      if (nameKey(query) === nameKey(value.name)) return -1;
    }
    const key = nameKey(query);
    const exact = key ? options.findIndex((option) => option.kind === 'payee' && nameKey(option.payee.name) === key) : -1;
    return exact >= 0 ? exact : 0;
  }, [options, value, query]);

  // Opening the list, typing, or the list loading starts again from the preferred
  // option, before the browser paints, so no key press can land on a stale one.
  useLayoutEffect(() => {
    if (open) setActive(preferred);
  }, [open, options, preferred]);

  // Keyboard moves keep the active option in sight in a long list. (jsdom has no scrollIntoView.)
  useEffect(() => {
    if (!open || active < 0) return;
    const element = document.getElementById(`${listId}-${active}`);
    if (element && typeof element.scrollIntoView === 'function') element.scrollIntoView({ block: 'nearest' });
  }, [open, active, listId]);

  const choose = (payee: PickedPayee, message: string | null = null) => {
    setQuery(payee.name);
    setOpen(false);
    setAddError(null);
    setNote(message);
    emit({ id: payee.id, name: payee.name, default_check_type: payee.default_check_type ?? null });
  };

  const addNew = async (name: string) => {
    if (addingRef.current || canAddNewRef.current?.() === false) return;
    addingRef.current = true;
    setAdding(true);
    setAddError(null);
    try {
      // The payee is saved with the type chosen when the add started.
      const result = await createPayee({ name, default_check_type: newPayeeCheckType ?? undefined });
      // The form this was for has closed: nothing left to tell.
      if (!mounted.current) return;
      const payee = result.check_payee;
      onAddedRef.current?.(payee, result.existing);
      setPayees((current) => {
        if (!current) return [payee];
        return current.some((item) => item.id === payee.id) ? current : [...current, payee].sort((a, b) => a.name.localeCompare(b.name));
      });
      choose(payee, result.existing
        ? `“${payee.name}” is already a saved payee, so it was selected.`
        : `Added “${payee.name}” to saved payees.`);
    } catch (err) {
      if (!mounted.current) return;
      const problem = savedPayeeError(err, 'The payee could not be added.');
      setAddError({ message: problem.message, needsRefresh: problem.needsRefresh });
      setOpen(false);
    } finally {
      addingRef.current = false;
      setAdding(false);
    }
  };

  const pick = (option: Option | undefined) => {
    if (!option) return;
    if (option.kind === 'payee') choose(option.payee);
    else void addNew(option.name);
  };

  const onKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === 'ArrowDown') {
      event.preventDefault();
      if (!open) setOpen(true);
      // Never below zero: while the list is loading there are no options yet.
      else setActive((current) => Math.max(0, Math.min(current + 1, options.length - 1)));
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      setActive((current) => Math.max(current - 1, 0));
    } else if (event.key === 'Enter' && open && active < 0) {
      // No option is active: the chosen payee stays as it is.
      event.preventDefault();
      setOpen(false);
    } else if (event.key === 'Enter' && open && options.length > 0) {
      event.preventDefault();
      pick(options[Math.min(active, options.length - 1)]);
    } else if (event.key === 'Escape' && open) {
      event.preventDefault();
      setOpen(false);
    }
  };

  const describedBy = [
    error || addError ? `${inputId}-error` : null,
    note ? `${inputId}-note` : null,
    helperText ? `${inputId}-helper` : null,
  ].filter(Boolean).join(' ') || undefined;
  const activeOption = open && active >= 0 ? options[active] : undefined;
  const addHeld = canAddNew?.() === false;

  return (
    <div className="relative space-y-1.5">
      <label htmlFor={inputId} className={FIELD_LABEL}>{label}</label>
      <div className="relative">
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
          aria-invalid={error || addError ? 'true' : 'false'}
          aria-describedby={describedBy}
          aria-busy={adding || undefined}
          disabled={disabled || adding}
          placeholder="Search saved payees"
          value={query}
          className={controlClassName(value ? 'pr-10' : undefined, { invalid: Boolean(error || addError) })}
          onFocus={() => setOpen(true)}
          onBlur={() => {
            setOpen(false);
            // A typed name that is exactly a saved payee counts as choosing it.
            const exact = !value && (payees ?? []).find((payee) => nameKey(payee.name) === nameKey(query));
            if (exact) choose(exact);
          }}
          onKeyDown={onKeyDown}
          onChange={(event) => {
            const next = event.target.value;
            setQuery(next);
            setOpen(true);
            setNote(null);
            setAddError(null);
            if (value && nameKey(next) !== nameKey(value.name)) emit(null);
          }}
        />
        {value && (
          <Check aria-hidden="true" className="pointer-events-none absolute right-3 top-1/2 h-4 w-4 -translate-y-1/2 text-success-700" />
        )}
      </div>
      {open && (
        <ul
          id={listId}
          role="listbox"
          aria-label={`${label} options`}
          className="absolute left-0 right-0 z-30 mt-1 max-h-64 overflow-y-auto rounded-xl border border-neutral-200 bg-white p-1 shadow-lg"
        >
          {payees === null && !loadError && <li className="px-3 py-2 text-sm text-neutral-600" role="presentation">Loading saved payees…</li>}
          {loadError && (
            <li className="px-3 py-2 text-sm text-danger-700" role="presentation">{loadError}</li>
          )}
          {payees !== null && options.length === 0 && (
            <li className="px-3 py-2 text-sm text-neutral-600" role="presentation">
              {payees.length === 0 ? 'No saved payees yet.' : 'No saved payee matches.'}
            </li>
          )}
          {options.map((option, index) => (
            <li
              key={option.kind === 'payee' ? option.payee.id : 'add-new'}
              id={`${listId}-${index}`}
              role="option"
              aria-selected={index === active}
              aria-disabled={option.kind === 'add' && addHeld ? 'true' : undefined}
              // Keep focus in the field so the list doesn't close before the pick.
              onMouseDown={(event) => event.preventDefault()}
              onMouseEnter={() => setActive(index)}
              onClick={() => pick(option)}
              className={cn(
                'flex min-h-11 cursor-pointer items-center justify-between gap-3 rounded-lg px-3 py-2 text-sm',
                index === active ? 'bg-primary-50 text-primary-900' : 'text-neutral-800',
                option.kind === 'add' && addHeld && 'cursor-wait opacity-60',
              )}
            >
              {option.kind === 'payee' ? (
                <>
                  <span className="min-w-0 break-words font-medium">{option.payee.name}</span>
                  {option.payee.default_check_type && (
                    <span className="shrink-0 text-xs text-neutral-500">{paymentTypeName(option.payee.default_check_type, option.payee.name)}</span>
                  )}
                </>
              ) : (
                <span className="flex min-w-0 items-center gap-2 font-semibold text-primary-800">
                  <Plus aria-hidden="true" className="h-4 w-4 shrink-0" />
                  <span className="min-w-0 break-words">Add “{option.name}” as a new payee</span>
                </span>
              )}
            </li>
          ))}
        </ul>
      )}
      {(error || addError) && (
        <div id={`${inputId}-error`} role="alert" className="flex flex-wrap items-center gap-x-3 gap-y-1 text-sm text-danger-700">
          {/* A refused "Add new" is newer than the form's own check and says what to do next. */}
          <span>{addError?.message ?? error}</span>
          {addError?.needsRefresh && (
            <Button type="button" variant="ghost" size="sm" onClick={() => { setAddError(null); setPayees(null); void load({ recheck: !onRefresh }); onRefresh?.(); }}>
              Refresh payees
            </Button>
          )}
        </div>
      )}
      {note && !addError && (
        <p id={`${inputId}-note`} role="status" className="text-sm text-neutral-700">{note}</p>
      )}
      {helperText && <p id={`${inputId}-helper`} className="text-sm text-neutral-500">{helperText}</p>}
    </div>
  );
}
