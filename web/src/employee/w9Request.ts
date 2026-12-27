// The contractor's W-9 as the context last said (piece 3b), for the cards on
// Home and Tax forms and the form's own route. Reads only the context.
import { useEffect, useState } from 'react';
import type { W9RequestInfo } from './contracts';
import { useReadySession } from './contexts';
import { isSessionError } from './useEmployeeData';
import { w9RequestKey, w9SignedKey, w9StoredRequest } from './w9-contracts';

/**
 * The contractor's W-9 from the context. A screen opened again reads the
 * context once more (a request sent or a W-9 signed meanwhile), except the
 * first screen after the session opened, which already has it.
 */
export function useW9Request(): W9RequestInfo | undefined {
  const { api, state: session, reportError, memory } = useReadySession();
  const linkId = session.link.id;
  const info = session.info;
  const signedOn = memory.get(w9SignedKey(linkId));
  const [request, setRequest] = useState<W9RequestInfo | undefined>(() => w9StoredRequest(memory, linkId, info));

  useEffect(() => {
    const seenKey = `w9-context:${linkId}`;
    if (memory.get(seenKey) !== info) {
      memory.set(seenKey, info);
      return undefined;
    }
    const controller = new AbortController();
    void api.context(linkId, controller.signal).then(
      (fresh) => {
        if (controller.signal.aborted) return;
        memory.set(w9RequestKey(linkId), fresh.w9Request);
        setRequest(fresh.w9Request);
      },
      (error: unknown) => { if (!controller.signal.aborted && isSessionError(error)) reportError(error); },
    );
    return () => controller.abort();
  }, [api, linkId, reportError, memory, info]);

  if (typeof signedOn === 'string' && request?.state !== 'signed') return { state: 'signed', signedOn };
  return request;
}
