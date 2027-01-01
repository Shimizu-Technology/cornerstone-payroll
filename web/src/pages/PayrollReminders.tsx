import { formatGuamDateTime } from '@/lib/utils';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useState, useEffect, useCallback } from 'react';
import { Bell, Plus, X, Send, History, Mail, Clock, AlertTriangle, ChevronDown } from 'lucide-react';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany, isTestWorkspaceCompany } from '@/lib/company-write-access';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { NumericInput } from '@/components/ui/numeric-input';
import { Card, CardContent } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { payrollReminderApi } from '@/services/api';
import type { PayrollReminderConfig, PayrollReminderLog } from '@/services/api';

const REMINDER_TYPES: Record<string, { label: string; variant: 'danger' | 'info' | 'warning' | 'default' }> = {
  overdue: { label: 'Payroll is late', variant: 'danger' },
  create_payroll: { label: 'Start payroll', variant: 'info' },
  upcoming: { label: 'Payday coming up', variant: 'warning' },
  files_due: { label: 'Files due', variant: 'info' },
  approval_due: { label: 'Approve by', variant: 'warning' },
  client_approval_due: { label: 'Approve by', variant: 'warning' },
  pay_period_not_ready: { label: 'Next pay period not ready', variant: 'warning' },
};

const EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

function reminderType(type: string) {
  return REMINDER_TYPES[type] ?? { label: 'Reminder', variant: 'default' as const };
}

// Files due and Approve by keep the payday they were sent for; the pay
// period's current payday is shown alongside only when it has since changed.
function reminderPayday(log: PayrollReminderLog): { sent: string | null; current: string | null } {
  const current = log.pay_period?.pay_date ?? null;
  const sent = log.scheduled_pay_date ?? current ?? log.expected_pay_date;
  return { sent, current: log.scheduled_pay_date && current && current !== log.scheduled_pay_date ? current : null };
}

function reminderPeriod(log: PayrollReminderLog): string | null {
  if (log.pay_period) return formatDateRange(log.pay_period.start_date, log.pay_period.end_date);
  if (log.cycle_start_date && log.cycle_end_date) return formatDateRange(log.cycle_start_date, log.cycle_end_date);
  return null;
}

