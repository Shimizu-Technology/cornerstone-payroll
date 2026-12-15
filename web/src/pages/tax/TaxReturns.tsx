import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Link, useLocation, useNavigate, useSearchParams } from 'react-router';
import { AlertTriangle, ChevronLeft, ChevronRight, ClipboardCheck, FilePlus2, Mail, Search, Settings2, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Skeleton } from '@/components/ui/skeleton';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { TaxReturnFormDialog } from '@/components/tax/TaxReturnFormDialog';
import { TaxDialog } from '@/components/tax/TaxFormParts';
import { PersonSelect } from '@/components/tax/TaxPickers';
import { FilterChip, FilterChipDivider, FilterChipRow } from '@/components/tax/FilterChipRow';
import { useTaxStaffPeople } from '@/hooks/useTaxStaffPeople';
import {
  errorCode, formatCents, guamDueLabel, guamToday, hasUnpaidBalance, isInReviewStage, isReadyForPickupStage,
  isReturnDueWithinDays, isReturnLate, isWaitingForReviewer, JURISDICTION_LABELS, PAYMENT_STATUS_LABELS,
  resolveWorkflowStage, RETURN_TYPE_LABELS, returnListReturnKey, SIGNATURE_STATUS_LABELS, signatureComplete,
  TAX_STAGES_PATH, taxClientPath, taxReturnPath, validationMessage, writeTaxSession,
} from '@/lib/tax-practice';
import { fetchTaxReturnsUpToCap } from '@/lib/tax-returns-loader';
import { formatDate } from '@/lib/display-date';
import { cn } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  taxPracticeApi, type Paged, type TaxPaymentStatus, type TaxReturnSummary, type TaxWorkflowStage,
} from '@/services/tax-practice';

const PER_PAGE = 50;
const STATE_CHOICES: { value: StateFilter; label: string }[] = [
  { value: 'open', label: 'Open' }, { value: 'finished', label: 'Finished' }, { value: 'all', label: 'All' },
];

function positiveId(value: string | null): number | undefined {
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : undefined;
}

function oneOf<T extends string>(value: string | null, allowed: readonly T[]): T | undefined {
  return allowed.includes(value as T) ? value as T : undefined;
}

const RETURN_TYPES = Object.keys(RETURN_TYPE_LABELS);
const JURISDICTIONS = Object.keys(JURISDICTION_LABELS);
const PAYMENT_STATUSES = Object.keys(PAYMENT_STATUS_LABELS) as TaxPaymentStatus[];
const DUE_FILTERS = ['late', 'week'] as const;
const STATE_FILTERS = ['open', 'finished', 'all'] as const;
type StateFilter = typeof STATE_FILTERS[number];
const QUICK_FILTERS = ['in_review', 'ready_for_pickup'] as const;

const SIGNATURE_REFUSAL = 'signature_required_before_filing';

const inlineSelectClass = 'min-h-10 w-full min-w-[9.5rem] rounded-xl border border-neutral-300 bg-white px-2.5 py-1.5 text-sm font-medium text-neutral-900 transition-colors hover:border-neutral-400 focus:border-primary-500 focus:outline-none focus:ring-2 focus:ring-primary-200 disabled:cursor-not-allowed disabled:bg-neutral-100 disabled:opacity-60';

function returnTitle(item: TaxReturnSummary): string {
  return `${item.tax_year} ${RETURN_TYPE_LABELS[item.return_type] ?? 'Return'}${item.form_type && item.form_type !== 'general' ? ` · Form ${item.form_type}` : ''}`;
}

function StageBadge({ item }: { item: TaxReturnSummary }): ReactElement {
  return <Badge variant={item.stage?.is_terminal ? 'success' : item.stage ? 'info' : 'default'}>{item.stage?.name ?? 'No stage yet'}</Badge>;
}

function SignatureBadge({ item }: { item: TaxReturnSummary }): ReactElement | null {
  if (!item.signature_status || item.signature_status === 'not_needed') return null;
  return <Badge variant={signatureComplete(item.signature_status) ? 'success' : 'warning'}>{SIGNATURE_STATUS_LABELS[item.signature_status]}</Badge>;
}

function QuickChip({ active, danger = false, onClick, children }: {
  active: boolean;
  danger?: boolean;
  onClick: () => void;
  children: ReactElement | ReactElement[] | string;
}): ReactElement {
  return (
    <button
      type="button"
      aria-pressed={active}
      onClick={onClick}
      className={cn(
        'inline-flex min-h-11 shrink-0 items-center gap-1.5 rounded-full border px-3.5 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10 sm:pointer-coarse:min-h-11',
        active
          ? danger
            ? 'border-danger-700 bg-danger-700 text-white'
            : 'border-primary-700 bg-primary-700 text-white'
          : danger
            ? 'border-danger-300 bg-danger-50/60 text-danger-800 hover:border-danger-400 hover:bg-danger-50'
            : 'border-neutral-300 bg-white text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60',
      )}
    >
      {children}
    </button>
  );
}

