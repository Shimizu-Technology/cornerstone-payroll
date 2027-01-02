import { useCallback, useEffect, useId, useRef, useState, type FormEvent, type RefObject } from 'react';
import { AlertTriangle, CheckCircle2, Clock, Info } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { payrollTimeRecovery } from '@/lib/payrollTimeHold';
import { apiErrorCode } from '@/lib/api-error-code';
import { formatDate, formatDateRange, formatGuamDate } from '@/lib/utils';
import {
  ALREADY_LATE,
  CONFIRM_SUCCESS,
  CONFIRMED_RUN_CHANGED_BODY,
  HOLD_SECTION_ID,
  NOTHING_LEFT_TO_CONFIRM,
  OWED_NEXT_STEP,
  REVIEW_TIME_ACTION,
  SOURCE_HOLD_BODY,
  SOURCE_HOLD_TITLE,
  UNCONFIRMED_NEXT_STEP_ADMIN,
  UNCONFIRMED_NEXT_STEP_OTHERS,
  VOIDED_NOTHING_TO_CONFIRM,
  payrollSourceHoldCode,
} from '@/lib/payrollSourceHold';
import { PayrollTimeConfirmDialog } from './PayrollTimeConfirmDialog';
import { PAYROLL_SOURCE_FRESHNESS_EVENT } from '@/lib/payroll-source-freshness-event';
import { payPeriodsApi } from '@/services/api';
import type {
  PayPeriod,
  PayrollCorrectionAwaitingDelivery,
  PayrollLateCorrectionDisposition,
  PayrollLateCorrectionTarget,
  PayrollSourceChange,
  PayrollSourceFreshness,
} from '@/types';

type Props = {
  payPeriod: Pick<PayPeriod, 'id' | 'company_id' | 'status' | 'updated_at' | 'payroll_review' | 'correction_status'>;
  // Approving or linking a late-correction plan needs admin authority on a writable client.
  canApprovePlan: boolean;
  // Confirming which time a committed payroll already paid (W-F): an
  // Organization Admin on a writable client. Others are told who can.
  canConfirmTime?: boolean;
  placement: 'work' | 'release';
  // Bumped by the pay run page so the Payroll and Checks tabs reload together.
  refreshKey?: number;
  watchRelease?: boolean;
  onReleaseChanged?: () => void;
  onChanged?: () => void;
  onFreshness?: (freshness: PayrollSourceFreshness) => void;
};

type PayingPath = PayrollLateCorrectionDisposition['paying_path'];

const CHANGE_WORDS: Record<PayrollSourceChange['change'], string> = { added: 'added', changed: 'changed', removed: 'removed' };
const CHANGE_LIMIT = 5;
const PLAN_CHANGED_AGAIN = 'Time changed again while you were reviewing, so no plan was saved. Look over the changes above, then approve the plan.';
const LINK_LATER_HINT: Record<PayingPath, string> = {
  next_regular_payroll: 'No later regular payroll exists yet. Once it is created, link it here before you commit it.',
  corrective_paycheck: 'Issue the corrective paycheck for this payroll first, then link it here.',
};
const CONNECTED_STATUS: Record<string, string> = {
  pending: 'Not yet confirmed by time tracking.',
  error: 'Time tracking has not confirmed it. Retry the delivery from the time-tracking correction.',
};

function describeChange(change: PayrollSourceChange) {
  const who = change.kind === 'workweek' ? 'Company workweek' : change.employee_name ?? 'A worker';
  const when = change.work_date ? formatDate(change.work_date) : 'an unknown day';
  return `${who} · ${when} · ${change.label} ${CHANGE_WORDS[change.change]}`;
}

function targetLabel(target: PayrollLateCorrectionTarget) {
  const pays = target.pay_date ? `pays ${formatDate(target.pay_date)}` : 'no pay date yet';
  if (target.paying_path === 'corrective_paycheck') return `Corrective paycheck · ${pays}`;
  const span = target.start_date && target.end_date ? formatDateRange(target.start_date, target.end_date) : 'Later';
  return `${span} payroll · ${pays}`;
}

function targetStatus(target: PayrollLateCorrectionTarget | null | undefined) {
  if (!target) return 'No paying payroll is linked yet.';
  if (target.voided) return `${targetLabel(target)} was voided, so it pays nothing. Link another payroll.`;
  if (target.committed) return `Paid by ${targetLabel(target)}.`;
  return `Paid when ${targetLabel(target)} is committed. Include the change in that payroll before you commit it.`;
}

