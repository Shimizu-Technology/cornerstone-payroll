import { useEffect, useRef, useState } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { formatDate } from '@/lib/display-date';
import { useGuamToday } from '@/lib/useGuamToday';
import { formatGuamDate, payFrequencyLabels } from '@/lib/utils';
import {
  onboardingApi,
  type ContractorOnboardingState,
  type EngageInput,
  type OnboardingAudience,
} from '@/services/onboarding-requests';

interface W9IntakePanelProps {
  companyId: number;
  employeeId: number;
  audience: OnboardingAudience;
  onboarding: ContractorOnboardingState;
  readOnly?: boolean;
  /** False while the company's digital W-9 is off, so nothing points at sending one. */
  canSendW9?: boolean;
  /** Reload the W-9 overview and the page after a change. */
  onChanged: () => void | Promise<void>;
}

const msg = (err: unknown) => (err instanceof Error ? err.message : 'The request could not be completed.');

/**
 * Onboarding state on the contractor's W-9 section (spec v5 §3.1, §8.2,
 * §8.4): the open W-9 request, the "reached the wrong person" notice, and,
 * for a pre-engagement contractor, Engage and Close intake.
 */
export function W9IntakePanel({ companyId, employeeId, audience, onboarding, readOnly = false, canSendW9 = true, onChanged }: W9IntakePanelProps) {
  const { permissions, w9_intake: intake, open_request: openRequest, quarantined_at: quarantinedAt } = onboarding;
  const [busy, setBusy] = useState<'cancel' | 'close' | null>(null);
  const [error, setError] = useState('');
  const [engageOpen, setEngageOpen] = useState(false);
  const [confirmClose, setConfirmClose] = useState(false);

  const closed = Boolean(intake?.closed_at);
  const canEngage = !readOnly && Boolean(intake) && !closed && permissions.engage;
  const canClose = !readOnly && Boolean(intake) && !closed && permissions.close_intake;
  const canCancel = !readOnly && Boolean(openRequest) && permissions.cancel_request;

  async function cancelRequest() {
    if (!openRequest) return;
    setBusy('cancel');
    setError('');
    try {
      await onboardingApi.cancelRequest(companyId, audience, openRequest.id);
      await onChanged();
    } catch (err) {
      setError(msg(err));
    } finally {
      setBusy(null);
    }
  }

  async function closeIntake() {
    setBusy('close');
    setError('');
    try {
      await onboardingApi.closeIntake(companyId, audience, employeeId);
      setConfirmClose(false);
      await onChanged();
    } catch (err) {
      setError(msg(err));
    } finally {
      setBusy(null);
    }
  }

  if (!intake && !openRequest && !quarantinedAt) return null;

  return (
    <div className="space-y-3 rounded-xl border border-neutral-200 p-4" data-testid="w9-intake-panel">
      <div className="flex flex-wrap items-center gap-2">
        <h4 className="text-sm font-semibold text-neutral-900">W-9 request</h4>
        {intake && !closed && <Badge variant="warning">Pre-engagement · not on payroll</Badge>}
        {closed && <Badge variant="default">Intake closed</Badge>}
        {intake?.w9_applied && <Badge variant="success">W-9 applied</Badge>}
      </div>

      {quarantinedAt && (
        <Alert tone="warning" data-testid="w9-quarantined-notice">
          <span className="font-medium">Reached the wrong person</span> · {formatGuamDate(quarantinedAt)}. The signed form is closed.
          Fix the address in the contractor&apos;s profile{canSendW9 ? ', then resend the W-9 below' : ''}.
        </Alert>
      )}

      {openRequest && (
        <div className="flex flex-wrap items-center justify-between gap-2 text-sm">
          <p className="text-neutral-700">
            Requested {formatGuamDate(openRequest.requested_at)}
            {openRequest.due_on ? ` · due ${formatDate(openRequest.due_on)}` : ''}
          </p>
          {canCancel && (
            <Button type="button" size="sm" variant="ghost" disabled={busy !== null} onClick={() => void cancelRequest()}>
              {busy === 'cancel' ? 'Cancelling…' : 'Cancel request'}
            </Button>
          )}
        </div>
      )}

      {intake && !closed && (
        <p className="text-xs text-neutral-600">
          {intake.w9_applied
            ? 'The W-9 is applied. Engage to add pay and put this contractor on payroll.'
            : 'Engage after the W-9 is applied. Without one, Engage needs the taxpayer ID and a reason.'}
        </p>
      )}

      {error && <Alert tone="error" role="alert">{error}</Alert>}

      {(canEngage || canClose) && (
        <div className="flex flex-col gap-2 sm:flex-row">
          {canEngage && (
            <Button type="button" size="sm" className="w-full sm:w-auto" onClick={() => setEngageOpen(true)}>
              Engage
            </Button>
          )}
          {canClose && (
            <Button type="button" size="sm" variant="outline" className="w-full sm:w-auto" disabled={busy !== null}
              onClick={() => setConfirmClose(true)}>
              Close intake
            </Button>
          )}
        </div>
      )}

      {intake && (
        <EngageDialog
          open={engageOpen}
          onOpenChange={setEngageOpen}
          companyId={companyId}
          employeeId={employeeId}
          audience={audience}
          w9Applied={intake.w9_applied}
          onEngaged={async () => {
            setEngageOpen(false);
            await onChanged();
          }}
        />
      )}

      <Dialog open={confirmClose} onOpenChange={setConfirmClose}>
        <DialogContent className="dialog-center-mobile max-w-md">
          <DialogHeader>
            <DialogTitle>Close this intake?</DialogTitle>
            <DialogDescription>
              The W-9 link stops working and the request is cancelled. The record stays, off payroll. You can&apos;t send another link to it.
            </DialogDescription>
          </DialogHeader>
          {error && <Alert tone="error" role="alert">{error}</Alert>}
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" onClick={() => setConfirmClose(false)}>Keep it open</Button>
            <Button type="button" variant="danger" disabled={busy !== null} onClick={() => void closeIntake()}>
              {busy === 'close' ? 'Closing…' : 'Close intake'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}

interface EngageDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  companyId: number;
  employeeId: number;
  audience: OnboardingAudience;
  w9Applied: boolean;
  onEngaged: () => void | Promise<void>;
}

const FREQUENCY_OPTIONS = Object.entries(payFrequencyLabels).map(([value, label]) => ({ value, label }));

const TIN_TYPE_OPTIONS = [
  { value: '', label: 'Choose one' },
  { value: 'ssn', label: 'SSN' },
  { value: 'itin', label: 'ITIN' },
  { value: 'ein', label: 'EIN' },
];

/** Sent only while there is no applied W-9. */
const OVERRIDE_FIELDS = [
  'tin', 'tin_type', 'override_reason', 'address_line1', 'address_line2', 'city', 'state', 'zip',
] as const;

export function EngageDialog({ open, onOpenChange, companyId, employeeId, audience, w9Applied, onEngaged }: EngageDialogProps) {
  // Guam's today until someone picks a date.
  const guamToday = useGuamToday();
  const [pickedHireDate, setPickedHireDate] = useState<string | null>(null);
  const hireDate = pickedHireDate ?? guamToday;
  const [form, setForm] = useState<Omit<EngageInput, 'tin' | 'hire_date'>>({
    contractor_pay_type: 'flat_fee',
    pay_rate: '',
    pay_frequency: 'biweekly',
  });
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  // The taxpayer ID stays in its own input and is read only to send it. State
  // knows whether one is entered, never what it is.
  const tinRef = useRef<HTMLInputElement>(null);
  const [hasTin, setHasTin] = useState(false);
  const set = <K extends keyof typeof form>(key: K, value: (typeof form)[K]) => setForm((prev) => ({ ...prev, [key]: value }));

  function clearTin() {
    if (tinRef.current) tinRef.current.value = '';
    setHasTin(false);
  }

  // The input unmounts when the dialog closes or the W-9 is applied.
  useEffect(() => {
    if (!open || w9Applied) setHasTin(false);
  }, [open, w9Applied]);

  const missing = !hireDate || !form.pay_rate.trim()
    || (!w9Applied && (!form.tin_type || !hasTin || !form.override_reason?.trim() || !form.address_line1?.trim()
      || !form.city?.trim() || !form.state?.trim() || !form.zip?.trim()));

  async function submit() {
    setSaving(true);
    setError('');
    try {
      const body: EngageInput = { ...form, hire_date: hireDate };
      // What was typed before the W-9 was applied must not replace it.
      if (w9Applied) OVERRIDE_FIELDS.forEach((field) => delete body[field]);
      else body.tin = tinRef.current?.value ?? '';
      await onboardingApi.engage(companyId, audience, employeeId, body);
      clearTin();
      await onEngaged();
    } catch (err) {
      setError(msg(err));
    } finally {
      setSaving(false);
    }
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="dialog-center-mobile max-h-[90dvh] max-w-lg overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Engage contractor</DialogTitle>
          <DialogDescription>
            {w9Applied
              ? 'Add the start date and pay. The contractor goes on payroll.'
              : 'No W-9 is applied yet. Enter the taxpayer ID and address from a W-9 you hold, and say why. Cornerstone will still follow up for the W-9.'}
          </DialogDescription>
        </DialogHeader>
        <form
          className="space-y-3"
          onSubmit={(event) => {
            event.preventDefault();
            if (!missing) void submit();
          }}
        >
          <Input label="Start date" type="date" value={hireDate} onChange={(e) => setPickedHireDate(e.target.value)} required />
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <Select
              label="Pay type"
              value={form.contractor_pay_type}
              onChange={(e) => set('contractor_pay_type', e.target.value as EngageInput['contractor_pay_type'])}
              options={[{ value: 'flat_fee', label: 'Flat fee' }, { value: 'hourly', label: 'Hourly' }]}
            />
            <Input
              label={form.contractor_pay_type === 'hourly' ? 'Hourly rate' : 'Amount per pay period'}
              inputMode="decimal"
              value={form.pay_rate}
              onChange={(e) => set('pay_rate', e.target.value)}
              required
            />
          </div>
          <Select label="Pay frequency" value={form.pay_frequency} onChange={(e) => set('pay_frequency', e.target.value)}
            options={FREQUENCY_OPTIONS} />
          {!w9Applied && (
            <>
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                <Select
                  label="Taxpayer ID type"
                  value={form.tin_type ?? ''}
                  onChange={(e) => set('tin_type', (e.target.value || undefined) as EngageInput['tin_type'])}
                  options={TIN_TYPE_OPTIONS}
                  required
                />
                <Input label="Taxpayer ID" autoComplete="off" inputMode="numeric" ref={tinRef} defaultValue=""
                  onChange={(e) => setHasTin(e.target.value.trim() !== '')} required />
              </div>
              {form.tin_type === 'ein' && (
                <p className="text-xs text-neutral-600">
                  An individual with an EIN is filed as a business under their own legal name.
                </p>
              )}
              <Textarea aria-label="Why there's no applied W-9" placeholder="Why there's no applied W-9 (no taxpayer IDs here)"
                maxLength={500} value={form.override_reason ?? ''} onChange={(e) => set('override_reason', e.target.value)} />
              <Input label="Street address" value={form.address_line1 ?? ''} onChange={(e) => set('address_line1', e.target.value)} required />
              <Input label="Address line 2 (optional)" value={form.address_line2 ?? ''} onChange={(e) => set('address_line2', e.target.value)} />
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
                <Input label="City" value={form.city ?? ''} onChange={(e) => set('city', e.target.value)} required />
                <Input label="State" value={form.state ?? ''} onChange={(e) => set('state', e.target.value)} required />
                <Input label="ZIP" inputMode="numeric" value={form.zip ?? ''} onChange={(e) => set('zip', e.target.value)} required />
              </div>
            </>
          )}
          {error && <Alert tone="error" role="alert">{error}</Alert>}
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" onClick={() => { clearTin(); onOpenChange(false); }}>Cancel</Button>
            <Button type="submit" disabled={saving || missing}>{saving ? 'Engaging…' : 'Engage'}</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
