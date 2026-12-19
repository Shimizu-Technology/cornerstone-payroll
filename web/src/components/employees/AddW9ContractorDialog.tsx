import { useState } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { onboardingApi, type NewContractorInput, type OnboardingAudience, type W9IntakeContractor } from '@/services/onboarding-requests';

interface AddW9ContractorDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  companyId: number;
  audience: OnboardingAudience;
  onAdded: (contractor: W9IntakeContractor) => void;
}

const EMPTY: NewContractorInput = { first_name: '', last_name: '', contractor_type: 'individual', business_name: '', email: '' };

/**
 * Add a pre-engagement contractor (spec v5 §3.1): name, type and email only.
 * The record stays off payroll until Engage; the W-9 link is sent from the
 * contractor's page after the address is confirmed.
 */
export function AddW9ContractorDialog({ open, onOpenChange, companyId, audience, onAdded }: AddW9ContractorDialogProps) {
  const [form, setForm] = useState<NewContractorInput>(EMPTY);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const set = <K extends keyof NewContractorInput>(key: K, value: NewContractorInput[K]) => setForm((prev) => ({ ...prev, [key]: value }));
  const business = form.contractor_type === 'business';
  const missing = !form.first_name.trim() || !form.last_name.trim() || !form.email.trim() || (business && !form.business_name?.trim());

  async function submit() {
    setSaving(true);
    setError('');
    try {
      const { data } = await onboardingApi.addContractor(companyId, audience, {
        ...form,
        business_name: business ? form.business_name : undefined,
      });
      setForm(EMPTY);
      onAdded(data);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'The contractor could not be added.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="dialog-center-mobile max-h-[90dvh] max-w-md overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Add contractor (W-9 first)</DialogTitle>
          <DialogDescription>
            Start with a W-9. The contractor isn&apos;t on payroll until you Engage them with a start date and pay.
          </DialogDescription>
        </DialogHeader>
        <form
          className="space-y-3"
          onSubmit={(event) => {
            event.preventDefault();
            if (!missing) void submit();
          }}
        >
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <Input label="First name" value={form.first_name} onChange={(e) => set('first_name', e.target.value)} required />
            <Input label="Last name" value={form.last_name} onChange={(e) => set('last_name', e.target.value)} required />
          </div>
          <Select
            label="Contractor type"
            value={form.contractor_type}
            onChange={(e) => set('contractor_type', e.target.value as NewContractorInput['contractor_type'])}
            options={[{ value: 'individual', label: 'Individual' }, { value: 'business', label: 'Business' }]}
          />
          {business && (
            <Input label="Business name" value={form.business_name ?? ''} onChange={(e) => set('business_name', e.target.value)} required />
          )}
          <Input label="Email for the W-9 link" type="email" autoComplete="off" value={form.email}
            onChange={(e) => set('email', e.target.value)} required />
          {error && <Alert tone="error" role="alert">{error}</Alert>}
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" onClick={() => onOpenChange(false)}>Cancel</Button>
            <Button type="submit" disabled={saving || missing}>{saving ? 'Adding…' : 'Add contractor'}</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