// Targets for a path that pay on time. An overdue plan can still be paid late.
function eligibleTargets(freshness: PayrollSourceFreshness, path: PayingPath, deliverBy: string, allowLate = false) {
  return (freshness.eligible_target_pay_periods ?? []).filter((target) =>
    target.paying_path === path && (allowLate || !target.pay_date || !deliverBy || target.pay_date <= deliverBy));
}

export function PayRunSourceFreshness({ payPeriod, canApprovePlan, canConfirmTime = false, placement, refreshKey = 0,
  watchRelease = false, onReleaseChanged, onChanged, onFreshness }: Props) {
  const [freshness, setFreshness] = useState<PayrollSourceFreshness | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState('');
  const [focusStatus, setFocusStatus] = useState(false);
  const [confirmOpen, setConfirmOpen] = useState(false);
  // What the admin just did: shown while the run is still in the state it left.
  const [justConfirmed, setJustConfirmed] = useState<'paid' | 'owed' | null>(null);
  // The confirm window closed because there was nothing left to confirm.
  const [nothingLeft, setNothingLeft] = useState(false);
  const statusRef = useRef<HTMLDivElement>(null);
  const requestRef = useRef(0);
  const newestLoad = useRef<Promise<boolean> | null>(null);
  const lastRelease = useRef<{ scope: string; held: boolean } | null>(null);
  const headingId = useId();
  const committed = payPeriod.status === 'committed';
  // Payment release only exists once payroll is committed.
  const hidden = placement === 'release' && !committed;

  // Resolves true once the newest answer is on screen. A load that a newer
  // one overtook waits for that one, and gives its result.
  const fetchNewest = useCallback(async (background: boolean): Promise<boolean | 'overtaken'> => {
    const request = ++requestRef.current;
    if (!background) setLoading(true);
    try {
      const response = await payPeriodsApi.sourceFreshness(payPeriod.id, payPeriod.company_id ?? undefined);
      if (request !== requestRef.current) return 'overtaken';
      const next = response.source_freshness;
      if (onReleaseChanged) {
        const scope = `${payPeriod.company_id}:${payPeriod.id}`;
        const held = next.applies && next.release_allowed === false;
        const previous = lastRelease.current;
        lastRelease.current = { scope, held };
        if (previous?.scope === scope && previous.held !== held) onReleaseChanged();
      }
      setFreshness(next);
      onFreshness?.(next);
      setLoadError('');
      return true;
    } catch (err) {
      if (request !== requestRef.current) return 'overtaken';
      if (!background) setLoadError(err instanceof Error ? err.message : 'Could not check time changes for this payroll.');
      return false;
    } finally {
      if (request === requestRef.current) setLoading(false);
    }
  }, [payPeriod.id, payPeriod.company_id, onFreshness, onReleaseChanged]);
  const load = useCallback((background = false): Promise<boolean> => {
    const mine: Promise<boolean> = fetchNewest(background).then((result) => {
      if (result !== 'overtaken') return result;
      // Nothing newer is loading only when this page moved on or closed.
      return newestLoad.current && newestLoad.current !== mine ? newestLoad.current : false;
    });
    newestLoad.current = mine;
    return mine;
  }, [fetchNewest]);

  // The client's answer is part of the check, and doesn't change the pay period's own updated_at.
  const review = payPeriod.payroll_review;
  useEffect(() => {
    if (!hidden) void load();
    return () => { requestRef.current += 1; };
  }, [load, hidden, payPeriod.status, payPeriod.updated_at, review?.id, review?.status, refreshKey]);

  // A refused commit or payment release elsewhere on the page means the
  // time check may have changed; reload so this panel never stays green.
  useEffect(() => {
    if (hidden) return undefined;
    const reload = () => { void load(); };
    window.addEventListener(PAYROLL_SOURCE_FRESHNESS_EVENT, reload);
    return () => window.removeEventListener(PAYROLL_SOURCE_FRESHNESS_EVENT, reload);
  }, [load, hidden]);

  // While this list is visible and held, another session can clear payment.
  // Poll the time check only. Reload the payment rows when its decision changes.
  const held = freshness?.applies && freshness.release_allowed === false;
  useEffect(() => {
    if (!watchRelease || hidden || !held || loading || confirmOpen) return;
    let inFlight = false;
    const check = async () => {
      if (document.hidden || inFlight) return;
      inFlight = true;
      try { await load(true); }
      finally { inFlight = false; }
    };
    window.addEventListener('focus', check);
    document.addEventListener('visibilitychange', check);
    const timer = window.setInterval(check, 15_000);
    return () => {
      window.removeEventListener('focus', check);
      document.removeEventListener('visibilitychange', check);
      window.clearInterval(timer);
    };
  }, [watchRelease, hidden, held, loading, confirmOpen, load]);

  // The hours loaded again and there is nothing left to confirm (voided,
  // confirmed by someone else, or the time was taken off): close the window
  // here, or it would open by itself if the hold came back.
  const confirmable = Boolean(freshness?.applies && freshness.confirm_allowed && canConfirmTime);
  useEffect(() => {
    if (!confirmOpen || !freshness || confirmable) return;
    setConfirmOpen(false);
    setNothingLeft(true);
    setFocusStatus(true);
  }, [confirmOpen, freshness, confirmable]);

  useEffect(() => {
    if (!focusStatus) return;
    statusRef.current?.focus();
    setFocusStatus(false);
  }, [focusStatus, freshness]);

  if (hidden) return null;
  const retry = () => { void load(); };
  if (!freshness) {
    if (loadError) return <LoadError message={loadError} onRetry={retry} retrying={loading} />;
    return (
      <p role="status" className="flex items-center gap-2 text-sm text-neutral-700">
        <Clock className="h-4 w-4" aria-hidden="true" />
        Checking time changes…
      </p>
    );
  }

  const awaiting = freshness.accepted_corrections_awaiting_delivery ?? [];
  if (!freshness.applies && awaiting.length === 0) {
    if (loadError) return <LoadError message={loadError} onRetry={retry} retrying={loading} />;
    return nothingLeft ? <Ready statusRef={statusRef}>{NOTHING_LEFT_TO_CONFIRM}</Ready> : null;
  }

  const changed = (next: PayrollSourceFreshness) => {
    if (onReleaseChanged) {
      lastRelease.current = {
        scope: `${payPeriod.company_id}:${payPeriod.id}`, held: next.applies && next.release_allowed === false,
      };
    }
    setFreshness(next);
    onFreshness?.(next);
    setFocusStatus(true);
    onChanged?.();
  };
  const dispositions = (freshness.dispositions ?? []).filter((row) => !row.superseded);
  const confirmedNote = justConfirmed === 'paid' && freshness.state === 'confirmed' ? CONFIRM_SUCCESS
    : justConfirmed === 'owed' && freshness.state === 'stale' ? OWED_NEXT_STEP : '';

  return (
    <section id={placement === 'work' ? HOLD_SECTION_ID : undefined} tabIndex={-1} aria-labelledby={headingId} className="scroll-mt-16 space-y-3">
      <h2 id={headingId} className="sr-only">
        {placement === 'release' ? 'Time check before payment release' : 'Time check for approval and commit'}
      </h2>
      {loadError && <LoadError message={loadError} onRetry={retry} retrying={loading} />}
      {freshness.applies && (
        <div ref={statusRef} tabIndex={-1} className="space-y-3 rounded-xl outline-none focus-visible:ring-2 focus-visible:ring-primary-500">
          {confirmedNote && (
            <p role="status" className="flex items-start gap-2 rounded-xl border border-success-200 bg-success-50 p-3 text-sm text-success-900">
              <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
              <span className="min-w-0 break-words">{confirmedNote}</span>
            </p>
          )}
          {!(confirmedNote && freshness.state === 'confirmed') && (
            <FreshnessStatus freshness={freshness} committed={committed} placement={placement} canConfirmTime={canConfirmTime}
              voided={payPeriod.correction_status === 'voided'} onReviewTime={() => setConfirmOpen(true)} />
          )}
          {freshness.confirmation && <ConfirmationRecord confirmation={freshness.confirmation} />}
        </div>
      )}
      {confirmable && (
        <PayrollTimeConfirmDialog open={confirmOpen} payPeriodId={payPeriod.id} freshness={freshness} onOpenChange={setConfirmOpen}
          onReload={() => load(true)}
          onLeave={() => {
            // Confirmed by someone else, or voided: show that, and let the page
            // reload the payroll and the other tab's time check too.
            setConfirmOpen(false);
            setNothingLeft(true);
            setFocusStatus(true);
            onChanged?.();
            retry();
          }}
          onConfirmed={(next, owed) => {
            setConfirmOpen(false);
            changed(next);
            setJustConfirmed(owed ? 'owed' : 'paid');
          }} />
      )}
      {freshness.applies && freshness.state === 'stale' && freshness.code === 'payroll_source_changed' && (
        <StalePanel freshness={freshness} committed={committed} canApprovePlan={canApprovePlan} payPeriod={payPeriod}
          onRecorded={changed} onConflict={retry} />
      )}
      {freshness.applies && <PaidPlans dispositions={dispositions} />}
      {awaiting.length > 0 && (
        <AwaitingDelivery freshness={freshness} awaiting={awaiting} dispositions={dispositions} canApprovePlan={canApprovePlan}
          payPeriod={payPeriod} onLinked={changed} />
      )}
    </section>
  );
}

