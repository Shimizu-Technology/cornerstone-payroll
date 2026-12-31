import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';

type Props = {
  prompt: { employeeId: number; name: string; message: string }[] | null;
  processing?: boolean;
  onConfirm: () => void;
  onCancel: () => void;
};

/** Hours that are possible but unusual: far more than normal, or beside the client’s paid time off. The person confirms them before payroll uses them. */
export function HighHoursDialog({ prompt, processing, onConfirm, onCancel }: Props) {
  return <Dialog open={Boolean(prompt)} onOpenChange={open => { if (!open) onCancel(); }}>
    <DialogContent className="sm:max-w-md">
      <DialogHeader>
        <DialogTitle>Check these hours</DialogTitle>
        <DialogDescription>These hours need a second look. Continue only if they are right.</DialogDescription>
      </DialogHeader>
      <ul className="space-y-2 text-sm text-neutral-800">
        {prompt?.map(row => <li key={row.employeeId} className="rounded-lg border border-warning-200 bg-warning-50 p-3">
          <span className="font-semibold">{row.name}</span>
          <span className="mt-1 block text-warning-950">{row.message}</span>
        </li>)}
      </ul>
      <DialogFooter>
        <Button type="button" variant="outline" onClick={onCancel}>Go back and fix</Button>
        <Button type="button" disabled={processing} onClick={onConfirm}>These hours are right</Button>
      </DialogFooter>
    </DialogContent>
  </Dialog>;
}
