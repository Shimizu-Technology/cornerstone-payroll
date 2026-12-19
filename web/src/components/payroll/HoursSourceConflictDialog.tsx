import { useEffect, useState } from 'react';
import { useLocation } from 'react-router';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { registerHoursSourcePrompt, type HoursSourceChoice, type HoursSourceConflict } from '@/services/hours-source-choice';

interface Prompt {
  conflict: HoursSourceConflict;
  finish: (choice: HoursSourceChoice | null) => void;
}

export function HoursSourceConflictDialog() {
  const { pathname } = useLocation();
  const [prompts, setPrompts] = useState<Prompt[]>([]);

  useEffect(() => {
    const pending = new Set<Prompt['finish']>();
    const unregister = registerHoursSourcePrompt(conflict => new Promise(resolve => {
      const finish: Prompt['finish'] = choice => {
        pending.delete(finish);
        resolve(choice);
      };
      pending.add(finish);
      setPrompts(current => [...current, { conflict, finish }]);
    }));
    return () => {
      unregister();
      pending.forEach(finish => finish(null));
      setPrompts([]);
    };
  }, [pathname]);

  const prompt = prompts[0];
  if (!prompt) return null;

  const { conflict } = prompt;
  function finish(choice: HoursSourceChoice | null) {
    prompt.finish(choice);
    setPrompts(current => current.slice(1));
  }

  return <Dialog key={conflict.token} open onOpenChange={open => { if (!open) finish(null); }}>
    <DialogContent className="sm:max-w-md">
      <DialogHeader>
        <DialogTitle>Choose hours for {conflict.employee_name}</DialogTitle>
        <DialogDescription>
          This pay run has hours from {conflict.saved_source}. The new hours come from {conflict.incoming_source}.
        </DialogDescription>
      </DialogHeader>
      <div className="space-y-2 text-sm text-neutral-700">
        <p>Saved hours · {conflict.saved_regular_hours} regular and {conflict.saved_overtime_hours} overtime</p>
        {conflict.can_keep && <p>{conflict.keep_skips_row
          ? 'Keeping the saved hours skips this employee’s import row, including any pay adjustments in it.'
          : 'Keeping the saved hours discards the changes to this employee’s worked hours.'}</p>}
        {conflict.replacement_hold && <p>{conflict.replacement_hold}</p>}
        {!conflict.can_keep && <p>This verified time batch applies as a whole. Cancel to keep the saved hours and review batch coverage.</p>}
      </div>
      <DialogFooter>
        <Button type="button" variant="outline" onClick={() => finish(null)}>Cancel</Button>
        {conflict.can_keep && <Button type="button" variant="outline" onClick={() => finish('keep')}>Keep saved hours</Button>}
        {conflict.can_replace && <Button type="button" onClick={() => finish('replace')}>Use {conflict.incoming_source}</Button>}
      </DialogFooter>
    </DialogContent>
  </Dialog>;
}