function LoadError({ message, onRetry, retrying }: { message: string; onRetry: () => void; retrying: boolean }) {
  return (
    <div role="alert" className="flex flex-wrap items-center gap-3 rounded-xl border border-danger-200 bg-danger-50 p-4 text-sm text-danger-800">
      <p className="min-w-0 flex-1 break-words">{message}</p>
      <Button type="button" variant="outline" className="min-h-11" onClick={onRetry} loading={retrying} loadingLabel="Checking time changes">
        Retry
      </Button>
    </div>
  );
}

function ConfirmationRecord({ confirmation }: { confirmation: NonNullable<PayrollSourceFreshness['confirmation']> }) {
  return (
    <p className="flex items-start gap-2 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-800">
      <Info className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
      <span className="min-w-0 break-words">
        Time confirmed by {confirmation.confirmed_by_name ?? 'an Organization Admin'} on {formatGuamDate(confirmation.confirmed_at)}. Reason: {confirmation.reason}
      </span>
    </p>
  );
}

function Ready({ statusRef, children }: { statusRef: RefObject<HTMLDivElement | null>; children: string }) {
  return (
    <div ref={statusRef} tabIndex={-1} className="rounded-xl outline-none focus-visible:ring-2 focus-visible:ring-primary-500">
      <p role="status" className="flex items-start gap-2 rounded-xl border border-success-200 bg-success-50 p-3 text-sm text-success-900">
        <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
        <span className="min-w-0 break-words">{children}</span>
      </p>
    </div>
  );
}

