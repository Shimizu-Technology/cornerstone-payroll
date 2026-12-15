import type { ReactElement } from 'react';
import { Link } from 'react-router';
import { FileOutput } from 'lucide-react';
import { newTransmittalPath } from '@/lib/tax-practice';

/** Starts a transmittal for this client (and return), with both already chosen. */
export function HandOverDocumentsLink({ clientId, returnId }: { clientId: number; returnId?: number }): ReactElement {
  return (
    <Link
      to={newTransmittalPath(clientId, returnId)}
      className="inline-flex min-h-11 items-center justify-center whitespace-nowrap rounded-full border border-neutral-300 bg-white/80 px-4 py-2 text-sm font-semibold text-neutral-700 transition-colors hover:border-primary-300 hover:bg-primary-50/60 hover:text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10 sm:pointer-coarse:min-h-11"
    >
      <FileOutput aria-hidden="true" className="mr-2 h-4 w-4" />Hand over documents
    </Link>
  );
}
