import { useEffect, useRef, useState } from 'react';
import { Link } from 'react-router';
import { Loader2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { getDisplayedDueDateEstimate, getDueDateEstimate } from '@/services/remittance-queue';
import type { PayrollLiabilityCenterObligation } from '@/types';

interface Props {
  companyId: number;
  obligation: PayrollLiabilityCenterObligation;
  estimatesEnabled: boolean;
  settingsPath?: string;
  firm: string;
  saving: boolean;
  disabled: boolean;
  onSave: (date: string, reason?: string, estimateShown?: string) => Promise<boolean>;
}

export function LiabilityDueDateEditor({ companyId, obligation, estimatesEnabled, settingsPath, firm, saving, disabled, onSave }: Props) {
  const { pay_period_id: periodId, authority, due_date: savedDate, period_end: periodEnd } = obligation;
  const [draft, setDraft] = useState<string | null>(null);
  const [estimate, setEstimate] = useState<string | null | undefined>(undefined);
  const rowRef = useRef<HTMLDivElement>(null);
  const [displayedEstimate, setDisplayedEstimate] = useState<{ date: string; draft: boolean } | null>(null);
  const [reason, setReason] = useState('');
  const date = draft ?? savedDate ?? '';
  const changed = Boolean(date && date !== savedDate);
  const canExplain = Boolean(estimate && date > estimate && changed);

  useEffect(() => {
    if (!changed) return;
    const controller = new AbortController();
    void getDueDateEstimate(companyId, periodId, authority, controller.signal).then(
      result => { if (!controller.signal.aborted) setEstimate(result); },
      () => { if (!controller.signal.aborted) setEstimate(null); },
    );
    return () => controller.abort();
  }, [changed, companyId, periodId, authority]);

  useEffect(() => {
    if (savedDate || !estimatesEnabled || !rowRef.current) return;
    const controller = new AbortController();
    const load = () => {
      void getDisplayedDueDateEstimate(companyId, periodId, authority, controller.signal).then(result => {
        if (controller.signal.aborted) return;
        const taxDate = result.tax_deposit_date;
        if (taxDate?.status === 'deposit_due') setDisplayedEstimate({ date: taxDate.due_on, draft: taxDate.draft });
        else if (result.estimated_latest_on) setDisplayedEstimate({ date: result.estimated_latest_on, draft: false });
      }).catch(() => {});
    };
    // The center can list years of unpaid payrolls. Fetch dates only as the rows come into view.
    const observer = typeof IntersectionObserver === 'undefined' ? null : new IntersectionObserver(entries => {
      if (!entries.some(entry => entry.isIntersecting)) return;
      observer?.disconnect();
      load();
    });
    if (observer) observer.observe(rowRef.current);
    else load();
    return () => {
      observer?.disconnect();
      controller.abort();
    };
  }, [savedDate, estimatesEnabled, companyId, periodId, authority]);

  const save = async () => {
    const explained = canExplain ? reason.trim() || undefined : undefined;
    if (await onSave(date, explained, canExplain && estimate ? estimate : undefined)) {
      setDraft(null);
      setEstimate(undefined);
      setReason('');
    }
  };

  return <div ref={rowRef} className="space-y-2">
    <div className="flex flex-wrap items-end gap-2">
      <Input aria-label={`Due date for ${authority} ${periodEnd}`} label="Due date" type="date"
        value={date} disabled={saving} onChange={event => setDraft(event.target.value)} />
      <Button type="button" size="sm" variant="ghost" aria-label={saving ? 'Saving due date' : undefined}
        disabled={!changed || disabled} onClick={() => void save()}>
        {saving ? <Loader2 className="h-4 w-4 animate-spin" /> : 'Save'}
      </Button>
    </div>
    {!savedDate && <p className="text-xs leading-5 text-neutral-600">
      {estimatesEnabled && displayedEstimate
        ? <>{displayedEstimate.draft ? 'Draft deposit estimate' : 'Estimated due date'} {formatDate(displayedEstimate.date)}. {firm} staff confirm and enter the due date.</>
        : <>No due date entered. {firm} staff set it.</>}
      {settingsPath && <> <Link to={settingsPath} className="font-semibold text-primary-700 underline">Set up Remittance estimates in Modules</Link>.</>}
    </p>}
    {savedDate && obligation.firm_date_from_draft_drt && <p className="text-xs text-warning-900">From draft DRT rule</p>}
    {canExplain && <Input label="Reason (optional)" value={reason} disabled={saving} maxLength={500}
      onChange={event => setReason(event.target.value)}
      helperText={`This date is later than the ${formatDate(estimate)} estimate. The reason is saved in the audit history.`} />}
  </div>;
}