// The W-F holds an admin's review clears, or support does (section 4).
function SourceHold({ freshness, canConfirmTime, onReviewTime }: {
  freshness: PayrollSourceFreshness;
  canConfirmTime: boolean;
  onReviewTime: () => void;
}) {
  const code = payrollSourceHoldCode(freshness.message, freshness.code);
  if (!code) return null;
  const unconfirmed = code === 'payroll_source_unconfirmed';
  return (
    <div role="alert" className="rounded-xl border border-danger-200 bg-danger-50 p-4 text-sm text-danger-900">
      <p className="flex items-center gap-2 font-semibold">
        <AlertTriangle className="h-4 w-4 shrink-0" aria-hidden="true" />
        {SOURCE_HOLD_TITLE}
      </p>
      <p className="mt-1 break-words">{SOURCE_HOLD_BODY[code]}</p>
      {unconfirmed && (
        <>
          <p className="mt-2 break-words">{canConfirmTime && freshness.confirm_allowed ? UNCONFIRMED_NEXT_STEP_ADMIN : UNCONFIRMED_NEXT_STEP_OTHERS}</p>
          {canConfirmTime && freshness.confirm_allowed && (
            <Button type="button" className="mt-3 min-h-11" onClick={onReviewTime}>{REVIEW_TIME_ACTION}</Button>
          )}
        </>
      )}
    </div>
  );
}