export default function PayrollReminders() {
  const { activeCompany, activeCompanyId } = useCompany();
  const [scopeCompanyId] = useState(activeCompanyId);
  const canConfigure = scopeCompanyId === activeCompanyId && canWriteCompany(activeCompany, 'manage_client_configuration');
  const canSendTest = canConfigure && !isTestWorkspaceCompany(activeCompany);
  const [config, setConfig] = useState<PayrollReminderConfig | null>(null);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [testing, setTesting] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [success, setSuccess] = useState<string | null>(null);

  // Editable form state
  const [enabled, setEnabled] = useState(false);
  const [recipients, setRecipients] = useState<string[]>([]);
  const [newEmail, setNewEmail] = useState('');
  const [daysBefore, setDaysBefore] = useState(3);
  // The days box is empty while someone types a new number. It goes back to daysBefore when they leave it.
  const [daysBlank, setDaysBlank] = useState(false);
  const [sendOverdue, setSendOverdue] = useState(true);

  // Logs
  const [logs, setLogs] = useState<PayrollReminderLog[]>([]);
  const [logsLoading, setLogsLoading] = useState(false);
  const [showLogs, setShowLogs] = useState(false);

  const loadConfig = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const data = await payrollReminderApi.getConfig();
      const c = data.payroll_reminder_config;
      setConfig(c);
      setEnabled(c.enabled);
      setRecipients(c.recipients || []);
      setDaysBefore(c.days_before_due);
      setSendOverdue(c.send_overdue_alerts);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Something went wrong on our side.');
    } finally {
      setLoading(false);
    }
  }, [setError]);

  useEffect(() => {
    loadConfig();
  }, [loadConfig]);

  const loadLogs = async () => {
    setLogsLoading(true);
    try {
      const data = await payrollReminderApi.getLogs();
      setLogs(data.logs);
    } catch {
      // Silently handle - logs are non-critical
    } finally {
      setLogsLoading(false);
    }
  };

  const handleSave = async () => {
    if (!canConfigure) return;
    setSaving(true);
    setError(null);
    setSuccess(null);

    // An address still in the box is saved with the rest: Add isn't needed first.
    const typed = newEmail.trim().toLowerCase();
    if (typed && !EMAIL_PATTERN.test(typed)) {
      setError(`Check the email address you typed: ${newEmail.trim()}. Fix it or clear the box, then save.`);
      setSaving(false);
      return;
    }
    const nextRecipients = typed && !recipients.includes(typed) ? [...recipients, typed] : recipients;
    if (enabled && nextRecipients.length === 0) {
      setError('Add at least one email address, or turn reminders off.');
      setSaving(false);
      return;
    }

    try {
      const data = await payrollReminderApi.updateConfig({
        enabled,
        recipients: nextRecipients,
        days_before_due: daysBefore,
        send_overdue_alerts: sendOverdue,
      });
      setConfig(data.payroll_reminder_config);
      setRecipients(data.payroll_reminder_config.recipients || []);
      setNewEmail('');
      setSuccess('Reminders saved.');
      setTimeout(() => setSuccess(null), 4000);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to save settings');
    } finally {
      setSaving(false);
    }
  };

  const handleSendTest = async () => {
    if (!canSendTest) return;
    setTesting(true);
    setError(null);
    setSuccess(null);

    try {
      const data = await payrollReminderApi.sendTest();
      setSuccess(data.message);
      setTimeout(() => setSuccess(null), 4000);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to send test email');
    } finally {
      setTesting(false);
    }
  };

  const addRecipient = () => {
    const email = newEmail.trim().toLowerCase();
    if (!email) return;
    if (!EMAIL_PATTERN.test(email)) {
      setError('Please enter a valid email address.');
      return;
    }
    if (recipients.includes(email)) {
      setError('This email is already in the recipients list.');
      return;
    }
    setRecipients([...recipients, email]);
    setNewEmail('');
    setError(null);
  };

  const removeRecipient = (email: string) => {
    setRecipients(recipients.filter((r) => r !== email));
  };

  const handleKeyDown = (e: React.KeyboardEvent) => {
    if (e.key === 'Enter') {
      e.preventDefault();
      addRecipient();
    }
  };

  if (loading) {
    return (
      <div className="flex min-h-screen items-center justify-center">
        <div className="h-8 w-8 animate-spin rounded-full border-4 border-blue-600 border-t-transparent" />
      </div>
    );
  }

  // Nothing to show or save without the real settings: the form would hold made-up starting values.
  if (!config) {
    return (
      <div className="min-h-screen bg-neutral-50/60">
        <Header title="Payroll reminders" description="Emails that go out by themselves before a payroll deadline, and when payroll is late." />
        <div className="mx-auto max-w-3xl space-y-4 px-4 py-8 sm:px-6 lg:px-8">
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={`These settings didn’t load. ${error ?? ''}`.trim()} />
          <Button variant="outline" onClick={() => void loadConfig()}>Try again</Button>
        </div>
      </div>
    );
  }

  // Notes describe the saved list; an address added since has none until saved.
  const notesByEmail = new Map((config.recipient_notes ?? []).map((row) => [row.email, row]));

  const typedEmail = newEmail.trim();
  const hasChanges =
    typedEmail !== '' ||
    enabled !== config.enabled ||
    daysBefore !== config.days_before_due ||
    sendOverdue !== config.send_overdue_alerts ||
    JSON.stringify(recipients) !== JSON.stringify(config.recipients || []);
  const saveStatus = !canConfigure ? 'You can see these settings, but your login can’t change them.'
    : typedEmail ? 'The email address you typed isn’t saved yet. Save reminders adds it.'
      : hasChanges ? 'Your changes aren’t saved yet.'
        : daysBlank ? `Type how many days before, or leave it at ${daysBefore}.`
          : 'Everything is saved.';

  return (
    <div className="min-h-screen bg-neutral-50/60">
      <Header
        title="Payroll reminders"
        description="Emails that go out by themselves before a payroll deadline, and when payroll is late."
      />

      <div className="mx-auto max-w-3xl space-y-6 px-4 py-8 sm:px-6 lg:px-8">
        {/* Status messages */}
        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />
        )}
        {success && (
          <ActionFeedback tone="success" message={success} />
        )}

        {/* Nobody on the saved list gets reminders: said first, not only beside each address */}
        {config?.enabled && config.reach_warning && (
          <div role="status" className="flex items-start gap-3 rounded-lg border border-amber-300 bg-amber-50 p-4 text-sm text-amber-950">
            <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-amber-700" aria-hidden="true" />
            <p>{config.reach_warning}</p>
          </div>
        )}

        {/* Enable/Disable card */}
        <Card>
          <CardContent className="p-6">
            <div className="flex items-start justify-between gap-3">
              <div className="flex min-w-0 items-center gap-3">
                <div className={`flex h-10 w-10 items-center justify-center rounded-lg ${enabled ? 'bg-blue-100' : 'bg-neutral-100'}`}>
                  <Bell className={`h-5 w-5 ${enabled ? 'text-blue-600' : 'text-neutral-400'}`} />
                </div>
                <div className="min-w-0">
                  <h3 className="text-base font-semibold text-neutral-900">Email Reminders</h3>
                  <p className="text-sm text-neutral-500">
                    {enabled ? 'On. Reminders are emailed automatically.' : 'Off. Nothing is emailed, but you can still set this up.'}
                  </p>
                </div>
              </div>
              <button
                type="button"
                role="switch"
                aria-checked={enabled}
                onClick={() => setEnabled(!enabled)}
                aria-label="Email reminders"
                className="relative inline-flex h-11 w-11 shrink-0 cursor-pointer items-center focus:outline-none focus:ring-2 focus:ring-blue-500 focus:ring-offset-2"
              >
                <span aria-hidden="true" className={`absolute inset-x-0 h-6 rounded-full transition-colors ${enabled ? 'bg-blue-600' : 'bg-neutral-200'}`} />
                <span
                  className={`pointer-events-none relative ml-0.5 inline-block h-5 w-5 transform rounded-full bg-white shadow transition duration-200 ease-in-out ${
                    enabled ? 'translate-x-5' : 'translate-x-0'
                  }`}
                />
              </button>
            </div>
          </CardContent>
        </Card>

        {/* Recipients card */}
        <Card>
          <CardContent className="space-y-4 p-6">
            <div className="flex items-center gap-2">
              <Mail className="h-4 w-4 text-neutral-500" />
              <Label className="text-base font-semibold text-neutral-900">Recipients</Label>
            </div>
            <p className="text-sm text-neutral-500">
              Who gets the reminders for this company.
            </p>

            {recipients.length === 0 && (
              <p className="rounded-lg bg-neutral-50 p-3 text-sm text-neutral-700">No one gets reminders yet. Add an email address below.</p>
            )}

            {/* Recipients, each with why it gets less than the full reminder (or nothing) */}
            {recipients.length > 0 && (
              <ul className="space-y-2" aria-label="Reminder recipients">
                {recipients.map((email) => {
                  const note = notesByEmail.get(email);
                  const noteId = note ? `recipient-note-${recipients.indexOf(email)}` : undefined;
                  return (
                    <li key={email} className="flex flex-col items-start gap-1 sm:flex-row sm:items-center sm:gap-3">
                      <span
                        className={`inline-flex min-w-0 max-w-full items-center gap-1.5 rounded-full px-3 py-1 text-sm font-medium sm:shrink-0 ${
                          note?.gets_nothing ? 'bg-amber-50 text-amber-900' : 'bg-blue-50 text-blue-700'
                        }`}
                      >
                        <span className="min-w-0 break-all">{email}</span>
                        <button
                          type="button"
                          onClick={() => removeRecipient(email)}
                          aria-label={`Remove ${email}`}
                          aria-describedby={noteId}
                          className="flex h-9 w-9 shrink-0 items-center justify-center rounded-full hover:bg-blue-200/60"
                        >
                          <X className="h-3.5 w-3.5" />
                        </button>
                      </span>
                      {note && (
                        <p id={noteId} className={`flex min-w-0 flex-1 items-start gap-1.5 px-1 text-xs leading-5 ${note.gets_nothing ? 'text-amber-800' : 'text-neutral-600'}`}>
                          {note.gets_nothing && <AlertTriangle className="mt-0.5 h-3.5 w-3.5 shrink-0" aria-hidden="true" />}
                          <span>{note.note}</span>
                        </p>
                      )}
                    </li>
                  );
                })}
              </ul>
            )}

            {/* Add email input */}
            <div className="flex flex-col gap-2 sm:flex-row">
              <Input
                type="email"
                aria-label="Reminder recipient email"
                placeholder="name@company.com"
                value={newEmail}
                onChange={(e) => setNewEmail(e.target.value)}
                onKeyDown={handleKeyDown}
                className="min-w-0 flex-1"
              />
              <Button
                type="button"
                variant="outline"
                onClick={addRecipient}
                disabled={!newEmail.trim()}
              >
                <Plus className="mr-1.5 h-4 w-4" />
                Add
              </Button>
            </div>
          </CardContent>
        </Card>

        {/* Schedule settings card */}
        <Card>
          <CardContent className="space-y-5 p-6">
            <div className="flex items-center gap-2">
              <Clock className="h-4 w-4 text-neutral-500" />
              <Label className="text-base font-semibold text-neutral-900">When to send them</Label>
            </div>

            {/* Days before due */}
            <div className="space-y-2">
              <Label htmlFor="days-before" className="text-sm font-medium text-neutral-700">
                Send reminder
              </Label>
              <div className="flex items-center gap-2">
                <NumericInput
                  id="days-before"
                  value={daysBefore}
                  onValueChange={(value) => setDaysBefore(Math.max(1, Math.min(14, Math.round(value ?? 1))))}
                  min={1}
                  max={14}
                  fixedDecimalsOnBlur={0}
                  restoreOnEmpty
                  onInput={(event) => setDaysBlank(event.currentTarget.value.trim() === '')}
                  onBlur={() => setDaysBlank(false)}
                  className="w-20"
                  inputMode="numeric"
                />
                <span className="text-sm text-neutral-600">{config?.firm_ops_enabled ? 'day(s) before Files due and Approve by' : 'day(s) before the pay date'}</span>
              </div>
              <p className="text-sm text-neutral-600">
                {config?.firm_ops_enabled
                  ? 'We email once before files are due, and once before approval is due, if they’re still waiting.'
                  : 'We email once before payday if payroll isn’t finished.'}
              </p>
            </div>

            {/* Overdue alerts */}
            <div className="flex items-start gap-3 rounded-lg border border-neutral-200 p-4">
              <div className="pt-0.5">
                <input
                  type="checkbox"
                  id="send-overdue"
                  checked={sendOverdue}
                  onChange={(e) => setSendOverdue(e.target.checked)}
                  className="h-4 w-4 rounded border-neutral-300 text-blue-600 focus:ring-blue-500"
                />
              </div>
              <div>
                <label htmlFor="send-overdue" className="text-sm font-medium text-neutral-900 cursor-pointer">
                  Also email when payroll is late
                </label>
                <p className="mt-0.5 text-xs text-neutral-500">
                  One more email if payroll still isn’t finished after payday.
                </p>
              </div>
            </div>

            <details className="group rounded-lg border border-neutral-200">
              <summary className="flex min-h-11 cursor-pointer list-none items-center justify-between gap-3 rounded-lg px-4 py-2 text-sm font-semibold text-neutral-900 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 [&::-webkit-details-marker]:hidden">
                How reminders work
                <ChevronDown className="h-4 w-4 shrink-0 text-neutral-500 transition-transform group-open:rotate-180" aria-hidden="true" />
              </summary>
              <ul className="list-disc space-y-2 border-t border-neutral-200 py-3 pl-8 pr-4 text-sm leading-6 text-neutral-700">
                <li>Payroll checks every day at 7 AM, using this company’s pay schedule. Each reminder goes out once per pay period.</li>
                {config?.firm_ops_enabled ? <>
                  <li><strong>Files due</strong> goes out while files are still needed, including a file you asked for again.</li>
                  <li><strong>Approve by</strong> goes out while a payroll waits for the client to approve it, once for each payroll and approval date.</li>
                  <li>Clients who can only view don’t get these two. They can’t send files or approve payroll.</li>
                </> : <>
                  <li><strong>Start payroll</strong> goes out when it’s time for the next pay period and no one has started it.</li>
                  <li><strong>Payday coming up</strong> goes out when payroll is started but not finished and payday is near.</li>
                </>}
                <li><strong>Payroll is late</strong> goes out if payroll still isn’t finished after payday.</li>
                <li><strong>Next pay period not ready</strong> is for clients whose hours come from a time clock. It goes out 5 days before their time cutoff if the payroll is missing or the cutoff isn’t set on the time clock yet.</li>
                <li>Only people who can open this company get the full email. An address with no login gets a short one without company names or details. Two spellings of the same Gmail address get one email.</li>
                <li>If an email can’t be delivered, See sent reminders shows it. It isn’t sent again.</li>
              </ul>
            </details>
          </CardContent>
        </Card>

        <div className="flex flex-col gap-3 sm:flex-row sm:flex-wrap">
          {config?.enabled && recipients.length > 0 && (
            <Button variant="outline" onClick={handleSendTest} disabled={testing || !canSendTest}>
              <Send className="mr-1.5 h-4 w-4" />
              {testing ? 'Sending...' : 'Send a test email'}
            </Button>
          )}

          <Button
            variant="outline"
            onClick={() => {
              setShowLogs(!showLogs);
              if (!showLogs) loadLogs();
            }}
          >
            <History className="mr-1.5 h-4 w-4" />
            {showLogs ? 'Hide sent reminders' : 'See sent reminders'}
          </Button>
        </div>

        {/* Sent logs section */}
        {showLogs && (
          <Card>
            <CardContent className="p-6">
              <h3 className="mb-4 text-base font-semibold text-neutral-900">Sent reminders</h3>

              {logsLoading ? (
                <div className="flex justify-center py-8">
                  <div className="h-6 w-6 animate-spin rounded-full border-2 border-blue-600 border-t-transparent" />
                </div>
              ) : logs.length === 0 ? (
                <p className="py-8 text-center text-sm text-neutral-400">
                  No reminders have been sent yet.
                </p>
              ) : (
                <>
                <div className="space-y-3 sm:hidden">
                  {logs.map((log) => {
                    const type = reminderType(log.reminder_type);
                    const payday = reminderPayday(log);
                    const period = reminderPeriod(log);
                    return (
                      <div key={log.id} className="rounded-xl border border-neutral-200 p-4">
                        <div className="flex items-start justify-between gap-3">
                          <Badge variant={type.variant}>{type.label}</Badge>
                          <span className="text-right text-xs text-neutral-500">{formatGuamDateTime(log.sent_at)}</span>
                        </div>
                        <p className="mt-3 text-sm text-neutral-700">Pay date: {payday.sent ? formatDate(payday.sent) : '—'}</p>
                        {payday.current && <p className="mt-1 text-xs text-neutral-500">Pay date is now {formatDate(payday.current)}</p>}
                        <p className="mt-1 text-sm text-neutral-700">Period: {period ?? 'Not yet created'}{!log.pay_period && period ? ' (pay period not created when sent)' : ''}</p>
                        <p className="mt-3 break-all text-xs text-neutral-500">Sent to {log.recipients_snapshot.join(', ') || 'no one yet'}</p>
                        {!!log.not_delivered_recipients?.length && <p className="mt-1 break-all text-xs text-danger-800">Not delivered: {log.not_delivered_recipients.join(', ')}</p>}
                        {!!log.delivery_unknown_recipients?.length && <p className="mt-1 break-all text-xs text-warning-800">Delivery unknown: {log.delivery_unknown_recipients.join(', ')}</p>}
                        {!!log.skipped_recipients?.not_needed?.length && <p className="mt-1 break-all text-xs text-neutral-500">Skipped — no longer needed: {log.skipped_recipients?.not_needed?.join(', ')}</p>}
                        {!!log.skipped_recipients?.removed?.length && <p className="mt-1 break-all text-xs text-neutral-500">Skipped — removed: {log.skipped_recipients?.removed?.join(', ')}</p>}
                        {!!log.skipped_recipients?.no_access?.length && <p className="mt-1 break-all text-xs text-neutral-500">Skipped — can't open this company: {log.skipped_recipients?.no_access?.join(', ')}</p>}
                      </div>
                    );
                  })}
                </div>
                <div className="hidden overflow-x-auto sm:block">
                  <Table>
                    <TableHeader>
                      <TableRow>
                        <TableHead>Type</TableHead>
                        <TableHead>Pay Period</TableHead>
                        <TableHead>Pay Date</TableHead>
                        <TableHead>Sent At</TableHead>
                        <TableHead>Recipients</TableHead>
                      </TableRow>
                    </TableHeader>
                    <TableBody>
                      {logs.map((log) => {
                        const type = reminderType(log.reminder_type);
                        const payday = reminderPayday(log);
                        const period = reminderPeriod(log);

                        return (
                          <TableRow key={log.id}>
                            <TableCell>
                              <Badge variant={type.variant}>{type.label}</Badge>
                            </TableCell>
                            <TableCell className="text-sm">
                              {period ? (
                                <>
                                  {period}
                                  {!log.pay_period && <span className="block text-xs text-neutral-500">Pay period not created when sent</span>}
                                </>
                              ) : (
                                <span className="text-neutral-400 italic">Not yet created</span>
                              )}
                            </TableCell>
                            <TableCell className="text-sm">
                              {payday.sent ? formatDate(payday.sent) : '—'}
                              {payday.current && <span className="block text-xs text-neutral-500">Now {formatDate(payday.current)}</span>}
                            </TableCell>
                            <TableCell className="text-sm text-neutral-500">
                              {formatGuamDateTime(log.sent_at)}
                            </TableCell>
                            <TableCell className="text-sm text-neutral-500">
                              {log.recipients_snapshot.join(', ') || 'No one yet'}
                              {!!log.not_delivered_recipients?.length && <span className="block text-xs text-danger-800">Not delivered: {log.not_delivered_recipients.join(', ')}</span>}
                              {!!log.delivery_unknown_recipients?.length && <span className="block text-xs text-warning-800">Delivery unknown: {log.delivery_unknown_recipients.join(', ')}</span>}
                              {!!log.skipped_recipients?.not_needed?.length && <span className="block text-xs text-neutral-500">Skipped — no longer needed: {log.skipped_recipients?.not_needed?.join(', ')}</span>}
                              {!!log.skipped_recipients?.removed?.length && <span className="block text-xs text-neutral-500">Skipped — removed: {log.skipped_recipients?.removed?.join(', ')}</span>}
                              {!!log.skipped_recipients?.no_access?.length && <span className="block text-xs text-neutral-500">Skipped — can't open this company: {log.skipped_recipients?.no_access?.join(', ')}</span>}
                            </TableCell>
                          </TableRow>
                        );
                      })}
                    </TableBody>
                  </Table>
                </div>
                </>
              )}
            </CardContent>
          </Card>
        )}

        {/* Only Save stays in view, so the bar covers little of a phone. */}
        <div className="sticky bottom-0 z-10 -mx-4 flex flex-wrap items-center justify-between gap-3 border-t border-neutral-200 bg-white/95 px-4 py-3 backdrop-blur sm:mx-0 sm:rounded-xl sm:border">
          <p role="status" className="text-sm text-neutral-700">
            {saveStatus}
          </p>
          <Button onClick={handleSave} disabled={saving || !hasChanges || !canConfigure}>
            {saving ? 'Saving...' : 'Save reminders'}
          </Button>
        </div>
      </div>
    </div>
  );
}
