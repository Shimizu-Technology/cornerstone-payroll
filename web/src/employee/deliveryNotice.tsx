import type { ReactElement } from 'react';
import { useLocation } from 'react-router';
import { FormMessage } from './ui';

/**
 * The go-paperless step's confirmation, carried in router state to wherever
 * the step sends the worker next: Home, or the W-4 for a W-4 invite.
 */
export function DeliveryNotice(): ReactElement | null {
  const location = useLocation();
  const notice = (location.state as { deliveryNotice?: unknown } | null)?.deliveryNotice;
  return typeof notice === 'string' ? <FormMessage tone="good">{notice}</FormMessage> : null;
}