function FreshnessStatus({ freshness, committed, placement, canConfirmTime, voided, onReviewTime }: {
  freshness: PayrollSourceFreshness;
  committed: boolean;
  placement: Props['placement'];
  canConfirmTime: boolean;
  voided: boolean;
  onReviewTime: () => void;
}) {
  if (committed && freshness.state === 'unsealed' && payrollSourceHoldCode(freshness.message, freshness.code)) {
    if (voided) {
      return (
        <p role="status" className="flex items-start gap-2 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-800">
          <Info className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
          <span className="min-w-0 break-words">{VOIDED_NOTHING_TO_CONFIRM}</span>
        </p>
      );
    }
    return <SourceHold freshness={freshness} canConfirmTime={canConfirmTime} onReviewTime={onReviewTime} />;
  }
  if (freshness.state === 'confirmed') {
    const next = placement === 'release' && freshness.release_allowed ? ' Payment can be released.' : '';
    return (
      <p role="status" className="flex items-start gap-2 rounded-xl border border-success-200 bg-success-50 p-3 text-sm text-success-900">
        <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
        <span className="min-w-0 break-words">{freshness.message}{next}</span>
      </p>
    );
  }
  // Time changed after commit, with the hold rule on, or on a run whose time
  // an admin confirmed (which only happens with it on). Off and shadow keep
  // today's words.
  if (committed && freshness.state === 'stale' && freshness.code === 'payroll_source_changed'
      && (freshness.hold_rule === 'on' || freshness.stage === 'release_confirmation')) {
    return (
      <div role="alert" className="rounded-xl border border-danger-200 bg-danger-50 p-4 text-sm text-danger-900">
        <p className="flex items-center gap-2 font-semibold">
          <AlertTriangle className="h-4 w-4 shrink-0" aria-hidden="true" />
          {SOURCE_HOLD_TITLE}
        </p>
        <p className="mt-1 break-words">{CONFIRMED_RUN_CHANGED_BODY}</p>
      </div>
    );
  }
  if (freshness.state === 'fresh' || freshness.state === 'covered') {
    const next = committed
      ? (placement === 'release' && freshness.release_allowed ? ' Payment can be released.' : '')
      : (freshness.commit_allowed ? ' Commit can go ahead.' : '');
    return (
      <p role="status" className="flex items-start gap-2 rounded-xl border border-success-200 bg-success-50 p-3 text-sm text-success-900">
        <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
        <span className="min-w-0 break-words">{freshness.message}{next}</span>
      </p>
    );
  }
  if (freshness.state === 'awaiting_client_approval') {
    return (
      <p role="status" className="flex items-start gap-2 rounded-xl border border-primary-200 bg-primary-50 p-3 text-sm text-primary-900">
        <Info className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
        <span className="min-w-0 break-words">{freshness.message}</span>
      </p>
    );
  }
  if (freshness.state === 'unsealed' || freshness.state === 'stale') {
    const recovery = payrollTimeRecovery(freshness);
    const message = recovery && committed
      ? 'Review the time changes with an admin before releasing payment.'
      : recovery ?? freshness.message;
    return (
      <div role="alert" className="rounded-xl border border-danger-200 bg-danger-50 p-4 text-sm text-danger-900">
        <p className="flex items-center gap-2 font-semibold">
          <AlertTriangle className="h-4 w-4 shrink-0" aria-hidden="true" />
          {committed ? 'Payment release is on hold' : 'Commit is on hold'}
        </p>
        <p className="mt-1 break-words">{message}</p>
      </div>
    );
  }
  return null;
}

function StalePanel({ freshness, committed, canApprovePlan, payPeriod, onRecorded, onConflict }: {
  freshness: PayrollSourceFreshness;
  committed: boolean;
  canApprovePlan: boolean;
  payPeriod: Props['payPeriod'];
  onRecorded: (next: PayrollSourceFreshness) => void;
  onConflict: () => void;
}) {
  const headingId = useId();
  const listId = useId();
  const [showAll, setShowAll] = useState(false);
  const changes = freshness.changes ?? [];
  const shown = showAll ? changes : changes.slice(0, CHANGE_LIMIT);

  return (
    <div aria-labelledby={headingId} className="rounded-xl border border-danger-200 bg-white p-4 text-sm text-neutral-900">
      <h3 id={headingId} className="font-semibold">Time changed after {freshness.stage_label}</h3>
      {changes.length > 0 && (
        <>
          <ul id={listId} className="mt-2 list-disc space-y-1 pl-5" aria-label="Time changes">
            {shown.map((change) => <li key={change.key} className="break-words">{describeChange(change)}</li>)}
          </ul>
          {changes.length > CHANGE_LIMIT && (
            <Button type="button" variant="ghost" className="mt-1 min-h-11 px-2" aria-expanded={showAll} aria-controls={listId}
              onClick={() => setShowAll((value) => !value)}>
              {showAll ? 'Show fewer changes' : `Show all ${changes.length} changes`}
            </Button>
          )}
        </>
      )}
      {freshness.disposition_allowed && <div className="mt-3 space-y-3 border-t border-danger-200 pt-3">
        {committed ? (
          <p>This payroll is already committed, so its amounts stay as they are. Pay the change through one later payroll with an approved plan.</p>
        ) : (
          <p><span className="font-semibold">Recalculate and approve again:</span> unapprove this payroll, recalculate it with the new time, then approve it again.</p>
        )}
        {canApprovePlan && (
          <LateCorrectionForm freshness={freshness} payPeriod={payPeriod} committed={committed} onRecorded={onRecorded} onConflict={onConflict} />
        )}
        {!canApprovePlan && (
          <p>An admin can {committed ? '' : 'instead '}approve a plan that pays this change through one later payroll.</p>
        )}
      </div>}
    </div>
  );
}

