import { useState, type ReactElement } from 'react';
import { X } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { PRIORITY_LABELS } from '@/lib/tax-practice';
import type { TaxBulkAction, TaxPersonReference, TaxWorkflowStage } from '@/services/tax-practice';

const TAX_BULK_MAX = 2000;

const BULK_ACTION_LABELS: Record<TaxBulkAction, string> = {
  assign_preparer: 'Assign preparer',
  assign_reviewer: 'Assign reviewer',
  move_stage: 'Move to stage',
  set_due_date: 'Set due date',
  set_priority: 'Set priority',
  request_signature: 'Mark 8879 requested',
};

const ACTIONS = Object.keys(BULK_ACTION_LABELS) as TaxBulkAction[];

export interface TaxReturnsBulkBarProps {
  selectedCount: number;
  totalMatching: number;
  /** Every return on this page is selected, so "all matching" can be offered. */
  pageFullySelected: boolean;
  allMatching: boolean;
  busy: boolean;
  /** True while the list is reloading: nothing can be applied to rows that are about to change. */
  disabled?: boolean;
  /** Why the bar is locked, shown above the controls. */
  notice?: string;
  progress?: { processed: number; total: number };
  stages: TaxWorkflowStage[];
  people: TaxPersonReference[];
  userId: number;
  onSelectAllMatching: () => void;
  onClear: () => void;
  onApply: (action: TaxBulkAction, value: string | number | null, label: string) => void;
}

/**
 * The bar that appears once returns are selected on the Returns list. It
 * sticks to the bottom of the screen, so it stays in reach on a phone.
 */
export function TaxReturnsBulkBar({
  selectedCount, totalMatching, pageFullySelected, allMatching, busy, disabled = false, notice, progress, stages, people, userId,
  onSelectAllMatching, onClear, onApply,
}: TaxReturnsBulkBarProps): ReactElement {
  const [action, setAction] = useState<TaxBulkAction | ''>('');
  const [value, setValue] = useState('');
  const activeStages = stages.filter((stage) => stage.is_active);
  const others = people.filter((person) => person.id !== userId);
  const me = people.find((person) => person.id === userId);
  const needsValue = action === 'move_stage' || action === 'set_priority';
  const locked = busy || disabled;
  const ready = action !== '' && (!needsValue || value !== '') && !locked;

  function describe(): string {
    if (action === '') return '';
    if (action === 'assign_preparer' || action === 'assign_reviewer') {
      const role = action === 'assign_preparer' ? 'preparer' : 'reviewer';
      if (!value) return `Clear the ${role}`;
      const person = people.find((entry) => String(entry.id) === value);
      return `Set the ${role} to ${person?.name ?? 'that person'}`;
    }
    if (action === 'move_stage') return `Move to ${activeStages.find((stage) => String(stage.id) === value)?.name ?? 'that stage'}`;
    if (action === 'set_due_date') return value ? `Set the due date to ${value}` : 'Clear the due date';
    if (action === 'set_priority') return `Set priority to ${PRIORITY_LABELS[value as keyof typeof PRIORITY_LABELS] ?? value}`;
    return 'Mark the 8879 signature requested';
  }

  function apply(): void {
    if (action === '' || !ready) return;
    const sent = action === 'request_signature' ? null : value === '' ? null : value;
    onApply(action, sent, describe());
  }

  const countLabel = allMatching
    ? `All ${totalMatching} selected`
    : `Selected ${selectedCount} of ${totalMatching}`;
  const canSelectAll = !allMatching && pageFullySelected && totalMatching > selectedCount;

  return (
    <section
      aria-label="Change selected returns"
      className="-mx-3 border-t border-neutral-200 bg-white/95 px-3 pb-[max(0.75rem,env(safe-area-inset-bottom))] pt-3 shadow-[0_-6px_20px_-12px_rgba(0,0,0,0.25)] backdrop-blur sm:mx-0 sm:rounded-2xl sm:border sm:px-4"
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <p className="text-sm font-semibold text-neutral-950" role="status" aria-live="polite">
          {progress ? `Working… ${progress.processed} of ${progress.total} done` : countLabel}
        </p>
        {notice && !progress && <p className="w-full text-sm text-neutral-700 sm:order-last">{notice}</p>}
        <div className="flex flex-wrap items-center gap-1">
          {canSelectAll && (
            totalMatching <= TAX_BULK_MAX ? (
              <Button type="button" variant="ghost" disabled={locked} onClick={onSelectAllMatching}>
                Select all {totalMatching}
              </Button>
            ) : (
              <span className="px-2 text-xs text-neutral-600">Narrow the list to {TAX_BULK_MAX} or fewer to select them all.</span>
            )
          )}
          <Button type="button" variant="ghost" disabled={busy} onClick={onClear} aria-label="Clear selection">
            <X aria-hidden="true" className="mr-1 h-4 w-4" />Clear
          </Button>
        </div>
      </div>
      <div className="mt-2 grid grid-cols-1 gap-2 sm:flex sm:items-end">
        <div className="min-w-0 sm:w-52">
          <Select
            label="Change"
            value={action}
            disabled={locked}
            onChange={(event) => { setAction(event.target.value as TaxBulkAction | ''); setValue(''); }}
          >
            <option value="">Choose a change</option>
            {ACTIONS.map((key) => <option key={key} value={key}>{BULK_ACTION_LABELS[key]}</option>)}
          </Select>
        </div>
        {(action === 'assign_preparer' || action === 'assign_reviewer') && (
          <div className="min-w-0 sm:w-56">
            <Select label={action === 'assign_preparer' ? 'Preparer' : 'Reviewer'} value={value} disabled={locked} onChange={(event) => setValue(event.target.value)}>
              <option value="">Nobody</option>
              <option value={String(userId)}>{me?.name ? `${me.name} (Me)` : 'Me'}</option>
              {others.map((person) => <option key={person.id} value={String(person.id)}>{person.name}</option>)}
            </Select>
          </div>
        )}
        {action === 'move_stage' && (
          <div className="min-w-0 sm:w-56">
            <Select label="Stage" value={value} disabled={locked} onChange={(event) => setValue(event.target.value)}>
              <option value="">Choose a stage</option>
              {activeStages.map((stage) => <option key={stage.id} value={String(stage.id)}>{stage.name}</option>)}
            </Select>
          </div>
        )}
        {action === 'set_due_date' && (
          <div className="min-w-0 sm:w-48">
            <label className="block text-sm font-medium text-neutral-800" htmlFor="bulk-due-date">Due date</label>
            <Input id="bulk-due-date" type="date" value={value} disabled={locked} onChange={(event) => setValue(event.target.value)} />
          </div>
        )}
        {action === 'set_priority' && (
          <div className="min-w-0 sm:w-44">
            <Select label="Priority" value={value} disabled={locked} onChange={(event) => setValue(event.target.value)}>
              <option value="">Choose a priority</option>
              {Object.entries(PRIORITY_LABELS).map(([key, label]) => <option key={key} value={key}>{label}</option>)}
            </Select>
          </div>
        )}
        <Button type="button" disabled={!ready} loading={busy} onClick={apply} className="sm:ml-auto">
          {allMatching ? `Apply to ${totalMatching}` : `Apply to ${selectedCount}`}
        </Button>
      </div>
    </section>
  );
}
