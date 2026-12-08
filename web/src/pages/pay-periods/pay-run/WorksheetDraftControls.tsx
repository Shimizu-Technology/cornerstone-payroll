import { useEffect, useState } from 'react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { formatGuamDate } from '@/lib/utils';
import { worksheetDraftSavedBy } from '@/services/worksheet-draft-prompt';
import type { WorksheetDraftConflict, WorksheetDraftController } from './useWorksheetDraft';

export interface WorksheetDraftBarProps {
  draft: WorksheetDraftController;
  busy: boolean;
  onDiscard: () => Promise<void>;
  onReload: () => void;
}

function savedLabel(savedAt: string | null, now: number): string {
  if (!savedAt) return 'Draft saved';
  const age = now - new Date(savedAt).getTime();
  if (Number.isFinite(age) && age < 60_000) return 'Saved just now';
  const time = formatGuamDate(savedAt, { hour: 'numeric', minute: '2-digit' });
  return time ? `Saved ${time}` : 'Draft saved';
}

// B-06 worksheet draft status and actions (payroll.firm_ops). The status text
// lives in a reserved region and the buttons keep their labels, so feedback
// after a tap never moves or resizes the control that was tapped (UI-07).
export function WorksheetDraftBar({ draft, busy, onDiscard, onReload }: WorksheetDraftBarProps) {
  const [confirmingDiscard, setConfirmingDiscard] = useState(false);
  const [discarding, setDiscarding] = useState(false);
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (draft.status !== 'saved') return;
    setNow(Date.now());
    const timer = setInterval(() => setNow(Date.now()), 30_000);
    return () => clearInterval(timer);
  }, [draft.status, draft.savedAt]);

  if (!draft.enabled) return null;
  const conflicted = draft.status === 'conflict';
  const statusText = {
    off: '',
    idle: 'Edits save automatically',
    unsaved: 'Unsaved changes',
    saving: 'Saving…',
    saved: savedLabel(draft.savedAt, now),
    conflict: 'Not saved',
    error: 'Not saved. Try Save draft.',
  }[draft.status];

  const discard = async () => {
    setDiscarding(true);
    try {
      await onDiscard();
      setConfirmingDiscard(false);
    } finally {
      setDiscarding(false);
    }
  };

  return <div className="space-y-3 border-b px-4 py-3" data-testid="worksheet-draft-bar">
    <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
      <p role="status" aria-live="polite" className={`flex min-h-11 items-center text-sm sm:min-w-[13rem] ${draft.status === 'error' || conflicted ? 'text-danger-700' : 'text-neutral-600'}`}
        data-testid="worksheet-draft-status">
        {statusText}
      </p>
      <div className="grid grid-cols-2 gap-2 sm:flex">
        <Button type="button" variant="outline" className="min-h-11 sm:min-w-[8.5rem]" loading={draft.status === 'saving' && !discarding} loadingLabel="Saving"
          disabled={busy || conflicted || !draft.unsaved} onClick={() => void draft.saveNow()}>
          Save draft
        </Button>
        <Button type="button" variant="ghost" className="min-h-11 sm:min-w-[8.5rem]"
          disabled={busy || conflicted || !draft.pending || draft.status === 'saving'} onClick={() => setConfirmingDiscard(true)}>
          Discard draft
        </Button>
      </div>
    </div>
    {draft.saveError && draft.status === 'error' && <p className="text-sm text-danger-700">{draft.saveError}</p>}
    {conflicted && draft.conflict && <div role="alert" className="flex flex-col gap-3 rounded-xl border border-warning-200 bg-warning-50 p-3 text-sm text-warning-900 sm:flex-row sm:items-center sm:justify-between">
      <div>
        <p className="font-semibold">Someone else changed this worksheet</p>
        <p>{draft.conflict.updated_by_name || draft.conflict.updated_at
          ? `${worksheetDraftSavedBy(draft.conflict).replace(' saved them', ' saved changes')}. `
          : ''}Your latest edits were not saved. Reload the saved values before editing again.</p>
      </div>
      <Button type="button" className="min-h-11 shrink-0" onClick={onReload}>Reload saved values</Button>
    </div>}
    <Dialog open={confirmingDiscard} onOpenChange={(open) => { if (!open && !discarding) setConfirmingDiscard(false); }}>
      <DialogContent className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>Discard the saved draft?</DialogTitle>
          <DialogDescription>
            The worksheet goes back to the saved payroll values. Draft edits anyone saved on this run are removed.
          </DialogDescription>
        </DialogHeader>
        <DialogFooter>
          <Button type="button" variant="outline" className="min-h-11" disabled={discarding} onClick={() => setConfirmingDiscard(false)}>Keep draft</Button>
          <Button type="button" variant="destructive" className="min-h-11" loading={discarding} loadingLabel="Discarding" onClick={() => void discard()}>Discard draft</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  </div>;
}

export interface WorksheetDraftGuardProps {
  action: string | null;
  canCalculate: boolean;
  busy: boolean;
  conflict?: WorksheetDraftConflict | null;
  error?: string | null;
  onCalculate: () => void;
  onDiscard: () => Promise<void>;
  onReload?: () => void;
  onClose: () => void;
}

// Shown before Approve, Commit or Refresh setup while the hours worksheet has
// draft edits that Calculate has not used yet.
export function WorksheetDraftGuardDialog({ action, canCalculate, busy, conflict, error, onCalculate, onDiscard, onReload, onClose }: WorksheetDraftGuardProps) {
  const [discarding, setDiscarding] = useState(false);
  const discard = async () => {
    setDiscarding(true);
    try {
      await onDiscard();
    } finally {
      setDiscarding(false);
    }
  };
  return <Dialog open={action !== null} onOpenChange={(open) => { if (!open && !discarding) onClose(); }}>
    <DialogContent className="sm:max-w-md">
      <DialogHeader>
        <DialogTitle>{action} is paused</DialogTitle>
        <DialogDescription>
          The hours worksheet has saved edits that are not calculated yet. Calculate payroll to use them, or discard the draft to keep the saved payroll.
        </DialogDescription>
      </DialogHeader>
      {conflict && <div role="alert" className="rounded-xl border border-warning-200 bg-warning-50 p-3 text-sm text-warning-900">
        <p className="font-semibold">Someone else changed this worksheet</p>
        <p>{conflict.updated_by_name || conflict.updated_at
          ? `${worksheetDraftSavedBy(conflict).replace(' saved them', ' saved changes')}. `
          : ''}Reload the saved values before discarding or calculating.</p>
      </div>}
      {!conflict && error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
      <DialogFooter>
        <Button type="button" variant="outline" className="min-h-11" disabled={discarding} onClick={onClose}>Cancel</Button>
        {conflict && onReload ? (
          <Button type="button" className="min-h-11" disabled={busy || discarding} onClick={onReload}>Reload saved values</Button>
        ) : (
          <>
            <Button type="button" variant="destructive" className="min-h-11" loading={discarding} loadingLabel="Discarding" disabled={busy} onClick={() => void discard()}>Discard draft</Button>
            {canCalculate && <Button type="button" className="min-h-11" disabled={busy || discarding} onClick={onCalculate}>Calculate payroll</Button>}
          </>
        )}
      </DialogFooter>
    </DialogContent>
  </Dialog>;
}
