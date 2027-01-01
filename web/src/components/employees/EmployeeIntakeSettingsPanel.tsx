import { useFirmName } from '@/hooks/useFirmName';
import { useRef, useState } from 'react';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany } from '@/lib/company-write-access';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { useEmployeeIntakeSettings } from '@/hooks/useEmployeeIntakeSettings';
import { employeeIntakeApi } from '@/services/employee-intake-api';
import { formatGuamDateTime } from '@/lib/utils';

export function EmployeeIntakeSettingsPanel({ companyId, isClient, readOnly = false, quiet = false, startOpen = false, onClose }: {
  companyId: number; isClient: boolean; readOnly?: boolean;
  /** Show nothing while the normal rule applies; a temporary exception always shows. */
  quiet?: boolean;
  /** Opened on purpose from a menu: the form is ready and can be closed. */
  startOpen?: boolean;
  onClose?: () => void;
}) {
  const firm = useFirmName();
  const { activeCompany } = useCompany();
  const canAdministerClient = useSelectedCompanyCapability('manage_client_administration', companyId);
  const effectiveReadOnly = readOnly || !canAdministerClient || !canWriteCompany(activeCompany, 'manage_client_administration');
  const { settings, loading, error, reload } = useEmployeeIntakeSettings(companyId, isClient);
  const [reason, setReason] = useState('');
  const [hours, setHours] = useState('1');
  const [expanded, setExpanded] = useState(startOpen);
  const [savingScope, setSavingScope] = useState<number | null>(null);
  const [feedback, setFeedback] = useState<{ companyId: number; error?: string; success?: string } | null>(null);
  const companyRef = useRef(companyId);
  companyRef.current = companyId;
  const saving = savingScope === companyId;

  const save = async (enabled: boolean) => {
    if (effectiveReadOnly || !settings?.can_manage) return;
    const requestedCompany = companyId;
    setSavingScope(requestedCompany);
    setFeedback(null);
    try {
      await employeeIntakeApi.updateSettings(requestedCompany, {
        enabled,
        ...(enabled ? { reason: reason.trim(), duration_hours: Number(hours) } : {}),
      });
      if (companyRef.current !== requestedCompany) return;
      setReason('');
      await reload();
      if (companyRef.current !== requestedCompany) return;
      setFeedback({ companyId: requestedCompany, success: enabled ? 'Employees can be added with missing details for now.' : 'Full details are required for new employee entries again.' });
    } catch (caught) {
      if (companyRef.current === requestedCompany) setFeedback({ companyId: requestedCompany, error: caught instanceof Error ? caught.message : 'Could not update entry settings.' });
    } finally {
      setSavingScope((current) => current === requestedCompany ? null : current);
    }
  };

  if (loading && !settings) return quiet ? null : <p className="mb-4 text-sm text-neutral-500">Loading employee entry settings…</p>;
  if (error) return <div className="mb-4"><ActionFeedback tone="error" message={`Employee entry settings unavailable. Full details remain required. ${error}`} /><Button variant="outline" onClick={() => void reload()}>Retry entry settings</Button></div>;
  if (!settings || (quiet && !settings.enabled && feedback?.companyId !== companyId)) return null;

  return (
    <section className="mb-6 rounded-xl border border-neutral-200 bg-white p-4" aria-label="Employee entry requirements">
      <p className="font-semibold text-neutral-900">{settings.enabled ? 'Incomplete employee entry is temporarily enabled' : 'Full employee details required'}</p>
      <p className="mt-1 text-sm leading-6 text-neutral-600">{settings.enabled
        ? `Enabled by ${settings.enabled_by_name || 'an authorized operator'} until ${formatGuamDateTime(settings.expires_at || '')}. ${settings.reason || ''}`
        : isClient
          ? `Each new employee needs a Social Security number, date of birth, and address before ${firm} can pay them.`
          : 'An administrator or an accountant with Client management can temporarily allow missing personal details for this client.'}</p>
      {settings.enabled && <p className="mt-2 text-sm text-warning-800">Missing information stays on the employee checklist. Payroll documents and filing requirements still apply.</p>}
      {settings.can_manage && !effectiveReadOnly && (
        settings.enabled ? <Button className="mt-3" variant="outline" disabled={saving} onClick={() => void save(false)}>Require full details again</Button>
          : <div className="mt-3">
            {startOpen
              ? <p className="text-sm font-semibold text-neutral-900">Allow incomplete entry temporarily</p>
              : <Button variant="outline" aria-expanded={expanded} onClick={() => setExpanded((current) => !current)}>Allow incomplete entry temporarily</Button>}
            {expanded && <div className="mt-3 grid gap-3 sm:grid-cols-[minmax(0,1fr)_auto_auto] sm:items-end">
              <label className="text-sm font-medium text-neutral-700">Reason
                <Input autoFocus={startOpen} value={reason} maxLength={500} onChange={(event) => setReason(event.target.value)} placeholder="Employer has not provided the remaining information" />
              </label>
              <label className="text-sm font-medium text-neutral-700">Go back to full details after
                <Select value={hours} onChange={(event) => setHours(event.target.value)}><option value="1">1 hour</option><option value="4">4 hours</option><option value="24">24 hours</option></Select>
              </label>
              <Button disabled={saving || !reason.trim()} onClick={() => void save(true)}>{saving ? 'Saving…' : 'Allow it'}</Button>
            </div>}
          </div>
      )}
      {startOpen && onClose && !settings.enabled && <Button className="mt-3" variant="ghost" onClick={onClose}>Close</Button>}
      {feedback?.companyId === companyId && feedback.error && <ActionFeedback tone="error" message={feedback.error} />}
      {feedback?.companyId === companyId && feedback.success && <ActionFeedback tone="success" message={feedback.success} />}
    </section>
  );
}