function LateCorrectionForm({ freshness, payPeriod, committed, onRecorded, onConflict }: {
  freshness: PayrollSourceFreshness;
  payPeriod: Props['payPeriod'];
  committed: boolean;
  onRecorded: (next: PayrollSourceFreshness) => void;
  onConflict: () => void;
}) {
  const reasonId = useId();
  const reasonErrorId = `${reasonId}-error`;
  const paths = freshness.paying_paths ?? [];
  const [path, setPath] = useState<PayingPath>(paths[0]?.key ?? 'next_regular_payroll');
  const [deliverBy, setDeliverBy] = useState(freshness.latest_deliver_by ?? '');
  const [targetId, setTargetId] = useState('');
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [fieldErrors, setFieldErrors] = useState<{ reason?: string; deliverBy?: string }>({});
  const submitting = useRef(false);
  const targets = eligibleTargets(freshness, path, deliverBy);
  const selectedTarget = targets.find((target) => String(target.id) === targetId);
  // The original payday passed and the server allows a later date (W-F late
  // deadline): with the hold rule on, or on a confirmed run. Off and shadow
  // keep the passed payday as the latest date, so this stays hidden.
  const alreadyLate = (freshness.hold_rule === 'on' || freshness.stage === 'release_confirmation')
    && freshness.original_payday_passed === true && !!freshness.today && !!freshness.latest_deliver_by
    && freshness.latest_deliver_by >= freshness.today;

  useEffect(() => {
    if (targetId && !selectedTarget) setTargetId('');
  }, [targetId, selectedTarget]);

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (submitting.current || !payPeriod.company_id || !freshness.expected_source_digest) return;
    const errors: typeof fieldErrors = {};
    if (reason.trim().length < 10) errors.reason = 'Explain the plan in at least 10 characters.';
    if (!deliverBy) errors.deliverBy = 'Enter the date the change will be paid by.';
    else if ((freshness.today && deliverBy < freshness.today) || (freshness.latest_deliver_by && deliverBy > freshness.latest_deliver_by)) {
      errors.deliverBy = `Choose a date from today through ${freshness.latest_deliver_by ? formatDate(freshness.latest_deliver_by) : 'the next regular payday'}.`;
    }
    setFieldErrors(errors);
    if (errors.reason || errors.deliverBy) return;

    submitting.current = true;
    setSaving(true);
    setError('');
    try {
      const response = await payPeriodsApi.recordLateCorrection(payPeriod.id, payPeriod.company_id, {
        expected_source_digest: freshness.expected_source_digest,
        paying_path: path,
        deliver_by: deliverBy,
        reason: reason.trim(),
        ...(selectedTarget ? { target_pay_period_id: selectedTarget.id } : {}),
      });
      onRecorded(response.source_freshness);
    } catch (err) {
      const changedAgain = apiErrorCode(err) === 'payroll_source_changed_again';
      // The list above loads again by itself, so with the rule on nothing asks
      // the person to reload. Off and shadow keep the server's words.
      if (changedAgain && (freshness.hold_rule === 'on' || freshness.stage === 'release_confirmation')) setError(PLAN_CHANGED_AGAIN);
      else setError(err instanceof Error ? err.message : 'Could not record the late-correction plan. Your entries are still here.');
      if (changedAgain) onConflict();
    } finally {
      submitting.current = false;
      setSaving(false);
    }
  }

  const targetHelp = targets.length === 0
    ? LINK_LATER_HINT[path]
    : selectedTarget
      ? targetStatus(selectedTarget)
      : 'You can link the paying payroll later, under Accepted corrections awaiting delivery.';

  return (
    <form onSubmit={submit} noValidate className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
      <p className="font-semibold">{committed ? 'Pay it through one later payroll' : 'Or pay it through one later payroll'}</p>
      <p className="text-neutral-700">This payroll keeps its approved amounts. The change is paid once, through one later payroll, by the date you set. The latest timely date is the next regular payday.</p>
      {alreadyLate && <p className="font-semibold text-warning-900">{ALREADY_LATE}</p>}
      <Select label="How the change is paid" value={path} onChange={(event) => setPath(event.target.value as PayingPath)}
        options={paths.map((option) => ({ value: option.key, label: option.label }))} className="min-h-11" />
      <div className="space-y-1.5">
        <Select label="Paying payroll" value={targetId} onChange={(event) => setTargetId(event.target.value)} className="min-h-11"
          options={[{ value: '', label: 'Select paying payroll later' }, ...targets.map((target) => ({ value: String(target.id), label: targetLabel(target) }))]}
          aria-describedby={`${reasonId}-target-help`} />
        <p id={`${reasonId}-target-help`} className="break-words text-sm text-neutral-600">{targetHelp}</p>
      </div>
      <Input label="Pay the change by" type="date" value={deliverBy} min={freshness.today} max={freshness.latest_deliver_by} required
        onChange={(event) => setDeliverBy(event.target.value)} className="min-h-11" error={fieldErrors.deliverBy}
        helperText={freshness.latest_deliver_by ? `Latest timely date: ${formatDate(freshness.latest_deliver_by)}` : undefined} />
      <div className="space-y-1.5">
        <Label htmlFor={reasonId}>Why this plan</Label>
        <Textarea id={reasonId} value={reason} onChange={(event) => setReason(event.target.value)} maxLength={1000} rows={3} required
          aria-invalid={fieldErrors.reason ? 'true' : 'false'} aria-describedby={fieldErrors.reason ? reasonErrorId : undefined} />
        {fieldErrors.reason && <p id={reasonErrorId} className="text-sm text-danger-600">{fieldErrors.reason}</p>}
      </div>
      {error && <p role="alert" className="break-words text-danger-700">{error}</p>}
      <Button type="submit" loading={saving} loadingLabel="Approving plan" className="min-h-11">Approve late-correction plan</Button>
    </form>
  );
}

