import { useEffect, useState } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { loadOnboardingPermissions, onboardingApi, type OnboardingAudience } from '@/services/onboarding-requests';

interface RequestW9FirstActionProps {
  companyId: number;
  employeeId: number;
  audience: OnboardingAudience;
  onDone: () => void;
}

/**
 * "Request a W-9 first" (spec v5 §3.1) on a pending new-hire request: the
 * hire becomes a pre-engagement contractor and the request is closed. Shown
 * only while hr.form_requests is on and this person may do it; the server
 * also limits a manager to their own request.
 */
export function RequestW9FirstAction({ companyId, employeeId, audience, onDone }: RequestW9FirstActionProps) {
  const [allowed, setAllowed] = useState(false);
  const [open, setOpen] = useState(false);
  const [contractorType, setContractorType] = useState<'individual' | 'business'>('individual');
  const [businessName, setBusinessName] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');

  useEffect(() => {
    const controller = new AbortController();
    void loadOnboardingPermissions(companyId, audience, controller.signal).then((permissions) => {
      if (!controller.signal.aborted) setAllowed(Boolean(permissions?.request_w9_first));
    });
    return () => controller.abort();
  }, [audience, companyId]);

  if (!allowed) return null;

  async function submit() {
    setSaving(true);
    setError('');
    try {
      await onboardingApi.requestW9First(companyId, audience, employeeId, {
        contractor_type: contractorType,
        business_name: contractorType === 'business' ? businessName : undefined,
      });
      setOpen(false);
      onDone();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'The request could not be completed.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <>
      <Button type="button" variant="outline" onClick={() => setOpen(true)}>Request a W-9 first</Button>
      <Dialog open={open} onOpenChange={(next) => { if (!saving) setOpen(next); }}>
        <DialogContent className="dialog-center-mobile max-w-md">
          <DialogHeader>
            <DialogTitle>Request a W-9 first?</DialogTitle>
            <DialogDescription>
              This hire becomes a contractor waiting on a W-9, off payroll. This request closes. Send the W-9 from their page,
              then Engage them with a start date and pay.
            </DialogDescription>
          </DialogHeader>
          <div className="space-y-3">
            <Select
              label="Contractor type"
              value={contractorType}
              onChange={(e) => setContractorType(e.target.value as 'individual' | 'business')}
              options={[{ value: 'individual', label: 'Individual' }, { value: 'business', label: 'Business' }]}
            />
            {contractorType === 'business' && (
              <Input label="Business name" value={businessName} onChange={(e) => setBusinessName(e.target.value)} required />
            )}
            {error && <Alert tone="error" role="alert">{error}</Alert>}
          </div>
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" disabled={saving} onClick={() => setOpen(false)}>Cancel</Button>
            <Button type="button" disabled={saving || (contractorType === 'business' && !businessName.trim())} onClick={() => void submit()}>
              {saving ? 'Saving…' : 'Request a W-9 first'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}
