import { useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Textarea } from '@/components/ui/textarea';
import { validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnDetail } from '@/services/tax-practice';
import { ReturnCard } from './ReturnCard';
import { useReturnDraft } from './useReturnDraft';
import { useSingleFlight } from './useSingleFlight';

const notesDraft = (taxReturn: TaxReturnDetail) => ({ notes: taxReturn.notes ?? '' });

/** The team's own notes, typed right on the page. A save anywhere else leaves what's being typed here alone. */
export function TaxReturnNotes({ taxReturn, onSaved }: { taxReturn: TaxReturnDetail; onSaved: (saved: TaxReturnDetail) => void }): ReactElement {
  const { draft, edit, settle } = useReturnDraft(taxReturn, notesDraft);
  const [busy, run] = useSingleFlight();
  const [told, setTold] = useState(false);
  const [failure, setFailure] = useState<string>();
  const changed = draft.notes !== (taxReturn.notes ?? '');

  function submit(event: FormEvent): void {
    event.preventDefault();
    void run(async () => {
      setFailure(undefined);
      setTold(false);
      try {
        const saved = await taxPracticeApi.updateReturn(taxReturn.id, { notes: draft.notes.trim() || null });
        settle(draft);
        onSaved(saved);
        setTold(true);
      } catch (error) {
        setFailure(`${validationMessage(error, 'Notes couldn’t be saved.')} Nothing was saved.`);
      }
    });
  }

  return (
    <ReturnCard part="notes" title="Notes for the team">
      <form noValidate onSubmit={submit} className="mt-2 space-y-2">
        <Textarea
          aria-label="Notes for the team"
          rows={draft.notes ? Math.min(8, 1 + draft.notes.split('\n').length) : 1}
          className="min-h-11! field-sizing-content"
          placeholder="Write a note"
          value={draft.notes}
          onChange={(event) => { edit({ notes: event.target.value }); setTold(false); }}
        />
        {failure && <Alert tone="error">{failure}</Alert>}
        <div className="flex items-center gap-3">
          {(changed || busy) && <Button type="submit" variant="outline" size="sm" loading={busy}>Save notes</Button>}
          <span role="status" className={told && !changed ? 'text-sm text-success-800' : 'sr-only'}>{told && !changed ? 'Notes saved.' : ''}</span>
        </div>
      </form>
    </ReturnCard>
  );
}
