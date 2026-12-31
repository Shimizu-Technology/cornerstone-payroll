import type { PaymentDeliveryMethod, Employee } from '@/types';

export function employeePaymentDelivery(employee: Pick<Employee, 'payment_delivery_method'>) {
  switch (employee.payment_delivery_method) {
    case 'direct_deposit':
      return {
        label: 'Direct deposit',
        detail: 'Cornerstone prepares an earnings stub; the bank transfer is handled and confirmed outside the app.',
      };
    case 'paper_check':
      return {
        label: 'Paper check',
        detail: 'A check number is assigned when a payable run is committed.',
      };
    default:
      return {
        label: 'Paper check (default)',
        detail: 'No one has chosen a payment method yet. They’re paid by paper check until someone does.',
      };
  }
}

export const paymentMethodLabel = (method: PaymentDeliveryMethod): string => method === 'direct_deposit' ? 'Direct deposit' : 'Paper check';

export function paymentMethodMissing(readiness?: Employee['readiness']): boolean {
  return readiness?.missing_keys.includes('payment_method') ?? false;
}
