import { useContext, useEffect, useRef, type RefObject } from 'react';
import { PAYROLL_SCOPE_CHANGE_EVENT } from '@/lib/payroll-scope-change';
import { UNSAFE_DataRouterContext, useBeforeUnload, useBlocker, useLocation } from 'react-router';

export const UNSAVED_PAYROLL_MESSAGE = 'You have unsaved payroll changes. Stay here and calculate payroll to save them. Leave without saving?';

/** The same page moving to its permanent address: nothing typed is lost, so it never asks. */
export type AddressMove = { from: string; to: string };
type GuardProps = { dirty: boolean; message?: string; blockSearchChanges?: boolean; addressMove?: RefObject<AddressMove | null>; onStay?: () => void };

function PayrollRouteBlocker({ dirty, message, blockSearchChanges, addressMove, onStay }:
  Required<Pick<GuardProps, 'dirty' | 'message' | 'blockSearchChanges'>> & Pick<GuardProps, 'addressMove' | 'onStay'>) {
  const location = useLocation();
  const acceptedScopeChange = useRef<string | null>(null);
  const confirmLeave = () => {
    const leave = window.confirm(message);
    if (!leave) onStay?.();
    return leave;
  };
  const blocker = useBlocker(({ currentLocation, nextLocation, historyAction }) => {
    const scopeAccepted = acceptedScopeChange.current === currentLocation.key;
    const leavesForm = currentLocation.pathname !== nextLocation.pathname
      || (blockSearchChanges && currentLocation.search !== nextLocation.search);
    const move = addressMove?.current;
    const samePage = historyAction === 'REPLACE' && !!move && move.from === currentLocation.pathname && move.to === nextLocation.pathname;
    return dirty && leavesForm && !scopeAccepted && !samePage && !confirmLeave();
  });
  useEffect(() => {
    const onScopeChange = (event: Event) => {
      if (acceptedScopeChange.current === location.key) return;
      if (dirty && !confirmLeave()) {
        event.preventDefault();
        return;
      }
      // Scope switching navigates synchronously after the event. Reuse this
      // answer only for that operation, including when the worksheet survives.
      acceptedScopeChange.current = location.key;
      window.setTimeout(() => { acceptedScopeChange.current = null; }, 0);
    };
    window.addEventListener(PAYROLL_SCOPE_CHANGE_EVENT, onScopeChange);
    return () => window.removeEventListener(PAYROLL_SCOPE_CHANGE_EVENT, onScopeChange);
  });
  useEffect(() => { acceptedScopeChange.current = null; }, [location.key]);
  useEffect(() => {
    if (blocker.state === 'blocked') blocker.reset();
  }, [blocker]);
  useBeforeUnload((event) => {
    if (!dirty) return;
    event.preventDefault();
    event.returnValue = '';
  });
  return null;
}

export function UnsavedPayrollChangesGuard({
  dirty, message = UNSAVED_PAYROLL_MESSAGE, blockSearchChanges = false, addressMove, onStay,
}: GuardProps) {
  const router = useContext(UNSAFE_DataRouterContext);
  // The application uses a data router. Isolated declarative-router embeds
  // can render the worksheet without registering a second navigation owner.
  return router ? <PayrollRouteBlocker dirty={dirty} message={message} blockSearchChanges={blockSearchChanges} addressMove={addressMove} onStay={onStay} /> : null;
}
