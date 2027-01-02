import { useEffect, useRef, useState, type ReactElement, type RefObject } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { notifyTimekeepingLiveChange } from '@/lib/timekeeping-live-refresh';
import { ApiError } from '@/services/api';
import { formatGuamInstant } from '@/lib/guam-instant';
import { guamLocalToIso, isoToGuamLocal } from '@/services/timekeeping-schedule';
import { openBreakNote, type ClockOutApi, type ClockOutResult, type ClockOutTarget } from '@/services/timekeeping-supervisor-clock-out';

interface ClockOutDialogProps {
  target: ClockOutTarget | null;
  clockOut: ClockOutApi;
  onClose: () => void;
  /** Runs after the shift is closed; the dialog has already closed itself. */
  onDone: (result: ClockOutResult, target: ClockOutTarget) => void;
  returnFocusRef?: RefObject<HTMLElement | null>;
}

function newActionKey(): string {
  return `supervisor-out-${globalThis.crypto?.randomUUID?.() ?? `${Date.now()}-${Math.random().toString(36).slice(2)}`}`;
}

function errorCode(err: unknown): string | null {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return null;
  const code = (err.data as Record<string, unknown>).code;
  return typeof code === 'string' ? code : null;
}

function errorMessage(err: unknown): string {
  if (errorCode(err) === 'action_key_conflict') {
    return 'This clock-out was already sent with different details. Check the time and reason, then try again.';
  }
  if (err instanceof ApiError && err.status >= 500) return 'The clock-out didn’t save. Try again.';
  return err instanceof Error && err.message ? err.message : 'The clock-out didn’t save. Try again.';
}

/**
 * Clock out someone who forgot: when they actually stopped (Guam time) and why. The punch is saved
 * under the reviewer's name with the reason, and the worker sees both in their time history.
 */
export function ClockOutDialog({ target, clockOut, onClose, onDone, returnFocusRef }: ClockOutDialogProps): ReactElement {
  const [day, setDay] = useState('');
  const [clock, setClock] = useState('');
  const [reason, setReason] = useState('');
  const [error, setError] = useState('');
  const [saving, setSaving] = useState(false);
  const actionKeyRef = useRef(newActionKey());
  // Set before the first await, so a second Enter in the same moment can't send it twice.
  const submittingRef = useRef(false);

  const targetKey = target?.shiftId ?? null;
  const forgotten = target?.forgotten === true;
  const clockedInAt = target?.clockedInAt ?? null;
  useEffect(() => {
    if (targetKey === null || clockedInAt === null) return;
    actionKeyRef.current = newActionKey();
    // Someone who forgot most likely stopped the day they started. Only the time is left to ask for.
    const [startDay, startClock] = isoToGuamLocal(forgotten ? clockedInAt : new Date().toISOString()).split('T');
    setDay(startDay);
    setClock(forgotten ? '' : startClock);
    setReason('');
    setError('');
  }, [clockedInAt, forgotten, targetKey]);

  const time = `${day}T${clock}`;
  const ready = day !== '' && clock !== '' && reason.trim() !== '';
  const breakNote = target ? openBreakNote(target, guamLocalToIso(time)) : null;

  async function submit(): Promise<void> {
    if (!target || submittingRef.current) return;
    const at = guamLocalToIso(time);
    if (!at) {
      setError('Enter when they stopped working.');
      return;
    }
    if (Date.parse(at) <= Date.parse(target.clockedInAt)) {
      setError(`Enter a time after they clocked in at ${formatGuamInstant(target.clockedInAt)}. If they worked past midnight, change the day.`);
      return;
    }
    submittingRef.current = true;
    setSaving(true);
    setError('');
    try {
      const result = await clockOut({
        employee_id: target.employeeId, shift_id: target.shiftId, action_key: actionKeyRef.current, clocked_out_at: at, reason: reason.trim(),
      });
      notifyTimekeepingLiveChange('clock_out');
      onDone(result, target);
    } catch (err) {
      // A refusal saved nothing, so the next try gets a new key. A network or server error keeps it,
      // so a retry can't close the shift twice.
      if (err instanceof ApiError && err.status >= 400 && err.status < 500) actionKeyRef.current = newActionKey();
      setError(errorMessage(err));
    } finally {
      submittingRef.current = false;
      setSaving(false);
    }
  }

  return (
    <Dialog open={target !== null} onOpenChange={(open) => { if (!open && !saving) onClose(); }} returnFocusRef={returnFocusRef}>
      <DialogContent className="w-full max-w-lg">
        <DialogHeader>
          <DialogTitle>Clock out {target?.name}</DialogTitle>
          <DialogDescription>
            {target ? `Clocked in at ${formatGuamInstant(target.clockedInAt)}. ` : ''}
            Enter when they actually stopped and why. It’s saved under your name, and {target?.name ?? 'they'} will see who clocked them out and why.
          </DialogDescription>
        </DialogHeader>
        <form
          className="space-y-3"
          onSubmit={(event) => {
            event.preventDefault();
            void submit();
          }}
        >
          {error && <Alert tone="error">{error}</Alert>}
          <fieldset className="text-sm">
            <legend className="mb-1 font-medium">When they stopped working (Guam time)</legend>
            <div className="grid grid-cols-1 gap-3 min-[360px]:grid-cols-2">
              <Input label="Time" type="time" value={clock} onChange={(event) => setClock(event.target.value)} required />
              <Input label="Day" type="date" value={day} onChange={(event) => setDay(event.target.value)} required />
            </div>
          </fieldset>
          <label className="block text-sm">
            <span className="mb-1 block font-medium">Reason</span>
            <Input
              value={reason}
              onChange={(event) => setReason(event.target.value)}
              maxLength={1000}
              placeholder="Forgot to clock out, left at 5"
              required
            />
          </label>
          {breakNote && <p data-testid="clock-out-break-note" className="text-sm text-neutral-700">{breakNote}</p>}
          {!saving && !ready && <p className="text-xs text-neutral-600">Enter the time and a reason to clock them out.</p>}
          <DialogFooter>
            <Button type="button" variant="outline" size="sm" disabled={saving} onClick={onClose}>Cancel</Button>
            <Button type="submit" size="sm" disabled={saving || !ready} loading={saving}>Clock out</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