function PaidPlans({ dispositions }: { dispositions: PayrollLateCorrectionDisposition[] }) {
  const paid = dispositions.filter((row) => row.delivered);
  if (paid.length === 0) return null;

  return (
    <div className="rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-900">
      <h3 className="font-semibold">Paid late-correction plans ({paid.length})</h3>
      <ul className="mt-2 space-y-1">
        {paid.map((row) => (
          <li key={row.id} className="break-words">
            {row.paying_path_label} · approved by {row.approved_by_name ?? 'an admin'} on {formatDate(row.approved_at)} · {targetStatus(row.target_pay_period)}
          </li>
        ))}
      </ul>
    </div>
  );
}

function AwaitingDelivery({ freshness, awaiting, dispositions, canApprovePlan, payPeriod, onLinked }: {
  freshness: PayrollSourceFreshness;
  awaiting: PayrollCorrectionAwaitingDelivery[];
  dispositions: PayrollLateCorrectionDisposition[];
  canApprovePlan: boolean;
  payPeriod: Props['payPeriod'];
  onLinked: (next: PayrollSourceFreshness) => void;
}) {
  const headingId = useId();
  const overdue = awaiting.filter((row) => row.overdue).length;

  return (
    <div aria-labelledby={headingId} className="rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm text-warning-900">
      <h3 id={headingId} className="flex items-center gap-2 font-semibold">
        <Clock className="h-4 w-4 shrink-0" aria-hidden="true" />
        Accepted corrections awaiting delivery ({awaiting.length})
      </h3>
      <p className="mt-1">These corrections are approved but not paid yet. Before you release payment, check that each one is included in the payroll that pays it.</p>
      {overdue > 0 && (
        <p role="alert" className="mt-2 font-semibold text-danger-800">
          {overdue === 1 ? 'One correction is past its pay-by date.' : `${overdue} corrections are past their pay-by date.`} Pay {overdue === 1 ? 'it' : 'them'} as soon as possible.
        </p>
      )}
      <ul className="mt-3 space-y-3">
        {awaiting.map((row) => (
          <li key={`${row.source}:${row.id}`} className="break-words rounded-lg border border-warning-200 bg-white p-3 text-neutral-900">
            {row.source === 'native_late_correction'
              ? <NativeAwaitingRow row={row} freshness={freshness} disposition={dispositions.find((plan) => plan.id === row.disposition_id)}
                  canApprovePlan={canApprovePlan} payPeriod={payPeriod} onLinked={onLinked} />
              : <ConnectedAwaitingRow row={row} />}
          </li>
        ))}
      </ul>
    </div>
  );
}

