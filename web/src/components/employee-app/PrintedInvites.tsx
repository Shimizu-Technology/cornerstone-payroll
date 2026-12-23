import { useRef } from 'react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { formatEmployeeAppDate, type PrintedInvite } from '@/services/employee-app-rollout-api';
import './printed-invites.css';

export function PrintedInvites({ invites, companyName, onClose }: {
  invites: PrintedInvite[];
  companyName: string;
  onClose: () => void;
}) {
  const printClicked = useRef(false);
  if (!invites.length) return null;

  function finish() {
    if (!printClicked.current && !window.confirm('Close without printing? You will need to resend the invite to get a new code.')) return;
    printClicked.current = false;
    onClose();
  }

  return (
    <Dialog open dismissOnEscape={false} onOpenChange={() => {}}>
      <DialogContent className="employee-code-dialog max-h-[90dvh] overflow-y-auto">
        <DialogHeader className="print:hidden">
          <DialogTitle>Print sign-up {invites.length === 1 ? 'code' : 'codes'}</DialogTitle>
          <DialogDescription>Print before closing. You can only see these codes now. Hand each sheet directly to the employee it names.</DialogDescription>
        </DialogHeader>
        <div className="space-y-3 print:space-y-0">
          {invites.map((invite) => (
            <article key={invite.code} className="employee-code-sheet space-y-2 rounded-xl border border-neutral-200 p-4 print:rounded-none print:border-0">
              <p className="text-sm text-neutral-700 [overflow-wrap:anywhere]">{companyName} · Employee app</p>
              <h3 className="text-lg font-semibold [overflow-wrap:anywhere]">{invite.name}</h3>
              <p className="text-sm">Open <strong className="[overflow-wrap:anywhere]">{invite.url}</strong> and enter this one-time code with or without the hyphen.</p>
              <p className="font-mono text-xl font-bold tracking-wider">{invite.code.slice(0, 5)}-{invite.code.slice(5)}</p>
              {invite.identity_check === 'ein' ? (
                <p className="text-sm">Have your business's 9-digit EIN ready, and choose <strong>Signing up for a business? Use its EIN instead</strong>.</p>
              ) : (
                <p className="text-sm">Have your date of birth and the last four digits of your Social Security number ready.</p>
              )}
              {invite.phone_sign_in === true && (
                <p className="text-sm">No email? Choose <strong>Use my phone number instead</strong> and sign up with your own mobile number.</p>
              )}
              <p className="text-sm">You'll also set up two-step sign-in, so keep your phone with you.</p>
              <p className="text-sm">Use this code by {formatEmployeeAppDate(invite.expires_at, true)} (Guam time).</p>
            </article>
          ))}
        </div>
        <DialogFooter className="print:hidden">
          <Button type="button" variant="outline" onClick={finish}>Done</Button>
          <Button type="button" onClick={() => { printClicked.current = true; window.print(); }}>Print {invites.length === 1 ? 'code' : 'codes'}</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
