import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany } from '@/lib/company-write-access';
import { useEffect, useId, useRef, useState, type ReactElement } from 'react';
import { useAuth } from '@/contexts/AuthContext';
import { PAYMENT_METHOD_ID } from '@/lib/routes';
import { employeesApi } from '@/services/api';
import { employeePaymentDelivery } from '@/lib/employee-payment-delivery';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { ActionFeedback, useFeedback, useFeedbackState } from '@/components/ui/action-feedback';
import type { Employee, PaymentDeliveryMethod } from '@/types';

export function EmployeePaymentMethodPanel({ employee, onEmployeeReload }: { employee: Employee; onEmployeeReload: () => Promise<void> }): ReactElement {
  const { hasCapability } = useAuth();
  const { notify } = useFeedback();
  const [editing, setEditing] = useState(false);
  const [method, setMethod] = useState<PaymentDeliveryMethod>(employee.payment_delivery_method || 'paper_check');
  const [saving, setSaving] = useState(false);
  const [error, setError, errorAttempt] = useFeedbackState<string | null>(null);
  const scope = `${employee.company_id}:${employee.id}`;
  const noteId = useId();
  const activeRef = useRef(false);
  useEffect(() => { activeRef.current = true; return () => { activeRef.current = false; }; }, []);
  const scopeRef = useRef(scope);
  scopeRef.current = scope;
  const { activeCompany } = useCompany();
  const canChange = canWriteCompany(activeCompany) && hasCapability('payroll_operations');

  const save = async (): Promise<void> => {
    if (saving || !canChange || method === employee.payment_delivery_method) return;
    const savingScope = scope;
    setSaving(true);
    setError(null);
    let saved: Awaited<ReturnType<typeof employeesApi.update>>;
    try { saved = await employeesApi.update(employee.id, { payment_delivery_method: method }, employee.company_id); }
    catch (caught) {
      if (activeRef.current && scopeRef.current === savingScope) { setError(caught instanceof Error ? caught.message : 'Could not save the payment method.'); setSaving(false); }
      return;
    }
    if (!activeRef.current || scopeRef.current !== savingScope) return;
    notify({ tone: 'success', message: `${[employee.first_name, employee.middle_name, employee.last_name].filter(Boolean).join(' ')}: paid by ${method === 'direct_deposit' ? 'direct deposit' : 'paper check'} from now on. Payrolls already started keep the method they have. No bank transfer was sent.` });
    const reapprovals = saved.payment_method_review?.reapproval_pay_period_ids || [];
    if (reapprovals.length) notify({ tone: 'warning', message: `The delivery choices were preserved. Review and approve pay runs ${reapprovals.map(id => `#${id}`).join(', ')} again before processing; their older payment-method snapshots were updated.` });
    setSaving(false);
    setEditing(false);
    try { await onEmployeeReload(); }
    catch { notify({ tone: 'warning', message: 'The payment method was saved, but the employee screen could not refresh. Reload to see the saved setting.' }); }
  };

  return <Card id={PAYMENT_METHOD_ID} tabIndex={-1} className="scroll-mt-28">
    <CardHeader><CardTitle>Payment method</CardTitle><p className="mt-2 text-sm leading-6 text-neutral-600">Choose how they’re paid from now on. To change a payroll that’s already started, use Change payment method in that pay run.</p></CardHeader>
    <CardContent className="space-y-4">
      <p className="font-semibold text-neutral-950">How they’re paid from now on: {employeePaymentDelivery(employee).label}</p>
      <p className="text-sm leading-6 text-neutral-600">{employeePaymentDelivery(employee).detail}</p>
      {error && <ActionFeedback tone="error" message={error} retryKey={errorAttempt} />}
      {editing ? <fieldset disabled={saving} className="space-y-4">
        <Select label="How they’re paid from now on" aria-describedby={method === 'direct_deposit' ? noteId : undefined} value={method} onChange={event => setMethod(event.target.value as PaymentDeliveryMethod)}><option value="paper_check">Paper check</option><option value="direct_deposit">Direct deposit</option></Select>
        <p className="text-xs leading-5 text-neutral-600">Payrolls already started keep the method they have.</p>
        <div className="flex flex-wrap justify-end gap-2"><Button variant="outline" onClick={() => { setEditing(false); setError(null); }}>Cancel</Button><Button disabled={saving || !canChange || method === employee.payment_delivery_method} onClick={() => void save()}>{saving ? 'Saving…' : 'Save payment method'}</Button></div>
      </fieldset> : canChange ? <Button variant="outline" onClick={() => { setMethod(employee.payment_delivery_method || 'paper_check'); setError(null); setEditing(true); }}>Change how they’re paid from now on</Button> : <p className="text-sm text-neutral-600">Ask the payroll team to change how they’re paid from now on.</p>}
      {/* Last, so choosing direct deposit never moves Save. */}
      {(editing ? method : employee.payment_delivery_method) === 'direct_deposit' && <p id={noteId} role="note" className="rounded-xl bg-neutral-50 p-3 text-sm leading-6 text-neutral-800">There are no bank numbers to enter here. The transfer is sent outside this app.</p>}
    </CardContent>
  </Card>;
}