function ConnectedAwaitingRow({ row }: { row: PayrollCorrectionAwaitingDelivery }) {
  return (
    <>
      <p className="font-semibold">{row.label}{row.employee_names.length > 0 && ` · ${row.employee_names.join(', ')}`}</p>
      <p>{CONNECTED_STATUS[row.status ?? 'pending'] ?? CONNECTED_STATUS.pending}</p>
    </>
  );
}

function NativeAwaitingRow({ row, freshness, disposition, canApprovePlan, payPeriod, onLinked }: {
  row: PayrollCorrectionAwaitingDelivery;
  freshness: PayrollSourceFreshness;
  disposition?: PayrollLateCorrectionDisposition;
  canApprovePlan: boolean;
  payPeriod: Props['payPeriod'];
  onLinked: (next: PayrollSourceFreshness) => void;
}) {
  const changeCount = row.change_count ?? 0;
  return (
    <div className="space-y-1">
      <p className="font-semibold">
        {row.label}{row.employee_names.length > 0 && ` · ${row.employee_names.join(', ')}`}
        {changeCount > 0 && ` · ${changeCount} change${changeCount === 1 ? '' : 's'}`}
      </p>
      {row.paying_path_label && row.deliver_by && (
        <p>
          {row.paying_path_label}, pay by {formatDate(row.deliver_by)}
          {row.overdue && <span className="ml-2 inline-block rounded bg-danger-100 px-1.5 py-0.5 text-xs font-semibold text-danger-800">Overdue</span>}
        </p>
      )}
      {disposition && <p className="text-neutral-700">Approved by {disposition.approved_by_name ?? 'an admin'} on {formatDate(disposition.approved_at)}.</p>}
      <p>{targetStatus(row.target_pay_period)}</p>
      {canApprovePlan && row.disposition_id && row.paying_path && (!row.target_pay_period?.committed || row.target_pay_period.voided) && (
        <LinkPayrollForm freshness={freshness} row={row} payPeriod={payPeriod} onLinked={onLinked} />
      )}
    </div>
  );
}

function LinkPayrollForm({ freshness, row, payPeriod, onLinked }: {
  freshness: PayrollSourceFreshness;
  row: PayrollCorrectionAwaitingDelivery;
  payPeriod: Props['payPeriod'];
  onLinked: (next: PayrollSourceFreshness) => void;
}) {
  const path = row.paying_path as PayingPath;
  const targets = eligibleTargets(freshness, path, row.deliver_by ?? '', row.overdue === true)
    .filter((target) => target.id !== row.target_pay_period?.id);
  const [targetId, setTargetId] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const submitting = useRef(false);

  // A refreshed target list can drop the payroll that was chosen (it got
  // committed, linked elsewhere or voided); never submit a stale choice.
  const validTargetId = targets.some((target) => String(target.id) === targetId) ? targetId : '';
  useEffect(() => {
    if (targetId && !validTargetId) setTargetId('');
  }, [targetId, validTargetId]);

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (submitting.current || !payPeriod.company_id || !row.disposition_id) return;
    if (!validTargetId) {
      setError('Choose the payroll that pays this change.');
      return;
    }
    submitting.current = true;
    setSaving(true);
    setError('');
    try {
      const response = await payPeriodsApi.linkLateCorrectionPayroll(payPeriod.id, payPeriod.company_id, row.disposition_id, Number(validTargetId));
      setTargetId('');
      onLinked(response.source_freshness);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not link the paying payroll.');
    } finally {
      submitting.current = false;
      setSaving(false);
    }
  }

  if (targets.length === 0) {
    // A linked, not-yet-committed payroll is already the plan; only a voided
    // one needs a replacement hint.
    if (row.target_pay_period && !row.target_pay_period.voided) return null;
    return <p className="text-neutral-700">{LINK_LATER_HINT[path]}</p>;
  }

  return (
    <form onSubmit={submit} noValidate className="flex flex-col gap-2 pt-1 sm:flex-row sm:items-end">
      <div className="min-w-0 flex-1">
        <Select label={row.target_pay_period ? 'Link a different paying payroll' : 'Link the paying payroll'} value={validTargetId}
          onChange={(event) => setTargetId(event.target.value)} className="min-h-11" error={error || undefined}
          options={[{ value: '', label: 'Choose a payroll' }, ...targets.map((target) => ({ value: String(target.id), label: targetLabel(target) }))]} />
      </div>
      <Button type="submit" variant="outline" className="min-h-11" loading={saving} loadingLabel="Linking payroll">Link payroll</Button>
    </form>
  );
}
