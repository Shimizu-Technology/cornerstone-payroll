import type { ReactElement } from 'react';
import { Link } from 'react-router';
import { AlertTriangle, Building2 } from 'lucide-react';
import type { ClientCapacity } from '@/services/newClient';

interface ClientCapacityNoticeProps {
  capacity: ClientCapacity | null;
  loading?: boolean;
  /** The count couldn't be read; the form still works and the server still checks. */
  unavailable?: boolean;
}

/**
 * The firm's client count against its plan, shown before the New client form
 * is filled in. At the limit it says who raises it, in the server's words, so
 * the refusal on Save says the same thing.
 */
export function ClientCapacityNotice({ capacity, loading = false, unavailable = false }: ClientCapacityNoticeProps): ReactElement | null {
  if (loading) {
    return <p role="status" className="mb-4 min-h-11 rounded-lg border border-neutral-200 bg-neutral-50 px-4 py-3 text-sm text-neutral-600">Checking your firm’s client limit…</p>;
  }
  if (unavailable && !capacity) {
    return <p role="status" className="mb-4 rounded-lg border border-neutral-200 bg-neutral-50 px-4 py-3 text-sm text-neutral-700">We couldn’t check your firm’s client limit just now. You can still fill in the form; Save checks it again.</p>;
  }
  if (!capacity) return null;

  if (capacity.at_limit) {
    return (
      <div role="alert" aria-labelledby="client-capacity-heading" className="mb-4 rounded-lg border border-warning-300 bg-warning-50 p-4 text-warning-950">
        <div className="flex items-start gap-3">
          <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0" aria-hidden="true" />
          <div className="min-w-0 space-y-1">
            <p id="client-capacity-heading" className="font-semibold">
              {capacity.limit !== null ? `${capacity.count} of ${capacity.limit} clients` : `${capacity.count} clients`}
            </p>
            <p className="text-sm leading-6">{capacity.message}</p>
            {capacity.next_step && <p className="text-sm leading-6">{capacity.next_step}</p>}
            {capacity.can_raise_limit && (
              <Link className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-700 underline underline-offset-2" to="/settings/organizations">
                Open Organizations
              </Link>
            )}
          </div>
        </div>
      </div>
    );
  }

  return (
    <p role="status" className="mb-4 flex items-start gap-3 rounded-lg border border-neutral-200 bg-neutral-50 px-4 py-3 text-sm text-neutral-800">
      <Building2 className="mt-0.5 h-4 w-4 shrink-0 text-neutral-600" aria-hidden="true" />
      <span>{capacity.message}</span>
    </p>
  );
}
