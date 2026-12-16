import { useEffect, useState } from 'react';
import { useLocation } from 'react-router';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import {
  registerWorksheetDraftPrompt, WORKSHEET_DRAFT_FIELD_LABELS, worksheetDraftSavedBy, type WorksheetDraftPrompt,
} from '@/services/worksheet-draft-prompt';

interface Pending {
  request: WorksheetDraftPrompt;
  finish: (confirmed: boolean) => void;
}

// Asks before an import, a single-item edit, or a run deletion replaces saved
// worksheet draft edits (payroll.firm_ops). Cancel keeps the draft untouched.
export function WorksheetDraftPromptDialog() {
  const { pathname } = useLocation();
  const [prompts, setPrompts] = useState<Pending[]>([]);

  useEffect(() => {
    const pending = new Set<Pending['finish']>();
    const unregister = registerWorksheetDraftPrompt(request => new Promise(resolve => {
      const finish: Pending['finish'] = confirmed => {
        pending.delete(finish);
        resolve(confirmed);
      };
      pending.add(finish);
      setPrompts(current => [...current, { request, finish }]);
    }));
    return () => {
      unregister();
      pending.forEach(finish => finish(false));
      setPrompts([]);
    };
  }, [pathname]);

  const current = prompts[0];
  if (!current) return null;

  const { request } = current;
  function finish(confirmed: boolean) {
    current.finish(confirmed);
    setPrompts(list => list.slice(1));
  }

  const overlap = request.kind === 'overlap';
  return <Dialog open onOpenChange={open => { if (!open) finish(false); }}>
    <DialogContent className="sm:max-w-md">
      <DialogHeader>
        <DialogTitle>{overlap ? 'Replace saved worksheet edits?' : 'Delete this run and its saved worksheet edits?'}</DialogTitle>
        <DialogDescription>
          {overlap
            ? 'This change writes values that also have saved draft edits on the hours worksheet.'
            : 'This run has worksheet edits that were saved but not calculated yet.'}
          {' '}{worksheetDraftSavedBy(request)}.
        </DialogDescription>
      </DialogHeader>
      {overlap ? <div className="space-y-2 text-sm text-neutral-700">
        <ul className="space-y-1">
          {request.overlapping.map(row => <li key={row.employee_id}>
            <span className="font-medium">{row.employee_name || 'Employee'}</span>
            {' · '}{row.fields.map(field => WORKSHEET_DRAFT_FIELD_LABELS[field] || field).join(', ')}
          </li>)}
        </ul>
        <p>Continuing clears only these draft edits. Other saved edits stay on the worksheet.</p>
      </div> : <p className="text-sm text-neutral-700">Deleting the run also deletes those edits. This cannot be undone.</p>}
      <DialogFooter>
        <Button type="button" variant="outline" className="min-h-11" onClick={() => finish(false)}>
          {overlap ? 'Keep saved edits' : 'Keep the run'}
        </Button>
        <Button type="button" className="min-h-11" variant={overlap ? 'default' : 'destructive'} onClick={() => finish(true)}>
          {overlap ? 'Replace those edits' : 'Delete run and edits'}
        </Button>
      </DialogFooter>
    </DialogContent>
  </Dialog>;
}
