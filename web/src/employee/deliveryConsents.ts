// The worker's paperless answers. The server logs each read, so a page loads
// them once and shares them between its cards.
import type { DeliveryConsentsState } from './contracts';
import { useEmployeeData, type EmployeeData } from './useEmployeeData';

export type DeliveryConsents = EmployeeData<DeliveryConsentsState>;

export function useDeliveryConsents({ enabled = true }: { enabled?: boolean } = {}): DeliveryConsents {
  return useEmployeeData<DeliveryConsentsState>(enabled ? 'delivery-consents' : null, (api, linkId, signal) => api.deliveryConsents(linkId, signal));
}