export function TaxReturns(): ReactElement {
  const context = useTaxPractice();
  const navigate = useNavigate();
  const location = useLocation();
  const today = guamToday();
  const [params, setParams] = useSearchParams();
  const query = params.get('q') ?? '';
  const year = positiveId(params.get('year'));
  const stageId = positiveId(params.get('stage'));
  const returnType = oneOf(params.get('type'), RETURN_TYPES);
  const jurisdiction = oneOf(params.get('agency'), JURISDICTIONS);
  const payment = oneOf(params.get('payment'), PAYMENT_STATUSES);
  const mine = params.get('assigned') === 'me';
  const reviewMine = params.get('review') === 'me';
  const dueFilter = oneOf(params.get('due'), DUE_FILTERS);
  const rawState = oneOf(params.get('state'), STATE_FILTERS);
  const reviewerParam = params.get('reviewer') ?? '';
  const unpaidOnly = params.get('balance') === 'unpaid';
  const quickStage = oneOf(params.get('quick'), QUICK_FILTERS);
  const clientId = positiveId(params.get('client'));
  const page = positiveId(params.get('page')) ?? 1;
  const creating = params.get('new') === 'return' || params.get('new') === 'notice';
  const [searchText, setSearchText] = useState(query);
  const [result, setResult] = useState<Paged<TaxReturnSummary>>();
  const [scanCapped, setScanCapped] = useState(false);
  const [loadError, setLoadError] = useState<string>();
  const [loading, setLoading] = useState(true);
  const [attempt, setAttempt] = useState(0);
  const [stages, setStages] = useState<TaxWorkflowStage[]>([]);
  const [clientName, setClientName] = useState<{ id: number; name: string }>();
  const [savingRowId, setSavingRowId] = useState<number | null>(null);
  // Set before any await, so a double tap can't start a second save before the re-render.
  const savingRef = useRef(false);
  const [inlineError, setInlineError] = useState<{ message: string; returnId?: number }>();
  const [inlineNotice, setInlineNotice] = useState<string>();
  const [reviewPrompt, setReviewPrompt] = useState<{ item: TaxReturnSummary; stage: TaxWorkflowStage; open: boolean }>();
  const [promptReviewerId, setPromptReviewerId] = useState('');

  // Filters live in the URL, so back, reload and a shared link land on the same list (UX-05).
  const setParam = useCallback((updates: Record<string, string | null>, replace = true) => {
    setParams((current) => {
      const next = new URLSearchParams(current);
      Object.entries(updates).forEach(([key, value]) => {
        if (value === null || value === '') next.delete(key);
        else next.set(key, value);
      });
      return next;
    }, { replace });
  }, [setParams]);

  useEffect(() => { setSearchText(query); }, [query]);
  useEffect(() => {
    if (searchText.trim() === query) return;
    const timer = globalThis.setTimeout(() => setParam({ q: searchText.trim() || null, page: null }), 300);
    return () => globalThis.clearTimeout(timer);
  }, [searchText, query, setParam]);

  useEffect(() => {
    const search = new URLSearchParams(location.search);
    search.delete('new');
    const value = search.toString();
    writeTaxSession(returnListReturnKey(context), value ? `?${value}` : '');
  }, [location.search, context]);

  useEffect(() => {
    const controller = new AbortController();
    taxPracticeApi.listWorkflowStages(controller.signal)
      .then((next) => { if (!controller.signal.aborted) setStages(next); })
      .catch(() => undefined);
    return () => controller.abort();
  }, []);

  useEffect(() => {
    if (!clientId) return;
    const controller = new AbortController();
    taxPracticeApi.getClient(clientId, controller.signal)
      .then((client) => { if (!controller.signal.aborted) setClientName({ id: client.id, name: client.display_name }); })
      .catch(() => undefined);
    return () => controller.abort();
  }, [clientId]);

  const selectedStage = useMemo(() => stages.find((stage) => stage.id === stageId), [stages, stageId]);
  const effectiveState: StateFilter = rawState ?? (selectedStage?.is_terminal ? 'all' : 'open');
  const hasClientSideFilter = Boolean(reviewMine || dueFilter || reviewerParam || unpaidOnly || quickStage);
  const useClientScan = hasClientSideFilter || effectiveState !== 'all';
  const requestPage = useClientScan ? 1 : page;

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setLoadError(undefined);
    const serverFilters = {
      q: query, tax_year: year, tax_workflow_stage_id: stageId, return_type: returnType, jurisdiction, payment_status: payment,
      assigned_to_id: mine ? context.user_id : undefined, tax_client_id: clientId,
    };

    const request = useClientScan
      ? fetchTaxReturnsUpToCap(serverFilters, { signal: controller.signal }).then((batch) => ({
        paged: { items: batch.items, page: 1, perPage: batch.items.length || PER_PAGE, total: batch.total },
        capped: batch.capped,
      }))
      : taxPracticeApi.listReturns({ ...serverFilters, page: requestPage, per_page: PER_PAGE }, controller.signal).then((next) => ({
        paged: next,
        capped: false,
      }));

    request
      .then(({ paged, capped }) => {
        if (controller.signal.aborted) return;
        setResult(paged);
        setScanCapped(capped);
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        setResult(undefined);
        setScanCapped(false);
        setLoadError(error instanceof ApiError && error.status === 422
          ? 'One of the filters isn’t valid any more. Clear the filters and try again.'
          : 'Returns couldn’t be loaded. Check your connection and try again.');
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [query, year, stageId, returnType, jurisdiction, payment, mine, clientId, useClientScan, requestPage, attempt, context.user_id]);

  const staffPeople = useTaxStaffPeople(context, { seedReturns: result?.items, skipReturnsFetch: true });

  const meName = useMemo(
    () => staffPeople.find((person) => person.id === context.user_id)?.name,
    [staffPeople, context.user_id],
  );
  const otherPeople = useMemo(
    () => staffPeople.filter((person) => person.id !== context.user_id),
    [staffPeople, context.user_id],
  );

  const stagesById = useMemo(
    () => new Map(stages.map((stage) => [stage.id, stage])),
    [stages],
  );

  const visibleItems = useMemo(() => {
    const items = result?.items ?? [];
    const filteredList = items.filter((item) => {
      const stage = resolveWorkflowStage(item.stage, stagesById);
      const terminal = Boolean(stage?.is_terminal);
      if (effectiveState === 'open' && terminal) return false;
      if (effectiveState === 'finished' && !terminal) return false;
      if (reviewMine && !isWaitingForReviewer(item, context.user_id, stagesById)) return false;
      if (dueFilter === 'late' && !isReturnLate(item, today)) return false;
      if (dueFilter === 'week' && !isReturnDueWithinDays(item, 7, today)) return false;
      if (unpaidOnly && !hasUnpaidBalance(item)) return false;
      if (quickStage === 'in_review' && !isInReviewStage(stage)) return false;
      if (quickStage === 'ready_for_pickup' && !isReadyForPickupStage(stage)) return false;
      if (reviewerParam === 'me' && item.reviewed_by?.id !== context.user_id) return false;
      if (reviewerParam === 'unassigned' && item.reviewed_by?.id) return false;
      if (reviewerParam && reviewerParam !== 'me' && reviewerParam !== 'unassigned') {
        const wanted = positiveId(reviewerParam);
        if (wanted && item.reviewed_by?.id !== wanted) return false;
      }
      return true;
    });
    if (dueFilter === 'late') {
      return [...filteredList].sort((a, b) => (a.due_on ?? '').localeCompare(b.due_on ?? ''));
    }
    return filteredList;
  }, [result?.items, stagesById, effectiveState, reviewMine, dueFilter, unpaidOnly, quickStage, reviewerParam, context.user_id, today]);

  const activeStages = useMemo(() => stages.filter((stage) => stage.is_active), [stages]);

  const filtered = query !== '' || Boolean(
    year || stageId || returnType || jurisdiction || payment || mine || clientId
    || reviewMine || dueFilter || reviewerParam || unpaidOnly || quickStage
    || (rawState && rawState !== 'open'),
  );
  const pageCount = useClientScan
    ? Math.max(1, Math.ceil(visibleItems.length / PER_PAGE))
    : (result ? Math.max(1, Math.ceil(result.total / PER_PAGE)) : 1);
  const displayedItems = useMemo(() => {
    if (!useClientScan) return visibleItems;
    const start = (page - 1) * PER_PAGE;
    return visibleItems.slice(start, start + PER_PAGE);
  }, [useClientScan, visibleItems, page]);
  const pastEnd = Boolean(result && displayedItems.length === 0 && (
    useClientScan ? visibleItems.length > 0 && page > pageCount : result.total > 0 && result.items.length === 0
  ));
  const range = useMemo(() => {
    if (!result || displayedItems.length === 0) return '';
    const first = (page - 1) * PER_PAGE + 1;
    const last = first + displayedItems.length - 1;
    const totalShown = useClientScan ? visibleItems.length : result.total;
    return `${first}–${last} of ${totalShown}`;
  }, [result, displayedItems.length, page, useClientScan, visibleItems.length]);
  const years = useMemo(() => {
    const current = Number(guamToday().slice(0, 4));
    return Array.from({ length: 7 }, (_, index) => current - index);
  }, []);
  const shownClient = clientId && clientName?.id === clientId ? clientName.name : result?.items[0]?.client_display_name;

  const activeMoreCount = [year, stageId, reviewerParam, returnType, jurisdiction, payment].filter(Boolean).length;
  const clearFilters = () => {
    setSearchText('');
    setParams(new URLSearchParams(), { replace: true });
  };

  async function handleInlineStageChange(item: TaxReturnSummary, nextStageValue: string): Promise<void> {
    const nextStageId = Number(nextStageValue);
    if (!nextStageId || nextStageId === item.stage?.id || savingRef.current) return;
    const targetStage = stages.find((stage) => stage.id === nextStageId);
    // Same as Send for review on the return: with no reviewer yet, ask who first.
    if (targetStage && isInReviewStage(targetStage) && !item.reviewed_by?.id) {
      setInlineError(undefined);
      setInlineNotice(undefined);
      setPromptReviewerId('');
      setReviewPrompt({ item, stage: targetStage, open: true });
      return;
    }
    await moveReturn(item, nextStageId, targetStage);
  }

  // The prompt's text stays while the dialog fades out, so it never flashes empty.
  const closeReviewPrompt = (): void => setReviewPrompt((current) => (current ? { ...current, open: false } : current));

  async function confirmReviewPrompt(): Promise<void> {
    if (!reviewPrompt?.open || savingRef.current) return;
    await moveReturn(reviewPrompt.item, reviewPrompt.stage.id, reviewPrompt.stage, promptReviewerId ? Number(promptReviewerId) : null);
    closeReviewPrompt();
  }

  async function moveReturn(item: TaxReturnSummary, nextStageId: number, targetStage?: TaxWorkflowStage, reviewerId: number | null = null): Promise<void> {
    if (savingRef.current) return;
    savingRef.current = true;
    setSavingRowId(item.id);
    setInlineError(undefined);
    setInlineNotice(undefined);
    try {
      const saved = await taxPracticeApi.transitionReturn(item.id, nextStageId);
      const removed = Boolean(stageId && saved.stage?.id !== stageId);
      setResult((current) => {
        if (!current) return current;
        if (removed) {
          return {
            ...current,
            total: Math.max(0, current.total - 1),
            items: current.items.filter((row) => row.id !== item.id),
          };
        }
        return {
          ...current,
          items: current.items.map((row) => (row.id === item.id ? {
            ...row,
            stage: saved.stage,
            signature_status: saved.signature_status ?? row.signature_status,
            completed_at: saved.completed_at ?? row.completed_at,
          } : row)),
        };
      });
      const clientLabel = item.client_display_name ?? 'Return';
      const stageName = saved.stage?.name ?? targetStage?.name ?? 'new stage';
      if (reviewerId === null) {
        setInlineNotice(`${clientLabel} moved to ${stageName}.`);
        return;
      }
      try {
        const updated = await taxPracticeApi.updateReturn(item.id, { reviewed_by_id: reviewerId });
        if (!removed) {
          setResult((current) => (current ? {
            ...current,
            items: current.items.map((row) => (row.id === item.id ? { ...row, reviewed_by: updated.reviewed_by } : row)),
          } : current));
        }
        setInlineNotice(updated.reviewed_by?.name
          ? `Sent ${clientLabel} to ${stageName} for ${updated.reviewed_by.name}.`
          : `${clientLabel} moved to ${stageName}.`);
      } catch (error) {
        setInlineError({
          returnId: item.id,
          message: `${clientLabel} moved to ${stageName}, but the reviewer couldn’t be assigned (${validationMessage(error, 'try again')}). Open the return to pick the reviewer.`,
        });
      }
    } catch (error) {
      if (errorCode(error) === SIGNATURE_REFUSAL) {
        setInlineError({
          returnId: item.id,
          message: `${item.client_display_name ?? 'This return'} needs the taxpayer’s signature marked Signed or Waived before moving to ${targetStage?.name ?? 'that stage'}. Nothing was changed.`,
        });
      } else {
        setInlineError({
          message: `${validationMessage(error, 'The stage couldn’t be changed.')} ${item.client_display_name ?? 'The return'} stayed in ${item.stage?.name ?? 'its current stage'}.`,
        });
      }
    } finally {
      savingRef.current = false;
      setSavingRowId(null);
    }
  }

  async function handleInlinePreparerChange(item: TaxReturnSummary, nextValue: string): Promise<void> {
    const nextId = nextValue ? Number(nextValue) : null;
    if (nextId === (item.assigned_to?.id ?? null) || savingRef.current) return;
    savingRef.current = true;
    setSavingRowId(item.id);
    setInlineError(undefined);
    setInlineNotice(undefined);
    try {
      const saved = await taxPracticeApi.updateReturn(item.id, { assigned_to_id: nextId });
      setResult((current) => {
        if (!current) return current;
        return {
          ...current,
          items: current.items.map((row) => (row.id === item.id ? { ...row, assigned_to: saved.assigned_to } : row)),
        };
      });
      setInlineNotice(saved.assigned_to?.name
        ? `${item.client_display_name ?? 'Return'} assigned to ${saved.assigned_to.name}.`
        : `${item.client_display_name ?? 'Return'} unassigned.`);
    } catch (error) {
      setInlineError({
        message: `${validationMessage(error, 'Preparer couldn’t be updated.')} Nothing was changed.`,
      });
    } finally {
      savingRef.current = false;
      setSavingRowId(null);
    }
  }

  const hiddenFinishedCount = useMemo(() => {
    if (!result || effectiveState !== 'open') return 0;
    return result.items.filter((item) => item.stage?.is_terminal).length;
  }, [result, effectiveState]);

  return (
    <div className="mx-auto max-w-7xl space-y-5">
      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Returns</h1>
          <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">
            Every tax return and notice response in your practice, with where it stands and what’s owed. All dates and times are Guam time.
          </p>
        </div>
        <div className="flex flex-col-reverse gap-2 sm:flex-row">
          <Button type="button" variant="outline" onClick={() => setParam({ new: 'notice' }, false)}>
            <Mail aria-hidden="true" className="mr-2 h-4 w-4" />New notice response
          </Button>
          <Button type="button" onClick={() => setParam({ new: 'return' }, false)}>
            <FilePlus2 aria-hidden="true" className="mr-2 h-4 w-4" />New return
          </Button>
        </div>
      </div>

      {clientId && (
        <Alert tone="info" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
          <span>
            Showing returns for{' '}
            <Link to={taxClientPath(clientId, 'returns')} className="font-semibold text-primary-800 underline underline-offset-4">{shownClient ?? 'one client'}</Link>.
          </span>
          <Button type="button" variant="outline" onClick={() => setParam({ client: null, page: null })}>Show every client</Button>
        </Alert>
      )}

      <div className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-3 sm:p-4">
        <div className="relative">
          <Search aria-hidden="true" className="pointer-events-none absolute left-3.5 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" />
          <Input aria-label="Search returns" type="search" placeholder="Search by client, form or notice number" className="pl-10" value={searchText} onChange={(event) => setSearchText(event.target.value)} />
        </div>

        <FilterChipRow
          ariaLabel="Quick return filters"
          activeMoreCount={activeMoreCount}
          moreFilters={(
            <>
              <div className="grid min-w-0 grid-cols-2 gap-3 sm:contents">
                <div className="min-w-0 sm:w-36">
                  <Select label="Tax year" value={year ? String(year) : ''} onChange={(event) => setParam({ year: event.target.value || null, page: null })}>
                    <option value="">All years</option>
                    {years.map((value) => <option key={value} value={value}>{value}</option>)}
                  </Select>
                </div>
                <div className="min-w-0 sm:w-48">
                  <Select label="Stage" value={stageId ? String(stageId) : ''} onChange={(event) => setParam({ stage: event.target.value || null, quick: null, page: null })}>
                    <option value="">All stages</option>
                    {stages.map((stage) => <option key={stage.id} value={stage.id}>{stage.name}{stage.is_active ? '' : ' (turned off)'}</option>)}
                  </Select>
                </div>
                <div className="min-w-0 sm:w-48">
                  <Select label="Reviewer" value={reviewerParam} onChange={(event) => setParam({ reviewer: event.target.value || null, page: null })}>
                    <option value="">Any reviewer</option>
                    <option value="me">{meName ? `${meName} (Me)` : 'Me'}</option>
                    <option value="unassigned">Unassigned</option>
                    {otherPeople.map((person) => <option key={person.id} value={String(person.id)}>{person.name}</option>)}
                  </Select>
                </div>
                <div className="min-w-0 sm:w-44">
                  <Select label="Type" value={returnType ?? ''} onChange={(event) => setParam({ type: event.target.value || null, page: null })}>
                    <option value="">All types</option>
                    {RETURN_TYPES.map((value) => <option key={value} value={value}>{RETURN_TYPE_LABELS[value]}</option>)}
                  </Select>
                </div>
                <div className="min-w-0 sm:w-44">
                  <Select label="Agency" value={jurisdiction ?? ''} onChange={(event) => setParam({ agency: event.target.value || null, page: null })}>
                    <option value="">All agencies</option>
                    {JURISDICTIONS.map((value) => <option key={value} value={value}>{JURISDICTION_LABELS[value]}</option>)}
                  </Select>
                </div>
                <div className="min-w-0 sm:w-44">
                  <Select label="Payment" value={payment ?? ''} onChange={(event) => setParam({ payment: event.target.value || null, page: null })}>
                    <option value="">Any payment</option>
                    {PAYMENT_STATUSES.map((value) => <option key={value} value={value}>{PAYMENT_STATUS_LABELS[value]}</option>)}
                  </Select>
                </div>
              </div>
              <Link to={TAX_STAGES_PATH} className="inline-flex min-h-11 items-center justify-center gap-2 self-start rounded-full px-4 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10 sm:self-end">
                <Settings2 aria-hidden="true" className="h-4 w-4" />How stages work
              </Link>
            </>
          )}
        >
          {STATE_CHOICES.map((choice) => (
            <FilterChip
              key={choice.value}
              label={choice.label}
              active={effectiveState === choice.value}
              onClick={() => setParam({ state: choice.value === 'open' ? null : choice.value, page: null })}
            />
          ))}
          <FilterChipDivider />
          <QuickChip
            active={reviewMine}
            onClick={() => setParam({ review: reviewMine ? null : 'me', page: null })}
          >
            <ClipboardCheck aria-hidden="true" className="h-4 w-4" />
            <span>Waiting for my review</span>
          </QuickChip>
          <QuickChip
            active={dueFilter === 'late'}
            danger
            onClick={() => setParam({ due: dueFilter === 'late' ? null : 'late', page: null })}
          >
            <AlertTriangle aria-hidden="true" className="h-4 w-4" />
            <span>Late</span>
          </QuickChip>
          <FilterChip label="Assigned to me" active={mine} onClick={() => setParam({ assigned: mine ? null : 'me', page: null })} />
          {dueFilter === 'week' && (
            <QuickChip active onClick={() => setParam({ due: null, page: null })}>
              <span>Due in 7 days</span>
              <X aria-hidden="true" className="h-3.5 w-3.5" />
            </QuickChip>
          )}
          {unpaidOnly && (
            <QuickChip active onClick={() => setParam({ balance: null, page: null })}>
              <span>Unpaid balance</span>
              <X aria-hidden="true" className="h-3.5 w-3.5" />
            </QuickChip>
          )}
          {quickStage && (
            <QuickChip active onClick={() => setParam({ quick: null, page: null })}>
              <span>{quickStage === 'in_review' ? 'In review' : 'Ready for pickup'}</span>
              <X aria-hidden="true" className="h-3.5 w-3.5" />
            </QuickChip>
          )}
          {filtered && (
            <button type="button" onClick={clearFilters} className="inline-flex min-h-11 shrink-0 items-center gap-1 whitespace-nowrap rounded-full px-3 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10">
              <X aria-hidden="true" className="h-4 w-4" />Clear filters
            </button>
          )}
        </FilterChipRow>
      </div>

      <div aria-live="polite" className="space-y-2">
        {inlineError && (
          <Alert tone="error" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
            <span>{inlineError.message}</span>
            <span className="flex items-center gap-2">
              {inlineError.returnId && (
                <Link to={taxReturnPath(inlineError.returnId)} className="inline-flex min-h-10 items-center rounded-full border border-danger-300 bg-white px-3.5 text-sm font-semibold text-danger-800 hover:bg-danger-50">
                  Open return
                </Link>
              )}
              <Button type="button" variant="ghost" onClick={() => setInlineError(undefined)}>Dismiss</Button>
            </span>
          </Alert>
        )}
        {inlineNotice && <Alert tone="success" role="status">{inlineNotice}</Alert>}
      </div>

      <div aria-live="polite" className="sr-only">{!loading && result ? `${visibleItems.length} returns` : ''}</div>

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <span className="flex flex-col gap-2 sm:flex-row">
            {filtered && <Button type="button" variant="ghost" onClick={clearFilters}>Clear filters</Button>}
            <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
          </span>
        </Alert>
      ) : loading && !result ? (
        <div className="space-y-2" role="status" aria-label="Loading returns">
          {[0, 1, 2, 3].map((row) => <Skeleton key={row} className="h-14 w-full rounded-xl" />)}
        </div>
      ) : result && displayedItems.length === 0 ? (
        <div className="space-y-3">
          <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
            {pastEnd ? (
              <>
                <h2 className="text-base font-bold text-neutral-950">This page is past the end of the list</h2>
                <Button type="button" variant="outline" className="mt-4" onClick={() => setParam({ page: null })}>Back to page 1</Button>
              </>
            ) : hiddenFinishedCount > 0 && !filtered ? (
              <>
                <h2 className="text-base font-bold text-neutral-950">No open returns right now</h2>
                <p className="mt-1 text-sm text-neutral-600">
                  {hiddenFinishedCount === 1 ? '1 finished return is hidden.' : `${hiddenFinishedCount} finished returns are hidden.`} Switch to Finished or All to view them.
                </p>
                <Button type="button" variant="outline" className="mt-4" onClick={() => setParam({ state: 'all' })}>Show all returns</Button>
              </>
            ) : filtered ? (
              <>
                <h2 className="text-base font-bold text-neutral-950">No returns match</h2>
                <p className="mt-1 text-sm text-neutral-600">
                  {scanCapped
                    ? `Checked the newest ${result.items.length} of ${result.total} returns. Narrow the tax year or search to check older returns, or clear the filters.`
                    : 'Try another search, or clear the filters.'}
                </p>
                <Button type="button" variant="outline" className="mt-4" onClick={clearFilters}>Clear filters</Button>
              </>
            ) : (
              <>
                <h2 className="text-base font-bold text-neutral-950">No returns yet</h2>
                <p className="mt-1 text-sm text-neutral-600">Create a return or a notice response for one of your clients.</p>
                <Button type="button" className="mt-4" onClick={() => setParam({ new: 'return' }, false)}>
                  <FilePlus2 aria-hidden="true" className="mr-2 h-4 w-4" />New return
                </Button>
              </>
            )}
          </div>
          {pageCount > 1 && (
            <nav aria-label="Return pages" className="flex items-center justify-end gap-2 text-sm text-neutral-600">
              <Button type="button" variant="outline" disabled={page <= 1} onClick={() => setParam({ page: page - 1 > 1 ? String(page - 1) : null }, false)} aria-label="Previous page">
                <ChevronLeft aria-hidden="true" className="h-4 w-4" />
              </Button>
              <Button type="button" variant="outline" disabled={page >= pageCount} onClick={() => setParam({ page: String(page + 1) }, false)} aria-label="Next page">
                <ChevronRight aria-hidden="true" className="h-4 w-4" />
              </Button>
            </nav>
          )}
        </div>
      ) : result ? (
        <div className={loading ? 'opacity-60 transition-opacity motion-reduce:transition-none' : undefined} aria-busy={loading || undefined}>
          {scanCapped && (
            <p className="mb-3 rounded-xl border border-neutral-200 bg-neutral-50 px-3.5 py-2 text-xs text-neutral-700">
              Checked the newest {result.items.length} of {result.total} returns. Choose a tax year or search to check older returns.
            </p>
          )}
          <ul className="space-y-2 sm:hidden" aria-label="Returns">
            {displayedItems.map((item) => {
              const late = isReturnLate(item, today);
              return (
                <li key={item.id}>
                  <Link to={taxReturnPath(item.id)} className="block rounded-2xl border border-neutral-200 bg-white p-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                    <span className="flex items-start justify-between gap-3">
                      <span className="min-w-0">
                        <span className="block truncate font-semibold text-neutral-950">{item.client_display_name ?? 'Tax client'}</span>
                        <span className="block truncate text-sm text-neutral-700">{returnTitle(item)}</span>
                      </span>
                      <StageBadge item={item} />
                    </span>
                    <span className="mt-2 flex flex-wrap items-center gap-2 text-sm text-neutral-600">
                      <span>Due {guamDueLabel(item.due_on)}</span>
                      {late && <Badge variant="danger">Late</Badge>}
                    </span>
                    <span className="mt-2 flex flex-wrap gap-x-2 text-sm text-neutral-600" data-testid="return-card-people">
                      <span className="min-w-0 wrap-anywhere">Preparer: <span className="font-medium text-neutral-800">{item.assigned_to?.name ?? 'Nobody yet'}</span></span>
                      {' '}<span aria-hidden="true">·</span>{' '}
                      <span className="min-w-0 wrap-anywhere">Reviewer: <span className="font-medium text-neutral-800">{item.reviewed_by?.name ?? 'Nobody yet'}</span></span>
                    </span>
                    <span className="mt-2 flex flex-wrap gap-1.5">
                      <SignatureBadge item={item} />
                      {item.payment_status && <Badge variant={item.payment_status === 'paid' || item.payment_status === 'waived' ? 'success' : 'outline'}>{PAYMENT_STATUS_LABELS[item.payment_status]}</Badge>}
                    </span>
                  </Link>
                </li>
              );
            })}
          </ul>
          <div className="hidden overflow-hidden rounded-2xl border border-neutral-200 bg-white sm:block">
            <Table stickyHeader containerClassName="max-h-[calc(100dvh-22rem)] min-h-64" aria-label="Returns">
              <TableHeader>
                <TableRow>
                  <TableHead stickyLeft className="z-30 min-w-56 bg-neutral-50">Client and return</TableHead>
                  <TableHead className="min-w-44 bg-neutral-50">Stage</TableHead>
                  <TableHead className="whitespace-nowrap bg-neutral-50">Due</TableHead>
                  <TableHead className="min-w-44 bg-neutral-50">Preparer</TableHead>
                  <TableHead className="bg-neutral-50">Reviewer</TableHead>
                  <TableHead className="bg-neutral-50">Agency</TableHead>
                  <TableHead className="bg-neutral-50">Signature</TableHead>
                  <TableHead className="bg-neutral-50">Payment</TableHead>
                  <TableHead className="whitespace-nowrap bg-neutral-50 text-right">Balance due</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody className="bg-white">
                {displayedItems.map((item) => {
                  const late = isReturnLate(item, today);
                  const anyRowBusy = savingRowId !== null;
                  const stageMissingFromActive = Boolean(item.stage && !activeStages.some((stage) => stage.id === item.stage?.id));
                  const preparerOptions = [
                    ...(item.assigned_to?.id && item.assigned_to.id !== context.user_id && !otherPeople.some((person) => person.id === item.assigned_to?.id)
                      ? [item.assigned_to]
                      : []),
                    ...otherPeople,
                  ];
                  return (
                    <TableRow key={item.id} className="bg-white">
                      <TableCell stickyLeft className="bg-white py-3">
                        <Link to={taxReturnPath(item.id)} className="block min-h-10 rounded focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                          <span className="block max-w-[16rem] truncate font-semibold text-primary-800 underline-offset-4 hover:underline">{item.client_display_name ?? 'Tax client'}</span>
                          <span className="block max-w-[16rem] truncate text-xs text-neutral-600">{returnTitle(item)}</span>
                        </Link>
                      </TableCell>
                      <TableCell className="py-2.5">
                        {activeStages.length > 0 ? (
                          <select
                            aria-label={`Stage for ${item.client_display_name ?? 'Tax client'} ${item.tax_year}`}
                            className={inlineSelectClass}
                            value={item.stage ? String(item.stage.id) : ''}
                            disabled={anyRowBusy}
                            onChange={(event) => { void handleInlineStageChange(item, event.target.value); }}
                          >
                            {!item.stage && <option value="">No stage yet</option>}
                            {stageMissingFromActive && item.stage && (
                              <option value={item.stage.id}>{item.stage.name}</option>
                            )}
                            {activeStages.map((stage) => (
                              <option key={stage.id} value={stage.id}>{stage.name}</option>
                            ))}
                          </select>
                        ) : (
                          <StageBadge item={item} />
                        )}
                      </TableCell>
                      <TableCell className="whitespace-nowrap py-3 text-neutral-700">
                        <span className="inline-flex items-center gap-1.5">
                          <span className={late ? 'font-semibold text-danger-700' : undefined}>{item.due_on ? formatDate(item.due_on) : '—'}</span>
                          {late && <Badge variant="danger">Late</Badge>}
                        </span>
                      </TableCell>
                      <TableCell className="py-2.5">
                        <select
                          aria-label={`Preparer for ${item.client_display_name ?? 'Tax client'} ${item.tax_year}`}
                          className={inlineSelectClass}
                          value={item.assigned_to?.id ? String(item.assigned_to.id) : ''}
                          disabled={anyRowBusy}
                          onChange={(event) => { void handleInlinePreparerChange(item, event.target.value); }}
                        >
                          <option value="">Nobody yet</option>
                          <option value={context.user_id}>{meName ? `${meName} (Me)` : 'Me'}</option>
                          {preparerOptions.map((person) => (
                            <option key={person.id} value={person.id ?? ''}>{person.name}</option>
                          ))}
                        </select>
                      </TableCell>
                      <TableCell className="whitespace-nowrap py-3 text-neutral-700">{item.reviewed_by?.name ?? '—'}</TableCell>
                      <TableCell className="whitespace-nowrap py-3 text-neutral-700">{JURISDICTION_LABELS[item.jurisdiction] ?? 'Agency'}</TableCell>
                      <TableCell className="py-3"><SignatureBadge item={item} /></TableCell>
                      <TableCell className="whitespace-nowrap py-3 text-neutral-700">{item.payment_status ? PAYMENT_STATUS_LABELS[item.payment_status] : '—'}</TableCell>
                      <TableCell className="whitespace-nowrap py-3 text-right tabular-nums text-neutral-900">{formatCents(item.balance_due_cents)}</TableCell>
                    </TableRow>
                  );
                })}
              </TableBody>
            </Table>
          </div>
          <nav aria-label="Return pages" className="mt-3 flex flex-wrap items-center justify-between gap-3 text-sm text-neutral-600">
            <span>
              {range}
              {hiddenFinishedCount > 0 && (
                <> · <button type="button" onClick={() => setParam({ state: 'all' })} className="font-semibold text-primary-800 underline underline-offset-4">Show {hiddenFinishedCount} finished</button></>
              )}
            </span>
            {pageCount > 1 && (
              <span className="flex gap-2">
                <Button type="button" variant="outline" disabled={page <= 1} onClick={() => setParam({ page: page - 1 > 1 ? String(page - 1) : null }, false)} aria-label="Previous page">
                  <ChevronLeft aria-hidden="true" className="h-4 w-4" />
                </Button>
                <Button type="button" variant="outline" disabled={page >= pageCount} onClick={() => setParam({ page: String(page + 1) }, false)} aria-label="Next page">
                  <ChevronRight aria-hidden="true" className="h-4 w-4" />
                </Button>
              </span>
            )}
          </nav>
        </div>
      ) : null}

      <TaxReturnFormDialog
        open={creating}
        stages={stages}
        people={staffPeople}
        startAsNotice={params.get('new') === 'notice'}
        clientId={clientId ?? null}
        clientName={clientId && clientName?.id === clientId ? clientName.name : undefined}
        onClose={() => setParam({ new: null })}
        onSaved={(saved) => navigate(taxReturnPath(saved.id), { replace: true })}
      />

      <TaxDialog
        open={Boolean(reviewPrompt?.open)}
        onOpenChange={(open) => { if (!open) closeReviewPrompt(); }}
        busy={savingRowId !== null}
        title="Who should review this return?"
        description={reviewPrompt
          ? `${reviewPrompt.item.client_display_name ?? 'This return'} (${returnTitle(reviewPrompt.item)}) is moving to ${reviewPrompt.stage.name}. Choose a reviewer, or send it now and pick one later.`
          : undefined}
        footer={(
          <>
            <Button type="button" variant="ghost" disabled={savingRowId !== null} onClick={closeReviewPrompt}>Cancel</Button>
            <Button type="button" loading={savingRowId !== null} onClick={() => { void confirmReviewPrompt(); }}>
              Send to {reviewPrompt?.stage.name ?? 'review'}
            </Button>
          </>
        )}
      >
        {reviewPrompt && (
          <PersonSelect
            label="Reviewer (optional)"
            value={promptReviewerId}
            people={staffPeople}
            userId={context.user_id}
            disabled={savingRowId !== null}
            onChange={setPromptReviewerId}
          />
        )}
      </TaxDialog>
    </div>
  );
}
